//! The native app's view: a quiet sidebar, the conversation, and the
//! composer, drawn with nanoui.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const App = @import("app.zig").App;
const Item = @import("app.zig").Item;
const Tool = @import("app.zig").Tool;
const SessionInfo = @import("app.zig").SessionInfo;
const ModelInfo = @import("app.zig").ModelInfo;
const Permission = @import("app.zig").Permission;
const SwarmInfo = @import("app.zig").SwarmInfo;
const jsonx = @import("jsonx.zig");

const Color = ui.Color;

pub fn view(a: *App, c: *ui.Context) void {
    a.drain();
    shortcuts(a, c);
    const look = a.look;
    const root = ui.div(c).row().sizeFull().itemsStretch().bg(look.paper).clip();
    defer root.end();

    if (a.show_sidebar) {
        sidebar(a, c);
        _ = ui.div(c).w(1).h(c.size.h).bg(look.line).end();
    }

    main(a, c);

    const slash_open = a.slashOpen();
    if (slash_open) a.show_models = false;
    if (slash_open) {
        commandPanel(a, c);
    } else if (a.show_models) {
        modelPanel(a, c);
    }
    if (a.permissions.len > 0) approval(a, c);
    if (a.error_text.len > 0) toast(a, c);
}

fn shortcuts(a: *App, c: *ui.Context) void {
    // Copies a selection in the conversation even while the composer has
    // the focus but no selected text of its own. A text field's own
    // selection is left to its normal copy handling.
    if (c.selection.text.items.len > 0) {
        const field_selection = if (c.focused_text) |f| f.caret != f.anchor else false;
        if (!field_selection and c.shortcut(.{ .key = 'c', .cmd = true })) {
            c.clipboard.write(c.clipboard.ctx, c.selection.text.items);
        }
    }
    // Plain keys come through `key`; Enter never reaches the composer while
    // the slash menu is open, so it inserts the selected command instead of
    // submitting a bare "/".
    if (a.composer_focused and a.slashOpen() and !c.input.cmd and !c.input.ctrl and !c.input.alt) {
        if (c.input.key) |key| switch (key) {
            .up => {
                a.slashMove(-1);
                consumeKey(c);
                return;
            },
            .down => {
                a.slashMove(1);
                consumeKey(c);
                return;
            },
            .enter, .tab => if (a.slashCount() > 0) {
                a.chooseSlash();
                consumeKey(c);
                return;
            },
            .escape => {
                a.dismissSlash();
                consumeKey(c);
                return;
            },
            else => {},
        };
    }
    const s = c.input.shortcut orelse return;
    if (a.composer_focused and a.slashOpen() and !s.cmd and !s.ctrl and !s.alt) {
        switch (s.key) {
            ui.Shortcut.up => {
                a.slashMove(-1);
                consumeKey(c);
                return;
            },
            ui.Shortcut.down => {
                a.slashMove(1);
                consumeKey(c);
                return;
            },
            ui.Shortcut.enter, ui.Shortcut.tab => if (a.slashCount() > 0) {
                a.chooseSlash();
                consumeKey(c);
                return;
            },
            ui.Shortcut.escape => {
                a.dismissSlash();
                consumeKey(c);
                return;
            },
            else => {},
        }
    }
    if (s.cmd and s.key == 'n') {
        a.newChat();
        c.changed = true;
    } else if (s.cmd and s.key == 'r') {
        a.refresh();
        c.changed = true;
    } else if (s.cmd and s.key == 'k') {
        a.composer.focus();
        c.changed = true;
    } else if (s.cmd and s.key == '\\') {
        a.show_sidebar = !a.show_sidebar;
        c.changed = true;
    } else if (s.cmd and s.key == '[') {
        if (a.viewingSwarm()) a.backToParent();
        c.changed = true;
    } else if (s.key == ui.Shortcut.escape) {
        if (a.show_models) a.composer.focus();
        a.show_models = false;
        a.dismissSlash();
    }
}

fn consumeKey(c: *ui.Context) void {
    c.input.shortcut = null;
    c.input.key = null;
    c.shortcut_taken = true;
    c.changed = true;
}

fn sidebar(a: *App, c: *ui.Context) void {
    const look = a.look;
    const side = ui.div(c).w(a.sidebar_w).h(c.size.h).column().bg(look.sidebar);
    defer side.end();

    {
        const head = ui.div(c).column().wFull().px(14).pt(18).pb(10).gap(12);
        defer head.end();
        brand(a, c);
        search(a, c);
    }

    {
        const list = ui.div(c).column().wFull().h(@max(120, c.size.h - 145)).scrollY().px(8).pb(4);
        c.node(list.index).style.scrollbar = .{ .overlay = look.line };
        defer list.end();
        if (a.sessions.len == 0) {
            const empty = ui.div(c).wFull().p(10);
            defer empty.end();
            ui.text(c, if (a.creating) "Creating a conversation…" else "No conversations yet.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
        } else {
            const query = std.mem.trim(u8, a.search.text(), " \t\r\n");
            var groups: usize = 0;
            for (a.sessions, 0..) |s, i| {
                if (seenDirectory(a.sessions, i, s.cwd)) continue;
                var matches: usize = 0;
                for (a.sessions) |other| {
                    if (!sameDirectory(other.cwd, s.cwd)) continue;
                    if (sessionMatches(other, query)) matches += 1;
                }
                if (matches == 0) continue;
                directoryHeader(a, c, s.cwd, matches);
                {
                    const group_rows = ui.div(c).column().wFull().pl(40).gap(2);
                    defer group_rows.end();
                    for (a.sessions) |other| {
                        if (!sameDirectory(other.cwd, s.cwd) or !sessionMatches(other, query)) continue;
                        sessionRow(a, c, other);
                        swarmChildRows(a, c, other.id);
                    }
                }
                groups += 1;
            }
            if (groups == 0) {
                const empty = ui.div(c).wFull().p(10);
                defer empty.end();
                ui.text(c, "No conversations match.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
            }
        }
    }

    footer(a, c);
}

fn brand(a: *App, c: *ui.Context) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().itemsCenter().gap(9);
    defer row.end();
    {
        const mark = ui.div(c).size(28, 28).rounded(8).bg(look.theme.text).center();
        defer mark.end();
        ui.text(c, "oi", .{ .size = 13, .weight = .bold, .color = look.theme.background });
    }
    {
        const words = ui.div(c).column().gap(1).grow().clip();
        defer words.end();
        ui.text(c, "oi", .{ .size = 15, .weight = .semibold });
        ui.text(c, "a coding agent, on your desktop", .{ .size = 10.5, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 });
    }
    const plus = ui.div(c).size(26, 26).center().rounded(7).bg(look.raised).border(look.line).hover(look.hover).control();
    defer plus.end();
    c.addA11y(plus.index, .button, "New conversation", "", false, !a.creating);
    if (a.creating) c.node(plus.index).style.opacity = 0.45;
    ui.icon(c, "plus", .{ .size = 12, .weight = .semibold, .color = look.theme.text });
    if (!a.creating and plus.clicked()) a.newChat();
}

fn search(a: *App, c: *ui.Context) void {
    const look = a.look;
    const box = ui.div(c).row().wFull().h(30).px(9).itemsCenter().gap(6).rounded(8).bg(look.paper).border(look.line);
    defer box.end();
    ui.icon(c, "magnifyingglass", .{ .size = 11, .color = look.theme.muted });
    _ = ui.textField(c, &a.search, .{
        .placeholder = "Search conversations",
        .width = .fill,
        .size = 12,
        .bare = true,
        .color = look.theme.text,
    });
}

fn directoryHeader(a: *App, c: *ui.Context, path: []const u8, count: usize) void {
    const look = a.look;
    const head = ui.div(c).row().wFull().px(8).pt(9).pb(5).itemsCenter().gap(7);
    defer head.end();
    {
        const ic = ui.div(c).size(20, 20).rounded(5).bg(look.code).center();
        defer ic.end();
        ui.icon(c, "folder", .{ .size = 10.5, .color = look.theme.muted });
    }
    {
        // No clip inside a scrolling list: nanoui reuses the last scene
        // for a scroll only when its box holds no nested clips.
        const words = ui.div(c).column().grow().gap(0);
        defer words.end();
        ui.text(c, directoryTitle(path), .{ .size = 11.5, .weight = .semibold, .truncate = .ellipsis, .max_lines = 1 });
        ui.text(c, if (path.len > 0) path else "No folder", .{ .size = 9.5, .color = look.theme.muted, .truncate = .middle, .max_lines = 1 });
    }
    ui.textf(c, .{ .size = 10, .color = look.theme.muted, .tabular = true }, "{d}", .{count});
}

fn sessionRow(a: *App, c: *ui.Context, s: SessionInfo) void {
    const look = a.look;
    const selected = a.sessionSelected(s.id);
    const row = ui.div(c).wFull().column().p(8).rounded(8).bg(if (selected) look.selected else look.sidebar).hover(look.hover).control();
    defer row.end();
    if (row.clicked()) a.selectSession(s.id);
    const top = ui.div(c).row().wFull().itemsCenter().gap(5);
    {
        defer top.end();
        const tbox = ui.div(c).row().grow();
        defer tbox.end();
        ui.text(c, if (s.title.len > 0) s.title else "Untitled", .{
            .size = 12.5,
            .weight = if (selected) .medium else .regular,
            .color = look.theme.text,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
        if (s.running) {
            _ = ui.div(c).size(5, 5).roundedFull().bg(look.warning).end();
        }
    }
    const meta = ui.div(c).row().wFull().itemsCenter().gap(5);
    defer meta.end();
    ui.textf(c, .{ .size = 10, .color = look.theme.muted, .tabular = true }, "{d} events", .{s.events});
    if (s.running) {
        ui.text(c, "· working", .{ .size = 10, .color = look.warning });
    }
}

/// A parent's swarm child sessions, indented beneath its row. They come
/// from the daemon-wide list, so every conversation's swarms show up,
/// not only the selected one.
fn swarmChildRows(a: *App, c: *ui.Context, parent_id: []const u8) void {
    for (a.sidebar_swarms) |*s| {
        if (!std.mem.eql(u8, s.parent_id, parent_id)) continue;
        swarmChildRow(a, c, s);
    }
}

fn swarmChildRow(a: *App, c: *ui.Context, s: *SwarmInfo) void {
    const look = a.look;
    const openable = s.id.len > 0;
    const selected = openable and a.viewingSwarm() and std.mem.eql(u8, a.current.id, s.id);
    const running = std.mem.eql(u8, s.state, "running");
    const queued = std.mem.eql(u8, s.state, "queued");
    const failed = std.mem.eql(u8, s.state, "failed");
    const dot = if (queued) look.theme.muted else if (running) look.warning else if (failed) look.danger else if (s.stopped) look.warning else look.success;

    const row = ui.div(c).row().wFull().h(26).pl(10).pr(8).gap(6).itemsCenter().rounded(6).bg(if (selected) look.selected else look.sidebar).hover(look.hover);
    if (openable) _ = row.control();
    defer row.end();
    if (openable) c.addA11y(row.index, .button, "swarm session", s.description, selected, true);
    ui.icon(c, "person.2", .{ .size = 8.5, .color = if (selected) look.theme.accent else look.theme.muted });
    ui.text(c, "swarm", .{ .size = 9, .weight = .semibold, .color = if (selected) look.theme.accent else look.theme.muted });
    {
        const label = ui.div(c).row().grow();
        defer label.end();
        ui.text(c, if (s.description.len > 0) s.description else s.id, .{
            .size = 10.5,
            .weight = if (selected) .medium else .regular,
            .color = if (queued) look.theme.muted else look.theme.text,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
    }
    if (queued) {
        ui.text(c, "queued", .{ .size = 8.5, .color = look.theme.muted });
    } else {
        _ = ui.div(c).size(5, 5).roundedFull().bg(dot).end();
    }
    if (openable and row.clicked()) a.openSwarm(s.*);
}

fn footer(a: *App, c: *ui.Context) void {
    const look = a.look;
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
    const row = ui.div(c).row().wFull().h(38).px(12).itemsCenter().gap(6);
    defer row.end();
    const dot_color = switch (a.connection) {
        .live => look.success,
        .connecting => look.warning,
        .offline => look.danger,
    };
    _ = ui.div(c).size(6, 6).roundedFull().bg(dot_color).end();
    ui.text(c, switch (a.connection) {
        .live => "live",
        .connecting => "connecting",
        .offline => "offline",
    }, .{ .size = 10.5, .color = look.theme.muted });
    ui.spacer(c);
    if (a.version.len > 0) {
        if (std.mem.eql(u8, a.version, "dev")) {
            ui.text(c, "native", .{ .size = 10, .color = look.theme.muted });
        } else {
            ui.textf(c, .{ .size = 10, .color = look.theme.muted, .tabular = true }, "v{s}", .{a.version});
        }
    }
    const refresh = ui.div(c).size(22, 22).center().rounded(5).hover(look.hover).control();
    defer refresh.end();
    ui.icon(c, "arrow.clockwise", .{ .size = 10.5, .color = look.theme.muted });
    if (refresh.clicked()) a.refresh();
}

fn main(a: *App, c: *ui.Context) void {
    const look = a.look;
    const col = ui.div(c).column().grow().h(c.size.h).bg(look.paper);
    defer col.end();
    header(a, c);
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
    conversation(a, c);
    composer(a, c);
}

fn header(a: *App, c: *ui.Context) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().h(56).px(22).gap(12).itemsCenter();
    defer row.end();
    if (a.viewingSwarm()) {
        // A child session is read-only; the way out is always visible.
        const back = ui.div(c).row().h(28).maxW(190).px(8).gap(5).itemsCenter().rounded(7).bg(look.raised).border(look.line).hover(look.hover).control();
        defer back.end();
        c.addA11y(back.index, .button, "Back to the parent conversation", "", false, true);
        ui.icon(c, "chevron.left", .{ .size = 9, .color = look.theme.muted });
        ui.text(c, if (a.swarm_view_parent_title.len > 0) a.swarm_view_parent_title else "Back", .{
            .size = 11,
            .weight = .medium,
            .color = look.theme.text,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
        if (back.clicked()) a.backToParent();
    }
    {
        const title_col = ui.div(c).column().grow().gap(1).minW(80);
        defer title_col.end();
        {
            const title_row = ui.div(c).row().itemsCenter().gap(6);
            defer title_row.end();
            if (a.viewingSwarm()) {
                const tag = ui.div(c).h(18).px(5).rounded(4).bg(look.accent_soft).center();
                defer tag.end();
                ui.text(c, "swarm", .{ .size = 9.5, .weight = .semibold, .color = look.theme.accent });
            }
            ui.text(c, a.currentTitle(), .{ .size = 14, .weight = .semibold, .truncate = .ellipsis, .max_lines = 1 });
        }
        {
            const where = ui.div(c).row().itemsCenter().gap(4);
            defer where.end();
            ui.icon(c, "folder", .{ .size = 10, .color = look.theme.muted });
            ui.text(c, (if (a.current.cwd.len > 0) a.current.cwd else a.project_dir), .{
                .size = 10.5,
                .color = look.theme.muted,
                .truncate = .middle,
                .max_lines = 1,
            });
        }
    }
    statusPill(a, c);
    if (a.current.running) {
        const stop = ui.div(c).row().h(28).px(10).gap(5).itemsCenter().rounded(7).bg(look.raised).border(look.line).hover(look.hover).control();
        defer stop.end();
        ui.icon(c, "stop.fill", .{ .size = 9, .color = look.theme.danger });
        ui.text(c, "Stop", .{ .size = 11.5, .weight = .medium });
        if (stop.clicked()) a.stop();
    }
    // The width toggle sits at the far right so it is always in the same
    // place, whether or not a Stop button is showing.
    {
        const toggle = ui.div(c).size(28, 28).center().rounded(7).hover(look.hover).control();
        defer toggle.end();
        c.addA11y(toggle.index, .button, if (a.show_sidebar) "Hide sidebar, widen the conversation" else "Show sidebar", "", false, true);
        ui.icon(c, "sidebar.left", .{ .size = 12, .color = look.theme.muted });
        if (toggle.clicked()) {
            a.show_sidebar = !a.show_sidebar;
            c.changed = true;
        }
    }
}

fn statusPill(a: *App, c: *ui.Context) void {
    const look = a.look;
    const pill = ui.div(c).row().h(24).px(8).gap(5).itemsCenter().roundedFull().bg(look.code);
    defer pill.end();
    const color = if (a.current.running) look.warning else switch (a.connection) {
        .live => look.success,
        .connecting => look.warning,
        .offline => look.danger,
    };
    _ = ui.div(c).size(5, 5).roundedFull().bg(color).end();
    ui.text(c, if (a.current.running) "working" else switch (a.connection) {
        .live => "ready",
        .connecting => "connecting",
        .offline => "offline",
    }, .{ .size = 10.5, .color = look.theme.muted });
}

fn modelChip(a: *App, c: *ui.Context) void {
    const look = a.look;
    const chip = ui.div(c).row().h(28).px(9).gap(6).itemsCenter().rounded(7).bg(look.raised).border(look.line).hover(look.hover).control();
    defer chip.end();
    const m = a.modelForCurrent();
    const color = if (m.len > 0) look.theme.accent else look.theme.muted;
    _ = ui.div(c).size(5, 5).roundedFull().bg(color).end();
    ui.text(c, a.modelLabel(), .{ .size = 11.5, .weight = .medium, .truncate = .ellipsis, .max_lines = 1 });
    ui.icon(c, "chevron.down", .{ .size = 9, .color = look.theme.muted });
    if (chip.clicked()) {
        a.dismissSlash();
        a.toggleModels();
    }
}

fn conversation(a: *App, c: *ui.Context) void {
    const look = a.look;
    const scroll = ui.div(c).grow().wFull().column().scrollY().itemsCenter().px(24).py(22);
    c.node(scroll.index).style.selectable = true;
    c.node(scroll.index).style.follow_end = true;
    c.node(scroll.index).style.scrollbar = .{ .overlay = look.line };
    defer scroll.end();

    // With the sidebar hidden the conversation takes all the room.
    const thread = ui.div(c).column().wFull().maxW(if (a.show_sidebar) 780 else c.size.w - 48).gap(20);
    defer thread.end();

    if (a.current.loading) {
        centered(c, "Loading conversation…", look);
        return;
    }
    if (a.current.items.items.len == 0 and a.swarms.len == 0) {
        if (a.viewingSwarm()) {
            centered(c, if (a.current.loading or a.current.running) "Waiting for the swarm's first message…" else "This swarm session has no messages.", look);
            return;
        }
        welcome(a, c);
        return;
    }
    for (a.current.items.items) |*item| {
        switch (item.*) {
            .user => |u| userMessage(a, c, u.text, u.steer),
            .assistant => |*x| assistantMessage(a, c, x),
            .tool => |*t| toolCard(a, c, t),
            .note => |n| noteLine(a, c, n.text, n.tone),
            .turn => |t| turnLine(a, c, t),
        }
    }
    swarmSection(a, c);
    _ = ui.div(c).h(2).wFull().end();
}

/// Swarm sessions of this conversation. They sit beside `items`, so a
/// history reload (at every turn end) never loses a running one or its
/// report, and several can be shown at once.
fn swarmSection(a: *App, c: *ui.Context) void {
    if (a.swarms.len == 0) return;
    const look = a.look;
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(7).pt(2);
        defer head.end();
        ui.icon(c, "person.2", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Swarms", .{ .size = 11, .weight = .semibold, .color = look.theme.muted });
        const active = a.activeSwarms();
        if (active > 0) {
            ui.textf(c, .{ .size = 10, .color = look.warning, .tabular = true }, "{d} active", .{active});
        }
        ui.spacer(c);
        if (active > 0) {
            const stop = ui.div(c).row().h(22).px(8).gap(4).itemsCenter().rounded(6).bg(look.raised).border(look.line).hover(look.hover).control();
            defer stop.end();
            ui.icon(c, "stop.fill", .{ .size = 8, .color = look.danger });
            ui.text(c, "Stop all", .{ .size = 10, .color = look.theme.muted });
            if (stop.clicked()) a.stopAllSwarms();
        }
    }
    // Opening a swarm replaces the list this loop walks, so do it after the
    // frame's cards have been built.
    var open: ?usize = null;
    for (a.swarms, 0..) |*s, i| {
        if (swarmCard(a, c, s)) open = i;
    }
    if (open) |i| {
        if (i < a.swarms.len) a.openSwarm(a.swarms[i]);
    }
}

/// Draws one swarm card; true when its Open button was clicked.
fn swarmCard(a: *App, c: *ui.Context, s: *SwarmInfo) bool {
    const look = a.look;
    const running = std.mem.eql(u8, s.state, "running");
    const queued = std.mem.eql(u8, s.state, "queued");
    const failed = std.mem.eql(u8, s.state, "failed");
    const state_color = if (queued) look.theme.muted else if (running) look.warning else if (failed) look.danger else if (s.stopped) look.warning else look.success;
    const state_label = if (s.stopped) "stopped" else if (s.state.len > 0) s.state else "running";
    var open_clicked = false;

    const card = ui.div(c).column().wFull().rounded(10).bg(look.raised).border(look.line).hover(look.hover);
    defer card.end();
    var toggle_clicked = false;
    {
        const top = ui.div(c).row().wFull().p(10).itemsCenter().gap(8);
        defer top.end();
        {
            const ic = ui.div(c).size(24, 24).rounded(6).bg(look.code).center();
            defer ic.end();
            ui.icon(c, "person.2", .{ .size = 11, .color = look.theme.muted });
        }
        ui.text(c, "swarm", .{ .size = 11.5, .weight = .semibold });
        if (s.id.len > 0) {
            const short = s.id[0..@min(s.id.len, 14)];
            ui.text(c, short, .{ .size = 10.5, .mono = true, .color = look.theme.muted });
            const open = ui.div(c).row().h(20).px(6).gap(3).itemsCenter().rounded(5).bg(look.code).hover(look.hover).control();
            defer open.end();
            c.addA11y(open.index, .button, "Open the swarm session", "", false, true);
            ui.icon(c, "arrow.up.right", .{ .size = 7.5, .color = look.theme.muted });
            ui.text(c, "Open", .{ .size = 9.5, .color = look.theme.muted });
            if (open.clicked()) open_clicked = true;
        }
        {
            const pill = ui.div(c).row().h(20).px(6).gap(4).itemsCenter().roundedFull().bg(look.code);
            defer pill.end();
            _ = ui.div(c).size(5, 5).roundedFull().bg(state_color).end();
            ui.text(c, state_label, .{ .size = 9.5, .color = look.theme.muted });
        }
        ui.spacer(c);
        if (running or queued) {
            const stop = ui.div(c).size(22, 22).center().rounded(5).hover(look.hover).control();
            defer stop.end();
            c.addA11y(stop.index, .button, "Stop swarm", "", false, true);
            ui.icon(c, "stop.fill", .{ .size = 9, .color = look.danger });
            if (stop.clicked()) a.stopSwarm(s.*);
        }
        if (s.report.len > 0) {
            const toggle = ui.div(c).size(22, 22).center().rounded(5).hover(look.hover).control();
            defer toggle.end();
            c.addA11y(toggle.index, .button, if (s.expanded) "Hide the swarm report" else "Show the swarm report", "", false, true);
            ui.icon(c, if (s.expanded) "chevron.up" else "chevron.down", .{ .size = 9, .color = look.theme.muted });
            toggle_clicked = toggle.clicked();
        }
    }
    {
        const body = ui.div(c).column().wFull().px(10).pb(10).gap(6);
        defer body.end();
        ui.text(c, s.description, .{ .size = 12, .color = look.theme.text, .wrap = true, .leading = 1.35 });
        if (queued) {
            ui.text(c, "waiting for a free sub-agent slot", .{ .size = 10, .color = look.theme.muted });
        } else if (running) {
            ui.text(c, "shares this working tree and branch · changes are live", .{ .size = 10, .color = look.theme.muted });
        }
        if (failed and s.err.len > 0) {
            ui.text(c, s.err, .{ .size = 10.5, .color = look.danger, .wrap = true, .max_lines = 4 });
        }
        if (s.report.len > 0) {
            if (s.expanded) {
                _ = ui.div(c).h(1).wFull().bg(look.line).end();
                ui.markdown.view(c, s.report, .{ .size = 12.5, .wrap = true, .leading = 1.45 }, .{
                    .code_background = look.code,
                    .code_color = look.theme.text,
                });
            } else {
                const preview = ui.div(c).row().wFull().gap(5);
                defer preview.end();
                ui.text(c, "reply", .{ .size = 9.5, .weight = .semibold, .color = look.theme.muted });
                ui.text(c, jsonx.firstLine(s.report, 240), .{
                    .size = 11,
                    .color = look.theme.muted,
                    .truncate = .ellipsis,
                    .max_lines = 2,
                });
            }
        }
        if (s.report.len > 0 or s.tokens_in > 0) {
            const meta = ui.div(c).row().wFull().itemsCenter().gap(7);
            defer meta.end();
            if (s.tokens_in > 0) {
                ui.textf(c, .{ .size = 9.5, .color = look.theme.muted, .tabular = true }, "{d} in · {d} out", .{ s.tokens_in, s.tokens_out });
            }
            if (s.cost > 0) ui.textf(c, .{ .size = 9.5, .color = look.theme.muted, .tabular = true }, "${d:.3}", .{s.cost});
            if (s.stop_reason.len > 0) ui.text(c, s.stop_reason, .{ .size = 9.5, .color = look.theme.muted });
        }
    }
    if (toggle_clicked) s.expanded = !s.expanded;
    return open_clicked;
}

fn welcome(a: *App, c: *ui.Context) void {
    const look = a.look;
    const box = ui.div(c).column().wFull().itemsCenter().py(44).gap(12);
    defer box.end();
    {
        const mark = ui.div(c).size(46, 46).rounded(12).bg(look.theme.text).center();
        defer mark.end();
        ui.text(c, "oi", .{ .size = 20, .weight = .bold, .color = look.theme.background });
    }
    ui.text(c, "What should we build?", .{ .size = 25, .weight = .semibold, .tracking = -0.4 });
    ui.text(c, (if (a.current.cwd.len > 0) a.current.cwd else a.project_dir), .{
        .size = 11.5,
        .color = look.theme.muted,
        .truncate = .middle,
        .max_lines = 1,
    });
    const row = ui.div(c).row().wFull().gap(8).itemsCenter().pt(8).justifyCenter();
    defer row.end();
    for ([_][]const u8{
        "Explain this repository",
        "Find a bug worth fixing",
        "Add a feature and test it",
    }) |suggestion| {
        if (ui.button(c, suggestion, .{ .variant = .secondary, .size = 11.5 }).clicked) {
            a.composer.set(suggestion);
            a.composer.focus();
        }
    }
}

fn userMessage(a: *App, c: *ui.Context, text: []const u8, steer: bool) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().justifyEnd();
    defer row.end();
    const bubble = ui.div(c).column().maxW(640).p(12).rounded(14).bg(look.bubble).border(look.bubble_line);
    defer bubble.end();
    if (steer) ui.text(c, "steer", .{ .size = 9.5, .weight = .semibold, .color = look.theme.muted });
    ui.text(c, text, .{ .size = 14, .wrap = true, .leading = 1.45, .color = look.theme.text });
}

fn assistantMessage(a: *App, c: *ui.Context, x: *@import("app.zig").Assistant) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().itemsStart().gap(10);
    defer row.end();
    avatar(c, look);
    const col = ui.div(c).column().grow().gap(7);
    defer col.end();
    if (x.thinking.items.len > 0) thinkingBlock(a, c, x);
    if (x.text.items.len > 0) {
        ui.markdown.view(c, x.text.items, .{ .size = 14, .wrap = true, .leading = 1.5 }, .{
            .code_background = look.code,
            .code_color = look.theme.text,
        });
    }
}

const ThinkingPreview = struct {
    text: []const u8,
    cut: bool,
};

/// The last non-empty line of the thinking, its tail if very long. It is
/// what a collapsed block shows while the model is still reasoning.
fn thinkingPreview(s: []const u8) ThinkingPreview {
    var end = s.len;
    while (true) {
        while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == '\t' or s[end - 1] == '\r' or s[end - 1] == '\n')) end -= 1;
        if (end == 0) return .{ .text = "", .cut = false };
        var start = end;
        while (start > 0 and s[start - 1] != '\n') start -= 1;
        const line = std.mem.trim(u8, s[start..end], " \t\r");
        if (line.len > 0) {
            if (line.len > 180) {
                var from = line.len - 180;
                while (from < line.len and (line[from] & 0xC0) == 0x80) from += 1;
                return .{ .text = line[from..], .cut = true };
            }
            return .{ .text = line, .cut = false };
        }
        end = start;
    }
}

fn thinkingBlock(a: *App, c: *ui.Context, x: *@import("app.zig").Assistant) void {
    const look = a.look;
    const card = ui.div(c).column().wFull().rounded(9).bg(look.code).border(look.line);
    defer card.end();
    {
        const head = ui.div(c).row().wFull().h(30).px(9).itemsCenter().gap(7).hover(look.hover).control();
        defer head.end();
        ui.icon(c, "lightbulb", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Thinking", .{ .size = 11.5, .weight = .medium, .color = look.theme.text });
        if (x.thinking_open) {
            ui.spacer(c);
        } else {
            const preview = thinkingPreview(x.thinking.items);
            // No clip here: a clip inside the conversation's scroll box
            // would keep nanoui from reusing the last scene while scrolling.
            const box = ui.div(c).row().grow();
            defer box.end();
            if (preview.text.len > 0) {
                const style = ui.TextStyle{ .size = 11, .italic = true, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 };
                if (preview.cut) ui.textf(c, style, "…{s}", .{preview.text}) else ui.text(c, preview.text, style);
            }
        }
        ui.icon(c, if (x.thinking_open) "chevron.up" else "chevron.down", .{ .size = 9, .color = look.theme.muted });
        if (head.clicked()) x.thinking_open = !x.thinking_open;
    }
    if (x.thinking_open) {
        _ = ui.div(c).h(1).wFull().bg(look.line).end();
        {
            // No nested scroll: the conversation's own scroll stays
            // reusable while a thinking block is open.
            const body = ui.div(c).wFull().p(9);
            defer body.end();
            ui.text(c, x.thinking.items, .{ .size = 12.5, .italic = true, .wrap = true, .leading = 1.45, .color = look.theme.muted });
        }
    }
}

fn avatar(c: *ui.Context, look: @import("theme.zig").Look) void {
    const mark = ui.div(c).size(24, 24).rounded(7).bg(look.theme.text).center();
    defer mark.end();
    ui.text(c, "oi", .{ .size = 10, .weight = .bold, .color = look.theme.background });
}

fn toolCard(a: *App, c: *ui.Context, t: *Tool) void {
    const look = a.look;
    const card = ui.div(c).column().wFull().rounded(10).bg(look.raised).border(look.line).hover(look.hover);
    defer card.end();
    {
        const top = ui.div(c).row().wFull().p(10).itemsCenter().gap(8);
        defer top.end();
        {
            const ic = ui.div(c).size(24, 24).rounded(6).bg(look.code).center();
            defer ic.end();
            ui.icon(c, iconFor(t.name), .{ .size = 11, .color = look.theme.muted });
        }
        ui.text(c, t.name, .{ .size = 11.5, .weight = .semibold, .mono = true });
        {
            // Constrain the preview so a long command cannot push the
            // activity/dot/chevron out of the card.
            const pbox = ui.div(c).row().grow().itemsCenter();
            defer pbox.end();
            ui.text(c, t.preview, .{
                .size = 11.5,
                .mono = true,
                .color = look.theme.muted,
                .truncate = .middle,
                .max_lines = 1,
            });
        }
        ui.spacer(c);
        if (t.activity.len > 0 and !t.done) {
            ui.text(c, t.activity, .{ .size = 10.5, .color = look.warning, .truncate = .ellipsis, .max_lines = 1 });
        }
        _ = ui.div(c).size(6, 6).roundedFull().bg(if (!t.done) look.warning else if (t.is_error) look.danger else look.success).end();
        ui.icon(c, if (t.expanded) "chevron.up" else "chevron.down", .{ .size = 9, .color = look.theme.muted });
    }
    if (card.clicked()) t.expanded = !t.expanded;
    if (t.expanded) {
        _ = ui.div(c).h(1).wFull().bg(look.line).end();
        {
            const out = ui.div(c).wFull().p(11).bg(look.code).rounded(10);
            defer out.end();
            if (t.output.items.len == 0) {
                ui.text(c, if (t.done) "No output." else "Running…", .{ .size = 11.5, .mono = true, .color = look.theme.muted });
            } else {
                ui.text(c, t.output.items, .{ .size = 11.5, .mono = true, .wrap = true, .leading = 1.35, .color = if (t.is_error) look.danger else look.theme.text });
            }
        }
    }
}

fn noteLine(a: *App, c: *ui.Context, text: []const u8, tone: @import("app.zig").NoteTone) void {
    const look = a.look;
    const color = switch (tone) {
        .info => look.theme.muted,
        .failure => look.danger,
        .success => look.success,
    };
    const row = ui.div(c).row().wFull().justifyCenter();
    defer row.end();
    ui.text(c, text, .{ .size = 11.5, .color = color, .wrap = true });
}

fn turnLine(a: *App, c: *ui.Context, t: @import("app.zig").Turn) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().justifyEnd().itemsCenter().gap(8);
    defer row.end();
    if (t.cost > 0) {
        ui.textf(c, .{ .size = 10, .color = look.theme.muted, .tabular = true }, "${d:.3}", .{t.cost});
    }
    ui.textf(c, .{ .size = 10, .color = look.theme.muted, .tabular = true }, "{d} in · {d} out", .{ t.tokens_in, t.tokens_out });
    if (t.stop.len > 0) ui.text(c, t.stop, .{ .size = 10, .color = look.theme.muted });
}

fn composer(a: *App, c: *ui.Context) void {
    if (a.viewingSwarm()) {
        swarmViewComposer(a, c);
        return;
    }
    const look = a.look;
    const wrap = ui.div(c).column().wFull().itemsCenter().px(24).pt(8).pb(16);
    defer wrap.end();
    const card = ui.div(c).column().wFull().maxW(if (a.show_sidebar) 820 else c.size.w - 48).p(11).gap(7).rounded(14).bg(look.raised).border(look.line).shadowMd();
    defer card.end();
    if (c.rects.get(c.node(card.index).id)) |r| {
        a.composer_x = r.x;
        a.composer_y = r.y;
    }
    const field = ui.textField(c, &a.composer, .{
        // A bare text area still uses a rounded clip, which cuts the caret
        // at the first line. The multiline text field has no radius when
        // bare, so the caret keeps its full height.
        .placeholder = "Ask oi to build, fix, or explain…",
        .width = .fill,
        .size = 14,
        .line_height = 20,
        .multiline = true,
        .max_lines = 8,
        .bare = true,
        .color = look.theme.text,
        .placeholder_color = look.theme.muted,
    });
    a.composer_focused = field.focused;
    if (field.submitted and (!a.slashOpen() or a.slashCount() == 0)) a.submit();
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer row.end();
    modelChip(a, c);
    const typed = std.mem.trim(u8, a.composer.text(), " \t\r\n").len > 0;
    if (a.queuedCount() > 0) {
        ui.textf(c, .{ .size = 10.5, .color = look.warning, .tabular = true }, "{d} queued · sends when the session is free", .{a.queuedCount()});
    } else if (a.activeSwarms() > 0) {
        ui.textf(c, .{ .size = 10.5, .color = look.theme.muted, .tabular = true }, "{d} swarm{s} active · reports join this conversation", .{ a.activeSwarms(), if (a.activeSwarms() == 1) "" else "s" });
    } else if (a.current.loading) {
        ui.text(c, "loading…", .{ .size = 10.5, .color = look.theme.muted });
    } else if (a.current.running) {
        ui.text(c, "↵ queue · ⇧↵ new line · / commands", .{ .size = 10.5, .color = look.theme.muted });
    } else {
        ui.text(c, "↵ send · ⇧↵ new line · / commands", .{ .size = 10.5, .color = look.theme.muted });
    }
    ui.spacer(c);
    if (a.current.running) {
        // Enter (or the queue hint above) still queues a prompt; the only
        // button here is Stop, never Stop and Send together.
        const stop = ui.div(c).size(30, 30).roundedFull().bg(look.theme.text).center().control();
        defer stop.end();
        ui.icon(c, "stop.fill", .{ .size = 11, .color = look.theme.background });
        if (stop.clicked()) a.stop();
    } else {
        const ready = !a.creating and !a.current.loading and typed;
        const send = ui.div(c).size(30, 30).roundedFull().bg(if (ready) look.theme.accent else look.code).center().control();
        defer send.end();
        ui.icon(c, "arrow.up", .{ .size = 13, .weight = .semibold, .color = if (ready) look.theme.accent_text else look.theme.muted });
        if (ready and send.clicked()) a.submit();
    }
}

fn swarmViewComposer(a: *App, c: *ui.Context) void {
    const look = a.look;
    const wrap = ui.div(c).column().wFull().itemsCenter().px(24).pt(8).pb(16);
    defer wrap.end();
    const card = ui.div(c).row().wFull().maxW(if (a.show_sidebar) 820 else c.size.w - 48).p(11).gap(10).itemsCenter().rounded(14).bg(look.raised).border(look.line).shadowMd();
    defer card.end();
    {
        const ic = ui.div(c).size(28, 28).rounded(7).bg(look.code).center();
        defer ic.end();
        ui.icon(c, "person.2", .{ .size = 12, .color = look.theme.muted });
    }
    {
        const words = ui.div(c).column().grow().gap(1);
        defer words.end();
        ui.text(c, "Reading a swarm session", .{ .size = 11.5, .weight = .semibold });
        ui.text(c, "Read-only · the parent conversation keeps running in the background", .{
            .size = 10,
            .color = look.theme.muted,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
    }
    if (ui.button(c, "Back to parent", .{ .variant = .secondary, .size = 11.5 }).clicked) a.backToParent();
}

fn menuLeft(a: *App, c: *ui.Context, width: f32) f32 {
    const base = if (a.composer_x > 0) a.composer_x + 11 else (if (a.show_sidebar) a.sidebar_w + 1 else 0) + 24;
    const left = (if (a.show_sidebar) a.sidebar_w + 1 else 0) + 12;
    return std.math.clamp(base, left, @max(left, c.size.w - width - 12));
}

fn menuTop(a: *App, c: *ui.Context, height: f32) f32 {
    const card_y = if (a.composer_y > 0) a.composer_y else c.size.h - 130;
    return @max(64, card_y - height - 8);
}

fn modelPanel(a: *App, c: *ui.Context) void {
    const look = a.look;
    {
        const overlay = ui.div(c).fixed().sizeFull().occlude().layer(8);
        defer overlay.end();
        if (overlay.clicked()) {
            a.show_models = false;
            a.composer.focus();
        }
    }

    const query = std.mem.trim(u8, a.model_search.text(), " \t\r\n");
    const count = a.modelCount();
    const width: f32 = 348;
    const row_count = @max(count, 1);
    const list_h: f32 = @min(@as(f32, @floatFromInt(row_count)) * 40, 280);
    const panel_h = 14 + 24 + 6 + 30 + 6 + list_h;
    const panel = ui.div(c).fixed().offset(menuLeft(a, c, width), menuTop(a, c, panel_h)).w(width).h(panel_h).column().p(7).gap(6).rounded(12).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer panel.end();
    {
        const title = ui.div(c).row().wFull().h(24).px(7).itemsCenter().gap(6);
        defer title.end();
        ui.text(c, "Model", .{ .size = 11, .weight = .semibold, .color = look.theme.muted });
        ui.spacer(c);
        ui.text(c, "for the next turn", .{ .size = 10, .color = look.theme.muted });
    }
    {
        const search_box = ui.div(c).row().wFull().h(30).px(8).itemsCenter().gap(5).rounded(7).bg(look.code).border(look.line);
        defer search_box.end();
        ui.icon(c, "magnifyingglass", .{ .size = 10.5, .color = look.theme.muted });
        _ = ui.textField(c, &a.model_search, .{
            .placeholder = "Filter models",
            .width = .fill,
            .size = 11.5,
            .bare = true,
            .color = look.theme.text,
            .placeholder_color = look.theme.muted,
        });
        if (query.len > 0) {
            const clear = ui.div(c).size(18, 18).center().rounded(4).hover(look.hover).control();
            defer clear.end();
            ui.icon(c, "xmark", .{ .size = 8, .color = look.theme.muted });
            if (clear.clicked()) {
                a.model_search.clear();
                a.model_search.focus();
            }
        }
    }

    const list = ui.div(c).column().wFull().h(list_h).scrollY();
    c.node(list.index).style.scrollbar = .{ .overlay = look.line };
    defer list.end();
    if (count == 0) {
        const empty = ui.div(c).row().wFull().h(40).px(8).itemsCenter();
        defer empty.end();
        ui.text(c, if (query.len > 0) "No matching models" else "No models available", .{ .size = 11.5, .color = look.theme.muted });
        return;
    }
    for (a.models) |m| {
        if (!a.modelMatches(m)) continue;
        const selected = std.mem.eql(u8, m.id, a.modelForCurrent());
        const row = ui.div(c).row().wFull().h(40).px(8).rounded(7).itemsCenter().gap(8).bg(if (selected) look.selected else look.raised).hover(look.hover).control();
        defer row.end();
        _ = ui.div(c).size(6, 6).roundedFull().bg(if (m.connected) look.success else look.theme.border).end();
        {
            const col = ui.div(c).column().grow().gap(1).clip();
            defer col.end();
            ui.text(c, if (m.name.len > 0) m.name else m.id, .{ .size = 12, .weight = .medium, .truncate = .ellipsis, .max_lines = 1 });
            ui.text(c, if (m.provider.len > 0) m.provider else m.id, .{ .size = 10, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 });
        }
        if (selected) ui.icon(c, "checkmark", .{ .size = 10, .color = look.theme.accent });
        if (row.clicked()) a.chooseModel(m.id);
    }
}

fn commandPanel(a: *App, c: *ui.Context) void {
    const look = a.look;
    // A click outside the menu dismisses it, but the composer below stays
    // live: clicking there moves the caret without closing the menu.
    const above = if (a.composer_y > 0) a.composer_y else c.size.h;
    {
        const overlay = ui.div(c).fixed().offset(0, 0).w(c.size.w).h(above).occlude().layer(8);
        defer overlay.end();
        if (overlay.clicked()) a.dismissSlash();
    }
    const query = a.slashQuery();
    const count = a.slashCount();
    if (count > 0) a.slash_index = @min(a.slash_index, count - 1);
    const width: f32 = 460;
    const row_count = @max(count, 1);
    const list_h: f32 = @min(@as(f32, @floatFromInt(row_count)) * 44, 264);
    const panel_h = 14 + 28 + list_h;
    const panel = ui.div(c).fixed().offset(menuLeft(a, c, width), menuTop(a, c, panel_h)).w(width).h(panel_h).column().p(7).rounded(12).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer panel.end();
    {
        const title = ui.div(c).row().wFull().h(28).px(7).itemsCenter().gap(6);
        defer title.end();
        ui.text(c, "Slash commands", .{ .size = 11, .weight = .semibold, .color = look.theme.muted });
        ui.spacer(c);
        ui.text(c, "↑↓ choose · ↵ insert · esc close", .{ .size = 10, .color = look.theme.muted });
    }

    const list = ui.div(c).column().wFull().h(list_h).scrollY();
    c.node(list.index).style.scrollbar = .{ .overlay = look.line };
    defer list.end();
    if (count == 0) {
        const empty = ui.div(c).row().wFull().h(44).px(8).itemsCenter();
        defer empty.end();
        ui.text(c, "No matching commands", .{ .size = 11.5, .color = look.theme.muted });
        return;
    }
    var shown: usize = 0;
    for (a.commands) |cmd| {
        if (!commandMatches(cmd.name, query)) continue;
        const selected = shown == a.slash_index;
        const row = ui.div(c).row().wFull().h(44).px(8).rounded(7).itemsCenter().gap(9).bg(if (selected) look.selected else look.raised).hover(look.hover).control();
        defer row.end();
        {
            const col = ui.div(c).column().grow().gap(1).clip();
            defer col.end();
            ui.textf(c, .{ .size = 12, .mono = true, .weight = .medium }, "/{s}", .{cmd.name});
            if (cmd.description.len > 0) ui.text(c, cmd.description, .{ .size = 10.5, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 });
        }
        if (selected) ui.icon(c, "return", .{ .size = 10, .color = look.theme.accent });
        if (row.clicked()) a.chooseCommand(cmd.name);
        shown += 1;
    }
}

fn commandMatches(name: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    return std.ascii.startsWithIgnoreCase(name, query) or containsIgnoreCase(name, query);
}

fn approval(a: *App, c: *ui.Context) void {
    const look = a.look;
    const p = a.permissions[0];
    {
        const overlay = ui.div(c).fixed().sizeFull().bg(Color.black.alpha(0.34)).occlude().layer(10);
        defer overlay.end();
        const center = ui.div(c).sizeFull().column().center().p(24);
        defer center.end();
        const card = ui.div(c).column().wFull().maxW(620).p(18).gap(12).rounded(14).bg(look.raised).border(look.line).shadowLg();
        defer card.end();

        {
            const top = ui.div(c).row().wFull().itemsCenter().gap(9);
            defer top.end();
            {
                const warn = ui.div(c).size(28, 28).rounded(8).bg(look.accent_soft).center();
                defer warn.end();
                ui.icon(c, "exclamationmark.shield", .{ .size = 14, .color = look.warning });
            }
            {
                const words = ui.div(c).column().grow().gap(1);
                defer words.end();
                ui.text(c, "Approval needed", .{ .size = 15, .weight = .semibold });
                ui.text(c, if (p.tool.len > 0) p.tool else p.agent, .{ .size = 10.5, .color = look.theme.muted });
            }
            ui.spacer(c);
            if (a.permissions.len > 1) {
                ui.textf(c, .{ .size = 10, .color = look.theme.muted }, "1 of {d}", .{a.permissions.len});
            }
        }
        ui.text(c, p.summary, .{ .size = 13, .wrap = true, .leading = 1.45 });
        if (p.command.len > 0) {
            const cmd = ui.div(c).wFull().p(10).rounded(8).bg(look.code);
            defer cmd.end();
            ui.text(c, p.command, .{ .size = 11.5, .mono = true, .wrap = true, .max_lines = 8, .color = look.theme.text });
        }
        if (p.diff.len > 0) {
            const diff = ui.div(c).wFull().p(10).rounded(8).bg(look.code);
            defer diff.end();
            ui.text(c, p.diff, .{ .size = 11, .mono = true, .wrap = true, .max_lines = 10, .color = look.theme.text });
        }
        if (p.rules.len > 0) {
            const rules = ui.div(c).row().wFull().gap(5);
            defer rules.end();
            for (p.rules) |r| ui.text(c, r, .{ .size = 10, .mono = true, .color = look.theme.muted });
        }
        {
            const actions = ui.div(c).row().wFull().itemsCenter().gap(8).justifyEnd().pt(2);
            defer actions.end();
            if (ui.button(c, "Reject", .{ .variant = .secondary }).clicked) a.answer("reject");
            ui.spacer(c);
            if (ui.button(c, "Always allow", .{ .variant = .ghost }).clicked) a.answer("always");
            if (ui.button(c, "Allow", .{ .variant = .primary }).clicked) a.answer("allow");
        }
    }
}

fn toast(a: *App, c: *ui.Context) void {
    const look = a.look;
    const w = @min(560, c.size.w - 48);
    const x = @max(24, (c.size.w - w) / 2);
    const box = ui.div(c).fixed().offset(x, 66).w(w).row().itemsCenter().gap(9).p(10).rounded(10).bg(look.raised).border(look.danger.alpha(0.45)).shadowMd().layer(12);
    defer box.end();
    ui.icon(c, "exclamationmark.circle", .{ .size = 13, .color = look.danger });
    {
        // A wrapping text directly in the row could be squeezed to zero
        // width by the close button; give it the row's free space.
        const words = ui.div(c).row().grow();
        defer words.end();
        ui.text(c, a.error_text, .{ .size = 11.5, .wrap = true, .color = look.theme.text, .max_lines = 3 });
    }
    const xb = ui.div(c).size(20, 20).center().rounded(5).hover(look.hover).control();
    defer xb.end();
    ui.icon(c, "xmark", .{ .size = 9, .color = look.theme.muted });
    if (xb.clicked()) a.clearError();
}

fn centered(c: *ui.Context, text: []const u8, look: @import("theme.zig").Look) void {
    const box = ui.div(c).column().sizeFull().center().gap(8);
    defer box.end();
    ui.text(c, text, .{ .size = 12, .color = look.theme.muted });
}

fn iconFor(name: []const u8) []const u8 {
    const en = std.mem.eql;
    if (en(u8, name, "read")) return "doc.text";
    if (en(u8, name, "write") or en(u8, name, "edit")) return "pencil";
    if (en(u8, name, "bash")) return "terminal";
    if (en(u8, name, "grep") or en(u8, name, "glob")) return "magnifyingglass";
    if (en(u8, name, "web_fetch") or en(u8, name, "web_search")) return "globe";
    if (en(u8, name, "agent")) return "person.2";
    return "wrench.and.screwdriver";
}

fn sameDirectory(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn seenDirectory(sessions: []const SessionInfo, upto: usize, cwd: []const u8) bool {
    for (sessions[0..upto]) |s| if (sameDirectory(s.cwd, cwd)) return true;
    return false;
}

fn sessionMatches(s: SessionInfo, query: []const u8) bool {
    if (query.len == 0) return true;
    return containsIgnoreCase(s.title, query) or containsIgnoreCase(s.cwd, query);
}

fn directoryTitle(path: []const u8) []const u8 {
    if (path.len == 0) return "No folder";
    const b = std.fs.path.basename(path);
    return if (b.len > 0) b else path;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
