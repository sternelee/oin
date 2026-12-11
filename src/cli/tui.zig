//! Full-screen terminal UI on the alternate screen. Top to bottom: header,
//! conversation, input box, status bar. The command menu, the approval
//! prompt and API key entry pop up above the input box. Drawing goes
//! through screen.zig's cell buffers, so a frame writes only what changed.
//!
//! The kernel is single-threaded (SQLite, QuickJS), so turns run on this
//! thread. While a turn waits on the model stream or on tools the kernel
//! calls `tick_hook`, which reads keys and redraws. stdout and stderr go to
//! a pipe while the UI runs, so anything children or plugins print lands in
//! the conversation instead of over the screen.

const std = @import("std");
const builtin = @import("builtin");
const oi = @import("oi");
const term = @import("term.zig");
const scr = @import("screen.zig");
const Md = @import("markdown.zig");
const repl = @import("repl.zig");
const clipboard = @import("clipboard.zig");
const osc = @import("osc.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Kernel = oi.Kernel;
const util = oi.util;
const json = oi.json;
const Key = term.Key;
const Style = scr.Style;
const Cell = scr.Cell;
const Buf = scr.Buf;
const Choice = repl.Choice;

const accent = Md.accent;
const bold = Md.bold;
const dim = Md.dim;
const reset = Md.reset;

const menu_rows = 8;
const history_max = 500;

fn nowMs(io: Io) i64 {
    return util.monoMs(io);
}

/// `t` was set less than `ms` ago.
fn armed(io: Io, t: i64, ms: i64) bool {
    return t != 0 and nowMs(io) - t < ms;
}

fn runeBytes(r: u21, buf: *[4]u8) []const u8 {
    const n = std.unicode.utf8Encode(r, buf) catch return "";
    return buf[0..n];
}

fn runesToString(a: Allocator, runes: []const u21) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (runes) |r| {
        var b: [4]u8 = undefined;
        out.appendSlice(a, runeBytes(r, &b)) catch break;
    }
    return out.items;
}

// ---- the composer's line editor -------------------------------------------------------

pub const Action = enum { none, submit, exit };

/// A screen row of the draft: runes [start, end).
const Row = struct { start: usize, end: usize };

const Layout = struct {
    rows: []Row,
    crow: usize,
    ccol: i32,
};

/// Splits the draft into screen rows of at most `w` columns (newlines start
/// a row) and finds the cursor's row and column.
fn layoutDraft(a: Allocator, d: []const u21, cur: usize, w: i32) Layout {
    var rows: std.ArrayList(Row) = .empty;
    var start: usize = 0;
    var col: i32 = 0;
    var crow: usize = 0;
    var ccol: i32 = 0;
    for (d, 0..) |r, i| {
        if (i == cur) {
            crow = rows.items.len;
            ccol = col;
        }
        if (r == '\n') {
            rows.append(a, .{ .start = start, .end = i }) catch {};
            start = i + 1;
            col = 0;
            continue;
        }
        const rw = scr.runeWidth(r);
        if (col + rw > w) {
            rows.append(a, .{ .start = start, .end = i }) catch {};
            start = i;
            col = 0;
            if (i == cur) {
                crow = rows.items.len;
                ccol = 0;
            }
        }
        col += rw;
    }
    if (cur == d.len) {
        if (col >= w) {
            rows.append(a, .{ .start = start, .end = d.len }) catch {};
            start = d.len;
            col = 0;
        }
        crow = rows.items.len;
        ccol = col;
    }
    rows.append(a, .{ .start = start, .end = d.len }) catch {};
    return .{ .rows = rows.items, .crow = crow, .ccol = ccol };
}

/// Index in `row` nearest to column `col`.
fn indexAtCol(d: []const u21, row: Row, col: i32) usize {
    var c: i32 = 0;
    for (row.start..row.end) |i| {
        if (c >= col) return i;
        c += scr.runeWidth(d[i]);
    }
    return row.end;
}

fn isWordRune(r: u21) bool {
    return r != ' ' and r != '\n' and r != '\t' and r != '/' and r != '-' and r != '.';
}

pub const Editor = struct {
    gpa: Allocator,
    io: Io,
    draft: std.ArrayList(u21) = .empty,
    cur: usize = 0,
    history: std.ArrayList([]const u8) = .empty,
    hist_idx: usize = 0,
    stash: std.ArrayList(u21) = .empty,
    hist_path: []const u8 = "",
    /// Highlighted menu item; null picks the current choice (or the first).
    sel: ?usize = null,
    /// Menu scroll.
    scroll: usize = 0,
    /// Esc closed the menu until the draft changes.
    dismissed: bool = false,
    ctrl_c_at: i64 = 0,
    esc_at: i64 = 0,
    /// Workspace files for the @-mention picker (gpa), and when they were listed.
    files: std.ArrayList([]const u8) = .empty,
    files_at: i64 = 0,
    files_root: []const u8 = "",

    pub fn init(e: *Editor, k: *Kernel) void {
        e.files_root = k.cfg.cwd;
        e.initHistory(k.arena.allocator(), k.cfg.db_path, k.cfg.no_save);
    }

    fn initHistory(e: *Editor, arena: Allocator, db_path: []const u8, no_save: bool) void {
        if (!no_save and !std.mem.eql(u8, db_path, ":memory:")) {
            e.hist_path = util.join(arena, &.{ util.dirname(db_path), "history" }) catch "";
            e.historyLoad();
        }
        e.hist_idx = e.history.items.len;
    }

    pub fn deinit(e: *Editor) void {
        for (e.files.items) |f| e.gpa.free(f);
        e.files.deinit(e.gpa);
        for (e.history.items) |h| e.gpa.free(h);
        e.history.deinit(e.gpa);
        e.draft.deinit(e.gpa);
        e.stash.deinit(e.gpa);
    }

    /// Entries are stored one per line with \ and newline escaped.
    fn historyLoad(e: *Editor) void {
        const data = util.readFile(e.gpa, e.io, e.hist_path, 16 << 20) orelse return;
        defer e.gpa.free(data);
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(e.gpa);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |l| lines.append(e.gpa, l) catch return;
        const from = lines.items.len -| history_max;
        for (lines.items[from..]) |l| {
            if (l.len == 0) continue;
            var b: std.ArrayList(u8) = .empty;
            var esc = false;
            for (l) |ch| {
                if (esc) {
                    b.append(e.gpa, if (ch == 'n') '\n' else ch) catch {};
                    esc = false;
                } else if (ch == '\\') {
                    esc = true;
                } else b.append(e.gpa, ch) catch {};
            }
            e.history.append(e.gpa, b.toOwnedSlice(e.gpa) catch continue) catch {};
        }
    }

    pub fn historyAdd(e: *Editor, line: []const u8) void {
        if (e.history.items.len > 0 and std.mem.eql(u8, e.history.items[e.history.items.len - 1], line)) return;
        const copy = e.gpa.dupe(u8, line) catch return;
        e.history.append(e.gpa, copy) catch {
            e.gpa.free(copy);
            return;
        };
        if (e.history.items.len > history_max) {
            e.gpa.free(e.history.orderedRemove(0));
        }
        if (e.hist_path.len == 0) return;
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(e.gpa);
        for (line) |ch| switch (ch) {
            '\\' => b.appendSlice(e.gpa, "\\\\") catch return,
            '\n' => b.appendSlice(e.gpa, "\\n") catch return,
            else => b.append(e.gpa, ch) catch return,
        };
        b.append(e.gpa, '\n') catch return;
        const dir = Io.Dir.cwd();
        dir.createDirPath(e.io, util.dirname(e.hist_path)) catch {};
        const f = dir.createFile(e.io, e.hist_path, .{ .truncate = false }) catch return;
        defer f.close(e.io);
        const end = f.length(e.io) catch return;
        f.writePositionalAll(e.io, b.items, end) catch {};
    }

    /// The `@` token the cursor is in: its start and what follows the `@`.
    fn mentionToken(e: *const Editor, a: Allocator) ?struct { start: usize, query: []const u8 } {
        var i = e.cur;
        while (i > 0) {
            const r = e.draft.items[i - 1];
            if (r == ' ' or r == '\n' or r == '\t') break;
            i -= 1;
        }
        if (i >= e.draft.items.len or e.draft.items[i] != '@') return null;
        if (i > 0) {
            const prev = e.draft.items[i - 1];
            if (prev != ' ' and prev != '\n' and prev != '\t' and prev != '(') return null;
        }
        return .{ .start = i, .query = runesToString(a, e.draft.items[i + 1 .. e.cur]) };
    }

    /// Lists the workspace (gitignore-aware) for the picker, at most every 15 s.
    fn ensureFiles(e: *Editor) void {
        const now = nowMs(e.io);
        if (e.files.items.len > 0 and now - e.files_at < 15_000) return;
        e.files_at = now;
        for (e.files.items) |f| e.gpa.free(f);
        e.files.clearRetainingCapacity();
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        var w = oi.glob.Walker.init(arena.allocator(), e.io, e.files_root, .{}) catch return;
        defer w.deinit();
        var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
        while (w.next() catch null) |entry| {
            if (e.files.items.len >= 20_000) break;
            e.files.append(e.gpa, e.gpa.dupe(u8, entry.rel) catch break) catch break;
            // directories can be mentioned too
            var d = std.fs.path.dirnamePosix(entry.rel);
            while (d) |dir| : (d = std.fs.path.dirnamePosix(dir)) {
                if (dirs.contains(dir)) break;
                dirs.put(arena.allocator(), dir, {}) catch break;
            }
        }
        for (dirs.keys()) |dir| e.files.append(e.gpa, std.fmt.allocPrint(e.gpa, "{s}/", .{dir}) catch continue) catch {};
    }

    /// Replaces the `@` token at the cursor with a mention of `path`.
    fn completeMention(e: *Editor, a: Allocator, start: usize, path: []const u8) void {
        const quoted = std.mem.findScalar(u8, path, ' ') != null;
        const ins = std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ if (quoted) "@\"" else "@", path, if (quoted) "\"" else "", if (std.mem.endsWith(u8, path, "/")) "" else " " }) catch return;
        e.removeRange(start, e.cur);
        e.cur = start;
        e.insertText(ins);
    }

    pub fn text(e: *const Editor, a: Allocator) []const u8 {
        return runesToString(a, e.draft.items);
    }

    pub fn setDraft(e: *Editor, s: []const u8) void {
        e.draft.clearRetainingCapacity();
        var it: scr.Runes = .{ .s = s };
        while (it.next()) |r| e.draft.append(e.gpa, r) catch break;
        e.cur = e.draft.items.len;
        e.edited();
    }

    fn edited(e: *Editor) void {
        e.sel = null;
        e.scroll = 0;
        e.dismissed = false;
    }

    pub fn insertText(e: *Editor, s: []const u8) void {
        var runes: std.ArrayList(u21) = .empty;
        defer runes.deinit(e.gpa);
        var after_cr = false;
        var it: scr.Runes = .{ .s = s };
        while (it.next()) |r| {
            var ch = r;
            if (ch == '\n' and after_cr) { // \r\n
                after_cr = false;
                continue;
            }
            after_cr = ch == '\r';
            if (ch == '\r') ch = '\n'; // terminals paste line breaks as \r
            if (ch < 0x20 and ch != '\n' and ch != '\t') continue;
            runes.append(e.gpa, ch) catch break;
        }
        if (runes.items.len > 0) {
            e.draft.insertSlice(e.gpa, e.cur, runes.items) catch return;
            e.cur += runes.items.len;
        }
        e.edited();
    }

    fn wordLeft(e: *const Editor) usize {
        var i = e.cur;
        const d = e.draft.items;
        while (i > 0 and !isWordRune(d[i - 1])) i -= 1;
        while (i > 0 and isWordRune(d[i - 1])) i -= 1;
        return i;
    }

    fn wordRight(e: *const Editor) usize {
        var i = e.cur;
        const d = e.draft.items;
        while (i < d.len and !isWordRune(d[i])) i += 1;
        while (i < d.len and isWordRune(d[i])) i += 1;
        return i;
    }

    fn removeRange(e: *Editor, from: usize, to: usize) void {
        if (to <= from) return;
        e.draft.replaceRangeAssumeCapacity(from, to - from, &.{});
    }

    pub fn handleKey(e: *Editor, k: *Kernel, a: Allocator, menu: *Menu, key: Key, width: i32) Action {
        const n = menu.items.len;
        if (menu.visible) {
            if (e.sel == null) e.sel = menu.defaultSel();
            if (e.sel.? >= n) e.sel = n - 1;
        }
        if (key == .none) return .none; // a redraw tick
        if (key != .ctrl_c) e.ctrl_c_at = 0;
        if (key != .esc) e.esc_at = 0;
        const lay = layoutDraft(a, e.draft.items, e.cur, width);
        const rows = lay.rows;
        const crow = lay.crow;
        const ccol = lay.ccol;
        switch (key) {
            .eof => return .exit,
            .rune => |r| {
                var b: [4]u8 = undefined;
                e.insertText(runeBytes(r, &b));
            },
            .paste => |t| e.insertText(t),
            .enter => {
                if (menu.visible and menu.mention) {
                    e.completeMention(a, menu.mention_start, menu.items[e.sel.?].label);
                    return .none;
                }
                if (menu.visible) {
                    const sel = e.sel.?;
                    const item = menu.items[sel];
                    if (menu.cmd_phase and menu.cmds[sel] == kernel_cmd) {
                        if (menu.takes_args[sel]) {
                            e.setDraft(std.fmt.allocPrint(a, "{s} ", .{item.label}) catch return .none);
                            e.dismissed = true;
                            return .none;
                        }
                        e.setDraft(item.label);
                        return .submit;
                    }
                    if (menu.cmd_phase) {
                        const c = &repl.list[menu.cmds[sel]];
                        if (c.choices != null or std.mem.startsWith(u8, c.args, "<")) {
                            e.setDraft(std.fmt.allocPrint(a, "/{s} ", .{c.name}) catch return .none); // open its argument picker
                            return .none;
                        }
                        e.setDraft(item.label);
                    } else {
                        e.setDraft(std.fmt.allocPrint(a, "/{s} {s}", .{ menu.cmd.?.name, item.label }) catch return .none);
                    }
                    return .submit;
                }
                if (e.cur > 0 and e.draft.items[e.cur - 1] == '\\') {
                    e.draft.items[e.cur - 1] = '\n';
                    return .none;
                }
                for (e.draft.items) |r| if (r != ' ' and r != '\n' and r != '\t') return .submit;
            },
            .newline => e.insertText("\n"),
            .tab => if (menu.visible) {
                const sel = e.sel.?;
                if (menu.mention) {
                    e.completeMention(a, menu.mention_start, menu.items[sel].label);
                } else if (menu.cmd_phase and menu.cmds[sel] == kernel_cmd) {
                    e.setDraft(std.fmt.allocPrint(a, "{s} ", .{menu.items[sel].label}) catch return .none);
                    e.dismissed = true;
                } else if (menu.cmd_phase) {
                    const c = repl.list[menu.cmds[sel]];
                    e.setDraft(std.fmt.allocPrint(a, "/{s}{s}", .{ c.name, if (c.args.len > 0) " " else "" }) catch return .none);
                } else {
                    e.setDraft(std.fmt.allocPrint(a, "/{s} {s}", .{ menu.cmd.?.name, menu.items[sel].label }) catch return .none);
                }
            },
            .shift_tab => {
                k.cfg.mode = k.cfg.mode.next();
                k.cfg.mode_by_user = true;
            },
            .up => {
                if (menu.visible) {
                    e.sel = (e.sel.? + n - 1) % n;
                } else if (crow > 0) {
                    e.cur = indexAtCol(e.draft.items, rows[crow - 1], ccol);
                } else if (e.hist_idx > 0) {
                    if (e.hist_idx == e.history.items.len) {
                        e.stash.clearRetainingCapacity();
                        e.stash.appendSlice(e.gpa, e.draft.items) catch {};
                    }
                    e.hist_idx -= 1;
                    e.setDraft(e.history.items[e.hist_idx]);
                    e.dismissed = true; // recalled commands don't reopen the menu
                }
            },
            .down => {
                if (menu.visible) {
                    e.sel = (e.sel.? + 1) % n;
                } else if (crow + 1 < rows.len) {
                    e.cur = indexAtCol(e.draft.items, rows[crow + 1], ccol);
                } else if (e.hist_idx < e.history.items.len) {
                    e.hist_idx += 1;
                    if (e.hist_idx == e.history.items.len) {
                        e.setDraft(runesToString(a, e.stash.items));
                    } else e.setDraft(e.history.items[e.hist_idx]);
                    e.dismissed = true;
                }
            },
            .left => e.cur -|= 1,
            .right => {
                if (e.cur < e.draft.items.len) e.cur += 1;
            },
            .home => e.cur = rows[crow].start,
            .end => e.cur = rows[crow].end,
            .word_left => e.cur = e.wordLeft(),
            .word_right => e.cur = e.wordRight(),
            .backspace => if (e.cur > 0) {
                e.cur -= 1;
                _ = e.draft.orderedRemove(e.cur);
                e.edited();
            },
            .delete => if (e.cur < e.draft.items.len) {
                _ = e.draft.orderedRemove(e.cur);
                e.edited();
            },
            .word_backspace => {
                const i = e.wordLeft();
                e.removeRange(i, e.cur);
                e.cur = i;
                e.edited();
            },
            .word_delete => {
                e.removeRange(e.cur, e.wordRight());
                e.edited();
            },
            .ctrl_u => {
                var s = rows[crow].start;
                if (s == e.cur and s > 0) s -= 1; // at a line start: join with the line above
                e.removeRange(s, e.cur);
                e.cur = s;
                e.edited();
            },
            .ctrl_k => {
                var end = rows[crow].end;
                if (end == e.cur and end < e.draft.items.len) end += 1;
                e.removeRange(e.cur, end);
                e.edited();
            },
            .esc => {
                if (menu.visible) {
                    e.dismissed = true;
                } else if (e.draft.items.len > 0) {
                    if (armed(e.io, e.esc_at, 1000)) {
                        e.setDraft("");
                        e.esc_at = 0;
                    } else e.esc_at = nowMs(e.io);
                }
            },
            .ctrl_c => {
                if (e.draft.items.len > 0) {
                    e.setDraft("");
                    e.hist_idx = e.history.items.len;
                } else if (armed(e.io, e.ctrl_c_at, 2000)) {
                    return .exit;
                } else e.ctrl_c_at = nowMs(e.io);
            },
            .ctrl_d => {
                if (e.draft.items.len == 0) return .exit;
                if (e.cur < e.draft.items.len) {
                    _ = e.draft.orderedRemove(e.cur);
                    e.edited();
                }
            },
            else => {},
        }
        return .none;
    }
};

// ---- the command menu -----------------------------------------------------------------

/// `Menu.cmds` entry of a command the kernel expands (not a `repl.list` one).
const kernel_cmd = std.math.maxInt(usize);

pub const Menu = struct {
    visible: bool = false,
    /// Choosing a command (no space typed yet).
    cmd_phase: bool = false,
    /// Completing an @-mention; the token starts at `mention_start`.
    mention: bool = false,
    mention_start: usize = 0,
    /// Command phase: whether the item takes arguments (kernel commands).
    takes_args: []bool = &.{},
    /// Argument phase: the command being completed.
    cmd: ?*const repl.Command = null,
    items: []Choice = &.{},
    /// Command phase: `repl.list` index of each item.
    cmds: []usize = &.{},
    noun: []const u8 = "",

    fn defaultSel(m: *const Menu) usize {
        for (m.items, 0..) |c, i| if (c.current) return i;
        return 0;
    }

    /// While a turn runs, argument pickers stay closed: their sources read
    /// the kernel's store, which is busy until the turn ends.
    fn build(e: *Editor, s: *repl.Session, a: Allocator, busy: bool) Menu {
        var m: Menu = .{};
        if (e.dismissed or e.draft.items.len == 0) return m;
        if (e.mentionToken(a)) |tok| return mentionMenu(e, a, tok.start, tok.query);
        if (e.draft.items[0] != '/') return m;
        const draft = e.text(a);
        if (std.mem.findScalar(u8, draft, '\n') != null) return m;
        const Ranked = struct { i: usize, r: u8 };
        var ranked: std.ArrayList(Ranked) = .empty;
        var items: std.ArrayList(Choice) = .empty;
        const less = struct {
            fn less(_: void, x: Ranked, y: Ranked) bool {
                return x.r < y.r;
            }
        }.less;
        if (std.mem.findScalar(u8, draft, ' ')) |sp| {
            const cmd = repl.find(draft[1..sp]) orelse return m;
            const source = cmd.choices orelse return m;
            if (busy) return m;
            const q = std.ascii.allocLowerString(a, std.mem.trimStart(u8, draft[sp + 1 ..], " \t")) catch return m;
            const all = source(s, a, q) catch return m;
            for (all, 0..) |c, i| {
                var r = repl.matchRank(c.label, q);
                if (r == null and q.len > 0 and std.ascii.findIgnoreCase(c.desc, q) != null) r = 4;
                if (r) |rr| ranked.append(a, .{ .i = i, .r = rr }) catch {};
            }
            std.sort.insertion(Ranked, ranked.items, {}, less);
            for (ranked.items) |x| items.append(a, all[x.i]) catch {};
            m.cmd = cmd;
            m.noun = cmd.noun;
        } else {
            const q = std.ascii.allocLowerString(a, draft[1..]) catch return m;
            for (repl.list, 0..) |c, i| {
                var r = repl.matchRank(c.name, q);
                for (c.aliases) |al| {
                    if (repl.matchRank(al, q)) |ra| {
                        if (r == null or ra < r.?) r = ra;
                    }
                }
                if (r) |rr| ranked.append(a, .{ .i = i, .r = rr }) catch {};
            }
            std.sort.insertion(Ranked, ranked.items, {}, less);
            var cmds: std.ArrayList(usize) = .empty;
            var takes: std.ArrayList(bool) = .empty;
            for (ranked.items) |x| {
                const c = repl.list[x.i];
                var desc = c.desc;
                if (c.aliases.len > 0) {
                    const al = std.mem.join(a, ", /", c.aliases) catch "";
                    desc = std.fmt.allocPrint(a, "{s}  (/{s})", .{ c.desc, al }) catch c.desc;
                }
                items.append(a, .{ .label = std.fmt.allocPrint(a, "/{s}", .{c.name}) catch c.name, .desc = desc }) catch {};
                cmds.append(a, x.i) catch {};
                takes.append(a, c.args.len > 0) catch {};
            }
            // commands the agent expands: /compact, custom commands, skills, MCP prompts
            const K = struct { name: []const u8, desc: []const u8, args: bool };
            var extra: std.ArrayList(K) = .empty;
            for (oi.commands.builtin) |c| extra.append(a, .{ .name = c.name, .desc = c.description, .args = false }) catch {};
            for (s.k.commands.list.items) |c| extra.append(a, .{ .name = c.name, .desc = if (c.argument_hint.len > 0) std.fmt.allocPrint(a, "{s}  {s}", .{ c.description, c.argument_hint }) catch c.description else c.description, .args = c.argument_hint.len > 0 }) catch {};
            for (s.k.skills.list.items) |sk| extra.append(a, .{ .name = sk.name, .desc = std.fmt.allocPrint(a, "skill · {s}", .{util.firstLine(sk.description, 120)}) catch sk.description, .args = false }) catch {};
            for (s.mcp_commands) |c| extra.append(a, .{ .name = c.label, .desc = c.desc, .args = c.current }) catch {};
            var kr: std.ArrayList(Ranked) = .empty;
            for (extra.items, 0..) |c, i| if (repl.matchRank(c.name, q)) |rr| kr.append(a, .{ .i = i, .r = rr }) catch {};
            std.sort.insertion(Ranked, kr.items, {}, less);
            for (kr.items) |x| {
                const c = extra.items[x.i];
                if (repl.find(c.name) != null) continue; // a built-in UI command wins
                items.append(a, .{ .label = std.fmt.allocPrint(a, "/{s}", .{c.name}) catch c.name, .desc = c.desc }) catch {};
                cmds.append(a, kernel_cmd) catch {};
                takes.append(a, c.args) catch {};
            }
            m.cmd_phase = true;
            m.cmds = cmds.items;
            m.takes_args = takes.items;
            m.noun = "Commands";
        }
        m.items = items.items;
        m.visible = m.items.len > 0;
        return m;
    }
};

/// The @-mention picker: workspace files and folders ranked against what
/// follows the `@` (basename matches first).
fn mentionMenu(e: *Editor, a: Allocator, start: usize, query: []const u8) Menu {
    var m: Menu = .{ .mention = true, .mention_start = start, .noun = "Files" };
    e.ensureFiles();
    const q = std.ascii.allocLowerString(a, query) catch return m;
    const Ranked = struct { i: usize, r: u16 };
    var ranked: std.ArrayList(Ranked) = .empty;
    for (e.files.items, 0..) |f, i| {
        const base = std.fs.path.basenamePosix(std.mem.trimEnd(u8, f, "/"));
        const rb = repl.matchRank(base, q);
        const rf = if (rb != null) null else repl.matchRank(f, q);
        if (rb == null and rf == null) continue;
        // basename hits beat path hits; shorter paths break ties
        const score: u16 = @as(u16, if (rb) |x| x else 4 + @as(u16, rf.?)) * 512 + @as(u16, @intCast(@min(f.len, 511)));
        ranked.append(a, .{ .i = i, .r = score }) catch break;
    }
    std.mem.sort(Ranked, ranked.items, {}, struct {
        fn lt(_: void, x: Ranked, y: Ranked) bool {
            return x.r < y.r;
        }
    }.lt);
    var items: std.ArrayList(Choice) = .empty;
    for (ranked.items[0..@min(ranked.items.len, 200)]) |x| {
        const f = e.files.items[x.i];
        items.append(a, .{ .label = f, .desc = if (std.mem.endsWith(u8, f, "/")) "folder" else "" }) catch break;
    }
    m.items = items.items;
    m.visible = m.items.len > 0;
    return m;
}

// ---- conversation entries -------------------------------------------------------------

const EntryKind = enum { user, assistant, thinking, tool, text };
const ToolState = enum { running, ok, failed };

const PendingAsk = struct {
    id: u32,
    tool: []const u8,
    text: []const u8,
    /// What "always" saves ("" when no rule fits the call).
    rules: []const u8 = "",
};

/// A media attachment waiting to go out with the next prompt, shown in the
/// draft as "[image #N]", "[pdf #N]" or "[audio #N]" (gpa strings).
const PendingImage = struct {
    n: u32,
    kind: oi.media.Kind = .image,
    media_type: []const u8,
    data: []const u8,
    name: []const u8 = "",
};

const Entry = struct {
    kind: EntryKind,
    /// Prompt, reply, thinking, tool preview, or preformatted ANSI.
    text: std.ArrayList(u8) = .empty,
    tool_id: []const u8 = "",
    tool_name: []const u8 = "",
    result: []const u8 = "",
    state: ToolState = .running,
    /// An `agent` call: its sub-agent's live status line (gpa).
    status: []const u8 = "",
    /// Sub-agent tool calls so far.
    agent_calls: u32 = 0,
    /// A blank row above.
    gap: bool = true,
    version: u32 = 0,
    cache: std.ArrayList([]Cell) = .empty,
    cache_arena: std.heap.ArenaAllocator,
    cache_key: [3]i64 = .{ -1, -1, -1 },
    /// Incremental streaming state for `.assistant` entries so streaming frames
    /// only render newly completed lines + the 1 active trailing line (O(N) total).
    stream_md: ?Md = null,
    stream_pos: usize = 0,
    stream_committed: usize = 0,
    stream_width: i32 = -1,
    tail_arena: ?std.heap.ArenaAllocator = null,
    /// Collapsed `.thinking` cache key: total newline count (avoids relayout when
    /// thinking tokens on line 4+ don't change the 3-line preview or line count).
    think_nls: usize = 0,
    think_has_3: bool = false,
};

const Piece = struct { text: []const u8, hang: i32 };

const Tr = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, hh: i32 = 0, total: i32 = 0, start: i32 = 0, max_scroll: i32 = 0, thumb: i32 = 0, pos: i32 = 0 };
const Span = struct { x0: i32 = 0, x1: i32 = 0, cmd: []const u8 = "" };

/// Output the capture thread collected; lives as long as the process,
/// because the thread may still be blocked on the pipe after the UI exits.
const Captured = struct {
    io: Io,
    mu: Io.Mutex = .init,
    buf: std.ArrayList(u8) = .empty,
    cap: term.Capture = .{},

    fn reader(c: *Captured) void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = c.cap.read(&chunk);
            if (n <= 0) return;
            c.mu.lockUncancelable(c.io);
            c.buf.appendSlice(std.heap.page_allocator, chunk[0..@intCast(n)]) catch {};
            c.mu.unlock(c.io);
        }
    }
};

/// What the terminal was last told about this program (see osc.zig).
const Report = struct {
    /// The root status report last sent; only a change is sent again.
    last: osc.StatusBuf = undefined,
    last_len: usize = 0,
    /// How the last turn ended, shown while the prompt waits.
    outcome: osc.State = .idle,
    /// The error an `error` outcome reports (gpa).
    outcome_msg: std.ArrayList(u8) = .empty,
    /// The terminal's OSC 7577 token; "" sends no resume reports.
    token: []const u8 = "",
    /// The command that starts the UI again; the session flag is added.
    cmd: []const []const u8 = &.{},
    /// The session the last resume report named (gpa); null before the first.
    sid: ?[]const u8 = null,
    /// The terminal went away: its resume record stays.
    tty_gone: bool = false,

    fn setOutcome(r: *Report, gpa: Allocator, state: osc.State, msg: []const u8) void {
        r.outcome = state;
        r.outcome_msg.clearRetainingCapacity();
        r.outcome_msg.appendSlice(gpa, util.firstLine(msg, 400)) catch {};
    }
};

// ---- swarm panel ------------------------------------------------------------------------

/// How much of the swarm panel is open: the strip alone, the strip plus the
/// selected swarm's activity, or the activity in place of the conversation.
const SwarmPanel = enum { off, focused, full };

/// One chip of the swarm panel: a live or settled `/swarm` worker of this
/// session, or a request that has not started yet. Borrowed per frame.
const SwarmItem = struct {
    /// The request id: stable from queue to settle, so the selection and the
    /// age survive the transition to a started session.
    key: []const u8,
    /// The child session id ("" until it starts).
    id: []const u8 = "",
    description: []const u8,
    /// Queued requests only: the task, shown in place of the activity tail.
    task: []const u8 = "",
    state: oi.subagent.SwarmState = .queued,
    stopped: bool = false,
    ended_ms: i64 = 0,
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
};

/// When the panel first saw a swarm (gpa), for its age: entries record when
/// they settle but not when they start.
const SwarmSeen = struct { key: []const u8, ms: i64 };

pub const Ui = struct {
    k: *Kernel,
    gpa: Allocator,
    io: Io,
    s: *repl.Session,
    tty: term.Tty,
    saved: term.Saved,
    keys: term.KeyReader,
    ed: Editor,
    title: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(*Entry) = .empty,
    /// The reply or thinking block being streamed.
    open: ?*Entry = null,
    /// The captured output being appended to.
    out_entry: ?*Entry = null,
    /// Rows scrolled up from the bottom; 0 follows new output.
    scroll: i32 = 0,
    last_total: i32 = 0,
    /// Ctrl+O: full tool output and thinking.
    detail: bool = false,
    /// Conversation layout of the last frame, for mouse hit tests.
    tr: Tr = .{},
    /// Set when streamed tokens arrived since the last drawn frame.
    stream_dirty: bool = false,
    /// The left button went down in the conversation.
    selecting: bool = false,
    /// A selection is shown.
    sel_on: bool = false,
    /// Where the drag started and where it is now: conversation row, column.
    sel_a: [2]i32 = .{ 0, 0 },
    sel_b: [2]i32 = .{ 0, 0 },
    /// The scrollbar thumb is being dragged, grabbed at this row of it.
    drag_bar: bool = false,
    drag_grab: i32 = 0,
    /// Clickable status bar items.
    foot_y: i32 = -1,
    foot: [3]Span = .{ .{}, .{}, .{} },
    /// The prompt being typed when a status bar click opened a picker.
    held: []const u8 = "",
    /// That picker is open; closing it puts `held` back.
    foot_pick: bool = false,
    cur: Buf = .{},
    prev: Buf = .{},
    redraw: bool = false,
    cursor: ?scr.Cursor = null,
    last_draw: i64 = 0,
    /// A turn is running.
    busy: bool = false,
    /// A turn or command is running; the kernel is not reentrant.
    in_kernel: bool = false,
    in_tick: bool = false,
    started: i64 = 0,
    turn_error: bool = false,
    queue: std.ArrayList([]const u8) = .empty,
    quit: bool = false,
    hint: std.ArrayList(u8) = .empty,
    hint_at: i64 = 0,
    /// Brief confirmation box at the top right, such as a clipboard copy.
    toast: std.ArrayList(u8) = .empty,
    toast_at: i64 = 0,
    // approval prompt (the head of `asks` is on screen)
    asking: bool = false,
    ask_tool: []const u8 = "",
    ask_text: []const u8 = "",
    ask_sel: usize = 0,
    ask_rules: []const u8 = "",
    /// Approval requests waiting their turn on screen (several agents can
    /// ask at once). Strings are gpa-owned.
    asks: std.ArrayList(PendingAsk) = .empty,
    /// Images pasted into the draft.
    images: std.ArrayList(PendingImage) = .empty,
    next_image: u32 = 0,
    // API key entry
    key_for: []const u8 = "",
    key_label: []const u8 = "",
    key_hint: []const u8 = "",
    key_buf: std.ArrayList(u21) = .empty,
    /// Last mode written to config.
    mode_seen: oi.config.PermissionMode = .ask,
    captured: ?*Captured = null,
    /// Terminal reports (OSC 7501 status, OSC 7577 resume).
    report: Report = .{},
    out_part: std.ArrayList(u8) = .empty,
    loop_arena: std.heap.ArenaAllocator,
    tick_arena: std.heap.ArenaAllocator,
    /// Kept for the key entry and the approval prompt (gpa).
    owned: std.heap.ArenaAllocator,
    /// Swarm panel: off shows only the strip above the input box, focused
    /// adds the selected swarm's activity, full replaces the conversation.
    swarm_mode: SwarmPanel = .off,
    swarm_sel: usize = 0,
    /// Request id of the selected swarm (gpa), so the selection follows the
    /// same swarm as the list changes.
    swarm_sel_key: []const u8 = "",
    swarm_seen: std.ArrayList(SwarmSeen) = .empty,
    /// Cached activity tail of the selected swarm: `allEvents` runs again
    /// only when its session head (or the view size) changes. `scratch` is
    /// per frame, so the cache lives in its own arena.
    swarm_arena: std.heap.ArenaAllocator,
    swarm_tail_sid: []const u8 = "",
    swarm_tail_head: []const u8 = "",
    swarm_tail_max: usize = 0,
    swarm_tail_width: usize = 0,
    swarm_tail: []const []const u8 = &.{},

    /// Scratch memory for the current frame or key.
    fn scratch(ui: *Ui) Allocator {
        return if (ui.in_tick or ui.asking) ui.tick_arena.allocator() else ui.loop_arena.allocator();
    }

    fn fmt(ui: *Ui, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(ui.scratch(), f, args) catch "";
    }

    fn now(ui: *Ui) i64 {
        return nowMs(ui.io);
    }

    // ---- entries ----------------------------------------------------------------------

    fn entryNew(ui: *Ui, kind: EntryKind, gap: bool) *Entry {
        const e = ui.gpa.create(Entry) catch @panic("out of memory");
        e.* = .{ .kind = kind, .gap = gap, .cache_arena = .init(ui.gpa) };
        ui.entries.append(ui.gpa, e) catch @panic("out of memory");
        ui.out_entry = null;
        return e;
    }

    fn entryAdd(ui: *Ui, e: *Entry, s: []const u8) void {
        e.text.appendSlice(ui.gpa, s) catch {};
        e.version += 1;
    }

    fn entryFree(ui: *Ui, e: *Entry) void {
        e.text.deinit(ui.gpa);
        ui.gpa.free(e.tool_id);
        ui.gpa.free(e.tool_name);
        ui.gpa.free(e.result);
        ui.gpa.free(e.status);
        if (e.stream_md) |*md| md.deinit();
        if (e.tail_arena) |*ta| ta.deinit();
        e.cache_arena.deinit();
        ui.gpa.destroy(e);
    }

    fn releaseStreamState(e: *Entry) void {
        if (e.stream_md) |*md| {
            md.deinit();
            e.stream_md = null;
        }
        if (e.tail_arena) |*ta| {
            ta.deinit();
            e.tail_arena = null;
        }
        e.stream_pos = 0;
        e.stream_committed = 0;
        e.stream_width = -1;
    }

    fn addText(ui: *Ui, ansi: []const u8, gap: bool) void {
        ui.entryAdd(ui.entryNew(.text, gap), ansi);
        ui.open = null;
    }

    fn clearEntries(ui: *Ui) void {
        for (ui.entries.items) |e| ui.entryFree(e);
        ui.entries.clearRetainingCapacity();
        ui.open = null;
        ui.out_entry = null;
        ui.scroll = 0;
        ui.last_total = 0;
    }

    fn findTool(ui: *Ui, id: []const u8) ?*Entry {
        var i = ui.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = ui.entries.items[i];
            if (e.kind == .tool and std.mem.eql(u8, e.tool_id, id)) return e;
        }
        return null;
    }

    fn addTool(ui: *Ui, id: []const u8, name: []const u8, preview: []const u8) void {
        const n = ui.entries.items.len;
        const prev_tool = n > 0 and ui.entries.items[n - 1].kind == .tool;
        const e = ui.entryNew(.tool, !prev_tool);
        e.tool_id = ui.gpa.dupe(u8, id) catch "";
        e.tool_name = ui.gpa.dupe(u8, name) catch "";
        ui.entryAdd(e, preview);
        ui.open = null;
    }

    fn setResult(ui: *Ui, e: *Entry, content: []const u8, is_error: bool) void {
        ui.gpa.free(e.result);
        e.result = ui.gpa.dupe(u8, content) catch "";
        e.state = if (is_error) .failed else .ok;
        e.version += 1;
    }

    fn entryPieces(ui: *Ui, a: Allocator, e: *Entry) []Piece {
        var out: std.ArrayList(Piece) = .empty;
        const text = e.text.items;
        const P = struct {
            fn add(o: *std.ArrayList(Piece), al: Allocator, t: []const u8, hang: i32) void {
                o.append(al, .{ .text = t, .hang = hang }) catch {};
            }
        };
        switch (e.kind) {
            .user => {
                const body = util.replaceAll(a, util.trimSpace(text), "\n", "\n  ") catch text;
                P.add(&out, a, std.fmt.allocPrint(a, accent ++ bold ++ "› " ++ reset ++ bold ++ "{s}" ++ reset, .{body}) catch "", 2);
            },
            .assistant => P.add(&out, a, Md.renderAll(a, std.mem.trimStart(u8, text, "\n "), @intCast(@max(ui.cur.w, 0))) catch text, 0),
            .thinking => {
                const trimmed = util.trimSpace(text);
                if (!ui.detail) {
                    // Fast collapsed path: scan only the first 3 lines and count the rest with SIMD.
                    var pos: usize = 0;
                    var first3: [3][]const u8 = undefined;
                    var n: usize = 0;
                    var rest_lines: usize = 0;
                    while (n < 3) {
                        if (std.mem.findScalarPos(u8, trimmed, pos, '\n')) |nl| {
                            first3[n] = trimmed[pos..nl];
                            n += 1;
                            pos = nl + 1;
                        } else {
                            first3[n] = trimmed[pos..];
                            n += 1;
                            pos = trimmed.len;
                            break;
                        }
                    }
                    if (pos < trimmed.len) {
                        rest_lines = std.mem.countScalar(u8, trimmed[pos..], '\n') + 1;
                    } else if (trimmed.len > 0 and n == 3 and trimmed[trimmed.len - 1] == '\n') {
                        rest_lines = 1;
                    }
                    const body = std.mem.join(a, "\n  ", first3[0..n]) catch "";
                    const more = if (rest_lines > 0) std.fmt.allocPrint(a, "\n  … {d} more lines · ctrl+o", .{rest_lines}) catch "" else "";
                    P.add(&out, a, std.fmt.allocPrint(a, "\x1b[2;3m∴ {s}{s}" ++ reset, .{ body, more }) catch "", 2);
                } else {
                    var lines: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.splitScalar(u8, trimmed, '\n');
                    while (it.next()) |l| lines.append(a, l) catch {};
                    const body = std.mem.join(a, "\n  ", lines.items) catch "";
                    P.add(&out, a, std.fmt.allocPrint(a, "\x1b[2;3m∴ {s}" ++ reset, .{body}) catch "", 2);
                }
            },
            .tool => {
                const dot = switch (e.state) {
                    .running => "\x1b[33m●",
                    .ok => "\x1b[32m●",
                    .failed => "\x1b[31m●",
                };
                const is_agent = std.mem.eql(u8, e.tool_name, oi.subagent.tool_name);
                const glyph = if (is_agent) (switch (e.state) {
                    .running => "\x1b[35m◆",
                    .ok => "\x1b[32m◆",
                    .failed => "\x1b[31m◆",
                }) else dot;
                P.add(&out, a, std.fmt.allocPrint(a, "{s}" ++ reset ++ " " ++ bold ++ "{s}" ++ reset ++ " " ++ dim ++ "{s}" ++ reset, .{ glyph, e.tool_name, util.firstLine(text, 300) }) catch "", 2);
                if (e.status.len > 0) {
                    P.add(&out, a, std.fmt.allocPrint(a, "\x1b[35m  ┊ " ++ reset ++ dim ++ "{s}" ++ reset, .{util.firstLine(e.status, 300)}) catch "", 4);
                }
                if (e.state == .running) {
                    if (e.status.len == 0) P.add(&out, a, dim ++ "  ⎿ running…" ++ reset, 4);
                    return out.items;
                }
                const body = util.trimSpace(oi.gate.stripTaintAlloc(a, e.result) catch oi.gate.stripTaint(e.result));
                if (body.len == 0) return out.items;
                var lines: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, body, '\n');
                while (it.next()) |l| lines.append(a, l) catch {};
                const n = @min(lines.items.len, @as(usize, if (ui.detail) 200 else 3));
                const color = if (e.state == .failed) "\x1b[31m" else dim;
                for (lines.items[0..n], 0..) |l, i| {
                    P.add(&out, a, std.fmt.allocPrint(a, "{s}  {s} {s}" ++ reset, .{ color, if (i == 0) "⎿" else " ", l }) catch "", 4);
                }
                if (n < lines.items.len) P.add(&out, a, std.fmt.allocPrint(a, dim ++ "    … {d} more lines · ctrl+o" ++ reset, .{lines.items.len - n}) catch "", 4);
            },
            .text => P.add(&out, a, text, 0),
        }
        return out.items;
    }

    fn entryRows(ui: *Ui, e: *Entry, width: i32) []const []Cell {
        const key = [3]i64{ width, e.version, @intFromBool(ui.detail) };
        if (std.mem.eql(i64, &e.cache_key, &key) and e.cache.items.len > 0) return visibleRows(e.cache.items);

        // Fast-path collapsed `.thinking`: if already past 3 lines and total newline
        // count didn't change, the rendered 3-line preview is byte-identical.
        if (e.kind == .thinking and !ui.detail and e.cache.items.len > 0 and
            e.cache_key[0] == width and e.cache_key[2] == 0 and e.think_has_3)
        {
            const trimmed = util.trimSpace(e.text.items);
            const nls = std.mem.countScalar(u8, trimmed, '\n');
            if (nls == e.think_nls) {
                e.cache_key = key;
                return e.cache.items;
            }
        }

        // Incremental O(N) streaming path for active `.assistant` entries.
        if (e.kind == .assistant and ui.open == e) {
            return ui.entryRowsStreaming(e, width, key);
        }

        // If this entry just finished streaming at the same width, commit its final
        // trailing line into `cache_arena` and release streaming state in O(1).
        if (e.kind == .assistant and e.stream_md != null and e.stream_width == width) {
            const trimmed = std.mem.trimStart(u8, e.text.items, "\n ");
            e.cache.shrinkRetainingCapacity(e.stream_committed);
            if (e.stream_pos <= trimmed.len) {
                const a = e.cache_arena.allocator();
                const md = &e.stream_md.?;
                const res = md.feedCompleteLines(trimmed[e.stream_pos..]);
                if (res.ansi.len > 0) scr.layoutAnsi(a, &e.cache, res.ansi, width, 0, .{}) catch {};
                const tail = trimmed[e.stream_pos + res.consumed ..];
                if (tail.len > 0) {
                    const tail_ansi = md.renderTrailingLine(ui.scratch(), tail) catch tail;
                    if (tail_ansi.len > 0) scr.layoutAnsi(a, &e.cache, tail_ansi, width, 0, .{}) catch {};
                }
            }
            releaseStreamState(e);
            const vis = visibleRows(e.cache.items);
            e.cache.shrinkRetainingCapacity(vis.len);
            e.cache_key = key;
            return e.cache.items;
        }
        if (e.stream_md != null) releaseStreamState(e);

        _ = e.cache_arena.reset(.retain_capacity);
        e.cache = .empty;
        const a = e.cache_arena.allocator();
        for (ui.entryPieces(ui.scratch(), e)) |p| scr.layoutAnsi(a, &e.cache, p.text, width, p.hang, .{}) catch {};
        const vis = visibleRows(e.cache.items);
        e.cache.shrinkRetainingCapacity(vis.len);
        if (e.kind == .thinking and !ui.detail) {
            const trimmed = util.trimSpace(e.text.items);
            e.think_nls = std.mem.countScalar(u8, trimmed, '\n');
            e.think_has_3 = e.think_nls >= 3;
        } else {
            e.think_has_3 = false;
        }
        e.cache_key = key;
        return e.cache.items;
    }

    fn visibleRows(rows: []const []Cell) []const []Cell {
        var len = rows.len;
        while (len > 1) {
            const r = rows[len - 1];
            var is_blank = true;
            for (r) |c| if (c.r != ' ' and c.r != 0) {
                is_blank = false;
                break;
            };
            if (!is_blank) break;
            len -= 1;
        }
        return rows[0..len];
    }

    /// Incremental O(N) Markdown + ANSI layout for the actively streaming `.assistant` entry.
    fn entryRowsStreaming(ui: *Ui, e: *Entry, width: i32, key: [3]i64) []const []Cell {
        const md_w: usize = @intCast(@max(ui.cur.w, 0));
        if (e.stream_md == null or e.stream_width != width) {
            releaseStreamState(e);
            _ = e.cache_arena.reset(.retain_capacity);
            e.cache = .empty;
            e.stream_md = .{ .gpa = ui.gpa, .width = md_w };
            e.tail_arena = .init(ui.gpa);
            e.stream_width = width;
        }
        const trimmed = std.mem.trimStart(u8, e.text.items, "\n ");
        e.cache.shrinkRetainingCapacity(e.stream_committed);
        const a = e.cache_arena.allocator();
        const md = &e.stream_md.?;
        md.width = md_w;

        if (e.stream_pos < trimmed.len) {
            const res = md.feedCompleteLines(trimmed[e.stream_pos..]);
            if (res.consumed > 0) {
                if (res.ansi.len > 0) scr.layoutAnsi(a, &e.cache, res.ansi, width, 0, .{}) catch {};
                e.stream_pos += res.consumed;
                e.stream_committed = e.cache.items.len;
            }
        }
        if (e.stream_pos < trimmed.len) {
            const ta = &e.tail_arena.?;
            _ = ta.reset(.{ .retain_with_limit = 32 * 1024 });
            const tail = trimmed[e.stream_pos..];
            const tail_ansi = md.renderTrailingLine(ui.scratch(), tail) catch tail;
            if (tail_ansi.len > 0) {
                var tail_rows: std.ArrayList([]Cell) = .empty;
                scr.layoutAnsi(ta.allocator(), &tail_rows, tail_ansi, width, 0, .{}) catch {};
                e.cache.appendSlice(a, tail_rows.items) catch {};
            }
        }
        e.cache_key = key;
        return visibleRows(e.cache.items);
    }

    fn setTitle(ui: *Ui, t: []const u8) void {
        ui.title.clearRetainingCapacity();
        ui.title.appendSlice(ui.gpa, t) catch {};
    }

    /// Rebuilds the conversation from the session's event path (resume, rewind).
    fn loadTranscript(ui: *Ui) void {
        ui.clearEntries();
        if (ui.s.sid.len == 0) return;
        const k = ui.k;
        const a = ui.scratch();
        const info = (k.store.getSession(a, ui.s.sid) catch null) orelse return;
        ui.setTitle(util.firstLine(info.title, 60));
        const path = k.store.path(a, info.head) catch return;
        const eql = std.mem.eql;
        for (path) |ev| {
            const v = json.parseOrNull(a, ev.payload) orelse continue;
            if (eql(u8, ev.kind, "user") or eql(u8, ev.kind, "steer")) {
                ui.entryAdd(ui.entryNew(.user, true), json.str(v, "text"));
            } else if (eql(u8, ev.kind, "assistant")) {
                for (json.arr(v, "content")) |blk| {
                    const t = json.str(blk, "type");
                    if (eql(u8, t, "text")) {
                        const txt = util.trimSpace(json.str(blk, "text"));
                        if (txt.len > 0) ui.entryAdd(ui.entryNew(.assistant, true), txt);
                    } else if (eql(u8, t, "tool_use")) {
                        const name = json.str(blk, "name");
                        ui.addTool(json.str(blk, "id"), name, oi.dispatch.preview(a, name, json.get(blk, "input") orelse .null));
                    }
                }
            } else if (eql(u8, ev.kind, "tool_result")) {
                if (ui.findTool(json.str(v, "tool_use_id"))) |e| ui.setResult(e, json.str(v, "content"), json.boolean(v, "is_error"));
            } else if (eql(u8, ev.kind, "compaction")) {
                ui.addText(ui.fmt(dim ++ "· earlier context compacted ({s})" ++ reset, .{oi.checkpoint.eventSummary(a, ev, 80)}), true);
            }
        }
        ui.open = null;
    }

    // ---- kernel callbacks -------------------------------------------------------------

    /// A sub-agent's update: the status line of the `agent` call that
    /// started it (its text stays out of the transcript).
    fn agentUpdate(ui: *Ui, u: Kernel.Update) void {
        // only this session's direct children have a call entry here
        if (u.depth != 1) return;
        // each child has its own status record under the root, cleared
        // when it ends even if its call left the transcript (/new)
        var sb: osc.StatusBuf = undefined;
        if (u.kind == .agent_end) term.write(ui.tty, osc.clearStatus(&sb, u.session_id));
        if (!std.mem.eql(u8, u.parent_session_id, ui.s.sid)) return;
        const e = ui.findTool(u.parent_tool_id) orelse return;
        var buf: [512]u8 = undefined;
        const line: []const u8 = switch (u.kind) {
            .agent_start => std.fmt.bufPrint(&buf, "{s} · {s} · starting", .{ u.agent, u.session_id }) catch return,
            .tool_call => blk: {
                e.agent_calls += 1;
                break :blk std.fmt.bufPrint(&buf, "{s} · {d} call{s} · {s} {s}", .{ u.agent, e.agent_calls, if (e.agent_calls == 1) "" else "s", u.tool_name, util.firstLine(u.text, 120) }) catch return;
            },
            .agent_status, .notice => std.fmt.bufPrint(&buf, "{s} · {s}", .{ u.agent, util.firstLine(u.text, 160) }) catch return,
            .@"error" => std.fmt.bufPrint(&buf, "{s} · error: {s}", .{ u.agent, util.firstLine(u.text, 160) }) catch return,
            .agent_end => blk: {
                var tb: [32]u8 = undefined;
                break :blk std.fmt.bufPrint(&buf, "{s} · {s} · {d} call{s} · {s} tokens · ${d:.2}", .{
                    u.agent, u.text, e.agent_calls, if (e.agent_calls == 1) "" else "s", util.humanTokens(&tb, u.tokens_in + u.tokens_out), u.cost_usd,
                }) catch return;
            },
            else => return,
        };
        ui.gpa.free(e.status);
        e.status = ui.gpa.dupe(u8, line) catch "";
        e.version += 1;
        if (u.kind != .agent_end) term.write(ui.tty, osc.status(&sb, .{ .state = .working, .id = u.session_id, .title = u.agent, .msg = line }));
    }

    fn sink(ui: *Ui, u: Kernel.Update) void {
        if (u.depth > 0) {
            ui.agentUpdate(u);
            return ui.tick(ui.k);
        }
        switch (u.kind) {
            .text, .thinking => {
                const kind: EntryKind = if (u.kind == .text) .assistant else .thinking;
                var text = u.text;
                if (ui.open == null or ui.open.?.kind != kind) {
                    text = std.mem.trimStart(u8, text, "\n");
                    if (text.len == 0) return;
                    ui.open = ui.entryNew(kind, true);
                }
                ui.entryAdd(ui.open.?, text);
                ui.stream_dirty = true;
                // While pumping a turn, Kernel.pump invokes `tick_hook` right
                // after draining the entire completion batch — avoid redundant
                // per-token key-poll syscalls inside `sink`.
                if (ui.in_kernel) return;
            },
            .tool_call => ui.addTool(u.tool_id, u.tool_name, u.text),
            .tool_result => if (ui.findTool(u.tool_id)) |e| ui.setResult(e, u.text, u.is_error),
            .notice => ui.addText(ui.fmt("\x1b[33m· {s}" ++ reset, .{u.text}), true),
            .@"error" => {
                ui.addText(ui.fmt("\x1b[31m✗ {s}" ++ reset, .{u.text}), true);
                ui.turn_error = true;
                ui.report.setOutcome(ui.gpa, .@"error", u.text);
            },
            .turn_end => ui.open = null,
            .title => if (std.mem.eql(u8, u.session_id, ui.s.sid)) ui.setTitle(util.firstLine(u.text, 60)),
            .agent_start, .agent_end, .agent_status, .turn_start => {},
        }
        ui.tick(ui.k);
    }

    /// Called by the kernel while a turn waits; reads keys and redraws.
    fn tick(ui: *Ui, k: *Kernel) void {
        _ = k;
        if (ui.in_tick) return;
        ui.in_tick = true;
        defer {
            ui.in_tick = false;
            _ = ui.tick_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        }
        var got = false;
        while (true) {
            const key = ui.keys.next(0);
            if (key == .none and !ui.keys.pending()) break;
            ui.onKey(key);
            got = true;
        }
        if (got or (ui.stream_dirty and ui.now() - ui.last_draw >= 33) or ui.now() - ui.last_draw >= 80) ui.frame();
    }

    /// The Asker: queue the request; the head of the queue is on screen and
    /// answered by `approvalKey` (keys are read by `tick` while the kernel
    /// pumps, and by the main loop when idle).
    fn ask(ui: *Ui, k: *Kernel, q: Kernel.Ask) void {
        _ = k;
        const gpa = ui.gpa;
        const sa = ui.scratch();
        const prefix = std.fmt.allocPrint(sa, "{s}: ", .{q.tool}) catch "";
        const body = if (std.mem.startsWith(u8, q.summary, prefix)) q.summary[prefix.len..] else q.summary;
        var b: std.ArrayList(u8) = .empty;
        if (q.label.len > 0) b.print(sa, "\x1b[35m{s}\x1b[0m\n", .{q.label}) catch {};
        b.appendSlice(sa, body) catch {};
        // a write or edit shows what it would change
        if (q.diff.len > 0) {
            b.append(sa, '\n') catch {};
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, q.diff, "\n"), '\n');
            while (lines.next()) |l| {
                const color: []const u8 = if (std.mem.startsWith(u8, l, "+++") or std.mem.startsWith(u8, l, "---")) "\x1b[1m" else if (std.mem.startsWith(u8, l, "+")) "\x1b[32m" else if (std.mem.startsWith(u8, l, "-")) "\x1b[31m" else if (std.mem.startsWith(u8, l, "@@")) "\x1b[36m" else "\x1b[2m";
                b.print(sa, "\n{s}{s}\x1b[0m", .{ color, l }) catch break;
            }
        }
        const text = gpa.dupe(u8, b.items) catch "";
        const rules = std.mem.join(gpa, ", ", q.rules) catch "";
        ui.asks.append(gpa, .{ .id = q.id, .tool = gpa.dupe(u8, q.tool) catch "", .text = text, .rules = rules }) catch return;
        ui.open = null;
        ui.showAsk();
    }

    /// An agent was cancelled while its request waited.
    fn dismissAsk(ui: *Ui, id: u32) void {
        for (ui.asks.items, 0..) |x, i| if (x.id == id) {
            const removed = ui.asks.orderedRemove(i);
            ui.gpa.free(removed.tool);
            ui.gpa.free(removed.text);
            ui.gpa.free(removed.rules);
            if (i == 0) ui.showAsk();
            return;
        };
    }

    fn showAsk(ui: *Ui) void {
        if (ui.asks.items.len == 0) {
            ui.asking = false;
            ui.ask_tool = "";
            ui.ask_text = "";
            ui.ask_rules = "";
            return;
        }
        const head = ui.asks.items[0];
        if (ui.asking and ui.ask_text.ptr == head.text.ptr) return;
        ui.ask_tool = head.tool;
        ui.ask_text = head.text;
        ui.ask_rules = head.rules;
        ui.ask_sel = 0;
        ui.asking = true;
    }

    /// Moves what the redirected stdout/stderr received into the conversation.
    fn drainOutput(ui: *Ui) void {
        const c = ui.captured orelse return;
        c.mu.lockUncancelable(ui.io);
        if (c.buf.items.len == 0) {
            c.mu.unlock(ui.io);
            return;
        }
        ui.out_part.appendSlice(ui.gpa, c.buf.items) catch {};
        c.buf.clearRetainingCapacity();
        c.mu.unlock(ui.io);
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, ui.out_part.items, pos, '\n')) |i| {
            const line = ui.out_part.items[pos..i];
            const n = ui.entries.items.len;
            var e = ui.out_entry;
            if (e == null or n == 0 or ui.entries.items[n - 1] != e.?) {
                const after_text = n > 0 and ui.entries.items[n - 1].kind == .text;
                e = ui.entryNew(.text, !after_text);
                ui.out_entry = e;
                ui.open = null;
            } else ui.entryAdd(e.?, "\n");
            ui.entryAdd(e.?, line);
            pos = i + 1;
        }
        if (pos > 0) {
            const rem = ui.out_part.items.len - pos;
            if (rem > 0) std.mem.copyForwards(u8, ui.out_part.items[0..rem], ui.out_part.items[pos..]);
            ui.out_part.shrinkRetainingCapacity(rem);
        }
    }

    // ---- input ------------------------------------------------------------------------

    fn inputWidth(ui: *const Ui) i32 {
        return @max(ui.cur.w - 6, 10);
    }

    fn setHint(ui: *Ui, s: []const u8) void {
        ui.hint.clearRetainingCapacity();
        ui.hint.appendSlice(ui.gpa, s) catch {};
        ui.hint_at = ui.now();
    }

    /// Cancels this session's turn and the sub-agents it waits on;
    /// background agents keep running (`/agents stop` stops them).
    fn cancelTurn(ui: *Ui) void {
        if (!ui.k.cancelSession(ui.s.sid)) ui.k.requestCancel();
        ui.setHint("cancelling…");
    }

    fn onKey(ui: *Ui, key: Key) void {
        if (key == .none) return;
        if (ui.asking) return ui.approvalKey(key);
        if (ui.key_for.len > 0) return ui.secretKey(key);
        switch (key) {
            .mouse_down, .mouse_drag, .mouse_up => return ui.mouse(key),
            .wheel_up, .wheel_down, .page_up, .page_down => {},
            else => ui.sel_on = false,
        }
        const page: i32 = @max(ui.cur.h - 8, 3);
        switch (key) {
            .page_up => return ui.scrollBy(page),
            .page_down => return ui.scrollBy(-page),
            .wheel_up => return ui.scrollBy(3),
            .wheel_down => return ui.scrollBy(-3),
            .ctrl_o => {
                ui.detail = !ui.detail;
                return;
            },
            .ctrl_l => {
                ui.redraw = true;
                return;
            },
            .ctrl_z => return ui.suspendUi(),
            .ctrl_v => return ui.pasteImage(),
            .paste => |t| if (clipboard.filePath(ui.scratch(), ui.io, ui.k.env, t)) |path| return ui.attachPath(path),
            else => {},
        }
        // the swarm panel: ctrl+g cycles off → focused → full. While it is
        // open only the selection keys are intercepted (and only while no
        // draft is being typed); everything else reaches the composer.
        if (key == .ctrl_g) return ui.swarmCycle();
        if (ui.swarm_mode != .off and ui.ed.draft.items.len == 0) {
            switch (key) {
                .up, .ctrl_p => return ui.swarmMove(-1),
                .down => return ui.swarmMove(1), // ctrl+n arrives as .down
                .esc => {
                    ui.ed.esc_at = 0;
                    ui.swarm_mode = .off;
                    return;
                },
                else => {},
            }
        }
        const a = ui.scratch();
        var menu = Menu.build(&ui.ed, ui.s, a, ui.in_kernel);
        if (ui.busy and ui.ed.draft.items.len == 0 and !menu.visible) {
            switch (key) {
                .ctrl_c => return ui.cancelTurn(),
                .esc => {
                    if (armed(ui.io, ui.ed.esc_at, 1000)) {
                        ui.ed.esc_at = 0;
                        ui.cancelTurn();
                    } else ui.ed.esc_at = ui.now();
                    return;
                },
                else => {},
            }
        }
        switch (ui.ed.handleKey(ui.k, a, &menu, key, ui.inputWidth())) {
            .none => {},
            .submit => ui.submit(),
            .exit => {
                if (ui.in_kernel) ui.cancelTurn();
                if (key == .eof) ui.report.tty_gone = true;
                ui.quit = true;
            },
        }
        // MCP prompts join the command menu once listed (servers start lazily)
        if (!ui.in_kernel and ui.s.mcp_state == .idle and ui.ed.draft.items.len >= 4 and std.mem.startsWith(u8, ui.ed.text(a), "/mcp")) ui.s.fetchMcpCommands();
        if (ui.foot_pick and (ui.ed.draft.items.len == 0 or ui.ed.dismissed)) { // the picker was used or closed
            ui.ed.setDraft(ui.held);
            ui.ed.dismissed = true;
            ui.gpa.free(ui.held);
            ui.held = "";
            ui.foot_pick = false;
        }
    }

    /// Ctrl+V: attaches the clipboard's image to the draft.
    fn pasteImage(ui: *Ui) void {
        var tmp: std.heap.ArenaAllocator = .init(ui.gpa);
        defer tmp.deinit();
        const bytes = clipboard.readImage(tmp.allocator(), ui.io, ui.k.env) orelse {
            ui.setHint("no image on the clipboard");
            return;
        };
        ui.attachImage(bytes, "clipboard");
    }

    fn attachPath(ui: *Ui, path: []const u8) void {
        var tmp: std.heap.ArenaAllocator = .init(ui.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const st = std.Io.Dir.cwd().statFile(ui.io, path, .{}) catch {
            ui.setHint("cannot read that file");
            return;
        };
        if (st.size <= oi.media.max_file_bytes) {
            if (util.readFile(a, ui.io, path, oi.media.max_file_bytes + 1)) |bytes| {
                if (oi.media.sniff(bytes)) |media_fmt| {
                    if (oi.media.mediaFromBytes(a, bytes, oi.gate.relToCwd(ui.k.cfg.cwd, path))) |att| {
                        return ui.attachMedia(att, util.basename(path));
                    } else |e| {
                        if (media_fmt.kind() == .image) {
                            ui.setHint(ui.fmt("image not attached: {s}", .{oi.media.describeError(e)}));
                            return;
                        }
                    }
                }
            }
        }
        // Any other file (text, office docs, archives, oversized binaries):
        // insert an @mention so expand.zig attaches text or a binary reference.
        const rel = oi.gate.relToCwd(ui.k.cfg.cwd, path);
        const needs_quote = std.mem.findAny(u8, rel, " \t\"") != null;
        ui.ed.insertText(if (needs_quote) ui.fmt("@\"{s}\" ", .{rel}) else ui.fmt("@{s} ", .{rel}));
        ui.toastSet(ui.fmt("attached {s}", .{util.basename(path)}));
    }

    fn attachImage(ui: *Ui, bytes: []const u8, from: []const u8) void {
        const img = oi.media.fromBytes(ui.scratch(), bytes) catch |e| {
            ui.setHint(ui.fmt("image not attached: {s}", .{oi.media.describeError(e)}));
            return;
        };
        ui.attachMedia(img, from);
    }

    fn attachMedia(ui: *Ui, att: oi.media.Attachment, from: []const u8) void {
        const k = att.kind();
        switch (k) {
            .image => if (!ui.k.model.images) ui.setHint(ui.fmt("{s} does not accept images; it will get a placeholder", .{ui.k.cfg.model})),
            .document => if (!ui.k.model.pdf) ui.setHint(ui.fmt("{s} does not accept PDFs; it will get a placeholder", .{ui.k.cfg.model})),
            .audio => if (!ui.k.model.audio) ui.setHint(ui.fmt("{s} does not accept audio; it will get a placeholder", .{ui.k.cfg.model})),
        }
        ui.next_image += 1;
        ui.images.append(ui.gpa, .{
            .n = ui.next_image,
            .kind = k,
            .media_type = ui.gpa.dupe(u8, att.media_type) catch return,
            .data = ui.gpa.dupe(u8, att.data) catch return,
            .name = if (att.name.len > 0) ui.gpa.dupe(u8, att.name) catch return else "",
        }) catch return;
        ui.ed.insertText(ui.fmt("[{s} #{d}] ", .{ k.label(), ui.next_image }));
        ui.toastSet(ui.fmt("attached {s} #{d} from {s}", .{ k.label(), ui.next_image, from }));
    }

    fn toastSet(ui: *Ui, t: []const u8) void {
        ui.toast.clearRetainingCapacity();
        ui.toast.appendSlice(ui.gpa, t) catch {};
        ui.toast_at = ui.now();
    }

    /// The attachments whose "[image|pdf|audio #N]" marker is still in `text`,
    /// as canonical blocks; all pending attachments are released.
    fn takeImages(ui: *Ui, a: Allocator, text: []const u8) json.Value {
        defer {
            for (ui.images.items) |img| {
                ui.gpa.free(img.media_type);
                ui.gpa.free(img.data);
                if (img.name.len > 0) ui.gpa.free(img.name);
            }
            ui.images.clearRetainingCapacity();
        }
        var out = json.emptyArray(a);
        for (ui.images.items) |img| {
            const marker = std.fmt.allocPrint(a, "[{s} #{d}]", .{ img.kind.label(), img.n }) catch continue;
            if (std.mem.find(u8, text, marker) == null) continue;
            const blk = oi.media.block(a, .{
                .media_type = a.dupe(u8, img.media_type) catch continue,
                .data = a.dupe(u8, img.data) catch continue,
                .name = if (img.name.len > 0) a.dupe(u8, img.name) catch continue else "",
            }) catch continue;
            json.push(&out, blk) catch {};
        }
        return if (json.items(out).len > 0) out else .null;
    }

    fn scrollBy(ui: *Ui, n: i32) void {
        ui.scroll = @max(ui.scroll + n, 0);
    }

    /// Opens a command's picker in the input box, as if "/cmd " had been
    /// typed. A prompt being typed is held and comes back when the picker closes.
    fn openPicker(ui: *Ui, cmd: []const u8) void {
        if (ui.in_kernel) {
            ui.setHint(ui.fmt("/{s} opens when the turn ends", .{cmd}));
            return;
        }
        const draft = ui.ed.text(ui.scratch());
        if (!ui.foot_pick) {
            ui.held = ui.gpa.dupe(u8, if (std.mem.startsWith(u8, draft, "/")) "" else draft) catch "";
            ui.foot_pick = true;
        }
        ui.ed.setDraft(ui.fmt("/{s} ", .{cmd}));
    }

    fn approvalKey(ui: *Ui, key: Key) void {
        var pick: ?usize = null;
        switch (key) {
            .rune => |r| switch (r) {
                '1', 'y', 'Y' => pick = 0,
                '2', 'a', 'A' => pick = 1,
                '3', 'n', 'N' => pick = 2,
                else => {},
            },
            .left, .up, .shift_tab => ui.ask_sel = (ui.ask_sel + 2) % 3,
            .right, .down, .tab => ui.ask_sel = (ui.ask_sel + 1) % 3,
            .enter => pick = ui.ask_sel,
            .esc, .eof => pick = 2,
            .ctrl_c => {
                pick = 2;
                ui.cancelTurn();
            },
            else => {},
        }
        const p = pick orelse return;
        if (ui.asks.items.len == 0) {
            ui.asking = false;
            return;
        }
        const answers = [3]Kernel.AskAnswer{ .yes, .always, .no };
        const head = ui.asks.orderedRemove(0);
        defer {
            ui.gpa.free(head.tool);
            ui.gpa.free(head.text);
            ui.gpa.free(head.rules);
        }
        // no reusable rule: "always" is a plain yes
        const choice = if (p == 1 and head.rules.len == 0) 0 else p;
        ui.k.answer(head.id, answers[choice]);
        const t = head.tool;
        ui.addText(switch (choice) {
            0 => ui.fmt("\x1b[32m✓" ++ reset ++ " allowed " ++ bold ++ "{s}" ++ reset, .{t}),
            1 => ui.fmt("\x1b[32m✓" ++ reset ++ " always allowing " ++ bold ++ "{s}" ++ reset ++ dim ++ " (saved to projects.json)" ++ reset, .{head.rules}),
            else => ui.fmt("\x1b[31m✗" ++ reset ++ " denied " ++ bold ++ "{s}" ++ reset, .{t}),
        }, true);
        ui.asking = false;
        ui.showAsk();
    }

    fn closeKeyEntry(ui: *Ui) void {
        @memset(ui.key_buf.items, 0);
        ui.key_buf.clearRetainingCapacity();
        ui.key_for = "";
        ui.key_label = "";
        ui.key_hint = "";
    }

    fn secretKey(ui: *Ui, key: Key) void {
        switch (key) {
            .rune => |r| ui.key_buf.append(ui.gpa, r) catch {},
            .paste => |t| {
                var it: scr.Runes = .{ .s = util.trimSpace(t) };
                while (it.next()) |r| if (r >= 0x20) ui.key_buf.append(ui.gpa, r) catch {};
            },
            .backspace => _ = ui.key_buf.pop(),
            .ctrl_u, .word_backspace => ui.key_buf.clearRetainingCapacity(),
            .enter => {
                if (ui.key_buf.items.len == 0) return;
                const value = runesToString(ui.gpa, ui.key_buf.items);
                defer {
                    @memset(@constCast(value), 0);
                    ui.gpa.free(value);
                }
                var aw: Io.Writer.Allocating = .init(ui.scratch());
                ui.s.saveKey(ui.scratch(), &aw.writer, ui.key_for, value);
                ui.addOutput(aw.written(), true);
                ui.closeKeyEntry();
                ui.takeNextDraft();
            },
            .esc, .ctrl_c, .ctrl_d, .eof => {
                ui.addText(dim ++ "key entry cancelled" ++ reset, false);
                if (std.mem.eql(u8, ui.key_for, "opencode")) ui.ed.setDraft("/model opencode/");
                ui.closeKeyEntry();
            },
            else => {},
        }
    }

    fn takeNextDraft(ui: *Ui) void {
        const d = ui.s.takeNextDraft();
        if (d.len > 0) ui.ed.setDraft(d);
    }

    /// Command output as a conversation entry.
    fn addOutput(ui: *Ui, out: []const u8, gap: bool) void {
        const t = std.mem.trimEnd(u8, out, "\n");
        if (t.len > 0) ui.addText(t, gap);
    }

    fn submit(ui: *Ui) void {
        const a = ui.scratch();
        const text = util.trimSpace(ui.ed.text(a));
        ui.ed.setDraft("");
        if (text.len == 0) return;
        ui.ed.historyAdd(text);
        ui.ed.hist_idx = ui.ed.history.items.len;
        ui.scroll = 0;
        if (text[0] == '/') return ui.runCommand(text);
        if (ui.s.sid.len > 0 and ui.k.scopeOf(ui.s.sid) != null) {
            ui.queue.append(ui.gpa, ui.gpa.dupe(u8, text) catch return) catch {};
            ui.setHint("queued · an agent turn is already running");
            return;
        }
        if (ui.in_kernel) {
            ui.queue.append(ui.gpa, ui.gpa.dupe(u8, text) catch return) catch {};
            ui.setHint("queued · runs when this turn ends");
            return;
        }
        ui.runTurn(text);
    }

    fn runCommand(ui: *Ui, line: []const u8) void {
        const a = ui.scratch();
        var words = std.mem.tokenizeAny(u8, line, " \t\n");
        const first: []const u8 = words.next() orelse "/";
        const cmd = repl.find(first[1..]);
        const session_busy = ui.s.sid.len > 0 and ui.k.scopeOf(ui.s.sid) != null;
        if (cmd == null and repl.isKernelCommand(ui.k, line)) {
            if (ui.in_kernel or session_busy) {
                ui.queue.append(ui.gpa, ui.gpa.dupe(u8, line) catch return) catch {};
                ui.setHint(if (ui.in_kernel) "queued · runs when this turn ends" else "queued · an agent turn is already running");
                return;
            }
            return ui.runTurn(line);
        }
        if (ui.in_kernel and repl.is(cmd, "exit")) {
            ui.cancelTurn();
            ui.quit = true;
            return;
        }
        if ((ui.in_kernel or session_busy) and !repl.is(cmd, "help") and !repl.is(cmd, "swarm")) {
            ui.queue.append(ui.gpa, ui.gpa.dupe(u8, line) catch return) catch {};
            ui.setHint(if (ui.in_kernel) "queued · runs when this turn ends" else "queued · an agent turn is already running");
            return;
        }
        if (repl.is(cmd, "new")) {
            ui.clearEntries();
            ui.title.clearRetainingCapacity();
            ui.s.sid = "";
            ui.report.setOutcome(ui.gpa, .idle, "");
            return;
        }
        const echo = ui.fmt(dim ++ "› {s}" ++ reset, .{line});
        ui.addText(echo, true);
        const was = ui.in_kernel;
        ui.in_kernel = true;
        var aw: Io.Writer.Allocating = .init(a);
        const quit = ui.s.run(a, &aw.writer, line);
        ui.in_kernel = was;
        if (quit) {
            ui.quit = true;
            return;
        }
        if (repl.is(cmd, "resume") or repl.is(cmd, "rewind")) {
            ui.report.setOutcome(ui.gpa, .idle, "");
            ui.loadTranscript();
            ui.addText(echo, true);
        }
        ui.addOutput(aw.written(), false);
        ui.takeNextDraft();
        const need = ui.s.takeNeedKey();
        if (need.len > 0) {
            _ = ui.owned.reset(.retain_capacity);
            const oa = ui.owned.allocator();
            ui.key_for = need;
            ui.key_label = std.fmt.allocPrint(oa, "{s} API key", .{ui.s.providerName(need)}) catch "";
            ui.key_hint = ui.s.keyHint(oa, need);
        }
    }

    fn runTurn(ui: *Ui, text: []const u8) void {
        const k = ui.k;
        if (ui.s.sid.len == 0) {
            const sid = k.newSession(ui.scratch()) catch {
                ui.addText(ui.fmt("\x1b[31m✗ {s}" ++ reset, .{k.store.errmsg()}), true);
                return;
            };
            ui.s.setSid(sid);
        }
        if (ui.title.items.len == 0) ui.setTitle(util.firstLine(text, 60));
        ui.entryAdd(ui.entryNew(.user, true), text);
        ui.open = null;
        ui.busy = true;
        ui.in_kernel = true;
        ui.turn_error = false;
        ui.report.setOutcome(ui.gpa, .idle, "");
        repl.busy.store(true, .seq_cst);
        ui.started = ui.now();
        ui.frame();
        var turn: std.heap.ArenaAllocator = .init(ui.gpa);
        defer turn.deinit();
        const blocks = ui.takeImages(turn.allocator(), text);
        const res = oi.agent.promptWith(k, turn.allocator(), .{ .sid = ui.s.sid, .text = text, .blocks = blocks });
        repl.busy.store(false, .seq_cst);
        ui.busy = false;
        ui.in_kernel = false;
        ui.open = null;
        if (res.err.len > 0 and !ui.turn_error) ui.addText(ui.fmt("\x1b[31m✗ {s}" ++ reset, .{res.err}), true);
        const cancelled = std.mem.eql(u8, res.stop_reason, "cancelled");
        if (cancelled) ui.addText("\x1b[33m· cancelled" ++ reset, true);
        // a cancelled turn waits on the user like any idle prompt
        if (cancelled) {
            ui.report.setOutcome(ui.gpa, .idle, "");
        } else if (res.err.len > 0) {
            ui.report.setOutcome(ui.gpa, .@"error", res.err);
        } else if (!ui.turn_error) ui.report.setOutcome(ui.gpa, .done, "");
        var db: [32]u8 = undefined;
        var ub: [160]u8 = undefined;
        ui.addText(ui.fmt(dim ++ "{s} · {d} step{s} · {s}{s}" ++ reset, .{ k.cfg.model, res.steps, if (res.steps == 1) "" else "s", formatDuration(&db, ui.now() - ui.started, true), usageSuffix(&ub, res) }), !cancelled);
    }

    fn suspendUi(ui: *Ui) void {
        ui.screenLeave();
        term.restore(ui.tty, &ui.saved);
        term.suspendSelf();
        if (term.raw(ui.tty)) |s| ui.saved = s;
        ui.screenEnter();
        // the shell may have replaced the status meanwhile; resume reports
        // are renewed after every stop
        ui.report.last_len = 0;
        ui.reportResume(true);
    }

    // ---- terminal reports -------------------------------------------------------------

    /// OSC 7501 for the root record: what the UI is doing now. Runs every
    /// frame; only a change reaches the terminal.
    fn reportStatus(ui: *Ui) void {
        const r = &ui.report;
        const title = ui.title.items;
        const session_busy = ui.s.sid.len > 0 and ui.k.scopeOf(ui.s.sid) != null;
        const st: osc.Status = if (ui.asks.items.len > 0)
            .{ .state = .blocked, .kind = .permission, .title = title, .msg = ui.fmt("Allow {s}?", .{ui.asks.items[0].tool}) }
        else if (ui.key_for.len > 0)
            .{ .state = .blocked, .kind = .auth, .title = title, .msg = ui.key_label }
        else if (ui.busy or session_busy)
            .{ .state = .working, .title = title, .msg = ui.runningTool() }
        else
            .{ .state = r.outcome, .title = title, .msg = r.outcome_msg.items };
        var buf: osc.StatusBuf = undefined;
        const out = osc.status(&buf, st);
        if (std.mem.eql(u8, out, r.last[0..r.last_len])) return;
        term.write(ui.tty, out);
        @memcpy(r.last[0..out.len], out);
        r.last_len = out.len;
    }

    /// "bash npm test" while this turn's newest tool call runs.
    fn runningTool(ui: *Ui) []const u8 {
        var i = ui.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = ui.entries.items[i];
            if (e.kind == .user) break;
            if (e.kind != .tool) continue;
            if (e.state != .running) break;
            return ui.fmt("{s} {s}", .{ e.tool_name, util.firstLine(e.text.items, 200) });
        }
        return "";
    }

    /// OSC 7577: tells the terminal to start this command, in this session
    /// and directory, after it restarts. Sent when the session changes, and
    /// always with `force`.
    fn reportResume(ui: *Ui, force: bool) void {
        const r = &ui.report;
        if (r.token.len == 0) return;
        if (!force) if (r.sid) |last| if (std.mem.eql(u8, last, ui.s.sid)) return;
        const a = ui.scratch();
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, r.cmd) catch return;
        if (ui.s.sid.len > 0) argv.appendSlice(a, &.{ "-s", ui.s.sid }) catch return;
        ui.sendResume(argv.items);
        if (r.sid) |old| ui.gpa.free(old);
        r.sid = ui.gpa.dupe(u8, ui.s.sid) catch null;
    }

    /// No `argv` clears the record: the user ended the program.
    fn sendResume(ui: *Ui, argv: []const []const u8) void {
        const out = osc.resumeReport(ui.scratch(), ui.report.token, .{
            .pid = oi.platform.pid(),
            .time = Io.Clock.real.now(ui.io).toSeconds(),
            .argv = argv,
            .cwd = ui.k.cfg.cwd,
        }) catch return;
        term.write(ui.tty, out);
    }

    /// The last reports of a deliberate quit: nothing to resume, nothing
    /// running. A lost terminal gets neither, so it can bring oi back.
    fn reportQuit(ui: *Ui) void {
        if (ui.report.tty_gone) return;
        var buf: osc.StatusBuf = undefined;
        term.write(ui.tty, osc.status(&buf, .{ .state = .idle }));
        if (ui.report.token.len > 0) ui.sendResume(&.{});
    }

    // ---- swarm panel ------------------------------------------------------------------

    /// This session's swarms, queued requests first (the `/swarm status` order).
    fn swarmItems(ui: *Ui, a: Allocator) []SwarmItem {
        var out: std.ArrayList(SwarmItem) = .empty;
        const sid = ui.s.sid;
        for (ui.k.agents.swarm_requests.items) |q| {
            if (!std.mem.eql(u8, q.parent_sid, sid)) continue;
            out.append(a, .{ .key = q.id, .description = q.description, .task = q.task }) catch {};
        }
        for (ui.k.agents.swarms.items) |e| {
            if (!std.mem.eql(u8, e.parent_sid, sid)) continue;
            out.append(a, .{
                .key = e.request_id,
                .id = e.id,
                .description = e.description,
                .state = e.state,
                .stopped = e.stopped,
                .ended_ms = e.ended_ms,
                .tokens_in = e.tokens_in,
                .tokens_out = e.tokens_out,
            }) catch {};
        }
        return out.items;
    }

    /// Keeps the selection on the same swarm (by request id) as swarms come
    /// and go, notes when each was first seen, and closes the panel when the
    /// last one is pruned.
    fn swarmSync(ui: *Ui, items: []const SwarmItem) void {
        if (items.len == 0) {
            ui.swarm_sel = 0;
            ui.swarm_mode = .off;
            if (ui.swarm_tail_sid.len > 0) {
                ui.swarm_tail_sid = "";
                ui.swarm_tail_head = "";
                ui.swarm_tail = &.{};
                _ = ui.swarm_arena.reset(.retain_capacity);
            }
        } else {
            var sel: ?usize = null;
            if (ui.swarm_sel_key.len > 0) {
                for (items, 0..) |it, i| {
                    if (std.mem.eql(u8, it.key, ui.swarm_sel_key)) {
                        sel = i;
                        break;
                    }
                }
            }
            ui.swarm_sel = sel orelse @min(ui.swarm_sel, items.len - 1);
            ui.swarmSelect(items[ui.swarm_sel].key);
        }
        var i: usize = 0;
        while (i < ui.swarm_seen.items.len) {
            const seen = ui.swarm_seen.items[i];
            var live = false;
            for (items) |it| {
                if (std.mem.eql(u8, it.key, seen.key)) {
                    live = true;
                    break;
                }
            }
            if (live) {
                i += 1;
            } else {
                ui.gpa.free(seen.key);
                _ = ui.swarm_seen.orderedRemove(i);
            }
        }
        for (items) |it| {
            if (ui.swarmSeenAt(it.key) != null) continue;
            const key = ui.gpa.dupe(u8, it.key) catch continue;
            ui.swarm_seen.append(ui.gpa, .{ .key = key, .ms = ui.now() }) catch ui.gpa.free(key);
        }
    }

    fn swarmSelect(ui: *Ui, key: []const u8) void {
        if (std.mem.eql(u8, ui.swarm_sel_key, key)) return;
        const copy = ui.gpa.dupe(u8, key) catch return;
        ui.gpa.free(ui.swarm_sel_key);
        ui.swarm_sel_key = copy;
    }

    fn swarmSeenAt(ui: *Ui, key: []const u8) ?i64 {
        for (ui.swarm_seen.items) |seen| {
            if (std.mem.eql(u8, seen.key, key)) return seen.ms;
        }
        return null;
    }

    /// ctrl+g: off → focused → full page → off (one key; oi has no Alt chords).
    fn swarmCycle(ui: *Ui) void {
        if (ui.swarmItems(ui.scratch()).len == 0) {
            ui.swarm_mode = .off;
            ui.setHint("no swarm sessions here · /swarm <task> starts one");
            return;
        }
        ui.swarm_mode = switch (ui.swarm_mode) {
            .off => .focused,
            .focused => .full,
            .full => .off,
        };
    }

    fn swarmMove(ui: *Ui, delta: i64) void {
        const items = ui.swarmItems(ui.scratch());
        if (items.len == 0) return;
        const n: i64 = @intCast(items.len);
        ui.swarm_sel = @intCast(@mod(@as(i64, @intCast(ui.swarm_sel)) + delta, n));
        ui.swarmSelect(items[ui.swarm_sel].key);
    }

    /// The selected swarm's activity tail; `allEvents` runs again only when
    /// its session head moves (the panel arena holds the cache).
    fn swarmTail(ui: *Ui, sid: []const u8, max: usize, width: usize) []const []const u8 {
        const info = (ui.k.store.getSession(ui.scratch(), sid) catch null) orelse return &.{};
        if (ui.swarm_tail_max == max and ui.swarm_tail_width == width and
            std.mem.eql(u8, ui.swarm_tail_sid, info.id) and std.mem.eql(u8, ui.swarm_tail_head, info.head))
            return ui.swarm_tail;
        _ = ui.swarm_arena.reset(.retain_capacity);
        const a = ui.swarm_arena.allocator();
        ui.swarm_tail_sid = a.dupe(u8, info.id) catch "";
        ui.swarm_tail_head = a.dupe(u8, info.head) catch "";
        ui.swarm_tail_max = max;
        ui.swarm_tail_width = width;
        ui.swarm_tail = oi.checkpoint.tailLines(a, &ui.k.store, info.id, max, width) catch &.{};
        return ui.swarm_tail;
    }

    /// What the panel shows for one swarm: its activity tail, or its task
    /// while it has not started yet.
    fn swarmLines(ui: *Ui, it: SwarmItem, max: usize, width: usize) []const []const u8 {
        if (max == 0) return &.{};
        if (it.id.len > 0) {
            const tail = ui.swarmTail(it.id, max, width);
            if (tail.len > 0) return tail;
            return &.{"(no activity yet)"};
        }
        const task = if (it.task.len > 0) it.task else it.description;
        var lines: std.ArrayList([]const u8) = .empty;
        var ls = std.mem.splitScalar(u8, util.trimSpace(task), '\n');
        while (ls.next()) |l| {
            if (lines.items.len == max) break;
            lines.append(ui.scratch(), util.firstLine(l, width)) catch break;
        }
        return lines.items;
    }

    fn swarmAge(ui: *Ui, buf: []u8, it: SwarmItem) []const u8 {
        const settled = it.state == .done or it.state == .failed;
        const end = if (settled and it.ended_ms > 0) it.ended_ms else ui.now();
        const secs: u64 = @intCast(@divTrunc(@max(end - (ui.swarmSeenAt(it.key) orelse end), 0), 1000));
        if (secs < 60) return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "?";
        if (secs < 3600) return std.fmt.bufPrint(buf, "{d}m", .{secs / 60}) catch "?";
        return std.fmt.bufPrint(buf, "{d}h", .{secs / 3600}) catch "?";
    }

    fn swarmGlyph(ui: *Ui, it: SwarmItem) []const u8 {
        if (it.stopped) return "■";
        return switch (it.state) {
            .queued => "·",
            .running => ui.spinner(),
            .done => "✓",
            .failed => "✗",
        };
    }

    fn swarmColor(it: SwarmItem) u32 {
        if (it.stopped) return scr.gray;
        return switch (it.state) {
            .queued => scr.gray,
            .running => scr.yellow,
            .done => scr.green,
            .failed => scr.red,
        };
    }

    fn swarmState(it: SwarmItem) []const u8 {
        return if (it.stopped) "stopped" else @tagName(it.state);
    }

    fn swarmShortId(it: SwarmItem) []const u8 {
        return if (it.id.len > 0) oi.subagent.shortId(it.id) else "(queued)";
    }

    /// The always-visible strip above the input box: one chip per swarm,
    /// then the active count and (when the panel is off) the ctrl+g hint.
    fn drawSwarmStrip(ui: *Ui, items: []const SwarmItem, y: i32) void {
        const b = &ui.cur;
        const W = b.w;
        var active: usize = 0;
        for (items) |it| {
            if (it.state == .running or it.state == .queued) active += 1;
        }
        const right = if (ui.swarm_mode == .off)
            ui.fmt("{d}/{d} active · ctrl+g", .{ active, items.len })
        else
            ui.fmt("{d}/{d} active", .{ active, items.len });
        const rx = W - 1 - scr.strWidth(right);
        _ = b.text(rx, y, right, .{ .fg = scr.gray });
        var x = b.text(1, y, "◆", .{ .fg = scr.cyan, .attrs = .{ .bold = true } }) + 1;
        for (items, 0..) |it, i| {
            var ab: [16]u8 = undefined;
            const body = ui.fmt("{s} {s} {s}", .{ swarmShortId(it), util.firstLine(it.description, 24), ui.swarmAge(&ab, it) });
            const cw = 2 + scr.strWidth(body); // glyph + space + body
            if (x + cw + 1 > rx) break;
            const is_sel = ui.swarm_mode != .off and i == ui.swarm_sel;
            const bg: u32 = if (is_sel) scr.sel_bg else 0;
            if (is_sel) b.fill(x - 1, y, cw + 2, 1, .{ .bg = bg });
            const gx = b.text(x, y, ui.swarmGlyph(it), .{ .fg = swarmColor(it), .bg = bg });
            _ = b.text(gx + 1, y, body, .{ .bg = bg, .attrs = .{ .bold = is_sel } });
            x += cw + 2;
        }
    }

    /// Focused mode: the selected swarm's latest activity in a box above the
    /// strip, bottom-anchored like a terminal.
    fn drawSwarmDetail(ui: *Ui, it: SwarmItem, lines: []const []const u8, y: i32) void {
        const b = &ui.cur;
        const w = b.w;
        const hh: i32 = @as(i32, @intCast(lines.len)) + 2;
        b.box(0, y, w, hh, .{ .fg = scr.border }, .{
            .title = ui.fmt("swarm {s} · {s}", .{ swarmShortId(it), swarmState(it) }),
            .title_st = .{ .fg = scr.cyan, .attrs = .{ .bold = true } },
            .foot = ui.fmt("↑↓ select · ctrl+g full · esc close · /swarm stop {s}", .{swarmShortId(it)}),
        });
        for (lines, 0..) |l, i| {
            _ = b.textW(2, y + 1 + @as(i32, @intCast(i)), l, .{}, w - 4);
        }
    }

    /// Full mode: the conversation area becomes the selected swarm's
    /// activity, with a one-line header (id, state, age, tokens).
    fn drawSwarmFull(ui: *Ui, it: SwarmItem, y: i32, hh: i32) void {
        const b = &ui.cur;
        const w = b.w;
        if (hh <= 0) return;
        var tb: [32]u8 = undefined;
        var ob: [32]u8 = undefined;
        var ab: [16]u8 = undefined;
        var x = b.text(2, y, "◆", .{ .fg = scr.cyan, .attrs = .{ .bold = true } });
        x = b.text(x + 1, y, ui.fmt("swarm {s}", .{swarmShortId(it)}), .{ .attrs = .{ .bold = true } });
        // usage is recorded when the worker settles; a running one has none yet
        const usage = if (it.tokens_in + it.tokens_out > 0)
            ui.fmt("· {s} · {s} · {s}/{s} tok", .{ swarmState(it), ui.swarmAge(&ab, it), util.humanTokens(&tb, it.tokens_in), util.humanTokens(&ob, it.tokens_out) })
        else
            ui.fmt("· {s} · {s}", .{ swarmState(it), ui.swarmAge(&ab, it) });
        x = b.text(x + 1, y, usage, .{ .fg = scr.gray });
        _ = b.textW(x + 2, y, util.firstLine(it.description, 60), .{ .fg = scr.gray }, w - x - 4);
        if (hh <= 1) return;
        const lines = ui.swarmLines(it, @intCast(hh - 1), @intCast(@max(w - 4, 20)));
        if (lines.len == 0) {
            _ = b.text(2, y + hh - 1, "(no activity yet)", .{ .fg = scr.gray });
            return;
        }
        const n: i32 = @intCast(lines.len);
        for (lines, 0..) |l, i| {
            _ = b.textW(2, y + hh - n + @as(i32, @intCast(i)), l, .{}, w - 4);
        }
    }

    // ---- drawing ----------------------------------------------------------------------

    fn spinner(ui: *Ui) []const u8 {
        const frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
        const i: usize = @intCast(@mod(@divTrunc(ui.now() - ui.started, 80), 10));
        return frames[i * 3 ..][0..3];
    }

    fn frame(ui: *Ui) void {
        ui.stream_dirty = false;
        ui.drainOutput();
        ui.reportStatus();
        ui.reportResume(false);
        const k = ui.k;
        const a = ui.scratch();
        if (k.cfg.mode != ui.mode_seen) { // shift+tab or /mode: keep it for later runs
            ui.mode_seen = k.cfg.mode;
            if (oi.config.set(a, ui.io, k.env, k.cfg.cwd, "permission_mode", k.cfg.mode.name())) |path| {
                ui.setHint(ui.fmt("mode saved to {s}", .{repl.homePath(a, k.env, path)}));
            } else |e| ui.setHint(ui.fmt("mode not saved: {s}", .{@errorName(e)}));
        }
        const sz = term.size();
        const cols: i32 = @intCast(sz.cols);
        const rows: i32 = @intCast(sz.rows);
        if (cols != ui.cur.w or rows != ui.cur.h or ui.redraw) {
            ui.cur.resize(ui.gpa, cols, rows, scr.blank);
            ui.prev.resize(ui.gpa, cols, rows, Cell.invalid);
            term.write(ui.tty, "\x1b[0m\x1b[2J");
            ui.redraw = false;
        } else ui.cur.clear();
        defer {
            var aw: Io.Writer.Allocating = .init(ui.scratch());
            scr.flush(&ui.cur, &ui.prev, ui.cursor, &aw.writer);
            if (aw.written().len > 0) term.write(ui.tty, aw.written());
            ui.last_draw = ui.now();
        }
        const b = &ui.cur;
        const W = b.w;
        const H = b.h;
        ui.cursor = null;
        if (W < 24 or H < 8) {
            _ = b.text(0, 0, "terminal too small", .{ .fg = scr.yellow });
            return;
        }

        // input box
        const iw = ui.inputWidth();
        const lay = layoutDraft(a, ui.ed.draft.items, ui.ed.cur, iw);
        const nlines: i32 = @intCast(lay.rows.len);
        const crow: i32 = @intCast(lay.crow);
        const max_in = @max(1, @min(8, @divTrunc(H, 3)));
        const vs = std.math.clamp(crow - max_in + 1, 0, @max(0, nlines - max_in));
        const ve = @min(nlines, vs + max_in);
        const box_h = ve - vs + 2;
        const status_y = H - 1;
        const box_y = status_y - box_h;

        // swarm panel: the strip sits directly above the input box and the
        // conversation shrinks for it; in full mode the selected swarm's
        // activity takes the conversation's place
        const swarm_items = ui.swarmItems(a);
        ui.swarmSync(swarm_items); // mode != .off implies swarm_items.len > 0
        const strip_h: i32 = if (swarm_items.len > 0) 1 else 0;
        const strip_y = box_y - strip_h;
        var detail: []const []const u8 = &.{};
        if (ui.swarm_mode == .focused) {
            // never taller than the room above the strip: a short terminal
            // drops the detail box instead of drawing over the header
            const max_detail = @max(0, @min(8, strip_y - 3));
            if (max_detail > 0) detail = ui.swarmLines(swarm_items[ui.swarm_sel], @intCast(max_detail), @intCast(@max(W - 6, 20)));
            detail = ui.swarmLines(swarm_items[ui.swarm_sel], @intCast(max_detail), @intCast(@max(W - 6, 20)));
        }
        const detail_h: i32 = if (detail.len > 0) @as(i32, @intCast(detail.len)) + 2 else 0;
        ui.drawHeader(W);
        if (ui.swarm_mode == .full) {
            ui.drawSwarmFull(swarm_items[ui.swarm_sel], 1, strip_y - 1);
            ui.tr = .{ .x = 2, .y = 1, .w = W - 4, .hh = 0 }; // no transcript under the mouse
        } else {
            ui.drawTranscript(2, 1, W - 4, strip_y - detail_h - 1);
        }
        if (strip_h > 0) {
            if (detail_h > 0) ui.drawSwarmDetail(swarm_items[ui.swarm_sel], detail, strip_y - detail_h);
            ui.drawSwarmStrip(swarm_items, strip_y);
        }
        if (ui.toast.items.len > 0 and armed(ui.io, ui.toast_at, 2000)) {
            const msg = ui.fmt("✓ {s}", .{ui.toast.items});
            const tw = scr.strWidth(msg) + 4;
            if (tw < W - 4 and box_y > 4) {
                b.box(W - 3 - tw, 1, tw, 3, .{ .fg = scr.green }, .{});
                _ = b.text(W - 1 - tw, 2, msg, .{ .fg = scr.green, .attrs = .{ .bold = true } });
            }
        }

        const border: Style = if (ui.busy) .{ .fg = scr.border } else .{ .fg = scr.cyan };
        var opts: Buf.BoxOptions = .{};
        if (ui.busy) {
            var db: [32]u8 = undefined;
            opts.title = ui.fmt("{s} working {s}", .{ ui.spinner(), formatDuration(&db, ui.now() - ui.started, false) });
            opts.title_st = .{ .fg = scr.yellow };
        }
        if (ui.queue.items.len > 0) opts.foot = ui.fmt("{d} queued", .{ui.queue.items.len});
        b.box(0, box_y, W, box_h, border, opts);
        var ri = vs;
        while (ri < ve) : (ri += 1) {
            const y = box_y + 1 + ri - vs;
            if (ri == 0) _ = b.text(2, y, "›", .{ .fg = scr.cyan, .attrs = .{ .bold = true } });
            const row = lay.rows[@intCast(ri)];
            var x: i32 = 4;
            for (ui.ed.draft.items[row.start..row.end]) |r| {
                var rb: [4]u8 = undefined;
                x = b.textW(x, y, if (r == '\t') "    " else runeBytes(r, &rb), .{}, W - 2 - x);
            }
        }
        if (ui.ed.draft.items.len == 0) {
            const ph = if (ui.in_kernel) "Type to queue a follow-up · ctrl+c cancels the turn" else "Ask anything, or type / for commands";
            _ = b.textW(4, box_y + 1, ph, .{ .fg = scr.gray }, W - 6);
        }
        ui.cursor = .{ .x = 4 + lay.ccol, .y = box_y + 1 + crow - vs };

        // pop-ups above the input box
        var menu: Menu = if (ui.in_kernel and ui.ed.draft.items.len == 0) .{} else Menu.build(&ui.ed, ui.s, a, ui.in_kernel);
        var right: []const u8 = "";
        if (ui.asking) {
            ui.drawApproval(box_y);
            ui.cursor = null;
            right = "1/y yes · 2/a always · 3/n no";
        } else if (ui.key_for.len > 0) {
            ui.drawKeyEntry(box_y);
            right = "enter save · esc cancel";
        } else if (menu.visible) {
            ui.drawMenu(&menu, box_y);
            right = "↑↓ move · tab complete · enter select · esc close";
        } else if (ui.swarm_mode == .full) {
            right = "↑↓ select · ctrl+g back · esc close";
        } else if (ui.swarm_mode == .off and swarm_items.len > 0) {
            right = "ctrl+g swarm";
        }
        ui.drawStatus(status_y, right);
    }

    fn drawHeader(ui: *Ui, W: i32) void {
        const b = &ui.cur;
        const bar: Style = .{ .bg = scr.bar_bg };
        b.fill(0, 0, W, 1, bar);
        var x = b.text(1, 0, "●", .{ .fg = scr.cyan, .bg = scr.bar_bg });
        x = b.text(x + 1, 0, "oi", .{ .bg = scr.bar_bg, .attrs = .{ .bold = true } });
        x = b.text(x + 1, 0, oi.version, .{ .fg = scr.gray, .bg = scr.bar_bg });
        x = b.textW(x + 2, 0, repl.homePath(ui.scratch(), ui.k.env, ui.k.cfg.cwd), .{ .fg = scr.gray, .bg = scr.bar_bg }, @divTrunc(W, 2) - x);
        if (ui.title.items.len > 0) {
            const t = ui.title.items;
            const tw = @min(scr.strWidth(t), W - x - 4);
            if (tw > 8) _ = b.textW(W - 1 - tw, 0, t, .{ .bg = scr.bar_bg }, tw);
        }
    }

    fn transcriptRows(ui: *Ui, w: i32) []const []Cell {
        var rows: std.ArrayList([]Cell) = .empty;
        const a = ui.scratch();
        for (ui.entries.items, 0..) |e, i| {
            if (e.gap and i > 0) rows.append(a, &.{}) catch {};
            rows.appendSlice(a, ui.entryRows(e, w)) catch {};
        }
        return rows.items;
    }

    /// The selection as ordered (first, last) points, inclusive.
    fn selRange(ui: *const Ui) [2][2]i32 {
        const a = ui.sel_a;
        const b = ui.sel_b;
        if (b[0] < a[0] or (b[0] == a[0] and b[1] < a[1])) return .{ b, a };
        return .{ a, b };
    }

    /// The conversation area plus a 1-column scrollbar at its right edge.
    fn drawTranscript(ui: *Ui, x: i32, y: i32, w: i32, hh: i32) void {
        ui.tr = .{ .x = x, .y = y, .w = w, .hh = hh };
        if (hh <= 0) return;
        const b = &ui.cur;
        if (ui.entries.items.len == 0) return ui.drawWelcome(x, y, w, hh);
        const rows = ui.transcriptRows(w);
        const total: i32 = @intCast(rows.len);
        if (ui.scroll > 0 and total > ui.last_total) ui.scroll += total - ui.last_total;
        ui.last_total = total;
        const max_scroll = @max(0, total - hh);
        ui.scroll = std.math.clamp(ui.scroll, 0, max_scroll);
        const start = @max(0, total - hh - ui.scroll);
        const shown = @min(hh, total - start);
        var i: i32 = 0;
        while (i < shown) : (i += 1) b.row(x, y + i, rows[@intCast(start + i)], w);
        if (ui.sel_on) {
            const r = ui.selRange();
            const sa = r[0];
            const sb = r[1];
            i = 0;
            while (i < shown) : (i += 1) {
                const ri = start + i;
                if (ri < sa[0] or ri > sb[0]) continue;
                const c0 = if (ri == sa[0]) sa[1] else 0;
                const c1 = if (ri == sb[0]) sb[1] + 1 else @max(@as(i32, @intCast(rows[@intCast(ri)].len)), 1);
                var cx = @max(c0, 0);
                while (cx < @min(c1, w)) : (cx += 1) {
                    const cl = b.cell(x + cx, y + i);
                    cl.st.attrs.reverse = !cl.st.attrs.reverse;
                }
            }
        }
        var thumb: i32 = 0;
        var pos: i32 = 0;
        if (total > hh) {
            thumb = @max(1, @divTrunc(hh * hh, total));
            pos = @divTrunc(start * (hh - thumb), @max(max_scroll, 1));
            i = 0;
            while (i < hh) : (i += 1) {
                const on = i >= pos and i < pos + thumb;
                const bg: u32 = if (on) (if (ui.drag_bar) scr.pal(250) else scr.pal(244)) else scr.bar_bg;
                b.fill(x + w + 1, y + i, 1, 1, .{ .bg = bg });
            }
        }
        ui.tr = .{ .x = x, .y = y, .w = w, .hh = hh, .total = total, .start = start, .max_scroll = max_scroll, .thumb = thumb, .pos = pos };
    }

    /// Left-button drags select conversation text (copied on release) or
    /// move the scrollbar thumb; a click on the scrollbar track jumps there.
    fn mouse(ui: *Ui, key: Key) void {
        const t = &ui.tr;
        switch (key) {
            .mouse_down => |p| {
                ui.sel_on = false;
                const in_rows = p.y >= t.y and p.y < t.y + t.hh;
                if (p.y == ui.foot_y) {
                    for (ui.foot) |sp| {
                        if (sp.cmd.len > 0 and p.x >= sp.x0 and p.x < sp.x1) ui.openPicker(sp.cmd);
                    }
                    return;
                }
                if (t.total > t.hh and in_rows and p.x > t.x + t.w) {
                    const off = p.y - t.y;
                    ui.drag_bar = true;
                    ui.drag_grab = if (off >= t.pos and off < t.pos + t.thumb) off - t.pos else @divTrunc(t.thumb, 2);
                    ui.scrollToThumb(off);
                    return;
                }
                if (in_rows and p.x >= t.x - 1 and p.x < t.x + t.w and ui.entries.items.len > 0) {
                    ui.selecting = true;
                    const pt = [2]i32{ t.start + p.y - t.y, @max(p.x - t.x, 0) };
                    ui.sel_a = pt;
                    ui.sel_b = pt;
                }
            },
            .mouse_drag => |p| {
                if (ui.drag_bar) return ui.scrollToThumb(p.y - t.y);
                if (!ui.selecting) return;
                var y = p.y;
                if (y < t.y) { // past the top or bottom edge: scroll along
                    ui.scroll += 1;
                    y = t.y;
                } else if (y >= t.y + t.hh) {
                    ui.scroll = @max(ui.scroll - 1, 0);
                    y = t.y + t.hh - 1;
                }
                ui.sel_b = .{ t.start + y - t.y, std.math.clamp(p.x - t.x, 0, @max(t.w - 1, 0)) };
                ui.sel_on = !std.mem.eql(i32, &ui.sel_a, &ui.sel_b);
            },
            .mouse_up => {
                ui.drag_bar = false;
                if (ui.selecting) {
                    ui.selecting = false;
                    if (ui.sel_on) ui.copySelection();
                }
            },
            else => {},
        }
    }

    fn scrollToThumb(ui: *Ui, off: i32) void {
        const t = &ui.tr;
        const span = @max(t.hh - t.thumb, 1);
        const pos = std.math.clamp(off - ui.drag_grab, 0, span);
        ui.scroll = t.max_scroll - @divTrunc(pos * t.max_scroll, span);
    }

    fn selectionText(ui: *Ui) []const u8 {
        const a = ui.scratch();
        const rows = ui.transcriptRows(ui.tr.w);
        if (rows.len == 0) return "";
        const r = ui.selRange();
        const sa = r[0];
        const sb = r[1];
        var out: std.ArrayList(u8) = .empty;
        var ri: i32 = @max(sa[0], 0);
        const last: i32 = @min(sb[0], @as(i32, @intCast(rows.len)) - 1);
        while (ri <= last) : (ri += 1) {
            const row = rows[@intCast(ri)];
            const len: i32 = @intCast(row.len);
            const c0 = if (ri == sa[0]) sa[1] else 0;
            const c1 = @min(if (ri == sb[0]) sb[1] + 1 else len, len);
            var line: std.ArrayList(u8) = .empty;
            var cx = @max(c0, 0);
            while (cx < c1) : (cx += 1) {
                const cl = row[@intCast(cx)];
                if (cl.r == 0) continue;
                var rb: [4]u8 = undefined;
                line.appendSlice(a, runeBytes(cl.r, &rb)) catch {};
            }
            if (ri > sa[0]) out.append(a, '\n') catch {};
            out.appendSlice(a, std.mem.trimEnd(u8, line.items, " ")) catch {};
        }
        return out.items;
    }

    /// Copies with OSC 52 (the terminal's clipboard, which also works over
    /// SSH) and with the desktop's clipboard tool when there is one.
    fn copySelection(ui: *Ui) void {
        const a = ui.scratch();
        const text = ui.selectionText();
        if (text.len == 0) return;
        const enc = std.base64.standard.Encoder;
        const b64 = a.alloc(u8, enc.calcSize(text.len)) catch return;
        _ = enc.encode(b64, text);
        term.write(ui.tty, ui.fmt("\x1b]52;c;{s}\x07", .{b64}));
        const env = ui.k.env;
        const tools: []const []const []const u8 = if (builtin.os.tag.isDarwin())
            &.{&.{"pbcopy"}}
        else if (builtin.os.tag == .windows)
            &.{}
        else if (util.getenv(env, "WAYLAND_DISPLAY").len > 0)
            &.{&.{"wl-copy"}}
        else if (util.getenv(env, "DISPLAY").len > 0)
            &.{ &.{ "xclip", "-selection", "clipboard" }, &.{ "xsel", "--clipboard", "--input" } }
        else
            &.{};
        for (tools) |argv| {
            var child = std.process.spawn(ui.io, .{ .argv = argv, .environ_map = oi.platform.inherited_env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch continue;
            if (child.stdin) |f| {
                f.writeStreamingAll(ui.io, text) catch {};
                f.close(ui.io);
                child.stdin = null;
            }
            _ = child.wait(ui.io) catch {};
            break;
        }
        const n = scr.runeCount(text);
        ui.toast.clearRetainingCapacity();
        ui.toast.print(ui.gpa, "Copied {d} character{s} to the clipboard", .{ n, if (n == 1) "" else "s" }) catch {};
        ui.toast_at = ui.now();
    }

    fn drawWelcome(ui: *Ui, x: i32, y: i32, w: i32, hh: i32) void {
        const b = &ui.cur;
        const k = ui.k;
        const a = ui.scratch();
        const eff = k.model.effort(k.cfg.effort);
        const model = if (eff.len == 0) k.cfg.model else ui.fmt("{s} · {s}", .{ k.cfg.model, eff });
        var sb: [128]u8 = undefined;
        const Line = struct { []const u8, []const u8 };
        var info_buf: [5]Line = undefined;
        var info_n: usize = 0;
        info_buf[info_n] = .{ "model", model };
        info_n += 1;
        info_buf[info_n] = .{ "mode", k.cfg.mode.name() };
        info_n += 1;
        info_buf[info_n] = .{ "sandbox", if (k.cfg.sandbox == .off) "off" else oi.sandbox.describe(&sb) };
        info_n += 1;
        info_buf[info_n] = .{ "cwd", repl.homePath(a, k.env, k.cfg.cwd) };
        info_n += 1;
        if (k.cfg.no_save) {
            info_buf[info_n] = .{ "session", "ephemeral (not saved)" };
            info_n += 1;
        }
        const info = info_buf[0..info_n];
        const keys = [_]Line{
            .{ "/", "browse commands" },
            .{ "/provider", "connect a model provider" },
            .{ "/resume", "pick up an earlier session" },
            .{ "shift+tab", "change the permission mode" },
        };
        const n: i32 = @intCast(3 + info.len + 1 + keys.len);
        const bw = @min(w, 60);
        const bx = x + @divTrunc(w - bw, 2);
        const by = y + @max(0, @divTrunc(hh - n, 2));
        var cx = b.text(bx, by, "●", .{ .fg = scr.cyan });
        cx = b.text(cx + 1, by, "oi", .{ .attrs = .{ .bold = true } });
        _ = b.text(cx + 1, by, oi.version, .{ .fg = scr.gray });
        _ = b.textW(bx, by + 1, "a coding agent in one native binary", .{ .fg = scr.gray }, bw);
        var row = by + 3;
        for (info) |l| {
            _ = b.text(bx, row, l[0], .{ .fg = scr.gray });
            _ = b.textW(bx + 11, row, l[1], .{}, bw - 11);
            row += 1;
        }
        row += 1;
        for (keys) |l| {
            _ = b.text(bx, row, l[0], .{ .fg = scr.cyan });
            _ = b.textW(bx + 11, row, l[1], .{ .fg = scr.gray }, bw - 11);
            row += 1;
        }
    }

    fn drawMenu(ui: *Ui, menu: *const Menu, box_y: i32) void {
        const b = &ui.cur;
        const e = &ui.ed;
        const n: i32 = @intCast(menu.items.len);
        const mrows: i32 = @min(@min(menu_rows, n), @max(box_y - 3, 1));
        if (e.sel == null) e.sel = menu.defaultSel();
        const sel: i32 = std.math.clamp(@as(i32, @intCast(e.sel.?)), 0, n - 1);
        e.sel = @intCast(sel);
        var scroll: i32 = @intCast(e.scroll);
        if (sel < scroll) scroll = sel;
        if (sel >= scroll + mrows) scroll = sel - mrows + 1;
        scroll = std.math.clamp(scroll, 0, n - mrows);
        e.scroll = @intCast(scroll);
        const hh = mrows + 2;
        const y = box_y - hh;
        var title = ui.fmt("{s} {d}", .{ menu.noun, n });
        if (menu.cmd_phase and e.draft.items.len == 1) title = ui.fmt("{s} · type to filter", .{title});
        const foot = if (n > mrows) ui.fmt("{d}–{d} of {d}", .{ scroll + 1, scroll + mrows, n }) else "";
        b.box(0, y, b.w, hh, .{ .fg = scr.border }, .{ .title = title, .title_st = .{ .fg = scr.cyan, .attrs = .{ .bold = true } }, .foot = foot });
        var lw: i32 = 0;
        var i = scroll;
        while (i < scroll + mrows) : (i += 1) lw = @max(lw, scr.strWidth(menu.items[@intCast(i)].label));
        lw = @min(lw, @max(@divTrunc(b.w, 2), 12));
        i = scroll;
        while (i < scroll + mrows) : (i += 1) {
            const it = menu.items[@intCast(i)];
            const ry = y + 1 + i - scroll;
            const is_sel = i == sel;
            const bg: u32 = if (is_sel) scr.sel_bg else 0;
            if (is_sel) b.fill(1, ry, b.w - 2, 1, .{ .bg = bg });
            _ = b.text(2, ry, if (is_sel) "›" else " ", .{ .fg = scr.cyan, .bg = bg, .attrs = .{ .bold = true } });
            _ = b.textW(4, ry, it.label, .{ .fg = if (is_sel) scr.cyan else 0, .bg = bg, .attrs = .{ .bold = is_sel } }, lw);
            var x = 4 + lw + 3;
            if (!menu.cmd_phase) {
                if (it.current) _ = b.text(x, ry, "✓", .{ .fg = scr.green, .bg = bg });
                x += 2;
            }
            _ = b.textW(x, ry, it.desc, .{ .fg = if (is_sel) 0 else scr.gray, .bg = bg }, b.w - 2 - x);
        }
    }

    fn drawApproval(ui: *Ui, box_y: i32) void {
        const b = &ui.cur;
        const w = b.w;
        var rows: std.ArrayList([]Cell) = .empty;
        scr.layoutAnsi(ui.scratch(), &rows, ui.ask_text, w - 6, 2, .{}) catch {};
        // diffs get the room the screen has
        const room: usize = @intCast(@max(box_y - 6, 8));
        const cap: usize = if (std.mem.findScalar(u8, ui.ask_text, '\n') != null) room else 8;
        const cut = rows.items.len > cap;
        if (cut) rows.shrinkRetainingCapacity(cap);
        const hh: i32 = @as(i32, @intCast(rows.items.len)) + 4;
        const y = @max(1, box_y - hh);
        b.box(0, y, w, hh, .{ .fg = scr.yellow }, .{
            .title = ui.fmt("Allow {s}?", .{ui.ask_tool}),
            .title_st = .{ .fg = scr.yellow, .attrs = .{ .bold = true } },
            .foot = "enter confirm · esc deny",
        });
        for (rows.items, 0..) |r, ii| {
            const i: i32 = @intCast(ii);
            if (cut and ii == rows.items.len - 1) {
                _ = b.text(3, y + 1 + i, "…", .{ .fg = scr.gray });
                continue;
            }
            b.row(3, y + 1 + i, r, w - 6);
        }
        const always = if (ui.ask_rules.len > 0) ui.fmt("Always allow {s}", .{util.cutUtf8(ui.ask_rules, 60)}) else "Yes (no reusable rule)";
        const labels = [3][]const u8{ "Yes", always, "No" };
        var x: i32 = 3;
        const oy = y + hh - 2;
        for (labels, 0..) |l, i| {
            const is_sel = i == ui.ask_sel;
            const st: Style = .{ .fg = if (is_sel) 0 else scr.gray, .bg = if (is_sel) scr.sel_bg else 0, .attrs = .{ .bold = is_sel } };
            x = b.textW(x, oy, ui.fmt(" {d} {s} ", .{ i + 1, l }), st, w - 4 - x) + 2;
        }
    }

    fn drawKeyEntry(ui: *Ui, box_y: i32) void {
        const b = &ui.cur;
        const w = b.w;
        const hh = 5;
        const y = @max(1, box_y - hh);
        b.box(0, y, w, hh, .{ .fg = scr.cyan }, .{ .title = ui.key_label, .title_st = .{ .fg = scr.cyan, .attrs = .{ .bold = true } }, .foot = "hidden · enter save · esc cancel" });
        _ = b.textW(3, y + 1, ui.key_hint, .{ .fg = scr.gray }, w - 6);
        _ = b.text(3, y + 3, "›", .{ .fg = scr.cyan, .attrs = .{ .bold = true } });
        const n = @min(@as(i32, @intCast(ui.key_buf.items.len)), w - 8);
        var x: i32 = 5;
        var i: i32 = 0;
        while (i < n) : (i += 1) x = b.text(x, y + 3, "•", .{});
        ui.cursor = .{ .x = x, .y = y + 3 };
    }

    fn drawStatus(ui: *Ui, y: i32, right_in: []const u8) void {
        const b = &ui.cur;
        const k = ui.k;
        const W = b.w;
        const badge: Style = switch (k.cfg.mode) {
            .ask => .{ .fg = scr.pal(255), .bg = scr.pal(240) },
            .auto => .{ .fg = scr.pal(16), .bg = scr.yellow },
            .yolo => .{ .fg = scr.pal(255), .bg = scr.red },
            .read_only => .{ .fg = scr.pal(16), .bg = scr.blue },
        };
        const x = b.text(0, y, ui.fmt(" {s} ", .{k.cfg.mode.name()}), badge);
        var left = k.cfg.model;
        const eff = k.model.effort(k.cfg.effort);
        if (eff.len > 0) left = ui.fmt("{s} · {s}", .{ left, eff });
        ui.foot_y = y;
        ui.foot[0] = .{ .x0 = 0, .x1 = x, .cmd = "mode" };
        const mx = x + 1 + scr.strWidth(k.cfg.model);
        ui.foot[1] = .{ .x0 = x + 1, .x1 = mx, .cmd = "model" };
        ui.foot[2] = if (eff.len > 0) .{ .x0 = mx + 3, .x1 = mx + 3 + scr.strWidth(eff), .cmd = "effort" } else .{};
        const session_label = if (k.cfg.no_save) "ephemeral" else if (ui.s.sid.len > 0) oi.checkpoint.shortId(ui.s.sid) else "new session";
        left = ui.fmt("{s} · {s}", .{ left, session_label });
        var right = right_in;
        if (armed(ui.io, ui.ed.ctrl_c_at, 2000)) {
            right = "press ctrl+c again to exit";
        } else if (armed(ui.io, ui.ed.esc_at, 1000)) {
            right = if (ui.busy and ui.ed.draft.items.len == 0) "press esc again to cancel" else "press esc again to clear";
        } else if (ui.hint.items.len > 0 and armed(ui.io, ui.hint_at, 3000)) {
            right = ui.hint.items;
        } else if (right.len == 0 and ui.scroll > 0) {
            right = ui.fmt("↓ {d} more lines · pgdn", .{ui.scroll});
        } else if (right.len == 0 and ui.busy) {
            right = "ctrl+c cancel · ctrl+o detail";
        } else if (right.len == 0) {
            right = "/ commands · shift+tab mode · ctrl+o detail";
        }
        // The right side ends one column short of the edge, two columns clear of the
        // left; past two thirds of the bar it yields the row to the left.
        const rw = scr.strWidth(right);
        const show_right = rw + 3 < @divTrunc(W * 2, 3);
        const left_end = b.textW(x + 1, y, left, .{ .fg = scr.gray }, W - x - 1 - (if (show_right) rw + 3 else 0));
        if (show_right and left_end + 2 + rw <= W - 1) _ = b.text(W - 1 - rw, y, right, .{ .fg = scr.gray });
    }

    // ---- lifecycle --------------------------------------------------------------------

    fn screenEnter(ui: *Ui) void {
        term.write(ui.tty, "\x1b[?1049h\x1b[?7l\x1b[?25l\x1b[?2004h\x1b[?1002h\x1b[?1006h");
        ui.redraw = true;
    }

    fn screenLeave(ui: *Ui) void {
        term.write(ui.tty, "\x1b[?1006l\x1b[?1002l\x1b[?2004l\x1b[0m\x1b[?7h\x1b[?25h\x1b[?1049l");
    }

    fn deinit(ui: *Ui) void {
        for (ui.asks.items) |x| {
            ui.gpa.free(x.tool);
            ui.gpa.free(x.text);
            ui.gpa.free(x.rules);
        }
        ui.asks.deinit(ui.gpa);
        for (ui.images.items) |img| {
            ui.gpa.free(img.media_type);
            ui.gpa.free(img.data);
            if (img.name.len > 0) ui.gpa.free(img.name);
        }
        ui.images.deinit(ui.gpa);
        ui.clearEntries();
        ui.entries.deinit(ui.gpa);
        for (ui.queue.items) |q| ui.gpa.free(q);
        ui.queue.deinit(ui.gpa);
        ui.gpa.free(ui.held);
        ui.title.deinit(ui.gpa);
        ui.hint.deinit(ui.gpa);
        ui.toast.deinit(ui.gpa);
        ui.key_buf.deinit(ui.gpa);
        ui.out_part.deinit(ui.gpa);
        ui.report.outcome_msg.deinit(ui.gpa);
        if (ui.report.sid) |x| ui.gpa.free(x);
        ui.cur.deinit(ui.gpa);
        ui.prev.deinit(ui.gpa);
        ui.keys.deinit();
        ui.ed.deinit();
        ui.gpa.free(ui.swarm_sel_key);
        for (ui.swarm_seen.items) |seen| ui.gpa.free(seen.key);
        ui.swarm_seen.deinit(ui.gpa);
        ui.loop_arena.deinit();
        ui.tick_arena.deinit();
        ui.owned.deinit();
        ui.swarm_arena.deinit();
    }
};

/// Human-readable elapsed duration: "0s", "45s", "1m5s", "1h2m3s", "1d2h".
/// When `tenths` is true, sub-minute durations keep one decimal place ("12.3s").
pub fn formatDuration(buf: []u8, ms_in: i64, tenths: bool) []const u8 {
    const ms: u64 = @intCast(@max(ms_in, 0));
    if (tenths) {
        const t = (ms + 50) / 100;
        if (t < 600) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ t / 10, t % 10 }) catch "?";
        return formatWholeSeconds(buf, t / 10);
    }
    return formatWholeSeconds(buf, ms / 1000);
}

fn formatWholeSeconds(buf: []u8, secs: u64) []const u8 {
    const d = secs / 86400;
    const h = secs % 86400 / 3600;
    const m = secs % 3600 / 60;
    const s = secs % 60;
    return (if (d > 0)
        std.fmt.bufPrint(buf, "{d}d{d}h", .{ d, h })
    else if (h > 0)
        std.fmt.bufPrint(buf, "{d}h{d}m{d}s", .{ h, m, s })
    else if (m > 0)
        std.fmt.bufPrint(buf, "{d}m{d}s", .{ m, s })
    else
        std.fmt.bufPrint(buf, "{d}s", .{s})) catch "?";
}

/// " · 4.0k in / 49 out · 40% cached · $0.0087"
pub fn usageSuffix(buf: []u8, r: oi.agent.TurnResult) []const u8 {
    if (r.tokens_in == 0 and r.tokens_out == 0) return "";
    var w: Io.Writer = .fixed(buf);
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    w.print(" · {s} in / {s} out", .{ util.humanTokens(&b1, r.tokens_in), util.humanTokens(&b2, r.tokens_out) }) catch {};
    if (r.cache_read > 0 and r.tokens_in > 0) w.print(" · {d}% cached", .{@divTrunc(r.cache_read * 100, r.tokens_in)}) catch {};
    if (r.cost_usd > 0) w.print(" · ${d:.4}", .{r.cost_usd}) catch {};
    return w.buffered();
}

pub const Options = struct {
    /// `OSC7577_TOKEN` from the environment ("" when the terminal set none).
    resume_token: []const u8 = "",
    /// The command that starts the UI again, without a session flag.
    resume_cmd: []const []const u8 = &.{},
};

/// Runs the interactive session; null when there is no terminal to use.
/// `line_sink` is the line-mode client, replaced while the UI runs.
pub fn run(k: *Kernel, s: *repl.Session, line_sink: u32, opts: Options) ?u8 {
    const tty = term.open() orelse return null;
    const saved = term.raw(tty) orelse {
        term.close(tty);
        return null;
    };
    const gpa = k.gpa;
    const ui = gpa.create(Ui) catch return null;
    defer gpa.destroy(ui);
    ui.* = .{
        .k = k,
        .gpa = gpa,
        .io = k.io,
        .s = s,
        .tty = tty,
        .saved = saved,
        .keys = .{ .tty = tty, .gpa = gpa },
        .ed = .{ .gpa = gpa, .io = k.io },
        .loop_arena = .init(gpa),
        .tick_arena = .init(gpa),
        .owned = .init(gpa),
        .swarm_arena = .init(gpa),
        .mode_seen = k.cfg.mode,
        .report = if (k.cfg.no_save) .{} else .{ .token = opts.resume_token, .cmd = opts.resume_cmd },
    };
    defer ui.deinit();
    ui.ed.init(k);
    term.current = tty;
    defer term.current = null;

    // stdout and stderr feed the conversation while the screen is up
    if (std.heap.page_allocator.create(Captured)) |c| {
        c.* = .{ .io = k.io };
        if (c.cap.start()) {
            if (std.Thread.spawn(.{}, Captured.reader, .{c})) |t| {
                t.detach();
                ui.captured = c;
            } else |_| c.cap.stop();
        }
    } else |_| {}
    k.unsubscribe(line_sink);
    const sink_id = k.subscribe(.init(ui, Ui.sink));
    const old_asker = k.asker;
    k.asker = .init(ui, Ui.ask, Ui.dismissAsk);
    k.tick_hook = .init(ui, Ui.tick);
    ui.screenEnter();
    if (s.sid.len > 0) ui.loadTranscript();

    var need_frame = true;
    var was_armed = false;
    while (!ui.quit) {
        _ = ui.loop_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        // a turn the kernel started on its own (a background agent's report)
        // holds the session: queued prompts wait for it
        const session_busy = ui.s.sid.len > 0 and k.scopeOf(ui.s.sid) != null;
        if (ui.queue.items.len > 0 and !ui.in_kernel and !session_busy) {
            const text = ui.queue.orderedRemove(0);
            defer gpa.free(text);
            ui.runTurn(text);
            need_frame = true;
            continue;
        }
        const sz_now = term.size();
        const resized = @as(i32, @intCast(sz_now.cols)) != ui.cur.w or @as(i32, @intCast(sz_now.rows)) != ui.cur.h or ui.redraw;
        const has_captured = if (ui.captured) |c| blk: {
            c.mu.lockUncancelable(ui.io);
            const has = c.buf.items.len > 0;
            c.mu.unlock(ui.io);
            break :blk has;
        } else false;
        const any_armed = armed(ui.io, ui.ed.ctrl_c_at, 2000) or armed(ui.io, ui.ed.esc_at, 1000) or armed(ui.io, ui.hint_at, 3000) or armed(ui.io, ui.toast_at, 2000);
        const bg_active = k.runningTurns() > 0 or k.agents.children.items.len > 0 or k.asks.items.len > 0 or ui.s.mcp_state == .fetching or ui.s.login_pending != null or k.catalog_refreshing;
        if (need_frame or resized or has_captured or any_armed or was_armed or bg_active) {
            ui.frame();
            need_frame = false;
        }
        was_armed = any_armed;
        var timeout: i32 = 250;
        if (any_armed) timeout = 100;
        // background agents (and swarm workers) keep running while the prompt is idle
        if (bg_active or k.agents.swarmActive()) {
            k.pumpFor(20);
            timeout = 30;
        } else if (k.timerDueIn()) |ms| {
            // plugin timers fire while the prompt is idle
            if (ms == 0) {
                k.pumpFor(0);
                need_frame = true;
            }
            timeout = @min(timeout, @as(i32, @intCast(@max(@min(ms, timeout), 10))));
        }
        const key = ui.keys.next(timeout);
        if (key != .none) {
            ui.onKey(key);
            need_frame = true;
        }
    }

    k.tick_hook = null;
    k.asker = old_asker;
    k.unsubscribe(sink_id);
    ui.reportQuit();
    ui.screenLeave();
    term.restore(tty, &ui.saved);
    if (ui.captured) |c| c.cap.stop();
    term.close(tty);
    if (s.sid.len > 0) {
        if (k.cfg.no_save) {
            std.debug.print("\x1b[2mephemeral session (not saved)\x1b[0m\n", .{});
        } else {
            std.debug.print("\x1b[2msession {s} · resume with: oi -s {s}\x1b[0m\n", .{ s.sid, oi.checkpoint.shortId(s.sid) });
        }
    }
    return 0;
}

// ---- line-mode approval -----------------------------------------------------------------

/// One-key approval on the controlling terminal: 1/y yes, 2/a always,
/// 3/n/esc no; arrows move, enter confirms. Ctrl-C answers no and cancels
/// the turn. Null when the terminal cannot go raw.
pub fn askRaw(gpa: Allocator, k: *Kernel, tty: term.Tty, tool: []const u8, summary: []const u8) ?Kernel.AskAnswer {
    var saved = term.raw(tty) orelse return null;
    defer term.restore(tty, &saved);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cols: i32 = @intCast(term.size().cols);
    var head: Io.Writer.Allocating = .init(a);
    const w = &head.writer;
    w.writeAll("\x1b[1;33m?\x1b[0m allow " ++ bold) catch {};
    w.writeAll(tool) catch {};
    w.writeAll(reset ++ "  ") catch {};
    const prefix = std.fmt.allocPrint(a, "{s}: ", .{tool}) catch "";
    const sum = if (std.mem.startsWith(u8, summary, prefix)) summary[prefix.len..] else summary;
    _ = scr.writeFit(w, util.firstLine(sum, 400), cols - 10 - scr.strWidth(tool));
    w.writeAll("\r\n") catch {};
    term.write(tty, head.written());

    const labels = [3][]const u8{ "yes", std.fmt.allocPrint(a, "always allow {s}", .{tool}) catch "always", "no" };
    const answers = [3]Kernel.AskAnswer{ .yes, .always, .no };
    var sel: usize = 0;
    var kr: term.KeyReader = .{ .tty = tty, .gpa = gpa };
    defer kr.deinit();
    while (true) {
        var line_buf: [1024]u8 = undefined;
        var lw: Io.Writer = .fixed(&line_buf);
        lw.writeAll("\r\x1b[K  ") catch {};
        for (labels, 0..) |l, i| {
            if (i == sel) {
                lw.print(accent ++ bold ++ "› {d} {s}" ++ reset ++ "   ", .{ i + 1, l }) catch {};
            } else lw.print(dim ++ "  {d} {s}" ++ reset ++ "   ", .{ i + 1, l }) catch {};
        }
        lw.writeAll(dim ++ "enter confirm · esc deny" ++ reset) catch {};
        term.write(tty, lw.buffered());
        var pick: ?usize = null;
        switch (kr.next(-1)) {
            .rune => |r| switch (r) {
                '1', 'y', 'Y' => pick = 0,
                '2', 'a', 'A' => pick = 1,
                '3', 'n', 'N' => pick = 2,
                else => {},
            },
            .left, .up, .shift_tab => sel = (sel + 2) % 3,
            .right, .down, .tab => sel = (sel + 1) % 3,
            .enter => pick = sel,
            .esc, .eof => pick = 2,
            .ctrl_c => {
                pick = 2;
                k.requestCancel();
            },
            else => {},
        }
        if (pick) |p| {
            const done = [3][]const u8{ "\x1b[32m✓ allowed", std.fmt.allocPrint(a, "\x1b[32m✓ always allowed {s}", .{tool}) catch "", "\x1b[31m✗ denied" };
            term.write(tty, std.fmt.allocPrint(a, "\r\x1b[K  {s}" ++ reset ++ "\r\n", .{done[p]}) catch "");
            return answers[p];
        }
    }
}

test "draft layout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = [_]u21{ 'a', 'b', 'c', '\n', 'd', 'e' };
    const lay = layoutDraft(arena.allocator(), &d, 5, 10);
    try std.testing.expectEqual(@as(usize, 2), lay.rows.len);
    try std.testing.expectEqual(@as(usize, 1), lay.crow);
    try std.testing.expectEqual(@as(i32, 1), lay.ccol);
    // "ab" | "c" | "de" | "" : a full last row puts the cursor on the next one
    const wrapped = layoutDraft(arena.allocator(), &d, 6, 2);
    try std.testing.expectEqual(@as(usize, 4), wrapped.rows.len);
    try std.testing.expectEqual(@as(usize, 3), wrapped.crow);
}

test formatDuration {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0s", formatDuration(&b, -500, false));
    try std.testing.expectEqualStrings("0s", formatDuration(&b, 999, false));
    try std.testing.expectEqualStrings("1s", formatDuration(&b, 1000, false));
    try std.testing.expectEqualStrings("59s", formatDuration(&b, 59_999, false));
    try std.testing.expectEqualStrings("1m0s", formatDuration(&b, 60_000, false));
    try std.testing.expectEqualStrings("2m5s", formatDuration(&b, 125_400, false));
    try std.testing.expectEqualStrings("59m59s", formatDuration(&b, 3_599_000, false));
    try std.testing.expectEqualStrings("1h0m0s", formatDuration(&b, 3_600_000, false));
    try std.testing.expectEqualStrings("1h2m3s", formatDuration(&b, 3_723_000, false));
    try std.testing.expectEqualStrings("1d2h", formatDuration(&b, 93_600_000, false));

    try std.testing.expectEqualStrings("0.0s", formatDuration(&b, 0, true));
    try std.testing.expectEqualStrings("1.2s", formatDuration(&b, 1_240, true));
    try std.testing.expectEqualStrings("59.9s", formatDuration(&b, 59_940, true));
    try std.testing.expectEqualStrings("1m0s", formatDuration(&b, 59_950, true));
    try std.testing.expectEqualStrings("2m15s", formatDuration(&b, 135_400, true));
    try std.testing.expectEqualStrings("1h2m3s", formatDuration(&b, 3_723_000, true));
}

test "editor history does not touch disk in no-save or :memory: mode" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const db_path = try util.join(a, &.{ root, "oi.db" });
    const hist_path = try util.join(a, &.{ root, "history" });

    // no_save = true: keeps in-memory history for the session, never creates history file
    {
        var ed: Editor = .{ .gpa = std.testing.allocator, .io = io };
        defer ed.deinit();
        ed.initHistory(a, db_path, true);
        try std.testing.expectEqualStrings("", ed.hist_path);
        ed.historyAdd("ephemeral one");
        ed.historyAdd("ephemeral\ntwo");
        ed.historyAdd("ephemeral\ntwo"); // duplicate suppressed
        try std.testing.expectEqual(@as(usize, 2), ed.history.items.len);
        try std.testing.expectEqualStrings("ephemeral one", ed.history.items[0]);
        try std.testing.expectEqualStrings("ephemeral\ntwo", ed.history.items[1]);
        try std.testing.expect(!util.exists(io, hist_path));
    }

    // :memory: db_path also never touches disk
    {
        var ed: Editor = .{ .gpa = std.testing.allocator, .io = io };
        defer ed.deinit();
        ed.initHistory(a, ":memory:", false);
        try std.testing.expectEqualStrings("", ed.hist_path);
        ed.historyAdd("in memory");
        try std.testing.expectEqual(@as(usize, 1), ed.history.items.len);
        try std.testing.expect(!util.exists(io, hist_path));
    }

    // normal mode writes history to disk and reloads it
    {
        var ed: Editor = .{ .gpa = std.testing.allocator, .io = io };
        defer ed.deinit();
        ed.initHistory(a, db_path, false);
        ed.historyAdd("saved prompt");
        try std.testing.expect(util.exists(io, hist_path));
    }

    // no_save = true with an existing history file: starts fresh and leaves the file untouched
    {
        const before = util.readFile(a, io, hist_path, 4096).?;
        var ed: Editor = .{ .gpa = std.testing.allocator, .io = io };
        defer ed.deinit();
        ed.initHistory(a, db_path, true);
        try std.testing.expectEqual(@as(usize, 0), ed.history.items.len);
        ed.historyAdd("do not persist");
        try std.testing.expectEqual(@as(usize, 1), ed.history.items.len);
        const after = util.readFile(a, io, hist_path, 4096).?;
        try std.testing.expectEqualStrings(before, after);
    }
}
