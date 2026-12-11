//! Prompt expansion, shared by every client: what a typed message turns
//! into before the model sees it.
//!
//!   * `/compact [instructions]` compacts the conversation now.
//!   * `/name args` runs a custom command (commands.zig) or a skill
//!     (skills.zig); `/mcp__server__prompt args` fetches an MCP prompt.
//!   * `@path` attaches a file (numbered lines; `@path:10-20` or
//!     `@path#L10-20` for a range), a directory listing, or an image.
//!     Quote paths with spaces: `@"my file.txt"`. Mentioned file contents
//!     are framed as untrusted data, like tool output.
//!
//! The user event records the expanded text, the attached blocks, and the
//! command as typed, so the history never depends on the files again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const tools = @import("tools.zig");
const media = @import("media.zig");
const commands = @import("commands.zig");
const skills = @import("skills.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");

pub const max_mentions = 20;
pub const max_mention_bytes = 1 << 20;

pub const Expanded = struct {
    /// The user message text the model sees.
    text: []const u8,
    /// Extra content blocks (images, attached files), canonical shape.
    blocks: json.Value = .null,
    /// The command as typed ("/review src"), when one was expanded.
    command: []const u8 = "",
    /// A command's model ("provider/model"), for this turn.
    model: []const u8 = "",
    /// `/compact`: compact now with these instructions (no user message).
    compact: ?[]const u8 = null,
    /// `/mcp__server__prompt`: fetched when the turn starts.
    mcp_prompt: ?McpPrompt = null,
    /// Mentions that could not be attached, for a notice.
    notes: []const u8 = "",
};

pub const McpPrompt = struct { name: []const u8, args: []const u8 };

/// Expands a typed message. `blocks` are client-supplied content blocks
/// (images) kept after any attachments.
pub fn expand(k: *Kernel, a: Allocator, s: *Scope, text: []const u8, client_blocks: json.Value) Allocator.Error!Expanded {
    var out: Expanded = .{ .text = text };
    const trimmed = util.trimSpace(text);
    if (trimmed.len > 1 and trimmed[0] == '/' and trimmed[1] != '/' and trimmed[1] != ' ') {
        const sp = commands.split(trimmed);
        if (std.mem.eql(u8, sp.name, "compact")) {
            out.compact = sp.args;
            return out;
        }
        if (k.commands.find(sp.name)) |c| {
            out.text = try commands.render(a, c.template, sp.args);
            out.command = trimmed;
            out.model = c.model;
        } else if (k.skills.find(sp.name)) |sk| {
            const body = skills.render(a, k.io, sk.*) catch "";
            out.text = if (sp.args.len > 0)
                try std.fmt.allocPrint(a, "{s}\n\nUse this skill for: {s}", .{ body, sp.args })
            else
                try std.fmt.allocPrint(a, "{s}\n\nUse this skill now.", .{body});
            out.command = trimmed;
        } else if (std.mem.startsWith(u8, sp.name, "mcp__") and k.ext != null) {
            out.mcp_prompt = .{ .name = sp.name, .args = sp.args };
            out.command = trimmed;
        }
    }
    var blocks = json.emptyArray(a);
    var notes: std.ArrayList(u8) = .empty;
    try mentions(k, a, s, out.text, &blocks, &notes);
    for (json.items(client_blocks)) |b| try json.push(&blocks, b);
    if (json.items(blocks).len > 0) out.blocks = blocks;
    out.notes = notes.items;
    return out;
}

pub const Mention = struct {
    path: []const u8,
    /// 1-based inclusive line range (0 = whole file).
    from: usize = 0,
    to: usize = 0,
};

/// The `@` mentions in a message (deduplicated, in order). A mention starts
/// at the beginning or after whitespace or an opening bracket.
pub fn parseMentions(a: Allocator, text: []const u8) Allocator.Error![]Mention {
    var out: std.ArrayList(Mention) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '@')) |at| {
        i = at + 1;
        if (at > 0) {
            const prev = text[at - 1];
            if (!(std.ascii.isWhitespace(prev) or prev == '(' or prev == '[' or prev == '"' or prev == '\'')) continue;
        }
        if (at + 1 >= text.len) break;
        var raw: []const u8 = undefined;
        if (text[at + 1] == '"') {
            const end = std.mem.findScalarPos(u8, text, at + 2, '"') orelse continue;
            raw = text[at + 2 .. end];
            i = end + 1;
        } else {
            var end = at + 1;
            while (end < text.len and !std.ascii.isWhitespace(text[end])) end += 1;
            raw = text[at + 1 .. end];
            i = end;
        }
        if (raw.len == 0) continue;
        var m: Mention = .{ .path = raw };
        // a line range: path#L10-20, path:10-20, path:10
        if (std.mem.find(u8, raw, "#L")) |h| {
            if (parseRange(raw[h + 2 ..])) |r| {
                m = .{ .path = raw[0..h], .from = r[0], .to = r[1] };
            }
        } else if (std.mem.findScalarLast(u8, raw, ':')) |c| {
            if (c > 0 and parseRange(raw[c + 1 ..]) != null) {
                const r = parseRange(raw[c + 1 ..]).?;
                m = .{ .path = raw[0..c], .from = r[0], .to = r[1] };
            }
        }
        for (out.items) |x| {
            if (std.mem.eql(u8, x.path, m.path) and x.from == m.from and x.to == m.to) break;
        } else try out.append(a, m);
    }
    return out.items;
}

fn parseRange(s: []const u8) ?[2]usize {
    const t = std.mem.trimEnd(u8, s, ".,;:!?)]}");
    if (t.len == 0) return null;
    const dash = std.mem.findScalar(u8, t, '-');
    const from = std.fmt.parseInt(usize, if (dash) |d| t[0..d] else t, 10) catch return null;
    const to = if (dash) |d| (std.fmt.parseInt(usize, t[d + 1 ..], 10) catch return null) else from;
    if (from == 0 or to < from) return null;
    return .{ from, to };
}

fn mentions(k: *Kernel, a: Allocator, s: *Scope, text: []const u8, blocks: *json.Value, notes: *std.ArrayList(u8)) Allocator.Error!void {
    if (std.mem.findScalar(u8, text, '@') == null) return;
    const found = try parseMentions(a, text);
    var used: usize = 0;
    var count: usize = 0;
    for (found) |m_in| {
        var m = m_in;
        var abs = try gate.canonicalPath(a, k.io, k.env, s.cwd, m.path);
        // trailing punctuation belongs to the sentence, not the path
        while (!util.exists(k.io, abs) and m.path.len > 1 and std.mem.findScalar(u8, ".,;:!?)]}'\"", m.path[m.path.len - 1]) != null) {
            m.path = m.path[0 .. m.path.len - 1];
            abs = try gate.canonicalPath(a, k.io, k.env, s.cwd, m.path);
        }
        if (!util.exists(k.io, abs)) continue; // an email address, a handle, ...
        if (count >= max_mentions) {
            try notes.print(a, "{s}@{s} not attached (at most {d} files)", .{ if (notes.items.len > 0) "; " else "", m.path, max_mentions });
            continue;
        }
        if (gate.isSensitive(a, k.env, abs)) {
            try notes.print(a, "{s}@{s} not attached (credential store)", .{ if (notes.items.len > 0) "; " else "", m.path });
            continue;
        }
        if (try k.cfg.permissions.decide(a, .{ .tool = "read", .kind = .path, .subject = abs, .cwd = s.cwd, .home = util.homeDir(k.env) })) |r| if (r.effect == .deny) {
            try notes.print(a, "{s}@{s} not attached (denied by {s})", .{ if (notes.items.len > 0) "; " else "", m.path, r.text });
            continue;
        };
        const rel = gate.relToCwd(s.cwd, abs);
        const st = std.Io.Dir.cwd().statFile(k.io, abs, .{}) catch |e| {
            try notes.print(a, "{s}@{s} not attached ({s})", .{ if (notes.items.len > 0) "; " else "", m.path, @errorName(e) });
            continue;
        };
        if (st.kind != .directory and st.size > media.max_file_bytes) {
            count += 1;
            try json.push(blocks, try media.binaryRefBlock(a, rel, util.basename(abs), media.mimeFromPath(abs), @intCast(st.size)));
            continue;
        }
        var input = json.emptyObject();
        try input.object.put(a, "path", .{ .string = abs });
        if (m.from > 0) {
            try input.object.put(a, "offset", .{ .integer = @intCast(m.from) });
            try input.object.put(a, "limit", .{ .integer = @intCast(m.to - m.from + 1) });
        }
        const r = tools.read(a, .{ .io = k.io, .env = k.env, .cwd = s.cwd }, input);
        if (r.is_error) {
            // Non-text binaries (or oversized images) become a lightweight file
            // reference so the agent can inspect them with tools instead of failing.
            if (st.kind != .directory and !std.mem.startsWith(u8, r.content, "cannot read ")) {
                count += 1;
                try json.push(blocks, try media.binaryRefBlock(a, rel, util.basename(abs), media.mimeFromPath(abs), @intCast(st.size)));
                continue;
            }
            try notes.print(a, "{s}@{s} not attached ({s})", .{ if (notes.items.len > 0) "; " else "", m.path, util.firstLine(r.content, 120) });
            continue;
        }
        if (r.images.len > 0 or r.attachments.len > 0) {
            count += 1;
            for (r.images) |img| try json.push(blocks, try media.block(a, img));
            for (r.attachments) |att| try json.push(blocks, try media.block(a, .{ .media_type = att.media_type, .data = att.data, .name = rel }));
            continue;
        }
        if (used + r.content.len > max_mention_bytes) {
            try notes.print(a, "{s}@{s} not attached (attachments are limited to 1 MB)", .{ if (notes.items.len > 0) "; " else "", m.path });
            continue;
        }
        used += r.content.len;
        count += 1;
        const range = if (m.from > 0) try std.fmt.allocPrint(a, " lines=\"{d}-{d}\"", .{ m.from, m.to }) else "";
        const framed = try gate.taintWrap(a, try std.fmt.allocPrint(a, "file:{s}", .{rel}), r.content);
        try json.push(blocks, try json.object(a, .{ .type = "text", .text = try std.fmt.allocPrint(a, "<attached-file path=\"{s}\"{s}>\n{s}\n</attached-file>", .{ rel, range, framed }) }));
    }
}

test parseMentions {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ms = try parseMentions(a, "look at @src/a.zig, @src/b.zig:10-20 and @\"my file.md\" (also @docs#L3-4) mail me@x.com @src/a.zig,");
    try std.testing.expectEqual(@as(usize, 4), ms.len);
    try std.testing.expectEqualStrings("src/a.zig,", ms[0].path);
    try std.testing.expectEqualStrings("src/b.zig", ms[1].path);
    try std.testing.expectEqual(@as(usize, 10), ms[1].from);
    try std.testing.expectEqual(@as(usize, 20), ms[1].to);
    try std.testing.expectEqualStrings("my file.md", ms[2].path);
    try std.testing.expectEqualStrings("docs", ms[3].path);
    try std.testing.expectEqual(@as(usize, 3), ms[3].from);
}
