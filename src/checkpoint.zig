//! Portable checkpoints: the whole session tree as one self-describing JSON
//! document. Credentials never enter the event log (tool output is redacted
//! at the gate), and export re-applies redaction to be safe, so a session
//! paused on a laptop can be resumed on a remote sandbox with its own
//! keychain. Also: the `oi log` tree view.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const secrets = @import("secrets.zig");
const dispatch = @import("dispatch.zig");
const media = @import("media.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Event = Store.Event;

pub const format = "oi-checkpoint";

pub const Error = error{ NoSession, NotACheckpoint, NoSessionId, SessionExists, Sqlite, OutOfMemory, NotFound };

/// The session tree as a checkpoint document (allocated in `a`):
/// `session` with its events, `children` (every sub-agent session below
/// it, parents first, each with its own events; a forked child's inherited
/// history is not repeated), and `blobs`: the file snapshots its write /
/// edit calls recorded (base64, by hash), so a rewind restores files on the
/// importing machine too. A snapshot that contains a tracked secret or a
/// well-known token is left out.
pub fn exportSession(k: *Kernel, a: Allocator, sid: []const u8) Error![]const u8 {
    const info = (try k.store.getSession(a, sid)) orelse return error.NoSession;
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    var hashes: std.StringArrayHashMapUnmanaged(void) = .empty;
    w.print("{{\"format\":\"{s}\",\"version\":3,\"session\":", .{format}) catch return error.OutOfMemory;
    try writeSession(k, a, w, info, &hashes);
    w.writeAll(",\"children\":[") catch return error.OutOfMemory;
    for (try k.store.descendants(a, info.id), 0..) |c, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll("\n{\"session\":") catch return error.OutOfMemory;
        try writeSession(k, a, w, c, &hashes);
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeAll("],\"blobs\":{") catch return error.OutOfMemory;
    var blob_scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer blob_scratch.deinit();
    var n: usize = 0;
    for (hashes.keys()) |h| {
        _ = blob_scratch.reset(.{ .retain_with_limit = 256 * 1024 });
        const ba = blob_scratch.allocator();
        const data = (try k.store.getBlob(ba, h)) orelse continue;
        const redacted = try secrets.redact(&k.secrets, ba, k.io, data);
        if (!std.mem.eql(u8, redacted, data)) continue;
        if (n > 0) w.writeByte(',') catch return error.OutOfMemory;
        n += 1;
        // Stream base64 in 3 KiB -> 4 KiB stack chunks (0 full-blob base64 heap alloc).
        w.print("\n{f}:\"", .{json.fmtString(h)}) catch return error.OutOfMemory;
        var off: usize = 0;
        var enc_buf: [4096]u8 = undefined;
        while (off < data.len) {
            const take = @min(data.len - off, 3072); // multiple of 3 bytes -> no intermediate padding
            const enc = std.base64.standard.Encoder.encode(&enc_buf, data[off..][0..take]);
            w.writeAll(enc) catch return error.OutOfMemory;
            off += take;
        }
        w.writeByte('"') catch return error.OutOfMemory;
    }
    w.writeAll("}}\n") catch return error.OutOfMemory;
    k.store.releaseMemory();
    return out.toOwnedSlice();
}

fn writeSession(k: *Kernel, a: Allocator, w: *Io.Writer, info: Store.SessionInfo, hashes: *std.StringArrayHashMapUnmanaged(void)) Error!void {
    var ev_scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer ev_scratch.deinit();
    const events = try k.store.allEvents(ev_scratch.allocator(), info.id);
    var per_ev: std.heap.ArenaAllocator = .init(k.gpa);
    defer per_ev.deinit();
    for (events) |ev| {
        if (std.mem.find(u8, ev.payload, "\"files\"") == null) continue;
        _ = per_ev.reset(.{ .retain_with_limit = 64 * 1024 });
        const v = json.parseBorrowedOrNull(per_ev.allocator(), ev.payload) orelse continue;
        for (json.arr(v, "files")) |f| inline for (.{ "before", "after" }) |key| {
            if (json.get(f, key)) |hv| if (json.asStr(hv)) |h| try hashes.put(a, try a.dupe(u8, h), {});
        };
    }
    w.print("{{\"id\":{f},\"cwd\":{f},\"head\":{f},\"title\":{f},\"created_ns\":{d},\"parent_session\":{f},\"spawn_event\":{f},\"agent\":{f}}},\"events\":[", .{
        json.fmtString(info.id),             json.fmtString(info.cwd),         json.fmtString(info.head),  json.fmtString(info.title), info.created_ns,
        json.fmtString(info.parent_session), json.fmtString(info.spawn_event), json.fmtString(info.agent),
    }) catch return error.OutOfMemory;
    for (events, 0..) |ev, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        _ = per_ev.reset(.{ .retain_with_limit = 64 * 1024 });
        const pa = per_ev.allocator();
        var payload = try secrets.redact(&k.secrets, pa, k.io, ev.payload);
        // Only re-validate JSON when redaction actually modified the payload.
        if (payload.ptr != ev.payload.ptr and json.parseBorrowedOrNull(pa, payload) == null) payload = "{}";
        w.print("\n{{\"id\":{f},\"parent_id\":{f},\"ts_ns\":{d},\"kind\":{f},\"plugin_id\":{f},\"tokens_in\":{d},\"tokens_out\":{d},\"tainted\":{},\"payload\":{s}}}", .{
            json.fmtString(ev.id), json.fmtString(ev.parent_id), ev.ts_ns,   json.fmtString(ev.kind), json.fmtString(ev.plugin_id),
            ev.tokens_in,          ev.tokens_out,                ev.tainted, payload,
        }) catch return error.OutOfMemory;
    }
    w.writeAll("\n]") catch return error.OutOfMemory;
}

/// Imports a checkpoint; returns the session id. The session keeps its id
/// so that exporting again from the new host round-trips.
pub fn importSession(k: *Kernel, a: Allocator, data: []const u8, cwd_override: []const u8) Error![]const u8 {
    var parse_arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer parse_arena.deinit();
    const pa = parse_arena.allocator();
    const v = json.parseBorrowedOrNull(pa, data) orelse return error.NotACheckpoint;
    if (!std.mem.eql(u8, json.str(v, "format"), format)) return error.NotACheckpoint;
    const s = json.get(v, "session") orelse return error.NoSessionId;
    const sid_in = json.str(s, "id");
    if (sid_in.len == 0) return error.NoSessionId;
    if (try k.store.getSessionHead(pa, sid_in)) |existing| {
        if (std.mem.eql(u8, existing.id, sid_in)) return error.SessionExists;
    }
    const sid = try a.dupe(u8, sid_in);
    const cwd = if (cwd_override.len > 0) cwd_override else json.str(s, "cwd");

    // Batch all blob + session + event writes into a single SQLite transaction.
    try k.store.db.exec("BEGIN IMMEDIATE");
    errdefer k.store.db.exec("ROLLBACK") catch {};

    var item_scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer item_scratch.deinit();

    // version 3: file snapshots; content-addressed, so verified on the way in
    if (json.get(v, "blobs")) |blobs| if (blobs == .object) {
        var it = blobs.object.iterator();
        while (it.next()) |e| {
            _ = item_scratch.reset(.{ .retain_with_limit = 256 * 1024 });
            const b64 = json.asStr(e.value_ptr.*) orelse continue;
            const d = std.base64.standard.Decoder;
            const len = d.calcSizeForSlice(b64) catch continue;
            const raw = try item_scratch.allocator().alloc(u8, len);
            d.decode(raw, b64) catch continue;
            if (!std.mem.eql(u8, &Store.hashOf(raw), e.key_ptr.*)) continue;
            _ = try k.store.putBlob(raw);
        }
    };
    // version 1 kept events beside the session; version 2 and 3 inside it
    try importOne(k, &item_scratch, s, json.get(v, "events") orelse json.get(s, "events") orelse .null, cwd, "");
    for (json.arr(v, "children")) |c| {
        const cs = json.get(c, "session") orelse continue;
        if (try k.store.getSessionHead(pa, json.str(cs, "id"))) |existing| {
            if (std.mem.eql(u8, existing.id, json.str(cs, "id"))) continue;
        }
        // a sub-agent's worktree does not exist here: it runs in the session's cwd
        const ccwd = if (cwd_override.len > 0) cwd_override else json.str(cs, "cwd");
        try importOne(k, &item_scratch, cs, json.get(c, "events") orelse json.get(cs, "events") orelse .null, ccwd, json.str(cs, "parent_session"));
    }
    try k.store.db.exec("COMMIT");
    k.store.releaseMemory();
    return sid;
}

fn importOne(k: *Kernel, scratch: *std.heap.ArenaAllocator, s: json.Value, events: json.Value, cwd: []const u8, parent: []const u8) Error!void {
    const sid = json.str(s, "id");
    _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
    _ = try k.store.createSession(scratch.allocator(), cwd, .{
        .id = sid,
        .parent_session = parent,
        .spawn_event = json.str(s, "spawn_event"),
        .agent = json.str(s, "agent"),
        .title = json.str(s, "title"),
        // a fork's head may be an event of its parent (imported first)
        .head = json.str(s, "head"),
    });
    for (json.items(events)) |e| {
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        try k.store.insertRaw(.{
            .id = json.str(e, "id"),
            .parent_id = json.str(e, "parent_id"),
            .session_id = sid,
            .ts_ns = json.int(e, "ts_ns"),
            .kind = json.str(e, "kind"),
            .plugin_id = json.str(e, "plugin_id"),
            .tokens_in = json.int(e, "tokens_in"),
            .tokens_out = json.int(e, "tokens_out"),
            .tainted = json.boolean(e, "tainted"),
            .payload = try json.stringify(scratch.allocator(), json.get(e, "payload") orelse .null),
        });
    }
}

// ---- tree rendering ---------------------------------------------------------------

/// A one-line description of an event for `oi log`.
pub fn eventSummary(a: Allocator, ev: Event, max: usize) []const u8 {
    const v = json.parseOrNull(a, ev.payload) orelse return util.firstLine(ev.payload, max);
    const eql = std.mem.eql;
    const k = ev.kind;
    if (eql(u8, k, "user") or eql(u8, k, "steer")) return util.firstLine(json.str(v, "text"), max);
    if (eql(u8, k, "assistant")) {
        var b: std.ArrayList(u8) = .empty;
        for (json.arr(v, "content")) |blk| {
            const t = json.str(blk, "type");
            if (eql(u8, t, "text")) {
                const text = util.trimSpace(json.str(blk, "text"));
                if (text.len > 0 and b.items.len == 0) b.appendSlice(a, util.firstLine(text, max)) catch {};
            } else if (eql(u8, t, "tool_use")) {
                const name = json.str(blk, "name");
                const prev = dispatch.preview(a, name, json.get(blk, "input") orelse .null);
                b.print(a, " [{s} {s}]", .{ name, util.firstLine(prev, 40) }) catch {};
            }
        }
        return util.firstLine(b.items, max);
    }
    if (eql(u8, k, "tool_result")) {
        return std.fmt.allocPrint(a, "{s}{s} → {s}", .{
            json.str(v, "name"), if (json.boolean(v, "is_error")) " (error)" else "", util.firstLine(gate.stripTaint(json.str(v, "content")), max -| 20),
        }) catch "";
    }
    if (eql(u8, k, "compaction")) return std.fmt.allocPrint(a, "summary of {d} tokens", .{json.int(v, "replaced_tokens")}) catch "";
    if (eql(u8, k, "inner_tool_call")) return std.fmt.allocPrint(a, "{s} via {s}", .{ json.str(v, "name"), json.str(v, "origin") }) catch "";
    if (eql(u8, k, "plugin_load") or eql(u8, k, "plugin_unload")) return json.str(v, "name");
    if (eql(u8, k, "agent_spawn")) return std.fmt.allocPrint(a, "{s}{s} · {s} → {s}", .{
        json.str(v, "agent"), if (json.boolean(v, "background")) " (background)" else "", util.firstLine(json.str(v, "description"), 50), json.str(v, "child"),
    }) catch "";
    if (eql(u8, k, "agent_report")) return std.fmt.allocPrint(a, "{s} {s} ({s}): {s}", .{
        json.str(v, "agent"), json.str(v, "agent_id"), json.str(v, "status"), util.firstLine(json.str(v, "report"), max -| 50),
    }) catch "";
    return util.firstLine(ev.payload, max);
}

/// The last `max` activity lines of a session, oldest first, each at most
/// `width` columns (for live views of a session that is still running).
/// Bookkeeping events (spawns, reports, tool activation) are skipped.
pub fn tailLines(a: Allocator, store: *Store, sid: []const u8, max: usize, width: usize) Error![]const []const u8 {
    const eql = std.mem.eql;
    var lines: std.ArrayList([]const u8) = .empty;
    for (try store.allEvents(a, sid)) |ev| {
        const k = ev.kind;
        if (!eql(u8, k, "user") and !eql(u8, k, "steer") and !eql(u8, k, "assistant") and
            !eql(u8, k, "tool_result") and !eql(u8, k, "compaction")) continue;
        const line = util.trimSpace(eventSummary(a, ev, width));
        if (line.len == 0) continue;
        try lines.append(a, line);
    }
    const items = lines.items;
    return if (items.len > max) items[items.len - max ..] else items;
}

/// The random suffix of an event id: unique enough to type, accepted by `oi rewind`.
pub fn shortId(id: []const u8) []const u8 {
    return id[id.len -| 8..];
}

/// Writes the session's event tree: ● on the head path, ◉ the head, ○ elsewhere.
pub fn renderTree(k: *Kernel, a: Allocator, sid: []const u8, w: *Io.Writer) (Error || Io.Writer.Error)!void {
    return renderStoreTree(&k.store, a, sid, w);
}

/// `renderTree` on any store connection (the HTTP daemon reads on its own).
pub fn renderStoreTree(store: *Store, a: Allocator, sid: []const u8, w: *Io.Writer) (Error || Io.Writer.Error)!void {
    const info = (try store.getSession(a, sid)) orelse return error.NoSession;
    const events = try store.allEvents(a, info.id);
    var children: std.array_hash_map.String(std.ArrayList(usize)) = .empty;
    var roots: std.ArrayList(usize) = .empty;
    var own: std.array_hash_map.String(void) = .empty;
    for (events) |ev| try own.put(a, ev.id, {});
    for (events, 0..) |ev, i| {
        // a forked sub-agent's first event hangs off its parent's tree
        if (ev.parent_id.len == 0 or !own.contains(ev.parent_id)) {
            try roots.append(a, i);
        } else {
            const gop = try children.getOrPut(a, ev.parent_id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, i);
        }
    }
    var on_head: std.array_hash_map.String(void) = .empty;
    for (try store.path(a, info.head)) |ev| try on_head.put(a, ev.id, {});

    try w.print("session {s}  {s}\n", .{ info.id, info.title });
    const Walker = struct {
        a: Allocator,
        w: *Io.Writer,
        events: []const Event,
        children: *const std.array_hash_map.String(std.ArrayList(usize)),
        on_head: *const std.array_hash_map.String(void),
        head: []const u8,

        fn walk(self: @This(), idx: usize, depth: usize) Io.Writer.Error!void {
            var cur = idx;
            while (true) {
                const ev = self.events[cur];
                const marker = if (std.mem.eql(u8, ev.id, self.head)) "◉" else if (self.on_head.contains(ev.id)) "●" else "○";
                try self.w.splatBytesAll("  ", depth);
                try self.w.print("{s} {s} {s: <11} {s}\n", .{ marker, shortId(ev.id), ev.kind, eventSummary(self.a, ev, 90) });
                const kids = self.children.get(ev.id) orelse return;
                if (kids.items.len == 1) {
                    cur = kids.items[0];
                    continue;
                }
                for (kids.items) |kid| try self.walk(kid, depth + 1);
                return;
            }
        }
    };
    const walker: Walker = .{ .a = a, .w = w, .events = events, .children = &children, .on_head = &on_head, .head = info.head };
    for (roots.items) |r| try walker.walk(r, 0);
    const kids = try store.children(a, info.id);
    if (kids.len > 0) {
        try w.writeAll("sub-agents (oi log <id>):\n");
        for (kids) |c| try w.print("  {s}  {s: <10} {d: >3} events  {s}\n", .{ c.id, c.agent, c.n_events, util.firstLine(c.title, 60) });
    }
}
