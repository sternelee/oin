//! The native `grep` and `glob` tools: ripgrep-like search that behaves the
//! same on every platform (no external `rg`), respects .gitignore, never
//! descends into credential stores, and runs on a worker job. Regular
//! expressions use the linear-time engine in regex.zig.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const glob = @import("glob.zig");
const regex = @import("regex.zig");
const tools = @import("tools.zig");
const rules_mod = @import("rules.zig");

pub const grep_schema =
    \\{"name":"grep","description":"Search file contents with a regex (Rust syntax). Respects .gitignore, skips binary files.","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string","description":"file filter, e.g. *.zig or src/**/*.ts"},"type":{"type":"string","description":"file type: zig, c, rust, go, py, js, ts, md, ..."},"output_mode":{"type":"string","enum":["files_with_matches","content","count"]},"case_insensitive":{"type":"boolean"},"context":{"type":"integer"},"multiline":{"type":"boolean"},"head_limit":{"type":"integer"},"offset":{"type":"integer"}},"required":["pattern"]}}
;

pub const glob_schema =
    \\{"name":"glob","description":"Find files by glob, newest first: ** spans directories, {a,b} alternates (e.g. **/*.zig). Respects .gitignore.","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"}},"required":["pattern"]}}
;

const default_limit = 200;
const max_line_bytes = 500;
const max_file_bytes = 64 << 20;
const binary_probe = 8192;

pub fn typeGlob(t: []const u8) ?[]const u8 {
    const map = .{
        .{ "zig", "*.{zig,zon}" },                 .{ "c", "*.{c,h}" },
        .{ "cpp", "*.{cc,cpp,cxx,hh,hpp,hxx,h}" }, .{ "rust", "*.rs" },
        .{ "rs", "*.rs" },                         .{ "go", "*.go" },
        .{ "py", "*.{py,pyi}" },                   .{ "python", "*.{py,pyi}" },
        .{ "js", "*.{js,mjs,cjs,jsx}" },           .{ "ts", "*.{ts,mts,cts,tsx}" },
        .{ "java", "*.java" },                     .{ "kotlin", "*.{kt,kts}" },
        .{ "swift", "*.swift" },                   .{ "rb", "*.rb" },
        .{ "ruby", "*.rb" },                       .{ "php", "*.php" },
        .{ "cs", "*.cs" },                         .{ "sh", "*.{sh,bash,zsh,fish}" },
        .{ "md", "*.{md,markdown,mdx}" },          .{ "json", "*.{json,jsonc}" },
        .{ "yaml", "*.{yaml,yml}" },               .{ "toml", "*.toml" },
        .{ "html", "*.{html,htm}" },               .{ "css", "*.{css,scss,sass,less}" },
        .{ "sql", "*.sql" },                       .{ "lua", "*.lua" },
        .{ "ex", "*.{ex,exs}" },                   .{ "hs", "*.hs" },
        .{ "ml", "*.{ml,mli}" },                   .{ "scala", "*.scala" },
        .{ "dart", "*.dart" },                     .{ "vue", "*.vue" },
        .{ "svelte", "*.svelte" },                 .{ "proto", "*.proto" },
    };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(t, m[0])) return m[1];
    return null;
}

/// What a search job needs (copied off the main thread).
pub const Env = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    cancel: *const @import("Scope.zig").Cancel,
    /// Deny and ask rules, checked against every file a search reads.
    rules: []const rules_mod.Rule = &.{},
    /// "grep" or "glob" (the tool rules are matched for).
    tool: []const u8 = "grep",
};

/// Whether a file the walker found may be shown: not a credential store
/// (symlinks resolved), and no deny or ask rule covers it. Counts skips.
fn allowed(a: Allocator, e: *const Env, abs: []const u8, kind: Io.File.Kind, skipped: *usize) bool {
    var stack_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&stack_buf);
    const sa = fba.allocator();
    var target = abs;
    if (kind == .sym_link) target = gate.canonicalPath(sa, e.io, e.env, e.cwd, abs) catch
        (gate.canonicalPath(a, e.io, e.env, e.cwd, abs) catch {
        skipped.* += 1;
        return false;
    });
    if (gate.isSensitive(sa, e.env, target) or (target.ptr != abs.ptr and gate.isSensitive(sa, e.env, abs))) {
        skipped.* += 1;
        return false;
    }
    if (e.rules.len > 0) {
        const home = util.homeDir(e.env);
        for ([_][]const u8{ abs, target }) |p| {
            fba.reset();
            const blocked = rules_mod.blocksRead(sa, e.rules, e.tool, p, e.cwd, home) catch
                (rules_mod.blocksRead(a, e.rules, e.tool, p, e.cwd, home) catch null);
            if (blocked != null) {
                skipped.* += 1;
                return false;
            }
            if (p.ptr == target.ptr) break;
        }
    }
    return true;
}

const File = struct {
    /// Shown path (relative to cwd when under it).
    display: []const u8,
    mtime: i96,
};

/// A file filter from `glob` / `type`: a pattern without '/' matches the
/// basename at any depth, otherwise the path relative to the search root.
const Filter = struct {
    patterns: []const []const u8 = &.{},

    fn accepts(f: Filter, rel: []const u8) bool {
        if (f.patterns.len == 0) return true;
        for (f.patterns) |p| {
            const subject = if (std.mem.findScalar(u8, p, '/') == null) util.basename(rel) else rel;
            if (glob.matchOpts(p, subject, .{ .case_insensitive = builtin.os.tag == .windows or builtin.os.tag == .macos })) return true;
        }
        return false;
    }
};

fn skipSensitive(ctx: ?*anyopaque, abs: []const u8) bool {
    const e: *const Env = @ptrCast(@alignCast(ctx.?));
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return !gate.isSensitive(fba.allocator(), e.env, abs);
}

fn display(a: Allocator, cwd: []const u8, abs: []const u8) []const u8 {
    const rel = gate.relToCwd(cwd, abs);
    if (builtin.os.tag != .windows) return rel;
    return util.replaceAll(a, rel, "\\", "/") catch rel;
}

fn mtimeOf(io: Io, abs: []const u8) i96 {
    const st = Io.Dir.cwd().statFile(io, abs, .{}) catch return 0;
    return st.mtime.toNanoseconds();
}

fn newerFirst(_: void, x: File, y: File) bool {
    if (x.mtime != y.mtime) return x.mtime > y.mtime;
    return std.mem.lessThan(u8, x.display, y.display);
}

// ---- glob -------------------------------------------------------------------------

pub fn globTool(a: Allocator, e: Env, input: json.Value) tools.Output {
    const pattern_in = json.str(input, "pattern");
    if (pattern_in.len == 0) return .{ .content = "pattern is required", .is_error = true };
    const root = gate.canonicalPath(a, e.io, e.env, e.cwd, json.strOr(input, "path", ".")) catch return oom;
    var pattern = pattern_in;
    // an absolute pattern under the search root becomes relative to it
    if (std.fs.path.isAbsolute(pattern) and gate.hasPathPrefix(pattern, root)) pattern = std.mem.trimStart(u8, pattern[root.len..], "/\\");
    if (std.mem.startsWith(u8, pattern, "./")) pattern = pattern[2..];
    // walk only below the pattern's literal leading directories
    var start = root;
    var sub = pattern;
    while (std.mem.findScalar(u8, sub, '/')) |slash| {
        const seg = sub[0..slash];
        if (glob.hasMeta(seg) or seg.len == 0 or std.mem.eql(u8, seg, "..")) break;
        start = util.join(a, &.{ start, seg }) catch return oom;
        sub = sub[slash + 1 ..];
    }
    var w = glob.Walker.init(std.heap.c_allocator, e.io, start, .{ .skip_dir_ctx = @constCast(&e), .skip_dir = skipSensitive }) catch |x|
        return tools.Output.errFmt(a, "cannot search {s}: {s}", .{ json.strOr(input, "path", "."), @errorName(x) });
    defer w.deinit();
    var files: std.ArrayList(File) = .empty;
    var seen: usize = 0;
    var skipped: usize = 0;
    while (w.next() catch null) |entry| {
        seen += 1;
        if (seen % 512 == 0 and e.cancel.requested()) return .{ .content = "[cancelled]", .is_error = true };
        if (!glob.matchOpts(sub, entry.rel, .{ .case_insensitive = builtin.os.tag == .windows or builtin.os.tag == .macos })) continue;
        if (!allowed(a, &e, entry.abs, entry.kind, &skipped)) continue;
        files.append(a, .{ .display = a.dupe(u8, display(a, e.cwd, entry.abs)) catch return oom, .mtime = mtimeOf(e.io, entry.abs) }) catch return oom;
    }
    const note = if (skipped > 0) std.fmt.allocPrint(a, "[{d} file{s} left out by policy (credential stores, permission rules)]\n", .{ skipped, if (skipped == 1) "" else "s" }) catch "" else "";
    if (files.items.len == 0) return .{ .content = if (note.len > 0) std.fmt.allocPrint(a, "No files found\n{s}", .{note}) catch "No files found" else "No files found" };
    std.mem.sort(File, files.items, {}, newerFirst);
    var out: std.ArrayList(u8) = .empty;
    for (files.items, 0..) |f, i| {
        if (i >= default_limit) {
            out.print(a, "[{d} more files; narrow the pattern]\n", .{files.items.len - i}) catch {};
            break;
        }
        out.print(a, "{s}\n", .{f.display}) catch return oom;
    }
    out.appendSlice(a, note) catch {};
    return .{ .content = out.items };
}

// ---- grep -------------------------------------------------------------------------

const Mode = enum { files_with_matches, content, count };

const Job = struct {
    a: Allocator,
    e: Env,
    re: *const regex.Regex,
    m: regex.Matcher,
    mode: Mode,
    multiline: bool,
    before: usize,
    after: usize,
    out: std.ArrayList(u8) = .empty,
    /// Output lines (content mode) or files (other modes) emitted/skipped.
    produced: usize = 0,
    offset: usize,
    limit: usize,
    truncated: bool = false,
    files: std.ArrayList(File) = .empty,
    matched_files: usize = 0,
    /// Files left out by policy (credential stores, deny / ask rules).
    skipped: usize = 0,
    total_matches: usize = 0,
    /// Reusable scratch buffers backed by c_allocator so per-file reads don't
    /// accumulate in the job ArenaAllocator across large repositories.
    read_buf: std.ArrayList(u8) = .empty,
    starts_buf: std.ArrayList(usize) = .empty,
    hit_buf: std.ArrayList(bool) = .empty,

    fn deinitScratch(j: *Job) void {
        j.read_buf.deinit(std.heap.c_allocator);
        j.starts_buf.deinit(std.heap.c_allocator);
        j.hit_buf.deinit(std.heap.c_allocator);
    }

    fn room(j: *Job) bool {
        return j.produced < j.offset + j.limit;
    }

    /// Emits one output line, honouring offset and head_limit.
    fn line(j: *Job, comptime fmt: []const u8, args: anytype) void {
        defer j.produced += 1;
        if (j.produced < j.offset) return;
        if (!j.room()) {
            j.truncated = true;
            return;
        }
        j.out.print(j.a, fmt ++ "\n", args) catch {};
    }

    fn searchFile(j: *Job, abs: []const u8, shown: []const u8) void {
        var f = Io.Dir.cwd().openFile(j.e.io, abs, .{}) catch return;
        defer f.close(j.e.io);
        const st = f.stat(j.e.io) catch return;
        if (st.size == 0 or st.size > max_file_bytes) return;
        const size: usize = @intCast(st.size);

        // Read first 8 KiB probe to skip binary files without reading megabytes.
        var probe: [binary_probe]u8 = undefined;
        var fr = f.readerStreaming(j.e.io, &.{});
        const p_len = readUpTo(&fr.interface, probe[0..@min(size, binary_probe)]);
        if (p_len == 0) return;
        if (std.mem.findScalar(u8, probe[0..p_len], 0) != null) return;

        var data: []const u8 = probe[0..p_len];
        if (size > p_len) {
            j.read_buf.clearRetainingCapacity();
            j.read_buf.ensureTotalCapacity(std.heap.c_allocator, size) catch return;
            j.read_buf.appendSliceAssumeCapacity(probe[0..p_len]);
            while (j.read_buf.items.len < max_file_bytes) {
                const spare = j.read_buf.unusedCapacitySlice();
                if (spare.len == 0) {
                    j.read_buf.ensureUnusedCapacity(std.heap.c_allocator, 64 * 1024) catch return;
                    continue;
                }
                const want = @min(spare.len, max_file_bytes - j.read_buf.items.len);
                const got = readUpTo(&fr.interface, spare[0..want]);
                if (got == 0) break;
                j.read_buf.items.len += got;
            }
            data = j.read_buf.items;
        }
        defer if (j.read_buf.capacity > 1 << 20) {
            j.read_buf.deinit(std.heap.c_allocator);
            j.read_buf = .empty;
        };

        switch (j.mode) {
            .files_with_matches => if (j.anyMatch(data)) {
                j.matched_files += 1;
                j.files.append(j.a, .{ .display = j.a.dupe(u8, shown) catch return, .mtime = st.mtime.toNanoseconds() }) catch {};
            },
            .count => {
                const n = j.countMatches(data);
                if (n == 0) return;
                j.matched_files += 1;
                j.total_matches += n;
                j.line("{s}:{d}", .{ shown, n });
            },
            .content => j.contentMatches(data, shown),
        }
    }

    fn anyMatch(j: *Job, data: []const u8) bool {
        if (j.multiline) return j.m.isMatch(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |l| if (j.m.isMatch(l)) return true;
        return false;
    }

    fn countMatches(j: *Job, data: []const u8) usize {
        var n: usize = 0;
        if (j.multiline) {
            var pos: usize = 0;
            while (pos <= data.len) {
                const mt = j.m.find(data, pos) orelse break;
                n += 1;
                pos = if (mt.end > mt.start) mt.end else mt.end + 1;
            }
            return n;
        }
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |l| {
            if (j.m.isMatch(l)) n += 1;
        }
        return n;
    }

    /// Matching lines with line numbers and context, ripgrep-style:
    /// `path:N:text` for matches, `path-N-text` for context, `--` between
    /// separated groups.
    fn contentMatches(j: *Job, data: []const u8, shown: []const u8) void {
        // Fast skip for the 99% of files with zero matches (avoids building line tables).
        if (!j.anyMatch(data)) return;

        // line starts
        j.starts_buf.clearRetainingCapacity();
        j.starts_buf.append(std.heap.c_allocator, 0) catch return;
        var scan: usize = 0;
        while (std.mem.findScalarPos(u8, data, scan, '\n')) |nl| {
            if (nl + 1 < data.len) j.starts_buf.append(std.heap.c_allocator, nl + 1) catch return;
            scan = nl + 1;
        }
        const starts = j.starts_buf.items;
        const n_lines = starts.len;
        j.hit_buf.clearRetainingCapacity();
        j.hit_buf.appendNTimes(std.heap.c_allocator, false, n_lines) catch return;
        const hit = j.hit_buf.items;
        var any = false;
        if (j.multiline) {
            var pos: usize = 0;
            while (pos <= data.len) {
                const mt = j.m.find(data, pos) orelse break;
                const first = lineOf(starts, mt.start);
                const last = lineOf(starts, if (mt.end > mt.start) mt.end - 1 else mt.end);
                for (first..last + 1) |li| hit[li] = true;
                any = true;
                j.total_matches += 1;
                pos = if (mt.end > mt.start) mt.end else mt.end + 1;
            }
        } else {
            for (starts, 0..) |_, li| {
                if (j.m.isMatch(lineText(data, starts, li))) {
                    hit[li] = true;
                    any = true;
                    j.total_matches += 1;
                }
            }
        }
        if (!any) return;
        j.matched_files += 1;
        var last_shown: ?usize = null;
        var li: usize = 0;
        while (li < n_lines) : (li += 1) {
            if (j.truncated) break;
            if (!hit[li]) continue;
            const from = li -| j.before;
            var to = li + j.after;
            // extend through following hits and their context
            var k = li + 1;
            while (k < n_lines and k <= to + 1) : (k += 1) {
                if (hit[k]) to = @max(to, k + j.after);
            }
            to = @min(to, n_lines - 1);
            const begin = if (last_shown) |ls| @max(from, ls + 1) else from;
            if (last_shown) |ls| if (begin > ls + 1) j.line("--", .{});
            for (begin..to + 1) |x| {
                if (j.truncated) break;
                const text = clip(lineText(data, starts, x));
                if (hit[x]) j.line("{s}:{d}:{s}", .{ shown, x + 1, text }) else j.line("{s}-{d}-{s}", .{ shown, x + 1, text });
            }
            last_shown = to;
            li = to;
        }
    }
};

fn readUpTo(r: *Io.Reader, dst: []u8) usize {
    var got: usize = 0;
    while (got < dst.len) {
        const n = r.readSliceShort(dst[got..]) catch break;
        if (n == 0) break;
        got += n;
    }
    return got;
}

fn lineOf(starts: []const usize, off: usize) usize {
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (starts[mid] <= off) lo = mid else hi = mid;
    }
    return lo;
}

fn lineText(data: []const u8, starts: []const usize, li: usize) []const u8 {
    const s = starts[li];
    const e = if (li + 1 < starts.len) starts[li + 1] - 1 else data.len;
    return std.mem.trimEnd(u8, data[s..@max(s, e)], "\r\n");
}

fn clip(l: []const u8) []const u8 {
    return if (l.len > max_line_bytes) util.cutUtf8(l, max_line_bytes) else l;
}

const oom: tools.Output = .{ .content = "out of memory", .is_error = true };

pub fn grepTool(a: Allocator, e: Env, input: json.Value) tools.Output {
    const pattern = json.str(input, "pattern");
    if (pattern.len == 0) return .{ .content = "pattern is required", .is_error = true };
    const mode = std.meta.stringToEnum(Mode, json.strOr(input, "output_mode", "files_with_matches")) orelse
        return .{ .content = "output_mode must be files_with_matches, content or count", .is_error = true };
    const multiline = json.boolean(input, "multiline");
    var diag: regex.Diagnostic = .{};
    var re = regex.Regex.compileDiag(a, pattern, .{
        .case_insensitive = json.boolean(input, "case_insensitive"),
        .multiline = multiline,
        .dot_all = multiline,
    }, &diag) catch |x| return switch (x) {
        error.OutOfMemory => oom,
        error.InvalidPattern => tools.Output.errFmt(a, "invalid regular expression at offset {d}: {s}", .{ diag.pos, diag.msg }),
    };
    defer re.deinit(a);
    const ctx = intArg(input, "context", 0);
    var j: Job = .{
        .a = a,
        .e = e,
        .re = &re,
        .m = re.matcher(a) catch return oom,
        .mode = mode,
        .multiline = multiline,
        .before = intArg(input, "before", ctx),
        .after = intArg(input, "after", ctx),
        .offset = intArg(input, "offset", 0),
        .limit = @max(intArg(input, "head_limit", default_limit), 1),
    };
    defer j.m.deinit();
    defer j.deinitScratch();

    var filter: Filter = .{};
    var pats: std.ArrayList([]const u8) = .empty;
    if (json.str(input, "glob").len > 0) pats.append(a, json.str(input, "glob")) catch return oom;
    if (json.str(input, "type").len > 0) {
        const g = typeGlob(json.str(input, "type")) orelse return tools.Output.errFmt(a, "unknown file type \"{s}\"; use glob instead", .{json.str(input, "type")});
        pats.append(a, g) catch return oom;
    }
    filter.patterns = pats.items;

    const target = gate.canonicalPath(a, e.io, e.env, e.cwd, json.strOr(input, "path", ".")) catch return oom;
    const st = Io.Dir.cwd().statFile(e.io, target, .{}) catch |x| return tools.Output.errFmt(a, "cannot search {s}: {s}", .{ json.strOr(input, "path", "."), @errorName(x) });
    if (st.kind != .directory) {
        j.searchFile(target, display(a, e.cwd, target));
    } else {
        var w = glob.Walker.init(std.heap.c_allocator, e.io, target, .{ .skip_dir_ctx = @constCast(&e), .skip_dir = skipSensitive }) catch |x|
            return tools.Output.errFmt(a, "cannot search {s}: {s}", .{ json.strOr(input, "path", "."), @errorName(x) });
        defer w.deinit();
        var n: usize = 0;
        while (w.next() catch null) |entry| {
            n += 1;
            if (n % 256 == 0 and e.cancel.requested()) return .{ .content = "[cancelled]", .is_error = true };
            if (!filter.accepts(entry.rel)) continue;
            if (!allowed(a, &e, entry.abs, entry.kind, &j.skipped)) continue;
            j.searchFile(entry.abs, display(a, e.cwd, entry.abs));
            // content/count output is capped: no need to read further
            if (mode != .files_with_matches and j.truncated) break;
        }
    }

    if (mode == .files_with_matches) {
        std.mem.sort(File, j.files.items, {}, newerFirst);
        for (j.files.items) |f| j.line("{s}", .{f.display});
    }
    const note = if (j.skipped > 0) std.fmt.allocPrint(a, "[{d} file{s} left out by policy (credential stores, permission rules)]\n", .{ j.skipped, if (j.skipped == 1) "" else "s" }) catch "" else "";
    if (j.matched_files == 0) return .{ .content = if (note.len > 0) std.fmt.allocPrint(a, "No matches found\n{s}", .{note}) catch "No matches found" else "No matches found" };
    if (j.truncated) {
        j.out.print(a, "[output truncated at {d} {s}; use offset/head_limit or narrow the search]\n", .{ j.limit, if (mode == .content) "lines" else "entries" }) catch {};
    } else if (mode == .count) {
        j.out.print(a, "[{d} matching lines in {d} files]\n", .{ j.total_matches, j.matched_files }) catch {};
    }
    j.out.appendSlice(a, note) catch {};
    return .{ .content = j.out.items };
}

fn intArg(v: json.Value, key: []const u8, default: usize) usize {
    const n = json.intOr(v, key, @intCast(default));
    return if (n < 0) 0 else @intCast(@min(n, 1_000_000));
}

test "glob and grep tools" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 1;\nfn foo() void {}\n// TODO: later\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/b.zig", .data = "fn bar() void {}\nfn foo2() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.md", .data = "foo in prose\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin.dat", .data = "foo\x00\x01" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored/\n" });
    try tmp.dir.createDirPath(io, "ignored");
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored/c.zig", .data = "fn foo() void {}\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    const cancel: @import("Scope.zig").Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .cwd = cwd, .cancel = &cancel };

    const g = globTool(a, e, try json.parse(a, "{\"pattern\":\"**/*.zig\"}"));
    try std.testing.expect(std.mem.find(u8, g.content, "src/a.zig") != null);
    try std.testing.expect(std.mem.find(u8, g.content, "src/sub/b.zig") != null);
    try std.testing.expect(std.mem.find(u8, g.content, "ignored") == null);
    const g2 = globTool(a, e, try json.parse(a, "{\"pattern\":\"src/*.zig\"}"));
    try std.testing.expectEqualStrings("src/a.zig\n", g2.content);

    const files = grepTool(a, e, try json.parse(a, "{\"pattern\":\"fn foo\"}"));
    try std.testing.expect(std.mem.find(u8, files.content, "src/a.zig") != null);
    try std.testing.expect(std.mem.find(u8, files.content, "src/sub/b.zig") != null);
    try std.testing.expect(std.mem.find(u8, files.content, "bin.dat") == null);
    try std.testing.expect(std.mem.find(u8, files.content, "ignored") == null);

    const content = grepTool(a, e, try json.parse(a, "{\"pattern\":\"TODO\",\"output_mode\":\"content\",\"context\":1}"));
    try std.testing.expectEqualStrings("src/a.zig-2-fn foo() void {}\nsrc/a.zig:3:// TODO: later\n", content.content);

    const counted = grepTool(a, e, try json.parse(a, "{\"pattern\":\"^fn \\\\w+\",\"output_mode\":\"count\",\"type\":\"zig\"}"));
    try std.testing.expect(std.mem.find(u8, counted.content, "src/sub/b.zig:2") != null);

    const none = grepTool(a, e, try json.parse(a, "{\"pattern\":\"zzz_nothing\"}"));
    try std.testing.expectEqualStrings("No matches found", none.content);
    const bad = grepTool(a, e, try json.parse(a, "{\"pattern\":\"(\"}"));
    try std.testing.expect(bad.is_error);
}
