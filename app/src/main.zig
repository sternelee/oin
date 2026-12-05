//! oi's native desktop client: a conversation with the local oi daemon,
//! drawn with nanoui.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const app_mod = @import("app.zig");
const view = @import("view.zig");
const client_mod = @import("client.zig");
const server_mod = @import("server.zig");
const theme = @import("theme.zig");
const build_options = @import("build_options");
const App = app_mod.App;

const usage =
    \\oi-app — oi's native client, built with nanoui
    \\
    \\usage:
    \\  oi-app [--cwd DIR] [--server URL] [--token TOKEN] [--oi PATH]
    \\  oi-app --demo                 show a local sample conversation
    \\  oi-app --version
    \\
    \\With no --server, the app reuses `oi serve` on 127.0.0.1:4096 when it
    \\is running, otherwise starts one in a free port. Set OI_SERVE_TOKEN
    \\when that daemon needs a token.
    \\
;

const Options = struct {
    demo: bool = false,
    cwd: []const u8 = "",
    server: []const u8 = "",
    token: []const u8 = "",
    oi_bin: []const u8 = "oi",
    light: bool = false,
    dark: bool = false,
    help: bool = false,
    version: bool = false,
};

fn parseArgs(args: []const []const u8, opts: *Options) void {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--demo")) {
            opts.demo = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            opts.help = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            opts.version = true;
        } else if (std.mem.eql(u8, a, "--light")) {
            opts.light = true;
        } else if (std.mem.eql(u8, a, "--dark")) {
            opts.dark = true;
        } else if (std.mem.eql(u8, a, "--cwd") and i + 1 < args.len) {
            i += 1;
            opts.cwd = args[i];
        } else if (std.mem.eql(u8, a, "--server") and i + 1 < args.len) {
            i += 1;
            opts.server = args[i];
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            opts.token = args[i];
        } else if (std.mem.eql(u8, a, "--oi") and i + 1 < args.len) {
            i += 1;
            opts.oi_bin = args[i];
        }
    }
}

fn resolveCwd(io: std.Io, env: *const std.process.Environ.Map, a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const home = env.get("HOME") orelse "";
    const p = if (std.mem.eql(u8, raw, "~"))
        home
    else if (std.mem.startsWith(u8, raw, "~/") and home.len > 0)
        try std.fmt.allocPrint(a, "{s}/{s}", .{ home, raw[2..] })
    else if (raw.len == 0) blk: {
        // Finder launches an app with "/" as its working directory.
        const cwd = try std.process.currentPathAlloc(io, a);
        break :blk if (std.mem.eql(u8, cwd, "/") and home.len > 0) home else cwd;
    } else raw;
    if (!std.fs.path.isAbsolute(p)) {
        const cwd = try std.process.currentPathAlloc(io, a);
        return std.fs.path.resolve(a, &.{ cwd, p });
    }
    return p;
}

fn onClose(ctx: *anyopaque, _: *nanoui.Window) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (app.client) |c| c.attach(null);
    app.window = null;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opts: Options = .{};
    parseArgs(args, &opts);
    if (opts.help) {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.writeAll(usage) catch {};
        w.interface.flush() catch {};
        return 0;
    }
    if (opts.version) {
        var buf: [128]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.print("oi-app {s}\n", .{build_options.version}) catch {};
        w.interface.flush() catch {};
        return 0;
    }
    if (init.environ_map.get("OI_SERVE_TOKEN")) |t| {
        if (opts.token.len == 0) opts.token = t;
    }
    const cwd = try resolveCwd(init.io, init.environ_map, arena, opts.cwd);

    var server: ?server_mod.Handle = null;
    var client: ?*client_mod.Client = null;
    if (!opts.demo) {
        // Attaching to --server needs no local binary. Only a fresh daemon does.
        const oi_path: ?[]u8 = if (opts.server.len == 0)
            server_mod.findOi(init.gpa, init.io, init.environ_map, opts.oi_bin) catch {
                std.debug.print("oi-app: no `oi` executable found.\n", .{});
                std.debug.print("  install oi, pass --oi /path/to/oi, or run: oi-app --server http://127.0.0.1:4096\n", .{});
                return 1;
            }
        else
            server_mod.findOi(init.gpa, init.io, init.environ_map, opts.oi_bin) catch null;
        defer if (oi_path) |p| init.gpa.free(p);
        server = server_mod.ensure(init.gpa, init.io, .{
            .server = opts.server,
            .token = opts.token,
            .oi_bin = oi_path orelse opts.oi_bin,
            .cwd = cwd,
        }) catch |e| {
            std.debug.print("oi-app: could not start oi serve: {s}\n", .{@errorName(e)});
            std.debug.print("  start one yourself with `oi serve`, then run: oi-app --server http://127.0.0.1:4096\n", .{});
            return 1;
        };
        const h = &server.?;
        client = client_mod.Client.create(std.heap.c_allocator, init.io, h.url, h.token) catch |e| {
            std.debug.print("oi-app: {s}\n", .{@errorName(e)});
            h.deinit();
            return 1;
        };
    }
    defer {
        if (server) |*h| h.deinit();
    }

    const app = try App.init(init.gpa, init.io, cwd, build_options.version, opts.demo);
    defer app.deinit();
    if (opts.light) app.look = theme.of(false);
    if (opts.dark) app.look = theme.of(true);
    const nano = try nanoui.App.create(init, .{ .name = "oi" });
    defer nano.destroy();
    // Stop the worker threads before the window and app go away.
    defer if (client) |c| c.stop();

    app.attach(client, null);
    const window = try nano.newWindow(.{
        .title = "oi",
        .width = 1180,
        .height = 800,
        .min_width = 760,
        .min_height = 540,
        .icon = @embedFile("icon.png"),
        .theme = app.look.theme,
        .content = .{ .view = .init(app, view.view) },
        .on_close = .{ .ctx = app, .func = onClose },
    });
    app.attach(client, window);
    app.setWindowTitle();
    app.composer.focus();
    if (client) |c| {
        try c.start();
        app.start();
    }
    try nano.run();
    return 0;
}
