//! Permission rules: persistent allow / ask / deny lists that refine the
//! permission mode, from `permissions` in config:
//!
//!     "permissions": {
//!       "allow": ["bash(git status *)", "edit(src/**)", "web_fetch(domain:docs.rs)", "mcp__github__*"],
//!       "ask":   ["bash(git push *)"],
//!       "deny":  ["read(.env)", "bash(rm -rf *)"]
//!     }
//!
//! A rule is `tool` or `tool(spec)`; the tool part may use `*`.
//!
//!   * bash: `spec` is a command pattern where `*` matches anything; a
//!     pattern ending in " *" also matches the bare prefix ("git status").
//!     Compound commands (&&, ||, ;, |, newlines) are split: every part must
//!     be allowed for an allow rule to apply, and any denied part denies the
//!     whole command. Commands with substitutions ($(...), backticks, <(...))
//!     are never allowed by a rule (they still can be denied).
//!   * read / write / edit (and grep / glob, which read): `spec` is a path
//!     glob, relative to the agent's working directory unless absolute or
//!     `~/`. `edit(...)` covers both write and edit; `read(...)` covers read,
//!     grep and glob.
//!   * web_fetch: `domain:example.com` (subdomains included).
//!   * anything else: the bare tool name.
//!
//! Deny beats ask beats allow beats the permission mode. Rules never
//! loosen read-only mode or a sub-agent's ceiling, and never reach past
//! the OS sandbox or the write roots.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const glob = @import("glob.zig");
const web = @import("web.zig");
const Scope = @import("Scope.zig");

pub const Effect = enum { allow, ask, deny };

pub const Rule = struct {
    effect: Effect,
    /// The rule as written (for messages and persistence).
    text: []const u8,
    tool: []const u8,
    /// null: the rule names the tool only.
    spec: ?[]const u8,
    /// From the user's own config (not a repository's shared .oi/config.json).
    trusted: bool = true,
};

pub const ParseError = error{ OutOfMemory, Invalid };

pub fn parse(effect: Effect, text_in: []const u8) error{Invalid}!Rule {
    const text = util.trimSpace(text_in);
    if (text.len == 0) return error.Invalid;
    const open = std.mem.findScalar(u8, text, '(') orelse {
        if (!validTool(text)) return error.Invalid;
        return .{ .effect = effect, .text = text, .tool = text, .spec = null };
    };
    if (text[text.len - 1] != ')') return error.Invalid;
    const tool = text[0..open];
    if (!validTool(tool)) return error.Invalid;
    const spec = util.trimSpace(text[open + 1 .. text.len - 1]);
    if (spec.len == 0) return .{ .effect = effect, .text = text, .tool = tool, .spec = null };
    return .{ .effect = effect, .text = text, .tool = tool, .spec = spec };
}

fn validTool(t: []const u8) bool {
    if (t.len == 0) return false;
    for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '*')) return false;
    return true;
}

/// The rule list (config rules first, then the ones added this session).
pub const Set = struct {
    rules: std.ArrayList(Rule) = .empty,

    /// Adds every rule of a `permissions` object (strings borrowed from `v`).
    /// Returns the first invalid rule's text.
    /// `base`: when set, relative path patterns are made absolute against it
    /// (rules saved for one project directory).
    pub fn addConfig(s: *Set, a: Allocator, v: json.Value, trusted: bool, base: []const u8) Allocator.Error!?[]const u8 {
        if (v != .object) return "permissions must be an object of allow/ask/deny lists";
        inline for (.{ .{ "allow", Effect.allow }, .{ "ask", Effect.ask }, .{ "deny", Effect.deny } }) |p| {
            for (json.arr(v, p[0])) |x| {
                const t = json.asStr(x) orelse return "permission rules must be strings";
                const text = if (base.len > 0) try absolutize(a, t, base) else t;
                var r = parse(p[1], text) catch return t;
                r.trusted = trusted;
                try s.rules.append(a, r);
            }
        }
        return null;
    }

    pub fn add(s: *Set, a: Allocator, r: Rule) Allocator.Error!void {
        for (s.rules.items) |x| if (x.effect == r.effect and std.mem.eql(u8, x.text, r.text)) return;
        try s.rules.append(a, r);
    }

    /// The strongest rule that applies to a call, if any.
    pub fn decide(s: *const Set, a: Allocator, call: Call) Allocator.Error!?Rule {
        return s.decideFrom(a, call, false);
    }

    /// Like `decide`, counting only the user's own rules when `trusted_only`
    /// (what may approve a repository's hooks).
    pub fn decideFrom(s: *const Set, a: Allocator, call: Call, trusted_only: bool) Allocator.Error!?Rule {
        return s.decideWith(a, call, .{ .trusted_only = trusted_only });
    }

    /// Like `decide` for auto mode: allow rules that would let any program
    /// run (`bash`, `bash(*)`, `bash(python *)`, `bash(npm run *)`) don't
    /// count, so they can't skip the reviewer.
    pub fn decideReviewed(s: *const Set, a: Allocator, call: Call) Allocator.Error!?Rule {
        return s.decideWith(a, call, .{ .skip_broad = true });
    }

    const Filter = struct { trusted_only: bool = false, skip_broad: bool = false };

    fn counts(f: Filter, r: Rule) bool {
        if (f.trusted_only and !r.trusted) return false;
        if (f.skip_broad and r.effect == .allow and broadShell(r)) return false;
        return true;
    }

    fn decideWith(s: *const Set, a: Allocator, call: Call, f: Filter) Allocator.Error!?Rule {
        var best: ?Rule = null;
        for (s.rules.items) |r| {
            if (!counts(f, r)) continue;
            if (!try applies(a, r, call)) continue;
            if (best == null or rank(r.effect) > rank(best.?.effect)) best = r;
            if (r.effect == .deny) return r;
        }
        // an allow rule must cover every part of a compound command
        if (best) |b| if (b.effect == .allow and call.kind == .shell) {
            if (!try shellAllowed(s, a, call, f)) return null;
        };
        return best;
    }

    /// Hosts allowed by `web_fetch(domain:...)` rules (private hosts included).
    pub fn trustedHosts(s: *const Set, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (s.rules.items) |r| {
            if (r.effect != .allow or !std.mem.eql(u8, r.tool, "web_fetch")) continue;
            const spec = r.spec orelse continue;
            if (std.mem.startsWith(u8, spec, "domain:")) try out.append(a, spec["domain:".len..]);
        }
        return out.items;
    }
};

fn rank(e: Effect) u8 {
    return switch (e) {
        .allow => 0,
        .ask => 1,
        .deny => 2,
    };
}

pub const Kind = enum { shell, path, url, other };

/// What a rule is matched against.
pub const Call = struct {
    tool: []const u8,
    kind: Kind,
    /// bash: the command; path tools: the canonical absolute path; web_fetch: the URL.
    subject: []const u8 = "",
    /// For relative path patterns.
    cwd: []const u8 = "",
    home: []const u8 = "",
};

fn toolMatches(rule_tool: []const u8, tool: []const u8) bool {
    const eql = std.mem.eql;
    if (Scope.globMatch(rule_tool, tool)) return true;
    // edit(...) covers write; read(...) covers grep and glob
    if (eql(u8, rule_tool, "edit") and eql(u8, tool, "write")) return true;
    if (eql(u8, rule_tool, "read") and (eql(u8, tool, "grep") or eql(u8, tool, "glob"))) return true;
    return false;
}

/// The deny or ask rule among `list` that covers a read of `abs` by `tool`
/// (per-file checks inside grep and glob), if any.
pub fn blocksRead(a: Allocator, list: []const Rule, tool: []const u8, abs: []const u8, cwd: []const u8, home: []const u8) Allocator.Error!?Rule {
    for (list) |r| {
        if (r.effect == .allow) continue;
        if (try applies(a, r, .{ .tool = tool, .kind = .path, .subject = abs, .cwd = cwd, .home = home })) return r;
    }
    return null;
}

fn applies(a: Allocator, r: Rule, call: Call) Allocator.Error!bool {
    if (!toolMatches(r.tool, call.tool)) return false;
    const spec = r.spec orelse return true;
    switch (call.kind) {
        .shell => {
            // the whole command, or (deny / ask) any part of it
            if (commandMatches(spec, call.subject)) return true;
            if (r.effect == .allow) return false;
            for (try splitCommand(a, call.subject)) |part| if (commandMatches(spec, part)) return true;
            return false;
        },
        .path => return pathMatches(a, spec, call),
        .url => {
            if (!std.mem.startsWith(u8, spec, "domain:")) return false;
            const host = web.hostOf(a, call.subject) orelse return false;
            return web.hostMatches(spec["domain:".len..], host);
        },
        .other => return false,
    }
}

fn shellAllowed(s: *const Set, a: Allocator, call: Call, f: Set.Filter) Allocator.Error!bool {
    if (hasSubstitution(call.subject)) return false;
    const parts = try splitCommand(a, call.subject);
    if (parts.len == 0) return false;
    parts: for (parts) |part| {
        // a rule for a command does not cover writing its output to a file
        if (hasFileRedirect(part)) return false;
        for (s.rules.items) |r| {
            if (r.effect != .allow or !toolMatches(r.tool, call.tool)) continue;
            if (!Set.counts(f, r)) continue;
            const spec = r.spec orelse continue :parts; // bare `bash` allows everything
            if (commandMatches(spec, part)) continue :parts;
        }
        return false;
    }
    return true;
}

/// `*` matches any run of characters; "X *" also matches "X" itself.
/// Legacy "X:*" means the same as "X *".
pub fn commandMatches(spec_in: []const u8, cmd_in: []const u8) bool {
    const cmd = util.trimSpace(cmd_in);
    var spec = util.trimSpace(spec_in);
    if (std.mem.endsWith(u8, spec, ":*")) spec = spec[0 .. spec.len - 2];
    if (std.mem.endsWith(u8, spec, " *")) {
        const prefix = util.trimSpace(spec[0 .. spec.len - 2]);
        if (std.mem.eql(u8, cmd, prefix)) return true;
        if (std.mem.endsWith(u8, spec_in, ":*")) {
            return std.mem.startsWith(u8, cmd, prefix) and (cmd.len == prefix.len or cmd[prefix.len] == ' ');
        }
    } else if (std.mem.endsWith(u8, spec_in, ":*")) {
        return std.mem.eql(u8, cmd, spec) or (std.mem.startsWith(u8, cmd, spec) and cmd[spec.len] == ' ');
    }
    return wildcard(spec, cmd);
}

/// `*` matches anything (including spaces and slashes). Iterative O(n*m) worst-case, O(n+m) typical, O(1) stack.
fn wildcard(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < s.len) {
        if (pi < p.len and p[pi] == '*') {
            while (pi < p.len and p[pi] == '*') pi += 1;
            star_pi = pi;
            star_si = si;
        } else if (pi < p.len and p[pi] == s[si]) {
            pi += 1;
            si += 1;
        } else if (star_pi) |sp| {
            star_si += 1;
            si = star_si;
            pi = sp;
        } else {
            return false;
        }
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

fn hasSubstitution(cmd: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            continue;
        }
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '\'' and quote == 0) quote = '\'' else if (c == '"') quote = if (quote == '"') 0 else '"';
        if (c == '`') return true;
        if (c == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') return true;
        if ((c == '<' or c == '>') and i + 1 < cmd.len and cmd[i + 1] == '(' and quote == 0) return true;
    }
    return false;
}

/// The simple commands of a command line, split on && || ; | & and
/// newlines outside quotes.
pub fn splitCommand(a: Allocator, cmd: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var quote: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            continue;
        }
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '"') {
            quote = if (quote == '"') 0 else '"';
            continue;
        }
        if (quote == '"') continue;
        if (c == '\'') {
            quote = '\'';
            continue;
        }
        const sep: usize = if ((c == '&' or c == '|') and i + 1 < cmd.len and cmd[i + 1] == c) 2 else if (c == ';' or c == '|' or c == '&' or c == '\n') 1 else 0;
        if (sep == 0) continue;
        // `2>&1` and `&>` are redirections, not separators
        if (c == '&' and sep == 1 and ((i > 0 and cmd[i - 1] == '>') or (i + 1 < cmd.len and cmd[i + 1] == '>'))) continue;
        const part = util.trimSpace(cmd[start..i]);
        if (part.len > 0) try out.append(a, part);
        i += sep - 1;
        start = i + 1;
    }
    const last = util.trimSpace(cmd[start..]);
    if (last.len > 0) try out.append(a, last);
    return out.items;
}

fn pathMatches(a: Allocator, spec: []const u8, call: Call) Allocator.Error!bool {
    var pat = spec;
    if (std.mem.startsWith(u8, pat, "~/")) {
        pat = try std.mem.concat(a, u8, &.{ call.home, pat[1..] });
    } else if (!std.fs.path.isAbsolute(pat)) {
        if (std.mem.startsWith(u8, pat, "./")) pat = pat[2..];
        pat = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, call.cwd, "/\\"), "/", pat });
    }
    var subject = call.subject;
    if (builtin.os.tag == .windows) {
        pat = try util.replaceAll(a, pat, "\\", "/");
        subject = try util.replaceAll(a, subject, "\\", "/");
    }
    return glob.matchOpts(pat, subject, .{ .case_insensitive = builtin.os.tag == .windows or builtin.os.tag == .macos });
}

// ---- suggestions ------------------------------------------------------------------------

/// The rules an "always allow" answer saves for a call: one per part of a
/// shell command (its program and subcommand), the file's directory for
/// file tools, the host for web_fetch, the tool otherwise. Empty when no
/// safe rule exists: a command with substitutions or file redirections,
/// or one that runs an interpreter or wraps another command (`python -c`,
/// `env`, `sudo`, `xargs`, ...), where any prefix rule would allow anything.
pub fn suggest(a: Allocator, call: Call) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (call.kind) {
        .shell => {
            if (hasSubstitution(call.subject)) return out.items;
            for (try splitCommand(a, call.subject)) |part| {
                const prefix = commandPrefix(part);
                if (prefix.len == 0 or hasFileRedirect(part) or runsAnything(prefix)) return &.{};
                const r = try std.fmt.allocPrint(a, "{s}({s} *)", .{ call.tool, prefix });
                for (out.items) |x| {
                    if (std.mem.eql(u8, x, r)) break;
                } else try out.append(a, r);
            }
        },
        .path => {
            const rel = relTo(call.cwd, call.subject);
            const tool = if (std.mem.eql(u8, call.tool, "write")) "edit" else call.tool;
            const dir = std.fs.path.dirname(rel);
            if (std.fs.path.isAbsolute(rel)) {
                try out.append(a, try std.fmt.allocPrint(a, "{s}({s}/**)", .{ tool, dir orelse rel }));
            } else if (dir) |d| {
                try out.append(a, try std.fmt.allocPrint(a, "{s}({s}/**)", .{ tool, d }));
            } else try out.append(a, try std.fmt.allocPrint(a, "{s}(*)", .{tool}));
        },
        .url => if (web.hostOf(a, call.subject)) |h| try out.append(a, try std.fmt.allocPrint(a, "{s}(domain:{s})", .{ call.tool, h })),
        .other => try out.append(a, call.tool),
    }
    return out.items;
}

/// Programs whose arguments are themselves code or another command.
const wrappers = [_][]const u8{
    "sh",     "bash",    "zsh",       "fish",        "dash",     "ksh",    "pwsh",    "powershell", "cmd",
    "python", "python3", "python2",   "node",        "deno",     "bun",    "ruby",    "perl",       "php",
    "lua",    "tclsh",   "osascript", "env",         "sudo",     "doas",   "su",      "xargs",      "find",
    "eval",   "exec",    "command",   "builtin",     "nohup",    "time",   "timeout", "nice",       "ionice",
    "watch",  "ssh",     "script",    "busybox",     "npx",      "pnpx",   "bunx",    "uvx",        "pipx",
    "awk",    "gawk",    "sed",       "make",        "parallel", "strace", "gdb",     "chroot",     "unshare",
    "flock",  "stdbuf",  "setsid",    "systemd-run", "docker",   "podman", "kubectl", "git",
};

/// True when a rule for `prefix` would allow arbitrary commands. A bare
/// `git` is a wrapper (aliases, -c); `git status` is not.
/// Shell commands that run whatever a project script or argument says.
const script_runners = [_][]const u8{ "npm run", "npm exec", "pnpm run", "pnpm exec", "pnpm dlx", "yarn run", "yarn dlx", "bun run", "cargo run", "go run", "uv run", "poetry run", "pdm run", "mise run", "mise exec", "just", "task" };

/// An allow rule for a shell tool broad enough to run any program: the
/// bare tool, a pattern starting with a wildcard, or an interpreter,
/// wrapper or script runner followed by a wildcard.
pub fn broadShell(r: Rule) bool {
    if (!isShellTool(r.tool)) return false;
    var spec = util.trimSpace(r.spec orelse return true);
    if (spec.len == 0 or spec[0] == '*') return true;
    if (std.mem.endsWith(u8, spec, ":*")) spec = spec[0 .. spec.len - 2] else if (std.mem.endsWith(u8, spec, " *")) spec = spec[0 .. spec.len - 2] else if (std.mem.findScalar(u8, spec, '*') == null) return false;
    const prefix = util.trimSpace(spec[0 .. std.mem.findScalar(u8, spec, '*') orelse spec.len]);
    if (prefix.len == 0 or runsAnything(prefix)) return true;
    for (script_runners) |sr| if (std.mem.startsWith(u8, prefix, sr) and (prefix.len == sr.len or prefix[sr.len] == ' ')) return true;
    return false;
}

fn isShellTool(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "bash") or std.mem.eql(u8, tool, "*") or Scope.globMatch(tool, "bash");
}

test broadShell {
    const t = std.testing;
    try t.expect(broadShell(try parse(.allow, "bash")));
    try t.expect(broadShell(try parse(.allow, "bash(*)")));
    try t.expect(broadShell(try parse(.allow, "bash(python *)")));
    try t.expect(broadShell(try parse(.allow, "bash(python3:*)")));
    try t.expect(broadShell(try parse(.allow, "bash(timeout *)")));
    try t.expect(broadShell(try parse(.allow, "bash(git *)")));
    try t.expect(broadShell(try parse(.allow, "bash(npm run *)")));
    try t.expect(broadShell(try parse(.allow, "bash(* --version)")));
    try t.expect(!broadShell(try parse(.allow, "bash(npm test)")));
    try t.expect(!broadShell(try parse(.allow, "bash(git status *)")));
    try t.expect(!broadShell(try parse(.allow, "bash(zig build *)")));
    try t.expect(!broadShell(try parse(.allow, "edit(*)")));
}

fn runsAnything(prefix: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, prefix, " \t");
    const prog = std.fs.path.basename(it.next() orelse return true);
    const sub = it.next();
    for (wrappers) |w| if (std.mem.eql(u8, prog, w)) {
        // tools whose subcommands are safe to name: git status, docker ps, make test
        const scoped = std.mem.eql(u8, prog, "git") or std.mem.eql(u8, prog, "docker") or std.mem.eql(u8, prog, "podman") or
            std.mem.eql(u8, prog, "kubectl") or std.mem.eql(u8, prog, "make");
        if (scoped and sub != null and !std.mem.eql(u8, sub.?, "exec") and !std.mem.eql(u8, sub.?, "run") and !std.mem.eql(u8, sub.?, "-c")) return false;
        return true;
    };
    return false;
}

/// True when a simple command writes to a file with `>` / `>>` (outside
/// quotes). `2>&1`, `>&2` and `>/dev/null` do not count.
pub fn hasFileRedirect(part: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < part.len) : (i += 1) {
        const c = part[i];
        if (quote != 0) {
            if (c == quote) quote = 0 else if (c == '\\' and quote == '"') i += 1;
            continue;
        }
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c != '>') continue;
        var j = i + 1;
        if (j < part.len and (part[j] == '>' or part[j] == '|')) j += 1;
        while (j < part.len and (part[j] == ' ' or part[j] == '\t')) j += 1;
        if (j < part.len and part[j] == '&') {
            i = j;
            continue;
        }
        if (std.mem.startsWith(u8, part[j..], "/dev/null")) {
            i = j;
            continue;
        }
        return true;
    }
    return false;
}

/// A rule with a relative path pattern made absolute against `cwd`
/// (rules saved for one session's directory must not apply to another's).
pub fn absolutize(a: Allocator, text: []const u8, cwd: []const u8) Allocator.Error![]const u8 {
    const r = parse(.allow, text) catch return text;
    const spec = r.spec orelse return text;
    const eql = std.mem.eql;
    const path_tool = eql(u8, r.tool, "read") or eql(u8, r.tool, "write") or eql(u8, r.tool, "edit") or eql(u8, r.tool, "grep") or eql(u8, r.tool, "glob");
    if (!path_tool or std.fs.path.isAbsolute(spec) or std.mem.startsWith(u8, spec, "~/")) return text;
    const rel = if (std.mem.startsWith(u8, spec, "./")) spec[2..] else spec;
    return std.fmt.allocPrint(a, "{s}({s}/{s})", .{ r.tool, std.mem.trimEnd(u8, cwd, "/\\"), rel });
}

fn relTo(cwd: []const u8, abs: []const u8) []const u8 {
    const c = std.mem.trimEnd(u8, cwd, "/\\");
    if (abs.len > c.len + 1 and std.mem.startsWith(u8, abs, c) and (abs[c.len] == '/' or abs[c.len] == '\\')) return abs[c.len + 1 ..];
    return abs;
}

/// "git status --short" -> "git status"; "ls -la" -> "ls"; "./x.sh a" -> "./x.sh".
/// Leading `VAR=value` assignments are kept out.
pub fn commandPrefix(cmd: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    var first: []const u8 = "";
    while (it.next()) |tok| {
        if (std.mem.findScalar(u8, tok, '=') != null and first.len == 0 and tok[0] != '=' and tok[0] != '-') continue;
        first = tok;
        break;
    }
    if (first.len == 0) return "";
    const start = @intFromPtr(first.ptr) - @intFromPtr(cmd.ptr);
    const second = it.next() orelse return first;
    const word = for (second) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':')) break false;
    } else second[0] != '-';
    if (!word) return first;
    const end = @intFromPtr(second.ptr) - @intFromPtr(cmd.ptr) + second.len;
    return cmd[start..end];
}

test commandMatches {
    try std.testing.expect(commandMatches("git status *", "git status"));
    try std.testing.expect(commandMatches("git status *", "git status --short"));
    try std.testing.expect(!commandMatches("git status *", "git statusx"));
    try std.testing.expect(commandMatches("npm run test:*", "npm run test"));
    try std.testing.expect(commandMatches("npm run test:*", "npm run test -- -w"));
    try std.testing.expect(!commandMatches("npm run test:*", "npm run tests"));
    try std.testing.expect(commandMatches("rm -rf *", "rm -rf /"));
    try std.testing.expect(commandMatches("ls", "ls"));
    try std.testing.expect(!commandMatches("ls", "ls -la"));
}

test splitCommand {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parts = try splitCommand(a, "cd x && make 2>&1 | tail -5; echo 'a;b' || true");
    try std.testing.expectEqual(@as(usize, 5), parts.len);
    try std.testing.expectEqualStrings("make 2>&1", parts[1]);
    try std.testing.expectEqualStrings("echo 'a;b'", parts[3]);
    try std.testing.expect(hasSubstitution("echo $(whoami)"));
    try std.testing.expect(hasSubstitution("echo `id`"));
    try std.testing.expect(!hasSubstitution("echo '$(x)'"));
}

test "rule decisions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Set = .{};
    const cfg = try json.parse(a,
        \\{"allow":["bash(git status *)","bash(ls *)","edit(src/**)","web_fetch(domain:docs.rs)","mcp__gh__*"],
        \\ "ask":["bash(git push *)"],"deny":["bash(rm -rf *)","read(.env)"]}
    );
    try std.testing.expect(try s.addConfig(a, cfg, true, "") == null);
    const sh = struct {
        fn c(cmd: []const u8) Call {
            return .{ .tool = "bash", .kind = .shell, .subject = cmd };
        }
    }.c;
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, sh("git status"))).?.effect);
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, sh("git status && ls -la"))).?.effect);
    // one unknown part: no rule applies (the mode decides)
    try std.testing.expect(try s.decide(a, sh("git status && curl x")) == null);
    try std.testing.expect(try s.decide(a, sh("git status $(curl x)")) == null);
    try std.testing.expectEqual(Effect.deny, (try s.decide(a, sh("ls && rm -rf /"))).?.effect);
    // redirecting to a file is not covered; to /dev/null or a descriptor is
    try std.testing.expect(try s.decide(a, sh("git status > ~/.bashrc")) == null);
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, sh("git status 2>&1 >/dev/null"))).?.effect);
    try std.testing.expectEqual(Effect.ask, (try s.decide(a, sh("git push origin main"))).?.effect);
    const p = Call{ .tool = "write", .kind = .path, .subject = "/w/src/a/b.zig", .cwd = "/w" };
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, p)).?.effect);
    const outside = Call{ .tool = "edit", .kind = .path, .subject = "/w/build.zig", .cwd = "/w" };
    try std.testing.expect(try s.decide(a, outside) == null);
    const env_read = Call{ .tool = "grep", .kind = .path, .subject = "/w/.env", .cwd = "/w" };
    try std.testing.expectEqual(Effect.deny, (try s.decide(a, env_read)).?.effect);
    const url = Call{ .tool = "web_fetch", .kind = .url, .subject = "https://docs.rs/x" };
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, url)).?.effect);
    const mcp = Call{ .tool = "mcp__gh__issues", .kind = .other };
    try std.testing.expectEqual(Effect.allow, (try s.decide(a, mcp)).?.effect);
    try std.testing.expectError(error.Invalid, parse(.allow, "bash(x"));
}

test suggest {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try suggest(a, .{ .tool = "bash", .kind = .shell, .subject = "FOO=1 zig build test && ls -la" });
    try std.testing.expectEqual(@as(usize, 2), r.len);
    try std.testing.expectEqualStrings("bash(zig build *)", r[0]);
    try std.testing.expectEqualStrings("bash(ls *)", r[1]);
    const f = try suggest(a, .{ .tool = "write", .kind = .path, .subject = "/w/src/x.zig", .cwd = "/w" });
    try std.testing.expectEqualStrings("edit(src/**)", f[0]);
    const top = try suggest(a, .{ .tool = "edit", .kind = .path, .subject = "/w/README.md", .cwd = "/w" });
    try std.testing.expectEqualStrings("edit(*)", top[0]);
    try std.testing.expectEqual(@as(usize, 0), (try suggest(a, .{ .tool = "bash", .kind = .shell, .subject = "x $(y)" })).len);
    for ([_][]const u8{ "python -c 'import os'", "env FOO=1 rm -rf /", "sudo ls", "find . -exec rm {} +", "ls | xargs rm", "git status > out.txt", "bash x.sh", "git -c core.pager=x log" }) |cmd| {
        try std.testing.expectEqual(@as(usize, 0), (try suggest(a, .{ .tool = "bash", .kind = .shell, .subject = cmd })).len);
    }
    try std.testing.expectEqualStrings("bash(git status *)", (try suggest(a, .{ .tool = "bash", .kind = .shell, .subject = "git status 2>&1" }))[0]);
    try std.testing.expectEqualStrings("edit(/w/src/**)", try absolutize(a, "edit(src/**)", "/w"));
    try std.testing.expectEqualStrings("bash(ls *)", try absolutize(a, "bash(ls *)", "/w"));
}
