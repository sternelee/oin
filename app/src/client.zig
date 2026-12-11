//! The app's link to `oi serve`: a request worker and the live event stream.
//! Both run off the UI thread and hand the view small messages to drain.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const nanoui = @import("nanoui");
const sse = @import("sse.zig");
const jsonx = @import("jsonx.zig");
const Allocator = std.mem.Allocator;

pub const SessionRequest = struct {
    id: []const u8,
    /// The app's prompt generation when this load was asked for. A reply
    /// that arrives after a newer prompt is stale and must not replace the
    /// optimistic conversation.
    epoch: u64 = 0,
};

pub const ImagePayload = struct {
    media_type: []const u8,
    data: []const u8,
};

pub const PromptRequest = struct {
    sid: []const u8,
    text: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    fast: bool = false,
    images: []const ImagePayload = &.{},
};

pub const Request = union(enum) {
    health,
    sessions,
    projects,
    add_project: []const u8,
    remove_project: []const u8,
    models,
    commands,
    permissions,
    session: SessionRequest,
    create: []const u8,
    prompt: PromptRequest,
    rewind: struct { sid: []const u8, event_id: []const u8, files: bool },
    checkpoint: []const u8,
    swarm: struct { sid: []const u8, task: []const u8 },
    swarms: SessionRequest,
    swarms_all,
    swarm_stop: struct { sid: []const u8, id: []const u8, all: bool },
    cancel: []const u8,
    answer: struct { id: []const u8, decision: []const u8 },
};

pub const Kind = enum {
    health,
    sessions,
    projects,
    add_project,
    remove_project,
    session,
    create,
    prompt,
    rewind,
    checkpoint,
    swarm,
    swarms,
    swarms_all,
    swarm_stop,
    cancel,
    models,
    commands,
    permissions,
    answer,
    event,
    sse_open,
    sse_error,
    failure,
};

pub const Message = struct {
    kind: Kind,
    status: u16 = 0,
    body: []u8 = &.{},
    /// The SSE event name, for `.event`.
    tag: []u8 = &.{},
    /// For `.session`: the epoch the request was sent with.
    epoch: u64 = 0,
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    base_url: []const u8,
    token: []const u8,
    window: ?*nanoui.Window = null,
    mu: Io.Mutex = .init,
    pending: std.ArrayList(Request) = .empty,
    messages: std.ArrayList(Message) = .empty,
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn create(gpa: Allocator, io: Io, base_url: []const u8, token: []const u8) !*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .base_url = try gpa.dupe(u8, base_url),
            .token = try gpa.dupe(u8, token),
        };
        return self;
    }

    pub fn attach(self: *Client, window: ?*nanoui.Window) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.window = window;
    }

    pub fn start(self: *Client) !void {
        const worker = try std.Thread.spawn(.{}, workerMain, .{self});
        worker.detach();
        const stream = try std.Thread.spawn(.{}, streamMain, .{self});
        stream.detach();
    }

    pub fn stop(self: *Client) void {
        self.stopping.store(true, .release);
        self.mu.lockUncancelable(self.io);
        self.window = null;
        self.mu.unlock(self.io);
    }

    /// Frees queued work and the client. Call only once its worker threads
    /// are stopped (or were never started, as in tests).
    pub fn deinit(self: *Client) void {
        for (self.pending.items) |r| self.freeRequest(r);
        self.pending.deinit(self.gpa);
        for (self.messages.items) |m| self.freeMessage(m);
        self.messages.deinit(self.gpa);
        self.gpa.free(self.base_url);
        self.gpa.free(self.token);
        self.gpa.destroy(self);
    }

    /// Queues a request; its strings are copied and freed by the worker.
    pub fn send(self: *Client, req: Request) void {
        const owned = self.ownRequest(req) catch return;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.pending.append(self.gpa, owned) catch self.freeRequest(owned);
    }

    /// Swaps the arrived messages into `out` (which must be empty). The
    /// caller frees each with `freeMessage`.
    pub fn drain(self: *Client, out: *std.ArrayList(Message)) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        std.mem.swap(std.ArrayList(Message), out, &self.messages);
    }

    pub fn freeMessage(self: *Client, msg: Message) void {
        if (msg.body.len > 0) self.gpa.free(msg.body);
        if (msg.tag.len > 0) self.gpa.free(msg.tag);
    }

    fn ownRequest(self: *Client, req: Request) !Request {
        return switch (req) {
            .health, .sessions, .projects, .models, .commands, .permissions => req,
            .add_project => |p| .{ .add_project = try self.gpa.dupe(u8, p) },
            .remove_project => |p| .{ .remove_project = try self.gpa.dupe(u8, p) },
            .session => |s| .{ .session = .{ .id = try self.gpa.dupe(u8, s.id), .epoch = s.epoch } },
            .create => |cwd| .{ .create = try self.gpa.dupe(u8, cwd) },
            .cancel => |id| .{ .cancel = try self.gpa.dupe(u8, id) },
            .rewind => |r| .{ .rewind = .{
                .sid = try self.gpa.dupe(u8, r.sid),
                .event_id = try self.gpa.dupe(u8, r.event_id),
                .files = r.files,
            } },
            .checkpoint => |id| .{ .checkpoint = try self.gpa.dupe(u8, id) },
            .prompt => |p| blk: {
                const imgs = try self.gpa.alloc(ImagePayload, p.images.len);
                var n: usize = 0;
                var sid: []u8 = &.{};
                var text: []u8 = &.{};
                var model: []u8 = &.{};
                var effort: []u8 = &.{};
                errdefer {
                    for (imgs[0..n]) |im| {
                        self.gpa.free(im.media_type);
                        self.gpa.free(im.data);
                    }
                    self.gpa.free(imgs);
                    if (sid.len > 0) self.gpa.free(sid);
                    if (text.len > 0) self.gpa.free(text);
                    if (model.len > 0) self.gpa.free(model);
                    if (effort.len > 0) self.gpa.free(effort);
                }
                for (p.images) |im| {
                    imgs[n] = .{
                        .media_type = try self.gpa.dupe(u8, im.media_type),
                        .data = try self.gpa.dupe(u8, im.data),
                    };
                    n += 1;
                }
                sid = try self.gpa.dupe(u8, p.sid);
                text = try self.gpa.dupe(u8, p.text);
                model = try self.gpa.dupe(u8, p.model);
                effort = try self.gpa.dupe(u8, p.effort);
                break :blk .{ .prompt = .{
                    .sid = sid,
                    .text = text,
                    .model = model,
                    .effort = effort,
                    .fast = p.fast,
                    .images = imgs,
                } };
            },
            .swarm => |s| .{ .swarm = .{
                .sid = try self.gpa.dupe(u8, s.sid),
                .task = try self.gpa.dupe(u8, s.task),
            } },
            .swarms => |s| .{ .swarms = .{ .id = try self.gpa.dupe(u8, s.id), .epoch = s.epoch } },
            .swarms_all => .swarms_all,
            .swarm_stop => |s| .{ .swarm_stop = .{
                .sid = try self.gpa.dupe(u8, s.sid),
                .id = try self.gpa.dupe(u8, s.id),
                .all = s.all,
            } },
            .answer => |a| .{ .answer = .{
                .id = try self.gpa.dupe(u8, a.id),
                .decision = try self.gpa.dupe(u8, a.decision),
            } },
        };
    }

    fn freeRequest(self: *Client, req: Request) void {
        switch (req) {
            .health, .sessions, .projects, .models, .commands, .permissions => {},
            .add_project => |p| self.gpa.free(p),
            .remove_project => |p| self.gpa.free(p),
            .session => |s| self.gpa.free(s.id),
            .create => |cwd| self.gpa.free(cwd),
            .cancel => |id| self.gpa.free(id),
            .rewind => |r| {
                self.gpa.free(r.sid);
                self.gpa.free(r.event_id);
            },
            .checkpoint => |id| self.gpa.free(id),
            .prompt => |p| {
                self.gpa.free(p.sid);
                self.gpa.free(p.text);
                self.gpa.free(p.model);
                self.gpa.free(p.effort);
                for (p.images) |im| {
                    self.gpa.free(im.media_type);
                    self.gpa.free(im.data);
                }
                self.gpa.free(p.images);
            },
            .swarm => |s| {
                self.gpa.free(s.sid);
                self.gpa.free(s.task);
            },
            .swarms => |s| self.gpa.free(s.id),
            .swarms_all => {},
            .swarm_stop => |s| {
                self.gpa.free(s.sid);
                self.gpa.free(s.id);
            },
            .answer => |a| {
                self.gpa.free(a.id);
                self.gpa.free(a.decision);
            },
        }
    }

    fn push(self: *Client, msg: Message) void {
        self.mu.lockUncancelable(self.io);
        self.messages.append(self.gpa, msg) catch {
            self.mu.unlock(self.io);
            if (msg.body.len > 0) self.gpa.free(msg.body);
            if (msg.tag.len > 0) self.gpa.free(msg.tag);
            return;
        };
        const window = self.window;
        self.mu.unlock(self.io);
        // The window is read under the same lock as `attach`/`stop`, so a
        // reply arriving during shutdown cannot redraw a destroyed window.
        if (window) |w| w.redrawFromAnyThread();
    }

    fn pushText(self: *Client, kind: Kind, status: u16, body: []const u8) void {
        self.pushTextAt(kind, status, body, 0);
    }

    fn pushTextAt(self: *Client, kind: Kind, status: u16, body: []const u8, epoch: u64) void {
        self.push(.{
            .kind = kind,
            .status = status,
            .body = self.gpa.dupe(u8, body) catch "",
            .epoch = epoch,
        });
    }

    fn pushError(self: *Client, message: []const u8) void {
        self.pushText(.failure, 0, message);
    }
};

fn authValue(a: Allocator, token: []const u8) []const u8 {
    if (token.len == 0) return "";
    return std.fmt.allocPrint(a, "Bearer {s}", .{token}) catch "";
}

const Fetched = struct {
    status: u16 = 0,
    body: []u8 = &.{},
};

fn fetchJson(client: *Client, method: http.Method, path: []const u8, payload: []const u8) !Fetched {
    var arena: std.heap.ArenaAllocator = .init(client.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try std.fmt.allocPrint(a, "{s}{s}", .{ client.base_url, path });
    const auth = authValue(a, client.token);
    const extra: []const http.Header = &.{.{ .name = "accept", .value = "application/json" }};
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    var hc: http.Client = .{ .allocator = a, .io = client.io };
    defer hc.deinit();
    const res = hc.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = if (method == .POST or method == .DELETE) payload else null,
        .keep_alive = false,
        .headers = .{
            .authorization = if (auth.len > 0) .{ .override = auth } else .default,
            .content_type = if (method == .POST or method == .DELETE) .{ .override = "application/json" } else .default,
        },
        .extra_headers = extra,
        .response_writer = &body.writer,
    }) catch |e| {
        return .{ .status = 0, .body = try client.gpa.dupe(u8, @errorName(e)) };
    };
    return .{ .status = @backingInt(res.status), .body = try client.gpa.dupe(u8, body.written()) };
}

fn postBody(a: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

fn workerMain(self: *Client) void {
    while (!self.stopping.load(.acquire)) {
        var req: ?Request = null;
        self.mu.lockUncancelable(self.io);
        if (self.pending.items.len > 0) req = self.pending.orderedRemove(0);
        self.mu.unlock(self.io);
        if (req) |r| {
            handle(self, r);
            self.freeRequest(r);
        } else {
            Io.sleep(self.io, Io.Duration.fromMilliseconds(40), .awake) catch return;
        }
    }
}

fn handle(self: *Client, req: Request) void {
    switch (req) {
        .health => {
            const res = fetchJson(self, .GET, "/health", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.health, res.status, res.body);
        },
        .sessions => {
            const res = fetchJson(self, .GET, "/session?limit=1000", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.sessions, res.status, res.body);
        },
        .projects => {
            const res = fetchJson(self, .GET, "/project", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.projects, res.status, res.body);
        },
        .add_project => |path| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const payload = postBody(arena.allocator(), .{ .path = path }) catch return;
            const res = fetchJson(self, .POST, "/project", payload) catch |e| {
                self.pushText(.add_project, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.add_project, res.status, res.body);
        },
        .remove_project => |path| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const payload = postBody(arena.allocator(), .{ .path = path }) catch return;
            const res = fetchJson(self, .DELETE, "/project", payload) catch |e| {
                self.pushText(.remove_project, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.remove_project, res.status, res.body);
        },
        .models => {
            const res = fetchJson(self, .GET, "/models", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.models, res.status, res.body);
        },
        .commands => {
            const res = fetchJson(self, .GET, "/commands", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.commands, res.status, res.body);
        },
        .permissions => {
            const res = fetchJson(self, .GET, "/permission", "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.permissions, res.status, res.body);
        },
        .session => |s| {
            const path = std.fmt.allocPrint(self.gpa, "/session/{s}", .{s.id}) catch return;
            defer self.gpa.free(path);
            const res = fetchJson(self, .GET, path, "") catch |e| {
                self.pushTextAt(.session, 0, @errorName(e), s.epoch);
                return;
            };
            defer self.gpa.free(res.body);
            self.pushTextAt(.session, res.status, res.body, s.epoch);
        },
        .create => |cwd| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const payload = if (cwd.len > 0)
                postBody(a, .{ .cwd = cwd }) catch return
            else
                postBody(a, .{}) catch return;
            const res = fetchJson(self, .POST, "/session", payload) catch |e| {
                self.pushText(.create, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.create, res.status, res.body);
        },
        .prompt => |p| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const Body = struct {
                text: []const u8,
                model: ?[]const u8 = null,
                effort: ?[]const u8 = null,
                fast: ?bool = null,
                images: []const ImagePayload = &.{},
            };
            const payload = postBody(a, Body{
                .text = p.text,
                .model = if (p.model.len > 0) p.model else null,
                .effort = if (p.effort.len > 0) p.effort else null,
                .fast = if (p.fast) true else null,
                .images = p.images,
            }) catch return;
            const path = std.fmt.allocPrint(a, "/session/{s}/prompt", .{p.sid}) catch return;
            const res = fetchJson(self, .POST, path, payload) catch |e| {
                self.pushText(.prompt, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.prompt, res.status, res.body);
        },
        .rewind => |r| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const payload = postBody(a, .{ .event_id = r.event_id, .files = r.files }) catch return;
            const path = std.fmt.allocPrint(a, "/session/{s}/rewind", .{r.sid}) catch return;
            const res = fetchJson(self, .POST, path, payload) catch |e| {
                self.pushText(.rewind, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.rewind, res.status, res.body);
        },
        .checkpoint => |id| {
            const path = std.fmt.allocPrint(self.gpa, "/session/{s}/checkpoint", .{id}) catch return;
            defer self.gpa.free(path);
            const res = fetchJson(self, .GET, path, "") catch |e| {
                self.pushText(.checkpoint, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.checkpoint, res.status, res.body);
        },
        .swarm => |p| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const Body = struct { task: []const u8 };
            const payload = postBody(a, Body{ .task = p.task }) catch return;
            const path = std.fmt.allocPrint(a, "/session/{s}/swarm", .{p.sid}) catch return;
            const res = fetchJson(self, .POST, path, payload) catch |e| {
                self.pushTextAt(.swarm, 0, @errorName(e), 0);
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.swarm, res.status, res.body);
        },
        .swarms => |s| {
            const path = std.fmt.allocPrint(self.gpa, "/session/{s}/swarms", .{s.id}) catch return;
            defer self.gpa.free(path);
            const res = fetchJson(self, .GET, path, "") catch |e| {
                self.pushTextAt(.swarms, 0, @errorName(e), s.epoch);
                return;
            };
            defer self.gpa.free(res.body);
            self.pushTextAt(.swarms, res.status, res.body, s.epoch);
        },
        .swarms_all => {
            const res = fetchJson(self, .GET, "/swarms", "") catch |e| {
                self.pushText(.swarms_all, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.swarms_all, res.status, res.body);
        },
        .swarm_stop => |s| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const Body = struct { id: ?[]const u8 = null, all: ?bool = null };
            const payload = postBody(a, Body{
                .id = if (s.all or s.id.len == 0) null else s.id,
                .all = if (s.all) true else null,
            }) catch return;
            const path = std.fmt.allocPrint(a, "/session/{s}/swarm/stop", .{s.sid}) catch return;
            const res = fetchJson(self, .POST, path, payload) catch |e| {
                self.pushText(.swarm_stop, 0, @errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.swarm_stop, res.status, res.body);
        },
        .cancel => |id| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const path = std.fmt.allocPrint(a, "/session/{s}/cancel", .{id}) catch return;
            const res = fetchJson(self, .POST, path, "") catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.cancel, res.status, res.body);
        },
        .answer => |ans| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const payload = postBody(a, .{ .decision = ans.decision }) catch return;
            const path = std.fmt.allocPrint(a, "/permission/{s}", .{ans.id}) catch return;
            const res = fetchJson(self, .POST, path, payload) catch |e| {
                self.pushError(@errorName(e));
                return;
            };
            defer self.gpa.free(res.body);
            self.pushText(.answer, res.status, res.body);
        },
    }
}

fn onSse(ctx: *Client, event: []const u8, data: []const u8) void {
    ctx.push(.{
        .kind = .event,
        .body = ctx.gpa.dupe(u8, data) catch return,
        .tag = ctx.gpa.dupe(u8, event) catch return,
    });
}

fn openStream(self: *Client) !void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const uri = try std.Uri.parse(try std.fmt.allocPrint(a, "{s}/events", .{self.base_url}));
    const auth = authValue(a, self.token);
    var hc: http.Client = .{ .allocator = a, .io = self.io };
    defer hc.deinit();
    var req = try hc.request(.GET, uri, .{
        .keep_alive = false,
        .headers = .{ .authorization = if (auth.len > 0) .{ .override = auth } else .default },
        .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
    });
    defer req.deinit();
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    if (response.head.status != .ok) return error.BadStatus;
    if (req.connection) |conn| conn.closing = true;
    self.pushText(.sse_open, 200, "");
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &.{});
    var parser: sse.Parser = .init(self.gpa, .init(self, onSse));
    defer parser.deinit();
    while (!self.stopping.load(.acquire)) {
        if (reader.bufferedLen() == 0) {
            reader.fillMore() catch |e| switch (e) {
                error.EndOfStream => {
                    // A final event may lack its blank-line terminator.
                    parser.finish() catch {};
                    break;
                },
                else => return e,
            };
        }
        try parser.feed(reader.buffered());
        reader.tossBuffered();
    }
}

fn streamMain(self: *Client) void {
    while (!self.stopping.load(.acquire)) {
        openStream(self) catch |e| {
            self.pushText(.sse_error, 0, @errorName(e));
            Io.sleep(self.io, Io.Duration.fromMilliseconds(900), .awake) catch return;
            continue;
        };
        if (!self.stopping.load(.acquire)) {
            self.pushText(.sse_error, 0, "stream ended");
            Io.sleep(self.io, Io.Duration.fromMilliseconds(500), .awake) catch return;
        }
    }
}

test "client request ownership" {
    var client = try Client.create(std.testing.allocator, undefined, "http://127.0.0.1:1", "");
    defer {
        client.gpa.free(client.base_url);
        client.gpa.free(client.token);
        client.gpa.destroy(client);
    }
    const req = try client.ownRequest(.{ .prompt = .{ .sid = "s1", .text = "hi", .model = "m" } });
    try std.testing.expectEqualStrings("hi", req.prompt.text);
    client.freeRequest(req);
}
