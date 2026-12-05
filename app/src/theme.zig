//! The app's look: oi's flat, quiet web palette in both appearances, with
//! the few extra surfaces a desktop conversation needs.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Color = ui.Color;

pub const Look = struct {
    theme: ui.Theme,
    /// The room outside the conversation.
    sidebar: Color,
    /// A row's tint while the pointer is over it.
    hover: Color,
    /// What the app draws on: the conversation's paper.
    paper: Color,
    /// A quiet panel: a tool call, the composer.
    raised: Color,
    /// A code block, a command, an inline detail.
    code: Color,
    /// The selected conversation in the sidebar.
    selected: Color,
    /// A user message's tint and edge.
    bubble: Color,
    bubble_line: Color,
    /// The accent at 9%, for a focus ring or a badge.
    accent_soft: Color,
    success: Color,
    warning: Color,
    danger: Color,
    /// A hairline that stays quiet in both modes.
    line: Color,
};

pub fn of(dark: bool) Look {
    if (dark) return .{
        .theme = .{
            .dark = true,
            .background = Color.hex(0x0f0f10),
            .surface = Color.hex(0x1a1a1d),
            .surface_hover = Color.hex(0x252529),
            .text = Color.hex(0xf4f4f5),
            .muted = Color.hex(0x9a9aa2),
            .border = Color.hex(0x2c2c31),
            .accent = Color.hex(0x5aa2ff),
            .accent_hover = Color.hex(0x7bb6ff),
            .accent_text = Color.hex(0x08111f),
            .track = Color.hex(0x2c2c31),
            .knob = Color.hex(0xf4f4f5),
            .danger = Color.hex(0xf87171),
            .success = Color.hex(0x4ade80),
            .shadow = .{ .a = 0.35 },
        },
        .sidebar = Color.hex(0x141416),
        .hover = Color.hex(0x232327),
        .paper = Color.hex(0x0f0f10),
        .raised = Color.hex(0x1a1a1d),
        .code = Color.hex(0x161619),
        .selected = Color.hex(0x25252a),
        .bubble = Color.hex(0x1b2b44),
        .bubble_line = Color.hex(0x294263),
        .accent_soft = Color.hex(0x16263c),
        .success = Color.hex(0x4ade80),
        .warning = Color.hex(0xfbbf24),
        .danger = Color.hex(0xf87171),
        .line = Color.hex(0x27272b),
    };
    return .{
        .theme = .{
            .dark = false,
            .background = Color.hex(0xfbfbfc),
            .surface = Color.hex(0xffffff),
            .surface_hover = Color.hex(0xf1f2f4),
            .text = Color.hex(0x18181b),
            .muted = Color.hex(0x71717a),
            .border = Color.hex(0xe4e4e7),
            .accent = Color.hex(0x2563eb),
            .accent_hover = Color.hex(0x1d4ed8),
            .accent_text = Color.white,
            .track = Color.hex(0xe4e4e7),
            .knob = Color.white,
            .danger = Color.hex(0xdc2626),
            .success = Color.hex(0x16a34a),
            .shadow = .{ .a = 0.10 },
        },
        .sidebar = Color.hex(0xf6f6f7),
        .hover = Color.hex(0xededf0),
        .paper = Color.hex(0xfbfbfc),
        .raised = Color.hex(0xffffff),
        .code = Color.hex(0xf4f4f5),
        .selected = Color.hex(0xe9e9ec),
        .bubble = Color.hex(0xf0f5ff),
        .bubble_line = Color.hex(0xd9e6ff),
        .accent_soft = Color.hex(0xeff4ff),
        .success = Color.hex(0x16a34a),
        .warning = Color.hex(0xd97706),
        .danger = Color.hex(0xdc2626),
        .line = Color.hex(0xececef),
    };
}
