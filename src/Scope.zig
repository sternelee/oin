//! Scope: everything that belongs to one running agent rather than to the
//! process: its session, working directory, model, permission policy and
//! cancellation token. Every operation started on an agent's behalf (a
//! model call, a tool, a Codemode script, an approval) carries its scope,
//! so a root agent and its sub-agents can run side by side on one kernel.
//!
//! Scopes are reference-counted on the main thread: an operation that may
//! outlive its caller (a tool job, a Codemode isolate, a child agent)
//! retains the scope and releases it when it settles. A child retains its
//! parent, so a parent's policy and cancel token outlive every descendant.

const Scope = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const catalog = @import("catalog.zig");
const gate = @import("gate.zig");
const sandbox = @import("sandbox.zig");
const Kernel = @import("Kernel.zig");

k: *Kernel,
/// Main-thread reference count.
refs: u32 = 1,
/// Owns every string below.
arena: std.heap.ArenaAllocator,

/// "" for the sessionless base scope (plugin calls outside any session).
sid: []const u8,
cwd: []const u8,
model: catalog.Model,
effort: []const u8,
/// Fast mode for this scope's model calls.
fast: bool = false,
/// Prompt-cache routing key: the root session's id, shared by its
/// sub-agents so forked children land on the same cache.
cache_key: []const u8,
policy: Policy = .{},
cancel: Cancel,
/// Agent profile name; "" for a root agent.
agent: []const u8 = "",
/// Short label for clients ("explore · find retry logic").
label: []const u8 = "",
depth: u8 = 0,
parent: ?*Scope = null,
/// The parent's tool_use id that started this agent ("" for a root).
parent_call: []const u8 = "",
/// Step budget (0 = the configured max_steps).
max_steps: u32 = 0,
/// A forked sub-agent: its requests reuse the parent's system prompt and
/// tool list unchanged (the parent's cached prefix stays valid).
fork: bool = false,
/// The profile's instructions, appended to the system prompt.
instructions: []const u8 = "",
/// The Turn running in this scope, if any (set and cleared by Turn).
turn: ?*anyopaque = null,
/// Auto-mode review blocks, counted on the root scope (main thread only):
/// in a row (reset by an allowed call) and in all.
review_blocks_row: u32 = 0,
review_blocks_total: u32 = 0,

pub const Policy = struct {
    /// Upper bound on the permission mode; the effective mode is the
    /// strictest of this, every ancestor's ceiling and the live config.
    ceiling: config.PermissionMode = .yolo,
    /// Tool-name allowlist ("mcp__github__*" globs); null = no restriction
    /// beyond the ancestors'.
    tools: ?[]const []const u8 = null,
    /// Write roots; null = inherit (the root inherits cwd + write_roots).
    /// An empty list makes the agent read-only even for the OS sandbox.
    write_roots: ?[]const []const u8 = null,
    /// The roots above are a fresh worktree created for this agent: they
    /// replace the inherited roots instead of narrowing them.
    worktree: bool = false,
    /// Outbound network for shell/MCP children (ANDed with ancestors and config).
    network: bool = true,
    /// May start sub-agents.
    can_spawn: bool = true,
};

/// A cancellation token chained to its parent: cancelling a parent cancels
/// every descendant; cancelling a child leaves the parent alone. Safe to
/// read from any thread.
pub const Cancel = struct {
    flag: std.atomic.Value(bool) = .init(false),
    parent: ?*const Cancel = null,

    pub fn requested(c: *const Cancel) bool {
        var x: ?*const Cancel = c;
        while (x) |y| : (x = y.parent) {
            if (y.flag.load(.acquire)) return true;
        }
        return false;
    }

    pub fn set(c: *Cancel) void {
        c.flag.store(true, .release);
    }

    pub fn reset(c: *Cancel) void {
        c.flag.store(false, .release);
    }
};

pub const Options = struct {
    sid: []const u8,
    cwd: ?[]const u8 = null,
    model: ?catalog.Model = null,
    effort: ?[]const u8 = null,
    fast: ?bool = null,
    policy: Policy = .{},
    agent: []const u8 = "",
    label: []const u8 = "",
    parent: ?*Scope = null,
    parent_call: []const u8 = "",
    max_steps: u32 = 0,
    fork: bool = false,
    instructions: []const u8 = "",
    /// A background agent: cancelling the parent's turn does not cancel it
    /// (only Ctrl+C on the whole kernel, or a cancel aimed at it).
    detach_cancel: bool = false,
};

/// Creates a scope (refs = 1) and registers it with the kernel. A child
/// (`opts.parent`) inherits cwd, model and effort unless overridden, and
/// retains its parent. A root scope works in its session's cwd (a client
/// may have created the session in another project), else oi's.
pub fn create(k: *Kernel, opts: Options) Allocator.Error!*Scope {
    const s = try k.gpa.create(Scope);
    errdefer k.gpa.destroy(s);
    s.* = .{ .k = k, .arena = .init(k.gpa), .sid = "", .cwd = "", .model = k.model, .effort = "", .cache_key = "", .cancel = .{ .parent = &k.cancel } };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    const parent = opts.parent;
    s.sid = try a.dupe(u8, opts.sid);
    s.cwd = try a.dupe(u8, opts.cwd orelse if (parent) |p| p.cwd else sessionCwd(k, a, opts.sid) orelse k.cfg.cwd);
    s.model = opts.model orelse if (parent) |p| p.model else k.model;
    s.effort = try a.dupe(u8, opts.effort orelse if (parent) |p| p.effort else k.cfg.effort);
    s.fast = opts.fast orelse if (parent) |p| p.fast else k.cfg.fast;
    s.cache_key = try a.dupe(u8, if (parent) |p| p.cache_key else opts.sid);
    s.policy = opts.policy;
    if (opts.policy.tools) |list| {
        const owned = try a.alloc([]const u8, list.len);
        for (list, owned) |t, *o| o.* = try a.dupe(u8, t);
        s.policy.tools = owned;
    }
    if (opts.policy.write_roots) |list| {
        const owned = try a.alloc([]const u8, list.len);
        for (list, owned) |t, *o| o.* = try a.dupe(u8, t);
        s.policy.write_roots = owned;
    }
    s.agent = try a.dupe(u8, opts.agent);
    s.label = try a.dupe(u8, opts.label);
    s.parent_call = try a.dupe(u8, opts.parent_call);
    s.max_steps = opts.max_steps;
    s.fork = opts.fork;
    s.instructions = try a.dupe(u8, opts.instructions);
    if (parent) |p| {
        p.retain();
        s.parent = p;
        s.depth = p.depth + 1;
        if (!opts.detach_cancel) s.cancel.parent = &p.cancel;
    }
    errdefer if (parent) |p| p.release();
    try k.scopes.append(k.gpa, s);
    return s;
}

pub fn retain(s: *Scope) void {
    s.refs += 1;
}

pub fn release(s: *Scope) void {
    std.debug.assert(s.refs > 0);
    s.refs -= 1;
    if (s.refs > 0) return;
    const k = s.k;
    for (k.scopes.items, 0..) |x, i| if (x == s) {
        _ = k.scopes.swapRemove(i);
        break;
    };
    const parent = s.parent;
    s.arena.deinit();
    k.gpa.destroy(s);
    if (parent) |p| p.release();
}

/// The cwd a stored session was created in (null: none recorded).
fn sessionCwd(k: *Kernel, a: Allocator, sid: []const u8) ?[]const u8 {
    if (sid.len == 0) return null;
    const info = (k.store.getSession(a, sid) catch return null) orelse return null;
    return if (info.cwd.len > 0) info.cwd else null;
}

pub fn isRoot(s: *const Scope) bool {
    return s.parent == null;
}

/// The root of this scope's agent tree.
pub fn root(s: *Scope) *Scope {
    var x = s;
    while (x.parent) |p| x = p;
    return x;
}

/// The effective permission mode: the strictest of the live config and
/// every ceiling up the chain (read-only < ask < auto < yolo).
pub fn mode(s: *const Scope) config.PermissionMode {
    var m = s.k.cfg.mode;
    var x: ?*const Scope = s;
    while (x) |y| : (x = y.parent) m = stricter(m, y.policy.ceiling);
    return m;
}

pub fn stricter(a: config.PermissionMode, b: config.PermissionMode) config.PermissionMode {
    return if (rank(a) <= rank(b)) a else b;
}

fn rank(m: config.PermissionMode) u8 {
    return switch (m) {
        .read_only => 0,
        .ask => 1,
        .auto => 2,
        .yolo => 3,
    };
}

/// True when this scope (and every ancestor) allows the tool by name.
pub fn allows(s: *const Scope, name: []const u8) bool {
    var x: ?*const Scope = s;
    while (x) |y| : (x = y.parent) {
        const list = y.policy.tools orelse continue;
        for (list) |pat| {
            if (globMatch(pat, name)) break;
        } else return false;
    }
    return true;
}

/// `*` matches any run of characters; everything else is literal. Iterative O(1) stack.
pub fn globMatch(pat: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < name.len) {
        if (pi < pat.len and pat[pi] == '*') {
            while (pi < pat.len and pat[pi] == '*') pi += 1;
            star_pi = pi;
            star_si = si;
        } else if (pi < pat.len and pat[pi] == name[si]) {
            pi += 1;
            si += 1;
        } else if (star_pi) |sp| {
            star_si += 1;
            si = star_si;
            pi = sp;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

pub fn network(s: *const Scope) bool {
    if (!s.k.cfg.network) return false;
    var x: ?*const Scope = s;
    while (x) |y| : (x = y.parent) if (!y.policy.network) return false;
    return true;
}

pub fn canSpawn(s: *const Scope) bool {
    return s.policy.can_spawn and s.depth < s.k.cfg.subagent_max_depth;
}

/// Canonical write roots (in `a`). A root scope writes under its cwd and
/// the configured write_roots; a child's list can only narrow its
/// parent's, except for a worktree agent, whose roots are its worktree.
pub fn writeRoots(s: *const Scope, a: Allocator) Allocator.Error![]const []const u8 {
    const k = s.k;
    const inherited: []const []const u8 = if (s.parent) |p| try p.writeRoots(a) else blk: {
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, try gate.canonicalPath(a, k.io, k.env, s.cwd, s.cwd));
        for (k.cfg.write_roots.items) |r| try out.append(a, try gate.canonicalPath(a, k.io, k.env, s.cwd, r));
        break :blk out.items;
    };
    const own = s.policy.write_roots orelse return inherited;
    var out: std.ArrayList([]const u8) = .empty;
    for (own) |r| {
        const abs = try gate.canonicalPath(a, k.io, k.env, s.cwd, r);
        if (s.policy.worktree) {
            try out.append(a, abs);
            continue;
        }
        for (inherited) |root_path| if (gate.hasPathPrefix(abs, root_path)) {
            try out.append(a, abs);
            break;
        };
    }
    return out.items;
}

/// True when this agent or an ancestor was given its own write roots (a
/// sub-agent narrowed to a worktree, say). Those roots are a hard limit;
/// otherwise a write outside the roots goes to the permission mode.
pub fn rootsNarrowed(s: *const Scope) bool {
    var x: ?*const Scope = s;
    while (x) |y| : (x = y.parent) if (y.policy.write_roots != null) return true;
    return false;
}

/// A read-only agent may still run shell commands when the OS sandbox
/// confines them to no write roots: read-only is then enforced by the
/// kernel (Landlock / Seatbelt), whatever the command does.
pub fn readOnlyShell(s: *const Scope, a: Allocator) Allocator.Error!bool {
    const k = s.k;
    if (!sandbox.enabled(k, s) or !sandbox.available()) return false;
    const roots = try s.writeRoots(a);
    return roots.len == 0;
}

test globMatch {
    try std.testing.expect(globMatch("read", "read"));
    try std.testing.expect(!globMatch("read", "reader"));
    try std.testing.expect(globMatch("mcp__github__*", "mcp__github__issues"));
    try std.testing.expect(!globMatch("mcp__github__*", "mcp__gitlab__x"));
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(globMatch("a*c", "abbc"));
    try std.testing.expect(stricter(.auto, .read_only) == .read_only);
    try std.testing.expect(stricter(.ask, .auto) == .ask);
}
