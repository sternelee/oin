//! Background shells: `bash` with `run_in_background` starts a command
//! (inside the same OS sandbox) and returns at once with an id; the model
//! reads new output with `bash_output` and stops it with `bash_kill`.
//! Dev servers, watchers and long builds keep running while the agent works.
//!
//! Each shell has a reader on the kernel's job group that drains the
//! process's merged output into a capped buffer (the oldest output is
//! dropped past `max_buffer`). Shells belong to the root session that
//! started them (its sub-agents may read them too) and are killed when the
//! kernel closes.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const platform = @import("platform.zig");
const regex = @import("regex.zig");
const tools = @import("tools.zig");
const Kernel = @import("Kernel.zig");

pub const output_schema =
    \\{"name":"bash_output","description":"Read new output from a background shell (started with bash run_in_background) and whether it is still running.","input_schema":{"type":"object","properties":{"id":{"type":"string"},"filter":{"type":"string","description":"only lines matching this regular expression"}},"required":["id"]}}
;
pub const kill_schema =
    \\{"name":"bash_kill","description":"Stop a background shell and its child processes.","input_schema":{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}}
;

pub const max_shells = 16;
pub const max_buffer = 4 << 20;

pub const Status = enum { running, exited, killed, failed };

pub const Shell = struct {
    id: []const u8,
    /// The root session that owns it.
    owner: []const u8,
    command: []const u8,
    started_ns: i64,
    arena: std.heap.ArenaAllocator,

    mu: Io.Mutex = .init,
    /// Output not yet read by bash_output (gpa).
    buf: std.ArrayList(u8) = .empty,
    /// Bytes dropped from the front because nobody read them in time.
    dropped: usize = 0,
    total: usize = 0,
    status: Status = .running,
    exit_code: i32 = 0,
    kill_requested: std.atomic.Value(bool) = .init(false),
    /// The process (a copy of the reader's handle): killing it from the main
    /// thread also stops a command that closed its output but kept running,
    /// whose reader is waiting for it to exit.
    proc: ?std.process.Child = null,
    /// The reader has finished (the shell can be freed).
    done: std.atomic.Value(bool) = .init(false),
};

pub const Registry = struct {
    list: std.ArrayList(*Shell) = .empty,
    next: u32 = 0,

    pub fn find(r: *const Registry, id: []const u8) ?*Shell {
        for (r.list.items) |s| if (std.mem.eql(u8, s.id, id)) return s;
        return null;
    }

    pub fn running(r: *const Registry) usize {
        var n: usize = 0;
        for (r.list.items) |s| n += @intFromBool(!s.done.load(.acquire));
        return n;
    }

    /// Kills every shell and waits for the readers (kernel close).
    pub fn deinit(r: *Registry, k: *Kernel) void {
        for (r.list.items) |s| terminate(k, s);
        // readers notice within one poll interval
        var waited: u32 = 0;
        while (waited < 100) : (waited += 1) {
            var all = true;
            for (r.list.items) |s| all = all and s.done.load(.acquire);
            if (all) break;
            k.io.sleep(.fromMilliseconds(20), .awake) catch break;
        }
        for (r.list.items) |s| {
            if (!s.done.load(.acquire)) continue; // a reader that never stopped keeps its shell
            s.buf.deinit(k.gpa);
            s.arena.deinit();
            k.gpa.destroy(s);
        }
        r.list.deinit(k.gpa);
    }
};

/// Starts a background shell; `argv` is already sandbox-wrapped. Returns the
/// tool output (main thread).
pub fn start(k: *Kernel, a: Allocator, owner: []const u8, command: []const u8, argv: []const []const u8, cwd: []const u8) tools.Output {
    const r = &k.shells;
    // Prune older finished shells whose output was already drained so finished
    // shells don't accumulate unboundedly in long-running daemons.
    if (r.list.items.len >= max_shells * 2) {
        var i: usize = 0;
        while (i < r.list.items.len and r.list.items.len >= max_shells * 2) {
            const old = r.list.items[i];
            if (old.done.load(.acquire)) {
                old.mu.lockUncancelable(k.io);
                const empty = old.buf.items.len == 0;
                old.mu.unlock(k.io);
                if (empty) {
                    _ = r.list.orderedRemove(i);
                    old.buf.deinit(k.gpa);
                    old.arena.deinit();
                    k.gpa.destroy(old);
                    continue;
                }
            }
            i += 1;
        }
    }
    if (r.running() >= max_shells) return tools.Output.errFmt(a, "too many background shells ({d} running); stop one with bash_kill first", .{max_shells});
    const s = k.gpa.create(Shell) catch return oom;
    s.* = .{ .id = "", .owner = "", .command = "", .started_ns = util.nowNs(k.io), .arena = .init(k.gpa) };
    const sa = s.arena.allocator();
    r.next += 1;
    s.id = std.fmt.allocPrint(sa, "sh_{d}", .{r.next}) catch return fail(k, s);
    s.owner = sa.dupe(u8, owner) catch return fail(k, s);
    s.command = sa.dupe(u8, command) catch return fail(k, s);
    const owned_argv = sa.alloc([]const u8, argv.len) catch return fail(k, s);
    for (argv, owned_argv) |x, *o| o.* = sa.dupe(u8, x) catch return fail(k, s);
    const owned_cwd = sa.dupe(u8, cwd) catch return fail(k, s);

    const merged = builtin.os.tag != .windows;
    const ends: [2]Io.File = if (merged) platform.pipe() catch return fail(k, s) else undefined;
    const child = std.process.spawn(k.io, .{
        .argv = owned_argv,
        .cwd = .{ .path = owned_cwd },
        .environ_map = &k.child_env,
        .stdin = .ignore,
        .stdout = if (merged) .{ .file = ends[1] } else .pipe,
        .stderr = if (merged) .{ .file = ends[1] } else .pipe,
    }) catch |x| {
        if (merged) {
            ends[0].close(k.io);
            ends[1].close(k.io);
        }
        _ = fail(k, s);
        return tools.Output.errFmt(a, "failed to start shell: {s}", .{@errorName(x)});
    };
    if (merged) ends[1].close(k.io);
    s.proc = child;
    r.list.append(k.gpa, s) catch {};
    k.jobs.concurrent(k.io, reader, .{ k, s, child, if (merged) ends[0] else null }) catch {
        var c = child;
        platform.killTree(sa, k.io, &c);
        _ = c.wait(k.io) catch {};
        if (merged) ends[0].close(k.io);
        s.status = .failed;
        s.done.store(true, .release);
        return .{ .content = "could not start a reader for the background shell", .is_error = true };
    };
    return .{ .content = std.fmt.allocPrint(a, "Started background shell {s}: {s}\nRead its output with bash_output {{\"id\":\"{s}\"}}; stop it with bash_kill.", .{ s.id, util.firstLine(command, 200), s.id }) catch "started" };
}

fn fail(k: *Kernel, s: *Shell) tools.Output {
    s.arena.deinit();
    k.gpa.destroy(s);
    return oom;
}

const oom: tools.Output = .{ .content = "out of memory", .is_error = true };

/// Runs on the job group until the process exits or is killed.
fn reader(k: *Kernel, s: *Shell, child_in: std.process.Child, merged_pipe: ?Io.File) void {
    var child = child_in;
    const io = k.io;
    defer s.done.store(true, .release);
    defer if (merged_pipe) |p| p.close(io);
    // POSIX: one merged pipe; Windows: stdout and stderr pipes (see tools.bash)
    const n_streams = if (builtin.os.tag != .windows) 1 else 2;
    var streams_buf: [n_streams]Io.File = undefined;
    if (n_streams == 1) {
        streams_buf[0] = merged_pipe.?;
    } else {
        streams_buf[0] = child.stdout.?;
        streams_buf[n_streams - 1] = child.stderr.?;
    }
    var mr_buf: Io.File.MultiReader.Buffer(n_streams) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(k.gpa, io, mr_buf.toStreams(), &streams_buf);
    defer mr.deinit();
    var killed = false;
    while (true) {
        const eof = blk: {
            mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |x| switch (x) {
                error.Timeout => break :blk false,
                else => break :blk true,
            };
            break :blk false;
        };
        for (0..n_streams) |i| {
            const rd = mr.reader(i);
            const got = rd.buffered();
            if (got.len > 0) append(k, s, got);
            rd.tossBuffered();
        }
        if (eof) break;
        if (s.kill_requested.load(.acquire)) {
            killed = true;
            break;
        }
    }
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    if (killed) platform.killTree(scratch.allocator(), io, &child);
    const term = child.wait(io) catch null;
    s.mu.lockUncancelable(io);
    defer s.mu.unlock(io);
    s.status = if (killed) .killed else .exited;
    s.exit_code = if (term) |t| switch (t) {
        .exited => |c| c,
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        else => -1,
    } else -1;
}

fn append(k: *Kernel, s: *Shell, data: []const u8) void {
    s.mu.lockUncancelable(k.io);
    defer s.mu.unlock(k.io);
    s.total += data.len;
    s.buf.appendSlice(k.gpa, data) catch return;
    if (s.buf.items.len > max_buffer) {
        const drop = s.buf.items.len - max_buffer;
        std.mem.copyForwards(u8, s.buf.items[0 .. s.buf.items.len - drop], s.buf.items[drop..]);
        s.buf.shrinkRetainingCapacity(s.buf.items.len - drop);
        s.dropped += drop;
    }
}

fn visible(k: *Kernel, s: *const Shell, owner: []const u8) bool {
    _ = k;
    return owner.len == 0 or std.mem.eql(u8, s.owner, owner);
}

/// bash_output: new output since the last read (main thread).
pub fn output(k: *Kernel, a: Allocator, owner: []const u8, input: json.Value) tools.Output {
    const id = json.str(input, "id");
    const s = k.shells.find(id) orelse return unknown(k, a, id);
    if (!visible(k, s, owner)) return unknown(k, a, id);
    s.mu.lockUncancelable(k.io);
    const text = a.dupe(u8, s.buf.items) catch {
        s.mu.unlock(k.io);
        return oom;
    };
    if (s.status != .running or s.buf.capacity > 256 * 1024) {
        s.buf.deinit(k.gpa);
        s.buf = .empty;
    } else {
        s.buf.clearRetainingCapacity();
    }
    const dropped = s.dropped;
    s.dropped = 0;
    const status = s.status;
    const code = s.exit_code;
    s.mu.unlock(k.io);

    var body: []const u8 = text;
    const filter = json.str(input, "filter");
    if (filter.len > 0) {
        var re = regex.Regex.compile(a, filter, .{}) catch return .{ .content = "invalid filter regular expression", .is_error = true };
        var m = re.matcher(a) catch return oom;
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| if (m.find(l, 0) != null) {
            out.appendSlice(a, l) catch break;
            out.append(a, '\n') catch break;
        };
        body = out.items;
    }
    body = util.truncateMiddle(a, body, tools.max_output) catch body;
    var out: std.ArrayList(u8) = .empty;
    if (dropped > 0) out.print(a, "[{d} earlier bytes were dropped (buffer full)]\n", .{dropped}) catch {};
    out.appendSlice(a, if (body.len > 0) body else "[no new output]\n") catch {};
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') out.append(a, '\n') catch {};
    switch (status) {
        .running => out.print(a, "[{s} is running]", .{s.id}) catch {},
        .exited => out.print(a, "[{s} exited with code {d}]", .{ s.id, code }) catch {},
        .killed => out.print(a, "[{s} was killed]", .{s.id}) catch {},
        .failed => out.print(a, "[{s} failed to start]", .{s.id}) catch {},
    }
    return .{ .content = out.items };
}

/// bash_kill (main thread). Returns at once; the reader kills the tree.
pub fn kill(k: *Kernel, a: Allocator, owner: []const u8, input: json.Value) tools.Output {
    const id = json.str(input, "id");
    const s = k.shells.find(id) orelse return unknown(k, a, id);
    if (!visible(k, s, owner)) return unknown(k, a, id);
    if (s.done.load(.acquire)) return tools.Output.errFmt(a, "{s} is not running", .{id});
    terminate(k, s);
    return .{ .content = std.fmt.allocPrint(a, "Stopping {s} ({s})", .{ id, util.firstLine(s.command, 120) }) catch "stopping" };
}

/// Asks the reader to stop and kills the process tree (main thread).
fn terminate(k: *Kernel, s: *Shell) void {
    if (s.done.load(.acquire)) return;
    s.kill_requested.store(true, .release);
    if (s.proc) |*p| {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        platform.killTree(scratch.allocator(), k.io, p);
    }
}

fn unknown(k: *Kernel, a: Allocator, id: []const u8) tools.Output {
    _ = k;
    return tools.Output.errFmt(a, "no background shell \"{s}\"", .{id});
}

/// One line per shell, for clients (`/shells`).
pub fn describe(k: *Kernel, a: Allocator) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (k.shells.list.items) |s| {
        s.mu.lockUncancelable(k.io);
        const st = s.status;
        const code = s.exit_code;
        const pending = s.buf.items.len;
        s.mu.unlock(k.io);
        const state = switch (st) {
            .running => std.fmt.allocPrint(a, "running", .{}) catch "",
            .exited => std.fmt.allocPrint(a, "exited {d}", .{code}) catch "",
            .killed => "killed",
            .failed => "failed",
        };
        out.print(a, "{s}  {s}  {d} bytes unread  {s}\n", .{ s.id, state, pending, util.firstLine(s.command, 100) }) catch break;
    }
    return out.items;
}
