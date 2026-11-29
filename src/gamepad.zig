//! Gamepads reported by the browser, and the Driver Station's send rules. Only gamepad1 is sent.
const std = @import("std");
const SessionLog = @import("log.zig").SessionLog;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Wire format of `Gamepad.toByteArray()` in SDK 12.0 (version 5, 60 bytes).
const GAMEPAD_VERSION: u8 = 5;
pub const GAMEPAD_PAYLOAD_SIZE = 60;
/// `Gamepad.Type` ordinal. Every pad is sent as an Xbox 360 controller.
const GAMEPAD_TYPE_XBOX_360: u8 = 2;
/// The DS stops resending a pad at rest this long (GAMEPAD_UPDATE_THRESHOLD).
const AT_REST_RESEND_MS: i64 = 1000;
/// Zeroed packets sent when a slot loses its pad, so the robot stops.
const NEUTRAL_REPEATS: u8 = 3;
/// Name shown for the on-screen, keyboard-driven gamepad.
const VIRTUAL_NAME = "Virtual Xbox 360 (keyboard)";
/// Zero all pads when the page is quiet this long, so a held key or stick does not keep driving.
/// The page repeats a report only while some input is active, so at rest it may stay silent.
const QUIET_ZERO_MS: i64 = 500;
const MAX_PADS = 8;

pub const GamepadState = struct {
    left_stick_x: f32 = 0,
    left_stick_y: f32 = 0,
    right_stick_x: f32 = 0,
    right_stick_y: f32 = 0,
    left_trigger: f32 = 0,
    right_trigger: f32 = 0,
    dpad_up: bool = false,
    dpad_down: bool = false,
    dpad_left: bool = false,
    dpad_right: bool = false,
    a: bool = false,
    b: bool = false,
    x: bool = false,
    y: bool = false,
    guide: bool = false,
    start: bool = false,
    back: bool = false,
    left_bumper: bool = false,
    right_bumper: bool = false,
    left_stick_button: bool = false,
    right_stick_button: bool = false,

    /// Same axes-only check as `Gamepad.atRest()`.
    fn atRest(s: GamepadState) bool {
        return s.left_stick_x == 0 and s.left_stick_y == 0 and
            s.right_stick_x == 0 and s.right_stick_y == 0 and
            s.left_trigger == 0 and s.right_trigger == 0;
    }

    fn eql(a: GamepadState, b: GamepadState) bool {
        inline for (@typeInfo(GamepadState).@"struct".field_names) |name| {
            if (@field(a, name) != @field(b, name)) return false;
        }
        return true;
    }

    /// Clamp values from the UI to the SDK ranges; non-finite values become 0.
    fn sanitized(s: GamepadState) GamepadState {
        var out = s;
        out.left_stick_x = clamp(s.left_stick_x, -1);
        out.left_stick_y = clamp(s.left_stick_y, -1);
        out.right_stick_x = clamp(s.right_stick_x, -1);
        out.right_stick_y = clamp(s.right_stick_y, -1);
        out.left_trigger = clamp(s.left_trigger, 0);
        out.right_trigger = clamp(s.right_trigger, 0);
        return out;
    }

    fn clamp(value: f32, min: f32) f32 {
        return if (std.math.isFinite(value)) std.math.clamp(value, min, 1) else 0;
    }

    /// Button bits in `toByteArray()` order (right_bumper is bit 0).
    fn buttonBits(s: GamepadState) i32 {
        const buttons = [_]bool{
            s.left_stick_button, s.right_stick_button, s.dpad_up,      s.dpad_down,
            s.dpad_left,         s.dpad_right,         s.a,            s.b,
            s.x,                 s.y,                  s.guide,        s.start,
            s.back,              s.left_bumper,        s.right_bumper,
        };
        var bits: i32 = 0;
        for (buttons) |pressed| bits = (bits << 1) | @intFromBool(pressed);
        return bits;
    }
};

pub const Payload = [GAMEPAD_PAYLOAD_SIZE]u8;

/// Encode a Gamepad payload (without the 5-byte Robocol header).
fn encodeGamepad(id: i32, timestamp_ms: i64, user: u8, state: GamepadState) Payload {
    var p: Payload = @splat(0);
    p[0] = GAMEPAD_VERSION;
    std.mem.writeInt(i32, p[1..5], id, .big);
    std.mem.writeInt(i64, p[5..13], timestamp_ms, .big);
    const axes = [_]f32{ state.left_stick_x, state.left_stick_y, state.right_stick_x, state.right_stick_y, state.left_trigger, state.right_trigger };
    for (axes, 0..) |value, i| std.mem.writeInt(u32, p[13 + 4 * i ..][0..4], @bitCast(value), .big);
    std.mem.writeInt(i32, p[37..41], state.buttonBits(), .big);
    p[41] = user;
    // LegacyType and Type share this ordinal.
    p[42] = GAMEPAD_TYPE_XBOX_360;
    p[43] = GAMEPAD_TYPE_XBOX_360;
    // Bytes 44..60: touchpad finger 1/2 x/y, not reported.
    return p;
}

/// `MathUtil.cleanMotionValues`: zero inside the deadzone, then rescale to the full [-1, 1].
fn cleanMotionValue(value: f32, deadzone: f32) f32 {
    if (value < deadzone and value > -deadzone) return 0;
    if (value > 1) return 1;
    if (value < -1) return -1;
    if (value > 0) return (value - deadzone) / (1 - deadzone);
    return (value + deadzone) / (1 - deadzone);
}

const Model = struct {
    name: []const u8,
    /// Stick deadzone from the DS's KnownGamepads table.
    deadzone: f32,
};

/// The DS's deadzone for gamepads it doesn't recognize.
const UNKNOWN_DEADZONE: f32 = 0.2;

/// Gamepads the SDK 12.0 Driver Station knows (KnownGamepads.Model).
fn knownModel(vendor: u16, product: u16) ?Model {
    const key = (@as(u32, vendor) << 16) | product;
    return switch (key) {
        0x054c_05c4, 0x054c_09cc => .{ .name = "Sony DualShock 4", .deadzone = 0.08 },
        0x054c_0ce6 => .{ .name = "Sony DualSense", .deadzone = 0.05 },
        0x046d_c21d => .{ .name = "Logitech F310", .deadzone = 0.06 },
        0x046d_c216 => .{ .name = "Logitech F310 (D mode)", .deadzone = 0.06 },
        0x7545_0104 => .{ .name = "Etpark gamepad", .deadzone = 0.05 },
        0x0c12_2e18 => .{ .name = "REV USB PS4-compatible gamepad", .deadzone = 0.0 },
        0x045e_028e => .{ .name = "Xbox 360 Controller", .deadzone = 0.15 },
        else => null,
    };
}

const Pad = struct {
    id: i32,
    name: []u8,
    is_virtual: bool,
    user: ?u8,
    state: GamepadState,
    /// Monotonic ms of the last state change; sent as the Gamepad timestamp.
    changed_ms: i64,
};

const NeutralPacket = struct {
    id: i32,
    user: u8,
    remaining: u8,
};

pub const GamepadInfo = struct {
    id: i32,
    name: []const u8,
    /// 1 for the gamepad driving gamepad1, null for the others.
    user: ?u8,
    state: GamepadState,
    /// True for the on-screen keyboard gamepad.
    is_virtual: bool,
};

pub const GamepadStatus = struct {
    pads: []const GamepadInfo,
};

/// One gamepad as reported by the page: the on-screen one, or a controller from the Gamepad API.
pub const PadReport = struct {
    virtual: bool = false,
    /// Index in `navigator.getGamepads()`; physical pads only.
    index: u32 = 0,
    /// `Gamepad.id`; physical pads only. Chromium and Firefox format it differently (see `parseGamepadId`).
    id: []const u8 = "",
    /// Raw state in the W3C standard layout; deadzones are applied here.
    state: GamepadState = .{},
};

const Tracked = struct {
    virtual: bool,
    index: u32,
    id: []u8,
    pad_id: i32,
    deadzone: f32,

    fn matches(t: Tracked, report: PadReport) bool {
        if (t.virtual or report.virtual) return t.virtual == report.virtual;
        return t.index == report.index and std.mem.eql(u8, t.id, report.id);
    }
};

pub const GamepadManager = struct {
    gpa: Allocator,
    io: Io,
    log: *SessionLog,
    start: Io.Timestamp,
    /// One lock for all state below; every operation is short.
    mutex: Io.Mutex = .init,
    pads: std.ArrayList(Pad) = .empty,
    neutral: std.ArrayList(NeutralPacket) = .empty,
    tracked: std.ArrayList(Tracked) = .empty,
    /// Monotonic ms of the last report from the page.
    seen_ms: i64 = 0,
    next_id: i32 = 1,

    pub fn init(gpa: Allocator, io: Io, log: *SessionLog) GamepadManager {
        return .{ .gpa = gpa, .io = io, .log = log, .start = Io.Clock.awake.now(io) };
    }

    pub fn deinit(m: *GamepadManager) void {
        for (m.pads.items) |pad| m.gpa.free(pad.name);
        for (m.tracked.items) |tracked| m.gpa.free(tracked.id);
        m.pads.deinit(m.gpa);
        m.neutral.deinit(m.gpa);
        m.tracked.deinit(m.gpa);
        m.* = undefined;
    }

    fn lock(m: *GamepadManager) void {
        m.mutex.lockUncancelable(m.io);
    }

    fn unlock(m: *GamepadManager) void {
        m.mutex.unlock(m.io);
    }

    // Offset so timestamps are never zero, which the SDK treats as "unset".
    pub fn monotonicMs(m: *GamepadManager) i64 {
        return m.start.untilNow(m.io, .awake).toMilliseconds() + 1;
    }

    /// The pads, copied into `a`.
    pub fn status(m: *GamepadManager, a: Allocator) Allocator.Error!GamepadStatus {
        m.lock();
        defer m.unlock();
        const pads = try a.alloc(GamepadInfo, m.pads.items.len);
        for (pads, m.pads.items) |*info, pad| info.* = .{
            .id = pad.id,
            .name = try a.dupe(u8, pad.name),
            .user = pad.user,
            .state = pad.state,
            .is_virtual = pad.is_virtual,
        };
        return .{ .pads = pads };
    }

    /// Payloads for this tick. Like the DS, skip pads at rest for over a second.
    pub fn takeTransmissions(m: *GamepadManager, a: Allocator) Allocator.Error![]Payload {
        m.lock();
        defer m.unlock();
        const now = m.monotonicMs();
        m.expire(now);
        var payloads: std.ArrayList(Payload) = .empty;
        var kept: usize = 0;
        for (m.neutral.items) |packet| {
            try payloads.append(a, encodeGamepad(packet.id, now, packet.user, .{}));
            if (packet.remaining > 1) {
                m.neutral.items[kept] = packet;
                m.neutral.items[kept].remaining -= 1;
                kept += 1;
            }
        }
        m.neutral.shrinkRetainingCapacity(kept);
        for (m.pads.items) |pad| {
            const user = pad.user orelse continue;
            if (now - pad.changed_ms > AT_REST_RESEND_MS and pad.state.atRest()) continue;
            try payloads.append(a, encodeGamepad(pad.id, pad.changed_ms, user, pad.state));
        }
        return payloads.items;
    }

    /// Register a newly attached gamepad and return its id.
    fn addPad(m: *GamepadManager, name: []const u8, is_virtual: bool) !i32 {
        const id = m.next_id;
        const owned = try m.gpa.dupe(u8, name);
        errdefer m.gpa.free(owned);
        try m.pads.append(m.gpa, .{
            .id = id,
            .name = owned,
            .is_virtual = is_virtual,
            .user = null,
            .state = .{},
            .changed_ms = m.monotonicMs(),
        });
        m.next_id += 1;
        m.log.record("gamepad_added", .{ .id = id, .name = name });
        m.rebalance();
        return id;
    }

    fn removePad(m: *GamepadManager, id: i32) void {
        for (m.pads.items, 0..) |pad, index| {
            if (pad.id != id) continue;
            _ = m.pads.orderedRemove(index);
            m.gpa.free(pad.name);
            m.log.record("gamepad_removed", .{ .id = id });
            if (pad.user) |user| m.queueNeutral(id, user);
            m.rebalance();
            return;
        }
    }

    fn findPad(m: *GamepadManager, id: i32) ?*Pad {
        for (m.pads.items) |*pad| if (pad.id == id) return pad;
        return null;
    }

    /// Give gamepad1 to the first physical controller, or else to the virtual pad.
    fn rebalance(m: *GamepadManager) void {
        var driver: ?i32 = null;
        for (m.pads.items) |pad| if (!pad.is_virtual) {
            driver = pad.id;
            break;
        };
        if (driver == null) for (m.pads.items) |pad| if (pad.is_virtual) {
            driver = pad.id;
            break;
        };
        for (m.pads.items) |pad| {
            if (pad.user != null and (driver == null or pad.id != driver.?)) m.assign(pad.id, null);
        }
        if (driver) |id| m.assign(id, 1);
    }

    fn updatePad(m: *GamepadManager, id: i32, state: GamepadState) void {
        const pad = m.findPad(id) orelse return;
        if (pad.state.eql(state)) return;
        pad.state = state;
        pad.changed_ms = m.monotonicMs();
    }

    /// Sync the page's gamepads: add new ones, drop gone ones, apply state and deadzone.
    pub fn update(m: *GamepadManager, all_reports: []const PadReport) !void {
        const reports = all_reports[0..@min(all_reports.len, MAX_PADS)];
        m.lock();
        defer m.unlock();
        m.seen_ms = m.monotonicMs();
        var kept: usize = 0;
        for (m.tracked.items) |tracked| {
            const present = for (reports) |report| {
                if (tracked.matches(report)) break true;
            } else false;
            if (present) {
                m.tracked.items[kept] = tracked;
                kept += 1;
            } else {
                m.removePad(tracked.pad_id);
                m.gpa.free(tracked.id);
            }
        }
        m.tracked.shrinkRetainingCapacity(kept);

        for (reports) |report| {
            const existing = for (m.tracked.items) |tracked| {
                if (tracked.matches(report)) break tracked;
            } else null;
            const tracked = existing orelse try m.track(report);
            m.updatePad(tracked.pad_id, withDeadzone(report.state.sanitized(), tracked.deadzone));
        }
    }

    fn track(m: *GamepadManager, report: PadReport) !Tracked {
        const ids = if (report.virtual) null else parseGamepadId(report.id);
        const model = if (ids) |v| knownModel(v[0], v[1]) else null;
        var name_buf: [384]u8 = undefined;
        const name = if (report.virtual) VIRTUAL_NAME else if (model) |known| known.name else browserName(&name_buf, report.id);
        const owned_id = try m.gpa.dupe(u8, report.id);
        errdefer m.gpa.free(owned_id);
        try m.tracked.ensureUnusedCapacity(m.gpa, 1);
        const pad_id = try m.addPad(name, report.virtual);
        const tracked: Tracked = .{
            .virtual = report.virtual,
            .index = report.index,
            .id = owned_id,
            .pad_id = pad_id,
            // The virtual pad's sticks have no noise to hide.
            .deadzone = if (report.virtual) 0 else if (model) |known| known.deadzone else UNKNOWN_DEADZONE,
        };
        m.tracked.appendAssumeCapacity(tracked);
        return tracked;
    }

    /// Zero the pads when the page stops reporting.
    fn expire(m: *GamepadManager, now: i64) void {
        if (now - m.seen_ms <= QUIET_ZERO_MS) return;
        for (m.tracked.items) |tracked| m.updatePad(tracked.pad_id, .{});
    }

    fn assign(m: *GamepadManager, id: i32, user: ?u8) void {
        if (user) |slot| {
            for (m.pads.items) |*other| {
                if (other.id != id and other.user == slot) other.user = null;
            }
        }
        const pad = m.findPad(id) orelse return;
        if (pad.user == user) return;
        if (pad.user) |previous| m.queueNeutral(id, previous);
        pad.user = user;
        pad.changed_ms = m.monotonicMs();
        m.log.record("gamepad_assigned", .{ .id = id, .user = user });
    }

    fn queueNeutral(m: *GamepadManager, id: i32, user: u8) void {
        var kept: usize = 0;
        for (m.neutral.items) |packet| {
            if (packet.user == user) continue;
            m.neutral.items[kept] = packet;
            kept += 1;
        }
        m.neutral.shrinkRetainingCapacity(kept);
        m.neutral.append(m.gpa, .{ .id = id, .user = user, .remaining = NEUTRAL_REPEATS }) catch {};
    }
};

/// Apply the DS stick deadzone for the model; browsers send raw values.
fn withDeadzone(state: GamepadState, deadzone: f32) GamepadState {
    var out = state;
    out.left_stick_x = cleanMotionValue(state.left_stick_x, deadzone);
    out.left_stick_y = cleanMotionValue(state.left_stick_y, deadzone);
    out.right_stick_x = cleanMotionValue(state.right_stick_x, deadzone);
    out.right_stick_y = cleanMotionValue(state.right_stick_y, deadzone);
    return out;
}

fn hex(text: []const u8) ?u16 {
    return std.fmt.parseInt(u16, std.mem.trim(u8, text, &std.ascii.whitespace), 16) catch null;
}

/// USB IDs from `Gamepad.id`: "Vendor: 046d Product: c21d" (Chromium) or "46d-c21d-" (Firefox).
fn parseGamepadId(id: []const u8) ?[2]u16 {
    if (std.mem.find(u8, id, "Vendor: ")) |start| {
        const rest = id[start + "Vendor: ".len ..];
        const product_at = (std.mem.find(u8, rest, "Product: ") orelse return null) + "Product: ".len;
        if (rest.len < 4 or rest.len < product_at + 4) return null;
        const vendor = hex(rest[0..4]) orelse return null;
        const product = hex(rest[product_at..][0..4]) orelse return null;
        return .{ vendor, product };
    }
    var parts = std.mem.splitScalar(u8, id, '-');
    const vendor = hex(parts.next() orelse return null) orelse return null;
    const product = hex(parts.next() orelse return null) orelse return null;
    if (parts.rest().len == 0) return null;
    return .{ vendor, product };
}

/// A readable name from `Gamepad.id`, without the IDs. May point into `buf` or `id`.
fn browserName(buf: *[384]u8, id: []const u8) []const u8 {
    const name = if (std.mem.find(u8, id, " (")) |paren|
        // Chromium: "Name (STANDARD GAMEPAD Vendor: ...)" / "(XInput STANDARD GAMEPAD)".
        id[0..paren]
    else if (parseGamepadId(id) != null) blk: {
        // Firefox: "vvvv-pppp-Name".
        var parts = std.mem.splitScalar(u8, id, '-');
        _ = parts.next();
        _ = parts.next();
        break :blk parts.rest();
    } else id;
    const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
    // At most 96 characters.
    var view = std.unicode.Utf8View.init(trimmed) catch return if (trimmed.len == 0) "Gamepad" else trimmed[0..@min(trimmed.len, 96)];
    var it = view.iterator();
    var count: usize = 0;
    while (count < 96) : (count += 1) {
        if (it.nextCodepointSlice() == null) break;
    }
    const short = trimmed[0..it.i];
    if (short.len == 0) return "Gamepad";
    @memcpy(buf[0..short.len], short);
    return buf[0..short.len];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Rig = struct {
    log: SessionLog,
    manager: GamepadManager,
    arena: std.heap.ArenaAllocator,

    fn init(rig: *Rig) void {
        rig.log = .init(testing.allocator, testing.io);
        rig.manager = .init(testing.allocator, testing.io, &rig.log);
        rig.arena = .init(testing.allocator);
    }

    fn deinit(rig: *Rig) void {
        rig.manager.deinit();
        rig.log.deinit();
        rig.arena.deinit();
    }

    fn status(rig: *Rig) []const GamepadInfo {
        return (rig.manager.status(rig.arena.allocator()) catch unreachable).pads;
    }

    fn userOf(rig: *Rig, id: i32) ?u8 {
        for (rig.status()) |pad| if (pad.id == id) return pad.user;
        return null;
    }
};

test "payload matches SDK layout" {
    const payload = encodeGamepad(7, 1234, 1, .{ .left_stick_y = -1, .a = true, .right_bumper = true });
    try testing.expectEqual(5, payload[0]);
    try testing.expectEqual(7, std.mem.readInt(i32, payload[1..5], .big));
    try testing.expectEqual(1234, std.mem.readInt(i64, payload[5..13], .big));
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, -1))), std.mem.readInt(u32, payload[17..21], .big));
    // a = bit 8, right_bumper = bit 0.
    try testing.expectEqual(0x101, std.mem.readInt(i32, payload[37..41], .big));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 2 }, payload[41..44]);
}

test "virtual gamepad is sanitized, zeroed when quiet, removed when gone" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const m = &rig.manager;
    try m.update(&.{.{ .virtual = true, .state = .{ .left_stick_y = -3, .right_trigger = std.math.nan(f32), .a = true } }});
    const pads = rig.status();
    try testing.expectEqual(1, pads.len);
    try testing.expect(pads[0].is_virtual);
    try testing.expectEqual(1, pads[0].user);
    try testing.expectEqual(-1, pads[0].state.left_stick_y);
    try testing.expectEqual(0, pads[0].state.right_trigger);
    try testing.expect(pads[0].state.a);
    try testing.expectEqual(1, (try m.takeTransmissions(rig.arena.allocator())).len);

    // No heartbeat from the page: the pad is zeroed.
    m.lock();
    m.expire(m.monotonicMs() + QUIET_ZERO_MS + 1);
    m.unlock();
    try testing.expect(rig.status()[0].state.eql(.{}));

    try m.update(&.{});
    try testing.expectEqual(0, rig.status().len);
    // Neutral packets for the freed gamepad1 slot.
    const sent = try m.takeTransmissions(rig.arena.allocator());
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(1, sent[0][41]);
}

test "physical gamepad takes gamepad1 from virtual" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const m = &rig.manager;
    const virtual: PadReport = .{ .virtual = true };
    try m.update(&.{virtual});
    const virtual_id = rig.status()[0].id;
    try testing.expectEqual(1, rig.userOf(virtual_id));

    try m.update(&.{ virtual, .{ .index = 0, .id = "046d-c21d-Logitech Gamepad F310" } });
    const physical_id = for (rig.status()) |pad| {
        if (!pad.is_virtual) break pad.id;
    } else unreachable;
    try testing.expectEqual(1, rig.userOf(physical_id));
    try testing.expectEqual(null, rig.userOf(virtual_id));

    // Unplugged: the virtual gamepad drives gamepad1 again.
    try m.update(&.{virtual});
    try testing.expectEqual(1, rig.userOf(virtual_id));
}

test "deadzone rescales" {
    try testing.expectEqual(0, cleanMotionValue(0.05, 0.06));
    try testing.expectEqual(-1, cleanMotionValue(-1.2, 0.06));
    try testing.expectApproxEqAbs(0.5, cleanMotionValue(0.53, 0.06), 1e-6);
}

test "physical gamepads sync, apply deadzones and go quiet" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const m = &rig.manager;
    const f310 = "Logitech Gamepad F310 (STANDARD GAMEPAD Vendor: 046d Product: c21d)";
    try m.update(&.{
        .{ .index = 0, .id = f310, .state = .{ .left_stick_x = 0.05, .left_stick_y = -1, .a = true } },
        .{ .index = 1, .id = "54c-ce6-DualSense Wireless Controller" },
    });
    const pads = rig.status();
    try testing.expectEqual(2, pads.len);
    try testing.expectEqualStrings("Logitech F310", pads[0].name);
    try testing.expectEqualStrings("Sony DualSense", pads[1].name);
    try testing.expectEqual(1, pads[0].user);
    try testing.expectEqual(null, pads[1].user); // only gamepad1 is driven
    // Inside the F310's 0.06 deadzone; full travel stays full.
    try testing.expectEqual(0, pads[0].state.left_stick_x);
    try testing.expectEqual(-1, pads[0].state.left_stick_y);

    // The DualSense disappears and is removed.
    try m.update(&.{.{ .index = 0, .id = f310, .state = .{ .a = true } }});
    try testing.expectEqual(1, rig.status().len);

    // Silence zeroes the remaining pad but keeps it.
    m.lock();
    m.expire(m.monotonicMs() + QUIET_ZERO_MS + 1);
    m.unlock();
    try testing.expectEqual(1, rig.status().len);
    try testing.expect(rig.status()[0].state.eql(.{}));
}

test "gamepad id parsing" {
    try testing.expectEqual([2]u16{ 0x045e, 0x028e }, parseGamepadId("Xbox 360 Controller (STANDARD GAMEPAD Vendor: 045e Product: 028e)").?);
    try testing.expectEqual([2]u16{ 0x046d, 0xc216 }, parseGamepadId("46d-c216-Logitech Dual Action").?);
    try testing.expectEqual(null, parseGamepadId("Xbox 360 Controller (XInput STANDARD GAMEPAD)"));
    var buf: [384]u8 = undefined;
    try testing.expectEqualStrings("Xbox 360 Controller", browserName(&buf, "Xbox 360 Controller (XInput STANDARD GAMEPAD)"));
    try testing.expectEqualStrings("Logitech Dual Action", browserName(&buf, "46d-c216-Logitech Dual Action"));
}
