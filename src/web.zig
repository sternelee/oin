//! The `web_fetch` and `web_search` tools. Both run in-process on a worker
//! job over the kernel's std.http client, so they obey oi's own network
//! policy (`network: false` / `--no-net` turns them off) rather than the OS
//! sandbox.
//!
//! web_fetch refuses loopback, private, link-local and metadata addresses
//! (checked again at every redirect hop) unless a permission rule allows
//! the host explicitly, converts HTML to Markdown, pages long documents,
//! and returns images as images. Trusted user config may set
//! `web_fetch.allow_private_dns` to skip rejecting DNS-resolved private IPs
//! (for fake-IP / TUN proxies) while still refusing literal local, private,
//! and cloud-metadata hosts/IPs.
//!
//! web_search queries a configured backend: Brave, Tavily, Exa or a SearXNG
//! instance (`web_search` in config, or BRAVE_API_KEY / TAVILY_API_KEY /
//! EXA_API_KEY in the environment), falling back to DuckDuckGo's keyless
//! HTML endpoint.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const html = @import("html.zig");
const media = @import("media.zig");
const tools = @import("tools.zig");
const transport = @import("transport.zig");
const secrets = @import("secrets.zig");
const Kernel = @import("Kernel.zig");
const Cancel = @import("Scope.zig").Cancel;

pub const fetch_schema =
    \\{"name":"web_fetch","description":"Fetch a URL (http/https) and return its content: HTML as Markdown, text and JSON as-is, images as images. Long pages are paged: pass start to continue.","input_schema":{"type":"object","properties":{"url":{"type":"string"},"start":{"type":"integer","description":"character offset to continue from"},"max_chars":{"type":"integer","description":"default 40000"},"raw":{"type":"boolean","description":"return HTML source instead of Markdown"}},"required":["url"]}}
;

pub const search_schema =
    \\{"name":"web_search","description":"Search the web. Returns titles, URLs and snippets; use web_fetch to read a result.","input_schema":{"type":"object","properties":{"query":{"type":"string"},"max_results":{"type":"integer","description":"default 8, at most 20"},"allowed_domains":{"type":"array","items":{"type":"string"}},"blocked_domains":{"type":"array","items":{"type":"string"}}},"required":["query"]}}
;

const default_chars = 40_000;
const max_redirects = 5;

/// `web_fetch` settings (trusted user config only).
pub const FetchConfig = struct {
    /// Allow hostnames whose DNS resolves to a private/non-public IP (for
    /// fake-IP / TUN proxies such as Mihomo, Clash, Surge, or Tailscale).
    /// Literal local/private IPs and special local/internal/metadata hostnames
    /// remain refused unless allowed by a `web_fetch(domain:...)` rule.
    allow_private_dns: bool = false,
};

/// Applies `web_fetch` config from a JSON object into `dst`. Only trusted user
/// config files may change `allow_private_dns`; untrusted files are still
/// schema-checked so invalid configs surface clearly.
pub fn applyFetchConfig(dst: *FetchConfig, v: json.Value, trusted_cfg: bool) error{Invalid}!void {
    if (v != .object) return error.Invalid;
    if (json.get(v, "allow_private_dns")) |b| switch (b) {
        .bool => |on| if (trusted_cfg) {
            dst.allow_private_dns = on;
        },
        else => return error.Invalid,
    };
}

/// What a web job may use (read-only kernel state, copied off the main thread).
pub const Env = struct {
    k: *Kernel,
    cancel: *const Cancel,
    /// Hosts a permission rule allows explicitly (private addresses included).
    trusted_hosts: []const []const u8 = &.{},
    fetch: FetchConfig = .{},
    search: SearchConfig = .{},
};

// ---- address policy -----------------------------------------------------------------

/// The host of an http(s) URL (lower-cased, brackets stripped), or null.
pub fn hostOf(a: Allocator, url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    const h = uri.host orelse return null;
    const raw = switch (h) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
    const trimmed = std.mem.trim(u8, raw, "[]");
    if (trimmed.len == 0) return null;
    return std.ascii.allocLowerString(a, trimmed) catch null;
}

fn privateIp4(b: [4]u8) bool {
    return b[0] == 0 or b[0] == 10 or b[0] == 127 or
        (b[0] == 100 and b[1] >= 64 and b[1] < 128) or // CGNAT
        (b[0] == 169 and b[1] == 254) or // link-local, cloud metadata
        (b[0] == 172 and b[1] >= 16 and b[1] < 32) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 192 and b[1] == 0 and b[2] == 0) or
        (b[0] == 198 and (b[1] == 18 or b[1] == 19)) or
        b[0] >= 224;
}

fn privateIp(ip: Io.net.IpAddress) bool {
    switch (ip) {
        .ip4 => |x| return privateIp4(x.bytes),
        .ip6 => |x| {
            const b = x.bytes;
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) return true; // :: and ::1
            if (std.mem.eql(u8, b[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) return privateIp4(b[12..16].*);
            if (b[0] & 0xfe == 0xfc) return true; // unique local
            if (b[0] == 0xfe and b[1] & 0xc0 == 0x80) return true; // link-local
            if (b[0] == 0xff) return true; // multicast
            // addresses that embed an IPv4 one: IPv4-compatible ::a.b.c.d,
            // NAT64 64:ff9b::/96, 6to4 2002::/16
            if (std.mem.allEqual(u8, b[0..12], 0)) return privateIp4(b[12..16].*);
            if (std.mem.eql(u8, b[0..12], &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) return privateIp4(b[12..16].*);
            if (b[0] == 0x20 and b[1] == 0x02) return privateIp4(b[2..6].*);
            return false;
        },
    }
}

pub const BlockKind = enum { none, literal, dns };

fn isSpecialLocalHost(host: []const u8) bool {
    const h = std.mem.trimEnd(u8, host, ".");
    if (h.len == 0) return true;
    return std.ascii.eqlIgnoreCase(h, "localhost") or
        std.ascii.endsWithIgnoreCase(h, ".localhost") or
        std.ascii.endsWithIgnoreCase(h, ".local") or
        std.ascii.endsWithIgnoreCase(h, ".internal") or
        std.ascii.eqlIgnoreCase(h, "metadata.google.internal") or
        std.ascii.eqlIgnoreCase(h, "metadata.goog");
}

fn parseIp4Part(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var base: u64 = 10;
    var digits = part;
    if (part.len >= 2 and part[0] == '0' and (part[1] == 'x' or part[1] == 'X')) {
        base = 16;
        digits = part[2..];
        if (digits.len == 0) return null;
    } else if (part.len >= 2 and part[0] == '0') {
        base = 8;
        digits = part[1..];
    }
    var val: u64 = 0;
    for (digits) |c| {
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        val = val * base + d;
        if (val > 0xffff_ffff) return null;
    }
    return val;
}

/// Parses inet_aton-style IPv4 literals (1 to 4 dot-separated decimal, octal,
/// or hex parts such as `127.1`, `0177.0.0.1`, `0x7f000001`, `2130706433`).
fn parseLegacyIp4(s: []const u8) ?[4]u8 {
    if (s.len == 0) return null;
    var parts: [4]u64 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |part| {
        if (n >= 4) return null;
        parts[n] = parseIp4Part(part) orelse return null;
        n += 1;
    }
    return switch (n) {
        1 => .{ @truncate(parts[0] >> 24), @truncate(parts[0] >> 16), @truncate(parts[0] >> 8), @truncate(parts[0]) },
        2 => if (parts[0] <= 0xff and parts[1] <= 0xff_ffff)
            .{ @truncate(parts[0]), @truncate(parts[1] >> 16), @truncate(parts[1] >> 8), @truncate(parts[1]) }
        else
            null,
        3 => if (parts[0] <= 0xff and parts[1] <= 0xff and parts[2] <= 0xffff)
            .{ @truncate(parts[0]), @truncate(parts[1]), @truncate(parts[2] >> 8), @truncate(parts[2]) }
        else
            null,
        4 => if (parts[0] <= 0xff and parts[1] <= 0xff and parts[2] <= 0xff and parts[3] <= 0xff)
            .{ @truncate(parts[0]), @truncate(parts[1]), @truncate(parts[2]), @truncate(parts[3]) }
        else
            null,
        else => null,
    };
}

fn parseLiteralIp(host: []const u8) ?Io.net.IpAddress {
    if (Io.net.IpAddress.parse(host, 0)) |ip| return ip else |_| {}
    const h = std.mem.trimEnd(u8, host, ".");
    if (parseLegacyIp4(h)) |b| return .{ .ip4 = .{ .bytes = b, .port = 0 } };
    return null;
}

fn checkHostWithIps(host: []const u8, resolved_ips: []const Io.net.IpAddress, cfg: FetchConfig) BlockKind {
    if (isSpecialLocalHost(host)) return .literal;
    if (parseLiteralIp(host)) |ip| return if (privateIp(ip)) .literal else .none;
    _ = Io.net.HostName.init(host) catch return .literal;
    if (cfg.allow_private_dns) return .none;
    for (resolved_ips) |ip| if (privateIp(ip)) return .dns;
    return .none;
}

/// Classifies whether `host` must be refused for `web_fetch`.
/// When `cfg.allow_private_dns` is true, DNS-resolved private IPs are allowed
/// (for fake-IP / TUN proxies), while literal local/private IPs, special
/// local/internal/metadata hostnames, and invalid hostnames remain refused.
pub fn checkHost(io: Io, host: []const u8, cfg: FetchConfig) BlockKind {
    if (isSpecialLocalHost(host)) return .literal;
    if (parseLiteralIp(host)) |ip| return if (privateIp(ip)) .literal else .none;
    const name = Io.net.HostName.init(host) catch return .literal;
    if (cfg.allow_private_dns) return .none;
    var buf: [16]Io.net.HostName.LookupResult = undefined;
    var q: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    name.lookup(io, &q, .{ .port = 443 }) catch return .none; // unresolvable: the fetch fails anyway
    while (q.getOneUncancelable(io)) |r| switch (r) {
        .address => |ip| if (privateIp(ip)) return .dns,
        .canonical_name => {},
    } else |_| {}
    return .none;
}

/// True when `host` is, or resolves to, a non-public address.
pub fn isPrivateHost(io: Io, host: []const u8) bool {
    return checkHost(io, host, .{}) != .none;
}

fn trusted(e: Env, host: []const u8) bool {
    for (e.trusted_hosts) |h| if (hostMatches(h, host)) return true;
    return false;
}

/// `pattern` is "example.com" (and its subdomains) or "*.example.com".
pub fn hostMatches(pattern_in: []const u8, host: []const u8) bool {
    var pattern = pattern_in;
    if (std.mem.startsWith(u8, pattern, "*.")) pattern = pattern[2..];
    if (std.ascii.eqlIgnoreCase(pattern, host)) return true;
    return host.len > pattern.len and host[host.len - pattern.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(host[host.len - pattern.len ..], pattern);
}

// ---- web_fetch ------------------------------------------------------------------------

pub fn fetchTool(a: Allocator, e: Env, input: json.Value) tools.Output {
    var url = util.trimSpace(json.str(input, "url"));
    if (url.len == 0) return .{ .content = "url is required", .is_error = true };
    if (std.mem.findScalar(u8, url, ':') == null) url = std.fmt.allocPrint(a, "https://{s}", .{url}) catch return oom;
    if (!e.k.cfg.network) return .{ .content = "network access is off (network: false / --no-net)", .is_error = true };
    var hops: usize = 0;
    while (true) : (hops += 1) {
        const host = hostOf(a, url) orelse return tools.Output.errFmt(a, "not an http(s) URL: {s}", .{url});
        if (!trusted(e, host)) switch (checkHost(e.k.io, host, e.fetch)) {
            .none => {},
            .literal => return tools.Output.errFmt(a, "refusing to fetch {s}: {s} is a local or private address (allow it with a permission rule web_fetch(domain:{s}))", .{ url, host, host }),
            .dns => return tools.Output.errFmt(a, "refusing to fetch {s}: {s} resolves to a private address (allow it with a permission rule web_fetch(domain:{s}), or set web_fetch.allow_private_dns in ~/.config/oi/config.json if using a fake-IP / TUN proxy)", .{ url, host, host }),
        };
        const res = transport.fetch(e.k, a, .{
            .url = url,
            .headers = &.{
                .{ .name = "accept", .value = "text/html,application/xhtml+xml,text/markdown,text/plain,application/json;q=0.9,image/*;q=0.8,*/*;q=0.5" },
                .{ .name = "user-agent", .value = "Mozilla/5.0 (compatible; oi-agent; +https://github.com/egoist/oi)" },
            },
            .max_bytes = 10 << 20,
            .cancel = e.cancel,
        }) catch |x| {
            if (e.cancel.requested()) return .{ .content = "[cancelled]", .is_error = true };
            return tools.Output.errFmt(a, "fetching {s} failed: {s}", .{ url, @errorName(x) });
        };
        if (res.status >= 300 and res.status < 400 and res.location.len > 0) {
            if (hops >= max_redirects) return tools.Output.errFmt(a, "too many redirects (last: {s})", .{url});
            url = resolveUrl(a, url, res.location) catch return oom;
            continue;
        }
        if (res.status >= 400) {
            const doc = html.toMarkdown(a, res.body, .{}) catch html.Doc{ .title = "", .text = res.body };
            const snippet = util.firstLine(util.trimSpace(doc.text), 300);
            return tools.Output.errFmt(a, "HTTP {d} from {s}{s}{s}", .{ res.status, url, if (snippet.len > 0) ": " else "", snippet });
        }
        return render(a, url, res, input);
    }
}

fn render(a: Allocator, url: []const u8, res: transport.Fetched, input: json.Value) tools.Output {
    const ct = res.content_type;
    if (std.mem.startsWith(u8, ct, "image/") or std.mem.eql(u8, ct, "application/pdf") or std.mem.startsWith(u8, ct, "audio/") or media.sniff(res.body) != null) {
        if (media.sniff(res.body)) |fmt| {
            const att = media.mediaFromBytes(a, res.body, util.basename(url)) catch |x| return tools.Output.errFmt(a, "{s}: {s}", .{ url, media.describeError(x) });
            const list = a.alloc(media.Attachment, 1) catch return oom;
            list[0] = att;
            if (fmt.kind() == .image) {
                return .{ .content = std.fmt.allocPrint(a, "URL: {s}\n[{s} image, {d} bytes]", .{ url, att.media_type, res.body.len }) catch "", .images = list };
            }
            const label = if (fmt.kind() == .document) "document" else "audio";
            return .{ .content = std.fmt.allocPrint(a, "URL: {s}\n[{s} {s}, {d} bytes]", .{ url, att.media_type, label, res.body.len }) catch "", .attachments = list };
        }
        if (std.mem.startsWith(u8, ct, "image/")) {
            return tools.Output.errFmt(a, "{s}: {s}", .{ url, media.describeError(error.NotAnImage) });
        }
    }
    const is_html = std.mem.eql(u8, ct, "text/html") or std.mem.eql(u8, ct, "application/xhtml+xml") or
        (ct.len == 0 and html.looksLikeHtml(res.body));
    const textual = is_html or std.mem.startsWith(u8, ct, "text/") or std.mem.endsWith(u8, ct, "json") or
        std.mem.endsWith(u8, ct, "xml") or std.mem.endsWith(u8, ct, "javascript") or std.mem.endsWith(u8, ct, "yaml") or
        (ct.len == 0 and std.mem.findScalar(u8, res.body[0..@min(res.body.len, 8192)], 0) == null);
    if (!textual) return tools.Output.errFmt(a, "URL: {s}\n[binary content ({s}, {d} bytes) not shown]", .{ url, if (ct.len > 0) ct else "unknown type", res.body.len });

    var title: []const u8 = "";
    var text: []const u8 = res.body;
    if (is_html and !json.boolean(input, "raw")) {
        const doc = html.toMarkdown(a, res.body, .{ .base_url = url }) catch return oom;
        title = doc.title;
        text = doc.text;
    }
    if (!std.unicode.utf8ValidateSlice(text)) text = util.replaceAll(a, sanitizeUtf8(a, text) catch text, "\x00", "") catch text;
    const start: usize = @intCast(std.math.clamp(json.intOr(input, "start", 0), 0, @as(i64, @intCast(text.len))));
    const max: usize = @intCast(std.math.clamp(json.intOr(input, "max_chars", default_chars), 1000, 200_000));
    var s = start;
    while (s < text.len and util.isContinuation(text[s])) s += 1;
    var end = @min(text.len, s + max);
    while (end < text.len and util.isContinuation(text[end])) end -= 1;
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "URL: {s}\n", .{url}) catch return oom;
    if (title.len > 0) out.print(a, "Title: {s}\n", .{title}) catch return oom;
    out.append(a, '\n') catch return oom;
    out.appendSlice(a, text[s..end]) catch return oom;
    if (end < text.len or s > 0) {
        out.print(a, "\n\n[characters {d}-{d} of {d}{s}]", .{ s, end, text.len, if (end < text.len) "; call web_fetch again with start to read on" else "" }) catch {};
    }
    if (res.truncated) out.appendSlice(a, "\n[the response was larger than 10 MB and was cut off]") catch {};
    return .{ .content = out.items };
}

fn sanitizeUtf8(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
            continue;
        };
        if (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
            continue;
        }
        try out.appendSlice(a, s[i .. i + n]);
        i += n;
    }
    return out.items;
}

/// Resolves a redirect target against the URL it came from.
pub fn resolveUrl(a: Allocator, base: []const u8, ref: []const u8) ![]const u8 {
    return html.resolveUrl(a, base, ref);
}

const oom: tools.Output = .{ .content = "out of memory", .is_error = true };

// ---- web_search ------------------------------------------------------------------------

pub const Backend = enum { auto, brave, tavily, exa, searxng, duckduckgo };

pub const SearchConfig = struct {
    backend: Backend = .auto,
    /// SearXNG base URL.
    url: []const u8 = "",
    /// {"env": VAR} / {"keychain": name} reference for the API key.
    key_env: []const u8 = "",
    key_keychain: []const u8 = "",
};

/// Reads `web_search` from config: {"provider", "url", "api_key": {env|keychain}}.
pub fn parseSearchConfig(v: ?json.Value) error{Invalid}!SearchConfig {
    const o = v orelse return .{};
    if (o != .object) return error.Invalid;
    var c: SearchConfig = .{};
    const p = json.str(o, "provider");
    if (p.len > 0) c.backend = std.meta.stringToEnum(Backend, p) orelse return error.Invalid;
    c.url = json.str(o, "url");
    if (json.get(o, "api_key")) |k| {
        if (k != .object) return error.Invalid; // plaintext keys are rejected
        c.key_env = json.str(k, "env");
        c.key_keychain = json.str(k, "keychain");
    }
    if (c.backend == .searxng and c.url.len == 0) return error.Invalid;
    return c;
}

const Hit = struct { title: []const u8, url: []const u8, snippet: []const u8 };

pub fn searchTool(a: Allocator, e: Env, input: json.Value) tools.Output {
    const query = util.trimSpace(json.str(input, "query"));
    if (query.len == 0) return .{ .content = "query is required", .is_error = true };
    if (!e.k.cfg.network) return .{ .content = "network access is off (network: false / --no-net)", .is_error = true };
    const max: usize = @intCast(std.math.clamp(json.intOr(input, "max_results", 8), 1, 20));
    var allowed: std.ArrayList([]const u8) = .empty;
    for (json.arr(input, "allowed_domains")) |d| if (json.asStr(d)) |s| allowed.append(a, s) catch {};
    var blocked: std.ArrayList([]const u8) = .empty;
    for (json.arr(input, "blocked_domains")) |d| if (json.asStr(d)) |s| blocked.append(a, s) catch {};

    // site: operators help every backend honour allowed_domains
    var q: std.ArrayList(u8) = .empty;
    q.appendSlice(a, query) catch return oom;
    for (allowed.items, 0..) |d, i| q.print(a, "{s}site:{s}", .{ if (i == 0) " " else " OR ", d }) catch {};

    var backend = e.search.backend;
    var key: []const u8 = "";
    const env = e.k.env;
    if (e.search.key_env.len > 0) key = util.getenv(env, e.search.key_env);
    if (e.search.key_keychain.len > 0) key = secrets.keychainGet(a, e.k.io, e.search.key_keychain) orelse "";
    if (backend == .auto) {
        if (util.getenv(env, "BRAVE_API_KEY").len > 0) {
            backend = .brave;
            key = util.getenv(env, "BRAVE_API_KEY");
        } else if (util.getenv(env, "TAVILY_API_KEY").len > 0) {
            backend = .tavily;
            key = util.getenv(env, "TAVILY_API_KEY");
        } else if (util.getenv(env, "EXA_API_KEY").len > 0) {
            backend = .exa;
            key = util.getenv(env, "EXA_API_KEY");
        } else backend = .duckduckgo;
    } else if (key.len == 0) {
        key = switch (backend) {
            .brave => util.getenv(env, "BRAVE_API_KEY"),
            .tavily => util.getenv(env, "TAVILY_API_KEY"),
            .exa => util.getenv(env, "EXA_API_KEY"),
            else => "",
        };
    }
    const needs_key = backend == .brave or backend == .tavily or backend == .exa;
    if (needs_key and key.len == 0) return tools.Output.errFmt(a, "web_search provider {s} needs an API key (set web_search.api_key in config, or its env var)", .{@tagName(backend)});

    var hits: std.ArrayList(Hit) = .empty;
    const err = runBackend(a, e, backend, key, q.items, max * 2, &hits);
    if (err) |msg| return tools.Output.errFmt(a, "web_search ({s}) failed: {s}", .{ @tagName(backend), msg });

    var out: std.ArrayList(u8) = .empty;
    out.print(a, "Results for \"{s}\" (via {s}):\n", .{ query, @tagName(backend) }) catch return oom;
    var n: usize = 0;
    for (hits.items) |h| {
        const host = hostOf(a, h.url) orelse continue;
        if (allowed.items.len > 0) {
            for (allowed.items) |d| {
                if (hostMatches(d, host)) break;
            } else continue;
        }
        for (blocked.items) |d| {
            if (hostMatches(d, host)) break;
        } else {
            n += 1;
            out.print(a, "\n{d}. {s}\n   {s}\n", .{ n, util.firstLine(h.title, 200), h.url }) catch return oom;
            const snip = util.trimSpace(h.snippet);
            if (snip.len > 0) out.print(a, "   {s}\n", .{util.cutUtf8(collapse(a, snip), 400)}) catch return oom;
            if (n >= max) break;
        }
    }
    if (n == 0) return .{ .content = std.fmt.allocPrint(a, "No results for \"{s}\" (via {s})", .{ query, @tagName(backend) }) catch "No results" };
    return .{ .content = out.items };
}

fn collapse(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (s) |c| {
        if (std.ascii.isWhitespace(c)) {
            space = true;
            continue;
        }
        if (space and out.items.len > 0) out.append(a, ' ') catch return s;
        space = false;
        out.append(a, c) catch return s;
    }
    return out.items;
}

fn percentEncode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

fn percentDecode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, if (s[i] == '+') ' ' else s[i]);
    }
    return out.items;
}

fn runBackend(a: Allocator, e: Env, backend: Backend, key: []const u8, q: []const u8, n: usize, hits: *std.ArrayList(Hit)) ?[]const u8 {
    var why: []const u8 = "request failed";
    const qe = percentEncode(a, q) catch return "out of memory";
    switch (backend) {
        .brave => {
            const url = std.fmt.allocPrint(a, "https://api.search.brave.com/res/v1/web/search?q={s}&count={d}", .{ qe, @min(n, 20) }) catch return "out of memory";
            const v = getJson(a, e, .{ .url = url, .headers = &.{ .{ .name = "x-subscription-token", .value = key }, .{ .name = "accept", .value = "application/json" } } }, &why) catch return why;
            for (json.arr(json.get(v, "web") orelse .null, "results")) |r| hits.append(a, .{ .title = json.str(r, "title"), .url = json.str(r, "url"), .snippet = stripTags(a, json.str(r, "description")) }) catch {};
        },
        .tavily => {
            const body = std.fmt.allocPrint(a, "{{\"query\":{f},\"max_results\":{d}}}", .{ json.fmtString(q), @min(n, 20) }) catch return "out of memory";
            const auth = std.fmt.allocPrint(a, "Bearer {s}", .{key}) catch return "out of memory";
            const v = getJson(a, e, .{ .method = .POST, .url = "https://api.tavily.com/search", .body = body, .headers = &.{.{ .name = "authorization", .value = auth }} }, &why) catch return why;
            for (json.arr(v, "results")) |r| hits.append(a, .{ .title = json.str(r, "title"), .url = json.str(r, "url"), .snippet = json.str(r, "content") }) catch {};
        },
        .exa => {
            const body = std.fmt.allocPrint(a, "{{\"query\":{f},\"numResults\":{d},\"contents\":{{\"text\":{{\"maxCharacters\":400}}}}}}", .{ json.fmtString(q), @min(n, 20) }) catch return "out of memory";
            const v = getJson(a, e, .{ .method = .POST, .url = "https://api.exa.ai/search", .body = body, .headers = &.{.{ .name = "x-api-key", .value = key }} }, &why) catch return why;
            for (json.arr(v, "results")) |r| hits.append(a, .{ .title = json.str(r, "title"), .url = json.str(r, "url"), .snippet = json.str(r, "text") }) catch {};
        },
        .searxng => {
            const base = std.mem.trimEnd(u8, e.search.url, "/");
            const url = std.fmt.allocPrint(a, "{s}/search?q={s}&format=json", .{ base, qe }) catch return "out of memory";
            const v = getJson(a, e, .{ .url = url }, &why) catch return why;
            for (json.arr(v, "results")) |r| hits.append(a, .{ .title = json.str(r, "title"), .url = json.str(r, "url"), .snippet = json.str(r, "content") }) catch {};
        },
        .duckduckgo => {
            const body = std.fmt.allocPrint(a, "q={s}&kl=wt-wt", .{qe}) catch return "out of memory";
            const res = transport.fetch(e.k, a, .{
                .method = .POST,
                .url = "https://html.duckduckgo.com/html/",
                .body = body,
                .content_type = "application/x-www-form-urlencoded",
                .headers = &.{.{ .name = "user-agent", .value = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36" }},
                .cancel = e.cancel,
            }) catch |x| return @errorName(x);
            if (res.status != 200) return std.fmt.allocPrint(a, "HTTP {d}", .{res.status}) catch "HTTP error";
            parseDuckDuckGo(a, res.body, hits) catch return "out of memory";
        },
        .auto => unreachable,
    }
    return null;
}

/// A JSON API call; on failure `why` says what went wrong (worker thread:
/// no kernel calls).
fn getJson(a: Allocator, e: Env, opts_in: transport.FetchOptions, why: *[]const u8) !json.Value {
    var opts = opts_in;
    opts.cancel = e.cancel;
    const res = transport.fetch(e.k, a, opts) catch |x| {
        why.* = @errorName(x);
        return x;
    };
    if (res.status != 200) {
        why.* = std.fmt.allocPrint(a, "HTTP {d} {s}", .{ res.status, util.firstLine(util.trimSpace(res.body), 200) }) catch "HTTP error";
        return error.HttpStatus;
    }
    return json.parseOrNull(a, res.body) orelse {
        why.* = "the response is not JSON";
        return error.InvalidResponse;
    };
}

fn stripTags(a: Allocator, s: []const u8) []const u8 {
    if (std.mem.findScalar(u8, s, '<') == null) return s;
    const d = html.toMarkdown(a, s, .{}) catch return s;
    return util.replaceAll(a, util.replaceAll(a, d.text, "**", "") catch d.text, "\n", " ") catch d.text;
}

/// Results from DuckDuckGo's HTML page: `result__a` links (whose href wraps
/// the target in a `uddg` parameter) followed by `result__snippet` text.
pub fn parseDuckDuckGo(a: Allocator, page: []const u8, hits: *std.ArrayList(Hit)) Allocator.Error!void {
    var pos: usize = 0;
    while (std.mem.findPos(u8, page, pos, "class=\"result__a\"")) |i| {
        // the tag around the class attribute
        const tag_start = std.mem.findLast(u8, page[0..i], "<a") orelse break;
        const tag_end = std.mem.findScalarPos(u8, page, i, '>') orelse break;
        const close = std.mem.findPos(u8, page, tag_end, "</a>") orelse break;
        pos = close;
        const tag = page[tag_start..tag_end];
        const href_at = std.mem.find(u8, tag, "href=\"") orelse continue;
        const href_end = std.mem.findScalarPos(u8, tag, href_at + 6, '"') orelse continue;
        var href = try html.decodeEntities(a, tag[href_at + 6 .. href_end]);
        if (std.mem.find(u8, href, "uddg=")) |u| {
            const rest = href[u + 5 ..];
            const amp = std.mem.findScalar(u8, rest, '&') orelse rest.len;
            href = try percentDecode(a, rest[0..amp]);
        }
        if (std.mem.startsWith(u8, href, "//")) href = try std.mem.concat(a, u8, &.{ "https:", href });
        if (!std.mem.startsWith(u8, href, "http")) continue;
        // skip ads
        if (std.mem.find(u8, href, "duckduckgo.com/y.js") != null) continue;
        const title = stripTags(a, page[tag_end + 1 .. close]);
        var snippet: []const u8 = "";
        const next = std.mem.findPos(u8, page, close, "class=\"result__a\"") orelse page.len;
        if (std.mem.findPos(u8, page[0..next], close, "result__snippet")) |si| {
            if (std.mem.findScalarPos(u8, page, si, '>')) |gt| {
                if (std.mem.findPos(u8, page, gt, "</a>")) |end| snippet = stripTags(a, page[gt + 1 .. end]);
            }
        }
        try hits.append(a, .{ .title = try html.decodeEntities(a, title), .url = href, .snippet = try html.decodeEntities(a, snippet) });
    }
}

test "address policy" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(isPrivateHost(io, "localhost"));
    try std.testing.expect(isPrivateHost(io, "127.0.0.1"));
    try std.testing.expect(isPrivateHost(io, "169.254.169.254"));
    try std.testing.expect(isPrivateHost(io, "10.1.2.3"));
    try std.testing.expect(isPrivateHost(io, "::1"));
    try std.testing.expect(isPrivateHost(io, "fd00::1"));
    try std.testing.expect(isPrivateHost(io, "64:ff9b::7f00:1"));
    try std.testing.expect(isPrivateHost(io, "2002:a9fe:a9fe::1"));
    try std.testing.expect(!isPrivateHost(io, "2606:4700::1111"));
    try std.testing.expect(!isPrivateHost(io, "93.184.216.34"));
    try std.testing.expectEqualStrings("example.com", hostOf(a, "https://Example.com/x?y").?);
    try std.testing.expectEqualStrings("::1", hostOf(a, "http://[::1]:8080/").?);
    try std.testing.expect(hostOf(a, "file:///etc/passwd") == null);
    try std.testing.expect(hostMatches("example.com", "docs.example.com"));
    try std.testing.expect(!hostMatches("example.com", "badexample.com"));
    try std.testing.expectEqualStrings("https://a.com/b/d", try resolveUrl(a, "https://a.com/b/c", "d"));
    try std.testing.expectEqualStrings("https://a.com/x", try resolveUrl(a, "https://a.com/b/c", "/x"));
    try std.testing.expectEqualStrings("https://z.org/q", try resolveUrl(a, "https://a.com/b/c", "https://z.org/q"));
}

test parseDuckDuckGo {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page =
        \\<div class="result"><h2><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2Fdocs%2F&amp;rut=x">Zig <b>Docs</b></a></h2>
        \\<a class="result__snippet" href="x">The <b>Zig</b> language &amp; std.</a></div>
        \\<div class="result"><a class="result__a" href="https://example.com/">Example</a></div>
    ;
    var hits: std.ArrayList(Hit) = .empty;
    try parseDuckDuckGo(a, page, &hits);
    try std.testing.expectEqual(@as(usize, 2), hits.items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/docs/", hits.items[0].url);
    try std.testing.expectEqualStrings("Zig Docs", hits.items[0].title);
    try std.testing.expectEqualStrings("The Zig language & std.", hits.items[0].snippet);
    try std.testing.expectEqualStrings("https://example.com/", hits.items[1].url);
}

test "allow_private_dns relaxes DNS checks while keeping literal local/private/metadata blocked" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const strict: FetchConfig = .{ .allow_private_dns = false };
    const relaxed: FetchConfig = .{ .allow_private_dns = true };

    // DNS returning fake-IP (198.18.0.0/15), Tailscale/CGNAT (100.64.0.0/10),
    // RFC1918, loopback, or ULA is blocked by default, allowed with allow_private_dns.
    const private_dns_ips = [_]Io.net.IpAddress{
        try Io.net.IpAddress.parse("198.18.0.1", 0),
        try Io.net.IpAddress.parse("198.19.255.254", 0),
        try Io.net.IpAddress.parse("100.64.0.1", 0),
        try Io.net.IpAddress.parse("10.0.0.1", 0),
        try Io.net.IpAddress.parse("192.168.1.1", 0),
        try Io.net.IpAddress.parse("127.0.0.1", 0),
        try Io.net.IpAddress.parse("fd00::1", 0),
    };
    for (private_dns_ips) |ip| {
        const ips = [_]Io.net.IpAddress{ip};
        try std.testing.expectEqual(BlockKind.dns, checkHostWithIps("example.com", &ips, strict));
        try std.testing.expectEqual(BlockKind.none, checkHostWithIps("example.com", &ips, relaxed));
    }

    // Public DNS result passes under both modes.
    const public_ips = [_]Io.net.IpAddress{
        try Io.net.IpAddress.parse("93.184.216.34", 0),
        try Io.net.IpAddress.parse("2606:4700::1111", 0),
    };
    try std.testing.expectEqual(BlockKind.none, checkHostWithIps("example.com", &public_ips, strict));
    try std.testing.expectEqual(BlockKind.none, checkHostWithIps("example.com", &public_ips, relaxed));

    // Even with allow_private_dns enabled, literal local, private, metadata,
    // obfuscated IPv4, and invalid hostnames remain refused.
    const always_blocked = [_][]const u8{
        "localhost",
        "LOCALHOST",
        "localhost.",
        "sub.localhost",
        "sub.localhost.",
        "printer.local",
        "printer.local.",
        "service.internal",
        "metadata.google.internal",
        "metadata.google.internal.",
        "metadata.goog",
        "127.0.0.1",
        "127.0.0.1.",
        "127.1",
        "0177.0.0.1",
        "0x7f000001",
        "2130706433",
        "0",
        "169.254.169.254",
        "169.254.43518",
        "2852039166",
        "10.1.2.3",
        "172.16.0.1",
        "192.168.1.1",
        "100.64.0.1",
        "198.18.0.1",
        "::1",
        "::",
        "::ffff:127.0.0.1",
        "::ffff:169.254.169.254",
        "fe80::1",
        "fd00::1",
        "64:ff9b::7f00:1",
        "2002:a9fe:a9fe::1",
        "",
        ".",
        "bad_host.example",
        "%6c%6f%63%61%6c%68%6f%73%74",
    };
    for (always_blocked) |host| {
        try std.testing.expectEqual(BlockKind.literal, checkHost(io, host, strict));
        try std.testing.expectEqual(BlockKind.literal, checkHost(io, host, relaxed));
    }

    // Normal hostnames and public literal IPs pass when allow_private_dns is enabled.
    try std.testing.expectEqual(BlockKind.none, checkHost(io, "example.com", relaxed));
    try std.testing.expectEqual(BlockKind.none, checkHost(io, "docs.ziglang.org", relaxed));
    try std.testing.expectEqual(BlockKind.none, checkHost(io, "93.184.216.34", relaxed));
    try std.testing.expectEqual(BlockKind.none, checkHost(io, "2606:4700::1111", relaxed));
}

test "fetchTool enforces literal private checks across redirects even with allow_private_dns" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Local mock HTTP proxy serving a fake public host and two SSRF redirects.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    var srv_fut = try io.concurrent(struct {
        fn run(s_io: Io, s: *Io.net.Server) void {
            while (true) {
                var stream = s.accept(s_io) catch return;
                defer stream.close(s_io);
                var req_buf: [2048]u8 = undefined;
                var total: usize = 0;
                while (total < req_buf.len) {
                    var rbuf: [1][]u8 = .{req_buf[total..]};
                    const n = stream.read(s_io, &rbuf) catch break;
                    if (n == 0) break;
                    total += n;
                    if (std.mem.find(u8, req_buf[0..total], "\r\n\r\n") != null) break;
                }
                const head = req_buf[0..total];
                const resp: []const u8 = if (std.mem.startsWith(u8, head, "CONNECT "))
                    "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                else if (std.mem.find(u8, head, "GET http://example.invalid/ok ") != null)
                    "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 8\r\nConnection: close\r\n\r\nproxy-ok"
                else if (std.mem.find(u8, head, "GET http://example.invalid/to-meta ") != null)
                    "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                else if (std.mem.find(u8, head, "GET http://example.invalid/to-local ") != null)
                    "HTTP/1.1 302 Found\r\nLocation: http://localhost:8080/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                else
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                var wbuf: [1024]u8 = undefined;
                var w = stream.writer(s_io, &wbuf);
                w.interface.writeAll(resp) catch continue;
                w.interface.flush() catch continue;
            }
        }
    }.run, .{ io, &srv });
    defer srv_fut.cancel(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try tmp.dir.writeFile(io, .{ .sub_path = "mock.jsonl", .data = "{\"text\":\"ok\"}\n" });
    const mock_path = try std.fs.path.join(testing.allocator, &.{ cwd, "mock.jsonl" });
    defer testing.allocator.free(mock_path);

    var proxy_buf: [64]u8 = undefined;
    const proxy_url = try std.fmt.bufPrint(&proxy_buf, "http://127.0.0.1:{d}", .{port});
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    try env_map.put("XDG_CONFIG_HOME", cwd);
    try env_map.put("HOME", cwd);
    try env_map.put("OI_OFFLINE", "1");
    try env_map.put("HTTP_PROXY", proxy_url);

    var diag: Kernel.Diagnostic = .{};
    const k = try Kernel.open(testing.allocator, io, &env_map, .{
        .cwd = cwd,
        .data_dir = cwd,
        .db_path = ":memory:",
        .provider = "mock",
        .mock_script = mock_path,
        .mode = .yolo,
        .no_plugins = true,
        .sandbox = .off,
    }, &diag);
    defer k.close();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cancel: Cancel = .{};
    const env: Env = .{
        .k = k,
        .cancel = &cancel,
        .fetch = .{ .allow_private_dns = true },
    };

    // Literal loopback/metadata hosts stay blocked even when allow_private_dns is true.
    for ([_][]const u8{
        "http://localhost:1/",
        "http://127.0.0.1:1/",
        "http://169.254.169.254/latest/meta-data/",
        "http://metadata.google.internal/computeMetadata/v1/",
        "http://[::1]:1/",
    }) |u| {
        const input = try json.object(a, .{ .url = u });
        const out = fetchTool(a, env, input);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.content, "is a local or private address") != null);
    }

    // Normal hostname fetches through proxy when allow_private_dns is true.
    {
        const out = fetchTool(a, env, try json.object(a, .{ .url = "http://example.invalid/ok" }));
        try testing.expect(!out.is_error);
        try testing.expect(std.mem.find(u8, out.content, "proxy-ok") != null);
    }

    // Redirect hops to literal metadata/localhost addresses remain blocked.
    {
        const out = fetchTool(a, env, try json.object(a, .{ .url = "http://example.invalid/to-meta" }));
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.content, "169.254.169.254 is a local or private address") != null);
    }
    {
        const out = fetchTool(a, env, try json.object(a, .{ .url = "http://example.invalid/to-local" }));
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.content, "localhost is a local or private address") != null);
    }
}
