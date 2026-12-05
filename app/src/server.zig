//! Finding or starting the `oi serve` the app talks to.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;

pub const default_url = "http://127.0.0.1:4096";

pub const Options = struct {
    /// `--server URL`: use this daemon, never start one.
    server: []const u8 = "",
    /// `--token`: the bearer token of a daemon that asks for one.
    token: []const u8 = "",
    /// The oi binary to start.
    oi_bin: []const u8 = "oi",
    /// Where the daemon's sessions start, and the child's working directory.
    cwd: []const u8 = "",
};

pub const Handle = struct {
    gpa: Allocator,
    io: Io,
    url: []const u8,
    token: []const u8,
    child: ?std.process.Child = null,

    pub fn deinit(h: *Handle) void {
        if (h.child) |*c| c.kill(h.io);
        h.gpa.free(h.url);
        if (h.token.len > 0) h.gpa.free(h.token);
        h.* = undefined;
    }
};

fn authHeader(a: Allocator, token: []const u8) []const u8 {
    if (token.len == 0) return "";
    return std.fmt.allocPrint(a, "Bearer {s}", .{token}) catch "";
}

/// The oi executable to start: an explicit path, PATH, or the places the
/// install script and package managers use. Finder-launched apps have a
/// short PATH, so the common locations matter.
pub fn findOi(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, wanted: []const u8) ![]u8 {
    if (wanted.len > 0 and (std.mem.indexOfScalar(u8, wanted, '/') != null or std.mem.indexOfScalar(u8, wanted, '\\') != null)) {
        return gpa.dupe(u8, wanted);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (env.get("PATH")) |path| {
        var dirs = std.mem.splitScalar(u8, path, ':');
        while (dirs.next()) |dir| {
            if (dir.len == 0) continue;
            const p = try std.fs.path.join(a, &.{ dir, if (wanted.len > 0) wanted else "oi" });
            if (Io.Dir.cwd().access(io, p, .{ .execute = true })) |_| return gpa.dupe(u8, p) else |_| {}
        }
    }
    if (wanted.len == 0 or std.mem.eql(u8, wanted, "oi")) {
        const home = env.get("HOME") orelse "";
        const common = [_][]const u8{
            try std.fs.path.join(a, &.{ home, ".local", "bin", "oi" }),
            "/opt/homebrew/bin/oi",
            "/usr/local/bin/oi",
            "/usr/bin/oi",
        };
        for (common) |p| {
            if (Io.Dir.cwd().access(io, p, .{ .execute = true })) |_| return gpa.dupe(u8, p) else |_| {}
        }
    }
    return error.OiNotFound;
}

/// True when something answers GET /health at `url`.
pub fn probe(gpa: Allocator, io: Io, url: []const u8, token: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var client: http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const auth = authHeader(a, token);
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    const full = if (std.mem.endsWith(u8, url, "/health")) url else std.fmt.allocPrint(a, "{s}/health", .{url}) catch return false;
    const res = client.fetch(.{
        .location = .{ .url = full },
        .method = .GET,
        .keep_alive = false,
        .headers = .{ .authorization = if (auth.len > 0) .{ .override = auth } else .default },
        .response_writer = &body.writer,
    }) catch return false;
    return res.status == .ok;
}

/// The port an ephemeral listener hands out, before closing it for oi.
fn freePort(io: Io) !u16 {
    var addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

fn waitFor(gpa: Allocator, io: Io, url: []const u8, token: []const u8, tries: usize) bool {
    var i: usize = 0;
    while (i < tries) : (i += 1) {
        if (probe(gpa, io, url, token)) return true;
        Io.sleep(io, Io.Duration.fromMilliseconds(100), .awake) catch return false;
    }
    return false;
}

/// Uses `--server` as given; else reuses a daemon on 4096; else starts one
/// on a free port and waits for it to answer.
pub fn ensure(gpa: Allocator, io: Io, opts: Options) !Handle {
    if (opts.server.len > 0) {
        const url = try gpa.dupe(u8, std.mem.trimEnd(u8, opts.server, "/"));
        errdefer gpa.free(url);
        return .{ .gpa = gpa, .io = io, .url = url, .token = try gpa.dupe(u8, opts.token) };
    }
    if (probe(gpa, io, default_url, opts.token)) {
        return .{ .gpa = gpa, .io = io, .url = try gpa.dupe(u8, default_url), .token = try gpa.dupe(u8, opts.token) };
    }

    const port = try freePort(io);
    const port_text = try std.fmt.allocPrint(gpa, "{d}", .{port});
    defer gpa.free(port_text);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{port});
    errdefer gpa.free(url);

    const cwd: std.process.Child.Cwd = if (opts.cwd.len > 0) .{ .path = opts.cwd } else .inherit;
    var child = std.process.spawn(io, .{
        .argv = &.{ opts.oi_bin, "serve", "--port", port_text },
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |e| {
        gpa.free(url);
        return e;
    };
    if (!waitFor(gpa, io, url, opts.token, 100)) {
        child.kill(io);
        gpa.free(url);
        return error.ServerDidNotStart;
    }
    return .{ .gpa = gpa, .io = io, .url = url, .token = try gpa.dupe(u8, opts.token), .child = child };
}
