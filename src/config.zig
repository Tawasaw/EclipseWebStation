//! Robot config XML checks: a small well-formedness parser that also finds duplicate names.
const std = @import("std");
const Diag = @import("diag.zig");
const Allocator = std.mem.Allocator;

pub const XmlValidation = struct {
    ok: bool,
    warnings: []const []const u8,
};

/// Fails with a message in `diag` for broken XML or a root that is not `<Robot>`.
pub fn validateRobotXml(a: Allocator, xml: []const u8, diag: *Diag) error{ Failed, OutOfMemory }!XmlValidation {
    var parser: Parser = .{ .a = a, .text = xml };
    parser.parseDocument() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => return diag.fail("XML parse error: {s} at {d}:{d}", .{ parser.problem, parser.line(), parser.column() }),
    };
    if (!std.mem.eql(u8, localName(parser.root_name), "Robot")) {
        return diag.fail("config XML must have a <Robot> root element", .{});
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var duplicates: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (parser.names.items) |name| {
        const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;
        const normalized = try std.ascii.allocLowerString(a, trimmed);
        const entry = try seen.getOrPut(a, normalized);
        if (entry.found_existing) try duplicates.put(a, trimmed, {});
    }

    var warnings: std.ArrayList([]const u8) = .empty;
    if (duplicates.count() > 0) {
        const names = duplicates.keys();
        std.mem.sort([]const u8, names, {}, lessThan);
        try warnings.append(a, try std.fmt.allocPrint(a, "Duplicate device names: {s}", .{try std.mem.join(a, ", ", names)}));
    }
    return .{ .ok = true, .warnings = warnings.items };
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn localName(name: []const u8) []const u8 {
    const colon = std.mem.findScalarLast(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

const Parser = struct {
    a: Allocator,
    text: []const u8,
    pos: usize = 0,
    problem: []const u8 = "",
    root_name: []const u8 = "",
    /// Values of every `name` attribute, in document order.
    names: std.ArrayList([]const u8) = .empty,
    stack: std.ArrayList([]const u8) = .empty,

    const Error = error{ Syntax, OutOfMemory };

    fn fail(p: *Parser, problem: []const u8) error{Syntax} {
        p.problem = problem;
        return error.Syntax;
    }

    fn line(p: *const Parser) usize {
        return std.mem.count(u8, p.text[0..@min(p.pos, p.text.len)], "\n") + 1;
    }

    fn column(p: *const Parser) usize {
        const before = p.text[0..@min(p.pos, p.text.len)];
        const start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        return before.len - start + 1;
    }

    fn startsWith(p: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.text[p.pos..], prefix);
    }

    fn skipSpace(p: *Parser) void {
        while (p.pos < p.text.len and isSpace(p.text[p.pos])) p.pos += 1;
    }

    fn skipPast(p: *Parser, end: []const u8, problem: []const u8) Error!void {
        const index = std.mem.find(u8, p.text[p.pos..], end) orelse return p.fail(problem);
        p.pos += index + end.len;
    }

    fn parseDocument(p: *Parser) Error!void {
        if (p.startsWith("\xEF\xBB\xBF")) p.pos += 3;
        // Prolog: declaration, comments, processing instructions, doctype.
        while (true) {
            p.skipSpace();
            if (p.pos >= p.text.len) return p.fail("no root element");
            if (p.startsWith("<?")) {
                try p.skipPast("?>", "unclosed processing instruction");
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->", "unclosed comment");
            } else if (p.startsWith("<!DOCTYPE")) {
                try p.skipDoctype();
            } else if (p.startsWith("<")) {
                break;
            } else {
                return p.fail("text before the root element");
            }
        }
        try p.parseElements();
        // Epilog: only comments, processing instructions and space.
        while (true) {
            p.skipSpace();
            if (p.pos >= p.text.len) return;
            if (p.startsWith("<?")) {
                try p.skipPast("?>", "unclosed processing instruction");
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->", "unclosed comment");
            } else {
                return p.fail("content after the root element");
            }
        }
    }

    fn skipDoctype(p: *Parser) Error!void {
        var depth: usize = 0;
        while (p.pos < p.text.len) : (p.pos += 1) {
            switch (p.text[p.pos]) {
                '[' => depth += 1,
                ']' => depth -|= 1,
                '>' => if (depth == 0) {
                    p.pos += 1;
                    return;
                },
                else => {},
            }
        }
        return p.fail("unclosed DOCTYPE");
    }

    /// Parse the root element and everything inside it.
    fn parseElements(p: *Parser) Error!void {
        while (true) {
            if (p.pos >= p.text.len) return p.fail("unexpected end of document");
            if (p.startsWith("<!--")) {
                try p.skipPast("-->", "unclosed comment");
            } else if (p.startsWith("<![CDATA[")) {
                try p.skipPast("]]>", "unclosed CDATA section");
            } else if (p.startsWith("<?")) {
                try p.skipPast("?>", "unclosed processing instruction");
            } else if (p.startsWith("</")) {
                p.pos += 2;
                const name = try p.parseName();
                p.skipSpace();
                if (!p.startsWith(">")) return p.fail("expected '>'");
                p.pos += 1;
                const open = p.stack.pop() orelse return p.fail("unexpected closing tag");
                if (!std.mem.eql(u8, open, name)) return p.fail("closing tag does not match");
                if (p.stack.items.len == 0) return;
            } else if (p.startsWith("<")) {
                p.pos += 1;
                const self_closing = try p.parseStartTag();
                if (self_closing and p.stack.items.len == 0) return;
            } else {
                if (p.stack.items.len == 0) return p.fail("expected an element");
                try p.parseText();
            }
        }
    }

    /// After '<'. Returns true for `<name ... />`.
    fn parseStartTag(p: *Parser) Error!bool {
        const name = try p.parseName();
        if (p.root_name.len == 0) p.root_name = name;
        var attributes: std.ArrayList([]const u8) = .empty;
        while (true) {
            const had_space = p.pos < p.text.len and isSpace(p.text[p.pos]);
            p.skipSpace();
            if (p.pos >= p.text.len) return p.fail("unclosed start tag");
            if (p.startsWith("/>")) {
                p.pos += 2;
                return true;
            }
            if (p.startsWith(">")) {
                p.pos += 1;
                try p.stack.append(p.a, name);
                return false;
            }
            if (!had_space) return p.fail("expected space between attributes");
            const attribute = try p.parseName();
            for (attributes.items) |other| {
                if (std.mem.eql(u8, other, attribute)) return p.fail("duplicate attribute");
            }
            try attributes.append(p.a, attribute);
            p.skipSpace();
            if (!p.startsWith("=")) return p.fail("expected '=' after attribute name");
            p.pos += 1;
            p.skipSpace();
            const value = try p.parseAttributeValue();
            if (std.mem.eql(u8, attribute, "name")) try p.names.append(p.a, value);
        }
    }

    fn parseName(p: *Parser) Error![]const u8 {
        const start = p.pos;
        while (p.pos < p.text.len) : (p.pos += 1) {
            const c = p.text[p.pos];
            const ok = std.ascii.isAlphabetic(c) or c == '_' or c == ':' or c >= 0x80 or
                (p.pos > start and (std.ascii.isDigit(c) or c == '-' or c == '.'));
            if (!ok) break;
        }
        if (p.pos == start) return p.fail("invalid name");
        return p.text[start..p.pos];
    }

    fn parseAttributeValue(p: *Parser) Error![]const u8 {
        if (p.pos >= p.text.len or (p.text[p.pos] != '"' and p.text[p.pos] != '\'')) {
            return p.fail("attribute value must be quoted");
        }
        const quote = p.text[p.pos];
        p.pos += 1;
        var value: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.pos >= p.text.len) return p.fail("unclosed attribute value");
            const c = p.text[p.pos];
            if (c == quote) {
                p.pos += 1;
                return value.items;
            }
            if (c == '<') return p.fail("'<' in attribute value");
            if (c == '&') {
                try p.parseReference(&value);
            } else {
                try value.append(p.a, c);
                p.pos += 1;
            }
        }
    }

    fn parseText(p: *Parser) Error!void {
        var ignored: std.ArrayList(u8) = .empty;
        while (p.pos < p.text.len and p.text[p.pos] != '<') {
            if (p.text[p.pos] == '&') {
                try p.parseReference(&ignored);
                ignored.clearRetainingCapacity();
            } else {
                p.pos += 1;
            }
        }
    }

    /// At '&': decode an entity or character reference into `out`.
    fn parseReference(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        const end = std.mem.findScalarPos(u8, p.text, p.pos, ';') orelse return p.fail("unterminated entity");
        const body = p.text[p.pos + 1 .. end];
        const named = [_]struct { []const u8, u8 }{
            .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' },
        };
        for (named) |entry| {
            if (std.mem.eql(u8, body, entry[0])) {
                try out.append(p.a, entry[1]);
                p.pos = end + 1;
                return;
            }
        }
        if (body.len >= 2 and body[0] == '#') {
            const code = (if (body[1] == 'x')
                std.fmt.parseInt(u21, body[2..], 16)
            else
                std.fmt.parseInt(u21, body[1..], 10)) catch return p.fail("invalid character reference");
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(code, &utf8) catch return p.fail("invalid character reference");
            try out.appendSlice(p.a, utf8[0..len]);
            p.pos = end + 1;
            return;
        }
        return p.fail("unknown entity");
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

const testing = std.testing;

fn check(xml: []const u8) !XmlValidation {
    var diag: Diag = .{ .allocator = arena.allocator() };
    return validateRobotXml(arena.allocator(), xml, &diag);
}

var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

test "valid config without warnings" {
    const result = try check(
        \\<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
        \\<!-- comment -->
        \\<Robot type="FirstInspires-FTC">
        \\  <LynxModule name="Control Hub" port="173">
        \\    <Servo name="claw" port="0" />
        \\    <Motor name="a&amp;b" port="1"></Motor>
        \\  </LynxModule>
        \\</Robot>
        \\
    );
    try testing.expect(result.ok);
    try testing.expectEqual(0, result.warnings.len);
}

test "duplicate names are case insensitive and sorted" {
    const result = try check(
        \\<Robot><Servo name="Claw"/><Servo name=" claw "/><Motor name="b"/><Motor name="B"/><X name=""/><Y name=""/></Robot>
    );
    try testing.expectEqual(1, result.warnings.len);
    try testing.expectEqualStrings("Duplicate device names: B, claw", result.warnings[0]);
}

test "rejects broken xml and other roots" {
    var diag: Diag = .{ .allocator = arena.allocator() };
    const a = arena.allocator();
    try testing.expectError(error.Failed, validateRobotXml(a, "<Robot><Servo></Robot>", &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message, "XML parse error"));
    try testing.expectError(error.Failed, validateRobotXml(a, "<Robot a='1' a='2'/>", &diag));
    try testing.expectError(error.Failed, validateRobotXml(a, "<Robot/><Extra/>", &diag));
    try testing.expectError(error.Failed, validateRobotXml(a, "", &diag));
    try testing.expectError(error.Failed, validateRobotXml(a, "<Config/>", &diag));
    try testing.expectEqualStrings("config XML must have a <Robot> root element", diag.message);
}
