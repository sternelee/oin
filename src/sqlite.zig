//! A thin, typed layer over the SQLite C API (statically linked from
//! third_party/sqlite). Statements bind a tuple of Zig values:
//!
//!     try db.run("UPDATE sessions SET head = ? WHERE id = ?", .{ head, sid });
//!     var st = try db.prepare("SELECT id FROM events WHERE session_id = ?", .{sid});
//!     defer st.deinit();
//!     while (try st.step()) use(st.text(0));
//!
//! `[]const u8` binds as TEXT, `Blob` as BLOB, integers and bools as
//! INTEGER, and `null` (or a null optional) as NULL.

const std = @import("std");
const c = @import("c");

pub const Error = error{Sqlite};

/// Marks a byte slice to bind as a BLOB rather than TEXT.
pub const Blob = struct { bytes: []const u8 };

pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: []const u8) Error!Db {
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len >= buf.len) return error.Sqlite;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        var h: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX;
        const rc = c.sqlite3_open_v2(@ptrCast(&buf), &h, flags, null);
        if (rc != c.SQLITE_OK) {
            if (h) |x| _ = c.sqlite3_close_v2(x);
            return error.Sqlite;
        }
        _ = c.sqlite3_busy_timeout(h, 5000);
        return .{ .handle = h.? };
    }

    pub fn openReadOnly(path: []const u8) Error!Db {
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len >= buf.len) return error.Sqlite;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        var h: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOMUTEX;
        const rc = c.sqlite3_open_v2(@ptrCast(&buf), &h, flags, null);
        if (rc != c.SQLITE_OK) {
            if (h) |x| _ = c.sqlite3_close_v2(x);
            return error.Sqlite;
        }
        _ = c.sqlite3_busy_timeout(h, 5000);
        return .{ .handle = h.? };
    }

    pub fn close(db: Db) void {
        _ = c.sqlite3_close_v2(db.handle);
    }

    /// Releases unused pager cache and lookaside memory held by this connection.
    pub fn releaseMemory(db: Db) void {
        _ = c.sqlite3_db_release_memory(db.handle);
    }

    /// The message of the most recent failure on this connection.
    pub fn errmsg(db: Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(db.handle));
    }

    /// Runs one or more statements without parameters.
    pub fn exec(db: Db, sql: [:0]const u8) Error!void {
        if (c.sqlite3_exec(db.handle, sql.ptr, null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }

    pub fn prepare(db: Db, sql: []const u8, args: anytype) Error!Stmt {
        var h: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &h, null) != c.SQLITE_OK) return error.Sqlite;
        var st: Stmt = .{ .handle = h.? };
        errdefer st.deinit();
        try st.bindAll(args, false);
        return st;
    }

    /// Prepares, binds (zero-copy SQLITE_STATIC since args outlive step/deinit),
    /// and steps a statement that returns no rows.
    pub fn run(db: Db, sql: []const u8, args: anytype) Error!void {
        var h: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &h, null) != c.SQLITE_OK) return error.Sqlite;
        var st: Stmt = .{ .handle = h.? };
        defer st.deinit();
        try st.bindAll(args, true);
        _ = try st.step();
    }

    pub fn changes(db: Db) i64 {
        return c.sqlite3_changes(db.handle);
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(st: *Stmt) void {
        _ = c.sqlite3_finalize(st.handle);
    }

    /// Advances to the next row. Returns false when the statement is done.
    pub fn step(st: *Stmt) Error!bool {
        return switch (c.sqlite3_step(st.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.Sqlite,
        };
    }

    fn bindAll(st: *Stmt, args: anytype, comptime static_slices: bool) Error!void {
        const fields = @typeInfo(@TypeOf(args)).@"struct".field_names;
        inline for (fields, 0..) |name, i| try st.bind(@intCast(i + 1), @field(args, name), static_slices);
    }

    fn bind(st: *Stmt, idx: c_int, v: anytype, comptime static_slices: bool) Error!void {
        const T = @TypeOf(v);
        const dtor: c.sqlite3_destructor_type = if (static_slices) null else transientFn();
        const rc = switch (@typeInfo(T)) {
            .null => c.sqlite3_bind_null(st.handle, idx),
            .optional => if (v) |x| return st.bind(idx, x, static_slices) else c.sqlite3_bind_null(st.handle, idx),
            .bool => c.sqlite3_bind_int64(st.handle, idx, @intFromBool(v)),
            .int, .comptime_int => c.sqlite3_bind_int64(st.handle, idx, @intCast(v)),
            else => if (T == Blob)
                c.sqlite3_bind_blob(st.handle, idx, if (v.bytes.len == 0) "" else v.bytes.ptr, @intCast(v.bytes.len), dtor)
            else
                c.sqlite3_bind_text(st.handle, idx, textPtr(v), @intCast(textLen(v)), dtor),
        };
        if (rc != c.SQLITE_OK) return error.Sqlite;
    }

    fn textPtr(v: anytype) [*c]const u8 {
        const s: []const u8 = v;
        // sqlite3_bind_text reads n bytes; an empty slice may have any pointer.
        return if (s.len == 0) "" else s.ptr;
    }

    fn textLen(v: anytype) usize {
        const s: []const u8 = v;
        return s.len;
    }

    /// Column as text; valid until the next `step` or `deinit`.
    /// NULL reads as "".
    pub fn text(st: *Stmt, col: c_int) []const u8 {
        const p = c.sqlite3_column_text(st.handle, col);
        if (p == null) return "";
        const n: usize = @intCast(c.sqlite3_column_bytes(st.handle, col));
        return p[0..n];
    }

    /// Column as raw bytes (BLOB or TEXT); valid until the next step.
    pub fn blob(st: *Stmt, col: c_int) []const u8 {
        const p = c.sqlite3_column_blob(st.handle, col);
        if (p == null) return "";
        const n: usize = @intCast(c.sqlite3_column_bytes(st.handle, col));
        return @as([*]const u8, @ptrCast(p))[0..n];
    }

    pub fn int(st: *Stmt, col: c_int) i64 {
        return c.sqlite3_column_int64(st.handle, col);
    }

    pub fn isNull(st: *Stmt, col: c_int) bool {
        return c.sqlite3_column_type(st.handle, col) == c.SQLITE_NULL;
    }
};

/// SQLITE_TRANSIENT: SQLite copies bound values before the call returns.
/// -1 as a function pointer. Built at run time with safety off: targets
/// that align function pointers (aarch64) reject it as a comptime constant.
fn transientFn() c.sqlite3_destructor_type {
    @setRuntimeSafety(false);
    var addr: usize = std.math.maxInt(usize);
    _ = &addr;
    return @ptrFromInt(addr);
}

pub fn version() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}
