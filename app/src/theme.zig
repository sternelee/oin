//! The app's look: the same flat, quiet kuma-ui palette as oi's web client
//! (`web/src/styles.css`), translated to nanoui colors in light and dark.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Color = ui.Color;

pub const Look = struct {
    dark: bool,
    /// `--heading`: the darkest text, for titles and strong labels.
    heading: Color,
    theme: ui.Theme,
    /// The conversation's paper (`--bg`).
    paper: Color,
    /// Soft surface (`--bg-soft`), used for thinking hovers and footer strips.
    soft: Color,
    /// Sidebar, model rail and hovered rows (`--bg` / `--bg-muted`).
    sidebar: Color,
    hover: Color,
    /// A quiet card or tool header (`--bg`).
    raised: Color,
    /// Code blocks and user bubbles (`--code-bg` / `--bg-muted`).
    code: Color,
    /// Selected sidebar rows (`--primary-bg`).
    selected: Color,
    selected_text: Color,
    selected_hover: Color,
    /// User message bubble (`--bg-muted`).
    bubble: Color,
    bubble_line: Color,
    /// `--primary`, `--primary-text`, `--primary-bg`, `--primary-bg-soft`.
    primary: Color,
    primary_text: Color,
    accent_soft: Color,
    accent_softer: Color,
    ring: Color,
    /// Near-black (light) / near-white (dark) primary button (`--solid`).
    solid: Color,
    solid_hover: Color,
    solid_text: Color,
    /// Faint labels, timestamps and placeholders (`--faint`).
    faint: Color,
    line: Color,
    line_strong: Color,
    success: Color,
    warning: Color,
    warn_bg: Color,
    warn_line: Color,
    warn_text: Color,
    danger: Color,
    danger_bg: Color,
    danger_line: Color,
    add_bg: Color,
    del_bg: Color,
    /// Inline code pill (`rgb(0 0 0 / 0.03)` / `rgb(255 255 255 / 0.1)`).
    inline_code: Color,
    inline_code_line: Color,
};

pub const mark_svg = @embedFile("mark.svg");

/// The oi mark (ring, monolith, blue dot), fitted in a square of `size`.
pub fn mark(c: *ui.Context, look: Look, size: f32) void {
    _ = ui.svg(c, .{
        .key = "oi-mark",
        .bytes = mark_svg,
        .size = size,
        .width = size,
        .height = size,
        .current = look.heading,
    });
}

pub fn of(dark: bool) Look {
    if (dark) return .{
        .dark = true,
        .heading = Color.hex(0xf3f4f6),
        .theme = .{
            .dark = true,
            .background = Color.hex(0x111111),
            .surface = Color.hex(0x171717),
            .surface_hover = Color.hex(0x262626),
            .text = Color.hex(0xe5e7eb),
            .muted = Color.hex(0xa3a3a3),
            .border = Color.hex(0x262626),
            .accent = Color.hex(0x38bdf8),
            .accent_hover = Color.hex(0x7dd3fc),
            .accent_text = Color.hex(0x082f49),
            .track = Color.hex(0x262626),
            .knob = Color.hex(0xe5e7eb),
            .danger = Color.hex(0xf87171),
            .success = Color.hex(0x4ade80),
            .shadow = .{ .a = 0.45 },
        },
        .paper = Color.hex(0x111111),
        .soft = Color.hex(0x171717),
        .sidebar = Color.hex(0x111111),
        .hover = Color.hex(0x1f1f1f),
        .raised = Color.hex(0x141414),
        .code = Color.hex(0x1b1b1b),
        .selected = Color.hex(0x0c2a3f),
        .selected_text = Color.hex(0xbae6fd),
        .selected_hover = Color.hex(0x123651),
        .bubble = Color.hex(0x262626),
        .bubble_line = Color.hex(0x404040),
        .primary = Color.hex(0x38bdf8),
        .primary_text = Color.hex(0xbae6fd),
        .accent_soft = Color.hex(0x0c2a3f),
        .accent_softer = Color.hex(0x162029),
        .ring = Color.hex(0x38bdf8).alpha(0.45),
        .solid = Color.hex(0xf3f4f6),
        .solid_hover = Color.hex(0xffffff),
        .solid_text = Color.hex(0x111111),
        .faint = Color.hex(0x737373),
        .line = Color.hex(0x262626),
        .line_strong = Color.hex(0x404040),
        .success = Color.hex(0x4ade80),
        .warning = Color.hex(0xfbbf24),
        .warn_bg = Color.hex(0x2a1d10),
        .warn_line = Color.hex(0x5c3d18),
        .warn_text = Color.hex(0xfcd34d),
        .danger = Color.hex(0xf87171),
        .danger_bg = Color.hex(0x2a1616),
        .danger_line = Color.hex(0x5c2828),
        .add_bg = Color.hex(0x142a1c),
        .del_bg = Color.hex(0x2e1717),
        .inline_code = Color.hex(0x262626),
        .inline_code_line = Color.hex(0x333333),
    };
    return .{
        .dark = false,
        .heading = Color.hex(0x111827),
        .theme = .{
            .dark = false,
            .background = Color.hex(0xffffff),
            .surface = Color.hex(0xffffff),
            .surface_hover = Color.hex(0xf3f4f6),
            .text = Color.hex(0x2d3748),
            .muted = Color.hex(0x6b7280),
            .border = Color.hex(0xe5e7eb),
            .accent = Color.hex(0x0066e0),
            .accent_hover = Color.hex(0x0052b8),
            .accent_text = Color.white,
            .track = Color.hex(0xe5e7eb),
            .knob = Color.white,
            .danger = Color.hex(0xdc2626),
            .success = Color.hex(0x16a34a),
            .shadow = .{ .a = 0.08 },
        },
        .paper = Color.hex(0xffffff),
        .soft = Color.hex(0xf9fafb),
        .sidebar = Color.hex(0xffffff),
        .hover = Color.hex(0xf3f4f6),
        .raised = Color.hex(0xffffff),
        .code = Color.hex(0xf4f8fc),
        .selected = Color.hex(0xe0efff),
        .selected_text = Color.hex(0x0052a3),
        .selected_hover = Color.hex(0xd4e7ff),
        .bubble = Color.hex(0xf3f4f6),
        .bubble_line = Color.hex(0xd1d5db),
        .primary = Color.hex(0x0066e0),
        .primary_text = Color.hex(0x0052a3),
        .accent_soft = Color.hex(0xe0efff),
        .accent_softer = Color.hex(0xf2f8ff),
        .ring = Color.hex(0x3b82f6).alpha(0.35),
        .solid = Color.hex(0x1f2328),
        .solid_hover = Color.hex(0x32383f),
        .solid_text = Color.white,
        .faint = Color.hex(0x9ca3af),
        .line = Color.hex(0xe5e7eb),
        .line_strong = Color.hex(0xd1d5db),
        .success = Color.hex(0x16a34a),
        .warning = Color.hex(0xd97706),
        .warn_bg = Color.hex(0xfffbeb),
        .warn_line = Color.hex(0xfde68a),
        .warn_text = Color.hex(0x92400e),
        .danger = Color.hex(0xdc2626),
        .danger_bg = Color.hex(0xfef2f2),
        .danger_line = Color.hex(0xfecaca),
        .add_bg = Color.hex(0xdcfce7),
        .del_bg = Color.hex(0xfee2e2),
        .inline_code = Color.hex(0xf3f4f6),
        .inline_code_line = Color.hex(0xe5e7eb),
    };
}
