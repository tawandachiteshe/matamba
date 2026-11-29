// M1 test suite: HTTP/1.1 request parser.
// Put this next to src/http.zig and add `_ = @import("http_test.zig");`
// to the test block in main.zig (same as config_test.zig).
//
// The parser is a pure function: bytes in, Result out. No allocator.
// It re-parses the whole buffer each call, so "split across reads" just means
// the caller calls it again with a longer buffer.

const std = @import("std");
const testing = std.testing;
const http = @import("http.zig");

// ---------------------------------------------------------------- helpers

fn expectDone(buf: []const u8, headers: []http.Header, limits: http.Limits) !http.Parsed {
    switch (try http.parse(buf, headers, limits)) {
        .done => |p| return p,
        .incomplete => {
            std.debug.print("expected a complete request, got .incomplete ({d} bytes)\n", .{buf.len});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectIncomplete(buf: []const u8, headers: []http.Header, limits: http.Limits) !void {
    switch (try http.parse(buf, headers, limits)) {
        .incomplete => {},
        .done => {
            std.debug.print("expected .incomplete for the first {d} bytes, got .done\n", .{buf.len});
            return error.TestUnexpectedResult;
        },
    }
}

const get_healthz = "GET /healthz HTTP/1.1\r\nHost: box\r\n\r\n";

const post_chat =
    "POST /v1/chat/completions HTTP/1.1\r\n" ++
    "Host: box\r\n" ++
    "Content-Type: application/json\r\n" ++
    "Content-Length: 13\r\n" ++
    "\r\n" ++
    "{\"model\":\"x\"}";

// ---------------------------------------------------------------- happy paths

test "simple GET" {
    var headers: [16]http.Header = undefined;
    const p = try expectDone(get_healthz, &headers, .{});
    try testing.expectEqual(http.Method.GET, p.request.method);
    try testing.expectEqualStrings("/healthz", p.request.target);
    try testing.expectEqual(@as(usize, 1), p.request.headers.len);
    try testing.expectEqualStrings("Host", p.request.headers[0].name);
    try testing.expectEqualStrings("box", p.request.headers[0].value);
    try testing.expectEqualStrings("", p.request.body);
    try testing.expectEqual(@as(usize, get_healthz.len), p.consumed);
}

test "POST with a Content-Length body" {
    var headers: [16]http.Header = undefined;
    const p = try expectDone(post_chat, &headers, .{});
    try testing.expectEqual(http.Method.POST, p.request.method);
    try testing.expectEqualStrings("/v1/chat/completions", p.request.target);
    try testing.expectEqual(@as(usize, 3), p.request.headers.len);
    try testing.expectEqualStrings("{\"model\":\"x\"}", p.request.body);
    try testing.expectEqual(@as(usize, post_chat.len), p.consumed);
}

test "header lookup ignores case" {
    var headers: [16]http.Header = undefined;
    const p = try expectDone(post_chat, &headers, .{});
    try testing.expectEqualStrings("13", http.header(p.request, "content-length").?);
    try testing.expectEqualStrings("13", http.header(p.request, "CONTENT-LENGTH").?);
    try testing.expectEqualStrings("application/json", http.header(p.request, "content-type").?);
    try testing.expect(http.header(p.request, "X-Missing") == null);
}

test "spaces and tabs around a header value are trimmed" {
    var headers: [16]http.Header = undefined;
    const p = try expectDone("GET / HTTP/1.1\r\nHost: \t box \t\r\n\r\n", &headers, .{});
    try testing.expectEqualStrings("box", p.request.headers[0].value);
}

test "POST with Content-Length 0 has an empty body" {
    var headers: [16]http.Header = undefined;
    const p = try expectDone("POST /v1/x HTTP/1.1\r\nContent-Length: 0\r\n\r\n", &headers, .{});
    try testing.expectEqualStrings("", p.request.body);
}

// ---------------------------------------------------------------- partial and pipelined input

test "a request split across reads is incomplete until the last byte" {
    const cases = [_][]const u8{ get_healthz, post_chat };
    for (cases) |full| {
        var headers: [16]http.Header = undefined;
        var i: usize = 0;
        while (i < full.len) : (i += 1) {
            try expectIncomplete(full[0..i], &headers, .{});
        }
        _ = try expectDone(full, &headers, .{});
    }
}

test "pipelined requests: consumed says where the next one starts" {
    const both = post_chat ++ get_healthz;
    var headers: [16]http.Header = undefined;

    const first = try expectDone(both, &headers, .{});
    try testing.expectEqual(http.Method.POST, first.request.method);
    try testing.expectEqualStrings("{\"model\":\"x\"}", first.request.body);
    try testing.expectEqual(@as(usize, post_chat.len), first.consumed);

    // Reusing `headers` invalidates first.request.headers, which is why we
    // finished checking `first` above.
    const second = try expectDone(both[first.consumed..], &headers, .{});
    try testing.expectEqual(http.Method.GET, second.request.method);
    try testing.expectEqualStrings("/healthz", second.request.target);
    try testing.expectEqual(@as(usize, get_healthz.len), second.consumed);
}

// ---------------------------------------------------------------- limits

test "a header block over the limit fails even before it is complete" {
    var headers: [16]http.Header = undefined;
    const small: http.Limits = .{ .max_header_bytes = 32 };
    // 48 bytes and no blank line yet. Waiting for more would let a client
    // feed us headers forever.
    try testing.expectError(error.HeaderTooLarge, http.parse("GET / HTTP/1.1\r\nX-Junk: aaaaaaaaaaaaaaaaaaaaaaaa", &headers, small));
    // Complete, but still too big.
    try testing.expectError(error.HeaderTooLarge, http.parse("GET / HTTP/1.1\r\nX-Junk: aaaaaaaaaaaaaaaaaaaaaaaa\r\n\r\n", &headers, small));
}

test "more headers than slots" {
    var headers: [2]http.Header = undefined;
    try testing.expectError(error.TooManyHeaders, http.parse("GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n", &headers, .{}));
}

test "a body over the limit fails as soon as the headers arrive" {
    var headers: [16]http.Header = undefined;
    const small: http.Limits = .{ .max_body_bytes = 10 };
    // No body bytes sent yet. Content-Length alone is enough to say no.
    try testing.expectError(error.BodyTooLarge, http.parse("POST /v1/x HTTP/1.1\r\nContent-Length: 13\r\n\r\n", &headers, small));
}

test "POST without Content-Length" {
    var headers: [16]http.Header = undefined;
    try testing.expectError(error.LengthRequired, http.parse("POST /v1/x HTTP/1.1\r\nHost: box\r\n\r\n", &headers, .{}));
}

test "Transfer-Encoding is rejected" {
    var headers: [16]http.Header = undefined;
    try testing.expectError(error.UnsupportedTransferEncoding, http.parse("POST /v1/x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", &headers, .{}));
}

// ---------------------------------------------------------------- malformed input

const Case = struct { input: []const u8, err: anyerror };

test "malformed requests get a specific error" {
    const cases = [_]Case{
        // request line
        .{ .input = "GET\r\n\r\n", .err = error.BadRequestLine },
        .{ .input = "GET /\r\n\r\n", .err = error.BadRequestLine },
        .{ .input = "GET  / HTTP/1.1\r\n\r\n", .err = error.BadRequestLine },
        .{ .input = "GET x HTTP/1.1\r\n\r\n", .err = error.BadRequestLine },
        .{ .input = "\x00\x01\x02\r\n\r\n", .err = error.BadRequestLine },
        .{ .input = "BREW /pot HTTP/1.1\r\n\r\n", .err = error.UnsupportedMethod },
        .{ .input = "get / HTTP/1.1\r\n\r\n", .err = error.UnsupportedMethod },
        .{ .input = "GET / HTTP/2.0\r\n\r\n", .err = error.UnsupportedVersion },
        .{ .input = "GET / http/1.1\r\n\r\n", .err = error.UnsupportedVersion },
        // headers
        .{ .input = "GET / HTTP/1.1\r\nNoColon\r\n\r\n", .err = error.BadHeader },
        .{ .input = "GET / HTTP/1.1\r\n: no-name\r\n\r\n", .err = error.BadHeader },
        .{ .input = "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n", .err = error.BadHeader },
        .{ .input = "GET / HTTP/1.1\r\nHost : box\r\n\r\n", .err = error.BadHeader },
        // Content-Length must be plain digits. Two of these will surprise you.
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: abc\r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: \r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: 1 2\r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: +5\r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: 1_0\r\n\r\n", .err = error.BadContentLength },
        .{ .input = "POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n", .err = error.BadContentLength },
    };

    var headers: [16]http.Header = undefined;
    for (cases) |c| {
        testing.expectError(c.err, http.parse(c.input, &headers, .{})) catch |e| {
            std.debug.print("failing input: \"{s}\"\n", .{c.input});
            return e;
        };
    }
}

test "mutated and random bytes never crash the parser" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var headers: [8]http.Header = undefined;

    // Valid request with 1-3 bytes changed: reaches deep code paths.
    var buf: [post_chat.len]u8 = undefined;
    var round: usize = 0;
    while (round < 10_000) : (round += 1) {
        @memcpy(&buf, post_chat);
        const flips = 1 + rand.uintLessThan(usize, 3);
        for (0..flips) |_| {
            buf[rand.uintLessThan(usize, buf.len)] = rand.int(u8);
        }
        const len = rand.uintLessThan(usize, buf.len + 1);
        _ = http.parse(buf[0..len], &headers, .{}) catch continue;
    }

    // Pure noise.
    var noise: [256]u8 = undefined;
    round = 0;
    while (round < 10_000) : (round += 1) {
        const len = rand.uintLessThan(usize, noise.len + 1);
        rand.bytes(noise[0..len]);
        _ = http.parse(noise[0..len], &headers, .{}) catch continue;
    }
}
