//! Incremental Server-Sent Events parser (WHATWG event-stream subset):
//! `event:` and `data:` fields, multi-line data, CRLF tolerance, comments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Handler = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, event: []const u8, data: []const u8) void,
    /// Optional callback invoked after a full network chunk is parsed (e.g. to
    /// flush coalesced token deltas with zero added latency).
    flush_fn: ?*const fn (ctx: *anyopaque) void = null,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8, []const u8) void) Handler {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, event: []const u8, data: []const u8) void {
                f(@as(P, @ptrCast(@alignCast(ctx))), event, data);
            }
        }.call };
    }

    pub fn initWithFlush(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8, []const u8) void, comptime fl: fn (@TypeOf(ptr)) void) Handler {
        const P = @TypeOf(ptr);
        return .{
            .ctx = @ptrCast(ptr),
            .func = struct {
                fn call(ctx: *anyopaque, event: []const u8, data: []const u8) void {
                    f(@as(P, @ptrCast(@alignCast(ctx))), event, data);
                }
            }.call,
            .flush_fn = struct {
                fn call(ctx: *anyopaque) void {
                    fl(@as(P, @ptrCast(@alignCast(ctx))));
                }
            }.call,
        };
    }

    pub fn flush(h: Handler) void {
        if (h.flush_fn) |fl| fl(h.ctx);
    }
};

pub const Parser = struct {
    gpa: Allocator,
    handler: Handler,
    line: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    n_data: usize = 0,

    pub fn init(gpa: Allocator, handler: Handler) Parser {
        return .{ .gpa = gpa, .handler = handler };
    }

    pub fn deinit(p: *Parser) void {
        p.line.deinit(p.gpa);
        p.event.deinit(p.gpa);
        p.data.deinit(p.gpa);
    }

    pub fn feed(p: *Parser, chunk: []const u8) Allocator.Error!void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |i| {
            if (p.line.items.len == 0) {
                const line = std.mem.trimEnd(u8, rest[0..i], "\r");
                rest = rest[i + 1 ..];
                try p.processLine(line);
            } else {
                try p.line.appendSlice(p.gpa, rest[0..i]);
                rest = rest[i + 1 ..];
                const line = std.mem.trimEnd(u8, p.line.items, "\r");
                try p.processLine(line);
                p.line.clearRetainingCapacity();
            }
        }
        if (rest.len > 0) try p.line.appendSlice(p.gpa, rest);
    }

    /// Flushes a trailing event that was not terminated by a blank line.
    pub fn finish(p: *Parser) Allocator.Error!void {
        if (p.line.items.len > 0) {
            try p.processLine(p.line.items);
            p.line.clearRetainingCapacity();
        }
        try p.processLine("");
    }

    fn processLine(p: *Parser, line: []const u8) Allocator.Error!void {
        if (line.len == 0) {
            if (p.n_data > 0) {
                const ev = if (p.event.items.len > 0) p.event.items else "message";
                p.handler.func(p.handler.ctx, ev, p.data.items);
            }
            p.event.clearRetainingCapacity();
            p.data.clearRetainingCapacity();
            p.n_data = 0;
            return;
        }
        if (line[0] == ':') return;
        var field = line;
        var value: []const u8 = "";
        if (std.mem.findScalar(u8, line, ':')) |i| {
            field = line[0..i];
            value = line[i + 1 ..];
            if (std.mem.startsWith(u8, value, " ")) value = value[1..];
        }
        if (std.mem.eql(u8, field, "event")) {
            p.event.clearRetainingCapacity();
            try p.event.appendSlice(p.gpa, value);
        } else if (std.mem.eql(u8, field, "data")) {
            if (p.n_data > 0) try p.data.append(p.gpa, '\n');
            try p.data.appendSlice(p.gpa, value);
            p.n_data += 1;
        }
    }
};

test Parser {
    const Collect = struct {
        buf: std.ArrayList(u8) = .empty,
        fn on(self: *@This(), event: []const u8, data: []const u8) void {
            self.buf.print(std.testing.allocator, "[{s}|{s}]", .{ event, data }) catch {};
        }
    };
    var c: Collect = .{};
    defer c.buf.deinit(std.testing.allocator);
    var p: Parser = .init(std.testing.allocator, .init(&c, Collect.on));
    defer p.deinit();
    try p.feed("event: a\r\ndata: 1\ndata: 2\n\n: comment\nda");
    try p.feed("ta: x\n\ndata: tail");
    try p.finish();
    try std.testing.expectEqualStrings("[a|1\n2][message|x][message|tail]", c.buf.items);
}
