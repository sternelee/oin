const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const app_mod = @import("app.zig");
const view = @import("view.zig");
const App = app_mod.App;

test "the demo conversation draws" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(a.current.items.items.len > 0);
    try std.testing.expectEqualStrings("s_demo_native", a.current.id);
}

test "the sidebar lists every conversation at a readable size" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var rows: usize = 0;
    for (els.items) |e| {
        if (std.mem.startsWith(u8, e.label, "Native app client with nanoui") or
            std.mem.startsWith(u8, e.label, "Review the swarm integration") or
            std.mem.startsWith(u8, e.label, "Polish the docs site"))
        {
            if (e.rect.h > 20) rows += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), rows);
}

test "conversation text can be selected and copied" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    var found: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.indexOf(u8, tx.str, "native client") != null) {
            found = n.rect;
        },
        else => {},
    };
    const r = found orelse return error.TestUnexpectedResult;
    t.drag(r.x + 5, r.y + 20, r.x + 240, r.y + 20);
    t.settle(0.1);
    _ = t.shortcut(.{ .key = 'c', .cmd = true });
    try std.testing.expect(std.mem.indexOf(u8, t.clipboard.items, "native") != null);
}

test "sessions are grouped under their directory" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var dir: ?ui.Rect = null;
    var session: ?ui.Rect = null;
    var website = false;
    for (els.items) |e| {
        if (std.mem.eql(u8, e.label, "oi-app-demo")) dir = e.rect;
        if (std.mem.eql(u8, e.label, "website")) website = true;
        if (std.mem.startsWith(u8, e.label, "Native app client with nanoui")) session = e.rect;
    }
    try std.testing.expect(dir != null);
    try std.testing.expect(session != null);
    try std.testing.expect(website);
    try std.testing.expect(session.?.x > dir.?.x);
}

test "thinking is collapsed with its latest line and opens" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    var open = true;
    for (a.current.items.items) |item| switch (item) {
        .assistant => |x| {
            open = x.thinking_open;
            break;
        },
        else => {},
    };
    try std.testing.expect(!open);
    try std.testing.expect(t.containsText("The composer should stay out of the way"));
    try t.clickText("Thinking");
    t.frame();
    for (a.current.items.items) |item| switch (item) {
        .assistant => |x| {
            open = x.thinking_open;
            break;
        },
        else => {},
    };
    try std.testing.expect(open);
    try std.testing.expect(t.containsText("First check the HTTP API"));
}

test "scrolling the conversation reuses the last scene" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const sa = arena.allocator();
    // A message long enough to overflow the conversation by many screens.
    var buf: std.ArrayList(u8) = .empty;
    for (0..300) |_| {
        try buf.appendSlice(sa, "The quick brown fox jumps over the lazy dog. This is a long paragraph with `code` and **bold** words to shape.\n\n");
    }
    try a.current.items.append(sa, .{ .assistant = .{ .text = buf } });
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    // The live turn is over, so scrolling up only moves the offset.
    t.scroll(700, 400, 40);
    t.scroll(700, 400, 40);
    try std.testing.expect(t.ctx.stats.retained);
}

test "scrolling with thinking open still reuses the last scene" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    for (a.current.items.items) |*item| switch (item.*) {
        .assistant => |*x| {
            x.thinking_open = true;
            break;
        },
        else => {},
    };
    t.settle(0.2);
    t.scroll(700, 400, 40);
    t.scroll(700, 400, 40);
    try std.testing.expect(t.ctx.stats.retained);
}

test "a prompt typed during a turn is queued" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    a.composer.set("/swarm fix the tests");
    a.submit();
    try std.testing.expectEqual(@as(usize, 1), a.queuedCount());
    try std.testing.expectEqualStrings("/swarm fix the tests", a.queued.items[0].text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "the sidebar toggle widens the conversation" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(a.show_sidebar);
    _ = t.shortcut(.{ .key = '\\', .cmd = true });
    try std.testing.expect(!a.show_sidebar);
    var widest: f32 = 0;
    for (t.ctx.nodes.items) |n| {
        switch (n.content) {
            .text => |tx| {
                if (std.mem.indexOf(u8, tx.str, "native client") != null) widest = @max(widest, n.rect.w);
            },
            else => {},
        }
    }
    try std.testing.expect(widest > 800);
}

test "the model picker opens and shows the catalog" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    a.show_models = true;
    t.frame();
    try std.testing.expect(a.show_models);
    a.chooseModel("openai/gpt-6.2-sol");
    t.frame();
    try std.testing.expectEqualStrings("openai/gpt-6.2-sol", a.chosen_model);
    try std.testing.expect(!a.show_models);
}

test "the welcome state draws" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.current.items.clearRetainingCapacity();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
}

test "a prompt sent while the session starts is kept" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.creating = true;
    a.composer.set("hello");
    a.submit();
    try std.testing.expectEqualStrings("hello", a.pending_text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "slash opens, filters and inserts a command" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.composer_focused = true;
    a.composer.set("/re");
    try std.testing.expect(a.slashOpen());
    try std.testing.expectEqualStrings("re", a.slashQuery());
    try std.testing.expectEqual(@as(usize, 1), a.slashCount());
    a.chooseSlash();
    try std.testing.expectEqualStrings("/review ", a.composer.text());
    try std.testing.expect(!a.slashOpen());
    a.composer.set("/compact focus");
    try std.testing.expect(!a.slashOpen());
}

test "the model filter matches names, providers and ids" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    try std.testing.expect(a.modelMatches(a.models[0]));
    a.model_search.set("gpt");
    try std.testing.expect(!a.modelMatches(a.models[0]));
    try std.testing.expect(a.modelMatches(a.models[1]));
    try std.testing.expectEqual(@as(usize, 1), a.modelCount());
    a.model_search.set("openai");
    try std.testing.expect(a.modelMatches(a.models[1]));
    a.model_search.set("gemini");
    try std.testing.expect(a.modelMatches(a.models[2]));
}

test "a filter matches titles without case" {
    try std.testing.expect(contains("Native app client", "native"));
    try std.testing.expect(!contains("Native app client", "swarm"));
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test {
    _ = @import("client.zig");
    _ = @import("jsonx.zig");
    _ = @import("sse.zig");
    _ = @import("app.zig");
}
