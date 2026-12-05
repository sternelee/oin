//! OAuth 2.1 for remote MCP servers (MCP authorization, 2026-07-28 + legacy).
//!
//!  * Discovery: the 401's `WWW-Authenticate: Bearer resource_metadata=…`
//!    (or /.well-known/oauth-protected-resource at the server's origin,
//!    path-aware first) gives the protected-resource metadata (RFC 9728),
//!    whose `authorization_servers[0]` gives the authorization-server
//!    metadata (RFC 8414, falling back to OpenID discovery).
//!  * Client: a configured pre-registered `client_id`, else Client ID Metadata
//!    Documents (`client_metadata_url` when `client_id_metadata_document_supported`
//!    is advertised), else dynamic registration (RFC 7591, with
//!    `application_type: "native"`) as a public client.
//!  * Authorization code + PKCE (S256, verified via `code_challenge_methods_supported`)
//!    through a loopback redirect (http://127.0.0.1:<port>/callback), with
//!    `state`, RFC 9207 `iss` validation, and the RFC 8707 `resource` parameter.
//!    The browser flow runs only from `oi mcp login`.
//!  * Tokens and the client registration live in the OS keychain as item
//!    `mcp-oauth:<server>`, bound to their `issuer`; sessions refresh them
//!    when they expire or a server answers 401 (unless the issuer changed).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const secrets = @import("secrets.zig");
const Kernel = @import("Kernel.zig");
const mhttp = @import("plane/mcp_http.zig");
const platform = @import("platform.zig");

const metadata_timeout_ms = 15_000;
const token_timeout_ms = 30_000;
const callback_timeout_ms = 5 * 60_000;

/// What a session needs to authorize requests; stored as JSON.
pub const Tokens = struct {
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    /// Unix seconds; 0 when the server gave no lifetime.
    expires_at: i64 = 0,
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    /// token_endpoint_auth_method: none | client_secret_post | client_secret_basic
    auth_method: []const u8 = "",
    token_endpoint: []const u8 = "",
    issuer: []const u8 = "",
    resource: []const u8 = "",
    scope: []const u8 = "",

    pub fn parse(a: Allocator, text: []const u8) ?Tokens {
        const v = json.parseOrNull(a, text) orelse return null;
        if (v != .object) return null;
        return .{
            .access_token = json.str(v, "access_token"),
            .refresh_token = json.str(v, "refresh_token"),
            .expires_at = json.int(v, "expires_at"),
            .client_id = json.str(v, "client_id"),
            .client_secret = json.str(v, "client_secret"),
            .auth_method = json.str(v, "auth_method"),
            .token_endpoint = json.str(v, "token_endpoint"),
            .issuer = json.str(v, "issuer"),
            .resource = json.str(v, "resource"),
            .scope = json.str(v, "scope"),
        };
    }

    pub fn toJson(t: Tokens, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{{\"access_token\":{f},\"refresh_token\":{f},\"expires_at\":{d},\"client_id\":{f},\"client_secret\":{f},\"auth_method\":{f},\"token_endpoint\":{f},\"issuer\":{f},\"resource\":{f},\"scope\":{f}}}", .{
            json.fmtString(t.access_token),   json.fmtString(t.refresh_token), t.expires_at,
            json.fmtString(t.client_id),      json.fmtString(t.client_secret), json.fmtString(t.auth_method),
            json.fmtString(t.token_endpoint), json.fmtString(t.issuer),        json.fmtString(t.resource),
            json.fmtString(t.scope),
        });
    }

    /// True when the access token is (about to be) past its lifetime.
    pub fn expired(t: Tokens, now_s: i64) bool {
        return t.access_token.len == 0 or (t.expires_at != 0 and now_s + 30 >= t.expires_at);
    }
};

pub fn nowS(io: Io) i64 {
    return @divTrunc(util.nowNs(io), std.time.ns_per_s);
}

/// The keychain item holding a server's tokens.
pub fn itemName(a: Allocator, server: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "mcp-oauth:{s}", .{server});
}

pub fn load(a: Allocator, io: Io, server: []const u8) ?Tokens {
    const item = itemName(a, server) catch return null;
    const text = secrets.keychainGet(a, io, item) orelse return null;
    const t = Tokens.parse(a, text) orelse return null;
    return if (t.access_token.len > 0 or t.refresh_token.len > 0) t else null;
}

pub fn save(a: Allocator, io: Io, server: []const u8, t: Tokens) bool {
    const item = itemName(a, server) catch return false;
    return secrets.keychainSet(a, io, item, t.toJson(a) catch return false);
}

pub fn remove(a: Allocator, io: Io, server: []const u8) bool {
    const item = itemName(a, server) catch return false;
    return secrets.keychainDelete(a, io, item);
}

// ---- refresh ------------------------------------------------------------------------

/// Trades the refresh token for a new access token, updating `t` (strings
/// in `a`). Returns an error message or null.
pub fn refresh(k: *Kernel, a: Allocator, t: *Tokens) ?[]const u8 {
    if (t.refresh_token.len == 0) return "no refresh token";
    if (t.token_endpoint.len == 0) return "no token endpoint recorded";
    return tokenRequest(k, a, t, &.{
        .{ "grant_type", "refresh_token" },
        .{ "refresh_token", t.refresh_token },
        .{ "resource", t.resource },
    });
}

/// POSTs a token request (client authentication per `t.auth_method`) and
/// applies the response to `t`.
fn tokenRequest(k: *Kernel, a: Allocator, t: *Tokens, pairs: []const [2][]const u8) ?[]const u8 {
    var all: std.ArrayList([2][]const u8) = .empty;
    all.appendSlice(a, pairs) catch return "out of memory";
    var headers: std.ArrayList(mhttp.Header) = .empty;
    const basic = std.mem.eql(u8, t.auth_method, "client_secret_basic") and t.client_secret.len > 0;
    if (basic) {
        // RFC 6749 §2.3.1: form-encode both parts, then base64
        var raw: std.ArrayList(u8) = .empty;
        mhttp.formEscape(&raw, a, t.client_id) catch return "out of memory";
        raw.append(a, ':') catch return "out of memory";
        mhttp.formEscape(&raw, a, t.client_secret) catch return "out of memory";
        const enc = a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.items.len)) catch return "out of memory";
        const value = std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(enc, raw.items)}) catch return "out of memory";
        headers.append(a, .{ .name = "authorization", .value = value }) catch return "out of memory";
    } else {
        all.append(a, .{ "client_id", t.client_id }) catch return "out of memory";
        if (t.client_secret.len > 0) all.append(a, .{ "client_secret", t.client_secret }) catch return "out of memory";
    }
    const body = mhttp.form(a, all.items) catch return "out of memory";
    const r = mhttp.fetch(k, a, .{
        .url = t.token_endpoint,
        .headers = headers.items,
        .body = body,
        .content_type = "application/x-www-form-urlencoded",
        .timeout_ms = token_timeout_ms,
    });
    if (r.net_err.len > 0) return std.fmt.allocPrint(a, "token endpoint: {s}", .{r.net_err}) catch "token request failed";
    const v = json.parseOrNull(a, r.body) orelse json.emptyObject();
    if (!r.ok()) {
        const e = json.str(v, "error");
        if (e.len > 0) return std.fmt.allocPrint(a, "token endpoint: {s}{s}{s}", .{ e, if (json.str(v, "error_description").len > 0) ": " else "", json.str(v, "error_description") }) catch "token request failed";
        return std.fmt.allocPrint(a, "token endpoint: {s}", .{r.describe(a)}) catch "token request failed";
    }
    return applyTokenResponse(t, v, nowS(k.io));
}

fn applyTokenResponse(t: *Tokens, v: json.Value, now_s: i64) ?[]const u8 {
    const access = json.str(v, "access_token");
    if (access.len == 0) return "token endpoint returned no access_token";
    const tt = json.str(v, "token_type");
    if (tt.len > 0 and !std.ascii.eqlIgnoreCase(tt, "bearer")) return "token endpoint returned a non-Bearer token";
    t.access_token = access;
    const ttl = json.int(v, "expires_in");
    t.expires_at = if (ttl > 0) now_s + ttl else 0;
    // a refresh response may omit the refresh token: keep the old one
    if (json.str(v, "refresh_token").len > 0) t.refresh_token = json.str(v, "refresh_token");
    if (json.str(v, "scope").len > 0) t.scope = json.str(v, "scope");
    return null;
}

// ---- discovery ----------------------------------------------------------------------

/// One auth-param of a `WWW-Authenticate: Bearer k="v", …` header ("" when
/// absent). Borrowed from `header`.
pub fn authParam(header: []const u8, name: []const u8) []const u8 {
    var i: usize = 0;
    // skip the scheme
    while (i < header.len and header[i] != ' ') i += 1;
    while (i < header.len) {
        while (i < header.len and (header[i] == ' ' or header[i] == ',' or header[i] == '\t')) i += 1;
        const ks = i;
        while (i < header.len and header[i] != '=' and header[i] != ',' and header[i] != ' ') i += 1;
        const key = header[ks..i];
        if (i >= header.len or header[i] != '=') continue;
        i += 1;
        var value: []const u8 = "";
        if (i < header.len and header[i] == '"') {
            i += 1;
            const vs = i;
            while (i < header.len and header[i] != '"') : (i += 1) {
                if (header[i] == '\\') i += 1;
            }
            value = header[vs..@min(i, header.len)];
            i += 1;
        } else {
            const vs = i;
            while (i < header.len and header[i] != ',' and header[i] != ' ') i += 1;
            value = header[vs..i];
        }
        if (std.ascii.eqlIgnoreCase(key, name)) return value;
    }
    return "";
}

const UrlParts = struct { origin: []const u8, path: []const u8 };

/// "https://h:1/a/b?q#f" -> ("https://h:1", "/a/b"); the path loses a
/// trailing slash.
fn splitUrl(url: []const u8) ?UrlParts {
    const sep = std.mem.find(u8, url, "://") orelse return null;
    const rest = url[sep + 3 ..];
    const end = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    const host_end = std.mem.findScalar(u8, rest[0..end], '/') orelse end;
    var path = rest[host_end..end];
    while (path.len > 0 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    return .{ .origin = url[0 .. sep + 3 + host_end], .path = path };
}

pub fn origin(url: []const u8) []const u8 {
    return if (splitUrl(url)) |p| p.origin else url;
}

/// Where protected-resource metadata may live (RFC 9728 §3.1), path-aware first.
pub fn resourceMetadataUrls(a: Allocator, server_url: []const u8) Allocator.Error![]const []const u8 {
    const p = splitUrl(server_url) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    const wk = "/.well-known/oauth-protected-resource";
    if (p.path.len > 0) try out.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ p.origin, wk, p.path }));
    try out.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ p.origin, wk }));
    return out.items;
}

/// Where authorization-server metadata may live for an issuer (RFC 8414
/// §3.1, then OpenID Connect Discovery in both placements).
pub fn authServerMetadataUrls(a: Allocator, issuer: []const u8) Allocator.Error![]const []const u8 {
    const p = splitUrl(issuer) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    if (p.path.len > 0) {
        try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/oauth-authorization-server{s}", .{ p.origin, p.path }));
        try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration{s}", .{ p.origin, p.path }));
        try out.append(a, try std.fmt.allocPrint(a, "{s}{s}/.well-known/openid-configuration", .{ p.origin, p.path }));
    } else {
        try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/oauth-authorization-server", .{p.origin}));
        try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration", .{p.origin}));
    }
    return out.items;
}

pub const Discovery = struct {
    /// RFC 8707 resource indicator: the MCP server's canonical URL.
    resource: []const u8,
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: []const u8 = "",
    /// Space-separated scopes to request ("" for none).
    scopes: []const u8 = "",
    /// token_endpoint_auth_methods_supported (may be .null).
    auth_methods: json.Value = .null,
    /// RFC 9207: authorization_response_iss_parameter_supported.
    iss_param_supported: bool = false,
    /// Client ID Metadata Document support advertised by the AS.
    cimd_supported: bool = false,
};

pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

fn getJson(k: *Kernel, a: Allocator, url: []const u8) ?json.Value {
    const r = mhttp.fetch(k, a, .{ .method = .GET, .url = url, .timeout_ms = metadata_timeout_ms });
    if (!r.ok()) return null;
    const v = json.parseOrNull(a, r.body) orelse return null;
    return if (v == .object) v else null;
}

/// True when `url` is a valid Client ID Metadata Document URL: https scheme,
/// non-empty host, non-empty path component, and no fragment.
pub fn isCimdUrl(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "https://")) return false;
    if (std.mem.findScalar(u8, url, '#') != null) return false;
    const p = splitUrl(url) orelse return false;
    // origin is "https://<host>"
    if (p.origin.len <= "https://".len) return false;
    return p.path.len > 0;
}

/// Space-separated union of `existing` and `added` scopes, preserving order
/// without duplicates.
pub fn unionScopes(a: Allocator, existing: []const u8, added: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ existing, added }) |src| {
        var it = std.mem.tokenizeAny(u8, src, " \t");
        while (it.next()) |tok| {
            const dup = for (seen.items) |s| {
                if (std.mem.eql(u8, s, tok)) break true;
            } else false;
            if (dup) continue;
            try seen.append(a, tok);
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, tok);
        }
    }
    return out.items;
}

/// Validates RFC 9207 `iss` in an authorization response against `expected_issuer`.
/// Applies exact RFC 3986 §6.2.1 byte comparison (no normalization).
pub fn validateCallbackIssuer(expected_issuer: []const u8, iss_supported: bool, got_iss: []const u8) ?[]const u8 {
    if (got_iss.len > 0) {
        if (!std.mem.eql(u8, got_iss, expected_issuer)) {
            return "the authorization response issuer (iss) did not match the expected authorization server (possible mix-up attack)";
        }
        return null;
    }
    if (iss_supported) {
        return "the authorization response omitted the required iss parameter (RFC 9207)";
    }
    return null;
}

/// The canonical resource URI: lowercase scheme and host, no fragment.
pub fn canonicalResource(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const p = splitUrl(url) orelse return url;
    const frag = std.mem.findScalar(u8, url, '#') orelse url.len;
    const lower = try std.ascii.allocLowerString(a, p.origin);
    return std.fmt.allocPrint(a, "{s}{s}", .{ lower, url[p.origin.len..frag] });
}

/// Queries Protected Resource Metadata to learn the server's current
/// authorization server issuer (null if unavailable).
pub fn discoverIssuer(k: *Kernel, a: Allocator, server_url: []const u8, www_authenticate: []const u8) ?[]const u8 {
    var prm: ?json.Value = null;
    const hinted = authParam(www_authenticate, "resource_metadata");
    if (hinted.len > 0) prm = getJson(k, a, hinted);
    if (prm == null) {
        const urls = resourceMetadataUrls(a, server_url) catch return null;
        for (urls) |u| {
            prm = getJson(k, a, u) orelse continue;
            break;
        }
    }
    const m = prm orelse return null;
    const servers = json.arr(m, "authorization_servers");
    if (servers.len == 0) return null;
    return json.asStr(servers[0]);
}

/// Finds the authorization server for an MCP server that answered 401.
pub fn discover(k: *Kernel, a: Allocator, server_url: []const u8, www_authenticate: []const u8) Outcome(Discovery) {
    var prm: ?json.Value = null;
    const hinted = authParam(www_authenticate, "resource_metadata");
    if (hinted.len > 0) prm = getJson(k, a, hinted);
    if (prm == null) {
        const urls = resourceMetadataUrls(a, server_url) catch return .{ .err = "out of memory" };
        for (urls) |u| {
            prm = getJson(k, a, u) orelse continue;
            break;
        }
    }
    var d: Discovery = .{
        .resource = canonicalResource(a, server_url) catch server_url,
        .issuer = origin(server_url),
        .authorization_endpoint = "",
        .token_endpoint = "",
    };
    if (prm) |m| {
        if (json.str(m, "resource").len > 0) d.resource = json.str(m, "resource");
        const servers = json.arr(m, "authorization_servers");
        if (servers.len > 0) if (json.asStr(servers[0])) |s| {
            d.issuer = s;
        };
        var scopes: std.ArrayList(u8) = .empty;
        for (json.arr(m, "scopes_supported")) |x| if (json.asStr(x)) |s| {
            if (scopes.items.len > 0) scopes.append(a, ' ') catch {};
            scopes.appendSlice(a, s) catch {};
        };
        d.scopes = scopes.items;
    }
    const challenged = authParam(www_authenticate, "scope");
    if (challenged.len > 0) d.scopes = challenged;

    const as_urls = authServerMetadataUrls(a, d.issuer) catch return .{ .err = "out of memory" };
    var asm_: ?json.Value = null;
    for (as_urls) |u| {
        asm_ = getJson(k, a, u) orelse continue;
        break;
    }
    if (asm_) |m| {
        const iss = json.str(m, "issuer");
        // RFC 8414 §3.3 / OIDC §4.3: metadata issuer must match the discovery issuer exactly
        if (iss.len > 0 and !std.mem.eql(u8, iss, d.issuer)) {
            return .{ .err = std.fmt.allocPrint(a, "authorization server metadata names issuer {s}, expected {s}", .{ iss, d.issuer }) catch "issuer mismatch" };
        }
        if (iss.len > 0) d.issuer = iss;
        d.authorization_endpoint = json.str(m, "authorization_endpoint");
        d.token_endpoint = json.str(m, "token_endpoint");
        d.registration_endpoint = json.str(m, "registration_endpoint");
        d.auth_methods = json.get(m, "token_endpoint_auth_methods_supported") orelse .null;
        d.iss_param_supported = json.boolean(m, "authorization_response_iss_parameter_supported");
        d.cimd_supported = json.boolean(m, "client_id_metadata_document_supported");
        // MCP 2026-07-28: clients MUST verify PKCE support (S256) in AS metadata
        const methods = json.arr(m, "code_challenge_methods_supported");
        const s256 = for (methods) |x| {
            if (std.mem.eql(u8, json.asStr(x) orelse "", "S256")) break true;
        } else false;
        if (!s256) return .{ .err = "the authorization server does not advertise PKCE S256 in code_challenge_methods_supported" };
        if (d.scopes.len == 0 and prm == null) {
            var scopes: std.ArrayList(u8) = .empty;
            for (json.arr(m, "scopes_supported")) |x| if (json.asStr(x)) |s| {
                if (scopes.items.len > 0) scopes.append(a, ' ') catch {};
                scopes.appendSlice(a, s) catch {};
            };
            d.scopes = scopes.items;
        }
    } else if (prm == null) {
        // 2025-03-26 servers without metadata: default endpoints at the origin
        const o = origin(server_url);
        d.authorization_endpoint = std.fmt.allocPrint(a, "{s}/authorize", .{o}) catch return .{ .err = "out of memory" };
        d.token_endpoint = std.fmt.allocPrint(a, "{s}/token", .{o}) catch return .{ .err = "out of memory" };
        d.registration_endpoint = std.fmt.allocPrint(a, "{s}/register", .{o}) catch return .{ .err = "out of memory" };
    } else {
        return .{ .err = std.fmt.allocPrint(a, "no authorization server metadata for {s}", .{d.issuer}) catch "no authorization server metadata" };
    }
    if (d.authorization_endpoint.len == 0 or d.token_endpoint.len == 0) return .{ .err = "authorization server metadata lacks authorization_endpoint or token_endpoint" };
    return .{ .ok = d };
}

// ---- client registration ------------------------------------------------------------

const Client = struct { id: []const u8, secret: []const u8 = "", auth_method: []const u8 = "none" };

/// RFC 7591 dynamic registration as a native public client (SEP-837).
fn register(k: *Kernel, a: Allocator, d: Discovery, redirect_uri: []const u8) Outcome(Client) {
    if (d.registration_endpoint.len == 0) {
        return .{ .err = "the authorization server does not support dynamic client registration; set \"oauth\": {\"client_id\": ...} or {\"client_metadata_url\": ...} in mcp.json" };
    }
    var body: std.ArrayList(u8) = .empty;
    body.print(a, "{{\"client_name\":\"oi\",\"application_type\":\"native\",\"redirect_uris\":[{f}],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"", .{json.fmtString(redirect_uri)}) catch return .{ .err = "out of memory" };
    if (d.scopes.len > 0) body.print(a, ",\"scope\":{f}", .{json.fmtString(d.scopes)}) catch return .{ .err = "out of memory" };
    body.append(a, '}') catch return .{ .err = "out of memory" };
    const r = mhttp.fetch(k, a, .{ .url = d.registration_endpoint, .body = body.items, .timeout_ms = token_timeout_ms });
    if (!r.ok()) return .{ .err = std.fmt.allocPrint(a, "client registration failed: {s}", .{r.describe(a)}) catch "client registration failed" };
    const v = json.parseOrNull(a, r.body) orelse return .{ .err = "client registration returned invalid JSON" };
    const id = json.str(v, "client_id");
    if (id.len == 0) return .{ .err = "client registration returned no client_id" };
    const secret = json.str(v, "client_secret");
    var method = json.str(v, "token_endpoint_auth_method");
    if (method.len == 0) method = if (secret.len > 0) "client_secret_basic" else "none";
    return .{ .ok = .{ .id = id, .secret = secret, .auth_method = method } };
}

/// How a configured confidential client authenticates at the token endpoint.
fn configuredAuthMethod(d: Discovery, has_secret: bool) []const u8 {
    if (!has_secret) return "none";
    var post = false;
    var basic = false;
    for (json.items(d.auth_methods)) |x| {
        const m = json.asStr(x) orelse continue;
        if (std.mem.eql(u8, m, "client_secret_post")) post = true;
        if (std.mem.eql(u8, m, "client_secret_basic")) basic = true;
    }
    // RFC 8414: an absent list means client_secret_basic
    return if (post or !basic and d.auth_methods != .null) "client_secret_post" else "client_secret_basic";
}

// ---- PKCE ---------------------------------------------------------------------------

/// base64url(SHA-256(verifier)) without padding (RFC 7636 §4.2).
pub fn challengeS256(verifier: []const u8, out: *[43]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    return std.base64.url_safe_no_pad.Encoder.encode(out, &digest);
}

/// 43 random URL-safe characters.
pub fn randomToken(io: Io, out: *[43]u8) []const u8 {
    var raw: [32]u8 = undefined;
    io.random(&raw);
    return std.base64.url_safe_no_pad.Encoder.encode(out, &raw);
}

pub fn authorizeUrl(a: Allocator, d: Discovery, client_id: []const u8, redirect_uri: []const u8, state: []const u8, challenge: []const u8) Allocator.Error![]const u8 {
    const q = try mhttp.form(a, &.{
        .{ "response_type", "code" },
        .{ "client_id", client_id },
        .{ "redirect_uri", redirect_uri },
        .{ "code_challenge", challenge },
        .{ "code_challenge_method", "S256" },
        .{ "state", state },
        .{ "resource", d.resource },
        .{ "scope", d.scopes },
    });
    const sep: []const u8 = if (std.mem.findScalar(u8, d.authorization_endpoint, '?') != null) "&" else "?";
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ d.authorization_endpoint, sep, q });
}

// ---- the login flow (CLI only) ------------------------------------------------------

pub const Target = struct {
    name: []const u8,
    url: []const u8,
    /// Static headers the server is configured with (sent on the probe).
    headers: []const mhttp.Header = &.{},
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    /// HTTPS URL of a Client ID Metadata Document (used when the AS advertises
    /// `client_id_metadata_document_supported: true`).
    client_metadata_url: []const u8 = "",
    /// Optional issuer expected for pre-registered credentials (SEP-2352).
    issuer: []const u8 = "",
    /// Space-separated; overrides what discovery suggests.
    scopes: []const u8 = "",
    /// Additional space-separated scopes to union in (step-up authorization).
    extra_scopes: []const u8 = "",
    redirect_port: u16 = 0,
};

/// Runs the browser flow and stores the tokens. Prints the authorization
/// URL to `w` (flushed). Returns an error message or null.
pub fn login(k: *Kernel, a: Allocator, t: Target, w: *Io.Writer) ?[]const u8 {
    const io = k.io;
    // probe: a 401 carries the resource metadata hint. Try modern 2026-07-28
    // `server/discover` first; fall back to legacy `initialize` if a legacy
    // server rejects the method before auth.
    var probe_headers: std.ArrayList(mhttp.Header) = .empty;
    probe_headers.appendSlice(a, t.headers) catch return "out of memory";
    probe_headers.append(a, .{ .name = "mcp-protocol-version", .value = "2026-07-28" }) catch return "out of memory";
    probe_headers.append(a, .{ .name = "mcp-method", .value = "server/discover" }) catch return "out of memory";
    var probe = mhttp.fetch(k, a, .{
        .url = t.url,
        .headers = probe_headers.items,
        .accept = "application/json, text/event-stream",
        .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientInfo\":{\"name\":\"oi\",\"version\":\"login\"},\"io.modelcontextprotocol/clientCapabilities\":{}}}}",
        .timeout_ms = metadata_timeout_ms,
    });
    if (probe.net_err.len == 0 and probe.status != 401 and probe.www_authenticate.len == 0) {
        probe = mhttp.fetch(k, a, .{
            .url = t.url,
            .headers = t.headers,
            .accept = "application/json, text/event-stream",
            .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"oi\",\"version\":\"login\"}}}",
            .timeout_ms = metadata_timeout_ms,
        });
    }
    if (probe.net_err.len > 0) return std.fmt.allocPrint(a, "cannot reach {s}: {s}", .{ t.url, probe.net_err }) catch "cannot reach the server";
    var d = switch (discover(k, a, t.url, probe.www_authenticate)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    if (t.issuer.len > 0 and !std.mem.eql(u8, t.issuer, d.issuer)) {
        return std.fmt.allocPrint(a, "authorization server issuer changed to {s}, expected {s}; update oauth.issuer before logging in", .{ d.issuer, t.issuer }) catch "issuer mismatch";
    }
    if (t.scopes.len > 0) d.scopes = t.scopes;
    if (t.extra_scopes.len > 0) {
        // Step-up: union previously granted scopes (if same issuer) + discovered/configured + extra
        var base = d.scopes;
        if (load(a, io, t.name)) |prev| {
            if (prev.scope.len > 0 and (prev.issuer.len == 0 or std.mem.eql(u8, prev.issuer, d.issuer))) {
                base = unionScopes(a, prev.scope, base) catch return "out of memory";
            }
        }
        d.scopes = unionScopes(a, base, t.extra_scopes) catch return "out of memory";
    }

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(t.redirect_port) };
    var listener = addr.listen(io, .{ .reuse_address = true }) catch |e|
        return std.fmt.allocPrint(a, "cannot listen on 127.0.0.1:{d}: {s}", .{ t.redirect_port, @errorName(e) }) catch "cannot listen";
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    const redirect_uri = std.fmt.allocPrint(a, "http://127.0.0.1:{d}/callback", .{port}) catch return "out of memory";

    // Registration priority per MCP 2026-07-28:
    // 1. Pre-registered client_id
    // 2. Client ID Metadata Document (when AS advertises client_id_metadata_document_supported)
    // 3. Dynamic Client Registration (fallback)
    var tokens: Tokens = .{ .token_endpoint = d.token_endpoint, .issuer = d.issuer, .resource = d.resource, .scope = d.scopes };
    if (t.client_id.len > 0) {
        tokens.client_id = t.client_id;
        tokens.client_secret = t.client_secret;
        tokens.auth_method = configuredAuthMethod(d, t.client_secret.len > 0);
    } else if (t.client_metadata_url.len > 0 and d.cimd_supported) {
        tokens.client_id = t.client_metadata_url;
        tokens.auth_method = "none";
    } else if (d.registration_endpoint.len > 0) {
        switch (register(k, a, d, redirect_uri)) {
            .ok => |c| {
                tokens.client_id = c.id;
                tokens.client_secret = c.secret;
                tokens.auth_method = c.auth_method;
            },
            .err => |e| return e,
        }
    } else if (t.client_metadata_url.len > 0) {
        return "the authorization server does not advertise client_id_metadata_document_supported or dynamic client registration; set \"oauth\": {\"client_id\": ...} in mcp.json";
    } else {
        return "the authorization server does not support dynamic client registration; set \"oauth\": {\"client_id\": ...} or {\"client_metadata_url\": ...} in mcp.json";
    }

    var vbuf: [43]u8 = undefined;
    var sbuf: [43]u8 = undefined;
    var cbuf: [43]u8 = undefined;
    const verifier = randomToken(io, &vbuf);
    const state = randomToken(io, &sbuf);
    const url = authorizeUrl(a, d, tokens.client_id, redirect_uri, state, challengeS256(verifier, &cbuf)) catch return "out of memory";

    w.print("Open this URL to authorize oi for MCP server {s}:\n\n  {s}\n\nWaiting for the browser to redirect to {s} ...\n", .{ t.name, url, redirect_uri }) catch {};
    w.flush() catch {};
    if (util.getenv(k.env, "OI_NO_BROWSER").len == 0) openBrowser(io, url);

    const code = switch (awaitCallbackWithIssuer(io, a, &listener, state, "/callback", d.issuer, d.iss_param_supported)) {
        .ok => |c| c,
        .err => |e| return e,
    };
    if (tokenRequest(k, a, &tokens, &.{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "redirect_uri", redirect_uri },
        .{ "code_verifier", verifier },
        .{ "resource", d.resource },
    })) |e| return e;
    if (!save(a, io, t.name, tokens)) return "cannot store the tokens (the OS keychain refused them and the fallback file is not writable)";
    return null;
}

/// Opens `url` in the default browser, best effort, without waiting.
pub fn openBrowser(io: Io, url: []const u8) void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    _ = std.process.spawn(io, .{ .argv = argv, .environ_map = platform.inherited_env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
}

/// Waits (at most five minutes) for the browser to arrive at `path` on
/// `listener` with the authorization code for `state`.
pub fn awaitCallback(io: Io, a: Allocator, listener: *Io.net.Server, state: []const u8, path: []const u8) Outcome([]const u8) {
    return awaitCallbackWithIssuer(io, a, listener, state, path, "", false);
}

pub fn awaitCallbackWithIssuer(io: Io, a: Allocator, listener: *Io.net.Server, state: []const u8, path: []const u8, expected_issuer: []const u8, iss_supported: bool) Outcome([]const u8) {
    const U = union(enum) { got: Outcome([]const u8), timer: Io.Cancelable!void };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.got, acceptCallback, .{ io, a, listener, state, path, expected_issuer, iss_supported }) catch return acceptCallback(io, a, listener, state, path, expected_issuer, iss_supported);
    sel.concurrent(.timer, Io.sleep, .{ io, Io.Duration.fromMilliseconds(callback_timeout_ms), .awake }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return .{ .err = "cancelled" };
    };
    sel.cancelDiscard();
    return switch (first) {
        .got => |o| o,
        .timer => .{ .err = "timed out waiting for the authorization redirect" },
    };
}

fn acceptCallback(io: Io, a: Allocator, listener: *Io.net.Server, state: []const u8, want_path: []const u8, expected_issuer: []const u8, iss_supported: bool) Outcome([]const u8) {
    while (true) {
        const stream = listener.accept(io) catch |e| switch (e) {
            error.Canceled => return .{ .err = "cancelled" },
            else => continue,
        };
        defer stream.close(io);
        var in_buf: [16 * 1024]u8 = undefined;
        var out_buf: [4 * 1024]u8 = undefined;
        var sr = stream.reader(io, &in_buf);
        var sw = stream.writer(io, &out_buf);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        var request = hs.receiveHead() catch continue;
        const target = a.dupe(u8, request.head.target) catch return .{ .err = "out of memory" };
        const q = std.mem.findScalar(u8, target, '?');
        const path = if (q) |i| target[0..i] else target;
        const query = if (q) |i| target[i + 1 ..] else "";
        if (!std.mem.eql(u8, path, want_path)) {
            request.respond("not found\n", .{ .status = .not_found, .keep_alive = false }) catch {};
            continue;
        }
        const got_state = mhttp.queryValue(a, query, "state") catch "";
        const got_iss = mhttp.queryValue(a, query, "iss") catch "";
        const err = mhttp.queryValue(a, query, "error") catch "";
        const code = mhttp.queryValue(a, query, "code") catch "";
        const html_ok = "<!doctype html><title>oi</title><p>oi is authorized. You can close this window.</p>\n";
        const html_bad = "<!doctype html><title>oi</title><p>Authorization failed. See the terminal.</p>\n";
        const headers: []const std.http.Header = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }};
        if (!std.mem.eql(u8, got_state, state)) {
            request.respond(html_bad, .{ .status = .bad_request, .keep_alive = false, .extra_headers = headers }) catch {};
            return .{ .err = "the authorization redirect carried the wrong state (possible CSRF); try again" };
        }
        // RFC 9207 §2.4: validate `iss` before acting on or displaying any error or code.
        if (expected_issuer.len > 0) {
            if (validateCallbackIssuer(expected_issuer, iss_supported, got_iss)) |msg| {
                request.respond(html_bad, .{ .status = .bad_request, .keep_alive = false, .extra_headers = headers }) catch {};
                return .{ .err = msg };
            }
        }
        if (err.len > 0 or code.len == 0) {
            request.respond(html_bad, .{ .status = .bad_request, .keep_alive = false, .extra_headers = headers }) catch {};
            const desc = mhttp.queryValue(a, query, "error_description") catch "";
            return .{ .err = std.fmt.allocPrint(a, "authorization denied: {s}{s}{s}", .{ if (err.len > 0) err else "no code", if (desc.len > 0) ": " else "", desc }) catch "authorization denied" };
        }
        request.respond(html_ok, .{ .keep_alive = false, .extra_headers = headers }) catch {};
        return .{ .ok = code };
    }
}

// ---- tests --------------------------------------------------------------------------

test challengeS256 {
    // RFC 7636 appendix B
    var buf: [43]u8 = undefined;
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challengeS256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &buf));
}

test authParam {
    const h = "Bearer error=\"invalid_token\", resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource/mcp\", scope=\"files:read files:write\"";
    try std.testing.expectEqualStrings("https://mcp.example.com/.well-known/oauth-protected-resource/mcp", authParam(h, "resource_metadata"));
    try std.testing.expectEqualStrings("files:read files:write", authParam(h, "scope"));
    try std.testing.expectEqualStrings("invalid_token", authParam(h, "error"));
    try std.testing.expectEqualStrings("", authParam(h, "realm"));
    try std.testing.expectEqualStrings("x", authParam("Bearer realm=x,scope=y", "realm"));
    try std.testing.expectEqualStrings("y", authParam("Bearer realm=x,scope=y", "scope"));
    try std.testing.expectEqualStrings("", authParam("Bearer", "scope"));
}

test "metadata urls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prm = try resourceMetadataUrls(a, "https://mcp.example.com/public/mcp/?x=1#f");
    try std.testing.expectEqual(@as(usize, 2), prm.len);
    try std.testing.expectEqualStrings("https://mcp.example.com/.well-known/oauth-protected-resource/public/mcp", prm[0]);
    try std.testing.expectEqualStrings("https://mcp.example.com/.well-known/oauth-protected-resource", prm[1]);
    const root = try resourceMetadataUrls(a, "http://127.0.0.1:8080");
    try std.testing.expectEqual(@as(usize, 1), root.len);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/.well-known/oauth-protected-resource", root[0]);

    const as_path = try authServerMetadataUrls(a, "https://auth.example.com/tenant1");
    try std.testing.expectEqual(@as(usize, 3), as_path.len);
    try std.testing.expectEqualStrings("https://auth.example.com/.well-known/oauth-authorization-server/tenant1", as_path[0]);
    try std.testing.expectEqualStrings("https://auth.example.com/.well-known/openid-configuration/tenant1", as_path[1]);
    try std.testing.expectEqualStrings("https://auth.example.com/tenant1/.well-known/openid-configuration", as_path[2]);
    const as_root = try authServerMetadataUrls(a, "https://auth.example.com/");
    try std.testing.expectEqual(@as(usize, 2), as_root.len);
    try std.testing.expectEqualStrings("https://auth.example.com/.well-known/oauth-authorization-server", as_root[0]);
    try std.testing.expectEqualStrings("https://auth.example.com/.well-known/openid-configuration", as_root[1]);

    try std.testing.expectEqualStrings("https://mcp.example.com/MCP", try canonicalResource(a, "HTTPS://MCP.Example.com/MCP#frag"));
    try std.testing.expectEqualStrings("https://h:1", origin("https://h:1/a/b"));
}

test Tokens {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Tokens = .{ .access_token = "old", .refresh_token = "rt-1", .client_id = "c\"1", .token_endpoint = "https://as/token" };
    const back = Tokens.parse(a, try t.toJson(a)).?;
    try std.testing.expectEqualStrings("c\"1", back.client_id);
    try std.testing.expectEqualStrings("rt-1", back.refresh_token);
    try std.testing.expect(!t.expired(1000));
    const resp = try json.parse(a, "{\"access_token\":\"new\",\"token_type\":\"bearer\",\"expires_in\":3600}");
    try std.testing.expect(applyTokenResponse(&t, resp, 1000) == null);
    try std.testing.expectEqualStrings("new", t.access_token);
    try std.testing.expectEqualStrings("rt-1", t.refresh_token);
    try std.testing.expectEqual(@as(i64, 4600), t.expires_at);
    try std.testing.expect(!t.expired(4000));
    try std.testing.expect(t.expired(4580));
    const mac = try json.parse(a, "{\"access_token\":\"x\",\"token_type\":\"mac\"}");
    try std.testing.expect(applyTokenResponse(&t, mac, 0) != null);
}

test "MCP 2026-07-28 OAuth helpers (CIMD, RFC 9207 iss, scope union)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Client ID Metadata Document URL validation
    try std.testing.expect(isCimdUrl("https://app.example.com/oauth/client.json"));
    try std.testing.expect(isCimdUrl("https://example.com/c"));
    try std.testing.expect(!isCimdUrl("https://example.com"));
    try std.testing.expect(!isCimdUrl("https://example.com/"));
    try std.testing.expect(!isCimdUrl("http://app.example.com/client.json"));
    try std.testing.expect(!isCimdUrl("https://app.example.com/client.json#frag"));
    try std.testing.expect(!isCimdUrl("not-a-url"));

    // RFC 9207 §2.4 exact issuer comparison (no normalization)
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", true, "https://auth.example.com/as") == null);
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", true, "") != null);
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", false, "") == null);
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", false, "https://evil.example.com/as") != null);
    // Strict RFC 3986 §6.2.1: trailing slash or case differences must NOT match
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", true, "https://auth.example.com/as/") != null);
    try std.testing.expect(validateCallbackIssuer("https://auth.example.com/as", true, "https://AUTH.example.com/as") != null);

    // Step-up scope union
    try std.testing.expectEqualStrings("read write admin", try unionScopes(a, "read write", "write admin"));
    try std.testing.expectEqualStrings("files:write", try unionScopes(a, "", "files:write"));
    try std.testing.expectEqualStrings("a b", try unionScopes(a, "a b", ""));
}
