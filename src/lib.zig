//! Eclipse WebStation: a practice FTC Driver Station served as a local web UI.
const std = @import("std");
pub const build_options = @import("build_options");
pub const session_log = @import("log.zig");
pub const gamepad = @import("gamepad.zig");
pub const robocol = @import("robocol.zig");
pub const simulator = @import("simulator.zig");
pub const Diag = @import("diag.zig");
pub const views = @import("views.zig");
pub const web = @import("web.zig");
pub const config = @import("config.zig");

pub const serve = web.serve;
pub const ServeOptions = web.ServeOptions;
pub const version = build_options.version;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const SessionLog = session_log.SessionLog;
const GamepadManager = gamepad.GamepadManager;
const RobocolClient = robocol.RobocolClient;

/// The Driver Station's send loop runs every 40 ms.
const GAMEPAD_SEND_INTERVAL_MS = 40;
/// How long the connect page waits for the robot's first answer.
const CONNECT_TIMEOUT_MS = 5000;
/// The Control Hub's address on its own Wi-Fi; the connect form's default.
pub const AUTO_CONNECT_ADDRESS = "192.168.43.1";
/// Served by the RC's web server; a connect first checks that it answers 200.
const RC_INFO_PATH = "/js/rcInfo.json";

/// Tried in order by the automatic connect at startup.
const AUTO_CONNECT_TARGETS = [_][]const u8{
    AUTO_CONNECT_ADDRESS,
    // A phone as Robot Controller (Wi-Fi Direct).
    "192.168.49.1",
    simulator.DEFAULT_SIMULATOR_ADDRESS,
};
/// A Robot Controller on the same Wi-Fi answers quickly; a missing one may never answer.
const RC_INFO_TIMEOUT_MS = 1000;

pub const AutoConnect = enum(u8) { idle, running, done };

/// Arguments of the UI commands, as camelCase JSON. Each command checks the fields it needs.
const Args = struct {
    name: ?[]const u8 = null,
    xml: ?[]const u8 = null,
    configName: ?[]const u8 = null,
    pads: ?[]const gamepad.PadReport = null,
};

/// A UI command's outcome, allocated in the allocator passed to `dispatch`.
pub const Result = union(enum) {
    ok: []const u8,
    err: []const u8,
};

pub const AppState = struct {
    gpa: Allocator,
    io: Io,
    log: SessionLog,
    gamepads: GamepadManager,
    client_mutex: Io.Mutex = .init,
    client: ?*RobocolClient = null,
    stopping: std.atomic.Value(bool) = .init(false),
    sender: ?std.Thread = null,
    auto_connect: std.atomic.Value(AutoConnect) = .init(.idle),
    auto_thread: ?std.Thread = null,
    /// Index in `AUTO_CONNECT_TARGETS` of the address being tried.
    auto_target: std.atomic.Value(u8) = .init(0),
    /// Why the automatic connect failed. Written once, before `auto_connect` is `done`.
    auto_error_buf: [256]u8 = undefined,
    auto_error_len: usize = 0,

    /// Initialize in place (the gamepad sender keeps a pointer to `state`).
    pub fn init(state: *AppState, gpa: Allocator, io: Io) !void {
        // Logging is off until `enableLogging` (WEBSTATION_DEBUG in main.zig).
        state.* = .{
            .gpa = gpa,
            .io = io,
            .log = .init(gpa, io),
            .gamepads = undefined,
        };
        state.gamepads = .init(gpa, io, &state.log);
        state.sender = try std.Thread.spawn(.{}, gamepadSender, .{state});
    }

    pub fn deinit(state: *AppState) void {
        state.stopping.store(true, .release);
        if (state.sender) |thread| thread.join();
        if (state.auto_thread) |thread| thread.join();
        state.disconnectRobot();
        state.gamepads.deinit();
        state.log.deinit();
    }

    /// Forward gamepad input to the connected Robot Controller.
    fn gamepadSender(state: *AppState) void {
        var buf: [16 * 1024]u8 = undefined;
        while (!state.stopping.load(.acquire)) {
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            const payloads = state.gamepads.takeTransmissions(fba.allocator()) catch &.{};
            if (payloads.len > 0) {
                if (state.currentClient()) |client| {
                    defer client.release();
                    for (payloads) |*payload| client.sendGamepad(payload) catch {};
                }
            }
            state.io.sleep(.fromMilliseconds(GAMEPAD_SEND_INTERVAL_MS), .awake) catch {};
        }
    }

    /// Start the session log. Returns its path, or a marker if the file cannot be created.
    pub fn enableLogging(state: *AppState, environ: *const std.process.Environ.Map) []const u8 {
        const path = state.log.enable(environ);
        state.log.record("logging_enabled", .{});
        return path;
    }

    /// The connected client with an extra reference; call `release` on it.
    fn currentClient(state: *AppState) ?*RobocolClient {
        state.client_mutex.lockUncancelable(state.io);
        defer state.client_mutex.unlock(state.io);
        const client = state.client orelse return null;
        client.retain();
        return client;
    }

    /// The robot answers now (a packet in the last few seconds).
    pub fn robotConnected(state: *AppState, a: Allocator) bool {
        const client = state.currentClient() orelse return false;
        defer client.release();
        const status = client.connectionStatus(a) catch return false;
        return status.connected;
    }

    /// What the station page shows. Empty (no `page`) when not connected.
    pub fn station(state: *AppState, a: Allocator, program: []const u8) error{OutOfMemory}!views.Station {
        const client = state.currentClient() orelse return .{ .program = program };
        defer client.release();
        return .{
            .page = try client.pageSnapshot(a),
            .connection = try client.connectionStatus(a),
            .telemetry = try client.telemetry(a),
            .lists = try client.lists(a),
            .program = program,
        };
    }

    /// Run a UI command by name. Results are allocated in `a` (a per-request arena).
    pub fn dispatch(state: *AppState, a: Allocator, command: []const u8, args_value: std.json.Value) Result {
        var diag: Diag = .{ .allocator = a };
        const json = state.run(a, command, args_value, &diag) catch |err| return .{ .err = switch (err) {
            error.Failed => diag.message,
            error.OutOfMemory => "out of memory",
        } };
        return .{ .ok = json };
    }

    fn run(state: *AppState, a: Allocator, command: []const u8, args_value: std.json.Value, diag: *Diag) ![]const u8 {
        const args: Args = if (args_value == .null)
            .{}
        else
            std.json.parseFromValueLeaky(Args, a, args_value, .{ .ignore_unknown_fields = true }) catch |err|
                return diag.fail("invalid arguments: {s}", .{@errorName(err)});
        const eql = std.mem.eql;
        const log = &state.log;

        if (eql(u8, command, "disconnect_robot")) {
            state.disconnectRobot();
            return "null";
        } else if (eql(u8, command, "refresh_robot")) {
            log.record("ui_refresh", .{});
            const client = try state.requireClient(diag);
            defer client.release();
            client.refreshMetadata();
            return "null";
        } else if (eql(u8, command, "init_op_mode")) {
            const name = try required(args.name, "name", diag);
            log.record("ui_init_op_mode", .{ .name = name });
            const client = try state.requireClient(diag);
            defer client.release();
            try check(client.initOpMode(name, diag), diag);
            return "null";
        } else if (eql(u8, command, "run_op_mode")) {
            const name = try required(args.name, "name", diag);
            log.record("ui_run_op_mode", .{ .name = name });
            const client = try state.requireClient(diag);
            defer client.release();
            try check(client.runOpMode(name, diag), diag);
            return "null";
        } else if (eql(u8, command, "stop_op_mode")) {
            log.record("ui_stop_op_mode", .{});
            const client = try state.requireClient(diag);
            defer client.release();
            try check(client.stopOpMode(diag), diag);
            return "null";
        } else if (eql(u8, command, "validate_config_xml")) {
            const xml = try required(args.xml, "xml", diag);
            return std.json.Stringify.valueAlloc(a, try config.validateRobotXml(a, xml, diag), .{});
        } else if (eql(u8, command, "download_config_xml")) {
            const config_name = try required(args.configName, "configName", diag);
            log.record("ui_download_config_xml", .{ .config_name = config_name });
            const client = try state.requireClient(diag);
            defer client.release();
            const xml = try check(client.downloadConfigXml(a, config_name, diag), diag);
            return std.json.Stringify.valueAlloc(a, .{ .xml = xml }, .{});
        } else if (eql(u8, command, "upload_config_xml")) {
            const config_name = try required(args.configName, "configName", diag);
            const xml = try required(args.xml, "xml", diag);
            log.record("ui_upload_config_xml", .{ .config_name = config_name, .xml_bytes = xml.len });
            const validation = try config.validateRobotXml(a, xml, diag);
            // Saving restarts the robot runtime and takes seconds, so the client lock is not held.
            const client = try state.requireClient(diag);
            defer client.release();
            try check(client.saveConfigXml(config_name, xml, diag), diag);
            return std.json.Stringify.valueAlloc(a, .{ .validation = validation }, .{});
        } else if (eql(u8, command, "activate_config")) {
            const config_name = try required(args.configName, "configName", diag);
            log.record("ui_activate_config", .{ .config_name = config_name });
            const client = try state.requireClient(diag);
            defer client.release();
            const active = try check(client.activateConfig(a, config_name, diag), diag);
            return std.json.Stringify.valueAlloc(a, .{ .active_config = active }, .{});
        } else if (eql(u8, command, "delete_config")) {
            const config_name = try required(args.configName, "configName", diag);
            log.record("ui_delete_config", .{ .config_name = config_name });
            const client = try state.requireClient(diag);
            defer client.release();
            try check(client.deleteConfig(config_name, diag), diag);
            return "null";
        } else if (eql(u8, command, "clear_robot_message")) {
            const client = try state.requireClient(diag);
            defer client.release();
            client.clearRobotMessages();
            return "null";
        } else if (eql(u8, command, "update_gamepads")) {
            // Answers with the status, so the page needs no separate poll.
            try state.gamepads.update(try required(args.pads, "pads", diag));
            return std.json.Stringify.valueAlloc(a, try state.gamepads.status(a), .{});
        }
        return diag.fail("unknown command '{s}'", .{command});
    }

    fn requireClient(state: *AppState, diag: *Diag) !*RobocolClient {
        return state.currentClient() orelse diag.fail("not connected", .{});
    }

    /// Starts the one automatic connect on the first call; later calls only report its state.
    pub fn autoConnect(state: *AppState) AutoConnect {
        if (state.auto_connect.cmpxchgStrong(.idle, .running, .acq_rel, .acquire)) |current| return current;
        state.auto_thread = std.Thread.spawn(.{}, autoConnectWorker, .{state}) catch {
            state.finishAutoConnect("Cannot start the connection.");
            return .done;
        };
        return .running;
    }

    /// The address the automatic connect is trying now.
    pub fn autoConnectAddress(state: *AppState) []const u8 {
        const i = @min(state.auto_target.load(.acquire), AUTO_CONNECT_TARGETS.len - 1);
        return AUTO_CONNECT_TARGETS[i];
    }

    /// The automatic connect's error, or "" if it worked. Valid once it is `done`.
    pub fn autoConnectError(state: *AppState) []const u8 {
        if (state.auto_connect.load(.acquire) != .done) return "";
        return state.auto_error_buf[0..state.auto_error_len];
    }

    fn autoConnectWorker(state: *AppState) void {
        var arena: std.heap.ArenaAllocator = .init(state.gpa);
        defer arena.deinit();
        // Keep a live connection: connecting again would drop it.
        if (state.robotConnected(arena.allocator())) return state.finishAutoConnect("");
        // A quick HTTP check finds the robot; only then try Robocol, which is slow to fail.
        for (AUTO_CONNECT_TARGETS, 0..) |address, i| {
            state.auto_target.store(@intCast(i), .release);
            var diag: Diag = .{ .allocator = arena.allocator() };
            state.checkRobotController(address, &diag) catch continue;
            state.connectRobocol(address, &diag) catch return state.finishAutoConnect(diag.message);
            return state.finishAutoConnect("");
        }
        // No robot found: show the form without an error, the user connects by hand.
        state.finishAutoConnect("");
    }

    fn finishAutoConnect(state: *AppState, message: []const u8) void {
        const n = @min(message.len, state.auto_error_buf.len);
        @memcpy(state.auto_error_buf[0..n], message[0..n]);
        state.auto_error_len = n;
        state.auto_connect.store(.done, .release);
    }

    /// Check the robot's web server, then connect with Robocol.
    pub fn connect(state: *AppState, address: []const u8, diag: *Diag) error{Failed}!void {
        try state.checkRobotController(address, diag);
        try state.connectRobocol(address, diag);
    }

    /// A quick HTTP check: Robocol is slow to fail when no robot is there.
    fn checkRobotController(state: *AppState, address: []const u8, diag: *Diag) error{Failed}!void {
        const web_address = try robocol.webAddress(state.io, address, diag);
        if (probeRobotController(state.io, web_address, RC_INFO_TIMEOUT_MS)) return;
        return diag.fail("No Robot Controller found at {s} (no answer from http://{f}" ++ RC_INFO_PATH ++ "). Check the address and that the robot is on.", .{ std.mem.trim(u8, address, &std.ascii.whitespace), web_address });
    }

    /// Connect and wait for the robot's first answer; binding the socket alone proves nothing.
    fn connectRobocol(state: *AppState, address: []const u8, diag: *Diag) error{Failed}!void {
        try state.connectRobot(address, diag);
        const start = Io.Clock.real.now(state.io).toMilliseconds();
        while (Io.Clock.real.now(state.io).toMilliseconds() - start < CONNECT_TIMEOUT_MS) {
            if (state.robotAnswered()) return;
            state.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        state.disconnectRobot();
        return diag.fail("No response from {s} after {d} seconds. Check the address and that the robot is on.", .{ std.mem.trim(u8, address, &std.ascii.whitespace), CONNECT_TIMEOUT_MS / 1000 });
    }

    fn robotAnswered(state: *AppState) bool {
        const client = state.currentClient() orelse return false;
        defer client.release();
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const status = client.connectionStatus(fba.allocator()) catch return false;
        return status.answered;
    }

    fn connectRobot(state: *AppState, ip: []const u8, diag: *Diag) error{Failed}!void {
        state.log.record("ui_connect", .{ .ip = std.mem.trim(u8, ip, &std.ascii.whitespace) });
        state.client_mutex.lockUncancelable(state.io);
        defer state.client_mutex.unlock(state.io);
        // Release port 20884 before opening a new client.
        if (state.client) |previous| {
            state.client = null;
            previous.disconnect();
            previous.release();
        }
        const client = RobocolClient.connect(state.gpa, state.io, &state.log, ip, diag) catch |err| {
            const message = if (err == error.Failed) diag.message else @errorName(err);
            state.log.record("connect_error", .{ .@"error" = message });
            return diag.fail("{s}", .{message});
        };
        state.client = client;
    }

    fn disconnectRobot(state: *AppState) void {
        state.log.record("ui_disconnect", .{});
        state.client_mutex.lockUncancelable(state.io);
        defer state.client_mutex.unlock(state.io);
        if (state.client) |client| {
            state.client = null;
            client.disconnect();
            client.release();
        }
    }
};

fn required(value: anytype, comptime field: []const u8, diag: *Diag) error{Failed}!@typeInfo(@TypeOf(value)).optional.child {
    return value orelse diag.fail("missing argument '" ++ field ++ "'", .{});
}

/// Map any error from a client call to `error.Failed` with a message.
fn check(result: anytype, diag: *Diag) error{ Failed, OutOfMemory }!@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| {
        if (err == error.Failed) return error.Failed;
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return diag.fail("{s}", .{@errorName(err)});
    };
}

/// True if the web server at `address` answers 200 for `RC_INFO_PATH`.
fn probeRobotController(io: Io, address: Io.net.IpAddress, timeout_ms: i64) bool {
    // Connect timeouts are not implemented in std.Io yet, so race the request against a sleep.
    const Race = union(enum) { probe: bool, timeout: void };
    var buf: [2]Race = undefined;
    var race: Io.Select(Race) = .init(io, &buf);
    race.concurrent(.probe, fetchRcInfo, .{ io, address }) catch return false;
    race.concurrent(.timeout, sleepMs, .{ io, timeout_ms }) catch {
        race.cancelDiscard();
        return false;
    };
    const first: Race = race.await() catch .{ .probe = false };
    race.cancelDiscard();
    return switch (first) {
        .probe => |ok| ok,
        .timeout => false,
    };
}

fn sleepMs(io: Io, ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn fetchRcInfo(io: Io, address: Io.net.IpAddress) bool {
    const stream = address.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    // The RC's web server closes the connection without an answer if User-Agent is missing.
    writer.interface.print("GET {s} HTTP/1.1\r\nHost: {f}\r\nUser-Agent: EclipseWebStation/{s}\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{ RC_INFO_PATH, address, version }) catch return false;
    writer.interface.flush() catch return false;
    var read_buf: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const status_line = reader.interface.takeDelimiterInclusive('\n') catch return false;
    return isOkStatusLine(status_line);
}

fn isOkStatusLine(line: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    const proto = parts.next() orelse return false;
    const code = parts.next() orelse return false;
    return std.mem.startsWith(u8, proto, "HTTP/1.") and std.mem.eql(u8, code, "200");
}

test {
    std.testing.refAllDecls(@This());
}

test "isOkStatusLine" {
    try std.testing.expect(isOkStatusLine("HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(isOkStatusLine("HTTP/1.0 200\n"));
    try std.testing.expect(!isOkStatusLine("HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expect(!isOkStatusLine("HTTP/1.1 2000 OK\r\n"));
    try std.testing.expect(!isOkStatusLine("garbage"));
}

test "probeRobotController checks the HTTP status" {
    const io = std.testing.io;
    var addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const Serve = struct {
        fn run(s: *Io.net.Server, sio: Io, status: []const u8) void {
            const conn = s.accept(sio) catch return;
            defer conn.close(sio);
            var rbuf: [512]u8 = undefined;
            var r = conn.reader(sio, &rbuf);
            const request = r.interface.takeDelimiterInclusive('\n') catch return;
            const ok = std.mem.startsWith(u8, request, "GET " ++ RC_INFO_PATH ++ " ");
            var wbuf: [128]u8 = undefined;
            var w = conn.writer(sio, &wbuf);
            w.interface.print("HTTP/1.1 {s}\r\nContent-Length: 0\r\n\r\n", .{if (ok) status else "404 Not Found"}) catch return;
            w.interface.flush() catch {};
        }
    };
    var t1 = try std.Thread.spawn(.{}, Serve.run, .{ &server, io, "200 OK" });
    try std.testing.expect(probeRobotController(io, server.socket.address, 3000));
    t1.join();
    var t2 = try std.Thread.spawn(.{}, Serve.run, .{ &server, io, "500 Oops" });
    try std.testing.expect(!probeRobotController(io, server.socket.address, 3000));
    t2.join();
}

test "dispatch validates arguments and connection" {
    const io = std.testing.io;
    var state: AppState = undefined;
    try state.init(std.testing.allocator, io);
    defer state.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("not connected", state.dispatch(a, "refresh_robot", .null).err);
    try std.testing.expectEqualStrings("unknown command 'nope'", state.dispatch(a, "nope", .null).err);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"xml\":\"<Robot><A name='x'/><B name='X'/></Robot>\"}", .{});
    const ok = state.dispatch(a, "validate_config_xml", parsed).ok;
    try std.testing.expectEqualStrings("{\"ok\":true,\"warnings\":[\"Duplicate device names: X\"]}", ok);

    const pads = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"pads\":[{\"virtual\":true,\"state\":{\"left_stick_y\":-1,\"a\":true}}]}", .{});
    const status = state.dispatch(a, "update_gamepads", pads).ok;
    try std.testing.expect(std.mem.find(u8, status, "\"is_virtual\":true") != null);
    try std.testing.expect(std.mem.find(u8, status, "\"user\":1") != null);
    try std.testing.expect(std.mem.find(u8, status, "\"left_stick_y\":-1") != null);
    try std.testing.expectEqualStrings("missing argument 'pads'", state.dispatch(a, "update_gamepads", .null).err);
}

test "the simulator answers the Robot Controller probe" {
    const io = std.testing.io;
    const sim = try simulator.Simulator.start(std.testing.allocator, io, .{ .ip4 = .loopback(0) });
    defer sim.stop();
    if (sim.http == null) return error.SkipZigTest;
    try std.testing.expect(probeRobotController(io, sim.address, 1000));
}
