//! `oi serve`: local HTTP daemon (OpenAPI 3.1 at /openapi.json, SSE at /events).
//!
//! Threading: one accept job, one job per connection. Read-only routes open
//! their own SQLite connection (WAL allows concurrent readers), so they
//! answer even while a turn runs. Mutating routes are executed on the main
//! thread, which owns the Kernel, through a command queue.
//!
//! Security: binds 127.0.0.1 unless `--host` says otherwise. The Host
//! header must be a loopback name to defeat DNS rebinding, and a browser
//! request from another site (its Origin) is refused, so web pages cannot
//! drive the daemon. On loopback no token is needed unless asked for
//! (`--token`, OI_SERVE_TOKEN); listening beyond loopback always needs one.
//! With a token, every route except /health needs `Authorization: Bearer
//! <token>` (or ?token=); it is printed and written to <data_dir>/serve.json
//! with 0600 perms.
//! Bound elsewhere (`--host`), IP-literal Hosts (which rebinding cannot
//! produce) and `--allow-host` names are accepted too.
//!
//! Web UI (`--web`): GET / and /s/{id} answer with the embedded single-page
//! app (web/, built into web/dist/index.html.gz). The page itself needs no
//! token; it reads one from the URL fragment printed at start and sends it
//! like any other client. It may not be framed (clickjacking approvals).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const json = @import("json.zig");
const util = @import("util.zig");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const rewind = @import("rewind.zig");
const commands = @import("commands.zig");
const config = @import("config.zig");
const subagent = @import("subagent.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const build_options = @import("build_options");
const version = build_options.version;

/// The web UI: gzipped HTML from `bun run build:web`, or a plain page that
/// explains how to build it.
const web_page = @embedFile("web_ui");

pub const Options = struct {
    port: u16 = 4096,
    /// The address to listen on ("" = 127.0.0.1). Anything but loopback
    /// makes the daemon reachable from other machines.
    host: []const u8 = "",
    /// Host header names accepted besides loopback and IP literals when
    /// listening beyond loopback (a LAN or Tailscale name).
    allow_hosts: []const []const u8 = &.{},
    /// Require a bearer token on loopback too (`--token`). Always on with
    /// `host` beyond loopback or OI_SERVE_TOKEN set.
    require_token: bool = false,
    /// Also serve the web UI.
    web: bool = false,
    /// GET /models: the models a client may pick from, as JSON
    /// ({current, effort, fast, models: [{id, name, provider, provider_name, connected, efforts, fast}]}); runs on the
    /// main thread. Null lists every model in the catalog.
    models: ?*const fn (k: *Kernel, a: Allocator) Allocator.Error![]const u8 = null,
};

const Server = struct {
    k: *Kernel,
    io: Io,
    gpa: Allocator,
    token: []const u8,
    port: u16,
    opts: Options,

    cmd_mu: Io.Mutex = .init,
    cmd_cond: Io.Condition = .init,
    cmds: std.ArrayList(*Cmd) = .empty,

    perm_mu: Io.Mutex = .init,
    /// Open approval requests by permission id ("p<n>").
    perms: std.StringArrayHashMapUnmanaged(Pending) = .empty,

    conns: Io.Group = .init,
    /// Listening beyond loopback (`--host`).
    exposed: bool = false,

    busy_mu: Io.Mutex = .init,
    /// Sessions with a turn running (roots and sub-agents; GET /session
    /// reports them, so a swarm's child session shows its live state too).
    busy: std.StringHashMapUnmanaged(void) = .empty,

    /// Kernel sink (main thread): follows turns starting and ending.
    /// Sub-agents do not emit turn_start/turn_end (only roots do), so their
    /// agent_start/agent_end mark their own sessions busy.
    fn track(srv: *Server, u: Kernel.Update) void {
        switch (u.kind) {
            .turn_start, .agent_start => {},
            .turn_end, .agent_end => {},
            else => return,
        }
        srv.busy_mu.lockUncancelable(srv.io);
        defer srv.busy_mu.unlock(srv.io);
        switch (u.kind) {
            .turn_start, .agent_start => {
                if (srv.busy.contains(u.session_id)) return;
                const key = srv.gpa.dupe(u8, u.session_id) catch return;
                srv.busy.put(srv.gpa, key, {}) catch srv.gpa.free(key);
            },
            .turn_end, .agent_end => {
                if (srv.busy.fetchRemove(u.session_id)) |kv| srv.gpa.free(kv.key);
            },
            else => unreachable,
        }
    }

    fn isBusy(srv: *Server, sid: []const u8) bool {
        srv.busy_mu.lockUncancelable(srv.io);
        defer srv.busy_mu.unlock(srv.io);
        return srv.busy.contains(sid);
    }
};

/// An approval request waiting for a client.
const Pending = struct {
    /// The kernel's ask id.
    ask: u32,
    /// Its `permission` notice as /events sends it (data JSON), for
    /// GET /permission: a client that connects later still sees it.
    update: []u8,
};

/// A kernel operation queued for the main thread. The connection job that
/// submitted it waits on `done`; `result` is owned by gpa.
const Cmd = struct {
    kind: Kind,
    sid: []const u8 = "",
    arg: []const u8 = "",
    status: u16 = 200,
    result: []u8 = &.{},
    done: Io.Event = .unset,

    const Kind = enum { new, prompt, rewind, @"export", import, cancel, children, commands, models, swarm, swarms, swarms_all, swarm_stop, add_project, remove_project };
};

/// A turn started by POST /session/{id}/prompt.
const Running = struct {
    srv: *Server,
    /// Set when the client waits for the result ("wait": true).
    cmd: ?*Cmd,
    sid: []const u8,
    model: []const u8,
    turn: ?*@import("Turn.zig") = null,

    fn done(r: *Running, k: *Kernel, _: Kernel.Result) void {
        const t = r.turn.?;
        const res = t.result;
        if (r.cmd) |cmd| {
            const gpa = r.srv.gpa;
            const err_json = if (res.err.len == 0) gpa.dupe(u8, "null") catch "" else json.quote(gpa, res.err) catch "\"error\"";
            defer gpa.free(err_json);
            cmd.result = std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"model\":{f},\"stop_reason\":{f},\"steps\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"error\":{s}}}", .{
                json.fmtString(r.sid), json.fmtString(r.model), json.fmtString(res.stop_reason), res.steps, res.tokens_in, res.tokens_out, res.cost_usd, err_json,
            }) catch &.{};
            cmd.done.set(k.io);
        }
        t.destroy();
        r.srv.gpa.free(r.sid);
        r.srv.gpa.free(r.model);
        r.srv.gpa.destroy(r);
    }
};

/// Runs the daemon until the process is killed.
pub fn run(k: *Kernel, opts: Options) u8 {
    const io = k.io;
    const gpa = k.gpa;
    const a = k.arena.allocator();
    const port = opts.port;
    var srv: Server = .{ .k = k, .io = io, .gpa = gpa, .token = "", .port = port, .opts = opts };

    var tok: [16]u8 = undefined;
    io.random(&tok);
    srv.token = a.dupe(u8, &std.fmt.bytesToHex(tok, .lower)) catch return 1;
    const env_tok = util.getenv(k.env, "OI_SERVE_TOKEN");
    if (env_tok.len > 0) srv.token = env_tok;
    const want_token = opts.require_token or env_tok.len > 0;

    const addr: net.IpAddress = if (opts.host.len == 0) .{ .ip4 = .loopback(port) } else net.IpAddress.parse(opts.host, port) catch {
        std.debug.print("oi serve: --host needs an IP address (such as 0.0.0.0 or 100.64.0.1), not \"{s}\"\n", .{opts.host});
        return 1;
    };
    var listener = addr.listen(io, .{ .reuse_address = true }) catch |e| {
        std.debug.print("oi serve: cannot listen on {s}:{d}: {s}\n", .{ if (opts.host.len > 0) opts.host else "127.0.0.1", port, @errorName(e) });
        return 1;
    };
    defer listener.deinit(io);
    srv.port = listener.socket.address.getPort();
    const exposed = opts.host.len > 0 and !isLoopbackHost(opts.host) and !std.mem.eql(u8, opts.host, "::1");
    srv.exposed = exposed;
    // beyond loopback the network can reach it: a token, always
    if (!want_token and !exposed) srv.token = "";
    // where this machine's own clients connect
    const any = std.mem.eql(u8, opts.host, "0.0.0.0") or std.mem.eql(u8, opts.host, "::");
    const local = if (!exposed or any) "127.0.0.1" else if (std.mem.findScalar(u8, opts.host, ':') != null) (std.fmt.allocPrint(a, "[{s}]", .{opts.host}) catch return 1) else opts.host;

    const info_path = util.join(a, &.{ k.cfg.data_dir, "serve.json" }) catch return 1;
    const info = std.fmt.allocPrint(a, "{{\"url\":\"http://{s}:{d}\",\"token\":{f},\"pid\":{d}}}", .{ local, srv.port, json.fmtString(srv.token), pid() }) catch return 1;
    writePrivate(io, k.cfg.data_dir, info_path, info) catch |e| {
        std.debug.print("oi serve: cannot write {s}: {s}\n", .{ info_path, @errorName(e) });
    };
    {
        var buf: [1024]u8 = undefined;
        var w = Io.File.stdout().writer(io, &buf);
        if (srv.token.len > 0) {
            w.interface.print("oi serve: http://{s}:{d}  (token {s}, also in {s})\n", .{ local, srv.port, srv.token, info_path }) catch {};
        } else {
            w.interface.print("oi serve: http://{s}:{d}\n", .{ local, srv.port }) catch {};
        }
        w.interface.writeAll("  OpenAPI: GET /openapi.json · stream: GET /events · prompt: POST /session/{id}/prompt\n") catch {};
        // the fragment never reaches a server or a Referer header
        if (opts.web) {
            if (srv.token.len > 0) {
                w.interface.print("  web UI: http://{s}:{d}/#token={s}\n", .{ local, srv.port, srv.token }) catch {};
            } else {
                w.interface.print("  web UI: http://{s}:{d}/\n", .{ local, srv.port }) catch {};
            }
        }
        if (srv.token.len == 0) {
            w.interface.writeAll("  warning: no token. Any program or user on this machine can use this port to run commands as you\n" ++
                "  (other websites cannot: their requests are refused). Start with --token to require one.\n") catch {};
        }
        if (exposed) {
            // like vite --host: every address other devices can use
            const path = if (opts.web) "/" else "";
            if (any) {
                const addrs = networkAddrs(a);
                for (addrs) |na| {
                    w.interface.print("  {s} http://{s}:{d}{s}{s}{s}\n", .{
                        if (na.tailscale) "Tailscale:" else "Network:  ", na.ip, srv.port, path, if (opts.web) "#token=" else "", if (opts.web) srv.token else "",
                    }) catch {};
                }
                if (addrs.len == 0) w.interface.print("  Network:   http://<this machine's address>:{d}{s}\n", .{ srv.port, path }) catch {};
            } else {
                w.interface.print("  Network:   http://{s}:{d}{s}{s}{s}\n", .{ local, srv.port, path, if (opts.web) "#token=" else "", if (opts.web) srv.token else "" }) catch {};
            }
            w.interface.print("  warning: listening on {s}: anyone who can reach this port and has the token can run commands here,\n" ++
                "  and plain HTTP shows the token to the network. Prefer a private network (Tailscale, a VPN) or a TLS proxy.\n", .{opts.host}) catch {};
        }
        w.interface.flush() catch {};
    }

    k.asker = .init(&srv, ask, dismiss);
    const tracker = k.subscribe(.init(&srv, Server.track));
    defer k.unsubscribe(tracker);
    defer k.asker = null;
    k.refreshCatalogInBackground();
    var acceptor = io.concurrent(acceptLoop, .{ &srv, &listener }) catch {
        std.debug.print("oi serve: cannot start the accept loop\n", .{});
        return 1;
    };
    defer {
        acceptor.cancel(io);
        srv.conns.cancel(io);
    }

    // Main thread: execute kernel commands in order, and pump the kernel
    // in between so turns on any number of sessions advance together.
    var batch: std.ArrayList(*Cmd) = .empty;
    defer batch.deinit(gpa);
    while (true) {
        srv.cmd_mu.lockUncancelable(io);
        std.mem.swap(std.ArrayList(*Cmd), &batch, &srv.cmds);
        srv.cmd_mu.unlock(io);
        for (batch.items) |cmd| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const deferred = exec(&srv, arena.allocator(), cmd) catch blk: {
                cmd.status = 500;
                cmd.result = gpa.dupe(u8, "{\"error\":\"out of memory\"}") catch &.{};
                break :blk false;
            };
            // a waited-for prompt answers when its turn ends
            if (!deferred) cmd.done.set(io);
        }
        batch.clearRetainingCapacity();
        k.pumpSmart(50);
    }
}

const pid = @import("platform.zig").pid;

/// Writes `data` to `path`, readable by the owner only.
fn writePrivate(io: Io, dir: []const u8, path: []const u8, data: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    const perms: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    var f = try cwd.createFile(io, path, .{ .permissions = perms });
    defer f.close(io);
    // an existing file keeps its mode on open; tighten it
    if (builtin.os.tag != .windows) f.setPermissions(io, perms) catch {};
    try f.writeStreamingAll(io, data);
}

/// A model's knobs for clients: the effort levels it accepts (empty: it
/// does not reason; null: any level) and whether it has fast mode.
pub fn modelCaps(b: *std.ArrayList(u8), a: Allocator, m: @import("catalog.zig").Model) Allocator.Error!void {
    if (!m.reasoning) {
        try b.appendSlice(a, "\"efforts\":[]");
    } else if (m.efforts.len == 0) {
        try b.appendSlice(a, "\"efforts\":null");
    } else {
        try b.appendSlice(a, "\"efforts\":[");
        for (m.efforts, 0..) |e, i| try b.print(a, "{s}{f}", .{ if (i > 0) "," else "", json.fmtString(e) });
        try b.append(a, ']');
    }
    try b.print(a, ",\"fast\":{}", .{m.fastMode() != .none});
}

/// Writes `"swarms":[…],"queued":[…]` (the caller closes the object) for
/// one session (`sid` = "" lists every session's). Reports are sent only
/// once a swarm settles: a polling client would otherwise refetch a long
/// report on every tick.
fn writeSwarms(b: *std.ArrayList(u8), a: Allocator, k: *Kernel, sid: []const u8) Allocator.Error!void {
    try b.appendSlice(a, "\"swarms\":[");
    var n: usize = 0;
    for (k.agents.swarms.items) |e| {
        if (sid.len > 0 and !std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (n > 0) try b.append(a, ',');
        const settled = e.state == .done or e.state == .failed;
        try b.print(a, "{{\"id\":{f},\"request_id\":{f},\"parent_session_id\":{f},\"state\":\"{s}\",\"description\":{f},\"cwd\":{f},\"report\":{f},\"footer\":{f},\"stop_reason\":{f},\"err\":{f},\"stopped\":{},\"delivered\":{},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d}}}", .{
            json.fmtString(e.id),
            json.fmtString(e.request_id),
            json.fmtString(e.parent_sid),
            @tagName(e.state),
            json.fmtString(e.description),
            json.fmtString(e.cwd),
            json.fmtString(if (settled) e.report else ""),
            json.fmtString(if (settled) e.footer else ""),
            json.fmtString(e.stop_reason),
            json.fmtString(e.err),
            e.stopped,
            e.delivered,
            e.tokens_in,
            e.tokens_out,
            e.cost_usd,
        });
        n += 1;
    }
    try b.appendSlice(a, "],\"queued\":[");
    var qn: usize = 0;
    for (k.agents.swarm_requests.items) |q| {
        if (sid.len > 0 and !std.mem.eql(u8, q.parent_sid, sid)) continue;
        if (qn > 0) try b.append(a, ',');
        try b.print(a, "{{\"request_id\":{f},\"parent_session_id\":{f},\"description\":{f}}}", .{
            json.fmtString(q.id),
            json.fmtString(q.parent_sid),
            json.fmtString(q.description),
        });
        qn += 1;
    }
    try b.append(a, ']');
}

/// Runs a command on the main thread. Returns true when the command's
/// `done` is set later (a prompt that waits for its turn).
fn exec(srv: *Server, a: Allocator, cmd: *Cmd) Allocator.Error!bool {
    const k = srv.k;
    const gpa = srv.gpa;
    switch (cmd.kind) {
        .cancel => {
            const ok = k.cancelSession(cmd.sid);
            cmd.status = if (ok) 202 else 409;
            cmd.result = try gpa.dupe(u8, if (ok) "{\"ok\":true}" else "{\"error\":\"no turn is running on this session\"}");
        },
        .children => {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(a, "{\"children\":[");
            for (k.store.children(a, cmd.sid) catch &.{}, 0..) |c, i| {
                var state: []const u8 = "done";
                for (k.agents.children.items) |live| if (std.mem.eql(u8, live.id, c.id)) {
                    state = @tagName(live.state);
                };
                if (i > 0) try b.append(a, ',');
                try b.print(a, "{{\"id\":{f},\"agent\":{f},\"title\":{f},\"state\":\"{s}\",\"events\":{d},\"spawn_event\":{f}}}", .{
                    json.fmtString(c.id), json.fmtString(c.agent), json.fmtString(c.title), state, c.n_events, json.fmtString(c.spawn_event),
                });
            }
            try b.appendSlice(a, "]}");
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .new => {
            const sid = k.store.createSession(a, if (cmd.arg.len > 0) cmd.arg else k.cfg.cwd, .{}) catch {
                cmd.status = 500;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(k.store.errmsg())});
                return false;
            };
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"id\":{f}}}", .{json.fmtString(sid)});
        },
        .prompt => {
            const info = (k.store.getSession(a, cmd.sid) catch null) orelse {
                cmd.status = 404;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"no such session\"}");
                return false;
            };
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            // explicit model, else the model this session last used, else the default
            var model_ref = json.str(v, "model");
            if (model_ref.len == 0) model_ref = k.sessionLastModel(a, info.id);
            var model = k.model;
            if (model_ref.len > 0) {
                if (k.catalog.resolve(model_ref)) |m| {
                    model = m;
                } else if (json.str(v, "model").len > 0) {
                    cmd.status = 400;
                    cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(try std.fmt.allocPrint(a, "unknown model \"{s}\"", .{model_ref}))});
                    return false;
                }
            }
            var why: []const u8 = "";
            var blocks = json.emptyArray(a);
            const img_blocks = agent.imageBlocks(a, json.arr(v, "images"), &why) catch |e| {
                cmd.status = 400;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(if (e == error.Invalid) why else "out of memory")});
                return false;
            };
            for (json.items(img_blocks)) |b| try json.push(&blocks, b);
            const file_blocks = agent.fileBlocks(k, a, json.arr(v, "files"), &why) catch |e| {
                cmd.status = 400;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(if (e == error.Invalid) why else "out of memory")});
                return false;
            };
            for (json.items(file_blocks)) |b| try json.push(&blocks, b);
            const prompt_blocks: json.Value = if (json.items(blocks).len > 0) blocks else .null;
            // per-turn effort and fast mode (default: the configured ones)
            const effort = json.str(v, "effort");
            if (effort.len > 0) for (config.effort_levels) |l| {
                if (std.mem.eql(u8, l, effort)) break;
            } else {
                cmd.status = 400;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"effort must be none, minimal, low, medium, high, xhigh or max\"}");
                return false;
            };
            const fast: ?bool = if (json.get(v, "fast")) |f| (if (f == .bool) f.bool else null) else null;
            const wait = json.boolean(v, "wait");
            const run_state = try gpa.create(Running);
            run_state.* = .{ .srv = srv, .cmd = if (wait) cmd else null, .sid = try gpa.dupe(u8, info.id), .model = try model.ref(gpa) };
            run_state.turn = agent.startPrompt(k, .{ .sid = info.id, .text = json.str(v, "text"), .model = model, .effort = if (effort.len > 0) effort else null, .fast = fast, .blocks = prompt_blocks }, .init(run_state, Running.done)) catch |e| {
                gpa.free(run_state.sid);
                gpa.free(run_state.model);
                gpa.destroy(run_state);
                cmd.status = if (e == error.Busy) 409 else 500;
                cmd.result = try gpa.dupe(u8, switch (e) {
                    error.Busy => "{\"error\":\"a turn is already running on this session\"}",
                    error.OutOfMemory => "{\"error\":\"out of memory\"}",
                    error.Store => "{\"error\":\"store error\"}",
                });
                return false;
            };
            if (wait) return true;
            cmd.status = 202;
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"model\":{f},\"status\":\"running\"}}", .{ json.fmtString(info.id), json.fmtString(run_state.model) });
        },
        .add_project, .remove_project => {
            const r = if (cmd.kind == .add_project) k.store.addProject(cmd.arg) else k.store.removeProject(cmd.arg);
            r catch {
                cmd.status = 500;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(k.store.errmsg())});
                return false;
            };
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"path\":{f}}}", .{json.fmtString(cmd.arg)});
        },
        .models => {
            k.refreshCatalogInBackground();
            if (srv.opts.models) |f| {
                cmd.result = try gpa.dupe(u8, try f(k, a));
                return false;
            }
            var b: std.ArrayList(u8) = .empty;
            try b.print(a, "{{\"current\":{f},\"effort\":{f},\"fast\":{},\"models\":[", .{ json.fmtString(try k.model.ref(a)), json.fmtString(k.cfg.effort), k.cfg.fast });
            var n: usize = 0;
            for (k.catalog.providers.values()) |p| for (p.models.values()) |m| {
                if (m.api == .unsupported) continue;
                try b.print(a, "{s}{{\"id\":{f},\"name\":{f},\"provider\":{f},\"provider_name\":{f},\"connected\":true,", .{ if (n > 0) "," else "", json.fmtString(try m.ref(a)), json.fmtString(m.name), json.fmtString(p.id), json.fmtString(p.name) });
                try modelCaps(&b, a, m);
                try b.append(a, '}');
                n += 1;
            };
            try b.appendSlice(a, "]}");
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .commands => {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(a, "{\"commands\":[");
            var n: usize = 0;
            for (commands.builtin) |c| {
                try b.print(a, "{s}{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":\"builtin\"}}", .{ if (n > 0) "," else "", json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.args) });
                n += 1;
            }
            for (k.commands.list.items) |c| try b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":{f}}}", .{ json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.argument_hint), json.fmtString(c.source) });
            for (k.skills.list.items) |sk| try b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":\"[task]\",\"source\":{f}}}", .{ json.fmtString(sk.name), json.fmtString(sk.description), json.fmtString(sk.path) });
            try b.appendSlice(a, "]}");
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .swarm => {
            const info = (k.store.getSession(a, cmd.sid) catch null) orelse {
                cmd.status = 404;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"no such session\"}");
                return false;
            };
            if (info.parent_session.len > 0) {
                cmd.status = 409;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"a sub-agent session cannot start a swarm\"}");
                return false;
            }
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            const msg = subagent.requestSwarm(k, a, cmd.sid, json.str(v, "task")) catch |e| {
                cmd.status = switch (e) {
                    error.Empty => 400,
                    error.NoSession => 404,
                    error.ReadOnly => 409,
                    error.OutOfMemory => 500,
                };
                const why: []const u8 = switch (e) {
                    error.Empty => "task is required",
                    error.NoSession => "no such session",
                    error.ReadOnly => "swarm sessions write files; leave read-only mode first",
                    error.OutOfMemory => "out of memory",
                };
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(why)});
                return false;
            };
            var b: std.ArrayList(u8) = .empty;
            try b.print(a, "{{\"text\":{f},", .{json.fmtString(msg)});
            try writeSwarms(&b, a, k, cmd.sid);
            try b.append(a, '}');
            cmd.status = 202;
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .swarms => {
            var b: std.ArrayList(u8) = .empty;
            try b.append(a, '{');
            try writeSwarms(&b, a, k, cmd.sid);
            try b.append(a, '}');
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .swarms_all => {
            var b: std.ArrayList(u8) = .empty;
            try b.append(a, '{');
            try writeSwarms(&b, a, k, "");
            try b.append(a, '}');
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .swarm_stop => {
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            // An empty id means every swarm of this session, as in the TUI.
            const which = if (json.boolean(v, "all")) "all" else json.str(v, "id");
            const n = subagent.stopSwarms(k, cmd.sid, which);
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"stopped\":{d}}}", .{n});
        },
        .rewind => {
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            const ev = (k.store.getEvent(a, json.str(v, "event_id")) catch null) orelse return notInSession(srv, cmd);
            if (cmd.sid.len > 0 and !std.mem.startsWith(u8, ev.session_id, cmd.sid)) return notInSession(srv, cmd);
            if (k.scopeOf(ev.session_id) != null) {
                cmd.status = 409;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"the session is busy\"}");
                return false;
            }
            const res = rewind.rewind(k, a, ev.session_id, ev.id, .{ .files = json.boolOr(v, "files", true), .force = json.boolean(v, "force") }) catch return notInSession(srv, cmd);
            const o = res.outcome;
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"head\":{f},\"restored\":{f},\"conflicts\":{f},\"failed\":{f}}}", .{
                json.fmtString(ev.session_id), json.fmtString(ev.id), json.fmtValue(try json.from(a, o.restored)), json.fmtValue(try json.from(a, o.conflicts)), json.fmtValue(try json.from(a, o.failed)),
            });
        },
        .@"export" => {
            const data = checkpoint.exportSession(k, a, cmd.sid) catch |e| {
                cmd.status = 404;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(errorText(e))});
                return false;
            };
            cmd.result = try gpa.dupe(u8, data);
        },
        .import => {
            const sid = checkpoint.importSession(k, a, cmd.arg, "") catch |e| {
                cmd.status = 400;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(errorText(e))});
                return false;
            };
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"id\":{f}}}", .{json.fmtString(sid)});
        },
    }
    return false;
}

fn notInSession(srv: *Server, cmd: *Cmd) Allocator.Error!bool {
    cmd.status = 404;
    cmd.result = try srv.gpa.dupe(u8, "{\"error\":\"no such event in this session\"}");
    return false;
}

fn errorText(e: anyerror) []const u8 {
    return switch (e) {
        error.NoSession, error.NotFound => "no such session",
        error.NotACheckpoint => "not an oi checkpoint",
        error.NoSessionId => "checkpoint has no session id",
        error.SessionExists => "that session already exists in this store",
        else => @errorName(e),
    };
}

/// Queues a command for the main thread and waits for it. The caller frees
/// `cmd.result` with gpa.
fn submit(srv: *Server, cmd: *Cmd) void {
    srv.cmd_mu.lockUncancelable(srv.io);
    srv.cmds.append(srv.gpa, cmd) catch {
        srv.cmd_mu.unlock(srv.io);
        cmd.status = 500;
        return;
    };
    srv.cmd_mu.unlock(srv.io);
    srv.cmd_cond.signal(srv.io);
    srv.k.wake();
    cmd.done.waitUncancelable(srv.io);
}

// ---- connections ----------------------------------------------------------------

fn acceptLoop(srv: *Server, listener: *net.Server) void {
    while (true) {
        const stream = listener.accept(srv.io) catch |e| switch (e) {
            error.Canceled => return,
            else => continue,
        };
        srv.conns.concurrent(srv.io, connection, .{ srv, stream }) catch {
            stream.close(srv.io);
        };
    }
}

/// The parts of a request the routes need, copied out of the head buffer.
const Req = struct {
    method: http.Method,
    path: []const u8,
    query: []const u8,
    host: []const u8 = "",
    authorization: []const u8 = "",
    accept_encoding: []const u8 = "",
    origin: []const u8 = "",
    body: []const u8 = "",
};

fn connection(srv: *Server, stream: net.Stream) void {
    const io = srv.io;
    defer stream.close(io);
    var arena: std.heap.ArenaAllocator = .init(srv.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var in_buf: [16 * 1024]u8 = undefined;
    var out_buf: [8 * 1024]u8 = undefined;
    var sr = stream.reader(io, &in_buf);
    var sw = stream.writer(io, &out_buf);
    var hs = http.Server.init(&sr.interface, &sw.interface);
    var request = hs.receiveHead() catch return;

    const target = a.dupe(u8, request.head.target) catch return;
    const q = std.mem.findScalar(u8, target, '?');
    var req: Req = .{
        .method = request.head.method,
        .path = if (q) |i| target[0..i] else target,
        .query = if (q) |i| target[i + 1 ..] else "",
    };
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) req.host = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) req.authorization = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) req.accept_encoding = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) req.origin = a.dupe(u8, h.value) catch return;
    }
    const has_body = request.head.content_length != null or request.head.transfer_encoding == .chunked;
    if ((request.head.content_length orelse 0) > max_body) {
        return respondJson(&request, 413, "{\"error\":\"request body over 32 MB\"}");
    }
    if (has_body) {
        var body_buf: [8192]u8 = undefined;
        const r = request.readerExpectContinue(&body_buf) catch return;
        req.body = r.allocRemaining(a, .limited(max_body)) catch return respondJson(&request, 413, "{\"error\":\"request body over 32 MB\"}");
    }
    route(srv, a, &request, req);
}

const max_body = 32 * 1024 * 1024;

fn respond(request: *http.Server.Request, status: u16, content_type: []const u8, body: []const u8) void {
    request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = content_type }},
    }) catch {};
}

fn respondJson(request: *http.Server.Request, status: u16, body: []const u8) void {
    respond(request, status, "application/json", body);
}

/// True for the names a browser uses for this machine.
/// Browsers name the page that made a request in Origin. Allowed: none (not
/// a browser, or a top-level navigation), this server itself, and pages
/// served from this machine (a dev server proxying the API).
fn originAllowed(origin: []const u8, host: []const u8) bool {
    if (origin.len == 0) return true;
    // "null" (sandboxed frames, file://) is someone else's page
    const sep = std.mem.find(u8, origin, "://") orelse return false;
    const o = origin[sep + 3 ..];
    if (std.ascii.eqlIgnoreCase(o, host)) return true;
    return std.ascii.eqlIgnoreCase(hostName(o), "localhost") or std.mem.eql(u8, hostName(o), "127.0.0.1") or std.mem.eql(u8, hostName(o), "[::1]");
}

test originAllowed {
    try std.testing.expect(originAllowed("", "127.0.0.1:4096"));
    try std.testing.expect(originAllowed("http://127.0.0.1:4096", "127.0.0.1:4096"));
    try std.testing.expect(originAllowed("http://localhost:5173", "127.0.0.1:4096"));
    try std.testing.expect(originAllowed("http://192.168.1.5:4096", "192.168.1.5:4096"));
    try std.testing.expect(!originAllowed("https://evil.example", "127.0.0.1:4096"));
    try std.testing.expect(!originAllowed("http://localhost.evil.example", "127.0.0.1:4096"));
    try std.testing.expect(!originAllowed("null", "127.0.0.1:4096"));
}

/// An address of this machine other devices may reach.
const NetAddr = struct {
    ip: []const u8,
    /// In Tailscale's range (100.64.0.0/10).
    tailscale: bool,
};

/// This machine's IPv4 addresses on interfaces that are up, loopback
/// excluded (empty where interfaces cannot be listed).
fn networkAddrs(a: Allocator) []const NetAddr {
    if (builtin.os.tag == .windows) return &.{};
    return posixAddrs(a) catch &.{};
}

// struct ifaddrs: the same layout on Linux (glibc, musl) and the BSDs
const Ifaddrs = extern struct {
    next: ?*Ifaddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*std.c.sockaddr,
    netmask: ?*std.c.sockaddr,
    ifu: ?*anyopaque,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(list: *?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(list: ?*Ifaddrs) void;

fn posixAddrs(a: Allocator) Allocator.Error![]const NetAddr {
    const iff_up = 0x1;
    const iff_loopback = 0x8;
    var list: ?*Ifaddrs = null;
    if (getifaddrs(&list) != 0) return &.{};
    defer freeifaddrs(list);
    var out: std.ArrayList(NetAddr) = .empty;
    var it = list;
    while (it) |ifa| : (it = ifa.next) {
        const sa = ifa.addr orelse continue;
        if (sa.family != std.c.AF.INET) continue;
        if (ifa.flags & iff_up == 0 or ifa.flags & iff_loopback != 0) continue;
        // container and VM bridges: other devices never reach them
        const name = std.mem.span(ifa.name);
        const virtual = [_][]const u8{ "docker", "br-", "veth", "virbr", "cni", "flannel", "podman" };
        if (for (virtual) |v| {
            if (std.mem.startsWith(u8, name, v)) break true;
        } else false) continue;
        const in: *const std.c.sockaddr.in = @ptrCast(@alignCast(sa));
        const b = std.mem.asBytes(&in.addr);
        try out.append(a, .{
            .ip = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }),
            .tailscale = b[0] == 100 and b[1] & 0xc0 == 64,
        });
    }
    // the LAN first, Tailscale after, like vite
    std.mem.sort(NetAddr, out.items, {}, struct {
        fn lt(_: void, x: NetAddr, y: NetAddr) bool {
            return !x.tailscale and y.tailscale;
        }
    }.lt);
    return out.items;
}

/// The Host header without its port (IPv6 literals keep their brackets).
fn hostName(host: []const u8) []const u8 {
    if (host.len == 0) return host;
    if (host[0] == '[') return host[0 .. (std.mem.findScalar(u8, host, ']') orelse host.len - 1) + 1];
    return if (std.mem.findScalarLast(u8, host, ':')) |i| host[0..i] else host;
}

/// Loopback always; listening beyond it, also IP literals (DNS rebinding
/// needs a name) and the names given with --allow-host.
fn hostAllowed(exposed: bool, allow_hosts: []const []const u8, host: []const u8) bool {
    if (isLoopbackHost(host)) return true;
    if (!exposed) return false;
    const name = hostName(host);
    const bare = std.mem.trim(u8, name, "[]");
    if (net.IpAddress.parse(bare, 0)) |_| return true else |_| {}
    for (allow_hosts) |h| if (std.ascii.eqlIgnoreCase(h, name)) return true;
    return false;
}

test hostAllowed {
    const allow = [_][]const u8{"box.tail1234.ts.net"};
    try std.testing.expect(hostAllowed(false, &allow, "localhost:4096"));
    try std.testing.expect(!hostAllowed(false, &allow, "192.168.1.5:4096"));
    try std.testing.expect(hostAllowed(true, &allow, "192.168.1.5:4096"));
    try std.testing.expect(hostAllowed(true, &allow, "[fd7a::1]:4096"));
    try std.testing.expect(hostAllowed(true, &allow, "Box.tail1234.ts.net:4096"));
    try std.testing.expect(!hostAllowed(true, &allow, "evil.example:4096"));
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return true;
    // strip the port; IPv6 literals keep their brackets
    const name = if (host[0] == '[')
        host[0 .. (std.mem.findScalar(u8, host, ']') orelse host.len - 1) + 1]
    else if (std.mem.findScalarLast(u8, host, ':')) |i| host[0..i] else host;
    const ok = [_][]const u8{ "127.0.0.1", "localhost", "[::1]" };
    for (ok) |o| if (std.mem.eql(u8, name, o)) return true;
    return false;
}

pub fn queryParam(query: []const u8, key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
        if (eq > 0 and std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
    }
    return "";
}

fn route(srv: *Server, a: Allocator, request: *http.Server.Request, req: Req) void {
    if (!hostAllowed(srv.exposed, srv.opts.allow_hosts, req.host)) return respondJson(request, 403, "{\"error\":\"bad Host header\"}");
    if (std.mem.eql(u8, req.path, "/health")) {
        const body = std.fmt.allocPrint(a, "{{\"ok\":true,\"name\":\"oi\",\"version\":{f},\"token\":{}}}", .{ json.fmtString(version), srv.token.len > 0 }) catch return;
        return respondJson(request, 200, body);
    }
    if (srv.opts.web and req.method == .GET and isWebRoute(req.path)) return webPage(a, request, req);
    // a browser on another site: never, token or not (CSRF)
    if (!originAllowed(req.origin, req.host)) return respondJson(request, 403, "{\"error\":\"cross-site request refused\"}");
    if (srv.token.len > 0) {
        const bearer = std.fmt.allocPrint(a, "Bearer {s}", .{srv.token}) catch return;
        if (!std.mem.eql(u8, req.authorization, bearer) and !std.mem.eql(u8, queryParam(req.query, "token"), srv.token)) {
            return respondJson(request, 401, "{\"error\":\"missing or bad bearer token (see serve.json)\"}");
        }
    }

    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, req.path, "/"), '/');
    const first = parts.next() orelse "";
    const sid = parts.next() orelse "";
    const sub = parts.next() orelse "";
    const verb = parts.next() orelse "";
    const get = req.method == .GET;
    const post = req.method == .POST;
    const eql = std.mem.eql;

    if (get and eql(u8, first, "openapi.json")) return respondJson(request, 200, openapi_spec);
    if (get and eql(u8, first, "events")) return events(srv, request, queryParam(req.query, "session"));
    if (get and eql(u8, first, "commands")) return command(srv, request, .{ .kind = .commands }, 200);
    if (get and eql(u8, first, "models")) return command(srv, request, .{ .kind = .models }, 200);
    if (get and eql(u8, first, "swarms") and sid.len == 0) return command(srv, request, .{ .kind = .swarms_all }, 200);
    if (eql(u8, first, "session")) {
        if (get and sid.len == 0) return withStore(srv, a, request, req.query, listSessions);
        if (post and sid.len == 0) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            return command(srv, request, .{ .kind = .new, .arg = json.str(v, "cwd") }, 201);
        }
        if (get and sub.len == 0) return withStore(srv, a, request, sid, showSession);
        if (get and eql(u8, sub, "tree")) return withStore(srv, a, request, sid, showTree);
        if (get and eql(u8, sub, "children")) return command(srv, request, .{ .kind = .children, .sid = sid }, 200);
        // via the main thread: export re-applies redaction with the live secret set
        if (get and eql(u8, sub, "checkpoint")) return command(srv, request, .{ .kind = .@"export", .sid = sid }, 200);
        if (post and eql(u8, sub, "prompt")) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            if (json.str(v, "text").len == 0 and json.arr(v, "images").len == 0 and json.arr(v, "files").len == 0) {
                return respondJson(request, 400, "{\"error\":\"text is required\"}");
            }
            return command(srv, request, .{ .kind = .prompt, .sid = sid, .arg = req.body }, 200);
        }
        if (post and eql(u8, sub, "cancel")) return command(srv, request, .{ .kind = .cancel, .sid = sid }, 202);
        // A swarm starts a background child session; it answers at once,
        // also while a turn runs on the parent.
        if (post and eql(u8, sub, "swarm") and verb.len == 0) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            if (json.str(v, "task").len == 0) return respondJson(request, 400, "{\"error\":\"task is required\"}");
            return command(srv, request, .{ .kind = .swarm, .sid = sid, .arg = req.body }, 202);
        }
        if (post and eql(u8, sub, "swarm") and eql(u8, verb, "stop")) {
            return command(srv, request, .{ .kind = .swarm_stop, .sid = sid, .arg = req.body }, 200);
        }
        if (get and eql(u8, sub, "swarms")) return command(srv, request, .{ .kind = .swarms, .sid = sid }, 200);
        if (post and eql(u8, sub, "rewind")) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            if (json.str(v, "event_id").len == 0) return respondJson(request, 400, "{\"error\":\"event_id is required\"}");
            return command(srv, request, .{ .kind = .rewind, .sid = sid, .arg = req.body }, 200);
        }
    }
    if (eql(u8, first, "project") and sid.len == 0) {
        if (get) return withStore(srv, a, request, "", listProjects);
        const delete = req.method == .DELETE;
        if (post or delete) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            // a removed project's directory may be gone already
            const path = (if (post) projectPath(srv, a, json.str(v, "path")) else absPath(srv, a, json.str(v, "path"))) catch |e| {
                const msg = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(switch (e) {
                    error.NotAbsolute => "path must be absolute (or start with ~)",
                    error.NotADirectory => "not a directory",
                    error.OutOfMemory => "out of memory",
                })}) catch return;
                return respondJson(request, 400, msg);
            };
            return command(srv, request, .{ .kind = if (post) .add_project else .remove_project, .arg = path }, if (post) 201 else 200);
        }
    }
    if (post and eql(u8, first, "upload") and sid.len == 0) return upload(srv, a, request, req);
    if (get and eql(u8, first, "fs") and sid.len == 0) return listDirs(srv, a, request, urlDecode(a, queryParam(req.query, "path")) catch return, eql(u8, queryParam(req.query, "files"), "1"));
    if (post and eql(u8, first, "checkpoint") and sid.len == 0) return command(srv, request, .{ .kind = .import, .arg = req.body }, 201);
    if (post and eql(u8, first, "permission") and sid.len > 0) {
        const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
        const decision = json.str(v, "decision");
        if (!eql(u8, decision, "allow") and !eql(u8, decision, "always") and !eql(u8, decision, "reject")) {
            return respondJson(request, 400, "{\"error\":\"decision must be allow|always|reject\"}");
        }
        srv.perm_mu.lockUncancelable(srv.io);
        const kv = srv.perms.fetchOrderedRemove(sid);
        srv.perm_mu.unlock(srv.io);
        const e = kv orelse return respondJson(request, 404, "{\"error\":\"no such permission request (answered, expired or cancelled)\"}");
        srv.gpa.free(e.key);
        srv.gpa.free(e.value.update);
        srv.k.answer(e.value.ask, if (eql(u8, decision, "allow")) .yes else if (eql(u8, decision, "always")) .always else .no);
        return respondJson(request, 200, "{\"ok\":true}");
    }
    if (get and eql(u8, first, "permission") and sid.len == 0) return listPermissions(srv, a, request);
    respondJson(request, 404, "{\"error\":\"not found\"}");
}

/// The paths the web UI answers: the app root and a session's page.
fn isWebRoute(path: []const u8) bool {
    return std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html") or std.mem.startsWith(u8, path, "/s/");
}

fn webPage(a: Allocator, request: *http.Server.Request, req: Req) void {
    const gzipped = build_options.web_ui_gzip;
    var body: []const u8 = web_page;
    var gzip = false;
    if (gzipped) {
        if (std.ascii.findIgnoreCase(req.accept_encoding, "gzip") != null) {
            gzip = true;
        } else {
            // a client without gzip (plain curl): inflate it here
            var in: Io.Reader = .fixed(web_page);
            const window = a.alloc(u8, std.compress.flate.max_window_len) catch return;
            var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
            body = d.reader.allocRemaining(a, .unlimited) catch return respond(request, 500, "text/plain", "cannot inflate the web UI");
        }
    }
    const headers = [_]http.Header{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        // the page can approve commands: never inside another site's frame
        .{ .name = "x-frame-options", .value = "DENY" },
        .{ .name = "content-security-policy", .value = "frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'" },
        .{ .name = "content-encoding", .value = "gzip" },
    };
    request.respond(body, .{
        .keep_alive = false,
        .extra_headers = if (gzip) &headers else headers[0 .. headers.len - 1],
    }) catch {};
}

/// Runs `cmd` on the main thread and sends its result; a 200 becomes `ok_status`.
fn command(srv: *Server, request: *http.Server.Request, cmd_in: Cmd, ok_status: u16) void {
    var cmd = cmd_in;
    submit(srv, &cmd);
    defer srv.gpa.free(cmd.result);
    respondJson(request, if (cmd.status == 200) ok_status else cmd.status, cmd.result);
}

const ReadRoute = fn (srv: *Server, s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) anyerror!void;

/// Runs a read-only route on its own lightweight read-only SQLite connection.
fn withStore(srv: *Server, a: Allocator, request: *http.Server.Request, sid: []const u8, comptime f: ReadRoute) void {
    var msg: [256]u8 = @splat(0);
    var s = Store.openReadOnly(srv.io, srv.k.cfg.db_path, &msg) catch {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(std.mem.sliceTo(&msg, 0))}) catch return;
        return respondJson(request, 500, body);
    };
    defer s.close();
    f(srv, &s, a, request, sid) catch |e| {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(@errorName(e))}) catch return;
        respondJson(request, 500, body);
    };
}

/// GET /session[?cwd=dir][&limit=n]: root sessions, newest first.
fn listSessions(srv: *Server, s: *Store, a: Allocator, request: *http.Server.Request, query: []const u8) !void {
    const limit = std.math.clamp(std.fmt.parseInt(usize, queryParam(query, "limit"), 10) catch 100, 1, 2000);
    const cwd = try urlDecode(a, queryParam(query, "cwd"));
    const list = if (cwd.len > 0) try s.listSessionsIn(a, cwd, limit) else try s.listSessions(a, limit);
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("{\"sessions\":[");
    for (list, 0..) |info, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"events\":{d},\"created_ns\":{d},\"running\":{}}}", .{
            json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head), info.n_events, info.created_ns, srv.isBusy(info.id),
        });
    }
    try w.writeAll("]}");
    respondJson(request, 200, aw.written());
}

/// GET /project: projects, most recently used first, and where a session
/// starts when no project is given.
fn listProjects(srv: *Server, s: *Store, a: Allocator, request: *http.Server.Request, _: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print("{{\"default\":{f},\"home\":{f},\"projects\":[", .{ json.fmtString(srv.k.cfg.cwd), json.fmtString(util.homeDir(srv.k.env)) });
    for (try s.listProjects(a), 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"path\":{f},\"name\":{f},\"sessions\":{d},\"last_ns\":{d}}}", .{
            json.fmtString(p.path), json.fmtString(std.fs.path.basename(p.path)), p.sessions, p.last_ns,
        });
    }
    try w.writeAll("]}");
    respondJson(request, 200, aw.written());
}

/// `~` expanded and `..` resolved; absolute paths only.
fn absPath(srv: *Server, a: Allocator, raw: []const u8) error{ NotAbsolute, OutOfMemory }![]const u8 {
    const p = std.mem.trim(u8, raw, " \t\r\n");
    const home = util.homeDir(srv.k.env);
    const full = if (std.mem.eql(u8, p, "~"))
        home
    else if (std.mem.startsWith(u8, p, "~/") or std.mem.startsWith(u8, p, "~\\"))
        try util.join(a, &.{ home, p[2..] })
    else
        p;
    if (full.len == 0 or !std.fs.path.isAbsolute(full)) return error.NotAbsolute;
    return std.fs.path.resolveAlloc(a, &.{full});
}

/// A project's directory: absolute, existing. (Removing takes any path.)
fn projectPath(srv: *Server, a: Allocator, raw: []const u8) error{ NotAbsolute, NotADirectory, OutOfMemory }![]const u8 {
    const p = try absPath(srv, a, raw);
    var d = Io.Dir.cwd().openDir(srv.io, p, .{}) catch return error.NotADirectory;
    d.close(srv.io);
    return p;
}

/// GET /fs?path=dir[&files=1]: the directories in `dir` (default: home),
/// and with files=1 its other entries too, for folder and file pickers.
fn listDirs(srv: *Server, a: Allocator, request: *http.Server.Request, raw: []const u8, with_files: bool) void {
    const io = srv.io;
    const path = absPath(srv, a, if (raw.len > 0) raw else "~") catch |e| return respondJson(request, 400, if (e == error.NotAbsolute) "{\"error\":\"path must be absolute (or start with ~)\"}" else "{\"error\":\"out of memory\"}");
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f},\"path\":{f}}}", .{ json.fmtString(switch (e) {
            error.FileNotFound => "no such directory",
            error.NotDir => "not a directory",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            else => @errorName(e),
        }), json.fmtString(path) }) catch return;
        return respondJson(request, 404, body);
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const is_dir = switch (entry.kind) {
            .directory => true,
            // a link to a directory counts
            .sym_link => blk: {
                var sub = dir.openDir(io, entry.name, .{}) catch break :blk false;
                sub.close(io);
                break :blk true;
            },
            else => false,
        };
        if (is_dir) {
            names.append(a, a.dupe(u8, entry.name) catch break) catch break;
        } else if (with_files) {
            files.append(a, a.dupe(u8, entry.name) catch break) catch break;
        }
        if (names.items.len + files.items.len >= 5000) break;
    }
    const order = struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            // visible first, then case-insensitive
            const hx = x.len > 0 and x[0] == '.';
            const hy = y.len > 0 and y[0] == '.';
            if (hx != hy) return hy;
            return std.ascii.lessThanIgnoreCase(x, y);
        }
    }.lt;
    std.mem.sort([]const u8, names.items, {}, order);
    std.mem.sort([]const u8, files.items, {}, order);
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    const parent = std.fs.path.dirname(path) orelse "";
    w.print("{{\"path\":{f},\"parent\":{f},\"home\":{f},\"sep\":{f},\"dirs\":[", .{
        json.fmtString(path), json.fmtString(parent), json.fmtString(util.homeDir(srv.k.env)), json.fmtString(std.fs.path.sep_str),
    }) catch return;
    for (names.items, 0..) |n, i| w.print("{s}{f}", .{ if (i > 0) "," else "", json.fmtString(n) }) catch return;
    w.writeAll("],\"files\":[") catch return;
    for (files.items, 0..) |n, i| w.print("{s}{f}", .{ if (i > 0) "," else "", json.fmtString(n) }) catch return;
    w.writeAll("]}") catch return;
    respondJson(request, 200, aw.written());
}

/// POST /upload?name=file: the body, saved under <data_dir>/uploads where
/// the agent can read it (`@path`), for clients on another device.
fn upload(srv: *Server, a: Allocator, request: *http.Server.Request, req: Req) void {
    const name = uploadName(a, urlDecode(a, queryParam(req.query, "name")) catch return) catch return;
    var id: [8]u8 = undefined;
    srv.io.random(&id);
    const dir = util.join(a, &.{ srv.k.cfg.data_dir, "uploads", &std.fmt.bytesToHex(id, .lower) }) catch return;
    const path = util.join(a, &.{ dir, name }) catch return;
    writePrivate(srv.io, dir, path, req.body) catch |e| {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(@errorName(e))}) catch return;
        return respondJson(request, 500, body);
    };
    const body = std.fmt.allocPrint(a, "{{\"path\":{f},\"name\":{f},\"size\":{d}}}", .{ json.fmtString(path), json.fmtString(name), req.body.len }) catch return;
    respondJson(request, 201, body);
}

/// A file name safe to create: the last path segment, no control
/// characters, not empty or a dot name, at most 200 bytes.
fn uploadName(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var base = raw;
    if (std.mem.findLastAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| if (c >= 0x20 and c != 0x7f and c != ':') try out.append(a, c);
    var n = std.mem.trim(u8, out.items, " .");
    if (n.len == 0) n = "file";
    return n[0..@min(n.len, 200)];
}

test uploadName {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("passwd", try uploadName(a, "../../etc/passwd"));
    try std.testing.expectEqualStrings("file", try uploadName(a, ".."));
    try std.testing.expectEqualStrings("my notes.txt", try uploadName(a, "C:\\x\\my notes.txt"));
    try std.testing.expectEqualStrings("file", try uploadName(a, ""));
}

/// Percent-decodes a query value (`+` is a space).
fn urlDecode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, s, "%+") == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            out.appendAssumeCapacity(' ');
        } else if (c == '%' and i + 2 < s.len + 1 and i + 3 <= s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out.appendAssumeCapacity(b);
                i += 2;
            } else |_| out.appendAssumeCapacity(c);
        } else out.appendAssumeCapacity(c);
    }
    return out.items;
}

test urlDecode {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const x = try urlDecode(arena.allocator(), "%2Fhome%2Fme+x%zz");
    try std.testing.expectEqualStrings("/home/me x%zz", x);
}

fn showSession(srv: *Server, s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) !void {
    const info = (try s.getSession(a, sid)) orelse return respondJson(request, 404, "{\"error\":\"no such session\"}");
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"running\":{},\"path\":[", .{
        json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head), srv.isBusy(info.id),
    });
    for (try s.path(a, info.head), 0..) |ev, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":{f},\"kind\":{f},\"ts_ns\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"tainted\":{},\"payload\":{s}}}", .{
            json.fmtString(ev.id), json.fmtString(ev.kind), ev.ts_ns, ev.tokens_in, ev.tokens_out, ev.tainted, ev.payload,
        });
    }
    try w.writeAll("]}");
    respondJson(request, 200, aw.written());
}

fn showTree(_: *Server, s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(a);
    checkpoint.renderStoreTree(s, a, sid, &aw.writer) catch |e| switch (e) {
        error.NoSession => return respond(request, 404, "text/plain", "no such session"),
        else => |x| return x,
    };
    respond(request, 200, "text/plain; charset=utf-8", aw.written());
}

/// GET /permission: the open approval requests, oldest first.
fn listPermissions(srv: *Server, a: Allocator, request: *http.Server.Request) void {
    var b: std.ArrayList(u8) = .empty;
    b.appendSlice(a, "{\"permissions\":[") catch return;
    srv.perm_mu.lockUncancelable(srv.io);
    for (srv.perms.values(), 0..) |p, i| {
        if (i > 0) b.append(a, ',') catch break;
        b.appendSlice(a, p.update) catch break;
    }
    srv.perm_mu.unlock(srv.io);
    b.appendSlice(a, "]}") catch return;
    respondJson(request, 200, b.items);
}

// ---- SSE fan-out ------------------------------------------------------------------

/// One /events subscriber. The kernel sink (main thread) queues formatted
/// events; the connection job writes them out.
const Subscriber = struct {
    gpa: Allocator,
    io: Io,
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    /// Session id prefix ("" = every session).
    filter: []const u8,

    const max_queued_events = 1024;

    fn sink(sub: *Subscriber, u: Kernel.Update) void {
        // a session filter also matches its sub-agents' sessions
        if (sub.filter.len > 0 and u.session_id.len > 0 and !std.mem.startsWith(u8, u.session_id, sub.filter) and
            !(u.root_session_id.len > 0 and std.mem.startsWith(u8, u.root_session_id, sub.filter))) return;
        // Format the full SSE frame in a single allocation (avoids double-allocating per token).
        const msg = std.fmt.allocPrint(
            sub.gpa,
            "event: {s}\ndata: {{\"session_id\":{f},\"text\":{f},\"tool_id\":{f},\"tool_name\":{f},\"is_error\":{},\"parent_session_id\":{f},\"parent_tool_id\":{f},\"root_session_id\":{f},\"agent\":{f},\"depth\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"raw\":{f}}}\n\n",
            .{
                u.kind.name(),
                json.fmtString(u.session_id),        json.fmtString(u.text),           json.fmtString(u.tool_id),         json.fmtString(u.tool_name), u.is_error,
                json.fmtString(u.parent_session_id), json.fmtString(u.parent_tool_id), json.fmtString(u.root_session_id), json.fmtString(u.agent),     u.depth,
                u.tokens_in,                         u.tokens_out,                     u.cost_usd,                        json.fmtString(u.raw),
            },
        ) catch return;
        sub.mu.lockUncancelable(sub.io);
        if (sub.queue.items.len >= max_queued_events) {
            // Drop oldest event to keep slow/stalled SSE clients bounded in RAM.
            sub.gpa.free(sub.queue.orderedRemove(0));
        }
        sub.queue.append(sub.gpa, msg) catch sub.gpa.free(msg);
        sub.mu.unlock(sub.io);
        sub.cond.signal(sub.io);
    }
};

/// The data of an /events message (the Update schema).
fn updateJson(gpa: Allocator, u: Kernel.Update) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"text\":{f},\"tool_id\":{f},\"tool_name\":{f},\"is_error\":{},\"parent_session_id\":{f},\"parent_tool_id\":{f},\"root_session_id\":{f},\"agent\":{f},\"depth\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"raw\":{f}}}", .{
        json.fmtString(u.session_id),        json.fmtString(u.text),           json.fmtString(u.tool_id),         json.fmtString(u.tool_name), u.is_error,
        json.fmtString(u.parent_session_id), json.fmtString(u.parent_tool_id), json.fmtString(u.root_session_id), json.fmtString(u.agent),     u.depth,
        u.tokens_in,                         u.tokens_out,                     u.cost_usd,                        json.fmtString(u.raw),
    });
}

fn events(srv: *Server, request: *http.Server.Request, filter: []const u8) void {
    const io = srv.io;
    var bw = request.respondStreaming(&.{}, .{ .respond_options = .{
        .transfer_encoding = .none,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } }) catch return;
    bw.writer.writeAll(": oi event stream\n\n") catch return;
    bw.flush() catch return;

    var sub: Subscriber = .{ .gpa = srv.gpa, .io = io, .filter = filter };
    const id = srv.k.subscribe(.init(&sub, Subscriber.sink));
    defer {
        srv.k.unsubscribe(id);
        for (sub.queue.items) |m| srv.gpa.free(m);
        sub.queue.deinit(srv.gpa);
    }
    var batch: std.ArrayList([]u8) = .empty;
    defer batch.deinit(srv.gpa);
    const keepalive_ms: i64 = 15 * std.time.ms_per_s;
    var last = util.monoMs(io);
    while (true) {
        sub.mu.lockUncancelable(io);
        if (sub.queue.items.len == 0) {
            const elapsed = util.monoMs(io) - last;
            const wait_ms = @max(keepalive_ms - elapsed, 100);
            sub.cond.waitTimeout(io, &sub.mu, .{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } }) catch |e| switch (e) {
                error.Canceled => {
                    sub.mu.unlock(io);
                    return;
                },
                else => {},
            };
        }
        std.mem.swap(std.ArrayList([]u8), &batch, &sub.queue);
        sub.mu.unlock(io);
        var failed = false;
        for (batch.items) |m| {
            if (!failed) bw.writer.writeAll(m) catch {
                failed = true;
            };
            srv.gpa.free(m);
        }
        const n = batch.items.len;
        batch.clearRetainingCapacity();
        if (failed) return;
        if (n > 0) {
            bw.flush() catch return;
            last = util.monoMs(io);
        } else if (util.monoMs(io) - last >= keepalive_ms) {
            bw.writer.writeAll(": keepalive\n\n") catch return;
            bw.flush() catch return;
            last = util.monoMs(io);
        }
    }
}

/// Permission requests go out on the SSE stream as `permission` events
/// carrying a permission id; any authenticated client answers with
/// POST /permission/{id}. Other turns keep running meanwhile.
fn ask(srv: *Server, k: *Kernel, q: Kernel.Ask) void {
    var pid_buf: [16]u8 = undefined;
    const perm_id = std.fmt.bufPrint(&pid_buf, "p{d}", .{q.id}) catch unreachable;
    var text_buf: [1024]u8 = undefined;
    const label = if (q.label.len > 0) (std.fmt.allocPrint(srv.gpa, "[{s}] ", .{q.label}) catch "") else "";
    defer if (label.len > 0) srv.gpa.free(label);
    const text = std.fmt.bufPrint(&text_buf, "permission {s}: {s}{s} (POST /permission/{s} {{\"decision\":\"allow|always|reject\"}})", .{ perm_id, label, util.cutUtf8(q.summary, 800), perm_id }) catch q.summary;
    // details for clients that render approvals: the diff, the rules "always" saves
    var raw_arena: std.heap.ArenaAllocator = .init(srv.gpa);
    defer raw_arena.deinit();
    const ra = raw_arena.allocator();
    const raw = json.stringify(ra, json.object(ra, .{ .permission_id = perm_id, .command = q.command, .diff = q.diff, .rules = json.from(ra, q.rules) catch json.emptyArray(ra) }) catch json.emptyObject()) catch "";
    // a sub-agent's request belongs to the session the user is watching
    const root = if (k.scopeOf(q.session_id)) |sc| sc.root().sid else q.session_id;
    const u: Kernel.Update = .{ .kind = .notice, .session_id = q.session_id, .parent_session_id = q.parent_session_id, .root_session_id = root, .agent = q.agent, .tool_name = q.tool, .tool_id = perm_id, .text = text, .raw = raw };

    const key = srv.gpa.dupe(u8, perm_id) catch return k.answer(q.id, .no);
    const data = updateJson(srv.gpa, u) catch {
        srv.gpa.free(key);
        return k.answer(q.id, .no);
    };
    srv.perm_mu.lockUncancelable(srv.io);
    srv.perms.put(srv.gpa, key, .{ .ask = q.id, .update = data }) catch {
        srv.perm_mu.unlock(srv.io);
        srv.gpa.free(key);
        srv.gpa.free(data);
        return k.answer(q.id, .no);
    };
    srv.perm_mu.unlock(srv.io);
    k.emit(u);
}

/// The agent was cancelled before the client answered.
fn dismiss(srv: *Server, id: u32) void {
    var pid_buf: [16]u8 = undefined;
    const perm_id = std.fmt.bufPrint(&pid_buf, "p{d}", .{id}) catch return;
    srv.perm_mu.lockUncancelable(srv.io);
    const kv = srv.perms.fetchOrderedRemove(perm_id);
    srv.perm_mu.unlock(srv.io);
    if (kv) |e| {
        srv.gpa.free(e.key);
        srv.gpa.free(e.value.update);
    }
}

test isLoopbackHost {
    try std.testing.expect(isLoopbackHost("127.0.0.1:4096"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("[::1]:80"));
    try std.testing.expect(!isLoopbackHost("evil.example"));
    try std.testing.expect(!isLoopbackHost("localhost.evil.example:80"));
    try std.testing.expectEqualStrings("abc", queryParam("x=1&token=abc", "token"));
    try std.testing.expectEqualStrings("", queryParam("tokenx=1", "token"));
    try std.testing.expect(isWebRoute("/"));
    try std.testing.expect(isWebRoute("/s/abc"));
    try std.testing.expect(!isWebRoute("/session"));
    try std.testing.expect(!isWebRoute("/events"));
}

pub const openapi_spec =
    \\{
    \\  "openapi": "3.1.0",
    \\  "info": {"title": "oi agent harness", "version": "0.1.22", "description": "Local daemon driving the oi session engine. With a token (--token, OI_SERVE_TOKEN, or --host), all routes except /health require Authorization: Bearer <token>; GET /health says whether one is needed. Requests from other websites (Origin) are refused."},
    \\  "servers": [{"url": "http://127.0.0.1:4096"}],
    \\  "components": {
    \\    "securitySchemes": {"bearer": {"type": "http", "scheme": "bearer"}},
    \\    "schemas": {
    \\      "Session": {"type": "object", "properties": {"id": {"type": "string"}, "title": {"type": "string"}, "cwd": {"type": "string"}, "head": {"type": "string"}, "events": {"type": "integer"}, "created_ns": {"type": "integer"}, "running": {"type": "boolean", "description": "a turn is running"}}},
    \\      "Event": {"type": "object", "properties": {"id": {"type": "string"}, "kind": {"type": "string", "enum": ["user", "assistant", "tool_result", "inner_tool_call", "tools_activated", "compaction", "plugin_load", "plugin_reload", "steer", "agent_spawn", "agent_report"]}, "ts_ns": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "tainted": {"type": "boolean"}, "payload": {"type": "object"}}},
    \\      "Child": {"type": "object", "description": "A sub-agent session started by this session", "properties": {"id": {"type": "string"}, "agent": {"type": "string"}, "title": {"type": "string"}, "state": {"type": "string", "enum": ["queued", "running", "done"]}, "events": {"type": "integer"}, "spawn_event": {"type": "string"}}},
    \\      "Swarm": {"type": "object", "description": "A temporary parallel session in the parent's working tree and branch", "properties": {"id": {"type": "string", "description": "child session id (\"\" until it starts)"}, "request_id": {"type": "string"}, "parent_session_id": {"type": "string", "description": "the root session that started it"}, "state": {"type": "string", "enum": ["queued", "running", "done", "failed"]}, "description": {"type": "string"}, "cwd": {"type": "string"}, "report": {"type": "string", "description": "final report, once the swarm settles"}, "footer": {"type": "string"}, "stop_reason": {"type": "string"}, "err": {"type": "string"}, "stopped": {"type": "boolean"}, "delivered": {"type": "boolean", "description": "its report has joined the parent conversation"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}}},
    \\      "Update": {"type": "object", "description": "Data of every /events message", "properties": {"session_id": {"type": "string"}, "text": {"type": "string"}, "tool_id": {"type": "string"}, "tool_name": {"type": "string"}, "is_error": {"type": "boolean"}, "parent_session_id": {"type": "string", "description": "set for a sub-agent's session"}, "parent_tool_id": {"type": "string", "description": "the parent's agent tool call"}, "root_session_id": {"type": "string"}, "agent": {"type": "string"}, "depth": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}, "raw": {"type": "string", "description": "JSON details: a tool_call's input; a permission notice's {permission_id, command, diff, rules}"}}},
    \\      "TurnResult": {"type": "object", "properties": {"session_id": {"type": "string"}, "model": {"type": "string"}, "stop_reason": {"type": "string"}, "steps": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}, "error": {"type": ["string", "null"]}}},
    \\      "Error": {"type": "object", "properties": {"error": {"type": "string"}}}
    \\    }
    \\  },
    \\  "security": [{"bearer": []}],
    \\  "paths": {
    \\    "/health": {"get": {"security": [], "summary": "Liveness", "responses": {"200": {"description": "ok"}}}},
    \\    "/session": {
    \\      "get": {"summary": "List root sessions, newest first", "parameters": [{"name": "cwd", "in": "query", "schema": {"type": "string"}, "description": "only this project's"}, {"name": "limit", "in": "query", "schema": {"type": "integer", "default": 100, "maximum": 2000}}], "responses": {"200": {"description": "sessions", "content": {"application/json": {"schema": {"type": "object", "properties": {"sessions": {"type": "array", "items": {"$ref": "#/components/schemas/Session"}}}}}}}}},
    \\      "post": {"summary": "Create a session", "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"cwd": {"type": "string"}}}}}}, "responses": {"201": {"description": "created", "content": {"application/json": {"schema": {"type": "object", "properties": {"id": {"type": "string"}}}}}}}}
    \\    },
    \\    "/session/{id}": {"get": {"summary": "Session with its current branch (root to head)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "session", "content": {"application/json": {"schema": {"allOf": [{"$ref": "#/components/schemas/Session"}, {"type": "object", "properties": {"path": {"type": "array", "items": {"$ref": "#/components/schemas/Event"}}}}]}}}}, "404": {"description": "not found"}}}},
    \\    "/session/{id}/tree": {"get": {"summary": "Event tree (text)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "tree", "content": {"text/plain": {}}}}}},
    \\    "/session/{id}/prompt": {"post": {"summary": "Start a turn (slash commands and @-mentions in the text are expanded). Returns 202 at once (deltas and turn_end stream on /events); with \"wait\": true it answers when the turn ends. Turns on different sessions run concurrently.", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"required": true, "content": {"application/json": {"schema": {"type": "object", "properties": {"text": {"type": "string"}, "model": {"type": "string", "description": "provider/model; defaults to the model the session last used"}, "effort": {"type": "string", "enum": ["none", "minimal", "low", "medium", "high", "xhigh", "max"], "description": "reasoning effort for this turn, clamped to what the model accepts; defaults to the configured one"}, "fast": {"type": "boolean", "description": "fast mode (faster output at premium pricing) where the model has it; defaults to the configured setting"}, "wait": {"type": "boolean", "default": false}, "images": {"type": "array", "description": "images sent with the text (PNG, JPEG, GIF, WebP; at most 5 MB each)", "items": {"type": "object", "required": ["media_type", "data"], "properties": {"media_type": {"type": "string"}, "data": {"type": "string", "description": "base64"}}}}, "files": {"type": "array", "description": "any files sent with the text (text, images, PDF, audio, or arbitrary binaries up to 32 MB each)", "items": {"type": "object", "required": ["data"], "properties": {"name": {"type": "string"}, "media_type": {"type": "string"}, "data": {"type": "string", "description": "base64"}}}}}}}}}, "responses": {"202": {"description": "turn started"}, "200": {"description": "turn finished (wait: true)", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/TurnResult"}}}}, "400": {"description": "missing text, unknown model or invalid attachment"}, "409": {"description": "a turn is already running on this session"}}}},
    \\    "/session/{id}/cancel": {"post": {"summary": "Cancel this session's running turn and the sub-agents it waits on (background sub-agents keep running)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"202": {"description": "cancelling"}, "409": {"description": "no turn is running"}}}},
    \\    "/session/{id}/children": {"get": {"summary": "The sub-agent sessions this session started", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "children", "content": {"application/json": {"schema": {"type": "object", "properties": {"children": {"type": "array", "items": {"$ref": "#/components/schemas/Child"}}}}}}}}}},
    \\    "/session/{id}/swarm": {"post": {"summary": "Start a swarm: a temporary parallel session in this working tree and branch. Returns 202 at once, also while a turn runs; several may run at once, and its report joins the conversation when it finishes.", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"required": true, "content": {"application/json": {"schema": {"type": "object", "required": ["task"], "properties": {"task": {"type": "string"}}}}}}, "responses": {"202": {"description": "{text, swarms, queued}"}, "400": {"description": "missing task"}, "404": {"description": "no such session"}, "409": {"description": "read-only mode"}}}},
    \\    "/session/{id}/swarms": {"get": {"summary": "This session's swarm sessions (live, finished and queued), newest state; reports are included once a swarm settles", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "{swarms: [Swarm], queued: [{request_id, description}]}"}}}},
    \\    "/swarms": {"get": {"summary": "Every swarm session in this daemon, with parent_session_id, for a client that lists them under their parent", "responses": {"200": {"description": "{swarms: [Swarm], queued: [{request_id, parent_session_id, description}]}"}}}},
    \\    "/session/{id}/swarm/stop": {"post": {"summary": "Cancel this session's swarm sessions and their conflict resolvers", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"id": {"type": "string", "description": "a child session id prefix; omit to stop all"}, "all": {"type": "boolean"}}}}}}, "responses": {"200": {"description": "{stopped: n}"}}}},
    \\    "/session/{id}/rewind": {"post": {"summary": "Move the head to an earlier event and restore the files oi wrote since", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "required": ["event_id"], "properties": {"event_id": {"type": "string"}, "files": {"type": "boolean", "default": true, "description": "also restore the workspace files"}, "force": {"type": "boolean", "default": false, "description": "overwrite files changed since oi wrote them"}}}}}}, "responses": {"200": {"description": "moved; lists restored, conflicting and failed files"}, "409": {"description": "the session is busy"}}}},
    \\    "/project": {"get": {"summary": "Projects: the directories sessions ran in plus added ones, most recently used first", "responses": {"200": {"description": "{default, home, projects: [{path, name, sessions, last_ns}]}"}}}, "post": {"summary": "Add a project (an existing directory; ~ is expanded)", "requestBody": {"content": {"application/json": {"schema": {"type": "object", "required": ["path"], "properties": {"path": {"type": "string"}}}}}}, "responses": {"201": {"description": "added"}, "400": {"description": "not an absolute path or not a directory"}}}, "delete": {"summary": "Remove a project from the list (its sessions are kept)", "requestBody": {"content": {"application/json": {"schema": {"type": "object", "required": ["path"], "properties": {"path": {"type": "string"}}}}}}, "responses": {"200": {"description": "removed"}}}},
    \\    "/upload": {"post": {"summary": "Save a file where the agent can read it (mention the returned path as @path)", "parameters": [{"name": "name", "in": "query", "schema": {"type": "string"}}], "requestBody": {"content": {"application/octet-stream": {}}}, "responses": {"201": {"description": "{path, name, size}"}, "413": {"description": "over 32 MB"}}}},
    \\    "/fs": {"get": {"summary": "A directory's subdirectories (and with files=1 its files), for folder and file pickers", "parameters": [{"name": "path", "in": "query", "schema": {"type": "string", "description": "absolute or ~; default ~"}}, {"name": "files", "in": "query", "schema": {"type": "string", "enum": ["1"]}}], "responses": {"200": {"description": "{path, parent, home, sep, dirs: [name], files: [name]}"}, "404": {"description": "missing or unreadable"}}}},
    \\    "/models": {"get": {"summary": "Models to pick from: those of providers with credentials, and the default", "responses": {"200": {"description": "{current, models: [{id, name, provider, connected}]}"}}}},
    \\    "/commands": {"get": {"summary": "Slash commands the agent expands: /compact, custom commands, skills", "responses": {"200": {"description": "{commands: [{name, description, argument_hint, source}]}"}}}},
    \\    "/session/{id}/checkpoint": {"get": {"summary": "Export a portable checkpoint (no credentials)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "checkpoint document"}}}},
    \\    "/checkpoint": {"post": {"summary": "Import a checkpoint", "requestBody": {"content": {"application/json": {}}}, "responses": {"201": {"description": "imported"}}}},
    \\    "/permission": {"get": {"summary": "Open permission requests (the data of their /events notices), for clients that connect after they were announced", "responses": {"200": {"description": "{permissions: [Update]}"}}}},
    \\    "/permission/{id}": {"post": {"summary": "Answer a permission request announced on /events", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"decision": {"type": "string", "enum": ["allow", "always", "reject"]}}}}}}, "responses": {"200": {"description": "recorded"}}}},
    \\    "/events": {"get": {"summary": "Server-Sent Events (data: Update): text, thinking, tool_call, tool_result, notice, error, turn_start, turn_end, agent_start, agent_end, agent_status, title. ?session= also matches that session's sub-agents.", "parameters": [{"name": "session", "in": "query", "schema": {"type": "string"}}], "responses": {"200": {"description": "event stream", "content": {"text/event-stream": {}}}}}},
    \\    "/openapi.json": {"get": {"summary": "This document", "responses": {"200": {"description": "OpenAPI 3.1"}}}}
    \\  }
    \\}
;
