// M2 test suite, part 1: the pure pieces of the server (no sockets).
// Put next to src/server.zig and add `_ = @import("server_test.zig");` to main's test block.
//
// Idea: keep everything that decides WHAT to answer pure and testable here.
// The socket loop only moves bytes in and out, and gets an integration test later.

const std = @import("std");
const testing = std.testing;
const http = @import("http.zig");
const server = @import("server.zig");

fn req(method: http.Method, target: []const u8) http.Request {
    return .{ .method = method, .target = target, .headers = &.{}, .body = "" };
}

// ---------------------------------------------------------------- routing

test "GET /healthz is ok" {
    const res = server.route(req(.GET, "/healthz"));
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("ok", res.body);
}

test "unknown path is 404" {
    const res = server.route(req(.GET, "/nope"));
    try testing.expectEqual(@as(u16, 404), res.status);
}

test "right path, wrong method is 405, not 404" {
    const res = server.route(req(.POST, "/healthz"));
    try testing.expectEqual(@as(u16, 405), res.status);
}

test "query string does not change the route" {
    const res = server.route(req(.GET, "/healthz?verbose=1"));
    try testing.expectEqual(@as(u16, 200), res.status);
}

// ---------------------------------------------------------------- parse errors become status codes

test "parse errors map to the right status" {
    const Case = struct { err: http.ParseError, status: u16 };
    const cases = [_]Case{
        .{ .err = error.BadRequestLine, .status = 400 },
        .{ .err = error.BadHeader, .status = 400 },
        .{ .err = error.BadContentLength, .status = 400 },
        .{ .err = error.TooManyHeaders, .status = 431 },
        .{ .err = error.HeaderTooLarge, .status = 431 },
        .{ .err = error.LengthRequired, .status = 411 },
        .{ .err = error.BodyTooLarge, .status = 413 },
        .{ .err = error.UnsupportedMethod, .status = 501 },
        .{ .err = error.UnsupportedTransferEncoding, .status = 501 },
        .{ .err = error.UnsupportedVersion, .status = 505 },
    };
    for (cases) |c| {
        const res = server.errorResponse(c.err);
        testing.expectEqual(c.status, res.status) catch |e| {
            std.debug.print("wrong status for {s}\n", .{@errorName(c.err)});
            return e;
        };
    }
}

// ---------------------------------------------------------------- writing the response bytes

test "200 response bytes" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try server.writeResponse(&w, .{ .status = 200, .body = "ok" });
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Content-Length: 2\r\n" ++
            "\r\n" ++
            "ok",
        w.buffered(),
    );
}

test "404 response bytes" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try server.writeResponse(&w, .{ .status = 404, .body = "not found" });
    try testing.expectEqualStrings(
        "HTTP/1.1 404 Not Found\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Content-Length: 9\r\n" ++
            "\r\n" ++
            "not found",
        w.buffered(),
    );
}

test "reason phrases match RFC 9110" {
    const Case = struct { status: u16, phrase: []const u8 };

    // zig fmt: off
    const cases = [_]Case{
        .{ .status = 200, .phrase = "OK" },
        .{ .status = 400, .phrase = "Bad Request" },
        .{ .status = 404, .phrase = "Not Found" },
        .{ .status = 405, .phrase = "Method Not Allowed" },
        .{ .status = 411, .phrase = "Length Required" },
        .{ .status = 413, .phrase = "Content Too Large" },
        .{ .status = 431, .phrase = "Request Header Fields Too Large" },
        .{ .status = 501, .phrase = "Not Implemented" },
        .{ .status = 505, .phrase = "HTTP Version Not Supported" },
        . {.status = 503, .phrase = "Service Unavailable"}
    };
    // zig fmt: on
    for (cases) |c| {
        testing.expectEqualStrings(c.phrase, server.reason(c.status)) catch |e| {
            std.debug.print("wrong phrase for {d}\n", .{c.status});
            return e;
        };
    }
}

// ---------------------------------------------------------------- the round trip, still no sockets

test "parse then route then write: the whole server in one test" {
    var headers: [16]http.Header = undefined;
    const p = switch (try http.parse("GET /healthz HTTP/1.1\r\nHost: box\r\n\r\n", &headers, .{})) {
        .done => |d| d,
        .incomplete => return error.TestUnexpectedResult,
    };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try server.writeResponse(&w, server.route(p.request));
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "\r\n\r\nok"));
}
