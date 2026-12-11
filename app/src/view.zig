//! The native app's view, aligned with the web client (`web/src/`): the
//! same sidebar of projects, topbar, timeline, home hero, composer and
//! inline approvals, drawn with nanoui.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const App = @import("app.zig").App;
const Item = @import("app.zig").Item;
const User = @import("app.zig").User;
const Tool = @import("app.zig").Tool;
const SessionInfo = @import("app.zig").SessionInfo;
const ModelInfo = @import("app.zig").ModelInfo;
const ModelTab = @import("app.zig").ModelTab;
const SwarmInfo = @import("app.zig").SwarmInfo;
const Look = @import("theme.zig").Look;
const theme = @import("theme.zig");
const jsonx = @import("jsonx.zig");
const app_mod = @import("app.zig");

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

    // Menus and dialogs layer above the shell.
    if (a.show_project_menu) projectPanel(a, c);
    if (a.slashOpen()) {
        a.show_models = false;
        commandPanel(a, c);
    } else if (a.show_models) {
        modelPanel(a, c);
    }
    if (a.rewind_target != null) rewindDialog(a, c);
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
        if (a.rewind_target != null) {
            a.cancelRewind();
            c.changed = true;
        } else if (a.show_models or a.show_project_menu or a.session_menu or a.message_menu != null) {
            if (a.show_models) a.composer.focus();
            a.closeMenus();
            c.changed = true;
        } else if (a.slashOpen()) {
            a.dismissSlash();
        }
    }
}

fn consumeKey(c: *ui.Context) void {
    c.input.shortcut = null;
    c.input.key = null;
    c.shortcut_taken = true;
    c.changed = true;
}

/// The oi mark on a quiet tile, like the web client's `.app-icon`.
fn appIcon(a: *App, c: *ui.Context, size: f32, radius: f32) void {
    const look = a.look;
    const tile = ui.div(c).size(size, size).rounded(radius).bg(look.hover).center();
    defer tile.end();
    theme.mark(c, look, size * 0.58);
}

/// A quiet icon button (`.btn.btn-icon.btn-quiet` in the web client).
fn iconButton(a: *App, c: *ui.Context, icon: []const u8, label: []const u8, danger: bool) bool {
    const look = a.look;
    const btn = ui.div(c).size(28, 28).center().rounded(6).hover(if (danger) look.danger_bg else look.hover).control();
    defer btn.end();
    c.addA11y(btn.index, .button, label, "", false, true);
    ui.icon(c, icon, .{ .size = 12, .color = if (danger) look.danger else look.theme.muted });
    return btn.clicked();
}

/// A primary button (`--solid`: near-black on light, near-white on dark).
fn solidButton(a: *App, c: *ui.Context, title: []const u8, full_width: bool, enabled: bool) bool {
    const look = a.look;
    const base = ui.div(c).row().h(30);
    var box = if (full_width) base.wFull() else base;
    const btn = box
        .px(12)
        .itemsCenter()
        .justifyCenter()
        .rounded(6)
        .bg(if (enabled) look.solid else look.hover)
        .hover(if (enabled) look.solid_hover else look.hover)
        .control();
    defer btn.end();
    c.addA11y(btn.index, .button, title, "", false, enabled);
    ui.text(c, title, .{ .size = 12.5, .weight = .semibold, .color = if (enabled) look.solid_text else look.theme.muted });
    return enabled and btn.clicked();
}

// ── sidebar ─────────────────────────────────────────────────────────────

fn sidebar(a: *App, c: *ui.Context) void {
    const look = a.look;
    const side = ui.div(c).w(a.sidebar_w).h(c.size.h).column().bg(look.sidebar);
    defer side.end();

    {
        // `.sidebar-head`: the mark and the name, with room for traffic lights.
        const head = ui.div(c).row().wFull().h(58).px(14).itemsCenter().gap(9);
        defer head.end();
        appIcon(a, c, 30, 8);
        ui.text(c, "oi", .{ .size = 17, .weight = .bold, .color = look.heading, .tracking = -0.3 });
        ui.spacer(c);
    }

    {
        // `.sidebar-actions`: New session across the top.
        const actions = ui.div(c).wFull().px(12).pb(8);
        defer actions.end();
        const disabled = a.creating or a.viewingSwarm();
        const new = ui.div(c)
            .row()
            .wFull()
            .h(32)
            .px(10)
            .itemsCenter()
            .gap(7)
            .rounded(6)
            .border(look.line)
            .bg(if (disabled) look.sidebar else look.raised)
            .hover(look.hover)
            .control();
        defer new.end();
        c.addA11y(new.index, .button, "New session", "", false, !disabled);
        if (disabled) c.node(new.index).style.opacity = 0.45;
        ui.icon(c, "square.and.pencil", .{ .size = 12, .color = look.theme.muted });
        ui.text(c, if (a.creating) "Starting…" else "New session", .{ .size = 13, .weight = .medium, .color = look.heading });
        if (!disabled and new.clicked()) a.newChat();
    }

    {
        const list = ui.div(c).column().wFull().grow().px(10).pb(10);
        c.node(list.index).style.scrollbar = .{ .overlay = look.line_strong };
        defer list.end();
        {
            const head = ui.div(c).row().wFull().px(6).pt(4).pb(5).itemsCenter();
            defer head.end();
            ui.text(c, "Projects", .{ .size = 11.5, .weight = .medium, .color = look.theme.muted });
            ui.spacer(c);
            const add_box = ui.div(c).size(24, 24).center().rounded(5).hover(look.hover).control();
            defer add_box.end();
            c.addA11y(add_box.index, .button, "Add project", "", false, true);
            ui.icon(c, "folder", .{ .size = 11, .color = look.theme.muted });
            if (add_box.clicked()) addProjectFlow(a);
        }

        if (a.sessions.len == 0 and a.projects.len == 0) {
            const empty = ui.div(c).column().wFull().px(6).gap(4);
            defer empty.end();
            ui.text(c, "No projects yet.", .{ .size = 12.5, .color = look.theme.muted });
            const add = ui.div(c).control();
            defer add.end();
            ui.text(c, "Add a project", .{
                .size = 12.5,
                .color = look.primary,
            });
            if (add.clicked()) addProjectFlow(a);
        } else {
            var groups: usize = 0;
            // Registered projects first, then any directory a session ran in
            // that is not registered yet (as the web client groups by cwd).
            for (a.projects) |p| {
                if (projectSessions(a, p.path, null)) |count| {
                    if (count > 0 or p.sessions == 0) {
                        projectGroup(a, c, p.path, p.name, count);
                        groups += 1;
                    }
                }
            }
            for (a.sessions, 0..) |s, i| {
                if (seenDirectory(a.sessions, i, s.cwd)) continue;
                if (hasProject(a, s.cwd)) continue;
                var count: usize = 0;
                for (a.sessions) |other| if (sameDirectory(other.cwd, s.cwd)) {
                    count += 1;
                };
                projectGroup(a, c, s.cwd, "", count);
                groups += 1;
            }
            if (groups == 0) {
                const empty = ui.div(c).wFull().p(10);
                defer empty.end();
                ui.text(c, "No conversations yet.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
            }
        }
    }

    footer(a, c);
}

fn addProjectFlow(a: *App) void {
    const picked = nanoui.dialog.open(a.gpa, .{
        .title = "Add project",
        .button = "Add",
        .files = false,
        .directories = true,
        .multiple = false,
    }) catch return;
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(a.gpa, paths);
    if (paths.len == 0) return;
    a.addProject(paths[0]);
}

fn hasProject(a: *App, path: []const u8) bool {
    for (a.projects) |p| if (std.mem.eql(u8, p.path, path)) return true;
    return false;
}

/// How many sessions belong to `cwd` (all of them; the app has no sidebar
/// search box, so every project lists its conversations as the web does).
fn projectSessions(a: *App, cwd: []const u8, query: ?[]const u8) ?usize {
    var count: usize = 0;
    for (a.sessions) |s| {
        if (!sameDirectory(s.cwd, cwd)) continue;
        if (query) |q| if (!sessionMatches(s, q)) continue;
        count += 1;
    }
    return count;
}

const PREVIEW: usize = 6;

fn projectGroup(a: *App, c: *ui.Context, path: []const u8, name: []const u8, count: usize) void {
    const look = a.look;
    const open = !a.projectCollapsed(path);
    const shown_name = if (name.len > 0) name else directoryTitle(path);

    {
        const row = ui.div(c).row().wFull().h(28).itemsCenter().rounded(6).hover(look.hover).control();
        defer row.end();
        const trigger = ui.div(c).row().grow().hFull().px(6).itemsCenter().gap(4).control();
        defer trigger.end();
        c.addA11y(trigger.index, .button, shown_name, if (open) "collapse" else "expand", open, true);
        ui.icon(c, if (open) "chevron.down" else "chevron.right", .{ .size = 9.5, .color = look.faint });
        ui.text(c, shown_name, .{ .size = 13.5, .weight = .semibold, .color = look.heading, .truncate = .ellipsis, .max_lines = 1 });
        if (trigger.clicked()) a.setProjectOpen(path, !open);
        if (!open and a.projectNeedsApproval(path)) {
            _ = ui.div(c).size(6, 6).roundedFull().bg(look.warning).end();
        }
        if (!open and count > 0) {
            const badge = ui.div(c).h(18).px(6).roundedFull().bg(look.hover).center();
            defer badge.end();
            ui.textf(c, .{ .size = 10.5, .weight = .medium, .color = look.theme.muted, .tabular = true }, "{d}", .{count});
        }
        ui.spacer(c);
        // Hover actions take the count's place: new session here, and more.
        if (row.hovered() or open) {
            if (iconButton(a, c, "square.and.pencil", "New session in project", false)) a.startDraft(path);
            if (iconButton(a, c, "ellipsis", "Project actions", false)) {
                removeProjectConfirm(a, path);
            }
        } else {
            _ = ui.div(c).w(56).h(1).end();
        }
    }

    if (!open) {
        _ = ui.div(c).h(4).wFull().end();
        return;
    }

    const body = ui.div(c).column().wFull().pl(14).gap(1).pb(4);
    defer body.end();
    if (count == 0) {
        const empty = ui.div(c).wFull().px(6).py(3);
        defer empty.end();
        ui.text(c, "No sessions", .{ .size = 12.5, .color = look.faint });
    }
    var visible: usize = 0;
    for (a.sessions) |s| {
        if (!sameDirectory(s.cwd, path)) continue;
        const active = a.sessionSelected(s.id);
        if (visible < PREVIEW or active) {
            sessionRow(a, c, s);
            swarmChildRows(a, c, s.id);
        }
        visible += 1;
    }
    if (count > PREVIEW) {
        const more = ui.div(c).row().wFull().px(6).py(4).control();
        defer more.end();
        ui.text(c, "Show all sessions", .{ .size = 11.5, .color = look.faint });
        if (more.clicked()) a.setProjectOpen(path, true);
    }
}

fn removeProjectConfirm(a: *App, path: []const u8) void {
    if (a.demo) return;
    const r = nanoui.dialog.message(.{
        .title = "Remove project from list?",
        .detail = path,
        .kind = .warning,
        .buttons = &.{ "Remove", "Cancel" },
    });
    if (r.button == 0) a.removeProject(path);
}

fn sessionRow(a: *App, c: *ui.Context, s: SessionInfo) void {
    const look = a.look;
    const selected = a.sessionSelected(s.id);
    const row = ui.div(c)
        .row()
        .wFull()
        .h(28)
        .px(8)
        .itemsCenter()
        .gap(6)
        .rounded(6)
        .bg(if (selected) look.selected else look.sidebar)
        .hover(if (selected) look.selected_hover else look.hover)
        .control();
    defer row.end();
    if (row.clicked()) a.selectSession(s.id);
    const title_box = ui.div(c).row().grow().itemsCenter();
    defer title_box.end();
    ui.text(c, if (s.title.len > 0) s.title else "Untitled", .{
        .size = 13,
        .weight = if (selected) .medium else .regular,
        .color = if (selected) look.selected_text else look.theme.muted,
        .truncate = .ellipsis,
        .max_lines = 1,
    });
    ui.spacer(c);
    if (a.needsApproval(s.id)) {
        _ = ui.div(c).size(6, 6).roundedFull().bg(look.warning).end();
        return;
    }
    if (s.running) {
        _ = ui.div(c).size(6, 6).roundedFull().bg(look.primary).end();
        return;
    }
    var buf: [24]u8 = undefined;
    const now = a.nowNs();
    const ago = app_mod.relativeTimeBuf(&buf, now, s.created_ns);
    if (ago.len > 0) {
        ui.text(c, ago, .{ .size = 11, .color = if (selected) look.selected_text else look.faint, .tabular = true });
    }
}

/// A parent's swarm child sessions, indented beneath its row.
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
    const dot = if (queued) look.faint else if (running) look.warning else if (failed) look.danger else if (s.stopped) look.warning else look.success;

    const row = ui.div(c).row().wFull().h(26).pl(8).pr(8).gap(6).itemsCenter().rounded(6).bg(if (selected) look.selected else look.sidebar).hover(look.hover);
    if (openable) _ = row.control();
    defer row.end();
    if (openable) c.addA11y(row.index, .button, "swarm session", s.description, selected, true);
    ui.icon(c, "person.2", .{ .size = 9, .color = if (selected) look.selected_text else look.theme.muted });
    ui.text(c, "swarm", .{ .size = 9.5, .weight = .semibold, .color = if (selected) look.selected_text else look.theme.muted });
    {
        const label = ui.div(c).row().grow();
        defer label.end();
        ui.text(c, if (s.description.len > 0) s.description else s.id, .{
            .size = 11,
            .weight = if (selected) .medium else .regular,
            .color = if (queued) look.faint else if (selected) look.selected_text else look.theme.text,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
    }
    if (queued) {
        ui.text(c, "queued", .{ .size = 9.5, .color = look.faint });
    } else {
        _ = ui.div(c).size(5, 5).roundedFull().bg(dot).end();
    }
    if (openable and row.clicked()) a.openSwarm(s.*);
}

fn footer(a: *App, c: *ui.Context) void {
    const look = a.look;
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
    const row = ui.div(c).row().wFull().h(38).px(14).itemsCenter().gap(6);
    defer row.end();
    _ = ui.div(c).size(7, 7).roundedFull().bg(switch (a.connection) {
        .live => look.success,
        .connecting => look.warning,
        .offline => look.faint,
    }).end();
    ui.text(c, switch (a.connection) {
        .live => "connected",
        .connecting => "reconnecting",
        .offline => "offline",
    }, .{ .size = 11.5, .color = look.theme.muted });
    ui.spacer(c);
    if (a.version.len > 0) {
        if (std.mem.eql(u8, a.version, "dev")) {
            ui.text(c, "native", .{ .size = 11, .color = look.theme.muted });
        } else {
            ui.textf(c, .{ .size = 11, .color = look.theme.muted, .tabular = true }, "{s}", .{a.version});
        }
    }
    if (iconButton(a, c, "arrow.clockwise", "Refresh", false)) a.refresh();
}

// ── main shell & topbar ─────────────────────────────────────────────────

fn main(a: *App, c: *ui.Context) void {
    const look = a.look;
    const col = ui.div(c).column().grow().h(c.size.h).bg(look.paper);
    defer col.end();
    header(a, c);
    // A draft (or a session still being created) shows the web client's
    // home hero with its project picker. A failed session list leaves the
    // app on that same page rather than a blank conversation.
    const no_conversation = a.current.id.len == 0 and !a.viewingSwarm();
    if (a.drafting or a.creating or no_conversation) {
        // The hero owns the composer's single placement, centered below
        // the headline.
        homeHero(a, c);
        return;
    }
    conversation(a, c);
    if (a.viewingSwarm()) {
        swarmViewComposer(a, c);
    } else {
        // Approvals sit inline above the composer, as on the web.
        if (a.permissions.len > 0) approvals(a, c);
        composer(a, c, false);
    }
}

fn header(a: *App, c: *ui.Context) void {
    const look = a.look;
    const top = ui.div(c).column().wFull();
    defer top.end();
    {
        const row = ui.div(c).row().wFull().h(56).px(20).gap(10).itemsCenter();
        defer row.end();
        if (a.viewingSwarm()) {
            const back = ui.div(c).row().h(28).maxW(190).px(8).gap(5).itemsCenter().rounded(6).border(look.line).bg(look.raised).hover(look.hover).control();
            defer back.end();
            c.addA11y(back.index, .button, "Back to the parent conversation", "", false, true);
            ui.icon(c, "chevron.left", .{ .size = 9, .color = look.theme.muted });
            ui.text(c, if (a.swarm_view_parent_title.len > 0) a.swarm_view_parent_title else "Back", .{
                .size = 11.5,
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
                    const tag = ui.div(c).h(17).px(5).rounded(4).bg(look.accent_soft).center();
                    defer tag.end();
                    ui.text(c, "swarm", .{ .size = 9.5, .weight = .semibold, .color = look.primary_text });
                }
                ui.text(c, a.currentTitle(), .{ .size = 14.5, .weight = .semibold, .color = look.heading, .truncate = .ellipsis, .max_lines = 1 });
            }
            if (a.current.cwd.len > 0 or a.viewingSwarm() or a.current.id.len > 0) {
                ui.text(c, (if (a.current.cwd.len > 0) a.current.cwd else a.project_dir), .{
                    .size = 11,
                    .mono = true,
                    .color = look.faint,
                    .truncate = .middle,
                    .max_lines = 1,
                });
            }
        }
        if (a.current.running) {
            const stop = ui.div(c).row().h(28).px(9).gap(5).itemsCenter().rounded(6).bg(look.danger_bg).border(look.danger_line).hover(look.danger_bg).control();
            defer stop.end();
            ui.icon(c, "stop.fill", .{ .size = 9, .color = look.danger });
            ui.text(c, "Stop", .{ .size = 12, .weight = .medium, .color = look.danger });
            if (stop.clicked()) a.stop();
        }
        if (a.current.id.len > 0 and !a.viewingSwarm()) {
            const more = ui.div(c).size(30, 30).center().rounded(6).hover(look.hover).control();
            defer more.end();
            c.addA11y(more.index, .button, "Session actions", "", false, true);
            ui.icon(c, "ellipsis", .{ .size = 12, .color = look.theme.muted });
            if (more.clicked()) a.session_menu = !a.session_menu;
            if (a.session_menu) sessionMenu(a, c);
        }
        {
            const toggle = ui.div(c).size(30, 30).center().rounded(6).hover(look.hover).control();
            defer toggle.end();
            c.addA11y(toggle.index, .button, if (a.show_sidebar) "Hide sidebar" else "Show sidebar", "", false, true);
            ui.icon(c, "sidebar.left", .{ .size = 12, .color = look.theme.muted });
            if (toggle.clicked()) {
                a.show_sidebar = !a.show_sidebar;
                c.changed = true;
            }
        }
    }
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
}

fn sessionMenu(a: *App, c: *ui.Context) void {
    const look = a.look;
    const overlay = ui.div(c).fixed().sizeFull().occlude().layer(8);
    defer overlay.end();
    if (overlay.clicked()) a.session_menu = false;

    const menu = ui.div(c).fixed().offset(@max(12, c.size.w - 200), 52).w(184).column().p(5).gap(1).rounded(8).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer menu.end();
    {
        const export_btn = ui.div(c).row().wFull().px(9).py(7).itemsCenter().gap(8).rounded(6).hover(look.accent_soft).control();
        defer export_btn.end();
        c.addA11y(export_btn.index, .button, "Export checkpoint", "", false, true);
        ui.icon(c, "square.and.arrow.up", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Export checkpoint", .{ .size = 12.5, .color = look.theme.text });
        if (export_btn.clicked()) a.exportCheckpoint();
    }
    {
        const reload = ui.div(c).row().wFull().px(9).py(7).itemsCenter().gap(8).rounded(6).hover(look.accent_soft).control();
        defer reload.end();
        c.addA11y(reload.index, .button, "Reload", "", false, true);
        ui.icon(c, "arrow.clockwise", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Reload", .{ .size = 12.5, .color = look.theme.text });
        if (reload.clicked()) a.reloadSession();
    }
}

// ── conversation & timeline ─────────────────────────────────────────────

fn conversation(a: *App, c: *ui.Context) void {
    const look = a.look;
    const wrap = ui.div(c).grow().wFull().column().px(0).py(0);
    defer wrap.end();
    const scroll = ui.div(c).grow().wFull().column().scrollY().itemsCenter().px(24).py(22);
    c.node(scroll.index).style.selectable = true;
    c.node(scroll.index).style.follow_end = true;
    c.node(scroll.index).style.scrollbar = .{ .overlay = look.line_strong };
    defer scroll.end();

    if (a.current.loading) {
        centered(c, "Loading conversation…", look);
        return;
    }
    if (a.current.items.items.len == 0 and a.swarms.len == 0) {
        if (a.viewingSwarm()) {
            centered(c, if (a.current.running) "Waiting for the swarm's first message…" else "This swarm session has no messages.", look);
            return;
        }
        // An empty new session shows the web client's home hero instead.
        if (a.current.id.len > 0 and !a.current.running and a.swarms.len == 0) {
            emptySession(a, c);
            return;
        }
        centered(c, "Nothing here yet. Send the first message below.", look);
        return;
    }

    const thread = ui.div(c).column().wFull().maxW(768).gap(14);
    defer thread.end();

    if (a.current.error_text.len > 0) {
        ui.text(c, a.current.error_text, .{ .size = 13, .color = look.danger, .wrap = true });
    }

    var last_is_live = false;
    for (a.current.items.items, 0..) |*item, i| {
        switch (item.*) {
            .user => |u| userMessage(a, c, i, u),
            .assistant => |*x| assistantMessage(a, c, x),
            .tool => |*t| toolCard(a, c, t),
            .note => |n| noteLine(a, c, n.text, n.tone),
            .turn => |t| turnLine(a, c, t),
        }
        if (i == a.current.items.items.len - 1) {
            last_is_live = switch (item.*) {
                .assistant => |x| x.open,
                .tool => |t| !t.done,
                else => false,
            };
        }
    }
    swarmSection(a, c);
    if (a.current.running and !last_is_live) {
        const row = ui.div(c).row().itemsCenter().gap(6).pt(2).pb(4);
        defer row.end();
        _ = ui.div(c).size(6, 6).roundedFull().bg(look.primary).end();
        ui.text(c, "working", .{ .size = 12.5, .color = look.theme.muted });
    }
    _ = ui.div(c).h(6).wFull().end();

    // The floating "back to the latest" button, centered in the conversation
    // column (accounting for the sidebar) and above the composer.
    if (!ui.scrollAtEnd(c, scroll.index)) {
        const left = if (a.show_sidebar) a.sidebar_w + 1 else 0;
        const x = @max(left + 16, left + (c.size.w - left - 32) / 2);
        const btn = ui.div(c)
            .fixed()
            .offset(x, @max(72, a.composer_y - 46))
            .size(32, 32)
            .roundedFull()
            .bg(look.raised)
            .border(look.line)
            .shadowSm()
            .center()
            .control();
        defer btn.end();
        c.addA11y(btn.index, .button, "Scroll to the latest", "", false, true);
        ui.icon(c, "chevron.down", .{ .size = 12, .color = look.theme.muted });
        if (btn.clicked()) ui.scrollToEnd(c, scroll.index);
    }
}

fn emptySession(a: *App, c: *ui.Context) void {
    const look = a.look;
    const box = ui.div(c).column().wFull().maxW(768).itemsCenter().py(60).gap(10);
    defer box.end();
    ui.text(c, "Nothing here yet", .{ .size = 20, .weight = .bold, .color = look.heading });
    ui.text(c, "Send the first message below to start this conversation.", .{ .size = 13.5, .color = look.theme.muted });
}

/// Swarm sessions of this conversation, kept beside the timeline items.
fn swarmSection(a: *App, c: *ui.Context) void {
    if (a.swarms.len == 0) return;
    const look = a.look;
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(7).pt(6);
        defer head.end();
        ui.icon(c, "person.2", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Swarms", .{ .size = 12, .weight = .semibold, .color = look.theme.muted });
        const active = a.activeSwarms();
        if (active > 0) {
            ui.textf(c, .{ .size = 11, .color = look.warning, .tabular = true }, "{d} active", .{active});
        }
        ui.spacer(c);
        if (active > 0) {
            const stop = ui.div(c).row().h(24).px(8).gap(4).itemsCenter().rounded(6).bg(look.raised).border(look.line).hover(look.hover).control();
            defer stop.end();
            ui.icon(c, "stop.fill", .{ .size = 8, .color = look.danger });
            ui.text(c, "Stop all", .{ .size = 11, .color = look.theme.muted });
            if (stop.clicked()) a.stopAllSwarms();
        }
    }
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
    const state_color = if (queued) look.faint else if (running) look.warning else if (failed) look.danger else if (s.stopped) look.warning else look.success;
    const state_label = if (s.stopped) "stopped" else if (s.state.len > 0) s.state else "running";
    var open_clicked = false;

    const card = ui.div(c).column().wFull().rounded(12).bg(look.raised).border(look.line).hover(look.hover);
    defer card.end();
    var toggle_clicked = false;
    {
        const top = ui.div(c).row().wFull().p(10).itemsCenter().gap(8);
        defer top.end();
        {
            const ic = ui.div(c).size(26, 26).rounded(6).bg(look.hover).center();
            defer ic.end();
            ui.icon(c, "person.2", .{ .size = 11, .color = look.theme.muted });
        }
        ui.text(c, "swarm", .{ .size = 12.5, .weight = .semibold, .color = look.heading });
        if (s.id.len > 0) {
            const short = s.id[0..@min(s.id.len, 14)];
            ui.text(c, short, .{ .size = 10.5, .mono = true, .color = look.faint });
            const open = ui.div(c).row().h(22).px(7).gap(3).itemsCenter().rounded(6).bg(look.hover).hover(look.accent_soft).control();
            defer open.end();
            c.addA11y(open.index, .button, "Open the swarm session", "", false, true);
            ui.icon(c, "arrow.up.right", .{ .size = 8, .color = look.theme.muted });
            ui.text(c, "Open", .{ .size = 10.5, .color = look.theme.muted });
            if (open.clicked()) open_clicked = true;
        }
        {
            const pill = ui.div(c).row().h(20).px(7).gap(4).itemsCenter().roundedFull().bg(look.hover);
            defer pill.end();
            _ = ui.div(c).size(5, 5).roundedFull().bg(state_color).end();
            ui.text(c, state_label, .{ .size = 10, .color = look.theme.muted });
        }
        ui.spacer(c);
        if (running or queued) {
            if (iconButton(a, c, "stop.fill", "Stop swarm", true)) a.stopSwarm(s.*);
        }
        if (s.report.len > 0) {
            const toggle = ui.div(c).size(24, 24).center().rounded(6).hover(look.hover).control();
            defer toggle.end();
            c.addA11y(toggle.index, .button, if (s.expanded) "Hide the swarm report" else "Show the swarm report", "", false, true);
            ui.icon(c, if (s.expanded) "chevron.up" else "chevron.down", .{ .size = 9, .color = look.theme.muted });
            toggle_clicked = toggle.clicked();
        }
    }
    {
        const body = ui.div(c).column().wFull().px(11).pb(11).gap(6);
        defer body.end();
        ui.text(c, s.description, .{ .size = 13, .color = look.heading, .wrap = true, .leading = 1.4 });
        if (queued) {
            ui.text(c, "waiting for a free sub-agent slot", .{ .size = 11, .color = look.faint });
        } else if (running) {
            ui.text(c, "shares this working tree and branch · changes are live", .{ .size = 11, .color = look.faint });
        }
        if (failed and s.err.len > 0) {
            ui.text(c, s.err, .{ .size = 11.5, .color = look.danger, .wrap = true, .max_lines = 4 });
        }
        if (s.report.len > 0) {
            if (s.expanded) {
                _ = ui.div(c).h(1).wFull().bg(look.line).end();
                markdownBody(a, c, s.report);
            } else {
                const preview = ui.div(c).row().wFull().gap(5);
                defer preview.end();
                ui.text(c, "reply", .{ .size = 10, .weight = .semibold, .color = look.theme.muted });
                ui.text(c, jsonx.firstLine(s.report, 240), .{
                    .size = 11.5,
                    .color = look.theme.muted,
                    .truncate = .ellipsis,
                    .max_lines = 2,
                });
            }
        }
        if (s.report.len > 0 or s.tokens_in > 0) {
            const meta = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer meta.end();
            if (s.tokens_in > 0) {
                var b1: [16]u8 = undefined;
                var b2: [16]u8 = undefined;
                ui.textf(c, .{ .size = 11, .color = look.faint, .tabular = true }, "{s} in · {s} out", .{
                    app_mod.compactNumber(&b1, s.tokens_in),
                    app_mod.compactNumber(&b2, s.tokens_out),
                });
            }
            if (s.cost > 0) ui.textf(c, .{ .size = 11, .color = look.faint, .tabular = true }, "${d:.4}", .{s.cost});
            if (s.stop_reason.len > 0) ui.text(c, s.stop_reason, .{ .size = 11, .color = look.faint });
        }
    }
    if (toggle_clicked) s.expanded = !s.expanded;
    return open_clicked;
}

// ── home hero ───────────────────────────────────────────────────────────

/// Shown when there is no conversation yet (a new chat before its POST
/// lands): the headline sits on the composer, as on the web's `/`.
pub fn homeHero(a: *App, c: *ui.Context) void {
    const look = a.look;
    const wrap = ui.div(c).column().grow().wFull().justifyCenter().itemsCenter().px(24).pb(24);
    defer wrap.end();
    {
        // kuma-ui.com's soft blue glow behind the title, as a faded disc.
        // Style keeps the slice: allocate it in frame memory, not on the stack.
        if (c.alloc().alloc(ui.GradientStop, 3)) |stops| {
            stops[0] = .{ .at = 0, .color = look.primary.alpha(if (look.dark) 0.16 else 0.14) };
            stops[1] = .{ .at = 0.55, .color = Color.hex(0x22d3ee).alpha(if (look.dark) 0.08 else 0.09) };
            stops[2] = .{ .at = 1, .color = look.paper.alpha(0) };
            _ = ui.div(c)
                .size(360, 300)
                .roundedFull()
                .gradientStops(stops, null)
                .end();
        } else |_| {}
    }
    const inner = ui.div(c).column().wFull().maxW(768).gap(10);
    defer inner.end();
    {
        const title = ui.div(c).row().wFull().itemsCenter().justifyCenter().gap(4);
        defer title.end();
        ui.text(c, "What should we build in ", .{ .size = 27, .weight = .bold, .color = look.heading, .tracking = -0.5 });
        projectPickButton(a, c, true);
        ui.text(c, "?", .{ .size = 27, .weight = .bold, .color = look.heading, .tracking = -0.5 });
    }
    if (a.models.len == 0) {
        const hint = ui.div(c).row().wFull().justifyCenter();
        defer hint.end();
        ui.text(c, "No provider has credentials yet: run oi and use /provider, or oi login.", .{
            .size = 12.5,
            .color = look.theme.muted,
        });
    }
    composer(a, c, true);
}

/// `project ▾` inside the hero title.
fn projectPickButton(a: *App, c: *ui.Context, large: bool) void {
    const look = a.look;
    const path = a.homeProject();
    const name = blk: {
        for (a.projects) |p| if (std.mem.eql(u8, p.path, path)) {
            break :blk if (p.name.len > 0) p.name else directoryTitle(path);
        };
        break :blk directoryTitle(path);
    };
    const btn = ui.div(c)
        .row()
        .h(if (large) 34 else 26)
        .px(6)
        .itemsCenter()
        .gap(3)
        .rounded(8)
        .bg(if (a.show_project_menu) look.accent_soft else look.paper)
        .hover(look.accent_softer)
        .control();
    defer btn.end();
    c.addA11y(btn.index, .button, "Project", path, false, true);
    if (c.rects.get(c.node(btn.index).id)) |r| a.project_btn_rect = r;
    {
        const label = ui.div(c).row().maxW(220);
        defer label.end();
        ui.text(c, name, .{
            .size = if (large) 25 else 12.5,
            .weight = if (large) .bold else .medium,
            .color = look.primary,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
    }
    ui.icon(c, "chevron.down", .{ .size = if (large) 12 else 9, .color = look.primary });
    if (btn.clicked()) a.toggleProjectMenu();
}

// ── messages ────────────────────────────────────────────────────────────

fn userMessage(a: *App, c: *ui.Context, index: usize, u: User) void {
    const look = a.look;
    const row = ui.div(c).row().wFull().itemsCenter().justifyEnd().gap(6).pt(if (index == 0) 0 else 6);
    defer row.end();
    if (!u.steer and u.parent_id.len > 0 and !a.viewingSwarm()) {
        const more = ui.div(c).size(26, 26).center().rounded(6).bg(look.paper).hover(look.hover).control();
        defer more.end();
        c.addA11y(more.index, .button, "Message actions", "", false, true);
        if (c.rects.get(c.node(more.index).id)) |r| {
            if (a.message_menu == index) a.message_menu_rect = r;
        }
        ui.icon(c, "ellipsis", .{ .size = 11, .color = look.theme.muted });
        if (more.clicked()) a.toggleMessageMenu(index, a.message_menu_rect);
        if (a.message_menu == index) messageMenu(a, c, u);
    }
    var bubble = ui.div(c).column().maxW(560).px(14).py(9).rounded(12);
    if (u.steer) {
        bubble = bubble.border(look.line_strong).dashed().bg(look.paper);
    } else {
        bubble = bubble.bg(look.bubble);
    }
    defer bubble.end();
    ui.text(c, u.text, .{
        .size = 13.5,
        .wrap = true,
        .leading = 1.5,
        .color = if (u.steer) look.theme.muted else look.heading,
    });
    if (u.images > 0) {
        const tag = ui.div(c).row().itemsCenter().gap(4).pt(5);
        defer tag.end();
        ui.icon(c, "photo", .{ .size = 11, .color = look.theme.muted });
        ui.textf(c, .{ .size = 11.5, .color = look.theme.muted }, "{d} image{s}", .{ u.images, if (u.images == 1) "" else "s" });
    }
}

fn messageMenu(a: *App, c: *ui.Context, u: User) void {
    const look = a.look;
    const overlay = ui.div(c).fixed().sizeFull().occlude().layer(8);
    defer overlay.end();
    if (overlay.clicked()) a.message_menu = null;

    const anchor = a.message_menu_rect;
    const x = std.math.clamp(anchor.x - 156, 12, @max(12, c.size.w - 188));
    const y = std.math.clamp(anchor.y + anchor.h + 4, 60, @max(60, c.size.h - 92));
    const menu = ui.div(c).fixed().offset(x, y).w(176).column().p(5).gap(1).rounded(8).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer menu.end();
    {
        const edit = ui.div(c).row().wFull().px(9).py(7).itemsCenter().gap(8).rounded(6).hover(look.accent_soft).control();
        defer edit.end();
        c.addA11y(edit.index, .button, "Edit from here…", "", false, true);
        ui.icon(c, "pencil", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Edit from here…", .{ .size = 12.5, .color = look.theme.text });
        if (edit.clicked()) a.startRewind(u);
    }
    {
        const copy = ui.div(c).row().wFull().px(9).py(7).itemsCenter().gap(8).rounded(6).hover(look.accent_soft).control();
        defer copy.end();
        c.addA11y(copy.index, .button, "Copy text", "", false, true);
        ui.icon(c, "doc.on.doc", .{ .size = 11, .color = look.theme.muted });
        ui.text(c, "Copy text", .{ .size = 12.5, .color = look.theme.text });
        if (copy.clicked()) {
            a.message_menu = null;
            c.clipboard.write(c.clipboard.ctx, u.text);
        }
    }
}

fn assistantMessage(a: *App, c: *ui.Context, x: *@import("app.zig").Assistant) void {
    const col = ui.div(c).column().wFull().grow().gap(6).py(2);
    defer col.end();
    if (x.thinking.items.len > 0) thinkingBlock(a, c, x);
    if (x.text.items.len > 0) {
        markdownBody(a, c, x.text.items);
        if (x.open) {
            // The blinking caret at the end of a streaming answer.
            const caret = ui.div(c).w(7).h(15).rounded(1).bg(a.look.primary).end();
            _ = caret;
        }
    }
}

/// Markdown with the web client's prose colors: blue inline code on a
/// subtle pill, solid headings and muted links.
fn markdownBody(a: *App, c: *ui.Context, text: []const u8) void {
    const look = a.look;
    @import("markdown.zig").view(c, text, .{
        .size = 14,
        .wrap = true,
        .leading = 1.5,
        .color = look.theme.text,
        .mono_scale = 0.88,
        .span_box = .{ .pad_x = 3.5, .inset_y = 1, .radius = 5 },
    }, .{
        .primary = look.primary,
        .muted = look.faint,
        .heading = look.heading,
    });
}

const ThinkingPreview = struct {
    text: []const u8,
    cut: bool,
};

/// The last non-empty line of the thinking, its tail if very long.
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

/// Web `.fold-thinking`: a borderless trigger with a chevron and "Thought",
/// opening to a left-bordered muted block.
fn thinkingBlock(a: *App, c: *ui.Context, x: *@import("app.zig").Assistant) void {
    const look = a.look;
    const wrap = ui.div(c).column().wFull().gap(3);
    defer wrap.end();
    {
        const head = ui.div(c).row().h(24).itemsCenter().gap(6).hover(look.soft).control();
        defer head.end();
        ui.icon(c, if (x.thinking_open) "chevron.down" else "chevron.right", .{ .size = 9.5, .color = look.faint });
        ui.text(c, if (x.open and x.text.items.len == 0) "Thinking…" else "Thought", .{
            .size = 12,
            .weight = .medium,
            .color = look.theme.muted,
        });
        if (!x.thinking_open) {
            const preview = thinkingPreview(x.thinking.items);
            const box = ui.div(c).row().grow().px(6);
            defer box.end();
            if (preview.text.len > 0) {
                const style = ui.TextStyle{ .size = 11, .italic = true, .color = look.faint, .truncate = .ellipsis, .max_lines = 1 };
                if (preview.cut) ui.textf(c, style, "…{s}", .{preview.text}) else ui.text(c, preview.text, style);
            }
        } else {
            ui.spacer(c);
        }
        if (head.clicked()) x.thinking_open = !x.thinking_open;
    }
    if (x.thinking_open) {
        // A 2px left rule, no nested scroll: the outer scroll stays reusable.
        const body = ui.div(c).row().wFull().itemsStretch().gap(11).pl(2);
        defer body.end();
        _ = ui.div(c).w(2).bg(look.line).end();
        const words = ui.div(c).column().grow().pb(2);
        defer words.end();
        ui.text(c, x.thinking.items, .{ .size = 13, .wrap = true, .leading = 1.5, .color = look.theme.muted });
    }
}

/// Web `.fold`: a bordered trigger (`chevron`, `tool-name` badge,
/// `tool-title`, status) opening to input and result sections.
fn toolCard(a: *App, c: *ui.Context, t: *Tool) void {
    const look = a.look;
    const card = ui.div(c).column().wFull().gap(if (t.expanded or (t.activity.len > 0 and !t.done)) 4 else 0);
    defer card.end();
    {
        const head = ui.div(c)
            .row()
            .wFull()
            .h(32)
            .px(10)
            .itemsCenter()
            .gap(8)
            .rounded(if (t.expanded) 8 else 8)
            .bg(if (t.expanded) look.soft else look.raised)
            .border(look.line)
            .hover(look.soft)
            .control();
        defer head.end();
        ui.icon(c, if (t.expanded) "chevron.down" else "chevron.right", .{ .size = 9.5, .color = look.faint });
        {
            const badge = ui.div(c).h(21).px(6).itemsCenter().rounded(4).bg(look.soft).border(look.line).center();
            defer badge.end();
            ui.text(c, t.name, .{ .size = 11, .weight = .semibold, .mono = true, .color = look.heading });
        }
        {
            const pbox = ui.div(c).row().grow().itemsCenter();
            defer pbox.end();
            ui.text(c, t.preview, .{
                .size = 12,
                .mono = true,
                .color = look.theme.muted,
                .truncate = .middle,
                .max_lines = 1,
            });
        }
        if (!t.done) {
            const running = ui.div(c).row().itemsCenter().gap(5);
            defer running.end();
            _ = ui.div(c).size(5, 5).roundedFull().bg(look.primary).end();
            ui.text(c, "running", .{ .size = 11, .color = look.theme.muted });
        } else if (t.is_error) {
            ui.text(c, "error", .{ .size = 11, .weight = .medium, .color = look.danger });
        }
        if (head.clicked()) t.expanded = !t.expanded;
    }
    if (t.activity.len > 0 and !t.done) {
        const act = ui.div(c).row().wFull().pl(12).pr(8);
        defer act.end();
        ui.text(c, t.activity, .{ .size = 11.5, .mono = true, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 });
    }
    if (t.expanded) {
        const body = ui.div(c).column().wFull().rounded(8).border(look.line).bg(look.code);
        defer body.end();
        if (t.input_text.len > 0) {
            const section = ui.div(c).column().wFull().pt(8).pb(4).px(12).gap(3);
            defer section.end();
            ui.text(c, t.input_label, .{ .size = 11.5, .weight = .medium, .color = look.theme.muted });
            if (t.input_diff) {
                diffLines(a, c, t.input_text);
            } else {
                codeBlock(a, c, t.input_text, false);
            }
        }
        {
            const section = ui.div(c).column().wFull().pt(if (t.input_text.len > 0) 7 else 8).pb(6).px(12).gap(3);
            defer section.end();
            if (t.input_text.len > 0) _ = ui.div(c).h(1).wFull().bg(look.line).end();
            ui.text(c, if (t.done) (if (t.is_error) "error" else "result") else "running", .{
                .size = 11.5,
                .weight = .medium,
                .color = look.theme.muted,
            });
            if (t.output.items.len == 0) {
                ui.text(c, if (t.done) "No output." else "…", .{ .size = 12, .mono = true, .color = look.faint });
            } else {
                codeBlock(a, c, t.output.items, t.is_error);
            }
        }
        if (t.child.len > 0) {
            const open = ui.div(c).row().wFull().px(12).py(6).control();
            defer open.end();
            ui.text(c, "Open the sub-agent's session", .{
                .size = 11.5,
                .color = look.primary,
            });
            if (open.clicked()) {
                const child = t.child;
                a.openSwarm(.{ .id = child, .description = "Sub-agent session", .cwd = a.current.cwd, .state = "done" });
            }
        }
    }
}

/// Monospace block in a code section (no nested clip, so the outer scroll
/// keeps reusing the scene).
fn codeBlock(a: *App, c: *ui.Context, text: []const u8, is_error: bool) void {
    ui.text(c, text, .{
        .size = 12,
        .mono = true,
        .wrap = true,
        .leading = 1.45,
        .color = if (is_error) a.look.danger else a.look.theme.text,
        .max_lines = 40,
    });
}

/// A unified diff with `+` lines on `--add-bg`, `-` on `--del-bg` and `@@`
/// in muted gray, as the web client's `<Diff>`.
fn diffLines(a: *App, c: *ui.Context, text: []const u8) void {
    const look = a.look;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var shown: usize = 0;
    const col = ui.div(c).column().wFull();
    defer col.end();
    while (lines.next()) |line| {
        if (shown >= 40) {
            ui.text(c, "… (truncated)", .{ .size = 11.5, .mono = true, .color = look.faint });
            break;
        }
        if (line.len == 0 and lines.index == null) break;
        const bg: ?Color = if (line.len > 0 and line[0] == '+' and !std.mem.startsWith(u8, line, "+++"))
            look.add_bg
        else if (line.len > 0 and line[0] == '-' and !std.mem.startsWith(u8, line, "---"))
            look.del_bg
        else
            null;
        const row = ui.div(c).row().wFull().px(8).py(1);
        defer row.end();
        if (bg) |b| c.node(row.index).style.background = b;
        ui.text(c, if (line.len == 0) " " else line, .{
            .size = 12,
            .mono = true,
            .wrap = true,
            .leading = 1.35,
            .color = if (std.mem.startsWith(u8, line, "@@")) look.theme.muted else look.theme.text,
        });
        shown += 1;
    }
}

fn noteLine(a: *App, c: *ui.Context, text: []const u8, tone: @import("app.zig").NoteTone) void {
    const look = a.look;
    const color = switch (tone) {
        .info => look.theme.muted,
        .failure => look.danger,
        .success => look.success,
    };
    const row = ui.div(c).row().wFull();
    defer row.end();
    ui.text(c, text, .{ .size = 12.5, .color = color, .wrap = true, .leading = 1.4 });
}

fn turnLine(a: *App, c: *ui.Context, t: @import("app.zig").Turn) void {
    const look = a.look;
    const reason = t.stop.len > 0 and !std.mem.eql(u8, t.stop, "end_turn") and !std.mem.eql(u8, t.stop, "tool_use");
    if (t.tokens_in == 0 and t.tokens_out == 0 and !reason) return;
    const row = ui.div(c).row().wFull().itemsCenter().gap(12).pt(0);
    defer row.end();
    if (reason) {
        ui.text(c, t.stop, .{ .size = 11.5, .color = look.danger });
    }
    if (t.tokens_in > 0) {
        var b: [16]u8 = undefined;
        ui.textf(c, .{ .size = 11, .color = look.faint, .tabular = true }, "{s} in", .{app_mod.compactNumber(&b, t.tokens_in)});
    }
    if (t.tokens_out > 0) {
        var b: [16]u8 = undefined;
        ui.textf(c, .{ .size = 11, .color = look.faint, .tabular = true }, "{s} out", .{app_mod.compactNumber(&b, t.tokens_out)});
    }
    if (t.cost > 0) {
        ui.textf(c, .{ .size = 11, .color = look.faint, .tabular = true }, "${d:.4}", .{t.cost});
    }
}

fn centered(c: *ui.Context, text: []const u8, look: Look) void {
    const box = ui.div(c).column().sizeFull().center().gap(8);
    defer box.end();
    ui.text(c, text, .{ .size = 13, .color = look.theme.muted });
}

// ── composer & approvals ────────────────────────────────────────────────

fn approvals(a: *App, c: *ui.Context) void {
    const look = a.look;
    const wrap = ui.div(c).column().wFull().itemsCenter().px(24).pt(8);
    defer wrap.end();
    const stack = ui.div(c).column().wFull().maxW(768).gap(8);
    defer stack.end();
    for (a.permissions) |p| {
        const card = ui.div(c).column().wFull().rounded(12).border(look.warn_line).bg(look.raised).shadowSm();
        defer card.end();
        {
            // `.approval-head`: amber tint, tool badge and the summary.
            const head = ui.div(c).row().wFull().px(14).py(9).itemsCenter().gap(8).bg(look.warn_bg).rounded(12);
            defer head.end();
            {
                const badge = ui.div(c).h(21).px(6).itemsCenter().rounded(4).border(look.warn_line).center();
                defer badge.end();
                ui.text(c, p.tool, .{ .size = 11, .weight = .semibold, .mono = true, .color = look.warn_text });
            }
            {
                const words = ui.div(c).row().grow().itemsCenter().gap(5);
                defer words.end();
                if (p.agent.len > 0) ui.text(c, p.agent, .{ .size = 12, .color = look.warn_text });
                ui.text(c, p.summary, .{ .size = 13, .weight = .medium, .color = look.warn_text, .wrap = true, .leading = 1.35 });
            }
        }
        if (p.diff.len > 0) {
            const body = ui.div(c).column().wFull().px(14).py(9).border(look.warn_line);
            defer body.end();
            diffLines(a, c, p.diff);
        } else if (p.command.len > 0) {
            const body = ui.div(c).column().wFull().px(14).py(9).border(look.warn_line);
            defer body.end();
            codeBlock(a, c, p.command, false);
        }
        {
            // `.approval-actions`: what Always saves, then Reject / Always / Allow.
            const actions = ui.div(c).row().wFull().px(12).py(9).itemsCenter().gap(8).border(look.line);
            defer actions.end();
            {
                const hint = ui.div(c).row().grow().pr(6);
                defer hint.end();
                if (p.rules.len > 0) {
                    var joined: std.ArrayList(u8) = .empty;
                    const arena = c.alloc();
                    for (p.rules, 0..) |r, i| {
                        if (i > 0) joined.appendSlice(arena, ", ") catch {};
                        joined.appendSlice(arena, r) catch {};
                    }
                    const text = std.fmt.allocPrint(arena, "Always saves: {s}", .{joined.items}) catch "";
                    ui.text(c, text, .{ .size = 11.5, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 2 });
                } else {
                    ui.text(c, "Allow once, or reject to have the agent try another way.", .{
                        .size = 11.5,
                        .color = look.theme.muted,
                        .wrap = true,
                    });
                }
            }
            if (ui.button(c, "Reject", .{ .variant = .secondary, .size = 12 }).clicked) a.answer("reject");
            if (p.rules.len > 0 and ui.button(c, "Always allow", .{ .variant = .secondary, .size = 12 }).clicked) a.answer("always");
            if (solidButton(a, c, "Allow", false, true)) a.answer("allow");
        }
    }
}

fn composer(a: *App, c: *ui.Context, in_hero: bool) void {
    const look = a.look;
    // In the hero the outer column already pads and centers the composer.
    const wrap = ui.div(c)
        .column()
        .wFull()
        .itemsCenter()
        .px(if (in_hero) 0 else 24)
        .pt(if (in_hero) 4 else 10)
        .pb(if (in_hero) 0 else 12);
    defer wrap.end();
    const col = ui.div(c).column().wFull().maxW(768).gap(7);
    defer col.end();

    const focused = a.composer_focused;
    {
        // Style.shadows borrows the slice: keep it in frame memory so a
        // runtime alpha never leaves a dangling stack pointer.
        const shadows: []const ui.Shadow = if (c.alloc().alloc(ui.Shadow, 1)) |buf| blk: {
            buf[0] = .{ .color = .{ .a = if (focused and !look.dark) 0.08 else 0.05 }, .blur = 6, .y = 2, .spread = -1 };
            break :blk buf;
        } else |_| &.{};
        const card = ui.div(c)
            .column()
            .wFull()
            .rounded(12)
            .bg(look.raised)
            .border(if (focused) look.line_strong else look.line)
            .shadows(shadows);
        defer card.end();
        if (c.rects.get(c.node(card.index).id)) |r| {
            a.composer_x = r.x;
            a.composer_y = r.y;
        }

        // Staged images (`attachments`), as the web composer shows above the text.
        if (a.attachments.items.len > 0) {
            const strip = ui.div(c).row().wFull().px(12).pt(10).gap(8).itemsCenter();
            defer strip.end();
            for (a.attachments.items, 0..) |im, i| {
                attachmentChip(a, c, im, i);
            }
        }

        {
            // `.composer textarea`: padding 0.8rem 0.95rem 0.3rem.
            const field_wrap = ui.div(c).wFull().px(14).pt(10).pb(3).h(44).maxH(200);
            defer field_wrap.end();
            const field = ui.textField(c, &a.composer, .{
                .placeholder = "Ask oi to do something… (/ for commands)",
                .width = .fill,
                .size = 14,
                .line_height = 21,
                .multiline = true,
                .max_lines = 9,
                .bare = true,
                .color = look.heading,
                .placeholder_color = look.faint,
            });
            a.composer_focused = field.focused;
            a.composer_caret = field.caret;
            if (field.submitted and (!a.slashOpen() or a.slashCount() == 0)) a.submit();
        }

        {
            // `.composer-bar`: model, attach, status, send/stop.
            const bar = ui.div(c).row().wFull().px(8).pt(3).pb(7).itemsCenter().gap(5);
            defer bar.end();
            modelChip(a, c);
            if (iconButton(a, c, "paperclip", "Attach file", false)) a.pickImage();
            ui.spacer(c);
            if (a.queuedCount() > 0) {
                ui.textf(c, .{ .size = 11, .color = look.warning, .tabular = true }, "{d} queued", .{a.queuedCount()});
            } else if (a.activeSwarms() > 0) {
                ui.textf(c, .{ .size = 11, .color = look.theme.muted, .tabular = true }, "{d} swarm{s} active", .{ a.activeSwarms(), if (a.activeSwarms() == 1) "" else "s" });
            } else if (a.current.loading) {
                ui.text(c, "loading…", .{ .size = 11, .color = look.faint });
            }
            if (a.current.running) {
                const stop = ui.div(c).row().h(28).px(10).gap(5).itemsCenter().rounded(6).bg(look.danger_bg).border(look.danger_line).hover(look.danger_bg).control();
                defer stop.end();
                c.addA11y(stop.index, .button, "Stop", "", false, true);
                ui.icon(c, "stop.fill", .{ .size = 8.5, .color = look.danger });
                ui.text(c, "Stop", .{ .size = 12, .weight = .medium, .color = look.danger });
                if (stop.clicked()) a.stop();
            } else {
                const ready = a.canSend();
                const send = ui.div(c)
                    .size(28, 28)
                    .rounded(6)
                    .bg(if (ready) look.solid else (if (look.dark) look.line else look.hover))
                    .center()
                    .control();
                defer send.end();
                c.addA11y(send.index, .button, "Send", "", false, ready);
                if (ready) c.node(send.index).style.background = if (send.hovered()) look.solid_hover else look.solid;
                ui.icon(c, "arrow.up", .{ .size = 12, .weight = .semibold, .color = if (ready) look.solid_text else look.faint });
                if (ready and send.clicked()) a.submit();
            }
        }
    }

    // `.composer-hint`: below the box, centered on the page (outside it).
    if (c.size.w >= 760) {
        const hint = ui.div(c).row().wFull().justifyCenter();
        defer hint.end();
        ui.text(c, "Enter to send · Shift+Enter for a new line · @path or the clip attaches a file · paste an image", .{
            .size = 11,
            .color = look.faint,
        });
    }
}

fn attachmentChip(a: *App, c: *ui.Context, im: @import("app.zig").Attachment, index: usize) void {
    const look = a.look;
    const chip = ui.div(c).row().h(26).pl(9).pr(4).itemsCenter().gap(6).roundedFull().border(look.line).bg(look.soft);
    defer chip.end();
    _ = ui.div(c).size(6, 6).roundedFull().bg(look.primary).end();
    ui.text(c, im.name, .{ .size = 11, .color = look.theme.muted, .truncate = .ellipsis, .max_lines = 1 });
    const x = ui.div(c).size(18, 18).center().roundedFull().hover(look.hover).control();
    defer x.end();
    c.addA11y(x.index, .button, "Remove image", "", false, true);
    ui.icon(c, "xmark", .{ .size = 8, .color = look.theme.muted });
    if (x.clicked()) a.removeAttachment(index);
}

fn swarmViewComposer(a: *App, c: *ui.Context) void {
    const look = a.look;
    const wrap = ui.div(c).column().wFull().itemsCenter().px(24).pt(10).pb(14);
    defer wrap.end();
    const card = ui.div(c).row().wFull().maxW(768).p(11).gap(10).itemsCenter().rounded(12).bg(look.raised).border(look.line);
    defer card.end();
    {
        const ic = ui.div(c).size(28, 28).rounded(7).bg(look.hover).center();
        defer ic.end();
        ui.icon(c, "person.2", .{ .size = 12, .color = look.theme.muted });
    }
    {
        const words = ui.div(c).column().grow().gap(1);
        defer words.end();
        ui.text(c, "Reading a swarm session", .{ .size = 12, .weight = .semibold, .color = look.heading });
        ui.text(c, "Read-only · the parent conversation keeps running in the background", .{
            .size = 11,
            .color = look.theme.muted,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
    }
    if (ui.button(c, "Back to parent", .{ .variant = .secondary, .size = 12 }).clicked) a.backToParent();
}

fn modelChip(a: *App, c: *ui.Context) void {
    const look = a.look;
    const chip = ui.div(c).row().h(28).px(8).gap(5).itemsCenter().rounded(6).hover(look.hover).control();
    defer chip.end();
    c.addA11y(chip.index, .button, "Model", a.modelLabel(), a.show_models, true);
    const m = a.modelForCurrent();
    ui.text(c, a.modelLabel(), .{
        .size = 12.5,
        .weight = .medium,
        .color = if (m.len > 0) look.theme.text else look.faint,
        .truncate = .ellipsis,
        .max_lines = 1,
    });
    const effort = a.effortForCurrent();
    if (effort.len > 0) {
        _ = ui.div(c).w(1).h(12).bg(look.line).end();
        ui.text(c, effortLabel(effort), .{ .size = 11.5, .color = look.faint });
    }
    if (a.fastForCurrent()) {
        boltIcon(c, 13, look.warning);
    }
    ui.icon(c, "chevron.down", .{ .size = 9, .color = look.faint });
    if (chip.clicked()) {
        a.dismissSlash();
        a.toggleModels();
    }
}

// ── floating menus & dialogs ────────────────────────────────────────────

fn menuLeft(a: *App, c: *ui.Context, width: f32) f32 {
    const base = if (a.composer_x > 0) a.composer_x + 10 else (if (a.show_sidebar) a.sidebar_w + 1 else 0) + 24;
    const left = (if (a.show_sidebar) a.sidebar_w + 1 else 0) + 12;
    return std.math.clamp(base, left, @max(left, c.size.w - width - 12));
}

fn menuTop(a: *App, c: *ui.Context, height: f32) f32 {
    const card_y = if (a.composer_y > 0) a.composer_y else c.size.h - 150;
    return @max(64, card_y - height - 8);
}

fn projectPanel(a: *App, c: *ui.Context) void {
    const look = a.look;
    {
        const overlay = ui.div(c).fixed().sizeFull().occlude().layer(8);
        defer overlay.end();
        if (overlay.clicked()) a.show_project_menu = false;
    }
    // Count what the list will hold so a short list sizes to its content
    // instead of leaving a tall blank box below the hero.
    var count: usize = 0;
    for (a.projects) |p| if (a.projectMatches(p.path, p.name)) {
        count += 1;
    };
    if (!hasProject(a, a.project_dir) and a.projectMatches(a.project_dir, directoryTitle(a.project_dir))) count += 1;

    const width: f32 = @min(320, c.size.w - 24);
    const row_h: f32 = 46;
    const chrome_h: f32 = 6 + 30 + 6 + 28 + 6 + 36 + 6;
    const needed_h = chrome_h + (if (count > 0) row_h * @as(f32, @floatFromInt(count)) else 36);
    const panel_h: f32 = @min(needed_h, 320);
    const anchor = a.project_btn_rect;
    // Prefer opening below the trigger, centered on it (the web client's
    // `side="bottom" align="center"`); only flip above when there is not
    // enough room below and more room above.
    const gap: f32 = 8;
    const below_room = c.size.h - (anchor.y + anchor.h + gap) - 12;
    const above_room = anchor.y - gap - 12;
    const flip = below_room < panel_h and above_room > below_room;
    const y = if (flip)
        @max(12, anchor.y - @min(panel_h, above_room) - gap)
    else
        anchor.y + anchor.h + gap;
    const height = if (flip) @min(panel_h, above_room) else @min(panel_h, @max(120, below_room));
    const x = std.math.clamp(anchor.x + anchor.w / 2 - width / 2, 12, @max(12, c.size.w - width - 12));
    const panel = ui.div(c).fixed().offset(x, y).w(width).h(height).column().p(6).gap(6).rounded(10).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer panel.end();
    {
        const box = ui.div(c).row().wFull().h(30).px(8).itemsCenter().gap(6).rounded(8).bg(look.hover);
        defer box.end();
        ui.icon(c, "magnifyingglass", .{ .size = 11, .color = look.faint });
        _ = ui.textField(c, &a.project_query, .{
            .placeholder = "Search projects…",
            .width = .fill,
            .size = 12.5,
            .bare = true,
            .color = look.heading,
            .placeholder_color = look.faint,
        });
    }
    const list = ui.div(c).column().wFull().grow().scrollY();
    c.node(list.index).style.scrollbar = .{ .overlay = look.line_strong };
    defer list.end();
    var shown: usize = 0;
    for (a.projects) |p| {
        if (!a.projectMatches(p.path, p.name)) continue;
        projectOption(a, c, p.path, if (p.name.len > 0) p.name else directoryTitle(p.path));
        shown += 1;
    }
    if (!hasProject(a, a.project_dir) and a.projectMatches(a.project_dir, directoryTitle(a.project_dir))) {
        projectOption(a, c, a.project_dir, directoryTitle(a.project_dir));
        shown += 1;
    }
    if (shown == 0) {
        const empty = ui.div(c).wFull().px(8).py(8);
        defer empty.end();
        ui.text(c, "No projects match", .{ .size = 12, .color = look.theme.muted });
    }
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
    const add = ui.div(c).row().wFull().px(8).py(7).itemsCenter().gap(6).rounded(6).hover(look.accent_soft).control();
    defer add.end();
    ui.icon(c, "plus", .{ .size = 10, .color = look.primary });
    ui.text(c, "Add project…", .{ .size = 12.5, .color = look.primary });
    if (add.clicked()) {
        a.show_project_menu = false;
        addProjectFlow(a);
    }
}

fn projectOption(a: *App, c: *ui.Context, path: []const u8, name: []const u8) void {
    const look = a.look;
    const selected = std.mem.eql(u8, a.homeProject(), path);
    const row = ui.div(c).row().wFull().h(46).px(8).itemsCenter().gap(7).rounded(6).bg(if (selected) look.accent_soft else look.raised).hover(look.accent_soft).control();
    defer row.end();
    ui.icon(c, "folder", .{ .size = 11, .color = look.faint });
    {
        const words = ui.div(c).column().grow().gap(1);
        defer words.end();
        ui.text(c, name, .{ .size = 12.5, .color = if (selected) look.primary_text else look.theme.text, .truncate = .ellipsis, .max_lines = 1 });
        ui.text(c, path, .{ .size = 10.5, .mono = true, .color = look.faint, .truncate = .middle, .max_lines = 1 });
    }
    if (row.clicked()) a.chooseProject(path);
}

fn rewindDialog(a: *App, c: *ui.Context) void {
    const look = a.look;
    const t = a.rewind_target orelse return;
    {
        const overlay = ui.div(c).fixed().sizeFull().bg(Color.black.alpha(0.35)).occlude().layer(10);
        defer overlay.end();
        if (overlay.clicked()) a.cancelRewind();
    }
    const center = ui.div(c).fixed().sizeFull().column().center().p(24).layer(11);
    defer center.end();
    const card = ui.div(c).column().wFull().maxW(440).p(20).gap(10).rounded(12).bg(look.raised).border(look.line).shadowLg();
    defer card.end();
    ui.text(c, "Edit from here?", .{ .size = 17, .weight = .bold, .color = look.heading });
    ui.text(c, "This rewinds the conversation to before this message and puts its text back in the composer.", .{
        .size = 13,
        .color = look.theme.muted,
        .wrap = true,
        .leading = 1.4,
    });
    {
        const preview = ui.div(c).wFull().p(10).rounded(8).bg(look.hover);
        defer preview.end();
        ui.text(c, t.text, .{ .size = 12, .mono = true, .color = look.theme.text, .wrap = true, .max_lines = 4 });
    }
    {
        const check = ui.div(c).row().itemsCenter().gap(7).control();
        defer check.end();
        const box = ui.div(c).size(15, 15).rounded(4).border(look.line_strong).bg(if (t.files) look.primary else look.raised).center();
        defer box.end();
        if (t.files) ui.icon(c, "checkmark", .{ .size = 8.5, .weight = .bold, .color = Color.white });
        ui.text(c, "Also restore the workspace files oi wrote since", .{ .size = 12.5, .color = look.theme.text });
        if (check.clicked()) if (a.rewind_target) |*rt| {
            rt.files = !rt.files;
        };
    }
    {
        const actions = ui.div(c).row().wFull().itemsCenter().justifyEnd().gap(8).pt(6);
        defer actions.end();
        if (ui.button(c, "Cancel", .{ .variant = .secondary, .size = 12.5, .disabled = a.rewind_in_flight }).clicked) a.cancelRewind();
        if (solidButton(a, c, if (a.rewind_in_flight) "Rewinding…" else "Rewind", false, !a.rewind_in_flight)) a.confirmRewind();
    }
}

fn toast(a: *App, c: *ui.Context) void {
    const look = a.look;
    const w = @min(560, c.size.w - 48);
    const x = @max(24, (c.size.w - w) / 2);
    const box = ui.div(c).fixed().offset(x, 64).w(w).row().itemsCenter().gap(9).p(11).rounded(10).bg(look.raised).border(look.danger_line).shadowMd().layer(12);
    defer box.end();
    ui.icon(c, "exclamationmark.circle", .{ .size = 13, .color = look.danger });
    {
        const words = ui.div(c).row().grow();
        defer words.end();
        ui.text(c, a.error_text, .{ .size = 12, .wrap = true, .color = look.theme.text, .max_lines = 3 });
    }
    const xb = ui.div(c).size(20, 20).center().rounded(5).hover(look.hover).control();
    defer xb.end();
    ui.icon(c, "xmark", .{ .size = 9, .color = look.theme.muted });
    if (xb.clicked()) a.clearError();
}

// ── model picker ────────────────────────────────────────────────────────

const EFFORT_ORDER = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

fn effortLabel(level: []const u8) []const u8 {
    const names = [_]struct { id: []const u8, label: []const u8 }{
        .{ .id = "none", .label = "None" },
        .{ .id = "minimal", .label = "Minimal" },
        .{ .id = "low", .label = "Low" },
        .{ .id = "medium", .label = "Medium" },
        .{ .id = "high", .label = "High" },
        .{ .id = "xhigh", .label = "Extra high" },
        .{ .id = "max", .label = "Max" },
    };
    for (names) |n| if (std.mem.eql(u8, n.id, level)) return n.label;
    return level;
}

/// The web client's model popup: providers down the left (Favorites first),
/// their models beside it with a search field, effort on the right, and
/// speed at the bottom.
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
    // A fixed-height popup (the web client's `min(25rem, available)`): the
    // body splits the remaining space, and each column scrolls on its own.
    const width: f32 = @min(640, c.size.w - 32);
    const height: f32 = @min(400, @max(220, c.size.h - 112));
    const panel = ui.div(c)
        .fixed()
        .offset(menuLeft(a, c, width), menuTop(a, c, height))
        .w(width)
        .h(height)
        .clip()
        .column()
        .rounded(10)
        .bg(look.raised)
        .border(look.line)
        .shadowLg()
        .layer(9);
    defer panel.end();

    {
        const body = ui.div(c).row().wFull().grow().itemsStretch();
        defer body.end();

        // ── rail: Favorites + scrollable providers, connected first ──
        {
            const rail = ui.div(c).column().w(156).hFull().p(6).gap(2).bg(look.soft).border(look.line);
            defer rail.end();
            {
                const tab = ui.div(c).row().wFull().h(28).px(8).itemsCenter().gap(6).rounded(6).bg(if (a.model_tab == .favorites) look.accent_soft else look.soft).hover(look.hover).control();
                defer tab.end();
                ui.icon(c, "star", .{ .size = 11, .color = look.warning });
                ui.text(c, "Favorites", .{ .size = 12.5, .weight = if (a.model_tab == .favorites) .medium else .regular, .color = if (a.model_tab == .favorites) look.primary_text else look.theme.text });
                if (tab.clicked()) a.model_tab = .favorites;
            }
            const scroll = ui.div(c).column().wFull().grow().gap(1).scrollY();
            c.node(scroll.index).style.scrollbar = .{ .overlay = look.line_strong };
            defer scroll.end();
            for (a.providers(c.alloc())) |p| {
                const active = switch (a.model_tab) {
                    .favorites => false,
                    .provider => |pid| std.mem.eql(u8, pid, p.id),
                };
                const tab = ui.div(c).row().wFull().h(28).px(8).itemsCenter().gap(5).rounded(6).bg(if (active) look.accent_soft else look.soft).hover(look.hover).control();
                defer tab.end();
                c.addA11y(tab.index, .button, p.name, p.id, active, true);
                if (!p.connected) ui.icon(c, "lock", .{ .size = 9, .color = look.faint });
                ui.text(c, p.name, .{
                    .size = 12.5,
                    .weight = if (active) .medium else .regular,
                    .color = if (active) look.primary_text else if (p.connected) look.theme.text else look.faint,
                    .truncate = .ellipsis,
                    .max_lines = 1,
                });
                if (tab.clicked()) a.model_tab = .{ .provider = p.id };
            }
        }

        // ── main: search, heading and the model list ──
        {
            const main_col = ui.div(c).column().grow().hFull().p(6).gap(2);
            defer main_col.end();
            {
                const box = ui.div(c).row().wFull().h(30).px(8).itemsCenter().gap(6).rounded(8).bg(look.hover);
                defer box.end();
                ui.icon(c, "magnifyingglass", .{ .size = 11, .color = look.faint });
                _ = ui.textField(c, &a.model_search, .{
                    .placeholder = "Search models…",
                    .width = .fill,
                    .size = 12.5,
                    .bare = true,
                    .color = look.heading,
                    .placeholder_color = look.faint,
                });
            }
            {
                const heading = ui.div(c).row().wFull().h(22).px(8).itemsCenter();
                defer heading.end();
                ui.text(c, if (query.len > 0) "All providers" else switch (a.model_tab) {
                    .favorites => "Favorites",
                    .provider => |pid| providerNameOf(c, a, pid),
                }, .{ .size = 11.5, .weight = .semibold, .color = look.faint });
            }
            const list = ui.div(c).column().wFull().grow().scrollY();
            c.node(list.index).style.scrollbar = .{ .overlay = look.line_strong };
            defer list.end();
            const mixed = query.len > 0 or a.model_tab == .favorites;
            const rows = a.modelsForTab(c.alloc(), a.model_tab, query);
            if (rows.len == 0) {
                const empty = ui.div(c).row().wFull().px(8).py(8);
                defer empty.end();
                ui.text(c, if (query.len == 0 and a.model_tab == .favorites) "Star a model to keep it here." else "No models match", .{
                    .size = 12,
                    .color = look.theme.muted,
                });
            }
            for (rows) |m| {
                modelRow(a, c, m, mixed);
            }
        }

        // ── effort column ──
        {
            const col = ui.div(c).column().w(136).hFull().p(6).gap(2).border(look.line);
            defer col.end();
            {
                const head = ui.div(c).row().wFull().h(22).px(8).itemsCenter();
                defer head.end();
                ui.text(c, "Effort", .{ .size = 11.5, .weight = .semibold, .color = look.faint });
            }
            const levels = a.effortsForCurrent();
            if (levels.len == 0) {
                const none = ui.div(c).row().wFull().px(8).py(6);
                defer none.end();
                ui.text(c, "This model does not reason", .{ .size = 11.5, .color = look.faint, .wrap = true });
            } else {
                const chosen = a.effortForCurrent();
                const scroll = ui.div(c).column().wFull().grow().gap(1).scrollY();
                c.node(scroll.index).style.scrollbar = .{ .overlay = look.line_strong };
                defer scroll.end();
                for (EFFORT_ORDER) |level| {
                    var supported = false;
                    for (levels) |l| if (std.mem.eql(u8, l, level)) {
                        supported = true;
                    };
                    if (!supported) continue;
                    const active = std.mem.eql(u8, chosen, level);
                    const row = ui.div(c).row().wFull().h(30).px(8).itemsCenter().rounded(6).bg(if (active) look.accent_soft else look.raised).hover(look.hover).control();
                    defer row.end();
                    c.addA11y(row.index, .button, effortLabel(level), "effort", active, true);
                    ui.text(c, effortLabel(level), .{ .size = 12, .weight = if (active) .medium else .regular, .color = if (active) look.primary_text else look.theme.text });
                    ui.spacer(c);
                    const check = ui.div(c).size(12, 12).center();
                    defer check.end();
                    if (active) ui.icon(c, "checkmark", .{ .size = 10, .color = look.primary });
                    if (row.clicked()) a.chooseEffort(level);
                }
            }
        }
    }

    // ── footer: Standard / Fast speed ──
    {
        const foot = ui.div(c).row().wFull().h(44).px(12).itemsCenter().justifyEnd().gap(10).bg(look.soft).border(look.line);
        defer foot.end();
        if (a.modelSupportsFast(a.modelForCurrent())) {
            const seg = ui.div(c).row().p(2).rounded(8).bg(look.hover);
            defer seg.end();
            const fast_on = a.fastForCurrent();
            if (segment(a, c, "Standard", !fast_on, false)) a.chooseFast(false);
            if (segment(a, c, "Fast", fast_on, true)) a.chooseFast(true);
        } else {
            ui.text(c, if (a.currentModel() != null) "Standard speed only" else "", .{ .size = 11.5, .color = look.faint });
        }
    }
}

fn providerNameOf(c: *ui.Context, a: *App, pid: []const u8) []const u8 {
    for (a.providers(c.alloc())) |p| if (std.mem.eql(u8, p.id, pid)) return p.name;
    return pid;
}

/// The web client's solid bolt (`BoltIcon`), for fast-mode badges.
fn boltIcon(c: *ui.Context, size: f32, color: Color) void {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\  <path d="M13 2 4 14h7l-1 8 9-12h-7z" fill="currentColor" stroke="none"/>
        \\</svg>
    ;
    _ = ui.svg(c, .{ .key = "bolt-fill", .bytes = svg, .size = size, .color = color });
}

fn segment(a: *App, c: *ui.Context, title: []const u8, active: bool, fast: bool) bool {
    const look = a.look;
    const seg = ui.div(c).row().h(24).px(10).gap(5).itemsCenter().rounded(6).bg(if (active) look.raised else look.hover).hover(look.raised).control();
    defer seg.end();
    if (fast) boltIcon(c, 12, if (active) look.warning else look.theme.muted);
    ui.text(c, title, .{ .size = 12.5, .weight = if (active) .medium else .regular, .color = if (active) look.heading else look.theme.muted });
    return seg.clicked();
}

/// The web client's check (`CheckIcon`), stroked at 1.8 like its icons.
fn checkIcon(c: *ui.Context, size: f32, color: Color) void {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\  <path d="M20 6 9 17l-5-5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
        \\</svg>
    ;
    _ = ui.svg(c, .{ .key = "check-web", .bytes = svg, .size = size, .color = color });
}

fn modelRow(a: *App, c: *ui.Context, m: ModelInfo, mixed: bool) void {
    const look = a.look;
    const selected = std.mem.eql(u8, m.id, a.modelForCurrent());
    const fav = a.isFavorite(m.id);
    // `.popup-item.model-row`: the star always reserves its 22.4pt slot
    // (faded out unless hovered or on), while the bolt and check only
    // appear for fast / chosen models, exactly as on the web.
    const row = ui.div(c).row().wFull().h(33).px(10).itemsCenter().gap(8).rounded(6).bg(if (selected) look.accent_soft else look.raised).hover(look.accent_soft);
    defer row.end();
    const hovered = row.hovered();
    const active = selected and hovered;
    {
        const pick = ui.div(c).row().grow().hFull().itemsCenter().gap(8).control();
        defer pick.end();
        c.addA11y(pick.index, .button, m.name, m.id, selected, true);
        {
            const name_col = ui.div(c).row().grow().itemsCenter();
            defer name_col.end();
            ui.text(c, if (m.name.len > 0) m.name else m.id, .{
                .size = 13,
                .weight = if (selected) .medium else .regular,
                .color = if (selected) look.primary_text else look.theme.text,
                .truncate = .ellipsis,
                .max_lines = 1,
            });
        }
        if (mixed) {
            const provider = ui.div(c).row().maxW(128);
            defer provider.end();
            ui.text(c, m.provider, .{
                .size = 12,
                .color = if (selected) look.primary_text else look.faint,
                .truncate = .ellipsis,
                .max_lines = 1,
            });
        }
        if (m.fast) boltIcon(c, 12, if (active) look.primary_text else look.warning);
        if (selected) checkIcon(c, 14, if (active) look.primary_text else look.primary);
        if (!m.connected) {
            // `.model-badge`: transparent fill, 1px line border, 4px radius,
            // 10.5px faint text.
            const badge = ui.div(c).h(18).px(5.6).itemsCenter().rounded(4).bg(if (selected) look.accent_soft else look.raised).border(look.line);
            defer badge.end();
            ui.text(c, "no key", .{ .size = 10.5, .color = look.faint });
        }
        if (pick.clicked()) a.chooseModel(m.id);
    }
    const star = ui.div(c).size(22.4, 22.4).center().rounded(5).hover(look.hover).opacity(if (fav or hovered) 1 else 0).control();
    defer star.end();
    const star_hovered = star.hovered();
    c.addA11y(star.index, .button, if (fav) "Remove from favorites" else "Add to favorites", m.name, fav, true);
    ui.icon(c, if (fav) "star.fill" else "star", .{
        .size = 13,
        .color = if (fav) look.warning else if (star_hovered) look.heading else look.faint,
    });
    if (star.clicked()) a.toggleFavorite(m.id);
}

// ── slash commands ──────────────────────────────────────────────────────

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
    const list_h: f32 = @min(@as(f32, @floatFromInt(row_count)) * 40, 280);
    const panel_h = 14 + 28 + list_h;
    const panel = ui.div(c).fixed().offset(menuLeft(a, c, width), menuTop(a, c, panel_h)).w(width).h(panel_h).column().p(7).rounded(10).bg(look.raised).border(look.line).shadowLg().layer(9);
    defer panel.end();
    {
        const title = ui.div(c).row().wFull().h(28).px(8).itemsCenter().gap(6);
        defer title.end();
        ui.text(c, "Slash commands", .{ .size = 11.5, .weight = .semibold, .color = look.theme.muted });
        ui.spacer(c);
        ui.text(c, "↑↓ choose · ↵ insert · esc close", .{ .size = 10.5, .color = look.faint });
    }

    const list = ui.div(c).column().wFull().h(list_h).scrollY();
    c.node(list.index).style.scrollbar = .{ .overlay = look.line_strong };
    defer list.end();
    if (count == 0) {
        const empty = ui.div(c).row().wFull().h(40).px(8).itemsCenter();
        defer empty.end();
        ui.text(c, "No matching command", .{ .size = 12, .color = look.theme.muted });
        return;
    }
    var shown: usize = 0;
    for (a.commands) |cmd| {
        if (!commandMatches(cmd.name, query)) continue;
        const selected = shown == a.slash_index;
        const row = ui.div(c).row().wFull().h(40).px(8).rounded(6).itemsCenter().gap(10).bg(if (selected) look.accent_soft else look.raised).hover(look.accent_soft).control();
        defer row.end();
        ui.textf(c, .{ .size = 12.5, .mono = true, .weight = .semibold, .color = if (selected) look.primary_text else look.heading }, "/{s}", .{cmd.name});
        ui.text(c, cmd.description, .{
            .size = 11.5,
            .color = if (selected) look.primary_text else look.faint,
            .truncate = .ellipsis,
            .max_lines = 1,
        });
        ui.spacer(c);
        if (selected) ui.icon(c, "return", .{ .size = 10, .color = look.primary });
        if (row.clicked()) a.chooseCommand(cmd.name);
        shown += 1;
    }
}

fn commandMatches(name: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    return std.ascii.startsWithIgnoreCase(name, query) or containsIgnoreCase(name, query);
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
