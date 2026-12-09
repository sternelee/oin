//! One agent turn as a state machine. A turn never blocks: each state
//! starts asynchronous work (a model stream, a batch of tools, a hook chain)
//! and returns; the work's continuation advances the turn on the main
//! thread. Any number of turns (root agents on different sessions and their
//! sub-agents) can therefore advance side by side on one kernel pump.
//!
//!     step ─▶ compact? ─▶ model ─▶ no tool_use ─▶ finish
//!       ▲         ▲         │ │ tool_use
//!       │         └─overflow┘ │
//!       └──── record ◀── tools (in parallel, except calls that touch
//!                               the same file as an earlier write)
//!
//! Before each model call the step estimates the request's size and
//! compacts the conversation when it would cross the compaction point
//! (context.zig); a request the provider still rejects as too long is
//! compacted and retried. A response cut off by the output limit is
//! continued, and a call that keeps failing unchanged is called out and,
//! past a limit, ends the turn.
//!
//! Each step rebuilds the model context from the session's event path, so
//! rewinds, branches and resumes need no extra state. A step's arena is
//! used by its stream worker or by the main thread, never both at once:
//! while a model call is in flight the turn touches nothing but the deltas,
//! which arrive as copies through the completion queue.

const Turn = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const llm = @import("llm.zig");
const dispatch = @import("dispatch.zig");
const agent = @import("agent.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const subagent = @import("subagent.zig");
const hooks = @import("hooks.zig");
const expand = @import("expand.zig");
const title = @import("title.zig");
const context = @import("context.zig");
const config = @import("config.zig");
const gate = @import("gate.zig");
const TurnResult = agent.TurnResult;

k: *Kernel,
/// Retained for the turn's lifetime.
scope: *Scope,
max_steps: u32,
step: u32 = 0,
/// Per-step allocations (reset at every step).
step_arena: std.heap.ArenaAllocator,
/// The final result's strings.
keep: std.heap.ArenaAllocator,
total: TurnResult = .{},
/// The current model call's result (in the step arena).
res: llm.Result = .{},
path: []const Store.Event = &.{},
messages: json.Value = .null,
slots: []Slot = &.{},
/// The step budget ran out: one last step to write the report, tools off.
wrap_up: bool = false,
done: bool = false,
result: TurnResult = .{},
on_done: Kernel.Cont = .none,
stream_ctx: StreamCtx = undefined,
/// The user event this turn started with ("" when it continued the head).
user_event_id: []const u8 = "",
/// The current step's model message id (clients group deltas by it).
message_id: []const u8 = "",
/// `/compact`: this turn only compacts, with these focus instructions.
compact_only: ?[]const u8 = null,
/// `/mcp__server__prompt args`: fetched before the first step.
mcp_prompt: ?expand.McpPrompt = null,
/// The user message text, for user_prompt hooks ("" when none).
user_text: []const u8 = "",
/// Mentions that could not be attached (reported when the turn starts).
notes: []const u8 = "",
/// stop hooks that sent the agent back to work this turn.
stop_continues: u8 = 0,
/// Estimated input tokens of this step's request.
estimate: i64 = 0,
/// How the compaction in flight asks for its summary.
compact_mode: agent.CompactMode = .cached,
/// Context-overflow recoveries this turn (each compacts, then retries).
overflows: u8 = 0,
/// Size of the request the provider last rejected as too long (tokens,
/// from its bytes; 0 = none): a condensed summary request stays below it.
rejected_tokens: i64 = 0,
/// Responses in a row cut off by the output limit.
cutoffs: u8 = 0,
/// The output limit for the rest of the turn (0 = the configured one):
/// raised to the model's own after a response was cut off.
max_tokens: u32 = 0,
/// Reasoning effort for the rest of the turn ("" = the scope's): lowered
/// after a response spent its whole output on reasoning.
effort: []const u8 = "",
/// An empty response already got a nudge this turn.
nudged_empty: bool = false,
/// A note for the model, recorded after this step's tool results.
note: []const u8 = "",
/// Calls that failed this turn, by hash of tool name and input: how many
/// times in a row each failed unchanged.
failures: std.AutoHashMapUnmanaged(u64, u8) = .empty,
/// Why the turn ends after its wrap-up step.
wrap_reason: []const u8 = "max_steps",
/// Monotonic start time of the turn, for elapsed-time signals.
started_ms: i64 = 0,
/// One-shot resource warnings already sent to the model this turn.
warned_steps: bool = false,
warned_budget: bool = false,
/// Calls are being started: a call that settles meanwhile only marks its
/// slot (the starting loop picks up what it unblocked).
dispatching: bool = false,

/// Responses cut off by the output limit, in a row, before the turn stops.
pub const max_cutoffs = 3;
/// An identical call (same tool, same input) that failed this many times
/// this turn gets a warning with its result; at `repeat_stop` the turn stops.
pub const repeat_warn = 2;
pub const repeat_stop = 4;

pub const Options = struct {
    /// A new user message; null continues from the session head (after a
    /// steer event, or a sub-agent whose first event is already recorded).
    text: ?[]const u8 = null,
    /// Runs on the main thread when the turn finishes. Its owner reads
    /// `result` and then calls `destroy`. With no continuation, whoever
    /// polls `done` does.
    on_done: Kernel.Cont = .none,
    /// Stored on the user event (hex digest of an idempotency key), so a
    /// retried submission can be recognised.
    key: []const u8 = "",
    /// Content blocks sent with the text (images), canonical shape.
    blocks: json.Value = .null,
    /// Expand slash commands and @-mentions (messages typed by a user).
    expand: bool = false,
};

pub const Error = error{ OutOfMemory, Busy, Store };

/// Starts a turn in `scope` (retained until the turn finishes). The first
/// step runs on the next pump tick.
pub fn start(k: *Kernel, scope: *Scope, opts: Options) Error!*Turn {
    if (scope.turn != null) return error.Busy;
    const t = try k.gpa.create(Turn);
    t.* = .{
        .k = k,
        .scope = scope,
        .max_steps = if (scope.max_steps > 0) scope.max_steps else k.cfg.max_steps,
        .started_ms = util.monoMs(k.io),
        .step_arena = .init(k.gpa),
        .keep = .init(k.gpa),
        .on_done = opts.on_done,
    };
    t.stream_ctx = .{ .t = t };
    if (opts.text) |text| {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ka = t.keep.allocator();
        const exp: expand.Expanded = if (opts.expand)
            expand.expand(k, a, scope, text, opts.blocks) catch {
                t.destroy();
                return error.OutOfMemory;
            }
        else
            .{ .text = text, .blocks = opts.blocks };
        if (exp.compact) |note| {
            t.compact_only = ka.dupe(u8, note) catch "";
        } else {
            // a command may pin its own model for this turn
            if (exp.model.len > 0) if (k.catalog.resolve(exp.model)) |m| {
                scope.model = m;
            };
            var payload = json.object(a, .{ .text = exp.text }) catch {
                t.destroy();
                return error.OutOfMemory;
            };
            if (exp.blocks != .null) payload.object.put(a, "blocks", exp.blocks) catch {};
            if (exp.command.len > 0) payload.object.put(a, "command", .{ .string = exp.command }) catch {};
            if (opts.key.len > 0) payload.object.put(a, "key", .{ .string = opts.key }) catch {};
            const text_json = json.stringify(a, payload) catch {
                t.destroy();
                return error.OutOfMemory;
            };
            const ev = k.store.append(a, scope.sid, "user", text_json, .{}) catch {
                t.destroy();
                return error.Store;
            };
            t.user_event_id = ka.dupe(u8, ev.id) catch "";
            t.user_text = ka.dupe(u8, exp.text) catch "";
            t.notes = ka.dupe(u8, exp.notes) catch "";
            if (exp.mcp_prompt) |mp| t.mcp_prompt = .{ .name = ka.dupe(u8, mp.name) catch "", .args = ka.dupe(u8, mp.args) catch "" };
            if (scope.isRoot()) title.name(k, scope, text, exp.command);
        }
    }
    scope.retain();
    scope.turn = t;
    if (k.ext) |e| e.vtable.announce(e.ptr, scope.sid);
    k.complete(.init(t, begin), .success(""));
    return t;
}

/// Frees a finished turn.
pub fn destroy(t: *Turn) void {
    const k = t.k;
    t.failures.deinit(k.gpa);
    t.step_arena.deinit();
    t.keep.deinit();
    k.gpa.destroy(t);
}

fn begin(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const s = t.scope;
    if (s.isRoot()) k.emitFor(s, .{ .kind = .turn_start, .text = t.user_event_id });
    if (t.notes.len > 0) k.noticeFor(s, "{s}", .{t.notes});
    if (t.compact_only != null) return t.startCompaction(.cached);
    t.sessionStart();
}

// ---- before the first step: hooks and MCP prompts ------------------------------------

/// session_start hooks, once per session and process (root agents).
fn sessionStart(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (!s.isRoot() or k.started.contains(s.sid) or !hooks.any(k, .session_start)) {
        markStarted(k, s.sid);
        return t.userPrompt();
    }
    markStarted(k, s.sid);
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const resumed = if (t.user_event_id.len > 0)
        (k.store.headHasParent(s.sid) catch false)
    else blk: {
        const info = (k.store.getSessionHead(a, s.sid) catch null) orelse break :blk false;
        break :blk info.head.len > 0;
    };
    const payload = json.object(a, .{ .event = "session_start", .session_id = s.sid, .source = if (resumed) "resume" else "startup", .cwd = s.cwd }) catch json.emptyObject();
    hooks.run(k, s, .session_start, payload, "", .init(t, sessionStarted));
}

fn markStarted(k: *Kernel, sid: []const u8) void {
    if (sid.len == 0 or k.started.contains(sid)) return;
    const key = k.gpa.dupe(u8, sid) catch return;
    k.started.put(k.gpa, key, {}) catch k.gpa.free(key);
}

fn sessionStarted(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    t.addContext(k, r.text, "session_start");
    t.userPrompt();
}

/// Appends a hook's `context` answer as context the model sees.
fn addContext(t: *Turn, k: *Kernel, answer: []const u8, source: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const v = json.parseOrNull(a, answer) orelse return;
    const ctx = json.str(v, "context");
    if (ctx.len == 0) return;
    const text = std.fmt.allocPrint(a, "<hook-context source=\"{s}\">\n{s}\n</hook-context>", .{ source, ctx }) catch return;
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"source\":{f}}}", .{ json.fmtString(text), json.fmtString(source) }) catch return;
    _ = k.store.append(a, t.scope.sid, "context", payload, .{}) catch {};
}

/// user_prompt hooks: may block the message or add context.
fn userPrompt(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (t.user_text.len == 0 or !hooks.any(k, .user_prompt)) return t.fetchPrompt();
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const payload = json.object(scratch.allocator(), .{ .event = "user_prompt", .session_id = s.sid, .text = t.user_text, .agent = s.agent }) catch json.emptyObject();
    hooks.run(k, s, .user_prompt, payload, "", .init(t, userPrompted));
}

fn userPrompted(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const v = json.parseOrNull(scratch.allocator(), r.text) orelse json.emptyObject();
    const why = json.str(v, "block");
    if (why.len > 0) {
        // the message stays in the tree, on an abandoned branch
        if (k.store.getEvent(scratch.allocator(), t.user_event_id) catch null) |ev| k.store.setHead(t.scope.sid, ev.parent_id) catch {};
        k.noticeFor(t.scope, "prompt blocked by a user_prompt hook: {s}", .{util.firstLine(why, 300)});
        return t.finish("blocked", why);
    }
    t.addContext(k, r.text, "user_prompt");
    t.fetchPrompt();
}

/// `/mcp__server__prompt args`: the prompt's messages become context.
fn fetchPrompt(t: *Turn) void {
    const k = t.k;
    const mp = t.mcp_prompt orelse return t.beginStep();
    const e = k.ext orelse return t.beginStep();
    if (!e.vtable.mcp_prompt(e.ptr, mp.name, mp.args, .of(t.scope), .init(t, promptFetched))) {
        k.noticeFor(t.scope, "{s} is not an MCP prompt", .{mp.name});
        return t.beginStep();
    }
}

fn promptFetched(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (!r.ok) {
        k.noticeFor(t.scope, "MCP prompt failed: {s}", .{util.firstLine(r.text, 300)});
        return t.finish("error", r.text);
    }
    // {"text": framed prompt messages, "blocks": [images]}
    _ = k.store.append(a, t.scope.sid, "context", r.text, .{ .tainted = true }) catch {};
    t.beginStep();
}

fn beginStep(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (s.cancel.requested()) return t.finish("cancelled", "");
    // follow-ups from a parent, finished background agents' reports
    subagent.beforeStep(k, s);
    if (k.cfg.budget_usd > 0 and rootCost(s) >= k.cfg.budget_usd) {
        k.noticeFor(s, "cost budget reached (${d:.2} of ${d:.2}); stopping", .{ rootCost(s), k.cfg.budget_usd });
        return t.finish("budget", "the cost budget (budget_usd) is used up");
    }
    if (t.step >= t.max_steps) {
        if (t.wrap_up) return t.finish(t.wrap_reason, "");
        if (s.isRoot()) return t.finish("max_steps", "");
        // A sub-agent always gets to report: one more step, tools off.
        t.wrap_up = true;
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        _ = k.store.append(scratch.allocator(), s.sid, "steer", "{\"text\":\"Step budget reached. Do not call any more tools. Write your final report now: what you found, what you changed, and what is unfinished.\"}", .{}) catch {};
    }
    if (!t.wrap_up and t.step > 0) {
        if (!t.warned_steps and t.max_steps >= 2) {
            const remaining = t.max_steps - t.step;
            if (remaining <= stepWarnThreshold(t.max_steps)) {
                t.warned_steps = true;
                var dbuf: [32]u8 = undefined;
                const elapsed = util.humanDuration(&dbuf, util.monoMs(k.io) - t.started_ms);
                var nbuf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&nbuf, "Step {d} of {d} ({d} remaining including this step, {s} elapsed). Plan to finish and verify your work before the step limit.", .{ t.step + 1, t.max_steps, remaining, elapsed })) |msg| {
                    t.addNote(msg);
                } else |_| {}
            }
        }
        if (!t.warned_budget and k.cfg.budget_usd > 0) {
            const cost = rootCost(s);
            if (cost >= k.cfg.budget_usd * 0.8) {
                t.warned_budget = true;
                var dbuf: [32]u8 = undefined;
                const elapsed = util.humanDuration(&dbuf, util.monoMs(k.io) - t.started_ms);
                var nbuf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&nbuf, "Cost budget: ${d:.2} of ${d:.2} used ({s} elapsed). Wrap up and verify your work before the limit is reached.", .{ cost, k.cfg.budget_usd, elapsed })) |msg| {
                    t.addNote(msg);
                } else |_| {}
            }
        }
    }
    _ = t.step_arena.reset(.{ .retain_with_limit = 1 << 20 });
    t.res = .{};
    const a = t.step_arena.allocator();
    t.path = k.store.headPath(a, s.sid) catch return t.finish("error", "session vanished");
    t.estimate = agent.estimateInput(k, a, s, t.path);
    if (agent.needsCompaction(k, a, s, t.path, t.estimate)) return t.startCompaction(.cached);
    t.startModel();
}

/// Steps remaining (including the current step) at which the model gets a
/// one-shot wrap-up warning (~20% of max_steps, capped at 10).
pub fn stepWarnThreshold(max_steps: u32) u32 {
    return @min(@max(@as(u32, 1), max_steps / 5), 10);
}

/// Cost so far of the agent tree this scope belongs to: every running turn
/// up the chain (each one already includes its finished children).
fn rootCost(s: *Scope) f64 {
    var sum: f64 = 0;
    var x: ?*Scope = s;
    while (x) |y| : (x = y.parent) {
        if (y.turn) |p| sum += @as(*Turn, @ptrCast(@alignCast(p))).total.cost_usd;
    }
    return sum;
}

// ---- compaction ------------------------------------------------------------------

fn startCompaction(t: *Turn, mode: agent.CompactMode) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    if (t.compact_only != null) {
        t.path = k.store.headPath(a, s.sid) catch return t.finish("error", "session vanished");
        if (agent.buildMessages(a, t.path) catch null) |m| if (json.items(m).len == 0) {
            k.noticeFor(s, "nothing to compact yet", .{});
            return t.finish("end_turn", "");
        };
        t.estimate = agent.estimateInput(k, a, s, t.path);
    }
    // The cached request resends the whole history. When that and the
    // summary would not fit the window, or the provider just refused the
    // history as too long, summarize a condensed transcript instead.
    var m = mode;
    if (m == .cached and !context.fits(s.model, t.estimate + 2000, llm.outputLimit(k, s.model, context.summary_max_tokens))) m = .condensed;
    t.compact_mode = m;
    // after a rejection, stay well below the size the provider refused
    const cap = @divTrunc(t.rejected_tokens, 2);
    const req = agent.compactionRequest(k, a, s, t.path, t.compact_only orelse "", m, t.estimate, cap) catch
        return if (t.compact_only != null) t.finish("error", "out of memory") else t.startModel();
    if (t.compact_only != null) {
        k.noticeFor(s, "compacting the conversation", .{});
    } else k.noticeFor(s, "compacting context (about {d} input tokens{s})", .{ t.estimate, if (m == .condensed) ", from a condensed transcript" else "" });
    llm.start(k, a, req, .{}, &t.res, .init(t, compacted));
}

fn compacted(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const s = t.scope;
    const a = t.step_arena.allocator();
    const res = t.res;
    const summary: ?[]const u8 = if (res.err.len > 0) null else (agent.summaryText(a, res) catch null);
    if (summary == null) {
        if (s.cancel.requested() or std.mem.eql(u8, res.err, "cancelled")) return t.finish("cancelled", "");
        // the history was too much for the summary request itself
        if (res.overflow and t.compact_mode == .cached) {
            k.noticeFor(s, "the summary request did not fit the context window either; summarizing a condensed transcript instead", .{});
            t.rejected_tokens = context.tokensOf(res.request_bytes);
            t.res = .{};
            return t.startCompaction(.condensed);
        }
        const why = if (res.err.len > 0) res.err else "the model returned no summary";
        k.noticeFor(s, "compaction failed: {s}", .{util.firstLine(why, 300)});
        if (t.compact_only != null) return t.finish("error", why);
        t.res = .{};
        return t.startModel();
    }
    t.total.addUsage(usageOf(res));
    // after an overflow keep as little as possible verbatim
    const budget: i64 = if (t.overflows > 0) 0 else context.keepBudget(context.limit(k, s.model), t.estimate);
    _ = agent.recordCompaction(k, a, s, t.path, summary.?, res, t.estimate, t.compact_mode, budget) catch |e| {
        const why = if (e == error.OutOfMemory) "out of memory" else k.store.errmsg();
        k.noticeFor(s, "compaction failed: {s}", .{why});
        if (t.compact_only != null) return t.finish("error", why);
        t.res = .{};
        return t.startModel();
    };
    const replaced = t.estimate;
    if (t.compact_only != null) {
        k.noticeFor(s, "compacted (about {d} input tokens summarized)", .{replaced});
        return t.finish("compacted", "");
    }
    // Reclaim compaction request/response/summary buffers before building the next model step.
    _ = t.step_arena.reset(.{ .retain_with_limit = 1 << 20 });
    const a2 = t.step_arena.allocator();
    t.path = k.store.headPath(a2, s.sid) catch return t.finish("error", "session vanished");
    t.estimate = agent.estimateInput(k, a2, s, t.path);
    t.res = .{};
    t.startModel();
}

// ---- the model call ----------------------------------------------------------------

fn startModel(t: *Turn) void {
    const k = t.k;
    const a = t.step_arena.allocator();
    t.messages = agent.buildMessages(a, t.path) catch return t.finish("error", "out of memory");
    if (k.ext) |e| {
        if (e.vtable.transform_messages(e.ptr, t.scope.sid, t.messages, .init(t, transformed))) return;
    }
    t.sendModel();
}

/// before_model hooks settled: Result text is {"messages": [...]} when a
/// hook replaced them, "" when nothing changed; failures keep the original.
fn transformed(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    if (!r.ok) {
        k.noticeFor(t.scope, "before_model hook failed ({s}); using the unmodified context", .{util.firstLine(r.text, 200)});
    } else if (r.text.len > 0) {
        const a = t.step_arena.allocator();
        if (json.parseOrNull(a, r.text)) |v| if (json.get(v, "messages")) |m| {
            if (m == .array and m.array.items.len > 0) t.messages = m;
        };
    }
    t.sendModel();
}

fn sendModel(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    t.message_id = util.newId(a, k.io, "m_") catch "";
    const req: llm.Request = .{
        .system = agent.systemPrompt(k, a, s) catch return t.finish("error", "out of memory"),
        .messages = t.messages,
        .tools = agent.activeTools(k, a, s, t.path) catch return t.finish("error", "out of memory"),
        .max_tokens = t.max_tokens,
        .model = s.model,
        .effort = if (t.effort.len > 0) t.effort else s.effort,
        .fast = s.fast,
        .cache_key = s.cache_key,
        .agent = s.agent,
        .session_id = s.sid,
        .cancel = &s.cancel,
        .input_estimate = t.estimate,
    };
    llm.start(k, a, req, .{ .ctx = &t.stream_ctx, .on_text = StreamCtx.onText, .on_thinking = StreamCtx.onThinking }, &t.res, .init(t, modelDone));
}

fn usageOf(r: llm.Result) TurnResult {
    return .{ .tokens_in = r.tokens_in, .tokens_out = r.tokens_out, .cache_read = r.cache_read, .cost_usd = r.cost_usd };
}

fn modelDone(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const s = t.scope;
    const a = t.step_arena.allocator();
    const res = t.res;
    if (res.err.len > 0) {
        if (std.mem.eql(u8, res.err, "cancelled") or s.cancel.requested()) return t.finish("cancelled", "");
        // the provider counted more tokens than the window holds: make
        // room and send the step again (twice at most)
        if (res.overflow and t.overflows < 2) {
            t.overflows += 1;
            t.rejected_tokens = context.tokensOf(res.request_bytes);
            k.noticeFor(s, "the request did not fit the model's context window ({s}); compacting and retrying", .{util.firstLine(res.err, 200)});
            t.res = .{};
            return t.startCompaction(.condensed);
        }
        const err = if (res.overflow)
            std.fmt.allocPrint(t.keep.allocator(), "{s} (the conversation still does not fit after compacting: rewind, or start a new session)", .{res.err}) catch res.err
        else
            res.err;
        k.emitFor(s, .{ .kind = .@"error", .text = err, .is_error = true });
        return t.finish("error", err);
    }
    // Record the assistant turn verbatim (thinking blocks and signatures
    // included: they must be echoed back unchanged).
    agent.recordAssistant(k, a, s, res, t.message_id) catch |e| switch (e) {
        error.OutOfMemory => return t.finish("error", "out of memory"),
        else => return t.finish("error", k.store.errmsg()),
    };
    t.total.addUsage(usageOf(res));

    if (std.mem.eql(u8, res.stop_reason, "refusal")) {
        k.emitFor(s, .{ .kind = .notice, .text = "the model declined this request (stop_reason: refusal)" });
        return t.finish("refusal", "");
    }
    // the server paused a long turn: send it back to continue
    if (std.mem.eql(u8, res.stop_reason, "pause_turn")) return t.nextStep();

    const uses = agent.toolUses(a, agent.effectiveContent(a, res.content) catch res.content) catch return t.finish("error", "out of memory");
    const cut_off = std.mem.eql(u8, res.stop_reason, "max_tokens");
    if (cut_off) {
        t.cutoffs += 1;
        t.outputCut(res, uses.len > 0);
    } else t.cutoffs = 0;
    // after the step budget ran out, the report is the last step
    if (uses.len == 0) {
        if (t.wrap_up) return t.finish(t.wrap_reason, "");
        if (cut_off) {
            if (t.cutoffs >= max_cutoffs or t.step + 1 >= t.max_steps) return t.finish("max_tokens", "");
            t.flushNote();
            return t.nextStep();
        }
        if (std.mem.eql(u8, res.stop_reason, "end_turn") and !hasText(res.content) and !t.nudged_empty and t.step + 1 < t.max_steps) {
            // an empty answer is almost always a slip: ask once for more
            t.nudged_empty = true;
            k.noticeFor(s, "the model returned an empty response; asking it to continue", .{});
            t.addNote("Your last response was empty. Continue with the task, or give your final answer.");
            return t.nextStep();
        }
        if (std.mem.eql(u8, res.stop_reason, "end_turn") and hooks.any(k, .stop) and t.stop_continues < hooks.max_stop_continues and t.step + 1 < t.max_steps) {
            return t.stopHooks(res);
        }
        return t.finish(res.stop_reason, "");
    }

    // Run the calls in parallel, except that a call touching a file an
    // earlier write in the same response changes waits for it (see
    // Access); results are recorded in request order so the history is
    // deterministic regardless of completion order.
    t.slots = a.alloc(Slot, uses.len) catch return t.finish("error", "out of memory");
    for (uses, t.slots) |u, *slot| {
        const input = json.get(u, "input") orelse json.emptyObject();
        slot.* = .{ .t = t, .id = json.str(u, "id"), .name = json.str(u, "name"), .input = input };
        if (res.invalid_inputs.get(slot.id)) |raw| {
            slot.settle(std.fmt.allocPrint(a, "{{\"content\":\"INVALID_JSON: the tool input could not be parsed ({d} bytes received). Re-issue the call with valid JSON.\",\"is_error\":true}}", .{raw.len}) catch "");
            continue;
        }
        if (cut_off) {
            slot.settle("{\"content\":\"not executed: the response reached the output token limit before this tool call was complete. Re-issue it; split large content across several smaller calls.\",\"is_error\":true}");
            continue;
        }
        if (t.wrap_up) {
            slot.settle(if (std.mem.eql(u8, t.wrap_reason, "max_steps"))
                "{\"content\":\"not executed: the step budget is used up. Report now without tools.\",\"is_error\":true}"
            else
                "{\"content\":\"not executed: no more tool calls are allowed in this turn. Report now without tools.\",\"is_error\":true}");
            continue;
        }
        slot.access = t.accessOf(a, slot.name, input);
    }
    t.pumpTools();
}

/// A response ended at the output limit: raise the limit for the rest of
/// the turn (once, up to the model's own), and tell the model how to go
/// on. A response that only reasoned also gets a lower reasoning effort.
fn outputCut(t: *Turn, res: llm.Result, had_calls: bool) void {
    const k = t.k;
    const s = t.scope;
    const m = s.model;
    const before = llm.outputLimit(k, m, t.max_tokens);
    if (t.max_tokens == 0 and m.max_output > before) t.max_tokens = m.max_output;
    if (had_calls) {
        t.note = "Your previous response reached the output token limit in the middle of a tool call, so none of its tool calls ran. Re-issue them in smaller steps: split large file contents across several write or edit calls.";
    } else if (hasText(res.content)) {
        t.note = "Your previous response was cut off by the output token limit. Continue exactly where it stopped, without repeating what you already wrote.";
    } else {
        t.note = "Your previous response reached the output token limit while still reasoning, before any answer or tool call. Reason less and take one small, concrete step now.";
        const current = if (t.effort.len > 0) t.effort else if (s.effort.len > 0) s.effort else k.cfg.effort;
        if (m.reasoning) if (lowerEffort(current)) |e| {
            t.effort = e;
        };
    }
    k.noticeFor(s, "the response hit the output limit ({d} tokens){s}", .{
        before, if (t.cutoffs >= max_cutoffs) "; stopping" else "; asking the model to continue",
    });
}

/// One effort level below `e`, not below "low"; null when already there.
fn lowerEffort(e: []const u8) ?[]const u8 {
    const levels = config.effort_levels;
    for (levels, 0..) |l, i| if (std.mem.eql(u8, l, e)) return if (i > 2) levels[i - 1] else null;
    return null;
}

fn hasText(content: json.Value) bool {
    for (json.items(content)) |blk| {
        if (std.mem.eql(u8, json.str(blk, "type"), "text") and util.trimSpace(json.str(blk, "text")).len > 0) return true;
    }
    return false;
}

/// Records a note for the model as hook-style context (it reads it with
/// the next request, after any tool results).
fn addNote(t: *Turn, text: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(t.k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const framed = std.fmt.allocPrint(a, "<harness-note>\n{s}\n</harness-note>", .{text}) catch return;
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"source\":\"harness\"}}", .{json.fmtString(framed)}) catch return;
    _ = t.k.store.append(a, t.scope.sid, "context", payload, .{}) catch {};
}

fn flushNote(t: *Turn) void {
    if (t.note.len == 0) return;
    t.addNote(t.note);
    t.note = "";
}

/// stop hooks: `{continue: "..."}` sends the agent back to work with
/// that feedback (at most `hooks.max_stop_continues` times per turn).
fn stopHooks(t: *Turn, res: llm.Result) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    var last: std.ArrayList(u8) = .empty;
    for (res.contentItems()) |blk| {
        if (std.mem.eql(u8, json.str(blk, "type"), "text")) last.appendSlice(a, json.str(blk, "text")) catch {};
    }
    const payload = json.object(a, .{
        .event = "stop",
        .session_id = s.sid,
        .agent = s.agent,
        .stop_reason = res.stop_reason,
        .last_message = last.items,
        .stop_hook_active = t.stop_continues > 0,
    }) catch json.emptyObject();
    hooks.run(k, s, .stop, payload, "", .init(t, stopped));
}

fn stopped(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const v = json.parseOrNull(a, r.text) orelse json.emptyObject();
    const more = json.str(v, "continue");
    if (more.len == 0 or t.scope.cancel.requested()) return t.finish(if (t.scope.cancel.requested()) "cancelled" else "end_turn", "");
    t.stop_continues += 1;
    k.noticeFor(t.scope, "a stop hook asked the agent to continue", .{});
    const text = std.fmt.allocPrint(a, "<stop-hook-feedback>\n{s}\n</stop-hook-feedback>\nAddress this, then finish.", .{more}) catch return t.finish("end_turn", "");
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"source\":\"stop\"}}", .{json.fmtString(text)}) catch return t.finish("end_turn", "");
    _ = k.store.append(a, t.scope.sid, "context", payload, .{}) catch return t.finish("end_turn", "");
    t.nextStep();
}

/// What a call may read or change, for ordering the calls of one
/// response: a call that touches a file an earlier write changes waits for
/// that write. Everything else runs in parallel (two shells included).
const Access = struct {
    kind: Kind = .none,
    /// Canonical path (read, write).
    path: []const u8 = "",

    const Kind = enum {
        /// Nothing in the workspace (web, MCP, tool_search, plugins).
        none,
        /// One file, read.
        read,
        /// One file, written.
        write,
        /// Reads files across the workspace (grep, glob).
        scan,
        /// Can read or change anything (bash, codemode, sub-agents).
        shell,
    };

    fn conflicts(x: Access, y: Access) bool {
        if (x.kind == .write) return y.touches(x.path);
        if (y.kind == .write) return x.touches(y.path);
        return false;
    }

    /// May observe or change the file at `p`.
    fn touches(acc: Access, p: []const u8) bool {
        return switch (acc.kind) {
            .none => false,
            .read, .write => std.mem.eql(u8, acc.path, p),
            .scan, .shell => true,
        };
    }
};

fn accessOf(t: *Turn, a: Allocator, name: []const u8, input: json.Value) Access {
    const eql = std.mem.eql;
    const file = struct {
        fn path(tt: *Turn, aa: Allocator, in: json.Value) []const u8 {
            const p = json.str(in, "path");
            return gate.canonicalPath(aa, tt.k.io, tt.k.env, tt.scope.cwd, p) catch p;
        }
    }.path;
    if (eql(u8, name, "read")) return .{ .kind = .read, .path = file(t, a, input) };
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return .{ .kind = .write, .path = file(t, a, input) };
    if (eql(u8, name, "grep") or eql(u8, name, "glob")) return .{ .kind = .scan };
    if (eql(u8, name, "bash") or eql(u8, name, "codemode") or eql(u8, name, subagent.tool_name)) return .{ .kind = .shell };
    return .{};
}

/// Starts every call that waits on nothing unfinished; records the
/// results once all calls have settled.
fn pumpTools(t: *Turn) void {
    t.dispatching = true;
    var started = true;
    while (started) {
        started = false;
        for (t.slots, 0..) |*sl, i| {
            if (sl.state != .waiting or t.waitsOn(i)) continue;
            if (t.scope.cancel.requested()) {
                sl.settle("{\"content\":\"not executed: the turn was cancelled\",\"is_error\":true}");
                continue;
            }
            sl.state = .running;
            sl.ran = true;
            started = true;
            dispatch.start(t.k, .{ .scope = t.scope, .origin = .loop, .call_id = sl.id }, sl.name, sl.input, .init(sl, Slot.done));
        }
    }
    t.dispatching = false;
    for (t.slots) |sl| if (sl.state != .done) return;
    t.toolsDone();
}

fn waitsOn(t: *Turn, i: usize) bool {
    for (t.slots[0..i]) |e| {
        if (e.state != .done and Access.conflicts(e.access, t.slots[i].access)) return true;
    }
    return false;
}

/// How many times in a row the call `name(input)` has now failed this
/// turn (0 when it succeeded, which clears its count).
fn countFailure(t: *Turn, _: Allocator, name: []const u8, input: json.Value, failed: bool) u8 {
    var h = std.hash.Wyhash.init(0);
    h.update(name);
    h.update("\x00");
    const key = json.hashValue(input, h.final());
    if (!failed) {
        _ = t.failures.remove(key);
        return 0;
    }
    const gop = t.failures.getOrPut(t.k.gpa, key) catch return 0;
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* +|= 1;
    return gop.value_ptr.*;
}

fn toolsDone(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    var stuck: u8 = 0;
    for (t.slots) |sl| {
        const v = json.parseOrNull(a, sl.result) orelse json.emptyObject();
        const is_error = json.boolean(v, "is_error");
        var content = json.str(v, "content");
        if (sl.ran) {
            const n = t.countFailure(a, sl.name, sl.input, is_error);
            if (n >= repeat_warn) {
                content = std.fmt.allocPrint(a, "{s}\n\n[oi] This exact call (same tool, same input) has now failed {d} times this turn. Do not run it again unchanged: read the error, check your assumptions, and change approach.", .{ content, n }) catch content;
            }
            stuck = @max(stuck, n);
        }
        var payload: std.ArrayList(u8) = .empty;
        payload.print(a, "{{\"tool_use_id\":{f},\"name\":{f},\"content\":{f},\"is_error\":{}", .{
            json.fmtString(sl.id), json.fmtString(sl.name), json.fmtString(content), is_error,
        }) catch return t.finish("error", "out of memory");
        // sub-agent results carry the child session and its usage
        if (json.str(v, "child").len > 0) payload.print(a, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        if (json.get(v, "usage")) |u| payload.print(a, ",\"usage\":{f}", .{json.fmtValue(u)}) catch {};
        // images and attachments for the model; file snapshots for rewinding the workspace
        if (json.arr(v, "images").len > 0) payload.print(a, ",\"images\":{f}", .{json.fmtValue(json.get(v, "images").?)}) catch {};
        if (json.arr(v, "attachments").len > 0) payload.print(a, ",\"attachments\":{f}", .{json.fmtValue(json.get(v, "attachments").?)}) catch {};
        if (json.arr(v, "files").len > 0) payload.print(a, ",\"files\":{f}", .{json.fmtValue(json.get(v, "files").?)}) catch {};
        payload.append(a, '}') catch {};
        _ = k.store.append(a, s.sid, "tool_result", payload.items, .{ .tainted = true }) catch {};
    }
    t.flushNote();
    if (s.cancel.requested()) return t.finish("cancelled", "");
    if (t.wrap_up) return t.finish(t.wrap_reason, "");
    if (t.cutoffs >= max_cutoffs) return t.finish("max_tokens", "");
    if (stuck >= repeat_stop) {
        k.noticeFor(s, "the same tool call failed {d} times this turn; stopping", .{stuck});
        if (s.isRoot()) return t.finish("stuck", "the same tool call kept failing unchanged");
        // a sub-agent still reports what it found
        t.wrap_up = true;
        t.wrap_reason = "stuck";
        t.addNote("You are repeating a tool call that keeps failing. Do not call any more tools. Write your final report now: what you found, what you changed, what failed (with the error), and what is unfinished.");
    }
    t.nextStep();
}

fn nextStep(t: *Turn) void {
    t.step += 1;
    t.beginStep();
}

/// Adds a sub-agent's usage to this turn (the parent pays for its children).
pub fn addChildUsage(t: *Turn, r: TurnResult) void {
    t.total.addUsage(r);
}

fn finish(t: *Turn, stop_reason: []const u8, err: []const u8) void {
    const k = t.k;
    const s = t.scope;
    const ka = t.keep.allocator();
    var r = t.total;
    r.stop_reason = ka.dupe(u8, stop_reason) catch "error";
    r.err = ka.dupe(u8, err) catch "";
    r.steps = @min(t.step + 1, t.max_steps + @intFromBool(t.wrap_up));
    if (std.mem.eql(u8, stop_reason, "cancelled") and t.step == 0 and t.res.id.len == 0) r.steps = 0;
    t.result = r;
    t.done = true;
    s.turn = null;
    if (s.isRoot()) {
        k.emitFor(s, .{ .kind = .turn_end, .text = r.stop_reason, .is_error = r.err.len > 0, .tokens_in = r.tokens_in, .tokens_out = r.tokens_out, .cost_usd = r.cost_usd });
        hooks.notify(k, s, "turn_end", r.stop_reason);
    }
    const cont = t.on_done;
    // a background agent that finished during this turn's last model call
    // found the session busy and left its report waiting: deliver it once
    // the turn is over (copied: the scope and the turn may be gone by then)
    var sid_buf: [128]u8 = undefined;
    const sid: []const u8 = if (s.sid.len <= sid_buf.len) blk: {
        @memcpy(sid_buf[0..s.sid.len], s.sid);
        break :blk sid_buf[0..s.sid.len];
    } else "";
    // release before the continuation: it may destroy the turn
    s.release();
    t.scope = undefined;
    cont.run(k, .success(""));
    // after the continuation, so its idle state comes first and a prompt
    // it starts (held ones) picks the reports up at its first step instead
    if (sid.len > 0 and !k.cancelled()) subagent.deliverWaiting(k, sid);
}

const Slot = struct {
    t: *Turn,
    id: []const u8,
    name: []const u8,
    input: json.Value = .null,
    access: Access = .{},
    state: enum { waiting, running, done } = .waiting,
    /// The call was dispatched (not answered by the loop itself).
    ran: bool = false,
    result: []const u8 = "",

    /// Answers the call without running it.
    fn settle(sl: *Slot, result: []const u8) void {
        sl.result = result;
        sl.state = .done;
    }

    fn done(sl: *Slot, _: *Kernel, r: Kernel.Result) void {
        // continuations run on the main thread while no model call is in
        // flight for this turn: the step arena is free to use
        sl.result = sl.t.step_arena.allocator().dupe(u8, r.text) catch "";
        sl.state = .done;
        if (!sl.t.dispatching) sl.t.pumpTools();
    }
};

const StreamCtx = struct {
    t: *Turn,

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.t.k.emitFor(c.t.scope, .{ .kind = .text, .text = s, .message_id = c.t.message_id });
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.t.k.emitFor(c.t.scope, .{ .kind = .thinking, .text = s, .message_id = c.t.message_id });
    }
};

test "calls that touch a file an earlier write changes wait for it" {
    const w: Access = .{ .kind = .write, .path = "/w/a.txt" };
    // the same file
    try std.testing.expect(Access.conflicts(w, .{ .kind = .read, .path = "/w/a.txt" }));
    try std.testing.expect(Access.conflicts(w, .{ .kind = .write, .path = "/w/a.txt" }));
    // anything that may look at or change any file
    try std.testing.expect(Access.conflicts(w, .{ .kind = .scan }));
    try std.testing.expect(Access.conflicts(.{ .kind = .shell }, w));
    // other files and other tools run alongside
    try std.testing.expect(!Access.conflicts(w, .{ .kind = .write, .path = "/w/b.txt" }));
    try std.testing.expect(!Access.conflicts(w, .{ .kind = .none }));
    try std.testing.expect(!Access.conflicts(.{ .kind = .shell }, .{ .kind = .shell }));
    try std.testing.expect(!Access.conflicts(.{ .kind = .read, .path = "/w/a.txt" }, .{ .kind = .scan }));
}

test lowerEffort {
    try std.testing.expectEqualStrings("high", lowerEffort("xhigh").?);
    try std.testing.expectEqualStrings("low", lowerEffort("medium").?);
    try std.testing.expectEqual(@as(?[]const u8, null), lowerEffort("low"));
    try std.testing.expectEqual(@as(?[]const u8, null), lowerEffort("bogus"));
}

test stepWarnThreshold {
    try std.testing.expectEqual(@as(u32, 10), stepWarnThreshold(200));
    try std.testing.expectEqual(@as(u32, 10), stepWarnThreshold(50));
    try std.testing.expectEqual(@as(u32, 8), stepWarnThreshold(40));
    try std.testing.expectEqual(@as(u32, 2), stepWarnThreshold(10));
    try std.testing.expectEqual(@as(u32, 1), stepWarnThreshold(5));
    try std.testing.expectEqual(@as(u32, 1), stepWarnThreshold(2));
}
