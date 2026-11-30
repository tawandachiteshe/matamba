// M2 test suite, part 3a: the connection limiter (pure, no sockets). Get this green before serve_multi_test.zig.
// Put next to src/server.zig and add `_ = @import("limiter_test.zig");` to main's test block.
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

// ---------------------------------------------------------------- the limiter on its own

test "limiter: fills up, refuses, frees a slot" {
    var lim: server.ConnLimiter = .init(2);
    try testing.expectEqual(@as(usize, 0), lim.active());
    try testing.expect(lim.tryAcquire());
    try testing.expect(lim.tryAcquire());
    try testing.expect(!lim.tryAcquire());
    try testing.expectEqual(@as(usize, 2), lim.active());
    lim.release();
    try testing.expectEqual(@as(usize, 1), lim.active());
    try testing.expect(lim.tryAcquire());
    try testing.expect(!lim.tryAcquire());
}

test "limiter: a cap of 0 refuses everything" {
    var lim: server.ConnLimiter = .init(0);
    try testing.expect(!lim.tryAcquire());
}

test "limiter: never lets more than max in, even with 8 threads hammering it" {
    const io = testing.io;
    const cap = 3;

    const Ctx = struct {
        lim: server.ConnLimiter = .init(cap),
        inside: std.atomic.Value(usize) = .init(0),
        most_inside: std.atomic.Value(usize) = .init(0),

        fn worker(ctx: *@This()) void {
            for (0..10_000) |_| {
                if (ctx.lim.tryAcquire()) {
                    const now = ctx.inside.fetchAdd(1, .seq_cst) + 1;
                    _ = ctx.most_inside.fetchMax(now, .seq_cst);
                    _ = ctx.inside.fetchSub(1, .seq_cst);
                    ctx.lim.release();
                }
            }
        }
    };

    var ctx: Ctx = .{};
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..8) |_| try group.concurrent(io, Ctx.worker, .{&ctx});
    try group.await(io);

    try testing.expect(ctx.most_inside.load(.seq_cst) <= cap);
    try testing.expectEqual(@as(usize, 0), ctx.lim.active());
}
