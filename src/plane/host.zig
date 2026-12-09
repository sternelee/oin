//! Asynchronous host services for plugins beyond tool calls: `oi.fetch`
//! (HTTP to the hosts the user granted the plugin) and `oi.llm.complete`
//! (one model call with the user's credentials). Both start on the main
//! thread from a host function and report through a continuation that
//! settles the plugin's promise; the request lives in the promise's arena
//! until then.
//!
//! A plugin's credentials (`plugins.<name>.secrets`) never enter its
//! isolate: `oi.secret(name)` is a placeholder that the fetch worker
//! replaces with the value as it sends the request, and the value is
//! redacted from the response before the plugin sees it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;
const json = @import("../json.zig");
const util = @import("../util.zig");
const web = @import("../web.zig");
const llm = @import("../llm.zig");
const title = @import("../title.zig");
const config = @import("../config.zig");
const catalog = @import("../catalog.zig");
const Kernel = @import("../Kernel.zig");
const Scope = @import("../Scope.zig");
const Turn = @import("../Turn.zig");
const secrets = @import("../secrets.zig");
const mcp_http = @import("mcp_http.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

/// The largest response body `oi.fetch` returns.
pub const max_fetch_body = 8 << 20;
pub const default_fetch_ms = 30_000;
pub const max_fetch_ms = 120_000;
/// `oi.llm.complete` output budget when the request names none.
pub const default_llm_tokens = 4096;
pub const default_reasoning_llm_tokens = 16_384;

// ---- oi.fetch ------------------------------------------------------------------------

/// Why plugin `plugin` may not fetch `url` (in `a`), or null when it may:
/// network access is on and a `plugins.<name>.net` entry from the user's
/// own config covers the URL's host.
pub fn fetchDenied(k: *const Kernel, a: Allocator, plugin: []const u8, url: []const u8) ?[]const u8 {
    if (!k.cfg.network) return "network access is off (config: network)";
    const host = web.hostOf(a, url) orelse return "oi.fetch takes an http(s) URL";
    if (config.pluginSettings(&k.cfg, plugin)) |ps| {
        for (ps.net.items) |pattern| if (web.hostMatches(pattern, host)) return null;
    }
    return std.fmt.allocPrint(a, "plugin {s} may not fetch {s}: add it to plugins.{s}.net in your config.json", .{ plugin, host, plugin }) catch "host not allowed";
}

/// The placeholder `oi.secret(name)` returns.
pub const secret_open = "{{secret:";
pub const secret_close = "}}";

/// Secret values are redacted only from this length on: shorter ones
/// would mangle ordinary text.
const min_redact = 6;

const FetchJob = struct {
    k: *Kernel,
    req: mcp_http.Request,
    plugin: []const u8,
    /// The plugin's secret refs (config strings: process lifetime).
    refs: []const config.SecretRef,
    /// The values the request carried, for redaction (filled by the job).
    used: *Used,
};

/// Credentials one request carried: gpa-owned copies, handed from the
/// worker to the main thread through the job's completion.
const Used = struct {
    list: std.ArrayList(secrets.Secret) = .empty,
};

/// Runs on the main thread after the job: tracks the credentials the
/// request carried, so they are redacted from tool output too.
const FetchDone = struct {
    used: Used = .{},
    cont: Cont,

    fn done(fd: *FetchDone, k: *Kernel, r: Result) void {
        for (fd.used.list.items) |x| {
            k.secrets.add(k.arena.allocator(), k.io, x.name, x.value);
            k.gpa.free(x.name);
            k.gpa.free(x.value);
        }
        fd.used.list.deinit(k.gpa);
        // settling the promise frees the arena `fd` lives in
        fd.cont.run(k, r);
    }
};

/// Starts `oi.fetch` for a request {url, method, headers, body, timeout_ms}
/// that `fetchDenied` allowed. Strings in `v` and `a` must stay valid until
/// `cont` runs. Returns an error message when the request is malformed
/// (nothing started); otherwise `cont` receives
/// {url, status, ok, headers, body, encoding?}.
pub fn startFetch(k: *Kernel, a: Allocator, plugin: []const u8, v: json.Value, cont: Cont) ?[]const u8 {
    const url = json.str(v, "url");
    const method_name = json.strOr(v, "method", "GET");
    const method = std.meta.stringToEnum(http.Method, method_name) orelse
        return std.fmt.allocPrint(a, "unsupported method \"{s}\"", .{method_name}) catch "unsupported method";
    if (method == .CONNECT or method == .TRACE) return "unsupported method";
    const body: ?[]const u8 = if (json.get(v, "body")) |b| json.asStr(b) else null;
    if (body != null and !method.requestHasBody()) return std.fmt.allocPrint(a, "a {s} request cannot have a body", .{method_name}) catch "this method cannot have a body";

    var req: mcp_http.Request = .{
        .method = method,
        .url = url,
        .body = body,
        .content_type = "text/plain; charset=utf-8",
        .accept = "*/*",
        .timeout_ms = std.math.clamp(json.intOr(v, "timeout_ms", default_fetch_ms), 1000, max_fetch_ms),
        .max_body = max_fetch_body,
        .keep_headers = true,
    };
    var headers: std.ArrayList(mcp_http.Header) = .empty;
    if (json.get(v, "headers")) |hv| if (hv == .object) {
        var it = hv.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const value = json.asStr(e.value_ptr.*) orelse continue;
            if (std.mem.findAny(u8, name, "\r\n:") != null or std.mem.findAny(u8, value, "\r\n") != null) return "header names and values cannot contain line breaks";
            if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                req.content_type = value;
            } else if (std.ascii.eqlIgnoreCase(name, "accept")) {
                req.accept = value;
            } else if (std.ascii.eqlIgnoreCase(name, "host") or std.ascii.eqlIgnoreCase(name, "content-length") or std.ascii.eqlIgnoreCase(name, "transfer-encoding") or std.ascii.eqlIgnoreCase(name, "connection")) {
                continue;
            } else headers.append(a, .{ .name = name, .value = value }) catch return "out of memory";
        }
    };
    req.headers = headers.items;
    const refs: []const config.SecretRef = if (config.pluginSettings(&k.cfg, plugin)) |ps| ps.secrets.items else &.{};
    const fd = a.create(FetchDone) catch return "out of memory";
    fd.* = .{ .cont = cont };
    k.spawn(.init(fd, FetchDone.done), runFetch, FetchJob{ .k = k, .req = req, .plugin = plugin, .refs = refs, .used = &fd.used });
    return null;
}

fn runFetch(a: Allocator, job_in: FetchJob) Result {
    var job = job_in;
    var why: []const u8 = "";
    var vals: Values = .{};
    fillRequest(a, &job, &vals, &why) catch return .failure(if (why.len > 0) why else "out of memory");
    // hand the values to the main thread for tool-output redaction
    for (vals.list.items) |x| {
        const n = job.k.gpa.dupe(u8, x.name) catch continue;
        const val = job.k.gpa.dupe(u8, x.value) catch {
            job.k.gpa.free(n);
            continue;
        };
        job.used.list.append(job.k.gpa, .{ .name = n, .value = val }) catch {
            job.k.gpa.free(n);
            job.k.gpa.free(val);
        };
    }
    // the reply names the URL as the plugin wrote it (placeholders, not values)
    return response(a, job_in.req.url, &vals, mcp_http.fetch(job.k, a, job.req));
}

/// The secret values a request carries (in the job's arena).
const Values = struct {
    list: std.ArrayList(secrets.Secret) = .empty,

    /// `text` with every value replaced by [REDACTED:<name>].
    fn redact(vs: *const Values, a: Allocator, text: []const u8) []const u8 {
        var out = text;
        for (vs.list.items) |x| {
            if (x.value.len < min_redact or std.mem.find(u8, out, x.value) == null) continue;
            const marker = std.fmt.allocPrint(a, "[REDACTED:{s}]", .{x.name}) catch continue;
            out = std.mem.replaceOwned(u8, a, out, x.value, marker) catch out;
        }
        return out;
    }
};

/// Replaces the secret placeholders in the URL, header values and body.
/// The URL's host must stay the same.
fn fillRequest(a: Allocator, job: *FetchJob, vals: *Values, why: *[]const u8) error{ OutOfMemory, Invalid }!void {
    const before = web.hostOf(a, job.req.url) orelse "";
    job.req.url = try fill(a, job, vals, job.req.url, why);
    if (!std.mem.eql(u8, before, web.hostOf(a, job.req.url) orelse "")) {
        why.* = "a secret cannot change the URL's host";
        return error.Invalid;
    }
    if (job.req.body) |b| job.req.body = try fill(a, job, vals, b, why);
    const hs = try a.dupe(mcp_http.Header, job.req.headers);
    for (hs) |*h| {
        h.value = try fill(a, job, vals, h.value, why);
        if (std.mem.findAny(u8, h.value, "\r\n") != null) {
            why.* = "a secret value contains a line break";
            return error.Invalid;
        }
    }
    job.req.headers = hs;
}

fn fill(a: Allocator, job: *const FetchJob, vals: *Values, s: []const u8, why: *[]const u8) error{ OutOfMemory, Invalid }![]const u8 {
    if (std.mem.find(u8, s, secret_open) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var rest = s;
    while (std.mem.find(u8, rest, secret_open)) |i| {
        try out.appendSlice(a, rest[0..i]);
        const after = rest[i + secret_open.len ..];
        const end = std.mem.find(u8, after, secret_close) orelse {
            why.* = "unterminated {{secret:...}} placeholder";
            return error.Invalid;
        };
        try out.appendSlice(a, try resolve(a, job, vals, after[0..end], why));
        rest = after[end + secret_close.len ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// One secret's value with its prefix; the bare value goes to `vals`.
fn resolve(a: Allocator, job: *const FetchJob, vals: *Values, name: []const u8, why: *[]const u8) error{ OutOfMemory, Invalid }![]const u8 {
    const ref = for (job.refs) |r| {
        if (std.mem.eql(u8, r.name, name)) break r;
    } else {
        why.* = try std.fmt.allocPrint(a, "plugin {s} has no secret \"{s}\" (set plugins.{s}.secrets.{s} in your config.json)", .{ job.plugin, name, job.plugin, name });
        return error.Invalid;
    };
    const label = try std.fmt.allocPrint(a, "{s}.{s}", .{ job.plugin, name });
    const value = for (vals.list.items) |x| {
        if (std.mem.eql(u8, x.name, label)) break x.value;
    } else blk: {
        const v = if (ref.env.len > 0) util.getenv(job.k.env, ref.env) else (secrets.keychainGet(a, job.k.io, ref.keychain) orelse "");
        if (v.len == 0) {
            why.* = if (ref.env.len > 0)
                try std.fmt.allocPrint(a, "secret {s}: environment variable {s} is not set", .{ name, ref.env })
            else
                try std.fmt.allocPrint(a, "secret {s}: keychain item \"{s}\" not found (oi secret set {s})", .{ name, ref.keychain, ref.keychain });
            return error.Invalid;
        }
        try vals.list.append(a, .{ .name = label, .value = v });
        break :blk v;
    };
    return std.mem.concat(a, u8, &.{ ref.prefix, value });
}

/// The reply as the plugin sees it, with the request's secret values
/// redacted from every part.
fn response(a: Allocator, url: []const u8, vals: *const Values, r: mcp_http.Reply) Result {
    if (r.net_err.len > 0) return .failure(vals.redact(a, r.net_err));
    var b: std.ArrayList(u8) = .empty;
    b.print(a, "{{\"url\":{f},\"status\":{d},\"ok\":{},\"headers\":{{", .{ json.fmtString(url), r.status, r.status >= 200 and r.status < 300 }) catch return .failure("out of memory");
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (r.headers) |h| {
        const lower = std.ascii.allocLowerString(a, h.name) catch continue;
        // a repeated header (set-cookie) keeps its first value
        const gop = seen.getOrPut(a, lower) catch continue;
        if (gop.found_existing) continue;
        b.print(a, "{s}{f}:{f}", .{ if (seen.count() > 1) "," else "", json.fmtString(lower), json.fmtString(vals.redact(a, h.value)) }) catch {};
    }
    b.appendSlice(a, "}") catch {};
    const body = vals.redact(a, r.body);
    if (std.unicode.utf8ValidateSlice(body)) {
        b.print(a, ",\"body\":{f}}}", .{json.fmtString(body)}) catch return .failure("out of memory");
    } else {
        const enc = std.base64.standard.Encoder;
        const out = a.alloc(u8, enc.calcSize(body.len)) catch return .failure("out of memory");
        b.print(a, ",\"body\":{f},\"encoding\":\"base64\"}}", .{json.fmtString(enc.encode(out, body))}) catch return .failure("out of memory");
    }
    return .success(b.items);
}

// ---- oi.llm.complete -------------------------------------------------------------------

/// The mock-script profile plugin model calls answer to (tests).
pub const mock_agent = "plugin";

/// One plugin model call. Lives in the promise's arena, which outlives the
/// model stream; `cancel` stops the stream when the plugin is unloaded.
pub const LlmCall = struct {
    k: *Kernel,
    /// The running agent of the session the call is made for (retained):
    /// its turn is charged for the call, and cancelling it cancels the call.
    scope: ?*Scope,
    cancel: Scope.Cancel,
    res: llm.Result = .{},
    cont: Cont,

    fn done(c: *LlmCall, k: *Kernel, _: Result) void {
        const cont = c.cont;
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const r = c.res;
        if (c.scope) |s| {
            // the session's running turn pays (and its budget applies)
            if (s.turn) |t| @as(*Turn, @ptrCast(@alignCast(t))).addChildUsage(.{
                .tokens_in = r.tokens_in,
                .tokens_out = r.tokens_out,
                .cache_read = r.cache_read,
                .cost_usd = r.cost_usd,
            });
            s.release();
        }
        if (r.err.len > 0) return cont.run(k, .failure(a.dupe(u8, r.err) catch "model call failed"));
        var text: std.ArrayList(u8) = .empty;
        for (r.contentItems()) |blk| {
            if (std.mem.eql(u8, json.str(blk, "type"), "text")) text.appendSlice(a, json.str(blk, "text")) catch {};
        }
        const out = std.fmt.allocPrint(a, "{{\"text\":{f},\"stop_reason\":{f},\"model\":{f},\"usage\":{{\"tokens_in\":{d},\"tokens_out\":{d},\"cache_read\":{d},\"cost_usd\":{d}}}}}", .{
            json.fmtString(text.items), json.fmtString(r.stop_reason), json.fmtString(r.model), r.tokens_in, r.tokens_out, r.cache_read, r.cost_usd,
        }) catch return cont.run(k, .failure("out of memory"));
        // settling the promise frees the arena this call lives in
        cont.run(k, .success(out));
    }
};

/// Starts `oi.llm.complete` for a request {prompt | messages, system,
/// model, max_tokens, effort, session_id}. Everything is allocated in `a`,
/// which must stay valid until `cont` runs. Returns an error message when
/// the request is malformed (nothing started); otherwise `cont` receives
/// {text, stop_reason, model, usage}. `cancel_out` receives the call's
/// cancellation token.
pub fn startLlm(k: *Kernel, a: Allocator, v: json.Value, cont: Cont, cancel_out: **Scope.Cancel) ?[]const u8 {
    const sid = json.str(v, "session_id");
    const scope = k.scopeOf(sid);
    const base_model = if (scope) |s| s.model else k.model;
    const ref = json.str(v, "model");
    const model: catalog.Model = if (ref.len == 0)
        base_model
    else if (std.mem.eql(u8, ref, "small"))
        title.defaultModel(&k.catalog, base_model)
    else
        k.catalog.resolve(ref) orelse return std.fmt.allocPrint(a, "unknown model \"{s}\"", .{ref}) catch "unknown model";

    var msgs = json.emptyArray(a);
    const prompt = json.str(v, "prompt");
    if (prompt.len > 0) {
        var content = json.emptyArray(a);
        json.push(&content, llm.textBlock(a, prompt) catch return "out of memory") catch return "out of memory";
        json.push(&msgs, json.object(a, .{ .role = "user", .content = content }) catch return "out of memory") catch return "out of memory";
    } else for (json.arr(v, "messages")) |m| {
        const role = json.str(m, "role");
        if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) return "each message needs role \"user\" or \"assistant\"";
        const content: json.Value = if (json.get(m, "content")) |c| switch (c) {
            .string => |s| blk: {
                var arr = json.emptyArray(a);
                json.push(&arr, llm.textBlock(a, s) catch return "out of memory") catch return "out of memory";
                break :blk arr;
            },
            .array => c,
            else => return "message content must be a string or a list of content blocks",
        } else return "each message needs content";
        json.push(&msgs, json.object(a, .{ .role = role, .content = content }) catch return "out of memory") catch return "out of memory";
    }
    if (json.items(msgs).len == 0) return "prompt or messages is required";

    const c = a.create(LlmCall) catch return "out of memory";
    c.* = .{
        .k = k,
        .scope = scope,
        // a cancelled session cancels the calls made for it
        .cancel = .{ .parent = if (scope) |s| &s.cancel else &k.cancel },
        .cont = cont,
    };
    const default_max: i64 = if (model.reasoning) default_reasoning_llm_tokens else default_llm_tokens;
    const max = json.intOr(v, "max_tokens", default_max);
    const explicit_effort = json.str(v, "effort");
    const effort: []const u8 = if (explicit_effort.len > 0)
        explicit_effort
    else if (model.reasoning)
        (if (max <= default_llm_tokens) "low" else "medium")
    else
        "";
    const req: llm.Request = .{
        .purpose = .plugin,
        .system = json.str(v, "system"),
        .messages = msgs,
        .tools = json.emptyArray(a),
        .max_tokens = @intCast(std.math.clamp(max, 1, 1 << 20)),
        .model = model,
        .effort = effort,
        .agent = mock_agent,
        .session_id = if (scope) |s| s.sid else "",
        .cancel = &c.cancel,
    };
    // the stream reads the parent token until the call settles
    if (scope) |s| s.retain();
    cancel_out.* = &c.cancel;
    llm.start(k, a, req, .{}, &c.res, .init(c, LlmCall.done));
    return null;
}

test "secret placeholders are filled for the request and redacted from the reply" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("GH_TOKEN", "ghp_value_1234567");
    var k: Kernel = undefined;
    k.env = &env;
    const refs = [_]config.SecretRef{.{ .name = "token", .env = "GH_TOKEN", .prefix = "Bearer " }};
    var used: Used = .{};
    const headers = [_]mcp_http.Header{.{ .name = "authorization", .value = "{{secret:token}}" }};
    var job: FetchJob = .{ .k = &k, .plugin = "gh", .refs = &refs, .used = &used, .req = .{
        .url = "https://api.github.com/x?key={{secret:token}}",
        .body = "t={{secret:token}}&u=1",
        .headers = &headers,
    } };
    var vals: Values = .{};
    var why: []const u8 = "";
    try fillRequest(a, &job, &vals, &why);
    try std.testing.expectEqualStrings("Bearer ghp_value_1234567", job.req.headers[0].value);
    try std.testing.expectEqualStrings("https://api.github.com/x?key=Bearer ghp_value_1234567", job.req.url);
    try std.testing.expectEqualStrings("t=Bearer ghp_value_1234567&u=1", job.req.body.?);
    // resolved once per request
    try std.testing.expectEqual(@as(usize, 1), vals.list.items.len);

    const reply = response(a, "https://api.github.com/x?key={{secret:token}}", &vals, .{
        .status = 200,
        .headers = &.{.{ .name = "X-Echo", .value = "ghp_value_1234567" }},
        .body = "you sent ghp_value_1234567",
    });
    try std.testing.expect(std.mem.find(u8, reply.text, "ghp_value") == null);
    try std.testing.expect(std.mem.find(u8, reply.text, "you sent [REDACTED:gh.token]") != null);
    try std.testing.expect(std.mem.find(u8, reply.text, "key={{secret:token}}") != null);

    const cases = [_]struct { url: []const u8, want: []const u8 }{
        .{ .url = "https://{{secret:token}}.evil.example/", .want = "cannot change the URL's host" },
        .{ .url = "https://api.github.com/{{secret:nope}}", .want = "plugin gh has no secret \"nope\"" },
        .{ .url = "https://api.github.com/{{secret:token", .want = "unterminated" },
    };
    for (cases) |c| {
        job.req = .{ .url = c.url };
        try std.testing.expectError(error.Invalid, fillRequest(a, &job, &vals, &why));
        try std.testing.expect(std.mem.find(u8, why, c.want) != null);
    }
    _ = env.swapRemove("GH_TOKEN");
    job.req = .{ .url = "https://api.github.com/{{secret:token}}" };
    vals = .{};
    try std.testing.expectError(error.Invalid, fillRequest(a, &job, &vals, &why));
    try std.testing.expectEqualStrings("secret token: environment variable GH_TOKEN is not set", why);
}

test fetchDenied {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k: Kernel = undefined;
    k.cfg = .{ .cwd = "/w", .data_dir = "/d", .db_path = ":memory:" };
    var diag: config.Diagnostic = .{};
    try config.applyJson(&k.cfg, a, try json.parse(a, "{\"plugins\":{\"gh\":{\"net\":[\"github.com\"]}}}"), &diag);
    try std.testing.expect(fetchDenied(&k, a, "gh", "https://api.github.com/repos") == null);
    try std.testing.expect(fetchDenied(&k, a, "gh", "https://example.com/") != null);
    try std.testing.expect(fetchDenied(&k, a, "other", "https://github.com/") != null);
    try std.testing.expect(fetchDenied(&k, a, "gh", "file:///etc/passwd") != null);
    k.cfg.network = false;
    try std.testing.expect(fetchDenied(&k, a, "gh", "https://github.com/") != null);
}
