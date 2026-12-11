//! MCP supervisor: a lazy pool of MCP servers, over stdio or streamable
//! HTTP (2026-07-28 stateless core with dual-era fallback to 2025-11-25 /
//! 2025-06-18 / 2025-03-26).
//!
//!  * Config lives in ~/.config/oi/mcp.json and <project>/.oi/mcp.json.
//!    A project's servers serve the sessions whose cwd is that project; a
//!    session elsewhere loads its own project's file on first use. ACP
//!    clients add servers of their own to a session (addAcpServers).
//!    Plaintext credentials are rejected: env values and HTTP headers must
//!    be {"env": "VAR"} or {"keychain": "name"} refs unless the name and
//!    value are obviously not secret.
//!  * Servers are started only when tool_search needs a catalog that is not
//!    cached in SQLite (or whose TTL has expired), or when one of their tools,
//!    resources or prompts is used. stdio servers run under the same OS sandbox
//!    as bash; HTTP servers are reached in-process and only while network
//!    access is on.
//!  * Remote servers may require OAuth (oauth.zig): `oi mcp login` stores
//!    tokens in the keychain, sessions refresh them.
//!  * All protocol I/O happens on worker jobs, one mutex per server. The
//!    catalog cache and the secret set are only touched in continuations,
//!    on the main thread.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../json.zig");
const util = @import("../util.zig");
const secrets = @import("../secrets.zig");
const sandbox = @import("../sandbox.zig");
const platform = @import("../platform.zig");
const Store = @import("../Store.zig");
const Kernel = @import("../Kernel.zig");
const oauth = @import("../oauth.zig");
const gate = @import("../gate.zig");
const mhttp = @import("mcp_http.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;
/// The session a lookup is for (Kernel.SessionRef).
const Who = Kernel.SessionRef;

pub const protocol_version = "2026-07-28";
/// Modern (stateless per-request `_meta`) protocol versions oi speaks.
const modern_versions = [_][]const u8{protocol_version};
/// Legacy (handshake-based `initialize`) protocol versions oi speaks.
const legacy_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26" };
const legacy_init_version = "2025-11-25";
const oi_version = @import("build_options").version;

/// MCP 2026-07-28 reserved JSON-RPC error codes (-32020..-32099).
pub const err_header_mismatch: i64 = -32020;
pub const err_missing_capability: i64 = -32021;
pub const err_unsupported_version: i64 = -32022;
const err_method_not_found: i64 = -32601;

const discover_probe_timeout_ms = 5_000;
const init_timeout_ms = 30_000;
const list_timeout_ms = 30_000;
const call_timeout_ms = 120_000;
const notify_timeout_ms = 10_000;
const delete_timeout_ms = 3_000;
const max_mrtr_rounds = 8;

/// Protocol era of a connected server.
pub const Era = enum { unknown, modern, legacy };

/// One env entry or HTTP header of a server: a literal or a reference to
/// a credential.
pub const EnvRef = struct {
    name: []const u8,
    literal: []const u8 = "",
    /// {"env": VAR}: read from oi's own environment.
    env: []const u8 = "",
    /// {"keychain": name}: read from the OS keychain.
    keychain: []const u8 = "",
    /// Prepended to a resolved credential ("Bearer ").
    prefix: []const u8 = "",
};

pub const Transport = enum { stdio, http };

pub const OAuthConfig = struct {
    /// A pre-registered client; without one oi tries Client ID Metadata
    /// Documents (when configured and supported) then dynamic registration.
    client_id: []const u8 = "",
    /// Only as an {"env"} / {"keychain"} ref.
    client_secret: ?EnvRef = null,
    /// HTTPS URL of a Client ID Metadata Document (MCP 2026-07-28).
    client_metadata_url: []const u8 = "",
    /// Optional expected authorization server issuer (SEP-2352).
    issuer: []const u8 = "",
    /// Space-separated; overrides the server's suggestion.
    scopes: []const u8 = "",
    /// Fixed loopback port for the redirect (0 = any free port).
    redirect_port: u16 = 0,
    configured: bool = false,
};

/// What a server's `server/discover` or `initialize` result advertised.
pub const Caps = struct {
    tools: bool = false,
    resources: bool = false,
    prompts: bool = false,
    tools_list_changed: bool = false,
    resources_list_changed: bool = false,
    prompts_list_changed: bool = false,
    tasks: bool = false,
};

/// One in-memory cached MCP response (under `Server.mu`, gpa-owned).
const CacheEntry = struct {
    data: []u8,
    expires_ms: i64,
    private: bool,
    auth_hash: [16]u8,
    auth_hash_len: u8,

    fn matches(e: *const CacheEntry, now_ms: i64, auth_hash: []const u8) bool {
        if (now_ms >= e.expires_ms) return false;
        if (e.private and !std.mem.eql(u8, e.auth_hash[0..e.auth_hash_len], auth_hash)) return false;
        return true;
    }

    fn deinit(e: *CacheEntry, gpa: Allocator) void {
        gpa.free(e.data);
    }
};

pub const Server = struct {
    name: []const u8,
    transport: Transport = .stdio,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const EnvRef = &.{},
    url: []const u8 = "",
    headers: []const EnvRef = &.{},
    oauth: OAuthConfig = .{},
    description: []const u8 = "",
    /// Added by an ACP client (session/new, session/resume, session/load):
    /// its env and headers are literals the client owns, it never loads
    /// OAuth tokens stored under its name, and only `owners` see it.
    acp: bool = false,
    /// The catalog cache key ("" = the name). An ACP server's is
    /// "acp:<name>:<digest of its definition and cwd>", so servers that
    /// share a name in different sessions keep separate catalogs.
    key: []const u8 = "",
    /// stdio: where it starts and the root it reports ("" = oi's cwd). An
    /// ACP server runs in the cwd of the session that added it.
    cwd: []const u8 = "",
    /// ACP: the root sessions that use it (kernel arena).
    owners: std.ArrayList([]const u8) = .empty,
    /// ACP: no session uses it and a job stops it (main thread).
    retired: bool = false,
    /// The project whose .oi/mcp.json defines it (Supervisor.projects; 0 =
    /// the user's mcp.json, which serves every session).
    project: u32 = 0,

    /// Held by the worker job talking to the server.
    mu: Io.Mutex = .init,
    child: ?std.process.Child = null,
    /// Bytes read past the last line (gpa).
    buf: std.ArrayList(u8) = .empty,
    next_id: i64 = 0,
    /// The sandbox-wrapped argv, computed on the main thread (kernel arena).
    argv: []const []const u8 = &.{},

    // Connection / protocol state, under `mu`; `conn` is freed when it ends.
    conn: ?std.heap.ArenaAllocator = null,
    connected: bool = false,
    era: Era = .unknown,
    session_id: []const u8 = "",
    protocol: []const u8 = "",
    http_headers: []const mhttp.Header = &.{},
    tokens: ?oauth.Tokens = null,
    /// Monotonic ms when cached `server/discover` info expires (0 = no TTL).
    discover_expires_ms: i64 = 0,
    /// Active `subscriptions/listen` request id on stdio (0 = none).
    stdio_sub_id: i64 = 0,
    /// Background `subscriptions/listen` stream for modern HTTP servers.
    sub_future: ?Io.Future(void) = null,
    sub_id: i64 = 0,
    sub_stop: std.atomic.Value(bool) = .init(false),
    /// Per-server in-memory TTL caches for resources/list, prompts/list, resources/read.
    resources_cache: ?CacheEntry = null,
    prompts_cache: ?CacheEntry = null,
    resource_read_cache: std.StringHashMapUnmanaged(CacheEntry) = .empty,

    /// Guards `new_secrets`, `warnings`, `auth_hash`, and the init/discover
    /// info below, which the main thread reads.
    secrets_mu: Io.Mutex = .init,
    /// Credentials resolved on a worker, drained into k.secrets on the main
    /// thread (gpa-owned).
    new_secrets: std.ArrayList(secrets.Secret) = .empty,
    /// Warnings emitted on a worker (e.g. rejected x-mcp-header tools),
    /// drained via `k.notice` on the main thread (gpa-owned).
    warnings: std.ArrayList([]u8) = .empty,
    /// Digest of the server's current authorization context (for `cacheScope: "private"`).
    auth_hash_buf: [16]u8 = undefined,
    auth_hash_len: u8 = 0,
    caps: Caps = .{},
    caps_known: bool = false,
    /// From the last `server/discover` or `initialize` result (gpa).
    instructions: std.ArrayList(u8) = .empty,
    server_info: std.ArrayList(u8) = .empty,
    /// Set by `notifications/tools/list_changed`; the next continuation on
    /// the main thread drops the cached catalog.
    tools_changed: std.atomic.Value(bool) = .init(false),
    resources_changed: std.atomic.Value(bool) = .init(false),
    prompts_changed: std.atomic.Value(bool) = .init(false),
};

/// Snapshot of a server's initialize result (main thread).
pub const Info = struct {
    caps: Caps,
    /// False until the server has been initialized once in this process.
    known: bool,
    instructions: []const u8,
    /// serverInfo as JSON ("" when unknown).
    server_info: []const u8,
};

pub const Supervisor = struct {
    servers: std.ArrayList(*Server) = .empty,
    /// Canonical project directories whose mcp.json was read; project id i
    /// is projects[i - 1] (kernel arena).
    projects: std.ArrayList([]const u8) = .empty,
    /// A session cwd as given -> its project id (kernel arena).
    dirs: std.StringHashMapUnmanaged(u32) = .empty,

    /// Loads both mcp.json files (kernel arena). A bad file is a hard error:
    /// running with a half-understood credential policy is worse than not
    /// running.
    pub fn loadConfig(sup: *Supervisor, k: *Kernel, diag: *Kernel.Diagnostic) error{ InvalidConfig, OutOfMemory }!void {
        const a = k.arena.allocator();
        // oi's own cwd is project 1; its servers keep their names as cache keys
        const startup = try sup.addProject(k, k.cfg.cwd);
        const files = [_]struct { path: []const u8, project: u32 }{
            .{ .path = try util.join(a, &.{ try util.configHome(a, k.env), "mcp.json" }), .project = 0 },
            .{ .path = try util.join(a, &.{ k.cfg.cwd, ".oi", "mcp.json" }), .project = startup },
        };
        for (files) |f| {
            const first = sup.servers.items.len;
            if (try sup.loadFile(a, k, f.path)) |msg| return diag.set("{s}", .{msg});
            for (sup.servers.items[first..]) |srv| srv.project = f.project;
        }
    }

    /// Adds one mcp.json file's servers (none when it is missing). Returns
    /// why the file was rejected.
    fn loadFile(sup: *Supervisor, a: Allocator, k: *Kernel, path: []const u8) Allocator.Error!?[]const u8 {
        const data = util.readFile(a, k.io, path, 4 << 20) orelse return null;
        const v = json.parseOrNull(a, data) orelse return try std.fmt.allocPrint(a, "{s}: invalid JSON", .{path});
        const servers = json.get(v, "servers") orelse json.get(v, "mcpServers") orelse return null;
        if (servers != .object) return null;
        var it = servers.object.iterator();
        while (it.next()) |e| {
            if (try sup.addServer(a, e.key_ptr.*, e.value_ptr.*)) |msg| {
                return try std.fmt.allocPrint(a, "{s}: server \"{s}\": {s}", .{ path, e.key_ptr.*, msg });
            }
        }
        return null;
    }

    /// Registers a project directory; returns its id (an alias of a known
    /// directory gets that directory's id).
    fn addProject(sup: *Supervisor, k: *Kernel, dir: []const u8) Allocator.Error!u32 {
        const ka = k.arena.allocator();
        const canon = gate.canonicalPath(ka, k.io, k.env, "/", dir) catch dir;
        const id: u32 = for (sup.projects.items, 1..) |known, i| {
            if (std.mem.eql(u8, known, canon)) break @intCast(i);
        } else blk: {
            try sup.projects.append(ka, canon);
            break :blk @intCast(sup.projects.items.len);
        };
        try sup.dirs.put(ka, try ka.dupe(u8, dir), id);
        return id;
    }

    /// Loads the .oi/mcp.json of a session's cwd the first time it is seen
    /// (main thread). Its servers run in that directory and serve only
    /// sessions there. A bad file is skipped with a notice.
    pub fn ensureProject(sup: *Supervisor, k: *Kernel, cwd: []const u8) void {
        if (cwd.len == 0 or sup.dirs.contains(cwd)) return;
        const before = sup.projects.items.len;
        const id = sup.addProject(k, cwd) catch return;
        if (sup.projects.items.len == before) return; // an alias of a known project
        const ka = k.arena.allocator();
        const dir = sup.projects.items[id - 1];
        const path = util.join(ka, &.{ dir, ".oi", "mcp.json" }) catch return;
        // all or nothing
        var file: Supervisor = .{};
        if (file.loadFile(ka, k, path) catch return) |msg| {
            k.notice("", "MCP servers of {s} not loaded: {s}", .{ dir, msg });
            return;
        }
        for (file.servers.items) |srv| {
            srv.project = id;
            srv.cwd = dir;
            srv.key = scopedKey(ka, "proj", srv) catch continue;
            sup.servers.append(ka, srv) catch return;
        }
    }

    /// True when `who` may use `s`: the user's servers serve everyone, a
    /// project's serve the sessions in it, an ACP server its owners.
    pub fn visible(sup: *const Supervisor, s: *const Server, who: Who) bool {
        if (s.acp) {
            for (s.owners.items) |o| if (std.mem.eql(u8, o, who.sid)) return true;
            return false;
        }
        if (s.project == 0) return true;
        return (sup.dirs.get(who.cwd) orelse 0) == s.project;
    }

    /// Validates and adds one server definition (strings borrowed from `sv`,
    /// which must live as long as `a`). Returns why it was rejected.
    pub fn addServer(sup: *Supervisor, a: Allocator, name: []const u8, sv: json.Value) Allocator.Error!?[]const u8 {
        if (name.len == 0) return "server names may not be empty";
        for (name) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-')) return "server names may only use [A-Za-z0-9-]";
        }
        const command = json.str(sv, "command");
        const url = json.str(sv, "url");
        const kind = if (json.str(sv, "transport").len > 0) json.str(sv, "transport") else json.str(sv, "type");
        if (std.mem.eql(u8, kind, "sse")) return "the legacy HTTP+SSE transport is not supported; use the server's streamable HTTP endpoint";
        if (command.len > 0 and url.len > 0) return "use either command (stdio) or url (HTTP), not both";
        if (command.len == 0 and url.len == 0) return "command or url is required";

        const s = try a.create(Server);
        s.* = .{ .name = name, .description = json.str(sv, "description") };
        if (command.len > 0) {
            if (json.get(sv, "headers") != null) return "headers apply to HTTP servers (url); stdio servers take env";
            if (json.get(sv, "oauth") != null) return "oauth applies to HTTP servers (url)";
            var args: std.ArrayList([]const u8) = .empty;
            for (json.arr(sv, "args")) |x| if (json.asStr(x)) |arg| try args.append(a, arg);
            var env: std.ArrayList(EnvRef) = .empty;
            if (try parseRefs(a, json.get(sv, "env"), "env", &env)) |msg| return msg;
            s.command = command;
            s.args = args.items;
            s.env = env.items;
        } else {
            if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return "url must be an http(s) URL";
            if (std.ascii.startsWithIgnoreCase(url, "http://") and !isLoopbackUrl(url)) return "remote MCP servers must use https (plain http is allowed for localhost only)";
            if (json.get(sv, "env") != null) return "env applies to stdio servers; HTTP servers take headers";
            var headers: std.ArrayList(EnvRef) = .empty;
            if (try parseRefs(a, json.get(sv, "headers"), "header", &headers)) |msg| return msg;
            s.transport = .http;
            s.url = url;
            s.headers = headers.items;
            if (json.get(sv, "oauth")) |o| {
                if (o != .object) return "oauth must be an object";
                s.oauth.configured = true;
                s.oauth.client_id = json.str(o, "client_id");
                s.oauth.client_metadata_url = json.str(o, "client_metadata_url");
                if (s.oauth.client_metadata_url.len > 0 and !oauth.isCimdUrl(s.oauth.client_metadata_url)) {
                    return "oauth.client_metadata_url must be an https:// URL with a path component";
                }
                s.oauth.issuer = json.str(o, "issuer");
                if (json.get(o, "client_secret")) |cs| switch (cs) {
                    .object => {
                        const ref: EnvRef = .{ .name = "client_secret", .env = json.str(cs, "env"), .keychain = json.str(cs, "keychain") };
                        if (ref.env.len == 0 and ref.keychain.len == 0) return "oauth.client_secret: expected {\"env\": ...} or {\"keychain\": ...}";
                        s.oauth.client_secret = ref;
                    },
                    else => return "oauth.client_secret holds a plaintext credential; use {\"keychain\": \"<name>\"} (stored with oi secret set) or {\"env\": \"<VAR>\"}",
                };
                if (s.oauth.client_secret != null and s.oauth.client_id.len == 0) return "oauth.client_secret needs oauth.client_id";
                if (json.get(o, "scopes")) |sc| switch (sc) {
                    .string => |x| s.oauth.scopes = x,
                    .array => |xs| {
                        var b: std.ArrayList(u8) = .empty;
                        for (xs.items) |x| if (json.asStr(x)) |t| {
                            if (b.items.len > 0) try b.append(a, ' ');
                            try b.appendSlice(a, t);
                        };
                        s.oauth.scopes = b.items;
                    },
                    else => return "oauth.scopes must be a string or an array of strings",
                };
                const port = json.int(o, "redirect_port");
                if (port < 0 or port > 65535) return "oauth.redirect_port must be a port number";
                s.oauth.redirect_port = @intCast(port);
            }
        }
        try sup.servers.append(a, s);
        return null;
    }

    /// The options of `addAcpServers`.
    pub const AcpOpts = struct {
        /// The root session the servers are for.
        sid: []const u8,
        /// The session's cwd: where its stdio servers run.
        cwd: []const u8,
        /// The transport of a server without a `type` ("stdio" in ACP v1;
        /// "" in v2, where it is required).
        untyped: []const u8 = "",
    };

    /// Sets the MCP servers of an ACP session (session/new, session/resume,
    /// session/load): the list replaces the ones the session had. Only that
    /// session and its sub-agents see them, next to the mcp.json servers.
    /// Sessions that send the same definition from the same cwd share one
    /// server. The client owns the env and header values, so plaintext
    /// credentials are accepted and every value is redacted like a resolved
    /// ref. The whole list is checked before anything changes. Returns why
    /// it was rejected (main thread).
    pub fn addAcpServers(sup: *Supervisor, k: *Kernel, a: Allocator, list: []const json.Value, opts: AcpOpts) Allocator.Error!?[]const u8 {
        sup.ensureProject(k, opts.cwd);
        var parsed: []Server = &.{};
        if (try sup.parseAcpList(a, list, opts, &parsed)) |msg| return msg;
        const ka = k.arena.allocator();
        sup.dropSession(opts.sid);
        defer sup.retireUnused(k);
        const owner = try ka.dupe(u8, opts.sid);
        next: for (parsed) |*s| {
            for (sup.servers.items) |old| if (old.acp and sameAcpServer(old, s)) {
                try old.owners.append(ka, owner);
                old.retired = false;
                continue :next;
            };
            const added = try ka.create(Server);
            added.* = .{
                .name = try ka.dupe(u8, s.name),
                .transport = s.transport,
                .command = try ka.dupe(u8, s.command),
                .args = try dupeStrings(ka, s.args),
                .env = try dupeRefs(ka, s.env),
                .url = try ka.dupe(u8, s.url),
                .headers = try dupeRefs(ka, s.headers),
                .acp = true,
                .key = try scopedKey(ka, "acp", s),
                .cwd = try ka.dupe(u8, s.cwd),
            };
            try added.owners.append(ka, owner);
            for (added.env) |e| k.secrets.add(ka, k.io, e.name, e.literal);
            for (added.headers) |h| {
                k.secrets.add(ka, k.io, h.name, h.literal);
                // "Bearer <token>": the token alone is the credential too
                if (looksLikeAuthValue(h.literal)) k.secrets.add(ka, k.io, h.name, util.trimSpace(h.literal[std.mem.findScalar(u8, h.literal, ' ').? + 1 ..]));
            }
            // the tool list may have changed since another process cached it
            k.store.catalogPut(added.key, &.{}) catch {};
            try sup.servers.append(ka, added);
        }
        return null;
    }

    /// Checks a session's `mcpServers` without adding them (for a session
    /// that does not exist yet). Returns why they would be rejected.
    pub fn checkAcpServers(sup: *Supervisor, k: *Kernel, a: Allocator, list: []const json.Value, cwd: []const u8, untyped: []const u8) Allocator.Error!?[]const u8 {
        sup.ensureProject(k, cwd);
        var parsed: []Server = &.{};
        return sup.parseAcpList(a, list, .{ .sid = "", .cwd = cwd, .untyped = untyped }, &parsed);
    }

    fn parseAcpList(sup: *const Supervisor, a: Allocator, list: []const json.Value, opts: AcpOpts, out: *[]Server) Allocator.Error!?[]const u8 {
        const parsed = try a.alloc(Server, list.len);
        for (list, parsed, 0..) |sv, *s, i| {
            if (try parseAcpServer(a, sv, s, opts.untyped)) |msg| return msg;
            for (parsed[0..i]) |*prev| {
                if (std.mem.eql(u8, prev.name, s.name)) return try std.fmt.allocPrint(a, "MCP server name \"{s}\" is used twice", .{s.name});
            }
            // the user's and the session project's mcp.json servers
            if (sup.serverFor(s.name, .{ .cwd = opts.cwd }) != null) return try std.fmt.allocPrint(a, "MCP server name \"{s}\" is taken by a server in mcp.json", .{s.name});
            if (s.transport == .stdio) s.cwd = opts.cwd;
        }
        out.* = parsed;
        return null;
    }

    /// A session ended (session/close): its ACP servers are no longer
    /// offered to it, and those no session uses are stopped.
    pub fn closeSession(sup: *Supervisor, k: *Kernel, sid: []const u8) void {
        sup.dropSession(sid);
        sup.retireUnused(k);
    }

    /// Stops the ACP servers no session uses, each on a job once its
    /// current call is done (the main thread never waits). One that a
    /// session takes up again starts anew on first use.
    fn retireUnused(sup: *Supervisor, k: *Kernel) void {
        for (sup.servers.items) |s| {
            if (!s.acp or s.retired or s.owners.items.len > 0) continue;
            s.retired = true;
            k.spawn(.init(s, retired), retireJob, Worker{ .k = k, .server = s });
        }
    }

    fn dropSession(sup: *Supervisor, sid: []const u8) void {
        for (sup.servers.items) |s| {
            var i: usize = 0;
            while (i < s.owners.items.len) {
                if (std.mem.eql(u8, s.owners.items[i], sid)) _ = s.owners.swapRemove(i) else i += 1;
            }
        }
    }

    /// The server named `name` in the user's or oi's own project's
    /// mcp.json (`oi mcp`; sessions use `serverFor`).
    pub fn server(sup: *const Supervisor, name: []const u8) ?*Server {
        for (sup.servers.items) |s| if (!s.acp and s.project <= 1 and std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    /// The server named `name` that `who` may use (the user's mcp.json
    /// first, as it always was).
    pub fn serverFor(sup: *const Supervisor, name: []const u8, who: Who) ?*Server {
        for (sup.servers.items) |s| if (std.mem.eql(u8, s.name, name) and sup.visible(s, who)) return s;
        return null;
    }

    /// True when `who` may use any server.
    pub fn anyFor(sup: *const Supervisor, who: Who) bool {
        for (sup.servers.items) |s| if (sup.visible(s, who)) return true;
        return false;
    }

    /// Every cached catalog row of the servers `who` may use (main
    /// thread); `server` is the server's name.
    pub fn allRows(sup: *const Supervisor, k: *Kernel, a: Allocator, who: Who) []const Store.CatalogRow {
        var out: std.ArrayList(Store.CatalogRow) = .empty;
        for (sup.servers.items) |s| {
            if (!sup.visible(s, who)) continue;
            const rows = k.store.catalogGet(a, catalogKey(s)) catch continue;
            for (rows) |*r| r.server = s.name;
            out.appendSlice(a, rows) catch break;
        }
        return out.items;
    }

    /// The cached catalog row for "mcp__server__tool" for `who` (main
    /// thread).
    pub fn lookup(sup: *const Supervisor, k: *Kernel, a: Allocator, full: []const u8, who: Who) ?Store.CatalogRow {
        const n = splitName(full) orelse return null;
        const s = sup.serverFor(n.server, who) orelse return null;
        return k.store.catalogGetOne(a, catalogKey(s), n.tool) catch null;
    }

    /// What a server's initialize advertised (main thread; strings in `a`).
    pub fn info(sup: *const Supervisor, k: *Kernel, a: Allocator, name: []const u8) ?Info {
        const s = sup.server(name) orelse return null;
        s.secrets_mu.lockUncancelable(k.io);
        defer s.secrets_mu.unlock(k.io);
        return .{
            .caps = s.caps,
            .known = s.caps_known,
            .instructions = a.dupe(u8, s.instructions.items) catch "",
            .server_info = a.dupe(u8, s.server_info.items) catch "",
        };
    }

    /// The `instructions` of every initialized server, one "## <server>"
    /// section each ("" when none). Main thread; allocated in `a`.
    pub fn instructions(sup: *const Supervisor, k: *Kernel, a: Allocator, who: Who) []const u8 {
        var b: std.ArrayList(u8) = .empty;
        for (sup.servers.items) |s| {
            if (!sup.visible(s, who)) continue;
            s.secrets_mu.lockUncancelable(k.io);
            defer s.secrets_mu.unlock(k.io);
            const text = util.trimSpace(s.instructions.items);
            if (text.len == 0) continue;
            b.print(a, "{s}## {s}\n{s}\n", .{ if (b.items.len > 0) "\n" else "", s.name, text }) catch break;
        }
        return b.items;
    }

    pub fn shutdown(sup: *Supervisor, k: *Kernel) void {
        for (sup.servers.items) |s| {
            s.mu.lockUncancelable(k.io);
            stop(s, k);
            clearCaches(s, k.gpa);
            s.mu.unlock(k.io);
            s.buf.deinit(k.gpa);
            drainSecrets(s, k);
            s.new_secrets.deinit(k.gpa);
            s.warnings.deinit(k.gpa);
            s.instructions.deinit(k.gpa);
            s.server_info.deinit(k.gpa);
        }
    }

    /// Connects (in parallel) to every configured server whose catalog is
    /// not cached yet (or whose TTL has expired), stores the catalogs, then
    /// settles `cont` (`ok` with "" or a note naming the servers that failed).
    pub fn ensureCatalogs(sup: *Supervisor, k: *Kernel, who: Who, cont: Cont) void {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const batch = k.gpa.create(Batch) catch return k.complete(cont, .failure("out of memory"));
        batch.* = .{ .cont = cont };
        for (sup.servers.items) |s| {
            if (!sup.visible(s, who)) continue;
            applyListChanged(s, k);
            var ah_buf: [16]u8 = undefined;
            const ah = currentAuthHash(s, k, &ah_buf);
            const fresh = k.store.catalogFresh(catalogKey(s), ah) catch false;
            if (fresh) continue;
            prepare(s, k) catch continue;
            const job = k.gpa.create(CatalogJob) catch continue;
            job.* = .{ .server = s, .batch = batch };
            batch.remaining += 1;
            k.spawn(.init(job, CatalogJob.done), CatalogJob.run, Worker{ .k = k, .server = s });
        }
        if (batch.remaining == 0) {
            k.gpa.destroy(batch);
            k.complete(cont, .success(""));
        }
    }

    /// Calls a tool. `cont` receives Result{ok = !isError, text = envelope}
    /// where the envelope is {"content": "<text>", "images": [{"media_type",
    /// "data"}]} (images omitted when none). A transport failure is a plain
    /// message with ok = false.
    pub fn call(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, tool: []const u8, input: json.Value, cont: Cont) void {
        var tmp: std.heap.ArenaAllocator = .init(k.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const text = json.stringify(a, input) catch "{}";
        // Pass cached inputSchema so modern Streamable HTTP can mirror `x-mcp-header` parameters.
        var schema: []const u8 = "";
        if (sup.serverFor(server_name, who)) |s| {
            if (k.store.catalogGetOne(a, catalogKey(s), tool) catch null) |r| {
                schema = r.schema;
            }
        }
        startOp(sup, k, server_name, who, .call, cont, &.{ tool, text, schema });
    }

    /// Lists resources of one server, or of every server advertising them
    /// when `server_name` is "". Success text:
    /// {"resources": [{"server","uri","name","description","mimeType"}],
    ///  "errors": "<servers that failed, or empty>"}.
    pub fn listResources(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, cont: Cont) void {
        fanOut(sup, k, server_name, who, .resources, cont);
    }

    /// Reads one resource; success text is the tool-result envelope, with a
    /// "--- <uri>" header per item when there are several.
    pub fn readResource(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, uri: []const u8, cont: Cont) void {
        startOp(sup, k, server_name, who, .read_resource, cont, &.{uri});
    }

    /// Lists prompts of every server advertising them. Success text:
    /// {"prompts": [{"server","name","description","arguments":
    ///  [{"name","description","required"}]}], "errors": "..."}.
    pub fn listPrompts(sup: *Supervisor, k: *Kernel, who: Who, cont: Cont) void {
        fanOut(sup, k, "", who, .prompts, cont);
    }

    /// Expands a prompt; `args` is an object of strings. Success text:
    /// {"messages": [{"role": "user"|"assistant", "text"}], "images": [...]}.
    pub fn getPrompt(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, name: []const u8, args: json.Value, cont: Cont) void {
        var tmp: std.heap.ArenaAllocator = .init(k.gpa);
        defer tmp.deinit();
        const text = json.stringify(tmp.allocator(), if (args == .object) args else json.emptyObject()) catch "{}";
        startOp(sup, k, server_name, who, .get_prompt, cont, &.{ name, text });
    }

    // ---- CLI (oi mcp ...) ------------------------------------------------------------

    /// `oi mcp list`: servers, transport, catalog cache and auth status.
    pub fn cliList(sup: *Supervisor, k: *Kernel, a: Allocator, w: *Io.Writer) Io.Writer.Error!void {
        if (sup.servers.items.len == 0) {
            try w.writeAll("no MCP servers configured (.oi/mcp.json or ~/.config/oi/mcp.json)\n");
            return;
        }
        var width: usize = 4;
        for (sup.servers.items) |s| width = @max(width, s.name.len);
        for (sup.servers.items) |s| {
            const rows = k.store.catalogGet(a, catalogKey(s)) catch &.{};
            var cat_buf: [32]u8 = undefined;
            const catalog = if (rows.len > 0) (std.fmt.bufPrint(&cat_buf, "{d} tool{s} cached", .{ rows.len, if (rows.len == 1) "" else "s" }) catch "cached") else "not cached";
            try w.writeAll(s.name);
            try w.splatByteAll(' ', width - s.name.len + 2);
            try w.print("{s: <5}  {s: <16}  auth: {s}\n", .{ @tagName(s.transport), catalog, authStatus(s, k, a) });
            try w.splatByteAll(' ', width + 2);
            try w.print("{s}\n", .{if (s.transport == .http) s.url else s.command});
        }
    }

    /// `oi mcp login <server> [--scope <scopes>]`: the OAuth browser flow.
    /// Returns an error message or null.
    pub fn cliLogin(sup: *Supervisor, k: *Kernel, a: Allocator, name: []const u8, extra_scopes: []const u8, w: *Io.Writer) ?[]const u8 {
        const s = sup.server(name) orelse return std.fmt.allocPrint(a, "no MCP server named \"{s}\"", .{name}) catch "unknown server";
        if (s.transport != .http) return std.fmt.allocPrint(a, "{s} is a stdio server; only HTTP servers use OAuth", .{name}) catch "not an HTTP server";
        var headers: std.ArrayList(mhttp.Header) = .empty;
        for (s.headers) |h| {
            const v = switch (resolveRef(s, k, a, h)) {
                .ok => |v| v,
                .err => |e| return e,
            };
            headers.append(a, .{ .name = h.name, .value = v }) catch return "out of memory";
        }
        var secret: []const u8 = "";
        if (s.oauth.client_secret) |ref| secret = switch (resolveRef(s, k, a, ref)) {
            .ok => |v| v,
            .err => |e| return e,
        };
        if (oauth.login(k, a, .{
            .name = s.name,
            .url = s.url,
            .headers = headers.items,
            .client_id = s.oauth.client_id,
            .client_secret = secret,
            .client_metadata_url = s.oauth.client_metadata_url,
            .issuer = s.oauth.issuer,
            .scopes = s.oauth.scopes,
            .extra_scopes = extra_scopes,
            .redirect_port = s.oauth.redirect_port,
        }, w)) |e| return e;
        // a new identity may see other tools
        k.store.catalogPut(catalogKey(s), &.{}) catch {};
        return null;
    }

    /// `oi mcp logout <server>`: forgets the stored tokens and drops any
    /// cached catalog for that server. Returns false when there were none.
    pub fn cliLogout(sup: *Supervisor, k: *Kernel, a: Allocator, name: []const u8) bool {
        if (oauth.load(a, k.io, name) == null) return false;
        const ok = oauth.remove(a, k.io, name);
        if (ok) {
            if (sup.server(name)) |s| k.store.catalogPut(catalogKey(s), &.{}) catch {};
        }
        return ok;
    }
};

/// "mcp__server__tool" -> (server, tool)
pub fn splitName(full: []const u8) ?struct { server: []const u8, tool: []const u8 } {
    const prefix = "mcp__";
    if (!std.mem.startsWith(u8, full, prefix)) return null;
    const rest = full[prefix.len..];
    const i = std.mem.find(u8, rest, "__") orelse return null;
    if (i == 0 or i + 2 >= rest.len) return null;
    return .{ .server = rest[0..i], .tool = rest[i + 2 ..] };
}

/// Parses an env / headers object into refs. Returns why it was rejected.
fn parseRefs(a: Allocator, v: ?json.Value, what: []const u8, out: *std.ArrayList(EnvRef)) Allocator.Error!?[]const u8 {
    const obj = v orelse return null;
    if (obj != .object) return try std.fmt.allocPrint(a, "{s} must be an object", .{what});
    var it = obj.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        var ref: EnvRef = .{ .name = key };
        switch (e.value_ptr.*) {
            .string => |s| {
                if (secrets.isSecretName(key) or secrets.looksLikeSecretValue(s) or looksLikeAuthValue(s)) {
                    return try std.fmt.allocPrint(a, "{s} {s} holds a plaintext credential; use {{\"keychain\": \"<name>\"}} (stored with oi secret set) or {{\"env\": \"<VAR>\"}}", .{ what, key });
                }
                ref.literal = s;
            },
            .object => {
                ref.env = json.str(e.value_ptr.*, "env");
                ref.keychain = json.str(e.value_ptr.*, "keychain");
                ref.prefix = json.str(e.value_ptr.*, "prefix");
                if (ref.env.len == 0 and ref.keychain.len == 0) {
                    return try std.fmt.allocPrint(a, "{s} {s}: expected {{\"env\": ...}} or {{\"keychain\": ...}}", .{ what, key });
                }
            },
            else => return try std.fmt.allocPrint(a, "{s} {s}: unsupported value", .{ what, key }),
        }
        try out.append(a, ref);
    }
    return null;
}

/// Parses one ACP McpServer: {"type": "stdio", "name", "command", "args",
/// "env": [{"name", "value"}]} or {"type": "http", "name", "url",
/// "headers": [{"name", "value"}]}. A server without a `type` is `untyped`
/// (v1 sends stdio servers that way). Strings are borrowed from `sv`.
/// Returns why it was rejected.
fn parseAcpServer(a: Allocator, sv: json.Value, s: *Server, untyped: []const u8) Allocator.Error!?[]const u8 {
    if (sv != .object) return "each MCP server must be an object";
    const label = json.str(sv, "name");
    if (label.len == 0) return "an MCP server needs a name";
    s.* = .{ .name = try acpServerName(a, label), .acp = true };
    const kind = json.strOr(sv, "type", untyped);
    if (std.mem.eql(u8, kind, "stdio")) {
        const command = json.str(sv, "command");
        if (!std.fs.path.isAbsolute(command)) return try std.fmt.allocPrint(a, "MCP server {s}: command must be an absolute path", .{label});
        var args: std.ArrayList([]const u8) = .empty;
        for (json.arr(sv, "args")) |x| {
            const arg = json.asStr(x) orelse return try std.fmt.allocPrint(a, "MCP server {s}: args must be strings", .{label});
            try args.append(a, arg);
        }
        var env: std.ArrayList(EnvRef) = .empty;
        if (try parseAcpPairs(a, json.get(sv, "env"), "env", label, &env)) |msg| return msg;
        s.command = command;
        s.args = args.items;
        s.env = env.items;
    } else if (std.mem.eql(u8, kind, "http")) {
        const url = json.str(sv, "url");
        if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return try std.fmt.allocPrint(a, "MCP server {s}: url must be an http(s) URL", .{label});
        if (std.ascii.startsWithIgnoreCase(url, "http://") and !isLoopbackUrl(url)) return try std.fmt.allocPrint(a, "MCP server {s}: remote MCP servers must use https (plain http is allowed for localhost only)", .{label});
        var headers: std.ArrayList(EnvRef) = .empty;
        if (try parseAcpPairs(a, json.get(sv, "headers"), "headers", label, &headers)) |msg| return msg;
        s.transport = .http;
        s.url = url;
        s.headers = headers.items;
    } else if (kind.len == 0) {
        return try std.fmt.allocPrint(a, "MCP server {s}: type is required (stdio or http)", .{label});
    } else {
        return try std.fmt.allocPrint(a, "MCP server {s}: transport \"{s}\" is not supported (stdio or http)", .{ label, kind });
    }
    return null;
}

/// ACP's [{"name", "value"}] env / headers as literal refs. Returns why
/// they were rejected.
fn parseAcpPairs(a: Allocator, v: ?json.Value, what: []const u8, label: []const u8, out: *std.ArrayList(EnvRef)) Allocator.Error!?[]const u8 {
    const list = v orelse return null;
    if (list == .null) return null;
    if (list != .array) return try std.fmt.allocPrint(a, "MCP server {s}: {s} must be an array of {{\"name\", \"value\"}}", .{ label, what });
    for (list.array.items) |e| {
        const name = json.str(e, "name");
        const value = json.get(e, "value") orelse .null;
        if (name.len == 0 or value != .string) return try std.fmt.allocPrint(a, "MCP server {s}: {s} entries need a name and a string value", .{ label, what });
        try out.append(a, .{ .name = name, .literal = value.string });
    }
    return null;
}

/// An ACP server name as an oi server name: bytes outside [A-Za-z0-9-]
/// become "-" ("web tools" -> "web-tools").
fn acpServerName(a: Allocator, label: []const u8) Allocator.Error![]const u8 {
    const name = try a.dupe(u8, label);
    for (name) |*ch| {
        if (!(std.ascii.isAlphanumeric(ch.*) or ch.* == '-')) ch.* = '-';
    }
    return name;
}

fn sameAcpServer(x: *const Server, y: *const Server) bool {
    return std.mem.eql(u8, x.name, y.name) and x.transport == y.transport and std.mem.eql(u8, x.command, y.command) and std.mem.eql(u8, x.url, y.url) and std.mem.eql(u8, x.cwd, y.cwd) and
        sameStrings(x.args, y.args) and sameRefs(x.env, y.env) and sameRefs(x.headers, y.headers);
}

fn sameStrings(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn sameRefs(x: []const EnvRef, y: []const EnvRef) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p.name, q.name) or !std.mem.eql(u8, p.literal, q.literal)) return false;
    return true;
}

fn dupeStrings(a: Allocator, xs: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, xs.len);
    for (xs, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

/// Copies literal refs (ACP servers have no env / keychain refs).
fn dupeRefs(a: Allocator, refs: []const EnvRef) Allocator.Error![]const EnvRef {
    const out = try a.alloc(EnvRef, refs.len);
    for (refs, out) |r, *o| o.* = .{ .name = try a.dupe(u8, r.name), .literal = try a.dupe(u8, r.literal) };
    return out;
}

/// "Bearer …" / "Basic …" values are credentials whatever the header name.
fn looksLikeAuthValue(v: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(v, "bearer ") or std.ascii.startsWithIgnoreCase(v, "basic ");
}

fn isLoopbackUrl(url: []const u8) bool {
    const o = oauth.origin(url);
    const host_start = (std.mem.find(u8, o, "://") orelse return false) + 3;
    var host = o[host_start..];
    if (std.mem.findScalar(u8, host, '@')) |i| host = host[i + 1 ..];
    if (host.len > 0 and host[0] == '[') {
        return std.mem.startsWith(u8, host, "[::1]");
    }
    if (std.mem.findScalar(u8, host, ':')) |i| host = host[0..i];
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    // 127.0.0.0/8 literals only: "127.example.com" is a public name
    const ip = Io.net.Ip4Address.parse(host, 0) catch return false;
    return ip.bytes[0] == 127;
}

/// How `oi mcp list` describes a server's credentials.
fn authStatus(s: *Server, k: *Kernel, a: Allocator) []const u8 {
    const refs = for (if (s.transport == .http) s.headers else s.env) |e| {
        if (e.literal.len == 0) break true;
    } else false;
    if (s.transport == .stdio) return if (refs) "env refs" else "none";
    if (oauth.load(a, k.io, s.name)) |t| {
        const now = oauth.nowS(k.io);
        if (!t.expired(now)) {
            if (t.expires_at == 0) return "oauth (logged in)";
            const left = t.expires_at - now;
            return std.fmt.allocPrint(a, "oauth (logged in, token expires in {d}m)", .{@divTrunc(left + 59, 60)}) catch "oauth (logged in)";
        }
        return if (t.refresh_token.len > 0) "oauth (expired; refreshed on next use)" else "oauth (expired; run oi mcp login)";
    }
    if (refs) return "headers";
    if (s.oauth.configured) return "oauth (not logged in)";
    return "none";
}

/// Computes the sandbox-wrapped argv once (main thread: it reads config).
fn prepare(s: *Server, k: *Kernel) Allocator.Error!void {
    if (s.transport != .stdio or s.argv.len > 0) return;
    const a = k.arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, s.command);
    try argv.appendSlice(a, s.args);
    // a server run in a session's cwd may write there, like that session's shell
    const extra: []const []const u8 = if (s.cwd.len > 0) &.{gate.canonicalPath(a, k.io, k.env, "/", s.cwd) catch s.cwd} else &.{};
    s.argv = try sandbox.wrap(k, a, k.base, argv.items, extra);
}

/// The directory a stdio server runs in and reports as its root.
fn workDir(s: *const Server, k: *const Kernel) []const u8 {
    return if (s.cwd.len > 0) s.cwd else k.cfg.cwd;
}

fn catalogKey(s: *const Server) []const u8 {
    return if (s.key.len > 0) s.key else s.name;
}

/// Stops an ACP server no session uses (worker).
fn retireJob(_: Allocator, w: Worker) Result {
    w.server.mu.lockUncancelable(w.k.io);
    defer w.server.mu.unlock(w.k.io);
    stop(w.server, w.k);
    return .success("");
}

fn retired(_: *Server, _: *Kernel, _: Result) void {}

/// "<prefix>:<name>:<digest>" over the definition and cwd: the catalog
/// key of an ACP or other-project server (no secret in it).
fn scopedKey(a: Allocator, prefix: []const u8, s: *const Server) Allocator.Error![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const parts = [_][]const u8{ @tagName(s.transport), s.command, s.url, s.cwd };
    for (parts) |x| {
        h.update(x);
        h.update("\x00");
    }
    for (s.args) |x| {
        h.update(x);
        h.update("\x00");
    }
    for ([_][]const EnvRef{ s.env, s.headers }) |refs| {
        h.update("\x01");
        for (refs) |r| {
            h.update(r.name);
            h.update("\x00");
            for ([_][]const u8{ r.literal, r.env, r.keychain, r.prefix }) |x| {
                h.update(x);
                h.update("\x00");
            }
        }
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ prefix, s.name, &std.fmt.bytesToHex(d[0..8].*, .lower) });
}

/// Moves credentials resolved by a worker into the kernel's redaction set
/// and flushes any protocol warnings as notices (main thread).
fn drainSecrets(s: *Server, k: *Kernel) void {
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    for (s.new_secrets.items) |sec| {
        k.secrets.add(k.arena.allocator(), k.io, sec.name, sec.value);
        k.gpa.free(sec.name);
        k.gpa.free(sec.value);
    }
    s.new_secrets.clearRetainingCapacity();
    for (s.warnings.items) |msg| {
        k.notice("", "{s}", .{msg});
        k.gpa.free(msg);
    }
    s.warnings.clearRetainingCapacity();
}

/// Drops the cached catalog of a server that announced a new tool list
/// (main thread).
fn applyListChanged(s: *Server, k: *Kernel) void {
    if (s.tools_changed.swap(false, .acq_rel)) k.store.catalogPut(catalogKey(s), &.{}) catch {};
}

/// Tracks a credential for redaction (worker; drained on the main thread).
fn trackSecret(s: *Server, k: *Kernel, name: []const u8, value: []const u8) void {
    if (value.len == 0) return;
    const n = k.gpa.dupe(u8, name) catch return;
    const v = k.gpa.dupe(u8, value) catch {
        k.gpa.free(n);
        return;
    };
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    s.new_secrets.append(k.gpa, .{ .name = n, .value = v }) catch {
        k.gpa.free(n);
        k.gpa.free(v);
    };
}

/// Records a warning on a worker to be emitted via `k.notice` on the main thread.
fn trackWarning(s: *Server, k: *Kernel, msg: []const u8) void {
    if (msg.len == 0) return;
    const copy = k.gpa.dupe(u8, msg) catch return;
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    s.warnings.append(k.gpa, copy) catch k.gpa.free(copy);
}

/// Computes a short hex digest of the server's active authorization context
/// (for `cacheScope: "private"` isolation). Caller holds `s.mu`.
fn updateAuthHash(s: *Server, k: *Kernel) []const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    if (s.tokens) |t| {
        h.update("oauth\x00");
        h.update(t.issuer);
        h.update("\x00");
        h.update(t.access_token);
        h.update("\x00");
    }
    for (s.http_headers) |hdr| {
        if (s.tokens != null and std.ascii.eqlIgnoreCase(hdr.name, "authorization")) continue;
        if (std.ascii.eqlIgnoreCase(hdr.name, "authorization") or secrets.isSecretName(hdr.name)) {
            h.update("hdr\x00");
            h.update(hdr.name);
            h.update("\x00");
            h.update(hdr.value);
            h.update("\x00");
        }
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    @memcpy(&s.auth_hash_buf, &hex);
    s.auth_hash_len = 16;
    return s.auth_hash_buf[0..16];
}

/// Copies the last recorded auth hash into `buf` (safe from any thread).
fn currentAuthHash(s: *Server, k: *Kernel, buf: *[16]u8) []const u8 {
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    const n: usize = s.auth_hash_len;
    @memcpy(buf[0..n], s.auth_hash_buf[0..n]);
    return buf[0..n];
}

/// Frees all per-server in-memory TTL caches (caller holds `s.mu`).
fn clearCaches(s: *Server, gpa: Allocator) void {
    if (s.resources_cache) |*e| {
        e.deinit(gpa);
        s.resources_cache = null;
    }
    if (s.prompts_cache) |*e| {
        e.deinit(gpa);
        s.prompts_cache = null;
    }
    var it = s.resource_read_cache.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        e.value_ptr.deinit(gpa);
    }
    s.resource_read_cache.deinit(gpa);
    s.resource_read_cache = .empty;
}

fn storeCacheEntry(gpa: Allocator, slot: *?CacheEntry, data: []const u8, ttl_ms: ?i64, scope: []const u8, now_ms: i64, auth_hash: []const u8) void {
    const ttl = ttl_ms orelse return;
    if (ttl <= 0) {
        if (slot.*) |*old| {
            old.deinit(gpa);
            slot.* = null;
        }
        return;
    }
    const copy = gpa.dupe(u8, data) catch return;
    if (slot.*) |*old| old.deinit(gpa);
    var entry: CacheEntry = .{
        .data = copy,
        .expires_ms = now_ms +| ttl,
        .private = std.mem.eql(u8, scope, "private"),
        .auth_hash = undefined,
        .auth_hash_len = @intCast(@min(auth_hash.len, 16)),
    };
    @memcpy(entry.auth_hash[0..entry.auth_hash_len], auth_hash[0..entry.auth_hash_len]);
    slot.* = entry;
}

const max_resource_cache_entries: usize = 64;
const max_resource_cache_bytes: usize = 16 * 1024 * 1024;
const max_resource_cache_entry_bytes: usize = 8 * 1024 * 1024;

fn storeResourceReadCache(s: *Server, gpa: Allocator, uri: []const u8, data: []const u8, ttl_ms: ?i64, scope: []const u8, now_ms: i64, auth_hash: []const u8) void {
    const ttl = ttl_ms orelse return;
    if (ttl <= 0) {
        if (s.resource_read_cache.fetchRemove(uri)) |kv| {
            gpa.free(kv.key);
            var v = kv.value;
            v.deinit(gpa);
        }
        return;
    }
    if (data.len > max_resource_cache_entry_bytes) return;
    // Evict expired entries first, then oldest/arbitrary entries until within budget.
    var total_bytes: usize = 0;
    {
        var it = s.resource_read_cache.iterator();
        while (it.next()) |kv| total_bytes += kv.value_ptr.data.len;
    }
    if (s.resource_read_cache.count() >= max_resource_cache_entries or total_bytes + data.len > max_resource_cache_bytes) {
        // First pass: drop expired entries.
        var to_drop: [64][]const u8 = undefined;
        var n_drop: usize = 0;
        var it = s.resource_read_cache.iterator();
        while (it.next()) |kv| {
            if (now_ms >= kv.value_ptr.expires_ms and n_drop < to_drop.len) {
                to_drop[n_drop] = kv.key_ptr.*;
                n_drop += 1;
            }
        }
        for (to_drop[0..n_drop]) |k_uri| {
            if (s.resource_read_cache.fetchRemove(k_uri)) |kv| {
                total_bytes -|= kv.value.data.len;
                gpa.free(kv.key);
                var v = kv.value;
                v.deinit(gpa);
            }
        }
        // Second pass: if still over budget, drop entries with earliest expiration.
        while (s.resource_read_cache.count() > 0 and (s.resource_read_cache.count() >= max_resource_cache_entries or total_bytes + data.len > max_resource_cache_bytes)) {
            var victim: ?[]const u8 = null;
            var earliest: i64 = std.math.maxInt(i64);
            var it2 = s.resource_read_cache.iterator();
            while (it2.next()) |kv| {
                if (kv.value_ptr.expires_ms < earliest) {
                    earliest = kv.value_ptr.expires_ms;
                    victim = kv.key_ptr.*;
                }
            }
            const key = victim orelse break;
            if (s.resource_read_cache.fetchRemove(key)) |kv| {
                total_bytes -|= kv.value.data.len;
                gpa.free(kv.key);
                var v = kv.value;
                v.deinit(gpa);
            } else break;
        }
    }
    const copy = gpa.dupe(u8, data) catch return;
    var entry: CacheEntry = .{
        .data = copy,
        .expires_ms = now_ms +| ttl,
        .private = std.mem.eql(u8, scope, "private"),
        .auth_hash = undefined,
        .auth_hash_len = @intCast(@min(auth_hash.len, 16)),
    };
    @memcpy(entry.auth_hash[0..entry.auth_hash_len], auth_hash[0..entry.auth_hash_len]);
    if (s.resource_read_cache.getPtr(uri)) |existing| {
        existing.deinit(gpa);
        existing.* = entry;
    } else {
        const key_copy = gpa.dupe(u8, uri) catch {
            entry.deinit(gpa);
            return;
        };
        s.resource_read_cache.put(gpa, key_copy, entry) catch {
            gpa.free(key_copy);
            entry.deinit(gpa);
        };
    }
}

/// Applies pending resource / prompt invalidation flags from notifications
/// (caller holds `s.mu`).
fn applyLocalInvalidations(s: *Server, gpa: Allocator) void {
    if (s.resources_changed.swap(false, .acq_rel)) {
        if (s.resources_cache) |*e| {
            e.deinit(gpa);
            s.resources_cache = null;
        }
        var it = s.resource_read_cache.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(gpa);
        }
        s.resource_read_cache.clearRetainingCapacity();
    }
    if (s.prompts_changed.swap(false, .acq_rel)) {
        if (s.prompts_cache) |*e| {
            e.deinit(gpa);
            s.prompts_cache = null;
        }
    }
}

const Resolved = union(enum) { ok: []const u8, err: []const u8 };

/// The value of an env / header ref (in `a`); a credential is tracked for
/// redaction.
fn resolveRef(s: *Server, k: *Kernel, a: Allocator, e: EnvRef) Resolved {
    if (e.literal.len > 0 or (e.env.len == 0 and e.keychain.len == 0)) return .{ .ok = e.literal };
    var value: []const u8 = "";
    if (e.env.len > 0) {
        value = util.getenv(k.env, e.env);
        if (value.len == 0) return .{ .err = std.fmt.allocPrint(a, "MCP server {s}: environment variable {s} is not set", .{ s.name, e.env }) catch "environment variable not set" };
    } else {
        value = secrets.keychainGet(a, k.io, e.keychain) orelse
            return .{ .err = std.fmt.allocPrint(a, "MCP server {s}: keychain item \"{s}\" not found (oi secret set {s})", .{ s.name, e.keychain, e.keychain }) catch "keychain item not found" };
    }
    // injected credentials are redacted from every tool output
    trackSecret(s, k, if (e.env.len > 0) e.env else e.name, value);
    if (e.prefix.len == 0) return .{ .ok = value };
    return .{ .ok = std.fmt.allocPrint(a, "{s}{s}", .{ e.prefix, value }) catch return .{ .err = "out of memory" } };
}

// ---- jobs ----------------------------------------------------------------------

/// What a worker job may use: kernel fields that are read-only after open
/// (io, gpa, env, child_env, cfg, http) and the server, under its mutex.
const Worker = struct {
    k: *Kernel,
    server: *Server,
};

const Batch = struct {
    remaining: usize = 0,
    errors: std.ArrayList(u8) = .empty,
    cont: Cont,
};

const CatalogJob = struct {
    server: *Server,
    batch: *Batch,

    fn run(a: Allocator, w: Worker) Result {
        const s = w.server;
        const io = w.k.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (ensureStarted(s, w.k, a)) |e| return .failure(e);
        if (s.caps_known and !s.caps.tools) return .success("{\"tools\":[]}");
        const listed = switch (listAll(s, w.k, a, "tools/list", "tools")) {
            .ok => |v| v,
            .err => |e| return .failure(e),
        };
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(a, "{\"tools\":[") catch return .failure("out of memory");
        var written: usize = 0;
        for (listed.items) |t| {
            const name = json.str(t, "name");
            const schema = json.get(t, "inputSchema") orelse .null;
            // MCP 2026-07-28 (SEP-2243): HTTP clients MUST reject tools with invalid `x-mcp-header` annotations.
            if (s.transport == .http) {
                switch (extractSchemaHeaders(a, schema) catch return .failure("out of memory")) {
                    .ok => {},
                    .invalid => |reason| {
                        const warn = std.fmt.allocPrint(a, "MCP server {s}: rejected tool \"{s}\": {s}", .{ s.name, name, reason }) catch "invalid x-mcp-header";
                        trackWarning(s, w.k, warn);
                        continue;
                    },
                }
            }
            if (written > 0) out.append(a, ',') catch return .failure("out of memory");
            out.print(a, "{{\"name\":{f},\"description\":{f},\"schema\":{f}}}", .{
                json.fmtString(name), json.fmtString(json.str(t, "description")), json.fmtValue(schema),
            }) catch return .failure("out of memory");
            written += 1;
        }
        out.append(a, ']') catch return .failure("out of memory");
        if (!listed.from_mrtr) {
            if (listed.ttl_ms) |ttl| out.print(a, ",\"ttl_ms\":{d}", .{ttl}) catch return .failure("out of memory");
            if (listed.cache_scope.len > 0) out.print(a, ",\"cache_scope\":{f}", .{json.fmtString(listed.cache_scope)}) catch return .failure("out of memory");
        }
        var ah_buf: [16]u8 = undefined;
        const ah = currentAuthHash(s, w.k, &ah_buf);
        if (ah.len > 0) out.print(a, ",\"auth_hash\":{f}", .{json.fmtString(ah)}) catch return .failure("out of memory");
        out.append(a, '}') catch return .failure("out of memory");
        return .success(out.items);
    }

    fn done(job: *CatalogJob, k: *Kernel, r: Result) void {
        const s = job.server;
        const batch = job.batch;
        k.gpa.destroy(job);
        drainSecrets(s, k);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (r.ok) {
            // the list just fetched is the current one
            _ = s.tools_changed.swap(false, .acq_rel);
            const v = json.parseOrNull(a, r.text) orelse json.emptyObject();
            const list = if (v == .array) v.array.items else json.arr(v, "tools");
            var rows: std.ArrayList(Store.CatalogRow) = .empty;
            for (list) |t| {
                const schema = json.stringify(a, json.get(t, "schema") orelse .null) catch "null";
                rows.append(a, .{ .server = s.name, .name = json.str(t, "name"), .description = json.str(t, "description"), .schema = schema }) catch break;
            }
            var meta: Store.CatalogMeta = .{
                .cache_scope = json.str(v, "cache_scope"),
                .auth_hash = json.str(v, "auth_hash"),
            };
            if (json.get(v, "ttl_ms") != null) {
                const ttl = @max(@as(i64, 0), json.int(v, "ttl_ms"));
                const now_ns = util.nowNs(k.io);
                // ttl == 0 -> immediately stale on next ensureCatalogs (expires_ns == now_ns > 0)
                meta.expires_ns = now_ns +| (ttl *| std.time.ns_per_ms);
            }
            k.store.catalogPutWithMeta(catalogKey(s), rows.items, meta) catch {};
        } else {
            if (batch.errors.items.len > 0) batch.errors.appendSlice(k.gpa, "; ") catch {};
            batch.errors.print(k.gpa, "{s}: {s}", .{ s.name, util.firstLine(r.text, 200) }) catch {};
        }
        batch.remaining -= 1;
        if (batch.remaining > 0) return;
        const cont = batch.cont;
        defer {
            batch.errors.deinit(k.gpa);
            k.gpa.destroy(batch);
        }
        if (batch.errors.items.len > 0) {
            const msg = std.fmt.allocPrint(a, "some MCP servers are unavailable ({s})", .{batch.errors.items}) catch "some MCP servers are unavailable";
            cont.run(k, .failure(msg));
        } else {
            cont.run(k, .success(""));
        }
    }
};

const OpKind = enum { call, read_resource, get_prompt };

const OpJob = struct {
    w: Worker,
    kind: OpKind,
    /// Tool / prompt name or resource URI, then JSON arguments (and optional
    /// cached tool inputSchema for `call`) in the op arena.
    args: []const []const u8,
};

/// One request to one server (tools/call, resources/read, prompts/get).
const Op = struct {
    server: *Server,
    cont: Cont,
    /// The request's strings, alive until the job reports.
    arena: std.heap.ArenaAllocator,

    fn run(a: Allocator, job: OpJob) Result {
        const s = job.w.server;
        const k = job.w.k;
        s.mu.lockUncancelable(k.io);
        defer s.mu.unlock(k.io);
        if (ensureStarted(s, k, a)) |e| return .failure(e);
        applyLocalInvalidations(s, k.gpa);
        const oom: Result = .failure("out of memory");
        switch (job.kind) {
            .call => {
                const tool_name = job.args[0];
                const args_json = job.args[1];
                const cached_schema = if (job.args.len > 2) job.args[2] else "";
                const args_val = json.parseOrNull(a, args_json) orelse json.emptyObject();
                const params = std.fmt.allocPrint(a, "{{\"name\":{f},\"arguments\":{s}}}", .{ json.fmtString(tool_name), args_json }) catch return oom;
                var extra_headers: []const mhttp.Header = &.{};
                if (s.transport == .http and s.era == .modern and cached_schema.len > 0) {
                    extra_headers = buildParamHeaders(a, cached_schema, args_val) catch return oom;
                }
                const res = switch (requestWithOpts(s, k, a, "tools/call", params, call_timeout_ms, .{
                    .mcp_name = tool_name,
                    .extra_headers = extra_headers,
                })) {
                    .ok => |v| v,
                    .err => |e| blk: {
                        // SEP-2243: on HeaderMismatch (-32020), refresh tools/list and retry once
                        // with updated `x-mcp-header` parameter headers.
                        if (s.transport == .http and s.era == .modern and e.is_rpc and e.code == err_header_mismatch) {
                            if (refreshToolSchema(s, k, a, tool_name)) |fresh_schema| {
                                s.tools_changed.store(true, .release);
                                const retry_headers = buildParamHeaders(a, fresh_schema, args_val) catch return oom;
                                switch (requestWithOpts(s, k, a, "tools/call", params, call_timeout_ms, .{
                                    .mcp_name = tool_name,
                                    .extra_headers = retry_headers,
                                })) {
                                    .ok => |v2| break :blk v2,
                                    .err => |e2| return .failure(e2.text),
                                }
                            }
                        }
                        return .failure(e.text);
                    },
                };
                return .{ .ok = !json.boolean(res, "isError"), .text = renderToolResult(a, res) catch return oom };
            },
            .read_resource => {
                if (s.caps_known and !s.caps.resources) return .failure(std.fmt.allocPrint(a, "MCP server {s} does not provide resources", .{s.name}) catch "no resources");
                const uri = job.args[0];
                const now_ms = util.monoMs(k.io);
                var ah_buf: [16]u8 = undefined;
                const ah = currentAuthHash(s, k, &ah_buf);
                if (s.resource_read_cache.getPtr(uri)) |cached| {
                    if (cached.matches(now_ms, ah)) return .success(a.dupe(u8, cached.data) catch return oom);
                }
                const params = std.fmt.allocPrint(a, "{{\"uri\":{f}}}", .{json.fmtString(uri)}) catch return oom;
                var from_mrtr = false;
                const res = switch (requestWithOpts(s, k, a, "resources/read", params, list_timeout_ms, .{
                    .mcp_name = uri,
                    .from_mrtr = &from_mrtr,
                })) {
                    .ok => |v| v,
                    .err => |e| return .failure(e.text),
                };
                const rendered = renderResourceContents(a, res) catch return oom;
                if (!from_mrtr) {
                    const ttl = parseTtlMs(res);
                    const scope = json.str(res, "cacheScope");
                    const fresh_ah = currentAuthHash(s, k, &ah_buf);
                    storeResourceReadCache(s, k.gpa, uri, rendered, ttl, scope, util.monoMs(k.io), fresh_ah);
                }
                return .success(rendered);
            },
            .get_prompt => {
                if (s.caps_known and !s.caps.prompts) return .failure(std.fmt.allocPrint(a, "MCP server {s} does not provide prompts", .{s.name}) catch "no prompts");
                const params = std.fmt.allocPrint(a, "{{\"name\":{f},\"arguments\":{s}}}", .{ json.fmtString(job.args[0]), job.args[1] }) catch return oom;
                const res = switch (requestWithOpts(s, k, a, "prompts/get", params, list_timeout_ms, .{
                    .mcp_name = job.args[0],
                })) {
                    .ok => |v| v,
                    .err => |e| return .failure(e.text),
                };
                return .success(renderPrompt(a, res) catch return oom);
            },
        }
    }

    fn done(op: *Op, k: *Kernel, r: Result) void {
        drainSecrets(op.server, k);
        applyListChanged(op.server, k);
        const cont = op.cont;
        op.arena.deinit();
        k.gpa.destroy(op);
        cont.run(k, r);
    }
};

/// Fetches fresh `tools/list` on a worker and returns the raw JSON schema of `tool_name`.
fn refreshToolSchema(s: *Server, k: *Kernel, a: Allocator, tool_name: []const u8) ?[]const u8 {
    const listed = switch (listAll(s, k, a, "tools/list", "tools")) {
        .ok => |v| v,
        .err => return null,
    };
    for (listed.items) |t| {
        if (!std.mem.eql(u8, json.str(t, "name"), tool_name)) continue;
        const schema = json.get(t, "inputSchema") orelse return null;
        if (s.transport == .http) {
            switch (extractSchemaHeaders(a, schema) catch return null) {
                .ok => {},
                .invalid => return null,
            }
        }
        return json.stringify(a, schema) catch null;
    }
    return null;
}

/// Starts an Op on a worker (main thread); `args` are copied.
fn startOp(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, kind: OpKind, cont: Cont, args: []const []const u8) void {
    const s = sup.serverFor(server_name, who) orelse {
        var buf: [256]u8 = undefined;
        return k.complete(cont, .failure(std.fmt.bufPrint(&buf, "unknown MCP server \"{s}\"", .{server_name}) catch "unknown MCP server"));
    };
    prepare(s, k) catch return k.complete(cont, .failure("out of memory"));
    const op = k.gpa.create(Op) catch return k.complete(cont, .failure("out of memory"));
    op.* = .{ .server = s, .cont = cont, .arena = .init(k.gpa) };
    const a = op.arena.allocator();
    const owned = a.alloc([]const u8, args.len) catch {
        op.arena.deinit();
        k.gpa.destroy(op);
        return k.complete(cont, .failure("out of memory"));
    };
    for (args, owned) |x, *o| o.* = a.dupe(u8, x) catch "";
    k.spawn(.init(op, Op.done), Op.run, OpJob{ .w = .{ .k = k, .server = s }, .kind = kind, .args = owned });
}

const ListKind = enum {
    resources,
    prompts,

    fn method(l: ListKind) []const u8 {
        return switch (l) {
            .resources => "resources/list",
            .prompts => "prompts/list",
        };
    }
};

/// A list request across servers; continuations merge the rows.
const Fan = struct {
    kind: ListKind,
    /// One named server: its failure fails the whole request.
    strict: bool,
    remaining: usize = 0,
    rows: std.ArrayList(u8) = .empty,
    errors: std.ArrayList(u8) = .empty,
    cont: Cont,
};

const FanJob = struct {
    w: Worker,
    kind: ListKind,
    strict: bool,
};

const FanItem = struct {
    fan: *Fan,
    server: *Server,

    fn run(a: Allocator, job: FanJob) Result {
        const s = job.w.server;
        const k = job.w.k;
        s.mu.lockUncancelable(k.io);
        defer s.mu.unlock(k.io);
        if (ensureStarted(s, k, a)) |e| return .failure(e);
        applyLocalInvalidations(s, k.gpa);
        const has = switch (job.kind) {
            .resources => s.caps.resources,
            .prompts => s.caps.prompts,
        };
        if (!has) {
            if (!job.strict) return .success("");
            return .failure(std.fmt.allocPrint(a, "MCP server {s} does not provide {s}", .{ s.name, @tagName(job.kind) }) catch "not supported");
        }
        const slot: *?CacheEntry = switch (job.kind) {
            .resources => &s.resources_cache,
            .prompts => &s.prompts_cache,
        };
        const now_ms = util.monoMs(k.io);
        var ah_buf: [16]u8 = undefined;
        const ah = currentAuthHash(s, k, &ah_buf);
        if (slot.*) |*cached| {
            if (cached.matches(now_ms, ah)) return .success(a.dupe(u8, cached.data) catch return .failure("out of memory"));
        }
        const listed = switch (listAll(s, k, a, job.kind.method(), @tagName(job.kind))) {
            .ok => |v| v,
            .err => |e| return .failure(e),
        };
        var out: std.ArrayList(u8) = .empty;
        const oom: Result = .failure("out of memory");
        for (listed.items, 0..) |x, i| {
            if (i > 0) out.append(a, ',') catch return oom;
            switch (job.kind) {
                .resources => out.print(a, "{{\"server\":{f},\"uri\":{f},\"name\":{f},\"description\":{f},\"mimeType\":{f}}}", .{
                    json.fmtString(s.name),                     json.fmtString(json.str(x, "uri")),      json.fmtString(json.str(x, "name")),
                    json.fmtString(json.str(x, "description")), json.fmtString(json.str(x, "mimeType")),
                }) catch return oom,
                .prompts => {
                    out.print(a, "{{\"server\":{f},\"name\":{f},\"description\":{f},\"arguments\":[", .{
                        json.fmtString(s.name), json.fmtString(json.str(x, "name")), json.fmtString(json.str(x, "description")),
                    }) catch return oom;
                    for (json.arr(x, "arguments"), 0..) |arg, j| {
                        out.print(a, "{s}{{\"name\":{f},\"description\":{f},\"required\":{}}}", .{
                            if (j > 0) "," else "", json.fmtString(json.str(arg, "name")), json.fmtString(json.str(arg, "description")), json.boolean(arg, "required"),
                        }) catch return oom;
                    }
                    out.appendSlice(a, "]}") catch return oom;
                },
            }
        }
        if (!listed.from_mrtr) {
            const fresh_ah = currentAuthHash(s, k, &ah_buf);
            storeCacheEntry(k.gpa, slot, out.items, listed.ttl_ms, listed.cache_scope, util.monoMs(k.io), fresh_ah);
        }
        return .success(out.items);
    }

    fn done(item: *FanItem, k: *Kernel, r: Result) void {
        const fan = item.fan;
        const s = item.server;
        k.gpa.destroy(item);
        drainSecrets(s, k);
        applyListChanged(s, k);
        if (r.ok) {
            if (r.text.len > 0) {
                if (fan.rows.items.len > 0) fan.rows.append(k.gpa, ',') catch {};
                fan.rows.appendSlice(k.gpa, r.text) catch {};
            }
        } else {
            if (fan.errors.items.len > 0) fan.errors.appendSlice(k.gpa, "; ") catch {};
            if (fan.strict) {
                fan.errors.appendSlice(k.gpa, r.text) catch {};
            } else {
                fan.errors.print(k.gpa, "{s}: {s}", .{ s.name, util.firstLine(r.text, 200) }) catch {};
            }
        }
        fan.remaining -= 1;
        if (fan.remaining == 0) finishFan(fan, k);
    }
};

fn finishFan(fan: *Fan, k: *Kernel) void {
    const cont = fan.cont;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    defer {
        fan.rows.deinit(k.gpa);
        fan.errors.deinit(k.gpa);
        k.gpa.destroy(fan);
    }
    if (fan.strict and fan.errors.items.len > 0) return cont.run(k, .failure(fan.errors.items));
    const text = std.fmt.allocPrint(scratch.allocator(), "{{\"{s}\":[{s}],\"errors\":{f}}}", .{ @tagName(fan.kind), fan.rows.items, json.fmtString(fan.errors.items) }) catch
        return cont.run(k, .failure("out of memory"));
    cont.run(k, .success(text));
}

fn fanOut(sup: *Supervisor, k: *Kernel, server_name: []const u8, who: Who, kind: ListKind, cont: Cont) void {
    const fan = k.gpa.create(Fan) catch return k.complete(cont, .failure("out of memory"));
    fan.* = .{ .kind = kind, .strict = server_name.len > 0, .cont = cont };
    for (sup.servers.items) |s| {
        if (!sup.visible(s, who)) continue;
        if (fan.strict and !std.mem.eql(u8, s.name, server_name)) continue;
        if (!fan.strict) {
            // a server known to lack the capability is not worth a job
            s.secrets_mu.lockUncancelable(k.io);
            const skip = s.caps_known and !(switch (kind) {
                .resources => s.caps.resources,
                .prompts => s.caps.prompts,
            });
            s.secrets_mu.unlock(k.io);
            if (skip) continue;
        }
        prepare(s, k) catch continue;
        const item = k.gpa.create(FanItem) catch continue;
        item.* = .{ .fan = fan, .server = s };
        fan.remaining += 1;
        k.spawn(.init(item, FanItem.done), FanItem.run, FanJob{ .w = .{ .k = k, .server = s }, .kind = kind, .strict = fan.strict });
    }
    if (fan.remaining == 0) {
        if (fan.strict) {
            k.gpa.destroy(fan);
            var buf: [256]u8 = undefined;
            return k.complete(cont, .failure(std.fmt.bufPrint(&buf, "unknown MCP server \"{s}\"", .{server_name}) catch "unknown MCP server"));
        }
        // settle through the queue like every other path
        k.complete(.init(fan, struct {
            fn run(f: *Fan, kk: *Kernel, _: Result) void {
                finishFan(f, kk);
            }
        }.run), .success(""));
    }
}

const ListResult = struct {
    items: []const json.Value,
    /// Minimum `ttlMs` across fetched pages (null if the server omitted `ttlMs`).
    ttl_ms: ?i64 = null,
    cache_scope: []const u8 = "",
    from_mrtr: bool = false,
};

const Listed = union(enum) { ok: ListResult, err: []const u8 };

/// Reads a cacheable result's `ttlMs` field (null when absent; negative
/// clamped to 0 per MCP 2026-07-28 caching spec).
fn parseTtlMs(res: json.Value) ?i64 {
    const v = json.get(res, "ttlMs") orelse return null;
    const n: i64 = switch (v) {
        .integer => |x| x,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(std.math.clamp(f, -9e18, 9e18)) else return 0,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return 0,
        else => return null,
    };
    return @max(@as(i64, 0), n);
}

/// Follows `nextCursor` (up to 20 pages) and concatenates `key` arrays.
fn listAll(s: *Server, k: *Kernel, a: Allocator, method: []const u8, key: []const u8) Listed {
    var out: std.ArrayList(json.Value) = .empty;
    var cursor: []const u8 = "";
    var min_ttl: ?i64 = null;
    var cache_scope: []const u8 = "";
    var any_mrtr = false;
    var page: usize = 0;
    while (page < 20) : (page += 1) {
        const params = if (cursor.len == 0) "{}" else std.fmt.allocPrint(a, "{{\"cursor\":{f}}}", .{json.fmtString(cursor)}) catch return .{ .err = "out of memory" };
        var page_mrtr = false;
        const res = switch (requestWithOpts(s, k, a, method, params, list_timeout_ms, .{ .from_mrtr = &page_mrtr })) {
            .ok => |v| v,
            .err => |e| return .{ .err = e.text },
        };
        if (page_mrtr) any_mrtr = true;
        if (parseTtlMs(res)) |ttl| {
            min_ttl = if (min_ttl) |cur| @min(cur, ttl) else ttl;
        }
        const sc = json.str(res, "cacheScope");
        if (sc.len > 0 and cache_scope.len == 0) cache_scope = sc;
        out.appendSlice(a, json.arr(res, key)) catch return .{ .err = "out of memory" };
        cursor = json.str(res, "nextCursor");
        if (cursor.len == 0) break;
    }
    return .{ .ok = .{
        .items = out.items,
        .ttl_ms = min_ttl,
        .cache_scope = cache_scope,
        .from_mrtr = any_mrtr,
    } };
}

// ---- content rendering -----------------------------------------------------------

const image_types = [_][]const u8{ "image/png", "image/jpeg", "image/gif", "image/webp" };

fn isImageType(mime: []const u8) bool {
    for (image_types) |t| if (std.ascii.eqlIgnoreCase(mime, t)) return true;
    return false;
}

/// Text and images collected from content blocks.
const Rendered = struct {
    text: std.ArrayList(u8) = .empty,
    /// JSON objects, comma-separated.
    images: std.ArrayList(u8) = .empty,

    fn line(r: *Rendered, a: Allocator) Allocator.Error!*std.ArrayList(u8) {
        if (r.text.items.len > 0) try r.text.append(a, '\n');
        return &r.text;
    }

    fn image(r: *Rendered, a: Allocator, mime: []const u8, data: []const u8) Allocator.Error!void {
        if (r.images.items.len > 0) try r.images.append(a, ',');
        const lower = try std.ascii.allocLowerString(a, mime);
        try r.images.print(a, "{{\"media_type\":{f},\"data\":{f}}}", .{ json.fmtString(lower), json.fmtString(data) });
    }

    /// Renders one content block (tool result, prompt message).
    fn block(r: *Rendered, a: Allocator, blk: json.Value) Allocator.Error!void {
        const t = json.str(blk, "type");
        const eql = std.mem.eql;
        if (eql(u8, t, "text")) {
            try (try r.line(a)).appendSlice(a, json.str(blk, "text"));
        } else if (eql(u8, t, "image")) {
            const mime = json.str(blk, "mimeType");
            const data = json.str(blk, "data");
            if (isImageType(mime) and data.len > 0) {
                try r.image(a, mime, data);
            } else try (try r.line(a)).print(a, "[image: {s}]", .{mime});
        } else if (eql(u8, t, "audio")) {
            try (try r.line(a)).print(a, "[audio: {s}]", .{json.str(blk, "mimeType")});
        } else if (eql(u8, t, "resource")) {
            try r.resource(a, json.get(blk, "resource") orelse .null, false);
        } else if (eql(u8, t, "resource_link")) {
            const name = json.str(blk, "name");
            const b = try r.line(a);
            try b.appendSlice(a, json.str(blk, "uri"));
            if (name.len > 0) try b.print(a, " ({s})", .{name});
        } else {
            try (try r.line(a)).appendSlice(a, try json.stringify(a, blk));
        }
    }

    /// Renders embedded resource contents ({uri, mimeType, text | blob}).
    fn resource(r: *Rendered, a: Allocator, res: json.Value, header: bool) Allocator.Error!void {
        const uri = json.str(res, "uri");
        const mime = json.str(res, "mimeType");
        if (header) try (try r.line(a)).print(a, "--- {s}", .{uri});
        if (json.get(res, "text")) |tv| if (tv == .string) {
            try (try r.line(a)).appendSlice(a, tv.string);
            return;
        };
        const blob = json.str(res, "blob");
        if (blob.len > 0 and isImageType(mime)) return r.image(a, mime, blob);
        const n = std.base64.standard.Decoder.calcSizeForSlice(blob) catch blob.len / 4 * 3;
        try (try r.line(a)).print(a, "[resource {s}: {s}, {d} bytes]", .{ uri, if (mime.len > 0) mime else "application/octet-stream", n });
    }

    /// {"content": text, "images": [...]} (images omitted when none).
    fn envelope(r: *const Rendered, a: Allocator) Allocator.Error![]const u8 {
        if (r.images.items.len == 0) return std.fmt.allocPrint(a, "{{\"content\":{f}}}", .{json.fmtString(r.text.items)});
        return std.fmt.allocPrint(a, "{{\"content\":{f},\"images\":[{s}]}}", .{ json.fmtString(r.text.items), r.images.items });
    }
};

/// A tools/call result as the envelope.
fn renderToolResult(a: Allocator, res: json.Value) Allocator.Error![]const u8 {
    var r: Rendered = .{};
    for (json.arr(res, "content")) |blk| try r.block(a, blk);
    if (r.text.items.len == 0 and r.images.items.len == 0) {
        if (json.get(res, "structuredContent")) |sc| try r.text.appendSlice(a, try json.stringify(a, sc));
    }
    return r.envelope(a);
}

/// A resources/read result as the envelope.
fn renderResourceContents(a: Allocator, res: json.Value) Allocator.Error![]const u8 {
    var r: Rendered = .{};
    const contents = json.arr(res, "contents");
    for (contents) |c| try r.resource(a, c, contents.len > 1);
    return r.envelope(a);
}

/// A prompts/get result: {"messages": [{"role", "text"}], "images": [...]}.
fn renderPrompt(a: Allocator, res: json.Value) Allocator.Error![]const u8 {
    // one Rendered collects every message's images; text is per message
    var r: Rendered = .{};
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "{\"messages\":[");
    for (json.arr(res, "messages"), 0..) |m, i| {
        r.text.clearRetainingCapacity();
        const content = json.get(m, "content") orelse .null;
        if (content == .array) {
            for (content.array.items) |blk| try r.block(a, blk);
        } else try r.block(a, content);
        const role = if (std.mem.eql(u8, json.str(m, "role"), "assistant")) "assistant" else "user";
        try b.print(a, "{s}{{\"role\":\"{s}\",\"text\":{f}}}", .{ if (i > 0) "," else "", role, json.fmtString(r.text.items) });
    }
    try b.print(a, "],\"images\":[{s}]}}", .{r.images.items});
    return b.items;
}

// ---- header encoding & x-mcp-header (MCP 2026-07-28, SEP-2243) -----------------

/// RFC 9110 §5.1 HTTP token character (`tchar`).
fn isTchar(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// Non-empty HTTP field-name token (`1*tchar`).
pub fn isValidHeaderToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!isTchar(c)) return false;
    return true;
}

/// True when `s` cannot be sent as a plain ASCII HTTP header value per MCP
/// 2026-07-28 Value Encoding (non-ASCII, control chars, leading/trailing
/// whitespace, or matching the `=?base64?...?=` sentinel).
pub fn needsBase64HeaderEncoding(s: []const u8) bool {
    if (s.len > 0 and (s[0] == ' ' or s[0] == '\t' or s[s.len - 1] == ' ' or s[s.len - 1] == '\t')) return true;
    for (s) |c| {
        if (!(c == '\t' or (c >= 0x20 and c <= 0x7E))) return true;
    }
    if (std.mem.startsWith(u8, s, "=?base64?") and std.mem.endsWith(u8, s, "?=")) return true;
    return false;
}

/// Encodes an `Mcp-Name` or `Mcp-Param-*` header value per MCP 2026-07-28.
pub fn encodeHeaderValue(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (!needsBase64HeaderEncoding(raw)) return raw;
    const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    const b64 = std.base64.standard.Encoder.encode(enc, raw);
    return std.fmt.allocPrint(a, "=?base64?{s}?=", .{b64});
}

pub const ParamKind = enum { string, integer, boolean };

pub const ParamHeader = struct {
    /// Exact chain of `properties` keys from schema root.
    path: []const []const u8,
    /// Suffix `Name` for `Mcp-Param-{Name}`.
    header_name: []const u8,
    kind: ParamKind,
};

pub const SchemaHeadersResult = union(enum) {
    ok: []const ParamHeader,
    invalid: []const u8,
};

/// Validates all `x-mcp-header` annotations anywhere in `schema` and returns
/// the statically reachable parameter-to-header mappings (SEP-2243).
pub fn extractSchemaHeaders(a: Allocator, schema: json.Value) Allocator.Error!SchemaHeadersResult {
    var out: std.ArrayList(ParamHeader) = .empty;
    var seen_lower: std.ArrayList([]const u8) = .empty;
    var path: std.ArrayList([]const u8) = .empty;
    if (try walkSchemaHeaders(a, schema, true, &path, &out, &seen_lower)) |reason| {
        return .{ .invalid = reason };
    }
    return .{ .ok = out.items };
}

fn walkSchemaHeaders(
    a: Allocator,
    node: json.Value,
    reachable: bool,
    path: *std.ArrayList([]const u8),
    out: *std.ArrayList(ParamHeader),
    seen_lower: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    switch (node) {
        .array => |arr| {
            for (arr.items) |item| {
                if (try walkSchemaHeaders(a, item, false, path, out, seen_lower)) |r| return r;
            }
            return null;
        },
        .object => |obj| {
            const has_ref = obj.get("$ref") != null;
            if (obj.get("x-mcp-header")) |hv| {
                if (!reachable or path.items.len == 0) {
                    return "x-mcp-header must be on a property statically reachable via properties";
                }
                if (has_ref) return "x-mcp-header cannot be applied to a $ref property";
                const hname = json.asStr(hv) orelse return "x-mcp-header must be a string";
                if (!isValidHeaderToken(hname)) return "x-mcp-header must be a non-empty RFC 9110 HTTP token";
                const tv = obj.get("type") orelse return "x-mcp-header requires a primitive type (string, integer, boolean)";
                const tstr = json.asStr(tv) orelse return "x-mcp-header only applies to string, integer, or boolean parameters";
                const kind: ParamKind = if (std.mem.eql(u8, tstr, "string"))
                    .string
                else if (std.mem.eql(u8, tstr, "integer"))
                    .integer
                else if (std.mem.eql(u8, tstr, "boolean"))
                    .boolean
                else
                    return "x-mcp-header only applies to string, integer, or boolean parameters";
                const lower = try std.ascii.allocLowerString(a, hname);
                for (seen_lower.items) |prev| {
                    if (std.mem.eql(u8, prev, lower)) return "duplicate x-mcp-header name (case-insensitive)";
                }
                try seen_lower.append(a, lower);
                try out.append(a, .{
                    .path = try a.dupe([]const u8, path.items),
                    .header_name = hname,
                    .kind = kind,
                });
            }
            var it = obj.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                const v = e.value_ptr.*;
                if (std.mem.eql(u8, k, "x-mcp-header")) continue;
                if (reachable and !has_ref and std.mem.eql(u8, k, "properties") and v == .object) {
                    var pit = v.object.iterator();
                    while (pit.next()) |pe| {
                        try path.append(a, pe.key_ptr.*);
                        defer _ = path.pop();
                        if (try walkSchemaHeaders(a, pe.value_ptr.*, true, path, out, seen_lower)) |r| return r;
                    }
                } else {
                    if (try walkSchemaHeaders(a, v, false, path, out, seen_lower)) |r| return r;
                }
            }
            return null;
        },
        else => return null,
    }
}

const max_safe_js_int: i64 = 9_007_199_254_740_991; // 2^53 - 1

/// Extracts `Mcp-Param-*` headers from `args` according to `x-mcp-header`
/// annotations in `schema_text`.
pub fn buildParamHeaders(a: Allocator, schema_text: []const u8, args: json.Value) Allocator.Error![]const mhttp.Header {
    const schema = json.parseOrNull(a, schema_text) orelse return &.{};
    const mappings = switch (try extractSchemaHeaders(a, schema)) {
        .ok => |m| m,
        .invalid => return &.{},
    };
    if (mappings.len == 0) return &.{};
    var out: std.ArrayList(mhttp.Header) = .empty;
    for (mappings) |ph| {
        var cur = args;
        for (ph.path) |seg| {
            cur = json.get(cur, seg) orelse {
                cur = .null;
                break;
            };
        }
        if (cur == .null) continue;
        const raw: []const u8 = switch (ph.kind) {
            .string => switch (cur) {
                .string => |s| s,
                else => continue,
            },
            .integer => switch (cur) {
                .integer => |n| blk: {
                    if (n < -max_safe_js_int or n > max_safe_js_int) continue;
                    break :blk try std.fmt.allocPrint(a, "{d}", .{n});
                },
                .float => |f| blk: {
                    if (!std.math.isFinite(f) or @trunc(f) != f) continue;
                    if (f < -@as(f64, @floatFromInt(max_safe_js_int)) or f > @as(f64, @floatFromInt(max_safe_js_int))) continue;
                    break :blk try std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(f))});
                },
                else => continue,
            },
            .boolean => switch (cur) {
                .bool => |b| if (b) "true" else "false",
                else => continue,
            },
        };
        const encoded = try encodeHeaderValue(a, raw);
        const hname = try std.fmt.allocPrint(a, "Mcp-Param-{s}", .{ph.header_name});
        try out.append(a, .{ .name = hname, .value = encoded });
    }
    return out.items;
}

// ---- connection lifecycle (worker thread, server mutex held) --------------------

fn pickModernVersion(supported: []const json.Value) ?[]const u8 {
    for (modern_versions) |want| {
        for (supported) |x| {
            if (std.mem.eql(u8, json.asStr(x) orelse "", want)) return want;
        }
    }
    return null;
}

fn pickLegacyVersion(supported: []const json.Value) ?[]const u8 {
    for (legacy_versions) |want| {
        for (supported) |x| {
            if (std.mem.eql(u8, json.asStr(x) orelse "", want)) return want;
        }
    }
    return null;
}

fn canonicalLegacyVersion(ver: []const u8) ?[]const u8 {
    for (legacy_versions) |v| if (std.mem.eql(u8, v, ver)) return v;
    return null;
}

/// Starts or connects to the server, negotiating modern (`2026-07-28` via
/// `server/discover`) or falling back to legacy (`initialize`).
/// Returns an error message (in `a`) or null.
fn ensureStarted(s: *Server, k: *Kernel, a: Allocator) ?[]const u8 {
    return switch (s.transport) {
        .stdio => startStdio(s, k, a),
        .http => startHttp(s, k, a),
    };
}

fn initParams(a: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"roots\":{{\"listChanged\":false}}}},\"clientInfo\":{{\"name\":\"oi\",\"version\":{f}}}}}", .{ legacy_init_version, json.fmtString(oi_version) });
}

/// Builds the per-request `_meta` JSON object required on all MCP 2026-07-28 requests.
fn modernMetaJson(a: Allocator, version: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        a,
        "{{\"io.modelcontextprotocol/protocolVersion\":{f},\"io.modelcontextprotocol/clientInfo\":{{\"name\":\"oi\",\"version\":{f}}},\"io.modelcontextprotocol/clientCapabilities\":{{\"roots\":{{}},\"extensions\":{{\"io.modelcontextprotocol/tasks\":{{}}}}}}}}",
        .{ json.fmtString(version), json.fmtString(oi_version) },
    );
}

/// Injects `_meta` into a JSON object params string (e.g. `"{}"` or `"{\"name\":\"x\"}"`).
fn injectModernMeta(a: Allocator, params: []const u8, version: []const u8) Allocator.Error![]const u8 {
    const meta = try modernMetaJson(a, version);
    const trimmed = util.trimSpace(params);
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return std.fmt.allocPrint(a, "{{\"_meta\":{s}}}", .{meta});
    }
    const inner = util.trimSpace(trimmed[1 .. trimmed.len - 1]);
    if (inner.len == 0) return std.fmt.allocPrint(a, "{{\"_meta\":{s}}}", .{meta});
    return std.fmt.allocPrint(a, "{{\"_meta\":{s},{s}}}", .{ meta, inner });
}

/// Records `io.modelcontextprotocol/serverInfo` from a modern response `_meta`.
fn recordServerInfoMeta(s: *Server, k: *Kernel, res: json.Value) void {
    const meta = json.get(res, "_meta") orelse return;
    const si = json.get(meta, "io.modelcontextprotocol/serverInfo") orelse return;
    var tmp: std.heap.ArenaAllocator = .init(k.gpa);
    defer tmp.deinit();
    const text = json.stringify(tmp.allocator(), si) catch return;
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    s.server_info.clearRetainingCapacity();
    s.server_info.appendSlice(k.gpa, text) catch {};
}

/// Records capabilities, serverInfo and instructions from a `server/discover`
/// or `initialize` result.
fn recordInit(s: *Server, k: *Kernel, res: json.Value) void {
    const caps = json.get(res, "capabilities") orelse json.emptyObject();
    const tools_v = json.get(caps, "tools");
    const res_v = json.get(caps, "resources");
    const prompts_v = json.get(caps, "prompts");
    const exts_v = json.get(caps, "extensions");
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    s.caps = .{
        .tools = tools_v != null,
        .resources = res_v != null,
        .prompts = prompts_v != null,
        .tools_list_changed = if (tools_v) |v| json.boolean(v, "listChanged") else false,
        .resources_list_changed = if (res_v) |v| json.boolean(v, "listChanged") else false,
        .prompts_list_changed = if (prompts_v) |v| json.boolean(v, "listChanged") else false,
        .tasks = if (exts_v) |v| json.get(v, "io.modelcontextprotocol/tasks") != null else false,
    };
    // servers that advertise nothing still get asked for tools, as before
    if (json.get(res, "capabilities") == null) s.caps.tools = true;
    s.caps_known = true;
    s.instructions.clearRetainingCapacity();
    s.instructions.appendSlice(k.gpa, json.str(res, "instructions")) catch {};
    // Modern `server/discover` carries serverInfo in `_meta["io.modelcontextprotocol/serverInfo"]`;
    // legacy `initialize` carries top-level `serverInfo`.
    const si = (if (json.get(res, "_meta")) |m| json.get(m, "io.modelcontextprotocol/serverInfo") else null) orelse json.get(res, "serverInfo");
    if (si) |info| {
        s.server_info.clearRetainingCapacity();
        var tmp: std.heap.ArenaAllocator = .init(k.gpa);
        defer tmp.deinit();
        s.server_info.appendSlice(k.gpa, json.stringify(tmp.allocator(), info) catch "") catch {};
    }
    if (parseTtlMs(res)) |ttl| {
        s.discover_expires_ms = if (ttl > 0) util.monoMs(k.io) +| ttl else 0;
    } else {
        s.discover_expires_ms = 0;
    }
}

fn spawnStdioChild(s: *Server, k: *Kernel, a: Allocator) ?[]const u8 {
    const io = k.io;
    var env = k.child_env.clone(a) catch return "out of memory";
    for (s.env) |e| {
        const value = switch (resolveRef(s, k, a, e)) {
            .ok => |v| v,
            .err => |msg| return msg,
        };
        env.put(e.name, value) catch return "out of memory";
    }
    const child = std.process.spawn(io, .{
        .argv = s.argv,
        .cwd = .{ .path = workDir(s, k) },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |e| return std.fmt.allocPrint(a, "cannot start MCP server {s} ({s}): {s}", .{ s.name, s.command, @errorName(e) }) catch "cannot start MCP server";
    s.child = child;
    s.buf.clearRetainingCapacity();
    s.stdio_sub_id = 0;
    return null;
}

fn startStdio(s: *Server, k: *Kernel, a: Allocator) ?[]const u8 {
    if (s.child != null) {
        // Refresh cached `server/discover` when its explicit TTL has elapsed.
        if (s.era == .modern and s.discover_expires_ms > 0 and util.monoMs(k.io) >= s.discover_expires_ms) {
            switch (requestWithOpts(s, k, a, "server/discover", "{}", discover_probe_timeout_ms, .{ .allow_mrtr = false })) {
                .ok => |res| recordInit(s, k, res),
                .err => {}, // serve stale discovery info on transient failure
            }
        }
        return null;
    }
    if (spawnStdioChild(s, k, a)) |e| return e;

    // Dual-era stdio probe (MCP 2026-07-28): send `server/discover` first.
    s.era = .unknown;
    s.protocol = "";
    var probe_ver: []const u8 = protocol_version;
    var fallback_legacy = false;
    var attempts: usize = 0;
    while (attempts < 2) : (attempts += 1) {
        switch (requestWithOpts(s, k, a, "server/discover", "{}", discover_probe_timeout_ms, .{
            .force_modern = true,
            .version_override = probe_ver,
            .allow_mrtr = false,
        })) {
            .ok => |res| {
                const supported = json.arr(res, "supportedVersions");
                if (supported.len == 0) {
                    // Legacy server that replied `{}` to an unknown method
                    fallback_legacy = true;
                    break;
                }
                if (pickModernVersion(supported)) |v| {
                    s.era = .modern;
                    s.protocol = v;
                    recordInit(s, k, res);
                    startStdioSubscription(s, k, a);
                    return null;
                }
                if (pickLegacyVersion(supported) != null) {
                    fallback_legacy = true;
                    break;
                }
                stop(s, k);
                return std.fmt.allocPrint(a, "MCP server {s} does not support a compatible protocol version", .{s.name}) catch "unsupported protocol version";
            },
            .err => |e| {
                if (e.is_rpc and e.code == err_unsupported_version) {
                    const supported = json.arr(e.data, "supported");
                    if (pickModernVersion(supported)) |v| {
                        probe_ver = v;
                        continue;
                    }
                    if (pickLegacyVersion(supported) != null) {
                        fallback_legacy = true;
                        break;
                    }
                    stop(s, k);
                    return std.fmt.allocPrint(a, "MCP server {s} does not support a compatible protocol version ({s})", .{ s.name, e.text }) catch "unsupported protocol version";
                }
                // Any other error or timeout: legacy server -> fall back to `initialize`.
                fallback_legacy = true;
                break;
            },
        }
    }

    if (!fallback_legacy) {
        stop(s, k);
        return std.fmt.allocPrint(a, "MCP server {s} failed protocol version negotiation", .{s.name}) catch "version negotiation failed";
    }

    // If the child exited during the probe, spawn a fresh one for `initialize`.
    if (s.child == null) {
        if (spawnStdioChild(s, k, a)) |e| return e;
    }
    s.era = .legacy;
    const init = initParams(a) catch return "out of memory";
    switch (requestWithOpts(s, k, a, "initialize", init, init_timeout_ms, .{ .allow_mrtr = false })) {
        .ok => |res| {
            s.protocol = canonicalLegacyVersion(json.str(res, "protocolVersion")) orelse legacy_init_version;
            recordInit(s, k, res);
        },
        .err => |e| {
            stop(s, k);
            return std.fmt.allocPrint(a, "MCP server {s} failed to initialize: {s}", .{ s.name, e.text }) catch "MCP server failed to initialize";
        },
    }
    _ = send(s, k.io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    return null;
}

fn startHttp(s: *Server, k: *Kernel, a: Allocator) ?[]const u8 {
    if (s.connected) {
        if (s.era == .modern and s.discover_expires_ms > 0 and util.monoMs(k.io) >= s.discover_expires_ms) {
            switch (requestWithOpts(s, k, a, "server/discover", "{}", init_timeout_ms, .{ .allow_mrtr = false })) {
                .ok => |res| recordInit(s, k, res),
                .err => {},
            }
        }
        return null;
    }
    if (!k.cfg.network) return std.fmt.allocPrint(a, "MCP server {s} is remote ({s}) and network access is off (--no-net / \"network\": false)", .{ s.name, s.url }) catch "network access is off";
    if (s.conn == null) {
        s.conn = .init(k.gpa);
        const ca = s.conn.?.allocator();
        var headers: std.ArrayList(mhttp.Header) = .empty;
        for (s.headers) |h| {
            const v = switch (resolveRef(s, k, ca, h)) {
                .ok => |v| v,
                .err => |e| {
                    const msg = a.dupe(u8, e) catch "credential not found";
                    resetConn(s);
                    return msg;
                },
            };
            headers.append(ca, .{ .name = h.name, .value = v }) catch return "out of memory";
        }
        s.http_headers = headers.items;
        // an ACP client's server brings its own credentials
        const stored = if (s.acp) null else oauth.load(ca, k.io, s.name);
        if (stored) |t| {
            s.tokens = t;
            trackTokens(s, k);
            if (t.expired(oauth.nowS(k.io)) and t.refresh_token.len > 0) _ = refreshTokens(s, k);
        }
        _ = updateAuthHash(s, k);
    }
    s.session_id = "";
    s.protocol = "";
    s.era = .unknown;

    // Dual-era HTTP detection (MCP 2026-07-28): try `server/discover` first.
    var probe_ver: []const u8 = protocol_version;
    var fallback_legacy = false;
    var attempts: usize = 0;
    while (attempts < 2) : (attempts += 1) {
        switch (requestWithOpts(s, k, a, "server/discover", "{}", init_timeout_ms, .{
            .force_modern = true,
            .version_override = probe_ver,
            .allow_mrtr = false,
        })) {
            .ok => |res| {
                const supported = json.arr(res, "supportedVersions");
                if (supported.len == 0) {
                    fallback_legacy = true;
                    break;
                }
                if (pickModernVersion(supported)) |v| {
                    s.era = .modern;
                    s.protocol = v;
                    s.session_id = ""; // modern MCP has no protocol-level sessions
                    recordInit(s, k, res);
                    s.connected = true;
                    startHttpSubscription(s, k);
                    return null;
                }
                if (pickLegacyVersion(supported) != null) {
                    fallback_legacy = true;
                    break;
                }
                resetConn(s);
                return std.fmt.allocPrint(a, "MCP server {s} does not support a compatible protocol version", .{s.name}) catch "unsupported protocol version";
            },
            .err => |e| {
                if (e.http_status == 401 or e.http_status == 403) {
                    resetConn(s);
                    return e.text;
                }
                if (e.is_rpc and e.code == err_unsupported_version) {
                    const supported = json.arr(e.data, "supported");
                    if (pickModernVersion(supported)) |v| {
                        probe_ver = v;
                        continue;
                    }
                    if (pickLegacyVersion(supported) != null) {
                        fallback_legacy = true;
                        break;
                    }
                    resetConn(s);
                    return std.fmt.allocPrint(a, "MCP server {s} does not support a compatible protocol version ({s})", .{ s.name, e.text }) catch "unsupported protocol version";
                }
                // Recognized modern errors (-32020 HeaderMismatch, -32021 MissingRequiredClientCapability)
                // mean the server speaks modern MCP; do not fall back to legacy `initialize`.
                if (e.isModernError()) {
                    resetConn(s);
                    return std.fmt.allocPrint(a, "MCP server {s} failed discovery: {s}", .{ s.name, e.text }) catch "MCP server failed discovery";
                }
                // Transport / network error: fail directly without retrying.
                if (e.http_status == 0 and !e.is_rpc) {
                    resetConn(s);
                    if (std.mem.startsWith(u8, e.text, "MCP server ")) return e.text;
                    return std.fmt.allocPrint(a, "MCP server {s} failed to connect: {s}", .{ s.name, e.text }) catch "MCP server failed to connect";
                }
                // Non-modern 4xx (e.g. legacy 400 missing Mcp-Session-Id or -32601) -> legacy `initialize`.
                fallback_legacy = true;
                break;
            },
        }
    }

    if (!fallback_legacy) {
        resetConn(s);
        return std.fmt.allocPrint(a, "MCP server {s} failed protocol version negotiation", .{s.name}) catch "version negotiation failed";
    }

    s.era = .legacy;
    s.session_id = "";
    s.protocol = "";
    const init = initParams(a) catch return "out of memory";
    const res = switch (requestWithOpts(s, k, a, "initialize", init, init_timeout_ms, .{ .allow_mrtr = false })) {
        .ok => |v| v,
        .err => |e| {
            // the next attempt re-reads credentials (e.g. after oi mcp login)
            resetConn(s);
            // "needs authorization" already names the server
            if (std.mem.startsWith(u8, e.text, "MCP server ")) return e.text;
            return std.fmt.allocPrint(a, "MCP server {s} failed to initialize: {s}", .{ s.name, e.text }) catch "MCP server failed to initialize";
        },
    };
    const version = json.str(res, "protocolVersion");
    const canon = canonicalLegacyVersion(version) orelse {
        resetConn(s);
        return std.fmt.allocPrint(a, "MCP server {s} speaks protocol version \"{s}\"; oi supports {s}, 2025-11-25, 2025-06-18 and 2025-03-26", .{ s.name, version, protocol_version }) catch "unsupported protocol version";
    };
    s.protocol = canon;
    recordInit(s, k, res);
    s.connected = true;
    notify(s, k, a, "notifications/initialized");
    return null;
}

/// Ends the connection: kills a stdio child, or stops an HTTP subscription / legacy session.
fn stop(s: *Server, k: *Kernel) void {
    switch (s.transport) {
        .stdio => stopStdio(s, k),
        .http => {
            stopHttpSubscription(s, k);
            if (s.era == .legacy and s.session_id.len > 0) {
                var scratch: std.heap.ArenaAllocator = .init(k.gpa);
                defer scratch.deinit();
                // best effort: the server may already have dropped it
                _ = mhttp.fetch(k, scratch.allocator(), .{
                    .method = .DELETE,
                    .url = s.url,
                    .headers = requestHeaders(s, scratch.allocator(), "DELETE", .{}) catch &.{},
                    .timeout_ms = delete_timeout_ms,
                });
            }
            resetConn(s);
        },
    }
}

fn resetConn(s: *Server) void {
    s.connected = false;
    s.era = .unknown;
    s.session_id = "";
    s.protocol = "";
    s.discover_expires_ms = 0;
    s.http_headers = &.{};
    s.tokens = null;
    if (s.conn) |*c| c.deinit();
    s.conn = null;
}

fn stopStdio(s: *Server, k: *Kernel) void {
    var child = s.child orelse return;
    if (s.era == .modern and s.stdio_sub_id != 0) {
        var cbuf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&cbuf, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}", .{s.stdio_sub_id})) |msg| {
            _ = send(s, k.io, msg);
        } else |_| {}
        s.stdio_sub_id = 0;
    }
    s.child = null;
    s.era = .unknown;
    s.protocol = "";
    s.discover_expires_ms = 0;
    const io = k.io;
    if (child.stdin) |f| f.close(io);
    child.stdin = null;
    if (child.stdout) |f| f.close(io);
    child.stdout = null;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    platform.killTree(scratch.allocator(), io, &child);
    _ = child.wait(io) catch {};
    s.buf.clearRetainingCapacity();
}

// ---- subscriptions/listen (MCP 2026-07-28, SEP-2575) ----------------------------

fn subscriptionFilterJson(a: Allocator, caps: Caps) Allocator.Error!?[]const u8 {
    if (!caps.tools_list_changed and !caps.resources_list_changed and !caps.prompts_list_changed) return null;
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "{\"notifications\":{");
    var first = true;
    if (caps.tools_list_changed) {
        try b.appendSlice(a, "\"toolsListChanged\":true");
        first = false;
    }
    if (caps.resources_list_changed) {
        if (!first) try b.append(a, ',');
        try b.appendSlice(a, "\"resourcesListChanged\":true");
        first = false;
    }
    if (caps.prompts_list_changed) {
        if (!first) try b.append(a, ',');
        try b.appendSlice(a, "\"promptsListChanged\":true");
    }
    try b.appendSlice(a, "}}");
    return b.items;
}

/// Applies a change notification from a server (either legacy inline or modern
/// `subscriptions/listen`).
fn handleNotification(s: *Server, m: []const u8, v: json.Value, expected_sub_id: i64) void {
    if (expected_sub_id != 0) {
        const meta = json.get(v, "params") orelse .null;
        const mobj = json.get(meta, "_meta") orelse .null;
        if (json.intOr(mobj, "io.modelcontextprotocol/subscriptionId", -1) != expected_sub_id) return;
    }
    if (std.mem.eql(u8, m, "notifications/tools/list_changed")) {
        s.tools_changed.store(true, .release);
    } else if (std.mem.eql(u8, m, "notifications/resources/list_changed") or std.mem.eql(u8, m, "notifications/resources/updated")) {
        s.resources_changed.store(true, .release);
    } else if (std.mem.eql(u8, m, "notifications/prompts/list_changed")) {
        s.prompts_changed.store(true, .release);
    }
}

/// Opts into `subscriptions/listen` on a modern stdio server when it advertises
/// `listChanged: true` capabilities. Best-effort; ignores unsupported servers.
fn startStdioSubscription(s: *Server, k: *Kernel, a: Allocator) void {
    const filter = (subscriptionFilterJson(a, s.caps) catch return) orelse return;
    const params = injectModernMeta(a, filter, s.protocol) catch return;
    s.next_id += 1;
    const id = s.next_id;
    const line = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"subscriptions/listen\",\"params\":{s}}}", .{ id, params }) catch return;
    if (!send(s, k.io, line)) return;
    const stdout = (s.child orelse return).stdout orelse return;
    var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(k.gpa, k.io, mr_buf.toStreams(), &.{stdout});
    defer mr.deinit();
    const deadline = util.monoMs(k.io) + 2_000;
    while (true) {
        const text = readLine(s, k, a, &mr, deadline) orelse return;
        const v = json.parseOrNull(a, text) orelse continue;
        const m = json.str(v, "method");
        if (std.mem.eql(u8, m, "notifications/subscriptions/acknowledged")) {
            const p = json.get(v, "params") orelse .null;
            const meta = json.get(p, "_meta") orelse .null;
            if (json.intOr(meta, "io.modelcontextprotocol/subscriptionId", -1) == id) {
                s.stdio_sub_id = id;
                return;
            }
            continue;
        }
        if (m.len > 0) {
            handleNotification(s, m, v, s.stdio_sub_id);
            continue;
        }
        if (json.intOr(v, "id", -1) == id) return; // error or immediate completion
    }
}

const HttpSubArgs = struct {
    k: *Kernel,
    s: *Server,
    sub_id: i64,
    arena: std.heap.ArenaAllocator,
    url: []const u8,
    headers: []const mhttp.Header,
    body: []const u8,
};

fn startHttpSubscription(s: *Server, k: *Kernel) void {
    if (s.sub_future != null) return;
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    const a = arena.allocator();
    const filter = (subscriptionFilterJson(a, s.caps) catch {
        arena.deinit();
        return;
    }) orelse {
        arena.deinit();
        return;
    };
    const params = injectModernMeta(a, filter, s.protocol) catch {
        arena.deinit();
        return;
    };
    s.next_id += 1;
    const sub_id = s.next_id;
    const body = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"subscriptions/listen\",\"params\":{s}}}", .{ sub_id, params }) catch {
        arena.deinit();
        return;
    };
    const raw_hdrs = requestHeaders(s, a, "subscriptions/listen", .{}) catch {
        arena.deinit();
        return;
    };
    const hdrs = a.alloc(mhttp.Header, raw_hdrs.len) catch {
        arena.deinit();
        return;
    };
    for (raw_hdrs, hdrs) |h, *o| {
        o.* = .{
            .name = a.dupe(u8, h.name) catch {
                arena.deinit();
                return;
            },
            .value = a.dupe(u8, h.value) catch {
                arena.deinit();
                return;
            },
        };
    }
    const url = a.dupe(u8, s.url) catch {
        arena.deinit();
        return;
    };
    const args = k.gpa.create(HttpSubArgs) catch {
        arena.deinit();
        return;
    };
    args.* = .{
        .k = k,
        .s = s,
        .sub_id = sub_id,
        .arena = arena,
        .url = url,
        .headers = hdrs,
        .body = body,
    };
    s.sub_id = sub_id;
    s.sub_stop.store(false, .release);
    s.sub_future = k.io.concurrent(httpSubscribeWorker, .{args}) catch {
        args.arena.deinit();
        k.gpa.destroy(args);
        return;
    };
}

fn httpSubscribeWorker(args: *HttpSubArgs) void {
    defer {
        args.arena.deinit();
        args.k.gpa.destroy(args);
    }
    const Ctx = struct {
        k: *Kernel,
        s: *Server,
        sub_id: i64,

        fn onData(c: *@This(), data: []const u8) bool {
            if (c.s.sub_stop.load(.acquire)) return true;
            var scratch: std.heap.ArenaAllocator = .init(c.k.gpa);
            defer scratch.deinit();
            const v = json.parseOrNull(scratch.allocator(), data) orelse return false;
            const m = json.str(v, "method");
            if (m.len == 0) return false;
            if (std.mem.eql(u8, m, "notifications/subscriptions/acknowledged")) return false;
            handleNotification(c.s, m, v, c.sub_id);
            return false;
        }
    };
    var ctx: Ctx = .{ .k = args.k, .s = args.s, .sub_id = args.sub_id };
    var reply_arena: std.heap.ArenaAllocator = .init(args.k.gpa);
    defer reply_arena.deinit();
    _ = mhttp.fetch(args.k, reply_arena.allocator(), .{
        .url = args.url,
        .headers = args.headers,
        .body = args.body,
        .accept = "application/json, text/event-stream",
        .timeout_ms = 0, // long-lived until closed or cancelled
        .events = .init(&ctx, Ctx.onData),
    });
}

fn stopHttpSubscription(s: *Server, k: *Kernel) void {
    s.sub_stop.store(true, .release);
    if (s.sub_future) |*f| {
        f.cancel(k.io);
        s.sub_future = null;
    }
    s.sub_id = 0;
}

// ---- RPC, MRTR (SEP-2322), and Tasks Extension (SEP-2663) -----------------------

const RpcErr = struct {
    code: i64 = 0,
    message: []const u8 = "",
    data: json.Value = .null,
    text: []const u8 = "",
    is_rpc: bool = false,
    http_status: u16 = 0,

    fn plain(msg: []const u8) RpcErr {
        return .{ .text = msg };
    }

    fn isModernError(e: RpcErr) bool {
        return e.is_rpc and (e.code == err_header_mismatch or e.code == err_missing_capability or e.code == err_unsupported_version);
    }
};

const Response = union(enum) {
    ok: json.Value,
    err: RpcErr,
};

const RequestOpts = struct {
    /// Target name/URI for HTTP `Mcp-Name` header.
    mcp_name: []const u8 = "",
    /// Additional HTTP headers (e.g. `Mcp-Param-*`).
    extra_headers: []const mhttp.Header = &.{},
    /// Force modern wire format even while `s.era == .unknown` (for `server/discover`).
    force_modern: bool = false,
    /// Protocol version override (for `server/discover` or retry).
    version_override: []const u8 = "",
    /// Handle `resultType: "input_required"` (MRTR) and `"task"` (Tasks extension).
    allow_mrtr: bool = true,
    /// Set to true if the result came from an MRTR retry (must not be cached).
    from_mrtr: ?*bool = null,
};

fn rawRequest(s: *Server, k: *Kernel, a: Allocator, method: []const u8, params: []const u8, timeout_ms: i64, opts: RequestOpts) Response {
    const is_modern = opts.force_modern or s.era == .modern;
    const ver = if (opts.version_override.len > 0) opts.version_override else if (s.protocol.len > 0) s.protocol else protocol_version;
    const wire_params = if (is_modern) (injectModernMeta(a, params, ver) catch return .{ .err = .plain("out of memory") }) else params;
    return switch (s.transport) {
        .stdio => stdioRequest(s, k, a, method, wire_params, timeout_ms),
        .http => httpRequest(s, k, a, method, wire_params, timeout_ms, opts),
    };
}

/// Sends one MCP request, handling modern version-mismatch retry (`-32022`),
/// `resultType` validation, Multi Round-Trip Requests (`input_required`), and
/// the Tasks extension (`resultType: "task"`).
fn requestWithOpts(s: *Server, k: *Kernel, a: Allocator, method: []const u8, params: []const u8, timeout_ms: i64, opts: RequestOpts) Response {
    var cur_params = params;
    var cur_opts = opts;
    var version_retried = false;
    var mrtr_round: usize = 0;

    while (true) {
        const res = switch (rawRequest(s, k, a, method, cur_params, timeout_ms, cur_opts)) {
            .ok => |v| v,
            .err => |e| {
                // Runtime UnsupportedProtocolVersionError (-32022): negotiate and retry once.
                if (!version_retried and !cur_opts.force_modern and s.era == .modern and e.is_rpc and e.code == err_unsupported_version) {
                    if (pickModernVersion(json.arr(e.data, "supported"))) |v| {
                        version_retried = true;
                        s.protocol = v;
                        cur_opts.version_override = v;
                        continue;
                    }
                }
                return .{ .err = e };
            },
        };
        if (cur_opts.force_modern or s.era == .modern) recordServerInfoMeta(s, k, res);

        // MCP 2026-07-28 resultType dispatch (absent treated as "complete" for backward compatibility).
        const rtype = json.str(res, "resultType");
        if (rtype.len == 0 or std.mem.eql(u8, rtype, "complete")) return .{ .ok = res };

        if (std.mem.eql(u8, rtype, "input_required") and cur_opts.allow_mrtr) {
            mrtr_round += 1;
            if (mrtr_round > max_mrtr_rounds) {
                return .{ .err = .plain(std.fmt.allocPrint(a, "{s} exceeded maximum multi round-trip retries ({d})", .{ method, max_mrtr_rounds }) catch "too many input_required retries") };
            }
            const input_reqs = json.get(res, "inputRequests");
            const req_state = json.get(res, "requestState");
            if (input_reqs == null and req_state == null) {
                return .{ .err = .plain(std.fmt.allocPrint(a, "{s} returned invalid input_required result (missing inputRequests and requestState)", .{method}) catch "invalid input_required result") };
            }
            var responses_json: ?[]const u8 = null;
            if (input_reqs) |reqs| {
                responses_json = switch (fulfillInputRequests(s, k, a, reqs)) {
                    .ok => |j| j,
                    .err => |msg| return .{ .err = .plain(msg) },
                };
            }
            const state_str: ?[]const u8 = if (req_state) |rs| (json.asStr(rs) orelse return .{ .err = .plain("invalid requestState (expected string)") }) else null;
            cur_params = buildMrtrParams(a, params, responses_json, state_str) catch return .{ .err = .plain("out of memory") };
            if (cur_opts.from_mrtr) |flag| flag.* = true;
            continue;
        }

        if (std.mem.eql(u8, rtype, "task") and cur_opts.allow_mrtr) {
            return pollTask(s, k, a, method, res, timeout_ms);
        }

        return .{ .err = .plain(std.fmt.allocPrint(a, "{s} returned unrecognized resultType \"{s}\"", .{ method, rtype }) catch "invalid resultType") };
    }
}

/// Fulfills an MRTR or Tasks `inputRequests` map (`roots/list` supported).
fn fulfillInputRequests(s: *Server, k: *Kernel, a: Allocator, reqs: json.Value) Resolved {
    if (reqs != .object) return .{ .err = "invalid inputRequests (expected object)" };
    var b: std.ArrayList(u8) = .empty;
    b.append(a, '{') catch return .{ .err = "out of memory" };
    var first = true;
    var it = reqs.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const req = e.value_ptr.*;
        const m = json.str(req, "method");
        if (std.mem.eql(u8, m, "roots/list")) {
            const dir = workDir(s, k);
            const uri = fileUri(a, dir) catch return .{ .err = "out of memory" };
            if (!first) b.append(a, ',') catch return .{ .err = "out of memory" };
            first = false;
            b.print(a, "{f}:{{\"roots\":[{{\"uri\":{f},\"name\":{f}}}]}}", .{
                json.fmtString(key), json.fmtString(uri), json.fmtString(util.basename(dir)),
            }) catch return .{ .err = "out of memory" };
        } else {
            return .{ .err = std.fmt.allocPrint(a, "MCP server {s} requested unsupported client input \"{s}\"", .{ s.name, m }) catch "unsupported input request" };
        }
    }
    b.append(a, '}') catch return .{ .err = "out of memory" };
    return .{ .ok = b.items };
}

/// Adds `inputResponses` and/or verbatim `requestState` to the original `params` object.
fn buildMrtrParams(a: Allocator, base_params: []const u8, input_responses_json: ?[]const u8, request_state: ?[]const u8) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const trimmed = util.trimSpace(base_params);
    const inner = if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') util.trimSpace(trimmed[1 .. trimmed.len - 1]) else "";
    try b.append(a, '{');
    var has_any = false;
    if (inner.len > 0) {
        try b.appendSlice(a, inner);
        has_any = true;
    }
    if (input_responses_json) |ir| {
        if (has_any) try b.append(a, ',');
        try b.print(a, "\"inputResponses\":{s}", .{ir});
        has_any = true;
    }
    if (request_state) |rs| {
        if (has_any) try b.append(a, ',');
        try b.print(a, "\"requestState\":{f}", .{json.fmtString(rs)});
    }
    try b.append(a, '}');
    return b.items;
}

/// Polls an `io.modelcontextprotocol/tasks` task until a terminal status
/// (`completed`, `failed`, `cancelled`) or timeout.
fn pollTask(s: *Server, k: *Kernel, a: Allocator, orig_method: []const u8, create_res: json.Value, timeout_ms: i64) Response {
    const task_id = json.str(create_res, "taskId");
    if (task_id.len == 0) return .{ .err = .plain("MCP task result missing taskId") };
    const deadline = util.monoMs(k.io) + timeout_ms;
    var cur = create_res;
    while (true) {
        const status = json.str(cur, "status");
        if (std.mem.eql(u8, status, "completed")) {
            return .{ .ok = json.get(cur, "result") orelse json.emptyObject() };
        }
        if (std.mem.eql(u8, status, "failed")) {
            if (json.get(cur, "error")) |e| {
                const code = json.int(e, "code");
                const msg = json.str(e, "message");
                return .{ .err = .{
                    .code = code,
                    .message = msg,
                    .data = json.get(e, "data") orelse .null,
                    .text = std.fmt.allocPrint(a, "{s} task failed ({d}): {s}", .{ orig_method, code, msg }) catch "task failed",
                    .is_rpc = true,
                } };
            }
            const sm = json.str(cur, "statusMessage");
            return .{ .err = .plain(if (sm.len > 0) sm else "MCP task failed") };
        }
        if (std.mem.eql(u8, status, "cancelled")) {
            const sm = json.str(cur, "statusMessage");
            return .{ .err = .plain(if (sm.len > 0) sm else "MCP task cancelled") };
        }
        if (std.mem.eql(u8, status, "input_required")) {
            const reqs = json.get(cur, "inputRequests") orelse .null;
            const ir_json = switch (fulfillInputRequests(s, k, a, reqs)) {
                .ok => |j| j,
                .err => |msg| {
                    cancelTaskBestEffort(s, k, a, task_id);
                    return .{ .err = .plain(msg) };
                },
            };
            const upd_params = std.fmt.allocPrint(a, "{{\"taskId\":{f},\"inputResponses\":{s}}}", .{ json.fmtString(task_id), ir_json }) catch return .{ .err = .plain("out of memory") };
            switch (requestWithOpts(s, k, a, "tasks/update", upd_params, list_timeout_ms, .{ .allow_mrtr = false })) {
                .ok => {},
                .err => |e| return .{ .err = e },
            }
        }
        const left = deadline - util.monoMs(k.io);
        if (left <= 0) {
            cancelTaskBestEffort(s, k, a, task_id);
            return .{ .err = .plain(std.fmt.allocPrint(a, "{s} task timed out", .{orig_method}) catch "task timed out") };
        }
        const poll_ms = std.math.clamp(json.intOr(cur, "pollIntervalMs", 500), 20, 5_000);
        const wait_ms = @min(poll_ms, left);
        Io.sleep(k.io, Io.Duration.fromMilliseconds(wait_ms), .awake) catch {
            cancelTaskBestEffort(s, k, a, task_id);
            return .{ .err = .plain("cancelled") };
        };
        const get_params = std.fmt.allocPrint(a, "{{\"taskId\":{f}}}", .{json.fmtString(task_id)}) catch return .{ .err = .plain("out of memory") };
        cur = switch (requestWithOpts(s, k, a, "tasks/get", get_params, @min(list_timeout_ms, @max(@as(i64, 1_000), deadline - util.monoMs(k.io))), .{ .allow_mrtr = false })) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
    }
}

fn cancelTaskBestEffort(s: *Server, k: *Kernel, a: Allocator, task_id: []const u8) void {
    const params = std.fmt.allocPrint(a, "{{\"taskId\":{f}}}", .{json.fmtString(task_id)}) catch return;
    _ = requestWithOpts(s, k, a, "tasks/cancel", params, notify_timeout_ms, .{ .allow_mrtr = false });
}

/// Handles a message from the server that is not the awaited response.
/// Returns the JSON-RPC reply to send for a legacy server->client request.
fn serverMessage(s: *Server, k: *Kernel, a: Allocator, v: json.Value) ?[]const u8 {
    const m = json.str(v, "method");
    const rid = json.get(v, "id") orelse {
        const sub_id = if (s.era == .modern) s.stdio_sub_id else 0;
        handleNotification(s, m, v, sub_id);
        return null;
    };
    // Modern MCP 2026-07-28 forbids server->client JSON-RPC requests; only reply in legacy era.
    if (s.era == .modern) return null;
    if (std.mem.eql(u8, m, "ping")) {
        return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{}}}}", .{json.fmtValue(rid)}) catch null;
    }
    if (std.mem.eql(u8, m, "roots/list")) {
        const dir = workDir(s, k);
        const uri = fileUri(a, dir) catch return null;
        return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"roots\":[{{\"uri\":{f},\"name\":{f}}}]}}}}", .{ json.fmtValue(rid), json.fmtString(uri), json.fmtString(util.basename(dir)) }) catch null;
    }
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":-32601,\"message\":\"{s} is not supported by oi\"}}}}", .{ json.fmtValue(rid), m }) catch null;
}

/// file:// URI of an absolute path (RFC 8089), percent-encoding the rest.
pub fn fileUri(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "file://");
    if (path.len == 0 or (path[0] != '/' and path[0] != '\\')) try b.append(a, '/');
    for (path) |c| {
        const ch = if (c == '\\') '/' else c;
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-._~/:", ch) != null) {
            try b.append(a, ch);
        } else try b.print(a, "%{X:0>2}", .{ch});
    }
    return b.items;
}

// ---- stdio -----------------------------------------------------------------------

fn send(s: *Server, io: Io, line: []const u8) bool {
    const f = (s.child orelse return false).stdin orelse return false;
    f.writeStreamingAll(io, line) catch return false;
    f.writeStreamingAll(io, "\n") catch return false;
    return true;
}

fn stdioRequest(s: *Server, k: *Kernel, a: Allocator, method: []const u8, params: []const u8, timeout_ms: i64) Response {
    const io = k.io;
    s.next_id += 1;
    const id = s.next_id;
    const line = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params }) catch return .{ .err = .plain("out of memory") };
    if (!send(s, io, line)) {
        stop(s, k);
        return .{ .err = .plain("MCP server closed its stdin") };
    }
    const stdout = s.child.?.stdout orelse return .{ .err = .plain("MCP server has no stdout") };
    // One reader per request: a pending read never outlives the job (and
    // its thread); bytes past a line wait in s.buf.
    var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(k.gpa, io, mr_buf.toStreams(), &.{stdout});
    defer mr.deinit();
    const deadline = util.monoMs(io) + timeout_ms;
    while (true) {
        const text = readLine(s, k, a, &mr, deadline) orelse {
            stop(s, k);
            return .{ .err = .plain(std.fmt.allocPrint(a, "no response to {s} (server exited or timed out)", .{method}) catch "no response") };
        };
        const v = json.parseOrNull(a, text) orelse continue; // log noise on stdout
        if (json.str(v, "method").len > 0) {
            if (serverMessage(s, k, a, v)) |reply| _ = send(s, io, reply);
            continue;
        }
        if (json.intOr(v, "id", -1) != id) continue;
        return rpcOutcome(a, method, v, 0);
    }
}

fn rpcOutcome(a: Allocator, method: []const u8, v: json.Value, http_status: u16) Response {
    if (json.get(v, "error")) |e| {
        const code = json.int(e, "code");
        const msg = json.str(e, "message");
        return .{ .err = .{
            .code = code,
            .message = msg,
            .data = json.get(e, "data") orelse .null,
            .text = std.fmt.allocPrint(a, "{s} error {d}: {s}", .{ method, code, msg }) catch "error",
            .is_rpc = true,
            .http_status = http_status,
        } };
    }
    return .{ .ok = json.get(v, "result") orelse .null };
}

fn readLine(s: *Server, k: *Kernel, a: Allocator, mr: *Io.File.MultiReader, deadline: i64) ?[]const u8 {
    const io = k.io;
    const r = mr.reader(0);
    while (true) {
        if (std.mem.findScalar(u8, s.buf.items, '\n')) |i| {
            const line = a.dupe(u8, s.buf.items[0..i]) catch return null;
            const rest = s.buf.items.len - (i + 1);
            if (rest == 0 and s.buf.capacity > 256 * 1024) {
                s.buf.deinit(k.gpa);
                s.buf = .empty;
            } else {
                std.mem.copyForwards(u8, s.buf.items[0..rest], s.buf.items[i + 1 ..]);
                s.buf.shrinkRetainingCapacity(rest);
            }
            return line;
        }
        const left = deadline - util.monoMs(io);
        if (left <= 0) return null;
        mr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 1000)), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => continue,
            else => return null,
        };
        const got = r.buffered();
        if (got.len == 0 and mr.streams.contexts()[0].err != null) return null;
        s.buf.appendSlice(k.gpa, got) catch return null;
        r.tossBuffered();
    }
}

// ---- streamable HTTP -------------------------------------------------------------

/// Builds HTTP headers for a request (modern: `MCP-Protocol-Version`,
/// `Mcp-Method`, `Mcp-Name`, `Mcp-Param-*`; legacy: `MCP-Protocol-Version`,
/// `Mcp-Session-Id`; plus OAuth / configured headers).
fn requestHeaders(s: *Server, a: Allocator, method: []const u8, opts: RequestOpts) Allocator.Error![]const mhttp.Header {
    const is_modern = opts.force_modern or s.era == .modern;
    const ver = if (opts.version_override.len > 0) opts.version_override else if (is_modern) (if (s.protocol.len > 0) s.protocol else protocol_version) else s.protocol;
    var out: std.ArrayList(mhttp.Header) = .empty;
    if (ver.len > 0) try out.append(a, .{ .name = "MCP-Protocol-Version", .value = ver });
    if (is_modern) {
        if (method.len > 0) try out.append(a, .{ .name = "Mcp-Method", .value = method });
        if (opts.mcp_name.len > 0) try out.append(a, .{ .name = "Mcp-Name", .value = try encodeHeaderValue(a, opts.mcp_name) });
        for (opts.extra_headers) |eh| try out.append(a, eh);
    } else {
        if (s.session_id.len > 0) try out.append(a, .{ .name = "Mcp-Session-Id", .value = s.session_id });
    }
    if (s.tokens) |t| if (t.access_token.len > 0) {
        try out.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{t.access_token}) });
    };
    for (s.http_headers) |h| {
        // an OAuth token wins over a configured Authorization header
        if (s.tokens != null and std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
        try out.append(a, h);
    }
    return out.items;
}

fn trackTokens(s: *Server, k: *Kernel) void {
    const t = s.tokens orelse return;
    var buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "mcp-oauth:{s}", .{s.name}) catch "mcp-oauth";
    trackSecret(s, k, name, t.access_token);
    trackSecret(s, k, name, t.refresh_token);
}

/// Refreshes the stored tokens and saves them. False when that failed.
fn refreshTokens(s: *Server, k: *Kernel) bool {
    const ca = s.conn.?.allocator();
    var t = s.tokens orelse return false;
    if (oauth.refresh(k, ca, &t) != null) return false;
    s.tokens = t;
    trackTokens(s, k);
    _ = updateAuthHash(s, k);
    _ = oauth.save(ca, k.io, s.name, t);
    return true;
}

fn needsAuth(s: *Server, a: Allocator) []const u8 {
    const has_header = s.tokens == null and for (s.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization") or h.literal.len == 0) break true;
    } else false;
    if (has_header) return std.fmt.allocPrint(a, "MCP server {s} rejected its credentials (HTTP 401); check the headers in mcp.json", .{s.name}) catch "HTTP 401";
    return std.fmt.allocPrint(a, "MCP server {s} needs authorization: run `oi mcp login {s}`", .{ s.name, s.name }) catch "MCP server needs authorization";
}

const Posted = union(enum) {
    /// The JSON-RPC response to the request (with the HTTP status that carried it).
    answer: struct { value: json.Value, status: u16 },
    /// 202: a notification or response was accepted.
    accepted,
    unauthorized: []const u8,
    insufficient_scope: []const u8,
    stale_session,
    failed: struct { text: []const u8, status: u16 },
};

/// Reads server messages off an SSE response until the awaited one.
const StreamCtx = struct {
    s: *Server,
    k: *Kernel,
    a: Allocator,
    id: ?i64,
    answer: ?json.Value = null,

    fn onData(c: *StreamCtx, data: []const u8) bool {
        const v = json.parseOrNull(c.a, data) orelse return false;
        if (v == .array) {
            for (v.array.items) |m| if (c.message(m)) return true;
            return false;
        }
        return c.message(v);
    }

    /// True when `v` is the awaited response.
    fn message(c: *StreamCtx, v: json.Value) bool {
        if (json.str(v, "method").len > 0) {
            if (serverMessage(c.s, c.k, c.a, v)) |reply| postReply(c.s, c.k, c.a, reply);
            return false;
        }
        const id = c.id orelse return false;
        if (json.intOr(v, "id", -1) != id) return false;
        c.answer = v;
        return true;
    }
};

/// Sends our answer to a legacy server->client request (expects 202).
fn postReply(s: *Server, k: *Kernel, a: Allocator, body: []const u8) void {
    _ = mhttp.fetch(k, a, .{
        .url = s.url,
        .headers = requestHeaders(s, a, "", .{}) catch return,
        .body = body,
        .accept = "application/json, text/event-stream",
        .timeout_ms = notify_timeout_ms,
    });
}

/// POSTs one JSON-RPC message; `id` is the request's (null for a
/// notification).
fn post(s: *Server, k: *Kernel, a: Allocator, method: []const u8, body: []const u8, id: ?i64, timeout_ms: i64, opts: RequestOpts) Posted {
    var ctx: StreamCtx = .{ .s = s, .k = k, .a = a, .id = id };
    const r = mhttp.fetch(k, a, .{
        .url = s.url,
        .headers = requestHeaders(s, a, method, opts) catch return .{ .failed = .{ .text = "out of memory", .status = 0 } },
        .body = body,
        .accept = "application/json, text/event-stream",
        .timeout_ms = timeout_ms,
        .events = .init(&ctx, StreamCtx.onData),
    });
    if (r.net_err.len > 0) return .{ .failed = .{ .text = r.net_err, .status = 0 } };
    if (r.status == 401) return .{ .unauthorized = r.www_authenticate };
    if (r.status == 403 and r.www_authenticate.len > 0) {
        if (std.ascii.eqlIgnoreCase(oauth.authParam(r.www_authenticate, "error"), "insufficient_scope")) {
            return .{ .insufficient_scope = r.www_authenticate };
        }
    }
    if (r.status == 404 and s.era == .legacy and s.session_id.len > 0) return .stale_session;
    if (!r.ok()) {
        // MCP 2026-07-28 uses HTTP 400 (UnsupportedProtocolVersion, HeaderMismatch,
        // MissingRequiredClientCapability, InvalidParams) and HTTP 404 (MethodNotFound)
        // with a JSON-RPC error response body.
        if (r.status == 400 or r.status == 404) {
            if (json.parseOrNull(a, r.body)) |v| {
                if (json.get(v, "error")) |e| {
                    if (e == .object and json.get(e, "code") != null) {
                        return .{ .answer = .{ .value = v, .status = r.status } };
                    }
                }
            }
        }
        return .{ .failed = .{ .text = r.describe(a), .status = r.status } };
    }
    // Legacy servers assign the session at initialize; modern servers have no sessions.
    if (!(opts.force_modern or s.era == .modern) and r.session_id.len > 0 and s.session_id.len == 0) {
        s.session_id = s.conn.?.allocator().dupe(u8, r.session_id) catch "";
    }
    if (r.status == 202 or id == null) return .accepted;
    if (!r.stream) {
        const v = json.parseOrNull(a, r.body) orelse return .{ .failed = .{ .text = "invalid JSON in the response body", .status = r.status } };
        for (if (v == .array) v.array.items else &.{v}) |m| {
            if (ctx.message(m)) break;
        }
    }
    if (ctx.answer) |ans| return .{ .answer = .{ .value = ans, .status = r.status } };
    return .{ .failed = .{ .text = if (r.stream) "the event stream ended without a response" else "the response body held no reply to the request", .status = r.status } };
}

fn httpRequest(s: *Server, k: *Kernel, a: Allocator, method: []const u8, params: []const u8, timeout_ms: i64, opts: RequestOpts) Response {
    s.next_id += 1;
    const id = s.next_id;
    const body = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params }) catch return .{ .err = .plain("out of memory") };
    var refreshed = false;
    var reconnected = false;
    while (true) switch (post(s, k, a, method, body, id, timeout_ms, opts)) {
        .answer => |ans| return rpcOutcome(a, method, ans.value, ans.status),
        .accepted => return .{ .err = .{ .text = std.fmt.allocPrint(a, "no response to {s}", .{method}) catch "no response", .http_status = 202 } },
        .unauthorized => |www_auth| {
            // SEP-2352: never reuse stored credentials if the server switched authorization servers.
            if (s.tokens) |t| {
                if (t.issuer.len > 0 and www_auth.len > 0) {
                    if (oauth.discoverIssuer(k, a, s.url, www_auth)) |new_iss| {
                        if (!std.mem.eql(u8, new_iss, t.issuer)) {
                            return .{ .err = .{
                                .text = std.fmt.allocPrint(a, "MCP server {s} switched authorization server to {s} (was {s}); run `oi mcp login {s}`", .{ s.name, new_iss, t.issuer, s.name }) catch "authorization server changed",
                                .http_status = 401,
                            } };
                        }
                    }
                }
            }
            const can_refresh = if (s.tokens) |t| t.refresh_token.len > 0 else false;
            if (!refreshed and can_refresh) {
                refreshed = true;
                if (refreshTokens(s, k)) continue;
            }
            return .{ .err = .{ .text = needsAuth(s, a), .http_status = 401 } };
        },
        .insufficient_scope => |www_auth| {
            const needed = oauth.authParam(www_auth, "scope");
            const desc = oauth.authParam(www_auth, "error_description");
            const prev_scope = if (s.tokens) |t| t.scope else "";
            const combined = oauth.unionScopes(a, prev_scope, needed) catch needed;
            const msg = if (combined.len > 0)
                std.fmt.allocPrint(a, "MCP server {s} requires additional OAuth scope \"{s}\"{s}{s}: run `oi mcp login {s} --scope \"{s}\"`", .{
                    s.name, needed, if (desc.len > 0) " (" else "", desc, s.name, combined,
                }) catch "insufficient OAuth scope"
            else
                std.fmt.allocPrint(a, "MCP server {s} requires additional OAuth permissions (HTTP 403 insufficient_scope): run `oi mcp login {s}`", .{ s.name, s.name }) catch "insufficient OAuth scope";
            return .{ .err = .{ .text = msg, .http_status = 403 } };
        },
        .stale_session => {
            // legacy server forgot the session: start a new one, once
            if (reconnected or std.mem.eql(u8, method, "initialize")) return .{ .err = .{ .text = "MCP session expired", .http_status = 404 } };
            reconnected = true;
            s.connected = false;
            if (startHttp(s, k, a)) |e| return .{ .err = .plain(e) };
            continue;
        },
        .failed => |f| return .{ .err = .{ .text = f.text, .http_status = f.status } },
    };
}

fn notify(s: *Server, k: *Kernel, a: Allocator, method: []const u8) void {
    const body = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":{f}}}", .{json.fmtString(method)}) catch return;
    _ = post(s, k, a, method, body, null, notify_timeout_ms, .{});
}

// ---- tests -------------------------------------------------------------------------

test {
    _ = mhttp;
    _ = oauth;
}

test "plaintext credentials are rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sup: Supervisor = .{};
    const bad = try json.parse(a, "{\"command\":\"x\",\"env\":{\"API_KEY\":\"abc123secret\"}}");
    const msg = (try sup.addServer(a, "s1", bad)).?;
    try std.testing.expect(std.mem.find(u8, msg, "plaintext credential") != null);
    const sneaky = try json.parse(a, "{\"command\":\"x\",\"env\":{\"CONFIG\":\"ghp_0123456789abcdefghijklmn\"}}");
    try std.testing.expect((try sup.addServer(a, "s2", sneaky)) != null);
    const good = try json.parse(a, "{\"command\":\"x\",\"env\":{\"API_KEY\":{\"keychain\":\"svc\"},\"TOKEN\":{\"env\":\"MY_TOKEN\"},\"MODE\":\"fast\"}}");
    try std.testing.expect((try sup.addServer(a, "s3", good)) == null);
    try std.testing.expect((try sup.addServer(a, "bad_name", good)) != null);
    try std.testing.expectEqual(@as(usize, 1), sup.servers.items.len);
    try std.testing.expectEqual(@as(usize, 3), sup.servers.items[0].env.len);

    const n = splitName("mcp__s3__do_thing").?;
    try std.testing.expectEqualStrings("s3", n.server);
    try std.testing.expectEqualStrings("do_thing", n.tool);
    try std.testing.expect(splitName("bash") == null);
    try std.testing.expect(splitName("mcp____x") == null);
}

test "http server config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sup: Supervisor = .{};
    const cases = [_]struct { cfg: []const u8, err: ?[]const u8 }{
        .{ .cfg = "{\"url\":\"https://mcp.example.com/mcp\"}", .err = null },
        .{ .cfg = "{\"url\":\"http://127.0.0.1:9/mcp\",\"headers\":{\"X-Api-Key\":{\"env\":\"K\"},\"Authorization\":{\"keychain\":\"gh\",\"prefix\":\"Bearer \"},\"X-Tenant\":\"acme\"}}", .err = null },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"oauth\":{\"client_id\":\"abc\",\"client_secret\":{\"keychain\":\"x-secret\"},\"scopes\":[\"read\",\"write\"],\"redirect_port\":8976}}", .err = null },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"headers\":{\"Authorization\":\"Bearer abc\"}}", .err = "plaintext credential" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"headers\":{\"X-Thing\":\"Bearer abcdef\"}}", .err = "plaintext credential" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"headers\":{\"X-Api-Key\":\"k\"}}", .err = "plaintext credential" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"headers\":{\"X-Custom\":\"sk-abcdefghijklmnop0123\"}}", .err = "plaintext credential" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"oauth\":{\"client_id\":\"abc\",\"client_secret\":\"s3cr3t\"}}", .err = "plaintext credential" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"oauth\":{\"client_secret\":{\"env\":\"S\"}}}", .err = "needs oauth.client_id" },
        .{ .cfg = "{\"url\":\"http://mcp.example.com/mcp\"}", .err = "must use https" },
        .{ .cfg = "{\"url\":\"ftp://x\"}", .err = "http(s) URL" },
        .{ .cfg = "{\"url\":\"https://x.test/sse\",\"transport\":\"sse\"}", .err = "legacy HTTP+SSE" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"command\":\"x\"}", .err = "not both" },
        .{ .cfg = "{\"url\":\"https://x.test/mcp\",\"env\":{\"A\":\"b\"}}", .err = "take headers" },
        .{ .cfg = "{\"command\":\"x\",\"headers\":{\"A\":\"b\"}}", .err = "take env" },
        .{ .cfg = "{}", .err = "required" },
    };
    for (cases, 0..) |c, i| {
        const name = try std.fmt.allocPrint(a, "s{d}", .{i});
        const got = try sup.addServer(a, name, try json.parse(a, c.cfg));
        if (c.err) |want| {
            const m = got orelse {
                std.debug.print("case {d} accepted: {s}\n", .{ i, c.cfg });
                return error.TestUnexpectedResult;
            };
            if (std.mem.find(u8, m, want) == null) {
                std.debug.print("case {d}: {s}\n", .{ i, m });
                return error.TestUnexpectedResult;
            }
        } else if (got) |m| {
            std.debug.print("case {d} rejected: {s}\n", .{ i, m });
            return error.TestUnexpectedResult;
        }
    }
    const h = sup.server("s1").?;
    try std.testing.expectEqual(Transport.http, h.transport);
    try std.testing.expectEqual(@as(usize, 3), h.headers.len);
    const o = sup.server("s2").?.oauth;
    try std.testing.expectEqualStrings("read write", o.scopes);
    try std.testing.expectEqual(@as(u16, 8976), o.redirect_port);
    try std.testing.expectEqualStrings("x-secret", o.client_secret.?.keychain);
    try std.testing.expect(isLoopbackUrl("http://localhost:3000/mcp"));
    try std.testing.expect(isLoopbackUrl("http://[::1]:3000/mcp"));
    try std.testing.expect(isLoopbackUrl("http://127.0.0.1:8080"));
    try std.testing.expect(!isLoopbackUrl("http://127.example.com/mcp"));
    try std.testing.expect(!isLoopbackUrl("http://example.com/mcp"));
}

test "acp server config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { cfg: []const u8, err: ?[]const u8 }{
        .{ .cfg = "{\"type\":\"stdio\",\"name\":\"workspace tools\",\"command\":\"/usr/bin/mcp\",\"args\":[\"--stdio\"],\"env\":[{\"name\":\"API_KEY\",\"value\":\"sk-abcdefghijklmnop0123\"}]}", .err = null },
        .{ .cfg = "{\"type\":\"http\",\"name\":\"api\",\"url\":\"https://api.example.com/mcp\",\"headers\":[{\"name\":\"Authorization\",\"value\":\"Bearer abc\"}]}", .err = null },
        .{ .cfg = "{\"type\":\"http\",\"name\":\"local\",\"url\":\"http://127.0.0.1:9/mcp\"}", .err = null },
        .{ .cfg = "{\"type\":\"stdio\",\"name\":\"rel\",\"command\":\"mcp-server\"}", .err = "absolute path" },
        .{ .cfg = "{\"type\":\"sse\",\"name\":\"old\",\"url\":\"https://x.test/sse\"}", .err = "not supported" },
        .{ .cfg = "{\"type\":\"_custom\",\"name\":\"x\"}", .err = "not supported" },
        .{ .cfg = "{\"name\":\"untyped\",\"command\":\"/usr/bin/mcp\"}", .err = "type is required" },
        .{ .cfg = "{\"type\":\"stdio\",\"command\":\"/usr/bin/mcp\"}", .err = "needs a name" },
        .{ .cfg = "{\"type\":\"http\",\"name\":\"plain\",\"url\":\"http://mcp.example.com/mcp\"}", .err = "must use https" },
        .{ .cfg = "{\"type\":\"http\",\"name\":\"h\",\"url\":\"https://x.test/mcp\",\"headers\":{\"A\":\"b\"}}", .err = "must be an array" },
        .{ .cfg = "{\"type\":\"stdio\",\"name\":\"e\",\"command\":\"/usr/bin/mcp\",\"env\":[{\"name\":\"A\"}]}", .err = "string value" },
        .{ .cfg = "[]", .err = "must be an object" },
    };
    for (cases, 0..) |c, i| {
        var s: Server = undefined;
        const got = try parseAcpServer(a, try json.parse(a, c.cfg), &s, "");
        if (c.err) |want| {
            const m = got orelse {
                std.debug.print("case {d} accepted: {s}\n", .{ i, c.cfg });
                return error.TestUnexpectedResult;
            };
            if (std.mem.find(u8, m, want) == null) {
                std.debug.print("case {d}: {s}\n", .{ i, m });
                return error.TestUnexpectedResult;
            }
        } else if (got) |m| {
            std.debug.print("case {d} rejected: {s}\n", .{ i, m });
            return error.TestUnexpectedResult;
        }
    }
    var stdio: Server = undefined;
    try std.testing.expect((try parseAcpServer(a, try json.parse(a, cases[0].cfg), &stdio, "")) == null);
    try std.testing.expectEqualStrings("workspace-tools", stdio.name);
    try std.testing.expect(stdio.acp);
    try std.testing.expectEqualStrings("sk-abcdefghijklmnop0123", stdio.env[0].literal);
    var again: Server = undefined;
    try std.testing.expect((try parseAcpServer(a, try json.parse(a, cases[0].cfg), &again, "")) == null);
    try std.testing.expect(sameAcpServer(&stdio, &again));
    again.args = &.{};
    try std.testing.expect(!sameAcpServer(&stdio, &again));
    var http: Server = undefined;
    try std.testing.expect((try parseAcpServer(a, try json.parse(a, cases[1].cfg), &http, "")) == null);
    try std.testing.expectEqual(Transport.http, http.transport);
    // ACP v1: a stdio server has no type
    var v1: Server = undefined;
    try std.testing.expect((try parseAcpServer(a, try json.parse(a, cases[6].cfg), &v1, "stdio")) == null);
    try std.testing.expectEqualStrings("/usr/bin/mcp", v1.command);
    try std.testing.expectEqualStrings("Bearer abc", http.headers[0].literal);
    try std.testing.expect(!sameAcpServer(&stdio, &http));
}

test "servers belong to sessions and projects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sup: Supervisor = .{};
    // the user's mcp.json serves everyone; a project's, the sessions in it
    var user: Server = .{ .name = "user", .command = "/usr/bin/u" };
    var db1: Server = .{ .name = "db", .command = "/usr/bin/db", .project = 1 };
    var db2: Server = .{ .name = "db", .command = "/usr/bin/db", .project = 2, .cwd = "/p/two" };
    // ACP servers serve the sessions that were given them
    var x: Server = .{ .name = "web", .command = "/usr/bin/mcp", .cwd = "/p/one", .acp = true };
    var y: Server = .{ .name = "web", .command = "/usr/bin/mcp", .cwd = "/p/two", .acp = true };
    try x.owners.append(a, "s_a");
    try y.owners.append(a, "s_b");
    try sup.servers.appendSlice(a, &.{ &user, &db1, &db2, &x, &y });
    try sup.projects.appendSlice(a, &.{ "/p/one", "/p/two" });
    try sup.dirs.put(a, "/p/one", 1);
    try sup.dirs.put(a, "/p/one/", 1); // an alias
    try sup.dirs.put(a, "/p/two", 2);
    const a1: Who = .{ .sid = "s_a", .cwd = "/p/one" };
    const b2: Who = .{ .sid = "s_b", .cwd = "/p/two" };

    try std.testing.expect(sup.serverFor("user", .{}) == &user);
    try std.testing.expect(sup.serverFor("db", .{}) == null);
    try std.testing.expect(sup.serverFor("db", a1) == &db1);
    try std.testing.expect(sup.serverFor("db", .{ .cwd = "/p/one/" }) == &db1);
    try std.testing.expect(sup.serverFor("db", b2) == &db2);
    try std.testing.expect(sup.serverFor("web", .{ .cwd = "/p/one" }) == null);
    try std.testing.expect(sup.serverFor("web", a1) == &x);
    try std.testing.expect(sup.serverFor("web", b2) == &y);
    try std.testing.expect(sup.server("web") == null); // oi mcp: no ACP servers
    try std.testing.expect(sup.server("db") == &db1); // nor other projects'
    // the same definition from another cwd is another server, with its own catalog
    try std.testing.expect(!sameAcpServer(&x, &y));
    const kx = try scopedKey(a, "acp", &x);
    try std.testing.expect(std.mem.startsWith(u8, kx, "acp:web:"));
    try std.testing.expect(!std.mem.eql(u8, kx, try scopedKey(a, "acp", &y)));
    var x2 = x;
    x2.owners = .empty;
    try std.testing.expect(sameAcpServer(&x, &x2));
    try std.testing.expectEqualStrings(kx, try scopedKey(a, "acp", &x2));

    sup.dropSession("s_a");
    try std.testing.expect(sup.serverFor("web", a1) == null);
    try std.testing.expect(sup.anyFor(a1)); // user and db still
    try std.testing.expect(sup.serverFor("web", b2) == &y);
}

test "content envelope" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = try json.parse(a,
        \\{"content":[
        \\ {"type":"text","text":"hello"},
        \\ {"type":"image","mimeType":"image/png","data":"iVBORw0KGgo="},
        \\ {"type":"image","mimeType":"image/svg+xml","data":"PHN2Zy8+"},
        \\ {"type":"audio","mimeType":"audio/wav","data":"UklGRg=="},
        \\ {"type":"resource","resource":{"uri":"file:///a.txt","mimeType":"text/plain","text":"file body"}},
        \\ {"type":"resource","resource":{"uri":"file:///logo.gif","mimeType":"image/gif","blob":"R0lGODlh"}},
        \\ {"type":"resource","resource":{"uri":"file:///x.bin","mimeType":"application/zip","blob":"AAECAw=="}},
        \\ {"type":"resource_link","uri":"file:///big.log","name":"big log"}
        \\]}
    );
    const env = try json.parse(a, try renderToolResult(a, res));
    try std.testing.expectEqualStrings("hello\n[image: image/svg+xml]\n[audio: audio/wav]\nfile body\n[resource file:///x.bin: application/zip, 4 bytes]\nfile:///big.log (big log)", json.str(env, "content"));
    const imgs = json.arr(env, "images");
    try std.testing.expectEqual(@as(usize, 2), imgs.len);
    try std.testing.expectEqualStrings("image/png", json.str(imgs[0], "media_type"));
    try std.testing.expectEqualStrings("iVBORw0KGgo=", json.str(imgs[0], "data"));
    try std.testing.expectEqualStrings("image/gif", json.str(imgs[1], "media_type"));

    // text only: no images key; structuredContent fallback
    try std.testing.expectEqualStrings("{\"content\":\"ok\"}", try renderToolResult(a, try json.parse(a, "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}")));
    try std.testing.expectEqualStrings("{\"content\":\"{\\\"n\\\":1}\"}", try renderToolResult(a, try json.parse(a, "{\"content\":[],\"structuredContent\":{\"n\":1}}")));

    const many = try json.parse(a, try renderResourceContents(a, try json.parse(a, "{\"contents\":[{\"uri\":\"mem://a\",\"text\":\"A\"},{\"uri\":\"mem://b\",\"text\":\"B\"}]}")));
    try std.testing.expectEqualStrings("--- mem://a\nA\n--- mem://b\nB", json.str(many, "content"));
    const one = try json.parse(a, try renderResourceContents(a, try json.parse(a, "{\"contents\":[{\"uri\":\"mem://a\",\"text\":\"A\"}]}")));
    try std.testing.expectEqualStrings("A", json.str(one, "content"));

    const p = try json.parse(a, try renderPrompt(a, try json.parse(a,
        \\{"messages":[{"role":"user","content":{"type":"text","text":"review this"}},
        \\ {"role":"assistant","content":{"type":"image","mimeType":"image/jpeg","data":"/9j/"}}]}
    )));
    const msgs = json.arr(p, "messages");
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    try std.testing.expectEqualStrings("review this", json.str(msgs[0], "text"));
    try std.testing.expectEqualStrings("assistant", json.str(msgs[1], "role"));
    try std.testing.expectEqualStrings("image/jpeg", json.str(json.arr(p, "images")[0], "media_type"));
}

test fileUri {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("file:///home/me/my%20project", try fileUri(a, "/home/me/my project"));
    try std.testing.expectEqualStrings("file:///C:/src/oi", try fileUri(a, "C:\\src\\oi"));
}

test "MCP 2026-07-28 header encoding (SEP-2243)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Spec Value Encoding table examples
    try std.testing.expectEqualStrings("us-west1", try encodeHeaderValue(a, "us-west1"));
    try std.testing.expectEqualStrings("=?base64?SGVsbG8sIOS4lueVjA==?=", try encodeHeaderValue(a, "Hello, 世界"));
    try std.testing.expectEqualStrings("=?base64?IHBhZGRlZCA=?=", try encodeHeaderValue(a, " padded "));
    try std.testing.expectEqualStrings("=?base64?bGluZTEKbGluZTI=?=", try encodeHeaderValue(a, "line1\nline2"));
    try std.testing.expectEqualStrings("=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=", try encodeHeaderValue(a, "=?base64?literal?="));
    // Internal spaces are valid RFC 9110 field-values
    try std.testing.expectEqualStrings("hello world", try encodeHeaderValue(a, "hello world"));

    // RFC 9110 token validation for x-mcp-header names
    try std.testing.expect(isValidHeaderToken("Region"));
    try std.testing.expect(isValidHeaderToken("Tenant-Id_1"));
    try std.testing.expect(!isValidHeaderToken(""));
    try std.testing.expect(!isValidHeaderToken("Bad Name"));
    try std.testing.expect(!isValidHeaderToken("Bad:Name"));
    try std.testing.expect(!isValidHeaderToken("Bad\r\nName"));
}

test "MCP 2026-07-28 x-mcp-header validation and extraction" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Valid: top-level and nested properties, primitive types string/integer/boolean, plus unrelated 2020-12 keywords
    const good_schema =
        \\{"type":"object","$defs":{"X":{"type":"string"}},"properties":{
        \\  "region":{"type":"string","x-mcp-header":"Region"},
        \\  "opts":{"type":"object","properties":{
        \\    "limit":{"type":"integer","x-mcp-header":"Limit"},
        \\    "dryRun":{"type":"boolean","x-mcp-header":"Dry-Run"}
        \\  }},
        \\  "optional":{"type":"string","x-mcp-header":"Optional"},
        \\  "choice":{"oneOf":[{"type":"string"},{"type":"integer"}]}
        \\}}
    ;
    const good_v = try json.parse(a, good_schema);
    const parsed = switch (try extractSchemaHeaders(a, good_v)) {
        .ok => |m| m,
        .invalid => |r| {
            std.debug.print("unexpected invalid: {s}\n", .{r});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 4), parsed.len);

    const args = try json.parse(a, "{\"region\":\"us-west1\",\"opts\":{\"limit\":42,\"dryRun\":true},\"optional\":null}");
    const hdrs = try buildParamHeaders(a, good_schema, args);
    try std.testing.expectEqual(@as(usize, 3), hdrs.len);
    var got_region = false;
    var got_limit = false;
    var got_dry = false;
    for (hdrs) |h| {
        if (std.mem.eql(u8, h.name, "Mcp-Param-Region") and std.mem.eql(u8, h.value, "us-west1")) got_region = true;
        if (std.mem.eql(u8, h.name, "Mcp-Param-Limit") and std.mem.eql(u8, h.value, "42")) got_limit = true;
        if (std.mem.eql(u8, h.name, "Mcp-Param-Dry-Run") and std.mem.eql(u8, h.value, "true")) got_dry = true;
    }
    try std.testing.expect(got_region and got_limit and got_dry);

    // Invalid cases that MUST be rejected
    const bad_schemas = [_][]const u8{
        // number is forbidden
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"x-mcp-header\":\"X\"}}}",
        // case-insensitive duplicate
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"b\":{\"type\":\"string\",\"x-mcp-header\":\"region\"}}}",
        // empty header name
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"\"}}}",
        // invalid token (space / newline)
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Bad Header\"}}}",
        // inside items (array)
        "{\"type\":\"object\",\"properties\":{\"arr\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"x-mcp-header\":\"Item\"}}}}",
        // inside oneOf
        "{\"type\":\"object\",\"oneOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"A\"}}}]}",
        // inside $defs
        "{\"type\":\"object\",\"$defs\":{\"Sub\":{\"type\":\"string\",\"x-mcp-header\":\"Sub\"}}}",
        // with $ref
        "{\"type\":\"object\",\"properties\":{\"a\":{\"$ref\":\"#/$defs/S\",\"type\":\"string\",\"x-mcp-header\":\"A\"}}}",
        // root itself
        "{\"type\":\"string\",\"x-mcp-header\":\"Root\"}",
    };
    for (bad_schemas, 0..) |bs, i| {
        const res = try extractSchemaHeaders(a, try json.parse(a, bs));
        if (res == .ok) {
            std.debug.print("bad schema {d} was accepted: {s}\n", .{ i, bs });
            return error.TestUnexpectedResult;
        }
    }
}

test "MCP 2026-07-28 meta injection, MRTR params, and oauth CIMD config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m1 = try json.parse(a, try injectModernMeta(a, "{}", "2026-07-28"));
    const meta1 = json.get(m1, "_meta").?;
    try std.testing.expectEqualStrings("2026-07-28", json.str(meta1, "io.modelcontextprotocol/protocolVersion"));
    try std.testing.expectEqualStrings("oi", json.str(json.get(meta1, "io.modelcontextprotocol/clientInfo").?, "name"));
    const caps1 = json.get(meta1, "io.modelcontextprotocol/clientCapabilities").?;
    try std.testing.expect(json.get(caps1, "roots") != null);
    try std.testing.expect(json.get(json.get(caps1, "extensions").?, "io.modelcontextprotocol/tasks") != null);

    const m2 = try json.parse(a, try injectModernMeta(a, "{\"name\":\"foo\",\"arguments\":{\"a\":1}}", "2026-07-28"));
    try std.testing.expectEqualStrings("foo", json.str(m2, "name"));
    try std.testing.expectEqualStrings("2026-07-28", json.str(json.get(m2, "_meta").?, "io.modelcontextprotocol/protocolVersion"));

    const mrtr = try json.parse(a, try buildMrtrParams(a, "{\"name\":\"t\",\"arguments\":{}}", "{\"r1\":{\"roots\":[]}}", "opaque-blob"));
    try std.testing.expectEqualStrings("t", json.str(mrtr, "name"));
    try std.testing.expectEqualStrings("opaque-blob", json.str(mrtr, "requestState"));
    try std.testing.expect(json.get(json.get(mrtr, "inputResponses").?, "r1") != null);

    // OAuth client_metadata_url config validation
    var sup: Supervisor = .{};
    try std.testing.expect((try sup.addServer(a, "cimd-ok", try json.parse(a, "{\"url\":\"https://x.test/mcp\",\"oauth\":{\"client_metadata_url\":\"https://app.example.com/client.json\",\"issuer\":\"https://as.example.com\"}}"))) == null);
    try std.testing.expectEqualStrings("https://app.example.com/client.json", sup.server("cimd-ok").?.oauth.client_metadata_url);
    try std.testing.expectEqualStrings("https://as.example.com", sup.server("cimd-ok").?.oauth.issuer);
    try std.testing.expect((try sup.addServer(a, "cimd-bad", try json.parse(a, "{\"url\":\"https://x.test/mcp\",\"oauth\":{\"client_metadata_url\":\"https://app.example.com\"}}"))) != null);
}
