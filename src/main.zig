const std = @import("std");
const builtin = @import("builtin");
const lib = @import("eclipse_web_station");
const Io = std.Io;
const net = Io.net;

const DEFAULT_PORT: u16 = 8740;

const usage =
    \\Eclipse WebStation — FTC practice driver station (web UI)
    \\
    \\Usage: eclipse-web-station [options]
    \\
    \\Options:
    \\  --host <ip>     Address to listen on (default 127.0.0.1). A non-loopback
    \\                  address exposes robot control to your network.
    \\  --port <port>   Port to listen on (default 8740; 0 picks a free port)
    \\  --no-browser    Do not open the UI in a web browser
    \\  -h, --help      Show this help
    \\  -V, --version   Show the version
    \\
    \\Environment:
    \\  WEBSTATION_DEBUG  When set (to any value), write a JSONL session log.
    \\
;

fn print(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

fn printErr(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var host_text: []const u8 = "127.0.0.1";
    var port = DEFAULT_PORT;
    var open_browser = true;

    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    while (args.next()) |arg| {
        const problem: ?[]const u8 = blk: {
            if (std.mem.eql(u8, arg, "--host")) {
                host_text = args.next() orelse break :blk "--host needs an IP address";
                _ = net.IpAddress.parse(host_text, 0) catch break :blk "--host needs an IP address";
            } else if (std.mem.eql(u8, arg, "--port")) {
                const value = args.next() orelse break :blk "--port needs a port number";
                port = std.fmt.parseInt(u16, value, 10) catch break :blk "--port needs a port number";
            } else if (std.mem.eql(u8, arg, "--no-browser")) {
                open_browser = false;
            } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                print(io, "{s}", .{usage});
                return 0;
            } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
                print(io, "eclipse-web-station {s}\n", .{lib.version});
                return 0;
            } else break :blk "unknown option";
            break :blk null;
        };
        if (problem) |message| {
            printErr(io, "error: {s} ({s})\n\n{s}", .{ message, arg, usage });
            return 2;
        }
    }
    const host = net.IpAddress.parse(host_text, port) catch unreachable;

    var state: lib.AppState = undefined;
    try state.init(gpa, io);
    // Only reached when `serve` fails; the leak check would report the log path otherwise.
    defer state.deinit();
    if (init.environ_map.get("WEBSTATION_DEBUG") != null) {
        print(io, "Debug log: {s}\n", .{state.enableLogging(init.environ_map)});
    }
    var diag: lib.Diag = .{ .allocator = init.arena.allocator() };
    const address = lib.serve(&state, .{ .address = host }, &diag) catch |err| {
        printErr(io, "error: {s}\n", .{if (err == error.Failed) diag.message else @errorName(err)});
        return 1;
    };

    var url_buf: [128]u8 = undefined;
    const url = if (lib.web.isUnspecified(address))
        try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{address.getPort()})
    else
        try std.fmt.bufPrint(&url_buf, "http://{f}/", .{address});
    print(io, "Eclipse WebStation {s} is running at {s}\n", .{ lib.version, url });
    if (!lib.web.isLoopback(address)) {
        print(io, "warning: listening on {f}; anyone on this network can control the robot\n", .{address});
    }
    print(io, "Press Ctrl+C to quit.\n", .{});
    if (open_browser) launchBrowser(io, url);

    while (true) io.sleep(.fromSeconds(3600), .awake) catch {};
}

fn launchBrowser(io: Io, url: []const u8) void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "cmd", "/C", "start", "", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        printErr(io, "could not open a browser ({s}); open {s} manually\n", .{ @errorName(err), url });
        return;
    };
    // Reap the launcher so it does not linger as a zombie.
    const thread = std.Thread.spawn(.{}, reap, .{ io, child }) catch {
        _ = child.wait(io) catch {};
        return;
    };
    thread.detach();
}

fn reap(io: Io, child: std.process.Child) void {
    var c = child;
    _ = c.wait(io) catch {};
}
