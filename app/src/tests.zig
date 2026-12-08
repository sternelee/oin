const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const app_mod = @import("app.zig");
const view = @import("view.zig");
const client_mod = @import("client.zig");
const App = app_mod.App;
const parseSwarmCommand = app_mod.parseSwarmCommand;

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
    // The demo ends with swarm cards; start at the top of the conversation.
    t.scroll(700, 400, 4000);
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
    t.scroll(700, 400, 4000);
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
    a.composer.set("look at the retry loop next");
    a.submit();
    try std.testing.expectEqual(@as(usize, 1), a.queuedCount());
    try std.testing.expectEqualStrings("look at the retry loop next", a.queued.items[0].text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "/swarm is a command, not a queued prompt" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    a.composer.set("/swarm fix the retry loop");
    a.submit();
    // It never becomes a prompt in the queue, also while a turn runs.
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "swarm subcommands parse as the terminal's do" {
    try std.testing.expect(parseSwarmCommand("/swarmy") == null);
    try std.testing.expect(parseSwarmCommand("swarm fix") == null);
    try std.testing.expect(parseSwarmCommand("/swarm") != null);
    try std.testing.expect(parseSwarmCommand("/swarm status") != null);
    try std.testing.expectEqualStrings("fix the tests", parseSwarmCommand("/swarm fix the tests").?.start);
    try std.testing.expectEqualStrings("all", parseSwarmCommand("/swarm stop").?.stop);
    try std.testing.expectEqualStrings("s_abc", parseSwarmCommand("/swarm stop s_abc").?.stop);
}

test "a swarm typed before a conversation exists waits for it" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.creating = true;
    a.composer.set("/swarm review the merge code");
    a.submit();
    try std.testing.expectEqual(@as(usize, 1), a.pending_swarms.items.len);
    try std.testing.expectEqualStrings("/swarm review the merge code", a.pending_swarms.items[0]);
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
}

test "several swarms fit beside one another and keep their reports" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.applySwarms(
        \\{"swarms":[
        \\{"id":"s_a","request_id":"q_a","state":"done","description":"first task","report":"first report","tokens_in":10,"tokens_out":2,"stop_reason":"end_turn"},
        \\{"id":"s_b","request_id":"q_b","state":"running","description":"second task"}
        \\],"queued":[]}
    );
    try std.testing.expectEqual(@as(usize, 2), a.swarms.len);
    try std.testing.expectEqual(@as(usize, 1), a.activeSwarms());
    try std.testing.expectEqualStrings("first report", a.swarms[0].report);
    try std.testing.expect(a.swarms[0].expanded);
    try std.testing.expect(!a.swarms[1].expanded);
    // A running swarm and a finished one stay in their start order.
    a.applySwarms(
        \\{"swarms":[
        \\{"id":"s_a","request_id":"q_a","state":"done","description":"first task","report":"first report"},
        \\{"id":"s_b","request_id":"q_b","state":"done","description":"second task","report":"second report"}
        \\],"queued":[]}
    );
    try std.testing.expectEqual(@as(usize, 0), a.activeSwarms());
    try std.testing.expectEqualStrings("second report", a.swarms[1].report);
}

test "a queued swarm is shown until it starts" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.applySwarms(
        \\{"swarms":[],"queued":[{"request_id":"q_waiting","description":"waiting task"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), a.swarms.len);
    try std.testing.expectEqualStrings("queued", a.swarms[0].state);
    try std.testing.expectEqual(@as(usize, 1), a.activeSwarms());
}

test "swarm cards show every concurrent session and its reply" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try std.testing.expect(t.containsText("Review the conflict resolver in src/subagent.zig"));
    try std.testing.expect(t.containsText("Add an HTTP route for swarm sessions"));
    try std.testing.expect(t.containsText("The resolver runs one per file"));
    try std.testing.expect(t.containsText("Stop all"));
}

test "a swarm opens as its own read-only conversation and goes back" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    const parent = try std.testing.allocator.dupe(u8, a.current.id);
    defer std.testing.allocator.free(parent);
    try std.testing.expect(a.swarms.len > 0);
    const description = try std.testing.allocator.dupe(u8, a.swarms[0].description);
    defer std.testing.allocator.free(description);
    const child = try std.testing.allocator.dupe(u8, a.swarms[0].id);
    defer std.testing.allocator.free(child);
    a.openSwarm(a.swarms[0]);
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expectEqualStrings(child, a.current.id);
    try std.testing.expectEqualStrings(description, a.currentTitle());
    try std.testing.expect(a.current.items.items.len > 0);
    // Sending into a swarm view is refused; the composer stays untouched.
    a.composer.set("hello");
    a.submit();
    try std.testing.expect(a.error_text.len > 0);
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    a.backToParent();
    try std.testing.expect(!a.viewingSwarm());
    try std.testing.expectEqualStrings(parent, a.current.id);
    try std.testing.expect(a.swarms.len > 0);
}

test "the sidebar keeps the parent selected while a swarm is open" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    const parent = try std.testing.allocator.dupe(u8, a.current.id);
    defer std.testing.allocator.free(parent);
    a.openSwarm(a.swarms[0]);
    try std.testing.expect(a.sessionSelected(parent));
    a.backToParent();
    try std.testing.expect(a.sessionSelected(parent));
}

test "clicking Open switches to the swarm conversation and Back returns" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try t.clickText("Open");
    t.frame();
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expect(t.containsText("Reading a swarm session"));
    try std.testing.expect(t.containsText("Back to parent"));
    try t.clickText("Back to parent");
    t.frame();
    try std.testing.expect(!a.viewingSwarm());
    try std.testing.expect(t.containsText("Swarms"));
}

test "swarm starts go out at once, without a prompt queue" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    var client = try client_mod.Client.create(std.testing.allocator, undefined, "http://127.0.0.1:1", "");
    defer client.deinit();
    a.client = client;

    a.composer.set("/swarm first task");
    a.submit();
    a.composer.set("/swarm second task");
    a.submit();

    // Both are start requests, in order, sent beside the running turn.
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqual(@as(usize, 2), client.pending.items.len);
    try std.testing.expectEqualStrings("first task", client.pending.items[0].swarm.task);
    try std.testing.expectEqualStrings("second task", client.pending.items[1].swarm.task);
    try std.testing.expectEqualStrings("s1", client.pending.items[0].swarm.sid);
    try std.testing.expectEqual(@as(usize, 2), a.swarm_outbox.items.len);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "swarm sessions are listed under their parent and open from the sidebar" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var rows: usize = 0;
    var target: ?ui.Rect = null;
    for (els.items) |e| {
        if (!std.mem.eql(u8, e.label, "swarm session")) continue;
        rows += 1;
        if (std.mem.indexOf(u8, e.value, "Review the conflict") != null) target = e.rect;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
    const r = target orelse return error.TestUnexpectedResult;
    t.click(r.x + 20, r.y + r.h / 2);
    t.frame();
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expectEqualStrings("s_demo_swarm_a", a.current.id);
}

test "a failed startup health check does not raise a toast" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.onHealth(.{ .kind = .health, .status = 0 });
    try std.testing.expectEqual(@as(usize, 0), a.error_text.len);
    try std.testing.expectEqual(app_mod.Connection.offline, a.connection);
}

test "the error toast shows its message" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.setError("Cannot reach oi serve. Is it running?");
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    var found = false;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| {
            if (std.mem.indexOf(u8, tx.str, "Cannot reach oi serve") != null and n.rect.w > 100) found = true;
        },
        else => {},
    };
    try std.testing.expect(found);
}

test "a running turn shows Stop, not a send arrow" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.current.running = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    var arrows: usize = 0;
    var stops: usize = 0;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |ic| {
            if (std.mem.eql(u8, ic.name, "arrow.up")) arrows += 1;
            if (std.mem.eql(u8, ic.name, "stop.fill")) stops += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 0), arrows);
    try std.testing.expect(stops >= 1);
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
