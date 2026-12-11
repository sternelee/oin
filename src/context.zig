//! The context budget. Before each model call the loop asks how large the
//! request will be (`anchored`, `messagesTokens`) and whether that crosses
//! the compaction point (`limit`), which follows the model's context window
//! as well as the configured cap. A compaction keeps the most recent events
//! verbatim (`chooseCut`), carries the user's own messages and the files the
//! agent touched forward (`collectCarry`), and, when the history no longer
//! fits a request of its own, summarizes a condensed transcript of it
//! instead (`transcript`).
//!
//! Estimates are anchored on the provider's own count: the last model call's
//! reported input plus its output, then about four bytes per token for
//! whatever was appended since, and a flat size per image.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const llm = @import("llm.zig");
const catalog = @import("catalog.zig");
const Kernel = @import("Kernel.zig");
const Event = @import("Store.zig").Event;

const eql = std.mem.eql;

/// What one image costs in context (providers bill roughly 1.2-1.6k tokens
/// for a typical screenshot; its base64 size says nothing about it).
pub const image_tokens: i64 = 1600;
/// Recent context a compaction keeps verbatim, at most.
pub const keep_tokens: i64 = 20_000;
/// The summary's own output budget (sized for reasoning models with always-on thinking).
pub const summary_max_tokens: u32 = 32_000;
/// User messages carried verbatim across compactions: the newest ones,
/// each cut to `user_message_bytes`.
pub const max_user_messages = 8;
pub const user_message_bytes = 4000;
/// Files listed after a summary (the most recently touched).
pub const max_files = 60;

pub fn tokensOf(n_bytes: usize) i64 {
    return @intCast((n_bytes + 3) / 4);
}

// ---- estimating ----------------------------------------------------------------

/// Tokens of one canonical content block.
pub fn blockTokens(a: Allocator, blk: json.Value) i64 {
    const t = json.str(blk, "type");
    if (eql(u8, t, "text")) return tokensOf(json.str(blk, "text").len);
    if (eql(u8, t, "image") or eql(u8, t, "document") or eql(u8, t, "audio")) return image_tokens;
    if (eql(u8, t, "thinking")) return tokensOf(json.str(blk, "thinking").len);
    if (eql(u8, t, "tool_use")) {
        const input = json.get(blk, "input") orelse json.Value.null;
        return 8 + tokensOf(json.str(blk, "name").len + json.encodedLen(input));
    }
    if (eql(u8, t, "tool_result")) {
        const media_n: i64 = @intCast(json.arr(blk, "images").len + json.arr(blk, "attachments").len);
        return 8 + contentTokens(a, json.get(blk, "content") orelse .null) + media_n * image_tokens;
    }
    // redacted thinking, server tool blocks, citations: their serialized size
    return tokensOf(json.encodedLen(blk));
}

fn contentTokens(a: Allocator, v: json.Value) i64 {
    return switch (v) {
        .string => |s| tokensOf(s.len),
        .array => |list| blk: {
            var n: i64 = 0;
            for (list.items) |b| n += blockTokens(a, b);
            break :blk n;
        },
        else => 0,
    };
}

/// Tokens of a canonical message list.
pub fn messagesTokens(a: Allocator, msgs: json.Value) i64 {
    var n: i64 = 0;
    for (json.items(msgs)) |m| {
        n += 4;
        if (json.get(m, "content")) |c| n += contentTokens(a, c);
        // tool additions carry their whole schema
        n += @as(i64, @intCast(json.arr(m, "_tool_additions").len)) * 200;
    }
    return n;
}

/// What an event adds to the next request.
pub fn eventTokens(a: Allocator, ev: Event) i64 {
    const k = ev.kind;
    const v = json.parseOrNull(a, ev.payload) orelse return tokensOf(ev.payload.len);
    if (eql(u8, k, "user") or eql(u8, k, "steer") or eql(u8, k, "context")) {
        var n: i64 = 4 + tokensOf(json.str(v, "text").len);
        for (json.arr(v, "blocks")) |b| n += blockTokens(a, b);
        return n;
    }
    if (eql(u8, k, "assistant")) return 4 + contentTokens(a, json.get(v, "content") orelse .null);
    if (eql(u8, k, "tool_result")) {
        const media_n: i64 = @intCast(json.arr(v, "images").len + json.arr(v, "attachments").len);
        return 8 + tokensOf(json.str(v, "content").len) + media_n * image_tokens;
    }
    if (eql(u8, k, "agent_report")) return 40 + tokensOf(json.str(v, "report").len + json.str(v, "footer").len);
    if (eql(u8, k, "tools_activated")) return @as(i64, @intCast(json.arr(v, "names").len)) * 200;
    return 0;
}

/// The next request's input size from the provider's last count: that
/// call's input and output plus what was appended since. Null when no model
/// call since the last compaction reported a count.
pub fn anchored(a: Allocator, path: []const Event) ?i64 {
    var tail: i64 = 0;
    var i = path.len;
    while (i > 0) {
        i -= 1;
        const ev = path[i];
        if (eql(u8, ev.kind, "compaction")) return null;
        if (eql(u8, ev.kind, "assistant") and ev.tokens_in > 0) return ev.tokens_in + ev.tokens_out + tail;
        tail += eventTokens(a, ev);
    }
    return null;
}

/// The input size at which the conversation is compacted: the configured
/// cap, or less when the model's window is smaller. The window must also
/// hold the response, and estimates can run short, so the point sits at
/// 85% of what remains after reserving output.
pub fn limit(k: *const Kernel, m: catalog.Model) i64 {
    var n = k.cfg.compact_threshold;
    if (m.context_window > 0) {
        const window: i64 = m.context_window;
        const out: i64 = llm.outputLimit(k, m, 0);
        // at least 8k for output, but never more than a quarter of a small window
        const reserve = @min(@max(out, 8192), @divTrunc(window, 4));
        n = @min(n, @divTrunc((window - reserve) * 85, 100));
    }
    return @max(n, 1);
}

/// True when a request of `tokens` input plus `output` fits the window
/// (always, when the window is unknown).
pub fn fits(m: catalog.Model, tokens: i64, output: i64) bool {
    return m.context_window == 0 or tokens + output <= m.context_window;
}

// ---- what a compaction keeps ------------------------------------------------------

/// The current context on a path: the latest compaction (if any) and the
/// first event replayed after its summary.
pub const Visible = struct {
    /// Index of the latest compaction event.
    compaction: ?usize = null,
    /// Index of the first event replayed verbatim.
    start: usize = 0,
};

pub fn visible(path: []const Event, a: Allocator) Visible {
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (!eql(u8, path[i].kind, "compaction")) continue;
        const v = json.parseOrNull(a, path[i].payload) orelse json.emptyObject();
        const keep = json.str(v, "keep_from");
        var start = i + 1;
        if (keep.len > 0) {
            for (path[0..i], 0..) |ev, j| if (eql(u8, ev.id, keep)) {
                start = j;
                break;
            };
        }
        return .{ .compaction = i, .start = start };
    }
    return .{};
}

/// Events a kept range may start at: each begins a message, so no tool
/// result is separated from the call it answers.
fn isBoundary(ev: Event) bool {
    const k = ev.kind;
    return eql(u8, k, "user") or eql(u8, k, "assistant") or eql(u8, k, "steer") or eql(u8, k, "context") or eql(u8, k, "agent_report");
}

/// The least a compaction keeps: the last model turn and what followed it
/// (the results it waits on), or with no model turn yet the last user
/// message. `path.len` when there is neither.
pub fn minimalCut(path: []const Event, start: usize) usize {
    var i = path.len;
    while (i > start) {
        i -= 1;
        if (eql(u8, path[i].kind, "assistant")) return i;
    }
    i = path.len;
    while (i > start) {
        i -= 1;
        if (eql(u8, path[i].kind, "user")) return i;
    }
    return path.len;
}

/// Index of the first event a compaction keeps verbatim: from the minimal
/// cut, extended back over whole messages while the kept events fit
/// `budget` tokens, never before `start`.
pub fn chooseCut(a: Allocator, path: []const Event, start: usize, budget: i64) usize {
    var cut = minimalCut(path, start);
    if (cut >= path.len) return cut;
    var acc: i64 = 0;
    var i = path.len;
    while (i > start) {
        i -= 1;
        acc += eventTokens(a, path[i]);
        if (acc > budget) break;
        if (i < cut and isBoundary(path[i])) cut = i;
    }
    return cut;
}

/// How much a compaction keeps verbatim: a slice of the compaction point,
/// and never more than a quarter of the context it replaces.
pub fn keepBudget(lim: i64, estimate: i64) i64 {
    return @max(0, @min(keep_tokens, @min(@divTrunc(lim, 8), @divTrunc(estimate, 4))));
}

// ---- what a compaction carries forward ---------------------------------------------

pub const Carry = struct {
    /// The user's messages, verbatim (cut when very long), oldest first.
    user_messages: std.ArrayList([]const u8) = .empty,
    /// Files read and files changed, least recently touched first.
    read: std.ArrayList([]const u8) = .empty,
    modified: std.ArrayList([]const u8) = .empty,
};

/// Appends `p`, moving an earlier copy to the end.
fn touch(a: Allocator, list: *std.ArrayList([]const u8), p: []const u8) Allocator.Error!void {
    if (p.len == 0) return;
    for (list.items, 0..) |x, i| if (eql(u8, x, p)) {
        _ = list.orderedRemove(i);
        break;
    };
    try list.append(a, p);
}

fn shownPath(cwd: []const u8, p: []const u8) []const u8 {
    return if (std.fs.path.isAbsolute(p)) gate.relToCwd(cwd, p) else p;
}

/// What a compaction carries forward from the events it summarizes,
/// merged after what the previous compaction (`prev`, its payload) carried.
pub fn collectCarry(a: Allocator, prev: ?json.Value, events: []const Event, cwd: []const u8) Allocator.Error!Carry {
    var c: Carry = .{};
    if (prev) |p| {
        for (json.arr(p, "user_messages")) |m| if (json.asStr(m)) |s| try c.user_messages.append(a, s);
        const files = json.get(p, "files") orelse json.Value.null;
        for (json.arr(files, "read")) |f| if (json.asStr(f)) |s| try touch(a, &c.read, s);
        for (json.arr(files, "modified")) |f| if (json.asStr(f)) |s| try touch(a, &c.modified, s);
    }
    for (events) |ev| {
        const k = ev.kind;
        if (eql(u8, k, "user")) {
            const v = json.parseOrNull(a, ev.payload) orelse continue;
            var text = util.trimSpace(json.str(v, "text"));
            if (text.len == 0) {
                if (json.arr(v, "blocks").len == 0) continue;
                text = "[attachments only]";
            }
            if (text.len > user_message_bytes) {
                text = try std.fmt.allocPrint(a, "{s}\n[… {d} more bytes cut]", .{ util.cutUtf8(text, user_message_bytes), text.len - util.cutUtf8(text, user_message_bytes).len });
            }
            try c.user_messages.append(a, text);
        } else if (eql(u8, k, "assistant")) {
            const v = json.parseOrNull(a, ev.payload) orelse continue;
            for (json.arr(v, "content")) |blk| {
                if (!eql(u8, json.str(blk, "type"), "tool_use")) continue;
                const name = json.str(blk, "name");
                const p = shownPath(cwd, json.str(json.get(blk, "input") orelse .null, "path"));
                if (eql(u8, name, "read")) {
                    try touch(a, &c.read, p);
                } else if (eql(u8, name, "write") or eql(u8, name, "edit")) {
                    try touch(a, &c.modified, p);
                }
            }
        } else if (eql(u8, k, "tool_result") or eql(u8, k, "inner_tool_call")) {
            // writes made from Codemode or a plugin show up here only
            const v = json.parseOrNull(a, ev.payload) orelse continue;
            for (json.arr(v, "files")) |f| {
                const rel = json.str(f, "rel");
                try touch(a, &c.modified, if (rel.len > 0) rel else shownPath(cwd, json.str(f, "path")));
            }
        }
    }
    // a file that was changed is listed as changed only
    var i: usize = 0;
    while (i < c.read.items.len) {
        const r = c.read.items[i];
        const changed = for (c.modified.items) |m| {
            if (eql(u8, m, r)) break true;
        } else false;
        if (changed) _ = c.read.orderedRemove(i) else i += 1;
    }
    keepLast(&c.user_messages, max_user_messages);
    keepLast(&c.read, max_files);
    keepLast(&c.modified, max_files);
    return c;
}

fn keepLast(list: *std.ArrayList([]const u8), n: usize) void {
    if (list.items.len <= n) return;
    const drop = list.items.len - n;
    std.mem.copyForwards([]const u8, list.items[0..n], list.items[drop..]);
    list.shrinkRetainingCapacity(n);
}

/// The message a compaction's summary is replayed as.
pub fn renderSummary(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "<conversation-summary>\nThe earlier part of this conversation was compacted. Summary:\n{s}\n</conversation-summary>", .{util.trimSpace(json.str(v, "summary"))});
    const msgs = json.arr(v, "user_messages");
    if (msgs.len > 0) {
        try b.appendSlice(a, "\n\n<earlier-user-messages>\nThe user's messages from the compacted part, verbatim, oldest first:");
        for (msgs) |m| if (json.asStr(m)) |s| try b.print(a, "\n<message>\n{s}\n</message>", .{s});
        try b.appendSlice(a, "\n</earlier-user-messages>");
    }
    const files = json.get(v, "files") orelse json.Value.null;
    inline for (.{ .{ "modified", "files-modified", "Files changed so far" }, .{ "read", "files-read", "Files read" } }) |f| {
        const list = json.arr(files, f[0]);
        if (list.len > 0) {
            try b.print(a, "\n\n<{s}>\n{s}:", .{ f[1], f[2] });
            for (list) |p| if (json.asStr(p)) |s| try b.print(a, "\n{s}", .{s});
            try b.print(a, "\n</{s}>", .{f[1]});
        }
    }
    return b.items;
}

// ---- condensed transcript ----------------------------------------------------------

fn clip(a: Allocator, s: []const u8, max: usize) Allocator.Error![]const u8 {
    return util.truncateMiddle(a, util.trimSpace(s), max);
}

/// One event of a condensed transcript ("" when it has nothing to show).
fn entry(a: Allocator, ev: Event) Allocator.Error![]const u8 {
    const k = ev.kind;
    const v = json.parseOrNull(a, ev.payload) orelse return "";
    if (eql(u8, k, "user")) {
        const n_blocks = json.arr(v, "blocks").len;
        return std.fmt.allocPrint(a, "[user]{s}\n{s}", .{ if (n_blocks > 0) " (with attachments)" else "", try clip(a, json.str(v, "text"), 6000) });
    }
    if (eql(u8, k, "steer")) return std.fmt.allocPrint(a, "[user, while the agent worked]\n{s}", .{try clip(a, json.str(v, "text"), 3000)});
    if (eql(u8, k, "context")) return std.fmt.allocPrint(a, "[context]\n{s}", .{try clip(a, json.str(v, "text"), 2000)});
    if (eql(u8, k, "assistant")) {
        if (eql(u8, json.str(v, "stop_reason"), "refusal")) return "";
        var b: std.ArrayList(u8) = .empty;
        for (json.arr(v, "content")) |blk| {
            const t = json.str(blk, "type");
            if (eql(u8, t, "text")) {
                const text = util.trimSpace(json.str(blk, "text"));
                if (text.len > 0) try b.print(a, "{s}[assistant]\n{s}", .{ if (b.items.len > 0) "\n" else "", try clip(a, text, 4000) });
            } else if (eql(u8, t, "tool_use")) {
                const input = try json.stringify(a, json.get(blk, "input") orelse .null);
                try b.print(a, "{s}[tool call {s}] {s}", .{ if (b.items.len > 0) "\n" else "", json.str(blk, "name"), try clip(a, input, 600) });
            }
        }
        return b.items;
    }
    if (eql(u8, k, "tool_result")) {
        const name = json.str(v, "name");
        const body = try clip(a, try gate.stripTaintAlloc(a, json.str(v, "content")), 1500);
        return std.fmt.allocPrint(a, "[tool result {s}{s}]\n{s}", .{ name, if (json.boolean(v, "is_error")) ", error" else "", try gate.taintWrap(a, name, body) });
    }
    if (eql(u8, k, "agent_report")) {
        const agent = json.str(v, "agent");
        const body = try clip(a, json.str(v, "report"), 2000);
        return std.fmt.allocPrint(a, "[report from sub-agent {s}]\n{s}", .{ agent, try gate.taintWrap(a, try std.fmt.allocPrint(a, "agent:{s}", .{agent}), body) });
    }
    return "";
}

/// A plain-text transcript of `events` for summarizing a history too large
/// to resend: long messages and tool output are cut, reasoning is left
/// out, and when the whole would exceed `budget` tokens the oldest entries
/// are dropped (the earlier summary is always kept).
pub fn transcript(a: Allocator, prev_summary: []const u8, events: []const Event, budget: i64) Allocator.Error![]const u8 {
    const summary = if (prev_summary.len > 0) try clip(a, prev_summary, 40_000) else "";
    var room = budget - tokensOf(summary.len) - 64;
    var kept: std.ArrayList([]const u8) = .empty;
    var omitted: usize = 0;
    var idx = events.len;
    while (idx > 0) {
        idx -= 1;
        const ev = events[idx];
        // Quick skip for event kinds `entry()` always ignores.
        if (!eql(u8, ev.kind, "user") and !eql(u8, ev.kind, "steer") and !eql(u8, ev.kind, "context") and
            !eql(u8, ev.kind, "assistant") and !eql(u8, ev.kind, "tool_result") and !eql(u8, ev.kind, "agent_report")) continue;
        const e = try entry(a, ev);
        if (e.len == 0) continue;
        const n = tokensOf(e.len) + 1;
        if (n > room) {
            omitted += 1;
            // Count remaining non-empty entries without formatting full payloads? No:
            // keep exact omitted count by continuing if we want exact count, or stop formatting.
            // Most turns have modest event counts; break & count remaining matching kinds conservatively:
            break;
        }
        room -= n;
        try kept.append(a, e);
    }
    while (idx > 0) {
        idx -= 1;
        const ev = events[idx];
        if (eql(u8, ev.kind, "user") or eql(u8, ev.kind, "steer") or eql(u8, ev.kind, "context") or
            eql(u8, ev.kind, "assistant") or eql(u8, ev.kind, "tool_result") or eql(u8, ev.kind, "agent_report"))
        {
            omitted += 1;
        }
    }
    std.mem.reverse([]const u8, kept.items);
    var b: std.ArrayList(u8) = .empty;
    if (summary.len > 0) try b.print(a, "<earlier-summary>\n{s}\n</earlier-summary>\n\n", .{summary});
    if (omitted > 0) try b.print(a, "[… {d} earlier entries omitted to fit …]\n\n", .{omitted});
    for (kept.items) |e| try b.print(a, "{s}\n\n", .{e});
    return b.items;
}

// ---- tests ----------------------------------------------------------------------

test "anchored estimate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big: [4000]u8 = @splat('x');
    const path = [_]Event{
        .{ .id = "e1", .session_id = "s", .kind = "user", .payload = "{\"text\":\"hi\"}" },
        .{ .id = "e2", .session_id = "s", .kind = "assistant", .tokens_in = 1000, .tokens_out = 50, .payload = "{\"content\":[]}" },
        .{ .id = "e3", .session_id = "s", .kind = "tool_result", .payload = try std.fmt.allocPrint(a, "{{\"tool_use_id\":\"t\",\"content\":\"{s}\",\"images\":[{{}}]}}", .{&big}) },
    };
    try std.testing.expectEqual(@as(?i64, 1000 + 50 + 8 + 1000 + image_tokens), anchored(a, &path));
    // nothing reported since the last compaction: no anchor
    const p2 = [_]Event{ path[0], path[1], .{ .id = "c", .session_id = "s", .kind = "compaction", .payload = "{}" } };
    try std.testing.expectEqual(@as(?i64, null), anchored(a, &p2));
}

test chooseCut {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const y: [1600]u8 = @splat('y');
    const r400 = try std.fmt.allocPrint(a, "{{\"content\":\"{s}\"}}", .{&y});
    const path = [_]Event{
        .{ .id = "u1", .session_id = "s", .kind = "user", .payload = "{\"text\":\"first\"}" },
        .{ .id = "a1", .session_id = "s", .kind = "assistant", .payload = "{\"content\":[]}" },
        .{ .id = "r1", .session_id = "s", .kind = "tool_result", .payload = r400 },
        .{ .id = "a2", .session_id = "s", .kind = "assistant", .payload = "{\"content\":[]}" },
        .{ .id = "r2", .session_id = "s", .kind = "tool_result", .payload = r400 },
    };
    // a tight budget keeps the last call and its result
    try std.testing.expectEqual(@as(usize, 3), chooseCut(a, &path, 0, 10));
    // room for one more round: never cut at a tool result
    try std.testing.expectEqual(@as(usize, 1), chooseCut(a, &path, 0, 826));
    // never before the current context's start
    try std.testing.expectEqual(@as(usize, 3), chooseCut(a, &path, 3, 100_000));
    // no model turn yet: the user message stays
    try std.testing.expectEqual(@as(usize, 0), minimalCut(path[0..1], 0));
}

test collectCarry {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prev = try json.parse(a, "{\"user_messages\":[\"older ask\"],\"files\":{\"read\":[\"a.txt\",\"b.txt\"],\"modified\":[]}}");
    const events = [_]Event{
        .{ .id = "u", .session_id = "s", .kind = "user", .payload = "{\"text\":\"fix the bug\"}" },
        .{ .id = "x", .session_id = "s", .kind = "assistant", .payload = "{\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"edit\",\"input\":{\"path\":\"/w/b.txt\"}},{\"type\":\"tool_use\",\"id\":\"t2\",\"name\":\"read\",\"input\":{\"path\":\"c.txt\"}}]}" },
        .{ .id = "i", .session_id = "s", .kind = "inner_tool_call", .payload = "{\"files\":[{\"path\":\"/w/d.txt\",\"rel\":\"d.txt\"}]}" },
    };
    const c = try collectCarry(a, prev, &events, "/w");
    try std.testing.expectEqual(@as(usize, 2), c.user_messages.items.len);
    try std.testing.expectEqualStrings("fix the bug", c.user_messages.items[1]);
    // b.txt was changed: listed once, as changed
    try std.testing.expectEqual(@as(usize, 2), c.read.items.len);
    try std.testing.expectEqualStrings("a.txt", c.read.items[0]);
    try std.testing.expectEqualStrings("c.txt", c.read.items[1]);
    try std.testing.expectEqual(@as(usize, 2), c.modified.items.len);
    try std.testing.expectEqualStrings("b.txt", c.modified.items[0]);
}

test transcript {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var events: [40]Event = undefined;
    const z: [400]u8 = @splat('z');
    for (&events, 0..) |*e, i| e.* = .{ .id = "e", .session_id = "s", .kind = "user", .payload = try std.fmt.allocPrint(a, "{{\"text\":\"message {d} {s}\"}}", .{ i, &z }) };
    const t = try transcript(a, "EARLIER", &events, 2000);
    try std.testing.expect(std.mem.startsWith(u8, t, "<earlier-summary>\nEARLIER"));
    try std.testing.expect(std.mem.find(u8, t, "earlier entries omitted") != null);
    try std.testing.expect(std.mem.find(u8, t, "message 39") != null);
    try std.testing.expect(std.mem.find(u8, t, "message 0 ") == null);
    try std.testing.expect(tokensOf(t.len) <= 2100);
}
