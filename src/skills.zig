//! Skills: folders of task instructions (`<dir>/SKILL.md` plus any files it
//! refers to) that the model loads on demand. Only each skill's name,
//! description and SKILL.md path sit in the system prompt; the model reads
//! the file with `read` when a task needs it, so skills add no tool and the
//! tool list stays the same whether or not any are installed. The user can
//! also invoke a skill directly as `/<name> [args]`.
//!
//! Search order, a later skill replacing an earlier one of the same name:
//!
//!   ~/.agents/skills, ~/.config/oi/skills, <cwd>/.agents/skills, <cwd>/.oi/skills,
//!   followed by any extra directories in `skills.roots`.
//!
//! (`.agents/skills` is the folder layout several harnesses share; set
//! `"skills": {"shared_roots": false}` to skip it, or `"exclude": ["name"]`
//! to suppress specific skills.)
//!
//! Skills load at kernel open and on /reload, so the system prompt (the
//! front of the cached prefix) does not change mid-session.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("util.zig");
const frontmatter = @import("frontmatter.zig");
const commands = @import("commands.zig");
const gate = @import("gate.zig");
const config = @import("config.zig");
const Kernel = @import("Kernel.zig");

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// The skill's folder (absolute).
    dir: []const u8,
    /// Its SKILL.md.
    path: []const u8,
};

pub const RootInfo = struct {
    path: []const u8,
    exists: bool,
    shared: bool = false,
    configured: bool = false,
};

pub const IssueKind = enum {
    /// Entry or SKILL.md is a symlink whose target is missing or loops.
    broken_symlink,
    /// Root, symlink target, skill folder, or SKILL.md could not be accessed/read.
    unreadable,
    /// Skill folder exists but has no SKILL.md.
    missing_skill_md,
    /// SKILL.md has unterminated YAML frontmatter.
    unterminated_frontmatter,
    /// Skill name is invalid/reserved or description is empty.
    invalid_metadata,
    /// Untrusted project config root resolves outside the project directory.
    outside_project,
};

pub const Issue = struct {
    kind: IssueKind,
    /// Offending entry, SKILL.md, or root path.
    path: []const u8,
    /// Symlink target (or resolved path for `outside_project`) when known.
    target: []const u8 = "",
    /// Specific reason (e.g. error name, invalid name, symlink loop).
    detail: []const u8 = "",
    /// Actionable fix hint shown by `oi doctor`.
    hint: []const u8 = "",
};

const CandidateRoot = struct {
    path: []const u8,
    shared: bool = false,
    configured: bool = false,
};

pub const Registry = struct {
    arena: ?std.heap.ArenaAllocator = null,
    list: std.ArrayList(Skill) = .empty,
    roots: std.ArrayList(RootInfo) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    excluded: std.ArrayList([]const u8) = .empty,

    pub fn load(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.arena = .init(k.gpa);
        r.list.clearRetainingCapacity();
        r.roots.clearRetainingCapacity();
        r.issues.clearRetainingCapacity();
        r.excluded.clearRetainingCapacity();
        const a = r.arena.?.allocator();
        const home = util.homeDir(k.env);
        const cfg_home = util.configHome(a, k.env) catch "";
        const cwd = k.cfg.cwd;

        var candidates: std.ArrayList(CandidateRoot) = .empty;
        if (k.cfg.skills.shared_roots and home.len > 0) {
            if (util.join(a, &.{ home, ".agents", "skills" }) catch null) |p| {
                appendUniqueRoot(a, &candidates, .{ .path = p, .shared = true });
            }
        }
        if (cfg_home.len > 0) {
            if (util.join(a, &.{ cfg_home, "skills" }) catch null) |p| {
                appendUniqueRoot(a, &candidates, .{ .path = p });
            }
        }
        if (k.cfg.skills.shared_roots and cwd.len > 0) {
            if (util.join(a, &.{ cwd, ".agents", "skills" }) catch null) |p| {
                appendUniqueRoot(a, &candidates, .{ .path = p, .shared = true });
            }
        }
        if (cwd.len > 0) {
            if (util.join(a, &.{ cwd, ".oi", "skills" }) catch null) |p| {
                appendUniqueRoot(a, &candidates, .{ .path = p });
            }
        }

        var canon_cwd: ?[]const u8 = null;
        for (k.cfg.skills.roots.items) |sr| {
            if (sr.path.len == 0) continue;
            const resolved = r.resolveConfiguredRoot(a, k, sr, home, cwd, &canon_cwd) orelse continue;
            appendUniqueRoot(a, &candidates, .{ .path = resolved, .configured = true });
        }

        for (candidates.items) |root| r.loadRoot(k, a, root);
        std.mem.sort(Skill, r.list.items, {}, struct {
            fn lt(_: void, x: Skill, y: Skill) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    fn resolveConfiguredRoot(
        r: *Registry,
        a: Allocator,
        k: *Kernel,
        sr: config.SkillRoot,
        home: []const u8,
        cwd: []const u8,
        canon_cwd: *?[]const u8,
    ) ?[]const u8 {
        if (sr.trusted) {
            var expanded = sr.path;
            if (std.mem.eql(u8, expanded, "~")) {
                if (home.len == 0) return null;
                expanded = home;
            } else if (std.mem.startsWith(u8, expanded, "~/") or std.mem.startsWith(u8, expanded, "~\\")) {
                if (home.len == 0) return null;
                expanded = util.join(a, &.{ home, expanded[2..] }) catch return null;
            }
            if (std.fs.path.isAbsolute(expanded)) {
                return std.fs.path.resolve(a, &.{expanded}) catch expanded;
            }
            if (cwd.len == 0) return null;
            return std.fs.path.resolve(a, &.{ cwd, expanded }) catch return null;
        }

        // Untrusted project config root: must stay within the project directory,
        // including after resolving symlinks.
        if (cwd.len == 0 or std.fs.path.isAbsolute(sr.path) or
            std.mem.eql(u8, sr.path, "~") or
            std.mem.startsWith(u8, sr.path, "~/") or
            std.mem.startsWith(u8, sr.path, "~\\"))
        {
            r.addIssue(k, .{
                .kind = .outside_project,
                .path = sr.path,
                .detail = "untrusted root outside project",
                .hint = "move external skill roots to ~/.config/oi/config.json",
            });
            return null;
        }
        const raw_abs = std.fs.path.resolve(a, &.{ cwd, sr.path }) catch return null;
        const ccwd = canon_cwd.* orelse blk: {
            const c = gate.canonicalPath(a, k.io, k.env, cwd, ".") catch return null;
            canon_cwd.* = c;
            break :blk c;
        };
        const canon_root = gate.canonicalPath(a, k.io, k.env, cwd, sr.path) catch return null;
        if (!gate.hasPathPrefix(canon_root, ccwd)) {
            r.addIssue(k, .{
                .kind = .outside_project,
                .path = raw_abs,
                .target = canon_root,
                .detail = "resolves outside project",
                .hint = "move external skill roots to ~/.config/oi/config.json or keep the target inside the project",
            });
            return null;
        }
        return raw_abs;
    }

    fn loadRoot(r: *Registry, k: *Kernel, a: Allocator, root: CandidateRoot) void {
        var d = Io.Dir.cwd().openDir(k.io, root.path, .{ .iterate = true }) catch |open_err| {
            r.roots.append(k.gpa, .{
                .path = root.path,
                .exists = false,
                .shared = root.shared,
                .configured = root.configured,
            }) catch {};
            if (readLinkAlloc(a, k.io, Io.Dir.cwd(), root.path)) |target| {
                if (isBrokenLinkErr(open_err)) {
                    r.addIssue(k, .{
                        .kind = .broken_symlink,
                        .path = root.path,
                        .target = target,
                        .detail = if (open_err == error.SymLinkLoop) "symlink loop" else "target does not exist",
                        .hint = if (root.shared)
                            "remove or fix the broken root symlink, or set skills.shared_roots to false"
                        else
                            "remove or fix the broken root symlink",
                    });
                } else {
                    r.addIssue(k, .{
                        .kind = .unreadable,
                        .path = root.path,
                        .target = target,
                        .detail = @errorName(open_err),
                        .hint = "check permissions on the skill root target",
                    });
                }
            } else if (open_err != error.FileNotFound) {
                r.addIssue(k, .{
                    .kind = .unreadable,
                    .path = root.path,
                    .detail = @errorName(open_err),
                    .hint = if (open_err == error.NotDir)
                        "expected a directory for the skill root"
                    else
                        "check permissions on the skill root",
                });
            }
            return;
        };
        defer d.close(k.io);
        r.roots.append(k.gpa, .{
            .path = root.path,
            .exists = true,
            .shared = root.shared,
            .configured = root.configured,
        }) catch {};

        // Scratch arena for directory entries and SKILL.md bodies so full
        // markdown files (up to 1 MiB each) aren't retained in r.arena.
        var dir_scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer dir_scratch.deinit();
        const da = dir_scratch.allocator();

        const Entry = struct { name: []const u8, kind: Io.File.Kind };
        var entries: std.ArrayList(Entry) = .empty;
        var it = d.iterate();
        while (it.next(k.io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            entries.append(da, .{ .name = da.dupe(u8, e.name) catch continue, .kind = e.kind }) catch {};
        }
        std.mem.sort(Entry, entries.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);

        var file_scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer file_scratch.deinit();

        for (entries.items) |ent| {
            _ = file_scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const fa = file_scratch.allocator();

            const kind = if (ent.kind == .unknown) blk: {
                const lst = d.statFile(k.io, ent.name, .{ .follow_symlinks = false }) catch |stat_err| {
                    const p = util.join(a, &.{ root.path, ent.name }) catch continue;
                    r.addIssue(k, .{
                        .kind = .unreadable,
                        .path = p,
                        .detail = @errorName(stat_err),
                        .hint = "check permissions on the skill entry",
                    });
                    continue;
                };
                break :blk lst.kind;
            } else ent.kind;

            if (kind != .directory and kind != .sym_link) continue;
            const dir = util.join(fa, &.{ root.path, ent.name }) catch continue;
            var link_target: []const u8 = "";

            if (kind == .sym_link) {
                link_target = readLinkAlloc(fa, k.io, d, ent.name) orelse "";
                const st = d.statFile(k.io, ent.name, .{}) catch |stat_err| {
                    const dir_p = a.dupe(u8, dir) catch continue;
                    const lt_p = if (link_target.len > 0) (a.dupe(u8, link_target) catch "") else "";
                    if (isBrokenLinkErr(stat_err)) {
                        r.addIssue(k, .{
                            .kind = .broken_symlink,
                            .path = dir_p,
                            .target = lt_p,
                            .detail = if (stat_err == error.SymLinkLoop) "symlink loop" else "target does not exist",
                            .hint = if (root.shared)
                                "remove the dead symlink, restore its target, or set skills.shared_roots to false"
                            else
                                "remove the dead symlink or restore its target",
                        });
                    } else {
                        r.addIssue(k, .{
                            .kind = .unreadable,
                            .path = dir_p,
                            .target = lt_p,
                            .detail = @errorName(stat_err),
                            .hint = "check permissions on the symlink target",
                        });
                    }
                    continue;
                };
                if (st.kind != .directory) continue;
            }

            const path = util.join(fa, &.{ dir, "SKILL.md" }) catch continue;
            const skill_lstat = Io.Dir.cwd().statFile(k.io, path, .{ .follow_symlinks = false }) catch |stat_err| {
                const lt_p = if (link_target.len > 0) (a.dupe(u8, link_target) catch "") else "";
                if (stat_err == error.FileNotFound) {
                    r.addIssue(k, .{
                        .kind = .missing_skill_md,
                        .path = a.dupe(u8, dir) catch continue,
                        .target = lt_p,
                        .detail = "missing SKILL.md",
                        .hint = "add a SKILL.md with name and description frontmatter, or remove the folder",
                    });
                } else {
                    r.addIssue(k, .{
                        .kind = .unreadable,
                        .path = a.dupe(u8, if (link_target.len > 0) dir else path) catch continue,
                        .target = lt_p,
                        .detail = @errorName(stat_err),
                        .hint = if (link_target.len > 0)
                            "check permissions on the symlink target"
                        else
                            "check permissions on the skill directory",
                    });
                }
                continue;
            };

            var file_link_target: []const u8 = "";
            if (skill_lstat.kind == .sym_link) {
                file_link_target = readLinkAlloc(fa, k.io, Io.Dir.cwd(), path) orelse "";
                _ = Io.Dir.cwd().statFile(k.io, path, .{}) catch |stat_err| {
                    const path_p = a.dupe(u8, path) catch continue;
                    const flt_p = if (file_link_target.len > 0) (a.dupe(u8, file_link_target) catch "") else "";
                    if (isBrokenLinkErr(stat_err)) {
                        r.addIssue(k, .{
                            .kind = .broken_symlink,
                            .path = path_p,
                            .target = flt_p,
                            .detail = if (stat_err == error.SymLinkLoop) "symlink loop" else "target does not exist",
                            .hint = if (root.shared)
                                "remove or fix the broken SKILL.md symlink, or set skills.shared_roots to false"
                            else
                                "remove or fix the broken SKILL.md symlink",
                        });
                    } else {
                        r.addIssue(k, .{
                            .kind = .unreadable,
                            .path = path_p,
                            .target = flt_p,
                            .detail = @errorName(stat_err),
                            .hint = "check permissions on the SKILL.md symlink target",
                        });
                    }
                    continue;
                };
            }

            const text = Io.Dir.cwd().readFileAlloc(k.io, path, fa, .limited(1 << 20)) catch |read_err| {
                r.addIssue(k, .{
                    .kind = .unreadable,
                    .path = a.dupe(u8, path) catch continue,
                    .target = if (file_link_target.len > 0) (a.dupe(u8, file_link_target) catch "") else "",
                    .detail = @errorName(read_err),
                    .hint = switch (read_err) {
                        error.StreamTooLong => "SKILL.md exceeds the 1 MiB size limit",
                        error.IsDir => "SKILL.md is a directory; expected a Markdown file",
                        else => "check permissions on SKILL.md",
                    },
                });
                continue;
            };

            const doc = frontmatter.parse(fa, text) catch {
                const path_p = a.dupe(u8, path) catch continue;
                r.addIssue(k, .{
                    .kind = .unterminated_frontmatter,
                    .path = path_p,
                    .detail = "unterminated frontmatter",
                    .hint = "add a closing --- line to the YAML frontmatter",
                });
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(fa, "skill {s}: unterminated frontmatter", .{path}) catch "invalid skill", .is_error = true });
                continue;
            };
            const name = doc.getOr("name", ent.name);
            if (k.cfg.skills.isExcluded(name)) {
                r.recordExcluded(k, a.dupe(u8, name) catch continue);
                continue;
            }
            const desc = doc.getOr("description", "");
            if (!commands.validName(name)) {
                r.addIssue(k, .{
                    .kind = .invalid_metadata,
                    .path = a.dupe(u8, path) catch continue,
                    .detail = std.fmt.allocPrint(a, "invalid name \"{s}\"", .{name}) catch "invalid name",
                    .hint = "set a lowercase name using [a-z0-9_:-] in SKILL.md frontmatter",
                });
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(fa, "skill {s}: needs a name of [a-z0-9_-] and a description", .{path}) catch "invalid skill", .is_error = true });
                continue;
            }
            if (commands.isBuiltin(name)) {
                r.addIssue(k, .{
                    .kind = .invalid_metadata,
                    .path = a.dupe(u8, path) catch continue,
                    .detail = std.fmt.allocPrint(a, "reserved name \"{s}\"", .{name}) catch "reserved name",
                    .hint = "choose a name that does not conflict with a built-in command",
                });
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(fa, "skill {s}: needs a name of [a-z0-9_-] and a description", .{path}) catch "invalid skill", .is_error = true });
                continue;
            }
            if (desc.len == 0) {
                r.addIssue(k, .{
                    .kind = .invalid_metadata,
                    .path = a.dupe(u8, path) catch continue,
                    .detail = "missing description",
                    .hint = "add a description field to SKILL.md frontmatter",
                });
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(fa, "skill {s}: needs a name of [a-z0-9_-] and a description", .{path}) catch "invalid skill", .is_error = true });
                continue;
            }
            r.put(k, .{
                .name = a.dupe(u8, name) catch continue,
                .description = a.dupe(u8, util.firstLine(desc, 1024)) catch continue,
                .dir = a.dupe(u8, dir) catch continue,
                .path = a.dupe(u8, path) catch continue,
            });
        }
    }

    fn addIssue(r: *Registry, k: *Kernel, issue: Issue) void {
        r.issues.append(k.gpa, issue) catch {};
    }

    fn recordExcluded(r: *Registry, k: *Kernel, name: []const u8) void {
        for (r.excluded.items) |x| if (std.mem.eql(u8, x, name)) return;
        r.excluded.append(k.gpa, name) catch {};
    }

    fn put(r: *Registry, k: *Kernel, s: Skill) void {
        for (r.list.items) |*x| if (std.mem.eql(u8, x.name, s.name)) {
            x.* = s;
            return;
        };
        r.list.append(k.gpa, s) catch {};
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Skill {
        for (r.list.items) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    pub fn deinit(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.list.deinit(k.gpa);
        r.roots.deinit(k.gpa);
        r.issues.deinit(k.gpa);
        r.excluded.deinit(k.gpa);
    }
};

fn appendUniqueRoot(a: Allocator, list: *std.ArrayList(CandidateRoot), item: CandidateRoot) void {
    if (item.path.len == 0) return;
    const norm = std.fs.path.resolve(a, &.{item.path}) catch item.path;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.path, norm)) return;
    }
    list.append(a, .{ .path = norm, .shared = item.shared, .configured = item.configured }) catch {};
}

fn readLinkAlloc(a: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.readLink(io, sub_path, &buf) catch return null;
    return a.dupe(u8, buf[0..n]) catch null;
}

fn isBrokenLinkErr(err: anyerror) bool {
    return err == error.FileNotFound or err == error.SymLinkLoop or err == error.NotDir;
}

/// `oi doctor` section for skills: loaded count, active roots, and any broken
/// symlinks, unreadable targets, missing SKILL.md files, or invalid metadata.
pub fn doctor(k: *Kernel, w: *Io.Writer) Io.Writer.Error!void {
    const r = &k.skills;
    const home = util.homeDir(k.env);
    const cwd = k.cfg.cwd;
    try w.print("skills      {d} loaded", .{r.list.items.len});
    if (r.excluded.items.len > 0) try w.print(", {d} excluded", .{r.excluded.items.len});
    if (r.issues.items.len > 0) try w.print(", {d} issue(s)", .{r.issues.items.len});
    try w.print(" (shared roots {s})\n", .{if (k.cfg.skills.shared_roots) "on" else "off"});

    var any_active = false;
    for (r.roots.items) |root| {
        if (!root.exists) continue;
        if (!any_active) {
            try w.writeAll("            roots: ");
            any_active = true;
        } else {
            try w.writeAll(", ");
        }
        try writeShortPath(w, root.path, cwd, home);
    }
    if (any_active) try w.writeByte('\n');

    for (r.issues.items) |issue| {
        try w.writeAll("            warn: ");
        try writeShortPath(w, issue.path, cwd, home);
        try w.writeAll(": ");
        switch (issue.kind) {
            .broken_symlink => {
                try w.writeAll("broken symlink");
                if (issue.target.len > 0) try w.print(" -> {s}", .{issue.target});
                if (issue.detail.len > 0 and !std.mem.eql(u8, issue.detail, "target does not exist")) {
                    try w.print(" ({s}; {s})", .{ issue.detail, issue.hint });
                } else if (issue.hint.len > 0) {
                    try w.print(" ({s})", .{issue.hint});
                }
            },
            .unreadable => {
                if (issue.target.len > 0) {
                    try w.print("unreadable target -> {s}", .{issue.target});
                } else {
                    try w.writeAll("unreadable");
                }
                if (issue.detail.len > 0 and issue.hint.len > 0) {
                    try w.print(" ({s}; {s})", .{ issue.detail, issue.hint });
                } else if (issue.detail.len > 0) {
                    try w.print(" ({s})", .{issue.detail});
                } else if (issue.hint.len > 0) {
                    try w.print(" ({s})", .{issue.hint});
                }
            },
            .missing_skill_md => {
                try w.writeAll("missing SKILL.md");
                if (issue.hint.len > 0) try w.print(" ({s})", .{issue.hint});
            },
            .unterminated_frontmatter => {
                try w.writeAll("unterminated frontmatter");
                if (issue.hint.len > 0) try w.print(" ({s})", .{issue.hint});
            },
            .invalid_metadata => {
                try w.writeAll(issue.detail);
                if (issue.hint.len > 0) try w.print(" ({s})", .{issue.hint});
            },
            .outside_project => {
                try w.writeAll("skipped untrusted root outside project");
                if (issue.target.len > 0) try w.print(" -> {s}", .{issue.target});
                if (issue.hint.len > 0) try w.print(" ({s})", .{issue.hint});
            },
        }
        try w.writeByte('\n');
    }
}

/// The system-prompt section listing the skills ("" when there are none).
/// Each SKILL.md path is relative to `cwd` when under it, `~/`-prefixed when
/// under `home` (`read` expands both), else absolute.
pub fn promptSection(a: Allocator, r: *const Registry, cwd: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (r.list.items.len == 0) return "";
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "\n\n<skills>\nSkills are folders of instructions for specific kinds of tasks. When the task matches a skill's description, read its SKILL.md before you start and follow it. Paths in a skill are relative to its folder.\n");
    for (r.list.items) |s| try b.print(a, "- {s}: {s} ({s})\n", .{ s.name, s.description, try shortPath(a, s.path, cwd, home) });
    try b.appendSlice(a, "</skills>");
    return b.items;
}

fn shortPath(a: Allocator, p: []const u8, cwd: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (under(p, cwd)) return p[cwd.len + 1 ..];
    if (under(p, home)) return std.fmt.allocPrint(a, "~/{s}", .{p[home.len + 1 ..]});
    return p;
}

fn writeShortPath(w: *Io.Writer, p: []const u8, cwd: []const u8, home: []const u8) Io.Writer.Error!void {
    if (under(p, cwd)) {
        try w.writeAll(p[cwd.len + 1 ..]);
    } else if (under(p, home)) {
        try w.print("~/{s}", .{p[home.len + 1 ..]});
    } else {
        try w.writeAll(p);
    }
}

fn under(p: []const u8, dir: []const u8) bool {
    return dir.len > 0 and p.len > dir.len + 1 and std.mem.startsWith(u8, p, dir) and std.fs.path.isSep(p[dir.len]);
}

/// The skill's instructions and folder listing, for `/<name>`.
pub fn render(a: Allocator, io: Io, s: Skill) error{ OutOfMemory, Unreadable }![]const u8 {
    const text = util.readFile(a, io, s.path, 1 << 20) orelse return error.Unreadable;
    const doc = frontmatter.parse(a, text) catch frontmatter.Doc{ .body = text };
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "<skill name=\"{s}\" dir=\"{s}\">\n{s}\n</skill>", .{ s.name, s.dir, doc.body });
    // the files the instructions may refer to (paths relative to the folder)
    var files: std.ArrayList([]const u8) = .empty;
    listFiles(a, io, s.dir, "", &files, 0) catch {};
    std.mem.sort([]const u8, files.items, {}, util.lessThan);
    if (files.items.len > 1) {
        try b.appendSlice(a, "\nFiles in this skill's folder (read them with paths under the dir above when the instructions call for it):\n");
        for (files.items, 0..) |f, i| {
            if (i >= 200) {
                try b.print(a, "… {d} more\n", .{files.items.len - i});
                break;
            }
            try b.print(a, "- {s}\n", .{f});
        }
    }
    return b.items;
}

fn listFiles(a: Allocator, io: Io, dir: []const u8, rel: []const u8, out: *std.ArrayList([]const u8), depth: u8) !void {
    if (depth > 6 or out.items.len > 1000) return;
    var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const r = if (rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name });
        if (e.kind == .directory) {
            try listFiles(a, io, try util.join(a, &.{ dir, e.name }), r, out, depth + 1);
        } else try out.append(a, r);
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const TestEnv = struct {
    threaded: Io.Threaded,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    root: []const u8,
    home: []const u8,
    xdg: []const u8,
    cwd: []const u8,

    fn init(t: *TestEnv) !void {
        t.threaded = .init(testing.allocator, .{});
        const t_io = t.threaded.io();
        t.tmp = std.testing.tmpDir(.{});
        t.arena = .init(testing.allocator);
        const a = t.arena.allocator();
        t.root = try t.tmp.dir.realPathFileAlloc(t_io, ".", a);
        t.home = try util.join(a, &.{ t.root, "home" });
        t.xdg = try util.join(a, &.{ t.root, "xdg" });
        t.cwd = try util.join(a, &.{ t.root, "proj" });
        try t.tmp.dir.createDirPath(t_io, "home");
        try t.tmp.dir.createDirPath(t_io, "xdg");
        try t.tmp.dir.createDirPath(t_io, "proj");
        t.env = .init(testing.allocator);
        try t.env.put("HOME", t.home);
        try t.env.put("XDG_CONFIG_HOME", t.xdg);
        try t.env.put("OI_OFFLINE", "1");
    }

    fn deinit(t: *TestEnv) void {
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
        t.threaded.deinit();
    }

    fn io(t: *TestEnv) Io {
        return t.threaded.io();
    }

    fn writeSkill(t: *TestEnv, rel_dir: []const u8, content: []const u8) !void {
        try t.tmp.dir.createDirPath(t.io(), rel_dir);
        const file_path = try util.join(t.arena.allocator(), &.{ rel_dir, "SKILL.md" });
        try t.tmp.dir.writeFile(t.io(), .{ .sub_path = file_path, .data = content });
    }

    fn openKernel(t: *TestEnv, skills_cfg: config.SkillsConfig) !*Kernel {
        const mock_path = try util.join(t.arena.allocator(), &.{ t.root, "mock.jsonl" });
        try t.tmp.dir.writeFile(t.io(), .{ .sub_path = "mock.jsonl", .data = "{\"text\":\"ok\"}\n" });
        var diag: Kernel.Diagnostic = .{};
        return Kernel.open(testing.allocator, t.io(), &t.env, .{
            .cwd = t.cwd,
            .data_dir = t.root,
            .db_path = ":memory:",
            .provider = "mock",
            .mock_script = mock_path,
            .no_plugins = true,
            .sandbox = .off,
            .skills = skills_cfg,
        }, &diag);
    }

    fn doctorOutput(t: *TestEnv, k: *Kernel) ![]u8 {
        var out: Io.Writer.Allocating = .init(t.arena.allocator());
        try doctor(k, &out.writer);
        return out.written();
    }
};

test "shared_roots, exclude, and extra roots" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.writeSkill("home/.agents/skills/shared-user", "---\nname: shared-user\ndescription: from ~/.agents/skills\n---\nbody\n");
    try t.writeSkill("xdg/oi/skills/oi-user", "---\nname: oi-user\ndescription: from ~/.config/oi/skills\n---\nbody\n");
    try t.writeSkill("proj/.agents/skills/shared-proj", "---\nname: shared-proj\ndescription: from .agents/skills\n---\nbody\n");
    try t.writeSkill("proj/.oi/skills/oi-proj", "---\nname: oi-proj\ndescription: from .oi/skills\n---\nbody\n");
    try t.writeSkill("home/extra/custom-home", "---\nname: custom-home\ndescription: from ~/extra\n---\nbody\n");
    try t.writeSkill("proj/local-extra/oi-proj", "---\nname: oi-proj\ndescription: overridden by extra root\n---\nbody\n");

    // 1. Default config (shared_roots = true) loads all four built-in roots.
    {
        const k = try t.openKernel(.{});
        defer k.close();
        try testing.expectEqual(@as(usize, 4), k.skills.list.items.len);
        try testing.expect(k.skills.find("shared-user") != null);
        try testing.expect(k.skills.find("oi-user") != null);
        try testing.expect(k.skills.find("shared-proj") != null);
        try testing.expect(k.skills.find("oi-proj") != null);
        try testing.expectEqual(@as(usize, 0), k.skills.issues.items.len);
    }

    // 2. shared_roots = false skips both .agents/skills roots; exclude suppresses by name;
    //    extra roots (both ~/... and project-relative) load and override earlier roots.
    {
        var sc: config.SkillsConfig = .{ .shared_roots = false };
        try sc.exclude.append(a, "oi-user");
        try sc.roots.append(a, .{ .path = "~/extra", .trusted = true });
        try sc.roots.append(a, .{ .path = "local-extra", .trusted = false });
        const k = try t.openKernel(sc);
        defer k.close();
        try testing.expect(k.skills.find("shared-user") == null);
        try testing.expect(k.skills.find("shared-proj") == null);
        try testing.expect(k.skills.find("oi-user") == null);
        try testing.expect(k.skills.find("custom-home") != null);
        const oi_proj = k.skills.find("oi-proj").?;
        try testing.expectEqualStrings("overridden by extra root", oi_proj.description);
        try testing.expectEqual(@as(usize, 1), k.skills.excluded.items.len);

        const doc = try t.doctorOutput(k);
        try testing.expect(std.mem.find(u8, doc, "skills      2 loaded, 1 excluded (shared roots off)") != null);
        try testing.expect(std.mem.find(u8, doc, "roots: ") != null);
    }
}

test "untrusted root symlink escaping project is refused and reported" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.writeSkill("outside/evil", "---\nname: evil\ndescription: should not load\n---\nbody\n");
    const outside_abs = try util.join(a, &.{ t.root, "outside" });
    try t.tmp.dir.symLink(t.io(), outside_abs, "proj/escape-link", .{ .is_directory = true });

    var sc: config.SkillsConfig = .{};
    try sc.roots.append(a, .{ .path = "escape-link", .trusted = false });
    const k = try t.openKernel(sc);
    defer k.close();

    try testing.expect(k.skills.find("evil") == null);
    try testing.expectEqual(@as(usize, 1), k.skills.issues.items.len);
    try testing.expectEqual(IssueKind.outside_project, k.skills.issues.items[0].kind);

    const doc = try t.doctorOutput(k);
    try testing.expect(std.mem.find(u8, doc, "skipped untrusted root outside project") != null);
}

test "diagnostics for broken symlinks, unreadable targets, missing SKILL.md, and bad frontmatter" {
    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();

    // Valid skill
    try t.writeSkill("proj/.oi/skills/good", "---\nname: good\ndescription: valid skill\n---\nbody\n");
    // Broken symlink in shared root
    try t.tmp.dir.createDirPath(t.io(), "home/.agents/skills");
    try t.tmp.dir.symLink(t.io(), "/nonexistent/skill-dir", "home/.agents/skills/dead-dir", .{ .is_directory = true });
    // Symlink loop
    try t.tmp.dir.symLink(t.io(), "loop-self", "proj/.oi/skills/loop-self", .{ .is_directory = true });
    // Broken SKILL.md symlink
    try t.tmp.dir.createDirPath(t.io(), "proj/.oi/skills/dead-file");
    try t.tmp.dir.symLink(t.io(), "/nonexistent/SKILL.md", "proj/.oi/skills/dead-file/SKILL.md", .{});
    // Missing SKILL.md
    try t.tmp.dir.createDirPath(t.io(), "proj/.oi/skills/empty-dir");
    // Unreadable SKILL.md (SKILL.md is a directory -> IsDir)
    try t.tmp.dir.createDirPath(t.io(), "proj/.oi/skills/dir-skill-md/SKILL.md");
    // Unterminated frontmatter
    try t.writeSkill("proj/.oi/skills/bad-fm", "---\nname: bad-fm\ndescription: oops\n");
    // Reserved name (compact)
    try t.writeSkill("proj/.oi/skills/reserved", "---\nname: compact\ndescription: shadows builtin\n---\nbody\n");
    // Invalid name
    try t.writeSkill("proj/.oi/skills/bad-name", "---\nname: BadName\ndescription: uppercase\n---\nbody\n");
    // Missing description
    try t.writeSkill("proj/.oi/skills/no-desc", "---\nname: no-desc\n---\nbody\n");
    // Plain file in skill root should be ignored, not flagged
    try t.tmp.dir.writeFile(t.io(), .{ .sub_path = "proj/.oi/skills/README.md", .data = "readme\n" });

    const k = try t.openKernel(.{});
    defer k.close();

    try testing.expectEqual(@as(usize, 1), k.skills.list.items.len);
    try testing.expectEqualStrings("good", k.skills.list.items[0].name);
    try testing.expectEqual(@as(usize, 9), k.skills.issues.items.len);

    const doc = try t.doctorOutput(k);
    try testing.expect(std.mem.find(u8, doc, "skills      1 loaded, 9 issue(s) (shared roots on)") != null);
    try testing.expect(std.mem.find(u8, doc, "~/.agents/skills/dead-dir: broken symlink -> /nonexistent/skill-dir") != null);
    try testing.expect(std.mem.find(u8, doc, "skills.shared_roots to false") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/loop-self: broken symlink -> loop-self (symlink loop;") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/dead-file/SKILL.md: broken symlink -> /nonexistent/SKILL.md") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/empty-dir: missing SKILL.md") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/dir-skill-md/SKILL.md: unreadable (IsDir;") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/bad-fm/SKILL.md: unterminated frontmatter") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/reserved/SKILL.md: reserved name \"compact\"") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/bad-name/SKILL.md: invalid name \"BadName\"") != null);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/no-desc/SKILL.md: missing description") != null);

    // Turning off shared_roots silences the broken symlink in ~/.agents/skills.
    const k2 = try t.openKernel(.{ .shared_roots = false });
    defer k2.close();
    try testing.expectEqual(@as(usize, 8), k2.skills.issues.items.len);
    const doc2 = try t.doctorOutput(k2);
    try testing.expect(std.mem.find(u8, doc2, "dead-dir") == null);
}

test "unreadable permission denied symlink target is reported when non-root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    var t: TestEnv = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.writeSkill("locked-target", "---\nname: locked\ndescription: secret\n---\nbody\n");
    const target_abs = try util.join(a, &.{ t.root, "locked-target" });
    try t.tmp.dir.createDirPath(t.io(), "proj/.oi/skills");
    try t.tmp.dir.symLink(t.io(), target_abs, "proj/.oi/skills/locked", .{ .is_directory = true });

    var d = try t.tmp.dir.openDir(t.io(), "locked-target", .{ .iterate = true });
    defer {
        d.setPermissions(t.io(), .fromMode(0o755)) catch {};
        d.close(t.io());
    }
    try d.setPermissions(t.io(), .fromMode(0o000));

    const k = try t.openKernel(.{ .shared_roots = false });
    defer k.close();
    try testing.expectEqual(@as(usize, 0), k.skills.list.items.len);
    try testing.expectEqual(@as(usize, 1), k.skills.issues.items.len);
    try testing.expectEqual(IssueKind.unreadable, k.skills.issues.items[0].kind);

    const doc = try t.doctorOutput(k);
    try testing.expect(std.mem.find(u8, doc, ".oi/skills/locked: unreadable target -> ") != null);
}
