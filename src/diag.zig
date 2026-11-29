//! A message for a failed operation: functions return `error.Failed` and set `message`.
const std = @import("std");
const Diag = @This();

/// Allocates `message`; usually a per-request arena.
allocator: std.mem.Allocator,
message: []const u8 = "",

pub fn fail(d: *Diag, comptime fmt: []const u8, args: anytype) error{Failed} {
    d.message = std.fmt.allocPrint(d.allocator, fmt, args) catch "out of memory";
    return error.Failed;
}
