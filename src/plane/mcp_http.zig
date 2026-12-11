//! One HTTP exchange with a deadline, for remote MCP servers and their
//! OAuth endpoints. Blocking: callers run it on a worker job (or in a CLI
//! command). A 2xx `text/event-stream` body is fed event by event to the
//! caller, which can stop reading once it has what it waited for; any
//! other body is read into memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const sse = @import("../sse.zig");
const transport = @import("../transport.zig");
const Kernel = @import("../Kernel.zig");
const version = @import("build_options").version;

pub const Header = http.Header;

/// Receives the `data` of each server-sent event. Returns true to stop
/// reading the stream.
pub const Events = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, data: []const u8) bool,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8) bool) Events {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, data: []const u8) bool {
                return f(@as(P, @ptrCast(@alignCast(ctx))), data);
            }
        }.call };
    }
};

pub const Request = struct {
    method: http.Method = .POST,
    url: []const u8,
    headers: []const Header = &.{},
    /// null sends no body.
    body: ?[]const u8 = null,
    content_type: []const u8 = "application/json",
    accept: []const u8 = "application/json",
    timeout_ms: i64 = 30_000,
    /// Consumer of a 2xx event-stream body; without one the stream is read
    /// into `Reply.body`.
    events: ?Events = null,
    max_body: usize = 16 << 20,
    /// Copy every response header to `Reply.headers`.
    keep_headers: bool = false,
};

/// Everything is allocated in the caller's arena.
pub const Reply = struct {
    status: u16 = 0,
    content_type: []const u8 = "",
    session_id: []const u8 = "",
    www_authenticate: []const u8 = "",
    location: []const u8 = "",
    /// Every response header, when `Request.keep_headers` is set.
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// The body was an event stream, given to `Request.events`.
    stream: bool = false,
    /// Transport failure (DNS, TLS, reset, timeout, ...).
    net_err: []const u8 = "",

    pub fn ok(r: Reply) bool {
        return r.net_err.len == 0 and r.status >= 200 and r.status < 300;
    }

    pub fn isJson(r: Reply) bool {
        return std.ascii.startsWithIgnoreCase(r.content_type, "application/json") or
            (std.ascii.startsWithIgnoreCase(r.content_type, "application/") and std.ascii.indexOfIgnoreCase(r.content_type, "+json") != null);
    }

    /// "HTTP 500: first line of the body" or the transport error.
    pub fn describe(r: Reply, a: Allocator) []const u8 {
        if (r.net_err.len > 0) return r.net_err;
        const body = std.mem.trim(u8, r.body, " \t\r\n");
        const line = body[0 .. std.mem.findScalar(u8, body, '\n') orelse body.len];
        return std.fmt.allocPrint(a, "HTTP {d}{s}{s}", .{ r.status, if (line.len > 0) ": " else "", line[0..@min(line.len, 300)] }) catch "HTTP error";
    }
};

/// Runs one exchange, giving up after `req.timeout_ms` (`<= 0` = no timeout,
/// for long-lived streams such as `subscriptions/listen`).
pub fn fetch(k: *Kernel, a: Allocator, req: Request) Reply {
    if (req.timeout_ms <= 0) return exchange(k, a, req);
    const io = k.io;
    const U = union(enum) { http: Reply, timer: Io.Cancelable!void };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.http, exchange, .{ k, a, req }) catch return exchange(k, a, req);
    sel.concurrent(.timer, Io.sleep, .{ io, Io.Duration.fromMilliseconds(req.timeout_ms), .awake }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return .{ .net_err = "cancelled" };
    };
    sel.cancelDiscard();
    return switch (first) {
        .http => |r| r,
        .timer => .{ .net_err = std.fmt.allocPrint(a, "timed out after {d}s", .{@divTrunc(req.timeout_ms + 999, 1000)}) catch "timed out" },
    };
}

fn exchange(k: *Kernel, a: Allocator, req: Request) Reply {
    var out: Reply = .{};
    exchangeInner(k, a, req, &out) catch |e| {
        if (out.net_err.len == 0) out.net_err = switch (e) {
            error.Canceled => "cancelled",
            else => std.fmt.allocPrint(a, "network error: {s}", .{@errorName(e)}) catch "network error",
        };
    };
    return out;
}

fn exchangeInner(k: *Kernel, a: Allocator, req: Request, out: *Reply) !void {
    const uri = std.Uri.parse(req.url) catch {
        out.net_err = try std.fmt.allocPrint(a, "invalid URL {s}", .{req.url});
        return;
    };
    var extra: std.ArrayList(Header) = .empty;
    var authorization: http.Client.Request.Headers.Value = .default;
    try extra.append(a, .{ .name = "accept", .value = req.accept });
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else try extra.append(a, h);
    }
    const ua = try std.fmt.allocPrint(a, "oi/{s}", .{version});
    var r = try transport.openRequest(&k.http, k.env, req.method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{
            .content_type = if (req.body != null) .{ .override = req.content_type } else .omit,
            .authorization = authorization,
            .user_agent = .{ .override = ua },
        },
        .extra_headers = extra.items,
    });
    var close_conn = true;
    defer {
        if (close_conn) if (r.connection) |conn| {
            conn.closing = true;
        };
        r.deinit();
    }
    if (req.body) |body| {
        r.transfer_encoding = .{ .content_length = body.len };
        var bw = try r.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try r.connection.?.flush();
    } else try r.sendBodiless();

    var response = try r.receiveHead(&.{});
    out.status = @backingInt(response.head.status);
    // head strings die once the body is read
    out.content_type = try a.dupe(u8, response.head.content_type orelse "");
    var kept: std.ArrayList(Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (req.keep_headers) try kept.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
        if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
            out.session_id = try a.dupe(u8, std.mem.trim(u8, h.value, " \t"));
        } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
            out.www_authenticate = try a.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "location")) {
            out.location = try a.dupe(u8, h.value);
        }
    }
    out.headers = kept.items;
    if (req.method == .HEAD or out.status == 204 or out.status == 304) {
        close_conn = false;
        return;
    }

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try k.gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try k.gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) k.gpa.free(decompress_buf);
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const body_r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    const success = out.status >= 200 and out.status < 300;
    const streaming = success and req.events != null and std.ascii.startsWithIgnoreCase(out.content_type, "text/event-stream");
    var stream: StreamState = .{ .events = req.events orelse undefined };
    var parser: ?sse.Parser = if (streaming) .init(k.gpa, .init(&stream, StreamState.onEvent)) else null;
    defer if (parser) |*p| p.deinit();
    var raw: std.ArrayList(u8) = .empty;
    out.stream = streaming;
    while (!stream.stop) {
        if (body_r.bufferedLen() == 0) {
            body_r.fillMore() catch |e| switch (e) {
                error.EndOfStream => break,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
        }
        const chunk = body_r.buffered();
        if (streaming) {
            try parser.?.feed(chunk);
        } else if (raw.items.len + chunk.len <= req.max_body) {
            try raw.appendSlice(a, chunk);
        } else {
            out.net_err = "response body too large";
            return;
        }
        body_r.tossBuffered();
    }
    if (streaming and !stream.stop) try parser.?.finish();
    if (!stream.stop) close_conn = false;
    out.body = raw.items;
}

const StreamState = struct {
    events: Events,
    stop: bool = false,

    fn onEvent(st: *StreamState, _: []const u8, data: []const u8) void {
        if (st.stop) return;
        if (st.events.func(st.events.ctx, data)) st.stop = true;
    }
};

// ---- form and URL helpers ---------------------------------------------------------

/// application/x-www-form-urlencoded / query-string encoding of one value.
pub fn formEscape(w: *std.ArrayList(u8), a: Allocator, s: []const u8) Allocator.Error!void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try w.append(a, c);
        } else {
            try w.print(a, "%{X:0>2}", .{c});
        }
    }
}

/// Builds "k1=v1&k2=v2" from pairs, skipping empty values.
pub fn form(a: Allocator, pairs: []const [2][]const u8) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (pairs) |p| {
        if (p[1].len == 0) continue;
        if (b.items.len > 0) try b.append(a, '&');
        try formEscape(&b, a, p[0]);
        try b.append(a, '=');
        try formEscape(&b, a, p[1]);
    }
    return b.items;
}

/// Decodes one %-encoded query value ('+' is a space).
pub fn formUnescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try b.append(a, ' ');
        } else if (c == '%' and i + 2 < s.len) {
            const v = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch {
                try b.append(a, c);
                continue;
            };
            try b.append(a, v);
            i += 2;
        } else try b.append(a, c);
    }
    return b.items;
}

/// The value of `key` in a query string ("" when absent), decoded.
pub fn queryValue(a: Allocator, query: []const u8, key: []const u8) Allocator.Error![]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], key)) return formUnescape(a, kv[eq + 1 ..]);
    }
    return "";
}

test form {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try form(a, &.{ .{ "a", "x y/z" }, .{ "skip", "" }, .{ "b", "ü&=" } });
    try std.testing.expectEqualStrings("a=x%20y%2Fz&b=%C3%BC%26%3D", f);
    try std.testing.expectEqualStrings("x y/z", try queryValue(a, f, "a"));
    try std.testing.expectEqualStrings("ü&=", try queryValue(a, f, "b"));
    try std.testing.expectEqualStrings("a b", try queryValue(a, "q=a+b", "q"));
    try std.testing.expectEqualStrings("", try queryValue(a, "q=1", "x"));
}
