//! The connect and station pages, rendered from templates in `web/`.
const std = @import("std");
const robocol = @import("robocol.zig");
const TelemetryLine = robocol.TelemetryLine;
const ConnectionStatus = robocol.ConnectionStatus;
const PageSnapshot = robocol.PageSnapshot;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

/// Everything the station page shows, copied out of the client.
pub const Station = struct {
    page: ?PageSnapshot = null,
    connection: ?ConnectionStatus = null,
    telemetry: []const TelemetryLine = &.{},
    lists: robocol.Lists = .{ .active_config = null, .configs = &.{}, .op_modes = &.{} },
    /// The program chosen in the page's dialog; only the page knows it before Init.
    program: []const u8 = "",
};

/// `{{name}}` places in the template. Each is a whole element with an id, so a poll can swap it.
/// `title` is only in the full page; polls update it from `#headerInfo[data-title]`.
const Slot = enum { title, header, telemetry, config_list, program_list, robot_message };

fn Part(comptime S: type) type {
    return union(enum) { text: []const u8, slot: S };
}

/// Splits a template at its `{{ name }}` slots. An unknown name is a compile error.
fn parseTemplate(comptime S: type, comptime file: []const u8) []const Part(S) {
    @setEvalBranchQuota(100_000);
    comptime var parts: []const Part(S) = &.{};
    comptime var rest: []const u8 = @embedFile(file);
    inline while (comptime std.mem.find(u8, rest, "{{")) |start| {
        const end = comptime std.mem.findPos(u8, rest, start, "}}") orelse @compileError("unclosed {{ in " ++ file);
        const name = comptime std.mem.trim(u8, rest[start + 2 .. end], " ");
        const slot = comptime std.meta.stringToEnum(S, name) orelse @compileError("unknown slot in " ++ file ++ ": " ++ name);
        parts = parts ++ [_]Part(S){ .{ .text = rest[0..start] }, .{ .slot = slot } };
        rest = rest[end + 2 ..];
    }
    return parts ++ [_]Part(S){.{ .text = rest }};
}

const station_parts = parseTemplate(Slot, "station.html");

/// The whole station page.
pub fn station(w: *Writer, a: Allocator, data: Station) Writer.Error!void {
    inline for (station_parts) |part| switch (part) {
        .text => |text| try w.writeAll(text),
        .slot => |slot| switch (slot) {
            .title => try w.print("<title>{f}</title>", .{Html{ .text = try pageTitle(a, data) }}),
            else => try writeSlot(w, a, data, slot, null),
        },
    };
}

/// "RobotSim - TeleOpV1 - Eclipse WebStation", without the parts not known yet.
fn pageTitle(a: Allocator, data: Station) Writer.Error![]const u8 {
    const app = "Eclipse WebStation";
    const s = data.connection orelse return app;
    if (!s.answered) return app;
    const robot = s.robot_name orelse if (s.peer) |peer| withoutPort(peer) else return app;
    const program = if (data.page) |page| currentProgram(page, data.program) else data.program;
    const result = if (program.len > 0)
        std.fmt.allocPrint(a, "{s} - {s} - " ++ app, .{ robot, program })
    else
        std.fmt.allocPrint(a, "{s} - " ++ app, .{robot});
    return result catch error.WriteFailed;
}

/// The robot's active OpMode, or null when it has none.
fn activeOpMode(s: PageSnapshot) ?[]const u8 {
    const name = s.active_op_mode orelse return null;
    return if (std.mem.eql(u8, name, "$Stop$Robot$")) null else name;
}

/// The program the header shows: the robot's active OpMode wins over the `chosen` one.
fn currentProgram(s: PageSnapshot, chosen: []const u8) []const u8 {
    return activeOpMode(s) orelse chosen;
}

/// What the connect page shows: the last address used and the last error.
pub const Connect = struct {
    address: []const u8 = "192.168.43.1",
    @"error": []const u8 = "",
    /// The server is still trying `address` on its own: show progress, poll, no form.
    connecting: bool = false,
};

const ConnectSlot = enum { box };
const connect_parts = parseTemplate(ConnectSlot, "index.html");

/// The connect page.
pub fn connectPage(w: *Writer, data: Connect) Writer.Error!void {
    inline for (connect_parts) |part| switch (part) {
        .text => |text| try w.writeAll(text),
        .slot => |slot| switch (slot) {
            .box => try connectBox(w, data),
        },
    };
}

const brand = "<h1 class=\"brand-title\"><span>Web</span>Station</h1>\n";

/// `#connectBox`. While connecting it polls `/` every second and swaps itself, until the
/// server sends the form or redirects to /station.
fn connectBox(w: *Writer, data: Connect) Writer.Error!void {
    if (data.connecting) {
        try w.print(
            \\<div id="connectBox" class="connect-box connecting" hx-get="/" hx-trigger="every 1s" hx-select="#connectBox" hx-target="this" hx-swap="outerHTML">
            \\{s}<div class="connect-progress">
            \\  <progress aria-label="Connecting"></progress>
            \\  <p class="message" role="status">Connecting to {f}...</p>
            \\</div>
            \\</div>
            \\
        , .{ brand, Html{ .text = data.address } });
        return;
    }
    // htmx posts the form and swaps it; it also works without JS.
    try w.print(
        \\<form id="connectBox" class="connect-box" method="post" action="/"
        \\      hx-post="/" hx-select="#connectBox" hx-target="this" hx-swap="outerHTML" hx-sync="this:drop">
        \\{s}<div class="connect">
        \\  <label for="robotIp" class="visually-hidden">Robot Controller IP</label>
        \\  <input id="robotIp" name="address" value="{f}" placeholder="192.168.43.1" inputmode="url" autocomplete="off" spellcheck="false" required autofocus />
        \\  <button type="submit" class="primary">Connect</button>
        \\</div>
        \\<div class="connect-progress">
        \\  <progress aria-label="Connecting"></progress>
        \\  <p class="message">Connecting...</p>
        \\</div>
        \\<p class="message connect-error" role="alert">{f}</p>
        \\</form>
        \\
    , .{ brand, Html{ .text = data.address }, Html{ .text = data.@"error" } });
}

/// The sections for a poll. Sections whose version in `query` matches are left out.
/// The dialog lists are sent only if `query` names them: the page asks before it opens a dialog.
pub fn sections(w: *Writer, a: Allocator, data: Station, query: []const u8) Writer.Error!void {
    inline for (@typeInfo(Slot).@"enum".field_names) |name| {
        const slot = @field(Slot, name);
        if (slot == .title) continue;
        const shown = queryParam(a, query, comptime slotId(slot));
        if (!onDemand(slot) or shown != null) try writeSlot(w, a, data, slot, shown);
    }
}

fn onDemand(slot: Slot) bool {
    return slot == .config_list or slot == .program_list;
}

/// The decoded value of `name` in a form-encoded query, or null.
pub fn queryParam(a: Allocator, query: []const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
        const value = a.dupe(u8, raw) catch return null;
        std.mem.replaceScalar(u8, value, '+', ' ');
        return std.Uri.percentDecodeInPlace(value);
    }
    return null;
}

fn slotId(slot: Slot) []const u8 {
    return switch (slot) {
        .title => unreachable,
        .header => "headerInfo",
        .telemetry => "telemetryCard",
        .config_list => "configDialogList",
        .program_list => "programDialogList",
        .robot_message => "robotMessage",
    };
}

/// Writes one section, unless its version is `shown`.
fn writeSlot(w: *Writer, a: Allocator, data: Station, comptime slot: Slot, shown: ?[]const u8) Writer.Error!void {
    const id = comptime slotId(slot);
    var out: Writer.Allocating = .init(a);
    const content = &out.writer;
    const tag = switch (slot) {
        .robot_message => "dialog",
        .telemetry => "section",
        else => "div",
    };
    // Attributes after the id.
    const attrs: []const u8 = switch (slot) {
        .title => unreachable,
        .header => blk: {
            try header(content, a, data);
            break :blk std.fmt.allocPrint(a, "class=\"header-info\" data-title=\"{f}\"", .{Html{ .text = try pageTitle(a, data) }}) catch return error.WriteFailed;
        },
        .telemetry => blk: {
            try telemetryCard(content, data);
            break :blk "class=\"card telemetry-card requires-robot\" aria-labelledby=\"telemetryHeading\"";
        },
        .config_list => blk: {
            try configs(content, data.lists);
            break :blk "class=\"opmode-list\" tabindex=\"0\" role=\"listbox\" aria-label=\"Configurations\"";
        },
        .program_list => blk: {
            try programs(content, data.lists.op_modes);
            break :blk "class=\"opmode-list\" tabindex=\"0\" role=\"listbox\" aria-labelledby=\"programDialogHeading\"";
        },
        .robot_message => try robotMessage(content, a, data.page),
    };
    var hash: std.hash.Wyhash = .init(0);
    hash.update(attrs);
    hash.update(out.written());
    var version_buf: [16]u8 = undefined;
    const version = std.fmt.bufPrint(&version_buf, "{x:0>16}", .{hash.final()}) catch unreachable;
    if (shown) |v| if (std.mem.eql(u8, v, version)) return;
    try w.print("<" ++ tag ++ " id=\"" ++ id ++ "\" {s} data-version=\"{s}\">\n{s}</" ++ tag ++ ">\n", .{ attrs, version, out.written() });
}

/// The header's left and right columns, around the timer, which the page owns.
fn header(w: *Writer, a: Allocator, data: Station) Writer.Error!void {
    try w.writeAll("<div id=\"robotInfo\" class=\"robot-info\">\n");
    try robotInfo(w, data.page, data.program);
    // The status lines are grid items of .connection (display: contents), above the button.
    try w.print("</div>\n<div class=\"connection\">\n<div id=\"connectionStatus\" {s}>\n", .{try connectionAttrs(a, data.connection)});
    try connection(w, data.connection);
    try w.writeAll("</div>\n<button id=\"disconnectBtn\" type=\"button\" class=\"small\">Disconnect</button>\n</div>\n");
}

/// `data-stale` (robot lost or held by another device) and `data-applying`, read by station.js.
fn connectionAttrs(a: Allocator, status: ?ConnectionStatus) Writer.Error![]const u8 {
    const s = status orelse return "class=\"connection-status\" data-stale";
    return std.fmt.allocPrint(a, "class=\"connection-status\"{s}{s}", .{
        if (!s.connected or s.peer_conflict) " data-stale" else "",
        if (s.config_applying) " data-applying" else "",
    }) catch error.WriteFailed;
}

/// The robot message dialog. Returns its attributes; station.js opens it as a modal on `data-show`.
fn robotMessage(w: *Writer, a: Allocator, snapshot: ?PageSnapshot) Writer.Error![]const u8 {
    const base = "class=\"config-dialog robot-message{s}\" role=\"alertdialog\" aria-labelledby=\"robotMessageTitle\" aria-describedby=\"robotMessageBody\"";
    const Message = struct { error_kind: bool, title: []const u8, body: []const u8, dismissible: bool };
    const message: ?Message = blk: {
        const s = snapshot orelse break :blk null;
        if (s.peer_conflict) break :blk .{
            .error_kind = true,
            .title = "Another device is already connected",
            .body = "A Driver Station or Driver Hub is already connected to this Robot Controller. Disconnect that device — this window will reconnect automatically.",
            .dismissible = false,
        };
        if (s.robot_error) |text| break :blk .{ .error_kind = true, .title = "OpMode error", .body = text, .dismissible = true };
        if (s.robot_notice) |text| break :blk .{ .error_kind = false, .title = "Robot message", .body = text, .dismissible = true };
        break :blk null;
    };
    const m = message orelse return std.fmt.allocPrint(a, base, .{""}) catch error.WriteFailed;
    try w.print("<h2 id=\"robotMessageTitle\">{f}</h2>\n<pre id=\"robotMessageBody\">{f}</pre>\n", .{ Html{ .text = m.title }, Html{ .text = m.body } });
    // A peer conflict cannot be dismissed: it ends when the other device leaves.
    if (m.dismissible) try w.writeAll("<div class=\"dialog-buttons\">\n  <button id=\"robotMessageDismiss\" type=\"button\" aria-keyshortcuts=\"Escape\" title=\"Esc\">Dismiss</button>\n</div>\n");
    const attrs = std.fmt.allocPrint(a, base, .{if (m.error_kind) " error" else ""}) catch return error.WriteFailed;
    return std.fmt.allocPrint(a, "{s} data-show data-dismissible=\"{}\"", .{ attrs, m.dismissible }) catch error.WriteFailed;
}

/// The telemetry card: heading, battery, and the rows.
fn telemetryCard(w: *Writer, data: Station) Writer.Error!void {
    try w.writeAll("<div class=\"card-head\">\n<h2 id=\"telemetryHeading\">Telemetry</h2>\n<span class=\"battery-line\">");
    try battery(w, if (data.connection) |s| s.robot_battery else null);
    try w.writeAll("</span>\n</div>\n<div class=\"telemetry-list\">\n");
    try telemetry(w, data.telemetry);
    try w.writeAll("</div>\n");
}

/// Telemetry rows.
pub fn telemetry(w: *Writer, lines: []const TelemetryLine) Writer.Error!void {
    if (lines.len == 0) return w.writeAll("<div class=\"empty\">No telemetry</div>\n");
    for (lines) |line| {
        try w.print("<div class=\"telemetry-row\"><span>{f}</span><strong>{f}</strong></div>\n", .{
            Html{ .text = line.key }, Html{ .text = line.value },
        });
    }
}

/// The header's left column. The robot's active OpMode wins over the `chosen` program.
pub fn robotInfo(w: *Writer, snapshot: ?PageSnapshot, chosen: []const u8) Writer.Error!void {
    const s = snapshot orelse return;
    if (!s.answered) return;
    const active = activeOpMode(s);
    const program = currentProgram(s, chosen);
    const usable = s.connected and !s.config_applying;

    try w.writeAll("<p class=\"config-line\">\n  Active configuration: <strong><a id=\"activeConfig\" title=\"Download XML\"");
    // No href means plain text: nothing to download, or the robot is busy.
    if (s.active_config) |name| {
        try w.print(" data-config=\"{f}\"{s}>{f}", .{ Html{ .text = name }, if (s.config_applying) "" else " href=\"#\"", Html{ .text = name } });
    } else {
        try w.writeAll(">None");
    }
    try w.writeAll("</a></strong>\n");
    // Changing the config restarts the robot runtime, which would stop a running program.
    try w.print("  <button id=\"headerChangeBtn\" type=\"button\" class=\"small\"{s}><span aria-hidden=\"true\">☰</span> Change</button>\n</p>\n", .{disabled(active != null and s.op_mode_running)});

    try w.writeAll("<p class=\"config-line\">\n  ");
    if (program.len > 0) {
        // `data-active`: the robot runs or has initialized it; Start sends it.
        // `data-running` animates the name, so the driver sees that the robot can move.
        try w.print("<span>Program: </span><strong id=\"activeProgram\" data-program=\"{f}\"{s}{s}>{f}</strong>", .{
            Html{ .text = program },
            if (active != null) " data-active" else "",
            if (active != null and s.op_mode_running) " data-running" else "",
            Html{ .text = program },
        });
    } else {
        try w.writeAll("<strong id=\"activeProgram\">Select OpMode</strong>");
    }
    const program_state = if (active == null) "" else if (s.op_mode_running) "running" else "initialized";
    try w.print("\n  <span class=\"program-state\">{s}</span>\n", .{program_state});
    if (active == null) {
        try w.print("  <button id=\"runTeleOpBtn\" type=\"button\" class=\"small\"{s}>Run TeleOp</button>\n", .{disabled(!usable)});
        try w.print("  <button id=\"runAutoBtn\" type=\"button\" class=\"small\"{s}>Run Auto</button>\n", .{disabled(!usable)});
    }
    try w.writeAll("</p>\n");

    // The buttons always show; only the step that makes sense now is enabled.
    try w.writeAll("<p class=\"config-line\">\n");
    try w.print("  <button id=\"initProgramBtn\" type=\"button\" class=\"small\"{s}><span aria-hidden=\"true\">▷</span> Init</button>\n", .{disabled(!usable or program.len == 0 or active != null)});
    try w.print("  <button id=\"startProgramBtn\" type=\"button\" class=\"small\"{s}><span aria-hidden=\"true\">▶︎</span> Start</button>\n", .{disabled(!usable or active == null or s.op_mode_running)});
    try w.print("  <button id=\"stopProgramBtn\" type=\"button\" class=\"small stop\"{s}><span aria-hidden=\"true\">■</span> Stop</button>\n", .{disabled(!s.connected or active == null)});
    try w.writeAll("</p>\n");
}

fn disabled(yes: bool) []const u8 {
    return if (yes) " disabled" else "";
}

/// Lines for `#connectionStatus`.
pub fn connection(w: *Writer, status: ?ConnectionStatus) Writer.Error!void {
    const s = status orelse {
        return w.writeAll("<p id=\"statusLine\" class=\"status-disconnected\">Disconnected</p>\n");
    };
    try w.writeAll("<p id=\"statusLine\" class=\"status-");
    if (s.peer_conflict) {
        try w.writeAll("disconnected\">Blocked — another device is connected");
    } else if (!s.connected) {
        // Without any packet yet, the address is likely wrong; nothing was lost.
        if (s.answered)
            try w.writeAll("stale\">Connection lost — robot not responding")
        else
            try w.print("stale\">No response from {f}", .{Html{ .text = s.peer orelse "robot" }});
    } else if (s.config_applying) {
        try w.writeAll("working\">Applying configuration; restarting robot...");
    } else {
        // Fall back to the address until the inspection report gives the name.
        const name = s.robot_name orelse if (s.peer) |peer| withoutPort(peer) else "robot";
        try w.print("connected\">Connected to {f}", .{Html{ .text = name }});
    }
    try w.writeAll("</p>\n");
    // "12.0 (2026-09)": show the version, not the build month.
    const sdk = s.robot_sdk orelse return;
    const version = sdk[0 .. std.mem.findScalar(u8, sdk, ' ') orelse sdk.len];
    try w.print("<p class=\"sdk-line\">using SDK v{f}</p>\n", .{Html{ .text = version }});
}

// The RC sends "$no$voltage$sensor$" when it can't read the battery (e.g. USB power only).
fn battery(w: *Writer, value: ?[]const u8) Writer.Error!void {
    try w.writeAll("Battery: ");
    const v = value orelse "";
    if (v.len == 0) return w.writeAll("--\n");
    const volts = std.fmt.parseFloat(f64, v) catch std.math.nan(f64);
    if (std.math.isFinite(volts)) {
        try w.print("{f} V\n", .{Html{ .text = v }});
    } else {
        try w.writeAll("no sensor\n");
    }
}

fn withoutPort(peer: []const u8) []const u8 {
    const colon = std.mem.findScalarLast(u8, peer, ':') orelse return peer;
    for (peer[colon + 1 ..]) |c| if (!std.ascii.isDigit(c)) return peer;
    return peer[0..colon];
}

/// One option in a dialog listbox. The page finds rows by `data-value`.
const OptionRow = struct {
    value: []const u8,
    /// Shown on the right, e.g. "ACTIVE" or the OpMode group.
    side: []const u8 = "",
    title: ?[]const u8 = null,
    flavor: ?[]const u8 = null,
};

fn option(w: *Writer, row: OptionRow) Writer.Error!void {
    try w.print("<div class=\"opmode-row\" role=\"option\" aria-selected=\"false\" data-value=\"{f}\"", .{Html{ .text = row.value }});
    if (row.title) |title| try w.print(" title=\"{f}\"", .{Html{ .text = title }});
    if (row.flavor) |flavor| try w.print(" data-flavor=\"{s}\"", .{flavor});
    try w.print("><strong>{f}</strong><span class=\"config-active\">{f}</span></div>\n", .{
        Html{ .text = row.value }, Html{ .text = row.side },
    });
}

/// Rows for `#configDialogList`.
pub fn configs(w: *Writer, lists: robocol.Lists) Writer.Error!void {
    if (lists.configs.len == 0) return w.writeAll("<div class=\"empty\">No configurations on the robot</div>\n");
    for (lists.configs) |config| {
        const active = if (lists.active_config) |name| std.mem.eql(u8, name, config.name) else false;
        try option(w, .{ .value = config.name, .side = if (active) "ACTIVE" else "" });
    }
}

const Flavor = enum {
    TELEOP,
    AUTONOMOUS,

    fn title(f: Flavor) []const u8 {
        return switch (f) {
            .TELEOP => "TeleOp",
            .AUTONOMOUS => "Autonomous",
        };
    }
};

/// Rows for `#programDialogList`, marked with `data-flavor` so CSS shows one flavor.
pub fn programs(w: *Writer, op_modes: []const robocol.OpModeMeta) Writer.Error!void {
    inline for (@typeInfo(Flavor).@"enum".field_names) |name| {
        const flavor = @field(Flavor, name);
        var any = false;
        for (op_modes) |mode| {
            if (!std.mem.eql(u8, mode.flavor, name)) continue;
            any = true;
            // "$$$$$$$" is the SDK's marker for "no group".
            const group = if (std.mem.eql(u8, mode.group, "$$$$$$$")) "" else mode.group;
            try option(w, .{ .value = mode.name, .side = group, .title = mode.description, .flavor = name });
        }
        if (!any) try w.print("<div class=\"empty\" data-flavor=\"{s}\">No {s} programs on the robot</div>\n", .{ name, flavor.title() });
    }
}

/// HTML-escapes text with the rules MiniJinja used before.
pub const Html = struct {
    text: []const u8,

    pub fn format(h: Html, w: *Writer) Writer.Error!void {
        var start: usize = 0;
        for (h.text, 0..) |c, i| {
            const entity: []const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#x27;",
                '/' => "&#x2f;",
                else => continue,
            };
            try w.writeAll(h.text[start..i]);
            try w.writeAll(entity);
            start = i + 1;
        }
        try w.writeAll(h.text[start..]);
    }
};

fn renderConnection(status: ?ConnectionStatus) ![]u8 {
    var out: Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try connection(&out.writer, status);
    return out.toOwnedSlice();
}

fn render(lines: []const TelemetryLine) ![]u8 {
    var out: Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try telemetry(&out.writer, lines);
    return out.toOwnedSlice();
}

test "telemetry rows are escaped" {
    const html = try render(&.{.{ .key = "<b>arm</b>", .value = "1 & 2" }});
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.find(u8, html, "<span>&lt;b&gt;arm&lt;&#x2f;b&gt;</span>") != null);
    try std.testing.expect(std.mem.find(u8, html, "<strong>1 &amp; 2</strong>") != null);
    try std.testing.expect(std.mem.find(u8, html, "No telemetry") == null);
}

test "telemetry empty state" {
    const html = try render(&.{});
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.find(u8, html, "No telemetry") != null);
}

test "connection status" {
    const base: ConnectionStatus = .{
        .connected = true,
        .peer_conflict = false,
        .config_applying = false,
        .answered = true,
        .peer = "192.168.43.1:20884",
        .robot_name = null,
        .robot_sdk = "12.0 (2026-09)",
        .robot_battery = "12.85",
    };
    const cases = [_]struct { status: ?ConnectionStatus, expect: []const []const u8 }{
        .{ .status = null, .expect = &.{"status-disconnected\">Disconnected"} },
        .{ .status = base, .expect = &.{ "status-connected\">Connected to 192.168.43.1<", "using SDK v12.0<" } },
        .{ .status = blk: {
            var s = base;
            s.robot_name = "<x>";
            break :blk s;
        }, .expect = &.{"Connected to &lt;x&gt;"} },
        .{ .status = blk: {
            var s = base;
            s.connected = false;
            s.answered = false;
            break :blk s;
        }, .expect = &.{"status-stale\">No response from 192.168.43.1:20884"} },
        .{ .status = blk: {
            var s = base;
            s.connected = false;
            break :blk s;
        }, .expect = &.{"Connection lost"} },
        .{ .status = blk: {
            var s = base;
            s.peer_conflict = true;
            break :blk s;
        }, .expect = &.{"status-disconnected\">Blocked"} },
        .{ .status = blk: {
            var s = base;
            s.config_applying = true;
            break :blk s;
        }, .expect = &.{"status-working\">Applying configuration"} },
    };
    for (cases) |case| {
        const html = try renderConnection(case.status);
        defer std.testing.allocator.free(html);
        for (case.expect) |text| {
            if (std.mem.find(u8, html, text) == null) {
                std.debug.print("missing {s} in {s}\n", .{ text, html });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "battery" {
    const cases = [_]struct { ?[]const u8, []const u8 }{
        .{ null, "Battery: --\n" },
        .{ "12.85", "Battery: 12.85 V\n" },
        .{ "$no$voltage$sensor$", "Battery: no sensor\n" },
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try battery(&out.writer, case[0]);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
}

test "dialog lists" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const lists: robocol.Lists = .{
        .active_config = "Arm",
        .configs = &.{ .{ .name = "Arm" }, .{ .name = "a\"b" } },
        .op_modes = &.{
            .{ .name = "Drive", .flavor = "TELEOP", .group = "$$$$$$$", .description = "<d>" },
            .{ .name = "Park", .flavor = "AUTONOMOUS", .group = "Red" },
        },
    };
    try configs(&out.writer, lists);
    try programs(&out.writer, lists.op_modes);
    try programs(&out.writer, &.{});
    const html = out.written();
    for ([_][]const u8{
        "data-value=\"Arm\"><strong>Arm</strong><span class=\"config-active\">ACTIVE</span>",
        "data-value=\"a&quot;b\"><strong>a&quot;b</strong><span class=\"config-active\"></span>",
        "data-value=\"Drive\" title=\"&lt;d&gt;\" data-flavor=\"TELEOP\"><strong>Drive</strong><span class=\"config-active\"></span>",
        "data-value=\"Park\" data-flavor=\"AUTONOMOUS\"><strong>Park</strong><span class=\"config-active\">Red</span>",
        "data-flavor=\"AUTONOMOUS\">No Autonomous programs on the robot",
    }) |text| {
        if (std.mem.find(u8, html, text) == null) {
            std.debug.print("missing {s} in {s}\n", .{ text, html });
            return error.TestUnexpectedResult;
        }
    }
}

test "robot info" {
    const base: PageSnapshot = .{
        .connected = true,
        .peer_conflict = false,
        .answered = true,
        .config_applying = false,
        .active_config = "Arm",
        .active_op_mode = "$Stop$Robot$",
        .op_mode_running = false,
        .robot_error = null,
        .robot_notice = null,
    };
    const Case = struct { snapshot: ?PageSnapshot, chosen: []const u8 = "", expect: []const []const u8, absent: []const []const u8 = &.{} };
    const cases = [_]Case{
        .{ .snapshot = null, .expect = &.{}, .absent = &.{"config-line"} },
        .{ .snapshot = base, .expect = &.{ "data-config=\"Arm\" href=\"#\">Arm</a>", "Select OpMode", "id=\"runTeleOpBtn\" type=\"button\" class=\"small\">", "id=\"headerChangeBtn\" type=\"button\" class=\"small\">", "id=\"initProgramBtn\" type=\"button\" class=\"small\" disabled>" } },
        .{ .snapshot = base, .chosen = "<Drive>", .expect = &.{ "Program: </span><strong id=\"activeProgram\" data-program=\"&lt;Drive&gt;\">&lt;Drive&gt;</strong>", "id=\"initProgramBtn\" type=\"button\" class=\"small\">", "id=\"startProgramBtn\" type=\"button\" class=\"small\" disabled>" } },
        .{ .snapshot = blk: {
            var s = base;
            s.active_op_mode = "Drive";
            break :blk s;
        }, .chosen = "Other", .expect = &.{ "data-program=\"Drive\" data-active>", ">initialized<", "id=\"startProgramBtn\" type=\"button\" class=\"small\">", "id=\"stopProgramBtn\" type=\"button\" class=\"small stop\">" }, .absent = &.{"runTeleOpBtn"} },
        .{ .snapshot = blk: {
            var s = base;
            s.active_op_mode = "Drive";
            s.op_mode_running = true;
            break :blk s;
        }, .expect = &.{ "data-program=\"Drive\" data-active data-running>", ">running<", "id=\"startProgramBtn\" type=\"button\" class=\"small\" disabled>", "id=\"headerChangeBtn\" type=\"button\" class=\"small\" disabled>" } },
        .{ .snapshot = blk: {
            var s = base;
            s.config_applying = true;
            break :blk s;
        }, .chosen = "Drive", .expect = &.{ "data-config=\"Arm\">Arm</a>", "id=\"runAutoBtn\" type=\"button\" class=\"small\" disabled>", "id=\"initProgramBtn\" type=\"button\" class=\"small\" disabled>" } },
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try robotInfo(&out.writer, case.snapshot, case.chosen);
        const html = out.written();
        for (case.expect) |t| if (std.mem.find(u8, html, t) == null) {
            std.debug.print("missing {s} in {s}\n", .{ t, html });
            return error.TestUnexpectedResult;
        };
        for (case.absent) |t| if (std.mem.find(u8, html, t) != null) {
            std.debug.print("unexpected {s} in {s}\n", .{ t, html });
            return error.TestUnexpectedResult;
        };
    }
}

test "station page" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    try station(&out.writer, arena.allocator(), .{});
    const html = out.written();
    try std.testing.expect(std.mem.find(u8, html, "{{") == null);
    inline for (.{ "headerInfo", "connectionStatus", "robotInfo", "telemetryCard", "configDialogList", "programDialogList", "robotMessage" }) |id| {
        if (std.mem.find(u8, html, "id=\"" ++ id ++ "\" ") == null) {
            std.debug.print("missing #{s}\n", .{id});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(std.mem.find(u8, html, "id=\"connectionStatus\" class=\"connection-status\" data-stale>") != null);

    // A poll gets the same sections and nothing else.
    var poll: Writer.Allocating = .init(arena.allocator());
    try sections(&poll.writer, arena.allocator(), .{}, "");
    try std.testing.expect(std.mem.find(u8, poll.written(), "<html") == null);
    var query: Writer.Allocating = .init(arena.allocator());
    var all_but_header: Writer.Allocating = .init(arena.allocator());
    var it = std.mem.splitScalar(u8, poll.written(), '\n');
    while (it.next()) |line| {
        // Section start tags are the lines with a version.
        const version_at = (std.mem.find(u8, line, "data-version=\"") orelse continue) + 14;
        const id_at = std.mem.find(u8, line, " id=\"").? + 5;
        const id = line[id_at..std.mem.findScalarPos(u8, line, id_at, '"').?];
        // Each section's start tag, version included, is the same as in the page.
        if (std.mem.find(u8, html, line[0 .. version_at + 16]) == null) {
            std.debug.print("section {s} differs from the page\n", .{id});
            return error.TestUnexpectedResult;
        }
        try query.writer.print("{s}={s}&", .{ id, line[version_at .. version_at + 16] });
        if (!std.mem.eql(u8, id, "headerInfo")) try all_but_header.writer.print("{s}={s}&", .{ id, line[version_at .. version_at + 16] });
    }
    // With all versions known, nothing is sent; with one cleared, only that one.
    var none: Writer.Allocating = .init(arena.allocator());
    try sections(&none.writer, arena.allocator(), .{}, query.written());
    try std.testing.expectEqualStrings("", none.written());
    var one: Writer.Allocating = .init(arena.allocator());
    try sections(&one.writer, arena.allocator(), .{}, all_but_header.written());
    try std.testing.expect(std.mem.startsWith(u8, one.written(), "<div id=\"headerInfo\""));
    try std.testing.expectEqual(1, std.mem.count(u8, one.written(), "data-version="));

    // The dialog lists come only when asked for.
    try std.testing.expect(std.mem.find(u8, poll.written(), "id=\"configDialogList\"") == null);
    try std.testing.expect(std.mem.find(u8, poll.written(), "id=\"programDialogList\"") == null);
    var asked: Writer.Allocating = .init(arena.allocator());
    try sections(&asked.writer, arena.allocator(), .{}, "programDialogList=");
    try std.testing.expect(std.mem.find(u8, asked.written(), "id=\"programDialogList\"") != null);
    try std.testing.expect(std.mem.find(u8, asked.written(), "id=\"configDialogList\"") == null);
}

test "robot message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: PageSnapshot = .{
        .connected = true,
        .peer_conflict = false,
        .answered = true,
        .config_applying = false,
        .active_config = null,
        .active_op_mode = null,
        .op_mode_running = false,
        .robot_error = null,
        .robot_notice = null,
    };
    const Case = struct { snapshot: ?PageSnapshot, attrs: []const []const u8, content: []const []const u8 };
    const cases = [_]Case{
        .{ .snapshot = null, .attrs = &.{"class=\"config-dialog robot-message\" role"}, .content = &.{} },
        .{ .snapshot = base, .attrs = &.{"class=\"config-dialog robot-message\" role"}, .content = &.{} },
        .{ .snapshot = blk: {
            var s = base;
            s.robot_error = "<boom>";
            s.robot_notice = "ignored";
            break :blk s;
        }, .attrs = &.{ "robot-message error\"", "data-show data-dismissible=\"true\"" }, .content = &.{ ">OpMode error<", "<pre id=\"robotMessageBody\">&lt;boom&gt;</pre>", "robotMessageDismiss" } },
        .{ .snapshot = blk: {
            var s = base;
            s.robot_notice = "hi";
            break :blk s;
        }, .attrs = &.{ "robot-message\"", "data-show" }, .content = &.{ ">Robot message<", ">hi</pre>" } },
        .{ .snapshot = blk: {
            var s = base;
            s.peer_conflict = true;
            s.robot_error = "ignored";
            break :blk s;
        }, .attrs = &.{ "robot-message error\"", "data-show data-dismissible=\"false\"" }, .content = &.{"Another device is already connected"} },
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(a);
        const attrs = try robotMessage(&out.writer, a, case.snapshot);
        const html = out.written();
        if (case.content.len == 0) {
            try std.testing.expectEqualStrings("", html);
            try std.testing.expect(std.mem.find(u8, attrs, "data-show") == null);
        }
        for (case.attrs) |t| if (std.mem.find(u8, attrs, t) == null) {
            std.debug.print("missing {s} in {s}\n", .{ t, attrs });
            return error.TestUnexpectedResult;
        };
        for (case.content) |t| if (std.mem.find(u8, html, t) == null) {
            std.debug.print("missing {s} in {s}\n", .{ t, html });
            return error.TestUnexpectedResult;
        };
        if (std.mem.find(u8, attrs, "\"false\"") != null) try std.testing.expect(std.mem.find(u8, html, "robotMessageDismiss") == null);
    }
}

test "connection state attributes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok: ConnectionStatus = .{ .connected = true, .peer_conflict = false, .config_applying = false, .answered = true, .peer = null, .robot_name = null, .robot_sdk = null, .robot_battery = null };
    try std.testing.expectEqualStrings("class=\"connection-status\"", try connectionAttrs(a, ok));
    var s = ok;
    s.peer_conflict = true;
    s.config_applying = true;
    try std.testing.expectEqualStrings("class=\"connection-status\" data-stale data-applying", try connectionAttrs(a, s));
    s = ok;
    s.connected = false;
    try std.testing.expectEqualStrings("class=\"connection-status\" data-stale", try connectionAttrs(a, s));
}

test "page title" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Eclipse WebStation", try pageTitle(a, .{}));
    const conn: ConnectionStatus = .{ .connected = true, .peer_conflict = false, .config_applying = false, .answered = true, .peer = "127.0.0.1:20885", .robot_name = null, .robot_sdk = null, .robot_battery = null };
    try std.testing.expectEqualStrings("127.0.0.1 - Eclipse WebStation", try pageTitle(a, .{ .connection = conn }));
    var named = conn;
    named.robot_name = "RobotSim";
    try std.testing.expectEqualStrings("RobotSim - TeleOpV1 - Eclipse WebStation", try pageTitle(a, .{ .connection = named, .program = "TeleOpV1" }));
    const page: PageSnapshot = .{ .connected = true, .peer_conflict = false, .answered = true, .config_applying = false, .active_config = null, .active_op_mode = "Auto", .op_mode_running = true, .robot_error = null, .robot_notice = null };
    try std.testing.expectEqualStrings("RobotSim - Auto - Eclipse WebStation", try pageTitle(a, .{ .connection = named, .page = page, .program = "TeleOpV1" }));

    // The full page has it in <title>, a poll in #headerInfo.
    var out: Writer.Allocating = .init(a);
    try station(&out.writer, a, .{ .connection = named });
    try std.testing.expect(std.mem.find(u8, out.written(), "<title>RobotSim - Eclipse WebStation</title>") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "data-title=\"RobotSim - Eclipse WebStation\"") != null);
}

test "connect page" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try connectPage(&out.writer, .{ .address = "10.0.0.1\"x", .@"error" = "<no>" });
    const html = out.written();
    try std.testing.expect(std.mem.find(u8, html, "{{") == null);
    try std.testing.expect(std.mem.find(u8, html, "value=\"10.0.0.1&quot;x\"") != null);
    try std.testing.expect(std.mem.find(u8, html, "&lt;no&gt;") != null);
    try std.testing.expect(std.mem.find(u8, html, "hx-trigger") == null);

    out.clearRetainingCapacity();
    try connectPage(&out.writer, .{ .connecting = true });
    try std.testing.expect(std.mem.find(u8, out.written(), "Connecting to 192.168.43.1...") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "hx-trigger=\"every 1s\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "<form") == null);
}

test queryParam {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Red V1/2", queryParam(a, "v=1&program=Red+V1%2F2", "program").?);
    try std.testing.expectEqualStrings("", queryParam(a, "program=&v=1", "program").?);
    try std.testing.expectEqual(null, queryParam(a, "v=1", "program"));
}
