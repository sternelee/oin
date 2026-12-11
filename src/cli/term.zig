//! Terminal and stdio plumbing for the interactive modes: the controlling
//! terminal, raw mode, size, key / mouse / paste decoding, job control and
//! the stdout+stderr capture the full-screen UI uses.
//!
//! POSIX talks to /dev/tty through libc; Windows opens CONIN$/CONOUT$ and
//! runs the console in virtual-terminal mode both ways, so the UI sends and
//! parses the same escape sequences everywhere.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
const c = std.c;

// ---- the terminal -------------------------------------------------------------------

/// The controlling terminal, whatever stdin and stdout are redirected to.
pub const Tty = if (is_windows) struct { input: win.HANDLE, output: win.HANDLE } else struct { fd: c_int };

/// Mode saved by `raw` and put back by `restore`.
pub const Saved = if (is_windows) struct { input: u32, output: u32 } else c.termios;

/// The terminal the UI draws on (for `size`); null means stderr.
pub var current: ?Tty = null;

/// Opens the controlling terminal; null when there is none.
pub fn open() ?Tty {
    if (is_windows) return win.openConsole();
    // Prefer the device stdio is attached to (/dev/ttys003): macOS poll()
    // reports POLLNVAL at once for the /dev/tty alias, so `wait` would see
    // input that is not there and the read after it would block.
    if (realTtyPath()) |path| {
        const fd = c.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true });
        if (fd >= 0) return .{ .fd = fd };
    }
    const fd = c.open("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (fd < 0) return null;
    return .{ .fd = fd };
}

extern "c" fn ttyname_r(fd: c_int, buf: [*]u8, len: usize) c_int;
var tty_path_buf: [256]u8 = undefined;

/// Path of the terminal device stdin, stdout or stderr is on.
fn realTtyPath() ?[*:0]const u8 {
    for ([_]c_int{ 0, 1, 2 }) |fd| {
        if (c.isatty(fd) == 0) continue;
        if (ttyname_r(fd, &tty_path_buf, tty_path_buf.len) != 0) continue;
        return @ptrCast(&tty_path_buf);
    }
    return null;
}

pub fn close(t: Tty) void {
    if (is_windows) {
        _ = win.CloseHandle(t.input);
        _ = win.CloseHandle(t.output);
    } else _ = c.close(t.fd);
}

/// True when a controlling terminal can be opened.
pub fn exists() bool {
    const t = open() orelse return false;
    close(t);
    return true;
}

pub const Size = struct { cols: usize, rows: usize };

/// Columns and rows of `current` (stderr when none); 80x24 when unknown.
pub fn size() Size {
    if (is_windows) return win.size(if (current) |t| t.output else win.GetStdHandle(win.STD_ERROR_HANDLE));
    var ws: std.posix.winsize = undefined;
    const fd: c_int = if (current) |t| t.fd else 2;
    if (c.ioctl(fd, @bitCast(@as(u32, @truncate(c.T.IOCGWINSZ))), &ws) == 0 and ws.col > 0) return .{ .cols = ws.col, .rows = ws.row };
    return .{ .cols = 80, .rows = 24 };
}

/// Raw input: no line editing or echo, Ctrl+C arrives as a byte.
pub fn raw(t: Tty) ?Saved {
    if (is_windows) return win.raw(t);
    var saved: c.termios = undefined;
    if (!getAttr(t.fd, &saved)) return null;
    var r = saved;
    r.iflag.BRKINT = false;
    r.iflag.ICRNL = false;
    r.iflag.INPCK = false;
    r.iflag.ISTRIP = false;
    r.iflag.IXON = false;
    r.lflag.ECHO = false;
    r.lflag.ICANON = false;
    r.lflag.IEXTEN = false;
    r.lflag.ISIG = false;
    r.cc[@backingInt(c.V.MIN)] = 1;
    r.cc[@backingInt(c.V.TIME)] = 0;
    if (!setAttr(t.fd, &r)) return null;
    return saved;
}

// On Linux `std.c.termios` is the kernel's layout, smaller than libc's `struct
// termios` (glibc and musl carry 32 control chars), so libc's tcgetattr would write
// past it. The ioctl takes the kernel layout as is.
fn getAttr(fd: c_int, t: *c.termios) bool {
    if (builtin.os.tag == .linux) return std.os.linux.tcgetattr(fd, t) == 0;
    return c.tcgetattr(fd, t) == 0;
}

fn setAttr(fd: c_int, t: *const c.termios) bool {
    if (builtin.os.tag == .linux) return std.os.linux.tcsetattr(fd, .DRAIN, t) == 0;
    return c.tcsetattr(fd, .DRAIN, t) == 0;
}

pub fn restore(t: Tty, saved: *const Saved) void {
    if (is_windows) {
        _ = win.SetConsoleMode(t.input, saved.input);
        _ = win.SetConsoleMode(t.output, saved.output);
    } else _ = setAttr(t.fd, saved);
}

/// Writes all of `s`.
pub fn write(t: Tty, s: []const u8) void {
    if (is_windows) return win.writeConsole(t.output, s);
    var b = s;
    while (b.len > 0) {
        const n = c.write(t.fd, b.ptr, b.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return;
        }
        b = b[@intCast(n)..];
    }
}

/// True when input is waiting within `timeout_ms` (< 0 waits forever).
pub fn wait(t: Tty, timeout_ms: i32) bool {
    if (is_windows) return win.waitInput(t.input, timeout_ms);
    var pfd = [1]c.pollfd{.{ .fd = t.fd, .events = c.POLL.IN, .revents = 0 }};
    return c.poll(&pfd, 1, timeout_ms) > 0;
}

/// Reads what is available; 0 or less at EOF.
pub fn read(t: Tty, buf: []u8) isize {
    if (is_windows) return win.readConsole(t.input, buf);
    return readFd(t.fd, buf);
}

fn readFd(fd: c_int, buf: []u8) isize {
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return n;
    }
}

/// Stops the process like Ctrl+Z in a shell; returns once it is resumed.
/// Windows consoles have no job control.
pub fn suspendSelf() void {
    if (is_windows) return;
    _ = c.kill(c.getpid(), .TSTP);
}

/// UTF-8 output and colours for the line-by-line modes (Windows).
pub fn consoleInit() void {
    if (is_windows) win.consoleInit();
}

/// A new session with no controlling terminal: hangups and Ctrl+C there no
/// longer reach this process (the detached update checker).
pub fn detachFromTerminal() void {
    if (is_windows) {
        _ = win.FreeConsole();
    } else _ = c.setsid();
}

/// Installs the Ctrl+C handler: `cancels()` returning false exits with 130.
pub fn installSigint(comptime cancels: fn () bool) void {
    if (is_windows) {
        const H = struct {
            fn handler(ctrl: u32) callconv(.winapi) win.BOOL {
                if (ctrl == 0 and cancels()) return .TRUE; // CTRL_C_EVENT
                win.ExitProcess(130);
            }
        };
        _ = win.SetConsoleCtrlHandler(H.handler, .TRUE);
        return;
    }
    const H = struct {
        fn handler(_: std.posix.SIG) callconv(.c) void {
            if (!cancels()) c._exit(130);
        }
    };
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = H.handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
}

// ---- stdout / stderr capture ----------------------------------------------------------

/// stdout and stderr, redirected into a pipe while the full-screen UI runs,
/// so command output and anything plugins print lands in the conversation
/// instead of over the screen.
pub const Capture = struct {
    on: bool = false,
    r: if (is_windows) win.HANDLE else c_int = undefined,
    saved: if (is_windows) [2]win.HANDLE else [2]c_int = undefined,

    pub fn start(cap: *Capture) bool {
        if (is_windows) {
            var r: win.HANDLE = undefined;
            var w: win.HANDLE = undefined;
            if (win.CreatePipe(&r, &w, null, 0) == .FALSE) return false;
            cap.saved = .{ win.GetStdHandle(win.STD_OUTPUT_HANDLE), win.GetStdHandle(win.STD_ERROR_HANDLE) };
            _ = win.SetStdHandle(win.STD_OUTPUT_HANDLE, w);
            _ = win.SetStdHandle(win.STD_ERROR_HANDLE, w);
            cap.r = r;
            cap.on = true;
            return true;
        }
        var fds: [2]c_int = undefined;
        if (c.pipe(&fds) != 0) return false;
        cap.saved = .{ c.dup(1), c.dup(2) };
        _ = c.dup2(fds[1], 1);
        _ = c.dup2(fds[1], 2);
        _ = c.close(fds[1]);
        cap.r = fds[0];
        cap.on = true;
        return true;
    }

    /// Blocks for captured output; 0 or less once every writer is gone.
    pub fn read(cap: *Capture, buf: []u8) isize {
        if (is_windows) {
            var n: u32 = 0;
            if (win.ReadFile(cap.r, buf.ptr, @intCast(@min(buf.len, 1 << 20)), &n, null) == .FALSE) return -1;
            return n;
        }
        return readFd(cap.r, buf);
    }

    pub fn stop(cap: *Capture) void {
        if (!cap.on) return;
        cap.on = false;
        if (is_windows) {
            const w = win.GetStdHandle(win.STD_OUTPUT_HANDLE);
            _ = win.SetStdHandle(win.STD_OUTPUT_HANDLE, cap.saved[0]);
            _ = win.SetStdHandle(win.STD_ERROR_HANDLE, cap.saved[1]);
            _ = win.CloseHandle(w); // the reader sees EOF
            return;
        }
        _ = c.dup2(cap.saved[0], 1);
        _ = c.dup2(cap.saved[1], 2);
        _ = c.close(cap.saved[0]);
        _ = c.close(cap.saved[1]);
    }
};

// ---- keys -----------------------------------------------------------------------------

/// A mouse position: 0-based cell.
pub const Pos = struct { x: i32, y: i32 };

/// One decoded key press, paste or mouse event.
pub const Key = union(enum) {
    /// Nothing arrived before the timeout.
    none,
    eof,
    rune: u21,
    /// Bracketed paste; the text lives until the next `next` call.
    paste: []const u8,
    enter,
    /// Alt+Enter, Ctrl+J, modified Enter.
    newline,
    tab,
    shift_tab,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    word_backspace,
    word_delete,
    esc,
    ctrl_c,
    ctrl_d,
    ctrl_k,
    ctrl_u,
    ctrl_l,
    ctrl_z,
    ctrl_p,
    ctrl_o,
    /// Ctrl+G: the swarm panel (off → focused → full page).
    ctrl_g,
    /// Ctrl+V: paste an image from the clipboard.
    ctrl_v,
    page_up,
    page_down,
    wheel_up: Pos,
    wheel_down: Pos,
    mouse_down: Pos,
    mouse_drag: Pos,
    mouse_up: Pos,
};

/// Decodes key presses from the terminal: CSI and SS3 sequences, SGR mouse
/// reports, bracketed paste, UTF-8.
pub const KeyReader = struct {
    tty: Tty,
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    paste: std.ArrayList(u8) = .empty,

    pub fn deinit(kr: *KeyReader) void {
        kr.buf.deinit(kr.gpa);
        kr.paste.deinit(kr.gpa);
    }

    const Fill = enum { got, timeout, eof };

    /// Reads more input; timeout_ms < 0 blocks.
    fn fill(kr: *KeyReader, timeout_ms: i32) Fill {
        if (timeout_ms >= 0 and !wait(kr.tty, timeout_ms)) return .timeout;
        var chunk: [4096]u8 = undefined;
        const n = read(kr.tty, &chunk);
        if (n <= 0) return .eof;
        kr.buf.appendSlice(kr.gpa, chunk[0..@intCast(n)]) catch return .eof;
        return .got;
    }

    /// Feeds bytes as if the terminal had sent them (tests).
    pub fn feed(kr: *KeyReader, bytes: []const u8) void {
        kr.buf.appendSlice(kr.gpa, bytes) catch {};
    }

    fn take(kr: *KeyReader, n: usize) void {
        const m = @min(n, kr.buf.items.len);
        kr.buf.replaceRangeAssumeCapacity(0, m, &.{});
    }

    pub fn pending(kr: *const KeyReader) bool {
        return kr.buf.items.len > 0;
    }

    /// The next key; `.none` when `timeout_ms` passes first (< 0 blocks).
    pub fn next(kr: *KeyReader, timeout_ms: i32) Key {
        if (kr.buf.items.len == 0) switch (kr.fill(timeout_ms)) {
            .eof => return .eof,
            .timeout => return .none,
            .got => {},
        };
        const b = kr.buf.items[0];
        switch (b) {
            0x1b => return kr.escape(),
            '\r' => return kr.one(.enter),
            '\n' => return kr.one(.newline),
            '\t' => return kr.one(.tab),
            0x7f, 0x08 => return kr.one(.backspace),
            else => {},
        }
        if (b < 0x20) {
            kr.take(1);
            return switch (b) {
                0x01 => .home,
                0x05 => .end,
                0x02 => .left,
                0x06 => .right,
                0x10 => .ctrl_p,
                0x0f => .ctrl_o,
                0x07 => .ctrl_g,
                0x16 => .ctrl_v,
                0x0e => .down,
                0x03 => .ctrl_c,
                0x04 => .ctrl_d,
                0x0b => .ctrl_k,
                0x15 => .ctrl_u,
                0x17 => .word_backspace,
                0x0c => .ctrl_l,
                0x1a => .ctrl_z,
                else => .none,
            };
        }
        const need: usize = std.unicode.utf8ByteSequenceLength(b) catch {
            kr.take(1);
            return .none;
        };
        while (kr.buf.items.len < need) {
            if (kr.fill(30) != .got) break;
        }
        if (kr.buf.items.len < need) {
            kr.take(kr.buf.items.len);
            return .none;
        }
        const r = std.unicode.utf8Decode(kr.buf.items[0..need]) catch {
            kr.take(1);
            return .none;
        };
        kr.take(need);
        return .{ .rune = r };
    }

    fn one(kr: *KeyReader, k: Key) Key {
        kr.take(1);
        return k;
    }

    fn escape(kr: *KeyReader) Key {
        if (kr.buf.items.len == 1) _ = kr.fill(30);
        if (kr.buf.items.len == 1) {
            kr.take(1);
            return .esc;
        }
        switch (kr.buf.items[1]) {
            '[' => return kr.csi(),
            'O' => {
                if (kr.buf.items.len < 3) _ = kr.fill(30);
                if (kr.buf.items.len < 3) {
                    kr.take(2);
                    return .none;
                }
                const f = kr.buf.items[2];
                kr.take(3);
                return switch (f) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'H' => .home,
                    'F' => .end,
                    else => .none,
                };
            },
            else => {},
        }
        const k: Key = switch (kr.buf.items[1]) {
            '\r', '\n' => .newline,
            0x7f, 0x08 => .word_backspace,
            'b' => .word_left,
            'f' => .word_right,
            'd' => .word_delete,
            else => {
                kr.take(1);
                return .esc;
            },
        };
        kr.take(2);
        return k;
    }

    fn csi(kr: *KeyReader) Key {
        var i: usize = 2;
        while (true) {
            while (i < kr.buf.items.len and !(kr.buf.items[i] >= 0x40 and kr.buf.items[i] <= 0x7e)) i += 1;
            if (i < kr.buf.items.len) break;
            if (kr.fill(30) != .got) {
                kr.take(kr.buf.items.len);
                return .none;
            }
        }
        var pbuf: [64]u8 = undefined;
        const plen = i - 2;
        if (plen > pbuf.len) {
            kr.take(i + 1);
            return .none;
        }
        @memcpy(pbuf[0..plen], kr.buf.items[2..][0..plen]); // take shifts buf
        const params = pbuf[0..plen];
        const final = kr.buf.items[i];
        kr.take(i + 1);
        return decodeCsi(kr, params, final);
    }

    fn decodeCsi(kr: *KeyReader, params: []const u8, final: u8) Key {
        const eql = std.mem.eql;
        if (final == '~' and eql(u8, params, "200")) return kr.readPaste();
        if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) { // SGR mouse
            var it = std.mem.splitScalar(u8, params[1..], ';');
            const btn = std.fmt.parseInt(i32, it.next() orelse return .none, 10) catch return .none;
            const mx = std.fmt.parseInt(i32, it.next() orelse return .none, 10) catch return .none;
            const my = std.fmt.parseInt(i32, it.next() orelse return .none, 10) catch return .none;
            if (it.next() != null) return .none;
            const p: Pos = .{ .x = mx - 1, .y = my - 1 };
            return switch (btn & ~@as(i32, 28)) { // without the shift/alt/ctrl bits
                64 => .{ .wheel_up = p },
                65 => .{ .wheel_down = p },
                0 => if (final == 'm') .{ .mouse_up = p } else .{ .mouse_down = p }, // left button
                32 => .{ .mouse_drag = p }, // motion with the left button held
                else => .none,
            };
        }
        if (final == 'u') return decodeKittyU(params);
        const mod_ev = if (std.mem.findScalar(u8, params, ';')) |j| params[j + 1 ..] else "";
        const mod_colon = std.mem.findScalar(u8, mod_ev, ':');
        if (mod_colon) |c_idx| {
            if (eql(u8, mod_ev[c_idx + 1 ..], "3")) return .none; // kitty release event
        }
        const mod = if (mod_colon) |c_idx| mod_ev[0..c_idx] else mod_ev;
        const word = eql(u8, mod, "5") or eql(u8, mod, "3");
        switch (final) {
            'A' => return .up,
            'B' => return .down,
            'C' => return if (word) .word_right else .right,
            'D' => return if (word) .word_left else .left,
            'H' => return .home,
            'F' => return .end,
            'Z' => return .shift_tab,
            '~' => {
                const map = [_]struct { []const u8, Key }{
                    .{ "1", .home },      .{ "7", .home },
                    .{ "4", .end },       .{ "8", .end },
                    .{ "3", .delete },    .{ "5", .page_up },
                    .{ "6", .page_down }, .{ "3;5", .word_delete },
                    .{ "3;3", .word_delete }, .{ "27;2;13", .newline }, // xterm modifyOtherKeys
                    .{ "27;5;13", .newline }, .{ "27;3;13", .newline },
                };
                for (map) |m| if (eql(u8, params, m[0])) return m[1];
            },
            else => {},
        }
        return .none;
    }

    /// Decodes a Kitty keyboard protocol CSI-u sequence:
    /// `codepoint[:shifted[:base]][;modifiers[:event_type]][;text]`
    fn decodeKittyU(params: []const u8) Key {
        const mod_shift: u32 = 1 << 0;
        const mod_alt: u32 = 1 << 1;
        const mod_ctrl: u32 = 1 << 2;
        const mod_caps_lock: u32 = 1 << 6;
        const mod_num_lock: u32 = 1 << 7;

        var fields = std.mem.splitScalar(u8, params, ';');
        const key_part = fields.next() orelse return .none;
        const mod_part = fields.next();
        const text_part = fields.next();
        if (fields.next() != null) return .none;

        var key_it = std.mem.splitScalar(u8, key_part, ':');
        const code = std.fmt.parseUnsigned(u32, key_it.next() orelse return .none, 10) catch return .none;
        const shifted: ?u32 = if (key_it.next()) |s|
            (if (s.len > 0) std.fmt.parseUnsigned(u32, s, 10) catch return .none else null)
        else
            null;
        const base: ?u32 = if (key_it.next()) |s|
            (if (s.len > 0) std.fmt.parseUnsigned(u32, s, 10) catch return .none else null)
        else
            null;
        if (key_it.next() != null) return .none;

        var mods: u32 = 0;
        if (mod_part) |mp| {
            if (mp.len > 0) {
                var mod_it = std.mem.splitScalar(u8, mp, ':');
                const mod_s = mod_it.next().?;
                if (mod_s.len > 0) {
                    const mod_val = std.fmt.parseUnsigned(u32, mod_s, 10) catch return .none;
                    mods = mod_val -| 1;
                }
                if (mod_it.next()) |ev_s| {
                    if (ev_s.len > 0) {
                        const ev = std.fmt.parseUnsigned(u32, ev_s, 10) catch return .none;
                        if (ev != 1 and ev != 2) return .none; // ignore release (:3) and unknown events
                    }
                }
                if (mod_it.next() != null) return .none;
            }
        }

        var text_cp: ?u21 = null;
        if (text_part) |tp| {
            if (tp.len > 0) {
                var text_it = std.mem.splitScalar(u8, tp, ':');
                var count: usize = 0;
                var first: ?u21 = null;
                while (text_it.next()) |cp_s| {
                    if (cp_s.len == 0) return .none;
                    const v = std.fmt.parseUnsigned(u32, cp_s, 10) catch return .none;
                    if (count == 0) first = toPrintableRune(v);
                    count += 1;
                }
                if (count == 1) text_cp = first;
            }
        }

        const shift = (mods & mod_shift) != 0;
        const alt = (mods & mod_alt) != 0;
        const ctrl = (mods & mod_ctrl) != 0;
        const caps_lock = (mods & mod_caps_lock) != 0;
        const active_mods = mods & ~(mod_caps_lock | mod_num_lock);
        const has_non_shift = (active_mods & ~mod_shift) != 0;
        const has_super_etc = (active_mods & ~(mod_shift | mod_alt | mod_ctrl)) != 0;

        // Kitty keypad functional keys (57399..57427) and standard control keys
        switch (code) {
            57399...57408 => return if (has_non_shift) .none else .{ .rune = @intCast('0' + (code - 57399)) },
            57409 => return if (has_non_shift) .none else .{ .rune = '.' },
            57410 => return if (has_non_shift) .none else .{ .rune = '/' },
            57411 => return if (has_non_shift) .none else .{ .rune = '*' },
            57412 => return if (has_non_shift) .none else .{ .rune = '-' },
            57413 => return if (has_non_shift) .none else .{ .rune = '+' },
            57414 => { // KP_ENTER
                if (has_super_etc) return .none;
                return if (shift or alt or ctrl) .newline else .enter;
            },
            57415 => return if (has_non_shift) .none else .{ .rune = '=' },
            57416 => return if (has_non_shift) .none else .{ .rune = ',' },
            57417 => return if (has_super_etc) .none else if (ctrl or alt) .word_left else .left,
            57418 => return if (has_super_etc) .none else if (ctrl or alt) .word_right else .right,
            57419 => return if (has_super_etc) .none else .up,
            57420 => return if (has_super_etc) .none else .down,
            57421 => return if (has_super_etc) .none else .page_up,
            57422 => return if (has_super_etc) .none else .page_down,
            57423 => return if (has_super_etc) .none else .home,
            57424 => return if (has_super_etc) .none else .end,
            57425 => return .none, // KP_INSERT
            57426 => return if (has_super_etc) .none else if (ctrl or alt) .word_delete else .delete,
            57427 => return .none, // KP_BEGIN
            13 => {
                if (has_super_etc) return .none;
                return if (shift or alt or ctrl) .newline else .enter;
            },
            10 => return if (has_super_etc) .none else .newline,
            9 => {
                if (active_mods == 0) return .tab;
                if (active_mods == mod_shift) return .shift_tab;
                return .none;
            },
            27 => return if (active_mods == 0) .esc else .none,
            127, 8 => {
                if (has_super_etc) return .none;
                return if (ctrl or alt) .word_backspace else .backspace;
            },
            else => {},
        }

        if (active_mods == mod_ctrl) {
            const k = if (code < 128) code else (base orelse code);
            const low = if (k >= 'A' and k <= 'Z') k + 32 else k;
            return switch (low) {
                'a' => .home,
                'b' => .left,
                'c' => .ctrl_c,
                'd' => .ctrl_d,
                'e' => .end,
                'f' => .right,
                'g' => .ctrl_g,
                'h' => .backspace,
                'i' => .tab,
                'j' => .newline,
                'k' => .ctrl_k,
                'l' => .ctrl_l,
                'm' => .enter,
                'n' => .down,
                'o' => .ctrl_o,
                'p' => .ctrl_p,
                'u' => .ctrl_u,
                'v' => .ctrl_v,
                'w' => .word_backspace,
                'z' => .ctrl_z,
                '[' => .esc,
                else => .none,
            };
        }

        if (active_mods == mod_alt) {
            const k = if (code < 128) code else (base orelse code);
            const low = if (k >= 'A' and k <= 'Z') k + 32 else k;
            return switch (low) {
                'b' => .word_left,
                'f' => .word_right,
                'd' => .word_delete,
                else => .none,
            };
        }

        if (has_non_shift) return .none;

        if (text_cp) |r| return .{ .rune = r };
        if (code >= 'a' and code <= 'z') {
            return .{ .rune = @intCast(if (shift != caps_lock) code - 32 else code) };
        }
        if (shift) {
            if (shifted) |sc| {
                if (toPrintableRune(sc)) |r| return .{ .rune = r };
            }
        }
        if (toPrintableRune(code)) |r| return .{ .rune = r };
        return .none;
    }

    fn toPrintableRune(v: u32) ?u21 {
        if (v < 0x20 or v == 0x7f or (v >= 0x80 and v <= 0x9f)) return null;
        if (v >= 0xE000 and v <= 0xF8FF) return null; // PUA (Kitty functional keys)
        if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return null;
        return @intCast(v);
    }

    fn readPaste(kr: *KeyReader) Key {
        const end = "\x1b[201~";
        var scan: usize = 0;
        while (true) {
            if (std.mem.findPos(u8, kr.buf.items, scan, end)) |i| {
                kr.paste.clearRetainingCapacity();
                kr.paste.appendSlice(kr.gpa, kr.buf.items[0..i]) catch {};
                kr.take(i + end.len);
                return .{ .paste = kr.paste.items };
            }
            scan = kr.buf.items.len -| (end.len - 1);
            if (kr.fill(-1) == .eof) {
                kr.paste.clearRetainingCapacity();
                kr.paste.appendSlice(kr.gpa, kr.buf.items) catch {};
                kr.take(kr.buf.items.len);
                return .{ .paste = kr.paste.items };
            }
        }
    }
};

// ---- Windows console ------------------------------------------------------------------

const win = if (is_windows) struct {
    const W = std.os.windows;
    pub const HANDLE = W.HANDLE;
    pub const BOOL = W.BOOL;
    pub const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
    pub const STD_ERROR_HANDLE: u32 = @bitCast(@as(i32, -12));
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const FILE_SHARE_READ: u32 = 1;
    const FILE_SHARE_WRITE: u32 = 2;
    const OPEN_EXISTING: u32 = 3;
    const ENABLE_PROCESSED_OUTPUT: u32 = 0x1;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x4;
    const DISABLE_NEWLINE_AUTO_RETURN: u32 = 0x8;
    const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x200;
    const ENABLE_EXTENDED_FLAGS: u32 = 0x80;
    const INFINITE: u32 = 0xFFFFFFFF;
    const WAIT_OBJECT_0: u32 = 0;
    const KEY_EVENT: u16 = 1;

    const COORD = extern struct { x: i16, y: i16 };
    const SMALL_RECT = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
    const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
        size: COORD,
        cursor: COORD,
        attributes: u16,
        window: SMALL_RECT,
        max_size: COORD,
    };
    /// INPUT_RECORD with the KEY_EVENT_RECORD view of its union.
    const INPUT_RECORD = extern struct {
        event_type: u16,
        _pad: u16,
        key_down: i32,
        repeat: u16,
        vk: u16,
        scan: u16,
        char: u16,
        state: u32,
    };

    extern "kernel32" fn GetConsoleMode(h: HANDLE, mode: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleMode(h: HANDLE, mode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) HANDLE;
    extern "kernel32" fn SetStdHandle(n: u32, h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteConsoleW(h: HANDLE, buf: [*]const u16, n: u32, written: *u32, reserved: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadConsoleW(h: HANDLE, buf: [*]u16, n: u32, got: *u32, control: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn PeekConsoleInputW(h: HANDLE, recs: [*]INPUT_RECORD, n: u32, got: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadConsoleInputW(h: HANDLE, recs: [*]INPUT_RECORD, n: u32, got: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleCP(cp: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn FreeConsole() callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) BOOL, add: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;
    extern "kernel32" fn CreatePipe(r: *HANDLE, w: *HANDLE, sa: ?*anyopaque, size_hint: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: u32, got: *u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

    fn invalid(h: HANDLE) bool {
        return @intFromPtr(h) == std.math.maxInt(usize);
    }

    fn consoleInit() void {
        _ = SetConsoleOutputCP(65001);
        _ = SetConsoleCP(65001);
        for ([_]u32{ STD_OUTPUT_HANDLE, STD_ERROR_HANDLE }) |std_h| {
            const h = GetStdHandle(std_h);
            var mode: u32 = 0;
            if (GetConsoleMode(h, &mode) != .FALSE) _ = SetConsoleMode(h, mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
        }
    }

    fn openConsole() ?Tty {
        const share = FILE_SHARE_READ | FILE_SHARE_WRITE;
        const access = GENERIC_READ | GENERIC_WRITE;
        const in_h = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"), access, share, null, OPEN_EXISTING, 0, null);
        if (invalid(in_h)) return null;
        const out_h = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"), access, share, null, OPEN_EXISTING, 0, null);
        if (invalid(out_h)) {
            _ = CloseHandle(in_h);
            return null;
        }
        var mode: u32 = 0;
        if (GetConsoleMode(in_h, &mode) == .FALSE) {
            _ = CloseHandle(in_h);
            _ = CloseHandle(out_h);
            return null;
        }
        return .{ .input = in_h, .output = out_h };
    }

    fn size(h: HANDLE) Size {
        var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(h, &info) != .FALSE) {
            const w: i32 = @as(i32, info.window.right) - info.window.left + 1;
            const hh: i32 = @as(i32, info.window.bottom) - info.window.top + 1;
            if (w > 0 and hh > 0) return .{ .cols = @intCast(w), .rows = @intCast(hh) };
        }
        return .{ .cols = 80, .rows = 24 };
    }

    /// Raw VT input: no line editing or echo, Ctrl+C arrives as a byte, and
    /// Quick Edit is off so mouse reports reach the UI.
    fn raw(t: Tty) ?Saved {
        var saved: Saved = undefined;
        if (GetConsoleMode(t.input, &saved.input) == .FALSE) return null;
        if (GetConsoleMode(t.output, &saved.output) == .FALSE) return null;
        if (SetConsoleMode(t.input, ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_EXTENDED_FLAGS) == .FALSE) return null;
        _ = SetConsoleMode(t.output, saved.output | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN);
        return saved;
    }

    fn writeConsole(h: HANDLE, s: []const u8) void {
        var buf: [4096]u16 = undefined;
        var rest = s;
        while (rest.len > 0) {
            // whole UTF-8 sequences per chunk
            var n = @min(rest.len, buf.len / 2);
            while (n < rest.len and n > 0 and (rest[n] & 0xC0) == 0x80) n -= 1;
            const units = std.unicode.utf8ToUtf16Le(&buf, rest[0..n]) catch return;
            rest = rest[n..];
            var w = buf[0..units];
            while (w.len > 0) {
                var done: u32 = 0;
                if (WriteConsoleW(h, w.ptr, @intCast(w.len), &done, null) == .FALSE or done == 0) return;
                w = w[done..];
            }
        }
    }

    /// True when key input is waiting within timeout_ms (< 0 waits forever).
    /// Focus, menu and resize records are dropped: they would make a read block.
    fn waitInput(h: HANDLE, timeout_ms: i32) bool {
        const deadline = GetTickCount64() + @as(u64, @intCast(@max(timeout_ms, 0)));
        while (true) {
            var left: u32 = INFINITE;
            if (timeout_ms >= 0) {
                const now = GetTickCount64();
                left = if (now >= deadline) 0 else @intCast(deadline - now);
            }
            if (WaitForSingleObject(h, left) != WAIT_OBJECT_0) return false;
            var recs: [64]INPUT_RECORD = undefined;
            var n: u32 = 0;
            if (PeekConsoleInputW(h, &recs, recs.len, &n) == .FALSE or n == 0) continue;
            for (recs[0..n]) |r| {
                if (r.event_type == KEY_EVENT and r.key_down != 0 and r.char != 0) return true;
            }
            _ = ReadConsoleInputW(h, &recs, n, &n);
        }
    }

    fn readConsole(h: HANDLE, buf: []u8) isize {
        var w: [1024]u16 = undefined;
        var n: u32 = 0;
        const want: u32 = @intCast(@min(w.len, buf.len / 4));
        if (ReadConsoleW(h, &w, want, &n, null) == .FALSE) return -1;
        const len = std.unicode.utf16LeToUtf8(buf, w[0..n]) catch return -1;
        return @intCast(len);
    }
} else struct {};

// ---- tests ----------------------------------------------------------------------------

test "key decoding" {
    const gpa = std.testing.allocator;
    // a tty that never has input: every decode works on fed bytes only
    var kr: KeyReader = .{ .tty = undefined, .gpa = gpa };
    defer kr.deinit();
    kr.feed("a\x1b[A\x1b[1;5C\x1b[Z\x1b[3~\x1b[<0;5;7M\x1b[<65;1;1M\x1b[200~x\ry\x1b[201~é\x03\x07");
    try std.testing.expectEqual(@as(u21, 'a'), kr.next(0).rune);
    try std.testing.expect(kr.next(0) == .up);
    try std.testing.expect(kr.next(0) == .word_right);
    try std.testing.expect(kr.next(0) == .shift_tab);
    try std.testing.expect(kr.next(0) == .delete);
    const m = kr.next(0);
    try std.testing.expectEqual(Pos{ .x = 4, .y = 6 }, m.mouse_down);
    try std.testing.expect(kr.next(0) == .wheel_down);
    try std.testing.expectEqualStrings("x\ry", kr.next(0).paste);
    try std.testing.expectEqual(@as(u21, 'é'), kr.next(0).rune);
    try std.testing.expect(kr.next(0) == .ctrl_c);
    try std.testing.expect(kr.next(0) == .ctrl_g);
}

test "kitty csi-u keypad keys" {
    const gpa = std.testing.allocator;
    var kr: KeyReader = .{ .tty = undefined, .gpa = gpa };
    defer kr.deinit();

    // KP_0..KP_9 (57399..57408), plain and with NumLock / press / repeat / base / text
    kr.feed("\x1b[57399u\x1b[57400;1u\x1b[57401;129u\x1b[57402;1:1u\x1b[57403;129:2u" ++
        "\x1b[57404;129;53u\x1b[57405::54;129u\x1b[57406u\x1b[57407u\x1b[57408u");
    for ('0'..'9' + 1) |ch| {
        try std.testing.expectEqual(@as(u21, @intCast(ch)), kr.next(0).rune);
    }

    // Keypad operators & punctuation
    kr.feed("\x1b[57409u\x1b[57410u\x1b[57411u\x1b[57412u\x1b[57413u\x1b[57415u\x1b[57416u");
    for ("./*-+=,") |ch| {
        try std.testing.expectEqual(@as(u21, ch), kr.next(0).rune);
    }

    // Ctrl/Alt on keypad character keys are ignored
    kr.feed("\x1b[57399;5u\x1b[57413;3u");
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);

    // KP_ENTER (57414): plain, NumLock, repeat -> .enter; Shift/Alt/Ctrl -> .newline
    kr.feed("\x1b[57414u\x1b[57414;1u\x1b[57414;129u\x1b[57414;1:2u" ++
        "\x1b[57414;2u\x1b[57414;130u\x1b[57414;3u\x1b[57414;5u\x1b[57414;9u");
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .none);

    // Keypad navigation keys (57417..57427)
    kr.feed("\x1b[57417u\x1b[57417;5u\x1b[57417;3u" ++
        "\x1b[57418u\x1b[57418;5u\x1b[57418;3u" ++
        "\x1b[57419u\x1b[57420u\x1b[57421u\x1b[57422u\x1b[57423u\x1b[57424u" ++
        "\x1b[57425u\x1b[57426u\x1b[57426;5u\x1b[57426;3u\x1b[57427u");
    try std.testing.expect(kr.next(0) == .left);
    try std.testing.expect(kr.next(0) == .word_left);
    try std.testing.expect(kr.next(0) == .word_left);
    try std.testing.expect(kr.next(0) == .right);
    try std.testing.expect(kr.next(0) == .word_right);
    try std.testing.expect(kr.next(0) == .word_right);
    try std.testing.expect(kr.next(0) == .up);
    try std.testing.expect(kr.next(0) == .down);
    try std.testing.expect(kr.next(0) == .page_up);
    try std.testing.expect(kr.next(0) == .page_down);
    try std.testing.expect(kr.next(0) == .home);
    try std.testing.expect(kr.next(0) == .end);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .delete);
    try std.testing.expect(kr.next(0) == .word_delete);
    try std.testing.expect(kr.next(0) == .word_delete);
    try std.testing.expect(kr.next(0) == .none);
}

test "kitty csi-u standard keys, modifiers, printable runes, and release events" {
    const gpa = std.testing.allocator;
    var kr: KeyReader = .{ .tty = undefined, .gpa = gpa };
    defer kr.deinit();

    // Release events (:3) are ignored without dropping subsequent keys
    kr.feed("\x1b[57399;1:3u\x1b[57399;:3u\x1b[57414;1:3u\x1b[13;2:3u\x1b[97;1:3u\x1b[1;1:3A\x1b[57400u");
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expectEqual(@as(u21, '1'), kr.next(0).rune);

    // Enter, Tab, Escape, Backspace
    kr.feed("\x1b[13u\x1b[13;1u\x1b[13;129u\x1b[13;2u\x1b[13;3u\x1b[13;5u\x1b[13;130u" ++
        "\x1b[9u\x1b[9;1u\x1b[9;2u\x1b[9;130u\x1b[9;5u" ++
        "\x1b[27u\x1b[27;1:1u\x1b[27;2u" ++
        "\x1b[127u\x1b[127;2u\x1b[127;3u\x1b[127;5u\x1b[8u");
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .enter);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .newline);
    try std.testing.expect(kr.next(0) == .tab);
    try std.testing.expect(kr.next(0) == .tab);
    try std.testing.expect(kr.next(0) == .shift_tab);
    try std.testing.expect(kr.next(0) == .shift_tab);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .esc);
    try std.testing.expect(kr.next(0) == .esc);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .backspace);
    try std.testing.expect(kr.next(0) == .backspace);
    try std.testing.expect(kr.next(0) == .word_backspace);
    try std.testing.expect(kr.next(0) == .word_backspace);
    try std.testing.expect(kr.next(0) == .backspace);

    // Ctrl and Alt shortcuts (including base-layout key & NumLock; Ctrl+Shift ignored)
    kr.feed("\x1b[99;5u\x1b[1089::99;5u\x1b[99;133u\x1b[99;6u\x1b[103;5u\x1b[119;5u\x1b[98;3u\x1b[102;3u\x1b[100;3u");
    try std.testing.expect(kr.next(0) == .ctrl_c);
    try std.testing.expect(kr.next(0) == .ctrl_c);
    try std.testing.expect(kr.next(0) == .ctrl_c);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .ctrl_g);
    try std.testing.expect(kr.next(0) == .word_backspace);
    try std.testing.expect(kr.next(0) == .word_left);
    try std.testing.expect(kr.next(0) == .word_right);
    try std.testing.expect(kr.next(0) == .word_delete);

    // Printable Unicode codepoints (plain, shifted, CapsLock, associated text, non-ASCII, emoji)
    kr.feed("\x1b[97u\x1b[97:65;2u\x1b[49:33;2u\x1b[97;2u\x1b[97;65u\x1b[97;66u\x1b[97:65;66u\x1b[49:33;66u" ++
        "\x1b[59;2;58u\x1b[233u\x1b[233:201;2u\x1b[128512u");
    try std.testing.expectEqual(@as(u21, 'a'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'A'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, '!'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'A'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'A'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'a'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'a'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, '!'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, ':'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'é'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 'É'), kr.next(0).rune);
    try std.testing.expectEqual(@as(u21, 0x1F600), kr.next(0).rune);

    // Unknown PUA functional keys (e.g. Left Shift, CapsLock) & malformed CSI-u -> .none
    kr.feed("\x1b[57441;2u\x1b[57358;65u\x1b[u\x1b[55296u\x1b[99999999u");
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
    try std.testing.expect(kr.next(0) == .none);
}
