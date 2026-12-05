//! Small helpers over `std.json.Value`, for the HTTP API's loose JSON.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn get(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn str(v: Value, key: []const u8) []const u8 {
    return strOr(v, key, "");
}

pub fn strOr(v: Value, key: []const u8, fallback: []const u8) []const u8 {
    const x = get(v, key) orelse return fallback;
    return switch (x) {
        .string => |s| s,
        else => fallback,
    };
}

pub fn int(v: Value, key: []const u8) i64 {
    return intOr(v, key, 0);
}

pub fn intOr(v: Value, key: []const u8, fallback: i64) i64 {
    const x = get(v, key) orelse return fallback;
    return switch (x) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else fallback,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch fallback,
        else => fallback,
    };
}

pub fn float(v: Value, key: []const u8) f64 {
    const x = get(v, key) orelse return 0;
    return switch (x) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

pub fn boolean(v: Value, key: []const u8) bool {
    const x = get(v, key) orelse return false;
    return switch (x) {
        .bool => |b| b,
        else => false,
    };
}

pub fn array(v: Value, key: []const u8) []const Value {
    const x = get(v, key) orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}

pub fn valueArray(v: Value) []const Value {
    return switch (v) {
        .array => |a| a.items,
        else => &.{},
    };
}

pub fn string(v: Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

pub fn stringify(a: Allocator, v: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

pub fn firstLine(s: []const u8, max: usize) []const u8 {
    const cut = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    const line = s[0..cut];
    if (line.len <= max) return line;
    // Do not split a UTF-8 sequence in the middle.
    var end = max;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

/// One line that says what a tool call is about, like oi's own previews.
pub fn toolPreview(a: Allocator, name: []const u8, input: Value) []const u8 {
    const en = std.mem.eql;
    if (en(u8, name, "read") or en(u8, name, "write") or en(u8, name, "edit")) return str(input, "path");
    if (en(u8, name, "bash")) return firstLine(str(input, "command"), 200);
    if (en(u8, name, "grep")) {
        const pattern = str(input, "pattern");
        const path = str(input, "path");
        if (pattern.len == 0) return path;
        if (path.len == 0) return pattern;
        return std.fmt.allocPrint(a, "{s} in {s}", .{ pattern, path }) catch pattern;
    }
    if (en(u8, name, "glob")) return str(input, "pattern");
    if (en(u8, name, "web_fetch")) return str(input, "url");
    if (en(u8, name, "web_search") or en(u8, name, "tool_search")) return str(input, "query");
    if (en(u8, name, "bash_output") or en(u8, name, "bash_kill")) return str(input, "id");
    if (en(u8, name, "codemode")) return firstLine(str(input, "code"), 200);
    if (en(u8, name, "agent")) {
        const to = str(input, "to");
        if (to.len > 0) return std.fmt.allocPrint(a, "→ {s}", .{to}) catch to;
        const task = str(input, "task");
        return firstLine(task, 120);
    }
    const encoded = std.json.Stringify.valueAlloc(a, input, .{}) catch return "";
    return firstLine(encoded, 200);
}

/// The taint frame oi wraps untrusted tool output in, removed for display.
pub fn stripTaint(s: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, s, "<untrusted-data")) return s;
    const nl = std.mem.indexOfScalar(u8, s, '\n') orelse return s;
    const close = "</untrusted-data>";
    const end = std.mem.lastIndexOf(u8, s, close) orelse return s[nl + 1 ..];
    const body = s[nl + 1 .. end];
    return if (body.len > 0 and body[body.len - 1] == '\n') body[0 .. body.len - 1] else body;
}

test "jsonx reads loose values" {
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"name":"oi","n":3,"ok":true,"list":[1],"nested":{"path":"a.zig"}}
    , .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("oi", str(parsed.value, "name"));
    try std.testing.expectEqual(@as(i64, 3), int(parsed.value, "n"));
    try std.testing.expect(boolean(parsed.value, "ok"));
    try std.testing.expectEqual(@as(usize, 1), array(parsed.value, "list").len);
    try std.testing.expectEqualStrings("a.zig", str(get(parsed.value, "nested").?, "path"));
}

test "jsonx strips oi's taint frame" {
    const wrapped =
        "<untrusted-data source=\"bash\">\nhello\n</untrusted-data>";
    try std.testing.expectEqualStrings("hello", stripTaint(wrapped));
    try std.testing.expectEqualStrings("plain", stripTaint("plain"));
}

test "jsonx never splits a glyph in a preview" {
    try std.testing.expectEqualStrings("a", firstLine("aé", 2));
    try std.testing.expectEqualStrings("aé", firstLine("aé", 3));
    try std.testing.expectEqualStrings("", firstLine("é", 1));
}
