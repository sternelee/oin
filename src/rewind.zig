//! Rewinding the workspace with the conversation. Every write / edit call
//! records the file's contents before and after (blobs, by hash) on its
//! tool_result event, so moving a session's head can put the files back:
//!
//!   * changes on the abandoned part of the branch (after the common
//!     ancestor of the old head and the target) are undone, newest first;
//!   * changes on the target's own branch past that ancestor are redone,
//!     so switching to a sibling branch restores that branch's files.
//!
//! Sub-agents' changes count as part of the `agent` call that ran them.
//! A file whose current contents are not what oi last wrote (edited by
//! hand, by a shell command, or by another session) is a conflict: it is
//! left alone unless `force` is set. Shell commands' own file changes are
//! not tracked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const gate = @import("gate.zig");

pub const Change = struct {
    path: []const u8,
    /// null: the file did not exist.
    before: ?[]const u8,
    after: ?[]const u8,
};

/// Resolves recorded paths: an entry's `rel` (relative to its session's
/// working directory) is preferred, so an imported checkpoint restores
/// files under the importing machine's directory.
const Cwds = struct {
    k: *Kernel,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn of(c: *Cwds, a: Allocator, sid: []const u8) []const u8 {
        if (c.map.get(sid)) |x| return x;
        const cwd = if (c.k.store.getSession(a, sid) catch null) |info| info.cwd else "";
        c.map.put(a, sid, cwd) catch {};
        return cwd;
    }
};

/// The file changes recorded on an event (tool_result / inner_tool_call).
fn changesOf(a: Allocator, cwds: *Cwds, ev: Store.Event, out: *std.ArrayList(Change)) Allocator.Error!void {
    if (!std.mem.eql(u8, ev.kind, "tool_result") and !std.mem.eql(u8, ev.kind, "inner_tool_call")) return;
    if (std.mem.find(u8, ev.payload, "\"files\"") == null) return;
    const v = json.parseOrNull(a, ev.payload) orelse return;
    for (json.arr(v, "files")) |f| {
        var p = json.str(f, "path");
        const rel = json.str(f, "rel");
        if (rel.len > 0 and !std.fs.path.isAbsolute(rel) and std.mem.find(u8, rel, "..") == null) {
            const cwd = cwds.of(a, ev.session_id);
            if (cwd.len > 0) p = try util.join(a, &.{ cwd, rel });
        }
        if (p.len == 0) continue;
        try out.append(a, .{
            .path = p,
            .before = if (json.get(f, "before")) |b| json.asStr(b) else null,
            .after = if (json.get(f, "after")) |b| json.asStr(b) else null,
        });
    }
}

/// Changes made by the sub-agent a tool_result names (`child`), recursively.
fn childChanges(k: *Kernel, a: Allocator, cwds: *Cwds, ev: Store.Event, out: *std.ArrayList(Change), depth: u8) Store.Error!void {
    if (depth > 8) return;
    if (!std.mem.eql(u8, ev.kind, "tool_result") and !std.mem.eql(u8, ev.kind, "inner_tool_call")) return;
    if (std.mem.find(u8, ev.payload, "\"child\"") == null) return;
    const v = json.parseOrNull(a, ev.payload) orelse return;
    const child = json.str(v, "child");
    if (child.len == 0) return;
    for (try k.store.allEvents(a, child)) |cev| {
        try changesOf(a, cwds, cev, out);
        try childChanges(k, a, cwds, cev, out, depth + 1);
    }
}

fn collect(k: *Kernel, a: Allocator, cwds: *Cwds, events: []const Store.Event, out: *std.ArrayList(Change)) Store.Error!void {
    for (events) |ev| {
        try changesOf(a, cwds, ev, out);
        try childChanges(k, a, cwds, ev, out, 0);
    }
}

pub const Action = struct {
    path: []const u8,
    /// The contents the file should get (blob hash); null deletes it.
    target: ?[]const u8,
    /// What the file must contain now for the action to be safe (the last
    /// contents oi wrote); null: it must not exist.
    expect: ?[]const u8,
};

pub const Plan = struct {
    actions: []const Action,
    /// Where restores may write: the session's directory and the
    /// configured write roots (canonical).
    roots: []const []const u8 = &.{},
};

/// What moving `sid`'s head to `target` (an event id, or "" for the
/// session's start) does to the workspace.
pub fn plan(k: *Kernel, a: Allocator, sid: []const u8, target: []const u8) Store.Error!Plan {
    const head_path = try k.store.headPath(a, sid);
    const target_path: []const Store.Event = if (target.len > 0) try k.store.path(a, target) else &.{};
    // common prefix of the two root-to-leaf paths
    var lca: usize = 0;
    while (lca < head_path.len and lca < target_path.len and std.mem.eql(u8, head_path[lca].id, target_path[lca].id)) lca += 1;

    var cwds: Cwds = .{ .k = k };
    var undo: std.ArrayList(Change) = .empty;
    try collect(k, a, &cwds, head_path[lca..], &undo);
    var redo: std.ArrayList(Change) = .empty;
    try collect(k, a, &cwds, target_path[lca..], &redo);

    // per path: the state now (last undo change's after), the state at the
    // ancestor (first undo change's before), the target state (last redo
    // change's after, else the ancestor state)
    var order: std.ArrayList([]const u8) = .empty;
    var now: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    var base: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    var want: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    for (undo.items) |c| {
        if (!base.contains(c.path)) {
            try base.put(a, c.path, c.before);
            try order.append(a, c.path);
        }
        try now.put(a, c.path, c.after);
    }
    for (redo.items) |c| {
        if (!base.contains(c.path)) {
            // untouched on the abandoned side: its state now is its state before the redo
            try base.put(a, c.path, c.before);
            try now.put(a, c.path, c.before);
            try order.append(a, c.path);
        }
        try want.put(a, c.path, c.after);
    }
    var roots: std.ArrayList([]const u8) = .empty;
    const sess_cwd = cwds.of(a, sid);
    if (sess_cwd.len > 0) try roots.append(a, try gate.canonicalPath(a, k.io, k.env, sess_cwd, sess_cwd));
    for (k.cfg.write_roots.items) |r| try roots.append(a, try gate.canonicalPath(a, k.io, k.env, k.cfg.cwd, r));
    var actions: std.ArrayList(Action) = .empty;
    for (order.items) |p| {
        const goal = want.get(p) orelse base.get(p).?;
        const cur = now.get(p).?;
        if (eqlOpt(goal, cur)) continue;
        try actions.append(a, .{ .path = p, .target = goal, .expect = cur });
    }
    return .{ .actions = actions.items, .roots = roots.items };
}

fn eqlOpt(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

pub const Outcome = struct {
    restored: []const []const u8,
    /// Changed since oi last wrote them (left alone without `force`).
    conflicts: []const []const u8,
    /// Could not be restored (missing snapshot, I/O error).
    failed: []const []const u8,
};

/// Applies a plan (main thread).
pub fn apply(k: *Kernel, a: Allocator, p: Plan, force: bool) Store.Error!Outcome {
    var restored: std.ArrayList([]const u8) = .empty;
    var conflicts: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;
    var blob_arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer blob_arena.deinit();
    for (p.actions) |act| {
        // recorded paths are data (an imported checkpoint can carry any):
        // restore only inside the workspace, never through a symlink or
        // into a credential store
        const target_path = safeTarget(k, a, p.roots, act.path) orelse {
            try failed.append(a, act.path);
            continue;
        };
        if (!force) {
            const matches = if (act.expect) |h| blk: {
                const got = streamFileHash(k.io, target_path) catch |e| switch (e) {
                    error.FileNotFound => break :blk false,
                    else => {
                        try failed.append(a, act.path);
                        continue;
                    },
                };
                break :blk std.mem.eql(u8, &got, h);
            } else blk: {
                _ = Io.Dir.cwd().statFile(k.io, target_path, .{}) catch |e| switch (e) {
                    error.FileNotFound => break :blk true,
                    else => {
                        try failed.append(a, act.path);
                        continue;
                    },
                };
                break :blk false;
            };
            if (!matches) {
                try conflicts.append(a, act.path);
                continue;
            }
        }
        if (act.target) |h| {
            _ = blob_arena.reset(.{ .retain_with_limit = 256 * 1024 });
            const data = (try k.store.getBlob(blob_arena.allocator(), h)) orelse {
                try failed.append(a, act.path);
                continue;
            };
            util.writeFile(k.io, target_path, data) catch {
                try failed.append(a, act.path);
                continue;
            };
        } else {
            Io.Dir.cwd().deleteFile(k.io, target_path) catch |e| switch (e) {
                error.FileNotFound => {},
                else => {
                    try failed.append(a, act.path);
                    continue;
                },
            };
        }
        try restored.append(a, act.path);
    }
    k.store.releaseMemory();
    return .{ .restored = restored.items, .conflicts = conflicts.items, .failed = failed.items };
}

fn streamFileHash(io: Io, path: []const u8) ![64]u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var fr = f.readerStreaming(io, &.{});
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try fr.interface.readSliceShort(&buf);
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// The canonical path a restore may write, or null: inside the
/// workspace, not a credential store, and not itself a symlink (writing
/// would follow it elsewhere).
fn safeTarget(k: *Kernel, a: Allocator, roots: []const []const u8, path: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) return null;
    const clean = std.fs.path.resolve(a, &.{path}) catch return null;
    const canon = gate.canonicalPath(a, k.io, k.env, "/", clean) catch return null;
    const parent = gate.canonicalPath(a, k.io, k.env, "/", std.fs.path.dirname(clean) orelse return null) catch return null;
    const via_parent = util.join(a, &.{ parent, std.fs.path.basename(clean) }) catch return null;
    if (!std.mem.eql(u8, canon, via_parent)) return null;
    if (gate.isSensitive(a, k.env, canon)) return null;
    for (roots) |r| if (gate.hasPathPrefix(canon, r) and !std.mem.eql(u8, canon, r)) return canon;
    return null;
}

/// A one-paragraph summary of an outcome for clients ("" when nothing ran).
pub fn describe(a: Allocator, cwd: []const u8, o: Outcome) Allocator.Error![]const u8 {
    if (o.restored.len + o.conflicts.len + o.failed.len == 0) return "";
    var b: std.ArrayList(u8) = .empty;
    const rel = struct {
        fn f(c: []const u8, p: []const u8) []const u8 {
            if (p.len > c.len + 1 and std.mem.startsWith(u8, p, c)) return p[c.len + 1 ..];
            return p;
        }
    }.f;
    if (o.restored.len > 0) {
        try b.print(a, "restored {d} file{s}:", .{ o.restored.len, if (o.restored.len == 1) "" else "s" });
        for (o.restored) |p| try b.print(a, " {s}", .{rel(cwd, p)});
    }
    if (o.conflicts.len > 0) {
        if (b.items.len > 0) try b.appendSlice(a, "; ");
        try b.print(a, "left {d} file{s} alone (changed since oi wrote them; use --force):", .{ o.conflicts.len, if (o.conflicts.len == 1) "" else "s" });
        for (o.conflicts) |p| try b.print(a, " {s}", .{rel(cwd, p)});
    }
    if (o.failed.len > 0) {
        if (b.items.len > 0) try b.appendSlice(a, "; ");
        try b.print(a, "could not restore:", .{});
        for (o.failed) |p| try b.print(a, " {s}", .{rel(cwd, p)});
    }
    return b.items;
}

pub const Options = struct {
    /// Also put the files back (default); false moves only the conversation.
    files: bool = true,
    /// Overwrite files that changed since oi wrote them.
    force: bool = false,
};

pub const Result = struct {
    summary: []const u8 = "",
    outcome: Outcome = .{ .restored = &.{}, .conflicts = &.{}, .failed = &.{} },
};

/// Moves a session's head to `target` and (by default) restores the
/// workspace to match. `target` "" rewinds to the start.
pub fn rewind(k: *Kernel, a: Allocator, sid: []const u8, target: []const u8, opts: Options) (Store.SetHeadError || Allocator.Error)!Result {
    var out: Result = .{};
    if (opts.files) {
        const p = try plan(k, a, sid, target);
        out.outcome = try apply(k, a, p, opts.force);
        out.summary = try describe(a, k.cfg.cwd, out.outcome);
    }
    try k.store.setHead(sid, target);
    return out;
}
