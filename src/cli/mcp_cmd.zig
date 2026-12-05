//! `oi mcp ...`: server status, OAuth login/logout, and direct access to
//! resources and prompts.

const std = @import("std");
const oi = @import("oi");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Kernel = oi.Kernel;
const json = oi.json;

/// The MCP supervisor type, as the plane holds it.
const Supervisor = @FieldType(oi.plane.Plane, "mcp");

const usage =
    \\usage:
    \\  oi mcp list                         configured servers: transport, catalog cache, auth
    \\  oi mcp login <server> [--scope <s>] authorize an HTTP server with OAuth (opens a browser;
    \\                                      OI_NO_BROWSER=1 only prints the URL)
    \\  oi mcp logout <server>              forget a server's stored OAuth tokens
    \\  oi mcp resources [server]           list resources (JSON)
    \\  oi mcp read <server> <uri>          read a resource (JSON)
    \\  oi mcp prompts                      list prompts (JSON)
    \\  oi mcp prompt <server> <name> [arg=value ...]
    \\                                      expand a prompt (JSON)
    \\
;

pub fn run(k: *Kernel, arena: Allocator, rest: []const []const u8) u8 {
    const io = k.io;
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writer(io, &buf);
    const w = &out.interface;
    defer w.flush() catch {};

    const sub = if (rest.len > 0) rest[0] else "list";
    const args = if (rest.len > 0) rest[1..] else rest;
    const eql = std.mem.eql;
    if (eql(u8, sub, "help") or eql(u8, sub, "-h") or eql(u8, sub, "--help")) {
        w.writeAll(usage) catch {};
        return 0;
    }
    var sup: Supervisor = .{};
    var diag: Kernel.Diagnostic = .{};
    sup.loadConfig(k, &diag) catch {
        std.debug.print("oi: {s}\n", .{diag.message()});
        return 1;
    };
    defer sup.shutdown(k);

    if (eql(u8, sub, "list")) {
        sup.cliList(k, arena, w) catch return 1;
        return 0;
    }
    if (eql(u8, sub, "logout")) {
        if (args.len != 1) return bad();
        if (sup.cliLogout(k, arena, args[0])) {
            w.print("removed the stored OAuth tokens of {s}\n", .{args[0]}) catch {};
            return 0;
        }
        w.print("{s} has no stored OAuth tokens\n", .{args[0]}) catch {};
        return 1;
    }
    if (eql(u8, sub, "login")) {
        if (args.len == 0) return bad();
        var server_name: []const u8 = "";
        var extra_scopes: []const u8 = "";
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (eql(u8, args[i], "--scope") or eql(u8, args[i], "--scopes")) {
                if (i + 1 >= args.len) return bad();
                i += 1;
                extra_scopes = args[i];
            } else if (std.mem.startsWith(u8, args[i], "--scope=")) {
                extra_scopes = args[i]["--scope=".len..];
            } else if (server_name.len == 0) {
                server_name = args[i];
            } else return bad();
        }
        if (server_name.len == 0) return bad();
        if (sup.cliLogin(k, arena, server_name, extra_scopes, w)) |e| {
            w.flush() catch {};
            std.debug.print("oi: login failed: {s}\n", .{e});
            return 1;
        }
        const item = std.fmt.allocPrint(arena, "mcp-oauth:{s}", .{server_name}) catch "";
        w.print("Logged in to {s}; tokens are stored in {s} as {s}.\n", .{ server_name, oi.secrets.storeOf(arena, k.io, item), item }) catch {};
        return 0;
    }

    var wait: Wait = .{ .a = arena };
    if (eql(u8, sub, "resources")) {
        if (args.len > 1) return bad();
        sup.listResources(k, if (args.len == 1) args[0] else "", .{ .cwd = k.cfg.cwd }, .init(&wait, Wait.done));
    } else if (eql(u8, sub, "read")) {
        if (args.len != 2) return bad();
        sup.readResource(k, args[0], .{ .cwd = k.cfg.cwd }, args[1], .init(&wait, Wait.done));
    } else if (eql(u8, sub, "prompts")) {
        if (args.len != 0) return bad();
        sup.listPrompts(k, .{ .cwd = k.cfg.cwd }, .init(&wait, Wait.done));
    } else if (eql(u8, sub, "prompt")) {
        if (args.len < 2) return bad();
        var obj = json.emptyObject();
        for (args[2..]) |kv| {
            const eq = std.mem.findScalar(u8, kv, '=') orelse return bad();
            json.put(arena, &obj, kv[0..eq], .{ .string = kv[eq + 1 ..] }) catch return 1;
        }
        sup.getPrompt(k, args[0], .{ .cwd = k.cfg.cwd }, args[1], obj, .init(&wait, Wait.done));
    } else {
        std.debug.print("oi mcp: unknown subcommand \"{s}\"\n{s}", .{ sub, usage });
        return 2;
    }
    if (!k.pumpUntil(&wait.finished)) {
        std.debug.print("oi: the request never completed\n", .{});
        return 1;
    }
    if (!wait.ok) {
        std.debug.print("oi: {s}\n", .{wait.text});
        return 1;
    }
    w.print("{s}\n", .{wait.text}) catch {};
    return 0;
}

fn bad() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

const Wait = struct {
    a: Allocator,
    finished: bool = false,
    ok: bool = false,
    text: []const u8 = "",

    fn done(wt: *Wait, _: *Kernel, r: Kernel.Result) void {
        wt.finished = true;
        wt.ok = r.ok;
        wt.text = wt.a.dupe(u8, r.text) catch "";
    }
};
