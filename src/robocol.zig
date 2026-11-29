//! Robocol client: the UDP socket, send/receive threads, packet codec, and the robot snapshot.
const std = @import("std");
const Diag = @import("diag.zig");
const SessionLog = @import("log.zig").SessionLog;
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;

pub const ROBOCOL_PORT: u16 = 20884;
/// The RC's web server, which serves `/js/rcInfo.json`.
pub const RC_HTTP_PORT: u16 = 8080;
pub const ROBOCOL_VERSION: u8 = 124;
const SDK_MAJOR_VERSION: u8 = 12;
const SDK_MINOR_VERSION: u8 = 0;
const SDK_BUILD_YEAR: u16 = 2026;
const SDK_BUILD_MONTH: u8 = 9;
pub const DEFAULT_OP_MODE_NAME = "$Stop$Robot$";
pub const ROBOT_BATTERY_KEY = "$Robot$Battery$Level$";

pub const CMD_REQUEST_OP_MODE_LIST = "CMD_REQUEST_OP_MODE_LIST";
pub const CMD_NOTIFY_OP_MODE_LIST = "CMD_NOTIFY_OP_MODE_LIST";
pub const CMD_REQUEST_ACTIVE_CONFIG = "CMD_REQUEST_ACTIVE_CONFIG";
pub const CMD_NOTIFY_ACTIVE_CONFIGURATION = "CMD_NOTIFY_ACTIVE_CONFIGURATION";
pub const CMD_NOTIFY_INIT_OP_MODE = "CMD_NOTIFY_INIT_OP_MODE";
pub const CMD_NOTIFY_RUN_OP_MODE = "CMD_NOTIFY_RUN_OP_MODE";
pub const CMD_INIT_OP_MODE = "CMD_INIT_OP_MODE";
pub const CMD_RUN_OP_MODE = "CMD_RUN_OP_MODE";
pub const CMD_REQUEST_CONFIGURATIONS = "CMD_REQUEST_CONFIGURATIONS";
pub const CMD_REQUEST_CONFIGURATIONS_RESP = "CMD_REQUEST_CONFIGURATIONS_RESP";
pub const CMD_REQUEST_PARTICULAR_CONFIGURATION = "CMD_REQUEST_PARTICULAR_CONFIGURATION";
pub const CMD_REQUEST_PARTICULAR_CONFIGURATION_RESP = "CMD_REQUEST_PARTICULAR_CONFIGURATION_RESP";
pub const CMD_ACTIVATE_CONFIGURATION = "CMD_ACTIVATE_CONFIGURATION";
pub const CMD_RESTART_ROBOT = "CMD_RESTART_ROBOT";
pub const CMD_NOTIFY_ROBOT_STATE = "CMD_NOTIFY_ROBOT_STATE";
pub const CMD_SAVE_CONFIGURATION = "CMD_SAVE_CONFIGURATION";
pub const CMD_DELETE_CONFIGURATION = "CMD_DELETE_CONFIGURATION";
pub const CMD_SHOW_STACKTRACE = "CMD_SHOW_STACKTRACE";
pub const CMD_SHOW_TOAST = "CMD_SHOW_TOAST";
pub const CMD_REQUEST_INSPECTION_REPORT = "CMD_REQUEST_INSPECTION_REPORT";
pub const CMD_REQUEST_INSPECTION_REPORT_RESP = "CMD_REQUEST_INSPECTION_REPORT_RESP";

const busy_message = "protocol error: configuration change already in progress";

/// What the UI polls. Field names are the JSON keys.
pub const RobotSnapshot = struct {
    connected: bool = false,
    peer: ?[]const u8 = null,
    peer_conflict: bool = false,
    /// SDK version the RC advertises in PeerDiscovery, e.g. "12.0 (2026-09)".
    robot_sdk: ?[]const u8 = null,
    /// Wi-Fi name from the inspection report; Robocol has no other field for it.
    robot_name: ?[]const u8 = null,
    last_packet_ms: ?i64 = null,
    robot_state: []const u8 = "Unknown",
    config_applying: bool = false,
    active_config: ?RobotConfigFile = null,
    configs: []const RobotConfigFile = &.{},
    op_modes: []const OpModeMeta = &.{},
    /// Active OpMode (CMD_NOTIFY_INIT_OP_MODE) and whether it runs. `$Stop$Robot$` means idle.
    active_op_mode: ?[]const u8 = null,
    op_mode_running: bool = false,
    robot_battery: ?[]const u8 = null,
    robot_error: ?[]const u8 = null,
    robot_notice: ?[]const u8 = null,
};

/// What the station page's header and robot message are rendered from.
pub const PageSnapshot = struct {
    connected: bool,
    peer_conflict: bool,
    /// The robot has answered at least once.
    answered: bool,
    config_applying: bool,
    active_config: ?[]const u8,
    active_op_mode: ?[]const u8,
    op_mode_running: bool,
    robot_error: ?[]const u8,
    robot_notice: ?[]const u8,

    /// Points into `view`.
    pub fn of(view: RobotSnapshot) PageSnapshot {
        return .{
            .connected = view.connected,
            .peer_conflict = view.peer_conflict,
            .answered = view.last_packet_ms != null,
            .config_applying = view.config_applying,
            .active_config = if (view.active_config) |config| config.name else null,
            .active_op_mode = view.active_op_mode,
            .op_mode_running = view.op_mode_running,
            .robot_error = view.robot_error,
            .robot_notice = view.robot_notice,
        };
    }
};

/// What the dialog list fragments show.
pub const Lists = struct {
    active_config: ?[]const u8,
    configs: []const RobotConfigFile,
    op_modes: []const OpModeMeta,
};

/// A snapshot copied out of the client, with its own memory.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    value: RobotSnapshot,

    pub fn deinit(s: *Snapshot) void {
        s.arena.deinit();
    }
};

/// What the connection fragment in the page header shows.
pub const ConnectionStatus = struct {
    connected: bool,
    peer_conflict: bool,
    config_applying: bool,
    /// False until the robot has answered at least once.
    answered: bool,
    peer: ?[]const u8,
    robot_name: ?[]const u8,
    /// As advertised in PeerDiscovery, e.g. "12.0 (2026-09)".
    robot_sdk: ?[]const u8,
    robot_battery: ?[]const u8,
};

pub const TelemetryLine = struct {
    key: []const u8,
    value: []const u8,
};

pub const OpModeMeta = struct {
    name: []const u8,
    flavor: []const u8 = "",
    group: []const u8 = "",
    autoTransition: ?[]const u8 = null,
    source: ?[]const u8 = null,
    /// Set by `@Utility(description = ...)` OpModes (FTC SDK 11.2+).
    description: ?[]const u8 = null,
};

pub const RobotConfigFile = struct {
    name: []const u8,
    resourceId: i32 = 0,
    location: []const u8 = "",
    isDirty: bool = false,

    /// Points into `name`.
    pub fn local(name: []const u8) RobotConfigFile {
        return .{ .name = stripXmlExtension(name), .location = "LOCAL_STORAGE" };
    }
};

const json_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

// Command timestamps reject cached or resent notifications while waiting for a config or restart.
pub const RuntimeObservations = struct {
    active_config: i64 = 0,
    op_modes: i64 = 0,
    configs: i64 = 0,
    state: i64 = 0,
    restart_started: i64 = 0,
    restart_completed: i64 = 0,

    pub fn observeState(o: *RuntimeObservations, timestamp: i64, state: i8) void {
        if (timestamp <= o.state) return;
        o.state = timestamp;
        if (state != 2) {
            o.restart_started = timestamp;
        } else if (o.restart_started > 0) {
            o.restart_completed = timestamp;
        }
    }

    pub fn restartedSince(o: RuntimeObservations, baseline: RuntimeObservations) bool {
        return o.restart_started > baseline.state and o.restart_completed > o.restart_started;
    }
};

pub const RobocolClient = struct {
    gpa: Allocator,
    io: Io,
    log: *SessionLog,
    /// The app and each worker thread hold one reference.
    refs: std.atomic.Value(u32) = .init(1),
    peer: net.IpAddress,
    peer_text: []u8,
    start: Io.Timestamp,
    sequence: std.atomic.Value(u16),
    running: std.atomic.Value(bool) = .init(true),

    socket_mutex: Io.Mutex = .init,
    socket: ?net.Socket,

    /// Guards everything below.
    mutex: Io.Mutex = .init,
    /// Slices in `snap` point into the owners below or into `gpa` strings.
    snap: RobotSnapshot,
    active_config_parsed: ?std.json.Parsed(RobotConfigFile) = null,
    configs_parsed: ?std.json.Parsed([]RobotConfigFile) = null,
    op_modes_parsed: ?std.json.Parsed([]OpModeMeta) = null,
    /// Latest telemetry. Not in `snap`: the page gets it as an HTML fragment.
    telemetry_lines: []const TelemetryLine = &.{},
    telemetry_arena: ?std.heap.ArenaAllocator = null,
    last_config_xml: ?struct { seq: i64, xml: []u8 } = null,
    observations: RuntimeObservations = .{},

    /// Held while a configuration change runs; blocks OpMode changes.
    operation: Io.Mutex = .init,

    pub fn connect(gpa: Allocator, io: Io, log: *SessionLog, host: []const u8, diag: *Diag) !*RobocolClient {
        const peer = try robotAddress(io, host, diag);
        const socket = try bindSocket(io, peer, diag);
        const client = create(gpa, io, log, peer, socket, 0x4000) catch |err| {
            socket.close(io);
            return err;
        };
        log.record("connect", .{ .peer = client.peer_text, .local_port = socket.address.getPort() });
        client.snap.connected = true;

        client.sendPeerDiscovery() catch |err| {
            client.disconnect();
            client.release();
            return diag.fail("network error: {s}", .{@errorName(err)});
        };
        client.spawnWorkers() catch |err| {
            client.disconnect();
            client.release();
            return diag.fail("network error: {s}", .{@errorName(err)});
        };
        client.refreshMetadata();
        return client;
    }

    fn create(gpa: Allocator, io: Io, log: *SessionLog, peer: net.IpAddress, socket: net.Socket, first_seq: u16) !*RobocolClient {
        const client = try gpa.create(RobocolClient);
        errdefer gpa.destroy(client);
        const peer_text = try std.fmt.allocPrint(gpa, "{f}", .{peer});
        errdefer gpa.free(peer_text);
        client.* = .{
            .gpa = gpa,
            .io = io,
            .log = log,
            .peer = peer,
            .peer_text = peer_text,
            .start = Io.Clock.awake.now(io),
            .sequence = .init(first_seq),
            .socket = socket,
            .snap = .{},
        };
        setString(gpa, &client.snap.peer, peer_text);
        return client;
    }

    fn spawnWorkers(client: *RobocolClient) !void {
        client.retain();
        const receiver = std.Thread.spawn(.{}, receiveLoop, .{client}) catch |err| {
            client.release();
            return err;
        };
        receiver.detach();
        client.retain();
        const heartbeat = std.Thread.spawn(.{}, heartbeatLoop, .{client}) catch |err| {
            client.release();
            return err;
        };
        heartbeat.detach();
    }

    /// Disconnect, wait for the threads, and drop the last reference. For leak-checked code (tests).
    pub fn close(client: *RobocolClient) void {
        client.disconnect();
        while (client.refs.load(.acquire) > 1) client.io.sleep(.fromMilliseconds(10), .awake) catch {};
        client.release();
    }

    pub fn retain(client: *RobocolClient) void {
        _ = client.refs.fetchAdd(1, .monotonic);
    }

    /// Drop a reference; the last one frees the client.
    pub fn release(client: *RobocolClient) void {
        if (client.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = client.gpa;
        if (client.socket) |socket| socket.close(client.io);
        if (client.active_config_parsed) |p| p.deinit();
        if (client.configs_parsed) |p| p.deinit();
        if (client.op_modes_parsed) |p| p.deinit();
        if (client.telemetry_arena) |a| a.deinit();
        if (client.last_config_xml) |latest| gpa.free(latest.xml);
        inline for (.{ "peer", "robot_sdk", "robot_name", "active_op_mode", "robot_battery", "robot_error", "robot_notice" }) |field| {
            if (@field(client.snap, field)) |text| gpa.free(text);
        }
        gpa.free(client.peer_text);
        gpa.destroy(client);
    }

    fn lock(client: *RobocolClient) void {
        client.mutex.lockUncancelable(client.io);
    }

    fn unlock(client: *RobocolClient) void {
        client.mutex.unlock(client.io);
    }

    /// The snapshot as the UI sees it. Hold `mutex`; the result points into the client.
    fn currentView(client: *RobocolClient) RobotSnapshot {
        var view = client.snap;
        view.connected = if (view.last_packet_ms) |last| Io.Clock.real.now(client.io).toMilliseconds() -| last < 4_000 else false;
        view.config_applying = client.operation.state.load(.monotonic) != .unlocked;
        return view;
    }

    /// Copy the snapshot out. Call `deinit` on the result.
    pub fn snapshot(client: *RobocolClient) Allocator.Error!Snapshot {
        var arena: std.heap.ArenaAllocator = .init(client.gpa);
        errdefer arena.deinit();
        client.lock();
        defer client.unlock();
        const value = try deepClone(arena.allocator(), client.currentView());
        return .{ .arena = arena, .value = value };
    }

    /// The page's snapshot copied into `a`.
    pub fn pageSnapshot(client: *RobocolClient, a: Allocator) Allocator.Error!PageSnapshot {
        client.lock();
        defer client.unlock();
        return deepClone(a, PageSnapshot.of(client.currentView()));
    }

    /// Connection status copied into `a`.
    pub fn connectionStatus(client: *RobocolClient, a: Allocator) Allocator.Error!ConnectionStatus {
        client.lock();
        defer client.unlock();
        const view = client.currentView();
        return deepClone(a, ConnectionStatus{
            .connected = view.connected,
            .peer_conflict = view.peer_conflict,
            .config_applying = view.config_applying,
            .answered = view.last_packet_ms != null,
            .peer = view.peer,
            .robot_name = view.robot_name,
            .robot_sdk = view.robot_sdk,
            .robot_battery = view.robot_battery,
        });
    }

    /// Config and OpMode lists copied into `a`.
    pub fn lists(client: *RobocolClient, a: Allocator) Allocator.Error!Lists {
        client.lock();
        defer client.unlock();
        return deepClone(a, Lists{
            .active_config = if (client.snap.active_config) |config| config.name else null,
            .configs = client.snap.configs,
            .op_modes = client.snap.op_modes,
        });
    }

    /// Telemetry lines copied into `a`.
    pub fn telemetry(client: *RobocolClient, a: Allocator) Allocator.Error![]const TelemetryLine {
        client.lock();
        defer client.unlock();
        return deepClone(a, client.telemetry_lines);
    }

    pub fn disconnect(client: *RobocolClient) void {
        client.log.record("disconnect", .{ .peer = client.peer_text });
        client.running.store(false, .release);
        // Close the socket now, so a reconnect can bind the port before the worker threads exit.
        {
            client.socket_mutex.lockUncancelable(client.io);
            defer client.socket_mutex.unlock(client.io);
            if (client.socket) |socket| socket.close(client.io);
            client.socket = null;
        }
        client.lock();
        defer client.unlock();
        client.snap.connected = false;
    }

    pub fn refreshMetadata(client: *RobocolClient) void {
        client.log.record("refresh_metadata", .{});
        client.sendCommand(CMD_REQUEST_ACTIVE_CONFIG, "") catch {};
        client.sendCommand(CMD_REQUEST_OP_MODE_LIST, "") catch {};
        client.sendCommand(CMD_REQUEST_CONFIGURATIONS, "") catch {};
        client.sendCommand(CMD_REQUEST_INSPECTION_REPORT, "") catch {};
    }

    pub fn clearRobotMessages(client: *RobocolClient) void {
        client.lock();
        defer client.unlock();
        client.clearRobotMessagesLocked();
    }

    fn clearRobotMessagesLocked(client: *RobocolClient) void {
        setString(client.gpa, &client.snap.robot_error, null);
        setString(client.gpa, &client.snap.robot_notice, null);
    }

    pub fn initOpMode(client: *RobocolClient, name: []const u8, diag: *Diag) !void {
        if (!client.operation.tryLock()) return diag.fail(busy_message, .{});
        defer client.operation.unlock(client.io);
        client.log.record("init_op_mode", .{ .name = name });
        try client.sendCommandDiag(CMD_INIT_OP_MODE, name, diag);
        client.lock();
        defer client.unlock();
        client.clearRobotMessagesLocked();
    }

    pub fn runOpMode(client: *RobocolClient, name: []const u8, diag: *Diag) !void {
        if (!client.operation.tryLock()) return diag.fail(busy_message, .{});
        defer client.operation.unlock(client.io);
        client.log.record("run_op_mode", .{ .name = name });
        try client.sendCommandDiag(CMD_RUN_OP_MODE, name, diag);
    }

    pub fn stopOpMode(client: *RobocolClient, diag: *Diag) !void {
        client.log.record("stop_op_mode", .{ .name = DEFAULT_OP_MODE_NAME });
        try client.sendCommandDiag(CMD_INIT_OP_MODE, DEFAULT_OP_MODE_NAME, diag);
    }

    /// JSON for the RC's own metadata of a config, or a local one by name.
    fn configJson(client: *RobocolClient, a: Allocator, config_name: []const u8) Allocator.Error![]u8 {
        client.lock();
        defer client.unlock();
        for (client.snap.configs) |candidate| {
            if (std.ascii.eqlIgnoreCase(candidate.name, config_name)) return std.json.Stringify.valueAlloc(a, candidate, .{});
        }
        return std.json.Stringify.valueAlloc(a, RobotConfigFile.local(config_name), .{});
    }

    /// The config's XML, allocated in `a`.
    pub fn downloadConfigXml(client: *RobocolClient, a: Allocator, config_name: []const u8, diag: *Diag) ![]u8 {
        client.log.record("download_config_xml", .{ .config_name = config_name });
        const config_json = try client.configJson(a, config_name);
        const start_seq = blk: {
            client.lock();
            defer client.unlock();
            break :blk if (client.last_config_xml) |latest| latest.seq else 0;
        };
        try client.sendCommandDiag(CMD_REQUEST_PARTICULAR_CONFIGURATION, config_json, diag);

        const deadline = Io.Clock.awake.now(client.io).addDuration(.fromSeconds(3));
        while (Io.Clock.awake.now(client.io).compare(.lt, deadline)) {
            {
                client.lock();
                defer client.unlock();
                if (client.last_config_xml) |latest| {
                    if (latest.seq > start_seq) return a.dupe(u8, latest.xml);
                }
            }
            client.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return diag.fail("timed out waiting for robot response", .{});
    }

    /// Upload a config. The RC also activates it, so restart the runtime and wait for fresh metadata.
    pub fn saveConfigXml(client: *RobocolClient, config_name: []const u8, xml: []const u8, diag: *Diag) !void {
        if (!client.operation.tryLock()) return diag.fail(busy_message, .{});
        defer client.operation.unlock(client.io);
        client.log.record("save_config_xml", .{ .config_name = config_name, .xml_bytes = xml.len });
        const config: RobotConfigFile = .local(config_name);
        const config_json = try std.json.Stringify.valueAlloc(client.gpa, config, .{});
        defer client.gpa.free(config_json);
        const payload = try std.mem.concat(client.gpa, u8, &.{ config_json, ";", xml });
        defer client.gpa.free(payload);
        const baseline = client.takeBaselineAndClear();
        try client.sendCommandDiag(CMD_SAVE_CONFIGURATION, payload, diag);
        try client.waitForConfigSelection(config.name, baseline, diag);
        try client.restartForConfig(config.name, diag);
    }

    /// Delete a config from the Robot Controller, selected by name.
    pub fn deleteConfig(client: *RobocolClient, config_name: []const u8, diag: *Diag) !void {
        if (!client.operation.tryLock()) return diag.fail(busy_message, .{});
        defer client.operation.unlock(client.io);
        client.log.record("delete_config", .{ .config_name = config_name });
        const config_json = try client.configJson(client.gpa, config_name);
        defer client.gpa.free(config_json);
        try client.sendCommandDiag(CMD_DELETE_CONFIGURATION, config_json, diag);
        client.io.sleep(.fromMilliseconds(150), .awake) catch {};
        client.refreshMetadata();
    }

    /// Activate a config on the RC by name. Returns the new active config, copied into `a`.
    pub fn activateConfig(client: *RobocolClient, a: Allocator, config_name: []const u8, diag: *Diag) !?RobotConfigFile {
        if (!client.operation.tryLock()) return diag.fail(busy_message, .{});
        defer client.operation.unlock(client.io);
        client.log.record("activate_config", .{ .config_name = config_name });
        const config_json = try client.configJson(client.gpa, config_name);
        defer client.gpa.free(config_json);
        const baseline = client.takeBaselineAndClear();
        try client.sendCommandDiag(CMD_ACTIVATE_CONFIGURATION, config_json, diag);
        // The name the RC will report: from the JSON we sent.
        const sent = try std.json.parseFromSlice(RobotConfigFile, client.gpa, config_json, json_options);
        defer sent.deinit();
        try client.waitForConfigSelection(sent.value.name, baseline, diag);
        try client.restartForConfig(sent.value.name, diag);
        client.lock();
        defer client.unlock();
        return deepClone(a, client.snap.active_config);
    }

    fn takeBaselineAndClear(client: *RobocolClient) RuntimeObservations {
        client.lock();
        defer client.unlock();
        client.clearRobotMessagesLocked();
        return client.observations;
    }

    fn observationsNow(client: *RobocolClient) RuntimeObservations {
        client.lock();
        defer client.unlock();
        return client.observations;
    }

    fn waitForConfigSelection(client: *RobocolClient, name: []const u8, baseline: RuntimeObservations, diag: *Diag) !void {
        const Ctx = struct {
            client: *RobocolClient,
            name: []const u8,
            baseline: RuntimeObservations,
            fn ready(ctx: @This()) bool {
                ctx.client.lock();
                defer ctx.client.unlock();
                return ctx.client.observations.active_config > ctx.baseline.active_config and
                    ctx.client.hasActiveConfigLocked(ctx.name);
            }
            fn refresh(ctx: @This()) !void {
                try ctx.client.sendCommand(CMD_REQUEST_ACTIVE_CONFIG, "");
            }
        };
        try client.waitFor("configuration selection", 5_000, Ctx{ .client = client, .name = name, .baseline = baseline }, diag);
    }

    pub fn hasActiveConfig(client: *RobocolClient, name: []const u8) bool {
        client.lock();
        defer client.unlock();
        return client.hasActiveConfigLocked(name);
    }

    fn hasActiveConfigLocked(client: *RobocolClient, name: []const u8) bool {
        const config = client.snap.active_config orelse return false;
        return std.ascii.eqlIgnoreCase(config.name, name);
    }

    fn restartForConfig(client: *RobocolClient, name: []const u8, diag: *Diag) !void {
        const baseline = client.observationsNow();
        client.log.record("restart_robot", .{ .config_name = name });
        try client.sendCommandDiag(CMD_RESTART_ROBOT, "", diag);
        // A cached Running state or a matching name proves nothing; require a new non-running -> Running cycle.
        const Restart = struct {
            client: *RobocolClient,
            baseline: RuntimeObservations,
            fn ready(ctx: @This()) bool {
                return ctx.client.observationsNow().restartedSince(ctx.baseline);
            }
            fn refresh(_: @This()) !void {}
        };
        try client.waitFor("robot runtime restart", 25_000, Restart{ .client = client, .baseline = baseline }, diag);

        const Metadata = struct {
            client: *RobocolClient,
            name: []const u8,
            before: RuntimeObservations,
            fn ready(ctx: @This()) bool {
                ctx.client.lock();
                defer ctx.client.unlock();
                const current = ctx.client.observations;
                return current.active_config > ctx.before.active_config and
                    current.op_modes > ctx.before.op_modes and
                    current.configs > ctx.before.configs and
                    ctx.client.hasActiveConfigLocked(ctx.name);
            }
            fn refresh(ctx: @This()) !void {
                try ctx.client.sendCommand(CMD_REQUEST_ACTIVE_CONFIG, "");
                try ctx.client.sendCommand(CMD_REQUEST_OP_MODE_LIST, "");
                try ctx.client.sendCommand(CMD_REQUEST_CONFIGURATIONS, "");
            }
        };
        try client.waitFor("configuration metadata after restart", 5_000, Metadata{
            .client = client,
            .name = name,
            .before = client.observationsNow(),
        }, diag);

        client.lock();
        defer client.unlock();
        setString(client.gpa, &client.snap.active_op_mode, DEFAULT_OP_MODE_NAME);
        client.snap.op_mode_running = false;
        client.clearTelemetryLocked();
    }

    /// Wait until `ctx.ready()`, calling `ctx.refresh()` every 250 ms. Fails on timeout or a lost robot.
    pub fn waitFor(client: *RobocolClient, stage: []const u8, timeout_ms: i64, ctx: anytype, diag: *Diag) !void {
        const io = client.io;
        const deadline = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
        var next_refresh = Io.Clock.awake.now(io);
        while (true) {
            {
                client.lock();
                defer client.unlock();
                if (!client.running.load(.acquire) or client.snap.peer_conflict) {
                    return diag.fail("protocol error: {s}: robot disconnected or peer conflict", .{stage});
                }
                if (client.snap.robot_error) |robot_error| {
                    if (std.mem.trim(u8, robot_error, &std.ascii.whitespace).len > 0) return diag.fail("protocol error: {s}: {s}", .{ stage, robot_error });
                }
            }
            if (ctx.ready()) return;
            const now = Io.Clock.awake.now(io);
            if (now.compare(.gte, deadline)) {
                return diag.fail("protocol error: timed out waiting for {s}; configuration may be selected but hardware reload is unconfirmed", .{stage});
            }
            if (now.compare(.gte, next_refresh)) {
                ctx.refresh() catch |err| return diag.fail("network error: {s}", .{@errorName(err)});
                next_refresh = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(250));
            }
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }

    fn receiveLoop(client: *RobocolClient) void {
        defer client.release();
        const io = client.io;
        const buf = client.gpa.alloc(u8, 65_520) catch return;
        defer client.gpa.free(buf);
        const poll: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
        while (client.running.load(.acquire)) {
            const received = blk: {
                client.socket_mutex.lockUncancelable(io);
                defer client.socket_mutex.unlock(io);
                const socket = client.socket orelse break;
                break :blk socket.receiveTimeout(io, buf, poll);
            };
            if (received) |message| {
                if (sameHost(message.from, client.peer)) client.handleDatagram(message.data);
            } else |err| switch (err) {
                error.Timeout => io.sleep(.fromMilliseconds(10), .awake) catch {},
                else => {
                    client.log.record("error", .{ .message = @errorName(err) });
                    io.sleep(.fromMilliseconds(100), .awake) catch {};
                },
            }
        }
    }

    fn heartbeatLoop(client: *RobocolClient) void {
        defer client.release();
        while (client.running.load(.acquire)) {
            client.sendPeerDiscovery() catch {};
            client.sendHeartbeat() catch {};
            client.sendKeepalive() catch {};
            client.io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }

    pub fn handleDatagram(client: *RobocolClient, data: []const u8) void {
        if (data.len < 3) return;
        {
            client.lock();
            defer client.unlock();
            client.snap.last_packet_ms = Io.Clock.real.now(client.io).toMilliseconds();
            client.snap.connected = true;
        }
        switch (data[0]) {
            1 => {
                client.log.record("rx_heartbeat", .{ .bytes = data.len });
                client.handleHeartbeat(data);
            },
            3 => client.handlePeerDiscovery(data),
            4 => client.handleCommand(data),
            5 => client.handleTelemetry(data),
            else => |other| client.log.record("rx_packet", .{ .type = other, .bytes = data.len }),
        }
    }

    fn handlePeerDiscovery(client: *RobocolClient, data: []const u8) void {
        // PeerDiscovery layout (SDK 12.0):
        //   [0] msg type  [1..3] payload size  [3] robocol version
        //   [4] peer type  [5..7] sequence  [7] sdk build month
        //   [8..10] sdk build year  [10] sdk major  [11] sdk minor
        // Peer type 3: the RC already has another Driver Station.
        if (data.len < 5) return;
        const conflict = data[4] == 3;
        const robocol_version = data[3];
        var sdk_buf: [32]u8 = undefined;
        const sdk: ?[]const u8 = if (data.len >= 12)
            std.fmt.bufPrint(&sdk_buf, "{d}.{d} ({d}-{d:0>2})", .{ data[10], data[11], std.mem.readInt(u16, data[8..10], .big), data[7] }) catch unreachable
        else
            null;
        const changed = blk: {
            client.lock();
            defer client.unlock();
            const same_sdk = if (client.snap.robot_sdk) |old| (sdk != null and std.mem.eql(u8, old, sdk.?)) else sdk == null;
            const changed = client.snap.peer_conflict != conflict or !same_sdk;
            client.snap.peer_conflict = conflict;
            if (!same_sdk) setString(client.gpa, &client.snap.robot_sdk, sdk);
            break :blk changed;
        };
        if (changed) {
            client.log.record("peer_discovery", .{
                .peer_type = data[4],
                .conflict = conflict,
                .robocol_version = robocol_version,
                .sdk = sdk,
            });
        }
    }

    fn handleHeartbeat(client: *RobocolClient, data: []const u8) void {
        if (data.len < 14) return;
        client.lock();
        defer client.unlock();
        client.snap.robot_state = robotStateName(@bitCast(data[13]));
    }

    pub fn handleCommand(client: *RobocolClient, data: []const u8) void {
        const command = decodeCommand(data) catch {
            client.log.record("decode_command_error", .{ .bytes = data.len });
            return;
        };
        client.log.record("rx_command", .{
            .name = command.name,
            .acknowledged = command.acknowledged,
            .extra_bytes = command.extra.len,
        });
        if (command.acknowledged) return;
        client.sendCommandAck(command) catch {};

        const name = command.name;
        const extra = command.extra;
        const gpa = client.gpa;
        const eql = std.mem.eql;

        // Parse outside the lock; JSON is copied, the packet buffer is reused.
        if (eql(u8, name, CMD_NOTIFY_ACTIVE_CONFIGURATION)) {
            const parsed = std.json.parseFromSlice(RobotConfigFile, gpa, extra, json_options) catch return;
            client.log.record("active_config", .{ .name = parsed.value.name, .location = parsed.value.location });
            client.lock();
            defer client.unlock();
            if (command.timestamp <= client.observations.active_config) return parsed.deinit();
            if (client.active_config_parsed) |old| old.deinit();
            client.active_config_parsed = parsed;
            client.snap.active_config = parsed.value;
            client.observations.active_config = command.timestamp;
        } else if (eql(u8, name, CMD_NOTIFY_OP_MODE_LIST)) {
            const parsed = std.json.parseFromSlice([]OpModeMeta, gpa, extra, json_options) catch return;
            client.log.record("op_mode_list", .{ .count = parsed.value.len });
            var kept: usize = 0;
            for (parsed.value) |mode| {
                if (eql(u8, mode.flavor, "SYSTEM")) continue;
                parsed.value[kept] = mode;
                kept += 1;
            }
            const modes = parsed.value[0..kept];
            // Like the official DS, list UTILITY OpModes after the others. The sort is stable.
            std.mem.sort(OpModeMeta, modes, {}, utilityLast);
            client.lock();
            defer client.unlock();
            if (command.timestamp <= client.observations.op_modes) return parsed.deinit();
            if (client.op_modes_parsed) |old| old.deinit();
            client.op_modes_parsed = parsed;
            client.snap.op_modes = modes;
            client.observations.op_modes = command.timestamp;
        } else if (eql(u8, name, CMD_REQUEST_CONFIGURATIONS_RESP)) {
            const parsed = std.json.parseFromSlice([]RobotConfigFile, gpa, extra, json_options) catch return;
            client.log.record("config_list", .{ .count = parsed.value.len });
            client.lock();
            defer client.unlock();
            if (command.timestamp <= client.observations.configs) return parsed.deinit();
            if (client.configs_parsed) |old| old.deinit();
            client.configs_parsed = parsed;
            client.snap.configs = parsed.value;
            client.observations.configs = command.timestamp;
        } else if (eql(u8, name, CMD_NOTIFY_ROBOT_STATE)) {
            const state = std.fmt.parseInt(i8, extra, 10) catch return;
            client.lock();
            defer client.unlock();
            if (command.timestamp <= client.observations.state) return;
            client.observations.observeState(command.timestamp, state);
            client.snap.robot_state = robotStateName(state);
            if (state == 4) setString(gpa, &client.snap.robot_error, "robot emergency stop");
        } else if (eql(u8, name, CMD_NOTIFY_INIT_OP_MODE) or eql(u8, name, CMD_NOTIFY_RUN_OP_MODE)) {
            client.lock();
            defer client.unlock();
            setString(gpa, &client.snap.active_op_mode, extra);
            client.snap.op_mode_running = eql(u8, name, CMD_NOTIFY_RUN_OP_MODE);
        } else if (eql(u8, name, CMD_REQUEST_PARTICULAR_CONFIGURATION_RESP)) {
            client.log.record("config_xml_received", .{ .xml_bytes = extra.len });
            const xml = gpa.dupe(u8, extra) catch return;
            client.lock();
            defer client.unlock();
            if (client.last_config_xml) |old| gpa.free(old.xml);
            // Strictly increasing, even for two replies in one millisecond.
            const previous = if (client.last_config_xml) |old| old.seq else 0;
            client.last_config_xml = .{ .seq = @max(Io.Clock.real.now(client.io).toMilliseconds(), previous + 1), .xml = xml };
        } else if (eql(u8, name, CMD_SHOW_STACKTRACE)) {
            client.log.record("robot_stacktrace", .{ .text = extra });
            client.lock();
            defer client.unlock();
            setString(gpa, &client.snap.robot_error, extra);
        } else if (eql(u8, name, CMD_REQUEST_INSPECTION_REPORT_RESP)) {
            const parsed = std.json.parseFromSlice(std.json.Value, gpa, extra, .{}) catch null;
            defer if (parsed) |p| p.deinit();
            const device_name: ?[]const u8 = blk: {
                const report = parsed orelse break :blk null;
                if (report.value != .object) break :blk null;
                const value = report.value.object.get("deviceName") orelse break :blk null;
                if (value != .string or std.mem.trim(u8, value.string, &std.ascii.whitespace).len == 0) break :blk null;
                break :blk value.string;
            };
            client.log.record("inspection_report", .{ .device_name = device_name });
            if (device_name) |text| {
                client.lock();
                defer client.unlock();
                setString(gpa, &client.snap.robot_name, text);
            }
        } else if (eql(u8, name, CMD_SHOW_TOAST)) {
            const parsed = std.json.parseFromSlice(std.json.Value, gpa, extra, .{}) catch null;
            defer if (parsed) |p| p.deinit();
            const message = toastMessage(if (parsed) |p| p.value else null, extra);
            client.log.record("robot_toast", .{ .text = message });
            client.lock();
            defer client.unlock();
            setString(gpa, &client.snap.robot_notice, message);
        }
    }

    fn handleTelemetry(client: *RobocolClient, data: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(client.gpa);
        const a = arena.allocator();
        const entries = decodeTelemetry(a, data) catch {
            arena.deinit();
            client.log.record("decode_telemetry_error", .{ .bytes = data.len });
            return;
        };
        if (client.log.enabled.load(.monotonic)) {
            const logged: []TelemetryLine = a.alloc(TelemetryLine, entries.len) catch &.{};
            for (logged, entries[0..logged.len]) |*line, entry| line.* = .{ .key = entry.key, .value = truncateChars(entry.value, 160) };
            client.log.record("rx_telemetry", .{ .entries = logged });
        }
        var battery: ?[]const u8 = null;
        var lines: std.ArrayList(TelemetryLine) = .empty;
        for (entries) |entry| {
            const key = entry.key;
            const value = entry.value;
            if (std.mem.eql(u8, key, ROBOT_BATTERY_KEY)) {
                battery = value;
            } else if (std.mem.eql(u8, key, "$System$None$") and std.mem.trim(u8, value, &std.ascii.whitespace).len == 0) {
                continue;
            } else if (key.len > 0 and key[0] == 0) {
                if (std.mem.trim(u8, value, &std.ascii.whitespace).len == 0) continue;
                lines.append(a, .{ .key = "", .value = value }) catch continue;
            } else if (std.mem.trim(u8, key, &std.ascii.whitespace).len == 0 and std.mem.trim(u8, value, &std.ascii.whitespace).len == 0) {
                continue;
            } else {
                lines.append(a, entry) catch continue;
            }
        }

        client.lock();
        defer client.unlock();
        if (battery) |value| setString(client.gpa, &client.snap.robot_battery, value);
        if (lines.items.len == 0) {
            arena.deinit();
            return;
        }
        client.clearTelemetryLocked();
        client.telemetry_arena = arena;
        client.telemetry_lines = lines.items;
    }

    fn clearTelemetryLocked(client: *RobocolClient) void {
        if (client.telemetry_arena) |arena| arena.deinit();
        client.telemetry_arena = null;
        client.telemetry_lines = &.{};
    }

    /// Advertise as an SDK 12.0 DS built 2026-09. Keep in step with the SDK, or the RC warns.
    fn sendPeerDiscovery(client: *RobocolClient) !void {
        const seq = client.nextSeq();
        var packet: [13]u8 = undefined;
        packet[0] = 3;
        std.mem.writeInt(u16, packet[1..3], 10, .big);
        packet[3] = ROBOCOL_VERSION;
        packet[4] = 1;
        std.mem.writeInt(u16, packet[5..7], seq, .big);
        packet[7] = SDK_BUILD_MONTH;
        std.mem.writeInt(u16, packet[8..10], SDK_BUILD_YEAR, .big);
        packet[10] = SDK_MAJOR_VERSION;
        packet[11] = SDK_MINOR_VERSION;
        packet[12] = 0;
        try client.sendRaw(&packet);
    }

    fn sendHeartbeat(client: *RobocolClient) !void {
        var payload: [8 + 1 + 8 * 3 + 1 + 3]u8 = undefined;
        const elapsed = client.start.untilNow(client.io, .awake).nanoseconds;
        std.mem.writeInt(i64, payload[0..8], @intCast(std.math.clamp(elapsed, 0, std.math.maxInt(i64))), .big);
        payload[8] = 0;
        std.mem.writeInt(i64, payload[9..17], Io.Clock.real.now(client.io).toMilliseconds(), .big);
        std.mem.writeInt(i64, payload[17..25], 0, .big);
        std.mem.writeInt(i64, payload[25..33], 0, .big);
        payload[33] = 3;
        @memcpy(payload[34..37], "UTC");
        try client.sendPacket(1, &payload);
    }

    /// Send an encoded Gamepad payload (Robocol msg type 2).
    pub fn sendGamepad(client: *RobocolClient, payload: []const u8) !void {
        try client.sendPacket(2, payload);
    }

    fn sendKeepalive(client: *RobocolClient) !void {
        try client.sendPacket(6, &.{0});
    }

    pub fn sendCommand(client: *RobocolClient, name: []const u8, extra: []const u8) !void {
        client.log.record("tx_command", .{ .name = name, .extra_bytes = extra.len });
        const packet = try encodeCommand(client.gpa, client.nextSeq(), nowNanos(client.io), false, name, extra);
        defer client.gpa.free(packet);
        try client.sendRaw(packet);
    }

    fn sendCommandDiag(client: *RobocolClient, name: []const u8, extra: []const u8, diag: *Diag) !void {
        client.sendCommand(name, extra) catch |err| switch (err) {
            error.NotConnected => return diag.fail("network error: robot disconnected", .{}),
            else => return diag.fail("network error: {s}", .{@errorName(err)}),
        };
    }

    fn sendCommandAck(client: *RobocolClient, command: CommandPacket) !void {
        const packet = try encodeCommand(client.gpa, client.nextSeq(), command.timestamp, true, command.name, "");
        defer client.gpa.free(packet);
        try client.sendRaw(packet);
    }

    fn sendPacket(client: *RobocolClient, msg_type: u8, payload: []const u8) !void {
        var stack: [256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&stack);
        const a = if (payload.len + 5 <= stack.len) fba.allocator() else client.gpa;
        const packet = try a.alloc(u8, 5 + payload.len);
        defer a.free(packet);
        packet[0] = msg_type;
        std.mem.writeInt(u16, packet[1..3], @truncate(payload.len), .big);
        std.mem.writeInt(u16, packet[3..5], client.nextSeq(), .big);
        @memcpy(packet[5..], payload);
        try client.sendRaw(packet);
    }

    pub fn sendRaw(client: *RobocolClient, packet: []const u8) !void {
        client.socket_mutex.lockUncancelable(client.io);
        defer client.socket_mutex.unlock(client.io);
        const socket = client.socket orelse return error.NotConnected;
        try socket.send(client.io, &client.peer, packet);
    }

    fn nextSeq(client: *RobocolClient) u16 {
        return client.sequence.fetchAdd(1, .monotonic);
    }
};

fn utilityLast(_: void, a: OpModeMeta, b: OpModeMeta) bool {
    return !std.mem.eql(u8, a.flavor, "UTILITY") and std.mem.eql(u8, b.flavor, "UTILITY");
}

fn sameHost(a: net.IpAddress, b: net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| b == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes),
        .ip6 => |x| b == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes),
    };
}

/// Resolve "host" or "host:port" to an IPv4 address. Only the simulator needs a port.
pub fn robotAddress(io: Io, host: []const u8, diag: *Diag) error{Failed}!net.IpAddress {
    return resolveAddress(io, host, ROBOCOL_PORT, diag);
}

/// The RC's web server for a robot address: port 8080 unless the address names a port
/// (the simulator serves HTTP on its Robocol port number).
pub fn webAddress(io: Io, host: []const u8, diag: *Diag) error{Failed}!net.IpAddress {
    return resolveAddress(io, host, RC_HTTP_PORT, diag);
}

fn resolveAddress(io: Io, host_in: []const u8, default_port: u16, diag: *Diag) error{Failed}!net.IpAddress {
    const host = std.mem.trim(u8, host_in, &std.ascii.whitespace);
    var name = host;
    var port = default_port;
    if (std.mem.findScalarLast(u8, host, ':')) |colon| {
        // Only one colon: "name:port". More would be IPv6, which is unsupported.
        if (std.mem.findScalar(u8, host, ':') == colon) {
            port = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return diag.fail("invalid robot address", .{});
            name = host[0..colon];
        }
    }
    if (net.Ip4Address.parse(name, port)) |ip4| return .{ .ip4 = ip4 } else |_| {}
    // The local socket is IPv4 only.
    const host_name = net.HostName.init(name) catch return diag.fail("invalid robot address", .{});
    var buffer: [16]net.HostName.LookupResult = undefined;
    var queue: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
    host_name.lookup(io, &queue, .{ .port = port, .family = .ip4 }) catch {};
    var found: ?net.IpAddress = null;
    while (queue.getOneUncancelable(io)) |result| switch (result) {
        .address => |address| if (found == null and address == .ip4) {
            found = address;
        },
        .canonical_name => {},
    } else |_| {}
    return found orelse diag.fail("invalid robot address", .{});
}

// A real RC replies to 20884. The simulator replies to the source port, so use a free one.
pub fn bindSocket(io: Io, peer: net.IpAddress, diag: *Diag) error{Failed}!net.Socket {
    const port: u16 = if (peer.getPort() == ROBOCOL_PORT) ROBOCOL_PORT else 0;
    return bindRequiredSocket(io, .{ .ip4 = .unspecified(port) }, diag);
}

pub fn bindRequiredSocket(io: Io, address: net.IpAddress, diag: *Diag) error{Failed}!net.Socket {
    // The RC replies to the fixed port, so an ephemeral port would never receive.
    return address.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| switch (err) {
        error.AddressInUse => diag.fail(
            "Cannot connect: UDP port {d} is already in use. Close other Eclipse WebStation or Driver Station instances, then try Connect again. FTC robot replies require this port.",
            .{address.getPort()},
        ),
        else => diag.fail("network error: {s}", .{@errorName(err)}),
    };
}

pub const CommandPacket = struct {
    timestamp: i64,
    acknowledged: bool,
    /// Both point into the packet.
    name: []const u8,
    extra: []const u8,
};

pub fn encodeCommand(a: Allocator, seq: u16, timestamp: i64, acknowledged: bool, name: []const u8, extra: []const u8) Allocator.Error![]u8 {
    const payload_len = if (acknowledged) 8 + 1 + 2 + name.len else 8 + 1 + 2 + name.len + 2 + extra.len;
    var packet: std.ArrayList(u8) = try .initCapacity(a, 5 + payload_len);
    errdefer packet.deinit(a);
    packet.appendAssumeCapacity(4);
    appendInt(&packet, u16, @truncate(payload_len));
    appendInt(&packet, u16, seq);
    appendInt(&packet, i64, timestamp);
    packet.appendAssumeCapacity(@intFromBool(acknowledged));
    appendInt(&packet, u16, @truncate(name.len));
    packet.appendSliceAssumeCapacity(name);
    if (!acknowledged) {
        appendInt(&packet, u16, @truncate(extra.len));
        packet.appendSliceAssumeCapacity(extra);
    }
    return packet.toOwnedSlice(a);
}

fn appendInt(list: *std.ArrayList(u8), comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    list.appendSliceAssumeCapacity(&bytes);
}

const ShortPacket = error{ShortPacket};

const PacketReader = struct {
    data: []const u8,
    offset: usize = 5,

    fn take(r: *PacketReader, len: usize) ShortPacket![]const u8 {
        if (r.offset + len > r.data.len) return error.ShortPacket;
        defer r.offset += len;
        return r.data[r.offset..][0..len];
    }

    fn int(r: *PacketReader, comptime T: type) ShortPacket!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    fn string(r: *PacketReader, len: usize) ShortPacket![]const u8 {
        const bytes = try r.take(len);
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.ShortPacket;
        return bytes;
    }
};

pub fn decodeCommand(data: []const u8) ShortPacket!CommandPacket {
    var r: PacketReader = .{ .data = data };
    const timestamp = try r.int(i64);
    const acknowledged = try r.int(u8) != 0;
    const name = try r.string(try r.int(u16));
    const extra = if (acknowledged) "" else try r.string(try r.int(u16));
    return .{ .timestamp = timestamp, .acknowledged = acknowledged, .name = name, .extra = extra };
}

/// Telemetry entries; keys and string values point into `data`.
pub fn decodeTelemetry(a: Allocator, data: []const u8) (ShortPacket || Allocator.Error)![]TelemetryLine {
    var r: PacketReader = .{ .data = data };
    _ = try r.int(i64); // timestamp
    _ = try r.int(u8); // sorted
    _ = try r.int(u8); // robot state
    _ = try r.string(try r.int(u8)); // tag

    var result: std.ArrayList(TelemetryLine) = .empty;
    const string_count = try r.int(u8);
    for (0..string_count) |_| {
        const key = try r.string(try r.int(u16));
        const value = try r.string(try r.int(u16));
        try result.append(a, .{ .key = key, .value = value });
    }
    const number_count = try r.int(u8);
    for (0..number_count) |_| {
        const key = try r.string(try r.int(u16));
        const value: f32 = @bitCast(try r.int(u32));
        try result.append(a, .{ .key = key, .value = try std.fmt.allocPrint(a, "{d:.3}", .{value}) });
    }
    return result.items;
}

pub fn robotStateName(value: i8) []const u8 {
    return switch (value) {
        0 => "Not started",
        1 => "Init",
        2 => "Running",
        3 => "Stopped",
        4 => "Emergency stop",
        else => "Unknown",
    };
}

fn stripXmlExtension(name: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
    if (std.mem.endsWith(u8, trimmed, ".xml") or std.mem.endsWith(u8, trimmed, ".XML")) {
        return trimmed[0 .. trimmed.len - 4];
    }
    return trimmed;
}

/// The toast text: newer SDKs send a JSON `ShowToast`, older ones a plain string.
fn toastMessage(value: ?std.json.Value, extra: []const u8) []const u8 {
    if (value) |v| {
        if (v == .object) {
            if (v.object.get("message")) |message| {
                if (message == .string) return message.string;
            }
        }
    }
    return std.mem.trim(u8, extra, &std.ascii.whitespace);
}

/// At most `max` UTF-8 characters of `text`.
fn truncateChars(text: []const u8, max: usize) []const u8 {
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    var count: usize = 0;
    while (count < max) : (count += 1) {
        _ = it.nextCodepointSlice() orelse return text;
    }
    return text[0..it.i];
}

pub fn nowNanos(io: Io) i64 {
    const ns = Io.Clock.real.now(io).nanoseconds;
    return @intCast(std.math.clamp(ns, 0, std.math.maxInt(i64)));
}

/// Copy `value` and every slice it points to into `a`.
fn deepClone(a: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| try deepClone(a, v) else null,
        .pointer => |p| {
            if (p.size != .slice) @compileError("deepClone: only slices are supported");
            const copy = try a.alloc(p.child, value.len);
            for (copy, value) |*dst, src| dst.* = try deepClone(a, src);
            return copy;
        },
        .@"struct" => |s| {
            var copy: T = value;
            inline for (s.field_names) |name| {
                @field(copy, name) = try deepClone(a, @field(value, name));
            }
            return copy;
        },
        else => return value,
    }
}

/// Replace an owned optional string with a copy of `value`.
fn setString(gpa: Allocator, field: *?[]const u8, value: ?[]const u8) void {
    const copy: ?[]const u8 = if (value) |v| (gpa.dupe(u8, v) catch return) else null;
    if (field.*) |old| gpa.free(old);
    field.* = copy;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test deepClone {
    const Inner = struct { name: []const u8, n: u8 };
    const Outer = struct { items: []const Inner, label: ?[]const u8 };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var name = "abc".*;
    const items = [_]Inner{.{ .name = &name, .n = 1 }};
    const copy = try deepClone(arena.allocator(), Outer{ .items = &items, .label = "x" });
    name[0] = 'z';
    try testing.expectEqualStrings("abc", copy.items[0].name);
    try testing.expectEqualStrings("x", copy.label.?);
}

const TestRig = struct {
    log: SessionLog,
    client: *RobocolClient,
    robot: net.Socket,
    arena: std.heap.ArenaAllocator,

    fn init(rig: *TestRig) !void {
        const io = testing.io;
        rig.log = .init(testing.allocator, io);
        rig.arena = .init(testing.allocator);
        const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
        rig.robot = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
        const socket = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
        rig.client = try RobocolClient.create(testing.allocator, io, &rig.log, rig.robot.address, socket, 1);
    }

    fn deinit(rig: *TestRig) void {
        rig.client.release();
        rig.robot.close(testing.io);
        rig.log.deinit();
        rig.arena.deinit();
    }

    fn diag(rig: *TestRig) Diag {
        return .{ .allocator = rig.arena.allocator() };
    }
};

fn notify(client: *RobocolClient, timestamp: i64, name: []const u8, extra: []const u8) void {
    const packet = encodeCommand(testing.allocator, 1, timestamp, false, name, extra) catch unreachable;
    defer testing.allocator.free(packet);
    client.handleCommand(packet);
}

fn testDiag(arena: *std.heap.ArenaAllocator) Diag {
    return .{ .allocator = arena.allocator() };
}

test "robot address accepts ip, host and port" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag = testDiag(&arena);
    const rc = try robotAddress(testing.io, " 192.168.43.1 ", &diag);
    try testing.expectEqualSlices(u8, &.{ 192, 168, 43, 1 }, &rc.ip4.bytes);
    try testing.expectEqual(ROBOCOL_PORT, rc.getPort());
    const sim = try robotAddress(testing.io, "localhost:20885", &diag);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &sim.ip4.bytes);
    try testing.expectEqual(20885, sim.getPort());
    try testing.expectError(error.Failed, robotAddress(testing.io, "not an address", &diag));
    try testing.expectEqual(RC_HTTP_PORT, (try webAddress(testing.io, "192.168.43.1", &diag)).getPort());
    try testing.expectEqual(20885, (try webAddress(testing.io, "127.0.0.1:20885", &diag)).getPort());
}

test "simulator port binds a free local port" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag = testDiag(&arena);
    const socket = try bindSocket(testing.io, .{ .ip4 = .loopback(20885) }, &diag);
    defer socket.close(testing.io);
    try testing.expect(socket.address.getPort() != ROBOCOL_PORT);
}

test "occupied port returns actionable error instead of falling back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag = testDiag(&arena);
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const occupied = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    const address = occupied.address;
    try testing.expectError(error.Failed, bindRequiredSocket(io, address, &diag));
    try testing.expect(std.mem.find(u8, diag.message, "already in use") != null);
    try testing.expect(std.mem.find(u8, diag.message, "try Connect again") != null);
    occupied.close(io);
    const rebound = try bindRequiredSocket(io, address, &diag);
    defer rebound.close(io);
    try testing.expectEqual(address.getPort(), rebound.address.getPort());
}

test "disconnect releases socket even while workers retain client" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var diag = rig.diag();
    const address = rig.client.socket.?.address;
    rig.client.retain(); // like a worker thread
    rig.client.disconnect();
    const rebound = try bindRequiredSocket(testing.io, address, &diag);
    rebound.close(testing.io);
    try testing.expectError(error.NotConnected, rig.client.sendRaw(&.{ 1, 2, 3 }));
    rig.client.disconnect(); // Closing twice is harmless.
    rig.client.release();
}

test "restart requires new transition and ignores duplicates and reordering" {
    var states: RuntimeObservations = .{};
    states.observeState(10, 2);
    const baseline = states;
    states.observeState(11, 2);
    try testing.expect(!states.restartedSince(baseline));
    states.observeState(12, 1);
    states.observeState(11, 2);
    try testing.expect(!states.restartedSince(baseline));
    states.observeState(13, 2);
    try testing.expect(states.restartedSince(baseline));
    const next = states;
    states.observeState(12, 1);
    states.observeState(13, 2);
    try testing.expect(!states.restartedSince(next));
}

test "invalid or duplicate metadata is not fresh" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    const client = rig.client;
    notify(client, 10, CMD_NOTIFY_ACTIVE_CONFIGURATION, "invalid");
    try testing.expectEqual(0, client.observations.active_config);
    notify(client, 11, CMD_NOTIFY_ACTIVE_CONFIGURATION, "{\"name\":\"Test\"}");
    notify(client, 10, CMD_NOTIFY_ACTIVE_CONFIGURATION, "{\"name\":\"Old\"}");
    try testing.expect(client.hasActiveConfig("Test"));
    try testing.expectEqual(11, client.observations.active_config);
}

const Never = struct {
    fn ready(_: @This()) bool {
        return false;
    }
    fn refresh(_: @This()) !void {}
};

const Always = struct {
    fn ready(_: @This()) bool {
        return true;
    }
    fn refresh(_: @This()) !void {}
};

test "timeout and robot errors are failures" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var diag = rig.diag();
    const client = rig.client;
    try testing.expectError(error.Failed, client.waitFor("runtime restart", 1, Never{}, &diag));
    try testing.expect(std.mem.find(u8, diag.message, "timed out waiting for runtime restart") != null);
    setString(client.gpa, &client.snap.robot_error, "Hardware unavailable");
    try testing.expectError(error.Failed, client.waitFor("runtime restart", 1_000, Always{}, &diag));
    try testing.expect(std.mem.find(u8, diag.message, "Hardware unavailable") != null);
}

test "config change blocks init, start and concurrent changes" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var diag = rig.diag();
    const client = rig.client;
    try testing.expect(client.operation.tryLock());
    defer client.operation.unlock(testing.io);
    var snap = try client.snapshot();
    defer snap.deinit();
    try testing.expect(snap.value.config_applying);
    try testing.expectError(error.Failed, client.initOpMode("Drive", &diag));
    try testing.expectError(error.Failed, client.runOpMode("Drive", &diag));
    try testing.expectError(error.Failed, client.activateConfig(rig.arena.allocator(), "Test", &diag));
    try testing.expectError(error.Failed, client.saveConfigXml("Test", "<Robot/>", &diag));
}

test "fresh emergency stop and disconnect fail wait" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var diag = rig.diag();
    const client = rig.client;
    notify(client, 1, CMD_NOTIFY_ROBOT_STATE, "4");
    try testing.expectError(error.Failed, client.waitFor("restart", 1_000, Always{}, &diag));
    try testing.expect(std.mem.find(u8, diag.message, "emergency stop") != null);
    client.clearRobotMessages();
    client.disconnect();
    try testing.expectError(error.Failed, client.waitFor("restart", 1_000, Always{}, &diag));
    try testing.expect(std.mem.find(u8, diag.message, "disconnected") != null);
}

/// Plays the Robot Controller for `configFlow`.
fn fakeRobot(robot: net.Socket, responder: *RobocolClient, save: bool, failed: *bool) void {
    fakeRobotSteps(robot, responder, save) catch {
        failed.* = true;
    };
}

fn fakeRobotSteps(robot: net.Socket, responder: *RobocolClient, save: bool) !void {
    var timestamp: i64 = 10;
    var restarted = false;
    var saw_change = false;
    var fresh = [3]bool{ false, false, false };
    var buffer: [8192]u8 = undefined;
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    while (true) {
        const message = try robot.receiveTimeout(testing.io, &buffer, timeout);
        const command = try decodeCommand(message.data);
        if (command.acknowledged) continue;
        timestamp += 1;
        const name = command.name;
        const eql = std.mem.eql;
        if (eql(u8, name, CMD_SAVE_CONFIGURATION) or eql(u8, name, CMD_ACTIVATE_CONFIGURATION)) {
            try testing.expectEqual(save, eql(u8, name, CMD_SAVE_CONFIGURATION));
            saw_change = true;
        } else if (eql(u8, name, CMD_RESTART_ROBOT)) {
            try testing.expect(saw_change);
            try testing.expect(!restarted); // restart must only be requested once
            notify(responder, timestamp, CMD_NOTIFY_ROBOT_STATE, "1");
            timestamp += 1;
            notify(responder, timestamp, CMD_NOTIFY_ROBOT_STATE, "2");
            restarted = true;
        } else if (eql(u8, name, CMD_REQUEST_ACTIVE_CONFIG)) {
            notify(responder, timestamp, CMD_NOTIFY_ACTIVE_CONFIGURATION, "{\"name\":\"Test\"}");
            if (restarted) fresh[0] = true;
        } else if (eql(u8, name, CMD_REQUEST_OP_MODE_LIST)) {
            try testing.expect(restarted);
            notify(responder, timestamp, CMD_NOTIFY_OP_MODE_LIST, "[{\"name\":\"Drive\"}]");
            fresh[1] = true;
        } else if (eql(u8, name, CMD_REQUEST_CONFIGURATIONS)) {
            try testing.expect(restarted);
            notify(responder, timestamp, CMD_REQUEST_CONFIGURATIONS_RESP, "[{\"name\":\"Test\"}]");
            fresh[2] = true;
        } else {
            return error.UnexpectedCommand;
        }
        if (fresh[0] and fresh[1] and fresh[2]) return;
    }
}

fn configFlow(save: bool) !void {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    var diag = rig.diag();
    const client = rig.client;
    // Deliberately cache the same name/Running: neither proves application.
    notify(client, 1, CMD_NOTIFY_ACTIVE_CONFIGURATION, "{\"name\":\"Test\"}");
    notify(client, 2, CMD_NOTIFY_ROBOT_STATE, "2");
    var failed = false;
    const worker = try std.Thread.spawn(.{}, fakeRobot, .{ rig.robot, client, save, &failed });
    if (save) {
        try client.saveConfigXml("Test", "<Robot/>", &diag);
    } else {
        _ = try client.activateConfig(rig.arena.allocator(), "Test", &diag);
    }
    worker.join();
    try testing.expect(!failed);
    var snap = try client.snapshot();
    defer snap.deinit();
    try testing.expectEqualStrings("Drive", snap.value.op_modes[0].name);
    try testing.expectEqualStrings(DEFAULT_OP_MODE_NAME, snap.value.active_op_mode.?);
    try testing.expect(!snap.value.op_mode_running);
}

test "activation restarts and refreshes hardware metadata" {
    try configFlow(false);
}

test "upload restarts even when overwriting active config" {
    try configFlow(true);
}

test "op mode list hides SYSTEM and puts UTILITY last" {
    var rig: TestRig = undefined;
    try rig.init();
    defer rig.deinit();
    notify(rig.client, 1, CMD_NOTIFY_OP_MODE_LIST,
        \\[{"name":"Test","flavor":"UTILITY"},{"name":"A","flavor":"TELEOP"},
        \\ {"name":"$Stop$Robot$","flavor":"SYSTEM"},{"name":"B","flavor":"AUTONOMOUS","extra":1}]
    );
    var snap = try rig.client.snapshot();
    defer snap.deinit();
    try testing.expectEqual(3, snap.value.op_modes.len);
    try testing.expectEqualStrings("A", snap.value.op_modes[0].name);
    try testing.expectEqualStrings("B", snap.value.op_modes[1].name);
    try testing.expectEqualStrings("Test", snap.value.op_modes[2].name);
}
