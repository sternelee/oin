//! Cell-buffer drawing for the full-screen UI, the way ratatui draws: each
//! frame renders widgets into a `Buf`, and `flush` writes only the cells
//! that changed since the previous frame.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Attrs = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    _pad: u3 = 0,
};

pub const Style = struct {
    /// 0 default, 1..256 palette index + 1, or 1<<24 | rgb.
    fg: u32 = 0,
    bg: u32 = 0,
    attrs: Attrs = .{},

    pub fn eql(a: Style, b: Style) bool {
        return a.fg == b.fg and a.bg == b.bg and @as(u8, @bitCast(a.attrs)) == @as(u8, @bitCast(b.attrs));
    }
};

pub const Cell = struct {
    /// 0: the right half of a wide rune.
    r: u21,
    st: Style = .{},

    /// Never drawn; fills the previous frame to force a full repaint.
    pub const invalid: Cell = .{ .r = 0x1FFFFF };

    pub fn eql(a: Cell, b: Cell) bool {
        return a.r == b.r and a.st.eql(b.st);
    }
};

pub const blank: Cell = .{ .r = ' ' };

/// Palette colour `i` (0..255).
pub fn pal(i: u32) u32 {
    return i + 1;
}

pub const red: u32 = 2;
pub const green: u32 = 3;
pub const yellow: u32 = 4;
pub const blue: u32 = 5;
pub const cyan: u32 = 7;
pub const gray: u32 = 246;
pub const border: u32 = 241;
pub const sel_bg: u32 = 237;
pub const bar_bg: u32 = 236;

// ---- text width -------------------------------------------------------------------

/// Terminal columns a rune occupies (East Asian wide and emoji count 2).
pub fn runeWidth(r: u21) i32 {
    return switch (r) {
        '\t' => 4,
        0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD => 2,
        else => 1,
    };
}

/// Iterates the runes of UTF-8 text, skipping invalid bytes.
pub const Runes = struct {
    s: []const u8,
    i: usize = 0,

    pub fn next(it: *Runes) ?u21 {
        while (it.i < it.s.len) {
            const n = std.unicode.utf8ByteSequenceLength(it.s[it.i]) catch {
                it.i += 1;
                continue;
            };
            if (it.i + n > it.s.len) {
                it.i = it.s.len;
                return null;
            }
            const r = std.unicode.utf8Decode(it.s[it.i..][0..n]) catch {
                it.i += 1;
                continue;
            };
            it.i += n;
            return r;
        }
        return null;
    }
};

pub fn strWidth(s: []const u8) i32 {
    var n: i32 = 0;
    var it: Runes = .{ .s = s };
    while (it.next()) |r| n += runeWidth(r);
    return n;
}

pub fn runeCount(s: []const u8) usize {
    var n: usize = 0;
    var it: Runes = .{ .s = s };
    while (it.next()) |_| n += 1;
    return n;
}

/// Appends `s` clipped to `width` columns (with an ellipsis when cut);
/// returns the columns used.
pub fn writeFit(w: *std.Io.Writer, s: []const u8, width: i32) i32 {
    if (width <= 0) return 0;
    const sw = strWidth(s);
    if (sw <= width) {
        w.writeAll(s) catch {};
        return sw;
    }
    var used: i32 = 0;
    var it: Runes = .{ .s = s };
    while (it.next()) |r| {
        const rw = runeWidth(r);
        if (used + rw > width - 1) break;
        writeRune(w, r);
        used += rw;
    }
    w.writeAll("…") catch {};
    return used + 1;
}

pub fn writeRune(w: *std.Io.Writer, r: u21) void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(r, &b) catch return;
    w.writeAll(b[0..n]) catch {};
}

// ---- SGR ----------------------------------------------------------------------------

/// Applies one SGR parameter list; 0 (and an empty list) resets to `base`.
pub fn sgrApply(st: *Style, params: []const u8, base: Style) void {
    var ps: [32][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |p| {
        if (n == ps.len) break;
        ps[n] = p;
        n += 1;
    }
    const num = struct {
        fn num(s: []const u8) i32 {
            return std.fmt.parseInt(i32, s, 10) catch 0;
        }
    }.num;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const v = num(ps[i]);
        switch (v) {
            0 => st.* = base,
            1 => st.attrs.bold = true,
            2 => st.attrs.dim = true,
            3 => st.attrs.italic = true,
            4 => st.attrs.underline = true,
            7 => st.attrs.reverse = true,
            22 => {
                st.attrs.bold = false;
                st.attrs.dim = false;
            },
            23 => st.attrs.italic = false,
            24 => st.attrs.underline = false,
            27 => st.attrs.reverse = false,
            30...37 => st.fg = @intCast(v - 30 + 1),
            39 => st.fg = base.fg,
            40...47 => st.bg = @intCast(v - 40 + 1),
            49 => st.bg = base.bg,
            90...97 => st.fg = @intCast(v - 90 + 8 + 1),
            100...107 => st.bg = @intCast(v - 100 + 8 + 1),
            38, 48 => {
                var col: u32 = 0;
                if (i + 2 < n and std.mem.eql(u8, ps[i + 1], "5")) {
                    col = @as(u32, @intCast(num(ps[i + 2]) & 255)) + 1;
                    i += 2;
                } else if (i + 4 < n and std.mem.eql(u8, ps[i + 1], "2")) {
                    const r: u32 = @intCast(num(ps[i + 2]) & 255);
                    const g: u32 = @intCast(num(ps[i + 3]) & 255);
                    const b: u32 = @intCast(num(ps[i + 4]) & 255);
                    col = 1 << 24 | r << 16 | g << 8 | b;
                    i += 4;
                } else continue;
                if (v == 38) st.fg = col else st.bg = col;
            },
            else => {},
        }
    }
}

pub fn writeSgr(w: *std.Io.Writer, st: Style) void {
    const color = struct {
        fn color(ww: *std.Io.Writer, v: u32, lo: u32, hi: u32, ext: u32) void {
            if (v == 0) return;
            if (v & (1 << 24) != 0) {
                ww.print(";{d};2;{d};{d};{d}", .{ ext, (v >> 16) & 255, (v >> 8) & 255, v & 255 }) catch {};
                return;
            }
            const i = v - 1;
            if (i < 8) {
                ww.print(";{d}", .{lo + i}) catch {};
            } else if (i < 16) {
                ww.print(";{d}", .{hi + i - 8}) catch {};
            } else ww.print(";{d};5;{d}", .{ ext, i }) catch {};
        }
    }.color;
    w.writeAll("\x1b[0") catch {};
    if (st.attrs.bold) w.writeAll(";1") catch {};
    if (st.attrs.dim) w.writeAll(";2") catch {};
    if (st.attrs.italic) w.writeAll(";3") catch {};
    if (st.attrs.underline) w.writeAll(";4") catch {};
    if (st.attrs.reverse) w.writeAll(";7") catch {};
    color(w, st.fg, 30, 90, 38);
    color(w, st.bg, 40, 100, 48);
    w.writeAll("m") catch {};
}

// ---- layout -------------------------------------------------------------------------

/// Lays out text with SGR escapes into rows of at most `width` cells,
/// wrapping at spaces where it can. Continuation rows start with `hang`
/// spaces. Other escapes and control characters are dropped. Rows are
/// allocated in `a`.
pub fn layoutAnsi(a: Allocator, out: *std.ArrayList([]Cell), text: []const u8, width: i32, hang_in: i32, base: Style) Allocator.Error!void {
    const s = std.mem.trimEnd(u8, text, "\n");
    const hang: usize = if (width > hang_in + 8) @intCast(@max(hang_in, 0)) else 0;
    var st = base;
    // Build rows in a reusable scratch buffer backed by c_allocator, then copy
    // exact-sized slices into `a` (eliminates ~2x dead growth waste in cache arenas).
    const tmp_a = std.heap.c_allocator;
    var row: std.ArrayList(Cell) = .empty;
    defer row.deinit(tmp_a);
    var next_row: std.ArrayList(Cell) = .empty;
    defer next_row.deinit(tmp_a);
    const L = struct {
        fn put(al: Allocator, ta: Allocator, o: *std.ArrayList([]Cell), rw_: *std.ArrayList(Cell), nr_: *std.ArrayList(Cell), r: u21, cst: Style, bst: Style, wid: i32, hg: usize) Allocator.Error!void {
            const w = runeWidth(r);
            if (@as(i32, @intCast(rw_.items.len)) + w > wid) {
                nr_.clearRetainingCapacity();
                try nr_.appendNTimes(ta, .{ .r = ' ', .st = bst }, hg);
                var brk: ?usize = null;
                var k = rw_.items.len;
                while (k > hg + 1) {
                    k -= 1;
                    if (rw_.items[k].r == ' ') {
                        brk = k;
                        break;
                    }
                }
                if (brk) |b| {
                    if (r != ' ' and @as(i32, @intCast(rw_.items.len - b - 1 + hg)) < wid - 8) {
                        try nr_.appendSlice(ta, rw_.items[b + 1 ..]);
                        rw_.shrinkRetainingCapacity(b);
                    }
                }
                try o.append(al, try al.dupe(Cell, rw_.items));
                std.mem.swap(std.ArrayList(Cell), rw_, nr_);
                if (r == ' ' and rw_.items.len == hg) return; // no space at the start of a wrapped row
            }
            try rw_.append(ta, .{ .r = r, .st = cst });
            if (w == 2) try rw_.append(ta, .{ .r = 0, .st = cst });
        }
    };
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b == 0x1b) {
            if (i + 1 < s.len and s[i + 1] == '[') {
                var j = i + 2;
                while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
                if (j < s.len and s[j] == 'm') sgrApply(&st, s[i + 2 .. j], base);
                i = j + 1;
            } else i += 2;
            continue;
        }
        if (b == '\n') {
            try out.append(a, try a.dupe(Cell, row.items));
            row.clearRetainingCapacity();
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > s.len) break;
        const r = std.unicode.utf8Decode(s[i..][0..n]) catch {
            i += 1;
            continue;
        };
        i += n;
        if (r == '\t') {
            for (0..4) |_| try L.put(a, tmp_a, out, &row, &next_row, ' ', st, base, width, hang);
            continue;
        }
        if (r < 0x20 or r == 0x7f) continue;
        try L.put(a, tmp_a, out, &row, &next_row, r, st, base, width, hang);
    }
    try out.append(a, try a.dupe(Cell, row.items));
}

// ---- the buffer ---------------------------------------------------------------------

pub const Buf = struct {
    w: i32 = 0,
    h: i32 = 0,
    cells: std.ArrayList(Cell) = .empty,
    last_cursor: ?Cursor = null,
    has_flushed: bool = false,

    pub fn deinit(b: *Buf, gpa: Allocator) void {
        b.cells.deinit(gpa);
    }

    pub fn resize(b: *Buf, gpa: Allocator, w: i32, h: i32, fill_with: Cell) void {
        b.w = w;
        b.h = h;
        b.has_flushed = false;
        b.cells.resize(gpa, @intCast(@max(w * h, 0))) catch {
            b.w = 0;
            b.h = 0;
            b.cells.clearRetainingCapacity();
        };
        @memset(b.cells.items, fill_with);
    }

    pub fn clear(b: *Buf) void {
        @memset(b.cells.items, blank);
    }

    fn at(b: *Buf, x: i32, y: i32) *Cell {
        return &b.cells.items[@intCast(y * b.w + x)];
    }

    pub fn cell(b: *Buf, x: i32, y: i32) *Cell {
        return b.at(x, y);
    }

    /// Writes plain text at x, y in at most `width` columns, with an ellipsis
    /// when cut. Returns the column after the last one written.
    pub fn text(b: *Buf, x: i32, y: i32, s: []const u8, st: Style) i32 {
        return b.textW(x, y, s, st, std.math.maxInt(i32));
    }

    pub fn textW(b: *Buf, x: i32, y: i32, s: []const u8, st: Style, width: i32) i32 {
        if (y < 0 or y >= b.h) return x;
        const limit = if (width >= b.w - x) b.w else x + @max(width, 0);
        const fits = x + strWidth(s) <= limit;
        var cx = x;
        var it: Runes = .{ .s = s };
        while (it.next()) |r| {
            const rw = runeWidth(r);
            if (!fits and cx + rw > limit - 1) {
                if (cx < limit and cx >= 0) b.at(cx, y).* = .{ .r = 0x2026, .st = st };
                return cx + 1;
            }
            if (cx + rw > limit) break;
            if (cx >= 0) {
                b.at(cx, y).* = .{ .r = if (r == '\t') ' ' else r, .st = st };
                if (rw == 2) b.at(cx + 1, y).* = .{ .r = 0, .st = st };
            }
            cx += rw;
        }
        return cx;
    }

    /// Copies a laid-out row, never splitting a wide rune at the edge.
    pub fn row(b: *Buf, x: i32, y: i32, cells: []const Cell, width: i32) void {
        if (y < 0 or y >= b.h) return;
        for (cells, 0..) |cl, ii| {
            const i: i32 = @intCast(ii);
            if (i >= width or x + i >= b.w) break;
            if (cl.r != 0 and runeWidth(cl.r) == 2 and (i + 1 >= width or x + i + 1 >= b.w)) break;
            b.at(x + i, y).* = cl;
        }
    }

    pub fn fill(b: *Buf, x: i32, y: i32, w: i32, hh: i32, st: Style) void {
        var yy = @max(y, 0);
        while (yy < @min(y + hh, b.h)) : (yy += 1) {
            var xx = @max(x, 0);
            while (xx < @min(x + w, b.w)) : (xx += 1) b.at(xx, yy).* = .{ .r = ' ', .st = st };
        }
    }

    pub const BoxOptions = struct {
        title: []const u8 = "",
        title_st: Style = .{},
        foot: []const u8 = "",
    };

    /// A rounded, titled block that clears its interior.
    pub fn box(b: *Buf, x: i32, y: i32, w: i32, hh: i32, border_st: Style, o: BoxOptions) void {
        if (w < 2 or hh < 2) return;
        b.fill(x, y, w, hh, .{});
        const put = struct {
            fn f(buf: *Buf, px: i32, py: i32, r: u21, st: Style) void {
                if (px >= 0 and px < buf.w and py >= 0 and py < buf.h) buf.at(px, py).* = .{ .r = r, .st = st };
            }
        }.f;
        var xx = x + 1;
        while (xx < x + w - 1) : (xx += 1) {
            put(b, xx, y, '─', border_st);
            put(b, xx, y + hh - 1, '─', border_st);
        }
        var yy = y + 1;
        while (yy < y + hh - 1) : (yy += 1) {
            put(b, x, yy, '│', border_st);
            put(b, x + w - 1, yy, '│', border_st);
        }
        put(b, x, y, '╭', border_st);
        put(b, x + w - 1, y, '╮', border_st);
        put(b, x, y + hh - 1, '╰', border_st);
        put(b, x + w - 1, y + hh - 1, '╯', border_st);
        var buf: [512]u8 = undefined;
        if (o.title.len > 0) {
            const t = std.fmt.bufPrint(&buf, " {s} ", .{o.title}) catch o.title;
            _ = b.textW(x + 2, y, t, o.title_st, w - 4);
        }
        if (o.foot.len > 0) {
            const f = std.fmt.bufPrint(&buf, " {s} ", .{o.foot}) catch o.foot;
            _ = b.textW(@max(x + 2, x + w - 2 - strWidth(f)), y + hh - 1, f, .{ .fg = gray }, w - 4);
        }
    }
};

pub const Cursor = struct { x: i32, y: i32 };

fn cursorEql(a: ?Cursor, b: ?Cursor) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.?.x == b.?.x and a.?.y == b.?.y;
}

/// Writes the cells of `cur` that differ from `prev` (one span per row),
/// then copies `cur` into `prev`. Skips all output and `@memcpy` when nothing changed.
pub fn flush(cur: *const Buf, prev: *Buf, cursor: ?Cursor, w: *std.Io.Writer) void {
    const W: usize = @intCast(cur.w);
    const H: usize = @intCast(cur.h);
    var any_diff = false;
    var st: Style = .{ .fg = std.math.maxInt(u32) }; // forces the first SGR
    var y: usize = 0;
    while (y < H) : (y += 1) {
        const row = cur.cells.items[y * W ..][0..W];
        const old = prev.cells.items[y * W ..][0..W];
        var first: ?usize = null;
        var last: usize = 0;
        for (row, old, 0..) |a, b, x| {
            if (!a.eql(b)) {
                if (first == null) first = x;
                last = x;
            }
        }
        var f = first orelse continue;
        if (!any_diff) {
            any_diff = true;
            w.writeAll("\x1b[?2026h\x1b[?25l") catch {};
        }
        if (f > 0 and row[f].r == 0) f -= 1;
        w.print("\x1b[{d};{d}H", .{ y + 1, f + 1 }) catch {};
        for (row[f .. last + 1]) |cl| {
            if (cl.r == 0) continue;
            if (!cl.st.eql(st)) {
                writeSgr(w, cl.st);
                st = cl.st;
            }
            writeRune(w, cl.r);
        }
        @memcpy(old[f .. last + 1], row[f .. last + 1]);
    }
    if (!any_diff) {
        if (prev.has_flushed and cursorEql(prev.last_cursor, cursor)) return;
        prev.has_flushed = true;
        prev.last_cursor = cursor;
        if (cursor) |cp| {
            w.print("\x1b[{d};{d}H\x1b[?25h", .{ cp.y + 1, cp.x + 1 }) catch {};
        } else {
            w.writeAll("\x1b[?25l") catch {};
        }
        return;
    }
    prev.has_flushed = true;
    prev.last_cursor = cursor;
    w.writeAll("\x1b[0m") catch {};
    if (cursor) |cp| w.print("\x1b[{d};{d}H\x1b[?25h", .{ cp.y + 1, cp.x + 1 }) catch {};
    w.writeAll("\x1b[?2026l") catch {};
}

// ---- tests --------------------------------------------------------------------------

fn rowText(buf: []u8, r: []const Cell) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (r) |cl| if (cl.r != 0) writeRune(&w, cl.r);
    return w.buffered();
}

test layoutAnsi {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList([]Cell) = .empty;
    try layoutAnsi(a, &rows, "\x1b[1mhello\x1b[0m world, wrapping nicely at spaces", 20, 2, .{});
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("hello world,", rowText(&buf, rows.items[0]));
    try std.testing.expect(rows.items[0][0].st.attrs.bold);
    try std.testing.expect(!rows.items[0][6].st.attrs.bold);
    try std.testing.expectEqualStrings("  wrapping nicely at", rowText(&buf, rows.items[1]));
    rows.clearRetainingCapacity();
    try layoutAnsi(a, &rows, "日本", 3, 0, .{});
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
}

test "box and text clipping" {
    const gpa = std.testing.allocator;
    var b: Buf = .{};
    defer b.deinit(gpa);
    b.resize(gpa, 10, 3, blank);
    try std.testing.expectEqual(@as(i32, 6), b.textW(0, 0, "abcdefgh", .{}, 6));
    try std.testing.expectEqual(@as(u21, 0x2026), b.cell(5, 0).r);
    b.box(0, 0, 10, 3, .{}, .{ .title = "t" });
    try std.testing.expectEqual(@as(u21, 0x256d), b.cell(0, 0).r);
}
