//! Tool dispatch. One entry point for every caller (native loop, Codemode
//! scripts, plugins): resolve the tool, run before_tool hooks, ask the
//! capability gate (permission rules and mode, approval with a diff for
//! file changes), run it on the right plane, run after_tool hooks, then
//! redact secrets and taint-frame the output before it can re-enter model
//! context. Write and edit calls record the file's contents before and
//! after, so a rewind can restore the workspace.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const tools = @import("tools.zig");
const search = @import("search.zig");
const web = @import("web.zig");
const shells = @import("shells.zig");
const media = @import("media.zig");
const diff = @import("diff.zig");
const hooks = @import("hooks.zig");
const sandbox = @import("sandbox.zig");
const platform = @import("platform.zig");
const replay = @import("replay.zig");
const secrets = @import("secrets.zig");
const subagent = @import("subagent.zig");
const reviewer = @import("reviewer.zig");
const spill = @import("spill.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Kind = enum { unknown, core, meta, plugin, mcp, agent };

pub const Resolved = struct {
    kind: Kind,
    class: gate.ToolClass = .meta,
    name: []const u8,
    /// Index into the plane's tool registry.
    plugin_tool: usize = 0,
    mcp_server: []const u8 = "",
    mcp_tool: []const u8 = "",
    /// Output is untrusted evidence.
    taint: bool = false,
    /// The tool's result text is a JSON envelope
    /// {"content", "images"?, "change"?} (core and MCP tools).
    envelope: bool = false,
};

pub const Origin = enum {
    /// The native agent loop (tool_use from the model).
    loop,
    /// An ephemeral Codemode isolate.
    codemode,
    /// A plugin calling oi.tools.call.
    plugin,

    pub fn name(o: Origin) []const u8 {
        return @tagName(o);
    }
};

pub const Ctx = struct {
    /// The agent the call is made for (its session, policy, cwd, cancel
    /// token). Must stay alive until the call's continuation runs; dispatch
    /// retains it while the call is in flight.
    scope: *Scope,
    origin: Origin = .loop,
    /// tool_use id when origin == .loop.
    call_id: []const u8 = "",

    pub fn sid(dc: Ctx) []const u8 {
        return dc.scope.sid;
    }
};

/// Built-in tools that are not in the turn-1 list: tool_search finds them
/// (or, without the QuickJS plane, they are always listed). A background
/// shell activates bash_output and bash_kill by itself.
pub const deferred_core = [_]struct { name: []const u8, schema: []const u8 }{
    .{ .name = "web_fetch", .schema = web.fetch_schema },
    .{ .name = "web_search", .schema = web.search_schema },
    .{ .name = "bash_output", .schema = shells.output_schema },
    .{ .name = "bash_kill", .schema = shells.kill_schema },
};

pub fn isDeferredCore(name: []const u8) bool {
    for (deferred_core) |d| if (std.mem.eql(u8, d.name, name)) return true;
    return false;
}

/// `who`: the session the call is made in (it decides which MCP servers
/// count).
pub fn resolve(k: *Kernel, name: []const u8, who: Kernel.SessionRef) Resolved {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "grep") or eql(u8, name, "glob")) return .{ .kind = .core, .class = .read, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return .{ .kind = .core, .class = .write, .name = name, .envelope = true };
    if (eql(u8, name, "bash")) return .{ .kind = .core, .class = .shell, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "bash_output")) return .{ .kind = .core, .class = .meta, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "bash_kill")) return .{ .kind = .core, .class = .meta, .name = name, .envelope = true };
    if (eql(u8, name, "web_fetch") or eql(u8, name, "web_search")) return .{ .kind = .core, .class = .net, .name = name, .taint = true, .envelope = true };
    // a sub-agent's report is written after reading untrusted data
    if (eql(u8, name, subagent.tool_name)) return .{ .kind = .agent, .class = .meta, .name = name, .taint = true };
    if (k.ext) |e| {
        if (e.vtable.resolve(e.ptr, name, who)) |r| return r;
    }
    return .{ .kind = .unknown, .name = name };
}

/// Starts a tool call; `cont` receives Result{ok=true, text={"content":..,"is_error":..}}.
/// Schema-guided coercion runs first so before_tool hooks, the capability gate,
/// approval diffs, and tool execution all see the coerced input.
/// before_tool hooks run next (they may deny or rewrite the input); the
/// capability gate always runs afterwards on whatever input survives.
/// `name`, `input` and `dc` strings must stay valid until `cont` runs.
pub fn start(k: *Kernel, dc: Ctx, name: []const u8, input_in: json.Value, cont_in: Cont) void {
    // held until `finish`: the call may outlive whoever started it
    dc.scope.retain();
    var input = input_in;
    var cont = cont_in;
    if (input == .object and input.object.count() > 0) {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        if (toolSchema(k, sa, name, .of(dc.scope))) |schema| {
            const coerced = coerceInput(sa, schema, input) catch Coerced{ .value = input, .changed = false };
            if (coerced.changed) {
                if (Owned.create(k, coerced.value, cont)) |owned| {
                    input = owned.input;
                    cont = .init(owned, Owned.done);
                } else |_| {}
            }
        }
    }
    if (hooks.any(k, .before_tool)) {
        const st = k.gpa.create(Before) catch return startGated(k, dc, name, input, cont, "out of memory");
        st.* = .{ .dc = dc, .name = name, .input = input, .cont = cont };
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const s = dc.scope;
        const payload = json.object(a, .{
            .event = "before_tool",
            .name = name,
            .input = input,
            .origin = dc.origin.name(),
            .session_id = s.sid,
            // sub-agent calls: the profile and depth, so policies can differ
            .agent = s.agent,
            .depth = @as(i64, s.depth),
            .parent_session_id = if (s.parent) |par| par.sid else "",
        }) catch json.emptyObject();
        return hooks.run(k, s, .before_tool, payload, name, .init(st, Before.done));
    }
    startGated(k, dc, name, input, cont, "");
}

const Before = struct {
    dc: Ctx,
    name: []const u8,
    input: json.Value,
    cont: Cont,

    fn done(st: *Before, k: *Kernel, r: Result) void {
        defer k.gpa.destroy(st);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const v = json.parseOrNull(sa, r.text) orelse json.emptyObject();
        const reason = json.str(v, "deny");
        if (reason.len > 0) {
            // a hook that failed reports "before_tool hook failed: ..."
            const why = if (std.mem.startsWith(u8, reason, "before_tool hook failed"))
                reason
            else
                std.fmt.allocPrint(sa, "blocked by hook policy: {s}", .{reason}) catch "blocked by hook policy";
            return startGated(k, st.dc, st.name, st.input, st.cont, why);
        }
        if (json.get(v, "input")) |rewritten| {
            if (rewritten == .object) {
                // the rewritten input must outlive this continuation
                const owned = Owned.create(k, rewritten, st.cont) catch return startGated(k, st.dc, st.name, st.input, st.cont, "out of memory");
                return startGated(k, st.dc, st.name, owned.input, .init(owned, Owned.done), "");
            }
        }
        startGated(k, st.dc, st.name, st.input, st.cont, "");
    }
};

/// A tool input copied to the heap, freed when the tool finishes.
const Owned = struct {
    arena: std.heap.ArenaAllocator,
    input: json.Value,
    cont: Cont,

    fn create(k: *Kernel, v: json.Value, cont: Cont) !*Owned {
        const o = try k.gpa.create(Owned);
        o.* = .{ .arena = .init(k.gpa), .input = .null, .cont = cont };
        o.input = try json.clone(o.arena.allocator(), v);
        return o;
    }

    fn done(o: *Owned, k: *Kernel, r: Result) void {
        const cont = o.cont;
        o.arena.deinit();
        k.gpa.destroy(o);
        cont.run(k, r);
    }
};

/// Starts a tool on the next pump tick. Used by host functions so that tool
/// dispatch (and any hook it triggers) never runs re-entrantly inside JS.
pub fn startDeferred(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont) void {
    const st = k.gpa.create(Before) catch return cont.run(k, .failure("out of memory"));
    st.* = .{ .dc = dc, .name = name, .input = input, .cont = cont };
    dc.scope.retain();
    k.complete(.init(st, struct {
        fn run(s: *Before, kk: *Kernel, _: Result) void {
            const copy = s.*;
            kk.gpa.destroy(s);
            start(kk, copy.dc, copy.name, copy.input, copy.cont);
            copy.dc.scope.release();
        }
    }.run), .success(""));
}

const Pending = struct {
    dc: Ctx,
    tool: Resolved,
    cont: Cont,
    input: json.Value,
    /// The tool actually executed (vs. denied / unknown).
    ran: bool = false,
    /// Per-call state that must outlive the job (the bash argv, the
    /// approval summary, the result being post-processed).
    arena: std.heap.ArenaAllocator,
    /// Rules an "always" answer saves.
    suggested: []const []const u8 = &.{},
    /// The approval prompt's one-line summary.
    summary: []const u8 = "",
    /// The user is being asked because auto-mode review blocked or failed.
    after_review: bool = false,
    /// Post-processing state (after_tool hooks run in between).
    out: Post = .{},
};

/// A finished tool's result on its way back.
const Post = struct {
    content: []const u8 = "",
    is_error: bool = false,
    images: json.Value = .null,
    attachments: json.Value = .null,
    /// {"path","before","after"} entries recorded on the tool_result.
    files: json.Value = .null,
    /// Sub-agent report fields.
    footer: []const u8 = "",
    meta: ?json.Value = null,
};

fn startGated(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont, deny_reason: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const s = dc.scope;

    const tool = resolve(k, name, .of(s));
    const p = k.gpa.create(Pending) catch {
        s.release();
        return cont.run(k, .failure("out of memory"));
    };
    p.* = .{ .dc = dc, .tool = tool, .cont = cont, .input = input, .arena = .init(k.gpa) };
    const pc: Cont = .init(p, finish);

    if (k.replay) |st| {
        // recorded results only (with --deep, sub-agents run from their recordings)
        if (!(st.deep and tool.kind == .agent and dc.origin == .loop and deny_reason.len == 0)) {
            const r = replay.tool(k, sa, dc, name, deny_reason);
            return k.complete(pc, r);
        }
    }
    if (tool.kind == .unknown) {
        const msg = std.fmt.allocPrint(sa, "unknown tool \"{s}\". Built-in tools: read, write, edit, bash, grep, glob{s}", .{ name, if (k.ext != null) "; use tool_search to discover more" else "" }) catch "unknown tool";
        return k.complete(pc, .failure(msg));
    }
    if (!s.allows(name)) {
        const msg = std.fmt.allocPrint(sa, "\"{s}\" is not available to the {s} agent", .{ name, if (s.agent.len > 0) s.agent else "current" }) catch "tool not available";
        return k.complete(pc, .failure(msg));
    }
    if (input != .object) return k.complete(pc, .failure("tool input must be a JSON object"));

    var v = gate.check(k, sa, s, tool.class, name, input) catch gate.Verdict{ .decision = .deny, .reason = "out of memory" };
    if (deny_reason.len > 0) v = .{ .decision = .deny, .reason = deny_reason };
    if (v.decision == .ask or v.decision == .review) {
        const pa = p.arena.allocator();
        p.summary = pa.dupe(u8, v.summary) catch "";
        p.suggested = dupeList(pa, v.suggest) catch &.{};
        if (v.decision == .review) return reviewer.start(k, s, name, input, dc.call_id, p, reviewed);
        return askUser(k, p);
    }
    proceed(k, p, v.decision == .allow, v.reason);
}

fn askUser(k: *Kernel, p: *Pending) void {
    const pa = p.arena.allocator();
    const s = p.dc.scope;
    const name = p.tool.name;
    const command = if (p.tool.class == .shell) (pa.dupe(u8, json.str(p.input, "command")) catch "") else "";
    const preview_diff = if (p.tool.class == .write) approvalDiff(k, pa, s, name, p.input) else "";
    hooks.notify(k, s, "approval", p.summary);
    k.requestApproval(s, name, p.summary, p.dc.call_id, command, .{ .diff = preview_diff, .rules = p.suggested }, .init(p, approved));
}

/// The auto-mode reviewer's verdict on a call. A block goes back to the
/// agent with its reason; after too many blocks, or when the reviewer gives
/// no verdict, the user decides instead.
fn reviewed(p: *Pending, k: *Kernel, v: reviewer.Verdict) void {
    const s = p.dc.scope;
    const root = s.root();
    switch (v) {
        .allow => {
            root.review_blocks_row = 0;
            proceed(k, p, true, "");
        },
        .block => |reason| {
            root.review_blocks_row += 1;
            root.review_blocks_total += 1;
            k.noticeFor(s, "auto mode blocked {s}: {s}", .{ util.firstLine(p.summary, 120), util.firstLine(reason, 200) });
            if (root.review_blocks_row >= reviewer.max_blocks_in_row or root.review_blocks_total >= reviewer.max_blocks_total) {
                k.noticeFor(s, "auto mode blocked {d} calls in a row ({d} this session): asking you instead", .{ root.review_blocks_row, root.review_blocks_total });
                p.after_review = true;
                return askUser(k, p);
            }
            const msg = std.fmt.allocPrint(p.arena.allocator(), "{s}{s}. Do not try to get around this block; find a safer way, or ask the user to run or approve it.", .{ reviewer.blocked_prefix, reason }) catch reviewer.blocked_prefix;
            proceed(k, p, false, msg);
        },
        .unavailable => |why| {
            k.noticeFor(s, "auto-mode review unavailable ({s}): asking you instead", .{util.firstLine(why, 200)});
            p.after_review = true;
            askUser(k, p);
        },
    }
}

fn dupeList(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

/// The unified diff a write or edit would make, for the approval prompt.
/// Runs in a local scratch arena so up to 16+ MiB of temporary file/diff
/// buffers are freed immediately instead of staying pinned in `p.arena`.
fn approvalDiff(k: *Kernel, a: Allocator, s: *Scope, name: []const u8, input: json.Value) []const u8 {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const p = json.str(input, "path");
    const abs = gate.canonicalPath(sa, k.io, k.env, s.cwd, p) catch return "";
    const old: ?[]const u8 = Io.Dir.cwd().readFileAlloc(k.io, abs, sa, .limited(8 << 20)) catch null;
    const new: []const u8 = if (std.mem.eql(u8, name, "write"))
        json.str(input, "content")
    else blk: {
        var n: usize = 0;
        const ed = tools.applyEdit(sa, old orelse return "", json.str(input, "old_string"), json.str(input, "new_string"), json.boolean(input, "replace_all"), &n) catch return "";
        break :blk ed.text;
    };
    const u = diff.unified(sa, old orelse "", new, .{ .path = gate.relToCwd(s.cwd, abs), .old_exists = old != null, .max_lines = 400 }) catch return "";
    // file contents go to a terminal: no control sequences
    const out = a.dupe(u8, u.text) catch return "";
    for (out) |*c| {
        if ((c.* < 0x20 and c.* != '\n' and c.* != '\t') or c.* == 0x7f) c.* = '?';
    }
    return out;
}

/// The client answered an approval request.
fn approved(p: *Pending, k: *Kernel, r: Result) void {
    const ans = r.text;
    const yes = std.mem.eql(u8, ans, "yes") or std.mem.eql(u8, ans, "always");
    // approving a call auto mode held back resumes auto mode
    if (yes and p.after_review) p.dc.scope.root().review_blocks_row = 0;
    if (std.mem.eql(u8, ans, "always")) {
        k.allowAlways(p.arena.allocator(), p.dc.scope.cwd, p.suggested);
        return proceed(k, p, true, "");
    }
    if (yes) return proceed(k, p, true, "");
    if (std.mem.eql(u8, ans, "none")) return proceed(k, p, false, if (p.after_review)
        "auto mode held this call back and no interactive client is attached to approve it"
    else
        "this call needs approval but no interactive client is attached (use --yes for auto mode, or --yolo to approve every call)");
    proceed(k, p, false, if (p.dc.scope.cancel.requested()) "cancelled" else "the user denied this call");
}

fn proceed(k: *Kernel, p: *Pending, allow: bool, reason: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const dc = p.dc;
    const s = dc.scope;
    const tool = p.tool;
    const input = p.input;
    const pc: Cont = .init(p, finish);
    // the agent tool announces itself (agent_start); others show a call line
    k.emitFor(s, .{ .kind = .tool_call, .tool_id = dc.call_id, .tool_name = tool.name, .text = preview(sa, tool.name, input), .raw = json.stringify(sa, input) catch "{}" });
    if (!allow) {
        const msg = std.fmt.allocPrint(sa, "permission denied: {s}", .{reason}) catch "permission denied";
        return k.complete(pc, .failure(msg));
    }
    p.ran = true;

    switch (tool.kind) {
        .core => startCore(k, p, pc),
        .agent => subagent.start(k, dc, input, pc),
        .meta, .plugin, .mcp => if (k.ext) |e| e.vtable.start(e.ptr, dc, tool, input, pc) else k.complete(pc, .failure("tool plane not available")),
        .unknown => unreachable,
    }
}

fn startCore(k: *Kernel, p: *Pending, pc: Cont) void {
    const eql = std.mem.eql;
    const s = p.dc.scope;
    const name = p.tool.name;
    const input = p.input;
    const pa = p.arena.allocator();
    const owner = s.root().sid;
    // background shells and their readers live on the main thread
    if (eql(u8, name, "bash") and json.boolean(input, "run_in_background")) {
        const cmd = json.str(input, "command");
        const argv = shellArgv(k, pa, s, input, cmd) catch return k.complete(pc, .failure("out of memory"));
        const out = shells.start(k, pa, owner, cmd, argv, s.cwd);
        // bash_output and bash_kill become callable on the next step
        if (!out.is_error and s.sid.len > 0) _ = k.store.append(pa, s.sid, "tools_activated", "{\"names\":[\"bash_kill\",\"bash_output\"]}", .{}) catch {};
        return k.complete(pc, envelopeResult(pa, out));
    }
    if (eql(u8, name, "bash_output")) return k.complete(pc, envelopeResult(pa, shells.output(k, pa, owner, input)));
    if (eql(u8, name, "bash_kill")) return k.complete(pc, envelopeResult(pa, shells.kill(k, pa, owner, input)));

    var job: CoreJob = .{
        .k = k,
        .name = name,
        .input = input,
        .env = .{ .io = k.io, .env = k.env, .cwd = s.cwd },
        .cancel = &s.cancel,
    };
    if (eql(u8, name, "bash")) {
        job.bash = bashParams(k, pa, s, input) catch return k.complete(pc, .failure("out of memory"));
    } else if (eql(u8, name, "grep") or eql(u8, name, "glob")) {
        // deny / ask rules apply to every file the search reads
        var list: std.ArrayList(@import("rules.zig").Rule) = .empty;
        for (k.cfg.permissions.rules.items) |r| if (r.effect != .allow) list.append(pa, r) catch {};
        job.search_rules = list.items;
    } else if (eql(u8, name, "web_fetch") or eql(u8, name, "web_search")) {
        job.trusted_hosts = dupeList(pa, k.cfg.permissions.trustedHosts(pa) catch &.{}) catch &.{};
    }
    k.spawn(pc, runCore, job);
}

/// The sandbox-wrapped argv for a bash call, its approved `write_paths`
/// added to the write roots.
fn shellArgv(k: *Kernel, a: Allocator, s: *Scope, input: json.Value, cmd: []const u8) Allocator.Error![]const []const u8 {
    const extra = try gate.extraWriteRoots(k, a, s, input);
    return sandbox.wrap(k, a, s, try platform.shellArgv(a, k.io, k.env, cmd), extra);
}

fn bashParams(k: *Kernel, a: Allocator, s: *Scope, input: json.Value) !tools.BashParams {
    const cmd = try a.dupe(u8, json.str(input, "command"));
    const timeout = std.math.clamp(json.intOr(input, "timeout_ms", k.cfg.bash_timeout_ms), 1000, 30 * 60 * 1000);
    return .{
        .io = k.io,
        .cwd = s.cwd,
        .argv = try shellArgv(k, a, s, input, cmd),
        .env = &k.child_env,
        .timeout_ms = @intCast(timeout),
        .cancel = &s.cancel,
    };
}

/// The one-line preview clients show next to a tool call.
pub fn preview(a: Allocator, name: []const u8, input: json.Value) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "write") or eql(u8, name, "edit")) return json.str(input, "path");
    if (eql(u8, name, "bash")) return util.firstLine(json.str(input, "command"), 200);
    if (eql(u8, name, "grep")) {
        const path = json.str(input, "path");
        return std.fmt.allocPrint(a, "{s}{s}{s}", .{ json.str(input, "pattern"), if (path.len > 0) " in " else "", path }) catch json.str(input, "pattern");
    }
    if (eql(u8, name, "glob")) return json.str(input, "pattern");
    if (eql(u8, name, "web_fetch")) return json.str(input, "url");
    if (eql(u8, name, "web_search")) return json.str(input, "query");
    if (eql(u8, name, "bash_output") or eql(u8, name, "bash_kill")) return json.str(input, "id");
    if (eql(u8, name, "codemode")) return util.firstLine(json.str(input, "code"), 200);
    if (eql(u8, name, "tool_search")) return json.str(input, "query");
    if (eql(u8, name, subagent.tool_name)) {
        const to = json.str(input, "to");
        if (to.len > 0) return std.fmt.allocPrint(a, "→ {s}{s}", .{ to, if (json.boolean(input, "stop")) " (stop)" else "" }) catch to;
        const d = json.str(input, "description");
        return std.fmt.allocPrint(a, "{s}{s} · {s}", .{ json.strOr(input, "type", "general"), if (json.boolean(input, "background")) " (background)" else "", if (d.len > 0) d else util.firstLine(json.str(input, "task"), 80) }) catch d;
    }
    return util.firstLine(json.stringify(a, input) catch "", 200);
}

const CoreJob = struct {
    /// Read-only kernel state only (io, env, cfg, http, child_env).
    k: *Kernel,
    name: []const u8,
    input: json.Value,
    env: tools.Env,
    cancel: *const Scope.Cancel,
    bash: ?tools.BashParams = null,
    trusted_hosts: []const []const u8 = &.{},
    search_rules: []const @import("rules.zig").Rule = &.{},
};

/// The largest file whose before/after contents are kept for rewinding.
const max_snapshot = 16 << 20;

fn runCore(a: Allocator, job: CoreJob) Result {
    const eql = std.mem.eql;
    const n = job.name;
    const out: tools.Output = if (eql(u8, n, "read"))
        tools.read(a, job.env, job.input)
    else if (eql(u8, n, "write"))
        tools.write(a, job.env, job.input)
    else if (eql(u8, n, "edit"))
        tools.edit(a, job.env, job.input)
    else if (eql(u8, n, "grep"))
        search.grepTool(a, .{ .io = job.env.io, .env = job.env.env, .cwd = job.env.cwd, .cancel = job.cancel, .rules = job.search_rules, .tool = "grep" }, job.input)
    else if (eql(u8, n, "glob"))
        search.globTool(a, .{ .io = job.env.io, .env = job.env.env, .cwd = job.env.cwd, .cancel = job.cancel, .rules = job.search_rules, .tool = "glob" }, job.input)
    else if (eql(u8, n, "web_fetch"))
        web.fetchTool(a, .{ .k = job.k, .cancel = job.cancel, .trusted_hosts = job.trusted_hosts, .fetch = job.k.cfg.web_fetch, .search = job.k.cfg.web_search }, job.input)
    else if (eql(u8, n, "web_search"))
        web.searchTool(a, .{ .k = job.k, .cancel = job.cancel, .search = job.k.cfg.web_search }, job.input)
    else
        tools.bash(a, job.bash.?);
    return envelopeResult(a, out);
}

/// A core tool's output as the dispatch envelope.
fn envelopeResult(a: Allocator, out: tools.Output) Result {
    var b: std.ArrayList(u8) = .empty;
    b.print(a, "{{\"content\":{f}", .{json.fmtString(out.content)}) catch return .failure("out of memory");
    if (out.images.len > 0) {
        b.appendSlice(a, ",\"images\":[") catch {};
        for (out.images, 0..) |img, i| b.print(a, "{s}{{\"media_type\":{f},\"data\":{f}}}", .{ if (i > 0) "," else "", json.fmtString(img.media_type), json.fmtString(img.data) }) catch {};
        b.append(a, ']') catch {};
    }
    if (out.attachments.len > 0) {
        b.appendSlice(a, ",\"attachments\":[") catch {};
        for (out.attachments, 0..) |att, i| {
            b.print(a, "{s}{{\"media_type\":{f},\"data\":{f}", .{ if (i > 0) "," else "", json.fmtString(att.media_type), json.fmtString(att.data) }) catch {};
            if (att.name.len > 0) b.print(a, ",\"name\":{f}", .{json.fmtString(att.name)}) catch {};
            b.append(a, '}') catch {};
        }
        b.append(a, ']') catch {};
    }
    if (out.change) |c| {
        const small = c.after.len <= max_snapshot and (c.before == null or c.before.?.len <= max_snapshot);
        b.print(a, ",\"change\":{{\"path\":{f}", .{json.fmtString(c.path)}) catch {};
        if (small) {
            if (c.before) |x| b.print(a, ",\"before\":{f}", .{json.fmtString(media.encodeBase64(a, x) catch "")}) catch {};
            b.print(a, ",\"after\":{f}", .{json.fmtString(media.encodeBase64(a, c.after) catch "")}) catch {};
        } else b.appendSlice(a, ",\"too_large\":true") catch {};
        b.append(a, '}') catch {};
    }
    if (out.read_stamp) |st| b.print(a, ",\"read\":{{\"path\":{f},\"hash\":{f}}}", .{ json.fmtString(st.path), json.fmtString(st.hash) }) catch {};
    b.append(a, '}') catch {};
    return .{ .ok = !out.is_error, .text = b.items };
}

fn decodeB64(a: Allocator, s: []const u8) ?[]const u8 {
    const d = std.base64.standard.Decoder;
    const n = d.calcSizeForSlice(s) catch return null;
    const out = a.alloc(u8, n) catch return null;
    d.decode(out, s) catch return null;
    return out;
}

/// Main-thread post-processing shared by every tool kind: unpack the
/// result, store file snapshots, run after_tool hooks, then frame it.
fn finish(p: *Pending, k: *Kernel, r: Result) void {
    const pa = p.arena.allocator();
    const name = p.tool.name;
    var post: Post = .{ .content = r.text, .is_error = !r.ok };
    var content_owned = false;
    if (p.ran and p.tool.envelope and r.text.len > 0 and r.text[0] == '{') {
        // Parse the envelope in a local scratch arena so multi-MB base64 file
        // snapshots aren't pinned inside `p.arena` for the rest of the tool lifecycle.
        var env_scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer env_scratch.deinit();
        const ea = env_scratch.allocator();
        if (json.parseBorrowedOrNull(ea, r.text)) |v| if (json.get(v, "content")) |c| if (json.asStr(c)) |text| {
            post.content = pa.dupe(u8, text) catch text;
            content_owned = true;
            if (json.arr(v, "images").len > 0) post.images = json.clone(pa, json.get(v, "images").?) catch .null;
            if (json.arr(v, "attachments").len > 0) post.attachments = json.clone(pa, json.get(v, "attachments").?) catch .null;
            if (json.get(v, "change")) |ch| post.files = recordChange(k, pa, p.dc.scope.cwd, ch);
            if (json.get(v, "read")) |rd| subagent.noteRead(k, p.dc.scope, json.str(rd, "path"), json.str(rd, "hash"));
        };
    }
    // A sub-agent reports {"report", "footer", "child", "usage"}: the
    // report is the content; the footer stays outside the taint frame.
    if (p.tool.kind == .agent and p.ran) {
        if (json.parseOrNull(pa, r.text)) |v| if (json.get(v, "report") != null) {
            post.content = json.str(v, "report");
            post.footer = json.str(v, "footer");
            post.meta = v;
            content_owned = true;
        };
    }
    if (post.files != .null) {
        const entries = json.items(post.files);
        if (entries.len > 0) {
            var entry = entries[entries.len - 1];
            const before_hash: ?[]const u8 = if (json.get(entry, "before")) |b| json.asStr(b) else null;
            const wr = subagent.noteWrite(k, p.dc.scope, json.str(entry, "path"), before_hash, json.str(entry, "after"), pa);
            if (wr.after_hash.len > 0) entry.object.put(pa, "after", .{ .string = wr.after_hash }) catch {};
            if (wr.note.len > 0) {
                post.content = std.fmt.allocPrint(pa, "{s}\n{s}", .{ post.content, wr.note }) catch post.content;
                // the note was copied into `p.arena`, so the content is too
                content_owned = true;
            }
        }
    }
    if (!content_owned) post.content = pa.dupe(u8, post.content) catch post.content;
    p.out = post;
    if (p.ran and hooks.any(k, .after_tool)) {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const s = p.dc.scope;
        const payload = json.object(scratch.allocator(), .{
            .event = "after_tool",
            .name = name,
            .input = p.input,
            .content = util.truncateMiddle(scratch.allocator(), post.content, 64 << 10) catch post.content,
            .is_error = post.is_error,
            .origin = p.dc.origin.name(),
            .session_id = s.sid,
            .agent = s.agent,
        }) catch json.emptyObject();
        return hooks.run(k, s, .after_tool, payload, name, .init(p, afterHooks));
    }
    deliver(p, k);
}

/// Stores a write/edit's snapshots; returns the `files` entry list.
/// Decodes base64 snapshots using `k.gpa` and frees them immediately after `putBlob`.
fn recordChange(k: *Kernel, a: Allocator, cwd: []const u8, ch: json.Value) json.Value {
    var files = json.emptyArray(a);
    const path_in = json.str(ch, "path");
    if (path_in.len == 0 or json.boolean(ch, "too_large")) return .null;
    const before: ?[]const u8 = if (json.get(ch, "before")) |b| (if (json.asStr(b)) |x| decodeB64(k.gpa, x) else null) else null;
    defer if (before) |x| k.gpa.free(x);
    const after = decodeB64(k.gpa, json.str(ch, "after")) orelse return .null;
    defer k.gpa.free(after);
    const bh: ?[64]u8 = if (before) |x| (k.store.putBlob(x) catch return .null) else null;
    const ah = k.store.putBlob(after) catch return .null;
    const path = a.dupe(u8, path_in) catch return .null;
    var entry = json.object(a, .{ .path = path, .after = a.dupe(u8, &ah) catch return .null }) catch return .null;
    // relative to the agent's directory, so a checkpoint restores elsewhere
    const rel = gate.relToCwd(cwd, path);
    if (rel.len < path.len) entry.object.put(a, "rel", .{ .string = rel }) catch {};
    entry.object.put(a, "before", if (bh) |h| .{ .string = a.dupe(u8, &h) catch return .null } else .null) catch {};
    json.push(&files, entry) catch {};
    return files;
}

fn afterHooks(p: *Pending, k: *Kernel, r: Result) void {
    const pa = p.arena.allocator();
    if (json.parseOrNull(pa, r.text)) |v| {
        if (json.get(v, "content")) |c| if (json.asStr(c)) |text| {
            p.out.content = pa.dupe(u8, text) catch p.out.content;
        };
        const add = json.str(v, "append");
        if (add.len > 0) p.out.content = std.fmt.allocPrint(pa, "{s}\n[after_tool hook]\n{s}", .{ p.out.content, add }) catch p.out.content;
    }
    deliver(p, k);
}

fn deliver(p: *Pending, k: *Kernel) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const name = p.tool.name;
    const post = p.out;
    var content = secrets.redact(&k.secrets, sa, k.io, post.content) catch post.content;
    const s = p.dc.scope;
    // Output too long for the model's context is saved whole; the model
    // gets its beginning and end and the path to page through the rest.
    // (Codemode scripts and plugins filter output themselves: they get it
    // cut in the middle.)
    var note: []const u8 = "";
    if (!k.cfg.no_save and p.dc.origin == .loop and content.len > tools.max_output) {
        if (spill.spill(sa, k.io, k.cfg.data_dir, s.sid, p.dc.call_id, name, content)) |sp| {
            content = sp.preview;
            note = sp.note;
        } else content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    } else content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    // Only results headed straight back to the model are framed. Codemode
    // scripts and plugins get raw results; their own output is framed as a
    // whole when it reaches the model.
    if (p.tool.taint and p.ran and p.dc.origin == .loop) {
        const source = if (post.meta) |v| (std.fmt.allocPrint(sa, "agent:{s}", .{json.str(v, "agent")}) catch name) else name;
        content = gate.taintWrap(sa, source, content) catch content;
    }
    // the caller's copy: plugins get the report alone (its usage is a field)
    const for_caller = content;
    // the harness's own note stays outside the frame
    if (note.len > 0) content = std.mem.concat(sa, u8, &.{ content, "\n", note }) catch content;
    if (post.footer.len > 0) content = std.mem.concat(sa, u8, &.{ content, "\n", post.footer }) catch content;
    const is_error = post.is_error;
    k.emitFor(s, .{ .kind = .tool_result, .tool_id = p.dc.call_id, .tool_name = name, .text = content, .is_error = is_error });
    if (p.dc.origin != .loop and s.sid.len > 0) {
        // Inner calls (Codemode / plugins) are still part of the audit trail
        // (and their file changes rewind like any other).
        var payload: std.ArrayList(u8) = .empty;
        payload.print(sa, "{{\"name\":{f},\"origin\":\"{s}\",\"is_error\":{},\"content\":{f}", .{
            json.fmtString(name), p.dc.origin.name(), is_error, json.fmtString(content),
        }) catch {};
        if (post.files != .null) payload.print(sa, ",\"files\":{f}", .{json.fmtValue(post.files)}) catch {};
        // a sub-agent started from Codemode or a plugin: rewind follows it
        if (post.meta) |v| payload.print(sa, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        payload.append(sa, '}') catch {};
        _ = k.store.append(sa, s.sid, "inner_tool_call", payload.items, .{ .tainted = p.tool.taint }) catch {};
    }
    var out: std.ArrayList(u8) = .empty;
    out.print(sa, "{{\"content\":{f},\"is_error\":{}", .{ json.fmtString(if (p.dc.origin == .plugin) for_caller else content), is_error }) catch {};
    if (post.images != .null and p.dc.origin == .loop) out.print(sa, ",\"images\":{f}", .{json.fmtValue(post.images)}) catch {};
    if (post.attachments != .null and p.dc.origin == .loop) out.print(sa, ",\"attachments\":{f}", .{json.fmtValue(post.attachments)}) catch {};
    if (post.files != .null) out.print(sa, ",\"files\":{f}", .{json.fmtValue(post.files)}) catch {};
    // a sub-agent's result names its session and usage (recorded on the
    // tool_result event)
    if (post.meta) |v| {
        out.print(sa, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        if (json.get(v, "usage")) |u| out.print(sa, ",\"usage\":{f}", .{json.fmtValue(u)}) catch {};
    }
    out.append(sa, '}') catch {};
    const cont = p.cont;
    p.arena.deinit();
    k.gpa.destroy(p);
    s.release();
    cont.run(k, .success(out.items));
}

// ---- schema-guided input coercion -------------------------------------------------
// Some OpenAI-compatible and open-weight models emit nested object / array
// (and occasionally boolean / numeric) parameters as JSON-encoded strings
// inside an otherwise valid top-level tool-call object. Walk the tool's
// input_schema and parse such strings when the schema expects that non-string
// type and does not accept a string.

const max_coerce_depth = 16;

pub const Coerced = struct {
    value: json.Value,
    changed: bool = false,
};

/// The `input_schema` JSON object for `name`, or null when the tool is
/// unknown or has no cached schema.
pub fn toolSchema(k: *Kernel, a: Allocator, name: []const u8, who: Kernel.SessionRef) ?json.Value {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "write") or eql(u8, name, "edit") or eql(u8, name, "bash")) {
        const list = json.parseOrNull(a, tools.schema) orelse return null;
        for (json.items(list)) |t| {
            if (eql(u8, json.str(t, "name"), name)) return schemaObj(json.get(t, "input_schema"));
        }
        return null;
    }
    if (eql(u8, name, "grep")) return toolDefSchema(a, search.grep_schema);
    if (eql(u8, name, "glob")) return toolDefSchema(a, search.glob_schema);
    for (deferred_core) |d| {
        if (eql(u8, d.name, name)) return toolDefSchema(a, d.schema);
    }
    if (eql(u8, name, subagent.tool_name)) {
        const def = subagent.toolSchema(k, a) catch return null;
        return schemaObj(json.get(def, "input_schema"));
    }
    if (k.ext) |e| {
        if (e.vtable.tool_schema(e.ptr, a, name, who)) |s| return schemaObj(s);
    }
    return null;
}

fn schemaObj(v: ?json.Value) ?json.Value {
    const s = v orelse return null;
    return if (s == .object) s else null;
}

fn toolDefSchema(a: Allocator, raw: []const u8) ?json.Value {
    const def = json.parseOrNull(a, raw) orelse return null;
    return schemaObj(json.get(def, "input_schema"));
}

/// Coerces stringified JSON parameters in `input` according to `schema`
/// (a tool's `input_schema`). Never mutates `input`; returns `changed = false`
/// with the original value when nothing needed coercion.
pub fn coerceInput(a: Allocator, schema: json.Value, input: json.Value) Allocator.Error!Coerced {
    if (schema != .object or input != .object) return .{ .value = input, .changed = false };
    return coerceChildren(a, schema, schema, input, 0);
}

const Expected = struct {
    string: bool = false,
    object: bool = false,
    array: bool = false,
    boolean: bool = false,
    integer: bool = false,
    number: bool = false,
    any: bool = false,

    fn merge(e: *Expected, other: Expected) void {
        e.string = e.string or other.string;
        e.object = e.object or other.object;
        e.array = e.array or other.array;
        e.boolean = e.boolean or other.boolean;
        e.integer = e.integer or other.integer;
        e.number = e.number or other.number;
        e.any = e.any or other.any;
    }

    fn addTypeName(e: *Expected, name: []const u8) bool {
        const eql = std.mem.eql;
        if (eql(u8, name, "string")) {
            e.string = true;
        } else if (eql(u8, name, "object")) {
            e.object = true;
        } else if (eql(u8, name, "array")) {
            e.array = true;
        } else if (eql(u8, name, "boolean")) {
            e.boolean = true;
        } else if (eql(u8, name, "integer")) {
            e.integer = true;
        } else if (eql(u8, name, "number")) {
            e.number = true;
        } else if (eql(u8, name, "null")) {
            // valid null, not a string coercion target
        } else {
            return false;
        }
        return true;
    }

    fn canCoerceString(e: Expected) bool {
        if (e.string or e.any) return false;
        return e.object or e.array or e.boolean or e.integer or e.number;
    }

    fn matches(e: Expected, v: json.Value) bool {
        return switch (v) {
            .object => e.object,
            .array => e.array,
            .bool => e.boolean,
            .integer => e.integer or e.number,
            .float => e.number,
            else => false,
        };
    }
};

/// Resolves a local JSON Pointer `$ref` (e.g. `#/$defs/Filter`) against `root`.
fn resolveRef(root: json.Value, ref: []const u8) ?json.Value {
    if (!std.mem.startsWith(u8, ref, "#/")) return null;
    var cur = root;
    var it = std.mem.splitScalar(u8, ref[2..], '/');
    while (it.next()) |seg| {
        var buf: [256]u8 = undefined;
        const key = unescapePointer(seg, &buf) orelse return null;
        cur = switch (cur) {
            .object => |o| o.get(key) orelse return null,
            .array => |arr| blk: {
                const idx = std.fmt.parseInt(usize, key, 10) catch return null;
                break :blk if (idx < arr.items.len) arr.items[idx] else return null;
            },
            else => return null,
        };
    }
    return cur;
}

fn unescapePointer(seg: []const u8, buf: []u8) ?[]const u8 {
    if (std.mem.findScalar(u8, seg, '~') == null) return seg;
    var n: usize = 0;
    var i: usize = 0;
    while (i < seg.len) {
        if (n >= buf.len) return null;
        if (seg[i] == '~' and i + 1 < seg.len) {
            if (seg[i + 1] == '1') {
                buf[n] = '/';
                n += 1;
                i += 2;
                continue;
            } else if (seg[i + 1] == '0') {
                buf[n] = '~';
                n += 1;
                i += 2;
                continue;
            }
        }
        buf[n] = seg[i];
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

/// Follows local `$ref` chains (bounded against cycles). Returns null on a broken or cyclic ref.
fn derefSchema(root: json.Value, schema_in: json.Value) ?json.Value {
    var cur = schema_in;
    var hops: usize = 0;
    while (hops < 8) : (hops += 1) {
        if (cur != .object) return cur;
        const ref = json.str(cur, "$ref");
        if (ref.len == 0) return cur;
        cur = resolveRef(root, ref) orelse return null;
    }
    return null;
}

fn expectedTypes(root: json.Value, schema_in: json.Value, depth: usize) Expected {
    if (depth >= max_coerce_depth) return .{ .any = true };
    const schema = derefSchema(root, schema_in) orelse return .{ .any = true };
    if (schema != .object) return .{ .any = true };

    var exp: Expected = .{};
    // Explicit `type` constrains the JSON type directly (sibling combinators
    // can only narrow it, never widen it to accept strings).
    if (json.get(schema, "type")) |tv| {
        switch (tv) {
            .string => |s| {
                if (!exp.addTypeName(s)) exp.any = true;
                return exp;
            },
            .array => |arr| {
                if (arr.items.len == 0) return .{ .any = true };
                for (arr.items) |item| {
                    if (json.asStr(item)) |s| {
                        if (!exp.addTypeName(s)) exp.any = true;
                    } else {
                        exp.any = true;
                    }
                }
                return exp;
            },
            else => return .{ .any = true },
        }
    }

    var constrained = false;
    if (json.get(schema, "const")) |cv| {
        constrained = true;
        if (cv == .string) exp.string = true;
    }
    if (json.get(schema, "enum")) |ev| if (ev == .array and ev.array.items.len > 0) {
        constrained = true;
        for (ev.array.items) |item| if (item == .string) {
            exp.string = true;
        };
    };

    inline for (.{ "anyOf", "oneOf" }) |key| {
        if (json.get(schema, key)) |uv| if (uv == .array and uv.array.items.len > 0) {
            constrained = true;
            for (uv.array.items) |branch| exp.merge(expectedTypes(root, branch, depth + 1));
        };
    }

    if (json.get(schema, "allOf")) |av| if (av == .array and av.array.items.len > 0) {
        var any_constrained = false;
        for (av.array.items) |branch| {
            const b = expectedTypes(root, branch, depth + 1);
            if (!b.any) {
                any_constrained = true;
                exp.merge(b);
            } else if (b.string) {
                exp.string = true;
            }
        }
        if (any_constrained) constrained = true;
    };

    if (!constrained) {
        if (json.get(schema, "properties")) |pv| if (pv == .object) {
            exp.object = true;
            constrained = true;
        };
        if (json.get(schema, "additionalProperties")) |ap| if (ap == .object) {
            exp.object = true;
            constrained = true;
        };
        if (json.get(schema, "items")) |iv| if (iv == .object or iv == .array) {
            exp.array = true;
            constrained = true;
        };
        if (json.get(schema, "prefixItems")) |pv| if (pv == .array) {
            exp.array = true;
            constrained = true;
        };
    }

    if (!constrained) exp.any = true;
    return exp;
}

fn tryParseCoerced(a: Allocator, raw: []const u8, exp: Expected) ?json.Value {
    const s = util.trimSpace(raw);
    if (s.len == 0) return null;
    if (exp.boolean) {
        if (std.mem.eql(u8, s, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, s, "false")) return .{ .bool = false };
    }
    const plausible = (exp.object and s.len >= 2 and s[0] == '{' and s[s.len - 1] == '}') or
        (exp.array and s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') or
        ((exp.integer or exp.number) and (s[0] == '-' or std.ascii.isDigit(s[0])));
    if (!plausible) return null;
    const parsed = json.parseOrNull(a, s) orelse return null;
    return if (exp.matches(parsed)) parsed else null;
}

fn coerceValue(a: Allocator, root: json.Value, schema: json.Value, val: json.Value, depth: usize) Allocator.Error!Coerced {
    if (depth >= max_coerce_depth) return .{ .value = val, .changed = false };
    var cur = val;
    var changed = false;
    if (cur == .string) {
        const exp = expectedTypes(root, schema, depth);
        if (exp.canCoerceString()) {
            if (tryParseCoerced(a, cur.string, exp)) |parsed| {
                cur = parsed;
                changed = true;
            }
        }
    }
    if (cur == .object or cur == .array) {
        const sub = try coerceChildren(a, root, schema, cur, depth);
        if (sub.changed) {
            cur = sub.value;
            changed = true;
        }
    }
    return .{ .value = cur, .changed = changed };
}

fn coerceChildren(a: Allocator, root: json.Value, schema_in: json.Value, val: json.Value, depth: usize) Allocator.Error!Coerced {
    if (depth >= max_coerce_depth) return .{ .value = val, .changed = false };
    const schema = derefSchema(root, schema_in) orelse return .{ .value = val, .changed = false };
    if (schema != .object) return .{ .value = val, .changed = false };

    var cur = val;
    var changed = false;

    switch (cur) {
        .object => |o| {
            const props = if (json.get(schema, "properties")) |p| (if (p == .object) p else null) else null;
            const add_props = if (json.get(schema, "additionalProperties")) |ap| (if (ap == .object) ap else null) else null;
            if (props != null or add_props != null) {
                const keys = o.keys();
                const vals = o.values();
                var out: ?json.ObjectMap = null;
                for (keys, vals, 0..) |key, v, idx| {
                    const prop_schema = (if (props) |p| p.object.get(key) else null) orelse add_props orelse continue;
                    const sub = try coerceValue(a, root, prop_schema, v, depth + 1);
                    if (sub.changed) {
                        if (out == null) out = try o.clone(a);
                        out.?.values()[idx] = sub.value;
                    }
                }
                if (out) |obj| {
                    cur = .{ .object = obj };
                    changed = true;
                }
            }
        },
        .array => |xs| {
            const prefix = if (json.get(schema, "prefixItems")) |p| (if (p == .array) p.array.items else null) else null;
            const items = json.get(schema, "items");
            if (prefix != null or items != null) {
                var out: ?json.Array = null;
                for (xs.items, 0..) |elem, i| {
                    const item_schema: ?json.Value = blk: {
                        if (prefix) |ps| if (i < ps.len) break :blk ps[i];
                        if (items) |it| switch (it) {
                            .object => break :blk it,
                            .array => |ta| break :blk if (i < ta.items.len) ta.items[i] else null,
                            else => break :blk null,
                        };
                        break :blk null;
                    };
                    const is = item_schema orelse continue;
                    const sub = try coerceValue(a, root, is, elem, depth + 1);
                    if (sub.changed) {
                        if (out == null) {
                            var cloned = try json.Array.initCapacity(a, xs.items.len);
                            cloned.appendSliceAssumeCapacity(xs.items);
                            out = cloned;
                        }
                        out.?.items[i] = sub.value;
                    }
                }
                if (out) |arr| {
                    cur = .{ .array = arr };
                    changed = true;
                }
            }
        },
        else => return .{ .value = cur, .changed = false },
    }

    if (json.get(schema, "allOf")) |av| if (av == .array) {
        for (av.array.items) |branch| {
            const sub = try coerceChildren(a, root, branch, cur, depth + 1);
            if (sub.changed) {
                cur = sub.value;
                changed = true;
            }
        }
    };

    inline for (.{ "anyOf", "oneOf" }) |key| {
        if (json.get(schema, key)) |uv| if (uv == .array) {
            var match: ?json.Value = null;
            var count: usize = 0;
            for (uv.array.items) |branch| {
                const exp = expectedTypes(root, branch, depth + 1);
                const compatible = switch (cur) {
                    .object => exp.object,
                    .array => exp.array,
                    else => false,
                };
                if (compatible) {
                    match = branch;
                    count += 1;
                }
            }
            if (count == 1) {
                const sub = try coerceChildren(a, root, match.?, cur, depth + 1);
                if (sub.changed) {
                    cur = sub.value;
                    changed = true;
                }
            }
        };
    }

    return .{ .value = cur, .changed = changed };
}

test "coerceInput: stringified array and scalars on bash schema" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try json.parse(a, tools.schema);
    const bash_schema = json.get(json.items(list)[3], "input_schema").?;

    const input = try json.parse(a,
        \\{"command":"echo '[\"/tmp/not-touched\"]'","write_paths":"[\"/tmp/out\",\"/var/tmp\"]","run_in_background":"true","timeout_ms":"5000"}
    );
    const res = try coerceInput(a, bash_schema, input);
    try std.testing.expect(res.changed);
    // Original input is never mutated in place
    try std.testing.expect(json.get(input, "write_paths").? == .string);
    // command (string) is preserved verbatim even though it contains JSON-like brackets
    try std.testing.expectEqualStrings("echo '[\"/tmp/not-touched\"]'", json.str(res.value, "command"));
    // write_paths coerced to array of strings
    const wp = json.arr(res.value, "write_paths");
    try std.testing.expectEqual(@as(usize, 2), wp.len);
    try std.testing.expectEqualStrings("/tmp/out", json.asStr(wp[0]).?);
    try std.testing.expectEqualStrings("/var/tmp", json.asStr(wp[1]).?);
    try std.testing.expect(json.boolean(res.value, "run_in_background"));
    try std.testing.expectEqual(@as(i64, 5000), json.int(res.value, "timeout_ms"));
}

test "coerceInput: preserves legitimate string fields containing JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try json.parse(a, tools.schema);
    const write_schema = json.get(json.items(list)[1], "input_schema").?;
    const edit_schema = json.get(json.items(list)[2], "input_schema").?;
    const bash_schema = json.get(json.items(list)[3], "input_schema").?;

    const w_in = try json.parse(a, "{\"path\":\"cfg.json\",\"content\":\"{\\\"a\\\":[1,2],\\\"ok\\\":true}\"}");
    const w_res = try coerceInput(a, write_schema, w_in);
    try std.testing.expect(!w_res.changed);
    try std.testing.expectEqualStrings("{\"a\":[1,2],\"ok\":true}", json.str(w_res.value, "content"));

    const e_in = try json.parse(a, "{\"path\":\"cfg.json\",\"old_string\":\"[1, 2]\",\"new_string\":\"{\\\"x\\\":1}\"}");
    const e_res = try coerceInput(a, edit_schema, e_in);
    try std.testing.expect(!e_res.changed);
    try std.testing.expectEqualStrings("[1, 2]", json.str(e_res.value, "old_string"));
    try std.testing.expectEqualStrings("{\"x\":1}", json.str(e_res.value, "new_string"));

    const b_in = try json.parse(a, "{\"command\":\"{\\\"not\\\":\\\"an object\\\"}\"}");
    const b_res = try coerceInput(a, bash_schema, b_in);
    try std.testing.expect(!b_res.changed);
    try std.testing.expectEqualStrings("{\"not\":\"an object\"}", json.str(b_res.value, "command"));
}

test "coerceInput: nested objects, object-in-array, additionalProperties, and $ref" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{
        \\  "type": "object",
        \\  "$defs": {
        \\    "Filter": {
        \\      "type": "object",
        \\      "properties": {
        \\        "status": {"type": "string"},
        \\        "tags": {"type": "array", "items": {"type": "string"}},
        \\        "limit": {"type": "integer"}
        \\      }
        \\    }
        \\  },
        \\  "properties": {
        \\    "filter": {"$ref": "#/$defs/Filter"},
        \\    "items": {
        \\      "type": "array",
        \\      "items": {
        \\        "type": "object",
        \\        "properties": {
        \\          "meta": {"type": "object"},
        \\          "scores": {"type": "array", "items": {"type": "number"}}
        \\        }
        \\      }
        \\    },
        \\    "groups": {
        \\      "type": "object",
        \\      "additionalProperties": {"type": "array", "items": {"type": "string"}}
        \\    }
        \\  }
        \\}
    );

    const input = try json.parse(a,
        \\{
        \\  "filter": "{\"status\":\"open\",\"tags\":\"[\\\"bug\\\",\\\"p0\\\"]\",\"limit\":\"25\"}",
        \\  "items": "[{\"meta\":\"{\\\"k\\\":1}\",\"scores\":\"[1, 2.5]\"}]",
        \\  "groups": "{\"eng\":\"[\\\"alice\\\",\\\"bob\\\"]\"}"
        \\}
    );
    const res = try coerceInput(a, schema, input);
    try std.testing.expect(res.changed);

    const filter = json.get(res.value, "filter").?;
    try std.testing.expect(filter == .object);
    try std.testing.expectEqualStrings("open", json.str(filter, "status"));
    try std.testing.expectEqual(@as(usize, 2), json.arr(filter, "tags").len);
    try std.testing.expectEqualStrings("bug", json.asStr(json.arr(filter, "tags")[0]).?);
    try std.testing.expectEqual(@as(i64, 25), json.int(filter, "limit"));

    const items = json.arr(res.value, "items");
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(i64, 1), json.int(json.get(items[0], "meta").?, "k"));
    const scores = json.arr(items[0], "scores");
    try std.testing.expectEqual(@as(usize, 2), scores.len);
    try std.testing.expectEqual(@as(f64, 2.5), scores[1].float);

    const groups = json.get(res.value, "groups").?;
    try std.testing.expectEqual(@as(usize, 2), json.arr(groups, "eng").len);

    // Already-array containing stringified object elements
    const arr_in = try json.parse(a, "{\"items\":[\"{\\\"meta\\\":\\\"{\\\\\\\"nested\\\\\\\":true}\\\"}\"]}");
    const arr_res = try coerceInput(a, schema, arr_in);
    try std.testing.expect(arr_res.changed);
    try std.testing.expect(json.boolean(json.get(json.arr(arr_res.value, "items")[0], "meta").?, "nested"));
}

test "coerceInput: union types, anyOf, oneOf, allOf, and string-accepting unions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "nullable_obj": {"type": ["object", "null"], "properties": {"ids": {"type": "array"}}},
        \\    "anyof_obj": {"anyOf": [{"type": "object", "properties": {"n": {"type": "integer"}}}, {"type": "null"}]},
        \\    "oneof_arr": {"oneOf": [{"type": "array", "items": {"type": "string"}}, {"type": "null"}]},
        \\    "allof_obj": {"allOf": [{"type": "object"}, {"description": "extra metadata"}]},
        \\    "str_or_obj": {"type": ["object", "string"]},
        \\    "anyof_str": {"anyOf": [{"type": "object"}, {"type": "string"}]},
        \\    "anyof_untyped": {"anyOf": [{"type": "object"}, {}]},
        \\    "untyped": {}
        \\  }
        \\}
    );

    const input = try json.parse(a,
        \\{
        \\  "nullable_obj": "{\"ids\":\"[1,2]\"}",
        \\  "anyof_obj": "{\"n\":\"7\"}",
        \\  "oneof_arr": "[\"a\",\"b\"]",
        \\  "allof_obj": "{\"ok\":true}",
        \\  "str_or_obj": "{\"keep\":\"string\"}",
        \\  "anyof_str": "{\"keep\":\"string\"}",
        \\  "anyof_untyped": "{\"keep\":\"string\"}",
        \\  "untyped": "{\"keep\":\"string\"}"
        \\}
    );
    const res = try coerceInput(a, schema, input);
    try std.testing.expect(res.changed);

    try std.testing.expectEqual(@as(usize, 2), json.arr(json.get(res.value, "nullable_obj").?, "ids").len);
    try std.testing.expectEqual(@as(i64, 7), json.int(json.get(res.value, "anyof_obj").?, "n"));
    try std.testing.expectEqual(@as(usize, 2), json.arr(res.value, "oneof_arr").len);
    try std.testing.expect(json.boolean(json.get(res.value, "allof_obj").?, "ok"));
    // Anything accepting string or unconstrained stays a string
    try std.testing.expect(json.get(res.value, "str_or_obj").? == .string);
    try std.testing.expect(json.get(res.value, "anyof_str").? == .string);
    try std.testing.expect(json.get(res.value, "anyof_untyped").? == .string);
    try std.testing.expect(json.get(res.value, "untyped").? == .string);
}

test "coerceInput: malformed JSON, wrong kind, and cyclic refs stay untouched" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{
        \\  "type": "object",
        \\  "$defs": {
        \\    "Loop": {"$ref": "#/$defs/Loop"}
        \\  },
        \\  "properties": {
        \\    "obj": {"type": "object"},
        \\    "arr": {"type": "array"},
        \\    "flag": {"type": "boolean"},
        \\    "count": {"type": "integer"},
        \\    "cycle": {"$ref": "#/$defs/Loop"}
        \\  }
        \\}
    );

    const input = try json.parse(a,
        \\{
        \\  "obj": "{not valid json}",
        \\  "arr": "{\"wrong\":\"kind\"}",
        \\  "flag": "yes",
        \\  "count": "3.14",
        \\  "cycle": "{\"a\":1}"
        \\}
    );
    const res = try coerceInput(a, schema, input);
    try std.testing.expect(!res.changed);
    try std.testing.expectEqualStrings("{not valid json}", json.str(res.value, "obj"));
    try std.testing.expectEqualStrings("{\"wrong\":\"kind\"}", json.str(res.value, "arr"));
    try std.testing.expectEqualStrings("yes", json.str(res.value, "flag"));
    try std.testing.expectEqualStrings("3.14", json.str(res.value, "count"));
    try std.testing.expectEqualStrings("{\"a\":1}", json.str(res.value, "cycle"));
}
