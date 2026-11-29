//! Local web server: the embedded UI, the rendered pages, and `POST /api/<command>`.
//! Any web page can send requests to localhost, so the API needs a JSON content type, a
//! matching `Origin` and a loopback `Host`; form POSTs need the same `Origin` and `Host`.
const std = @import("std");
const lib = @import("lib.zig");
const AppState = lib.AppState;
const views = @import("views.zig");
const Diag = @import("diag.zig");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;

/// Robot XML configs are small; this bounds request bodies well above them.
const MAX_BODY_BYTES = 4 * 1024 * 1024;
const MAX_HEADER_LINE = 16 * 1024;
const MAX_HEADERS = 100;

const Asset = struct {
    path: []const u8,
    content_type: []const u8,
    body: []const u8,
};

const assets = [_]Asset{
    .{ .path = "/station.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("station.js") },
    .{ .path = "/vendor/htmx-2.0.11.min.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("vendor/htmx-2.0.11.min.js") },
    .{ .path = "/styles.css", .content_type = "text/css; charset=utf-8", .body = @embedFile("styles.css") },
};

pub const ServeOptions = struct {
    address: net.IpAddress,
};

const Server = struct {
    state: *AppState,
    listener: net.Server,
    address: net.IpAddress,
};

/// Bind the server and serve on background threads. Returns the bound address (for port 0).
pub fn serve(state: *AppState, options: ServeOptions, diag: *Diag) !net.IpAddress {
    const io = state.io;
    const listener = listen(io, options.address) catch |err|
        return diag.fail("cannot listen on {f}: {s}", .{ options.address, @errorName(err) });
    const server = try state.gpa.create(Server);
    server.* = .{ .state = state, .listener = listener, .address = listener.socket.address };
    const thread = try std.Thread.spawn(.{}, acceptLoop, .{server});
    thread.detach();
    return server.address;
}

fn listen(io: Io, address: net.IpAddress) !net.Server {
    // Address reuse lets a restart bind during TIME_WAIT. Zig also sets SO_REUSEPORT,
    // so first check that no live server answers on the port.
    if (address.getPort() != 0) {
        if (address.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return error.AddressInUse;
        } else |_| {}
    }
    return address.listen(io, .{ .reuse_address = true });
}

fn acceptLoop(server: *Server) void {
    const io = server.state.io;
    while (true) {
        const stream = server.listener.accept(io) catch {
            pause(io);
            continue;
        };
        // Config changes wait for a robot restart, so each connection gets a thread to keep polls live.
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, handleConnection, .{ server, stream }) catch {
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn pause(io: Io) void {
    io.sleep(.fromMilliseconds(50), .awake) catch {};
}

const Request = struct {
    method: []const u8,
    path: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    hx_request: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    /// Text after `?` in the target, still URL-encoded.
    query: []const u8 = "",
    content_length: usize = 0,
    keep_alive: bool = true,
    body: []const u8 = "",

    fn isMethod(r: Request, method: []const u8) bool {
        return std.mem.eql(u8, r.method, method);
    }
};

const Response = struct {
    status: u16,
    content_type: []const u8,
    body: []const u8,
    cache: ?[]const u8 = null,
    /// Sent as `Location` (with 303) or `HX-Redirect`.
    location: ?[]const u8 = null,
    hx_redirect: ?[]const u8 = null,
    set_cookie: ?[]const u8 = null,
};

fn handleConnection(server: *Server, stream: net.Stream) void {
    const io = server.state.io;
    defer stream.close(io);
    const gpa = server.state.gpa;
    const read_buffer = gpa.alloc(u8, MAX_HEADER_LINE) catch return;
    defer gpa.free(read_buffer);
    var write_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, read_buffer);
    var writer = stream.writer(io, &write_buffer);

    while (true) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const request = readRequest(a, &reader.interface) catch |err| {
            const status: u16 = switch (err) {
                error.EndOfStream, error.ReadFailed => return,
                error.BodyTooLarge => 413,
                error.StreamTooLong => 431,
                else => 400,
            };
            const body = if (status == 413) "request body too large" else "bad request";
            writeResponse(&writer.interface, false, false, .{ .status = status, .content_type = "text/plain; charset=utf-8", .body = body }) catch {};
            return;
        };
        const response = route(server, a, request);
        writeResponse(&writer.interface, request.isMethod("HEAD"), request.keep_alive, response) catch return;
        if (!request.keep_alive) return;
    }
}

fn readRequest(a: Allocator, r: *Io.Reader) !Request {
    var line = try readLine(r);
    // Tolerate blank lines between requests (RFC 9112 2.2).
    while (line.len == 0) line = try readLine(r);
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    const target = parts.next() orelse return error.BadRequest;
    const http_version = parts.next() orelse return error.BadRequest;
    if (parts.next() != null or !std.mem.startsWith(u8, http_version, "HTTP/1.")) return error.BadRequest;
    const path_end = std.mem.findScalar(u8, target, '?') orelse target.len;
    var request: Request = .{
        .method = method,
        .path = try a.dupe(u8, target[0..path_end]),
        .query = if (path_end < target.len) try a.dupe(u8, target[path_end + 1 ..]) else "",
        .keep_alive = std.mem.eql(u8, http_version, "HTTP/1.1"),
    };

    var count: usize = 0;
    while (true) : (count += 1) {
        if (count > MAX_HEADERS) return error.StreamTooLong;
        line = try readLine(r);
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadRequest;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const is = std.ascii.eqlIgnoreCase;
        if (is(name, "host")) {
            request.host = try a.dupe(u8, value);
        } else if (is(name, "origin")) {
            request.origin = try a.dupe(u8, value);
        } else if (is(name, "content-type")) {
            request.content_type = try a.dupe(u8, value);
        } else if (is(name, "cookie")) {
            request.cookie = try a.dupe(u8, value);
        } else if (is(name, "hx-request")) {
            request.hx_request = try a.dupe(u8, value);
        } else if (is(name, "content-length")) {
            request.content_length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
        } else if (is(name, "transfer-encoding")) {
            // Browsers send a Content-Length for fetch() bodies.
            return error.BadRequest;
        } else if (is(name, "connection")) {
            if (std.ascii.findIgnoreCase(value, "close") != null) request.keep_alive = false;
            if (std.ascii.findIgnoreCase(value, "keep-alive") != null) request.keep_alive = true;
        }
    }
    if (request.content_length > MAX_BODY_BYTES) return error.BodyTooLarge;
    const body = try a.alloc(u8, request.content_length);
    try r.readSliceAll(body);
    request.body = body;
    return request;
}

/// One header line without the line ending. Valid until the next read.
fn readLine(r: *Io.Reader) ![]const u8 {
    const line = try r.takeDelimiterInclusive('\n');
    return std.mem.trimEnd(u8, line, "\r\n");
}

fn route(server: *Server, a: Allocator, request: Request) Response {
    const path = request.path;
    if (std.mem.startsWith(u8, path, "/api/")) {
        if (checkApiRequest(request, server.address)) |rejected| return jsonError(a, rejected.status, rejected.message);
        const args = parseJsonBody(a, request.body) catch |err| return jsonError(a, 400, std.fmt.allocPrint(a, "invalid JSON: {s}", .{@errorName(err)}) catch "invalid JSON");
        return switch (server.state.dispatch(a, path["/api/".len..], args)) {
            .ok => |json| .{ .status = 200, .content_type = "application/json", .body = json, .cache = "no-store" },
            .err => |message| jsonError(a, 400, message),
        };
    }
    const is_connect = std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html");
    if (is_connect and request.isMethod("POST")) {
        if (checkFormRequest(request, server.address)) |rejected| return text(rejected.status, rejected.message);
        return connect(server, a, request);
    }
    if (!request.isMethod("GET") and !request.isMethod("HEAD")) return text(405, "method not allowed");
    if (!hostAllowed(request, server.address)) return text(403, "forbidden host");
    if (std.mem.eql(u8, path, "/station") or std.mem.eql(u8, path, "/station.html")) return station(server, a, request);
    if (is_connect) {
        // The app may already hold a live connection (e.g. after a reload).
        if (server.state.robotConnected(a)) return toStation(request);
        // The first visit tries the Control Hub's address; the page polls until it is done.
        switch (server.state.autoConnect()) {
            .idle, .running => return connectPage(a, .{ .address = server.state.autoConnectAddress(), .connecting = true }),
            .done => {},
        }
        const address = cookieValue(a, request.cookie, ADDRESS_COOKIE) orelse lib.AUTO_CONNECT_ADDRESS;
        return connectPage(a, .{ .address = address, .@"error" = server.state.autoConnectError() });
    }
    for (assets) |asset| {
        if (std.mem.eql(u8, asset.path, path)) {
            return .{ .status = 200, .content_type = asset.content_type, .body = asset.body, .cache = "no-cache" };
        }
    }
    return text(404, "not found");
}

fn redirect(location: []const u8) Response {
    return .{ .status = 303, .content_type = "text/plain; charset=utf-8", .body = "", .cache = "no-store", .location = location };
}

/// htmx needs `HX-Redirect` to load a whole new page; a 303 would be swapped in place.
fn toStation(request: Request) Response {
    var response = redirect("/station");
    if (request.hx_request != null) {
        response.status = 200;
        response.location = null;
        response.hx_redirect = "/station";
    }
    return response;
}

/// The browser remembers the last address in this cookie.
const ADDRESS_COOKIE = "robotAddress";

/// The connect form: go to /station on success, or show the page again with the error.
fn connect(server: *Server, a: Allocator, request: Request) Response {
    const address = std.mem.trim(u8, views.queryParam(a, request.body, "address") orelse "", &std.ascii.whitespace);
    const cookie = std.fmt.allocPrint(a, ADDRESS_COOKIE ++ "={f}; Path=/; Max-Age=31536000; SameSite=Strict; HttpOnly", .{
        std.fmt.alt(std.Uri.Component{ .raw = address }, .formatEscaped),
    }) catch return text(500, "out of memory");
    var diag: Diag = .{ .allocator = a };
    if (address.len == 0) {
        diag.fail("Enter the Robot Controller address.", .{}) catch {};
    } else if (server.state.connect(address, &diag)) |_| {
        var response = toStation(request);
        response.set_cookie = cookie;
        return response;
    } else |_| {}
    var response = connectPage(a, .{ .address = address, .@"error" = diag.message });
    response.set_cookie = cookie;
    return response;
}

fn connectPage(a: Allocator, data: views.Connect) Response {
    var out: std.Io.Writer.Allocating = .init(a);
    views.connectPage(&out.writer, data) catch return text(500, "out of memory");
    return .{ .status = 200, .content_type = "text/html; charset=utf-8", .body = out.written(), .cache = "no-store" };
}

/// The decoded value of cookie `name`, or null.
fn cookieValue(a: Allocator, header: ?[]const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, header orelse return null, ';');
    while (pairs.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " ");
        if (trimmed.len > name.len and std.mem.startsWith(u8, trimmed, name) and trimmed[name.len] == '=') {
            const value = a.dupe(u8, trimmed[name.len + 1 ..]) catch return null;
            return std.Uri.percentDecodeInPlace(value);
        }
    }
    return null;
}

/// The station page. Before the robot answers, send the user back to /; after a loss, stay.
fn station(server: *Server, a: Allocator, request: Request) Response {
    const program = views.queryParam(a, request.query, "program") orelse "";
    const data = server.state.station(a, program) catch return text(500, "out of memory");
    const polling = request.hx_request != null;
    const answered = if (data.page) |page| page.answered else false;
    if (data.page == null or (!polling and !answered)) {
        if (polling) return .{ .status = 200, .content_type = "text/plain; charset=utf-8", .body = "", .cache = "no-store", .hx_redirect = "/" };
        return redirect("/");
    }
    var out: std.Io.Writer.Allocating = .init(a);
    const rendered = if (polling) views.sections(&out.writer, a, data, request.query) else views.station(&out.writer, a, data);
    rendered catch return text(500, "out of memory");
    return .{ .status = 200, .content_type = "text/html; charset=utf-8", .body = out.written(), .cache = "no-store" };
}

const Rejection = struct { status: u16, message: []const u8 };

fn checkApiRequest(request: Request, address: net.IpAddress) ?Rejection {
    if (!request.isMethod("POST")) return .{ .status = 405, .message = "API calls must use POST" };
    if (!hostAllowed(request, address)) return .{ .status = 403, .message = "forbidden host" };
    const content_type = request.content_type orelse "";
    const mime_end = std.mem.findScalar(u8, content_type, ';') orelse content_type.len;
    const mime = std.mem.trim(u8, content_type[0..mime_end], " \t");
    if (!std.ascii.eqlIgnoreCase(mime, "application/json")) {
        return .{ .status = 415, .message = "API calls require Content-Type: application/json" };
    }
    if (request.origin) |origin| {
        const host = request.host orelse "";
        const prefix = "http://";
        if (!std.mem.startsWith(u8, origin, prefix) or !std.mem.eql(u8, origin[prefix.len..], host)) {
            return .{ .status = 403, .message = "cross-origin request rejected" };
        }
    }
    return null;
}

/// Any page can send a form POST without a preflight, so the `Origin` must be this server.
fn checkFormRequest(request: Request, address: net.IpAddress) ?Rejection {
    if (!hostAllowed(request, address)) return .{ .status = 403, .message = "forbidden host" };
    const origin = request.origin orelse return .{ .status = 403, .message = "missing Origin" };
    const host = request.host orelse "";
    const prefix = "http://";
    if (!std.mem.startsWith(u8, origin, prefix) or !std.mem.eql(u8, origin[prefix.len..], host)) {
        return .{ .status = 403, .message = "cross-origin request rejected" };
    }
    return null;
}

pub fn isLoopback(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| ip6.isLoopBack(),
    };
}

pub fn isUnspecified(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| std.mem.allEqual(u8, &ip4.bytes, 0),
        .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
    };
}

/// On loopback, accept only loopback host names, to block DNS rebinding.
fn hostAllowed(request: Request, address: net.IpAddress) bool {
    if (!isLoopback(address)) return true;
    const host = request.host orelse return false;
    // "name:port", "[v6]:port", or either without a port (implies 80).
    var name: []const u8 = undefined;
    var port_text: ?[]const u8 = null;
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.findScalar(u8, host, ']') orelse return false;
        name = host[1..close];
        const after = host[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return false;
            port_text = after[1..];
        }
    } else if (std.mem.findScalarLast(u8, host, ':')) |colon| {
        name = host[0..colon];
        port_text = host[colon + 1 ..];
    } else {
        name = host;
    }
    const port: u16 = if (port_text) |p| std.fmt.parseInt(u16, p, 10) catch return false else 80;
    if (port != address.getPort()) return false;
    if (std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    if (net.Ip4Address.parse(name, 0)) |ip4| return ip4.bytes[0] == 127 else |_| {}
    if (net.Ip6Address.parse(name, 0)) |ip6| return ip6.isLoopBack() else |_| {}
    return false;
}

fn parseJsonBody(a: Allocator, body: []const u8) !std.json.Value {
    if (std.mem.trim(u8, body, " \t\r\n").len == 0) return .null;
    return std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
}

fn jsonError(a: Allocator, status: u16, message: []const u8) Response {
    const body = std.json.Stringify.valueAlloc(a, .{ .@"error" = message }, .{}) catch "{\"error\":\"out of memory\"}";
    return .{ .status = status, .content_type = "application/json", .body = body, .cache = "no-store" };
}

fn text(status: u16, body: []const u8) Response {
    return .{ .status = status, .content_type = "text/plain; charset=utf-8", .body = body };
}

fn writeResponse(w: *Io.Writer, head_only: bool, keep_alive: bool, response: Response) !void {
    const reason = (std.http.Status.phrase(@fromBackingInt(@intCast(response.status)))) orelse "";
    try w.print("HTTP/1.1 {d} {s}\r\n", .{ response.status, reason });
    // A 204 has no body, so it must not describe one.
    if (response.status != 204) try w.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ response.content_type, response.body.len });
    if (response.cache) |cache| try w.print("Cache-Control: {s}\r\n", .{cache});
    if (response.location) |location| try w.print("Location: {s}\r\n", .{location});
    if (response.hx_redirect) |location| try w.print("HX-Redirect: {s}\r\n", .{location});
    if (response.set_cookie) |cookie| try w.print("Set-Cookie: {s}\r\n", .{cookie});
    try w.writeAll("X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n");
    try w.writeAll(if (keep_alive) "Connection: keep-alive\r\n\r\n" else "Connection: close\r\n\r\n");
    if (!head_only) try w.writeAll(response.body);
    try w.flush();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "host check blocks rebinding names on loopback" {
    const loopback: net.IpAddress = .{ .ip4 = .loopback(8740) };
    const base: Request = .{ .method = "GET", .path = "/" };
    var r = base;
    try testing.expect(!hostAllowed(r, loopback));
    for ([_][]const u8{ "127.0.0.1:8740", "localhost:8740", "LOCALHOST:8740", "[::1]:8740", "127.1.2.3:8740" }) |host| {
        r.host = host;
        try testing.expect(hostAllowed(r, loopback));
    }
    for ([_][]const u8{ "evil.example:8740", "127.0.0.1:9999", "127.0.0.1", "[::1]x", "localhost:" }) |host| {
        r.host = host;
        try testing.expect(!hostAllowed(r, loopback));
    }
    r.host = "localhost";
    try testing.expect(hostAllowed(r, .{ .ip4 = .loopback(80) }));
    r.host = "anything";
    try testing.expect(hostAllowed(r, .{ .ip4 = .unspecified(8740) }));
}

test "api requests need POST, json and same origin" {
    const loopback: net.IpAddress = .{ .ip4 = .loopback(8740) };
    const ok: Request = .{ .method = "POST", .path = "/api/x", .host = "127.0.0.1:8740", .content_type = "application/json; charset=utf-8" };
    try testing.expectEqual(null, checkApiRequest(ok, loopback));
    var r = ok;
    r.method = "GET";
    try testing.expectEqual(405, checkApiRequest(r, loopback).?.status);
    r = ok;
    r.content_type = "text/plain";
    try testing.expectEqual(415, checkApiRequest(r, loopback).?.status);
    r = ok;
    r.origin = "http://evil.example";
    try testing.expectEqual(403, checkApiRequest(r, loopback).?.status);
    r.origin = "http://127.0.0.1:8740";
    try testing.expectEqual(null, checkApiRequest(r, loopback));
    r = ok;
    r.host = "evil.example:8740";
    try testing.expectEqual(403, checkApiRequest(r, loopback).?.status);
}

test "connect form needs a matching Origin" {
    const loopback: net.IpAddress = .{ .ip4 = .loopback(8740) };
    var r: Request = .{ .method = "POST", .path = "/", .host = "127.0.0.1:8740" };
    try testing.expectEqual(403, checkFormRequest(r, loopback).?.status);
    r.origin = "http://evil.example";
    try testing.expectEqual(403, checkFormRequest(r, loopback).?.status);
    r.origin = "http://127.0.0.1:8740";
    try testing.expectEqual(null, checkFormRequest(r, loopback));
}

test cookieValue {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("10.0.0.1:20885", cookieValue(a, "x=1; robotAddress=10.0.0.1%3A20885", "robotAddress").?);
    try testing.expectEqual(null, cookieValue(a, "robotAddressX=1", "robotAddress"));
    try testing.expectEqual(null, cookieValue(a, null, "robotAddress"));
}

test "request parsing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: Io.Reader = .fixed("POST /api/get_snapshot?x=1 HTTP/1.1\r\nHost: localhost:8740\r\n" ++
        "content-type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    const request = try readRequest(arena.allocator(), &reader);
    try testing.expectEqualStrings("POST", request.method);
    try testing.expectEqualStrings("/api/get_snapshot", request.path);
    try testing.expectEqualStrings("localhost:8740", request.host.?);
    try testing.expectEqualStrings("{}", request.body);
    try testing.expect(!request.keep_alive);
}
