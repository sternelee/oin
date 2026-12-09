//! One quickjs-ng isolate: a JSRuntime + JSContext for a plugin, or for a
//! single Codemode call, plus the Promise bridge between guest JS and the
//! kernel's continuations.
//!
//! Every isolate's allocator is bound to a byte ceiling enforced here,
//! before QuickJS sees OOM (the script gets a catchable "out of memory");
//! its interrupt handler checks a wall-clock deadline and the kernel-wide
//! cancel flag. Guest JS has no syscalls: everything goes through three host
//! functions (__host_sync, __host_call, __host_register) that the preludes
//! wrap and then delete from the global object.
//!
//! A plugin isolate also owns its timers (setTimeout / setInterval): the
//! plane fires them from the pump, and destroying the isolate drops them.
//!
//! Main-thread only, like everything that touches a JS runtime.

const Isolate = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const json = @import("../json.zig");
const util = @import("../util.zig");
const tools = @import("../tools.zig");
const dispatch = @import("../dispatch.zig");
const Kernel = @import("../Kernel.zig");
const Scope = @import("../Scope.zig");
const Plane = @import("plane.zig").Plane;
const host = @import("host.zig");
const config = @import("../config.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Kind = enum { plugin, codemode };

k: *Kernel,
kind: Kind,
/// The owning plugin's handle (0 for Codemode).
handle: u32 = 0,
/// gpa-owned.
name: []const u8,
rt: *js.Runtime,
ctx: *js.Context,
heap: Heap,
/// Monotonic ms; 0 = none.
deadline_ms: i64 = 0,
/// Registrations go here (plugins only).
plane: ?*Plane = null,
/// fn_ref -> retained JS function.
fns: std.ArrayList(js.Value) = .empty,
/// Host calls whose continuation will settle a promise in this isolate.
resolvers: std.ArrayList(*Resolver) = .empty,
/// console.log output (Codemode).
logs: std.ArrayList(u8) = .empty,
/// The agent a Codemode isolate's tool calls belong to (retained); plugin
/// isolates have none and name a session per call.
scope: ?*Scope = null,
/// Tool calls made through the host (Codemode reports the count).
calls: u32 = 0,
/// Armed setTimeout / setInterval callbacks (plugins only).
timers: std.ArrayList(Timer) = .empty,
next_timer: u32 = 0,

/// Max synchronous run time of one plugin entry.
pub const plugin_slice_ms = 30_000;

pub const MemUsage = struct { used: usize = 0, peak: usize = 0, cap: usize = 0 };

/// Armed timers one plugin may hold.
pub const max_timers = 10_000;

pub const Timer = struct {
    id: u32,
    /// Monotonic ms.
    due_ms: i64,
    /// 0 = setTimeout.
    every_ms: i64,
    /// Retained callback.
    f: js.Value,
};

// ---- bounded allocator ------------------------------------------------------------

/// Byte accounting for one runtime. Each block carries a 16-byte header
/// holding its size, so free/realloc can uncharge it.
const Heap = struct {
    used: usize = 0,
    peak: usize = 0,
    cap: usize,

    const hdr = 16;

    fn of(op: ?*anyopaque) *Heap {
        return @ptrCast(@alignCast(op.?));
    }

    fn sizeOf(p: [*]u8) *usize {
        return @ptrCast(@alignCast(p - hdr));
    }

    fn charge(h: *Heap, n: usize) void {
        h.used += n;
        if (h.used > h.peak) h.peak = h.used;
    }

    fn malloc(op: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
        const h = of(op);
        // QuickJS turns null into a catchable "out of memory"
        if (h.used + n > h.cap) return null;
        const base: [*]u8 = @ptrCast(std.c.malloc(n + hdr) orelse return null);
        const p = base + hdr;
        sizeOf(p).* = n;
        h.charge(n);
        return p;
    }

    fn calloc(op: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
        const n = std.math.mul(usize, count, size) catch return null;
        const p: [*]u8 = @ptrCast(malloc(op, n) orelse return null);
        @memset(p[0..n], 0);
        return p;
    }

    fn free(op: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
        const p: [*]u8 = @ptrCast(ptr orelse return);
        const h = of(op);
        h.used -= sizeOf(p).*;
        std.c.free(p - hdr);
    }

    fn realloc(op: ?*anyopaque, ptr: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
        const p: [*]u8 = @ptrCast(ptr orelse return malloc(op, n));
        const h = of(op);
        if (n == 0) {
            free(op, ptr);
            return null;
        }
        const old = sizeOf(p).*;
        if (h.used - old + n > h.cap) return null;
        const base: [*]u8 = @ptrCast(std.c.realloc(p - hdr, n + hdr) orelse return null);
        const q = base + hdr;
        sizeOf(q).* = n;
        h.used -= old;
        h.charge(n);
        return q;
    }

    fn usable(ptr: ?*const anyopaque) callconv(.c) usize {
        const p: [*]u8 = @ptrCast(@constCast(ptr orelse return 0));
        return sizeOf(p).*;
    }

    const funcs: js.MallocFunctions = .{
        .js_calloc = calloc,
        .js_malloc = malloc,
        .js_free = free,
        .js_realloc = realloc,
        .js_malloc_usable_size = usable,
    };
};

fn interrupt(_: ?*js.Context, op: ?*anyopaque) callconv(.c) c_int {
    const inst: *Isolate = @ptrCast(@alignCast(op.?));
    if (inst.cancelRequested()) return 1;
    if (inst.deadline_ms != 0 and util.monoMs(inst.k.io) > inst.deadline_ms) return 1;
    return 0;
}

// ---- lifecycle -----------------------------------------------------------------

pub const CreateError = error{ OutOfMemory, RuntimeFailed, PreludeFailed };

pub fn create(k: *Kernel, kind: Kind, name: []const u8, mem_cap_mb: u32, plane: ?*Plane) CreateError!*Isolate {
    const inst = try initRuntime(k, kind, name, mem_cap_mb, plane);
    // `destroy` owns the cleanup from here on
    inst.installHost() catch {
        _ = inst.destroy();
        return error.PreludeFailed;
    };
    return inst;
}

/// The runtime and context, without host functions.
fn initRuntime(k: *Kernel, kind: Kind, name: []const u8, mem_cap_mb: u32, plane: ?*Plane) CreateError!*Isolate {
    if (mem_cap_mb == 0) return error.RuntimeFailed;
    const inst = try k.gpa.create(Isolate);
    errdefer k.gpa.destroy(inst);
    const owned_name = try k.gpa.dupe(u8, name);
    errdefer k.gpa.free(owned_name);
    inst.* = .{
        .k = k,
        .kind = kind,
        .name = owned_name,
        .rt = undefined,
        .ctx = undefined,
        .heap = .{ .cap = @as(usize, mem_cap_mb) * 1024 * 1024 },
        .plane = plane,
    };
    inst.rt = js.c.JS_NewRuntime2(&Heap.funcs, &inst.heap) orelse return error.RuntimeFailed;
    js.c.JS_SetMaxStackSize(inst.rt, 1024 * 1024);
    js.c.JS_SetGCThreshold(inst.rt, 512 * 1024);
    js.c.JS_SetInterruptHandler(inst.rt, interrupt, inst);
    inst.ctx = js.c.JS_NewContext(inst.rt) orelse {
        js.c.JS_FreeRuntime(inst.rt);
        return error.RuntimeFailed;
    };
    js.c.JS_SetContextOpaque(inst.ctx, inst);
    return inst;
}

fn installHost(inst: *Isolate) error{PreludeFailed}!void {
    const ctx = inst.ctx;
    const g = js.globalObject(ctx);
    js.setProp(ctx, g, "__host_sync", js.closure(ctx, Isolate, hostSync, "__host_sync", 2, 0, inst, null));
    js.setProp(ctx, g, "__host_call", js.closure(ctx, Isolate, hostCall, "__host_call", 2, 0, inst, null));
    if (inst.kind == .plugin) js.setProp(ctx, g, "__host_register", js.closure(ctx, Isolate, hostRegister, "__host_register", 3, 0, inst, null));
    js.free(ctx, g);
    var arena: std.heap.ArenaAllocator = .init(inst.k.gpa);
    defer arena.deinit();
    const prelude = if (inst.kind == .plugin) plugin_prelude else codemode_prelude;
    if (inst.evalScript(arena.allocator(), prelude, "<prelude>") != null) return error.PreludeFailed;
}

/// Frees the context and runtime, then the isolate itself. Every retained
/// value is released first, so a clean isolate leaves exactly 0 bytes
/// charged; the return value is what is still charged (an engine leak).
///
/// Host calls still in flight are orphaned (their continuation finds no
/// isolate and only frees itself); pending `awaitValue` continuations are
/// failed or dropped by their closure finalizers.
pub fn destroy(inst: *Isolate) usize {
    const gpa = inst.k.gpa;
    const ctx = inst.ctx;
    for (inst.fns.items) |f| js.free(ctx, f);
    inst.fns.deinit(gpa);
    for (inst.timers.items) |t| js.free(ctx, t.f);
    inst.timers.deinit(gpa);
    for (inst.resolvers.items) |r| {
        js.free(ctx, r.resolve);
        js.free(ctx, r.reject);
        r.inst = null;
        // stop work nobody waits for any more (a plugin's model call)
        if (r.cancel) |c| c.set();
    }
    inst.resolvers.deinit(gpa);
    js.c.JS_FreeContext(ctx);
    js.c.JS_FreeRuntime(inst.rt);
    const leaked = inst.heap.used;
    inst.logs.deinit(gpa);
    gpa.free(inst.name);
    if (inst.scope) |s| s.release();
    gpa.destroy(inst);
    return leaked;
}

fn cancelRequested(inst: *const Isolate) bool {
    if (inst.scope) |s| return s.cancel.requested();
    return inst.k.cancelled();
}

pub fn memUsage(inst: *const Isolate) MemUsage {
    return .{ .used = inst.heap.used, .peak = inst.heap.peak, .cap = inst.heap.cap };
}

/// Binds the isolate's tool calls to an agent scope (retained until destroy).
pub fn setScope(inst: *Isolate, s: *Scope) void {
    s.retain();
    if (inst.scope) |old| old.release();
    inst.scope = s;
}

/// Called before QuickJS runs on this thread at a possibly different stack
/// depth: the 1 MiB stack budget is measured from here.
fn enter(inst: *Isolate) void {
    js.c.JS_UpdateStackTop(inst.rt);
}

fn beginSlice(inst: *Isolate) void {
    inst.enter();
    if (inst.kind == .plugin) inst.deadline_ms = util.monoMs(inst.k.io) + plugin_slice_ms;
}

fn endSlice(inst: *Isolate) void {
    if (inst.kind == .plugin) inst.deadline_ms = 0;
}

/// Evaluates a classic script synchronously; returns the exception text
/// (in `a`) or null.
pub fn evalScript(inst: *Isolate, a: Allocator, src: []const u8, filename: []const u8) ?[]const u8 {
    const v = inst.evalValue(a, src, filename) catch return "out of memory";
    if (js.isException(v)) return inst.takeException(a);
    js.free(inst.ctx, v);
    return null;
}

/// Evaluates a script and returns its completion value (or the exception marker).
pub fn evalValue(inst: *Isolate, a: Allocator, src: []const u8, filename: []const u8) Allocator.Error!js.Value {
    const csrc = try a.dupeSentinel(u8, src, 0);
    const cname = try a.dupeSentinel(u8, filename, 0);
    inst.beginSlice();
    defer inst.endSlice();
    return js.eval(inst.ctx, csrc, cname);
}

/// Calls a retained function with one JSON argument. Returns the result
/// (owned) or the exception marker.
pub fn callJson(inst: *Isolate, a: Allocator, f: js.Value, payload_json: []const u8) js.Value {
    var arg = inst.parseInto(a, payload_json);
    inst.beginSlice();
    const ret = js.call(inst.ctx, f, (&arg)[0..1]);
    inst.endSlice();
    js.free(inst.ctx, arg);
    return ret;
}

/// The pending exception as text (in `a`).
pub fn takeException(inst: *Isolate, a: Allocator) []const u8 {
    const e = js.takeException(inst.ctx);
    defer js.free(inst.ctx, e);
    return errorText(inst.ctx, inst.k, a, e);
}

/// Message (plus stack) of a thrown value. The uncatchable "interrupted"
/// error is reported as a cancel or a deadline.
pub fn errorText(ctx: *js.Context, k: *Kernel, a: Allocator, e: js.Value) []const u8 {
    // ToString can itself fail when the heap cap has been reached
    const msg = js.toString(ctx, a, e) orelse {
        js.free(ctx, js.takeException(ctx));
        return "InternalError: out of memory";
    };
    if (std.mem.eql(u8, msg, "InternalError: interrupted")) {
        return if (k.cancelled()) "cancelled" else "interrupted: deadline exceeded";
    }
    if (js.isObject(e)) {
        const st = js.getProp(ctx, e, "stack");
        defer js.free(ctx, st);
        if (js.isString(st)) {
            const s = util.trimSpace(js.toString(ctx, a, st) orelse "");
            if (s.len > 0) return std.fmt.allocPrint(a, "{s}\n{s}", .{ msg, s }) catch msg;
        }
    }
    return msg;
}

/// JSON.stringify(v) in `a`; "" for undefined and functions.
pub fn stringify(ctx: *js.Context, k: *Kernel, a: Allocator, v: js.Value) []const u8 {
    if (js.isUndefined(v)) return "";
    const s = js.stringifyJson(ctx, v);
    defer js.free(ctx, s);
    if (js.isException(s)) {
        const e = js.takeException(ctx);
        defer js.free(ctx, e);
        const err = errorText(ctx, k, a, e);
        return std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(err)}) catch "{\"error\":\"out of memory\"}";
    }
    if (js.isUndefined(s)) return "";
    return js.toString(ctx, a, s) orelse "";
}

/// A JS value for a JSON document; "" is undefined, unparsable text a string.
pub fn parseInto(inst: *Isolate, a: Allocator, text: []const u8) js.Value {
    if (text.len == 0) return js.undefined_value;
    const z = a.dupeSentinel(u8, text, 0) catch return js.undefined_value;
    const v = js.parseJson(inst.ctx, z);
    if (js.isException(v)) {
        js.free(inst.ctx, js.takeException(inst.ctx));
        return js.newString(inst.ctx, text);
    }
    return v;
}

// ---- Promise bridge -------------------------------------------------------------

/// A promise handed to guest JS, settled by a kernel continuation. The
/// arena holds whatever the operation needs until it reports (dispatch
/// borrows the tool name, input and session id).
pub const Resolver = struct {
    inst: ?*Isolate,
    resolve: js.Value,
    reject: js.Value,
    arena: std.heap.ArenaAllocator,
    /// Set when the isolate is destroyed before the operation settles.
    cancel: ?*Scope.Cancel = null,

    fn done(r: *Resolver, k: *Kernel, res: Result) void {
        defer {
            r.arena.deinit();
            k.gpa.destroy(r);
        }
        // the isolate was torn down while the call was in flight
        const inst = r.inst orelse return;
        for (inst.resolvers.items, 0..) |x, i| if (x == r) {
            _ = inst.resolvers.swapRemove(i);
            break;
        };
        const ctx = inst.ctx;
        defer {
            js.free(ctx, r.resolve);
            js.free(ctx, r.reject);
        }
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        inst.enter();
        var arg: js.Value = undefined;
        var f: js.Value = undefined;
        if (res.ok) {
            arg = inst.parseInto(scratch.allocator(), res.text);
            f = r.resolve;
        } else {
            arg = js.c.JS_NewError(ctx);
            if (!js.isException(arg)) js.setProp(ctx, arg, "message", js.newString(ctx, res.text));
            f = r.reject;
        }
        const ret = js.call(ctx, f, (&arg)[0..1]);
        if (js.isException(ret)) js.free(ctx, js.takeException(ctx));
        js.free(ctx, ret);
        js.free(ctx, arg);
    }
};

/// A fresh promise and the resolver whose continuation settles it.
fn newPromise(inst: *Isolate) ?struct { js.Value, *Resolver } {
    const gpa = inst.k.gpa;
    const r = gpa.create(Resolver) catch return null;
    inst.resolvers.ensureUnusedCapacity(gpa, 1) catch {
        gpa.destroy(r);
        return null;
    };
    var funcs: [2]js.Value = undefined;
    const p = js.newPromise(inst.ctx, &funcs);
    if (js.isException(p)) {
        gpa.destroy(r);
        return null;
    }
    r.* = .{ .inst = inst, .resolve = funcs[0], .reject = funcs[1], .arena = .init(gpa) };
    inst.resolvers.appendAssumeCapacity(r);
    return .{ p, r };
}

pub const AwaitOptions = struct {
    /// When the isolate is torn down before the value settles, fail `cont`
    /// ("the plugin was unloaded") instead of dropping it silently.
    notify_on_drop: bool = true,
    /// Set to true once the settlement has been posted to the kernel queue.
    posted: ?*bool = null,
};

/// The two `then` callbacks of one awaited value share this state; it is
/// freed by whichever closure is finalized last.
const Await = struct {
    k: *Kernel,
    cont: Cont,
    opts: AwaitOptions,
    settled: bool = false,
    refs: u8 = 2,

    fn settle(st: *Await, ctx: *js.Context, args: []const js.Value, magic: c_int) js.Value {
        if (st.settled) return js.undefined_value;
        st.settled = true;
        var scratch: std.heap.ArenaAllocator = .init(st.k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const v = if (args.len > 0) args[0] else js.undefined_value;
        // posted, never run here: the continuation must not re-enter JS
        if (magic == 0) {
            st.k.complete(st.cont, .success(stringify(ctx, st.k, a, v)));
        } else {
            st.k.complete(st.cont, .failure(errorText(ctx, st.k, a, v)));
        }
        if (st.opts.posted) |p| p.* = true;
        return js.undefined_value;
    }

    fn finalize(st: *Await) void {
        st.refs -= 1;
        if (st.refs > 0) return;
        if (!st.settled and st.opts.notify_on_drop) {
            st.k.complete(st.cont, .failure("the call can never finish (its promise was dropped, or the plugin was unloaded)"));
        }
        st.k.gpa.destroy(st);
    }
};

/// Settles `cont` with v's eventual value (JSON text) or rejection
/// (message). Takes ownership of `v`. `cont` is always posted to the kernel
/// queue, never run synchronously.
pub fn awaitValue(inst: *Isolate, v: js.Value, cont: Cont, opts: AwaitOptions) void {
    const k = inst.k;
    const ctx = inst.ctx;
    defer js.free(ctx, v);
    if (!js.isPromise(v)) {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        k.complete(cont, .success(stringify(ctx, k, scratch.allocator(), v)));
        if (opts.posted) |p| p.* = true;
        return;
    }
    const st = k.gpa.create(Await) catch return k.complete(cont, .failure("out of memory"));
    st.* = .{ .k = k, .cont = cont, .opts = opts };
    const on_ok = js.closure(ctx, Await, Await.settle, "onFulfilled", 1, 0, st, Await.finalize);
    if (js.isException(on_ok)) {
        js.free(ctx, js.takeException(ctx));
        k.gpa.destroy(st);
        return k.complete(cont, .failure("out of memory"));
    }
    const on_err = js.closure(ctx, Await, Await.settle, "onRejected", 1, 1, st, Await.finalize);
    if (js.isException(on_err)) {
        js.free(ctx, js.takeException(ctx));
        st.refs = 1;
        st.settled = true;
        js.free(ctx, on_ok);
        return k.complete(cont, .failure("out of memory"));
    }
    const p2 = js.promiseThen(ctx, v, on_ok, on_err);
    if (js.isException(p2)) js.free(ctx, js.takeException(ctx));
    js.free(ctx, p2);
    js.free(ctx, on_ok);
    js.free(ctx, on_err);
}

/// Runs queued microtasks. Returns true if any job ran.
pub fn drainJobs(inst: *Isolate) bool {
    var ran = false;
    inst.beginSlice();
    defer inst.endSlice();
    while (true) {
        var pctx: ?*js.Context = null;
        const r = js.c.JS_ExecutePendingJob(inst.rt, &pctx);
        if (r == 0) break;
        ran = true;
        if (r < 0) {
            var scratch: std.heap.ArenaAllocator = .init(inst.k.gpa);
            defer scratch.deinit();
            const err = inst.takeException(scratch.allocator());
            inst.k.notice("", "{s}: unhandled error in job: {s}", .{ inst.name, util.firstLine(err, 300) });
        }
    }
    if (ran and inst.heap.used > 4 * 1024 * 1024) {
        js.c.JS_RunGC(inst.rt);
    }
    return ran;
}

pub fn jobPending(inst: *const Isolate) bool {
    return js.c.JS_IsJobPending(inst.rt);
}

// ---- timers ---------------------------------------------------------------------

/// Fires every timer due at `now` (timers armed meanwhile wait for a later
/// tick, so a callback that re-arms itself cannot starve the pump).
pub fn fireTimers(inst: *Isolate, now: i64) void {
    while (true) {
        const i = for (inst.timers.items, 0..) |t, i| {
            if (t.due_ms <= now) break i;
        } else return;
        const t = &inst.timers.items[i];
        const f = js.dup(inst.ctx, t.f);
        if (t.every_ms > 0) {
            t.due_ms = now + t.every_ms;
        } else {
            js.free(inst.ctx, t.f);
            _ = inst.timers.orderedRemove(i);
        }
        defer js.free(inst.ctx, f);
        inst.beginSlice();
        var none: [0]js.Value = .{};
        const ret = js.call(inst.ctx, f, &none);
        inst.endSlice();
        if (js.isException(ret)) {
            var scratch: std.heap.ArenaAllocator = .init(inst.k.gpa);
            defer scratch.deinit();
            const err = inst.takeException(scratch.allocator());
            inst.k.notice("", "{s}: timer callback threw: {s}", .{ inst.name, util.firstLine(err, 300) });
        } else js.free(inst.ctx, ret);
    }
}

/// Monotonic ms of the earliest armed timer, or null.
pub fn nextDue(inst: *const Isolate) ?i64 {
    var best: ?i64 = null;
    for (inst.timers.items) |t| {
        if (best == null or t.due_ms < best.?) best = t.due_ms;
    }
    return best;
}

/// True while a setTimeout is armed: something will still happen, so a
/// caller awaiting the plugin keeps waiting. Intervals don't count; they
/// never finish on their own.
pub fn oneShotArmed(inst: *const Isolate) bool {
    for (inst.timers.items) |t| if (t.every_ms == 0) return true;
    return false;
}

fn armTimer(inst: *Isolate, ctx: *js.Context, spec: json.Value, f: js.Value) js.Value {
    if (inst.timers.items.len >= max_timers) return js.throwFmt(ctx, "too many timers (at most {d} per plugin)", .{max_timers});
    const repeat = json.boolean(spec, "repeat");
    const ms: i64 = @intFromFloat(std.math.clamp(json.float(spec, "ms"), 0, 24 * 3600 * 1000));
    // a later tick at the earliest, and intervals no tighter than 10 ms
    const delay = if (repeat) @max(ms, 10) else @max(ms, 1);
    inst.next_timer +%= 1;
    if (inst.next_timer == 0) inst.next_timer = 1;
    const id = inst.next_timer;
    inst.timers.append(inst.k.gpa, .{
        .id = id,
        .due_ms = util.monoMs(inst.k.io) + delay,
        .every_ms = if (repeat) delay else 0,
        .f = js.dup(ctx, f),
    }) catch return js.c.JS_ThrowOutOfMemory(ctx);
    var buf: [16]u8 = undefined;
    return js.newString(ctx, std.fmt.bufPrint(&buf, "{d}", .{id}) catch "0");
}

fn clearTimer(inst: *Isolate, id: u32) void {
    for (inst.timers.items, 0..) |t, i| if (t.id == id) {
        js.free(inst.ctx, t.f);
        _ = inst.timers.orderedRemove(i);
        return;
    };
}

// ---- host functions ------------------------------------------------------------

fn argString(ctx: *js.Context, a: Allocator, args: []const js.Value, i: usize) []const u8 {
    if (i >= args.len) return "";
    return js.toString(ctx, a, args[i]) orelse "";
}

/// __host_sync(op, payload) -> string | undefined
fn hostSync(inst: *Isolate, ctx: *js.Context, args: []const js.Value, _: c_int) js.Value {
    const k = inst.k;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const op = argString(ctx, a, args, 0);
    const payload = argString(ctx, a, args, 1);
    const eql = std.mem.eql;
    if (eql(u8, op, "log")) {
        if (inst.kind == .codemode) {
            if (inst.logs.items.len < tools.max_output) {
                inst.logs.appendSlice(k.gpa, payload) catch {};
                inst.logs.append(k.gpa, '\n') catch {};
            }
        } else {
            k.notice("", "{s}: {s}", .{ inst.name, payload });
        }
        return js.undefined_value;
    }
    if (eql(u8, op, "prompt") and inst.kind == .plugin) {
        const v = json.parseOrNull(a, payload) orelse return js.throwError(ctx, "prompt: payload must be JSON");
        if (inst.plane) |p| p.registerPrompt(inst.handle, json.str(v, "id"), json.str(v, "text")) catch return js.throwError(ctx, "out of memory");
        return js.undefined_value;
    }
    if (eql(u8, op, "agent") and inst.kind == .plugin) {
        const v = json.parseOrNull(a, payload) orelse return js.throwError(ctx, "registerAgent: spec must be JSON");
        const p = inst.plane orelse return js.throwError(ctx, "registerAgent: not a plugin");
        if (p.registerAgent(inst.handle, v)) |e| return js.throwError(ctx, e);
        return js.undefined_value;
    }
    if (eql(u8, op, "command") and inst.kind == .plugin) {
        const v = json.parseOrNull(a, payload) orelse return js.throwError(ctx, "registerCommand: spec must be JSON");
        const p = inst.plane orelse return js.throwError(ctx, "registerCommand: not a plugin");
        if (p.registerCommand(inst.handle, v)) |e| return js.throwError(ctx, e);
        return js.undefined_value;
    }
    if (eql(u8, op, "config")) {
        const ps = config.pluginSettings(&k.cfg, inst.name);
        const options: json.Value = if (ps) |x| (if (x.options == .object) x.options else json.emptyObject()) else json.emptyObject();
        const s = std.fmt.allocPrint(a, "{{\"cwd\":{f},\"model\":{f},\"mode\":{f},\"plugin\":{f},\"options\":{f}}}", .{
            json.fmtString(k.cfg.cwd), json.fmtString(k.cfg.model), json.fmtString(k.cfg.mode.name()), json.fmtString(inst.name), json.fmtValue(options),
        }) catch return js.throwError(ctx, "out of memory");
        return js.newString(ctx, s);
    }
    if (eql(u8, op, "secret") and inst.kind == .plugin) {
        const declared = if (config.pluginSettings(&k.cfg, inst.name)) |ps| ps.secret(payload) != null else false;
        if (!declared) return js.throwFmt(ctx, "plugin {s} has no secret \"{s}\" (set plugins.{s}.secrets.{s} in your config.json)", .{ inst.name, payload, inst.name, payload });
        const marker = std.mem.concat(a, u8, &.{ host.secret_open, payload, host.secret_close }) catch return js.throwError(ctx, "out of memory");
        return js.newString(ctx, marker);
    }
    if (eql(u8, op, "timer.clear") and inst.kind == .plugin) {
        inst.clearTimer(std.fmt.parseInt(u32, payload, 10) catch return js.undefined_value);
        return js.undefined_value;
    }
    if (eql(u8, op, "version")) return js.newString(ctx, "oi/" ++ @import("build_options").version);
    return js.throwFmt(ctx, "unknown host op \"{s}\"", .{op});
}

/// __host_call(op, payload) -> Promise
fn hostCall(inst: *Isolate, ctx: *js.Context, args: []const js.Value, _: c_int) js.Value {
    const k = inst.k;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const op = argString(ctx, scratch.allocator(), args, 0);
    const Op = enum { @"tool.call", fetch, llm };
    const which = std.meta.stringToEnum(Op, op) orelse return js.throwFmt(ctx, "unknown host op \"{s}\"", .{op});
    if (which != .@"tool.call" and inst.kind != .plugin) return js.throwFmt(ctx, "unknown host op \"{s}\"", .{op});

    const p, const r = inst.newPromise() orelse return js.c.JS_ThrowOutOfMemory(ctx);
    const ra = r.arena.allocator();
    const fail = struct {
        // Undo the promise (the call never starts) and throw instead.
        fn f(i: *Isolate, cx: *js.Context, promise: js.Value, res: *Resolver, msg: []const u8) js.Value {
            // `msg` may live in the arena freed below
            const thrown = js.throwError(cx, msg);
            _ = i.resolvers.pop();
            js.free(cx, promise);
            js.free(cx, res.resolve);
            js.free(cx, res.reject);
            res.arena.deinit();
            i.k.gpa.destroy(res);
            return thrown;
        }
    }.f;
    const payload = argString(ctx, ra, args, 1);
    const v = json.parseOrNull(ra, payload) orelse return fail(inst, ctx, p, r, "host call: payload must be JSON");
    switch (which) {
        .@"tool.call" => {},
        .fetch => {
            if (host.fetchDenied(k, ra, inst.name, json.str(v, "url"))) |why| return fail(inst, ctx, p, r, why);
            if (host.startFetch(k, ra, inst.name, v, .init(r, Resolver.done))) |why| return fail(inst, ctx, p, r, why);
            return p;
        },
        .llm => {
            var cancel: *Scope.Cancel = undefined;
            if (host.startLlm(k, ra, v, .init(r, Resolver.done), &cancel)) |why| return fail(inst, ctx, p, r, why);
            r.cancel = cancel;
            return p;
        },
    }
    const name = json.str(v, "name");
    if (name.len == 0) return fail(inst, ctx, p, r, "tool.call: name is required");
    if (inst.kind == .codemode and std.mem.eql(u8, name, "codemode")) return fail(inst, ctx, p, r, "codemode cannot call itself");
    const input = json.get(v, "input") orelse json.emptyObject();
    inst.calls += 1;
    // Codemode calls run as its agent; a plugin names the session it acts
    // for ({session_id}) and runs under that session's live agent, or the
    // kernel's sessionless base scope.
    const scope = inst.scope orelse (k.scopeOf(json.str(v, "session_id")) orelse k.base);
    const dc: dispatch.Ctx = .{ .scope = scope, .origin = if (inst.kind == .codemode) .codemode else .plugin };
    // Dispatch on the next pump tick, never re-entrantly inside JS.
    dispatch.startDeferred(k, dc, name, input, .init(r, Resolver.done));
    return p;
}

/// __host_register(kind, specJSON, fn)
fn hostRegister(inst: *Isolate, ctx: *js.Context, args: []const js.Value, _: c_int) js.Value {
    const k = inst.k;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const kind = argString(ctx, a, args, 0);
    const spec = argString(ctx, a, args, 1);
    if (args.len < 3 or !js.isFunction(ctx, args[2])) return js.throwError(ctx, "register: a function is required");
    const v = json.parseOrNull(a, spec) orelse return js.throwError(ctx, "register: spec must be JSON");
    const p = inst.plane orelse return js.throwError(ctx, "register: not a plugin");
    // timers have their own list: one-shots come and go
    if (std.mem.eql(u8, kind, "timer")) return inst.armTimer(ctx, v, args[2]);
    const fn_ref: u32 = @intCast(inst.fns.items.len);
    inst.fns.append(k.gpa, js.dup(ctx, args[2])) catch return js.c.JS_ThrowOutOfMemory(ctx);
    const err: ?[]const u8 = if (std.mem.eql(u8, kind, "tool"))
        p.registerTool(a, inst.handle, v, fn_ref)
    else if (std.mem.eql(u8, kind, "hook"))
        p.registerHook(a, inst.handle, json.str(v, "hook"), fn_ref)
    else
        std.fmt.allocPrint(a, "unknown registration kind \"{s}\"", .{kind}) catch "unknown registration kind";
    if (err) |e| return js.throwError(ctx, e);
    return js.undefined_value;
}

// ---- preludes ----------------------------------------------------------------

const plugin_prelude =
    \\(function (sync, call, register) {
    \\  "use strict";
    \\  const fmt = (a) => a.map((x) => {
    \\    if (typeof x === "string") return x;
    \\    try { return JSON.stringify(x); } catch { return String(x); }
    \\  }).join(" ");
    \\  const log = (...a) => sync("log", fmt(a));
    \\  globalThis.console = Object.freeze({ log, info: log, warn: log, error: log, debug: log });
    \\  // Timers belong to the plugin: unloading it drops them.
    \\  const timer = (repeat) => (fn, ms, ...args) => {
    \\    if (typeof fn !== "function") throw new TypeError("the callback must be a function");
    \\    return Number(register("timer", JSON.stringify({ ms: Number(ms) || 0, repeat }), args.length ? () => fn(...args) : fn));
    \\  };
    \\  const clear = (id) => { if (id != null) sync("timer.clear", String(id)); };
    \\  globalThis.setTimeout = timer(false);
    \\  globalThis.setInterval = timer(true);
    \\  globalThis.clearTimeout = clear;
    \\  globalThis.clearInterval = clear;
    \\  globalThis.oi = Object.freeze({
    \\    version: sync("version", ""),
    \\    // {cwd, model, mode, plugin, options}: options from plugins.<name>.options
    \\    config: JSON.parse(sync("config", "")),
    \\    log,
    \\    // Every registration is tagged with this plugin's handle in the kernel and
    \\    // swept when the plugin is unloaded or reloaded.
    \\    // handler(input, {session_id, agent, call_id})
    \\    registerTool(spec, handler) {
    \\      if (!spec || typeof spec.name !== "string") throw new TypeError("registerTool: spec.name is required");
    \\      if (typeof handler !== "function") throw new TypeError("registerTool: a handler function is required");
    \\      register("tool", JSON.stringify(spec), (p) => handler(p.input, p.ctx));
    \\    },
    \\    on(hook, fn) { register("hook", JSON.stringify({ hook }), fn); },
    \\    registerPrompt(id, text) { sync("prompt", JSON.stringify({ id: String(id), text: String(text) })); },
    \\    // A sub-agent profile: {name, description, prompt?, tools?, mode?, model?, effort?, max_steps?, context?, isolation?, background?, spawn?}
    \\    registerAgent(spec) {
    \\      if (!spec || typeof spec.name !== "string") throw new TypeError("registerAgent: spec.name is required");
    \\      sync("agent", JSON.stringify(spec));
    \\    },
    \\    // A slash command: {name, description?, argument_hint?, model?, prompt} where prompt may use $ARGUMENTS, $1..$9
    \\    registerCommand(spec) {
    \\      if (!spec || typeof spec.name !== "string" || typeof spec.prompt !== "string") throw new TypeError("registerCommand: spec.name and spec.prompt are required");
    \\      sync("command", JSON.stringify(spec));
    \\    },
    \\    tools: Object.freeze({
    \\      // -> Promise<{content: string, is_error: boolean}>; gated like any other call.
    \\      // opts.session_id: the session to act for (its agent's permissions apply).
    \\      call: (name, input, opts) => call("tool.call", JSON.stringify({ name, input: input ?? {}, session_id: opts?.session_id ?? "" })),
    \\    }),
    \\    // A placeholder for a credential in plugins.<name>.secrets: oi.fetch sends the
    \\    // value in its place; the plugin never sees it.
    \\    secret: (name) => sync("secret", String(name)),
    \\    // HTTP to the hosts in plugins.<name>.net -> {url, status, ok, headers, body, encoding?, json()}
    \\    async fetch(url, opts) {
    \\      opts = opts ?? {};
    \\      const headers = {};
    \\      for (const [k, v] of Object.entries(opts.headers ?? {})) headers[String(k)] = String(v);
    \\      let body = opts.body ?? null;
    \\      if (body !== null && typeof body !== "string") {
    \\        body = JSON.stringify(body);
    \\        if (!Object.keys(headers).some((h) => h.toLowerCase() === "content-type")) headers["content-type"] = "application/json";
    \\      }
    \\      const r = await call("fetch", JSON.stringify({ url: String(url), method: String(opts.method ?? "GET").toUpperCase(), headers, body, timeout_ms: Number(opts.timeout_ms) || 0 }));
    \\      r.json = () => JSON.parse(r.body);
    \\      return Object.freeze(r);
    \\    },
    \\    llm: Object.freeze({
    \\      // {prompt | messages, system?, model? ("provider/model" | "small"), max_tokens?, effort?, session_id?}
    \\      // -> {text, stop_reason, model, usage}
    \\      complete: async (req) => call("llm", JSON.stringify(req ?? {})),
    \\    }),
    \\    agents: Object.freeze({
    \\      // {task, type?, description?, background?, isolation?, output_schema?} for a running session
    \\      // -> {report, is_error, child, usage}; throws when the agent could not start
    \\      async spawn(spec, opts) {
    \\        const r = await call("tool.call", JSON.stringify({ name: "agent", input: spec ?? {}, session_id: opts?.session_id ?? "" }));
    \\        if (r.is_error && !r.child) throw new Error(r.content);
    \\        return { report: r.content, is_error: r.is_error, child: r.child ?? "", usage: r.usage ?? {} };
    \\      },
    \\    }),
    \\  });
    \\})(__host_sync, __host_call, __host_register);
    \\delete globalThis.__host_sync; delete globalThis.__host_call; delete globalThis.__host_register;
    \\
;

const codemode_prelude =
    \\(function (sync, call) {
    \\  "use strict";
    \\  const fmt = (a) => a.map((x) => {
    \\    if (typeof x === "string") return x;
    \\    try { return JSON.stringify(x, null, 2); } catch { return String(x); }
    \\  }).join(" ");
    \\  const log = (...a) => sync("log", fmt(a));
    \\  globalThis.console = Object.freeze({ log, info: log, warn: log, error: log, debug: log });
    \\  globalThis.print = log;
    \\  const invoke = async (name, input) => {
    \\    const r = await call("tool.call", JSON.stringify({ name: String(name), input: input ?? {} }));
    \\    if (r.is_error) { const e = new Error(r.content); e.toolResult = r; throw e; }
    \\    return r.content;
    \\  };
    \\  // tools.read({path}), tools.bash({command}), tools["mcp__srv__x"]({...}), tools.call(name, input)
    \\  globalThis.tools = new Proxy(Object.create(null), {
    \\    get: (_, name) => name === "call" ? invoke : (typeof name === "string" && name !== "then" ? (input) => invoke(name, input) : undefined),
    \\  });
    \\})(__host_sync, __host_call);
    \\delete globalThis.__host_sync; delete globalThis.__host_call;
    \\
;
