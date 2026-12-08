//! Subscription logins: a ChatGPT plan through the Codex backend, and a
//! SuperGrok or X Premium plan through the Grok CLI's chat proxy. Both use
//! the public OAuth clients of those vendors' own CLIs.
//!
//!  * `oi login codex|grok` runs authorization code + PKCE through a
//!    loopback redirect: http://localhost:1455/auth/callback for Codex (the
//!    port its client registers), http://127.0.0.1:<port>/callback for Grok.
//!    `oi login codex --device` and `oi login grok --device` use the device
//!    flow instead.
//!  * Tokens live in the OS keychain as `login:codex` and `login:grok`.
//!    Model calls refresh them shortly before they expire, or once after a
//!    401. Refresh tokens rotate, so a process mutex and a lock file keep
//!    concurrent refreshes (sub-agents, other oi processes) from racing.
//!  * Login fetches the plan's model list into ~/.cache/oi/<id>-catalog.json
//!    (catalog shape); the catalog merges it over the built-in snapshot.
//!
//! OI_CODEX_ISSUER and OI_GROK_ISSUER point the OAuth endpoints elsewhere
//! (tests); `providers.<id>.base_url` in config moves the model endpoint.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const secrets = @import("secrets.zig");
const oauth = @import("oauth.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const llm = @import("llm.zig");
const Kernel = @import("Kernel.zig");
const mhttp = @import("plane/mcp_http.zig");

const eql = std.mem.eql;
const Outcome = oauth.Outcome;

const token_timeout_ms = 30_000;
const fetch_timeout_ms = 20_000;
/// Refresh this long before the access token expires.
const refresh_margin_s = 120;
/// Sent where the Codex backend asks for a client version.
const codex_client_version = "0.172.0";

pub const Kind = enum {
    codex,
    grok,

    pub fn parse(s: []const u8) ?Kind {
        if (eql(u8, s, "codex") or eql(u8, s, "chatgpt")) return .codex;
        if (eql(u8, s, "grok") or eql(u8, s, "supergrok")) return .grok;
        return null;
    }

    /// The subscription a provider id stands for.
    pub fn of(provider: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, provider);
    }

    pub fn info(kind: Kind) *const Info {
        return switch (kind) {
            .codex => &codex_info,
            .grok => &grok_info,
        };
    }

    /// The keychain item holding the login.
    pub fn item(kind: Kind) []const u8 {
        return switch (kind) {
            .codex => "login:codex",
            .grok => "login:grok",
        };
    }
};

pub const all = [_]Kind{ .codex, .grok };

pub const Info = struct {
    /// Provider id ("codex/<model>").
    id: []const u8,
    /// Who the user signs in with.
    name: []const u8,
    /// The plans that include it.
    plans: []const u8,
    issuer: []const u8,
    issuer_env: []const u8,
    authorize_path: []const u8,
    token_path: []const u8,
    revoke_path: []const u8,
    /// "" when the client has no device flow.
    device_path: []const u8 = "",
    client_id: []const u8,
    scope: []const u8,
    /// Extra authorization request parameters.
    authorize_extra: []const [2][]const u8 = &.{},
    redirect_host: []const u8,
    /// 0 picks a free port.
    redirect_port: u16,
    redirect_path: []const u8,
};

const codex_info: Info = .{
    .id = "codex",
    .name = "ChatGPT",
    .plans = "ChatGPT Plus, Pro, Business, Enterprise or Edu",
    .issuer = "https://auth.openai.com",
    .issuer_env = "OI_CODEX_ISSUER",
    .authorize_path = "/oauth/authorize",
    .token_path = "/oauth/token",
    .revoke_path = "/oauth/revoke",
    .device_path = "/api/accounts/deviceauth/usercode",
    .client_id = "app_EMoamEEZ73f0CkXaXp7hrann",
    .scope = "openid profile email offline_access",
    .authorize_extra = &.{
        .{ "id_token_add_organizations", "true" },
        .{ "codex_cli_simplified_flow", "true" },
        .{ "originator", "oi" },
    },
    .redirect_host = "localhost",
    .redirect_port = 1455,
    .redirect_path = "/auth/callback",
};

const grok_info: Info = .{
    .id = "grok",
    .name = "Grok",
    .plans = "SuperGrok or X Premium",
    .issuer = "https://auth.x.ai",
    .issuer_env = "OI_GROK_ISSUER",
    .authorize_path = "/oauth2/authorize",
    .token_path = "/oauth2/token",
    .revoke_path = "/oauth2/revoke",
    .device_path = "/oauth2/device/code",
    .client_id = "b1a00492-073a-47ea-816f-4c329264a828",
    .scope = "openid profile email offline_access grok-cli:access api:access",
    .redirect_host = "127.0.0.1",
    .redirect_port = 0,
    .redirect_path = "/callback",
};

/// A stored login; strings in the allocator it was parsed into.
pub const Login = struct {
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    /// Unix seconds; 0 when unknown.
    expires_at: i64 = 0,
    /// Codex: the ChatGPT account (chatgpt-account-id). Grok: the user id.
    account_id: []const u8 = "",
    email: []const u8 = "",
    /// Codex: plus, pro, team, ...
    plan: []const u8 = "",

    pub fn parse(a: Allocator, text: []const u8) ?Login {
        const v = json.parseOrNull(a, text) orelse return null;
        if (v != .object) return null;
        const l: Login = .{
            .access_token = json.str(v, "access_token"),
            .refresh_token = json.str(v, "refresh_token"),
            .expires_at = json.int(v, "expires_at"),
            .account_id = json.str(v, "account_id"),
            .email = json.str(v, "email"),
            .plan = json.str(v, "plan"),
        };
        return if (l.access_token.len > 0 or l.refresh_token.len > 0) l else null;
    }

    pub fn toJson(l: Login, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{{\"access_token\":{f},\"refresh_token\":{f},\"expires_at\":{d},\"account_id\":{f},\"email\":{f},\"plan\":{f}}}", .{
            json.fmtString(l.access_token), json.fmtString(l.refresh_token), l.expires_at,
            json.fmtString(l.account_id),   json.fmtString(l.email),         json.fmtString(l.plan),
        });
    }

    /// The access token is missing or about to expire.
    pub fn stale(l: Login, now_s: i64) bool {
        return l.access_token.len == 0 or staleAt(l.expires_at, now_s);
    }

    /// "plus plan, you@example.com", or "".
    pub fn describe(l: Login, a: Allocator) []const u8 {
        if (l.plan.len > 0 and l.email.len > 0) return std.fmt.allocPrint(a, "{s} plan, {s}", .{ l.plan, l.email }) catch "";
        if (l.plan.len > 0) return std.fmt.allocPrint(a, "{s} plan", .{l.plan}) catch "";
        return l.email;
    }
};

pub fn staleAt(expires_at: i64, now_s: i64) bool {
    return expires_at != 0 and now_s + refresh_margin_s >= expires_at;
}

pub fn load(a: Allocator, io: Io, kind: Kind) ?Login {
    const text = secrets.keychainGet(a, io, kind.item()) orelse return null;
    return Login.parse(a, text);
}

pub fn save(a: Allocator, io: Io, kind: Kind, l: Login) bool {
    return secrets.keychainSet(a, io, kind.item(), l.toJson(a) catch return false);
}

/// The login's keychain item is in `accounts` (secrets.keychainAccounts),
/// or, on macOS where listing is unavailable, in the keychain itself.
pub fn signedIn(a: Allocator, io: Io, kind: Kind, accounts: []const []const u8) bool {
    for (accounts) |x| if (eql(u8, x, kind.item())) return true;
    if (builtin.os.tag.isDarwin()) return load(a, io, kind) != null;
    return false;
}

fn issuer(env: *const std.process.Environ.Map, kind: Kind) []const u8 {
    const v = util.getenv(env, kind.info().issuer_env);
    return std.mem.trimEnd(u8, if (v.len > 0) v else kind.info().issuer, "/");
}

fn endpoint(a: Allocator, env: *const std.process.Environ.Map, kind: Kind, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ issuer(env, kind), path });
}

// ---- tokens -----------------------------------------------------------------------

/// The claims of a JWT, unverified (the token came straight from the
/// issuer over TLS).
pub fn jwtClaims(a: Allocator, token: []const u8) ?json.Value {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = std.mem.trimEnd(u8, parts.next() orelse return null, "=");
    const dec = std.base64.url_safe_no_pad.Decoder;
    const n = dec.calcSizeForSlice(payload) catch return null;
    const buf = a.alloc(u8, n) catch return null;
    dec.decode(buf, payload) catch return null;
    const v = json.parseOrNull(a, buf) orelse return null;
    return if (v == .object) v else null;
}

/// Applies a token endpoint response to `l`. Returns an error message or null.
pub fn applyTokens(a: Allocator, kind: Kind, l: *Login, v: json.Value, now_s: i64) ?[]const u8 {
    const access = json.str(v, "access_token");
    if (access.len == 0) return "the token endpoint returned no access_token";
    l.access_token = access;
    if (json.str(v, "refresh_token").len > 0) l.refresh_token = json.str(v, "refresh_token");
    const ttl = json.int(v, "expires_in");
    const at = jwtClaims(a, access);
    l.expires_at = if (ttl > 0) now_s + ttl else if (at) |c| json.int(c, "exp") else 0;
    const id = if (json.str(v, "id_token").len > 0) jwtClaims(a, json.str(v, "id_token")) else null;
    if (id) |c| if (json.str(c, "email").len > 0) {
        l.email = json.str(c, "email");
    };
    switch (kind) {
        .codex => {
            // the ChatGPT account the backend bills: in both tokens' auth claim
            for ([_]?json.Value{ id, at }) |claims| {
                const auth = json.get(claims orelse continue, "https://api.openai.com/auth") orelse continue;
                if (json.str(auth, "chatgpt_account_id").len > 0) l.account_id = json.str(auth, "chatgpt_account_id");
                if (json.str(auth, "chatgpt_plan_type").len > 0) l.plan = json.str(auth, "chatgpt_plan_type");
            }
            if (l.account_id.len == 0) return "the ChatGPT token names no account (is this a ChatGPT plan login?)";
        },
        .grok => {
            const sub = if (id) |c| json.str(c, "sub") else if (at) |c| json.str(c, "sub") else "";
            if (sub.len > 0) l.account_id = sub;
        },
    }
    return null;
}

fn errorParts(v: json.Value) struct { code: []const u8, desc: []const u8 } {
    var code = json.str(v, "error");
    var desc = json.str(v, "error_description");
    if (json.get(v, "error")) |eo| {
        if (code.len == 0) code = json.str(eo, "code");
        if (desc.len == 0) desc = json.str(eo, "message");
    }
    if (desc.len == 0) desc = json.str(v, "detail");
    return .{ .code = code, .desc = desc };
}

fn formatEndpointError(a: Allocator, label: []const u8, r: mhttp.Reply, v: json.Value) []const u8 {
    const p = errorParts(v);
    if (p.code.len > 0) return std.fmt.allocPrint(a, "{s}: {s}{s}{s}", .{ label, p.code, if (p.desc.len > 0) ": " else "", p.desc }) catch "request failed";
    if (p.desc.len > 0) return std.fmt.allocPrint(a, "{s}: {s}", .{ label, p.desc }) catch "request failed";
    return std.fmt.allocPrint(a, "{s}: {s}", .{ label, r.describe(a) }) catch "request failed";
}

/// POSTs a form to the token endpoint. The parsed JSON body or an error.
fn tokenPost(k: *Kernel, a: Allocator, url: []const u8, pairs: []const [2][]const u8) Outcome(json.Value) {
    const body = mhttp.form(a, pairs) catch return .{ .err = "out of memory" };
    const r = mhttp.fetch(k, a, .{
        .url = url,
        .body = body,
        .content_type = "application/x-www-form-urlencoded",
        .timeout_ms = token_timeout_ms,
    });
    if (r.net_err.len > 0) return .{ .err = std.fmt.allocPrint(a, "token endpoint: {s}", .{r.net_err}) catch "token request failed" };
    const v = json.parseOrNull(a, r.body) orelse json.emptyObject();
    if (!r.ok()) return .{ .err = formatEndpointError(a, "token endpoint", r, v) };
    return .{ .ok = v };
}

/// Trades the refresh token for new tokens, updating `l`. Blocking. Returns
/// an error message or null.
pub fn refresh(k: *Kernel, a: Allocator, kind: Kind, l: *Login) ?[]const u8 {
    const inf = kind.info();
    if (l.refresh_token.len == 0) return expiredMessage(a, kind);
    const url = endpoint(a, k.env, kind, inf.token_path) catch return "out of memory";
    const v = switch (tokenPost(k, a, url, switch (kind) {
        .codex => &.{
            .{ "grant_type", "refresh_token" },
            .{ "refresh_token", l.refresh_token },
            .{ "client_id", inf.client_id },
            .{ "scope", "openid profile email" },
        },
        .grok => &.{
            .{ "grant_type", "refresh_token" },
            .{ "refresh_token", l.refresh_token },
            .{ "client_id", inf.client_id },
        },
    })) {
        .ok => |v| v,
        .err => |e| {
            // a revoked, expired or already used refresh token: only a new login helps
            const dead = for ([_][]const u8{ "invalid_grant", "refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated", "invalid_token" }) |m| {
                if (std.mem.find(u8, e, m) != null) break true;
            } else false;
            if (dead) return expiredMessage(a, kind);
            return e;
        },
    };
    return applyTokens(a, kind, l, v, oauth.nowS(k.io));
}

fn expiredMessage(a: Allocator, kind: Kind) []const u8 {
    return std.fmt.allocPrint(a, "the {s} sign-in has expired: run `oi login {s}`", .{ kind.info().name, kind.info().id }) catch "the sign-in has expired";
}

pub fn notSignedIn(a: Allocator, kind: Kind) []const u8 {
    return std.fmt.allocPrint(a, "not signed in to {s}: run `oi login {s}` (needs a {s} subscription)", .{ kind.info().name, kind.info().id, kind.info().plans }) catch "not signed in";
}

/// Serializes refreshes within this process.
var refresh_mu: Io.Mutex = .init;

/// The login with a fresh access token, refreshing it when the stored one
/// is still `stale_token` or about to expire. Blocking; safe from any
/// thread. Another thread or process that refreshed first wins.
pub fn refreshShared(k: *Kernel, a: Allocator, kind: Kind, stale_token: []const u8) Outcome(Login) {
    const io = k.io;
    refresh_mu.lockUncancelable(io);
    defer refresh_mu.unlock(io);
    const lock = lockFile(a, io, k.env, kind);
    defer if (lock) |f| f.close(io);
    var l = load(a, io, kind) orelse return .{ .err = notSignedIn(a, kind) };
    if (!eql(u8, l.access_token, stale_token) and !l.stale(oauth.nowS(io))) return .{ .ok = l };
    if (refresh(k, a, kind, &l)) |e| return .{ .err = e };
    if (!save(a, io, kind, l)) return .{ .err = "cannot store the refreshed sign-in (the OS keychain refused it and the fallback file is not writable)" };
    return .{ .ok = l };
}

/// An exclusive lock on ~/.cache/oi/login-<id>.lock, best effort.
fn lockFile(a: Allocator, io: Io, env: *const std.process.Environ.Map, kind: Kind) ?Io.File {
    const dir = util.cacheHome(a, env) catch return null;
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    const name = std.fmt.allocPrint(a, "login-{s}.lock", .{kind.info().id}) catch return null;
    const p = util.join(a, &.{ dir, name }) catch return null;
    return Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .lock = .exclusive }) catch null;
}

// ---- credentials for model calls --------------------------------------------------

/// The credential for a subscription provider (main thread). On failure
/// `msg` is set.
pub fn credential(k: *Kernel, a: Allocator, kind: Kind, msg: *[]const u8) llm.CredentialError!llm.Credential {
    const l = load(a, k.io, kind) orelse {
        msg.* = notSignedIn(a, kind);
        return error.NoCredentials;
    };
    return adoptLogin(k, a, kind, l);
}

/// Tracks a login's tokens for redaction and makes its credential.
fn adoptLogin(k: *Kernel, a: Allocator, kind: Kind, l: Login) llm.Credential {
    const ka = k.arena.allocator();
    k.secrets.add(ka, k.io, kind.item(), l.access_token);
    k.secrets.add(ka, k.io, kind.item(), l.refresh_token);
    return .{
        .value = l.access_token,
        .bearer = true,
        .source = std.fmt.allocPrint(a, "oi login {s}", .{kind.info().id}) catch "oi login",
        .account = l.account_id,
        .expires_at = l.expires_at,
        .login = kind,
    };
}

/// Takes the JSON of a refreshed login (a `refreshAsync` result) on the main
/// thread: its credential, with strings in `a`; the kernel's credential
/// cache is cleared so other models of the provider pick it up.
pub fn adopt(k: *Kernel, a: Allocator, kind: Kind, login_json: []const u8) ?llm.Credential {
    const text = a.dupe(u8, login_json) catch return null;
    const l = Login.parse(a, text) orelse return null;
    k.creds.clearRetainingCapacity();
    return adoptLogin(k, a, kind, l);
}

const RefreshJob = struct { k: *Kernel, kind: Kind, stale: []const u8 };

fn refreshJob(a: Allocator, j: RefreshJob) Kernel.Result {
    return switch (refreshShared(j.k, a, j.kind, j.stale)) {
        .ok => |l| .success(l.toJson(a) catch return .failure("out of memory")),
        .err => |e| .failure(e),
    };
}

/// Refreshes the login off the main thread; `cont` gets the login's JSON
/// (for `adopt`) or an error message. `stale_token` must outlive the job.
pub fn refreshAsync(k: *Kernel, kind: Kind, stale_token: []const u8, cont: Kernel.Cont) void {
    k.spawn(cont, refreshJob, RefreshJob{ .k = k, .kind = kind, .stale = stale_token });
}

/// Headers every request to the subscription backend carries.
pub fn addHeaders(w: *llm.WireRequest, a: Allocator, kind: Kind, model: []const u8, cred: llm.Credential, session: []const u8) Allocator.Error!void {
    switch (kind) {
        .codex => {
            if (cred.account.len > 0) try w.header(a, "chatgpt-account-id", cred.account);
            try w.header(a, "originator", "oi");
            try w.header(a, "OpenAI-Beta", "responses=experimental");
            if (session.len > 0) try w.header(a, "session_id", session);
        },
        .grok => {
            try w.header(a, "X-XAI-Token-Auth", "xai-grok-cli");
            try w.header(a, "x-grok-model-override", model);
            if (session.len > 0) try w.header(a, "x-grok-conv-id", session);
        },
    }
}

/// A usage-limit answer: retrying soon cannot help.
pub fn isUsageLimit(err_body: []const u8) bool {
    return std.mem.find(u8, err_body, "usage_limit_reached") != null or std.mem.find(u8, err_body, "usage_not_included") != null;
}

// ---- login ------------------------------------------------------------------------

/// A browser login waiting for its redirect. Owns its memory.
pub const Pending = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    listener: Io.net.Server,
    verifier: []const u8,
    state: []const u8,
    redirect_uri: []const u8,
    url: []const u8,

    pub fn destroy(p: *Pending, io: Io) void {
        p.listener.deinit(io);
        p.arena.deinit();
        p.gpa.destroy(p);
    }
};

/// Binds the loopback listener and builds the authorization URL. The
/// result is allocated with `gpa`; `destroy` it.
pub fn begin(k: *Kernel, kind: Kind) Outcome(*Pending) {
    const io = k.io;
    const inf = kind.info();
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    const a = arena.allocator();
    const fail = struct {
        fn f(ar: *std.heap.ArenaAllocator, msg: []const u8) Outcome(*Pending) {
            ar.deinit();
            return .{ .err = msg };
        }
    }.f;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(inf.redirect_port) };
    var listener = addr.listen(io, .{ .reuse_address = true }) catch
        return fail(&arena, switch (kind) {
            .codex => "cannot listen on 127.0.0.1:1455 for the redirect: is another oi or Codex login running?",
            .grok => "cannot listen on 127.0.0.1 for the redirect",
        });
    const port = listener.socket.address.getPort();
    const redirect_uri = std.fmt.allocPrint(a, "http://{s}:{d}{s}", .{ inf.redirect_host, port, inf.redirect_path }) catch {
        listener.deinit(io);
        return fail(&arena, "out of memory");
    };
    var vbuf: [43]u8 = undefined;
    var sbuf: [43]u8 = undefined;
    var nbuf: [43]u8 = undefined;
    var cbuf: [43]u8 = undefined;
    const verifier = a.dupe(u8, oauth.randomToken(io, &vbuf)) catch "";
    const state = a.dupe(u8, oauth.randomToken(io, &sbuf)) catch "";
    var pairs: std.ArrayList([2][]const u8) = .empty;
    pairs.appendSlice(a, &.{
        .{ "response_type", "code" },
        .{ "client_id", inf.client_id },
        .{ "redirect_uri", redirect_uri },
        .{ "scope", inf.scope },
        .{ "code_challenge", oauth.challengeS256(verifier, &cbuf) },
        .{ "code_challenge_method", "S256" },
        .{ "state", state },
    }) catch {};
    if (kind == .grok) pairs.append(a, .{ "nonce", oauth.randomToken(io, &nbuf) }) catch {};
    pairs.appendSlice(a, inf.authorize_extra) catch {};
    const q = mhttp.form(a, pairs.items) catch "";
    const url = std.fmt.allocPrint(a, "{s}{s}?{s}", .{ issuer(k.env, kind), inf.authorize_path, q }) catch "";
    if (verifier.len == 0 or state.len == 0 or q.len == 0 or url.len == 0) {
        listener.deinit(io);
        return fail(&arena, "out of memory");
    }
    const p = k.gpa.create(Pending) catch {
        listener.deinit(io);
        return fail(&arena, "out of memory");
    };
    p.* = .{ .gpa = k.gpa, .arena = arena, .kind = kind, .listener = listener, .verifier = verifier, .state = state, .redirect_uri = redirect_uri, .url = url };
    return .{ .ok = p };
}

/// Waits for the redirect, exchanges the code and stores the login.
/// Blocking (up to five minutes); safe off the main thread. The login or
/// an error message, in `a`.
pub fn finish(k: *Kernel, a: Allocator, p: *Pending) Outcome(Login) {
    const code = switch (oauth.awaitCallback(k.io, a, &p.listener, p.state, p.kind.info().redirect_path)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    const inf = p.kind.info();
    const url = endpoint(a, k.env, p.kind, inf.token_path) catch return .{ .err = "out of memory" };
    const v = switch (tokenPost(k, a, url, &.{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "redirect_uri", p.redirect_uri },
        .{ "client_id", inf.client_id },
        .{ "code_verifier", p.verifier },
    })) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    return store(k, a, p.kind, v);
}

/// Saves a token response as the login, then fetches the model list.
fn store(k: *Kernel, a: Allocator, kind: Kind, v: json.Value) Outcome(Login) {
    var l: Login = .{};
    if (applyTokens(a, kind, &l, v, oauth.nowS(k.io))) |e| return .{ .err = e };
    if (!save(a, k.io, kind, l)) return .{ .err = "cannot store the sign-in (the OS keychain refused it and the fallback file is not writable)" };
    if (fetchModels(k, a, kind, l)) |e| std.log.debug("{s} models: {s}", .{ kind.info().id, e });
    return .{ .ok = l };
}

/// Reads an integer field that may arrive as a JSON number or a decimal string
/// (OpenAI's deviceauth endpoint encodes `interval` as a string like `"5"`).
fn parseIntLike(v: json.Value, key: []const u8, default: i64) i64 {
    const x = json.get(v, key) orelse return default;
    return switch (x) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(std.math.clamp(f, -9e18, 9e18)) else default,
        .number_string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch default,
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch default,
        else => default,
    };
}

const CodexUserCode = struct {
    device_auth_id: []const u8,
    user_code: []const u8,
    interval: i64,
    expires_in: i64,
};

fn parseCodexUserCode(a: Allocator, r: mhttp.Reply) Outcome(CodexUserCode) {
    if (r.net_err.len > 0) return .{ .err = std.fmt.allocPrint(a, "device authorization endpoint: {s}", .{r.net_err}) catch "device authorization request failed" };
    const v = json.parseOrNull(a, r.body) orelse json.emptyObject();
    if (!r.ok()) {
        if (r.status == 404) return .{ .err = "device code login is not enabled for this ChatGPT server; run `oi login codex` or enable device code sign-in in ChatGPT security settings" };
        return .{ .err = formatEndpointError(a, "device authorization endpoint", r, v) };
    }
    const device_auth_id = json.str(v, "device_auth_id");
    const user_code = json.strOr(v, "user_code", json.str(v, "usercode"));
    if (device_auth_id.len == 0 or user_code.len == 0) return .{ .err = "the device authorization endpoint returned no device_auth_id or user_code" };
    return .{ .ok = .{
        .device_auth_id = device_auth_id,
        .user_code = user_code,
        .interval = @max(parseIntLike(v, "interval", 5), 1),
        .expires_in = @max(parseIntLike(v, "expires_in", 900), 60),
    } };
}

const CodexPoll = union(enum) {
    ok: struct { code: []const u8, verifier: []const u8 },
    pending,
    slow_down,
    err: []const u8,
};

fn parseCodexPoll(a: Allocator, r: mhttp.Reply) CodexPoll {
    if (r.net_err.len > 0) return .{ .err = std.fmt.allocPrint(a, "device authorization endpoint: {s}", .{r.net_err}) catch "device authorization request failed" };
    const v = json.parseOrNull(a, r.body) orelse json.emptyObject();
    if (r.ok()) {
        const code = json.str(v, "authorization_code");
        const verifier = json.str(v, "code_verifier");
        if (code.len == 0 or verifier.len == 0) return .{ .err = "the device authorization endpoint returned no authorization_code or code_verifier" };
        return .{ .ok = .{ .code = code, .verifier = verifier } };
    }
    const p = errorParts(v);
    if (eql(u8, p.code, "slow_down") or r.status == 429) return .slow_down;
    if (eql(u8, p.code, "expired_token")) return .{ .err = "the device code expired before the sign-in finished" };
    if (eql(u8, p.code, "access_denied")) {
        return .{ .err = if (p.desc.len > 0)
            std.fmt.allocPrint(a, "authorization denied: {s}", .{p.desc}) catch "authorization denied"
        else
            "authorization denied" };
    }
    if (r.status == 403 or r.status == 404 or eql(u8, p.code, "authorization_pending")) return .pending;
    return .{ .err = formatEndpointError(a, "device authorization endpoint", r, v) };
}

/// The device flow (`oi login codex|grok --device`): prints a code to enter on
/// another device, then polls. Blocking.
pub fn loginDevice(k: *Kernel, a: Allocator, kind: Kind, w: *Io.Writer) Outcome(Login) {
    return switch (kind) {
        .codex => loginDeviceCodex(k, a, w),
        .grok => loginDeviceOAuth(k, a, kind, w),
    };
}

/// OpenAI Codex CLI device-code flow: JSON usercode request -> poll JSON token
/// endpoint (403/404 = pending) -> exchange authorization_code + code_verifier
/// at /oauth/token with redirect_uri={issuer}/deviceauth/callback.
fn loginDeviceCodex(k: *Kernel, a: Allocator, w: *Io.Writer) Outcome(Login) {
    const inf = Kind.codex.info();
    const usercode_url = endpoint(a, k.env, .codex, inf.device_path) catch return .{ .err = "out of memory" };
    const start_body = std.fmt.allocPrint(a, "{{\"client_id\":{f}}}", .{json.fmtString(inf.client_id)}) catch return .{ .err = "out of memory" };
    const uc = switch (parseCodexUserCode(a, mhttp.fetch(k, a, .{
        .url = usercode_url,
        .body = start_body,
        .timeout_ms = token_timeout_ms,
    }))) {
        .ok => |u| u,
        .err => |e| return .{ .err = e },
    };
    const verify_url = endpoint(a, k.env, .codex, "/codex/device") catch return .{ .err = "out of memory" };
    w.print("To sign in to {s}, open\n\n  {s}\n\nand enter the code {s}\n\nWaiting for the sign-in ...\n", .{ inf.name, verify_url, uc.user_code }) catch {};
    w.flush() catch {};

    const poll_url = endpoint(a, k.env, .codex, "/api/accounts/deviceauth/token") catch return .{ .err = "out of memory" };
    const poll_body = std.fmt.allocPrint(a, "{{\"device_auth_id\":{f},\"user_code\":{f}}}", .{ json.fmtString(uc.device_auth_id), json.fmtString(uc.user_code) }) catch return .{ .err = "out of memory" };
    var interval = uc.interval;
    const deadline = oauth.nowS(k.io) + uc.expires_in;
    const auth = while (true) {
        const r = mhttp.fetch(k, a, .{
            .url = poll_url,
            .body = poll_body,
            .timeout_ms = token_timeout_ms,
        });
        switch (parseCodexPoll(a, r)) {
            .ok => |got| break got,
            .pending => {},
            .slow_down => interval += 5,
            .err => |e| return .{ .err = e },
        }
        const remaining = deadline - oauth.nowS(k.io);
        if (remaining <= 0) return .{ .err = "the device code expired before the sign-in finished" };
        k.io.sleep(.fromSeconds(@min(interval, remaining)), .awake) catch return .{ .err = "cancelled" };
    };

    const token_url = endpoint(a, k.env, .codex, inf.token_path) catch return .{ .err = "out of memory" };
    const callback_url = endpoint(a, k.env, .codex, "/deviceauth/callback") catch return .{ .err = "out of memory" };
    const v = switch (tokenPost(k, a, token_url, &.{
        .{ "grant_type", "authorization_code" },
        .{ "code", auth.code },
        .{ "redirect_uri", callback_url },
        .{ "client_id", inf.client_id },
        .{ "code_verifier", auth.verifier },
    })) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    return store(k, a, .codex, v);
}

/// Standard RFC 8628 device authorization flow (Grok).
fn loginDeviceOAuth(k: *Kernel, a: Allocator, kind: Kind, w: *Io.Writer) Outcome(Login) {
    const inf = kind.info();
    if (inf.device_path.len == 0) return .{ .err = std.fmt.allocPrint(a, "{s} has no device login; run `oi login {s}` (it prints a URL you can open anywhere, but the redirect must reach this machine)", .{ inf.name, inf.id }) catch "no device login" };
    const url = endpoint(a, k.env, kind, inf.device_path) catch return .{ .err = "out of memory" };
    const start = switch (tokenPost(k, a, url, &.{ .{ "client_id", inf.client_id }, .{ "scope", inf.scope } })) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const device_code = json.str(start, "device_code");
    if (device_code.len == 0) return .{ .err = "the device authorization endpoint returned no device_code" };
    var interval: i64 = @max(json.intOr(start, "interval", 5), 1);
    const deadline = oauth.nowS(k.io) + @max(json.intOr(start, "expires_in", 900), 60);
    const verify = json.strOr(start, "verification_uri_complete", json.str(start, "verification_uri"));
    w.print("To sign in to {s}, open\n\n  {s}\n\nand enter the code {s}\n\nWaiting for the sign-in ...\n", .{ inf.name, verify, json.str(start, "user_code") }) catch {};
    w.flush() catch {};
    const token_url = endpoint(a, k.env, kind, inf.token_path) catch return .{ .err = "out of memory" };
    while (oauth.nowS(k.io) < deadline) {
        k.io.sleep(.fromSeconds(interval), .awake) catch return .{ .err = "cancelled" };
        const r = tokenPost(k, a, token_url, &.{
            .{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
            .{ "device_code", device_code },
            .{ "client_id", inf.client_id },
        });
        switch (r) {
            .ok => |v| return store(k, a, kind, v),
            .err => |e| {
                if (std.mem.find(u8, e, "authorization_pending") != null) continue;
                if (std.mem.find(u8, e, "slow_down") != null) {
                    interval += 5;
                    continue;
                }
                return .{ .err = e };
            },
        }
    }
    return .{ .err = "the device code expired before the sign-in finished" };
}

/// Forgets the login, revoking its refresh token (best effort). False when
/// there was none.
pub fn logout(k: *Kernel, a: Allocator, kind: Kind) bool {
    const l = load(a, k.io, kind) orelse return false;
    if (l.refresh_token.len > 0) if (endpoint(a, k.env, kind, kind.info().revoke_path)) |url| {
        _ = tokenPost(k, a, url, &.{
            .{ "token", l.refresh_token },
            .{ "token_type_hint", "refresh_token" },
            .{ "client_id", kind.info().client_id },
        });
    } else |_| {};
    _ = secrets.keychainDelete(a, k.io, kind.item());
    if (cachePath(a, k.env, kind)) |p| Io.Dir.cwd().deleteFile(k.io, p) catch {} else |_| {}
    k.creds.clearRetainingCapacity();
    return true;
}

// ---- model lists ------------------------------------------------------------------

pub fn cachePath(a: Allocator, env: *const std.process.Environ.Map, kind: Kind) Allocator.Error![]u8 {
    const name = try std.fmt.allocPrint(a, "{s}-catalog.json", .{kind.info().id});
    return util.join(a, &.{ try util.cacheHome(a, env), name });
}

/// The provider's base URL (config may move it).
fn baseUrl(k: *Kernel, kind: Kind) []const u8 {
    if (k.catalog.get(kind.info().id)) |p| if (p.base_url.len > 0) return p.base_url;
    return catalog.defaultBaseUrl(kind.info().id);
}

/// GETs `url` from the subscription backend with the login's credential.
fn backendGet(k: *Kernel, a: Allocator, kind: Kind, l: Login, url: []const u8) Outcome(json.Value) {
    var headers: std.ArrayList(mhttp.Header) = .empty;
    const auth = std.fmt.allocPrint(a, "Bearer {s}", .{l.access_token}) catch return .{ .err = "out of memory" };
    headers.append(a, .{ .name = "authorization", .value = auth }) catch return .{ .err = "out of memory" };
    switch (kind) {
        .codex => {
            if (l.account_id.len > 0) headers.append(a, .{ .name = "chatgpt-account-id", .value = l.account_id }) catch {};
            headers.append(a, .{ .name = "originator", .value = "oi" }) catch {};
        },
        .grok => headers.append(a, .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" }) catch {},
    }
    const r = mhttp.fetch(k, a, .{ .method = .GET, .url = url, .headers = headers.items, .timeout_ms = fetch_timeout_ms });
    if (!r.ok()) return .{ .err = r.describe(a) };
    const v = json.parseOrNull(a, r.body) orelse return .{ .err = "the response is not JSON" };
    return .{ .ok = v };
}

/// Fetches the plan's models into the cache file. Blocking. An error
/// message or null.
pub fn fetchModels(k: *Kernel, a: Allocator, kind: Kind, l: Login) ?[]const u8 {
    const base = baseUrl(k, kind);
    const url = switch (kind) {
        .codex => std.fmt.allocPrint(a, "{s}/models?client_version={s}", .{ base, codex_client_version }),
        .grok => std.fmt.allocPrint(a, "{s}/models", .{base}),
    } catch return "out of memory";
    const v = switch (backendGet(k, a, kind, l, url)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    const doc = modelsDoc(a, kind, v) catch return "out of memory";
    const p = cachePath(a, k.env, kind) catch return "out of memory";
    util.writeFile(k.io, p, doc orelse return "no models in the response") catch return "cannot write the model cache";
    return null;
}

fn hasModality(inputs: []const json.Value, prefix: []const u8) bool {
    for (inputs) |x| if (json.asStr(x)) |s| if (std.mem.startsWith(u8, s, prefix)) return true;
    return false;
}

fn hasPdf(inputs: []const json.Value) bool {
    for (inputs) |x| if (json.asStr(x)) |s| if (eql(u8, s, "pdf") or eql(u8, s, "application/pdf")) return true;
    return false;
}

/// A catalog document for the provider (see catalog.zig), from the
/// backend's model list; null when it lists none.
pub fn modelsDoc(a: Allocator, kind: Kind, v: json.Value) Allocator.Error!?[]const u8 {
    var models = json.emptyObject();
    switch (kind) {
        .codex => for (json.arr(v, "models")) |m| {
            const slug = json.str(m, "slug");
            if (slug.len == 0 or !eql(u8, json.strOr(m, "visibility", "list"), "list")) continue;
            var efforts = json.emptyArray(a);
            // levels oi has no name for (e.g. "ultra") are left out
            for (json.arr(m, "supported_reasoning_levels")) |lvl| for (config.effort_levels) |known| {
                if (eql(u8, json.str(lvl, "effort"), known)) try json.push(&efforts, .{ .string = known });
            };
            const inputs = json.arr(m, "input_modalities");
            const imgs = hasModality(inputs, "image");
            try json.put(a, &models, slug, try json.object(a, .{
                .name = json.strOr(m, "display_name", slug),
                .context = json.intOr(m, "context_window", 272000),
                .max_output = @as(i64, 128000),
                .efforts = efforts,
                .temperature = false,
                .images = imgs,
                .pdf = imgs or hasPdf(inputs),
            }));
        },
        .grok => for (json.arr(v, "data")) |m| {
            const id = json.str(m, "id");
            if (id.len == 0) continue;
            var ctx = json.int(m, "context_window");
            if (ctx == 0) ctx = json.int(m, "context_length");
            if (ctx == 0) ctx = json.int(m, "max_context_length");
            if (ctx == 0) ctx = 256000;
            var out = json.int(m, "max_output_tokens");
            if (out == 0) out = 64000;
            const inputs = json.arr(m, "input_modalities");
            try json.put(a, &models, id, try json.object(a, .{
                .name = json.strOr(m, "name", json.strOr(m, "display_name", id)),
                .context = ctx,
                .max_output = out,
                .reasoning = true,
                .images = hasModality(inputs, "image"),
                .pdf = hasPdf(inputs),
                .audio = hasModality(inputs, "audio"),
            }));
        },
    }
    if (models.object.count() == 0) return null;
    var doc = json.emptyObject();
    try json.put(a, &doc, kind.info().id, try json.object(a, .{ .models = models }));
    return try json.stringify(a, doc);
}

/// Merges the cached model lists over the built-in snapshot (kernel arena).
pub fn loadModels(cat: *catalog.Catalog, a: Allocator, io: Io, env: *const std.process.Environ.Map) void {
    // parsed into a scratch arena: the catalog copies what it keeps
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    for (all) |kind| {
        _ = scratch.reset(.retain_capacity);
        const sa = scratch.allocator();
        const p = cachePath(sa, env, kind) catch continue;
        const data = util.readFile(sa, io, p, 4 << 20) orelse continue;
        const v = json.parseOrNull(sa, data) orelse continue;
        const prov = cat.get(kind.info().id) orelse continue;
        // the plan's list replaces the snapshot
        prov.models.clearRetainingCapacity();
        cat.merge(a, v) catch {};
    }
}

/// Refetches the model list of every signed-in subscription (`oi models
/// --refresh`). Blocking.
pub fn refreshModels(k: *Kernel, a: Allocator) void {
    for (all) |kind| {
        const l = load(a, k.io, kind) orelse continue;
        const fresh = if (l.stale(oauth.nowS(k.io))) switch (refreshShared(k, a, kind, l.access_token)) {
            .ok => |x| x,
            .err => continue,
        } else l;
        _ = fetchModels(k, a, kind, fresh);
    }
    loadModels(&k.catalog, k.arena.allocator(), k.io, k.env);
}

// ---- usage ------------------------------------------------------------------------

/// Prints the plan's rate limits (`oi usage`). Blocking. An error or null.
pub fn usage(k: *Kernel, a: Allocator, kind: Kind, w: *Io.Writer, raw: bool) ?[]const u8 {
    var l = load(a, k.io, kind) orelse return notSignedIn(a, kind);
    if (l.stale(oauth.nowS(k.io))) l = switch (refreshShared(k, a, kind, l.access_token)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    switch (kind) {
        .grok => return "Grok does not report plan usage to oi yet; see grok.com",
        .codex => {
            const base = baseUrl(k, kind);
            // https://chatgpt.com/backend-api/codex -> https://chatgpt.com/backend-api/wham/usage
            const root = if (std.mem.endsWith(u8, base, "/codex")) base[0 .. base.len - "/codex".len] else base;
            const url = std.fmt.allocPrint(a, "{s}/wham/usage", .{root}) catch return "out of memory";
            const v = switch (backendGet(k, a, kind, l, url)) {
                .ok => |v| v,
                .err => |e| return e,
            };
            if (raw) {
                w.print("{f}\n", .{json.fmtValue(v)}) catch {};
                return null;
            }
            const plan = json.strOr(v, "plan_type", l.plan);
            w.print("ChatGPT {s} plan{s}{s}\n", .{ plan, if (l.email.len > 0) " · " else "", l.email }) catch {};
            const rl = json.get(v, "rate_limit") orelse .null;
            for ([_][2][]const u8{ .{ "primary_window", "short window" }, .{ "secondary_window", "weekly" } }) |win| {
                const x = json.get(rl, win[0]) orelse continue;
                if (x == .null) continue;
                var b1: [16]u8 = undefined;
                var b2: [16]u8 = undefined;
                const span = json.int(x, "limit_window_seconds");
                const label = if (span > 0) humanSpan(&b1, span) else win[1];
                const used: u64 = @intCast(std.math.clamp(json.int(x, "used_percent"), 0, 100));
                w.print("  {s: <8} {d: >3}% used · resets in {s}\n", .{ label, used, humanSpan(&b2, json.int(x, "reset_after_seconds")) }) catch {};
            }
            if (json.boolean(rl, "limit_reached")) w.writeAll("  the limit is reached\n") catch {};
            const credits = json.get(v, "credits") orelse .null;
            if (json.boolean(credits, "unlimited")) {
                w.writeAll("  credits  unlimited\n") catch {};
            } else if (json.str(credits, "balance").len > 0) {
                const bal = std.fmt.parseFloat(f64, json.str(credits, "balance")) catch 0;
                w.print("  credits  {d:.0}\n", .{bal}) catch {};
            }
            return null;
        },
    }
}

/// "5h", "7d", "1h52m", "40m", "30s".
fn humanSpan(buf: []u8, secs_in: i64) []const u8 {
    const s: u64 = @intCast(@max(secs_in, 0));
    const d = s / 86400;
    const h = s % 86400 / 3600;
    const m = s % 3600 / 60;
    return (if (d > 0 and h == 0)
        std.fmt.bufPrint(buf, "{d}d", .{d})
    else if (d > 0)
        std.fmt.bufPrint(buf, "{d}d{d}h", .{ d, h })
    else if (h > 0 and m == 0)
        std.fmt.bufPrint(buf, "{d}h", .{h})
    else if (h > 0)
        std.fmt.bufPrint(buf, "{d}h{d}m", .{ h, m })
    else if (m > 0)
        std.fmt.bufPrint(buf, "{d}m", .{m})
    else
        std.fmt.bufPrint(buf, "{d}s", .{s})) catch "?";
}

// ---- tests ------------------------------------------------------------------------

fn testJwt(a: Allocator, claims: []const u8) ![]const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const buf = try a.alloc(u8, enc.calcSize(claims.len));
    return std.fmt.allocPrint(a, "eyJhbGciOiJub25lIn0.{s}.sig", .{enc.encode(buf, claims)});
}

test "codex token response" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = try testJwt(a, "{\"exp\":5000,\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\",\"chatgpt_plan_type\":\"pro\"}}");
    const id = try testJwt(a, "{\"email\":\"me@example.com\"}");
    const body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-1\",\"id_token\":\"{s}\"}}", .{ at, id });
    var l: Login = .{};
    try std.testing.expect(applyTokens(a, .codex, &l, try json.parse(a, body), 1000) == null);
    try std.testing.expectEqualStrings("acct-1", l.account_id);
    try std.testing.expectEqualStrings("pro", l.plan);
    try std.testing.expectEqualStrings("me@example.com", l.email);
    try std.testing.expectEqual(@as(i64, 5000), l.expires_at);
    try std.testing.expect(!l.stale(4000));
    try std.testing.expect(l.stale(4900));
    // a refresh keeps the refresh token when none is returned
    const at2 = try testJwt(a, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}");
    try std.testing.expect(applyTokens(a, .codex, &l, try json.parse(a, try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"expires_in\":3600}}", .{at2})), 1000) == null);
    try std.testing.expectEqualStrings("rt-1", l.refresh_token);
    try std.testing.expectEqual(@as(i64, 4600), l.expires_at);
    const back = Login.parse(a, try l.toJson(a)).?;
    try std.testing.expectEqualStrings("acct-1", back.account_id);
    try std.testing.expectEqualStrings("pro", back.plan);
    // a token without a ChatGPT account is refused
    var none: Login = .{};
    try std.testing.expect(applyTokens(a, .codex, &none, try json.parse(a, "{\"access_token\":\"opaque\"}"), 0) != null);
}

test "model lists" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const codex = try json.parse(a,
        \\{"models":[{"slug":"gpt-x","display_name":"GPT-X","visibility":"list","context_window":500000,
        \\  "supported_reasoning_levels":[{"effort":"low"},{"effort":"xhigh"}],"input_modalities":["text","image"]},
        \\ {"slug":"hidden","visibility":"hide"}]}
    );
    var cat: catalog.Catalog = .{};
    cat.init(a);
    try cat.merge(a, try json.parse(a, (try modelsDoc(a, .codex, codex)).?));
    const m = cat.resolve("codex/gpt-x").?;
    try std.testing.expectEqual(catalog.WireApi.openai_responses, m.api);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", m.base_url);
    try std.testing.expectEqual(@as(u32, 500000), m.context_window);
    try std.testing.expect(m.images and m.reasoning);
    try std.testing.expectEqualStrings("xhigh", m.effort("max"));
    try std.testing.expect(cat.get("codex").?.models.get("hidden") == null);
    const grok = try json.parse(a, "{\"data\":[{\"id\":\"grok-y\",\"context_window\":2000000}]}");
    try cat.merge(a, try json.parse(a, (try modelsDoc(a, .grok, grok)).?));
    try std.testing.expectEqual(@as(u32, 2000000), cat.resolve("grok/grok-y").?.context_window);
    try std.testing.expect(try modelsDoc(a, .grok, try json.parse(a, "{\"data\":[]}")) == null);
}

test humanSpan {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("5h", humanSpan(&b, 18000));
    try std.testing.expectEqualStrings("7d", humanSpan(&b, 604800));
    try std.testing.expectEqualStrings("1h52m", humanSpan(&b, 6728));
    try std.testing.expectEqualStrings("3d4h", humanSpan(&b, 276269));
}

test "codex device usercode parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // OpenAI returns interval as a decimal string and omits expires_in.
    const ok_str = parseCodexUserCode(a, .{
        .status = 200,
        .body = "{\"device_auth_id\":\"da-1\",\"user_code\":\"ABCD-1234\",\"interval\":\"5\"}",
    });
    try std.testing.expectEqualStrings("da-1", ok_str.ok.device_auth_id);
    try std.testing.expectEqualStrings("ABCD-1234", ok_str.ok.user_code);
    try std.testing.expectEqual(@as(i64, 5), ok_str.ok.interval);
    try std.testing.expectEqual(@as(i64, 900), ok_str.ok.expires_in);

    // Supports `usercode` alias, integer interval, and clamps minimums.
    const ok_alias = parseCodexUserCode(a, .{
        .status = 200,
        .body = "{\"device_auth_id\":\"da-2\",\"usercode\":\"WXYZ-9999\",\"interval\":0,\"expires_in\":10}",
    });
    try std.testing.expectEqualStrings("WXYZ-9999", ok_alias.ok.user_code);
    try std.testing.expectEqual(@as(i64, 1), ok_alias.ok.interval);
    try std.testing.expectEqual(@as(i64, 60), ok_alias.ok.expires_in);

    // Missing interval falls back to 5s.
    const ok_default = parseCodexUserCode(a, .{
        .status = 200,
        .body = "{\"device_auth_id\":\"da-3\",\"user_code\":\"CODE-1\"}",
    });
    try std.testing.expectEqual(@as(i64, 5), ok_default.ok.interval);

    // 404 reports disabled device code login clearly.
    const disabled = parseCodexUserCode(a, .{ .status = 404, .body = "{\"detail\":\"not found\"}" });
    try std.testing.expect(std.mem.find(u8, disabled.err, "not enabled") != null);

    // Other non-2xx extracts structured message.
    const bad = parseCodexUserCode(a, .{ .status = 403, .body = "{\"error\":{\"message\":\"workspace disabled\"}}" });
    try std.testing.expect(std.mem.find(u8, bad.err, "workspace disabled") != null);

    // Missing required fields.
    const incomplete = parseCodexUserCode(a, .{ .status = 200, .body = "{\"device_auth_id\":\"da-1\"}" });
    try std.testing.expect(std.mem.find(u8, incomplete.err, "device_auth_id") != null);

    // Network error.
    const net = parseCodexUserCode(a, .{ .net_err = "timed out after 30s" });
    try std.testing.expect(std.mem.find(u8, net.err, "timed out after 30s") != null);
}

test "codex device poll classification" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 200 with authorization_code + code_verifier succeeds.
    const ok = parseCodexPoll(a, .{
        .status = 200,
        .body = "{\"authorization_code\":\"ac-1\",\"code_challenge\":\"ch-1\",\"code_verifier\":\"cv-1\"}",
    });
    try std.testing.expectEqualStrings("ac-1", ok.ok.code);
    try std.testing.expectEqualStrings("cv-1", ok.ok.verifier);

    // 200 missing code_verifier fails.
    const bad_ok = parseCodexPoll(a, .{ .status = 200, .body = "{\"authorization_code\":\"ac-1\"}" });
    try std.testing.expect(bad_ok == .err);

    // 403 and 404 mean authorization pending.
    try std.testing.expect(parseCodexPoll(a, .{
        .status = 403,
        .body = "{\"error\":{\"code\":\"deviceauth_authorization_unknown\",\"message\":\"pending\"}}",
    }) == .pending);
    try std.testing.expect(parseCodexPoll(a, .{ .status = 404, .body = "" }) == .pending);
    try std.testing.expect(parseCodexPoll(a, .{ .status = 400, .body = "{\"error\":\"authorization_pending\"}" }) == .pending);

    // 429 or slow_down asks caller to back off.
    try std.testing.expect(parseCodexPoll(a, .{ .status = 429, .body = "" }) == .slow_down);
    try std.testing.expect(parseCodexPoll(a, .{ .status = 400, .body = "{\"error\":\"slow_down\"}" }) == .slow_down);

    // expired_token and access_denied terminate cleanly.
    const expired = parseCodexPoll(a, .{ .status = 400, .body = "{\"error\":\"expired_token\"}" });
    try std.testing.expect(std.mem.find(u8, expired.err, "expired") != null);

    const denied = parseCodexPoll(a, .{ .status = 403, .body = "{\"error\":\"access_denied\",\"error_description\":\"user cancelled\"}" });
    try std.testing.expect(std.mem.find(u8, denied.err, "denied") != null);
    try std.testing.expect(std.mem.find(u8, denied.err, "user cancelled") != null);

    // Unexpected 500 surfaces an error.
    const fail = parseCodexPoll(a, .{ .status = 500, .body = "internal error" });
    try std.testing.expect(std.mem.find(u8, fail.err, "HTTP 500") != null);

    // Network error surfaces cleanly.
    const net = parseCodexPoll(a, .{ .net_err = "cancelled" });
    try std.testing.expect(std.mem.find(u8, net.err, "cancelled") != null);
}
