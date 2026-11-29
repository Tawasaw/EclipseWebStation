//! Per-session JSONL log, written only with WEBSTATION_DEBUG set. Failures never stop the app.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const SessionLog = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    /// Set while logging is enabled, so `record` is cheap when it is off.
    enabled: std.atomic.Value(bool) = .init(false),
    file: ?Io.File = null,
    path: ?[]u8 = null,

    pub fn init(gpa: Allocator, io: Io) SessionLog {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(log: *SessionLog) void {
        if (log.file) |file| file.close(log.io);
        if (log.path) |path| log.gpa.free(path);
        log.* = undefined;
    }

    /// Open a session file if none is open. Returns its path (valid until `deinit`) or a marker.
    pub fn enable(log: *SessionLog, environ: *const std.process.Environ.Map) []const u8 {
        log.mutex.lockUncancelable(log.io);
        defer log.mutex.unlock(log.io);
        if (log.file == null) log.openSessionFile(environ) catch {};
        log.enabled.store(log.file != null, .release);
        return log.path orelse "(logging unavailable)";
    }

    pub fn pathString(log: *SessionLog) []const u8 {
        log.mutex.lockUncancelable(log.io);
        defer log.mutex.unlock(log.io);
        return log.path orelse "(logging disabled)";
    }

    /// Append one event. `detail` is any value `std.json` can write.
    pub fn record(log: *SessionLog, event: []const u8, detail: anytype) void {
        if (!log.enabled.load(.acquire)) return;
        // `.{}` is an empty tuple, which JSON writes as `[]`.
        const Empty = struct {};
        const value = if (@typeInfo(@TypeOf(detail)).@"struct".field_names.len == 0) Empty{} else detail;
        const line = std.fmt.allocPrint(log.gpa, "{f}\n", .{std.json.fmt(.{
            .ts_ms = Io.Clock.real.now(log.io).toMilliseconds(),
            .event = event,
            .detail = value,
        }, .{})}) catch return;
        defer log.gpa.free(line);
        log.mutex.lockUncancelable(log.io);
        defer log.mutex.unlock(log.io);
        if (log.file) |file| file.writeStreamingAll(log.io, line) catch {};
    }

    fn openSessionFile(log: *SessionLog, environ: *const std.process.Environ.Map) !void {
        const dir = try logDir(log.gpa, environ);
        defer log.gpa.free(dir);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(log.io, dir);
        const path = try std.fmt.allocPrint(log.gpa, "{s}{c}session-{d}.jsonl", .{ dir, std.fs.path.sep, Io.Clock.real.now(log.io).toMilliseconds() });
        errdefer log.gpa.free(path);
        log.file = try cwd.createFile(log.io, path, .{ .truncate = false });
        log.path = path;
    }
};

/// The per-user log directory for this OS, so logging works wherever the binary is.
fn logDir(gpa: Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    const app = "EclipseWebStation";
    switch (builtin.os.tag) {
        .macos => if (environ.get("HOME")) |home| {
            return std.fs.path.join(gpa, &.{ home, "Library/Logs", app });
        },
        .windows => if (environ.get("LOCALAPPDATA")) |local| {
            return std.fs.path.join(gpa, &.{ local, app, "logs" });
        },
        else => {
            if (environ.get("XDG_STATE_HOME")) |xdg| return std.fs.path.join(gpa, &.{ xdg, app, "logs" });
            if (environ.get("HOME")) |home| return std.fs.path.join(gpa, &.{ home, ".local/state", app, "logs" });
        },
    }
    const tmp = environ.get("TMPDIR") orelse environ.get("TEMP") orelse "/tmp";
    return std.fs.path.join(gpa, &.{ tmp, app, "logs" });
}
