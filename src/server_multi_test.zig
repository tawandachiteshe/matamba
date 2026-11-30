// M2 test suite, part 3b: many clients at once, with a cap. Add this AFTER limiter_test.zig is green
// and serve exists: with a stub serve these tests hang (nothing answers the client).
// Put next to src/server.zig and add `_ = @import("serve_multi_test.zig");` to main's test block.
// Checked against the Zig 0.17.1 std source (Io.Group, Io.concurrent, std.atomic.Value).
//
// You implement in server.zig:
//
//     pub const ConnLimiter = struct {
//         pub fn init(max: usize) ConnLimiter
//         pub fn tryAcquire(self: *ConnLimiter) bool   // false when already at max
//         pub fn release(self: *ConnLimiter) void
//         pub fn active(self: *const ConnLimiter) usize
//     };
//     // Must be correct when many threads call it at once (std.atomic.Value).
//
//     pub const ServeOptions = struct {
//         max_connections: usize = 64,
//         max_accepts: ?usize = null, // test hook: stop after this many accepts, wait for handlers, return
//     };
//     pub fn serve(io: std.Io, server: *std.Io.net.Server, opts: ServeOptions) !void
//
// Rules for serve:
//   - accept in a loop; for each connection, tryAcquire IN THE ACCEPT LOOP (not in the task)
//   - got a slot: run handleConnection concurrently (an Io.Group), release the slot when it ends
//   - no slot: write a 503 response, flush, close, keep accepting
//   - one connection's problems never stop the loop
//
// If a test here HANGS instead of failing, that is the failure: something is
// still handling clients one at a time.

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

// ---------------------------------------------------------------- the real server

// Runs serve in the background. Wrapped so the Future has a simple void type.
// If a check in the test fails, the test cancels serve on the way out; that
// Canceled is expected and must not hide the real failure, so it is ignored.
fn runServe(io: Io, srv: *Io.net.Server, opts: server.ServeOptions) void {
    server.serve(io, srv, opts) catch |e| {
        if (e == error.Canceled) return;
        std.debug.panic("serve failed: {s}", .{@errorName(e)});
    };
}

fn sendAndRead(io: Io, stream: Io.net.Stream, request: []const u8, out: []u8) ![]const u8 {
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(request);
    try sw.interface.flush();
    try stream.shutdown(io, .send);

    var rbuf: [1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const n = try sr.interface.readSliceShort(out);
    return out[0..n];
}

test "a silent client does not block the next one" {
    const io = testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);

    var fut = try io.concurrent(runServe, .{ io, &srv, server.ServeOptions{ .max_connections = 4, .max_accepts = 2 } });
    defer fut.cancel(io);

    // A connects and says nothing.
    const a = try srv.socket.address.connect(io, .{ .mode = .stream });
    defer a.close(io);

    // B must still be served while A sits there.
    const b = try srv.socket.address.connect(io, .{ .mode = .stream });
    defer b.close(io);
    var out: [1024]u8 = undefined;
    const got = try sendAndRead(io, b, "GET /healthz HTTP/1.1\r\n\r\n", &out);
    try testing.expectEqualStrings(ok_response, got);

    // Now A leaves; serve has done its 2 accepts and returns.
    try a.shutdown(io, .send);
    fut.await(io);
}

test "over the cap gets 503, and the client holding the slot is still served" {
    const io = testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);

    var fut = try io.concurrent(runServe, .{ io, &srv, server.ServeOptions{ .max_connections = 1, .max_accepts = 2 } });
    defer fut.cancel(io);

    // A takes the only slot and holds it.
    const a = try srv.socket.address.connect(io, .{ .mode = .stream });
    defer a.close(io);

    // B is turned away. B sends nothing and just listens: if B had sent a
    // request, the server would close with B's bytes still unread, and TCP
    // then resets the connection (ReadFailed here) instead of a clean close.
    // Real servers fix that with a "lingering close"; that's hardening for later.
    const b = try srv.socket.address.connect(io, .{ .mode = .stream });
    defer b.close(io);
    var out_b: [1024]u8 = undefined;
    var rbuf_b: [1024]u8 = undefined;
    var sr_b = b.reader(io, &rbuf_b);
    const got_b = out_b[0..try sr_b.interface.readSliceShort(&out_b)];
    try testing.expect(std.mem.startsWith(u8, got_b, "HTTP/1.1 503 Service Unavailable\r\n"));

    // A was never disturbed.
    var out_a: [1024]u8 = undefined;
    const got_a = try sendAndRead(io, a, "GET /healthz HTTP/1.1\r\n\r\n", &out_a);
    try testing.expectEqualStrings(ok_response, got_a);

    fut.await(io);
}

test "503 has a reason phrase" {
    try testing.expectEqualStrings("Service Unavailable", server.reason(503));
}
