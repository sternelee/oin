//! Sub-agents: an agent delegates a task to a child agent through the
//! `agent` tool. The child runs its own Turn in its own session (linked to
//! the parent's in the store), under a narrower Scope: its profile's tool
//! allowlist, permission ceiling, write roots, model and step budget. Only
//! its final report returns to the parent, taint-framed.
//!
//! A child is either
//! - foreground: the parent's tool call settles when the child finishes,
//!   so several `agent` calls in one turn run in parallel; or
//! - background: the call returns at once, and the report is delivered to
//!   the parent session as an `agent_report` event at its next step boundary
//!   (or starts a turn there when the parent is idle).
//!
//! Context is `fresh` (the child sees only its task) or `fork`: the child's
//! session starts on the parent's assistant event, so the parent's whole
//! conversation is its context, copied nowhere, and its requests reuse the
//! parent's system prompt and tools byte for byte (a prompt-cache hit).
//! With `isolation: "worktree"` a child works in its own git worktree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const config = @import("config.zig");
const dispatch = @import("dispatch.zig");
const agent = @import("agent.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const Turn = @import("Turn.zig");
const catalog = @import("catalog.zig");
const replay = @import("replay.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const tool_name = "agent";

// ---- profiles ---------------------------------------------------------------------

pub const Context = enum { fresh, fork };

pub const Profile = struct {
    name: []const u8,
    description: []const u8,
    /// Tool allowlist; null = the parent's tools (minus `agent` unless `spawn`).
    tools: ?[]const []const u8 = null,
    /// Permission ceiling; null = inherit the parent's mode.
    mode: ?config.PermissionMode = null,
    /// "provider/model"; "" = the parent's model.
    model: []const u8 = "",
    effort: []const u8 = "",
    max_steps: u32 = 50,
    /// May start sub-agents of its own (still bounded by subagent_max_depth).
    spawn: bool = false,
    context: Context = .fresh,
    /// Run in a git worktree by default.
    worktree: bool = false,
    /// Run in the background by default.
    background: bool = false,
    network: bool = true,
    /// Appended to the child's system prompt.
    body: []const u8 = "",
    /// Where it came from: "builtin", a file path, or "plugin:<name>".
    source: []const u8 = "builtin",
    /// Plugin handle that registered it (0 = not a plugin).
    owner: u32 = 0,
};

const builtins = [_]Profile{
    .{
        .name = "general",
        .description = "your tools and permissions (research, a focused fix, a review)",
    },
    .{
        .name = "explore",
        .description = "read-only codebase search: where is X, how does Y work",
        .tools = &.{ "read", "grep", "glob", "bash", "tool_search", "codemode", "web_fetch", "web_search" },
        .mode = .read_only,
        .effort = "low",
        .max_steps = 40,
        .body =
        \\You search and read; you never modify files. Use grep and glob rather than reading whole directories, and read only the parts of files you need. Quote the exact lines your conclusions rest on, with paths and line numbers.
        ,
    },
};

/// The internal profile a `/swarm` worker runs under. It is not listed as an
/// agent type: only the user's `/swarm` command starts these.
const swarm_profile: Profile = .{
    .name = "swarm",
    .description = "a temporary parallel session in the shared workspace",
    .worktree = false,
    .background = true,
    .max_steps = 80,
    .body =
    \\You are a swarm worker: you work in the same working tree and branch as the parent and other swarm sessions, on one task. Changes are live immediately; do not commit, push, reset, checkout or switch branches.
    \\The harness watches the files you read. If another agent changes one of them, you will receive a notice before your next step: re-read the file and reconcile your edit with the new contents. When two edits overlap, the harness may three-way merge them; if it tells you a resolver was started, do not edit that file until the resolver finishes. If conflict markers remain without a resolver, resolve them in place instead of discarding one side.
    \\Make focused changes and verify them. Finish with a concise report: what changed, how you verified it, and anything left open.
    ,
};

/// The internal profile that resolves shared-workspace conflicts.
const swarm_resolver_profile: Profile = .{
    .name = "swarm-resolver",
    .description = "resolves conflicts between parallel swarm edits",
    .max_steps = 20,
    .body =
    \\You resolve merge conflicts created when parallel swarm sessions edited the same workspace. The files named in your task contain conflict markers. Combine both sides' intent, edit only the listed files, remove every <<<<<<<, |||||||, ======= and >>>>>>> marker, run the relevant checks, and report what you resolved. Never discard one side without a technical reason. Do not commit, push or switch branches.
    ,
};

/// Parses a profile file: `---` frontmatter (`key: value`, `key: [a, b]`)
/// then the instructions. Strings are allocated in `a`.
pub fn parseProfile(a: Allocator, name_default: []const u8, text: []const u8, diag: *[]const u8) !Profile {
    var p: Profile = .{ .name = name_default, .description = "" };
    var body = text;
    var t = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, t, "---")) {
        t = t[3..];
        const end = std.mem.find(u8, t, "\n---") orelse {
            diag.* = "unterminated frontmatter (no closing ---)";
            return error.Invalid;
        };
        const front = t[0..end];
        body = t[end + 4 ..];
        if (std.mem.findScalar(u8, body, '\n')) |nl| body = body[nl + 1 ..] else body = "";
        var lines = std.mem.splitScalar(u8, front, '\n');
        while (lines.next()) |raw| {
            const line = util.trimSpace(raw);
            if (line.len == 0 or line[0] == '#') continue;
            const colon = std.mem.findScalar(u8, line, ':') orelse {
                diag.* = try std.fmt.allocPrint(a, "expected key: value, got \"{s}\"", .{util.firstLine(line, 60)});
                return error.Invalid;
            };
            const key = util.trimSpace(line[0..colon]);
            const val = unquote(util.trimSpace(line[colon + 1 ..]));
            try applyKey(a, &p, key, val, diag);
        }
    }
    p.body = try a.dupe(u8, util.trimSpace(body));
    if (!validName(p.name)) {
        diag.* = try std.fmt.allocPrint(a, "invalid agent name \"{s}\" (use [a-z0-9_-])", .{p.name});
        return error.Invalid;
    }
    if (p.description.len == 0) {
        diag.* = "description is required";
        return error.Invalid;
    }
    return p;
}

fn applyKey(a: Allocator, p: *Profile, key: []const u8, val: []const u8, diag: *[]const u8) !void {
    const eql = std.mem.eql;
    if (eql(u8, key, "name")) {
        p.name = try a.dupe(u8, val);
    } else if (eql(u8, key, "description")) {
        p.description = try a.dupe(u8, val);
    } else if (eql(u8, key, "tools")) {
        if (eql(u8, val, "inherit") or val.len == 0) return;
        p.tools = try parseList(a, val);
    } else if (eql(u8, key, "mode") or eql(u8, key, "permission_mode")) {
        if (eql(u8, val, "inherit")) return;
        p.mode = config.PermissionMode.parse(val) orelse {
            diag.* = try std.fmt.allocPrint(a, "mode must be inherit, ask, auto, yolo or read-only (got \"{s}\")", .{val});
            return error.Invalid;
        };
    } else if (eql(u8, key, "model")) {
        if (!eql(u8, val, "inherit")) p.model = try a.dupe(u8, val);
    } else if (eql(u8, key, "effort")) {
        if (!eql(u8, val, "inherit")) p.effort = try a.dupe(u8, val);
    } else if (eql(u8, key, "max_steps") or eql(u8, key, "steps")) {
        p.max_steps = std.fmt.parseInt(u32, val, 10) catch {
            diag.* = "max_steps must be a positive integer";
            return error.Invalid;
        };
    } else if (eql(u8, key, "spawn")) {
        p.spawn = try parseBool(val, diag);
    } else if (eql(u8, key, "background")) {
        p.background = try parseBool(val, diag);
    } else if (eql(u8, key, "network")) {
        p.network = try parseBool(val, diag);
    } else if (eql(u8, key, "context")) {
        p.context = std.meta.stringToEnum(Context, val) orelse {
            diag.* = "context must be fresh or fork";
            return error.Invalid;
        };
    } else if (eql(u8, key, "isolation")) {
        if (eql(u8, val, "worktree")) {
            p.worktree = true;
        } else if (!eql(u8, val, "none")) {
            diag.* = "isolation must be none or worktree";
            return error.Invalid;
        }
    } else {
        diag.* = try std.fmt.allocPrint(a, "unknown key \"{s}\"", .{key});
        return error.Invalid;
    }
}

fn parseBool(val: []const u8, diag: *[]const u8) !bool {
    if (std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "yes")) return true;
    if (std.mem.eql(u8, val, "false") or std.mem.eql(u8, val, "no")) return false;
    diag.* = "expected true or false";
    return error.Invalid;
}

fn unquote(v: []const u8) []const u8 {
    if (v.len >= 2 and ((v[0] == '"' and v[v.len - 1] == '"') or (v[0] == '\'' and v[v.len - 1] == '\''))) return v[1 .. v.len - 1];
    return v;
}

/// `[a, b]` or `a, b` (quotes optional).
fn parseList(a: Allocator, val: []const u8) ![]const []const u8 {
    var v = val;
    if (v.len >= 2 and v[0] == '[' and v[v.len - 1] == ']') v = v[1 .. v.len - 1];
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |item| {
        const x = unquote(util.trimSpace(item));
        if (x.len > 0) try out.append(a, try a.dupe(u8, x));
    }
    return out.items;
}

fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 64) return false;
    for (n) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    return true;
}

// ---- swarm sessions ---------------------------------------------------------------

/// A `/swarm` request waiting for the next pump tick.
pub const SwarmRequest = struct {
    id: []const u8,
    parent_sid: []const u8,
    task: []const u8,
    description: []const u8,

    fn destroy(q: *const SwarmRequest, k: *Kernel) void {
        k.gpa.free(q.id);
        k.gpa.free(q.parent_sid);
        k.gpa.free(q.task);
        k.gpa.free(q.description);
    }
};

pub const SwarmState = enum { queued, running, done, failed };

/// One temporary parallel session started by `/swarm`. It runs as a normal
/// background child in the same working directory and branch as its parent;
/// when it finishes its report is delivered to the parent session.
pub const SwarmEntry = struct {
    k: *Kernel,
    arena: std.heap.ArenaAllocator,
    request_id: []const u8,
    /// The child session id ("" until it starts).
    id: []const u8,
    parent_sid: []const u8,
    description: []const u8,
    cwd: []const u8 = "",
    state: SwarmState = .queued,
    report: []const u8 = "",
    footer: []const u8 = "",
    stop_reason: []const u8 = "",
    err: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    cache_read: i64 = 0,
    cost_usd: f64 = 0,
    report_event: []const u8 = "",
    delivered: bool = false,
    /// The user stopped it; the partial report is still delivered.
    stopped: bool = false,
    /// When the worker settled (monotonic ms): settled entries are kept for
    /// `/swarm status` and the HTTP listing, then pruned.
    ended_ms: i64 = 0,
    /// Delivery attempts that failed to record the report (bounded retries).
    deliver_tries: u8 = 0,

    fn create(k: *Kernel, req: *const SwarmRequest) !*SwarmEntry {
        const e = try k.gpa.create(SwarmEntry);
        errdefer e.destroy(k);
        e.* = .{ .k = k, .arena = .init(k.gpa), .request_id = "", .id = "", .parent_sid = "", .description = "" };
        const a = e.arena.allocator();
        e.request_id = try a.dupe(u8, req.id);
        e.parent_sid = try a.dupe(u8, req.parent_sid);
        e.description = try a.dupe(u8, req.description);
        return e;
    }

    fn destroy(e: *SwarmEntry, k: *Kernel) void {
        e.arena.deinit();
        k.gpa.destroy(e);
    }
};

/// What one session last saw in a shared workspace file.
const SeenFile = struct {
    sid: []const u8,
    cwd: []const u8,
    path: []const u8,
    hash: []const u8,
};

/// The result of recording a write for shared-workspace coordination.
pub const WriteOutcome = struct {
    /// A message for the writer's tool result ("" when nothing happened).
    note: []const u8 = "",
    /// The file's hash after any automatic three-way merge ("" to leave the
    /// recorded hash unchanged).
    after_hash: []const u8 = "",
};

// ---- registry ---------------------------------------------------------------------

/// Kernel-wide sub-agent state (main thread): profiles and live children.
pub const Registry = struct {
    /// Owns file-loaded profiles (reset by `loadProfiles`).
    arena: ?std.heap.ArenaAllocator = null,
    /// Owns plugin-registered profiles.
    plugin_arena: ?std.heap.ArenaAllocator = null,
    profiles: std.ArrayList(Profile) = .empty,
    children: std.ArrayList(*Child) = .empty,
    running: u32 = 0,
    /// `/swarm` requests waiting for a pump tick to start.
    swarm_requests: std.ArrayList(SwarmRequest) = .empty,
    /// Live and recently finished swarm sessions (in memory, per process).
    swarms: std.ArrayList(*SwarmEntry) = .empty,
    /// What live swarm sessions last read, for shared-workspace notices
    /// and stale-write merges.
    seen: std.ArrayList(SeenFile) = .empty,
    /// `swarmTick` is on the stack (an emit may pump the TUI).
    swarm_ticking: bool = false,

    /// Built-ins, then ~/.config/oi/agents/*.md, then <cwd>/.oi/agents/*.md;
    /// a later profile replaces an earlier one of the same name. Plugin
    /// profiles are kept.
    pub fn loadProfiles(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.arena = .init(k.gpa);
        const a = r.arena.?.allocator();
        var keep: std.ArrayList(Profile) = .empty;
        for (r.profiles.items) |p| if (p.owner != 0) keep.append(k.gpa, p) catch {};
        r.profiles.clearRetainingCapacity();
        for (builtins) |p| r.put(k, p);
        const dirs = [_][]const u8{
            util.join(a, &.{ util.configHome(a, k.env) catch "", "agents" }) catch "",
            util.join(a, &.{ k.cfg.cwd, ".oi", "agents" }) catch "",
        };
        for (dirs) |dir| loadDir(r, k, a, dir);
        for (keep.items) |p| r.put(k, p);
        keep.deinit(k.gpa);
    }

    fn loadDir(r: *Registry, k: *Kernel, a: Allocator, dir: []const u8) void {
        var d = Io.Dir.cwd().openDir(k.io, dir, .{ .iterate = true }) catch return;
        defer d.close(k.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(k.io) catch null) |e| {
            if (e.kind == .directory or !std.mem.endsWith(u8, e.name, ".md")) continue;
            names.append(a, a.dupe(u8, e.name) catch continue) catch {};
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (names.items) |n| {
            const path = util.join(a, &.{ dir, n }) catch continue;
            const text = util.readFile(a, k.io, path, 1 << 20) orelse continue;
            var why: []const u8 = "";
            var p = parseProfile(a, n[0 .. n.len - 3], text, &why) catch {
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(a, "agent profile {s}: {s}", .{ path, why }) catch "invalid agent profile", .is_error = true });
                continue;
            };
            p.source = path;
            r.put(k, p);
        }
    }

    fn put(r: *Registry, k: *Kernel, p: Profile) void {
        for (r.profiles.items) |*x| if (std.mem.eql(u8, x.name, p.name)) {
            x.* = p;
            return;
        };
        r.profiles.append(k.gpa, p) catch {};
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Profile {
        for (r.profiles.items) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    /// `oi.registerAgent(spec)` from a plugin; swept by `removeOwned`.
    pub fn addPluginProfile(r: *Registry, k: *Kernel, owner: u32, plugin: []const u8, spec: json.Value) ?[]const u8 {
        if (r.plugin_arena == null) r.plugin_arena = .init(k.gpa);
        const a = r.plugin_arena.?.allocator();
        var p: Profile = .{
            .name = a.dupe(u8, json.str(spec, "name")) catch return "out of memory",
            .description = a.dupe(u8, json.str(spec, "description")) catch return "out of memory",
            .body = a.dupe(u8, json.str(spec, "prompt")) catch return "out of memory",
            .source = std.fmt.allocPrint(a, "plugin:{s}", .{plugin}) catch "plugin",
            .owner = owner,
        };
        if (!validName(p.name)) return "registerAgent: name must match [a-z0-9_-]+";
        if (p.description.len == 0) return "registerAgent: description is required";
        var why: []const u8 = "";
        inline for (.{ "mode", "model", "effort", "context", "isolation" }) |key| {
            const v = json.str(spec, key);
            if (v.len > 0) applyKey(a, &p, key, a.dupe(u8, v) catch "", &why) catch return why;
        }
        if (json.get(spec, "tools")) |tv| if (tv == .array) {
            var list: std.ArrayList([]const u8) = .empty;
            for (tv.array.items) |x| if (json.asStr(x)) |s| list.append(a, a.dupe(u8, s) catch continue) catch {};
            p.tools = list.items;
        };
        const steps = json.int(spec, "max_steps");
        if (steps > 0) p.max_steps = @intCast(@min(steps, 10_000));
        p.spawn = json.boolean(spec, "spawn");
        p.background = json.boolean(spec, "background");
        p.network = json.boolOr(spec, "network", true);
        r.put(k, p);
        return null;
    }

    /// Drops a plugin's profiles (on unload). Built-ins or files it shadowed
    /// come back on the next `loadProfiles`.
    pub fn removeOwned(r: *Registry, k: *Kernel, owner: u32) void {
        var i = r.profiles.items.len;
        var removed = false;
        while (i > 0) {
            i -= 1;
            if (r.profiles.items[i].owner == owner) {
                _ = r.profiles.orderedRemove(i);
                removed = true;
            }
        }
        if (removed) r.loadProfiles(k);
    }

    pub fn queued(r: *const Registry) usize {
        var n: usize = 0;
        for (r.children.items) |c| n += @intFromBool(c.state == .queued);
        return n;
    }

    /// Starts queued children while there is capacity (every pump tick),
    /// then starts queued swarms and delivers finished swarm reports.
    pub fn tick(r: *Registry, k: *Kernel) void {
        if (r.children.items.len > 0) {
            var i: usize = 0;
            while (i < r.children.items.len) : (i += 1) {
                const c = r.children.items[i];
                if (c.state == .queued) {
                    if (c.scope.cancel.requested()) {
                        c.state = .running; // so finish() accounts it
                        r.running += 1;
                        // finishing may remove it from the list: the rest waits a tick
                        return c.finishWith(.{ .stop_reason = "cancelled" }, "");
                    }
                    if (r.running >= k.cfg.subagent_max_parallel) break;
                    c.run();
                }
            }
        }
        swarmTick(r, k);
    }

    /// Children (live in this process) of a session.
    pub fn childrenOf(r: *const Registry, a: Allocator, sid: []const u8) []const *Child {
        var out: std.ArrayList(*Child) = .empty;
        for (r.children.items) |c| {
            if (std.mem.eql(u8, c.parent_sid, sid)) out.append(a, c) catch {};
        }
        return out.items;
    }

    /// True while a session has background children that are still running
    /// or whose reports are not delivered yet, or swarm work that must finish
    /// before the session is idle.
    pub fn pendingFor(r: *const Registry, sid: []const u8) bool {
        for (r.children.items) |c| {
            if (c.background and std.mem.eql(u8, c.parent_sid, sid)) return true;
        }
        for (r.swarms.items) |e| {
            if (!e.delivered and std.mem.eql(u8, e.parent_sid, sid)) return true;
        }
        for (r.swarm_requests.items) |q| {
            if (std.mem.eql(u8, q.parent_sid, sid)) return true;
        }
        return false;
    }

    /// True while any swarm has queued work or an undelivered report
    /// (clients keep pumping; swarms run while the parent is busy).
    pub fn swarmActive(r: *const Registry) bool {
        if (r.swarm_ticking) return true;
        if (r.swarm_requests.items.len > 0) return true;
        for (r.children.items) |c| if (c.conflict_path.len > 0) return true;
        for (r.swarms.items) |e| if (!e.delivered) return true;
        return false;
    }

    pub fn deinit(r: *Registry, k: *Kernel) void {
        for (r.children.items) |c| c.scope.cancel.set();
        // their turns can no longer settle (the kernel is closing)
        for (r.children.items) |c| c.destroy();
        r.children.deinit(k.gpa);
        for (r.swarms.items) |e| e.destroy(k);
        r.swarms.deinit(k.gpa);
        for (r.swarm_requests.items) |q| q.destroy(k);
        r.swarm_requests.deinit(k.gpa);
        for (r.seen.items) |s| {
            k.gpa.free(s.sid);
            k.gpa.free(s.cwd);
            k.gpa.free(s.path);
            k.gpa.free(s.hash);
        }
        r.seen.deinit(k.gpa);
        r.profiles.deinit(k.gpa);
        if (r.arena) |*ar| ar.deinit();
        if (r.plugin_arena) |*ar| ar.deinit();
    }
};

/// True when `s` should be offered the `agent` tool.
pub fn offered(k: *const Kernel, s: *const Scope) bool {
    return k.cfg.subagents != .off and s.canSpawn() and k.agents.profiles.items.len > 0;
}

/// The `agent` tool's schema, listing the profiles (kernel-stable order).
pub fn toolSchema(k: *Kernel, a: Allocator) Allocator.Error!json.Value {
    const profiles = k.agents.profiles.items;
    var desc: std.ArrayList(u8) = .empty;
    try desc.appendSlice(a, "Delegate a self-contained task to a sub-agent (sees only `task`, returns one report; parallel within a turn). Use for broad searches or independent work; do small lookups yourself. Parallel writers need disjoint files or isolation \"worktree\". background reports arrive later. Follow up: {to, task} or {to, stop: true}.");
    if (k.cfg.subagents == .explicit) try desc.appendSlice(a, " Only use this tool when the user explicitly asks for sub-agents or delegation.");
    try desc.appendSlice(a, "\nTypes:");
    const terse = profiles.len > 8;
    for (profiles) |p| {
        if (terse) {
            try desc.print(a, " {s}", .{p.name});
        } else try desc.print(a, "\n- {s}: {s}", .{ p.name, util.firstLine(p.description, 160) });
    }
    var names = json.emptyArray(a);
    for (profiles) |p| try json.push(&names, .{ .string = p.name });
    const schema = try json.object(a, .{
        .type = "object",
        .properties = .{
            .description = .{ .type = "string", .description = "3-6 words for the user" },
            .task = .{ .type = "string", .description = "complete instructions: goal, paths, constraints, what to report" },
            .type = try json.object(a, .{ .type = "string", .@"enum" = names }),
            .effort = try json.object(a, .{ .type = "string", .@"enum" = try json.from(a, @as([]const []const u8, &config.effort_levels)) }),
            .context = .{ .type = "string", .@"enum" = .{ "fresh", "fork" }, .description = "fork: start from this whole conversation" },
            .background = .{ .type = "boolean" },
            .isolation = .{ .type = "string", .@"enum" = .{ "none", "worktree" } },
            .output_schema = .{ .type = "object", .description = "JSON Schema for a structured report" },
            .to = .{ .type = "string" },
            .stop = .{ .type = "boolean" },
        },
        .required = .{"task"},
    });
    return json.object(a, .{ .name = tool_name, .description = desc.items, .input_schema = schema });
}

// ---- children ---------------------------------------------------------------------

pub const Child = struct {
    k: *Kernel,
    arena: std.heap.ArenaAllocator,
    /// The child's session id.
    id: []const u8,
    parent_sid: []const u8,
    call_id: []const u8,
    agent: []const u8,
    description: []const u8,
    /// Retained until destroy.
    scope: *Scope,
    /// The parent scope's call that waits for the report (foreground).
    cont: Cont = .none,
    background: bool,
    state: enum { queued, running, done } = .queued,
    /// User message that starts the turn (null: the first event is recorded).
    text: ?[]const u8,
    schema: []const u8 = "",
    worktree: []const u8 = "",
    worktree_base: []const u8 = "",
    /// A `/swarm` worker: its report is delivered directly from the shared
    /// workspace (there is no worktree to merge).
    swarm: bool = false,
    /// A shared-workspace conflict resolver: finishWith checks the file
    /// instead of delivering a normal report.
    conflict_path: []const u8 = "",
    conflict_sids: []const []const u8 = &.{},
    turn: ?*Turn = null,
    /// Monotonic start time of the child's run (0 while queued).
    started_ms: i64 = 0,
    result: agent.TurnResult = .{},
    /// Follow-up tasks waiting for the next step boundary (steer events).
    steer: std.ArrayList([]const u8) = .empty,
    /// The background report waits for delivery.
    report_event: []const u8 = "",
    delivered: bool = false,

    fn run(c: *Child) void {
        const k = c.k;
        c.state = .running;
        c.started_ms = util.monoMs(k.io);
        k.agents.running += 1;
        k.emitFor(c.scope, .{ .kind = .agent_start, .text = c.description, .tool_name = c.agent, .raw = c.text orelse "" });
        c.turn = Turn.start(k, c.scope, .{ .text = c.text, .on_done = .init(c, turnDone) }) catch |e| {
            c.turn = null;
            return c.finishWith(.{ .stop_reason = "error" }, switch (e) {
                error.Busy => "the agent is already running",
                error.OutOfMemory => "out of memory",
                error.Store => k.store.errmsg(),
            });
        };
    }

    fn turnDone(c: *Child, _: *Kernel, _: Result) void {
        const t = c.turn.?;
        c.turn = null;
        const r = t.result;
        const err = c.arena.allocator().dupe(u8, r.err) catch "";
        var res = r;
        res.stop_reason = c.arena.allocator().dupe(u8, r.stop_reason) catch "error";
        res.err = err;
        t.destroy();
        c.finishWith(res, err);
    }

    /// The child's turn ended (or never started): build the report, then
    /// settle the parent's call or queue the background delivery.
    fn finishWith(c: *Child, res: agent.TurnResult, err: []const u8) void {
        const k = c.k;
        c.state = .done;
        c.result = res;
        if (c.conflict_path.len > 0) {
            k.agents.running -|= 1;
            return conflictResolverDone(c, res, err);
        }
        if (c.swarm) {
            k.agents.running -|= 1;
            return swarmWorkerDone(c, res, err);
        }
        k.agents.running -|= 1;
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var report = lastReport(k, a, c.id);
        if (report.len == 0) report = if (err.len > 0) err else "(the agent produced no report)";
        if (c.schema.len > 0 and !looksLikeJson(a, report)) {
            report = std.fmt.allocPrint(a, "{s}\n(note: the report is not valid JSON for the requested output_schema)", .{report}) catch report;
        }
        if (c.worktree.len > 0) report = worktreeSummary(k, a, c, report);
        const ok = std.mem.eql(u8, res.stop_reason, "end_turn") or std.mem.eql(u8, res.stop_reason, "max_steps") or
            std.mem.eql(u8, res.stop_reason, "stop_sequence") or std.mem.eql(u8, res.stop_reason, "max_tokens");
        const footer_text = c.footer(a, res) catch "";
        k.emitFor(c.scope, .{ .kind = .agent_end, .text = res.stop_reason, .tool_name = c.agent, .is_error = !ok, .tokens_in = res.tokens_in, .tokens_out = res.tokens_out, .cost_usd = res.cost_usd });
        // the parent pays for its children
        if (c.scope.parent) |p| if (p.turn) |pt| @as(*Turn, @ptrCast(@alignCast(pt))).addChildUsage(res);

        const usage = std.fmt.allocPrint(a, "{{\"steps\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cache_read\":{d},\"cost_usd\":{d}}}", .{
            res.steps, res.tokens_in, res.tokens_out, res.cache_read, res.cost_usd,
        }) catch "{}";
        if (!c.background) {
            const out = std.fmt.allocPrint(a, "{{\"report\":{f},\"footer\":{f},\"child\":{f},\"agent\":{f},\"usage\":{s}}}", .{
                json.fmtString(report), json.fmtString(footer_text), json.fmtString(c.id), json.fmtString(c.agent), usage,
            }) catch "{\"report\":\"out of memory\"}";
            const cont = c.cont;
            c.cont = .none;
            c.remove();
            if (cont.func != null) k.complete(cont, .{ .ok = ok, .text = out });
            c.destroy();
            return;
        }
        // background: deliver to the parent session
        c.report_event = std.fmt.allocPrint(c.arena.allocator(), "{{\"agent_id\":{f},\"agent\":{f},\"description\":{f},\"status\":{f},\"report\":{f},\"footer\":{f},\"usage\":{s}}}", .{
            json.fmtString(c.id),   json.fmtString(c.agent),     json.fmtString(c.description), json.fmtString(res.stop_reason),
            json.fmtString(report), json.fmtString(footer_text), usage,
        }) catch "";
        deliver(k, c.parent_sid);
    }

    fn footer(c: *Child, a: Allocator, r: agent.TurnResult) Allocator.Error![]const u8 {
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        var b4: [32]u8 = undefined;
        const elapsed = if (c.started_ms > 0) util.monoMs(c.k.io) - c.started_ms else 0;
        return std.fmt.allocPrint(a, "[agent {s}{s} · {s} · {d} step{s} · {s} · {s} in ({s} cached) / {s} out · ${d:.2} · id {s}]", .{
            c.agent,                             if (c.background) " (background)" else "", r.stop_reason,                       r.steps,
            if (r.steps == 1) "" else "s",       util.humanDuration(&b4, elapsed),          util.humanTokens(&b1, r.tokens_in),  util.humanTokens(&b2, r.cache_read),
            util.humanTokens(&b3, r.tokens_out), r.cost_usd,                                c.id,
        });
    }

    fn remove(c: *Child) void {
        const r = &c.k.agents;
        for (r.children.items, 0..) |x, i| if (x == c) {
            _ = r.children.orderedRemove(i);
            return;
        };
    }

    fn destroy(c: *Child) void {
        const k = c.k;
        if (c.cont.func != null) {
            const cont = c.cont;
            c.cont = .none;
            cont.run(k, .failure("the agent was stopped (shutting down)"));
        }
        c.scope.release();
        c.steer.deinit(k.gpa);
        c.arena.deinit();
        k.gpa.destroy(c);
    }
};

/// Final assistant text on a session's branch (in `a`).
pub fn lastReport(k: *Kernel, a: Allocator, sid: []const u8) []const u8 {
    const path = k.store.headPath(a, sid) catch return "";
    var i = path.len;
    while (i > 0) {
        i -= 1;
        const ev = path[i];
        if (!std.mem.eql(u8, ev.session_id, sid)) break; // a fork's inherited history is not the report
        if (!std.mem.eql(u8, ev.kind, "assistant")) continue;
        const v = json.parseOrNull(a, ev.payload) orelse continue;
        const content = agent.effectiveContent(a, json.get(v, "content") orelse .null) catch continue;
        var out: std.ArrayList(u8) = .empty;
        for (json.items(content)) |blk| {
            if (!std.mem.eql(u8, json.str(blk, "type"), "text")) continue;
            if (out.items.len > 0) out.append(a, '\n') catch {};
            out.appendSlice(a, json.str(blk, "text")) catch {};
        }
        if (util.trimSpace(out.items).len > 0) return util.trimSpace(out.items);
    }
    return "";
}

fn looksLikeJson(a: Allocator, s: []const u8) bool {
    var t = util.trimSpace(s);
    if (std.mem.startsWith(u8, t, "```")) {
        if (std.mem.findScalar(u8, t, '\n')) |nl| t = t[nl + 1 ..];
        if (std.mem.findLast(u8, t, "```")) |e| t = t[0..e];
    }
    return json.parseOrNull(a, util.trimSpace(t)) != null;
}

// ---- the agent tool -----------------------------------------------------------------

/// Runs the `agent` tool. `cont` receives Result.text =
/// {"report","footer","child","agent","usage"} (dispatch frames the report).
pub fn start(k: *Kernel, dc: dispatch.Ctx, input: json.Value, cont: Cont) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parent = dc.scope;
    const to = json.str(input, "to");
    if (to.len > 0) return followUp(k, a, parent, to, input, cont);

    // A plugin starts agents for a running session (oi.agents.spawn); a
    // Codemode script cannot.
    if (dc.origin == .codemode) return k.complete(cont, .failure("sub-agents can only be started by the agent loop or a plugin, not from codemode"));
    if (dc.origin == .plugin and parent.sid.len == 0) return k.complete(cont, .failure("oi.agents.spawn needs the session_id of a running session"));
    if (k.cfg.subagents == .off) return k.complete(cont, .failure("sub-agents are turned off (config: subagents)"));
    if (!parent.canSpawn()) {
        return k.complete(cont, .failure(if (parent.depth >= k.cfg.subagent_max_depth)
            "this agent may not start sub-agents (subagent_max_depth reached)"
        else
            "this agent's profile does not allow starting sub-agents"));
    }
    const task = util.trimSpace(json.str(input, "task"));
    if (task.len == 0) return k.complete(cont, .failure("task is required"));
    const type_name = json.strOr(input, "type", "general");
    const prof = k.agents.find(type_name) orelse {
        var names: std.ArrayList(u8) = .empty;
        for (k.agents.profiles.items, 0..) |p, i| names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", p.name }) catch {};
        return k.complete(cont, .failure(std.fmt.allocPrint(a, "unknown agent type \"{s}\" (known: {s})", .{ type_name, names.items }) catch "unknown agent type"));
    };
    const ctx_name = json.str(input, "context");
    var context: Context = if (ctx_name.len > 0) (std.meta.stringToEnum(Context, ctx_name) orelse
        return k.complete(cont, .failure("context must be fresh or fork"))) else prof.context;
    if (context == .fork and dc.origin != .loop) {
        // a fork continues the parent's own tool call; a plugin has none
        if (ctx_name.len > 0) return k.complete(cont, .failure("context \"fork\" is only for agents the model starts"));
        context = .fresh;
    }
    const iso = json.str(input, "isolation");
    const worktree = if (iso.len > 0) std.mem.eql(u8, iso, "worktree") else prof.worktree;
    const background = if (json.get(input, "background")) |b| (b == .bool and b.bool) else prof.background;
    var description = util.trimSpace(json.str(input, "description"));
    if (description.len == 0) description = util.firstLine(task, 60);

    // the model: the profile's, or the parent's
    var model = parent.model;
    if (prof.model.len > 0 and context == .fresh) {
        model = k.catalog.resolve(prof.model) orelse
            return k.complete(cont, .failure(std.fmt.allocPrint(a, "agent {s}: unknown model \"{s}\"", .{ prof.name, prof.model }) catch "unknown model"));
    }
    const effort_in = json.str(input, "effort");
    if (effort_in.len > 0) {
        const valid = for (config.effort_levels) |lvl| {
            if (std.mem.eql(u8, lvl, effort_in)) break true;
        } else false;
        if (!valid) return k.complete(cont, .failure("effort must be one of none, minimal, low, medium, high, xhigh, max"));
    }
    const schema_text: []const u8 = if (json.get(input, "output_schema")) |sv| (json.stringify(a, sv) catch "") else "";

    _ = spawn(k, a, .{
        .parent = parent,
        .call_id = dc.call_id,
        .profile = prof,
        .task = task,
        .description = description,
        .context = context,
        .worktree = worktree,
        .background = background,
        .model = model,
        .effort = effort_in,
        .schema = schema_text,
    }, cont) catch |e| k.complete(cont, .failure(switch (e) {
        error.OutOfMemory => "out of memory",
        error.Store => k.store.errmsg(),
        error.Worktree => worktree_error,
    }));
}

var worktree_error_buf: [512]u8 = undefined;
var worktree_error: []const u8 = "";

const Spawn = struct {
    parent: *Scope,
    call_id: []const u8,
    profile: *const Profile,
    task: []const u8,
    description: []const u8,
    context: Context,
    worktree: bool,
    background: bool,
    model: catalog.Model,
    effort: []const u8 = "",
    schema: []const u8,
    /// Use this child id (swarm entries need the id before spawn starts).
    id: []const u8 = "",
    /// A `/swarm` worker: it shares the parent's working directory and
    /// branch; its report is delivered directly when it finishes.
    swarm: bool = false,
    /// A shared-workspace conflict resolver: finishWith checks this file
    /// for remaining conflict markers instead of delivering a report.
    conflict_path: []const u8 = "",
    conflict_sids: []const []const u8 = &.{},
};

fn spawn(k: *Kernel, a: Allocator, sp: Spawn, cont: Cont) error{ OutOfMemory, Store, Worktree }![]const u8 {
    const parent = sp.parent;
    const prof = sp.profile;
    const child_id = if (sp.id.len > 0) sp.id else try util.newId(a, k.io, "s_");

    // git worktree (created synchronously: a few ms)
    var wt_path: []const u8 = "";
    var wt_base: []const u8 = "";
    if (sp.worktree) {
        const made = makeWorktree(k, a, parent.cwd, child_id) catch |e| {
            worktree_error = std.fmt.bufPrint(&worktree_error_buf, "isolation \"worktree\" failed: {s}", .{switch (e) {
                error.NotARepo => "the working directory is not inside a git repository",
                error.GitFailed => "git worktree add failed",
                else => "out of memory",
            }}) catch "isolation worktree failed";
            return error.Worktree;
        };
        wt_path = made.path;
        wt_base = made.base;
    }

    // The spawn is recorded on the parent first, so the child session can
    // point at it.
    const spawn_payload = try std.fmt.allocPrint(a, "{{\"call_id\":{f},\"child\":{f},\"agent\":{f},\"description\":{f},\"context\":\"{s}\",\"background\":{},\"worktree\":{f},\"model\":{f}}}", .{
        json.fmtString(sp.call_id), json.fmtString(child_id), json.fmtString(prof.name), json.fmtString(sp.description),
        @tagName(sp.context),       sp.background,            json.fmtString(wt_path),   json.fmtString(try sp.model.ref(a)),
    });
    const spawn_ev = k.store.append(a, parent.sid, "agent_spawn", spawn_payload, .{}) catch return error.Store;

    var head: []const u8 = "";
    var fork_result: ?[]const u8 = null;
    if (sp.context == .fork) {
        // the parent's assistant turn holding this call: the fork starts there
        const ev = (k.store.latestEventOnHeadPath(a, parent.sid, "assistant") catch return error.Store) orelse return error.Store;
        head = ev.id;
        fork_result = try std.fmt.allocPrint(a, "You are now a forked sub-agent ({s}) handling this call. Everything above is shared history; the parent continues without you and sees only your final message, which becomes this call's result. Step budget: {d} steps. Your task:\n\n{s}{s}{s}", .{
            prof.name,                                                                prof.max_steps,
            sp.task,
            if (prof.body.len > 0) "\n\nInstructions for this agent type:\n" else "", prof.body,
        });
    }
    const cwd = if (wt_path.len > 0) wt_path else parent.cwd;
    _ = k.store.createSession(a, cwd, .{
        .id = child_id,
        .parent_session = parent.sid,
        .spawn_event = spawn_ev.id,
        .agent = prof.name,
        .head = head,
        .title = sp.description,
    }) catch return error.Store;

    // the child's policy: the profile narrows the parent's
    var policy: Scope.Policy = .{
        .ceiling = prof.mode orelse .yolo,
        .tools = prof.tools,
        .network = prof.network,
        .can_spawn = prof.spawn,
    };
    if (prof.mode == .read_only) policy.write_roots = &.{};
    if (wt_path.len > 0) {
        policy.write_roots = &.{wt_path};
        policy.worktree = true;
    }
    if (!prof.spawn) {
        // `agent` is withheld unless the profile allows spawning: an
        // explicit allowlist simply leaves it out; otherwise the policy's
        // can_spawn hides it
    }
    var instructions = prof.body;
    if (sp.schema.len > 0) {
        instructions = try std.fmt.allocPrint(a, "{s}{s}Your final message must be a single JSON value (no prose around it) matching this JSON Schema:\n{s}", .{ instructions, if (instructions.len > 0) "\n\n" else "", sp.schema });
    }
    const child_effort: ?[]const u8 = if (sp.effort.len > 0)
        sp.effort
    else if (prof.effort.len > 0 and sp.context == .fresh)
        prof.effort
    else
        null;
    const label = try std.fmt.allocPrint(a, "{s} · {s}", .{ prof.name, sp.description });
    const scope = try Scope.create(k, .{
        .sid = child_id,
        .cwd = cwd,
        .model = sp.model,
        .effort = child_effort,
        .policy = policy,
        .agent = prof.name,
        .label = label,
        .parent = parent,
        .parent_call = sp.call_id,
        .max_steps = prof.max_steps,
        .fork = sp.context == .fork,
        .instructions = if (sp.context == .fresh) instructions else "",
        .detach_cancel = sp.background,
    });
    errdefer scope.release();

    if (fork_result) |text| {
        // the call's own result carries the task; sibling calls are the parent's
        const payload = try std.fmt.allocPrint(a, "{{\"tool_use_id\":{f},\"name\":\"agent\",\"content\":{f},\"is_error\":false}}", .{ json.fmtString(sp.call_id), json.fmtString(if (sp.schema.len > 0) try std.mem.concat(a, u8, &.{ text, "\n\n", instructions }) else text) });
        _ = k.store.append(a, child_id, "tool_result", payload, .{}) catch return error.Store;
        if (k.store.getEvent(a, head) catch null) |ev| {
            if (json.parseOrNull(a, ev.payload)) |v| for (agent.toolUses(a, json.get(v, "content") orelse .null) catch &.{}) |u| {
                const id = json.str(u, "id");
                if (std.mem.eql(u8, id, sp.call_id)) continue;
                const sib = try std.fmt.allocPrint(a, "{{\"tool_use_id\":{f},\"name\":{f},\"content\":\"(handled by the parent agent; not visible to you)\",\"is_error\":false}}", .{ json.fmtString(id), json.fmtString(json.str(u, "name")) });
                _ = k.store.append(a, child_id, "tool_result", sib, .{}) catch {};
            };
        }
    } else if (prof.tools) |list| {
        // pre-activate deferred plugin / MCP tools the profile names exactly
        var names: std.ArrayList(u8) = .empty;
        try names.appendSlice(a, "{\"names\":[");
        var n: usize = 0;
        for (list) |t| {
            if (std.mem.findScalar(u8, t, '*') != null) continue;
            const r = dispatch.resolve(k, t, .of(parent));
            if (r.kind != .plugin and r.kind != .mcp) continue;
            try names.print(a, "{s}{f}", .{ if (n > 0) "," else "", json.fmtString(t) });
            n += 1;
        }
        try names.appendSlice(a, "]}");
        if (n > 0) _ = k.store.append(a, child_id, "tools_activated", names.items, .{}) catch {};
    }

    // replay --deep: the child is fed from its recorded session
    if (k.replay != null and !replay.bindChild(k, sp.call_id, child_id)) return error.Store;

    const c = try k.gpa.create(Child);
    errdefer k.gpa.destroy(c);
    c.* = .{
        .k = k,
        .arena = .init(k.gpa),
        .id = "",
        .parent_sid = "",
        .call_id = "",
        .agent = "",
        .description = "",
        .scope = scope,
        .background = sp.background,
        .swarm = sp.swarm,
        .conflict_path = sp.conflict_path,
        .text = null,
    };
    const ca = c.arena.allocator();
    c.id = try ca.dupe(u8, child_id);
    c.parent_sid = try ca.dupe(u8, parent.sid);
    c.call_id = try ca.dupe(u8, sp.call_id);
    c.agent = try ca.dupe(u8, prof.name);
    c.description = try ca.dupe(u8, sp.description);
    c.schema = try ca.dupe(u8, sp.schema);
    c.conflict_path = try ca.dupe(u8, sp.conflict_path);
    c.worktree = try ca.dupe(u8, wt_path);
    c.worktree_base = try ca.dupe(u8, wt_base);
    if (sp.conflict_sids.len > 0) {
        const sids = try ca.alloc([]const u8, sp.conflict_sids.len);
        for (sp.conflict_sids, sids) |sid, *dst| dst.* = try ca.dupe(u8, sid);
        c.conflict_sids = sids;
    }
    if (fork_result == null) c.text = try ca.dupe(u8, sp.task);
    try k.agents.children.append(k.gpa, c);

    if (sp.background) {
        const msg = try std.fmt.allocPrint(a, "Started background agent {s} ({s} · {s}). Its report will arrive as a message when it finishes; continue with other work meanwhile. Follow up with agent {{\"to\": \"{s}\", \"task\": ...}} or stop it with {{\"to\": \"{s}\", \"stop\": true}}.", .{ child_id, prof.name, sp.description, child_id, child_id });
        k.complete(cont, .success(try std.fmt.allocPrint(a, "{{\"report\":{f},\"footer\":\"\",\"child\":{f},\"agent\":{f},\"usage\":{{}}}}", .{ json.fmtString(msg), json.fmtString(child_id), json.fmtString(prof.name) })));
    } else c.cont = cont;

    if (k.agents.running < k.cfg.subagent_max_parallel) {
        c.run();
    } else {
        k.emitFor(scope, .{ .kind = .agent_status, .text = "queued (subagent_max_parallel reached)", .tool_name = prof.name });
    }
    return child_id;
}

/// `agent {to, task}` / `agent {to, stop: true}`: a follow-up for an agent
/// this session started (running, finished, or from an earlier process).
fn followUp(k: *Kernel, a: Allocator, parent: *Scope, to: []const u8, input: json.Value, cont: Cont) void {
    const stop = json.boolean(input, "stop");
    const task = util.trimSpace(json.str(input, "task"));
    // a live child?
    for (k.agents.children.items) |c| {
        if (!std.mem.eql(u8, c.id, to) or !std.mem.eql(u8, c.parent_sid, parent.sid)) continue;
        if (stop) {
            c.scope.cancel.set();
            return k.complete(cont, .success(ack(a, "Stopping agent {s}; its partial report will follow.", .{to})));
        }
        if (task.len == 0) return k.complete(cont, .failure("task is required (or stop: true)"));
        if (c.state == .done) return k.complete(cont, .failure("that agent has finished; its report is on its way"));
        c.steer.append(k.gpa, c.arena.allocator().dupe(u8, task) catch return k.complete(cont, .failure("out of memory"))) catch {};
        return k.complete(cont, .success(ack(a, "Sent to agent {s}; it sees the message at its next step.", .{to})));
    }
    if (stop) return k.complete(cont, .success(ack(a, "Agent {s} is not running.", .{to})));
    if (task.len == 0) return k.complete(cont, .failure("task is required"));
    // a finished child: continue its session with a new turn
    const info = (k.store.getSession(a, to) catch null) orelse return k.complete(cont, .failure("no such agent"));
    if (!std.mem.eql(u8, info.parent_session, parent.sid)) return k.complete(cont, .failure("that agent was not started by this session"));
    const prof = k.agents.find(info.agent) orelse return k.complete(cont, .failure("the agent's profile is no longer defined"));
    const model = if (prof.model.len > 0) (k.catalog.resolve(prof.model) orelse parent.model) else parent.model;
    var policy: Scope.Policy = .{ .ceiling = prof.mode orelse .yolo, .tools = prof.tools, .network = prof.network, .can_spawn = prof.spawn };
    if (prof.mode == .read_only) policy.write_roots = &.{};
    const scope = Scope.create(k, .{
        .sid = info.id,
        .cwd = info.cwd,
        .model = model,
        .effort = if (prof.effort.len > 0) prof.effort else null,
        .policy = policy,
        .agent = prof.name,
        .label = std.fmt.allocPrint(a, "{s} · {s}", .{ prof.name, info.title }) catch prof.name,
        .parent = parent,
        .parent_call = "",
        .max_steps = prof.max_steps,
        .instructions = prof.body,
    }) catch return k.complete(cont, .failure("out of memory"));
    const c = k.gpa.create(Child) catch {
        scope.release();
        return k.complete(cont, .failure("out of memory"));
    };
    c.* = .{ .k = k, .arena = .init(k.gpa), .id = "", .parent_sid = "", .call_id = "", .agent = "", .description = "", .scope = scope, .background = false, .text = null, .cont = cont };
    const ca = c.arena.allocator();
    c.id = ca.dupe(u8, info.id) catch info.id;
    c.parent_sid = ca.dupe(u8, parent.sid) catch "";
    c.agent = ca.dupe(u8, prof.name) catch "";
    c.description = ca.dupe(u8, info.title) catch "";
    c.text = ca.dupe(u8, task) catch null;
    k.agents.children.append(k.gpa, c) catch {
        c.cont = .none;
        c.destroy();
        return k.complete(cont, .failure("out of memory"));
    };
    if (k.agents.running < k.cfg.subagent_max_parallel) c.run();
}

fn ack(a: Allocator, comptime fmt: []const u8, args: anytype) []const u8 {
    const msg = std.fmt.allocPrint(a, fmt, args) catch return "{\"report\":\"ok\"}";
    return std.fmt.allocPrint(a, "{{\"report\":{f},\"footer\":\"\",\"child\":\"\",\"agent\":\"\",\"usage\":{{}}}}", .{json.fmtString(msg)}) catch "{\"report\":\"ok\"}";
}

// ---- step-boundary hooks ----------------------------------------------------------

/// Called by a Turn at each step boundary: appends follow-up tasks for this
/// agent (steer) and delivers finished background agents' reports
/// (agent_report) to this session.
pub fn beforeStep(k: *Kernel, s: *Scope) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (k.agents.children.items) |c| {
        if (c.scope == s or std.mem.eql(u8, c.id, s.sid)) {
            for (c.steer.items) |text| {
                const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"from\":\"parent\"}}", .{json.fmtString(text)}) catch continue;
                _ = k.store.append(a, s.sid, "steer", payload, .{}) catch {};
            }
            c.steer.clearRetainingCapacity();
        }
    }
    _ = appendReports(k, s.sid);
    flushSwarmEvents(k, s.sid);
    // replay: recorded background reports arrive where they did
    for (replay.dueReports(k, s.sid)) |rep| _ = k.store.append(a, s.sid, "agent_report", rep.payload, .{ .tainted = true }) catch {};
}

/// Writes undelivered background reports for `sid` as agent_report events.
/// Returns how many were delivered.
fn appendReports(k: *Kernel, sid: []const u8) usize {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    var n: usize = 0;
    var i: usize = 0;
    while (i < k.agents.children.items.len) {
        const c = k.agents.children.items[i];
        if (c.background and c.state == .done and c.report_event.len > 0 and std.mem.eql(u8, c.parent_sid, sid)) {
            _ = k.store.append(scratch.allocator(), sid, "agent_report", c.report_event, .{ .tainted = true }) catch {};
            n += 1;
            _ = k.agents.children.orderedRemove(i);
            c.destroy();
            continue;
        }
        i += 1;
    }
    return n;
}

/// A turn in `sid` ended: deliver background reports that arrived while it
/// was running but after its last step began (they would otherwise wait for
/// the next prompt).
pub fn deliverWaiting(k: *Kernel, sid: []const u8) void {
    for (k.agents.children.items) |c| {
        if (c.background and c.state == .done and c.report_event.len > 0 and std.mem.eql(u8, c.parent_sid, sid)) return deliver(k, sid);
    }
}

/// A background child finished: hand its report to the parent session now
/// if the parent is running (at its next step), or start a turn there.
fn deliver(k: *Kernel, parent_sid: []const u8) void {
    if (k.scopeOf(parent_sid) != null) return; // beforeStep picks it up
    var sid_buf: [128]u8 = undefined;
    if (parent_sid.len > sid_buf.len) return;
    @memcpy(sid_buf[0..parent_sid.len], parent_sid);
    const sid = sid_buf[0..parent_sid.len];
    if (appendReports(k, sid) == 0) return;
    // the parent is idle: wake it with the report(s)
    const scope = Scope.create(k, .{ .sid = sid }) catch return;
    defer scope.release();
    const owner = k.gpa.create(AutoTurn) catch return;
    owner.* = .{};
    owner.t = Turn.start(k, scope, .{ .on_done = .init(owner, AutoTurn.done) }) catch {
        k.gpa.destroy(owner);
        return;
    };
}

/// Owns a turn started by report delivery (nobody else waits on it).
const AutoTurn = struct {
    t: ?*Turn = null,

    fn done(o: *AutoTurn, k: *Kernel, _: Result) void {
        if (o.t) |t| t.destroy();
        k.gpa.destroy(o);
    }
};

// ---- swarm sessions ---------------------------------------------------------------

pub const SwarmError = error{ Empty, NoSession, ReadOnly, OutOfMemory };

/// The prefix that names a swarm session in listings, notices and
/// `/swarm stop`: ids are `s_` + 16 hex digits of the start time + 8 random,
/// so a shorter prefix is the same for swarms started in the same seconds.
pub fn shortId(id: []const u8) []const u8 {
    return id[0..@min(id.len, 14)];
}

/// `/swarm <task>`: queues a parallel session in the same working tree and
/// branch as its parent. It runs in the background; its report is delivered
/// to the parent when it finishes. No worktree and no branch merge are
/// involved; stale writes are three-way merged in place.
pub fn requestSwarm(k: *Kernel, a: Allocator, sid: []const u8, task_in: []const u8) SwarmError![]const u8 {
    const task = util.trimSpace(task_in);
    if (task.len == 0) return error.Empty;
    if (sid.len == 0) return error.NoSession;
    var mode = k.cfg.mode;
    if (k.scopeOf(sid)) |sc| mode = Scope.mode(sc);
    if (mode == .read_only) return error.ReadOnly;

    const rid = try util.newId(a, k.io, "q_");
    const desc = util.firstLine(task, 60);
    const qid = k.gpa.dupe(u8, rid) catch return error.OutOfMemory;
    const qparent = k.gpa.dupe(u8, sid) catch {
        k.gpa.free(qid);
        return error.OutOfMemory;
    };
    const qtask = k.gpa.dupe(u8, task) catch {
        k.gpa.free(qid);
        k.gpa.free(qparent);
        return error.OutOfMemory;
    };
    const qdesc = k.gpa.dupe(u8, desc) catch {
        k.gpa.free(qid);
        k.gpa.free(qparent);
        k.gpa.free(qtask);
        return error.OutOfMemory;
    };
    const q = SwarmRequest{ .id = qid, .parent_sid = qparent, .task = qtask, .description = qdesc };
    var handed_off = false;
    errdefer if (!handed_off) q.destroy(k);
    try k.agents.swarm_requests.append(k.gpa, q);
    handed_off = true;
    // Start now: a swarm must not wait for the parent's current turn to end.
    // swarmTick starts a child without blocking this turn.
    swarmTick(&k.agents, k);
    for (k.agents.swarms.items) |e| {
        if (!std.mem.eql(u8, e.request_id, rid)) continue;
        if (e.id.len == 0) return std.fmt.allocPrint(a, "swarm could not start: {s}", .{if (e.err.len > 0) e.err else "unknown error"});
        const short = shortId(e.id);
        if (e.state == .failed) return std.fmt.allocPrint(a, "swarm {s} failed: {s}", .{ short, util.firstLine(if (e.err.len > 0) e.err else e.report, 160) });
        return std.fmt.allocPrint(a, "swarm {s} started · {s}\n  shares this working tree and branch · changes are live while it runs\n  runs in the background; its report joins this conversation when it finishes", .{ short, e.description });
    }
    return std.fmt.allocPrint(a, "swarm queued · starts at the next step", .{});
}

/// `/swarm` with no arguments: this session's swarm sessions.
pub fn describeSwarms(k: *Kernel, a: Allocator, sid: []const u8, w: *Io.Writer) !void {
    _ = a;
    var any = false;
    for (k.agents.swarm_requests.items) |q| {
        if (!std.mem.eql(u8, q.parent_sid, sid)) continue;
        if (!any) try w.writeAll("swarm sessions for this session:\n");
        any = true;
        try w.print("  (queued)  {s}\n", .{util.firstLine(q.description, 80)});
    }
    for (k.agents.swarms.items) |e| {
        if (!std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (!any) try w.writeAll("swarm sessions for this session:\n");
        any = true;
        const id = if (e.id.len > 0) shortId(e.id) else "(queued)";
        var state_buf: [32]u8 = undefined;
        const state = std.fmt.bufPrint(&state_buf, "{s}{s}", .{ @tagName(e.state), if (e.delivered) " · delivered" else "" }) catch @tagName(e.state);
        try w.print("  {s}  {s: <20} {s}\n", .{ id, state, util.firstLine(e.description, 70) });
        if (e.cwd.len > 0) try w.print("      shared workspace {s}\n", .{e.cwd});
    }
    if (!any) try w.writeAll("no swarm sessions in this session yet (use /swarm <task>)\n");
}

/// `/swarm stop <id|all>`: cancels matching workers and conflict resolvers.
pub fn stopSwarms(k: *Kernel, sid: []const u8, which: []const u8) usize {
    const all = which.len == 0 or std.mem.eql(u8, which, "all");
    var n: usize = 0;
    var i: usize = 0;
    while (i < k.agents.swarm_requests.items.len) {
        const q = k.agents.swarm_requests.items[i];
        if (!std.mem.eql(u8, q.parent_sid, sid) or !(all or std.mem.startsWith(u8, q.id, which))) {
            i += 1;
            continue;
        }
        const gone = k.agents.swarm_requests.orderedRemove(i);
        gone.destroy(k);
        n += 1;
    }
    for (k.agents.swarms.items) |e| {
        if (!std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (!(all or (e.id.len > 0 and std.mem.startsWith(u8, e.id, which)))) continue;
        var hit = false;
        for (k.agents.children.items) |c| {
            if (!std.mem.eql(u8, c.id, e.id)) continue;
            c.scope.cancel.set();
            hit = true;
        }
        for (k.agents.children.items) |c| {
            if (c.conflict_path.len == 0) continue;
            var for_this = all;
            for (c.conflict_sids) |csid| if (std.mem.eql(u8, csid, e.id)) {
                for_this = true;
                break;
            };
            if (for_this) {
                c.scope.cancel.set();
                hit = true;
            }
        }
        if (hit) {
            e.stopped = true;
            n += 1;
        }
        // A settled swarm has nothing to stop: its report was built when it
        // finished and is delivered at the parent's next step (or by a tick).
    }
    // A resolver for a parent-only conflict has no swarm entry to match;
    // "/swarm stop all" still cancels it, so no orphan resolver keeps running.
    if (all) {
        for (k.agents.children.items) |c| {
            if (c.conflict_path.len == 0 or !std.mem.eql(u8, c.parent_sid, sid) or c.state == .done) continue;
            if (!c.scope.cancel.requested()) {
                c.scope.cancel.set();
                n += 1;
            }
        }
    }
    return n;
}

fn swarmTick(r: *Registry, k: *Kernel) void {
    if (r.swarm_ticking) return;
    r.swarm_ticking = true;
    defer r.swarm_ticking = false;
    // Start queued requests. This may run while the parent's turn is in
    // flight: spawning a child starts its Turn without blocking the parent.
    while (r.swarm_requests.items.len > 0) {
        const q = r.swarm_requests.orderedRemove(0);
        defer q.destroy(k);
        startSwarmRequest(k, &q) catch |e| k.notice(q.parent_sid, "swarm could not start: {s}", .{switch (e) {
            error.OutOfMemory => "out of memory",
            error.Store => k.store.errmsg(),
        }});
    }
    // Finished reports go to the parent at its next step boundary; when it
    // is idle, deliver now and wake it.
    for (r.swarms.items) |e| {
        if (e.delivered) continue;
        if (e.state != .done and e.state != .failed) continue;
        if (k.scopeOf(e.parent_sid) != null) continue;
        flushSwarm(k, e);
    }
    // Drop settled swarm entries and the reads recorded while they worked:
    // the sharing window for a directory closes when its last swarm settles,
    // so an old read can never become a merge base for a later write.
    pruneSettled(r, k);
}

/// Appends finished swarm reports at a step boundary of a running parent.
/// Called by `beforeStep`.
fn flushSwarmEvents(k: *Kernel, sid: []const u8) void {
    for (k.agents.swarms.items) |e| {
        if (e.delivered) continue;
        if (!(e.state == .done or e.state == .failed)) continue;
        if (!std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (e.report_event.len == 0) continue;
        _ = flushSwarmAt(k, e);
    }
}

/// Appends the report as an `agent_report` event. False while it could not
/// be stored yet: the next tick retries, up to a few times.
fn flushSwarmAt(k: *Kernel, e: *SwarmEntry) bool {
    if (e.report_event.len == 0) {
        e.delivered = true;
        return false;
    }
    if (!e.delivered) {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        if (k.store.append(scratch.allocator(), e.parent_sid, "agent_report", e.report_event, .{ .tainted = true })) |_| {
            e.delivered = true;
        } else |_| {
            // a persistent store error must not keep every client pumping
            e.deliver_tries +|= 1;
            if (e.deliver_tries < 3) return false;
            e.delivered = true;
            k.notice(e.parent_sid, "swarm {s}: its report could not be recorded", .{shortId(e.id)});
            return false;
        }
    }
    return true;
}

fn flushSwarm(k: *Kernel, e: *SwarmEntry) void {
    if (!flushSwarmAt(k, e)) return;
    if (swarmReportsPending(&k.agents, e.parent_sid)) return;
    wakeParent(k, e.parent_sid);
}

/// Forgets settled swarm sessions (after a grace period, or above the cap)
/// and every read recorded in a directory with no live swarm left.
fn pruneSettled(r: *Registry, k: *Kernel) void {
    const now = util.monoMs(k.io);
    var i: usize = 0;
    while (i < r.swarms.items.len) {
        const e = r.swarms.items[i];
        const settled = e.state == .done or e.state == .failed;
        const expired = settled and e.delivered and e.ended_ms > 0 and now - e.ended_ms >= swarm_retention_ms;
        const overflow = settled and e.delivered and r.swarms.items.len > max_swarms;
        if (expired or overflow) {
            _ = r.swarms.orderedRemove(i);
            e.destroy(k);
            continue;
        }
        i += 1;
    }
    i = 0;
    while (i < r.seen.items.len) {
        const s = r.seen.items[i];
        if (liveSwarmIn(k, s.cwd)) {
            i += 1;
            continue;
        }
        const gone = r.seen.orderedRemove(i);
        k.gpa.free(gone.sid);
        k.gpa.free(gone.cwd);
        k.gpa.free(gone.path);
        k.gpa.free(gone.hash);
    }
}

fn swarmReportsPending(r: *const Registry, sid: []const u8) bool {
    for (r.swarm_requests.items) |q| if (std.mem.eql(u8, q.parent_sid, sid)) return true;
    for (r.swarms.items) |e| {
        if (!std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (!e.delivered) return true;
    }
    return false;
}

fn wakeParent(k: *Kernel, sid: []const u8) void {
    if (sid.len == 0 or k.scopeOf(sid) != null) return;
    const scope = Scope.create(k, .{ .sid = sid }) catch return;
    defer scope.release();
    const owner = k.gpa.create(AutoTurn) catch return;
    owner.* = .{};
    owner.t = Turn.start(k, scope, .{ .on_done = .init(owner, AutoTurn.done) }) catch {
        k.gpa.destroy(owner);
        return;
    };
}

fn startSwarmRequest(k: *Kernel, q: *const SwarmRequest) error{ OutOfMemory, Store }!void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = try SwarmEntry.create(k, q);
    var handed_off = false;
    errdefer if (!handed_off) e.destroy(k);

    var temp_parent = false;
    const parent = k.scopeOf(q.parent_sid) orelse blk: {
        temp_parent = true;
        break :blk try Scope.create(k, .{ .sid = q.parent_sid });
    };
    defer if (temp_parent) parent.release();

    // Register the entry before the child starts, so a child that finishes
    // synchronously (for example Turn.start fails) can still find it and
    // deliver a report. The child id is chosen here for the same reason.
    const cid = try util.newId(a, k.io, "s_");
    const ea = e.arena.allocator();
    e.id = try ea.dupe(u8, cid);
    e.cwd = try ea.dupe(u8, parent.cwd);
    e.state = .running;
    try k.agents.swarms.append(k.gpa, e);
    handed_off = true;

    _ = spawn(k, a, .{
        .parent = parent,
        .id = e.id,
        .call_id = try std.fmt.allocPrint(a, "swarm:{s}", .{q.id}),
        .profile = &swarm_profile,
        .task = q.task,
        .description = q.description,
        .context = .fresh,
        .worktree = false,
        .background = true,
        .model = parent.model,
        .schema = "",
        .swarm = true,
    }, .none) catch |err| {
        e.state = .failed;
        e.ended_ms = util.monoMs(k.io);
        e.err = switch (err) {
            error.Store => k.store.errmsg(),
            error.OutOfMemory => "out of memory",
            error.Worktree => "worktree isolation is not used by swarms",
        };
        e.stop_reason = "error";
        e.report = e.arena.allocator().dupe(u8, e.err) catch "";
        buildSwarmReport(k, e);
        return;
    };
    k.notice(q.parent_sid, "swarm {s} started · {s}", .{ shortId(cid), q.description });
}

fn findSwarm(k: *Kernel, child_id: []const u8) ?*SwarmEntry {
    for (k.agents.swarms.items) |e| if (std.mem.eql(u8, e.id, child_id)) return e;
    return null;
}

fn swarmWorkerDone(c: *Child, res: agent.TurnResult, err: []const u8) void {
    const k = c.k;
    const e = findSwarm(k, c.id) orelse {
        // Should not happen; fall back to the normal background delivery.
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var report = lastReport(k, a, c.id);
        if (report.len == 0) report = if (err.len > 0) err else "(the agent produced no report)";
        if (c.worktree.len > 0) report = worktreeSummary(k, a, c, report);
        c.report_event = std.fmt.allocPrint(c.arena.allocator(), "{{\"agent_id\":{f},\"agent\":\"swarm\",\"description\":{f},\"status\":{f},\"report\":{f},\"footer\":\"\",\"usage\":{{}}}}", .{
            json.fmtString(c.id), json.fmtString(c.description), json.fmtString(res.stop_reason), json.fmtString(report),
        }) catch "";
        deliver(k, c.parent_sid);
        return;
    };

    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var report = lastReport(k, a, c.id);
    if (report.len == 0) report = if (err.len > 0) err else "(the agent produced no report)";
    const ok = std.mem.eql(u8, res.stop_reason, "end_turn") or std.mem.eql(u8, res.stop_reason, "max_steps") or
        std.mem.eql(u8, res.stop_reason, "stop_sequence") or std.mem.eql(u8, res.stop_reason, "max_tokens");
    const footer = c.footer(a, res) catch "";
    k.emitFor(c.scope, .{ .kind = .agent_end, .text = res.stop_reason, .tool_name = "swarm", .is_error = !ok, .tokens_in = res.tokens_in, .tokens_out = res.tokens_out, .cost_usd = res.cost_usd });
    if (c.scope.parent) |p| if (p.turn) |pt| @as(*Turn, @ptrCast(@alignCast(pt))).addChildUsage(res);

    const ea = e.arena.allocator();
    e.report = ea.dupe(u8, report) catch "";
    e.footer = ea.dupe(u8, footer) catch "";
    e.stop_reason = ea.dupe(u8, res.stop_reason) catch "";
    e.err = ea.dupe(u8, err) catch "";
    e.tokens_in = res.tokens_in;
    e.tokens_out = res.tokens_out;
    e.cache_read = res.cache_read;
    e.cost_usd = res.cost_usd;
    e.cwd = ea.dupe(u8, c.scope.cwd) catch e.cwd;
    e.state = if (err.len > 0 or std.mem.eql(u8, res.stop_reason, "error")) .failed else .done;
    e.ended_ms = util.monoMs(k.io);
    buildSwarmReport(k, e);

    c.remove();
    c.destroy();
}

fn buildSwarmReport(k: *Kernel, e: *SwarmEntry) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const ea = e.arena.allocator();
    const report = std.fmt.allocPrint(a, "{s}\n\n[swarm {s} shared the workspace at {s}; its file changes are already live]", .{
        e.report, if (e.id.len > 0) e.id else "(not started)", if (e.cwd.len > 0) e.cwd else "?",
    }) catch e.report;
    const usage = std.fmt.allocPrint(a, "{{\"tokens_in\":{d},\"tokens_out\":{d},\"cache_read\":{d},\"cost_usd\":{d}}}", .{
        e.tokens_in, e.tokens_out, e.cache_read, e.cost_usd,
    }) catch "{}";
    e.report_event = std.fmt.allocPrint(ea, "{{\"agent_id\":{f},\"agent\":\"swarm\",\"description\":{f},\"status\":{f},\"report\":{f},\"footer\":{f},\"usage\":{s}}}", .{
        json.fmtString(e.id),
        json.fmtString(e.description),
        json.fmtString(if (e.stopped) "stopped" else e.stop_reason),
        json.fmtString(report),
        json.fmtString(e.footer),
        usage,
    }) catch "";
}

fn conflictResolverDone(c: *Child, res: agent.TurnResult, err: []const u8) void {
    const k = c.k;
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = std.mem.eql(u8, res.stop_reason, "end_turn") or std.mem.eql(u8, res.stop_reason, "max_steps");
    k.emitFor(c.scope, .{ .kind = .agent_end, .text = res.stop_reason, .tool_name = c.agent, .is_error = !ok, .tokens_in = res.tokens_in, .tokens_out = res.tokens_out, .cost_usd = res.cost_usd });
    if (c.scope.parent) |p| if (p.turn) |pt| @as(*Turn, @ptrCast(@alignCast(pt))).addChildUsage(res);

    const data = util.readFile(a, k.io, c.conflict_path, max_merge_bytes);
    const left = if (data) |d| hasConflictMarkers(d) else true;
    if (!left) {
        if (data) |d| {
            // Record the resolved contents as a known peer version. A stale
            // write by the parent or another swarm can then be three-way
            // merged against it instead of silently overwriting it.
            if (k.store.putBlob(d)) |h| setSeen(k, c.id, c.scope.cwd, c.conflict_path, &h) else |_| {}
        }
    }
    const msg = if (left)
        std.fmt.allocPrint(a, "conflict resolver {s}: conflict markers remain in {s}; the swarm workspace still needs a manual merge{s}{s}", .{
            c.id, c.conflict_path, if (err.len > 0) ": " else "", err,
        }) catch "conflict markers remain"
    else
        std.fmt.allocPrint(a, "conflict in {s} resolved by {s}; re-read the file before further edits", .{ c.conflict_path, c.id }) catch "conflict resolved";
    k.notice(c.parent_sid, "{s}", .{msg});
    for (k.agents.children.items) |peer| {
        if (peer.id.len == 0 or peer.conflict_path.len > 0) continue;
        var involved = false;
        for (c.conflict_sids) |sid| if (std.mem.eql(u8, sid, peer.id)) {
            involved = true;
            break;
        };
        if (!involved) continue;
        peer.steer.append(k.gpa, peer.arena.allocator().dupe(u8, msg) catch continue) catch {};
    }
    c.remove();
    c.destroy();
}

const max_merge_bytes: usize = 32 << 20;
/// Reads larger than this are tracked by hash only (no merge base).
const max_read_blob: usize = 4 << 20;
/// A settled swarm stays listed this long for `/swarm status` and the HTTP
/// API, then its entry (and the report it holds) is dropped.
const swarm_retention_ms: i64 = 5 * 60 * 1000;
/// A hard cap, so a long-lived daemon cannot accumulate swarm entries.
const max_swarms: usize = 64;

/// Three-way merge of one file through `git merge-file`. `current` is one
/// side, `base` the common ancestor and `other` the other side.
const Merged = struct { text: []const u8, conflicts: bool };

fn threeWay(k: *Kernel, a: Allocator, base: []const u8, current: []const u8, other: []const u8, label_current: []const u8, label_other: []const u8) ?Merged {
    const id = util.newId(a, k.io, "m_") catch return null;
    const dir = util.join(a, &.{ k.cfg.data_dir, "swarm-tmp", id }) catch return null;
    Io.Dir.cwd().createDirPath(k.io, dir) catch return null;
    defer Io.Dir.cwd().deleteTree(k.io, dir) catch {};
    const cur = util.join(a, &.{ dir, "current" }) catch return null;
    const bas = util.join(a, &.{ dir, "base" }) catch return null;
    const oth = util.join(a, &.{ dir, "other" }) catch return null;
    util.writeFile(k.io, cur, current) catch return null;
    util.writeFile(k.io, bas, base) catch return null;
    util.writeFile(k.io, oth, other) catch return null;
    const r = gitRun(k, a, &.{ "merge-file", "-p", "--diff3", "-L", label_current, "-L", "base", "-L", label_other, cur, bas, oth }, max_merge_bytes) orelse return null;
    if (r.code < 0 or r.code == 255 or r.code > 127) return null;
    return .{ .text = r.out, .conflicts = r.code != 0 or hasConflictMarkers(r.out) };
}

fn hasConflictMarkers(s: []const u8) bool {
    return std.mem.find(u8, s, "<<<<<<< ") != null or
        std.mem.find(u8, s, ">>>>>>> ") != null or
        std.mem.find(u8, s, "||||||| ") != null;
}

fn isBinary(s: []const u8) bool {
    return std.mem.findScalar(u8, s[0..@min(s.len, 8192)], 0) != null;
}

fn childBySid(k: *Kernel, sid: []const u8) ?*Child {
    for (k.agents.children.items) |c| if (std.mem.eql(u8, c.id, sid)) return c;
    return null;
}

fn findSeen(k: *Kernel, sid: []const u8, path: []const u8) ?*SeenFile {
    for (k.agents.seen.items) |*s| {
        if (std.mem.eql(u8, s.sid, sid) and std.mem.eql(u8, s.path, path)) return s;
    }
    return null;
}

/// `seen` only holds what agents read inside a live sharing window (a swarm
/// working in that directory); the table is dropped when the last one
/// settles, so an entry here is never stale.
fn anyPeerSeen(k: *Kernel, sid: []const u8, path: []const u8, hash: []const u8) bool {
    for (k.agents.seen.items) |s| {
        if (std.mem.eql(u8, s.sid, sid) or !std.mem.eql(u8, s.path, path)) continue;
        if (std.mem.eql(u8, s.hash, hash)) return true;
    }
    return false;
}

/// A peer's last-read version of `path`, used as the base when the writer
/// never read the file. Prefer a version that differs from the file's
/// current contents so a concurrent change is actually merged.
fn peerSeenBase(k: *Kernel, sid: []const u8, cwd: []const u8, path: []const u8, before_hash: []const u8) ?[]const u8 {
    var fallback: ?[]const u8 = null;
    for (k.agents.seen.items) |s| {
        if (std.mem.eql(u8, s.sid, sid) or !std.mem.eql(u8, s.path, path) or !std.mem.eql(u8, s.cwd, cwd)) continue;
        if (!std.mem.eql(u8, s.hash, before_hash)) return s.hash;
        if (fallback == null) fallback = s.hash;
    }
    return fallback;
}

fn setSeen(k: *Kernel, sid: []const u8, cwd: []const u8, path: []const u8, hash: []const u8) void {
    if (findSeen(k, sid, path)) |s| {
        const new_hash = k.gpa.dupe(u8, hash) catch return;
        k.gpa.free(s.hash);
        s.hash = new_hash;
        return;
    }
    const sid_o = k.gpa.dupe(u8, sid) catch return;
    const cwd_o = k.gpa.dupe(u8, cwd) catch {
        k.gpa.free(sid_o);
        return;
    };
    const path_o = k.gpa.dupe(u8, path) catch {
        k.gpa.free(sid_o);
        k.gpa.free(cwd_o);
        return;
    };
    const hash_o = k.gpa.dupe(u8, hash) catch {
        k.gpa.free(sid_o);
        k.gpa.free(cwd_o);
        k.gpa.free(path_o);
        return;
    };
    k.agents.seen.append(k.gpa, .{ .sid = sid_o, .cwd = cwd_o, .path = path_o, .hash = hash_o }) catch {
        k.gpa.free(sid_o);
        k.gpa.free(cwd_o);
        k.gpa.free(path_o);
        k.gpa.free(hash_o);
    };
}

/// Records that a session read a file. What it saw is the base for a later
/// stale-write three-way merge, and its contents are kept so the merge can
/// actually run (the read tool only hashes).
pub fn noteRead(k: *Kernel, s: *Scope, path: []const u8, hash: []const u8) void {
    if (s.sid.len == 0 or path.len == 0 or hash.len == 0) return;
    if (std.mem.eql(u8, s.agent, "swarm-resolver")) return;
    const reader = childBySid(k, s.sid);
    const is_swarm = reader != null and reader.?.swarm;
    // Nothing is shared unless a swarm is working in this directory. The
    // table is dropped once the last one settles, so a read made long after
    // a swarm ended is never recorded (nor used as a base).
    if (!is_swarm and !liveSwarmIn(k, s.cwd)) return;
    ensureBlob(k, path, hash);
    setSeen(k, s.sid, s.cwd, path, hash);
}

/// Stores the contents a read saw when the blob store does not have them:
/// the read tool only computes the hash, and a merge base without contents
/// is useless. Best effort and bounded.
fn ensureBlob(k: *Kernel, path: []const u8, hash: []const u8) void {
    if (k.store.hasBlob(hash) catch return) return;
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer arena.deinit();
    const data = util.readFile(arena.allocator(), k.io, path, max_read_blob) orelse return;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), hash)) return; // changed since that read
    if (k.store.putBlob(data)) |_| {} else |_| {}
}

/// A swarm (or its conflict resolver) working in `cwd` right now.
fn liveSwarmIn(k: *Kernel, cwd: []const u8) bool {
    for (k.agents.children.items) |c| {
        if (c.state == .done or !(c.swarm or c.conflict_path.len > 0)) continue;
        if (std.mem.eql(u8, c.scope.cwd, cwd)) return true;
    }
    for (k.agents.swarms.items) |e| {
        if (e.state == .done or e.state == .failed) continue;
        if (e.cwd.len > 0 and std.mem.eql(u8, e.cwd, cwd)) return true;
    }
    return false;
}

fn resolverActive(k: *Kernel, path: []const u8) bool {
    for (k.agents.children.items) |c| {
        if (c.conflict_path.len > 0 and std.mem.eql(u8, c.conflict_path, path) and c.state != .done) return true;
    }
    return false;
}

/// Records a write/edit and reconciles it with the shared workspace. When
/// another agent changed the file after this session last read it, the two
/// edits are three-way merged (a resolver is started if they conflict).
/// Other live swarms in the same directory get a steer message to re-read
/// the file. Returns a note for the writer's tool result.
pub fn noteWrite(k: *Kernel, s: *Scope, path: []const u8, before_hash: ?[]const u8, after_hash: []const u8, a: Allocator) WriteOutcome {
    var out: WriteOutcome = .{};
    if (s.sid.len == 0 or path.len == 0 or after_hash.len == 0) return out;
    const writer = childBySid(k, s.sid);
    const is_resolver = writer != null and writer.?.conflict_path.len > 0;
    const tracked = !is_resolver and (liveSwarmIn(k, s.cwd) or (writer != null and writer.?.swarm));
    var final_hash: []const u8 = after_hash;

    if (tracked) {
        // A resolver owns this file until it finishes. Do not let a late
        // writer replace the marker file or the resolver's result: put the
        // pre-write contents back and make the writer re-read and retry.
        if (resolverActive(k, path)) {
            if (before_hash) |bh| {
                if (k.store.getBlob(a, bh)) |maybe| {
                    if (maybe) |old| {
                        if (util.writeFile(k.io, path, old)) |_| {
                            out.after_hash = bh;
                            out.note = std.fmt.allocPrint(a, "[shared workspace: a conflict resolver is working on {s}; your edit was rolled back, re-read it after the resolver finishes]", .{path}) catch "";
                        } else |_| {
                            out.note = std.fmt.allocPrint(a, "[shared workspace: a conflict resolver is working on {s}; your edit could not be rolled back, re-read it after the resolver finishes]", .{path}) catch "";
                        }
                    } else {
                        out.note = std.fmt.allocPrint(a, "[shared workspace: a conflict resolver is working on {s}; your edit could not be rolled back, re-read it after the resolver finishes]", .{path}) catch "";
                    }
                } else |_| {
                    out.note = std.fmt.allocPrint(a, "[shared workspace: a conflict resolver is working on {s}; your edit could not be rolled back, re-read it after the resolver finishes]", .{path}) catch "";
                }
            } else {
                out.note = std.fmt.allocPrint(a, "[shared workspace: a conflict resolver is working on {s}; re-read it after the resolver finishes]", .{path}) catch "";
            }
            return out;
        }
        if (before_hash) |bh| {
            if (!std.mem.eql(u8, bh, after_hash)) {
                const own = findSeen(k, s.sid, path);
                // A writer that never read the file still gets the peer's
                // last-read version as a base, so a blind write cannot
                // silently discard a concurrent edit.
                const base_hash: ?[]const u8 = if (own) |seen| seen.hash else peerSeenBase(k, s.sid, s.cwd, path, bh);
                if (own != null and std.mem.eql(u8, own.?.hash, bh)) {
                    // The file is still the version this session read.
                } else if (base_hash != null and !std.mem.eql(u8, base_hash.?, bh) and
                    (own == null or anyPeerSeen(k, s.sid, path, bh)))
                {
                    const base = k.store.getBlob(a, base_hash.?) catch null;
                    const current = k.store.getBlob(a, bh) catch null;
                    const mine = k.store.getBlob(a, after_hash) catch null;
                    if (base != null and current != null and mine != null and
                        !isBinary(base.?) and !isBinary(current.?) and !isBinary(mine.?))
                    {
                        if (threeWay(k, a, base.?, current.?, mine.?, "workspace", "swarm")) |merged| {
                            const final_text = merged.text;
                            var wrote = true;
                            util.writeFile(k.io, path, final_text) catch {
                                wrote = false;
                            };
                            if (wrote) {
                                if (k.store.putBlob(final_text)) |h| {
                                    final_hash = a.dupe(u8, &h) catch final_hash;
                                    out.after_hash = final_hash;
                                } else |_| {}
                                if (merged.conflicts) {
                                    const started = startConflictResolver(k, writer, s, path);
                                    out.note = if (started)
                                        std.fmt.allocPrint(a, "[shared workspace: your edit of {s} conflicted with a concurrent swarm edit; conflict markers were written and a resolver was started]", .{path}) catch ""
                                    else
                                        std.fmt.allocPrint(a, "[shared workspace: your edit of {s} conflicted with a concurrent swarm edit; conflict markers were written but the resolver could not start]", .{path}) catch "";
                                } else {
                                    out.note = std.fmt.allocPrint(a, "[shared workspace: merged a concurrent swarm edit into {s}]", .{path}) catch "";
                                }
                            } else {
                                out.note = std.fmt.allocPrint(a, "[shared workspace: could not write the merged {s}]", .{path}) catch out.note;
                            }
                        } else {
                            out.note = std.fmt.allocPrint(a, "[shared workspace: three-way merge failed for {s}; re-read the file]", .{path}) catch "";
                        }
                    } else if (base != null and current != null and mine != null) {
                        out.note = std.fmt.allocPrint(a, "[shared workspace: {s} changed since it was last read; the concurrent edit was not merged automatically]", .{path}) catch "";
                    } else {
                        out.note = std.fmt.allocPrint(a, "[shared workspace: {s} changed since it was last read; the earlier contents are unavailable, so it was not merged]", .{path}) catch "";
                    }
                } else if (own == null) {
                    out.note = std.fmt.allocPrint(a, "[shared workspace: you wrote {s} without reading it; re-read it before further edits]", .{path}) catch "";
                } else {
                    out.note = std.fmt.allocPrint(a, "[shared workspace: {s} changed outside the tracked agents since you read it; it was not merged]", .{path}) catch "";
                }
            }
        }
        setSeen(k, s.sid, s.cwd, path, final_hash);
    }

    // Tell every other live swarm in this directory that the file moved.
    for (k.agents.children.items) |peer| {
        if (!peer.swarm or peer.id.len == 0 or std.mem.eql(u8, peer.id, s.sid)) continue;
        if (!std.mem.eql(u8, peer.scope.cwd, s.cwd)) continue;
        const seen = findSeen(k, peer.id, path);
        if (seen == null) continue; // it never read the file
        if (std.mem.eql(u8, seen.?.hash, final_hash)) continue;
        const msg = std.fmt.allocPrint(peer.arena.allocator(), "[shared workspace] {s} was changed by another agent. Re-read it before editing; if you have an uncommitted edit, reconcile it with the new contents.\n[live] {s}", .{
            path, if (out.note.len > 0) out.note else "the new contents are on disk",
        }) catch continue;
        peer.steer.append(k.gpa, msg) catch {};
    }
    return out;
}

fn startConflictResolver(k: *Kernel, writer: ?*Child, s: *Scope, path: []const u8) bool {
    // one resolver per file at a time
    for (k.agents.children.items) |c| {
        if (c.conflict_path.len > 0 and std.mem.eql(u8, c.conflict_path, path) and c.state != .done) return false;
    }
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parent = if (writer) |w| (w.scope.parent orelse w.scope) else s;
    const parent_sid = if (writer) |w| w.parent_sid else s.sid;
    var sids: std.ArrayList([]const u8) = .empty;
    if (writer) |w| sids.append(a, w.id) catch {};
    for (k.agents.children.items) |peer| {
        if (!peer.swarm) continue;
        if (writer != null and std.mem.eql(u8, peer.id, writer.?.id)) continue;
        if (!std.mem.eql(u8, peer.scope.cwd, s.cwd)) continue;
        if (findSeen(k, peer.id, path) == null) continue;
        sids.append(a, peer.id) catch {};
    }
    const task = std.fmt.allocPrint(a, "Resolve the merge conflict in {s}. The file contains conflict markers (<<<<<<<, |||||||, =======, >>>>>>>) from concurrent edits by agents sharing this workspace. Read it, combine both sides so both intents are preserved, and write the result with no conflict markers. Do not change other files. Report what you resolved.", .{path}) catch return false;
    const desc = std.fmt.allocPrint(a, "resolve {s}", .{util.basename(path)}) catch "resolve conflict";
    const call_id = util.newId(a, k.io, "sc_") catch "swarm-conflict";
    _ = spawn(k, a, .{
        .parent = parent,
        .call_id = call_id,
        .profile = &swarm_resolver_profile,
        .task = task,
        .description = desc,
        .context = .fresh,
        .worktree = false,
        .background = true,
        .model = parent.model,
        .schema = "",
        .conflict_path = path,
        .conflict_sids = sids.items,
    }, .none) catch |e| {
        k.notice(parent_sid, "swarm conflict resolver could not start: {s}", .{@errorName(e)});
        return false;
    };
    k.notice(parent_sid, "swarm conflict in {s}: resolver started", .{path});
    return true;
}

const GitRun = struct { code: i32, out: []const u8 };

fn gitRun(k: *Kernel, a: Allocator, args: []const []const u8, limit: usize) ?GitRun {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "git") catch return null;
    argv.appendSlice(a, args) catch return null;
    const r = std.process.run(a, k.io, .{
        .argv = argv.items,
        .environ_map = &k.child_env,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(1 << 20),
    }) catch return null;
    const code: i32 = switch (r.term) {
        .exited => |c| @intCast(c),
        else => -1,
    };
    return .{ .out = r.stdout, .code = code };
}

// ---- worktrees --------------------------------------------------------------------

const Worktree = struct { path: []const u8, base: []const u8 };

fn git(k: *Kernel, a: Allocator, args: []const []const u8) ?[]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "git") catch return null;
    argv.appendSlice(a, args) catch return null;
    const r = std.process.run(a, k.io, .{ .argv = argv.items, .environ_map = &k.child_env }) catch return null;
    if (!(r.term == .exited and r.term.exited == 0)) return null;
    return std.mem.trimEnd(u8, r.stdout, "\r\n");
}

fn makeWorktree(k: *Kernel, a: Allocator, cwd: []const u8, id: []const u8) !Worktree {
    const top = git(k, a, &.{ "-C", cwd, "rev-parse", "--show-toplevel" }) orelse return error.NotARepo;
    const base = git(k, a, &.{ "-C", top, "rev-parse", "HEAD" }) orelse return error.NotARepo;
    const dir = try util.join(a, &.{ k.cfg.data_dir, "worktrees", util.basename(top) });
    Io.Dir.cwd().createDirPath(k.io, dir) catch {};
    const path = try util.join(a, &.{ dir, id });
    const branch = try std.fmt.allocPrint(a, "oi/{s}", .{id});
    _ = git(k, a, &.{ "-C", top, "worktree", "add", "-q", "-b", branch, path, base }) orelse return error.GitFailed;
    return .{ .path = path, .base = base };
}

/// Appends what the agent changed in its worktree; removes an unchanged one.
fn worktreeSummary(k: *Kernel, a: Allocator, c: *Child, report: []const u8) []const u8 {
    const wt = c.worktree;
    // commit nothing on the agent's behalf: report the working-tree state
    const status = git(k, a, &.{ "-C", wt, "status", "--porcelain" }) orelse "";
    const commits = git(k, a, &.{ "-C", wt, "log", "--oneline", std.fmt.allocPrint(a, "{s}..HEAD", .{c.worktree_base}) catch "HEAD" }) orelse "";
    if (status.len == 0 and commits.len == 0) {
        const top = git(k, a, &.{ "-C", wt, "rev-parse", "--git-common-dir" }) orelse "";
        _ = git(k, a, &.{ "-C", wt, "worktree", "remove", "--force", wt });
        const branch = std.fmt.allocPrint(a, "oi/{s}", .{c.id}) catch "";
        if (top.len > 0) _ = git(k, a, &.{ "--git-dir", top, "branch", "-D", branch });
        return std.fmt.allocPrint(a, "{s}\n\n[worktree: no changes; removed]", .{report}) catch report;
    }
    const stat = git(k, a, &.{ "-C", wt, "diff", "--stat", c.worktree_base }) orelse "";
    return std.fmt.allocPrint(a, "{s}\n\n[worktree {s} (branch oi/{s}){s}{s}{s}{s}]", .{
        report,                                      wt,      c.id,
        if (commits.len > 0) "\ncommits:\n" else "", commits, if (stat.len > 0) "\nchanges:\n" else "",
        stat,
    }) catch report;
}

test "swarm conflict helpers" {
    try std.testing.expect(hasConflictMarkers("x\n<<<<<<< parent\na\n||||||| base\nb\n=======\nc\n>>>>>>> swarm\n"));
    try std.testing.expect(hasConflictMarkers("<<<<<<< only an opener\n"));
    try std.testing.expect(!hasConflictMarkers("plain text\n"));
    try std.testing.expect(isBinary("a\x00b"));
    try std.testing.expect(!isBinary("a text file"));
}

test parseProfile {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const p = try parseProfile(a, "rev",
        \\---
        \\description: "Reviews a diff"
        \\tools: [read, bash, mcp__github__*]
        \\mode: read-only
        \\model: inherit
        \\max_steps: 12
        \\context: fork
        \\---
        \\Be strict.
    , &why);
    try std.testing.expectEqualStrings("rev", p.name);
    try std.testing.expectEqualStrings("Reviews a diff", p.description);
    try std.testing.expectEqual(@as(usize, 3), p.tools.?.len);
    try std.testing.expectEqualStrings("mcp__github__*", p.tools.?[2]);
    try std.testing.expect(p.mode.? == .read_only);
    try std.testing.expectEqualStrings("", p.model);
    try std.testing.expectEqual(@as(u32, 12), p.max_steps);
    try std.testing.expect(p.context == .fork);
    try std.testing.expectEqualStrings("Be strict.", p.body);
    try std.testing.expectError(error.Invalid, parseProfile(a, "x", "---\nfoo: 1\n---\n", &why));
    try std.testing.expectEqualStrings("unknown key \"foo\"", why);
    try std.testing.expectError(error.Invalid, parseProfile(a, "Bad Name", "---\ndescription: d\n---\n", &why));
}
