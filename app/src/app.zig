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
    created_ns: i64 = 0,
    running: bool = false,
};

pub const ProjectInfo = struct {
    path: []const u8,
    name: []const u8,
    sessions: i64 = 0,
    last_ns: i64 = 0,
};

pub const ModelInfo = struct {
    id: []const u8,
    name: []const u8,
    provider: []const u8,
    /// The provider's id (`anthropic`, `openai`, `codex`, …).
    provider_id: []const u8 = "",
    connected: bool = false,
    /// Levels the model accepts (`[]` = it does not reason).
    efforts: []const []const u8 = &.{},
    /// Whether the catalog reported `efforts` at all (or `null` = any).
    reports_efforts: bool = false,
    fast: bool = false,
};

/// An image staged in the composer, ready to send as base64.
pub const Attachment = struct {
    name: []const u8,
    media_type: []const u8,
    data: []const u8,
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
    images: usize = 0,
    steer: bool = false,
    /// The stored user event, once the turn started.
    event_id: []const u8 = "",
    /// The event before it: rewinding there takes this message back.
    parent_id: []const u8 = "",
};

/// A prompt typed while a turn was running. It goes out once the session
/// is free, as the terminal UI's queued follow-ups do.
pub const QueuedPrompt = struct {
    text: []const u8,
    model: []const u8,
    images: []const Attachment = &.{},
};

/// What is sent with a prompt: the text, the model and effort chosen for
/// it, and the images staged in the composer.
pub const PromptSend = struct {
    text: []const u8,
    model: []const u8,
    effort: []const u8,
    fast: bool,
    images: []client_mod.ImagePayload,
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
    /// The call's input, as the web client shows it: a command, a path with
    /// its content, a diff for an edit, or the JSON otherwise.
    input_label: []const u8 = "",
    input_text: []const u8 = "",
    input_diff: bool = false,
    output: std.ArrayList(u8) = .empty,
    activity: []const u8 = "",
    done: bool = false,
    is_error: bool = false,
    expanded: bool = false,
    /// A sub-agent's session.
    child: []const u8 = "",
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

/// The message a user is rewinding from, and whether to restore the files
/// oi wrote since (the web client's Rewind dialog).
pub const RewindTarget = struct {
    event_id: []const u8,
    parent_id: []const u8,
    text: []const u8,
    files: bool = true,
};

/// A `/swarm` session: a temporary parallel conversation in the same
/// working tree and branch. Several run at once; each keeps its own state
/// and final report here, apart from the parent's `items`.
pub const SwarmInfo = struct {
    request_id: []const u8 = "",
    /// The parent root session.
    parent_id: []const u8 = "",
    /// The child session id ("" until it starts).
    id: []const u8 = "",
    state: []const u8 = "queued",
    description: []const u8 = "",
    cwd: []const u8 = "",
    report: []const u8 = "",
    footer: []const u8 = "",
    stop_reason: []const u8 = "",
    err: []const u8 = "",
    stopped: bool = false,
    delivered: bool = false,
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    cost: f64 = 0,
    /// The report is expanded in the conversation.
    expanded: bool = false,
};

/// `/swarm` with its arguments: a task to start, or the listing/stop forms
/// the terminal client has.
pub const SwarmCommand = union(enum) {
    start: []const u8,
    status,
    stop: []const u8,
};

pub const SwarmSend = struct {
    sid: []const u8,
    /// The command as typed, to put back in the composer when it fails.
    raw: []const u8,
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
    /// The session's own error, from a failed load or a lost prompt.
    error_text: []const u8 = "",
};

/// A provider in the model picker's rail.
pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    connected: bool = false,
};

/// A row of the model picker's rail: a provider, or the favorites.
pub const ModelTab = union(enum) {
    favorites,
    provider: []const u8,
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
    /// On the home page's new-session draft: no session exists yet until
    /// the first prompt is sent (as the web client's `/`).
    drafting: bool = false,
    /// The cwd the in-flight POST /session was asked for. The reply only
    /// carries the id, and `current` is reset before it lands.
    creating_cwd: []const u8 = "",
    pending_text: []const u8 = "",
    error_text: []const u8 = "",
    sessions: []SessionInfo = &.{},
    projects: []ProjectInfo = &.{},
    /// Where a session starts when no project is given (`/project`'s
    /// default), and the user's home directory.
    default_cwd: []const u8 = "",
    home_dir: []const u8 = "",
    models: []ModelInfo = &.{},
    commands: []CommandInfo = &.{},
    default_model: []const u8 = "",
    /// The configured defaults `/models` answers with.
    default_effort: []const u8 = "",
    default_fast: bool = false,
    permissions: []Permission = &.{},
    current: Current = .{},
    /// Swarm sessions of `current`, newest last. Kept beside `items` so a
    /// history reload cannot drop a running swarm's state.
    swarms: []SwarmInfo = &.{},
    /// Every swarm in the daemon, for the sidebar's child rows. Kept apart
    /// from `swarms` so opening a child (which clears the current list)
    /// does not empty the sidebar.
    sidebar_swarms: []SwarmInfo = &.{},
    /// `/swarm` tasks typed before the conversation existed.
    pending_swarms: std.ArrayList([]const u8) = .empty,
    /// Swarm starts whose POST has not answered yet, in send order (the
    /// client worker handles requests one at a time).
    swarm_outbox: std.ArrayList(SwarmSend) = .empty,
    swarm_epoch: u64 = 0,
    swarm_poll_scheduled: bool = false,
    swarm_status_hint: bool = false,
    /// Non-empty while the conversation on screen is a swarm's child session:
    /// the parent's id and title, and the task, for the header and Back.
    swarm_view_parent: []const u8 = "",
    swarm_view_parent_title: []const u8 = "",
    swarm_view_label: []const u8 = "",
    chosen_model: []const u8 = "",
    /// Effort and speed chosen for the next prompt ("": the configured
    /// default), and the favorites kept across sessions.
    chosen_effort: []const u8 = "",
    chosen_fast: bool = false,
    favorites: std.ArrayList([]const u8) = .empty,
    /// Images staged in the composer until the prompt is sent.
    attachments: std.ArrayList(Attachment) = .empty,
    /// The composer's menu: none, the commands after `/`, or the model picker.
    model_tab: ModelTab = .favorites,
    /// Whether a prompt's attachments are shown above the text.
    show_attachments: bool = true,
    /// The project the next new session starts in (the home page's picker).
    chosen_project: []const u8 = "",
    show_project_menu: bool = false,
    project_query: ui.TextBuffer = .{},
    /// Collapsed projects in the sidebar, by path.
    collapsed: std.ArrayList([]const u8) = .empty,
    /// Rewind: the message to edit from, and the dialog's state.
    rewind_target: ?RewindTarget = null,
    rewind_in_flight: bool = false,
    /// The message menu's row, while it is open.
    message_menu: ?usize = null,
    message_menu_rect: ui.Rect = .{},
    /// The session menu (export, reload) is open.
    session_menu: bool = false,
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
    composer_caret: usize = 0,
    composer_x: f32 = 0,
    composer_y: f32 = 0,
    /// Where the home hero's project button sits, so its menu opens below
    /// and centered on it.
    project_btn_rect: ui.Rect = .{},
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
    projects_arena: std.heap.ArenaAllocator,
    models_arena: std.heap.ArenaAllocator,
    commands_arena: std.heap.ArenaAllocator,
    session_arena: std.heap.ArenaAllocator,
    perm_arena: std.heap.ArenaAllocator,
    swarm_arena: std.heap.ArenaAllocator,
    sidebar_swarm_arena: std.heap.ArenaAllocator,
    attach_arena: std.heap.ArenaAllocator,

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
            .projects_arena = .init(gpa),
            .models_arena = .init(gpa),
            .commands_arena = .init(gpa),
            .session_arena = .init(gpa),
            .perm_arena = .init(gpa),
            .swarm_arena = .init(gpa),
            .sidebar_swarm_arena = .init(gpa),
            .attach_arena = .init(gpa),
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
        self.project_query.deinit();
        self.queued.deinit(self.gpa);
        for (self.pending_swarms.items) |t| self.gpa.free(t);
        self.pending_swarms.deinit(self.gpa);
        for (self.swarm_outbox.items) |s| {
            self.gpa.free(s.sid);
            self.gpa.free(s.raw);
        }
        self.swarm_outbox.deinit(self.gpa);
        for (self.favorites.items) |f| self.gpa.free(f);
        self.favorites.deinit(self.gpa);
        for (self.collapsed.items) |p| self.gpa.free(p);
        self.collapsed.deinit(self.gpa);
        self.attachments.deinit(self.gpa);
        self.app_arena.deinit();
        self.sessions_arena.deinit();
        self.projects_arena.deinit();
        self.models_arena.deinit();
        self.commands_arena.deinit();
        self.session_arena.deinit();
        self.perm_arena.deinit();
        self.swarm_arena.deinit();
        self.sidebar_swarm_arena.deinit();
        self.attach_arena.deinit();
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
    fn resetProjects(self: *App) void {
        self.projects_arena.deinit();
        self.projects_arena = .init(self.gpa);
        self.projects = &.{};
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

    /// Drops staged composer images and reclaims their arena once no queued
    /// or in-flight prompt still references their bytes.
    fn resetAttachments(self: *App) void {
        self.attachments.clearRetainingCapacity();
        if (self.queued.items.len == 0 and self.in_flight == null) {
            self.attach_arena.deinit();
            self.attach_arena = .init(self.gpa);
        }
    }

    fn reclaimAttachments(self: *App) void {
        if (self.attachments.items.len == 0 and self.queued.items.len == 0 and self.in_flight == null) {
            self.attach_arena.deinit();
            self.attach_arena = .init(self.gpa);
        }
    }
    fn resetSwarms(self: *App) void {
        self.swarm_arena.deinit();
        self.swarm_arena = .init(self.gpa);
        self.swarms = &.{};
        // Answers to older queries must not repopulate this conversation.
        self.swarm_epoch +%= 1;
    }
    fn swarmA(self: *App) Allocator {
        return self.swarm_arena.allocator();
    }
    fn sidebarSwarmA(self: *App) Allocator {
        return self.sidebar_swarm_arena.allocator();
    }

    pub fn start(self: *App) void {
        self.refresh();
        self.client.?.send(.health);
    }

    pub fn refresh(self: *App) void {
        const c = self.client orelse return;
        c.send(.sessions);
        c.send(.projects);
        c.send(.models);
        c.send(.commands);
        c.send(.permissions);
        c.send(.swarms_all);
    }

    pub fn newChat(self: *App) void {
        self.startDraft("");
    }

    /// Opens the home page's draft for `cwd` ("": keep the picked or
    /// current project). The session itself is created on the first send.
    pub fn startDraft(self: *App, cwd: []const u8) void {
        if (cwd.len > 0) self.chosen_project = self.dupApp(cwd);
        if (self.demo) {
            self.leaveSwarmView();
            self.seedDemo() catch {};
            return;
        }
        self.leaveSwarmView();
        self.closeMenus();
        self.clearQueue();
        self.clearError();
        self.resetAttachments();
        self.resetSession();
        self.resetSwarms();
        self.creating = false;
        self.drafting = true;
        self.chosen_model = "";
        self.chosen_effort = "";
        self.chosen_fast = false;
        self.setWindowTitle();
        self.composer.focus();
    }

    /// Actually asks oi serve for a session in `cwd` (used by the first
    /// prompt of a draft).
    pub fn createSessionNow(self: *App, cwd: []const u8) void {
        if (self.demo) return;
        const c = self.client orelse return;
        if (self.creating) return;
        self.leaveSwarmView();
        self.closeMenus();
        self.creating = true;
        self.drafting = false;
        self.creating_cwd = self.dupApp(cwd);
        self.clearError();
        self.clearQueue();
        c.send(.{ .create = self.creating_cwd });
    }

    fn projectCwd(self: *const App) []const u8 {
        if (self.chosen_project.len > 0) return self.chosen_project;
        if (self.default_cwd.len > 0 and self.current.id.len == 0 and !self.viewingSwarm()) return self.default_cwd;
        if (self.current.cwd.len > 0) return self.current.cwd;
        return self.project_dir;
    }

    /// The project a new session starts in, for the home page's title and
    /// picker.
    pub fn homeProject(self: *const App) []const u8 {
        return self.projectCwd();
    }

    pub fn chooseProject(self: *App, path: []const u8) void {
        self.chosen_project = self.dupApp(path);
        self.show_project_menu = false;
        self.composer.focus();
    }

    pub fn toggleProjectMenu(self: *App) void {
        self.show_project_menu = !self.show_project_menu;
        if (self.show_project_menu) {
            self.project_query.clear();
            self.project_query.focus();
        }
    }

    pub fn projectMatches(self: *App, path: []const u8, name: []const u8) bool {
        const q = std.mem.trim(u8, self.project_query.text(), " \t\r\n");
        return containsIgnoreCase(name, q) or containsIgnoreCase(path, q);
    }

    pub fn addProject(self: *App, path: []const u8) void {
        if (self.client) |c| c.send(.{ .add_project = path });
    }

    pub fn removeProject(self: *App, path: []const u8) void {
        if (self.client) |c| c.send(.{ .remove_project = path });
    }

    /// Whether a project's sessions are folded away in the sidebar.
    pub fn projectCollapsed(self: *const App, path: []const u8) bool {
        for (self.collapsed.items) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }

    pub fn setProjectOpen(self: *App, path: []const u8, open: bool) void {
        var i: usize = 0;
        while (i < self.collapsed.items.len) {
            if (std.mem.eql(u8, self.collapsed.items[i], path)) {
                if (open) {
                    self.gpa.free(self.collapsed.orderedRemove(i));
                    continue;
                }
                return;
            }
            i += 1;
        }
        if (!open) {
            const copy = self.gpa.dupe(u8, path) catch return;
            self.collapsed.append(self.gpa, copy) catch self.gpa.free(copy);
        }
    }

    /// Whether any of `session_ids` has an approval waiting.
    pub fn needsApproval(self: *const App, session_id: []const u8) bool {
        for (self.permissions) |*p| {
            if (std.mem.eql(u8, p.root_id, session_id)) return true;
        }
        return false;
    }

    /// Whether a project (its sessions or their sub-agents) waits on an approval.
    pub fn projectNeedsApproval(self: *const App, path: []const u8) bool {
        for (self.permissions) |*p| {
            for (self.sessions) |s| {
                if (!std.mem.eql(u8, s.cwd, path)) continue;
                if (std.mem.eql(u8, p.root_id, s.id)) return true;
            }
        }
        return false;
    }

    /// Ends the open menus (model picker, slash menu, message menu) so a
    /// click elsewhere or a session switch starts clean.
    pub fn closeMenus(self: *App) void {
        self.show_models = false;
        self.show_project_menu = false;
        self.session_menu = false;
        self.message_menu = null;
        self.dismissSlash();
        self.rewind_target = null;
    }

    /// Re-fetches the current conversation from oi serve (the session
    /// menu's Reload, as the web client's `loadSession`).
    pub fn reloadSession(self: *App) void {
        if (self.demo or self.current.id.len == 0 or self.viewingSwarm()) {
            self.session_menu = false;
            return;
        }
        const c = self.client orelse return;
        self.session_menu = false;
        self.requestSwarms();
        self.requestSession(self.current.id);
        c.send(.sessions);
    }

    pub fn selectSession(self: *App, id: []const u8) void {
        if (self.demo) return;
        if (self.client == null) return;
        self.leaveSwarmView();
        self.creating = false;
        self.drafting = false;
        self.leaveSwarmView();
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
        self.closeMenus();
        self.clearQueue();
        self.resetAttachments();
        self.resetSession();
        self.resetSwarms();
        self.current.id = self.dupSession(id);
        self.current.title = self.dupSession(title);
        self.current.cwd = self.dupSession(cwd);
        self.current.loading = true;
        self.current.loaded = false;
        self.chosen_model = "";
        self.chosen_effort = "";
        self.chosen_fast = false;
        self.setWindowTitle();
        self.requestSwarms();
        self.requestSession(id);
    }

    /// The text of the draft, trimmed.
    pub fn draft(self: *const App) []const u8 {
        return std.mem.trim(u8, self.composer.text(), " \t\r\n");
    }

    /// A prompt can go out: the session is free and there is something to send.
    pub fn canSend(self: *const App) bool {
        if (self.creating or self.current.loading or self.viewingSwarm()) return false;
        if (self.in_flight != null) return false;
        return self.draft().len > 0 or self.attachments.items.len > 0;
    }

    /// An image staged in the composer. `bytes` are the encoded (base64)
    /// bytes, kept by the app.
    pub fn attachEncoded(self: *App, name: []const u8, media_type: []const u8, encoded: []const u8) void {
        if (self.attachments.items.len >= 8) {
            self.setError("At most 8 images can go with a prompt.");
            return;
        }
        const a = self.attach_arena.allocator();
        const data = a.dupe(u8, encoded) catch return;
        const copy_name = a.dupe(u8, name) catch return;
        const copy_type = a.dupe(u8, media_type) catch return;
        self.attachments.append(self.gpa, .{ .name = copy_name, .media_type = copy_type, .data = data }) catch {
            self.setError("The image could not be attached.");
        };
    }

    /// Stages an image file from this computer (the web client's "From this
    /// device…"): PNG, JPEG, GIF or WebP, at most 5 MB.
    pub fn attachImageBytes(self: *App, name: []const u8, media_type: []const u8, bytes: []const u8) void {
        if (bytes.len > 5 * 1024 * 1024) {
            self.setError("Images are at most 5 MB each.");
            return;
        }
        const a = self.attach_arena.allocator();
        const enc = std.base64.standard.Encoder;
        const out = a.alloc(u8, enc.calcSize(bytes.len)) catch return;
        _ = enc.encode(out, bytes);
        self.attachEncoded(name, media_type, out);
    }

    /// Stages an image file chosen on this computer.
    pub fn attachFile(self: *App, path: []const u8) void {
        const media_type: []const u8 = blk: {
            const ext = std.fs.path.extension(path);
            if (std.ascii.eqlIgnoreCase(ext, ".png")) break :blk "image/png";
            if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) break :blk "image/jpeg";
            if (std.ascii.eqlIgnoreCase(ext, ".gif")) break :blk "image/gif";
            if (std.ascii.eqlIgnoreCase(ext, ".webp")) break :blk "image/webp";
            break :blk "";
        };
        if (media_type.len == 0) {
            self.setError("Attach a PNG, JPEG, GIF or WebP image.");
            return;
        }
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch {
            self.setError("The image could not be read.");
            return;
        };
        defer file.close(self.io);
        const stat = file.stat(self.io) catch {
            self.setError("The image could not be read.");
            return;
        };
        if (stat.size > 5 * 1024 * 1024) {
            self.setError("Images are at most 5 MB each.");
            return;
        }
        const bytes = self.gpa.alloc(u8, @intCast(stat.size)) catch return;
        defer self.gpa.free(bytes);
        _ = file.readPositionalAll(self.io, bytes, 0) catch {
            self.setError("The image could not be read.");
            return;
        };
        self.attachImageBytes(std.fs.path.basename(path), media_type, bytes);
    }

    /// Opens this computer's file panel and stages the chosen image.
    pub fn pickImage(self: *App) void {
        const picked = nanoui.dialog.open(self.gpa, .{
            .title = "Attach an image",
            .extensions = &.{ "png", "jpg", "jpeg", "gif", "webp" },
        }) catch return;
        const paths = picked orelse return;
        defer nanoui.dialog.freePaths(self.gpa, paths);
        for (paths) |p| self.attachFile(p);
        self.composer.focus();
    }

    pub fn removeAttachment(self: *App, index: usize) void {
        if (index >= self.attachments.items.len) return;
        _ = self.attachments.orderedRemove(index);
        self.reclaimAttachments();
        self.composer.focus();
    }

    /// Puts `@path` at the caret (or appends it when the caret is past the
    /// end): oi attaches the file when the prompt is sent.
    pub fn mention(self: *App, path: []const u8) void {
        const text = self.mentionFor(path);
        if (text.len == 0) return;
        const at = @min(self.composer_caret, self.composer.text().len);
        const before = self.composer.text()[0..at];
        const lead: []const u8 = if (before.len > 0 and !std.ascii.isWhitespace(before[before.len - 1])) " " else "";
        const n1 = self.composer.insert(at, lead);
        const n2 = self.composer.insert(at + n1, text);
        const n3 = self.composer.insert(at + n1 + n2, " ");
        self.composer.want_caret = at + n1 + n2 + n3;
        self.composer.focus();
    }

    /// How a path is written in a message: relative inside the project,
    /// quoted when it has spaces.
    pub fn mentionFor(self: *App, path: []const u8) []const u8 {
        var p = path;
        const cwd = std.mem.trimEnd(u8, if (self.current.cwd.len > 0) self.current.cwd else self.project_dir, "/\\");
        var rel: ?[]const u8 = null;
        if (cwd.len > 0 and (std.mem.eql(u8, p, cwd) or (p.len > cwd.len and (p[cwd.len] == '/' or p[cwd.len] == '\\') and std.mem.startsWith(u8, p, cwd)))) {
            rel = if (p.len == cwd.len) "." else p[cwd.len + 1 ..];
        } else if (self.home_dir.len > 0 and p.len > self.home_dir.len and p[self.home_dir.len] == '/' and std.mem.startsWith(u8, p, self.home_dir)) {
            rel = std.fmt.allocPrint(self.appA(), "~{s}", .{p[self.home_dir.len..]}) catch p;
        }
        if (rel) |r| p = r;
        var needs_quotes = false;
        for (p) |ch| if (std.ascii.isWhitespace(ch) or ch == '"') {
            needs_quotes = true;
        };
        if (!needs_quotes) return std.fmt.allocPrint(self.appA(), "@{s}", .{p}) catch "";
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(self.appA(), "@\"") catch return "";
        for (p) |ch| {
            if (ch == '"') out.append(self.appA(), '\\') catch return "";
            out.append(self.appA(), ch) catch return "";
        }
        out.append(self.appA(), '"') catch return "";
        return out.items;
    }

    /// Opens the rewind dialog for a sent message: the turn is taken back
    /// to before it, and the draft is filled with its text.
    pub fn startRewind(self: *App, u: User) void {
        if (u.parent_id.len == 0 or self.viewingSwarm()) return;
        if (self.current.running) {
            self.setError("Wait for the running turn to finish before rewinding.");
            return;
        }
        self.rewind_target = .{
            .event_id = self.dupSession(u.event_id),
            .parent_id = self.dupSession(u.parent_id),
            .text = self.dupSession(u.text),
        };
        self.message_menu = null;
    }

    pub fn cancelRewind(self: *App) void {
        if (self.rewind_in_flight) return;
        self.rewind_target = null;
        self.composer.focus();
    }

    pub fn confirmRewind(self: *App) void {
        const t = self.rewind_target orelse return;
        const c = self.client orelse return;
        if (self.current.id.len == 0 or self.rewind_in_flight) return;
        self.rewind_in_flight = true;
        c.send(.{ .rewind = .{ .sid = self.current.id, .event_id = t.parent_id, .files = t.files } });
    }

    /// Downloads the session's checkpoint (its exported history).
    pub fn exportCheckpoint(self: *App) void {
        const c = self.client orelse return;
        if (self.current.id.len == 0) return;
        self.session_menu = false;
        c.send(.{ .checkpoint = self.current.id });
    }

    /// The message's context menu (edit from here, copy text).
    pub fn toggleMessageMenu(self: *App, index: ?usize, rect: ui.Rect) void {
        if (index != null and self.message_menu != null and self.message_menu.? == index) {
            self.message_menu = null;
            return;
        }
        self.message_menu = index;
        self.message_menu_rect = rect;
    }

    pub fn submit(self: *App) void {
        const raw = self.draft();
        if (raw.len == 0 and self.attachments.items.len == 0) return;
        if (self.viewingSwarm()) {
            self.setError("This is a read-only view of a swarm session. Go back to the parent to send a prompt.");
            return;
        }
        if (self.demo) {
            self.setError("This is the demo view; run oi-app without --demo to talk to oi.");
            return;
        }
        // `/swarm` is a client command, as in the terminal: it starts (or
        // lists, or stops) background sessions instead of becoming a turn.
        // It works while a turn or a prompt POST is in flight.
        if (raw.len > 0 and parseSwarmCommand(raw) != null) {
            self.handleSwarm(raw);
            return;
        }
        if (self.current.loading) return;
        // A prompt POST is still waiting for its answer. Do not replace its
        // in-flight text with a second one; leave this draft in the box.
        if (self.in_flight != null) return;
        const images = self.encodedAttachments();
        // While POST /session is in flight the old conversation is still in
        // `current`; hold the prompt so it goes to the new session instead
        // of the one being replaced.
        if (self.creating or self.current.id.len == 0) {
            // The session may still be starting. Keep the prompt and send it
            // when POST /session answers instead of dropping it.
            self.pending_text = self.dupApp(raw);
            self.composer.clear();
            self.attachments.clearRetainingCapacity();
            if (!self.creating) self.createSessionNow(self.projectCwd());
            return;
        }
        if (self.current.running or self.queued.items.len > 0) {
            // A turn is running (or an earlier prompt is waiting for a
            // retry): queue this prompt and keep the order.
            if (self.queued.items.len >= 20) {
                self.setError("The queue is full; wait for the running turn to finish.");
                return;
            }
            self.queued.append(self.gpa, .{ .text = self.dupApp(raw), .model = self.dupApp(self.modelForCurrent()), .images = images }) catch {
                self.setError("The prompt could not be queued.");
                return;
            };
            self.composer.clear();
            self.attachments.clearRetainingCapacity();
            self.clearError();
            return;
        }
        self.sendPromptWith(raw, images);
        self.composer.clear();
        self.attachments.clearRetainingCapacity();
    }

    /// The staged images, copied for a queued prompt.
    fn encodedAttachments(self: *App) []const Attachment {
        if (self.attachments.items.len == 0) return &.{};
        return self.appA().dupe(Attachment, self.attachments.items) catch &.{};
    }

    // ---- swarms -----------------------------------------------------------------

    /// `/swarm <task>`, `/swarm`/`/swarm status`, and `/swarm stop <id|all>`.
    fn handleSwarm(self: *App, raw: []const u8) void {
        // Copy first: `raw` points into the composer, which clears below.
        const text = self.gpa.dupe(u8, raw) catch return;
        defer self.gpa.free(text);
        const cmd = parseSwarmCommand(text) orelse return;
        self.composer.clear();
        self.clearError();
        switch (cmd) {
            .start => |task| {
                // A conversation is the swarm's parent. Hold the request
                // while the app makes one, as a first prompt is held.
                if (self.current.id.len == 0 or self.creating) {
                    const copy = self.gpa.dupe(u8, text) catch {
                        self.composer.set(text);
                        self.setError("The swarm could not be queued.");
                        return;
                    };
                    self.pending_swarms.append(self.gpa, copy) catch {
                        self.gpa.free(copy);
                        self.composer.set(text);
                        self.setError("The swarm could not be queued.");
                        return;
                    };
                    if (!self.creating) self.createSessionNow(self.projectCwd());
                    return;
                }
                self.sendSwarm(text, task);
            },
            .status => {
                if (self.current.id.len == 0) {
                    self.addNote("No swarm sessions in this conversation yet (use /swarm <task>).", .info);
                    return;
                }
                self.swarm_status_hint = true;
                self.requestSwarms();
            },
            .stop => |which| {
                if (self.current.id.len == 0) return;
                if (self.client) |c| c.send(.{ .swarm_stop = .{
                    .sid = self.current.id,
                    .id = if (std.mem.eql(u8, which, "all")) "" else which,
                    .all = std.mem.eql(u8, which, "all"),
                } });
            },
        }
    }

    fn sendSwarm(self: *App, raw: []const u8, task: []const u8) void {
        const c = self.client orelse return;
        const sid = self.gpa.dupe(u8, self.current.id) catch return;
        const copy = self.gpa.dupe(u8, raw) catch {
            self.gpa.free(sid);
            return;
        };
        self.swarm_outbox.append(self.gpa, .{ .sid = sid, .raw = copy }) catch {
            self.gpa.free(sid);
            self.gpa.free(copy);
            self.setError("The swarm could not be queued.");
            return;
        };
        c.send(.{ .swarm = .{ .sid = self.current.id, .task = task } });
    }

    fn requestSwarms(self: *App) void {
        const c = self.client orelse return;
        if (self.current.id.len == 0) return;
        c.send(.{ .swarms = .{ .id = self.current.id, .epoch = self.swarm_epoch } });
    }

    fn requestAllSwarms(self: *App) void {
        const c = self.client orelse return;
        c.send(.swarms_all);
    }

    /// Swarms that are queued or running. While this is above zero the app
    /// polls for their state, so their reports appear without a reload.
    pub fn activeSwarms(self: *const App) usize {
        var n: usize = 0;
        for (self.swarms) |s| {
            if (std.mem.eql(u8, s.state, "running") or std.mem.eql(u8, s.state, "queued")) n += 1;
        }
        return n;
    }

    /// Any swarm in the daemon is queued or running (the sidebar's list).
    pub fn anyActiveSwarms(self: *const App) usize {
        var n = self.activeSwarms();
        for (self.sidebar_swarms) |s| {
            if (std.mem.eql(u8, s.state, "running") or std.mem.eql(u8, s.state, "queued")) n += 1;
        }
        return n;
    }

    /// The conversation on screen is a swarm's child session, not a root.
    pub fn viewingSwarm(self: *const App) bool {
        return self.swarm_view_parent.len > 0;
    }

    /// A sidebar row is selected when it is the conversation on screen, or
    /// its parent while a swarm child is being read.
    pub fn sessionSelected(self: *const App, id: []const u8) bool {
        if (std.mem.eql(u8, id, self.current.id)) return true;
        return self.viewingSwarm() and std.mem.eql(u8, id, self.swarm_view_parent);
    }

    fn leaveSwarmView(self: *App) void {
        self.swarm_view_parent = "";
        self.swarm_view_parent_title = "";
        self.swarm_view_label = "";
    }

    /// Switches the conversation to a swarm's child session: its own live
    /// stream (or its recorded history, once it finished), read-only, with
    /// Back returning to the parent.
    pub fn openSwarm(self: *App, s_in: SwarmInfo) void {
        if (s_in.id.len == 0) return;
        if (self.viewingSwarm() and std.mem.eql(u8, s_in.id, self.current.id)) return;
        // Opening resets the swarm list, which owns `s_in`'s strings; copy
        // the fields used below first.
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const s = cloneSwarm(scratch.allocator(), s_in);
        self.show_models = false;
        const parent_id = self.dupApp(if (self.viewingSwarm()) self.swarm_view_parent else self.current.id);
        const parent_title = self.dupApp(if (self.viewingSwarm()) self.swarm_view_parent_title else self.currentTitle());
        self.swarm_view_parent = parent_id;
        self.swarm_view_parent_title = parent_title;
        self.swarm_view_label = self.dupApp(s.description);

        const cwd = if (s.cwd.len > 0) s.cwd else self.project_dir;
        if (self.demo) {
            self.resetSwarms();
            self.resetSession();
            self.current.id = self.dupSession(s.id);
            self.current.title = self.dupSession(s.description);
            self.current.cwd = self.dupSession(cwd);
            self.current.running = std.mem.eql(u8, s.state, "running");
            self.current.loaded = true;
            const a = self.sessionA();
            self.current.items.append(a, .{ .user = .{ .text = self.dupSession(s.description) } }) catch {};
            const body = if (s.report.len > 0) s.report else "Working in the background. Its changes are live in the shared working tree.";
            if (initText(a, body)) |text| {
                self.current.items.append(a, .{ .assistant = .{
                    .text = text,
                    .open = self.current.running,
                } }) catch {};
            } else |_| {}
            if (s.state.len > 0 and !std.mem.eql(u8, s.state, "running") and !std.mem.eql(u8, s.state, "queued")) {
                self.current.items.append(a, .{ .turn = .{
                    .stop = self.dupSession(if (s.stopped) "stopped" else s.stop_reason),
                    .tokens_in = s.tokens_in,
                    .tokens_out = s.tokens_out,
                    .cost = s.cost,
                } }) catch {};
            }
            self.setWindowTitle();
            return;
        }

        self.clearQueue();
        self.resetSession();
        self.resetSwarms();
        self.current.id = self.dupSession(s.id);
        self.current.title = self.dupSession(s.description);
        self.current.cwd = self.dupSession(cwd);
        self.current.running = std.mem.eql(u8, s.state, "running");
        self.current.loading = true;
        self.current.loaded = false;
        self.chosen_model = "";
        self.setWindowTitle();
        self.requestSession(s.id);
    }

    pub fn backToParent(self: *App) void {
        if (!self.viewingSwarm()) return;
        if (self.demo) {
            self.leaveSwarmView();
            self.seedDemo() catch {};
            self.composer.focus();
            return;
        }
        self.selectSession(self.swarm_view_parent);
        self.composer.focus();
    }

    pub fn stopSwarm(self: *App, s: SwarmInfo) void {
        if (self.current.id.len == 0) return;
        // A queued request has no child session yet; its request id works.
        const which = if (s.id.len > 0) s.id else s.request_id;
        if (self.client) |c| c.send(.{ .swarm_stop = .{ .sid = self.current.id, .id = which, .all = false } });
    }

    pub fn stopAllSwarms(self: *App) void {
        if (self.current.id.len == 0) return;
        if (self.client) |c| c.send(.{ .swarm_stop = .{ .sid = self.current.id, .id = "", .all = true } });
    }

    fn addNote(self: *App, text: []const u8, tone: NoteTone) void {
        self.current.items.append(self.sessionA(), .{ .note = .{ .text = self.dupSession(text), .tone = tone } }) catch {};
    }

    fn onSwarm(self: *App, msg: client_mod.Message) void {
        if (self.swarm_outbox.items.len == 0) return;
        const sent = self.swarm_outbox.orderedRemove(0);
        defer {
            self.gpa.free(sent.sid);
            self.gpa.free(sent.raw);
        }
        if (msg.status >= 200 and msg.status < 300) {
            if (std.mem.eql(u8, sent.sid, self.current.id)) self.applySwarms(msg.body);
            // Its row under the parent in the sidebar comes from the
            // daemon-wide list.
            self.requestAllSwarms();
            return;
        }
        if (!std.mem.eql(u8, sent.sid, self.current.id)) return;
        if (self.composer.text().len == 0) self.composer.set(sent.raw);
        if (msg.status == 404) {
            // An older `oi serve` (reused on 4096, or --oi points at one)
            // has no swarm routes yet.
            self.setError("This oi serve has no swarm support; update oi, or pass --oi to a newer build.");
        } else if (msg.status >= 400) {
            self.setStatusError(msg, "The swarm could not start");
        } else {
            self.setError("The swarm could not start; is oi serve running?");
        }
    }

    fn onSwarms(self: *App, msg: client_mod.Message) void {
        if (msg.epoch != self.swarm_epoch) return;
        if (msg.status != 200) {
            // A daemon from before swarm support returns 404: cards and
            // sidebar rows stay empty, without a startup error.
            if (msg.status >= 400 and msg.status != 404) self.setStatusError(msg, "Could not load swarm sessions");
            return;
        }
        self.applySwarms(msg.body);
        if (self.swarm_status_hint) {
            self.swarm_status_hint = false;
            if (self.swarms.len == 0) self.addNote("No swarm sessions in this conversation yet (use /swarm <task>).", .info);
        }
        self.scheduleSwarmPoll();
    }

    fn onSwarmStop(self: *App, msg: client_mod.Message) void {
        if (msg.status < 200 or msg.status >= 300) {
            if (msg.status >= 400) {
                self.setStatusError(msg, "The swarm could not be stopped");
            } else {
                self.setError("The swarm could not be stopped; is oi serve running?");
            }
            return;
        }
        var buf: [96]u8 = undefined;
        const n = blk: {
            const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch break :blk 0;
            defer parsed.deinit();
            break :blk jsonx.int(parsed.value, "stopped");
        };
        const text = if (n == 0)
            "No matching swarm sessions."
        else
            std.fmt.bufPrint(&buf, "Stopping {d} swarm session{s}.", .{ n, if (n == 1) "" else "s" }) catch "Stopping swarm sessions.";
        self.addNote(text, .info);
        self.requestSwarms();
        self.requestAllSwarms();
    }

    /// Replaces the swarm list, keeping each card's expansion. A report that
    /// just arrived opens once so its reply is visible as it lands.
    pub fn applySwarms(self: *App, body: []const u8) void {
        const parsed = std.json.parseFromSlice(Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        const v = parsed.value;
        if (jsonx.get(v, "swarms") == null and jsonx.get(v, "queued") == null) return;

        const Keep = struct { request_id: []u8, expanded: bool, had_report: bool };
        var keep: std.ArrayList(Keep) = .empty;
        defer {
            for (keep.items) |k| self.gpa.free(k.request_id);
            keep.deinit(self.gpa);
        }
        for (self.swarms) |s| {
            const rid = self.gpa.dupe(u8, s.request_id) catch continue;
            keep.append(self.gpa, .{ .request_id = rid, .expanded = s.expanded, .had_report = s.report.len > 0 }) catch self.gpa.free(rid);
        }

        self.swarm_arena.deinit();
        self.swarm_arena = .init(self.gpa);
        const a = self.swarmA();
        var out: std.ArrayList(SwarmInfo) = .empty;
        for (jsonx.array(v, "swarms")) |e| {
            var info = swarmFromJson(a, e);
            var known = false;
            for (keep.items) |k| {
                if (!std.mem.eql(u8, k.request_id, info.request_id)) continue;
                known = true;
                info.expanded = k.expanded or (!k.had_report and info.report.len > 0);
            }
            // A report seen for the first time (on a fresh list or a start)
            // opens, so the reply is visible where it lands.
            if (!known and info.report.len > 0) info.expanded = true;
            out.append(a, info) catch break;
        }
        for (jsonx.array(v, "queued")) |q| {
            out.append(a, queuedSwarmFromJson(a, q)) catch break;
        }
        self.swarms = out.items;
    }

    fn onAllSwarms(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) {
            // A daemon from before swarm support has no /swarms: the app
            // still works, without sidebar rows.
            if (msg.status >= 400 and msg.status != 404) self.setStatusError(msg, "Could not load swarm sessions");
            return;
        }
        self.applyAllSwarms(msg.body);
        self.scheduleSwarmPoll();
    }

    /// Every swarm in the daemon, for the sidebar's rows under a parent.
    pub fn applyAllSwarms(self: *App, body: []const u8) void {
        const parsed = std.json.parseFromSlice(Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        const v = parsed.value;
        if (jsonx.get(v, "swarms") == null and jsonx.get(v, "queued") == null) return;
        self.sidebar_swarm_arena.deinit();
        self.sidebar_swarm_arena = .init(self.gpa);
        const a = self.sidebarSwarmA();
        var out: std.ArrayList(SwarmInfo) = .empty;
        for (jsonx.array(v, "swarms")) |e| {
            out.append(a, swarmFromJson(a, e)) catch break;
        }
        for (jsonx.array(v, "queued")) |q| {
            out.append(a, queuedSwarmFromJson(a, q)) catch break;
        }
        self.sidebar_swarms = out.items;
    }

    fn scheduleSwarmPoll(self: *App) void {
        if (self.swarm_poll_scheduled or self.window == null) return;
        if (self.anyActiveSwarms() == 0) return;
        self.swarm_poll_scheduled = true;
        nanoui.App.after(1200, self, swarmPoll);
    }

    fn swarmPoll(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx orelse return));
        self.swarm_poll_scheduled = false;
        if (self.window == null) return;
        if (self.anyActiveSwarms() == 0) return;
        const c = self.client orelse return;
        if (!self.viewingSwarm() and self.current.id.len > 0) {
            c.send(.{ .swarms = .{ .id = self.current.id, .epoch = self.swarm_epoch } });
        }
        c.send(.swarms_all);
        // The answers schedule the next tick only while a swarm still runs.
        self.scheduleSwarmPoll();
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
        self.sendPromptWith(next.text, next.images);
    }

    fn requestSession(self: *App, id: []const u8) void {
        const c = self.client orelse return;
        self.pending_session_loads += 1;
        c.send(.{ .session = .{ .id = id, .epoch = self.prompt_epoch } });
    }

    /// Sends a prompt as a turn on the current session.
    fn sendPrompt(self: *App, text: []const u8) void {
        self.sendPromptWith(text, &.{});
    }

    fn sendPromptWith(self: *App, text: []const u8, images: []const Attachment) void {
        const c = self.client orelse return;
        if (self.current.id.len == 0 or self.in_flight != null) return;
        const sid = self.dupSession(self.current.id);
        const copy = self.dupSession(text);
        self.current.items.append(self.sessionA(), .{ .user = .{ .text = copy, .images = images.len } }) catch {};
        self.current.running = true;
        self.current.loaded = true;
        self.prompt_epoch +%= 1;
        self.clearError();
        const images_copy = self.appA().dupe(Attachment, images) catch &.{};
        // Keep the sent prompt in the session arena so a 409 can put the
        // exact text and model back at the front of the queue.
        self.in_flight = .{ .text = copy, .model = self.dupSession(self.modelForCurrent()), .images = images_copy };
        const model = self.modelForCurrent();
        const effort = self.effortForCurrent();
        const fast = self.fastForCurrent();
        const payloads = self.gpa.alloc(client_mod.ImagePayload, images.len) catch return;
        defer self.gpa.free(payloads);
        for (images, 0..) |im, i| payloads[i] = .{ .media_type = im.media_type, .data = im.data };
        const effort_copy = self.dupSession(effort);
        c.send(.{ .prompt = .{
            .sid = sid,
            .text = copy,
            .model = model,
            .effort = effort_copy,
            .fast = fast,
            .images = payloads,
        } });
        self.pending_text = "";
    }

    /// The effort the next prompt goes out with ("": the configured one).
    pub fn effortForCurrent(self: *App) []const u8 {
        if (self.chosen_effort.len == 0) return "";
        const levels = self.effortsForCurrent();
        if (levels.len == 0) return self.chosen_effort;
        for (levels) |l| if (std.mem.eql(u8, l, self.chosen_effort)) return self.chosen_effort;
        return levels[levels.len - 1];
    }

    pub fn fastForCurrent(self: *App) bool {
        if (!self.modelSupportsFast(self.modelForCurrent())) return false;
        return self.chosen_fast;
    }

    pub fn modelSupportsFast(self: *const App, id: []const u8) bool {
        for (self.models) |m| if (std.mem.eql(u8, m.id, id)) return m.fast;
        return false;
    }

    /// The effort levels the current model accepts (empty: it does not
    /// reason; `any_effort` when the server sent `null` or omitted it).
    pub fn effortsForCurrent(self: *App) []const []const u8 {
        const m = self.currentModel() orelse return any_effort;
        if (!m.reports_efforts) return any_effort;
        return m.efforts;
    }

    pub const any_effort: []const []const u8 = &.{ "low", "medium", "high", "xhigh", "max" };

    pub fn currentModel(self: *const App) ?ModelInfo {
        for (self.models) |m| if (std.mem.eql(u8, m.id, self.modelForCurrent())) return m;
        return null;
    }

    pub fn chooseEffort(self: *App, level: []const u8) void {
        self.chosen_effort = self.dupApp(level);
    }

    pub fn chooseFast(self: *App, on: bool) void {
        self.chosen_fast = on;
    }

    /// Adds or removes a model from the favorites, kept across sessions.
    pub fn toggleFavorite(self: *App, id: []const u8) void {
        for (self.favorites.items, 0..) |f, i| {
            if (std.mem.eql(u8, f, id)) {
                self.gpa.free(self.favorites.orderedRemove(i));
                return;
            }
        }
        const copy = self.gpa.dupe(u8, id) catch return;
        self.favorites.append(self.gpa, copy) catch self.gpa.free(copy);
    }

    pub fn isFavorite(self: *const App, id: []const u8) bool {
        for (self.favorites.items) |f| if (std.mem.eql(u8, f, id)) return true;
        return false;
    }

    /// The models of a picker tab, in the server's order, allocated in
    /// `a` (callers in a view pass the frame allocator).
    pub fn modelsForTab(self: *App, a: Allocator, tab: ModelTab, query: []const u8) []const ModelInfo {
        const q = std.mem.trim(u8, query, " \t\r\n");
        var out: std.ArrayList(ModelInfo) = .empty;
        if (q.len > 0) {
            // Searching looks through every provider, connected first.
            var rest: std.ArrayList(ModelInfo) = .empty;
            for (self.models) |m| {
                if (!containsIgnoreCase(m.name, q) and !containsIgnoreCase(m.id, q)) continue;
                if (m.connected) out.append(a, m) catch {} else rest.append(a, m) catch {};
            }
            for (rest.items) |m| out.append(a, m) catch {};
            return out.items;
        }
        switch (tab) {
            .favorites => {
                for (self.favorites.items) |id| {
                    for (self.models) |m| if (std.mem.eql(u8, m.id, id)) {
                        out.append(a, m) catch {};
                    };
                }
            },
            .provider => |pid| {
                for (self.models) |m| if (std.mem.eql(u8, m.provider_id, pid)) {
                    out.append(a, m) catch {};
                };
            },
        }
        return out.items;
    }

    /// The picker's rail: providers with credentials first, in the server's
    /// order, allocated in `a`.
    pub fn providers(self: *App, a: Allocator) []const Provider {
        var seen: std.ArrayList(Provider) = .empty;
        var out: std.ArrayList(Provider) = .empty;
        for (self.models) |m| {
            var found = false;
            for (seen.items) |*p| {
                if (std.mem.eql(u8, p.id, m.provider_id)) {
                    p.connected = p.connected or m.connected;
                    found = true;
                }
            }
            if (found) continue;
            seen.append(a, .{ .id = m.provider_id, .name = m.provider, .connected = m.connected }) catch {};
        }
        for (seen.items) |p| if (p.connected) {
            out.append(a, p) catch {};
        };
        for (seen.items) |p| if (!p.connected) {
            out.append(a, p) catch {};
        };
        return out.items;
    }

    pub fn toggleModels(self: *App) void {
        self.show_models = !self.show_models;
        if (self.show_models) {
            self.model_search.clear();
            self.model_search.focus();
            // Open on the favorites when there are any, else on the current
            // model's provider.
            if (self.favorites.items.len > 0) {
                self.model_tab = .favorites;
            } else if (self.currentModel()) |m| {
                self.model_tab = .{ .provider = self.dupApp(m.provider_id) };
            } else {
                var scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch.deinit();
                const list = self.providers(scratch.allocator());
                if (list.len > 0) self.model_tab = .{ .provider = self.dupApp(list[0].id) };
            }
        } else {
            self.composer.focus();
        }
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
        if (self.viewingSwarm()) {
            if (self.swarm_view_label.len > 0) return self.swarm_view_label;
            return "Swarm session";
        }
        if (self.drafting or self.creating) return "New session";
        if (self.current.title.len > 0) return self.current.title;
        if (self.current.id.len > 0) return "New conversation";
        return "New session";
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

    /// Wall-clock time in nanoseconds, with a fixed epoch when the app was
    /// built with no `Io` (as unit tests do with `undefined`).
    pub fn nowNs(self: *const App) i64 {
        if (@intFromPtr(self.io.vtable) == 0) return demo_epoch_ns;
        return @intCast(Io.Timestamp.now(self.io, .real).nanoseconds);
    }

    pub fn queuedCount(self: *const App) usize {
        return self.queued.items.len;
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
        if (self.viewingSwarm()) return false;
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

    fn dupApp(self: *App, s: anytype) @TypeOf(s) {
        const Child = std.meta.Child(@TypeOf(s));
        return self.appA().dupe(Child, s) catch s;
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
            .projects => self.onProjects(msg),
            .add_project => self.onProjectChanged(msg, "Could not add the project"),
            .remove_project => self.onProjectChanged(msg, "Could not remove the project"),
            .models => self.onModels(msg),
            .commands => self.onCommands(msg),
            .permissions => self.onPermissions(msg),
            .session => self.onSession(msg),
            .create => self.onCreate(msg),
            .prompt => self.onPrompt(msg),
            .rewind => self.onRewind(msg),
            .checkpoint => self.onCheckpoint(msg),
            .swarm => self.onSwarm(msg),
            .swarms => self.onSwarms(msg),
            .swarms_all => self.onAllSwarms(msg),
            .swarm_stop => self.onSwarmStop(msg),
            .cancel => self.onCancel(msg),
            .answer => if (msg.status >= 400) {
                self.setStatusError(msg, "The approval could not be recorded");
                // The card was removed optimistically; ask for the server's
                // open approvals again so it can be answered once more.
                c.send(.permissions);
            },
            .sse_open => self.onSseOpen(),
            .sse_error => {
                // A reconnect is automatic. During startup the daemon may
                // not be ready yet: the footer shows that, without a toast
                // that would flash on every launch. A live stream that
                // drops is worth telling.
                const was_live = self.connection == .live;
                self.connection = .offline;
                if (was_live and self.current.id.len == 0 and !self.creating) {
                    self.setError("Lost the connection to oi serve; reconnecting…");
                }
            },
            .event => self.onEvent(msg.tag, msg.body),
        }
    }

    pub fn onHealth(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) {
            // The daemon may still be coming up, and the SSE stream retries
            // on its own; the footer already says offline. A toast here
            // would flash on every launch for a transient miss.
            self.connection = .offline;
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
            c.send(.projects);
            c.send(.models);
            c.send(.commands);
            c.send(.permissions);
            c.send(.swarms_all);
        }
        if (self.current.id.len > 0 and self.current.loaded) {
            self.requestSwarms();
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
                .created_ns = jsonx.int(v, "created_ns"),
                .running = jsonx.boolean(v, "running"),
            }) catch break;
        }
        self.sessions = out.items;
        if (self.current.id.len == 0 and !self.creating and !self.drafting) {
            if (self.sessions.len > 0) {
                self.selectSession(self.sessions[0].id);
            } else if (!self.demo) {
                self.startDraft("");
            }
        }
        // The refresh after turn_end races with the history load it also
        // starts: let that load refresh first, then send a queued prompt.
        if (self.pending_session_loads == 0) self.flushQueue();
    }

    /// `/project`: the directories sessions ran in plus the added ones,
    /// most recently used first, and where a session starts by default.
    fn onProjects(self: *App, msg: client_mod.Message) void {
        if (msg.status != 200) {
            if (msg.status >= 400 and msg.status != 404) self.setStatusError(msg, "Could not load projects");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch return;
        defer parsed.deinit();
        self.resetProjects();
        const list = jsonx.array(parsed.value, "projects");
        const a = self.projects_arena.allocator();
        var out: std.ArrayList(ProjectInfo) = .empty;
        for (list) |v| {
            out.append(a, .{
                .path = dup(a, jsonx.str(v, "path")),
                .name = dup(a, jsonx.str(v, "name")),
                .sessions = jsonx.int(v, "sessions"),
                .last_ns = jsonx.int(v, "last_ns"),
            }) catch break;
        }
        self.projects = out.items;
        self.default_cwd = self.dupApp(jsonx.str(parsed.value, "default"));
        self.home_dir = self.dupApp(jsonx.str(parsed.value, "home"));
    }

    fn onProjectChanged(self: *App, msg: client_mod.Message, fallback: []const u8) void {
        if (msg.status >= 400) {
            self.setStatusError(msg, fallback);
            return;
        }
        if (self.client) |c| c.send(.projects);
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
            const provider_id = jsonx.str(v, "provider");
            const raw_efforts = jsonx.get(v, "efforts");
            const reports = if (raw_efforts) |re| re != .null else false;
            var efforts: std.ArrayList([]const u8) = .empty;
            for (jsonx.array(v, "efforts")) |e| {
                const level = jsonx.string(e);
                if (level.len > 0) efforts.append(a, dup(a, level)) catch {};
            }
            out.append(a, .{
                .id = dup(a, jsonx.str(v, "id")),
                .name = dup(a, jsonx.str(v, "name")),
                .provider = dup(a, providerName(provider_id, jsonx.str(v, "provider_name"), a)),
                .provider_id = dup(a, provider_id),
                .connected = jsonx.boolean(v, "connected"),
                .efforts = efforts.items,
                .reports_efforts = reports,
                .fast = jsonx.boolean(v, "fast"),
            }) catch break;
        }
        self.models = out.items;
        self.default_model = dup(a, jsonx.str(parsed.value, "current"));
        self.default_effort = self.dupApp(jsonx.str(parsed.value, "effort"));
        self.default_fast = jsonx.boolean(parsed.value, "fast");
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
            const name = jsonx.str(v, "name");
            // `/swarm` is a client command, as in the terminal; it is not a
            // prompt template and is always shown with this description.
            if (std.mem.eql(u8, name, "swarm")) continue;
            out.append(a, .{
                .name = dup(a, name),
                .description = dup(a, jsonx.str(v, "description")),
            }) catch break;
        }
        out.append(a, .{
            .name = "swarm",
            .description = "Start a temporary parallel session here, list them, or stop one",
        }) catch {};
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
        self.drafting = false;
        defer self.creating_cwd = "";
        if (msg.status < 200 or msg.status >= 300) {
            self.restorePendingText();
            self.restorePendingSwarms();
            self.setStatusError(msg, "Could not create a session");
            return;
        }
        const parsed = std.json.parseFromSlice(Value, self.gpa, msg.body, .{}) catch {
            self.restorePendingText();
            self.restorePendingSwarms();
            self.setError("oi created a session but the app could not read its id.");
            return;
        };
        defer parsed.deinit();
        const id = jsonx.str(parsed.value, "id");
        if (id.len == 0) {
            self.restorePendingText();
            self.restorePendingSwarms();
            self.setError("oi created a session without an id.");
            return;
        }
        self.clearQueue();
        self.resetSession();
        self.resetSwarms();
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
        // `/swarm` requests typed before the session existed start now.
        while (self.pending_swarms.items.len > 0) {
            const raw = self.pending_swarms.orderedRemove(0);
            defer self.gpa.free(raw);
            if (parseSwarmCommand(raw)) |cmd| switch (cmd) {
                .start => |task| self.sendSwarm(raw, task),
                else => {},
            };
        }
    }

    fn restorePendingSwarms(self: *App) void {
        if (self.pending_swarms.items.len == 0) return;
        if (self.composer.text().len > 0) _ = self.composer.insert(self.composer.text().len, "\n");
        for (self.pending_swarms.items) |raw| {
            _ = self.composer.insert(self.composer.text().len, raw);
            _ = self.composer.insert(self.composer.text().len, "\n");
            self.gpa.free(raw);
        }
        self.pending_swarms.clearRetainingCapacity();
        if (self.composer.text().len > 0) {
            const end = self.composer.text().len;
            self.composer.remove(end - 1, end);
        }
        self.composer.focus();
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
                .images = self.dupApp(sent.images),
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
        if (self.attachments.items.len == 0) self.restoreImages(sent.images);
        self.setStatusError(msg, "The turn could not start");
    }

    fn clearQueue(self: *App) void {
        self.queued.clearRetainingCapacity();
        // A pending prompt belongs to the session it was sent to; its
        // answer is no longer relevant once the app moves elsewhere.
        self.in_flight = null;
    }

    /// When a sent prompt cannot start, its staged images go back to the
    /// composer with its text.
    fn restoreImages(self: *App, images: []const Attachment) void {
        for (images) |im| self.attachments.append(self.gpa, im) catch {};
    }

    fn onRewind(self: *App, msg: client_mod.Message) void {
        self.rewind_in_flight = false;
        const target = self.rewind_target;
        self.rewind_target = null;
        if (msg.status < 200 or msg.status >= 300) {
            if (msg.status >= 400) self.setStatusError(msg, "Could not rewind") else self.setError("Could not rewind; is oi serve running?");
            return;
        }
        if (target) |t| {
            if (self.composer.text().len == 0) self.composer.set(t.text);
            self.composer.focus();
        }
        const c = self.client orelse return;
        if (self.current.id.len > 0) {
            c.send(.sessions);
            self.requestSwarms();
            self.requestSession(self.current.id);
        }
    }

    fn onCheckpoint(self: *App, msg: client_mod.Message) void {
        if (msg.status < 200 or msg.status >= 300) {
            if (msg.status >= 400) self.setStatusError(msg, "Could not export the checkpoint") else self.setError("Could not export the checkpoint; is oi serve running?");
            return;
        }
        if (self.saveCheckpoint(msg.body)) |path| {
            const note = std.fmt.allocPrint(self.sessionA(), "Checkpoint exported to {s}", .{path}) catch "Checkpoint exported.";
            self.addNote(note, .info);
        } else {
            self.setError("The checkpoint could not be written.");
        }
    }

    /// Writes a checkpoint to a file the user picks. Null when cancelled.
    fn saveCheckpoint(self: *App, body: []const u8) ?[]const u8 {
        var buf: [128]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "oi-{s}.json", .{if (self.current.id.len > 0) self.current.id else "session"}) catch "oi-session.json";
        const picked = nanoui.dialog.save(self.gpa, .{ .name = name, .extensions = &.{"json"} }) catch return null;
        const path = picked orelse return null;
        defer self.gpa.free(path);
        const file = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return null;
        defer file.close(self.io);
        file.writeStreamingAll(self.io, body) catch return null;
        return self.sessionA().dupe(u8, path) catch null;
    }

    fn onCancel(self: *App, msg: client_mod.Message) void {
        if (msg.status == 409) {
            // The server has nothing to cancel: the stream's turn_end was
            // missed (or the turn finished between the button and POST).
            // Leaving the UI stuck on "working" is worse than clearing it.
            self.current.running = false;
            self.setError("No turn is running on this session.");
            if (self.viewingSwarm()) self.requestSession(self.current.id);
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
        const agent = jsonx.str(v, "agent");

        // A swarm started or ended in this daemon (also from another
        // client): refresh the sidebar's rows under its parent.
        if ((std.mem.eql(u8, kind, "agent_start") or std.mem.eql(u8, kind, "agent_end")) and
            std.mem.eql(u8, agent, "swarm")) self.requestAllSwarms();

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
                // Fetch the swarm list first, so a swarm's report arriving
                // with this reload is recognized as a card, not a duplicate.
                self.requestSwarms();
                if (self.client) |c| {
                    c.send(.sessions);
                    self.requestSession(sid);
                }
            } else {
                if (self.client) |c| c.send(.sessions);
            }
            return;
        }

        // A viewed swarm child emits agent_start/agent_end instead of
        // turn_start/turn_end. Its history is reloaded at the end so the
        // final report and tool results are complete.
        if (self.viewingSwarm() and std.mem.eql(u8, sid, self.current.id)) {
            if (std.mem.eql(u8, kind, "agent_start")) {
                self.current.running = true;
                return;
            }
            if (std.mem.eql(u8, kind, "agent_end")) {
                self.current.running = false;
                if (self.client != null) self.requestSession(sid);
                return;
            }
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
            var shown = ToolInput{};
            if (jsonx.str(v, "raw").len > 0) {
                const raw = std.json.parseFromSlice(Value, self.gpa, jsonx.str(v, "raw"), .{}) catch null;
                if (raw) |r| {
                    defer r.deinit();
                    if (preview.len == 0) preview = self.dupSession(jsonx.toolPreview(a, name, r.value));
                    shown = toolInput(a, name, r.value);
                }
            }
            self.current.items.append(a, .{ .tool = .{
                .id = id,
                .name = name,
                .preview = preview,
                .input_label = shown.label,
                .input_text = shown.text,
                .input_diff = shown.diff,
            } }) catch {};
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
                if (jsonx.str(v, "child").len > 0) t.child = self.dupSession(jsonx.str(v, "child"));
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
        if (self.viewingSwarm() and std.mem.eql(u8, sid, self.swarm_view_parent)) {
            self.swarm_view_parent_title = self.dupApp(title);
        }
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
        for (path, 0..) |ev, idx| {
            const kind = jsonx.str(ev, "kind");
            const payload = jsonx.get(ev, "payload") orelse continue;
            if (std.mem.eql(u8, kind, "user")) {
                const text = jsonx.str(payload, "text");
                if (text.len > 0) {
                    var images: usize = 0;
                    for (jsonx.array(payload, "blocks")) |blk| {
                        if (std.mem.eql(u8, jsonx.str(blk, "type"), "image")) images += 1;
                    }
                    self.current.items.append(a, .{ .user = .{
                        .text = dup(a, text),
                        .images = images,
                        .event_id = dup(a, jsonx.str(ev, "id")),
                        .parent_id = if (idx > 0) dup(a, jsonx.str(path[idx - 1], "id")) else "",
                    } }) catch {};
                }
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
                    const shown = toolInput(a, name, input);
                    self.current.items.append(a, .{ .tool = .{
                        .id = id,
                        .name = name,
                        .preview = dup(a, jsonx.toolPreview(a, name, input)),
                        .input_label = shown.label,
                        .input_text = shown.text,
                        .input_diff = shown.diff,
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
                    if (jsonx.str(payload, "child").len > 0) t.child = dup(a, jsonx.str(payload, "child"));
                    if (t.is_error) t.expanded = true;
                }
            } else if (std.mem.eql(u8, kind, "compaction")) {
                self.current.items.append(a, .{ .note = .{ .text = "Earlier messages were summarized to free up context.", .tone = .info } }) catch {};
            } else if (std.mem.eql(u8, kind, "agent_report")) {
                // A live swarm's report is kept in its own card, which the
                // swarm list owns and updates as it runs. A swarm from an
                // earlier process has no card, so its report stays a note.
                if (std.mem.eql(u8, jsonx.str(payload, "agent"), "swarm")) {
                    const agent_id = jsonx.str(payload, "agent_id");
                    var live = false;
                    for (self.swarms) |s| {
                        if (s.id.len > 0 and std.mem.eql(u8, s.id, agent_id)) {
                            live = true;
                            break;
                        }
                    }
                    if (live) continue;
                    const report = jsonx.stripTaint(jsonx.str(payload, "report"));
                    const desc = jsonx.str(payload, "description");
                    const summary = if (desc.len > 0)
                        std.fmt.allocPrint(a, "Swarm finished · {s}: {s}", .{ desc, jsonx.firstLine(report, 200) }) catch report
                    else
                        std.fmt.allocPrint(a, "Swarm finished: {s}", .{jsonx.firstLine(report, 200)}) catch report;
                    self.current.items.append(a, .{ .note = .{ .text = dup(a, summary), .tone = .info } }) catch {};
                    continue;
                }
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
        self.resetProjects();
        self.resetModels();
        self.resetCommands();
        self.resetPermissions();
        self.resetSession();
        self.resetSwarms();
        const a = self.appA();
        const website = try std.fmt.allocPrint(a, "{s}/website", .{self.project_dir});
        const now = self.nowNs();
        const sessions = try a.alloc(SessionInfo, 3);
        sessions[0] = .{ .id = "s_demo_native", .title = "Native app client with nanoui", .cwd = self.project_dir, .events = 18, .created_ns = now - 3 * std.time.ns_per_hour, .running = false };
        sessions[1] = .{ .id = "s_demo_swarm", .title = "Review the swarm integration", .cwd = self.project_dir, .events = 42, .created_ns = now - 26 * std.time.ns_per_hour, .running = false };
        sessions[2] = .{ .id = "s_demo_site", .title = "Polish the docs site", .cwd = website, .events = 9, .created_ns = now - 3 * std.time.ns_per_day, .running = false };
        self.sessions = sessions;
        const projects = try a.alloc(ProjectInfo, 2);
        projects[0] = .{ .path = self.project_dir, .name = "app", .sessions = 2, .last_ns = now };
        projects[1] = .{ .path = website, .name = "website", .sessions = 1, .last_ns = now - 3 * std.time.ns_per_day };
        self.projects = projects;
        self.default_cwd = self.project_dir;
        self.models = try a.alloc(ModelInfo, 5);
        self.models[0] = .{
            .id = "anthropic/claude-opus-5-5",
            .name = "Claude Opus 5.5",
            .provider = "Anthropic",
            .provider_id = "anthropic",
            .connected = true,
            .efforts = try a.dupe([]const u8, &.{ "low", "medium", "high", "xhigh", "max" }),
            .fast = true,
        };
        self.models[1] = .{ .id = "anthropic/claude-sonnet-5-5", .name = "Claude Sonnet 5.5", .provider = "Anthropic", .provider_id = "anthropic", .connected = true, .reports_efforts = true, .efforts = &.{} };
        self.models[2] = .{ .id = "openai/gpt-6.2-sol", .name = "GPT-6.2 Sol", .provider = "OpenAI", .provider_id = "openai", .connected = true, .efforts = try a.dupe([]const u8, &.{ "low", "medium", "high" }) };
        self.models[3] = .{ .id = "google/gemini-pro-latest", .name = "Gemini Pro", .provider = "Google", .provider_id = "google", .connected = true };
        self.models[4] = .{ .id = "opencode/claude-opus-5-5", .name = "Claude Opus 5.5", .provider = "OpenCode", .provider_id = "opencode", .connected = false };
        self.default_model = self.models[0].id;
        for (self.favorites.items) |f| self.gpa.free(f);
        self.favorites.clearRetainingCapacity();
        try self.favorites.append(self.gpa, try self.gpa.dupe(u8, self.models[0].id));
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
        try self.current.items.append(sa, .{ .user = .{ .text = "Add a native app client for oi. Keep the TUI and web UI, and make the app talk to oi serve.", .event_id = "e_user_1", .parent_id = "e_0" } });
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
                \\- [x] Align the shell and timeline with the web client
                \\- [ ] Verify task lists in markdown
                \\
                \\The TUI and web UI stay as they are.
            ),
        } });
        try self.current.items.append(sa, .{ .tool = .{
            .id = "t_demo_1",
            .name = "bash",
            .preview = "git status --short",
            .input_label = "command",
            .input_text = "git status --short",
            .done = true,
            .output = try initText(sa, " M src/subagent.zig\n M src/cli/tui.zig\n"),
        } });
        try self.current.items.append(sa, .{ .tool = .{
            .id = "t_demo_2",
            .name = "edit",
            .preview = "app/src/view.zig",
            .input_label = "app/src/view.zig",
            .input_text = "- const mark = ui.div(c).size(28, 28).rounded(8).bg(look.theme.text).center();\n+ const mark = ui.div(c).size(28, 28).rounded(8).bg(look.solid).center();",
            .input_diff = true,
            .done = true,
            .output = try initText(sa, "The file was edited.\n"),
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
        // Two swarms: a finished one with its report, and one still running.
        const demo_swarms =
            \\{"swarms":[
            \\{"id":"s_demo_swarm_a","request_id":"q_demo_a","parent_session_id":"s_demo_native","state":"done","description":"Review the conflict resolver in src/subagent.zig","report":"The resolver runs one per file, cancels a writer that arrives while it owns the path, and leaves conflict markers in place when it cannot merge.\n\nNo changes were needed.","footer":"1.8k in · 420 out","stop_reason":"end_turn","delivered":true,"tokens_in":1840,"tokens_out":420,"cost_usd":0.08},
            \\{"id":"s_demo_swarm_b","request_id":"q_demo_b","parent_session_id":"s_demo_native","state":"running","description":"Add an HTTP route for swarm sessions"}
            \\],"queued":[]}
        ;
        self.applySwarms(demo_swarms);
        self.applyAllSwarms(demo_swarms);
        self.setWindowTitle();
    }
};

fn commandMatches(name: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (name.len < query.len) return false;
    return std.ascii.startsWithIgnoreCase(name, query) or containsIgnoreCase(name, query);
}

/// What a tool call's body shows, as the web client's `toolInput` does.
pub const ToolInput = struct {
    label: []const u8 = "",
    text: []const u8 = "",
    diff: bool = false,
};

pub fn toolInput(a: Allocator, name: []const u8, input: Value) ToolInput {
    const en = std.mem.eql;
    if (en(u8, name, "bash")) return .{ .label = "command", .text = jsonx.str(input, "command") };
    if (en(u8, name, "write")) {
        const path = jsonx.str(input, "path");
        return .{ .label = if (path.len > 0) path else "content", .text = jsonx.str(input, "content") };
    }
    if (en(u8, name, "edit")) {
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, jsonx.str(input, "old_string"), '\n');
        while (lines.next()) |l| {
            out.appendSlice(a, "-") catch {};
            out.appendSlice(a, l) catch {};
            out.append(a, '\n') catch {};
        }
        lines = std.mem.splitScalar(u8, jsonx.str(input, "new_string"), '\n');
        while (lines.next()) |l| {
            out.appendSlice(a, "+") catch {};
            out.appendSlice(a, l) catch {};
            out.append(a, '\n') catch {};
        }
        if (out.items.len > 0) _ = out.pop();
        const path = jsonx.str(input, "path");
        return .{ .label = if (path.len > 0) path else "edit", .text = out.items, .diff = true };
    }
    if (en(u8, name, "codemode")) return .{ .label = "code", .text = jsonx.str(input, "code") };
    if (en(u8, name, "agent")) {
        const task = jsonx.str(input, "task");
        return .{ .label = "task", .text = if (task.len > 0) task else jsonx.str(input, "message") };
    }
    if (en(u8, name, "read") or en(u8, name, "glob") or en(u8, name, "grep") or en(u8, name, "web_fetch") or en(u8, name, "web_search")) return .{};
    // Any other tool: its input as JSON, when it has any.
    const keys = switch (input) {
        .object => |o| o.count(),
        else => 0,
    };
    if (keys == 0) return .{};
    const pretty = std.json.Stringify.valueAlloc(a, input, .{ .whitespace = .indent_2 }) catch return .{};
    return .{ .label = "input", .text = pretty };
}

/// For providers the catalog knows only by id (subscriptions, local servers).
fn providerName(id: []const u8, from_server: []const u8, a: Allocator) []const u8 {
    if (from_server.len > 0 and !std.mem.eql(u8, from_server, id)) return dup(a, from_server);
    const known = [_]struct { id: []const u8, name: []const u8 }{
        .{ .id = "codex", .name = "ChatGPT" },
        .{ .id = "grok", .name = "Grok" },
        .{ .id = "ollama", .name = "Ollama" },
        .{ .id = "lmstudio", .name = "LM Studio" },
    };
    for (known) |k| if (std.mem.eql(u8, id, k.id)) return dup(a, k.name);
    // A readable form of the id: `some-provider` → `Some Provider`.
    var out: std.ArrayList(u8) = .empty;
    var upper_next = true;
    for (id) |ch| {
        if (ch == '-' or ch == '_') {
            upper_next = true;
            out.append(a, ' ') catch return dup(a, id);
            continue;
        }
        out.append(a, if (upper_next) std.ascii.toUpper(ch) else ch) catch return dup(a, id);
        upper_next = false;
    }
    if (out.items.len == 0) return dup(a, id);
    return out.items;
}

/// `created_ns` as the sidebar shows it: now, 5m, 3h, 2d, or a date.
pub fn relativeTime(now_ns: i64, created_ns: i64) []const u8 {
    if (created_ns <= 0) return "";
    const s = @divTrunc(now_ns - created_ns, std.time.ns_per_s);
    if (s < 60) return "now";
    if (s < 3600) return "m";
    if (s < 86400) return "h";
    if (s < 86400 * 30) return "d";
    return "date";
}

/// The sidebar's relative time with its number, in `buf`.
pub fn relativeTimeBuf(buf: []u8, now_ns: i64, created_ns: i64) []const u8 {
    if (created_ns <= 0) return "";
    const s = @max(0, @divTrunc(now_ns - created_ns, std.time.ns_per_s));
    if (s < 60) return "now";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}m", .{@divTrunc(s, 60)}) catch "";
    if (s < 86400) return std.fmt.bufPrint(buf, "{d}h", .{@divTrunc(s, 3600)}) catch "";
    if (s < 86400 * 30) return std.fmt.bufPrint(buf, "{d}d", .{@divTrunc(s, 86400)}) catch "";
    return dateLabel(buf, created_ns);
}

/// `Mar 5` for a session older than a month.
fn dateLabel(buf: []u8, ns: i64) []const u8 {
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(@divTrunc(ns, std.time.ns_per_s)) };
    const day = epoch.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month = names[@min(11, md.month.numeric() - 1)];
    return std.fmt.bufPrint(buf, "{s} {d}", .{ month, md.day_index + 1 }) catch "";
}

/// `1.2k` for a token count, `843` below a thousand.
pub fn compactNumber(buf: []u8, n: i64) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d}", .{n}) catch "";
    if (n < 10000) return std.fmt.bufPrint(buf, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000.0}) catch "";
    if (n < 1_000_000) return std.fmt.bufPrint(buf, "{d}k", .{@divTrunc(n, 1000)}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0}) catch "";
}

/// `/swarm` is handled by the client, as `/swarm` is in the terminal: a
/// task starts a parallel session, no argument lists this session's swarms,
/// and `stop <id|all>` cancels them. A word that merely starts with
/// "/swarm" (such as "/swarmy") is an ordinary prompt.
pub fn parseSwarmCommand(text: []const u8) ?SwarmCommand {
    const prefix = "/swarm";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    if (text.len > prefix.len and !std.ascii.isWhitespace(text[prefix.len])) return null;
    const rest = std.mem.trim(u8, text[prefix.len..], " \t\r\n");
    if (rest.len == 0 or std.mem.eql(u8, rest, "status")) return .status;
    if (std.mem.eql(u8, rest, "stop")) return .{ .stop = "all" };
    if (std.mem.startsWith(u8, rest, "stop ")) {
        const which = std.mem.trim(u8, rest[5..], " \t\r\n");
        return .{ .stop = if (which.len > 0) which else "all" };
    }
    return .{ .start = rest };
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

/// A fixed clock for tests that pass no `Io`.
const demo_epoch_ns: i64 = 1_790_000_000 * std.time.ns_per_s;

fn initText(a: Allocator, text: []const u8) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text);
    return out;
}

fn dup(a: Allocator, s: []const u8) []const u8 {
    return a.dupe(u8, s) catch "";
}

fn cloneSwarm(a: Allocator, s: SwarmInfo) SwarmInfo {
    return .{
        .request_id = dup(a, s.request_id),
        .parent_id = dup(a, s.parent_id),
        .id = dup(a, s.id),
        .state = dup(a, s.state),
        .description = dup(a, s.description),
        .cwd = dup(a, s.cwd),
        .report = dup(a, s.report),
        .footer = dup(a, s.footer),
        .stop_reason = dup(a, s.stop_reason),
        .err = dup(a, s.err),
        .stopped = s.stopped,
        .delivered = s.delivered,
        .tokens_in = s.tokens_in,
        .tokens_out = s.tokens_out,
        .cost = s.cost,
        .expanded = s.expanded,
    };
}

/// One entry of `swarms` (`/swarms` and `/session/{id}/swarms`).
fn swarmFromJson(a: Allocator, e: Value) SwarmInfo {
    var info = SwarmInfo{
        .request_id = dup(a, jsonx.str(e, "request_id")),
        .parent_id = dup(a, jsonx.str(e, "parent_session_id")),
        .id = dup(a, jsonx.str(e, "id")),
        .state = dup(a, jsonx.str(e, "state")),
        .description = dup(a, jsonx.str(e, "description")),
        .cwd = dup(a, jsonx.str(e, "cwd")),
        .report = dup(a, jsonx.stripTaint(jsonx.str(e, "report"))),
        .footer = dup(a, jsonx.str(e, "footer")),
        .stop_reason = dup(a, jsonx.str(e, "stop_reason")),
        .err = dup(a, jsonx.str(e, "err")),
        .stopped = jsonx.boolean(e, "stopped"),
        .delivered = jsonx.boolean(e, "delivered"),
        .tokens_in = jsonx.int(e, "tokens_in"),
        .tokens_out = jsonx.int(e, "tokens_out"),
        .cost = jsonx.float(e, "cost_usd"),
    };
    if (info.state.len == 0) info.state = "running";
    return info;
}

/// One entry of `queued`: a request the sub-agent limit is still holding.
fn queuedSwarmFromJson(a: Allocator, q: Value) SwarmInfo {
    return .{
        .request_id = dup(a, jsonx.str(q, "request_id")),
        .parent_id = dup(a, jsonx.str(q, "parent_session_id")),
        .state = "queued",
        .description = dup(a, jsonx.str(q, "description")),
    };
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

test "a new session stays a draft until its first prompt is sent" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    var client = try client_mod.Client.create(std.testing.allocator, undefined, "http://127.0.0.1:1", "");
    defer client.deinit();
    a.client = client;

    a.startDraft("/tmp/project-a");
    try std.testing.expect(a.drafting);
    try std.testing.expectEqualStrings("New session", a.currentTitle());
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);

    a.composer.set("hello from the home page");
    a.submit();
    try std.testing.expect(!a.drafting);
    try std.testing.expect(a.creating);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expectEqualStrings("/tmp/project-a", client.pending.items[0].create);

    a.onCreate(.{ .kind = .create, .status = 201, .body = @constCast("{\"id\":\"s_new\"}") });
    try std.testing.expect(!a.creating);
    // create, the sessions refresh, and then the held prompt.
    try std.testing.expectEqual(@as(usize, 3), client.pending.items.len);
    try std.testing.expectEqualStrings("hello from the home page", client.pending.items[2].prompt.text);
}

test "images are staged as base64 and restored when a prompt is rejected" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    var client = try client_mod.Client.create(std.testing.allocator, undefined, "http://127.0.0.1:1", "");
    defer client.deinit();
    a.client = client;
    a.current.id = "s1";
    a.current.loaded = true;

    a.attachImageBytes("dot.png", "image/png", "hello");
    try std.testing.expectEqual(@as(usize, 1), a.attachments.items.len);
    try std.testing.expectEqualStrings("aGVsbG8=", a.attachments.items[0].data);
    try std.testing.expect(a.canSend());

    a.submit();
    try std.testing.expectEqual(@as(usize, 0), a.attachments.items.len);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expectEqualStrings("aGVsbG8=", client.pending.items[0].prompt.images[0].data);

    a.onPrompt(.{ .kind = .prompt, .status = 400, .body = @constCast("{\"error\":\"nope\"}") });
    try std.testing.expectEqual(@as(usize, 1), a.attachments.items.len);
    try std.testing.expectEqualStrings("aGVsbG8=", a.attachments.items[0].data);
}

test "attachFile reads a PNG once and frees its buffer safely" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir_path = "/tmp/oi-app-attach-test.png";
    {
        const f = try std.Io.Dir.cwd().createFile(io, dir_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "\x89PNG\r\n\x1a\n-fake-bytes");
    }
    defer std.Io.Dir.cwd().deleteFile(io, dir_path) catch {};

    const a = try App.init(std.testing.allocator, io, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.attachFile(dir_path);
    try std.testing.expectEqual(@as(usize, 1), a.attachments.items.len);
    try std.testing.expectEqualStrings("image/png", a.attachments.items[0].media_type);
    try std.testing.expectEqualStrings("oi-app-attach-test.png", a.attachments.items[0].name);
}

test "empty efforts means the model does not reason, null means any" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    const json = "{\"current\":\"m_none\",\"models\":[" ++
        "{\"id\":\"m_none\",\"name\":\"No Reason\",\"provider\":\"p\",\"connected\":true,\"efforts\":[]}," ++
        "{\"id\":\"m_any\",\"name\":\"Any\",\"provider\":\"p\",\"connected\":true,\"efforts\":null}]}";
    a.onModels(.{ .kind = .models, .status = 200, .body = @constCast(json) });
    try std.testing.expectEqual(@as(usize, 2), a.models.len);
    try std.testing.expectEqual(@as(usize, 0), a.effortsForCurrent().len);
    a.chooseModel("m_any");
    try std.testing.expect(a.effortsForCurrent().len > 0);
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

test "a swarm report without a live card stays in history" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-review", "dev", false);
    defer a.deinit();
    const doc =
        \\{"id":"s1","title":"t","cwd":"/tmp","running":false,"path":[{"kind":"agent_report","payload":{"agent_id":"s_x","agent":"swarm","description":"fix it","report":"done well","status":"end_turn","footer":"","usage":{}}}]}
    ;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, doc, .{});
    defer parsed.deinit();
    a.buildHistory(parsed.value);
    try std.testing.expectEqual(@as(usize, 1), a.current.items.items.len);
    try std.testing.expect(std.mem.indexOf(u8, a.current.items.items[0].note.text, "Swarm finished") != null);
    // Once the live list has the swarm, its card owns the report.
    a.resetSession();
    a.applySwarms(
        \\{"swarms":[{"id":"s_x","request_id":"q_x","state":"done","description":"fix it","report":"done well"}],"queued":[]}
    );
    a.buildHistory(parsed.value);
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
