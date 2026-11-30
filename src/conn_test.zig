// M2 test suite, part 2: a real socket, one connection, no threads.
// Put next to src/server.zig and add `_ = @import("conn_test.zig");` to main's test block.
//
// You implement in server.zig:
//     pub fn handleConnection(io: std.Io, stream: std.Io.net.Stream) void
// It serves requests on `stream` until the client is done or sends garbage,
// then closes the stream. It never returns an error: one bad client must not
// take the server down.
//
// How the test works without threads: the client connects (the kernel finishes
// the handshake before accept), writes all its requests, then shuts down its
// sending side. The server then sees EndOfStream after the last request, so
// handleConnection returns, and the client reads every response until the
// server closes.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const server = @import("server.zig");

const ok_response =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/plain\r\n" ++
    "Content-Length: 2\r\n" ++
    "\r\n" ++
    "ok";

fn roundTrip(request: []const u8, out: []u8) ![]const u8 {
    const io = testing.io;

    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0); // port 0: the OS picks a free port
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);

    const client = try srv.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var cw_buf: [1024]u8 = undefined;
    var cw = client.writer(io, &cw_buf);
    try cw.interface.writeAll(request);
    try cw.interface.flush();
    try client.shutdown(io, .send); // "I'm done sending"

    const conn = try srv.accept(io);
    server.handleConnection(io, conn); // must close conn when done

    var cr_buf: [1024]u8 = undefined;
    var cr = client.reader(io, &cr_buf);
    const n = try cr.interface.readSliceShort(out); // reads until the server closes
    return out[0..n];
}

test "one GET /healthz gets exactly one 200" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip("GET /healthz HTTP/1.1\r\nHost: box\r\n\r\n", &out);
    try testing.expectEqualStrings(ok_response, got);
}

test "keep-alive: two requests on one connection get two responses, in order" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip(
        "GET /healthz HTTP/1.1\r\nHost: box\r\n\r\n" ++
            "GET /healthz HTTP/1.1\r\nHost: box\r\n\r\n",
        &out,
    );
    try testing.expectEqualStrings(ok_response ++ ok_response, got);
}

test "unknown path gets 404 and the connection stays usable" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip(
        "GET /nope HTTP/1.1\r\n\r\n" ++
            "GET /healthz HTTP/1.1\r\n\r\n",
        &out,
    );
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(std.mem.endsWith(u8, got, ok_response));
}

test "a body is consumed, so the next request starts in the right place" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip(
        "POST /healthz HTTP/1.1\r\nContent-Length: 2\r\n\r\nhi" ++
            "GET /healthz HTTP/1.1\r\n\r\n",
        &out,
    );
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 405 Method Not Allowed\r\n"));
    try testing.expect(std.mem.endsWith(u8, got, ok_response));
}

test "garbage gets 400, then the connection is closed" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip("GET\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 400 Bad Request\r\n"));
}

test "after a parse error, later requests on that connection are ignored" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip(
        "BREW /pot HTTP/1.1\r\n\r\n" ++
            "GET /healthz HTTP/1.1\r\n\r\n",
        &out,
    );
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 501 Not Implemented\r\n"));
    // We can't trust where a broken request ends, so we must not guess.
    try testing.expect(std.mem.indexOf(u8, got, "200 OK") == null);
}

test "a client that connects and says nothing gets nothing, and nothing crashes" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip("", &out);
    try testing.expectEqualStrings("", got);
}

test "a client that hangs up mid-request gets nothing" {
    var out: [1024]u8 = undefined;
    const got = try roundTrip("GET /healthz HTTP/1.1\r\nHo", &out);
    try testing.expectEqualStrings("", got);
}
