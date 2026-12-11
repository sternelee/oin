//! Event-sourced session tree in SQLite.
//!
//! Every model call, tool result, plugin reload and human message is an
//! immutable row; a session's `head` names the leaf the next append hangs
//! off. Rewinding moves the head, so the next append starts a new branch and
//! nothing is ever deleted.
//!
//! A Store is one SQLite connection and must be used from one thread. Read
//! paths that run beside the kernel (the HTTP daemon) open their own.

const Store = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("sqlite.zig");
const util = @import("util.zig");

db: sqlite.Db,
io: Io,

pub const Error = error{ Sqlite, OutOfMemory, NotFound };

const schema =
    \\PRAGMA journal_mode = WAL;
    \\PRAGMA foreign_keys = ON;
    \\PRAGMA temp_store = MEMORY;
    \\PRAGMA cache_size = -1000;
    \\PRAGMA journal_size_limit = 16777216;
    \\CREATE TABLE IF NOT EXISTS sessions (
    \\  id          TEXT PRIMARY KEY,
    \\  created_ns  INTEGER NOT NULL,
    \\  head        TEXT,
    \\  cwd         TEXT NOT NULL,
    \\  title       TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE IF NOT EXISTS events (
    \\  id          TEXT PRIMARY KEY,
    \\  parent_id   TEXT REFERENCES events(id),
    \\  session_id  TEXT NOT NULL,
    \\  ts_ns       INTEGER NOT NULL,
    \\  kind        TEXT NOT NULL,
    \\  plugin_id   TEXT,
    \\  tokens_in   INTEGER DEFAULT 0,
    \\  tokens_out  INTEGER DEFAULT 0,
    \\  tainted     INTEGER DEFAULT 0,
    \\  payload     BLOB NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_session_parent ON events(session_id, parent_id);
    \\CREATE INDEX IF NOT EXISTS idx_events_session ON events(session_id, id);
    \\CREATE TABLE IF NOT EXISTS mcp_catalog (
    \\  server      TEXT NOT NULL,
    \\  name        TEXT NOT NULL,
    \\  description TEXT NOT NULL,
    \\  schema      TEXT NOT NULL,
    \\  fetched_ns  INTEGER NOT NULL,
    \\  PRIMARY KEY (server, name)
    \\);
;

pub const Event = struct {
    id: []const u8,
    parent_id: []const u8 = "",
    session_id: []const u8,
    ts_ns: i64 = 0,
    kind: []const u8,
    plugin_id: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    tainted: bool = false,
    /// JSON document.
    payload: []const u8,
};

pub const SessionInfo = struct {
    id: []const u8,
    created_ns: i64,
    head: []const u8,
    cwd: []const u8,
    title: []const u8,
    n_events: i64,
    /// Set for a sub-agent's session: the session that spawned it.
    parent_session: []const u8 = "",
    /// The parent's `agent_spawn` event.
    spawn_event: []const u8 = "",
    /// Agent profile name.
    agent: []const u8 = "",
};

pub const SessionOptions = struct {
    /// Keeps an imported session's identity.
    id: ?[]const u8 = null,
    parent_session: []const u8 = "",
    spawn_event: []const u8 = "",
    agent: []const u8 = "",
    /// Initial head: a forked sub-agent's session starts on an event of
    /// its parent's tree (paths walk parent ids across sessions).
    head: []const u8 = "",
    title: []const u8 = "",
};

pub const AppendOptions = struct {
    plugin_id: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    tainted: bool = false,
};

/// Opens (creating) the store. `msg` receives SQLite's message on failure.
pub fn open(io: Io, db_path: []const u8, msg: *[256]u8) error{Sqlite}!Store {
    const db = sqlite.Db.open(db_path) catch {
        _ = std.fmt.bufPrint(msg, "cannot open {s}", .{db_path}) catch {};
        return error.Sqlite;
    };
    db.exec(schema) catch {
        _ = std.fmt.bufPrint(msg, "schema: {s}", .{db.errmsg()}) catch {};
        db.close();
        return error.Sqlite;
    };
    migrate(db) catch {
        _ = std.fmt.bufPrint(msg, "migration: {s}", .{db.errmsg()}) catch {};
        db.close();
        return error.Sqlite;
    };
    return .{ .db = db, .io = io };
}

/// Lightweight read-only connection (no schema DDL, WAL switch, or migrations).
/// Falls back to `open` for in-memory DBs or uninitialized paths.
pub fn openReadOnly(io: Io, db_path: []const u8, msg: *[256]u8) error{Sqlite}!Store {
    if (std.mem.eql(u8, db_path, ":memory:")) return open(io, db_path, msg);
    const db = sqlite.Db.openReadOnly(db_path) catch return open(io, db_path, msg);
    db.exec("PRAGMA temp_store = MEMORY; PRAGMA cache_size = -512;") catch {};
    return .{ .db = db, .io = io };
}

/// Schema migrations, keyed on `PRAGMA user_version`.
fn migrate(db: sqlite.Db) !void {
    var st = try db.prepare("PRAGMA user_version", .{});
    const v = if (try st.step()) st.int(0) else 0;
    st.deinit();
    if (v < 1) {
        // v1: sub-agent sessions link to the session and event that spawned them
        try db.exec(
            \\BEGIN;
            \\ALTER TABLE sessions ADD COLUMN parent_session TEXT;
            \\ALTER TABLE sessions ADD COLUMN spawn_event TEXT;
            \\ALTER TABLE sessions ADD COLUMN agent TEXT;
            \\CREATE INDEX IF NOT EXISTS idx_sessions_parent ON sessions(parent_session);
            \\PRAGMA user_version = 1;
            \\COMMIT;
        );
    }
    if (v < 2) {
        // v2: file snapshots (content-addressed) for rewinding the workspace
        try db.exec(
            \\BEGIN;
            \\CREATE TABLE IF NOT EXISTS blobs (
            \\  hash TEXT PRIMARY KEY,
            \\  size INTEGER NOT NULL,
            \\  data BLOB NOT NULL
            \\);
            \\PRAGMA user_version = 2;
            \\COMMIT;
        );
    }
    if (v < 3) {
        // v3: projects a client added or removed (the rest come from session cwds)
        try db.exec(
            \\BEGIN;
            \\CREATE TABLE IF NOT EXISTS projects (
            \\  path     TEXT PRIMARY KEY,
            \\  added_ns INTEGER NOT NULL,
            \\  removed  INTEGER NOT NULL DEFAULT 0
            \\);
            \\PRAGMA user_version = 3;
            \\COMMIT;
        );
    }
    if (v < 4) {
        // v4: MCP 2026-07-28 catalog cache freshness (ttlMs) and cacheScope/auth binding
        try db.exec(
            \\BEGIN;
            \\ALTER TABLE mcp_catalog ADD COLUMN expires_ns INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE mcp_catalog ADD COLUMN cache_scope TEXT NOT NULL DEFAULT '';
            \\ALTER TABLE mcp_catalog ADD COLUMN auth_hash TEXT NOT NULL DEFAULT '';
            \\PRAGMA user_version = 4;
            \\COMMIT;
        );
    }
}

pub fn close(s: *Store) void {
    s.db.close();
}

pub fn releaseMemory(s: *Store) void {
    s.db.releaseMemory();
}

pub fn errmsg(s: *const Store) []const u8 {
    return s.db.errmsg();
}

// ---- sessions ---------------------------------------------------------------

/// Creates a session.
pub fn createSession(s: *Store, a: Allocator, cwd: []const u8, opts: SessionOptions) Error![]const u8 {
    const sid = if (opts.id) |x| try a.dupe(u8, x) else try util.newId(a, s.io, "s_");
    try s.db.run("INSERT INTO sessions(id, created_ns, head, cwd, title, parent_session, spawn_event, agent) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", .{
        sid,                           util.nowNs(s.io),           nonEmpty(opts.head),  cwd, opts.title,
        nonEmpty(opts.parent_session), nonEmpty(opts.spawn_event), nonEmpty(opts.agent),
    });
    return sid;
}

const session_cols =
    \\SELECT id, created_ns, head, cwd, title,
    \\  (SELECT COUNT(*) FROM events WHERE session_id = sessions.id),
    \\  parent_session, spawn_event, agent FROM sessions
;

fn readSession(a: Allocator, st: *sqlite.Stmt) Allocator.Error!SessionInfo {
    return .{
        .id = try a.dupe(u8, st.text(0)),
        .created_ns = st.int(1),
        .head = try a.dupe(u8, st.text(2)),
        .cwd = try a.dupe(u8, st.text(3)),
        .title = try a.dupe(u8, st.text(4)),
        .n_events = st.int(5),
        .parent_session = try a.dupe(u8, st.text(6)),
        .spawn_event = try a.dupe(u8, st.text(7)),
        .agent = try a.dupe(u8, st.text(8)),
    };
}

/// Looks a session up by exact id first (O(log N) PK lookup), then by prefix.
pub fn getSession(s: *Store, a: Allocator, id: []const u8) Error!?SessionInfo {
    if (id.len == 0) return null;
    {
        var st = try s.db.prepare(session_cols ++ " WHERE id = ?", .{id});
        defer st.deinit();
        if (try st.step()) return try readSession(a, &st);
    }
    var like_buf: [128]u8 = undefined;
    const like = std.fmt.bufPrint(&like_buf, "{s}%", .{id}) catch return null;
    var st = try s.db.prepare(session_cols ++ " WHERE id LIKE ? ORDER BY id DESC LIMIT 1", .{like});
    defer st.deinit();
    if (!try st.step()) return null;
    return try readSession(a, &st);
}

pub const SessionHead = struct {
    id: []const u8,
    head: []const u8,
};

/// Fast O(log N) lookup of a session's id and head (no correlated COUNT(*) subquery).
pub fn getSessionHead(s: *Store, a: Allocator, id: []const u8) Error!?SessionHead {
    if (id.len == 0) return null;
    {
        var st = try s.db.prepare("SELECT id, head FROM sessions WHERE id = ?", .{id});
        defer st.deinit();
        if (try st.step()) {
            return .{ .id = try a.dupe(u8, st.text(0)), .head = try a.dupe(u8, st.text(1)) };
        }
    }
    var like_buf: [128]u8 = undefined;
    const like = std.fmt.bufPrint(&like_buf, "{s}%", .{id}) catch return null;
    var st = try s.db.prepare("SELECT id, head FROM sessions WHERE id LIKE ? ORDER BY id DESC LIMIT 1", .{like});
    defer st.deinit();
    if (!try st.step()) return null;
    return .{ .id = try a.dupe(u8, st.text(0)), .head = try a.dupe(u8, st.text(1)) };
}

/// Most recent root sessions first (sub-agent sessions are listed under
/// their parent: `children`).
pub fn listSessions(s: *Store, a: Allocator, limit: usize) Error![]SessionInfo {
    var out: std.ArrayList(SessionInfo) = .empty;
    var st = try s.db.prepare(session_cols ++ " WHERE parent_session IS NULL ORDER BY id DESC LIMIT ?", .{limit});
    defer st.deinit();
    while (try st.step()) try out.append(a, try readSession(a, &st));
    return out.toOwnedSlice(a);
}

/// Root sessions in one working directory, newest first.
pub fn listSessionsIn(s: *Store, a: Allocator, cwd: []const u8, limit: usize) Error![]SessionInfo {
    var out: std.ArrayList(SessionInfo) = .empty;
    var st = try s.db.prepare(session_cols ++ " WHERE parent_session IS NULL AND cwd = ? ORDER BY id DESC LIMIT ?", .{ cwd, limit });
    defer st.deinit();
    while (try st.step()) try out.append(a, try readSession(a, &st));
    return out.toOwnedSlice(a);
}

// ---- projects ---------------------------------------------------------------

pub const Project = struct {
    /// The working directory.
    path: []const u8,
    /// Root sessions in it.
    sessions: i64,
    /// The newest session's start, or when the project was added.
    last_ns: i64,
};

/// Projects: every directory root sessions ran in plus the ones added
/// explicitly, minus the removed ones; most recently used first.
pub fn listProjects(s: *Store, a: Allocator) Error![]Project {
    var out: std.ArrayList(Project) = .empty;
    var st = try s.db.prepare(
        \\WITH used AS (
        \\  SELECT cwd AS path, COUNT(*) AS n, MAX(created_ns) AS last FROM sessions
        \\  WHERE parent_session IS NULL GROUP BY cwd
        \\)
        \\SELECT p.path, COALESCE(u.n, 0), MAX(COALESCE(u.last, 0), p.added_ns) FROM projects p
        \\  LEFT JOIN used u ON u.path = p.path WHERE p.removed = 0
        \\UNION ALL
        \\SELECT u.path, u.n, u.last FROM used u WHERE u.path NOT IN (SELECT path FROM projects)
        \\ORDER BY 3 DESC
    , .{});
    defer st.deinit();
    while (try st.step()) try out.append(a, .{ .path = try a.dupe(u8, st.text(0)), .sessions = st.int(1), .last_ns = st.int(2) });
    return out.toOwnedSlice(a);
}

/// Adds a project (or brings a removed one back).
pub fn addProject(s: *Store, dir: []const u8) Error!void {
    try s.db.run("INSERT INTO projects(path, added_ns, removed) VALUES (?, ?, 0) ON CONFLICT(path) DO UPDATE SET removed = 0, added_ns = excluded.added_ns", .{ dir, util.nowNs(s.io) });
}

/// Hides a project from the list; its sessions are kept.
pub fn removeProject(s: *Store, dir: []const u8) Error!void {
    try s.db.run("INSERT INTO projects(path, added_ns, removed) VALUES (?, ?, 1) ON CONFLICT(path) DO UPDATE SET removed = 1", .{ dir, util.nowNs(s.io) });
}

/// The sub-agent sessions a session spawned, oldest first.
pub fn children(s: *Store, a: Allocator, sid: []const u8) Error![]SessionInfo {
    var out: std.ArrayList(SessionInfo) = .empty;
    var st = try s.db.prepare(session_cols ++ " WHERE parent_session = ? ORDER BY id", .{sid});
    defer st.deinit();
    while (try st.step()) try out.append(a, try readSession(a, &st));
    return out.toOwnedSlice(a);
}

/// Every descendant of a session (depth-first, oldest first).
pub fn descendants(s: *Store, a: Allocator, sid: []const u8) Error![]SessionInfo {
    var out: std.ArrayList(SessionInfo) = .empty;
    try s.collect(a, sid, &out);
    return out.toOwnedSlice(a);
}

fn collect(s: *Store, a: Allocator, sid: []const u8, out: *std.ArrayList(SessionInfo)) Error!void {
    for (try s.children(a, sid)) |c| {
        try out.append(a, c);
        try s.collect(a, c.id, out);
    }
}

/// Sets the title of an untitled session (the first prompt names it).
/// False when it already had one.
pub fn setTitle(s: *Store, sid: []const u8, title: []const u8) bool {
    s.db.run("UPDATE sessions SET title = ? WHERE id = ? AND title = ''", .{ title, sid }) catch return false;
    return s.db.changes() > 0;
}

/// Replaces the title only while it is still `old` (a generated title
/// never overwrites one that changed meanwhile).
pub fn replaceTitle(s: *Store, sid: []const u8, old: []const u8, title: []const u8) bool {
    s.db.run("UPDATE sessions SET title = ? WHERE id = ? AND title = ?", .{ title, sid, old }) catch return false;
    return s.db.changes() > 0;
}

pub const SetHeadError = Error || error{NotInSession};

/// Moves the head; "" clears it (the next append starts a new root).
pub fn setHead(s: *Store, sid: []const u8, head: []const u8) SetHeadError!void {
    if (head.len > 0) {
        if (head.len < 4) return error.NotInSession;
        var st = try s.db.prepare("SELECT session_id FROM events WHERE id = ?", .{head});
        defer st.deinit();
        if (try st.step()) {
            if (!std.mem.eql(u8, st.text(0), sid)) return error.NotInSession;
        } else {
            // Fall back to prefix/suffix match without loading the payload BLOB.
            var b1: [128]u8 = undefined;
            var b2: [128]u8 = undefined;
            const prefix = std.fmt.bufPrint(&b1, "{s}%", .{head}) catch return error.NotInSession;
            const suffix = std.fmt.bufPrint(&b2, "%{s}", .{head}) catch return error.NotInSession;
            var st2 = try s.db.prepare("SELECT session_id FROM events WHERE id LIKE ? OR id LIKE ? ORDER BY id DESC LIMIT 1", .{ prefix, suffix });
            defer st2.deinit();
            if (!try st2.step()) return error.NotInSession;
            if (!std.mem.eql(u8, st2.text(0), sid)) return error.NotInSession;
        }
    }
    try s.db.run("UPDATE sessions SET head = ? WHERE id = ?", .{ if (head.len > 0) head else null, sid });
}

// ---- events -----------------------------------------------------------------

/// Appends an event as a child of the session head and advances the head,
/// atomically. Returns the new event (strings in `a`).
pub fn append(s: *Store, a: Allocator, sid: []const u8, kind: []const u8, payload: []const u8, opts: AppendOptions) Error!Event {
    const info = (try s.getSessionHead(a, sid)) orelse return error.NotFound;
    const ev: Event = .{
        .id = try util.newId(a, s.io, "e_"),
        .parent_id = info.head,
        .session_id = info.id,
        .ts_ns = util.nowNs(s.io),
        .kind = kind,
        .plugin_id = opts.plugin_id,
        .tokens_in = opts.tokens_in,
        .tokens_out = opts.tokens_out,
        .tainted = opts.tainted,
        .payload = payload,
    };
    try s.db.exec("BEGIN IMMEDIATE");
    errdefer s.db.exec("ROLLBACK") catch {};
    try s.insertEvent(ev, .plain);
    try s.db.run("UPDATE sessions SET head = ? WHERE id = ?", .{ ev.id, ev.session_id });
    try s.db.exec("COMMIT");
    return ev;
}

/// Inserts an event verbatim (checkpoint import); does not touch the head.
pub fn insertRaw(s: *Store, ev: Event) Error!void {
    try s.insertEvent(ev, .or_ignore);
}

fn insertEvent(s: *Store, ev: Event, comptime mode: enum { plain, or_ignore }) Error!void {
    const verb = if (mode == .or_ignore) "INSERT OR IGNORE" else "INSERT";
    try s.db.run(verb ++
        \\ INTO events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)
        \\ VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    , .{
        ev.id,                  nonEmpty(ev.parent_id), ev.session_id, ev.ts_ns,   ev.kind,
        nonEmpty(ev.plugin_id), ev.tokens_in,           ev.tokens_out, ev.tainted, sqlite.Blob{ .bytes = ev.payload },
    });
}

fn nonEmpty(x: []const u8) ?[]const u8 {
    return if (x.len > 0) x else null;
}

const event_cols = "id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload";

fn readEvent(a: Allocator, st: *sqlite.Stmt) Allocator.Error!Event {
    return .{
        .id = try a.dupe(u8, st.text(0)),
        .parent_id = try a.dupe(u8, st.text(1)),
        .session_id = try a.dupe(u8, st.text(2)),
        .ts_ns = st.int(3),
        .kind = try a.dupe(u8, st.text(4)),
        .plugin_id = try a.dupe(u8, st.text(5)),
        .tokens_in = st.int(6),
        .tokens_out = st.int(7),
        .tainted = st.int(8) != 0,
        .payload = try a.dupe(u8, st.blob(9)),
    };
}

/// Accepts a full id (O(log N) PK lookup), an id prefix, or the short (random suffix) form shown by `oi log`.
pub fn getEvent(s: *Store, a: Allocator, id: []const u8) Error!?Event {
    if (id.len < 4) return null;
    {
        var st = try s.db.prepare("SELECT " ++ event_cols ++ " FROM events WHERE id = ?", .{id});
        defer st.deinit();
        if (try st.step()) return try readEvent(a, &st);
    }
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const prefix = std.fmt.bufPrint(&b1, "{s}%", .{id}) catch return null;
    const suffix = std.fmt.bufPrint(&b2, "%{s}", .{id}) catch return null;
    var st = try s.db.prepare("SELECT " ++ event_cols ++ " FROM events WHERE id LIKE ? OR id LIKE ? ORDER BY id DESC LIMIT 1", .{ prefix, suffix });
    defer st.deinit();
    if (!try st.step()) return null;
    return try readEvent(a, &st);
}

/// Fast O(log N) lookup of an event's timestamp without reading its payload BLOB.
pub fn eventTimestamp(s: *Store, id: []const u8) Error!?i64 {
    if (id.len == 0) return null;
    var st = try s.db.prepare("SELECT ts_ns FROM events WHERE id = ?", .{id});
    defer st.deinit();
    if (!try st.step()) return null;
    return st.int(0);
}

/// Fast check: true when a session's head event has a parent (> 1 event on path).
pub fn headHasParent(s: *Store, sid: []const u8) Error!bool {
    var st = try s.db.prepare(
        \\SELECT e.parent_id IS NOT NULL FROM sessions s JOIN events e ON e.id = s.head WHERE s.id = ?
    , .{sid});
    defer st.deinit();
    if (!try st.step()) return false;
    return st.int(0) != 0;
}

/// Returns the most recent event of `kind` along a session's head path without
/// loading the entire conversation history into RAM.
pub fn latestEventOnHeadPath(s: *Store, a: Allocator, sid: []const u8, kind: []const u8) Error!?Event {
    var st = try s.db.prepare(
        \\WITH RECURSIVE path(id, depth) AS (
        \\  SELECT head, 0 FROM sessions WHERE id = ? AND head IS NOT NULL
        \\  UNION ALL
        \\  SELECT e.parent_id, p.depth + 1 FROM events e JOIN path p ON e.id = p.id WHERE e.parent_id IS NOT NULL
        \\) SELECT
    ++ " " ++ event_cols ++ " FROM events JOIN path USING(id) WHERE events.kind = ? ORDER BY path.depth ASC LIMIT 1", .{ sid, kind });
    defer st.deinit();
    if (!try st.step()) return null;
    return try readEvent(a, &st);
}

/// Root-to-leaf path ending at `leaf`: the conversation as the model sees it.
pub fn path(s: *Store, a: Allocator, leaf: []const u8) Error![]Event {
    if (leaf.len == 0) return &.{};
    var st = try s.db.prepare(
        \\WITH RECURSIVE path(id, depth) AS (
        \\  SELECT id, 0 FROM events WHERE id = ?
        \\  UNION ALL
        \\  SELECT e.parent_id, p.depth + 1 FROM events e JOIN path p ON e.id = p.id WHERE e.parent_id IS NOT NULL
        \\) SELECT
    ++ " " ++ event_cols ++ " FROM events JOIN path USING(id) ORDER BY path.depth DESC", .{leaf});
    defer st.deinit();
    var out: std.ArrayList(Event) = .empty;
    while (try st.step()) try out.append(a, try readEvent(a, &st));
    return out.toOwnedSlice(a);
}

/// The path to a session's head.
pub fn headPath(s: *Store, a: Allocator, sid: []const u8) Error![]Event {
    const info = (try s.getSessionHead(a, sid)) orelse return &.{};
    return s.path(a, info.head);
}

/// Every event of a session (the whole tree), in creation order.
pub fn allEvents(s: *Store, a: Allocator, sid: []const u8) Error![]Event {
    var st = try s.db.prepare("SELECT " ++ event_cols ++ " FROM events WHERE session_id = ? ORDER BY id", .{sid});
    defer st.deinit();
    var out: std.ArrayList(Event) = .empty;
    while (try st.step()) try out.append(a, try readEvent(a, &st));
    return out.toOwnedSlice(a);
}

// ---- blobs ----------------------------------------------------------------------
// File contents saved before and after write/edit calls, keyed by SHA-256,
// so a rewind can put the workspace back as it was.

/// Hex SHA-256 of `data`.
pub fn hashOf(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Stores `data` (deduplicated); returns its hash.
pub fn putBlob(s: *Store, data: []const u8) Error![64]u8 {
    const h = hashOf(data);
    try s.db.run("INSERT OR IGNORE INTO blobs(hash, size, data) VALUES (?, ?, ?)", .{ @as([]const u8, &h), @as(i64, @intCast(data.len)), sqlite.Blob{ .bytes = data } });
    return h;
}

pub fn getBlob(s: *Store, a: Allocator, hash: []const u8) Error!?[]const u8 {
    var st = try s.db.prepare("SELECT data FROM blobs WHERE hash = ?", .{hash});
    defer st.deinit();
    if (!try st.step()) return null;
    return try a.dupe(u8, st.blob(0));
}

/// True when the blob store already holds this version.
pub fn hasBlob(s: *Store, hash: []const u8) Error!bool {
    var st = try s.db.prepare("SELECT 1 FROM blobs WHERE hash = ?", .{hash});
    defer st.deinit();
    return try st.step();
}

// ---- MCP catalog cache --------------------------------------------------------

pub const CatalogRow = struct {
    server: []const u8,
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

pub const CatalogMeta = struct {
    /// Unix nanoseconds when the cached catalog becomes stale (0 = no explicit TTL).
    expires_ns: i64 = 0,
    /// "public", "private", or "" (legacy).
    cache_scope: []const u8 = "",
    /// Digest of the authorization context when `cache_scope` is "private".
    auth_hash: []const u8 = "",
};

/// O(1) primary-key lookup of a single cached MCP tool schema.
pub fn catalogGetOne(s: *Store, a: Allocator, server: []const u8, name: []const u8) Error!?CatalogRow {
    var st = try s.db.prepare("SELECT server, name, description, schema FROM mcp_catalog WHERE server = ? AND name = ?", .{ server, name });
    defer st.deinit();
    if (!try st.step()) return null;
    return .{
        .server = try a.dupe(u8, st.text(0)),
        .name = try a.dupe(u8, st.text(1)),
        .description = try a.dupe(u8, st.text(2)),
        .schema = try a.dupe(u8, st.text(3)),
    };
}

pub fn catalogGet(s: *Store, a: Allocator, server: []const u8) Error![]CatalogRow {
    var st = try s.db.prepare("SELECT server, name, description, schema FROM mcp_catalog WHERE server = ? ORDER BY name", .{server});
    defer st.deinit();
    var out: std.ArrayList(CatalogRow) = .empty;
    while (try st.step()) try out.append(a, .{
        .server = try a.dupe(u8, st.text(0)),
        .name = try a.dupe(u8, st.text(1)),
        .description = try a.dupe(u8, st.text(2)),
        .schema = try a.dupe(u8, st.text(3)),
    });
    return out.toOwnedSlice(a);
}

/// True when `server` has a cached catalog that is still fresh for `auth_hash`.
/// Rows with `expires_ns == 0` come from legacy servers without `ttlMs` and
/// stay fresh until invalidated; private rows are only fresh for the same
/// authorization context.
pub fn catalogFresh(s: *Store, server: []const u8, auth_hash: []const u8) Error!bool {
    var st = try s.db.prepare("SELECT expires_ns, cache_scope, auth_hash FROM mcp_catalog WHERE server = ? LIMIT 1", .{server});
    defer st.deinit();
    if (!try st.step()) return false;
    const expires_ns = st.int(0);
    const scope = st.text(1);
    const stored_auth = st.text(2);
    if (std.mem.eql(u8, scope, "private") and !std.mem.eql(u8, stored_auth, auth_hash)) return false;
    if (expires_ns > 0 and util.nowNs(s.io) >= expires_ns) return false;
    return true;
}

pub fn catalogPut(s: *Store, server: []const u8, rows: []const CatalogRow) Error!void {
    return s.catalogPutWithMeta(server, rows, .{});
}

pub fn catalogPutWithMeta(s: *Store, server: []const u8, rows: []const CatalogRow, meta: CatalogMeta) Error!void {
    try s.db.exec("BEGIN");
    errdefer s.db.exec("ROLLBACK") catch {};
    try s.db.run("DELETE FROM mcp_catalog WHERE server = ?", .{server});
    const ts = util.nowNs(s.io);
    const auth = if (std.mem.eql(u8, meta.cache_scope, "private")) meta.auth_hash else "";
    for (rows) |r| {
        try s.db.run(
            "INSERT OR REPLACE INTO mcp_catalog(server, name, description, schema, fetched_ns, expires_ns, cache_scope, auth_hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            .{ server, r.name, r.description, r.schema, ts, meta.expires_ns, meta.cache_scope, auth },
        );
    }
    try s.db.exec("COMMIT");
}

test "append, path, rewind" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: [256]u8 = undefined;
    var s = try Store.open(io, ":memory:", &msg);
    defer s.close();
    const sid = try s.createSession(a, "/w", .{});
    const e1 = try s.append(a, sid, "user", "{\"text\":\"a\"}", .{});
    _ = try s.append(a, sid, "assistant", "{}", .{});
    try std.testing.expectEqual(@as(usize, 2), (try s.headPath(a, sid)).len);
    try s.setHead(sid, e1.id);
    _ = try s.append(a, sid, "user", "{\"text\":\"b\"}", .{});
    const p = try s.headPath(a, sid);
    try std.testing.expectEqual(@as(usize, 2), p.len);
    try std.testing.expectEqualStrings("{\"text\":\"b\"}", p[1].payload);
    try std.testing.expectEqual(@as(usize, 3), (try s.allEvents(a, sid)).len);
    try std.testing.expectError(error.NotInSession, s.setHead("other", e1.id));

    // a forked child starts on the parent's event: its path includes the parent's history
    const child = try s.createSession(a, "/w", .{ .parent_session = sid, .head = e1.id, .agent = "explore" });
    _ = try s.append(a, child, "user", "{\"text\":\"c\"}", .{});
    try std.testing.expectEqual(@as(usize, 2), (try s.headPath(a, child)).len);
    try std.testing.expectEqual(@as(usize, 1), (try s.allEvents(a, child)).len);
    try std.testing.expectEqual(@as(usize, 1), (try s.listSessions(a, 10)).len);
    const kids = try s.children(a, sid);
    try std.testing.expectEqual(@as(usize, 1), kids.len);
    try std.testing.expectEqualStrings("explore", kids[0].agent);

    // MCP 2026-07-28 catalog TTL & cacheScope
    const rows = [_]CatalogRow{.{ .server = "srv", .name = "ping", .description = "d", .schema = "{}" }};
    // Legacy (expires_ns == 0) stays fresh
    try s.catalogPut("srv", &rows);
    try std.testing.expect(try s.catalogFresh("srv", ""));
    // Positive future TTL + public scope is fresh for any auth_hash
    const now = util.nowNs(io);
    try s.catalogPutWithMeta("srv", &rows, .{ .expires_ns = now + 60 * std.time.ns_per_s, .cache_scope = "public", .auth_hash = "aaa" });
    try std.testing.expect(try s.catalogFresh("srv", "bbb"));
    // Private scope is only fresh for matching auth_hash
    try s.catalogPutWithMeta("srv", &rows, .{ .expires_ns = now + 60 * std.time.ns_per_s, .cache_scope = "private", .auth_hash = "aaa" });
    try std.testing.expect(try s.catalogFresh("srv", "aaa"));
    try std.testing.expect(!try s.catalogFresh("srv", "bbb"));
    // Expired TTL is stale
    try s.catalogPutWithMeta("srv", &rows, .{ .expires_ns = now - 1, .cache_scope = "public" });
    try std.testing.expect(!try s.catalogFresh("srv", ""));
}
