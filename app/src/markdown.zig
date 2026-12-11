//! GFM-flavored markdown for the conversation, built on nanoui's inline
//! parser (`ui.markdown.parse`) with the pieces the web client renders via
//! `marked` that nanoui leaves literal:
//!
//! - task lists: `- [x]` / `- [ ]` become native `✅` / `⬜` emoji, drawn in
//!   full color (`emoji.zig`) rather than nanoui's alpha-only atlas;
//! - status emoji (`✅`, `❌`, `⬜`, `☑️`) anywhere in prose render in color;
//! - links `[text](url)` render as underlined accent text;
//! - strikethrough `~~text~~` uses `Span.strike`.
//!
//! Fenced code blocks and inline code spans are left untouched.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Allocator = std.mem.Allocator;
const emoji = @import("emoji.zig");

pub const Style = struct {
    primary: ui.Color,
    muted: ui.Color,
    heading: ui.Color,
};

pub fn view(c: *ui.Context, src: []const u8, text_style: ui.TextStyle, st: Style) void {
    const a = c.alloc();
    const rendered = render(a, src, st) catch {
        ui.markdown.view(c, src, text_style, .{});
        return;
    };
    if (!hasStatusEmoji(rendered.text, rendered.spans)) {
        ui.richText(c, rendered.text, rendered.spans, text_style);
        return;
    }

    // Lines with status emoji are split into text runs and color emoji
    // images so the real ✅ / ❌ / ⬜ show up (the text atlas is alpha-only).
    var lines = std.mem.splitScalar(u8, rendered.text, '\n');
    var plain: std.ArrayList(u8) = .empty;
    var plain_spans: std.ArrayList(ui.Span) = .empty;
    var plain_base: usize = 0;
    var line_start: usize = 0;

    const flushPlain = struct {
        fn run(ctx: *ui.Context, buf: *std.ArrayList(u8), sps: *std.ArrayList(ui.Span), style: ui.TextStyle) void {
            if (buf.items.len == 0) return;
            ui.richText(ctx, buf.items, sps.items, style);
            buf.clearRetainingCapacity();
            sps.clearRetainingCapacity();
        }
    }.run;

    const col = ui.div(c).column().wFull().gap(2);
    defer col.end();
    while (lines.next()) |line| {
        const nl = if (lines.index) |idx| idx else rendered.text.len;
        const line_end = @min(nl, rendered.text.len);
        const is_fenced = isMonoLine(rendered.spans, line_start, line_end);
        if (!is_fenced and lineHasEmoji(line, rendered.spans, line_start)) {
            flushPlain(c, &plain, &plain_spans, text_style);
            emojiLine(c, line, rendered.spans, line_start, text_style);
        } else {
            if (plain.items.len > 0) plain.append(a, '\n') catch {};
            if (plain.items.len == 0) plain_base = line_start;
            for (line) |ch| plain.append(a, ch) catch {};
            for (rendered.spans) |sp| {
                if (sp.end > line_start and sp.start < line_end) {
                    const s0 = @max(sp.start, line_start) - line_start + plain_base + (plain.items.len - line.len);
                    const s1 = @min(sp.end, line_end) - line_start + plain_base + (plain.items.len - line.len);
                    var copy = sp;
                    copy.start = @intCast(s0);
                    copy.end = @intCast(s1);
                    plain_spans.append(a, copy) catch {};
                }
            }
        }
        line_start = line_end + 1;
    }
    flushPlain(c, &plain, &plain_spans, text_style);
}

/// Draws one line that contains status emoji as inline runs + images.
fn emojiLine(c: *ui.Context, line: []const u8, spans: []const ui.Span, line_start: usize, style: ui.TextStyle) void {
    const row = ui.div(c).row().wFull().itemsCenter().gap(3);
    defer row.end();
    var seg_start: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const cp_len = utf8Len(line[i]);
        const cp = std.unicode.utf8Decode(line[i .. i + cp_len]) catch 0;
        const kind = emoji.kindOf(cp);
        if (kind == null or isMonoAt(spans, line_start + i)) {
            i += cp_len;
            continue;
        }
        var em_end = i + cp_len;
        // Consume a trailing variation selector-16 (U+FE0F) or keycap.
        if (em_end + 3 <= line.len and std.mem.eql(u8, line[em_end .. em_end + 3], "\xef\xb8\x8f")) em_end += 3;
        if (i > seg_start) {
            drawSegment(c, line[seg_start..i], spans, line_start + seg_start, style, false);
        }
        emoji.draw(c, kind.?, style.size * 1.05);
        seg_start = em_end;
        i = em_end;
    }
    if (seg_start < line.len) {
        drawSegment(c, line[seg_start..], spans, line_start + seg_start, style, true);
    } else {
        // Trailing emoji: let a zero-width grow box absorb any extra width.
        _ = ui.div(c).h(1).grow().end();
    }
}

/// Draws a text slice of a line, shifting its spans to slice-local offsets.
fn drawSegment(c: *ui.Context, seg: []const u8, spans: []const ui.Span, abs_start: usize, style: ui.TextStyle, last: bool) void {
    const a = c.alloc();
    var local: std.ArrayList(ui.Span) = .empty;
    for (spans) |sp| {
        if (sp.end > abs_start and sp.start < abs_start + seg.len) {
            var copy = sp;
            copy.start = @intCast(@max(sp.start, abs_start) - abs_start);
            copy.end = @intCast(@min(sp.end, abs_start + seg.len) - abs_start);
            local.append(a, copy) catch {};
        }
    }
    if (last) {
        const box = ui.div(c).row().grow().minW(0);
        defer box.end();
        var st = style;
        st.wrap = true;
        ui.richText(c, seg, local.items, st);
    } else {
        // A non-final run must hug its text (`.fill` would push the emoji
        // to the far right edge of the row).
        var st = style;
        st.wrap = false;
        ui.richText(c, seg, local.items, st);
    }
}

fn utf8Len(b: u8) usize {
    return @min(@as(usize, std.unicode.utf8ByteSequenceLength(b) catch 1), 4);
}

fn hasStatusEmoji(text: []const u8, spans: []const ui.Span) bool {
    var i: usize = 0;
    while (i < text.len) {
        const n = utf8Len(text[i]);
        if (n == 3) {
            const cp = std.unicode.utf8Decode(text[i .. i + 3]) catch 0;
            if (emoji.kindOf(cp) != null and !isMonoAt(spans, i)) return true;
        }
        i += n;
    }
    return false;
}

fn lineHasEmoji(line: []const u8, spans: []const ui.Span, line_start: usize) bool {
    var i: usize = 0;
    while (i < line.len) {
        const n = utf8Len(line[i]);
        if (n == 3) {
            const cp = std.unicode.utf8Decode(line[i .. i + 3]) catch 0;
            if (emoji.kindOf(cp) != null and !isMonoAt(spans, line_start + i)) return true;
        }
        i += n;
    }
    return false;
}

const Edit = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
    color: ?ui.Color = null,
    underline: bool = false,
    strike: bool = false,
};

pub const Rendered = struct {
    text: []const u8,
    spans: []const ui.Span,
};

pub fn render(a: Allocator, src: []const u8, st: Style) !Rendered {
    // 1. Parse inline markdown first so every span offset refers to the
    //    final text (bold/italic/code/escape markers already removed).
    const base = try ui.markdown.parse(a, src, .{
        .code_background = ui.Color.hex(0x000000).alpha(0.04),
        .heading_weight = .bold,
    });
    if (base.text.len == 0) return .{ .text = base.text, .spans = &.{} };

    var edits: std.ArrayList(Edit) = .empty;
    var fenced = false;
    var line_start: usize = 0;
    while (line_start <= base.text.len) {
        const nl = std.mem.indexOfScalarPos(u8, base.text, line_start, '\n') orelse base.text.len;
        const line = base.text[line_start..nl];
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            fenced = !fenced;
        } else if (!fenced and !isMonoLine(base.spans, line_start, nl)) {
            const indent = line.len - trimmed.len;
            // "• [x] " → "• ✅ " (`[x]` and `✅` are both 3 UTF-8 bytes, so
            // every later span keeps its exact offset).
            if (trimmed.len >= 8 and std.mem.startsWith(u8, trimmed, "• [") and trimmed[6] == ']' and trimmed[7] == ' ') {
                const mark = trimmed[5];
                if (mark == ' ' or mark == 'x' or mark == 'X') {
                    const at = line_start + indent + 4;
                    try edits.append(a, .{
                        .start = at,
                        .end = at + 3,
                        .replacement = if (mark == ' ') "⬜" else "✅",
                    });
                }
            }
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                if (line[i] == '`') {
                    if (std.mem.indexOfScalarPos(u8, line, i + 1, '`')) |close| {
                        i = close;
                        continue;
                    }
                }
                if (line[i] == '[') {
                    if (std.mem.indexOfScalarPos(u8, line, i + 1, ']')) |close| {
                        if (close + 1 < line.len and line[close + 1] == '(') {
                            if (std.mem.indexOfScalarPos(u8, line, close + 2, ')')) |end| {
                                const label = line[i + 1 .. close];
                                if (label.len > 0 and end > close + 2) {
                                    try edits.append(a, .{
                                        .start = line_start + i,
                                        .end = line_start + end + 1,
                                        .replacement = label,
                                        .color = st.primary,
                                        .underline = true,
                                    });
                                    i = end;
                                    continue;
                                }
                            }
                        }
                    }
                }
                if (i + 1 < line.len and line[i] == '~' and line[i + 1] == '~') {
                    if (std.mem.indexOfPos(u8, line, i + 2, "~~")) |close| {
                        if (close > i + 2) {
                            try edits.append(a, .{
                                .start = line_start + i,
                                .end = line_start + close + 2,
                                .replacement = line[i + 2 .. close],
                                .strike = true,
                            });
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }
        }
        if (nl == base.text.len) break;
        line_start = nl + 1;
    }
    if (edits.items.len == 0) return .{ .text = base.text, .spans = base.spans };

    // 2. Apply edits left to right, shifting existing spans past removed bytes.
    var out: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(ui.Span) = .empty;
    var cursor: usize = 0;
    var shift: isize = 0;
    var bi: usize = 0;
    for (edits.items) |e| {
        if (e.start < cursor) continue;
        try out.appendSlice(a, base.text[cursor..e.start]);
        const rep_at = out.items.len;
        try out.appendSlice(a, e.replacement);
        if (e.color != null or e.underline or e.strike) {
            try spans.append(a, .{
                .start = @intCast(rep_at),
                .end = @intCast(out.items.len),
                .color = e.color,
                .underline = e.underline,
                .strike = e.strike,
            });
        }
        while (bi < base.spans.len and base.spans[bi].end <= e.start) : (bi += 1) {
            var s = base.spans[bi];
            s.start = @intCast(@as(isize, @intCast(s.start)) + shift);
            s.end = @intCast(@as(isize, @intCast(s.end)) + shift);
            try spans.append(a, s);
        }
        shift += @as(isize, @intCast(e.replacement.len)) - @as(isize, @intCast(e.end - e.start));
        cursor = e.end;
    }
    try out.appendSlice(a, base.text[cursor..]);
    while (bi < base.spans.len) : (bi += 1) {
        var s = base.spans[bi];
        s.start = @intCast(@as(isize, @intCast(s.start)) + shift);
        s.end = @intCast(@as(isize, @intCast(s.end)) + shift);
        try spans.append(a, s);
    }
    std.mem.sort(ui.Span, spans.items, {}, struct {
        fn less(_: void, x: ui.Span, y: ui.Span) bool {
            return x.start < y.start;
        }
    }.less);
    return .{ .text = out.items, .spans = spans.items };
}

/// Whether a line was parsed as fenced code (monospaced).
fn isMonoLine(spans: []const ui.Span, start: usize, end: usize) bool {
    for (spans) |s| {
        if (s.mono and s.start <= start and s.end >= end and end > start) return true;
    }
    return false;
}

/// Whether a byte offset falls inside an inline-code span.
fn isMonoAt(spans: []const ui.Span, at: usize) bool {
    for (spans) |s| {
        if (s.mono and s.start <= at and at < s.end) return true;
    }
    return false;
}

test "task lists render native emoji instead of [x]" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const st = Style{
        .primary = ui.Color.hex(0x0066e0),
        .muted = ui.Color.hex(0x9ca3af),
        .heading = ui.Color.hex(0x111827),
    };
    const r = try render(arena.allocator(),
        \\**Bold** lead
        \\- [x] done
        \\- [ ] todo
        \\- [X] also done
        \\```
        \\- [x] code stays literal
        \\```
    , st);
    try std.testing.expectEqualStrings("Bold lead\n• ✅ done\n• ⬜ todo\n• ✅ also done\n- [x] code stays literal", r.text);
    // `[x]` → `✅` and `[ ]` → `⬜` are length-neutral (3 bytes each), so
    // bold spans after them still point at the right bytes (the second
    // span is the fenced code line).
    try std.testing.expect(r.spans.len >= 1);
    try std.testing.expectEqualStrings("Bold", r.text[r.spans[0].start..r.spans[0].end]);
}

test "status emoji after inline code stay native emoji" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const st = Style{ .primary = ui.Color.hex(0x0066e0), .muted = ui.Color.hex(0x9ca3af), .heading = ui.Color.hex(0x111827) };
    const r = try render(arena.allocator(), "- `zig build` ✅\n- `zig build test` ☑️\n- `zig fmt --check` ❌\n- `echo ✅` stays", st);
    try std.testing.expectEqualStrings("• zig build ✅\n• zig build test ☑️\n• zig fmt --check ❌\n• echo ✅ stays", r.text);
}

test "links and strikethrough become styled spans without shifting neighbors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const st = Style{ .primary = ui.Color.hex(0x0066e0), .muted = ui.Color.hex(0x9ca3af), .heading = ui.Color.hex(0x111827) };
    const r = try render(arena.allocator(), "**hi** [docs](https://example.com) and ~~old~~ **end**", st);
    try std.testing.expectEqualStrings("hi docs and old end", r.text);
    var link = false;
    var strike = false;
    var bold_end = false;
    for (r.spans) |sp| {
        if (sp.underline) link = true;
        if (sp.strike) strike = true;
        if (sp.weight != null and std.mem.eql(u8, r.text[sp.start..sp.end], "end")) bold_end = true;
    }
    try std.testing.expect(link and strike and bold_end);
}
