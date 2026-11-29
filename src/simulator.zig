//! A fake Robot Controller, in memory, for practice and tests. It listens on 20885, as the app owns 20884.
const std = @import("std");
const Diag = @import("diag.zig");
const robocol = @import("robocol.zig");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const RobotConfigFile = robocol.RobotConfigFile;
const OpModeMeta = robocol.OpModeMeta;
const TelemetryLine = robocol.TelemetryLine;

pub const DEFAULT_SIMULATOR_PORT = 20885;
pub const DEFAULT_SIMULATOR_ADDRESS = std.fmt.comptimePrint("127.0.0.1:{d}", .{DEFAULT_SIMULATOR_PORT});

/// Starting this UTILITY OpMode sends a stack trace, like a crashing user OpMode.
pub const CRASH_OP_MODE = "Crash Test";

const STATE_INIT: i8 = 1;
const STATE_RUNNING: i8 = 2;
const PEER_GROUP_OWNER: u8 = 2;
const PEER_ALREADY_CONNECTED: u8 = 3;
// Same window the app uses to decide that a peer is gone.
const PEER_TIMEOUT_MS = 4_000;
const RESTART_TIME_MS = 800;
const TELEMETRY_PERIOD_MS = 250;

const DEFAULT_ACTIVE_CONFIG = "Biobuzz V1";

/// The robot (Wi-Fi) name, sent in the inspection report like a real RC.
pub const ROBOT_NAME = "RobotSim";

const DRIVE =
    \\
    \\            <goBILDA5202SeriesMotor name="front_left" port="0" />
    \\            <goBILDA5202SeriesMotor name="front_right" port="1" />
    \\            <goBILDA5202SeriesMotor name="back_left" port="2" />
    \\            <goBILDA5202SeriesMotor name="back_right" port="3" />
    \\            <ControlHubImuBHI260AP name="imu" port="0" bus="0" />
;

/// Fake configs that look like a team's real list.
const sample_configs = [_]struct { []const u8, []const u8 }{
    .{ "Drivetrain Test", DRIVE },
    .{
        "Shooter Only",
        \\
        \\            <goBILDA5202SeriesMotor name="shooter_left" port="0" />
        \\            <goBILDA5202SeriesMotor name="shooter_right" port="1" />
        \\            <Servo name="feeder" port="0" />
    },
    .{
        "Pinpoint Test",
        \\
        \\            <goBILDAPinpoint name="pinpoint" port="0" bus="1" />
    },
    .{
        "Biobuzz V1",
        DRIVE ++
            \\
            \\            <goBILDA5202SeriesMotor name="intake" port="0" />
            \\            <Servo name="claw" port="0" />
    },
    .{
        "Biobuzz V2",
        DRIVE ++
            \\
            \\            <goBILDA5202SeriesMotor name="intake" port="0" />
            \\            <goBILDA5202SeriesMotor name="shooter" port="1" />
            \\            <goBILDAPinpoint name="pinpoint" port="0" bus="1" />
            \\            <Servo name="claw" port="0" />
            \\            <Servo name="wrist" port="1" />
    },
};

pub fn robotXml(a: Allocator, devices: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a,
        \\<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
        \\<Robot type="FirstInspires-FTC">
        \\    <LynxUsbDevice name="Control Hub Portal" serialNumber="(embedded)" parentModuleAddress="173">
        \\        <LynxModule name="Control Hub" port="173">{s}
        \\        </LynxModule>
        \\    </LynxUsbDevice>
        \\</Robot>
        \\
    , .{devices});
}

/// Entry point for `zig build simulator`.
pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    const text = args.next() orelse DEFAULT_SIMULATOR_ADDRESS;
    var buf: [256]u8 = undefined;
    var out = Io.File.stdout().writer(io, &buf);
    const w = &out.interface;
    if (std.mem.eql(u8, text, "-h") or std.mem.eql(u8, text, "--help")) {
        try w.print("Usage: zig build simulator -- [ADDRESS]  (default {s})\n", .{DEFAULT_SIMULATOR_ADDRESS});
        try w.flush();
        return 0;
    }
    const sim = blk: {
        const address = net.IpAddress.parseLiteral(text) catch |err| break :blk err;
        break :blk Simulator.start(init.gpa, io, address);
    } catch |err| {
        var ebuf: [256]u8 = undefined;
        var e = Io.File.stderr().writer(io, &ebuf);
        try e.interface.print("error: cannot listen on {s}: {s}\n", .{ text, @errorName(err) });
        try e.interface.flush();
        return 1;
    };
    try w.print("Robot Controller simulator listening on {f}. In Eclipse WebStation, connect to {f}.\n", .{ sim.address, sim.address });
    try w.print("Press Ctrl+C to quit.\n", .{});
    try w.flush();
    sim.wait();
    return 0;
}

/// A running simulator. `stop` ends the worker thread.
pub const Simulator = struct {
    address: net.IpAddress,
    running: std.atomic.Value(bool) = .init(true),
    worker: std.Thread,
    robot: *Robot,
    /// Serves `/js/rcInfo.json` over TCP on the same port number, like the RC's web server.
    http: ?net.Server = null,
    http_group: Io.Group = .init,

    /// Bind `address` (port 0 picks a free port) and start serving.
    pub fn start(gpa: Allocator, io: Io, address: net.IpAddress) !*Simulator {
        const socket = try address.bind(io, .{ .mode = .dgram, .protocol = .udp });
        errdefer socket.close(io);
        const robot = try Robot.create(gpa, io, socket);
        errdefer robot.destroy();
        const sim = try gpa.create(Simulator);
        errdefer gpa.destroy(sim);
        sim.* = .{ .address = socket.address, .worker = undefined, .robot = robot };
        sim.worker = try std.Thread.spawn(.{}, Robot.run, .{ robot, &sim.running });
        // Best effort: the TCP port number may be taken even when the UDP one is free.
        if (socket.address.listen(io, .{})) |server| {
            sim.http = server;
            sim.http_group.concurrent(io, serveHttp, .{ &sim.http.?, io }) catch {
                sim.http.?.deinit(io);
                sim.http = null;
            };
        } else |_| {}
        return sim;
    }

    /// Block until the worker stops (it only stops on `stop` or an I/O error).
    pub fn wait(sim: *Simulator) void {
        sim.worker.join();
        sim.worker = undefined;
    }

    pub fn stop(sim: *Simulator) void {
        const gpa = sim.robot.gpa;
        if (sim.http) |*server| {
            sim.http_group.cancel(sim.robot.io);
            server.deinit(sim.robot.io);
        }
        sim.running.store(false, .release);
        sim.worker.join();
        sim.robot.destroy();
        gpa.destroy(sim);
    }
};

fn serveHttp(server: *net.Server, io: Io) Io.Cancelable!void {
    while (true) {
        const conn = server.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer conn.close(io);
        try answerHttp(conn, io);
    }
}

/// Errors other than a cancel are dropped: the client just sees the connection close.
fn answerHttp(conn: net.Stream, io: Io) Io.Cancelable!void {
    var rbuf: [1024]u8 = undefined;
    var reader = conn.reader(io, &rbuf);
    var wbuf: [512]u8 = undefined;
    var writer = conn.writer(io, &wbuf);
    writeHttpAnswer(&reader.interface, &writer.interface) catch {
        // A cancel during I/O is kept in the stream's `err`; pass it on so `stop` ends the loop.
        if (isCanceled(reader.err) or isCanceled(writer.err)) return error.Canceled;
    };
}

fn isCanceled(err: anytype) bool {
    const e = err orelse return false;
    return e == error.Canceled;
}

fn writeHttpAnswer(r: *Io.Reader, w: *Io.Writer) !void {
    const request_line = try r.takeDelimiterInclusive('\n');
    // Skip the headers.
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        if (std.mem.trimEnd(u8, line, "\r\n").len == 0) break;
    }
    if (std.mem.startsWith(u8, request_line, "GET /js/rcInfo.json ")) {
        const body = "{\"deviceName\":\"" ++ ROBOT_NAME ++ "\",\"rcVersion\":\"12.0\",\"serverIsAlive\":true}";
        try w.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    } else {
        try w.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
    try w.flush();
}

const Config = struct {
    name: []u8,
    xml: []u8,
};

const Robot = struct {
    gpa: Allocator,
    io: Io,
    socket: net.Socket,
    peer: ?net.IpAddress = null,
    peer_seen: Io.Timestamp,
    sequence: u16 = 1,
    last_timestamp: i64 = 0,
    state: i8 = STATE_RUNNING,
    restart_done: ?Io.Timestamp = null,
    configs: std.ArrayList(Config) = .empty,
    active_config: ?[]u8 = null,
    op_modes: []const OpModeMeta = &all_op_modes,
    active_op_mode: []const u8 = robocol.DEFAULT_OP_MODE_NAME,
    op_mode_running: bool = false,
    op_mode_started: Io.Timestamp,
    gamepad_packets: u64 = 0,
    next_telemetry: Io.Timestamp,

    const all_op_modes = [_]OpModeMeta{
        opMode("Auto Red", "AUTONOMOUS", "Competition"),
        opMode("Auto Blue", "AUTONOMOUS", "Competition"),
        opMode("Drivetrain Test", "TELEOP", "Testing"),
        opMode("Limelight Measurement", "TELEOP", "Testing"),
        opMode("PIDF Tuning", "TELEOP", "Testing"),
        opMode("TeleOp Red V1", "TELEOP", "Competition"),
        opMode("TeleOp Red V2", "TELEOP", "Competition"),
        opMode("TeleOp Blue V1", "TELEOP", "Competition"),
        opMode("TeleOp Blue V2", "TELEOP", "Competition"),
        opMode(CRASH_OP_MODE, "UTILITY", "Testing"),
        // The RC lists the stop OpMode too; the app hides SYSTEM ones.
        opMode(robocol.DEFAULT_OP_MODE_NAME, "SYSTEM", ""),
    };

    fn create(gpa: Allocator, io: Io, socket: net.Socket) !*Robot {
        const robot = try gpa.create(Robot);
        const now = Io.Clock.awake.now(io);
        robot.* = .{ .gpa = gpa, .io = io, .socket = socket, .peer_seen = now, .op_mode_started = now, .next_telemetry = now };
        errdefer robot.destroy();
        for (sample_configs) |sample| {
            const name = try gpa.dupe(u8, sample[0]);
            errdefer gpa.free(name);
            const xml = try robotXml(gpa, sample[1]);
            errdefer gpa.free(xml);
            try robot.configs.append(gpa, .{ .name = name, .xml = xml });
        }
        robot.active_config = try gpa.dupe(u8, DEFAULT_ACTIVE_CONFIG);
        return robot;
    }

    fn destroy(robot: *Robot) void {
        const gpa = robot.gpa;
        robot.socket.close(robot.io);
        for (robot.configs.items) |config| {
            gpa.free(config.name);
            gpa.free(config.xml);
        }
        robot.configs.deinit(gpa);
        if (robot.active_config) |name| gpa.free(name);
        if (!isStatic(robot.active_op_mode)) gpa.free(robot.active_op_mode);
        gpa.destroy(robot);
    }

    fn isStatic(name: []const u8) bool {
        return name.ptr == robocol.DEFAULT_OP_MODE_NAME.ptr;
    }

    fn run(robot: *Robot, running: *std.atomic.Value(bool)) void {
        const buf = robot.gpa.alloc(u8, 65_520) catch return;
        defer robot.gpa.free(buf);
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } };
        while (running.load(.acquire)) {
            if (robot.socket.receiveTimeout(robot.io, buf, timeout)) |message| {
                robot.handleDatagram(message.data, message.from);
            } else |err| switch (err) {
                error.Timeout => {},
                // Windows reports ICMP "port unreachable" on the next receive.
                error.ConnectionResetByPeer => {},
                else => return,
            }
            robot.tick();
        }
    }

    fn elapsedMs(robot: *Robot, since: Io.Timestamp) i64 {
        return since.untilNow(robot.io, .awake).toMilliseconds();
    }

    fn handleDatagram(robot: *Robot, data: []const u8, from: net.IpAddress) void {
        if (data.len < 5) return;
        // Like a real RC, serve one Driver Station at a time.
        const owner_alive = robot.elapsedMs(robot.peer_seen) < PEER_TIMEOUT_MS;
        if (robot.peer) |peer| {
            if (!peer.eql(&from) and owner_alive) {
                if (data[0] == 3) robot.sendPeerDiscovery(from, PEER_ALREADY_CONNECTED);
                return;
            }
        }
        robot.peer = from;
        robot.peer_seen = Io.Clock.awake.now(robot.io);
        switch (data[0]) {
            1 => robot.sendHeartbeat(),
            2 => robot.gamepad_packets += 1,
            3 => robot.sendPeerDiscovery(from, PEER_GROUP_OWNER),
            4 => robot.handleCommand(data),
            else => {},
        }
    }

    fn handleCommand(robot: *Robot, data: []const u8) void {
        const command = robocol.decodeCommand(data) catch return;
        if (command.acknowledged) return;
        var arena: std.heap.ArenaAllocator = .init(robot.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ack = robocol.encodeCommand(a, robot.nextSeq(), command.timestamp, true, command.name, "") catch return;
        robot.sendRaw(ack);
        const extra = command.extra;
        const name = command.name;
        const eql = std.mem.eql;
        if (eql(u8, name, robocol.CMD_REQUEST_ACTIVE_CONFIG)) {
            robot.notifyActiveConfig();
        } else if (eql(u8, name, robocol.CMD_REQUEST_OP_MODE_LIST)) {
            robot.sendCommand(robocol.CMD_NOTIFY_OP_MODE_LIST, std.json.Stringify.valueAlloc(a, robot.op_modes, .{}) catch return);
        } else if (eql(u8, name, robocol.CMD_REQUEST_CONFIGURATIONS)) {
            const files = a.alloc(RobotConfigFile, robot.configs.items.len) catch return;
            for (files, robot.configs.items) |*file, config| file.* = .local(config.name);
            robot.sendCommand(robocol.CMD_REQUEST_CONFIGURATIONS_RESP, std.json.Stringify.valueAlloc(a, files, .{}) catch return);
        } else if (eql(u8, name, robocol.CMD_REQUEST_PARTICULAR_CONFIGURATION)) {
            if (robot.findConfig(configName(a, extra))) |config| {
                robot.sendCommand(robocol.CMD_REQUEST_PARTICULAR_CONFIGURATION_RESP, config.xml);
            }
        } else if (eql(u8, name, robocol.CMD_SAVE_CONFIGURATION)) {
            robot.saveConfig(a, extra) catch {};
        } else if (eql(u8, name, robocol.CMD_ACTIVATE_CONFIGURATION)) {
            const config_name = configName(a, extra);
            if (robot.findConfig(config_name) != null) {
                robot.setActive(config_name);
                robot.notifyActiveConfig();
            } else {
                robot.toast(a, std.fmt.allocPrint(a, "No configuration named {s}", .{config_name}) catch return);
            }
        } else if (eql(u8, name, robocol.CMD_DELETE_CONFIGURATION)) {
            const config_name = configName(a, extra);
            var i: usize = 0;
            while (i < robot.configs.items.len) {
                const config = robot.configs.items[i];
                if (std.ascii.eqlIgnoreCase(config.name, config_name)) {
                    robot.gpa.free(config.name);
                    robot.gpa.free(config.xml);
                    _ = robot.configs.orderedRemove(i);
                } else i += 1;
            }
            if (robot.active_config) |active| {
                if (std.ascii.eqlIgnoreCase(active, config_name)) {
                    robot.gpa.free(active);
                    robot.active_config = null;
                    robot.notifyActiveConfig();
                }
            }
        } else if (eql(u8, name, robocol.CMD_RESTART_ROBOT)) {
            robot.stopOpMode();
            robot.setState(STATE_INIT);
            robot.restart_done = Io.Clock.awake.now(robot.io).addDuration(.fromMilliseconds(RESTART_TIME_MS));
        } else if (eql(u8, name, robocol.CMD_INIT_OP_MODE)) {
            robot.initOpMode(a, extra);
        } else if (eql(u8, name, robocol.CMD_RUN_OP_MODE)) {
            robot.runOpMode(a, extra);
        } else if (eql(u8, name, robocol.CMD_REQUEST_INSPECTION_REPORT)) {
            const report = std.json.Stringify.valueAlloc(a, .{ .deviceName = ROBOT_NAME, .robotControllerVersion = "12.0" }, .{}) catch return;
            robot.sendCommand(robocol.CMD_REQUEST_INSPECTION_REPORT_RESP, report);
        }
    }

    fn saveConfig(robot: *Robot, a: Allocator, extra: []const u8) !void {
        // Payload is "<RobotConfigFile JSON>;<xml>". Scan the JSON, since the name may contain ';'.
        var scanner: std.json.Scanner = .initCompleteInput(a, extra);
        const file = try std.json.innerParse(RobotConfigFile, a, &scanner, .{ .ignore_unknown_fields = true, .max_value_len = extra.len, .allocate = .alloc_always });
        const rest = extra[scanner.cursor..];
        const xml_text = if (std.mem.startsWith(u8, rest, ";")) rest[1..] else "";
        const name = RobotConfigFile.local(file.name).name;
        const xml = try robot.gpa.dupe(u8, xml_text);
        if (robot.findConfig(name)) |config| {
            robot.gpa.free(config.xml);
            config.xml = xml;
        } else {
            errdefer robot.gpa.free(xml);
            const owned = try robot.gpa.dupe(u8, name);
            errdefer robot.gpa.free(owned);
            try robot.configs.append(robot.gpa, .{ .name = owned, .xml = xml });
        }
        // A real RC activates every config it saves.
        robot.setActive(name);
        robot.notifyActiveConfig();
    }

    fn setActive(robot: *Robot, name: []const u8) void {
        const copy = robot.gpa.dupe(u8, name) catch return;
        if (robot.active_config) |old| robot.gpa.free(old);
        robot.active_config = copy;
    }

    fn setActiveOpMode(robot: *Robot, name: []const u8) void {
        const copy: []const u8 = if (std.mem.eql(u8, name, robocol.DEFAULT_OP_MODE_NAME))
            robocol.DEFAULT_OP_MODE_NAME
        else
            robot.gpa.dupe(u8, name) catch return;
        if (!isStatic(robot.active_op_mode)) robot.gpa.free(robot.active_op_mode);
        robot.active_op_mode = copy;
    }

    fn initOpMode(robot: *Robot, a: Allocator, name: []const u8) void {
        if (std.mem.eql(u8, name, robocol.DEFAULT_OP_MODE_NAME)) return robot.stopOpMode();
        if (!robot.hasOpMode(name)) {
            return robot.toast(a, std.fmt.allocPrint(a, "Unknown OpMode {s}", .{name}) catch return);
        }
        robot.setActiveOpMode(name);
        robot.op_mode_running = false;
        robot.sendCommand(robocol.CMD_NOTIFY_INIT_OP_MODE, name);
    }

    fn runOpMode(robot: *Robot, a: Allocator, name: []const u8) void {
        if (!robot.hasOpMode(name)) {
            return robot.toast(a, std.fmt.allocPrint(a, "Unknown OpMode {s}", .{name}) catch return);
        }
        if (std.mem.eql(u8, name, CRASH_OP_MODE)) {
            robot.sendCommand(robocol.CMD_SHOW_STACKTRACE, "java.lang.RuntimeException: simulated crash\n    at SimCrash.loop(SimCrash.java:42)");
            return robot.stopOpMode();
        }
        robot.setActiveOpMode(name);
        robot.op_mode_running = true;
        robot.op_mode_started = Io.Clock.awake.now(robot.io);
        robot.sendCommand(robocol.CMD_NOTIFY_RUN_OP_MODE, name);
    }

    fn stopOpMode(robot: *Robot) void {
        robot.setActiveOpMode(robocol.DEFAULT_OP_MODE_NAME);
        robot.op_mode_running = false;
        robot.sendCommand(robocol.CMD_NOTIFY_INIT_OP_MODE, robocol.DEFAULT_OP_MODE_NAME);
    }

    fn tick(robot: *Robot) void {
        const now = Io.Clock.awake.now(robot.io);
        if (robot.restart_done) |done| {
            if (now.compare(.gte, done)) {
                robot.restart_done = null;
                robot.setState(STATE_RUNNING);
            }
        }
        if (now.compare(.gte, robot.next_telemetry)) {
            robot.next_telemetry = now.addDuration(.fromMilliseconds(TELEMETRY_PERIOD_MS));
            robot.sendTelemetry();
        }
    }

    fn sendTelemetry(robot: *Robot) void {
        if (robot.peer == null or robot.elapsedMs(robot.peer_seen) >= PEER_TIMEOUT_MS) return;
        var buf: [2048]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const a = fba.allocator();
        // Battery drains slowly so the UI shows a changing value.
        const elapsed = @as(f64, @floatFromInt(robot.elapsedMs(robot.op_mode_started))) / 1000.0;
        const volts = if (robot.op_mode_running) @max(12.8 - elapsed * 0.002, 11.0) else 12.8;
        var entries: [5]TelemetryLine = undefined;
        var count: usize = 0;
        entries[count] = .{ .key = robocol.ROBOT_BATTERY_KEY, .value = std.fmt.allocPrint(a, "{d:.2}", .{volts}) catch return };
        count += 1;
        if (!std.mem.eql(u8, robot.active_op_mode, robocol.DEFAULT_OP_MODE_NAME)) {
            entries[count] = .{ .key = "OpMode", .value = robot.active_op_mode };
            count += 1;
            entries[count] = .{ .key = "Status", .value = if (robot.op_mode_running) "Running" else "Initialized" };
            count += 1;
            if (robot.op_mode_running) {
                entries[count] = .{ .key = "Runtime", .value = std.fmt.allocPrint(a, "{d:.1} s", .{elapsed}) catch return };
                count += 1;
            }
            entries[count] = .{ .key = "Gamepad packets", .value = std.fmt.allocPrint(a, "{d}", .{robot.gamepad_packets}) catch return };
            count += 1;
        }
        const packet = encodeTelemetry(a, robot.nextSeq(), robot.nextTimestamp(), robot.state, entries[0..count]) catch return;
        robot.sendRaw(packet);
    }

    fn notifyActiveConfig(robot: *Robot) void {
        const file: RobotConfigFile = blk: {
            const name = robot.active_config orelse break :blk .{ .name = "No Config", .location = "NONE" };
            const config = robot.findConfig(name) orelse break :blk .{ .name = "No Config", .location = "NONE" };
            break :blk .local(config.name);
        };
        var buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        robot.sendCommand(robocol.CMD_NOTIFY_ACTIVE_CONFIGURATION, std.json.Stringify.valueAlloc(fba.allocator(), file, .{}) catch return);
    }

    fn setState(robot: *Robot, state: i8) void {
        robot.state = state;
        var buf: [4]u8 = undefined;
        robot.sendCommand(robocol.CMD_NOTIFY_ROBOT_STATE, std.fmt.bufPrint(&buf, "{d}", .{state}) catch unreachable);
    }

    fn toast(robot: *Robot, a: Allocator, message: []const u8) void {
        robot.sendCommand(robocol.CMD_SHOW_TOAST, std.json.Stringify.valueAlloc(a, .{ .message = message, .duration = 1 }, .{}) catch return);
    }

    fn findConfig(robot: *Robot, name: []const u8) ?*Config {
        for (robot.configs.items) |*config| {
            if (std.ascii.eqlIgnoreCase(config.name, name)) return config;
        }
        return null;
    }

    fn hasOpMode(robot: *Robot, name: []const u8) bool {
        for (robot.op_modes) |mode| {
            if (std.mem.eql(u8, mode.name, name) and !std.mem.eql(u8, mode.flavor, "SYSTEM")) return true;
        }
        return false;
    }

    fn sendPeerDiscovery(robot: *Robot, to: net.IpAddress, peer_type: u8) void {
        const seq = robot.nextSeq();
        var packet: [13]u8 = undefined;
        packet[0] = 3;
        std.mem.writeInt(u16, packet[1..3], 10, .big);
        packet[3] = robocol.ROBOCOL_VERSION;
        packet[4] = peer_type;
        std.mem.writeInt(u16, packet[5..7], seq, .big);
        packet[7] = 9; // SDK build month
        std.mem.writeInt(u16, packet[8..10], 2026, .big);
        packet[10] = 12; // SDK major
        packet[11] = 0; // SDK minor
        packet[12] = 0;
        robot.socket.send(robot.io, &to, &packet) catch {};
    }

    fn sendHeartbeat(robot: *Robot) void {
        // Payload: timestamp, then robot state (packet byte 13).
        var packet: [5 + 9]u8 = undefined;
        packet[0] = 1;
        std.mem.writeInt(u16, packet[1..3], 9, .big);
        std.mem.writeInt(u16, packet[3..5], robot.nextSeq(), .big);
        std.mem.writeInt(i64, packet[5..13], robot.nextTimestamp(), .big);
        packet[13] = @bitCast(robot.state);
        robot.sendRaw(&packet);
    }

    fn sendCommand(robot: *Robot, name: []const u8, extra: []const u8) void {
        const packet = robocol.encodeCommand(robot.gpa, robot.nextSeq(), robot.nextTimestamp(), false, name, extra) catch return;
        defer robot.gpa.free(packet);
        robot.sendRaw(packet);
    }

    fn sendRaw(robot: *Robot, packet: []const u8) void {
        const peer = robot.peer orelse return;
        robot.socket.send(robot.io, &peer, packet) catch {};
    }

    fn nextSeq(robot: *Robot) u16 {
        robot.sequence +%= 1;
        return robot.sequence;
    }

    // The app drops a notification that is not newer than the last of its kind.
    fn nextTimestamp(robot: *Robot) i64 {
        robot.last_timestamp = @max(robocol.nowNanos(robot.io), robot.last_timestamp + 1);
        return robot.last_timestamp;
    }
};

fn opMode(name: []const u8, flavor: []const u8, group: []const u8) OpModeMeta {
    return .{ .name = name, .flavor = flavor, .group = group };
}

/// Commands name a config with RobotConfigFile JSON; accept a bare name too.
fn configName(a: Allocator, extra: []const u8) []const u8 {
    const file = std.json.parseFromSliceLeaky(RobotConfigFile, a, extra, .{ .ignore_unknown_fields = true }) catch
        return RobotConfigFile.local(extra).name;
    return file.name;
}

fn encodeTelemetry(a: Allocator, seq: u16, timestamp: i64, state: i8, entries: []const TelemetryLine) ![]u8 {
    var packet: std.ArrayList(u8) = .empty;
    try packet.appendSlice(a, &.{ 5, 0, 0, 0, 0 });
    var int_buf: [8]u8 = undefined;
    std.mem.writeInt(i64, &int_buf, timestamp, .big);
    try packet.appendSlice(a, &int_buf);
    try packet.append(a, 1); // sorted
    try packet.append(a, @bitCast(state));
    try packet.append(a, 0); // empty tag
    try packet.append(a, @intCast(entries.len));
    for (entries) |entry| {
        for ([_][]const u8{ entry.key, entry.value }) |part| {
            std.mem.writeInt(u16, int_buf[0..2], @intCast(part.len), .big);
            try packet.appendSlice(a, int_buf[0..2]);
            try packet.appendSlice(a, part);
        }
    }
    try packet.append(a, 0); // no number entries
    std.mem.writeInt(u16, packet.items[1..3], @intCast(packet.items.len - 5), .big);
    std.mem.writeInt(u16, packet.items[3..5], seq, .big);
    return packet.items;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const SessionLog = @import("log.zig").SessionLog;
const RobocolClient = robocol.RobocolClient;

fn waitUntil(client: *RobocolClient, ready: *const fn (robocol.RobotSnapshot) bool) !void {
    const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (true) {
        var snap = try client.snapshot();
        defer snap.deinit();
        if (ready(snap.value)) return;
        if (Io.Clock.awake.now(testing.io).compare(.gte, deadline)) {
            std.debug.print("timed out; last snapshot: {f}\n", .{std.json.fmt(snap.value, .{})});
            return error.Timeout;
        }
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
}

fn waitForTelemetry(client: *RobocolClient, key: []const u8) !void {
    const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (Io.Clock.awake.now(testing.io).compare(.lt, deadline)) {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (try client.telemetry(arena.allocator())) |line| {
            if (std.mem.eql(u8, line.key, key)) return;
        }
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return error.Timeout;
}

// Not port 20884, so the client binds a free port and runs next to a live app.
fn connect(sim: *Simulator, log: *SessionLog, diag: *Diag) !*RobocolClient {
    const text = try std.fmt.allocPrint(diag.allocator, "{f}", .{sim.address});
    return RobocolClient.connect(testing.allocator, testing.io, log, text, diag);
}

test "sample configs are valid and unique" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diag = .{ .allocator = a };
    try testing.expectEqual(5, sample_configs.len);
    var found_default = false;
    for (sample_configs) |sample| {
        if (std.mem.eql(u8, sample[0], DEFAULT_ACTIVE_CONFIG)) found_default = true;
        const validation = try @import("config.zig").validateRobotXml(a, try robotXml(a, sample[1]), &diag);
        try testing.expectEqual(0, validation.warnings.len);
    }
    try testing.expect(found_default);
}

test "telemetry round trips through the app decoder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const packet = try encodeTelemetry(arena.allocator(), 7, 1, STATE_RUNNING, &.{.{ .key = "a", .value = "1" }});
    const decoded = try robocol.decodeTelemetry(arena.allocator(), packet);
    try testing.expectEqual(1, decoded.len);
    try testing.expectEqualStrings("a", decoded[0].key);
    try testing.expectEqualStrings("1", decoded[0].value);
}

const checks = struct {
    fn ready(s: robocol.RobotSnapshot) bool {
        return s.connected and s.robot_battery != null and s.op_modes.len > 0 and s.configs.len > 0;
    }
    fn named(s: robocol.RobotSnapshot) bool {
        return s.robot_name != null and std.mem.eql(u8, s.robot_name.?, ROBOT_NAME);
    }
    fn running(s: robocol.RobotSnapshot) bool {
        return s.op_mode_running;
    }
    fn stopped(s: robocol.RobotSnapshot) bool {
        return !s.op_mode_running and s.active_op_mode != null and std.mem.eql(u8, s.active_op_mode.?, robocol.DEFAULT_OP_MODE_NAME);
    }
    fn fiveConfigs(s: robocol.RobotSnapshot) bool {
        return s.configs.len == 5;
    }
    fn crashed(s: robocol.RobotSnapshot) bool {
        return s.robot_error != null and std.mem.find(u8, s.robot_error.?, "simulated crash") != null;
    }
    fn linked(s: robocol.RobotSnapshot) bool {
        return s.connected and s.robot_battery != null;
    }
    fn conflict(s: robocol.RobotSnapshot) bool {
        return s.peer_conflict;
    }
};

test "app client drives the simulator" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diag = .{ .allocator = a };
    var log: SessionLog = .init(testing.allocator, testing.io);
    defer log.deinit();
    const sim = try Simulator.start(testing.allocator, testing.io, .{ .ip4 = .loopback(0) });
    defer sim.stop();
    const client = try connect(sim, &log, &diag);
    defer client.close();

    try waitUntil(client, checks.ready);
    {
        var snap = try client.snapshot();
        defer snap.deinit();
        try testing.expectEqualStrings("Running", snap.value.robot_state);
        try testing.expectEqualStrings("12.0 (2026-09)", snap.value.robot_sdk.?);
        try testing.expectEqualStrings(DEFAULT_ACTIVE_CONFIG, snap.value.active_config.?.name);
        for (snap.value.op_modes) |mode| try testing.expect(!std.mem.eql(u8, mode.flavor, "SYSTEM"));
    }
    try waitUntil(client, checks.named);
    const xml = try client.downloadConfigXml(a, DEFAULT_ACTIVE_CONFIG, &diag);
    try testing.expect(std.mem.find(u8, xml, "front_left") != null);

    try client.initOpMode("TeleOp Red V1", &diag);
    try client.runOpMode("TeleOp Red V1", &diag);
    try waitUntil(client, checks.running);
    try waitForTelemetry(client, "Runtime");
    try client.stopOpMode(&diag);
    try waitUntil(client, checks.stopped);

    // Upload activates the new config and needs a full runtime restart.
    try client.saveConfigXml("Second", try robotXml(a, "<Servo name=\"arm\" port=\"0\" />"), &diag);
    {
        var snap = try client.snapshot();
        defer snap.deinit();
        try testing.expectEqualStrings("Second", snap.value.active_config.?.name);
        try testing.expectEqual(6, snap.value.configs.len);
    }
    const active = try client.activateConfig(a, DEFAULT_ACTIVE_CONFIG, &diag);
    try testing.expectEqualStrings(DEFAULT_ACTIVE_CONFIG, active.?.name);
    try client.deleteConfig("Second", &diag);
    try waitUntil(client, checks.fiveConfigs);

    try client.runOpMode(CRASH_OP_MODE, &diag);
    try waitUntil(client, checks.crashed);
}

test "second driver station sees a peer conflict" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{ .allocator = arena.allocator() };
    var log: SessionLog = .init(testing.allocator, testing.io);
    defer log.deinit();
    const sim = try Simulator.start(testing.allocator, testing.io, .{ .ip4 = .loopback(0) });
    defer sim.stop();
    const first = try connect(sim, &log, &diag);
    defer first.close();
    try waitUntil(first, checks.linked);
    const second = try connect(sim, &log, &diag);
    defer second.close();
    try waitUntil(second, checks.conflict);
    var snap = try first.snapshot();
    defer snap.deinit();
    try testing.expect(!snap.value.peer_conflict);
}
