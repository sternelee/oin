//! Native color status emoji (`✅`, `❌`, `⬜`, `☑️`) rasterized once with
//! CoreText into premultiplied BGRA bitmaps.
//!
//! nanoui's macOS glyph atlas draws every glyph into an 8-bit alpha-only
//! context (`CGColorSpaceCreateDeviceGray`), so an opaque color-emoji tile
//! like `✅` loses its green fill and paints as a solid block. Rendering the
//! cluster ourselves into an sRGB bitmap keeps the real color emoji, as the
//! web client shows it.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const cf = struct {
    const CFIndex = isize;
    const CFStringRef = *opaque {};
    const CTFontRef = *opaque {};
    const CFAttributedStringRef = *opaque {};
    const CTLineRef = *opaque {};
    const CGContextRef = *opaque {};
    const CGColorSpaceRef = *opaque {};

    extern "c" fn CFStringCreateWithBytes(alloc: ?*anyopaque, bytes: [*]const u8, len: CFIndex, encoding: u32, external: bool) ?CFStringRef;
    extern "c" fn CFAttributedStringCreate(alloc: ?*anyopaque, s: CFStringRef, attrs: ?*anyopaque) ?CFAttributedStringRef;
    extern "c" fn CTFontCreateWithName(name: CFStringRef, size: f64, matrix: ?*const anyopaque) ?CTFontRef;
    extern "c" fn CTLineCreateWithAttributedString(s: CFAttributedStringRef) ?CTLineRef;
    extern "c" fn CTLineGetTypographicBounds(line: CTLineRef, ascent: ?*f64, descent: ?*f64, leading: ?*f64) f64;
    extern "c" fn CTLineDraw(line: CTLineRef, ctx: CGContextRef) void;
    extern "c" fn CGColorSpaceCreateDeviceRGB() ?CGColorSpaceRef;
    extern "c" fn CGBitmapContextCreate(data: ?*anyopaque, w: usize, h: usize, bpc: usize, bpr: usize, space: ?CGColorSpaceRef, info: u32) ?CGContextRef;
    extern "c" fn CGContextSetTextPosition(ctx: CGContextRef, x: f64, y: f64) void;
    extern "c" fn CGContextSetShouldAntialias(ctx: CGContextRef, v: bool) void;
    extern "c" fn CGContextRelease(ctx: CGContextRef) void;
    extern "c" fn CGColorSpaceRelease(space: CGColorSpaceRef) void;
    extern "c" fn CFRelease(ref: *anyopaque) void;
};

const side: u32 = 32; // 16pt at 2x
const bgra_premultiplied: u32 = 2 | (2 << 12); // PremultipliedFirst | ByteOrder32Little
const utf8: u32 = 0x08000100;

pub const Kind = enum { check, cross, empty };

const Slot = struct {
    initialized: bool = false,
    bytes: [side * side * 4]u8 = @splat(0),
    ok: bool = false,
};

var slots: [3]Slot = .{ .{}, .{}, .{} };

fn rasterize(kind: Kind) bool {
    if (builtin.os.tag != .macos) return false;
    const s = switch (kind) {
        .check => "✅",
        .cross => "❌",
        .empty => "⬜",
    };
    const slot = &slots[@backingInt(kind)];
    if (!slot.initialized) {
        slot.initialized = true;
        initSlot(slot, s);
    }
    return slot.ok;
}

fn initSlot(slot: *Slot, text: []const u8) void {
    const name = cf.CFStringCreateWithBytes(null, "Apple Color Emoji", 17, utf8, false) orelse return;
    defer cf.CFRelease(name);
    const font = cf.CTFontCreateWithName(name, 22, null) orelse return;
    defer cf.CFRelease(font);
    const str = cf.CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), utf8, false) orelse return;
    defer cf.CFRelease(str);
    const line = makeLine(font, str) orelse return;
    defer cf.CFRelease(line);
    const space = cf.CGColorSpaceCreateDeviceRGB() orelse return;
    defer cf.CGColorSpaceRelease(space);
    const ctx = cf.CGBitmapContextCreate(&slot.bytes, side, side, 8, side * 4, space, bgra_premultiplied) orelse return;
    defer cf.CGContextRelease(ctx);
    cf.CGContextSetShouldAntialias(ctx, true);
    var ascent: f64 = 0;
    _ = cf.CTLineGetTypographicBounds(line, &ascent, null, null);
    // Center the 22pt emoji inside the 32px (16pt@2x) canvas.
    cf.CGContextSetTextPosition(ctx, 4, 16 - ascent * 0.5);
    cf.CTLineDraw(line, ctx);
    slot.ok = true;
}

extern "c" fn CFDictionaryCreate(alloc: ?*anyopaque, keys: [*]const ?*const anyopaque, values: [*]const ?*const anyopaque, n: isize, kcb: ?*const anyopaque, vcb: ?*const anyopaque) ?*opaque {};
extern "c" const kCTFontAttributeName: cf.CFStringRef;
extern "c" const kCFTypeDictionaryKeyCallBacks: opaque {};
extern "c" const kCFTypeDictionaryValueCallBacks: opaque {};

fn makeLine(font: cf.CTFontRef, str: cf.CFStringRef) ?cf.CTLineRef {
    const keys = [_]?*const anyopaque{kCTFontAttributeName};
    const vals = [_]?*const anyopaque{font};
    const dict = CFDictionaryCreate(null, &keys, &vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return null;
    defer cf.CFRelease(dict);
    const attr = cf.CFAttributedStringCreate(null, str, dict) orelse return null;
    defer cf.CFRelease(attr);
    return cf.CTLineCreateWithAttributedString(attr);
}

/// Whether `cp` is a status emoji we can draw in full color.
pub fn kindOf(cp: u21) ?Kind {
    return switch (cp) {
        0x2705, 0x2611, 0x2714 => .check,
        0x274c, 0x2716 => .cross,
        0x2b1c, 0x25fb => .empty,
        else => null,
    };
}

pub fn draw(c: *ui.Context, kind: Kind, size: f32) void {
    if (rasterize(kind)) {
        const key = switch (kind) {
            .check => "emoji-2705",
            .cross => "emoji-274c",
            .empty => "emoji-2b1c",
        };
        _ = ui.image(c, .{
            .key = key,
            .source = .{ .pixels = .{ .bgra = &slots[@backingInt(kind)].bytes, .width = side, .height = side } },
            .box = .{ .w = size, .h = size },
            .scale = 2,
        });
    } else {
        // Non-macOS backends share the alpha-only atlas limitation; use
        // font-safe vector glyphs rather than blank color-emoji tiles.
        ui.text(c, switch (kind) {
            .check => "☑",
            .cross => "✕",
            .empty => "☐",
        }, .{ .size = size });
    }
}
