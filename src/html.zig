//! HTML to Markdown-ish text for the web_fetch tool.
//!
//! A single forgiving pass over the bytes: no DOM is built. Tags are
//! recognized as they come, invisible content (scripts, styles, embedded
//! media, form controls, the head) is skipped, and a small emitter turns
//! the remaining structure into Markdown: headings, paragraphs, quotes,
//! nested lists, fenced code, tables, links and images. Unclosed tags,
//! unquoted attributes, uppercase names and stray `<` in text are all
//! tolerated; malformed input only ever degrades the output.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Page URL that relative `href`/`src` values are resolved against.
    base_url: []const u8 = "",
};

pub const Doc = struct {
    /// Text of the first `<title>`, whitespace-collapsed ("" when absent).
    title: []const u8,
    text: []const u8,

    pub fn deinit(self: Doc, a: Allocator) void {
        a.free(self.title);
        a.free(self.text);
    }
};

/// Converts `html` to Markdown. The caller owns both strings (`Doc.deinit`).
pub fn toMarkdown(a: Allocator, html: []const u8, opts: Options) !Doc {
    var c: Converter = .{ .a = a, .src = html, .base = opts.base_url };
    defer c.deinit();
    try c.run();
    const trimmed = std.mem.trim(u8, c.out.items, " \t\r\n");
    if (trimmed.len > 0 and trimmed.ptr != c.out.items.ptr) {
        std.mem.copyForwards(u8, c.out.items[0..trimmed.len], trimmed);
    }
    c.out.shrinkRetainingCapacity(trimmed.len);
    const text = try c.out.toOwnedSlice(a);
    errdefer a.free(text);
    const title = if (c.title) |t| try a.dupe(u8, t) else try a.dupe(u8, "");
    return .{ .title = title, .text = text };
}

/// `s` with character references decoded to UTF-8; unknown ones are kept
/// verbatim. The caller owns the result.
pub fn decodeEntities(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try decodeInto(a, &out, s);
    return out.toOwnedSlice(a);
}

/// Whether a response body (of unknown or untrusted content type) is an
/// HTML document rather than plain text, JSON or XML.
pub fn looksLikeHtml(body: []const u8) bool {
    var s = body;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    s = std.mem.trimStart(u8, s, " \t\r\n");
    if (s.len == 0 or s[0] != '<') return false;
    const head = s[0..@min(s.len, 2048)];
    if (std.ascii.startsWithIgnoreCase(head, "<!doctype html")) return true;
    const xml = std.mem.startsWith(u8, head, "<?xml");
    const markers: []const []const u8 = if (xml) &.{"html"} else &.{ "html", "head", "body", "title", "meta", "div", "p", "a", "span", "script", "link", "h1", "h2", "table", "ul" };
    for (markers) |m| if (hasTag(head, m)) return true;
    return false;
}

fn hasTag(s: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, s, from, '<')) |i| {
        from = i + 1;
        const rest = s[i + 1 ..];
        if (rest.len > name.len and std.ascii.startsWithIgnoreCase(rest, name)) {
            const after = rest[name.len];
            if (after == '>' or after == '/' or std.ascii.isWhitespace(after)) return true;
        }
    }
    return false;
}

// ---- tags -------------------------------------------------------------------

const Tag = enum {
    a,
    img,
    br,
    hr,
    p,
    div,
    section,
    article,
    header,
    footer,
    main,
    nav,
    aside,
    blockquote,
    figure,
    figcaption,
    address,
    details,
    summary,
    dl,
    dt,
    dd,
    fieldset,
    legend,
    center,
    hgroup,
    caption,
    form,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    ul,
    ol,
    menu,
    li,
    pre,
    code,
    kbd,
    samp,
    tt,
    strong,
    b,
    em,
    i,
    del,
    s,
    strike,
    table,
    tr,
    td,
    th,
    html,
    head,
    body,
    title,
    meta,
    link,
    base,
    // Raw text: contents skipped up to the matching end tag.
    script,
    style,
    textarea,
    iframe,
    noscript,
    xmp,
    noembed,
    noframes,
    // Skipped with their whole subtree.
    template,
    svg,
    math,
    button,
    select,
    datalist,
    canvas,
    audio,
    video,
    object,
};

const tag_map = std.StaticStringMap(Tag).initComptime(blk: {
    const all = std.meta.tags(Tag);
    var kvs: [all.len]struct { []const u8, Tag } = undefined;
    for (all, &kvs) |t, *kv| kv.* = .{ @tagName(t), t };
    break :blk kvs;
});

fn isRawText(t: Tag) bool {
    return switch (t) {
        .script, .style, .textarea, .iframe, .noscript, .xmp, .noembed, .noframes => true,
        else => false,
    };
}

fn isSkippedSubtree(t: Tag) bool {
    return switch (t) {
        .template, .svg, .math, .button, .select, .datalist, .canvas, .audio, .video, .object => true,
        else => false,
    };
}

/// Tags that may appear in `<head>` without implicitly starting the body.
fn isHeadContent(t: Tag) bool {
    return switch (t) {
        .html, .head, .title, .meta, .link, .base, .style, .script, .noscript, .template => true,
        else => false,
    };
}

fn blockKind(t: Tag) ?Break {
    return switch (t) {
        .p, .section, .article, .header, .footer, .main, .nav, .aside, .figure, .address, .details, .fieldset, .center, .hgroup, .form, .caption => .para,
        .div, .figcaption, .summary, .dl, .dt, .dd, .legend => .line,
        else => null,
    };
}

fn inlineMarker(t: Tag) ?[]const u8 {
    return switch (t) {
        .strong, .b => "**",
        .em, .i => "_",
        .code, .kbd, .samp, .tt => "`",
        .del, .s, .strike => "~~",
        else => null,
    };
}

const heading_prefix = [_][]const u8{ "# ", "## ", "### ", "#### ", "##### ", "###### " };

const Attrs = struct {
    href: ?[]const u8 = null,
    src: ?[]const u8 = null,
    data_src: ?[]const u8 = null,
    alt: ?[]const u8 = null,
    class: ?[]const u8 = null,
    start: ?[]const u8 = null,

    fn set(self: *Attrs, name: []const u8, value: []const u8) void {
        const slot: *?[]const u8 = if (std.ascii.eqlIgnoreCase(name, "href"))
            &self.href
        else if (std.ascii.eqlIgnoreCase(name, "src"))
            &self.src
        else if (std.ascii.eqlIgnoreCase(name, "data-src"))
            &self.data_src
        else if (std.ascii.eqlIgnoreCase(name, "alt"))
            &self.alt
        else if (std.ascii.eqlIgnoreCase(name, "class"))
            &self.class
        else if (std.ascii.eqlIgnoreCase(name, "start"))
            &self.start
        else
            return;
        // Like browsers, the first occurrence of a duplicate attribute wins.
        if (slot.* == null) slot.* = value;
    }
};

/// The language of a code block from `class="language-x"` (or `lang-x`).
fn languageFromClass(class: ?[]const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, class orelse return "", " \t\r\n");
    while (it.next()) |tok| {
        for ([_][]const u8{ "language-", "lang-" }) |p| {
            if (std.mem.startsWith(u8, tok, p) and tok.len > p.len) return tok[p.len..];
        }
    }
    return "";
}

// ---- converter ----------------------------------------------------------------

const Break = enum(u8) { none, line, para };

const List = struct {
    ordered: bool,
    counter: usize,
    /// Column where this list's markers start.
    indent: usize,
    /// Content column of the open item, if any.
    item_col: ?usize = null,
};

const Marker = struct {
    indent: usize,
    buf: [24]u8 = undefined,
    len: usize = 0,

    fn text(m: *const Marker) []const u8 {
        return m.buf[0..m.len];
    }
};

const Converter = struct {
    a: Allocator,
    src: []const u8,
    base: []const u8,

    out: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    title: ?[]u8 = null,

    pending_break: Break = .none,
    /// Shallowest quote depth seen while the break was pending: the depth
    /// a blank line between the two blocks belongs to.
    break_quote: usize = 0,
    /// The pending break came from `<br>` (a second one makes a paragraph).
    break_from_br: bool = false,
    pending_space: bool = false,
    /// Inline markers opened but not yet written: they are emitted with the
    /// next visible content, so empty elements leave no trace.
    opens: std.ArrayList([]const u8) = .empty,
    /// List item marker waiting for the item's first content.
    marker: ?Marker = null,
    lists: std.ArrayList(List) = .empty,
    quote_depth: usize = 0,
    heading: bool = false,
    /// Open counts of the inline markers ("**", "_", "`", "~~").
    inline_depth: [4]usize = @splat(0),
    link: ?[]u8 = null,

    pre_depth: usize = 0,
    pre_buf: std.ArrayList(u8) = .empty,
    pre_lang: []const u8 = "",

    table_depth: usize = 0,
    row_open: bool = false,
    cells: usize = 0,
    rows: usize = 0,
    in_cell: bool = false,

    skip: ?struct { tag: Tag, depth: usize } = null,
    in_head: bool = false,

    fn deinit(c: *Converter) void {
        c.out.deinit(c.a);
        c.scratch.deinit(c.a);
        c.opens.deinit(c.a);
        c.lists.deinit(c.a);
        c.pre_buf.deinit(c.a);
        if (c.title) |t| c.a.free(t);
        if (c.link) |l| c.a.free(l);
    }

    fn run(c: *Converter) !void {
        const src = c.src;
        var i: usize = 0;
        while (i < src.len) {
            const lt = std.mem.findScalarPos(u8, src, i, '<') orelse src.len;
            if (lt > i) try c.text(src[i..lt]);
            if (lt >= src.len) break;
            i = try c.markup(lt);
        }
        if (c.pre_depth > 0) {
            c.pre_depth = 0;
            try c.flushPre();
        }
        try c.closeLink();
        try c.endRow();
    }

    /// Handles the construct starting at `src[lt] == '<'`; returns the index after it.
    fn markup(c: *Converter, lt: usize) !usize {
        const src = c.src;
        const rest = src[lt..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            if (std.mem.startsWith(u8, rest[4..], ">")) return lt + 5;
            if (std.mem.startsWith(u8, rest[4..], "->")) return lt + 6;
            return if (std.mem.findPos(u8, src, lt + 4, "-->")) |e| e + 3 else src.len;
        }
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            return if (std.mem.findPos(u8, src, lt + 9, "]]>")) |e| e + 3 else src.len;
        }
        if (rest.len >= 2 and (rest[1] == '!' or rest[1] == '?')) {
            return if (std.mem.findScalarPos(u8, src, lt + 2, '>')) |e| e + 1 else src.len;
        }
        if (rest.len >= 3 and rest[1] == '/' and std.ascii.isAlphabetic(rest[2])) {
            const name_end = scanName(src, lt + 2);
            const close = std.mem.findScalarPos(u8, src, name_end, '>') orelse return src.len;
            try c.endTag(lookup(src[lt + 2 .. name_end]));
            return close + 1;
        }
        if (rest.len >= 2 and std.ascii.isAlphabetic(rest[1])) {
            const name_end = scanName(src, lt + 1);
            var attrs: Attrs = .{};
            var self_closing = false;
            const after = parseAttrs(src, name_end, &attrs, &self_closing) orelse return src.len;
            return c.startTag(lookup(src[lt + 1 .. name_end]), attrs, self_closing, after);
        }
        // A lone '<' is text.
        try c.text("<");
        return lt + 1;
    }

    fn startTag(c: *Converter, tag: ?Tag, attrs: Attrs, self_closing: bool, after: usize) !usize {
        if (c.skip) |*s| {
            const t = tag orelse return after;
            if (isRawText(t)) return c.skipRaw(t, after).end;
            if (t == s.tag and !self_closing) s.depth += 1;
            return after;
        }
        const t = tag orelse {
            c.in_head = false;
            return after;
        };
        if (isRawText(t)) return c.skipRaw(t, after).end;
        if (t == .title) {
            const r = c.skipRaw(.title, after);
            if (c.title == null) {
                const decoded = try decodeEntities(c.a, r.body);
                defer c.a.free(decoded);
                c.title = try collapse(c.a, decoded);
            }
            return r.end;
        }
        if (isSkippedSubtree(t)) {
            if (!self_closing) c.skip = .{ .tag = t, .depth = 1 };
            return after;
        }
        switch (t) {
            .head => c.in_head = true,
            .body => c.in_head = false,
            else => if (!isHeadContent(t)) {
                c.in_head = false;
            },
        }

        if (c.pre_depth > 0) {
            switch (t) {
                .pre => c.pre_depth += 1,
                .br => try c.pre_buf.append(c.a, '\n'),
                .code => if (c.pre_lang.len == 0) {
                    c.pre_lang = languageFromClass(attrs.class);
                },
                else => {},
            }
            return after;
        }

        if (blockKind(t)) |k| {
            c.requestBreak(k);
            return after;
        }
        if (inlineMarker(t)) |m| {
            c.inline_depth[markerIndex(m)] += 1;
            try c.opens.append(c.a, m);
            return after;
        }
        // Structure that cannot live in a heading ends an unclosed one.
        switch (t) {
            .h1, .h2, .h3, .h4, .h5, .h6, .ul, .ol, .menu, .li, .table, .pre, .blockquote, .hr => c.endHeading(),
            else => {},
        }
        switch (t) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                c.requestBreak(.para);
                c.heading = true;
                try c.opens.append(c.a, heading_prefix[@backingInt(t) - @backingInt(Tag.h1)]);
            },
            .blockquote => {
                c.requestBreak(.para);
                c.quote_depth += 1;
            },
            .br => c.lineBreak(),
            .hr => {
                c.requestBreak(.para);
                try c.beginContent();
                try c.out.appendSlice(c.a, "---");
                c.requestBreak(.para);
            },
            .ul, .ol, .menu => {
                c.requestBreak(if (c.lists.items.len == 0) .para else .line);
                const first = std.fmt.parseInt(usize, std.mem.trim(u8, attrs.start orelse "", " "), 10) catch 1;
                try c.lists.append(c.a, .{ .ordered = t == .ol, .counter = first, .indent = c.currentIndent() });
            },
            .li => c.startItem(),
            .pre => {
                c.requestBreak(.para);
                c.pre_depth = 1;
                c.pre_buf.clearRetainingCapacity();
                c.pre_lang = languageFromClass(attrs.class);
            },
            .a => {
                try c.closeLink();
                const raw = attrs.href orelse return after;
                const href = try decodeEntities(c.a, raw);
                defer c.a.free(href);
                const h = std.mem.trim(u8, href, " \t\r\n");
                if (h.len == 0 or std.mem.eql(u8, h, "#") or std.ascii.startsWithIgnoreCase(h, "javascript:")) return after;
                c.link = try resolveUrl(c.a, c.base, h);
                try c.opens.append(c.a, "[");
            },
            .img => try c.image(attrs),
            .table => {
                c.table_depth += 1;
                if (c.table_depth == 1) {
                    c.requestBreak(.para);
                    c.rows = 0;
                    c.row_open = false;
                    c.cells = 0;
                } else c.pending_space = true;
            },
            .tr => if (c.table_depth == 1) {
                try c.endRow();
                c.requestBreak(.line);
                c.row_open = true;
                c.cells = 0;
            } else {
                c.pending_space = true;
            },
            .td, .th => if (c.table_depth == 1) {
                try c.endCell();
                if (!c.row_open) {
                    c.requestBreak(.line);
                    c.row_open = true;
                    c.cells = 0;
                }
                if (c.cells == 0) {
                    try c.beginContent();
                    try c.out.append(c.a, '|');
                }
                c.cells += 1;
                c.in_cell = true;
                c.pending_space = true;
            } else {
                c.pending_space = true;
            },
            else => {},
        }
        return after;
    }

    fn endTag(c: *Converter, tag: ?Tag) !void {
        if (c.skip) |*s| {
            if (tag == s.tag) {
                s.depth -= 1;
                if (s.depth == 0) c.skip = null;
            }
            return;
        }
        const t = tag orelse return;
        if (t == .head) c.in_head = false;
        if (c.pre_depth > 0) {
            if (t == .pre) {
                c.pre_depth -= 1;
                if (c.pre_depth == 0) try c.flushPre();
            }
            return;
        }
        if (blockKind(t)) |k| {
            c.requestBreak(k);
            return;
        }
        if (inlineMarker(t)) |m| {
            try c.closeInline(m);
            return;
        }
        switch (t) {
            .h1, .h2, .h3, .h4, .h5, .h6 => c.endHeading(),
            .blockquote => if (c.quote_depth > 0) {
                c.requestBreak(.para);
                c.quote_depth -= 1;
            },
            .ul, .ol, .menu => if (c.lists.pop() != null) {
                c.marker = null;
                c.requestBreak(if (c.lists.items.len == 0) .para else .line);
            },
            .li => {
                c.requestBreak(.line);
                c.marker = null;
                if (c.lists.items.len > 0) c.lists.items[c.lists.items.len - 1].item_col = null;
            },
            .a => try c.closeLink(),
            .td, .th => if (c.table_depth == 1) try c.endCell(),
            .tr => if (c.table_depth == 1) {
                try c.endCell();
                try c.endRow();
            },
            .table => if (c.table_depth > 0) {
                if (c.table_depth == 1) {
                    try c.endCell();
                    try c.endRow();
                    c.requestBreak(.para);
                }
                c.table_depth -= 1;
            },
            else => {},
        }
    }

    /// Skips the body of a raw-text element; returns it and the index after its end tag.
    fn skipRaw(c: *Converter, t: Tag, from: usize) struct { body: []const u8, end: usize } {
        var buf: [16]u8 = undefined;
        const needle = std.fmt.bufPrint(&buf, "</{s}", .{@tagName(t)}) catch unreachable;
        var pos = from;
        while (std.ascii.findIgnoreCasePos(c.src, pos, needle)) |e| {
            const after_name = e + needle.len;
            if (after_name < c.src.len and isNameChar(c.src[after_name])) {
                pos = after_name;
                continue;
            }
            const close = std.mem.findScalarPos(u8, c.src, after_name, '>') orelse c.src.len;
            return .{ .body = c.src[from..e], .end = @min(close + 1, c.src.len) };
        }
        return .{ .body = c.src[from..], .end = c.src.len };
    }

    fn text(c: *Converter, raw: []const u8) !void {
        if (c.skip != null) return;
        const s: []const u8 = if (std.mem.findScalar(u8, raw, '&') == null) raw else blk: {
            c.scratch.clearRetainingCapacity();
            try decodeInto(c.a, &c.scratch, raw);
            break :blk c.scratch.items;
        };
        if (c.pre_depth > 0) return c.pre_buf.appendSlice(c.a, s);
        if (c.in_head) {
            if (isBlank(s)) return;
            c.in_head = false;
        }
        var i: usize = 0;
        while (i < s.len) {
            const w = spaceLen(s, i);
            if (w > 0) {
                c.pending_space = true;
                i += w;
                continue;
            }
            var j = i;
            while (j < s.len and spaceLen(s, j) == 0) j += 1;
            try c.word(s[i..j]);
            i = j;
        }
    }

    fn word(c: *Converter, w: []const u8) !void {
        try c.beginContent();
        if (!c.in_cell) return c.out.appendSlice(c.a, w);
        for (w) |ch| {
            if (ch == '|') try c.out.append(c.a, '\\');
            try c.out.append(c.a, ch);
        }
    }

    fn image(c: *Converter, attrs: Attrs) !void {
        const alt_raw = attrs.alt orelse return;
        const decoded = try decodeEntities(c.a, alt_raw);
        defer c.a.free(decoded);
        const alt = try collapse(c.a, decoded);
        defer c.a.free(alt);
        if (alt.len == 0) return;
        const src_raw = attrs.src orelse attrs.data_src orelse "";
        const src_dec = try decodeEntities(c.a, src_raw);
        defer c.a.free(src_dec);
        const src = std.mem.trim(u8, src_dec, " \t\r\n");
        try c.beginContent();
        if (src.len == 0) return c.out.appendSlice(c.a, alt);
        const url = try resolveUrl(c.a, c.base, src);
        defer c.a.free(url);
        try c.out.print(c.a, "![{s}]({s})", .{ alt, url });
    }

    fn startItem(c: *Converter) void {
        c.requestBreak(.line);
        var m: Marker = .{ .indent = c.currentIndent() };
        if (c.lists.items.len > 0) {
            const l = &c.lists.items[c.lists.items.len - 1];
            m.indent = l.indent;
            if (l.ordered) {
                m.len = if (std.fmt.bufPrint(&m.buf, "{d}. ", .{l.counter})) |t| t.len else |_| 0;
                l.counter += 1;
            } else {
                @memcpy(m.buf[0..2], "- ");
                m.len = 2;
            }
            l.item_col = l.indent + m.len;
        } else {
            @memcpy(m.buf[0..2], "- ");
            m.len = 2;
        }
        c.marker = m;
    }

    fn currentIndent(c: *const Converter) usize {
        const l = c.lists.getLastOrNull() orelse return 0;
        return l.item_col orelse l.indent;
    }

    fn lineBreak(c: *Converter) void {
        if (c.in_cell or c.heading) {
            c.pending_space = true;
            return;
        }
        if (c.pending_break == .line and c.break_from_br) {
            c.pending_break = .para;
        } else if (c.pending_break == .none and c.out.items.len > 0 and !c.atLineStart()) {
            c.pending_break = .line;
        }
        c.break_from_br = true;
    }

    fn requestBreak(c: *Converter, kind: Break) void {
        if (c.in_cell or c.heading) {
            c.pending_space = true;
            return;
        }
        // Blocks inside a list item keep the list tight.
        const in_item = if (c.lists.getLastOrNull()) |l| l.item_col != null else false;
        const k: Break = if (kind == .para and (c.marker != null or in_item)) .line else kind;
        if (c.pending_break == .none) c.break_quote = c.quote_depth else c.break_quote = @min(c.break_quote, c.quote_depth);
        if (@backingInt(k) > @backingInt(c.pending_break)) c.pending_break = k;
        c.break_from_br = false;
    }

    fn atLineStart(c: *const Converter) bool {
        return c.out.items.len == 0 or c.out.items[c.out.items.len - 1] == '\n';
    }

    /// Writes everything that must precede visible content: the pending
    /// break, the line prefix (quote markers, indentation, list marker),
    /// a collapsed space, and deferred inline markers.
    fn beginContent(c: *Converter) !void {
        const a = c.a;
        if (c.pending_break != .none) try c.flushBreak();
        if (c.atLineStart()) {
            try c.linePrefix();
        } else if (c.pending_space) {
            try c.out.append(a, ' ');
        }
        c.pending_space = false;
        c.break_from_br = false;
        for (c.opens.items) |m| try c.out.appendSlice(a, m);
        c.opens.clearRetainingCapacity();
    }

    fn linePrefix(c: *Converter) !void {
        const a = c.a;
        for (0..c.quote_depth) |_| try c.out.appendSlice(a, "> ");
        if (c.marker) |*m| {
            try c.out.appendNTimes(a, ' ', m.indent);
            try c.out.appendSlice(a, m.text());
            c.marker = null;
        } else {
            try c.out.appendNTimes(a, ' ', c.currentIndent());
        }
    }

    fn flushBreak(c: *Converter) !void {
        const a = c.a;
        const kind = c.pending_break;
        c.pending_break = .none;
        while (c.out.items.len > 0) {
            const last = c.out.items[c.out.items.len - 1];
            if (last != ' ' and last != '\t') break;
            c.out.items.len -= 1;
        }
        if (c.out.items.len == 0) return;
        if (!c.atLineStart()) try c.out.append(a, '\n');
        if (kind != .para) return;
        const items = c.out.items;
        if (items.len >= 2 and items[items.len - 2] == '\n') return;
        // A blank line inside a quote keeps the quote going.
        for (0..@min(c.break_quote, c.quote_depth)) |q| try c.out.appendSlice(a, if (q == 0) ">" else " >");
        try c.out.append(a, '\n');
    }

    fn dropOpen(c: *Converter, m: []const u8) bool {
        var idx = c.opens.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, c.opens.items[idx], m)) {
                c.opens.shrinkRetainingCapacity(idx);
                return true;
            }
        }
        return false;
    }

    fn endHeading(c: *Converter) void {
        if (!c.heading) return;
        for (heading_prefix) |p| _ = c.dropOpen(p);
        c.heading = false;
        c.requestBreak(.para);
    }

    fn closeInline(c: *Converter, m: []const u8) !void {
        const depth = &c.inline_depth[markerIndex(m)];
        if (depth.* == 0) return; // stray end tag
        depth.* -= 1;
        if (c.dropOpen(m)) return;
        if (c.out.items.len == 0) return;
        try c.out.appendSlice(c.a, m);
    }

    fn closeLink(c: *Converter) !void {
        const url = c.link orelse return;
        defer {
            c.a.free(url);
            c.link = null;
        }
        if (c.dropOpen("[")) return;
        try c.out.print(c.a, "]({s})", .{url});
    }

    fn endCell(c: *Converter) !void {
        if (!c.in_cell) return;
        try c.closeLink();
        c.in_cell = false;
        c.pending_space = false;
        try c.out.appendSlice(c.a, " |");
    }

    fn endRow(c: *Converter) !void {
        try c.endCell();
        if (!c.row_open) return;
        c.row_open = false;
        if (c.cells == 0) return;
        c.rows += 1;
        if (c.rows != 1) return;
        c.requestBreak(.line);
        try c.beginContent();
        try c.out.append(c.a, '|');
        for (0..c.cells) |_| try c.out.appendSlice(c.a, " --- |");
    }

    fn flushPre(c: *Converter) !void {
        const a = c.a;
        var body: []const u8 = c.pre_buf.items;
        // A newline right after <pre> is not content (HTML parsing rules).
        if (std.mem.startsWith(u8, body, "\r\n")) body = body[2..] else if (std.mem.startsWith(u8, body, "\n")) body = body[1..];
        body = std.mem.trimEnd(u8, body, "\r\n");
        defer c.pre_lang = "";
        if (isBlank(body)) return;

        var fence_buf: [32]u8 = @splat('`');
        var fence_len: usize = 3;
        while (fence_len < fence_buf.len and std.mem.find(u8, body, fence_buf[0..fence_len]) != null) fence_len += 1;
        const fence = fence_buf[0..fence_len];

        c.pending_space = false;
        c.requestBreak(.para);
        try c.beginContent();
        try c.out.print(a, "{s}{s}\n", .{ fence, c.pre_lang });
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |l| {
            try c.linePrefix();
            try c.out.appendSlice(a, l);
            try c.out.append(a, '\n');
        }
        try c.linePrefix();
        try c.out.appendSlice(a, fence);
        c.requestBreak(.para);
    }
};

fn markerIndex(m: []const u8) usize {
    return switch (m[0]) {
        '*' => 0,
        '_' => 1,
        '`' => 2,
        else => 3,
    };
}

fn lookup(name: []const u8) ?Tag {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) return null;
    return tag_map.get(std.ascii.lowerString(&buf, name));
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == ':' or ch == '_' or ch == '.';
}

fn scanName(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and isNameChar(s[i])) i += 1;
    return i;
}

/// Parses attributes from `from` through the closing '>'; returns the index
/// after it, or null when the input ends first (the tag is then dropped).
fn parseAttrs(s: []const u8, from: usize, attrs: *Attrs, self_closing: *bool) ?usize {
    var i = from;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == '>') return i + 1;
        if (ch == '/') {
            self_closing.* = i + 1 < s.len and s[i + 1] == '>';
            i += 1;
            continue;
        }
        self_closing.* = false;
        const name_start = i;
        i += 1; // a name may start with any other character, even '=' or a quote
        while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != '=' and s[i] != '>' and s[i] != '/') i += 1;
        const name = s[name_start..i];
        var j = i;
        while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
        if (j >= s.len or s[j] != '=') continue;
        j += 1;
        while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
        if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
            const q = s[j];
            const end = std.mem.findScalarPos(u8, s, j + 1, q) orelse s.len;
            attrs.set(name, s[j + 1 .. end]);
            i = @min(end + 1, s.len);
        } else {
            const vstart = j;
            while (j < s.len and !std.ascii.isWhitespace(s[j]) and s[j] != '>') j += 1;
            attrs.set(name, s[vstart..j]);
            i = j;
        }
    }
    return null;
}

/// Byte length of the whitespace (ASCII or U+00A0) at `s[i]`, 0 if none.
fn spaceLen(s: []const u8, i: usize) usize {
    return switch (s[i]) {
        ' ', '\t', '\n', '\r', 0x0c => 1,
        0xC2 => if (i + 1 < s.len and s[i + 1] == 0xA0) 2 else 0,
        else => 0,
    };
}

fn isBlank(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const w = spaceLen(s, i);
        if (w == 0) return false;
        i += w;
    }
    return true;
}

/// `s` (already decoded) with whitespace runs collapsed to single spaces and trimmed.
fn collapse(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var space = false;
    var i: usize = 0;
    while (i < s.len) {
        const w = spaceLen(s, i);
        if (w > 0) {
            space = out.items.len > 0;
            i += w;
            continue;
        }
        if (space) try out.append(a, ' ');
        space = false;
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

// ---- URLs ---------------------------------------------------------------------

/// Resolves `ref` against `base` (RFC 3986 section 5, minus the corner
/// cases real pages never hit). Returns `ref` unchanged when it is already
/// absolute or `base` is not a hierarchical URL. The caller owns the result.
pub fn resolveUrl(a: Allocator, base: []const u8, ref: []const u8) ![]u8 {
    if (hasScheme(ref) or base.len == 0) return a.dupe(u8, ref);
    const colon = std.mem.findScalar(u8, base, ':') orelse return a.dupe(u8, ref);
    if (!hasScheme(base) or !std.mem.startsWith(u8, base[colon + 1 ..], "//")) return a.dupe(u8, ref);
    const scheme = base[0..colon];
    const auth_start = colon + 3;
    const auth_end = std.mem.findAnyPos(u8, base, auth_start, "/?#") orelse base.len;
    const origin = base[0..auth_end];
    const no_frag = base[0 .. std.mem.findScalar(u8, base, '#') orelse base.len];
    const bpath = no_frag[auth_end .. std.mem.findScalarPos(u8, no_frag, auth_end, '?') orelse no_frag.len];

    if (ref.len == 0) return a.dupe(u8, no_frag);
    if (std.mem.startsWith(u8, ref, "//")) return std.mem.concat(a, u8, &.{ scheme, ":", ref });
    if (ref[0] == '#') return std.mem.concat(a, u8, &.{ no_frag, ref });
    if (ref[0] == '?') return std.mem.concat(a, u8, &.{ origin, if (bpath.len == 0) "/" else bpath, ref });

    const path_end = std.mem.findAny(u8, ref, "?#") orelse ref.len;
    const ref_path = ref[0..path_end];
    const tail = ref[path_end..];
    const merged = if (ref[0] == '/')
        try a.dupe(u8, ref_path)
    else blk: {
        const dir = if (std.mem.findScalarLast(u8, bpath, '/')) |p| bpath[0 .. p + 1] else "/";
        break :blk try std.mem.concat(a, u8, &.{ dir, ref_path });
    };
    defer a.free(merged);
    const clean = try removeDotSegments(a, merged);
    defer a.free(clean);
    return std.mem.concat(a, u8, &.{ origin, clean, tail });
}

fn hasScheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        if (ch == ':') return true;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return false;
}

/// `path` (starting with '/') with "." and ".." segments resolved.
fn removeDotSegments(a: Allocator, path: []const u8) ![]u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(a);
    var it = std.mem.splitScalar(u8, if (path.len > 0 and path[0] == '/') path[1..] else path, '/');
    while (it.next()) |seg| {
        const last = it.index == null;
        if (std.mem.eql(u8, seg, ".")) {
            if (last) try segs.append(a, "");
        } else if (std.mem.eql(u8, seg, "..")) {
            _ = segs.pop();
            if (last) try segs.append(a, "");
        } else try segs.append(a, seg);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (segs.items) |seg| {
        try out.append(a, '/');
        try out.appendSlice(a, seg);
    }
    if (out.items.len == 0) try out.append(a, '/');
    return out.toOwnedSlice(a);
}

// ---- character references ---------------------------------------------------------

fn decodeInto(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, '&')) |amp| {
        try out.appendSlice(a, s[i..amp]);
        if (parseReference(s[amp..])) |r| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(r.cp, &buf) catch unreachable;
            try out.appendSlice(a, buf[0..n]);
            i = amp + r.len;
        } else {
            try out.append(a, '&');
            i = amp + 1;
        }
    }
    try out.appendSlice(a, s[i..]);
}

const Reference = struct { cp: u21, len: usize };

/// The character reference at the start of `s` (which begins with '&').
fn parseReference(s: []const u8) ?Reference {
    if (s.len < 3) return null;
    if (s[1] == '#') {
        const hex = s[2] == 'x' or s[2] == 'X';
        var i: usize = if (hex) 3 else 2;
        const digits_start = i;
        var v: u32 = 0;
        while (i < s.len) : (i += 1) {
            const d = std.fmt.charToDigit(s[i], if (hex) 16 else 10) catch break;
            v = @min(v *| (if (hex) @as(u32, 16) else 10) +| d, 0x110000);
        }
        if (i == digits_start) return null;
        if (i < s.len and s[i] == ';') i += 1;
        return .{ .cp = numericCodepoint(v), .len = i };
    }
    var i: usize = 1;
    while (i < s.len and i <= 32 and std.ascii.isAlphanumeric(s[i])) i += 1;
    const name = s[1..i];
    if (name.len == 0) return null;
    if (i < s.len and s[i] == ';') {
        if (entities.get(name)) |cp| return .{ .cp = cp, .len = i + 1 };
        return null;
    }
    // Legacy references without ';', unless they look like part of a URL query.
    const legacy = [_][]const u8{ "amp", "lt", "gt", "quot", "nbsp", "copy", "reg" };
    if (i < s.len and s[i] == '=') return null;
    for (legacy) |l| if (std.mem.eql(u8, name, l)) return .{ .cp = entities.get(l).?, .len = i };
    return null;
}

fn numericCodepoint(v: u32) u21 {
    // C1 controls are almost always Windows-1252 bytes in disguise.
    const cp1252 = [32]u21{
        0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD,
        0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178,
    };
    if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return 0xFFFD;
    if (v >= 0x80 and v <= 0x9F) return cp1252[v - 0x80];
    return @intCast(v);
}

const entities = std.StaticStringMap(u21).initComptime(.{
    // ASCII and markup
    .{ "quot", '"' },      .{ "QUOT", '"' },      .{ "amp", '&' },        .{ "AMP", '&' },
    .{ "apos", '\'' },     .{ "lt", '<' },        .{ "LT", '<' },         .{ "gt", '>' },
    .{ "GT", '>' },        .{ "Tab", '\t' },      .{ "NewLine", '\n' },   .{ "excl", '!' },
    .{ "num", '#' },       .{ "dollar", '$' },    .{ "percnt", '%' },     .{ "lpar", '(' },
    .{ "rpar", ')' },      .{ "ast", '*' },       .{ "plus", '+' },       .{ "comma", ',' },
    .{ "period", '.' },    .{ "sol", '/' },       .{ "colon", ':' },      .{ "semi", ';' },
    .{ "equals", '=' },    .{ "quest", '?' },     .{ "commat", '@' },     .{ "lsqb", '[' },
    .{ "lbrack", '[' },    .{ "bsol", '\\' },     .{ "rsqb", ']' },       .{ "rbrack", ']' },
    .{ "Hat", '^' },       .{ "lowbar", '_' },    .{ "grave", '`' },      .{ "lcub", '{' },
    .{ "lbrace", '{' },    .{ "verbar", '|' },    .{ "vert", '|' },       .{ "rcub", '}' },
    .{ "rbrace", '}' },
    // Latin-1
       .{ "nbsp", 0xA0 },     .{ "iexcl", 0xA1 },     .{ "cent", 0xA2 },
    .{ "pound", 0xA3 },    .{ "curren", 0xA4 },   .{ "yen", 0xA5 },       .{ "brvbar", 0xA6 },
    .{ "sect", 0xA7 },     .{ "uml", 0xA8 },      .{ "copy", 0xA9 },      .{ "COPY", 0xA9 },
    .{ "ordf", 0xAA },     .{ "laquo", 0xAB },    .{ "not", 0xAC },       .{ "shy", 0xAD },
    .{ "reg", 0xAE },      .{ "REG", 0xAE },      .{ "macr", 0xAF },      .{ "deg", 0xB0 },
    .{ "plusmn", 0xB1 },   .{ "sup2", 0xB2 },     .{ "sup3", 0xB3 },      .{ "acute", 0xB4 },
    .{ "micro", 0xB5 },    .{ "para", 0xB6 },     .{ "middot", 0xB7 },    .{ "cedil", 0xB8 },
    .{ "sup1", 0xB9 },     .{ "ordm", 0xBA },     .{ "raquo", 0xBB },     .{ "frac14", 0xBC },
    .{ "frac12", 0xBD },   .{ "half", 0xBD },     .{ "frac34", 0xBE },    .{ "iquest", 0xBF },
    .{ "Agrave", 0xC0 },   .{ "Aacute", 0xC1 },   .{ "Acirc", 0xC2 },     .{ "Atilde", 0xC3 },
    .{ "Auml", 0xC4 },     .{ "Aring", 0xC5 },    .{ "AElig", 0xC6 },     .{ "Ccedil", 0xC7 },
    .{ "Egrave", 0xC8 },   .{ "Eacute", 0xC9 },   .{ "Ecirc", 0xCA },     .{ "Euml", 0xCB },
    .{ "Igrave", 0xCC },   .{ "Iacute", 0xCD },   .{ "Icirc", 0xCE },     .{ "Iuml", 0xCF },
    .{ "ETH", 0xD0 },      .{ "Ntilde", 0xD1 },   .{ "Ograve", 0xD2 },    .{ "Oacute", 0xD3 },
    .{ "Ocirc", 0xD4 },    .{ "Otilde", 0xD5 },   .{ "Ouml", 0xD6 },      .{ "times", 0xD7 },
    .{ "Oslash", 0xD8 },   .{ "Ugrave", 0xD9 },   .{ "Uacute", 0xDA },    .{ "Ucirc", 0xDB },
    .{ "Uuml", 0xDC },     .{ "Yacute", 0xDD },   .{ "THORN", 0xDE },     .{ "szlig", 0xDF },
    .{ "agrave", 0xE0 },   .{ "aacute", 0xE1 },   .{ "acirc", 0xE2 },     .{ "atilde", 0xE3 },
    .{ "auml", 0xE4 },     .{ "aring", 0xE5 },    .{ "aelig", 0xE6 },     .{ "ccedil", 0xE7 },
    .{ "egrave", 0xE8 },   .{ "eacute", 0xE9 },   .{ "ecirc", 0xEA },     .{ "euml", 0xEB },
    .{ "igrave", 0xEC },   .{ "iacute", 0xED },   .{ "icirc", 0xEE },     .{ "iuml", 0xEF },
    .{ "eth", 0xF0 },      .{ "ntilde", 0xF1 },   .{ "ograve", 0xF2 },    .{ "oacute", 0xF3 },
    .{ "ocirc", 0xF4 },    .{ "otilde", 0xF5 },   .{ "ouml", 0xF6 },      .{ "divide", 0xF7 },
    .{ "oslash", 0xF8 },   .{ "ugrave", 0xF9 },   .{ "uacute", 0xFA },    .{ "ucirc", 0xFB },
    .{ "uuml", 0xFC },     .{ "yacute", 0xFD },   .{ "thorn", 0xFE },     .{ "yuml", 0xFF },
    // Latin Extended, spacing modifiers
    .{ "OElig", 0x152 },   .{ "oelig", 0x153 },   .{ "Scaron", 0x160 },   .{ "scaron", 0x161 },
    .{ "Yuml", 0x178 },    .{ "fnof", 0x192 },    .{ "circ", 0x2C6 },     .{ "tilde", 0x2DC },
    // Greek
    .{ "Alpha", 0x391 },   .{ "Beta", 0x392 },    .{ "Gamma", 0x393 },    .{ "Delta", 0x394 },
    .{ "Epsilon", 0x395 }, .{ "Zeta", 0x396 },    .{ "Eta", 0x397 },      .{ "Theta", 0x398 },
    .{ "Iota", 0x399 },    .{ "Kappa", 0x39A },   .{ "Lambda", 0x39B },   .{ "Mu", 0x39C },
    .{ "Nu", 0x39D },      .{ "Xi", 0x39E },      .{ "Omicron", 0x39F },  .{ "Pi", 0x3A0 },
    .{ "Rho", 0x3A1 },     .{ "Sigma", 0x3A3 },   .{ "Tau", 0x3A4 },      .{ "Upsilon", 0x3A5 },
    .{ "Phi", 0x3A6 },     .{ "Chi", 0x3A7 },     .{ "Psi", 0x3A8 },      .{ "Omega", 0x3A9 },
    .{ "alpha", 0x3B1 },   .{ "beta", 0x3B2 },    .{ "gamma", 0x3B3 },    .{ "delta", 0x3B4 },
    .{ "epsilon", 0x3B5 }, .{ "zeta", 0x3B6 },    .{ "eta", 0x3B7 },      .{ "theta", 0x3B8 },
    .{ "iota", 0x3B9 },    .{ "kappa", 0x3BA },   .{ "lambda", 0x3BB },   .{ "mu", 0x3BC },
    .{ "nu", 0x3BD },      .{ "xi", 0x3BE },      .{ "omicron", 0x3BF },  .{ "pi", 0x3C0 },
    .{ "rho", 0x3C1 },     .{ "sigmaf", 0x3C2 },  .{ "sigma", 0x3C3 },    .{ "tau", 0x3C4 },
    .{ "upsilon", 0x3C5 }, .{ "phi", 0x3C6 },     .{ "chi", 0x3C7 },      .{ "psi", 0x3C8 },
    .{ "omega", 0x3C9 },
    // Punctuation
      .{ "ensp", 0x2002 },   .{ "emsp", 0x2003 },    .{ "thinsp", 0x2009 },
    .{ "zwnj", 0x200C },   .{ "zwj", 0x200D },    .{ "lrm", 0x200E },     .{ "rlm", 0x200F },
    .{ "hyphen", 0x2010 }, .{ "dash", 0x2010 },   .{ "ndash", 0x2013 },   .{ "mdash", 0x2014 },
    .{ "horbar", 0x2015 }, .{ "lsquo", 0x2018 },  .{ "rsquo", 0x2019 },   .{ "sbquo", 0x201A },
    .{ "ldquo", 0x201C },  .{ "rdquo", 0x201D },  .{ "bdquo", 0x201E },   .{ "dagger", 0x2020 },
    .{ "Dagger", 0x2021 }, .{ "bull", 0x2022 },   .{ "bullet", 0x2022 },  .{ "hellip", 0x2026 },
    .{ "mldr", 0x2026 },   .{ "permil", 0x2030 }, .{ "prime", 0x2032 },   .{ "Prime", 0x2033 },
    .{ "lsaquo", 0x2039 }, .{ "rsaquo", 0x203A }, .{ "oline", 0x203E },   .{ "frasl", 0x2044 },
    .{ "euro", 0x20AC },   .{ "trade", 0x2122 },  .{ "TRADE", 0x2122 },   .{ "image", 0x2111 },
    .{ "weierp", 0x2118 }, .{ "real", 0x211C },   .{ "alefsym", 0x2135 },
    // Arrows, math, shapes
    .{ "larr", 0x2190 },
    .{ "uarr", 0x2191 },   .{ "rarr", 0x2192 },   .{ "darr", 0x2193 },    .{ "harr", 0x2194 },
    .{ "crarr", 0x21B5 },  .{ "lArr", 0x21D0 },   .{ "uArr", 0x21D1 },    .{ "rArr", 0x21D2 },
    .{ "dArr", 0x21D3 },   .{ "hArr", 0x21D4 },   .{ "forall", 0x2200 },  .{ "part", 0x2202 },
    .{ "exist", 0x2203 },  .{ "empty", 0x2205 },  .{ "nabla", 0x2207 },   .{ "isin", 0x2208 },
    .{ "notin", 0x2209 },  .{ "ni", 0x220B },     .{ "prod", 0x220F },    .{ "sum", 0x2211 },
    .{ "minus", 0x2212 },  .{ "lowast", 0x2217 }, .{ "radic", 0x221A },   .{ "prop", 0x221D },
    .{ "infin", 0x221E },  .{ "ang", 0x2220 },    .{ "and", 0x2227 },     .{ "or", 0x2228 },
    .{ "cap", 0x2229 },    .{ "cup", 0x222A },    .{ "int", 0x222B },     .{ "there4", 0x2234 },
    .{ "sim", 0x223C },    .{ "cong", 0x2245 },   .{ "asymp", 0x2248 },   .{ "ne", 0x2260 },
    .{ "equiv", 0x2261 },  .{ "le", 0x2264 },     .{ "ge", 0x2265 },      .{ "sub", 0x2282 },
    .{ "sup", 0x2283 },    .{ "nsub", 0x2284 },   .{ "sube", 0x2286 },    .{ "supe", 0x2287 },
    .{ "oplus", 0x2295 },  .{ "otimes", 0x2297 }, .{ "perp", 0x22A5 },    .{ "sdot", 0x22C5 },
    .{ "lceil", 0x2308 },  .{ "rceil", 0x2309 },  .{ "lfloor", 0x230A },  .{ "rfloor", 0x230B },
    .{ "lang", 0x27E8 },   .{ "rang", 0x27E9 },   .{ "loz", 0x25CA },     .{ "spades", 0x2660 },
    .{ "clubs", 0x2663 },  .{ "hearts", 0x2665 }, .{ "diams", 0x2666 },   .{ "starf", 0x2605 },
    .{ "star", 0x2606 },   .{ "check", 0x2713 },  .{ "cross", 0x2717 },
});

// ---- tests --------------------------------------------------------------------

const testing = std.testing;

fn expectMd(html: []const u8, want: []const u8) !void {
    return expectMdOpts(html, .{}, want);
}

fn expectMdOpts(html: []const u8, opts: Options, want: []const u8) !void {
    const d = try toMarkdown(testing.allocator, html, opts);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings(want, d.text);
}

test "invisible content is dropped and the title kept" {
    const html =
        \\<!DOCTYPE html><html><head><meta charset="utf-8"><title> My
        \\  Page </title><style>p { color: red }</style>
        \\<script>if (a < b) document.write("</p>")</script></head>
        \\<body><!-- comment <p>no</p> --><noscript>enable js</noscript>
        \\<template><p>tpl</p></template><svg><g><text>svg</text></g><svg></svg></svg>
        \\<iframe src="x">frame</iframe><![CDATA[cdata]]>
        \\<form><label>Name</label><input name=q><button>Go <b>now</b></button>
        \\<select><option>One</option></select><textarea><p>typed</p></textarea></form>
        \\<p>Visible</p></body></html>
    ;
    const d = try toMarkdown(testing.allocator, html, .{});
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("My Page", d.title);
    try testing.expectEqualStrings("Name\n\nVisible", d.text);
}

test "headings" {
    try expectMd("<h1>One</h1><h2>Two <em>x</em></h2><h3>3</h3><h4>4</h4><h5>5</h5><h6>6</h6><h2></h2>text", "# One\n\n## Two _x_\n\n### 3\n\n#### 4\n\n##### 5\n\n###### 6\n\ntext");
}

test "blocks, whitespace and line breaks" {
    try expectMd("<p>  a\n\n  b  </p><p></p><p></p><div>c</div><section><article>d</article></section>e<br>f<br><br><br>g", "a b\n\nc\n\nd\n\ne\nf\n\ng");
    try expectMd("<header>h</header><nav>n</nav><main>m</main><aside>s</aside><footer>f</footer>", "h\n\nn\n\nm\n\ns\n\nf");
}

test "blockquote" {
    try expectMd("<p>before</p><blockquote><p>one</p><p>two</p></blockquote><p>after</p>", "before\n\n> one\n>\n> two\n\nafter");
    try expectMd("<blockquote>a<blockquote>b</blockquote></blockquote>", "> a\n>\n> > b");
}

test "links" {
    const opts: Options = .{ .base_url = "https://example.com/docs/guide/intro.html?x=1#top" };
    try expectMdOpts(
        \\<a href="https://other.org/">abs</a> <a href="/root">root</a> <a href=next.html>rel</a>
        \\<a href="javascript:void(0)">js</a> <a href="x"></a><a href="y"> <img src=i.png> </a>
        \\<a name=anchor>named</a> <a href="#sec">frag</a> <a href="?q=a&amp;b=c">query</a>
    , opts, "[abs](https://other.org/) [root](https://example.com/root) [rel](https://example.com/docs/guide/next.html) js " ++
        "named [frag](https://example.com/docs/guide/intro.html?x=1#sec) [query](https://example.com/docs/guide/intro.html?q=a&b=c)");
    try expectMd("<a href='/a'>  <b>bold</b>  link</a>.", "[**bold** link](/a).");
}

test "images" {
    try expectMdOpts("<p><img src=\"/logo.png\" alt=\"Logo &amp; mark\"> <img src=x.png> <img alt=\"\" src=y> " ++
        "<a href=/home><img src=h.svg alt=Home></a></p>", .{ .base_url = "https://s.io/a/" }, "![Logo & mark](https://s.io/logo.png) [![Home](https://s.io/a/h.svg)](https://s.io/home)");
}

test "nested lists" {
    try expectMd(
        \\<ul>
        \\  <li>one
        \\  <li>two
        \\    <ol start="3"><li>three</li><li><p>four</p>
        \\      <ul><li>deep</li></ul></li></ol>
        \\  </li>
        \\  <li></li>
        \\  <li>five</li>
        \\</ul><p>after</p>
    ,
        \\- one
        \\- two
        \\  3. three
        \\  4. four
        \\     - deep
        \\- five
        \\
        \\after
    );
}

test "preformatted and inline code" {
    try expectMd(
        \\<p>Run <code>zig build</code> or <strong>don't</strong>, <i>maybe</i>.</p>
        \\<pre><code class="hljs language-zig">const x = 1;
        \\    if (a &lt; b) {}
        \\
        \\  <span class="k">return</span>;
        \\</code></pre><pre>
        \\plain  text</pre>
    ,
        \\Run `zig build` or **don't**, _maybe_.
        \\
        \\```zig
        \\const x = 1;
        \\    if (a < b) {}
        \\
        \\  return;
        \\```
        \\
        \\```
        \\plain  text
        \\```
    );
    try expectMd("<pre>a ``` b</pre>", "````\na ``` b\n````");
}

test "tables" {
    try expectMd(
        \\<table><thead><tr><th>Name</th><th>Value</th></tr></thead>
        \\<tbody><tr><td>a|b</td><td><p>1</p><br>2</td></tr>
        \\<tr><td><a href="/x">link</a></td><td></td></tr></tbody></table><p>after</p>
    ,
        \\| Name | Value |
        \\| --- | --- |
        \\| a\|b | 1 2 |
        \\| [link](/x) | |
        \\
        \\after
    );
}

test "horizontal rule" {
    try expectMd("<p>a</p><hr><p>b</p><hr/>", "a\n\n---\n\nb\n\n---");
}

test "url resolution" {
    const a = testing.allocator;
    const base = "http://a/b/c/d;p?q";
    const cases = [_][2][]const u8{
        .{ "g:h", "g:h" },
        .{ "g", "http://a/b/c/g" },
        .{ "./g", "http://a/b/c/g" },
        .{ "g/", "http://a/b/c/g/" },
        .{ "/g", "http://a/g" },
        .{ "//g", "http://g" },
        .{ "?y", "http://a/b/c/d;p?y" },
        .{ "g?y", "http://a/b/c/g?y" },
        .{ "#s", "http://a/b/c/d;p?q#s" },
        .{ "g#s", "http://a/b/c/g#s" },
        .{ "", "http://a/b/c/d;p?q" },
        .{ ".", "http://a/b/c/" },
        .{ "./", "http://a/b/c/" },
        .{ "..", "http://a/b/" },
        .{ "../", "http://a/b/" },
        .{ "../g", "http://a/b/g" },
        .{ "../..", "http://a/" },
        .{ "../../g", "http://a/g" },
        .{ "../../../g", "http://a/g" },
        .{ "/./g", "http://a/g" },
        .{ "g/../h?x=../y", "http://a/b/c/h?x=../y" },
        .{ "mailto:x@y.z", "mailto:x@y.z" },
    };
    for (cases) |cs| {
        const got = try resolveUrl(a, base, cs[0]);
        defer a.free(got);
        try testing.expectEqualStrings(cs[1], got);
    }
    const host_only = try resolveUrl(a, "https://h.io", "x/y");
    defer a.free(host_only);
    try testing.expectEqualStrings("https://h.io/x/y", host_only);
    const q = try resolveUrl(a, "https://h.io", "?p=1");
    defer a.free(q);
    try testing.expectEqualStrings("https://h.io/?p=1", q);
    const no_base = try resolveUrl(a, "", "../x");
    defer a.free(no_base);
    try testing.expectEqualStrings("../x", no_base);
}

test "entity decoding" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos;", "a & b <c> \"d\" 'e'" },
        .{ "&copy;&reg;&trade;&hellip;&mdash;&ndash;&euro;&pound;&yen;&cent;", "©®™…—–€£¥¢" },
        .{ "&lsquo;&rsquo;&ldquo;&rdquo;&bull;&middot;&laquo;&raquo;&times;&divide;&deg;&plusmn;&para;&sect;", "‘’“”•·«»×÷°±¶§" },
        .{ "&eacute;&Eacute;&ntilde;&uuml;&szlig;&oslash;&AElig;", "éÉñüßøÆ" },
        .{ "&#65;&#x42;&#X43;&#128512;&#x1F600;&#150;", "ABC😀😀–" },
        .{ "&#0; &#xD800; &#x110000; &#99999999999;", "\u{FFFD} \u{FFFD} \u{FFFD} \u{FFFD}" },
        .{ "&unknown; &amp &ampx &; & &# &#x; a=1&copy=2", "&unknown; & &ampx &; & &# &#x; a=1&copy=2" },
        .{ "&nbsp;", "\u{00A0}" },
    };
    for (cases) |cs| {
        const got = try decodeEntities(a, cs[0]);
        defer a.free(got);
        try testing.expectEqualStrings(cs[1], got);
    }
}

test "html detection" {
    try testing.expect(looksLikeHtml("\xEF\xBB\xBF  <!DOCTYPE html><html>"));
    try testing.expect(looksLikeHtml("<HTML><BODY>hi"));
    try testing.expect(looksLikeHtml("<div class=x>fragment</div>"));
    try testing.expect(looksLikeHtml("<?xml version=\"1.0\"?><html xmlns=\"http://www.w3.org/1999/xhtml\">"));
    try testing.expect(!looksLikeHtml("<?xml version=\"1.0\"?><rss><channel><title>x</title></channel></rss>"));
    try testing.expect(!looksLikeHtml("{\"html\": \"<p>\"}"));
    try testing.expect(!looksLikeHtml("plain text with <p> inside"));
    try testing.expect(!looksLikeHtml("<path d=\"M0\"/>"));
    try testing.expect(!looksLikeHtml(""));
}

test "malformed html" {
    try expectMd("<P>Upper <B>bold<p>next <a href=/x title=a>unterminated", "Upper **bold\n\nnext [unterminated](/x)");
    try expectMd("if a < b and 1<2 then <3 </ x>", "if a < b and 1<2 then <3 </ x>");
    try expectMd("c<d then> x", "c x"); // `<d` opens a tag, as in browsers
    try expectMd("text <!-- never closed <p>hidden", "text");
    try expectMd("<a href=\"/x>broken quote</a> rest", "");
    try expectMd("<ul><li>a<li>b</ul></li></ul></ol></table></td></blockquote>c", "- a\n- b\n\nc");
    try expectMd("<script>never closed", "");
    try expectMd("<div<p>x</p>", "x");
    try expectMd("<br/><br/>a<hr", "a");
    try expectMd("<img alt=\"x\" src=>", "x");
    try expectMd("<img alt=x src=a.png", "");
    try expectMd("a</b></i>b<b></b>c", "abc");
    try expectMd("<h1>Title<p>para</p><ul><li>item</ul>", "# Title para\n\n- item");
    try expectMd("<table><td>loose</td><tr><td>r2</tr>", "| loose |\n| --- |\n| r2 |");
    try expectMd("<pre>unclosed\n  code", "```\nunclosed\n  code\n```");
    try expectMd("<head><title>t</title>Body text without body tag", "Body text without body tag");
    try expectMd("a<!--->b<!-->c<!x>d<?php echo 1 ?>e", "abcde");
}

test "random input never crashes or leaks" {
    const alphabet = "<>/!-=\"' abpre&#;x\n\tlitdhul1ascriptg[]CDATA?";
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    var buf: [512]u8 = undefined;
    for (0..500) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const d = try toMarkdown(testing.allocator, buf[0..n], .{ .base_url = "https://e.com/a/b" });
        d.deinit(testing.allocator);
    }
}

test "realistic page" {
    const html =
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\  <meta charset="utf-8">
        \\  <title>Widgets &mdash; Docs</title>
        \\  <link rel="stylesheet" href="/s.css">
        \\  <script src="/app.js"></script>
        \\  <script>window.dataLayer = [];</script>
        \\</head>
        \\<body class="docs">
        \\  <nav class="top"><ul><li><a href="/">Home</a></li><li><a href="/docs/">Docs</a></li></ul></nav>
        \\  <main>
        \\    <article>
        \\      <h1 id="widgets">Widgets</h1>
        \\      <p>Widgets are <em>small</em> and <strong>fast</strong>.&nbsp;See
        \\         <a href="../api/widget.html#new">the API</a>.</p>
        \\      <h2>Install</h2>
        \\      <pre class="language-sh"><code>$ npm install widgets
        \\$ widgets --init</code></pre>
        \\      <h2>Options</h2>
        \\      <ul>
        \\        <li><code>size</code> &ndash; one of:
        \\          <ul><li>small</li><li>large</li></ul>
        \\        </li>
        \\        <li><code>color</code></li>
        \\      </ul>
        \\      <table>
        \\        <tr><th>Option</th><th>Default</th></tr>
        \\        <tr><td>size</td><td>small</td></tr>
        \\      </table>
        \\      <blockquote>Note: experimental.</blockquote>
        \\    </article>
        \\  </main>
        \\  <footer><p>&copy; 2026 Widgets Inc.</p></footer>
        \\  <script>track();</script>
        \\</body>
        \\</html>
    ;
    const d = try toMarkdown(testing.allocator, html, .{ .base_url = "https://w.dev/docs/guide/" });
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("Widgets — Docs", d.title);
    try testing.expectEqualStrings(
        \\- [Home](https://w.dev/)
        \\- [Docs](https://w.dev/docs/)
        \\
        \\# Widgets
        \\
        \\Widgets are _small_ and **fast**. See [the API](https://w.dev/docs/api/widget.html#new).
        \\
        \\## Install
        \\
        \\```sh
        \\$ npm install widgets
        \\$ widgets --init
        \\```
        \\
        \\## Options
        \\
        \\- `size` – one of:
        \\  - small
        \\  - large
        \\- `color`
        \\
        \\| Option | Default |
        \\| --- | --- |
        \\| size | small |
        \\
        \\> Note: experimental.
        \\
        \\© 2026 Widgets Inc.
    , d.text);
}

test "large input converts in linear time" {
    const a = testing.allocator;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(a);
    for (0..20_000) |n| try html.print(a, "<div><p>Item <b>{d}</b> &amp; <a href=\"/p/{d}\">more</a></p><ul><li>x<li>y</ul></div><script>var s='</div>';</script>\n", .{ n, n });
    const d = try toMarkdown(a, html.items, .{ .base_url = "https://e.com/" });
    defer d.deinit(a);
    try testing.expect(std.mem.find(u8, d.text, "Item **19999** & [more](https://e.com/p/19999)") != null);
}
