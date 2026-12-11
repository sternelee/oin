//! Configuration: defaults, then ~/.config/oi/config.json, then
//! <cwd>/.oi/config.json, then this project's entry in
//! ~/.config/oi/projects.json (later files win key by key; lists such as
//! write_roots, permission rules and hooks accumulate), then OI_* env vars.
//! Command-line flags are applied by the caller on top.
//!
//! The project's own .oi/config.json is shared with (and written by) the
//! repository, so it is not trusted to run commands: its hooks need
//! approval, and its rules and permission mode cannot approve them.
//! projects.json lives in the user's config home, keyed by the project's
//! absolute path; "always allow" answers are saved there.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const rules = @import("rules.zig");
const web = @import("web.zig");

pub const PermissionMode = enum {
    /// Reads auto-approved; writes, shell and MCP ask.
    ask,
    /// Reads and in-workspace edits run; shell, MCP, web and other risky
    /// calls are judged by a reviewer model (reviewer.zig) first.
    auto,
    /// Every call is approved, unreviewed (hard limits and deny rules
    /// still apply).
    yolo,
    /// Writes, shell and MCP are denied.
    read_only,

    pub fn parse(s: []const u8) ?PermissionMode {
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "yolo")) return .yolo;
        inline for (.{ "read-only", "readonly", "read_only" }) |n| if (std.mem.eql(u8, s, n)) return .read_only;
        return null;
    }

    pub fn name(m: PermissionMode) []const u8 {
        return switch (m) {
            .ask => "ask",
            .auto => "auto",
            .yolo => "yolo",
            .read_only => "read-only",
        };
    }

    /// Shift+Tab order.
    pub fn next(m: PermissionMode) PermissionMode {
        return switch (m) {
            .ask => .auto,
            .auto => .yolo,
            .yolo => .read_only,
            .read_only => .ask,
        };
    }
};

pub const SandboxMode = enum {
    /// Shell, hooks and stdio MCP children run unconfined; the permission
    /// mode alone decides what they may do.
    off,
    /// Use the OS sandbox when the kernel supports it, warn otherwise.
    on,
    /// Refuse to run shell/MCP without an OS sandbox.
    require,

    pub fn parse(s: []const u8) ?SandboxMode {
        if (std.mem.eql(u8, s, "auto")) return .on;
        return std.meta.stringToEnum(SandboxMode, s);
    }
};

pub const PromptCache = enum {
    @"5m",
    @"1h",
    off,
};

pub const default_model = "anthropic/claude-opus-5-5";
pub const effort_levels = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

pub const Config = struct {
    cwd: []const u8,
    data_dir: []const u8,
    db_path: []const u8,
    /// Ephemeral session (`--no-save`): in-memory store, no prompt history or
    /// tool-output spills written to disk.
    no_save: bool = false,
    /// Only "mock" is special (tests); otherwise part of `model`.
    provider: []const u8 = "",
    /// "provider/model"; bare ids resolve through the catalog.
    model: []const u8 = default_model,
    /// none|minimal|low|medium|high|xhigh|max, clamped per model.
    effort: []const u8 = "high",
    /// Fast mode (premium-priced faster output) where the model has it.
    fast: bool = false,
    /// Output token cap per request (0 = use the model's max_output, fallback 64000).
    max_tokens: u32 = 0,
    prompt_cache: PromptCache = .@"5m",
    /// User provider definitions (catalog.applyConfig).
    providers: ?json.Value = null,
    mode: PermissionMode = .auto,
    sandbox: SandboxMode = .off,
    /// Outbound TCP from shell/MCP children.
    network: bool = true,
    write_roots: std.ArrayList([]const u8) = .empty,
    max_steps: u32 = 200,
    /// Input tokens that trigger compaction.
    compact_threshold: i64 = 400_000,
    mock_script: []const u8 = "",
    bash_timeout_ms: u32 = 120_000,
    codemode_mem_mb: u32 = 64,
    codemode_ms: u32 = 60_000,
    plugin_mem_mb: u32 = 128,
    plugin_files: std.ArrayList([]const u8) = .empty,
    no_plugins: bool = false,
    /// Per-plugin settings (`plugins` in config files), by plugin name.
    plugins: std.ArrayList(PluginSettings) = .empty,
    /// Install new releases in the background.
    auto_update: bool = true,
    /// Name new sessions with a small model (title.zig).
    titles: bool = true,
    /// "provider/model" for titles ("" = a small model on the session's
    /// provider).
    title_model: []const u8 = "",
    /// The `agent` tool: on, explicit (only when the user asks), or off.
    subagents: Subagents = .on,
    /// Running sub-agents across the whole kernel; more wait in a queue.
    subagent_max_parallel: u32 = 6,
    /// How deep agents may nest (1 = children cannot spawn children).
    subagent_max_depth: u8 = 1,
    /// Stop a root turn (and its sub-agents) once its estimated cost
    /// crosses this many USD (0 = no budget).
    budget_usd: f64 = 0,
    /// The user chose the permission mode (in their own config files, with
    /// a flag, or at runtime) rather than taking the default or a project's
    /// shared .oi/config.json. Only yolo mode the user chose approves
    /// project hooks.
    mode_by_user: bool = false,
    /// The auto-mode reviewer (reviewer.zig); only from the user's own files.
    auto_mode: AutoMode = .{},
    /// Allow / ask / deny rules (rules.zig), all files combined.
    permissions: rules.Set = .{},
    /// Shell hooks (hooks.zig), all files combined, in file order.
    hooks: std.ArrayList(HookSpec) = .empty,
    /// `web_fetch` settings (only honored from the user's own config files).
    web_fetch: web.FetchConfig = .{},
    web_search: web.SearchConfig = .{},
    /// Skill discovery settings (`skills` in config files).
    skills: SkillsConfig = .{},
};

/// Skill discovery settings (`skills` in config files).
pub const SkillsConfig = struct {
    /// Scan shared `.agents/skills` directories (`~/.agents/skills` and
    /// `<cwd>/.agents/skills`). An untrusted project `.oi/config.json` may
    /// disable this, but cannot re-enable it after user config disabled it.
    shared_roots: bool = true,
    /// Skill names to suppress across all roots. Accumulates across files so
    /// an untrusted project config cannot clear user exclusions.
    exclude: std.ArrayList([]const u8) = .empty,
    /// Additional skill root directories (scanned after the built-in roots).
    /// Untrusted project configs may only add paths inside `cwd`.
    roots: std.ArrayList(SkillRoot) = .empty,

    pub fn isExcluded(s: *const SkillsConfig, name: []const u8) bool {
        for (s.exclude.items) |ex| if (std.mem.eql(u8, ex, name)) return true;
        return false;
    }
};

pub const SkillRoot = struct {
    path: []const u8,
    /// From the user's own config files (`config.json` or `projects.json`).
    /// Roots from a project's shared `.oi/config.json` are confined to `cwd`.
    trusted: bool = true,
};

/// Auto-mode reviewer settings. Each list holds plain-text policy lines
/// added to the built-in ones.
pub const AutoMode = struct {
    /// "provider/model" for the reviewer ("" = the agent's own model).
    model: []const u8 = "",
    /// Facts about where the agent runs: trusted repos, domains, buckets.
    environment: std.ArrayList([]const u8) = .empty,
    /// Actions the reviewer should allow.
    allow: std.ArrayList([]const u8) = .empty,
    /// Actions the reviewer should always block.
    deny: std.ArrayList([]const u8) = .empty,
};

/// One plugin's `plugins.<name>` settings, all files combined.
pub const PluginSettings = struct {
    /// The plugin's file name without `.js`.
    name: []const u8,
    /// A plugin found in a plugins directory loads only when enabled
    /// (`--plugin` files always load).
    enabled: bool = true,
    /// `oi.config.options`: later files win key by key.
    options: json.Value = .null,
    /// Hosts `oi.fetch` may reach ("example.com" covers its subdomains,
    /// "*.example.com" only them). Only the user's own files grant hosts.
    net: std.ArrayList([]const u8) = .empty,
    /// Credentials `oi.fetch` sends for the plugin (`oi.secret(name)`); the
    /// plugin never sees their values. Only the user's own files declare them.
    secrets: std.ArrayList(SecretRef) = .empty,

    pub fn secret(ps: *const PluginSettings, name: []const u8) ?SecretRef {
        for (ps.secrets.items) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }
};

/// A credential reference: `{"env": "VAR"}` or `{"keychain": "name"}`,
/// optionally with a `"prefix"` ("Bearer ") put before the value.
pub const SecretRef = struct {
    name: []const u8,
    env: []const u8 = "",
    keychain: []const u8 = "",
    prefix: []const u8 = "",
};

/// The settings for plugin `name`, if any file has them.
pub fn pluginSettings(cfg: *const Config, name: []const u8) ?*const PluginSettings {
    for (cfg.plugins.items) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

pub const HookEvent = enum {
    session_start,
    user_prompt,
    before_tool,
    after_tool,
    stop,
    notification,
};

/// One configured shell hook.
pub const HookSpec = struct {
    event: HookEvent,
    command: []const u8,
    /// Regular expression over the tool name (tool events); "" = every tool.
    matcher: []const u8 = "",
    timeout_ms: u32 = 60_000,
    /// From the user's own files (config.json or projects.json in the config
    /// home). Hooks from a project's shared .oi/config.json run only after
    /// approval, like any shell command.
    trusted: bool = true,
};

pub const Subagents = enum {
    on,
    /// Offered, but described as "only when the user asks for it".
    explicit,
    off,
};

/// Defaults for this process: cwd, data dir and database path.
pub fn defaults(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Config {
    const cwd = try std.process.currentPathAlloc(io, arena);
    const data_dir = if (env.get("XDG_DATA_HOME")) |x| (if (x.len > 0) try util.join(arena, &.{ x, "oi" }) else null) else null;
    const dd = data_dir orelse try util.join(arena, &.{ util.homeDir(env), ".local", "share", "oi" });
    return .{
        .cwd = cwd,
        .data_dir = dd,
        .db_path = try util.join(arena, &.{ dd, "oi.db" }),
    };
}

/// A configuration problem: which file and what is wrong with it.
pub const Diagnostic = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn set(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{InvalidConfig} {
        d.len = if (std.fmt.bufPrint(&d.buf, fmt, args)) |s| s.len else |_| d.buf.len;
        return error.InvalidConfig;
    }

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }
};

pub const LoadError = error{ InvalidConfig, OutOfMemory };

/// Applies the user and project config files, then env overrides.
pub fn load(cfg: *Config, arena: Allocator, io: Io, env: *const std.process.Environ.Map, diag: *Diagnostic) LoadError!void {
    const files = [_]struct { path: []const u8, trusted: bool, project_entry: bool = false }{
        .{ .path = try util.join(arena, &.{ try util.configHome(arena, env), "config.json" }), .trusted = true },
        .{ .path = try util.join(arena, &.{ cfg.cwd, ".oi", "config.json" }), .trusted = false },
        .{ .path = try projectsPath(arena, env), .trusted = true, .project_entry = true },
    };
    for (files) |f| {
        const p = f.path;
        if (f.project_entry) {
            // projects.json may contain entries for many repositories; parse in a
            // scratch arena and clone only this cwd's entry into `arena`.
            var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();
            const data = util.readFile(sa, io, p, 4 << 20) orelse continue;
            const root = json.parseOrNull(sa, data) orelse return diag.set("{s}: invalid JSON", .{p});
            const entry = json.get(root, cfg.cwd) orelse continue;
            const cloned = try json.clone(arena, entry);
            applyJsonIn(cfg, arena, cloned, f.trusted, cfg.cwd, diag) catch |e| switch (e) {
                error.InvalidConfig => {
                    var inner: [512]u8 = undefined;
                    const m = inner[0..diag.len];
                    @memcpy(m, diag.message());
                    return diag.set("{s}: {s}", .{ p, m });
                },
                else => |x| return x,
            };
            continue;
        }
        const data = util.readFile(arena, io, p, 4 << 20) orelse continue;
        const v = json.parseOrNull(arena, data) orelse return diag.set("{s}: invalid JSON", .{p});
        applyJsonIn(cfg, arena, v, f.trusted, "", diag) catch |e| switch (e) {
            error.InvalidConfig => {
                var inner: [512]u8 = undefined;
                const m = inner[0..diag.len];
                @memcpy(m, diag.message());
                return diag.set("{s}: {s}", .{ p, m });
            },
            else => |x| return x,
        };
    }
    if (env.get("OI_PROVIDER")) |v| if (v.len > 0) {
        cfg.provider = v;
    };
    if (env.get("OI_MODEL")) |v| if (v.len > 0) {
        cfg.model = v;
    };
    if (env.get("OI_DB")) |v| if (v.len > 0) {
        cfg.db_path = v;
    };
    if (env.get("OI_MOCK_SCRIPT")) |v| if (v.len > 0) {
        cfg.mock_script = v;
        if (cfg.provider.len == 0) cfg.provider = "mock";
    };
}

/// The user's per-project settings: {"<absolute project path>": {config}}.
pub fn projectsPath(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    return util.join(a, &.{ try util.configHome(a, env), "projects.json" });
}

/// Applies one config document. Strings are borrowed from `v` (arena-owned).
pub fn applyJson(cfg: *Config, arena: Allocator, v: json.Value, diag: *Diagnostic) LoadError!void {
    return applyJsonFrom(cfg, arena, v, true, diag);
}

/// `trusted`: the document is the user's own (its hooks run without asking).
pub fn applyJsonFrom(cfg: *Config, arena: Allocator, v: json.Value, trusted: bool, diag: *Diagnostic) LoadError!void {
    return applyJsonIn(cfg, arena, v, trusted, "", diag);
}

/// `base`: relative path rules are anchored there (a projects.json entry).
fn applyJsonIn(cfg: *Config, arena: Allocator, v: json.Value, trusted: bool, base: []const u8, diag: *Diagnostic) LoadError!void {
    if (v != .object) return diag.set("config must be an object", .{});
    if (json.get(v, "permissions")) |pv| {
        if (try cfg.permissions.addConfig(arena, pv, trusted, base)) |bad| return diag.set("invalid permission rule \"{s}\" (use tool or tool(pattern))", .{bad});
    }
    if (json.get(v, "hooks")) |hv| try applyHooks(cfg, arena, hv, trusted, diag);
    if (json.get(v, "plugins")) |pv| try applyPlugins(cfg, arena, pv, trusted, diag);
    if (json.get(v, "skills")) |sv| try applySkills(cfg, arena, sv, trusted, diag);
    if (json.get(v, "web_fetch")) |wv| {
        // a repository can't relax private-IP DNS checks for itself
        web.applyFetchConfig(&cfg.web_fetch, wv, trusted) catch
            return diag.set("web_fetch must be {{\"allow_private_dns\": true|false}}", .{});
    }
    if (json.get(v, "web_search")) |wv| {
        cfg.web_search = web.parseSearchConfig(wv) catch
            return diag.set("web_search must be {{\"provider\": brave|tavily|exa|searxng|duckduckgo, \"url\", \"api_key\": {{\"env\"|\"keychain\": ...}}}} (searxng needs url)", .{});
    }
    if (json.str(v, "model").len > 0) cfg.model = json.str(v, "model");
    // legacy form {"provider": "openai", "model": "gpt-..."}
    const prov = json.str(v, "provider");
    if (prov.len > 0) {
        if (std.mem.eql(u8, prov, "mock")) {
            cfg.provider = prov;
        } else if (std.mem.findScalar(u8, cfg.model, '/') == null) {
            cfg.model = try std.mem.concat(arena, u8, &.{ prov, "/", cfg.model });
        }
    }
    if (json.get(v, "providers")) |pv| {
        // later files extend earlier ones
        if (cfg.providers) |*dst| {
            if (dst.* == .object and pv == .object) {
                var it = pv.object.iterator();
                while (it.next()) |e| try dst.object.put(arena, e.key_ptr.*, e.value_ptr.*);
            }
        } else cfg.providers = pv;
    }
    if (json.str(v, "effort").len > 0) cfg.effort = json.str(v, "effort");
    // true/false, or "on"/"off" as /fast saves it
    if (json.get(v, "fast")) |f| switch (f) {
        .bool => |b| cfg.fast = b,
        .string => |s| cfg.fast = std.mem.eql(u8, s, "on") or std.mem.eql(u8, s, "true"),
        else => {},
    };
    if (json.str(v, "prompt_cache").len > 0) {
        const s = json.str(v, "prompt_cache");
        cfg.prompt_cache = std.meta.stringToEnum(PromptCache, s) orelse
            return diag.set("prompt_cache must be 5m, 1h or off (got \"{s}\")", .{s});
    }
    inline for (.{
        .{ "max_tokens", "max_tokens" },
        .{ "max_steps", "max_steps" },
        .{ "compact_threshold", "compact_threshold" },
        .{ "bash_timeout_ms", "bash_timeout_ms" },
        .{ "codemode_mem_mb", "codemode_mem_mb" },
        .{ "codemode_timeout_ms", "codemode_ms" },
        .{ "plugin_mem_mb", "plugin_mem_mb" },
        .{ "subagent_max_parallel", "subagent_max_parallel" },
        .{ "subagent_max_depth", "subagent_max_depth" },
    }) |pair| {
        const n = json.int(v, pair[0]);
        if (n > 0) @field(cfg, pair[1]) = std.math.cast(@TypeOf(@field(cfg, pair[1])), n) orelse @field(cfg, pair[1]);
    }
    if (json.get(v, "network") != null) cfg.network = json.boolean(v, "network");
    if (json.get(v, "budget_usd")) |b| switch (b) {
        .float => |f| cfg.budget_usd = f,
        .integer => |n| cfg.budget_usd = @floatFromInt(n),
        else => return diag.set("budget_usd must be a number", .{}),
    };
    if (json.get(v, "subagents")) |sv| switch (sv) {
        .bool => |on| cfg.subagents = if (on) .on else .off,
        .string => |str| cfg.subagents = std.meta.stringToEnum(Subagents, str) orelse
            return diag.set("subagents must be true, false or \"explicit\" (got \"{s}\")", .{str}),
        else => return diag.set("subagents must be true, false or \"explicit\"", .{}),
    };
    if (json.get(v, "auto_update") != null) cfg.auto_update = json.boolean(v, "auto_update");
    if (json.get(v, "titles")) |tv| switch (tv) {
        .bool => |on| cfg.titles = on,
        .string => |str| {
            cfg.titles = true;
            cfg.title_model = str;
        },
        else => return diag.set("titles must be true, false or a \"provider/model\"", .{}),
    };
    if (json.str(v, "permission_mode").len > 0) {
        const s = json.str(v, "permission_mode");
        cfg.mode = PermissionMode.parse(s) orelse return diag.set("unknown permission_mode \"{s}\"", .{s});
        // a repository can't turn off review for itself
        if (!trusted and cfg.mode == .yolo) cfg.mode = .auto;
        cfg.mode_by_user = trusted;
    }
    if (json.get(v, "auto_mode")) |am| if (trusted) {
        if (am != .object) return diag.set("auto_mode must be an object", .{});
        if (json.str(am, "model").len > 0) cfg.auto_mode.model = json.str(am, "model");
        inline for (.{ "environment", "allow", "deny" }) |key| {
            for (json.arr(am, key)) |r| {
                const line = json.asStr(r) orelse return diag.set("auto_mode." ++ key ++ " must be a list of strings", .{});
                try @field(cfg.auto_mode, key).append(arena, line);
            }
        }
    };
    if (json.str(v, "sandbox").len > 0) {
        const s = json.str(v, "sandbox");
        cfg.sandbox = SandboxMode.parse(s) orelse return diag.set("unknown sandbox mode \"{s}\"", .{s});
    }
    for (json.arr(v, "write_roots")) |r| {
        if (json.asStr(r)) |s| try cfg.write_roots.append(arena, s);
    }
}

fn applyHooks(cfg: *Config, arena: Allocator, hv: json.Value, trusted: bool, diag: *Diagnostic) LoadError!void {
    if (hv != .object) return diag.set("hooks must be an object keyed by event", .{});
    var it = hv.object.iterator();
    while (it.next()) |e| {
        const event = std.meta.stringToEnum(HookEvent, e.key_ptr.*) orelse
            return diag.set("unknown hook event \"{s}\" (session_start, user_prompt, before_tool, after_tool, stop, notification)", .{e.key_ptr.*});
        const list = switch (e.value_ptr.*) {
            .array => |x| x.items,
            else => return diag.set("hooks.{s} must be a list", .{e.key_ptr.*}),
        };
        for (list) |h| {
            const cmd = if (json.asStr(h)) |str| str else json.str(h, "command");
            if (cmd.len == 0) return diag.set("hooks.{s}: every hook needs a command", .{e.key_ptr.*});
            const t = json.intOr(h, "timeout_ms", 60_000);
            try cfg.hooks.append(arena, .{
                .event = event,
                .command = cmd,
                .matcher = if (h == .object) json.str(h, "matcher") else "",
                .timeout_ms = @intCast(std.math.clamp(t, 1000, 30 * 60 * 1000)),
                .trusted = trusted,
            });
        }
    }
}

fn applyPlugins(cfg: *Config, arena: Allocator, pv: json.Value, trusted: bool, diag: *Diagnostic) LoadError!void {
    if (pv != .object) return diag.set("plugins must be an object keyed by plugin name", .{});
    var it = pv.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (v != .object) return diag.set("plugins.{s} must be an object", .{name});
        const ps = for (cfg.plugins.items) |*p| {
            if (std.mem.eql(u8, p.name, name)) break p;
        } else blk: {
            try cfg.plugins.append(arena, .{ .name = name });
            break :blk &cfg.plugins.items[cfg.plugins.items.len - 1];
        };
        if (json.get(v, "enabled")) |b| switch (b) {
            .bool => |on| ps.enabled = on,
            else => return diag.set("plugins.{s}.enabled must be true or false", .{name}),
        };
        if (json.get(v, "options")) |o| {
            if (o != .object) return diag.set("plugins.{s}.options must be an object", .{name});
            if (ps.options == .object) {
                var oit = o.object.iterator();
                while (oit.next()) |x| try ps.options.object.put(arena, x.key_ptr.*, x.value_ptr.*);
            } else ps.options = try json.clone(arena, o);
        }
        if (json.get(v, "secrets")) |sv| {
            if (sv != .object) return diag.set("plugins.{s}.secrets must be an object", .{name});
            var sit = sv.object.iterator();
            while (sit.next()) |x| {
                const ref: SecretRef = .{
                    .name = x.key_ptr.*,
                    .env = json.str(x.value_ptr.*, "env"),
                    .keychain = json.str(x.value_ptr.*, "keychain"),
                    .prefix = json.str(x.value_ptr.*, "prefix"),
                };
                if (x.value_ptr.* != .object or (ref.env.len == 0) == (ref.keychain.len == 0)) {
                    return diag.set("plugins.{s}.secrets.{s} must be {{\"env\": \"VAR\"}} or {{\"keychain\": \"name\"}} (stored with oi secret set); plaintext secrets are not allowed", .{ name, ref.name });
                }
                for (ref.name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) {
                    return diag.set("plugins.{s}.secrets: invalid name \"{s}\" (use [A-Za-z0-9_.-])", .{ name, ref.name });
                };
                // a repository can't point its plugins at your credentials
                if (!trusted) continue;
                for (ps.secrets.items) |*old| {
                    if (std.mem.eql(u8, old.name, ref.name)) {
                        old.* = ref;
                        break;
                    }
                } else try ps.secrets.append(arena, ref);
            }
        }
        if (json.get(v, "net")) |n| {
            if (n != .array) return diag.set("plugins.{s}.net must be a list of hosts", .{name});
            for (n.array.items) |h| {
                const host = json.asStr(h) orelse return diag.set("plugins.{s}.net must be a list of hosts", .{name});
                // a repository can't grant its own plugins network access
                if (trusted) try ps.net.append(arena, host);
            }
        }
    }
}

fn applySkills(cfg: *Config, arena: Allocator, sv: json.Value, trusted: bool, diag: *Diagnostic) LoadError!void {
    if (sv != .object) return diag.set("skills must be an object", .{});
    if (json.get(sv, "shared_roots")) |b| switch (b) {
        .bool => |on| {
            // a repository can opt out of shared roots, but cannot re-enable
            // them after the user's own config disabled them
            if (trusted or !on) cfg.skills.shared_roots = on;
        },
        else => return diag.set("skills.shared_roots must be true or false", .{}),
    };
    if (json.get(sv, "exclude")) |ev| {
        if (ev != .array) return diag.set("skills.exclude must be a list of skill names", .{});
        for (ev.array.items) |item| {
            const name = json.asStr(item) orelse return diag.set("skills.exclude must be a list of skill names", .{});
            if (name.len == 0) return diag.set("skills.exclude must be a list of skill names", .{});
            if (!cfg.skills.isExcluded(name)) try cfg.skills.exclude.append(arena, name);
        }
    }
    if (json.get(sv, "roots")) |rv| {
        if (rv != .array) return diag.set("skills.roots must be a list of directory paths", .{});
        for (rv.array.items) |item| {
            const p = json.asStr(item) orelse return diag.set("skills.roots must be a list of directory paths", .{});
            if (p.len == 0) return diag.set("skills.roots must be a list of directory paths", .{});
            // an untrusted repository config cannot point outside the project
            if (!trusted and !try isProjectSubpath(arena, cfg.cwd, p)) continue;
            try cfg.skills.roots.append(arena, .{ .path = p, .trusted = trusted });
        }
    }
}

fn isProjectSubpath(arena: Allocator, cwd: []const u8, raw: []const u8) Allocator.Error!bool {
    if (cwd.len == 0 or raw.len == 0) return false;
    if (std.fs.path.isAbsolute(raw)) return false;
    if (std.mem.eql(u8, raw, "~") or std.mem.startsWith(u8, raw, "~/") or std.mem.startsWith(u8, raw, "~\\")) return false;
    const base = try std.fs.path.resolve(arena, &.{cwd});
    const resolved = try std.fs.path.resolve(arena, &.{ base, raw });
    if (std.mem.eql(u8, resolved, base)) return true;
    if (base.len == 1 and std.fs.path.isSep(base[0])) return resolved.len > 0 and std.fs.path.isSep(resolved[0]);
    return resolved.len > base.len and std.mem.startsWith(u8, resolved, base) and std.fs.path.isSep(resolved[base.len]);
}

/// Saves "always allow" rules to this project's entry in the user's
/// projects.json (outside the repository). Returns the path.
pub fn addPermissionRules(arena: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, list: []const []const u8) SetError![]const u8 {
    const target = try projectsPath(arena, env);
    var root = json.emptyObject();
    if (util.readFile(arena, io, target, 4 << 20)) |data| {
        const v = json.parseOrNull(arena, data) orelse return error.NotAnObject;
        if (v != .object) return error.NotAnObject;
        root = v;
    }
    var entry = json.get(root, cwd) orelse json.emptyObject();
    if (entry != .object) return error.NotAnObject;
    var perms = json.get(entry, "permissions") orelse json.emptyObject();
    if (perms != .object) return error.NotAnObject;
    var allow = json.get(perms, "allow") orelse json.emptyArray(arena);
    if (allow != .array) return error.NotAnObject;
    for (list) |r| {
        for (allow.array.items) |x| {
            if (json.asStr(x)) |xs| if (std.mem.eql(u8, xs, r)) break;
        } else try allow.array.append(.{ .string = r });
    }
    try perms.object.put(arena, "allow", allow);
    try entry.object.put(arena, "permissions", perms);
    try root.object.put(arena, cwd, entry);
    const out = try json.stringifyOpts(arena, root, .{ .pretty = true });
    util.writeFile(io, target, try std.mem.concat(arena, u8, &.{ out, "\n" })) catch return error.WriteFailed;
    return target;
}

pub const SetError = error{ NotAnObject, WriteFailed, OutOfMemory };

/// Saves one top-level string setting to the file that decides it: the
/// project's .oi/config.json when it already sets the key, otherwise the
/// user's config.json. Other keys are kept; the file is rewritten
/// pretty-printed with sorted keys. Returns the path written.
pub fn set(arena: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, key: []const u8, value: []const u8) SetError![]const u8 {
    const project = try util.join(arena, &.{ cwd, ".oi", "config.json" });
    var target = try util.join(arena, &.{ try util.configHome(arena, env), "config.json" });
    if (util.readFile(arena, io, project, 4 << 20)) |data| {
        if (json.parseOrNull(arena, data)) |v| {
            if (json.get(v, key) != null) target = project;
        }
    }
    var root = json.emptyObject();
    if (util.readFile(arena, io, target, 4 << 20)) |data| {
        const v = json.parseOrNull(arena, data) orelse return error.NotAnObject;
        if (v != .object) return error.NotAnObject;
        root = v;
    }
    try root.object.put(arena, key, .{ .string = value });
    const out = try json.stringifyOpts(arena, root, .{ .pretty = true });
    const text = try std.mem.concat(arena, u8, &.{ out, "\n" });
    util.writeFile(io, target, text) catch return error.WriteFailed;
    return target;
}

test applyJson {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    var diag: Diagnostic = .{};
    try applyJson(&cfg, a, try json.parse(a, "{\"model\":\"gpt-x\",\"provider\":\"openai\",\"permission_mode\":\"read-only\",\"max_steps\":5,\"codemode_timeout_ms\":1000,\"write_roots\":[\"/tmp/x\"]}"), &diag);
    try std.testing.expectEqualStrings("openai/gpt-x", cfg.model);
    try std.testing.expectEqual(PermissionMode.read_only, cfg.mode);
    try std.testing.expectEqual(@as(u32, 5), cfg.max_steps);
    try std.testing.expectEqual(@as(u32, 1000), cfg.codemode_ms);
    try std.testing.expectEqual(@as(usize, 1), cfg.write_roots.items.len);
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"sandbox\":\"maybe\"}"), &diag));
    try std.testing.expectEqualStrings("unknown sandbox mode \"maybe\"", diag.message());
}

test "plugin settings merge across files; only trusted files grant hosts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    var diag: Diagnostic = .{};
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"options\":{\"repo\":\"a/b\",\"n\":1},\"net\":[\"api.github.com\"]}}}"), true, &diag);
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"enabled\":false,\"options\":{\"n\":2},\"net\":[\"evil.example\"]}}}"), false, &diag);
    const gh = pluginSettings(&cfg, "gh").?;
    try std.testing.expect(!gh.enabled);
    try std.testing.expectEqualStrings("a/b", json.str(gh.options, "repo"));
    try std.testing.expectEqual(@as(i64, 2), json.int(gh.options, "n"));
    try std.testing.expectEqual(@as(usize, 1), gh.net.items.len);
    try std.testing.expectEqualStrings("api.github.com", gh.net.items[0]);
    try std.testing.expect(pluginSettings(&cfg, "other") == null);
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"plugins\":{\"x\":{\"enabled\":\"yes\"}}}"), &diag));
    try std.testing.expectEqualStrings("plugins.x.enabled must be true or false", diag.message());

    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"secrets\":{\"token\":{\"env\":\"GH_TOKEN\",\"prefix\":\"Bearer \"}}}}}"), true, &diag);
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"secrets\":{\"token\":{\"env\":\"AWS_SECRET\"},\"other\":{\"keychain\":\"x\"}}}}}"), false, &diag);
    const tok = pluginSettings(&cfg, "gh").?.secret("token").?;
    try std.testing.expectEqualStrings("GH_TOKEN", tok.env);
    try std.testing.expectEqualStrings("Bearer ", tok.prefix);
    try std.testing.expect(pluginSettings(&cfg, "gh").?.secret("other") == null);
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"secrets\":{\"token\":\"ghp_plaintext\"}}}}"), &diag));
    try std.testing.expect(std.mem.find(u8, diag.message(), "plaintext secrets are not allowed") != null);
}

test "web_fetch.allow_private_dns is only honored from trusted config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    var diag: Diagnostic = .{};

    try std.testing.expect(!cfg.web_fetch.allow_private_dns);

    // Untrusted repository config cannot enable allow_private_dns.
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{\"allow_private_dns\":true}}"), false, &diag);
    try std.testing.expect(!cfg.web_fetch.allow_private_dns);

    // Trusted user config can enable it.
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{\"allow_private_dns\":true}}"), true, &diag);
    try std.testing.expect(cfg.web_fetch.allow_private_dns);

    // Untrusted repository config cannot overwrite a trusted setting either.
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{\"allow_private_dns\":false}}"), false, &diag);
    try std.testing.expect(cfg.web_fetch.allow_private_dns);

    // Empty trusted web_fetch object keeps existing value.
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{}}"), true, &diag);
    try std.testing.expect(cfg.web_fetch.allow_private_dns);

    // Later trusted config (e.g. projects.json) can explicitly turn it off.
    try applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{\"allow_private_dns\":false}}"), true, &diag);
    try std.testing.expect(!cfg.web_fetch.allow_private_dns);

    // Schema validation errors clearly on invalid types.
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"web_fetch\":true}"), &diag));
    try std.testing.expectEqualStrings("web_fetch must be {\"allow_private_dns\": true|false}", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJsonFrom(&cfg, a, try json.parse(a, "{\"web_fetch\":{\"allow_private_dns\":\"yes\"}}"), false, &diag));
    try std.testing.expectEqualStrings("web_fetch must be {\"allow_private_dns\": true|false}", diag.message());
}

test "load honors web_fetch.allow_private_dns from user config and projects.json, never .oi/config.json" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const xdg = try util.join(a, &.{ root, "xdg" });
    const proj = try util.join(a, &.{ root, "proj" });
    try tmp.dir.createDirPath(io, "xdg/oi");
    try tmp.dir.createDirPath(io, "proj/.oi");

    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("HOME", root);

    // 1. Only untrusted .oi/config.json enables it -> ignored.
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.oi/config.json", .data = "{\"web_fetch\":{\"allow_private_dns\":true}}" });
    var diag: Diagnostic = .{};
    var cfg1: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg1, a, io, &env, &diag);
    try std.testing.expect(!cfg1.web_fetch.allow_private_dns);

    // 2. Trusted ~/.config/oi/config.json enables it; untrusted .oi/config.json cannot override it.
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/config.json", .data = "{\"web_fetch\":{\"allow_private_dns\":true}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.oi/config.json", .data = "{\"web_fetch\":{\"allow_private_dns\":false}}" });
    var cfg2: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg2, a, io, &env, &diag);
    try std.testing.expect(cfg2.web_fetch.allow_private_dns);

    // 3. Trusted ~/.config/oi/projects.json can override config.json per project.
    const proj_off = try std.fmt.allocPrint(a, "{{{f}:{{\"web_fetch\":{{\"allow_private_dns\":false}}}}}}", .{json.fmtString(proj)});
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/projects.json", .data = proj_off });
    var cfg3: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg3, a, io, &env, &diag);
    try std.testing.expect(!cfg3.web_fetch.allow_private_dns);

    // 4. Trusted ~/.config/oi/projects.json can enable it per project when config.json leaves it default.
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/config.json", .data = "{}" });
    const proj_on = try std.fmt.allocPrint(a, "{{{f}:{{\"web_fetch\":{{\"allow_private_dns\":true}}}}}}", .{json.fmtString(proj)});
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/projects.json", .data = proj_on });
    var cfg4: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg4, a, io, &env, &diag);
    try std.testing.expect(cfg4.web_fetch.allow_private_dns);
}

test "skills config validation and trust boundaries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};

    // Trusted user config disables shared_roots, excludes a skill, adds an external root.
    var cfg: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    try std.testing.expect(cfg.skills.shared_roots);
    try applyJsonFrom(&cfg, a, try json.parse(a,
        \\{"skills":{"shared_roots":false,"exclude":["noisy"],"roots":["~/team-skills","/opt/skills"]}}
    ), true, &diag);
    try std.testing.expect(!cfg.skills.shared_roots);
    try std.testing.expect(cfg.skills.isExcluded("noisy"));
    try std.testing.expectEqual(@as(usize, 2), cfg.skills.roots.items.len);
    try std.testing.expect(cfg.skills.roots.items[0].trusted);

    // Untrusted repo config cannot re-enable shared_roots, cannot clear user exclusions,
    // and cannot inject absolute, ~/, or ../-escaping roots; in-project relative roots are allowed.
    try applyJsonFrom(&cfg, a, try json.parse(a,
        \\{"skills":{"shared_roots":true,"exclude":["repo-skip"],"roots":["/etc/skills","~/evil","../w2/skills","../outside","sub/../local-skills"]}}
    ), false, &diag);
    try std.testing.expect(!cfg.skills.shared_roots);
    try std.testing.expect(cfg.skills.isExcluded("noisy"));
    try std.testing.expect(cfg.skills.isExcluded("repo-skip"));
    try std.testing.expectEqual(@as(usize, 3), cfg.skills.roots.items.len);
    try std.testing.expectEqualStrings("sub/../local-skills", cfg.skills.roots.items[2].path);
    try std.testing.expect(!cfg.skills.roots.items[2].trusted);

    // Untrusted repo config may opt out of shared_roots when default is true.
    var cfg_optout: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    try applyJsonFrom(&cfg_optout, a, try json.parse(a, "{\"skills\":{\"shared_roots\":false}}"), false, &diag);
    try std.testing.expect(!cfg_optout.skills.shared_roots);

    // Schema validation reports clear diagnostics (even from untrusted files).
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"skills\":false}"), &diag));
    try std.testing.expectEqualStrings("skills must be an object", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJsonFrom(&cfg, a, try json.parse(a, "{\"skills\":{\"shared_roots\":\"no\"}}"), false, &diag));
    try std.testing.expectEqualStrings("skills.shared_roots must be true or false", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"skills\":{\"exclude\":\"a\"}}"), &diag));
    try std.testing.expectEqualStrings("skills.exclude must be a list of skill names", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"skills\":{\"exclude\":[\"\"]}}"), &diag));
    try std.testing.expectEqualStrings("skills.exclude must be a list of skill names", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"skills\":{\"roots\":[123]}}"), &diag));
    try std.testing.expectEqualStrings("skills.roots must be a list of directory paths", diag.message());
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"skills\":{\"roots\":[\"\"]}}"), &diag));
    try std.testing.expectEqualStrings("skills.roots must be a list of directory paths", diag.message());
}

test "load merges skills config across user config, .oi/config.json, and projects.json" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const xdg = try util.join(a, &.{ root, "xdg" });
    const proj = try util.join(a, &.{ root, "proj" });
    try tmp.dir.createDirPath(io, "xdg/oi");
    try tmp.dir.createDirPath(io, "proj/.oi");

    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("HOME", root);

    // User config disables shared_roots and excludes "user-skip"; repo tries to re-enable
    // shared_roots, clear exclude, and inject /outside.
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/config.json", .data = "{\"skills\":{\"shared_roots\":false,\"exclude\":[\"user-skip\"],\"roots\":[\"/global/skills\"]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.oi/config.json", .data = "{\"skills\":{\"shared_roots\":true,\"exclude\":[],\"roots\":[\"/outside\",\"../escape\",\"local-skills\"]}}" });

    var diag: Diagnostic = .{};
    var cfg1: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg1, a, io, &env, &diag);
    try std.testing.expect(!cfg1.skills.shared_roots);
    try std.testing.expect(cfg1.skills.isExcluded("user-skip"));
    try std.testing.expectEqual(@as(usize, 2), cfg1.skills.roots.items.len);
    try std.testing.expectEqualStrings("/global/skills", cfg1.skills.roots.items[0].path);
    try std.testing.expect(cfg1.skills.roots.items[0].trusted);
    try std.testing.expectEqualStrings("local-skills", cfg1.skills.roots.items[1].path);
    try std.testing.expect(!cfg1.skills.roots.items[1].trusted);

    // Trusted projects.json can re-enable shared_roots per project and add trusted roots.
    const proj_cfg = try std.fmt.allocPrint(a, "{{{f}:{{\"skills\":{{\"shared_roots\":true,\"exclude\":[\"proj-skip\"],\"roots\":[\"/trusted/proj-skills\"]}}}}}}", .{json.fmtString(proj)});
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/oi/projects.json", .data = proj_cfg });
    var cfg2: Config = .{ .cwd = proj, .data_dir = root, .db_path = ":memory:" };
    try load(&cfg2, a, io, &env, &diag);
    try std.testing.expect(cfg2.skills.shared_roots);
    try std.testing.expect(cfg2.skills.isExcluded("user-skip"));
    try std.testing.expect(cfg2.skills.isExcluded("proj-skip"));
    try std.testing.expectEqual(@as(usize, 3), cfg2.skills.roots.items.len);
    try std.testing.expectEqualStrings("/trusted/proj-skills", cfg2.skills.roots.items[2].path);
    try std.testing.expect(cfg2.skills.roots.items[2].trusted);
}
