//! HTTP for the model APIs, over `std.http.Client` (TLS included, no libcurl).
//!
//! `post` sends one request and feeds a 2xx response through the SSE parser.
//! It blocks, so callers run it as a job off the main thread; cancelling the
//! job's future interrupts the read (`error.Canceled`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const json = @import("json.zig");
const util = @import("util.zig");
const sse = @import("sse.zig");
const Kernel = @import("Kernel.zig");
const Cancel = @import("Scope.zig").Cancel;
const version = @import("build_options").version;

pub const Header = http.Header;

const user_agent = "oi/" ++ version;

pub const default_fetch_timeout_ms: u32 = 30_000;
pub const default_connect_timeout_ms: u32 = 30_000;
pub const default_stream_idle_timeout_ms: u32 = 120_000;

/// Timeout settings for streamed `post` requests. Zero disables a phase.
pub const StreamTimeouts = struct {
    /// Max time to establish the TCP/TLS connection (0 = none).
    connect_ms: u32 = default_connect_timeout_ms,
    /// Max silent interval while waiting for headers or between stream chunks (0 = none).
    idle_ms: u32 = default_stream_idle_timeout_ms,
};

// ---- client configuration (proxies, NO_PROXY, custom CAs) ---------------------

/// Configures an `std.http.Client` from `env`:
/// - `http_proxy` / `HTTP_PROXY` / `all_proxy` / `ALL_PROXY`
/// - `https_proxy` / `HTTPS_PROXY` / `all_proxy` / `ALL_PROXY`
/// - `SSL_CERT_FILE` and `SSL_CERT_DIR` (layered over system roots)
///
/// Proxy allocations live in `arena` (which must outlive `c.deinit()`).
/// Custom CA allocations use `c.allocator` and are freed by `c.deinit()`.
/// Invalid or missing proxy URLs and CA paths are ignored rather than failing startup.
pub fn configureClient(c: *http.Client, arena: Allocator, env: *const std.process.Environ.Map) void {
    if (c.http_proxy == null) {
        c.http_proxy = parseProxyFromEnv(arena, env, &.{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" });
    }
    if (c.https_proxy == null) {
        c.https_proxy = parseProxyFromEnv(arena, env, &.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" });
    }
    loadCustomCaBundle(c, env);
}

fn parseProxyFromEnv(arena: Allocator, env: *const std.process.Environ.Map, names: []const []const u8) ?*http.Client.Proxy {
    const raw = firstEnv(env, names) orelse return null;
    var url_buf: [1024]u8 = undefined;
    const uri = if (std.mem.find(u8, raw, "://") != null)
        (std.Uri.parse(raw) catch return null)
    else blk: {
        const prefixed = std.fmt.bufPrint(&url_buf, "http://{s}", .{raw}) catch return null;
        break :blk std.Uri.parse(prefixed) catch return null;
    };
    const protocol = http.Client.Protocol.fromUri(uri) orelse return null;
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const raw_host = Io.net.HostName.fromUri(uri, &host_buf) catch return null;

    const authorization: ?[]const u8 = if (uri.user != null or uri.password != null) blk: {
        const auth_len = http.Client.basic_authorization.valueLengthFromUri(uri);
        if (auth_len > http.Client.basic_authorization.max_value_len) return null;
        const buf = arena.alloc(u8, auth_len) catch return null;
        break :blk http.Client.basic_authorization.value(uri, buf);
    } else null;

    const host_bytes = arena.dupe(u8, raw_host.bytes) catch return null;
    const proxy = arena.create(http.Client.Proxy) catch return null;
    proxy.* = .{
        .protocol = protocol,
        .host = .{ .bytes = host_bytes },
        .authorization = authorization,
        .port = uriPort(uri, protocol),
        .supports_connect = true,
    };
    return proxy;
}

fn loadCustomCaBundle(c: *http.Client, env: *const std.process.Environ.Map) void {
    if (http.Client.disable_tls) return;
    const cert_file = util.trimSpace(util.getenv(env, "SSL_CERT_FILE"));
    const cert_dir = util.trimSpace(util.getenv(env, "SSL_CERT_DIR"));
    if (cert_file.len == 0 and cert_dir.len == 0) return;

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(c.allocator);
    const now = Io.Clock.real.now(c.io);

    // Keep default system roots when present so a single internal CA in
    // SSL_CERT_FILE doesn't break public endpoints; ignore failure in minimal
    // containers that only provide SSL_CERT_FILE.
    bundle.rescan(c.allocator, c.io, now) catch {};

    const cwd = Io.Dir.cwd();
    if (cert_file.len > 0) {
        bundle.addCertsFromFilePath(c.allocator, c.io, now, cwd, cert_file) catch {};
    }
    if (cert_dir.len > 0) {
        var dirs = std.mem.splitScalar(u8, cert_dir, Io.Dir.path.delimiter);
        while (dirs.next()) |raw_dir| {
            const dir_path = util.trimSpace(raw_dir);
            if (dir_path.len == 0) continue;
            var dir = cwd.openDir(c.io, dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(c.io);
            var it = dir.iterate();
            while (it.next(c.io) catch null) |entry| {
                switch (entry.kind) {
                    .file, .sym_link => {},
                    else => continue,
                }
                bundle.addCertsFromFilePath(c.allocator, c.io, now, dir, entry.name) catch {};
            }
        }
    }

    if (bundle.map.count() > 0) {
        bundle.bytes.shrinkAndFree(c.allocator, bundle.bytes.items.len);
        c.ca_bundle_lock.lockUncancelable(c.io);
        defer c.ca_bundle_lock.unlock(c.io);
        c.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &c.ca_bundle, &bundle);
    }
}

fn firstEnv(env: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        const v = util.trimSpace(env.get(name) orelse continue);
        if (v.len > 0) return v;
    }
    return null;
}

fn uriPort(uri: std.Uri, protocol: http.Client.Protocol) u16 {
    return uri.port orelse switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
}

/// True when `uri` matches `no_proxy` / `NO_PROXY` in `env`.
pub fn shouldBypassProxy(env: *const std.process.Environ.Map, uri: std.Uri) bool {
    const no_proxy = firstEnv(env, &.{ "no_proxy", "NO_PROXY" }) orelse return false;
    const protocol = http.Client.Protocol.fromUri(uri) orelse return false;
    const host_comp = uri.host orelse return false;
    const raw_host = switch (host_comp) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
    return matchesNoProxy(no_proxy, raw_host, uriPort(uri, protocol));
}

/// Evaluates a comma-separated `NO_PROXY` list against `host` and `port`.
/// Supports `*`, domain suffixes (`example.com`, `.example.com`, `*.example.com`),
/// exact hostnames/IPs, optional `:port`, and IPv4/IPv6 CIDRs (`10.0.0.0/8`, `fd00::/8`).
pub fn matchesNoProxy(no_proxy: []const u8, host_in: []const u8, port: u16) bool {
    const host = stripTrailingDot(stripBrackets(util.trimSpace(host_in)));
    if (host.len == 0) return false;
    const target_ip = Io.net.IpAddress.parse(host, 0) catch null;

    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |raw_entry| {
        const entry = util.trimSpace(raw_entry);
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;

        // CIDR entry: e.g. 10.0.0.0/8 or fd00::/8
        if (std.mem.findScalar(u8, entry, '/')) |slash| {
            const ip_str = stripBrackets(entry[0..slash]);
            const prefix = std.fmt.parseInt(u8, entry[slash + 1 ..], 10) catch continue;
            const net_ip = Io.net.IpAddress.parse(ip_str, 0) catch continue;
            if (target_ip) |tip| {
                if (ipMatchesCidr(tip, net_ip, prefix)) return true;
            }
            continue;
        }

        // Optional :port suffix (careful with bare IPv6 literals like "::1").
        var entry_host = entry;
        var entry_port: ?u16 = null;
        if (entry[0] == '[') {
            const rb = std.mem.findScalar(u8, entry, ']') orelse continue;
            entry_host = entry[1..rb];
            if (rb + 1 < entry.len) {
                if (entry[rb + 1] != ':') continue;
                entry_port = std.fmt.parseInt(u16, entry[rb + 2 ..], 10) catch continue;
            }
        } else if (std.mem.findScalar(u8, entry, ':')) |first_colon| {
            if (std.mem.findScalarPos(u8, entry, first_colon + 1, ':') == null) {
                entry_host = entry[0..first_colon];
                entry_port = std.fmt.parseInt(u16, entry[first_colon + 1 ..], 10) catch continue;
            }
        }

        if (entry_port) |ep| if (ep != port) continue;
        entry_host = stripTrailingDot(entry_host);
        if (entry_host.len == 0) continue;

        if (target_ip) |tip| {
            if (Io.net.IpAddress.parse(entry_host, 0)) |eip| {
                if (ipAddrEql(tip, eip)) return true;
                continue;
            } else |_| {}
        }

        var pattern = entry_host;
        if (std.mem.startsWith(u8, pattern, "*.")) {
            pattern = pattern[2..];
        } else if (pattern[0] == '.') {
            pattern = pattern[1..];
        }
        if (pattern.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(host, pattern)) return true;
        if (host.len > pattern.len and host[host.len - pattern.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - pattern.len ..], pattern))
        {
            return true;
        }
    }
    return false;
}

fn stripBrackets(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') return s[1 .. s.len - 1];
    return s;
}

fn stripTrailingDot(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, ".");
}

fn ipAddrEql(a: Io.net.IpAddress, b: Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |a4| switch (b) {
            .ip4 => |b4| std.mem.eql(u8, &a4.bytes, &b4.bytes),
            .ip6 => false,
        },
        .ip6 => |a6| switch (b) {
            .ip4 => false,
            .ip6 => |b6| std.mem.eql(u8, &a6.bytes, &b6.bytes),
        },
    };
}

fn ipMatchesCidr(ip: Io.net.IpAddress, net: Io.net.IpAddress, prefix_len: u8) bool {
    return switch (ip) {
        .ip4 => |a4| switch (net) {
            .ip4 => |n4| {
                if (prefix_len > 32) return false;
                if (prefix_len == 0) return true;
                const a = std.mem.readInt(u32, &a4.bytes, .big);
                const b = std.mem.readInt(u32, &n4.bytes, .big);
                const shift: u5 = @intCast(32 - prefix_len);
                return (a >> shift) == (b >> shift);
            },
            .ip6 => false,
        },
        .ip6 => |a6| switch (net) {
            .ip4 => false,
            .ip6 => |n6| {
                if (prefix_len > 128) return false;
                if (prefix_len == 0) return true;
                const a = std.mem.readInt(u128, &a6.bytes, .big);
                const b = std.mem.readInt(u128, &n6.bytes, .big);
                const shift: u7 = @intCast(128 - prefix_len);
                return (a >> shift) == (b >> shift);
            },
        },
    };
}

fn ensureCaBundle(c: *http.Client) http.Client.RequestError!void {
    if (http.Client.disable_tls) unreachable;
    const io = c.io;
    {
        try c.ca_bundle_lock.lockShared(io);
        defer c.ca_bundle_lock.unlockShared(io);
        if (c.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(c.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(c.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try c.ca_bundle_lock.lock(io);
    defer c.ca_bundle_lock.unlock(io);
    if (c.now == null) {
        c.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &c.ca_bundle, &bundle);
    }
}

/// Opens an HTTP request on `c`, bypassing configured proxies when `uri`
/// matches `no_proxy` / `NO_PROXY` in `env`.
pub fn openRequest(
    c: *http.Client,
    env: *const std.process.Environ.Map,
    method: http.Method,
    uri: std.Uri,
    options_in: http.Client.RequestOptions,
) http.Client.RequestError!http.Client.Request {
    var options = options_in;
    if (options.connection == null) {
        const protocol = http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;
        const has_proxy = switch (protocol) {
            .plain => c.http_proxy != null,
            .tls => c.https_proxy != null,
        };
        if (has_proxy and shouldBypassProxy(env, uri)) {
            if (protocol == .tls) try ensureCaBundle(c);
            var host_buf: [Io.net.HostName.max_len]u8 = undefined;
            const host_name = Io.net.HostName.fromUri(uri, &host_buf) catch |err| switch (err) {
                error.UriMissingHost => |e| return e,
                error.NameTooLong, error.InvalidHostName => return error.InvalidHostName,
            };
            const conn = try c.connectTcp(host_name, uriPort(uri, protocol), protocol);
            errdefer {
                conn.closing = true;
                c.connection_pool.release(conn, c.io);
            }
            options.connection = conn;
            return c.request(method, uri, options);
        }
    }
    return c.request(method, uri, options);
}

/// The outcome of one streamed request.
pub const Stream = struct {
    status: u16 = 0,
    /// Body of a non-2xx response.
    err_body: []const u8 = "",
    /// Transport failure (DNS, TLS, reset, ...).
    net_err: []const u8 = "",
    cancelled: bool = false,
    /// How long a non-2xx response asked the client to wait before trying
    /// again (Retry-After / retry-after-ms), 0 when it did not say.
    retry_after_ms: i64 = 0,

    /// Retry policy shared by all wire APIs (only before any output streamed).
    pub fn retryable(s: Stream) bool {
        if (s.cancelled) return false;
        if (s.net_err.len > 0) return true;
        return switch (s.status) {
            408, 409, 425, 429, 500, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    pub fn ok(s: Stream) bool {
        return !s.cancelled and s.net_err.len == 0 and s.status >= 200 and s.status < 300;
    }

    /// Best-effort human message from a provider error body:
    /// {"error":{"message"}} (Anthropic/OpenAI), [{"error":{...}}] (Gemini), {"message"}.
    pub fn errorMessage(s: Stream, a: Allocator) Allocator.Error![]const u8 {
        if (s.cancelled) return "cancelled";
        if (s.net_err.len > 0) return s.net_err;
        const raw = s.err_body;
        var msg = raw;
        if (json.parseOrNull(a, raw)) |parsed| {
            var v = parsed;
            if (v == .array and v.array.items.len > 0) v = v.array.items[0];
            if (json.get(v, "error")) |e| {
                msg = if (json.asStr(e)) |es| es else json.strOr(e, "message", raw);
            } else if (json.str(v, "message").len > 0) {
                msg = json.str(v, "message");
            }
        }
        return std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ s.status, util.firstLine(util.trimSpace(msg), 400) });
    }
};

/// A wait in milliseconds from a `retry-after-ms` header (OpenAI) or a
/// `retry-after` header in seconds; 0 for anything else (including the
/// HTTP-date form, which no model API sends).
pub fn retryAfterMs(name: []const u8, value: []const u8) i64 {
    const v = util.trimSpace(value);
    if (std.ascii.eqlIgnoreCase(name, "retry-after-ms")) {
        const f = std.fmt.parseFloat(f64, v) catch return 0;
        return if (f > 0 and f < 1e9) @intFromFloat(@ceil(f)) else 0;
    }
    if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
        const f = std.fmt.parseFloat(f64, v) catch return 0;
        return if (f > 0 and f < 1e6) @intFromFloat(@ceil(f * 1000)) else 0;
    }
    return 0;
}

test retryAfterMs {
    try std.testing.expectEqual(@as(i64, 3000), retryAfterMs("Retry-After", " 3 "));
    try std.testing.expectEqual(@as(i64, 250), retryAfterMs("retry-after-ms", "250"));
    try std.testing.expectEqual(@as(i64, 0), retryAfterMs("retry-after", "Wed, 21 Oct 2015 07:28:00 GMT"));
    try std.testing.expectEqual(@as(i64, 0), retryAfterMs("x-other", "3"));
}

/// The kernel's shared HTTP client (created on first use; thread-safe for
/// one request per thread).
pub fn client(k: *Kernel) *http.Client {
    return &k.http;
}

const WatchOutcome = enum { timed_out, cancelled };

const Activity = struct {
    /// Monotonic ms of last network progress (connect / head / chunk).
    last_ms: std.atomic.Value(i64),
    /// True while still establishing the TCP/TLS connection.
    connecting: std.atomic.Value(bool) = .init(true),

    fn init(io: Io) Activity {
        return .{ .last_ms = .init(util.monoMs(io)) };
    }

    fn touch(act: *Activity, io: Io) void {
        act.last_ms.store(util.monoMs(io), .release);
    }

    fn connected(act: *Activity, io: Io) void {
        act.last_ms.store(util.monoMs(io), .release);
        act.connecting.store(false, .release);
    }
};

fn watchDeadline(io: Io, timeout_ms: u64, cancel: ?*const Cancel) Io.Cancelable!WatchOutcome {
    if (timeout_ms == 0) {
        const c = cancel orelse unreachable;
        while (!c.requested()) {
            try Io.sleep(io, Io.Duration.fromMilliseconds(50), .awake);
        }
        return .cancelled;
    }
    const deadline_ms = util.monoMs(io) + @as(i64, @intCast(timeout_ms));
    while (true) {
        if (cancel) |c| if (c.requested()) return .cancelled;
        const rem = deadline_ms - util.monoMs(io);
        if (rem <= 0) return .timed_out;
        const step = if (cancel != null) @min(rem, 50) else rem;
        try Io.sleep(io, Io.Duration.fromMilliseconds(step), .awake);
    }
}

fn watchActivity(io: Io, act: *const Activity, timeouts: StreamTimeouts, cancel: *const Cancel) Io.Cancelable!WatchOutcome {
    while (true) {
        if (cancel.requested()) return .cancelled;
        const connecting = act.connecting.load(.acquire);
        const limit_ms: u32 = if (connecting) timeouts.connect_ms else timeouts.idle_ms;
        const now = util.monoMs(io);
        var step: i64 = 250;
        if (limit_ms > 0) {
            const elapsed = now - act.last_ms.load(.acquire);
            if (elapsed >= @as(i64, limit_ms)) return .timed_out;
            step = @min(step, @as(i64, limit_ms) - elapsed);
        }
        try Io.sleep(io, Io.Duration.fromMilliseconds(@max(step, 1)), .awake);
    }
}

fn formatTimeout(a: Allocator, ms: u32) []const u8 {
    if (ms >= 1000) {
        return std.fmt.allocPrint(a, "timed out after {d}s", .{@divTrunc(ms + 999, 1000)}) catch "timed out";
    }
    return std.fmt.allocPrint(a, "timed out after {d}ms", .{ms}) catch "timed out";
}

/// POSTs `body` and parses a 2xx response as Server-Sent Events, calling
/// `handler` for each event. Allocations go to `a` (typically an arena).
pub fn post(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: *const Cancel) Stream {
    return postWithTimeouts(k, a, url, headers, body, handler, cancel, .{});
}

/// Same as `post`, with explicit connect and stream-idle timeouts.
pub fn postWithTimeouts(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: *const Cancel, timeouts: StreamTimeouts) Stream {
    if (cancel.requested()) return .{ .cancelled = true };
    const io = k.io;
    var act: Activity = .init(io);
    const U = union(enum) { http: Stream, watch: Io.Cancelable!WatchOutcome };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.http, postWorker, .{ k, a, url, headers, body, handler, cancel, &act }) catch {
        return postWorker(k, a, url, headers, body, handler, cancel, &act);
    };
    sel.concurrent(.watch, watchActivity, .{ io, &act, timeouts, cancel }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return .{ .cancelled = true };
    };
    sel.cancelDiscard();
    return switch (first) {
        .http => |s| s,
        .watch => |w| switch (w catch return .{ .cancelled = true }) {
            .cancelled => .{ .cancelled = true },
            .timed_out => blk: {
                const limit_ms = if (act.connecting.load(.acquire)) timeouts.connect_ms else timeouts.idle_ms;
                break :blk .{ .net_err = formatTimeout(a, limit_ms) };
            },
        },
    };
}

fn postWorker(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: *const Cancel, act: *Activity) Stream {
    var out: Stream = .{};
    postInner(k, a, url, headers, body, handler, &out, cancel, act) catch |e| switch (e) {
        error.Canceled => out.cancelled = true,
        else => if (cancel.requested()) {
            out.cancelled = true;
        } else if (out.net_err.len == 0) {
            out.net_err = std.fmt.allocPrint(a, "network error: {s}", .{@errorName(e)}) catch "network error";
        },
    };
    return out;
}

fn postInner(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, out: *Stream, cancel: *const Cancel, act: *Activity) !void {
    const uri = std.Uri.parse(url) catch {
        out.net_err = try std.fmt.allocPrint(a, "invalid URL {s}", .{url});
        return;
    };
    var extra: std.ArrayList(Header) = .empty;
    var content_type: []const u8 = "application/json";
    var authorization: http.Client.Request.Headers.Value = .default;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            content_type = h.value;
        } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else try extra.append(a, h);
    }
    var req = try openRequest(client(k), k.env, .POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{
            .content_type = .{ .override = content_type },
            .authorization = authorization,
            .user_agent = .{ .override = user_agent },
        },
        .extra_headers = extra.items,
    });
    var close_conn = true;
    defer {
        if (close_conn) if (req.connection) |conn| {
            conn.closing = true;
        };
        req.deinit();
    }
    act.connected(k.io);

    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&.{});
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();
    act.touch(k.io);

    var response = try req.receiveHead(&.{});
    act.touch(k.io);
    out.status = @backingInt(response.head.status);
    const success = out.status >= 200 and out.status < 300;
    // head strings die once the body is read
    if (!success) {
        var hit = response.head.iterateHeaders();
        while (hit.next()) |h| {
            const ms = retryAfterMs(h.name, h.value);
            // retry-after-ms is the more precise of the two
            if (ms > 0 and (out.retry_after_ms == 0 or std.ascii.eqlIgnoreCase(h.name, "retry-after-ms"))) out.retry_after_ms = ms;
        }
    }

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try k.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try k.gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) k.gpa.free(decompress_buf);
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var parser: sse.Parser = .init(k.gpa, handler);
    defer parser.deinit();
    var raw: std.ArrayList(u8) = .empty;
    while (true) {
        if (r.bufferedLen() == 0) {
            r.fillMore() catch |e| switch (e) {
                error.EndOfStream => break,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
            act.touch(k.io);
        }
        const chunk = r.buffered();
        if (success) {
            try parser.feed(chunk);
            handler.flush();
        } else if (raw.items.len < 1 << 20) try raw.appendSlice(a, chunk);
        r.tossBuffered();
        if (cancel.requested()) return error.Canceled;
    }
    if (success) {
        try parser.finish();
        handler.flush();
    } else out.err_body = raw.items;
    close_conn = false;
}

/// Plain GET into memory (model registry, release manifests).
/// `timeout_s` is the overall timeout in seconds (0 = no timeout).
pub fn get(k: *Kernel, a: Allocator, url: []const u8, timeout_s: u32) ![]u8 {
    return getTimeoutMs(k, a, url, @as(u64, timeout_s) * 1000);
}

fn getTimeoutMs(k: *Kernel, a: Allocator, url: []const u8, timeout_ms: u64) ![]u8 {
    if (timeout_ms == 0) return getInner(k, a, url);
    const io = k.io;
    const U = union(enum) { http: anyerror![]u8, timer: Io.Cancelable!WatchOutcome };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.http, getInner, .{ k, a, url }) catch return getInner(k, a, url);
    sel.concurrent(.timer, watchDeadline, .{ io, timeout_ms, null }) catch {};
    const first = sel.await() catch {
        while (sel.cancel()) |extra| switch (extra) {
            .http => |r| if (r) |bytes| a.free(bytes) else |_| {},
            .timer => {},
        };
        return error.Canceled;
    };
    while (sel.cancel()) |extra| switch (extra) {
        .http => |r| if (r) |bytes| a.free(bytes) else |_| {},
        .timer => {},
    };
    return switch (first) {
        .http => |r| r,
        .timer => |w| switch (w catch return error.Canceled) {
            .timed_out => error.Timeout,
            .cancelled => error.Canceled,
        },
    };
}

fn getInner(k: *Kernel, a: Allocator, url: []const u8) ![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var uri = std.Uri.parse(url) catch return error.InvalidUrl;
    var hops: u8 = 0;
    while (true) : (hops += 1) {
        var req = try openRequest(client(k), k.env, .GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = true,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .accept_encoding = .{ .override = "gzip, deflate, zstd" },
            },
        });
        var close_conn = true;
        defer {
            if (close_conn) if (req.connection) |conn| {
                conn.closing = true;
            };
            req.deinit();
        }
        req.accept_encoding[@backingInt(http.ContentEncoding.zstd)] = true;
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        if (response.head.status.class() == .redirect) {
            if (hops >= 3) return error.TooManyHttpRedirects;
            const loc = response.head.location orelse return error.HttpRedirectLocationMissing;
            var rbuf: [8 * 1024]u8 = undefined;
            if (loc.len > rbuf.len) return error.HttpRedirectLocationOversize;
            @memcpy(rbuf[0..loc.len], loc);
            var aux: []u8 = &rbuf;
            const resolved = uri.resolveInPlace(loc.len, &aux) catch return error.HttpRedirectLocationInvalid;
            const next_url = try std.fmt.allocPrint(sa, "{f}", .{resolved});
            uri = std.Uri.parse(next_url) catch return error.HttpRedirectLocationInvalid;
            continue;
        }
        if (response.head.status != .ok) return error.HttpStatus;

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try k.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
            .deflate, .gzip => try k.gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) k.gpa.free(decompress_buf);
        var transfer_buf: [16 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

        var aw: Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        _ = r.stream(&aw.writer, .limited(64 << 20)) catch |e| switch (e) {
            error.EndOfStream => {},
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => return e,
        };
        close_conn = false;
        return aw.toOwnedSlice();
    }
}

pub const FetchOptions = struct {
    method: http.Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    /// Request body (POST); `content_type` describes it.
    body: ?[]const u8 = null,
    content_type: []const u8 = "application/json",
    /// Bodies larger than this are cut off (`Fetched.truncated`).
    max_bytes: usize = 10 << 20,
    /// Overall request timeout in milliseconds (0 = no timeout).
    timeout_ms: u32 = default_fetch_timeout_ms,
    cancel: ?*const Cancel = null,
};

pub const Fetched = struct {
    status: u16,
    /// Lower-cased media type without parameters ("text/html").
    content_type: []const u8 = "",
    /// The full Content-Type header (charset included).
    content_type_raw: []const u8 = "",
    /// Location of a 3xx response (unresolved).
    location: []const u8 = "",
    /// The ETag validator, for a later If-None-Match.
    etag: []const u8 = "",
    body: []const u8 = "",
    truncated: bool = false,
};

/// One HTTP request into memory, without following redirects (callers
/// check each hop). Blocking: run it on a job.
pub fn fetch(k: *Kernel, a: Allocator, opts: FetchOptions) !Fetched {
    if (opts.cancel) |c| if (c.requested()) return error.Canceled;
    if (opts.timeout_ms == 0 and opts.cancel == null) return fetchInner(k, a, opts);

    const io = k.io;
    const U = union(enum) { http: anyerror!Fetched, watch: Io.Cancelable!WatchOutcome };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.http, fetchInner, .{ k, a, opts }) catch return fetchInner(k, a, opts);
    sel.concurrent(.watch, watchDeadline, .{ io, opts.timeout_ms, opts.cancel }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return error.Canceled;
    };
    sel.cancelDiscard();
    return switch (first) {
        .http => |r| r,
        .watch => |w| switch (w catch return error.Canceled) {
            .timed_out => error.Timeout,
            .cancelled => error.Canceled,
        },
    };
}

fn fetchInner(k: *Kernel, a: Allocator, opts: FetchOptions) !Fetched {
    const uri = std.Uri.parse(opts.url) catch return error.InvalidUrl;
    var extra: std.ArrayList(Header) = .empty;
    var authorization: http.Client.Request.Headers.Value = .default;
    var ua_v: []const u8 = user_agent;
    for (opts.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
            ua_v = h.value;
        } else try extra.append(a, h);
    }
    var req = try openRequest(client(k), k.env, opts.method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{
            .content_type = if (opts.body != null) .{ .override = opts.content_type } else .default,
            .authorization = authorization,
            .user_agent = .{ .override = ua_v },
            .accept_encoding = .{ .override = "gzip, deflate, zstd" },
        },
        .extra_headers = extra.items,
    });
    var close_conn = true;
    defer {
        if (close_conn) if (req.connection) |conn| {
            conn.closing = true;
        };
        req.deinit();
    }
    // the header above offers zstd (Cloudflare prefers it); the client
    // rejects any encoding not enabled here
    req.accept_encoding[@backingInt(http.ContentEncoding.zstd)] = true;
    if (opts.body) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    var response = try req.receiveHead(&.{});
    var out: Fetched = .{ .status = @backingInt(response.head.status) };
    if (response.head.content_type) |ct| {
        out.content_type_raw = try a.dupe(u8, ct);
        const semi = std.mem.findScalar(u8, ct, ';') orelse ct.len;
        out.content_type = try std.ascii.allocLowerString(a, util.trimSpace(ct[0..semi]));
    }
    if (response.head.location) |loc| out.location = try a.dupe(u8, loc);
    // head strings die once the body is read
    var hit = response.head.iterateHeaders();
    while (hit.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "etag")) {
        out.etag = try a.dupe(u8, util.trimSpace(h.value));
    };
    if (out.status >= 300 and out.status < 400) return out;

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try k.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try k.gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) k.gpa.free(decompress_buf);
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        if (r.bufferedLen() == 0) {
            r.fillMore() catch |e| switch (e) {
                error.EndOfStream => break,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
        }
        const chunk = r.buffered();
        const room = opts.max_bytes -| body.items.len;
        try body.appendSlice(a, chunk[0..@min(chunk.len, room)]);
        r.tossBuffered();
        if (chunk.len > room) {
            out.truncated = true;
            break;
        }
        if (opts.cancel) |c| if (c.requested()) return error.Canceled;
    }
    if (!out.truncated) close_conn = false;
    out.body = body.items;
    return out;
}

// ---- tests -------------------------------------------------------------------

const test_ca_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBgjCCASegAwIBAgIUfKz+S6JFBKjwQXTlonvPMaNTqtUwCgYIKoZIzj0EAwIw
    \\FTETMBEGA1UEAwwKb2ktdGVzdC1jYTAgFw0yMDAxMDEwMDAwMDBaGA8yMDk5MTIz
    \\MTIzNTk1OVowFTETMBEGA1UEAwwKb2ktdGVzdC1jYTBZMBMGByqGSM49AgEGCCqG
    \\SM49AwEHA0IABKvhNGsDVCWEam+s3OzsxZxvftp5g9h6cM8PsfcMwkcfp03cvb4P
    \\ToZlEmmV8uaUyeZuzc09/xiheRjGlzMEUiyjUzBRMB0GA1UdDgQWBBS9kWD/uX16
    \\oY7f7Zh3Wr1axfsU+TAfBgNVHSMEGDAWgBS9kWD/uX16oY7f7Zh3Wr1axfsU+TAP
    \\BgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0kAMEYCIQDP7cwMQeRhjYG4AARd
    \\VBcBTE2FRGqC+AKETsdKoHRbEQIhAJDZNfS54XnZ0Z5F7vmpnlrNaVfjYULidMWn
    \\qUWiopiw
    \\-----END CERTIFICATE-----
    \\
;

const TestKernel = struct {
    threaded: Io.Threaded,
    env: std.process.Environ.Map,
    k: *Kernel,

    fn open(t: *TestKernel, env_pairs: []const [2][]const u8) !void {
        t.threaded = .init(std.testing.allocator, .{});
        errdefer t.threaded.deinit();
        t.env = .init(std.testing.allocator);
        errdefer t.env.deinit();
        try t.env.put("OI_OFFLINE", "1");
        for (env_pairs) |kv| try t.env.put(kv[0], kv[1]);
        var diag: Kernel.Diagnostic = .{};
        t.k = try Kernel.open(std.testing.allocator, t.threaded.io(), &t.env, .{
            .cwd = "/tmp",
            .data_dir = "/tmp",
            .db_path = ":memory:",
            .no_plugins = true,
        }, &diag);
    }

    fn close(t: *TestKernel) void {
        t.k.close();
        t.env.deinit();
        t.threaded.deinit();
    }
};

test "configureClient parses proxy env vars" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Lowercase takes precedence over uppercase, auth is encoded, scheme defaults to http.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", "http://upper.proxy:8080");
        try env.put("http_proxy", "http://alice:secret@lower.proxy:3128");
        try env.put("HTTPS_PROXY", "secure.proxy:8443");

        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        configureClient(&c, arena.allocator(), &env);

        try testing.expect(c.http_proxy != null);
        try testing.expectEqualStrings("lower.proxy", c.http_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 3128), c.http_proxy.?.port);
        try testing.expectEqual(http.Client.Protocol.plain, c.http_proxy.?.protocol);
        try testing.expectEqualStrings("Basic YWxpY2U6c2VjcmV0", c.http_proxy.?.authorization.?);

        try testing.expect(c.https_proxy != null);
        try testing.expectEqualStrings("secure.proxy", c.https_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 8443), c.https_proxy.?.port);
        try testing.expect(c.https_proxy.?.authorization == null);
    }

    // ALL_PROXY fallback and resilience against malformed HTTP_PROXY.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", "://not-a-valid-uri");
        try env.put("ALL_PROXY", "http://all.proxy:9090");

        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        configureClient(&c, arena.allocator(), &env);

        try testing.expect(c.http_proxy == null);
        try testing.expect(c.https_proxy != null);
        try testing.expectEqualStrings("all.proxy", c.https_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 9090), c.https_proxy.?.port);
    }

    // Kernel.open wires k.http proxies from k.env with zero leaks on close.
    {
        var tk: TestKernel = undefined;
        try tk.open(&.{
            .{ "HTTP_PROXY", "http://proxy.internal:8080" },
            .{ "HTTPS_PROXY", "https://tls-proxy.internal:8443" },
        });
        defer tk.close();
        try testing.expect(tk.k.http.http_proxy != null);
        try testing.expectEqualStrings("proxy.internal", tk.k.http.http_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 8080), tk.k.http.http_proxy.?.port);
        try testing.expect(tk.k.http.https_proxy != null);
        try testing.expectEqualStrings("tls-proxy.internal", tk.k.http.https_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 8443), tk.k.http.https_proxy.?.port);
        try testing.expectEqual(http.Client.Protocol.tls, tk.k.http.https_proxy.?.protocol);
    }
}

test "matchesNoProxy and shouldBypassProxy" {
    const testing = std.testing;
    try testing.expect(matchesNoProxy("*", "api.anthropic.com", 443));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "localhost", 80));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "LOCALHOST.", 8080));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "127.0.0.1", 8080));
    try testing.expect(!matchesNoProxy("localhost, 127.0.0.1", "127.0.0.2", 8080));

    // Domain suffixes (plain, leading dot, wildcard prefix)
    try testing.expect(matchesNoProxy("example.com", "example.com", 443));
    try testing.expect(matchesNoProxy("example.com", "api.example.com", 443));
    try testing.expect(!matchesNoProxy("example.com", "badexample.com", 443));
    try testing.expect(matchesNoProxy(".corp.local", "svc.corp.local", 443));
    try testing.expect(matchesNoProxy(".corp.local", "corp.local", 443));
    try testing.expect(matchesNoProxy("*.corp.local", "a.b.corp.local", 443));
    try testing.expect(!matchesNoProxy(".corp.local", "evilcorp.local", 443));

    // Port-specific rules and IPv6
    try testing.expect(matchesNoProxy("localhost:8080", "localhost", 8080));
    try testing.expect(!matchesNoProxy("localhost:8080", "localhost", 8081));
    try testing.expect(matchesNoProxy("::1", "[::1]", 443));
    try testing.expect(matchesNoProxy("[::1]:8443", "::1", 8443));
    try testing.expect(!matchesNoProxy("[::1]:8443", "::1", 443));
    try testing.expect(matchesNoProxy("::1", "0:0:0:0:0:0:0:1", 80));

    // CIDRs
    try testing.expect(matchesNoProxy("10.0.0.0/8, 192.168.1.0/24", "10.23.45.67", 443));
    try testing.expect(!matchesNoProxy("10.0.0.0/8, 192.168.1.0/24", "11.0.0.1", 443));
    try testing.expect(matchesNoProxy("192.168.1.0/24", "192.168.1.99", 80));
    try testing.expect(!matchesNoProxy("192.168.1.0/24", "192.168.2.1", 80));
    try testing.expect(matchesNoProxy("fd00::/8", "fd12:3456::1", 443));
    try testing.expect(!matchesNoProxy("fd00::/8", "fe80::1", 443));

    // Env precedence: no_proxy over NO_PROXY
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("NO_PROXY", "upper.internal");
    try env.put("no_proxy", "lower.internal");
    try testing.expect(shouldBypassProxy(&env, try std.Uri.parse("https://api.lower.internal/v1")));
    try testing.expect(!shouldBypassProxy(&env, try std.Uri.parse("https://api.upper.internal/v1")));
}

test "configureClient loads SSL_CERT_FILE and SSL_CERT_DIR" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "custom-ca.pem", .data = test_ca_pem });
    try tmp.dir.writeFile(io, .{ .sub_path = "corrupt.pem", .data = "-----BEGIN CERTIFICATE-----\nnot-valid-base64!!!\n-----END CERTIFICATE-----\n" });
    try tmp.dir.createDirPath(io, "certdir");
    try tmp.dir.writeFile(io, .{ .sub_path = "certdir/ca.pem", .data = test_ca_pem });
    try tmp.dir.writeFile(io, .{ .sub_path = "certdir/readme.txt", .data = "not a cert" });

    // Extract the test cert's DER subject to assert exact bundle membership.
    var ref_bundle: std.crypto.Certificate.Bundle = .empty;
    defer ref_bundle.deinit(testing.allocator);
    const now = Io.Clock.real.now(io);
    try ref_bundle.addCertsFromFilePath(testing.allocator, io, now, tmp.dir, "custom-ca.pem");
    try testing.expectEqual(@as(usize, 1), ref_bundle.map.count());
    var kit = ref_bundle.map.keyIterator();
    const subject_slice = kit.next().?.*;
    const expected_subject = ref_bundle.bytes.items[subject_slice.start..subject_slice.end];

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_abs);
    const cert_file = try util.join(testing.allocator, &.{ dir_abs, "custom-ca.pem" });
    defer testing.allocator.free(cert_file);
    const corrupt_file = try util.join(testing.allocator, &.{ dir_abs, "corrupt.pem" });
    defer testing.allocator.free(corrupt_file);
    const cert_dir = try util.join(testing.allocator, &.{ dir_abs, "certdir" });
    defer testing.allocator.free(cert_dir);

    // Unset: leaves client.now == null so default lazy system rescan is untouched.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        configureClient(&c, arena.allocator(), &env);
        try testing.expect(c.now == null);
        try testing.expectEqual(@as(usize, 0), c.ca_bundle.map.count());
    }

    // SSL_CERT_FILE loads custom CA cleanly into Kernel.http.ca_bundle.
    {
        var tk: TestKernel = undefined;
        try tk.open(&.{.{ "SSL_CERT_FILE", cert_file }});
        defer tk.close();
        try testing.expect(tk.k.http.now != null);
        try testing.expect(tk.k.http.ca_bundle.find(expected_subject) != null);
    }

    // SSL_CERT_DIR loads certs and skips non-cert files gracefully.
    {
        var tk: TestKernel = undefined;
        try tk.open(&.{.{ "SSL_CERT_DIR", cert_dir }});
        defer tk.close();
        try testing.expect(tk.k.http.now != null);
        try testing.expect(tk.k.http.ca_bundle.find(expected_subject) != null);
    }

    // Missing or corrupt SSL_CERT_FILE does not fail startup or leak memory.
    {
        var tk1: TestKernel = undefined;
        try tk1.open(&.{.{ "SSL_CERT_FILE", "/nonexistent/oi-missing-ca.pem" }});
        defer tk1.close();

        var tk2: TestKernel = undefined;
        try tk2.open(&.{.{ "SSL_CERT_FILE", corrupt_file }});
        defer tk2.close();
    }
}

fn readHttpRequestLine(io: Io, stream: Io.net.Stream, buf: []u8) usize {
    var total: usize = 0;
    while (total < buf.len) {
        var rbuf: [1][]u8 = .{buf[total..]};
        const n = stream.read(io, &rbuf) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.find(u8, buf[0..total], "\r\n\r\n") != null) break;
    }
    return total;
}

fn writeAllStream(io: Io, stream: Io.net.Stream, data: []const u8) void {
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(data) catch return;
    w.interface.flush() catch return;
}

test "HTTP_PROXY routing and NO_PROXY bypass over loopback" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Mock HTTP forward proxy: rejects CONNECT with 405, serves regular proxy GETs.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var proxy_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer proxy_srv.deinit(io);
    const proxy_port = proxy_srv.socket.address.getPort();

    var proxy_fut = try io.concurrent(struct {
        fn run(s_io: Io, srv: *Io.net.Server) void {
            var handled: usize = 0;
            while (handled < 2) : (handled += 1) {
                var stream = srv.accept(s_io) catch return;
                defer stream.close(s_io);
                var req_buf: [2048]u8 = undefined;
                const n = readHttpRequestLine(s_io, stream, &req_buf);
                const head = req_buf[0..n];
                if (std.mem.startsWith(u8, head, "CONNECT ")) {
                    writeAllStream(s_io, stream, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                } else if (std.mem.find(u8, head, "GET http://example.invalid/hello HTTP/1.1") != null) {
                    writeAllStream(s_io, stream, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nvia-proxy!");
                } else {
                    writeAllStream(s_io, stream, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                }
            }
        }
    }.run, .{ io, &proxy_srv });

    var proxy_url_buf: [64]u8 = undefined;
    const proxy_url = try std.fmt.bufPrint(&proxy_url_buf, "http://127.0.0.1:{d}", .{proxy_port});
    {
        var tk: TestKernel = undefined;
        try tk.open(&.{.{ "HTTP_PROXY", proxy_url }});
        defer tk.close();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const res = try fetch(tk.k, arena.allocator(), .{
            .url = "http://example.invalid/hello",
            .timeout_ms = 5000,
        });
        try testing.expectEqual(@as(u16, 200), res.status);
        try testing.expectEqualStrings("via-proxy!", res.body);
    }
    proxy_fut.cancel(io);

    // Direct server reachable via NO_PROXY even when HTTP_PROXY points to a dead port.
    var target_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer target_srv.deinit(io);
    const target_port = target_srv.socket.address.getPort();

    var target_fut = try io.concurrent(struct {
        fn run(s_io: Io, srv: *Io.net.Server) void {
            var handled: usize = 0;
            while (handled < 2) : (handled += 1) {
                var stream = srv.accept(s_io) catch return;
                defer stream.close(s_io);
                var req_buf: [2048]u8 = undefined;
                _ = readHttpRequestLine(s_io, stream, &req_buf);
                writeAllStream(s_io, stream, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\ndirect-ok");
            }
        }
    }.run, .{ io, &target_srv });

    var target_url_buf: [64]u8 = undefined;
    const target_url = try std.fmt.bufPrint(&target_url_buf, "http://127.0.0.1:{d}/ok", .{target_port});
    {
        var tk: TestKernel = undefined;
        try tk.open(&.{
            .{ "HTTP_PROXY", "http://127.0.0.1:1" },
            .{ "NO_PROXY", "127.0.0.1" },
        });
        defer tk.close();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const res = try fetch(tk.k, arena.allocator(), .{
            .url = target_url,
            .timeout_ms = 5000,
        });
        try testing.expectEqual(@as(u16, 200), res.status);
        try testing.expectEqualStrings("direct-ok", res.body);

        // Also verify transport.get honors NO_PROXY and has zero leaks under testing.allocator.
        const body = try get(tk.k, testing.allocator, target_url, 5);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("direct-ok", body);
    }
    target_fut.cancel(io);
}

test "request timeouts and cancellation" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Server that accepts connections and stalls without sending a response.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var stall_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer stall_srv.deinit(io);
    const stall_port = stall_srv.socket.address.getPort();

    var stall_fut = try io.concurrent(struct {
        fn run(s_io: Io, srv: *Io.net.Server) void {
            var conns: Io.Group = .init;
            defer conns.cancel(s_io);
            while (true) {
                const stream = srv.accept(s_io) catch return;
                conns.concurrent(s_io, struct {
                    fn hold(c_io: Io, st: Io.net.Stream) void {
                        defer st.close(c_io);
                        var req_buf: [512]u8 = undefined;
                        _ = readHttpRequestLine(c_io, st, &req_buf);
                        Io.sleep(c_io, Io.Duration.fromSeconds(30), .awake) catch {};
                    }
                }.hold, .{ s_io, stream }) catch stream.close(s_io);
            }
        }
    }.run, .{ io, &stall_srv });
    defer stall_fut.cancel(io);

    var stall_url_buf: [64]u8 = undefined;
    const stall_url = try std.fmt.bufPrint(&stall_url_buf, "http://127.0.0.1:{d}/hang", .{stall_port});

    var tk: TestKernel = undefined;
    try tk.open(&.{});
    defer tk.close();

    // 1. transport.fetch timeout
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.Timeout, fetch(tk.k, arena.allocator(), .{
            .url = stall_url,
            .timeout_ms = 150,
        }));
    }

    // 2. transport.get honors timeout_s (zero leaks under testing.allocator)
    try testing.expectError(error.Timeout, get(tk.k, testing.allocator, stall_url, 1));

    // 3. transport.fetch respects Cancel while blocked
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var cancel: Cancel = .{};
        var trigger = try io.concurrent(struct {
            fn run(c_io: Io, c: *Cancel) void {
                Io.sleep(c_io, Io.Duration.fromMilliseconds(100), .awake) catch return;
                c.set();
            }
        }.run, .{ io, &cancel });
        defer trigger.cancel(io);
        try testing.expectError(error.Canceled, fetch(tk.k, arena.allocator(), .{
            .url = stall_url,
            .timeout_ms = 10_000,
            .cancel = &cancel,
        }));
    }

    // 4. transport.post: stall mid-stream times out, steady stream completes, cancel aborts
    var sse_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer sse_srv.deinit(io);
    const sse_port = sse_srv.socket.address.getPort();

    var sse_fut = try io.concurrent(struct {
        fn run(s_io: Io, srv: *Io.net.Server) void {
            var conns: Io.Group = .init;
            defer conns.cancel(s_io);
            while (true) {
                const stream = srv.accept(s_io) catch return;
                conns.concurrent(s_io, struct {
                    fn handle(c_io: Io, st: Io.net.Stream) void {
                        defer st.close(c_io);
                        var req_buf: [2048]u8 = undefined;
                        const n = readHttpRequestLine(c_io, st, &req_buf);
                        const head = req_buf[0..n];
                        if (std.mem.find(u8, head, "POST /stall ") != null) {
                            writeAllStream(c_io, st, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: first\n\n");
                            Io.sleep(c_io, Io.Duration.fromSeconds(30), .awake) catch {};
                        } else if (std.mem.find(u8, head, "POST /steady ") != null) {
                            writeAllStream(c_io, st, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
                            const chunks = [_][]const u8{ "data: e1\n\n", "data: e2\n\n", "data: e3\n\n" };
                            for (chunks) |chunk| {
                                Io.sleep(c_io, Io.Duration.fromMilliseconds(90), .awake) catch return;
                                writeAllStream(c_io, st, chunk);
                            }
                        }
                    }
                }.handle, .{ s_io, stream }) catch stream.close(s_io);
            }
        }
    }.run, .{ io, &sse_srv });
    defer sse_fut.cancel(io);

    const Collector = struct {
        count: usize = 0,
        fn onEvent(c: *@This(), _: []const u8, _: []const u8) void {
            c.count += 1;
        }
    };

    // 4a. Mid-stream stall times out after idle_ms.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{sse_port});
        var col: Collector = .{};
        var cancel: Cancel = .{};
        const st = postWithTimeouts(tk.k, arena.allocator(), url, &.{}, "{}", sse.Handler.init(&col, Collector.onEvent), &cancel, .{
            .connect_ms = 2000,
            .idle_ms = 200,
        });
        try testing.expectEqual(@as(usize, 1), col.count);
        try testing.expect(!st.ok());
        try testing.expect(!st.cancelled);
        try testing.expect(st.retryable());
        try testing.expect(std.mem.find(u8, st.net_err, "timed out") != null);
    }

    // 4b. Steady streaming > idle_ms total completes because each chunk resets idle timer.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/steady", .{sse_port});
        var col: Collector = .{};
        var cancel: Cancel = .{};
        const st = postWithTimeouts(tk.k, arena.allocator(), url, &.{}, "{}", sse.Handler.init(&col, Collector.onEvent), &cancel, .{
            .connect_ms = 2000,
            .idle_ms = 220,
        });
        try testing.expect(st.ok());
        try testing.expectEqual(@as(usize, 3), col.count);
    }

    // 4c. Cancel interrupts a stalled post stream promptly.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{sse_port});
        var col: Collector = .{};
        var cancel: Cancel = .{};
        var trigger = try io.concurrent(struct {
            fn run(c_io: Io, c: *Cancel) void {
                Io.sleep(c_io, Io.Duration.fromMilliseconds(100), .awake) catch return;
                c.set();
            }
        }.run, .{ io, &cancel });
        defer trigger.cancel(io);
        const st = postWithTimeouts(tk.k, arena.allocator(), url, &.{}, "{}", sse.Handler.init(&col, Collector.onEvent), &cancel, .{
            .connect_ms = 5000,
            .idle_ms = 5000,
        });
        try testing.expect(st.cancelled);
        try testing.expect(!st.retryable());
    }
}
