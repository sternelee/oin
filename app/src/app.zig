//! The app's state: sessions, the conversation on screen, and what the
//! HTTP client's messages do to them. The view is in view.zig.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const client_mod = @import("client.zig");
const jsonx = @import("jsonx.zig");
const theme = @import("theme.zig");

pub const SessionInfo = struct {
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    events: i64 = 0,
    running: bool = false,
};

pub const ModelInfo = struct {
    id: []const u8,
    name: []const u8,
    provider: []const u8,
    connected: bool = false,
};

pub const CommandInfo = struct {
    name: []const u8,
    description: []const u8,
};

pub const Permission = struct {
    id: []const u8,
    session_id: []const u8,
    root_id: []const u8,
    agent: []const u8,
    tool: []const u8,
    summary: []const u8,
    command: []const u8,
    diff: []const u8,
    rules: []const []const u8 = &.{},
};

pub const Connection = enum { connecting, live, offline };

pub const NoteTone = enum { info, failure, success };

pub const User = struct {
    text: []const u8,
    steer: bool = false,
};

/// A prompt typed while a turn was running. It goes out once the session
/// is free, as the terminal UI's queued follow-ups do.
pub const QueuedPrompt = struct {
    text: []const u8,
    model: []const u8,
};

pub const Assistant = struct {
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    /// The live turn still appends to this answer.
    open: bool = false,
    /// Whether the thinking block is expanded. Collapsed by default, with
    /// its latest line as a preview.
    thinking_open: bool = false,
};

pub const Tool = struct {
    id: []const u8,
    name: []const u8,
    preview: []const u8,
    output: std.ArrayList(u8) = .empty,
    activity: []const u8 = "",
    done: bool = false,
    is_error: bool = false,
    expanded: bool = false,
};

pub const Note = struct {
    text: []const u8,
    tone: NoteTone = .info,
};

pub const Turn = struct {
    stop: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    cost: f64 = 0,
};

pub const Item = union(enum) {
    user: User,
    assistant: Assistant,
    tool: Tool,
    note: Note,
    turn: Turn,
};

pub const Current = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    cwd: []const u8 = "",
    items: std.ArrayList(Item) = .empty,
    running: bool = false,
    loading: bool = false,
    loaded: bool = false,
};

pub const App = struct {
    gpa: Allocator,
    io: Io,
    client: ?*client_mod.Client = null,
    window: ?*nanoui.Window = null,
    look: theme.Look,
    project_dir: []const u8,
    version: []const u8 = "",
    demo: bool = false,
    connection: Connection = .connecting,
    creating: bool = false,
    /// The cwd the in-flight POST /session was asked for. The reply only
    /// carries the id, and `current` is reset before it lands.
    creating_cwd: []const u8 = "",
    pending_text: []const u8 = "",
    error_text: []const u8 = "",
    sessions: []SessionInfo = &.{},
    models: []ModelInfo = &.{},
    commands: []CommandInfo = &.{},
    default_model: []const u8 = "",
    permissions: []Permission = &.{},
    current: Current = .{},
    chosen_model: []const u8 = "",
    composer: ui.TextBuffer = .{},
    search: ui.TextBuffer = .{},
    model_search: ui.TextBuffer = .{},
    queued: std.ArrayList(QueuedPrompt) = .empty,
    /// The prompt whose POST is waiting for an answer. A 409 means the
    /// server was still busy, so it goes back to the front of the queue
    /// instead of disappearing.
    in_flight: ?QueuedPrompt = null,
    /// Bumped for every prompt the app sends. Session loads remember it so
    /// an answer that raced with a newer prompt cannot replace the local
    /// conversation.
    prompt_epoch: u64 = 0,
    /// Session loads whose answer has not arrived yet. A sessions refresh
    /// only flushes the queue when no history load is about to land.
    pending_session_loads: usize = 0,
    composer_focused: bool = false,
    composer_x: f32 = 0,
    composer_y: f32 = 0,
    slash_index: usize = 0,
    slash_dismissed: bool = false,
    slash_text_len: usize = 0,
    show_models: bool = false,
    show_sidebar: bool = true,
    sidebar_w: f32 = 268,
    seq: u64 = 0,
    fallback_assistant: Assistant = .{},

    app_arena: std.heap.ArenaAllocator,
    sessions_arena: std.heap.ArenaAllocator,
    models_arena: std.heap.ArenaAllocator,
    commands_arena: std.heap.ArenaAllocator,
    session_arena: std.heap.ArenaAllocator,
    perm_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, io: Io, project_dir: []const u8, version: []const u8, demo: bool) !*App {
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .look = theme.of(nanoui.isDark()),
            .project_dir = try gpa.dupe(u8, project_dir),
            .version = "",
            .demo = demo,
            .app_arena = .init(gpa),
            .sessions_arena = .init(gpa),
            .models_arena = .init(gpa),
            .commands_arena = .init(gpa),
            .session_arena = .init(gpa),
            .perm_arena = .init(gpa),
        };
        self.version = try self.appA().dupe(u8, version);
        if (demo) {
            self.connection = .live;
            try self.seedDemo();
        }
        return self;
    }

    pub fn deinit(self: *App) void {
        self.composer.deinit();
        self.search.deinit();
        self.model_search.deinit();
        self.queued.deinit(self.gpa);
        self.app_arena.deinit();
        self.sessions_arena.deinit();
        self.models_arena.deinit();
        self.commands_arena.deinit();
        self.session_arena.deinit();
        self.perm_arena.deinit();
        self.gpa.free(self.project_dir);
        self.gpa.destroy(self);
    }

    pub fn attach(self: *App, client: ?*client_mod.Client, window: ?*nanoui.Window) void {
        self.client = client;
        self.window = window;
        if (client) |c| c.attach(window);
    }

    fn appA(self: *App) Allocator {
        return self.app_arena.allocator();
    }
    fn sessionA(self: *App) Allocator {
        return self.session_arena.allocator();
    }

    fn resetSessions(self: *App) void {
        self.sessions_arena.deinit();
        self.sessions_arena = .init(self.gpa);
        self.sessions = &.{};
    }
    fn resetModels(self: *App) void {
        self.models_arena.deinit();
        self.models_arena = .init(self.gpa);
        self.models = &.{};
    }
    fn resetCommands(self: *App) void {
        self.commands_arena.deinit();
        self.commands_arena = .init(self.gpa);
        self.commands = &.{};
    }
    fn resetPermissions(self: *App) void {
        self.perm_arena.deinit();
        self.perm_arena = .init(self.gpa);
        self.permissions = &.{};
    }
    fn resetSession(self: *App) void {
        self.session_arena.deinit();
        self.session_arena = .init(self.gpa);
        self.current = .{};
    }

    pub fn start(self: *App) void {
        self.refresh();
        self.client.?.send(.health);
    }

    pub fn refresh(self: *App) void {
        const c = self.client orelse return;
        c.send(.sessions);
        c.send(.models);
        c.send(.commands);
        c.send(.permissions);
    }

    pub fn newChat(self: *App) void {
        if (self.demo) {
            self.seedDemo() catch {};
            return;
        }
        const c = self.client orelse return;
        if (self.creating) return;
        self.creating = true;
        self.creating_cwd = self.dupApp(self.projectCwd());
        self.clearError();
        self.clearQueue();
        c.send(.{ .create = self.projectCwd() });
    }

    fn projectCwd(self: *App) []const u8 {
        if (self.current.cwd.len > 0) return self.current.cwd;
        return self.project_dir;
    }

    pub fn selectSession(self: *App, id: []const u8) void {
        if (self.demo) return;
        if (self.client == null) return;
        if (self.current.id.len > 0 and std.mem.eql(u8, self.current.id, id) and self.current.loaded) return;
        var title: []const u8 = "";
        var cwd: []const u8 = self.project_dir;
        for (self.sessions) |s| {
            if (std.mem.eql(u8, s.id, id)) {
                title = s.title;
                cwd = s.cwd;
                break;
            }
        }
        self.clearQueue();
        self.resetSession();
        self.current.id = self.dupSession(id);
        self.current.title = self.dupSession(title);
        self.current.cwd = self.dupSession(cwd);
        self.current.loading = true;
        self.current.loaded = false;
        self.chosen_model = "";
        self.setWindowTitle();
        self.requestSession(id);
    }

    pub fn submit(self: *App) void {
        const raw = std.mem.trim(u8, self.composer.text(), " \t\r\n");
        if (raw.len == 0) return;
        if (self.demo) {
            self.setError("This is the demo view; run oi-app without --demo to talk to oi.");
            return;
        }
        if (self.current.loading) return;
        // A prompt POST is still waiting for its answer. Do not replace its
        // in-flight text with a second one; leave this draft in the box.
        if (self.in_flight != null) return;
        // While POST /session is in flight the old conversation is still in
        // `current`; hold the prompt so it goes to the new session instead
        // of the one being replaced.
        if (self.creating or self.current.id.len == 0) {
            // The session may still be starting. Keep the prompt and send it
            // when POST /session answers instead of dropping it.
            self.pending_text = self.dupApp(raw);
            self.composer.clear();
            if (!self.creating) self.newChat();
            return;
        }
        if (self.current.running or self.queued.items.len > 0) {
            // A turn is running (or an earlier prompt is waiting for a
            // retry): queue this prompt and keep the order.
            if (self.queued.items.len >= 20) {
                self.setError("The queue is full; wait for the running turn to finish.");
                return;
            }
            self.queued.append(self.gpa, .{ .text = self.dupApp(raw), .model = self.dupApp(self.modelForCurrent()) }) catch {
                self.setError("The prompt could not be queued.");
                return;
            };
            self.composer.clear();
            self.clearError();
            return;
        }
        self.sendPrompt(raw);
        self.composer.clear();
    }

    /// Sends the oldest queued prompt once the session is free. Called after
    /// the session list refresh that follows a turn's end.
    fn flushQueue(self: *App) void {
        if (self.queued.items.len == 0) return;
        if (self.creating or self.current.loading or self.current.running) return;
        if (self.in_flight != null) return;
        if (self.current.id.len == 0 or !self.current.loaded) return;
        const next = self.queued.orderedRemove(0);
        // The model was chosen when the prompt was typed.
        if (next.model.len > 0) self.chosen_model = self.dupSession(next.model);
        self.sendPrompt(next.text);
    }

    fn clearQueue(self: *App) void {
        self.queued.clearRetainingCapacity();
        // A pending prompt belongs to the session it was sent to; its
        // answer is no longer relevant once the app moves elsewhere.
        self.in_flight = null;
    }

    fn requestSession(self: *App, id: []const u8) void {
        const c = self.client orelse return;
        self.pending_session_loads += 1;
        c.send(.{ .session = .{ .id = id, .epoch = self.prompt_epoch } });
    }

    fn sendPrompt(self: *App, text: []const u8) void {
        const c = self.client orelse return;
        if (self.current.id.len == 0 or self.in_flight != null) return;
        const sid = self.dupSession(self.current.id);
        const copy = self.dupSession(text);
        self.current.items.append(self.sessionA(), .{ .user = .{ .text = copy, .steer = false } }) catch {};
        self.current.running = true;
        self.current.loaded = true;
        const model = self.modelForCurrent();
        self.prompt_epoch +%= 1;
        self.clearError();
        // Keep the sent prompt in the session arena so a 409 can put the
        // exact text and model back at the front of the queue.
        self.in_flight = .{ .text = copy, .model = self.dupSession(model) };
        c.send(.{ .prompt = .{ .sid = sid, .text = copy, .model = model } });
        self.pending_text = "";
    }

    pub fn stop(self: *App) void {
        if (self.current.id.len == 0 or !self.current.running) return;
        if (self.client) |c| c.send(.{ .cancel = self.current.id });
    }

    pub fn answer(self: *App, decision: []const u8) void {
        if (self.demo or self.permissions.len == 0) return;
        const p = self.permissions[0];
        if (self.client) |c| c.send(.{ .answer = .{ .id = p.id, .decision = decision } });
        if (self.permissions.len > 1) {
            self.permissions = self.permissions[1..];
        } else {
            self.permissions = &.{};
        }
    }

    pub fn chooseModel(self: *App, id: []const u8) void {
        self.chosen_model = self.dupSession(id);
        self.show_models = false;
        self.model_search.clear();
        self.composer.focus();
    }

    pub fn modelForCurrent(self: *const App) []const u8 {
        if (self.chosen_model.len > 0) return self.chosen_model;
        if (self.default_model.len > 0) return self.default_model;
        if (self.models.len > 0) return self.models[0].id;
        return "";
    }

    pub fn modelLabel(self: *const App) []const u8 {
        const id = self.modelForCurrent();
        if (id.len == 0) return "model";
        for (self.models) |m| {
            if (std.mem.eql(u8, m.id, id) and m.name.len > 0) return m.name;
        }
        if (std.mem.lastIndexOfScalar(u8, id, '/')) |i| return id[i + 1 ..];
        return id;
    }

    pub fn currentTitle(self: *const App) []const u8 {
        if (self.current.title.len > 0) return self.current.title;
        if (self.current.id.len > 0) return "New conversation";
        return "oi";
    }

    pub fn setWindowTitle(self: *App) void {
        if (self.window) |w| {
            if (self.current.id.len == 0) {
                w.setTitle("oi");
                return;
            }
            var buf: [256]u8 = undefined;
            const title = std.fmt.bufPrint(&buf, "{s} — oi", .{self.currentTitle()}) catch "oi";
            w.setTitle(title);
        }
    }

    pub fn clearError(self: *App) void {
        self.error_text = "";
    }

    pub fn setError(self: *App, text: []const u8) void {
        self.error_text = self.dupApp(text);
        self.seq +%= 1;
    }

    pub fn queuedCount(self: *const App) usize {
        return self.queued.items.len;
    }

    pub fn toggleModels(self: *App) void {
        self.show_models = !self.show_models;
        if (self.show_models) {
            self.model_search.clear();
            self.model_search.focus();
        } else {
            self.composer.focus();
        }
    }

    pub fn modelMatches(self: *const App, m: ModelInfo) bool {
        const query = std.mem.trim(u8, self.model_search.text(), " \t\r\n");
        if (query.len == 0) return true;
        return containsIgnoreCase(m.name, query) or containsIgnoreCase(m.id, query) or containsIgnoreCase(m.provider, query);
    }

    pub fn modelCount(self: *const App) usize {
        var n: usize = 0;
        for (self.models) |m| if (self.modelMatches(m)) {
            n += 1;
        };
        return n;
    }

    /// The composer is showing the slash-command menu for the word after `/`.
    pub fn slashOpen(self: *App) bool {
        const raw = self.composer.text();
        if (raw.len != self.slash_text_len) {
            self.slash_text_len = raw.len;
            self.slash_index = 0;
            self.slash_dismissed = false;
        }
        if (self.slash_dismissed) return false;
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0 or text[0] != '/') return false;
        return std.mem.indexOfAny(u8, text[1..], " \t\r\n") == null;
    }

    pub fn slashQuery(self: *App) []const u8 {
        if (!self.slashOpen()) return "";
        const text = std.mem.trim(u8, self.composer.text(), " \t\r\n");
        return text[1..];
    }

    pub fn dismissSlash(self: *App) void {
        self.slash_dismissed = true;
    }

    pub fn slashCount(self: *App) usize {
        const query = self.slashQuery();
        var n: usize = 0;
        for (self.commands) |cmd| if (commandMatches(cmd.name, query)) {
            n += 1;
        };
        return n;
    }

    pub fn slashNameAt(self: *App, index: usize) ?[]const u8 {
        const query = self.slashQuery();
        var n: usize = 0;
        for (self.commands) |cmd| {
            if (!commandMatches(cmd.name, query)) continue;
            if (n == index) return cmd.name;
            n += 1;
        }
        return null;
    }

    pub fn slashMove(self: *App, delta: isize) void {
        const n = self.slashCount();
        if (n == 0) return;
        const cur: isize = @intCast(@min(self.slash_index, n - 1));
        const next = @mod(cur + delta, @as(isize, @intCast(n)));
        self.slash_index = @intCast(next);
    }

    pub fn chooseSlash(self: *App) void {
        const name = self.slashNameAt(@min(self.slash_index, self.slashCount() -| 1)) orelse return;
        self.chooseCommand(name);
    }

    pub fn chooseCommand(self: *App, name: []const u8) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "/{s} ", .{name}) catch return;
        self.composer.set(text);
        self.composer.focus();
        self.composer_focused = true;
        self.slash_dismissed = true;
        self.slash_text_len = text.len;
        self.slash_index = 0;
    }

    fn dupApp(self: *App, s: []const u8) []const u8 {
        return self.appA().dupe(u8, s) catch "";
    }
    fn dupSession(self: *App, s: []const u8) []const u8 {
        return self.sessionA().dupe(u8, s) catch "";
    }

    /// Drains the client's messages. Called once at the top of every view.
    pub fn drain(self: *App) void {
        const c = self.client orelse return;
        var msgs: std.ArrayList(client_mod.Message) = .empty;
        c.drain(&msgs);
        for (msgs.items) |msg| {
            self.onMessage(msg, c);
            c.freeMessage(msg);
        }
        msgs.deinit(c.gpa);
    }

    fn onMessage(self: *App, msg: client_mod.Message, c: *client_mod.Client) void {
        switch (msg.kind) {
            .failure => {
                self.setError(msg.body);
                self.creating = false;
                if (self.current.running) self.current.running = false;
            },
            .health => self.onHealth(msg),
            .sessions => self.onSessions(msg),
            .models => self.onModels(msg),
            .commands => self.onCommands(msg),
            .permissions => self.onPermissions(msg),
            .session => self.onSession(msg),
            .create => self.onCreate(msg),
            .prompt => self.onPrompt(msg),
            .cancel => self.onCancel(msg),
            .answer => if (msg.status >= 400) {
                self.setStatusError(msg, "The approval could not be recorded");
                // The card was removed optimistically; ask for the server's
                // open approvals again so it can be answered once more.
                c.send(.permissions);
            },
            .sse_open => self.onSseOpen(),
            .sse_error => {
                self.connection = .offline;
                // A reconnect is automatic; only a first, hard failure is a toast.
                if (self.current.id.len == 0 and !self.creating) self.setError("Cannot reach oi serve. Is it running?");
            },
            .event => self.onEvent(msg.tag, msg.body),
        }
    }

    fn onHealth(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) {
            self.connection = .offline;
            self.setError("Cannot reach oi serve. Start one with `oi serve`, or pass --server.");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch return;
        defer parsed.deinit();
        const v = parsed.value;
        self.version = self.dupApp(jsonx.str(v, "version"));
        if (self.connection == .connecting) self.connection = .live;
    }

    fn onSseOpen(self: *App) void {
        self.connection = .live;
        self.clearError();
        if (self.client) |c| {
            c.send(.sessions);
            c.send(.models);
            c.send(.commands);
            c.send(.permissions);
        }
        if (self.current.id.len > 0 and self.current.loaded) {
            self.requestSession(self.current.id);
        }
    }

    fn onSessions(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) {
            self.setStatusError(msg, "Could not load sessions");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch {
            self.setError("oi sent a session list the app could not read.");
            return;
        };
        defer parsed.deinit();
        self.resetSessions();
        const list = jsonx.array(parsed.value, "sessions");
        const a = self.sessions_arena.allocator();
        var out: std.ArrayList(SessionInfo) = .empty;
        for (list) |v| {
            out.append(a, .{
                .id = dup(a, jsonx.str(v, "id")),
                .title = dup(a, jsonx.str(v, "title")),
                .cwd = dup(a, jsonx.str(v, "cwd")),
                .events = jsonx.int(v, "events"),
                .running = jsonx.boolean(v, "running"),
            }) catch break;
        }
        self.sessions = out.items;
        if (self.current.id.len == 0 and !self.creating) {
            if (self.sessions.len > 0) {
                self.selectSession(self.sessions[0].id);
            } else if (!self.demo) {
                self.newChat();
            }
        }
        // The refresh after turn_end races with the history load it also
        // starts: let that load refresh first, then send a queued prompt.
        if (self.pending_session_loads == 0) self.flushQueue();
    }

    fn onModels(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) return;
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch return;
        defer parsed.deinit();
        self.resetModels();
        const list = jsonx.array(parsed.value, "models");
        const a = self.models_arena.allocator();
        var out: std.ArrayList(ModelInfo) = .empty;
        for (list) |v| {
            out.append(a, .{
                .id = dup(a, jsonx.str(v, "id")),
                .name = dup(a, jsonx.str(v, "name")),
                .provider = dup(a, jsonx.str(v, "provider_name")),
                .connected = jsonx.boolean(v, "connected"),
            }) catch break;
        }
        self.models = out.items;
        self.default_model = dup(a, jsonx.str(parsed.value, "current"));
        if (self.chosen_model.len == 0 and self.current.id.len == 0) self.chosen_model = self.dupApp(self.default_model);
    }

    fn onCommands(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) return;
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch return;
        defer parsed.deinit();
        self.resetCommands();
        const list = jsonx.array(parsed.value, "commands");
        const a = self.commands_arena.allocator();
        var out: std.ArrayList(CommandInfo) = .empty;
        for (list) |v| {
            out.append(a, .{
                .name = dup(a, jsonx.str(v, "name")),
                .description = dup(a, jsonx.str(v, "description")),
            }) catch break;
        }
        self.commands = out.items;
    }

    fn onPermissions(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) return;
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch return;
        defer parsed.deinit();
        self.resetPermissions();
        const list = jsonx.array(parsed.value, "permissions");
        const a = self.perm_arena.allocator();
        var out: std.ArrayList(Permission) = .empty;
        for (list) |v| {
            if (parsePermission(a, v)) |p| out.append(a, p) catch break;
        }
        self.permissions = out.items;
    }

    fn onCreate(self: *App, msg: client_mod.Message) void {
        self.creating = false;
        defer self.creating_cwd = "";
        if (msg.status < 200 or msg.status >= 300) {
            self.restorePendingText();
            self.setStatusError(msg, "Could not create a session");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch {
            self.restorePendingText();
            self.setError("oi created a session but the app could not read its id.");
            return;
        };
        defer parsed.deinit();
        const id = jsonx.str(parsed.value, "id");
        if (id.len == 0) {
            self.restorePendingText();
            self.setError("oi created a session without an id.");
            return;
        }
        self.clearQueue();
        self.resetSession();
        self.current.id = self.dupSession(id);
        self.current.title = "";
        self.current.cwd = self.dupSession(self.creating_cwd);
        self.current.loaded = true;
        self.current.loading = false;
        self.chosen_model = "";
        self.setWindowTitle();
        self.composer.focus();
        if (self.client) |c| c.send(.sessions);
        if (self.pending_text.len > 0) {
            const text = self.pending_text;
            self.pending_text = "";
            self.sendPrompt(text);
        }
    }

    fn restorePendingText(self: *App) void {
        if (self.pending_text.len == 0) return;
        self.composer.set(self.pending_text);
        self.pending_text = "";
        self.composer.focus();
    }

    fn onSession(self: *App, msg: client_mod.Message) void {
        if (self.pending_session_loads > 0) self.pending_session_loads -= 1;
        // A history reply may be what frees the session after a turn; the
        // queue waits for it so a prompt is never sent into a stale view.
        defer self.flushQueue();
        const stale = msg.epoch != self.prompt_epoch or self.in_flight != null;
        if (msg.status != 200) {
            if (stale) return;
            self.current.loading = false;
            self.setStatusError(msg, "Could not load that session");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch {
            if (stale) return;
            self.current.loading = false;
            self.setError("oi sent a session the app could not read.");
            return;
        };
        defer parsed.deinit();
        const v = parsed.value;
        const id = jsonx.str(v, "id");
        // A session load that was overtaken by a new selection (or by a
        // new chat) must not replace what is on screen.
        if (self.current.id.len == 0 or !std.mem.eql(u8, self.current.id, id)) return;
        // Same for a prompt sent while this history was in flight: the
        // local user message is newer than the reply.
        if (msg.epoch != self.prompt_epoch or self.in_flight != null) return;
        self.resetSession();
        self.current.id = self.dupSession(id);
        self.current.title = self.dupSession(jsonx.str(v, "title"));
        self.current.cwd = self.dupSession(jsonx.str(v, "cwd"));
        self.current.running = jsonx.boolean(v, "running");
        self.current.loading = false;
        self.current.loaded = true;
        self.buildHistory(v);
        // Only adopt the history model for a session the user has not
        // picked a model in yet. A turn_end reload must not undo a model
        // chosen while the turn was running.
        if (self.chosen_model.len == 0) self.chosen_model = self.dupSession(historyModel(v));
        self.setWindowTitle();
    }

    fn onPrompt(self: *App, msg: client_mod.Message) void {
        const sent = self.in_flight orelse return;
        self.in_flight = null;
        if (msg.status >= 200 and msg.status < 300) return;
        // 409: the server was still busy. 0: the request never left the
        // app. Both are safe to retry, so keep the prompt at the front of
        // the queue instead of losing it.
        if ((msg.status == 409 or msg.status == 0) and self.queued.items.len < 20) {
            self.queued.insert(self.gpa, 0, .{
                .text = self.dupApp(sent.text),
                .model = self.dupApp(sent.model),
            }) catch {};
            self.dropOptimisticUser(sent.text);
            if (msg.status == 409) {
                // A turn is running elsewhere; its turn_end will retry.
                self.current.running = true;
                self.setError("The turn is still running; your prompt stays queued.");
            } else {
                self.current.running = false;
                self.setError("The prompt could not be sent; refresh to retry it.");
            }
            return;
        }
        self.current.running = false;
        self.dropOptimisticUser(sent.text);
        // A rejected prompt (unknown model, empty expansion) should not
        // vanish: put it back in the composer when there is no new draft.
        if (self.composer.text().len == 0) self.composer.set(sent.text);
        self.setStatusError(msg, "The turn could not start");
    }

    fn onCancel(self: *App, msg: client_mod.Message) void {
        if (msg.status == 409) {
            // The server has nothing to cancel: the stream's turn_end was
            // missed (or the turn finished between the button and POST).
            // Leaving the UI stuck on "working" is worse than clearing it.
            self.current.running = false;
            self.setError("No turn is running on this session.");
            if (self.client) |c| c.send(.sessions);
            return;
        }
        if (msg.status >= 400) self.setStatusError(msg, "The turn could not be stopped");
    }

    fn setStatusError(self: *App, msg: client_mod.Message, fallback: []const u8) void {
        var text = fallback;
        if (std.json.parseFromSlice(Value, self.gpa, msg.body, .{})) |parsed| {
            defer parsed.deinit();
            const err = jsonx.str(parsed.value, "error");
            if (err.len > 0) text = err;
        } else |_| {}
        self.setError(self.dupApp(text));
    }

    fn onEvent(self: *App, kind: []const u8, body: []const u8) void {
        const parsed = std.json.parseFromSlice(Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        const v = parsed.value;
        const sid = jsonx.str(v, "session_id");
        const root = if (jsonx.str(v, "root_session_id").len > 0) jsonx.str(v, "root_session_id") else sid;
        const parent = jsonx.str(v, "parent_session_id");
        const text = jsonx.str(v, "text");

        if (std.mem.eql(u8, kind, "notice")) {
            if (parsePermissionValue(self.sessionA(), v)) |p| {
                self.addPermission(p);
                return;
            }
        }
        if (std.mem.eql(u8, kind, "title")) {
            self.onTitle(sid, text);
            return;
        }
        if (std.mem.eql(u8, kind, "turn_start")) {
            self.setRunning(sid, true);
            if (std.mem.eql(u8, sid, self.current.id)) self.current.running = true;
            return;
        }
        if (std.mem.eql(u8, kind, "turn_end")) {
            self.setRunning(sid, false);
            self.removePermissions(root);
            if (std.mem.eql(u8, sid, self.current.id)) {
                self.current.running = false;
                self.liveTurnEnd(v);
                if (self.client) |c| {
                    c.send(.sessions);
                    self.requestSession(sid);
                }
            } else {
                if (self.client) |c| c.send(.sessions);
            }
            return;
        }

        if (self.current.id.len == 0) return;
        if (std.mem.eql(u8, sid, self.current.id)) {
            self.liveUpdate(kind, v);
        } else if (std.mem.eql(u8, parent, self.current.id)) {
            self.childUpdate(kind, v);
        }
    }

    fn liveUpdate(self: *App, kind: []const u8, v: Value) void {
        const a = self.sessionA();
        const text = jsonx.str(v, "text");
        if (std.mem.eql(u8, kind, "text")) {
            const open = self.openAssistant();
            open.text.appendSlice(a, text) catch {};
            return;
        }
        if (std.mem.eql(u8, kind, "thinking")) {
            const open = self.openAssistant();
            open.thinking.appendSlice(a, text) catch {};
            return;
        }
        if (std.mem.eql(u8, kind, "tool_call")) {
            self.closeAssistant();
            const name = self.dupSession(jsonx.str(v, "tool_name"));
            const id = self.dupSession(jsonx.str(v, "tool_id"));
            var preview = self.dupSession(text);
            if (preview.len == 0 and jsonx.str(v, "raw").len > 0) {
                const raw = std.json.parseFromSlice(Value, self.gpa, jsonx.str(v, "raw"), .{}) catch null;
                if (raw) |r| {
                    defer r.deinit();
                    preview = self.dupSession(jsonx.toolPreview(a, name, r.value));
                }
            }
            self.current.items.append(a, .{ .tool = .{ .id = id, .name = name, .preview = preview } }) catch {};
            return;
        }
        if (std.mem.eql(u8, kind, "tool_result")) {
            const id = jsonx.str(v, "tool_id");
            if (self.findTool(id)) |t| {
                const out = jsonx.stripTaint(text);
                appendCapped(a, &t.output, out, 24 * 1024);
                t.done = true;
                t.is_error = jsonx.boolean(v, "is_error");
                t.activity = "";
                if (t.is_error) t.expanded = true;
            }
            return;
        }
        if (std.mem.eql(u8, kind, "error")) {
            self.closeAssistant();
            self.current.items.append(a, .{ .note = .{ .text = self.dupSession(text), .tone = .failure } }) catch {};
            self.setError(text);
            return;
        }
        if (std.mem.eql(u8, kind, "notice")) {
            self.closeAssistant();
            self.current.items.append(a, .{ .note = .{ .text = self.dupSession(text), .tone = if (jsonx.boolean(v, "is_error")) .failure else .info } }) catch {};
            return;
        }
        if (std.mem.eql(u8, kind, "agent_start") or std.mem.eql(u8, kind, "agent_end") or std.mem.eql(u8, kind, "agent_status")) {
            const id = jsonx.str(v, "tool_id");
            if (self.findTool(id)) |t| {
                if (text.len > 0) t.activity = self.dupSession(text);
                if (std.mem.eql(u8, kind, "agent_end")) t.activity = "finished";
            }
        }
    }

    fn childUpdate(self: *App, kind: []const u8, v: Value) void {
        const parent_tool = jsonx.str(v, "parent_tool_id");
        const t = self.findTool(parent_tool) orelse return;
        if (std.mem.eql(u8, kind, "tool_call")) {
            const name = jsonx.str(v, "tool_name");
            const text = jsonx.str(v, "text");
            t.activity = self.dupSession(if (text.len > 0) std.fmt.allocPrint(self.sessionA(), "{s} {s}", .{ name, text }) catch text else name);
        } else if (std.mem.eql(u8, kind, "agent_status") or std.mem.eql(u8, kind, "agent_end")) {
            t.activity = self.dupSession(jsonx.str(v, "text"));
        }
    }

    fn liveTurnEnd(self: *App, v: Value) void {
        self.closeAssistant();
        const a = self.sessionA();
        self.current.items.append(a, .{ .turn = .{
            .stop = self.dupSession(jsonx.str(v, "text")),
            .tokens_in = jsonx.int(v, "tokens_in"),
            .tokens_out = jsonx.int(v, "tokens_out"),
            .cost = jsonx.float(v, "cost_usd"),
        } }) catch {};
    }

    fn onTitle(self: *App, sid: []const u8, title: []const u8) void {
        if (title.len == 0) return;
        if (std.mem.eql(u8, sid, self.current.id)) {
            self.current.title = self.dupSession(title);
            self.setWindowTitle();
        }
        for (self.sessions) |*s| {
            if (std.mem.eql(u8, s.id, sid)) {
                s.title = dup(self.sessions_arena.allocator(), title);
            }
        }
    }

    fn setRunning(self: *App, sid: []const u8, running: bool) void {
        for (self.sessions) |*s| {
            if (std.mem.eql(u8, s.id, sid)) s.running = running;
        }
    }

    fn addPermission(self: *App, p: Permission) void {
        for (self.permissions) |old| if (std.mem.eql(u8, old.id, p.id)) return;
        const a = self.perm_arena.allocator();
        var out: std.ArrayList(Permission) = .empty;
        out.appendSlice(a, self.permissions) catch return;
        var copy = p;
        copy.id = dup(a, p.id);
        copy.session_id = dup(a, p.session_id);
        copy.root_id = dup(a, p.root_id);
        copy.agent = dup(a, p.agent);
        copy.tool = dup(a, p.tool);
        copy.summary = dup(a, p.summary);
        copy.command = dup(a, p.command);
        copy.diff = dup(a, p.diff);
        // The notice's rules live in the session arena, which is reset on
        // the next history load; the approval must own its own copies.
        var rules: std.ArrayList([]const u8) = .empty;
        for (p.rules) |r| rules.append(a, dup(a, r)) catch {};
        copy.rules = rules.items;
        out.append(a, copy) catch return;
        self.permissions = out.items;
    }

    fn removePermissions(self: *App, root: []const u8) void {
        var kept: std.ArrayList(Permission) = .empty;
        const a = self.perm_arena.allocator();
        for (self.permissions) |p| {
            if (!std.mem.eql(u8, p.root_id, root)) kept.append(a, p) catch {};
        }
        self.permissions = kept.items;
    }

    fn openAssistant(self: *App) *Assistant {
        const a = self.sessionA();
        if (self.current.items.items.len > 0) {
            const last = &self.current.items.items[self.current.items.items.len - 1];
            switch (last.*) {
                .assistant => |*x| if (x.open) return x,
                else => {},
            }
        }
        self.current.items.append(a, .{ .assistant = .{ .open = true } }) catch {};
        if (self.current.items.items.len == 0) return &self.fallback_assistant;
        switch (self.current.items.items[self.current.items.items.len - 1]) {
            .assistant => |*x| return x,
            else => return &self.fallback_assistant,
        }
    }

    fn closeAssistant(self: *App) void {
        if (self.current.items.items.len == 0) return;
        const last = &self.current.items.items[self.current.items.items.len - 1];
        switch (last.*) {
            .assistant => |*x| x.open = false,
            else => {},
        }
    }

    fn findTool(self: *App, id: []const u8) ?*Tool {
        var i = self.current.items.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.current.items.items[i]) {
                .tool => |*t| if (std.mem.eql(u8, t.id, id)) return t,
                else => {},
            }
        }
        return null;
    }

    /// Removes the optimistic bubble for a prompt the server did not take.
    /// Only the last item is considered: it is the bubble `sendPrompt`
    /// appended, so a real history message with the same text is safe.
    fn dropOptimisticUser(self: *App, text: []const u8) void {
        const items = self.current.items.items;
        if (items.len == 0) return;
        const last = items.len - 1;
        switch (items[last]) {
            .user => |u| if (!u.steer and std.mem.eql(u8, u.text, text)) {
                _ = self.current.items.orderedRemove(last);
            },
            else => {},
        }
    }

    fn buildHistory(self: *App, v: Value) void {
        const a = self.sessionA();
        const path = jsonx.array(v, "path");
        for (path) |ev| {
            const kind = jsonx.str(ev, "kind");
            const payload = jsonx.get(ev, "payload") orelse continue;
            if (std.mem.eql(u8, kind, "user")) {
                const text = jsonx.str(payload, "text");
                if (text.len > 0) self.current.items.append(a, .{ .user = .{ .text = dup(a, text) } }) catch {};
            } else if (std.mem.eql(u8, kind, "steer")) {
                const text = jsonx.str(payload, "text");
                if (text.len > 0) self.current.items.append(a, .{ .user = .{ .text = dup(a, text), .steer = true } }) catch {};
            } else if (std.mem.eql(u8, kind, "assistant")) {
                var text: std.ArrayList(u8) = .empty;
                var thinking: std.ArrayList(u8) = .empty;
                for (jsonx.array(payload, "content")) |blk| {
                    const typ = jsonx.str(blk, "type");
                    if (std.mem.eql(u8, typ, "text")) {
                        text.appendSlice(a, jsonx.str(blk, "text")) catch {};
                    } else if (std.mem.eql(u8, typ, "thinking")) {
                        const thought = jsonx.str(blk, "thinking");
                        if (thought.len > 0 and thinking.items.len > 0 and !std.mem.endsWith(u8, thinking.items, "\n")) thinking.append(a, '\n') catch {};
                        thinking.appendSlice(a, thought) catch {};
                    }
                }
                if (text.items.len > 0 or thinking.items.len > 0) {
                    self.current.items.append(a, .{ .assistant = .{ .text = text, .thinking = thinking, .open = false } }) catch {};
                }
                for (jsonx.array(payload, "content")) |blk| {
                    if (!std.mem.eql(u8, jsonx.str(blk, "type"), "tool_use")) continue;
                    const name = dup(a, jsonx.str(blk, "name"));
                    const id = dup(a, jsonx.str(blk, "id"));
                    const input = jsonx.get(blk, "input") orelse Value{ .null = {} };
                    self.current.items.append(a, .{ .tool = .{
                        .id = id,
                        .name = name,
                        .preview = dup(a, jsonx.toolPreview(a, name, input)),
                    } }) catch {};
                }
                if (std.mem.eql(u8, jsonx.str(payload, "stop_reason"), "refusal")) {
                    self.current.items.append(a, .{ .note = .{ .text = "The model declined to answer.", .tone = .failure } }) catch {};
                }
            } else if (std.mem.eql(u8, kind, "tool_result")) {
                const id = jsonx.str(payload, "tool_use_id");
                if (self.findTool(id)) |t| {
                    appendCapped(a, &t.output, jsonx.stripTaint(jsonx.str(payload, "content")), 24 * 1024);
                    t.done = true;
                    t.is_error = jsonx.boolean(payload, "is_error");
                    if (t.is_error) t.expanded = true;
                }
            } else if (std.mem.eql(u8, kind, "compaction")) {
                self.current.items.append(a, .{ .note = .{ .text = "Earlier messages were summarized to free up context.", .tone = .info } }) catch {};
            } else if (std.mem.eql(u8, kind, "agent_report")) {
                const report = jsonx.stripTaint(jsonx.str(payload, "report"));
                self.current.items.append(a, .{ .note = .{
                    .text = dup(a, std.fmt.allocPrint(a, "Background agent finished: {s}", .{jsonx.firstLine(report, 240)}) catch report),
                    .tone = .info,
                } }) catch {};
            }
        }
        for (self.current.items.items) |*it| {
            switch (it.*) {
                .tool => |*t| if (!t.done and !self.current.running) {
                    t.done = true;
                    t.is_error = true;
                    t.expanded = true;
                    appendCapped(a, &t.output, "No result was recorded (interrupted).", 1024);
                },
                else => {},
            }
        }
    }

    fn historyModel(v: Value) []const u8 {
        const path = jsonx.array(v, "path");
        var i = path.len;
        while (i > 0) {
            i -= 1;
            const ev = path[i];
            if (!std.mem.eql(u8, jsonx.str(ev, "kind"), "assistant")) continue;
            const p = jsonx.get(ev, "payload") orelse continue;
            const src = jsonx.str(p, "src");
            if (std.mem.lastIndexOfScalar(u8, src, '|')) |bar| return src[bar + 1 ..];
            const model = jsonx.str(p, "model");
            if (model.len > 0) return model;
            return "";
        }
        return "";
    }

    fn seedDemo(self: *App) !void {
        self.resetSessions();
        self.resetModels();
        self.resetCommands();
        self.resetPermissions();
        self.resetSession();
        const a = self.appA();
        const website = try std.fmt.allocPrint(a, "{s}/website", .{self.project_dir});
        self.sessions = try a.alloc(SessionInfo, 3);
        self.sessions[0] = .{ .id = "s_demo_native", .title = "Native app client with nanoui", .cwd = self.project_dir, .events = 18, .running = false };
        self.sessions[1] = .{ .id = "s_demo_swarm", .title = "Review the swarm integration", .cwd = self.project_dir, .events = 42, .running = false };
        self.sessions[2] = .{ .id = "s_demo_site", .title = "Polish the docs site", .cwd = website, .events = 9, .running = false };
        self.models = try a.alloc(ModelInfo, 4);
        self.models[0] = .{ .id = "anthropic/claude-opus-5-5", .name = "Claude Opus 5.5", .provider = "Anthropic", .connected = true };
        self.models[1] = .{ .id = "openai/gpt-6.2-sol", .name = "GPT-6.2 Sol", .provider = "OpenAI", .connected = true };
        self.models[2] = .{ .id = "google/gemini-pro-latest", .name = "Gemini Pro", .provider = "Google", .connected = true };
        self.models[3] = .{ .id = "opencode/claude-opus-5-5", .name = "Claude Opus 5.5", .provider = "OpenCode", .connected = false };
        self.default_model = self.models[0].id;
        self.commands = try a.alloc(CommandInfo, 4);
        self.commands[0] = .{ .name = "compact", .description = "Summarize the conversation to free context" };
        self.commands[1] = .{ .name = "review", .description = "Review the current changes" };
        self.commands[2] = .{ .name = "explain", .description = "Explain a file or a symbol" };
        self.commands[3] = .{ .name = "test", .description = "Run the focused test suite" };
        self.current = .{
            .id = "s_demo_native",
            .title = "Native app client with nanoui",
            .cwd = self.project_dir,
            .loaded = true,
        };
        self.chosen_model = self.models[0].id;
        const sa = self.sessionA();
        try self.current.items.append(sa, .{ .user = .{ .text = "Add a native app client for oi. Keep the TUI and web UI, and make the app talk to oi serve." } });
        try self.current.items.append(sa, .{ .assistant = .{
            .open = false,
            .thinking = try initText(sa,
                \\The request is for a native client that shares the same sessions as the TUI and web UI.
                \\First check the HTTP API, then keep the conversation state in the app rather than linking the kernel.
                \\The composer should stay out of the way and the conversation should read like a chat, not a terminal.
            ),
            .text = try initText(sa,
                \\I'll add a native client under `app/`, built with nanoui, that talks to `oi serve`.
                \\
                \\The shape:
                \\
                \\- **A shared client** for HTTP and the live `/events` stream.
                \\- **A conversation view** with sessions, tools, markdown, and approvals.
                \\- **A local daemon**: reuse `oi serve` if it is running, otherwise start one.
                \\
                \\```sh
                \\cd app && zig build run
                \\```
                \\
                \\The TUI and web UI stay as they are.
            ),
        } });
        try self.current.items.append(sa, .{ .tool = .{
            .id = "t_demo_1",
            .name = "bash",
            .preview = "git status --short",
            .done = true,
            .output = try initText(sa, " M src/subagent.zig\n M src/cli/tui.zig\n"),
        } });
        try self.current.items.append(sa, .{ .assistant = .{
            .open = false,
            .text = try initText(sa,
                \\The app is ready to run. `oi serve` is started on demand, so there is nothing else to set up.
                \\
                \\Ask oi to change the design or open a different session from the sidebar.
            ),
        } });
        try self.current.items.append(sa, .{ .turn = .{ .stop = "end_turn", .tokens_in = 18432, .tokens_out = 912, .cost = 0.42 } });
        self.setWindowTitle();
    }
};

fn commandMatches(name: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (name.len < query.len) return false;
    return std.ascii.startsWithIgnoreCase(name, query) or containsIgnoreCase(name, query);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn initText(a: Allocator, text: []const u8) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text);
    return out;
}

fn dup(a: Allocator, s: []const u8) []const u8 {
    return a.dupe(u8, s) catch "";
}

fn appendCapped(a: Allocator, out: *std.ArrayList(u8), text: []const u8, cap: usize) void {
    if (out.items.len >= cap) return;
    const room = cap - out.items.len;
    if (text.len <= room) {
        out.appendSlice(a, text) catch {};
    } else {
        // Stop on a UTF-8 boundary so the renderer never sees half a glyph.
        var cut = room;
        while (cut > 0 and cut < text.len and (text[cut] & 0xC0) == 0x80) cut -= 1;
        out.appendSlice(a, text[0..cut]) catch {};
        out.appendSlice(a, "\n… (truncated)") catch {};
    }
}

fn parsePermissionValue(a: Allocator, v: Value) ?Permission {
    const raw = jsonx.str(v, "raw");
    if (raw.len == 0) return null;
    const parsed = std.json.parseFromSlice(Value, a, raw, .{}) catch return null;
    // The parsed tree lives in the same arena as the permission.
    const r = parsed.value;
    const id = jsonx.str(r, "permission_id");
    if (id.len == 0) return null;
    return permissionFrom(a, v, r, id);
}

fn parsePermission(a: Allocator, v: Value) ?Permission {
    const raw = jsonx.str(v, "raw");
    if (raw.len == 0) return null;
    const parsed = std.json.parseFromSlice(Value, a, raw, .{}) catch return null;
    const r = parsed.value;
    const id = jsonx.str(r, "permission_id");
    if (id.len == 0) return null;
    return permissionFrom(a, v, r, id);
}

fn permissionFrom(a: Allocator, v: Value, raw: Value, id: []const u8) Permission {
    const text = jsonx.str(v, "text");
    var summary = text;
    if (std.mem.startsWith(u8, summary, "permission ")) {
        if (std.mem.indexOfScalar(u8, summary, ':')) |i| summary = std.mem.trimStart(u8, summary[i + 1 ..], " ");
    }
    if (std.mem.lastIndexOf(u8, summary, " (POST /permission/")) |i| summary = summary[0..i];
    var rules: std.ArrayList([]const u8) = .empty;
    for (jsonx.array(raw, "rules")) |r| {
        if (jsonx.string(r).len > 0) rules.append(a, dup(a, jsonx.string(r))) catch {};
    }
    return .{
        .id = dup(a, id),
        .session_id = dup(a, jsonx.str(v, "session_id")),
        .root_id = dup(a, if (jsonx.str(v, "root_session_id").len > 0) jsonx.str(v, "root_session_id") else jsonx.str(v, "session_id")),
        .agent = dup(a, jsonx.str(v, "agent")),
        .tool = dup(a, jsonx.str(v, "tool_name")),
        .summary = dup(a, summary),
        .command = dup(a, jsonx.str(raw, "command")),
        .diff = dup(a, jsonx.str(raw, "diff")),
        .rules = rules.items,
    };
}

test "permission text loses the server's route suffix" {
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"permission_id":"p3","command":"rm -rf build","diff":"","rules":["bash:rm"]}
    , .{});
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const update = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"text":"permission p3: run rm -rf build (POST /permission/p3)","session_id":"s1","root_session_id":"s1","agent":"oi","tool_name":"bash","raw":"{\"permission_id\":\"p3\",\"command\":\"rm -rf build\",\"diff\":\"\",\"rules\":[\"bash:rm\"]}"}
    , .{});
    defer update.deinit();
    const p = parsePermission(arena.allocator(), update.value).?;
    try std.testing.expectEqualStrings("p3", p.id);
    try std.testing.expectEqualStrings("run rm -rf build", p.summary);
    try std.testing.expectEqualStrings("rm -rf build", p.command);
    try std.testing.expectEqual(@as(usize, 1), p.rules.len);
}

test "a prompt the server says is busy goes back to the queue" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    try a.current.items.append(a.sessionA(), .{ .user = .{ .text = "hello" } });
    a.in_flight = .{ .text = "hello", .model = "m1" };
    a.prompt_epoch = 1;
    a.onPrompt(.{ .kind = .prompt, .status = 409 });
    try std.testing.expect(a.in_flight == null);
    try std.testing.expect(a.current.running);
    try std.testing.expectEqual(@as(usize, 0), a.current.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), a.queuedCount());
    try std.testing.expectEqualStrings("hello", a.queued.items[0].text);
    try std.testing.expectEqualStrings("m1", a.queued.items[0].model);
}

test "a rejected prompt returns to the composer" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    try a.current.items.append(a.sessionA(), .{ .user = .{ .text = "hello" } });
    a.in_flight = .{ .text = "hello", .model = "bad" };
    a.onPrompt(.{ .kind = .prompt, .status = 400 });
    try std.testing.expect(!a.current.running);
    try std.testing.expectEqual(@as(usize, 0), a.current.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqualStrings("hello", a.composer.text());
}

test "a session still running keeps its open tool card in progress" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    const doc =
        \\{"path":[{"kind":"assistant","payload":{"content":[{"type":"tool_use","id":"t1","name":"bash","input":{"command":"ls"}}]}}]}
    ;
    a.current.running = true;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, doc, .{});
    defer parsed.deinit();
    a.buildHistory(parsed.value);
    try std.testing.expectEqual(@as(usize, 1), a.current.items.items.len);
    try std.testing.expect(!a.current.items.items[0].tool.done);
    try std.testing.expect(!a.current.items.items[0].tool.is_error);

    a.resetSession();
    a.buildHistory(parsed.value);
    try std.testing.expect(a.current.items.items[0].tool.done);
    try std.testing.expect(a.current.items.items[0].tool.is_error);
}

test "a stale session reply cannot replace a newer prompt" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    const fresh =
        \\{"id":"s1","title":"fresh","cwd":"/tmp","running":true,"path":[]}
    ;
    const other =
        \\{"id":"s2","title":"other","cwd":"/tmp","running":false,"path":[]}
    ;
    a.current.id = "s1";
    a.current.title = "live";
    a.current.loaded = true;
    a.current.running = true;
    a.prompt_epoch = 2;
    a.onSession(.{ .kind = .session, .status = 200, .body = @constCast(fresh), .epoch = 1 });
    try std.testing.expectEqualStrings("live", a.current.title);
    a.onSession(.{ .kind = .session, .status = 200, .body = @constCast(other), .epoch = 2 });
    try std.testing.expectEqualStrings("live", a.current.title);
    a.onSession(.{ .kind = .session, .status = 200, .body = @constCast(fresh), .epoch = 2 });
    try std.testing.expectEqualStrings("fresh", a.current.title);
    try std.testing.expect(a.current.running);
}

test "capped tool output ends on a UTF-8 boundary" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    appendCapped(std.testing.allocator, &out, "aé", 2);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "a\n… (truncated)"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items[0..1]));
}

test "a prompt typed while a new chat starts is held for it" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "old";
    a.current.loaded = true;
    a.creating = true;
    a.composer.set("for the new chat");
    a.submit();
    try std.testing.expectEqualStrings("for the new chat", a.pending_text);
    try std.testing.expectEqual(@as(usize, 0), a.current.items.items.len);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "a created session keeps the cwd the request was sent with" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "old";
    a.current.cwd = "/some/other/project";
    a.current.loaded = true;
    a.creating = true;
    a.creating_cwd = "/some/other/project";
    a.onCreate(.{ .kind = .create, .status = 201, .body = @constCast("{\"id\":\"new\"}") });
    try std.testing.expectEqualStrings("new", a.current.id);
    try std.testing.expectEqualStrings("/some/other/project", a.current.cwd);
    try std.testing.expectEqualStrings("", a.creating_cwd);
}

test "a cancel with nothing to cancel clears the working state" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.running = true;
    a.onCancel(.{ .kind = .cancel, .status = 409 });
    try std.testing.expect(!a.current.running);
    try std.testing.expect(a.error_text.len > 0);
}

test "a history reload keeps the model the user picked" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    const doc =
        \\{"id":"s1","title":"t","cwd":"/tmp","running":false,"path":[{"kind":"assistant","payload":{"src":"anthropic|old","content":[]}}]}
    ;
    a.current.id = "s1";
    a.current.loaded = true;
    a.chosen_model = "mine";
    a.onSession(.{ .kind = .session, .status = 200, .body = @constCast(doc) });
    try std.testing.expectEqualStrings("mine", a.chosen_model);
    a.chosen_model = "";
    a.onSession(.{ .kind = .session, .status = 200, .body = @constCast(doc) });
    try std.testing.expectEqualStrings("old", a.chosen_model);
}

test "an approval notice owns its rules after the session arena resets" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"text":"permission p9: run rm","session_id":"s1","root_session_id":"s1","agent":"oi","tool_name":"bash","raw":"{\"permission_id\":\"p9\",\"command\":\"rm\",\"diff\":\"\",\"rules\":[\"bash:rm\"]}"}
    , .{});
    defer parsed.deinit();
    const p = parsePermissionValue(a.sessionA(), parsed.value).?;
    const original = p.rules[0].ptr;
    a.addPermission(p);
    try std.testing.expectEqual(@as(usize, 1), a.permissions.len);
    try std.testing.expectEqualStrings("bash:rm", a.permissions[0].rules[0]);
    try std.testing.expect(a.permissions[0].rules[0].ptr != original);
}

test "a new prompt keeps its order behind a waiting one" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    try a.queued.append(a.gpa, .{ .text = "first", .model = "m" });
    a.composer.set("second");
    a.submit();
    try std.testing.expectEqual(@as(usize, 2), a.queuedCount());
    try std.testing.expectEqualStrings("first", a.queued.items[0].text);
    try std.testing.expectEqualStrings("second", a.queued.items[1].text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "a draft waits while a prompt is in flight" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.in_flight = .{ .text = "sending", .model = "m" };
    a.composer.set("draft");
    a.submit();
    try std.testing.expectEqualStrings("draft", a.composer.text());
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqual(@as(usize, 0), a.current.items.items.len);
}

test "a malformed create reply returns the held prompt" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    a.creating = true;
    a.pending_text = "hello";
    a.onCreate(.{ .kind = .create, .status = 201, .body = @constCast("{\"id\":\"\"}") });
    try std.testing.expectEqualStrings("", a.pending_text);
    try std.testing.expectEqualStrings("hello", a.composer.text());
    try std.testing.expect(!a.creating);
}
