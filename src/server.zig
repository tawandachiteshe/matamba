const std = @import("std");
const cfg = @import("config.zig");
const http = @import("http.zig");
const Io = std.Io;

pub const Response = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "text/plain",
};

pub fn create(io: Io, config: cfg.Config) !void {
    const address = try Io.net.IpAddress.parseIp4(config.listen.host, config.listen.port);
    var server = try Io.net.IpAddress.listen(&address, io, .{ .reuse_address = true, .kernel_backlog = 1024 });
    defer server.deinit(io);

    try serve(io, &server, .{
        .max_connections = 1024,
    });
}

pub fn handleConnection(io: std.Io, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    const mb_limit = 1024 * 1024;
    var read_buffer: [mb_limit]u8 = undefined;

    const kb_limit = 1024 * 4;
    var write_buffer: [kb_limit]u8 = undefined;

    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);

    const reader = &stream_reader.interface;
    const writer = &stream_writer.interface;

    while (true) {
        const reader_buffered = reader.buffered();

        var headers: [16]http.Header = undefined;
        const result = http.parse(reader_buffered, &headers, .{}) catch |e| {
            std.log.info("{s} \n", .{@errorName(e)});
            writeResponse(writer, errorResponse(e)) catch return;
            return;
        };

        switch (result) {
            .done => {
                const req = result.done.request;
                writeResponse(writer, route(req)) catch |err| {
                    std.log.err("Failed to write response: {s}", .{@errorName(err)});
                };

                reader.toss(result.done.consumed);
            },
            .incomplete => {
                reader.fillMore() catch {
                    break;
                };
            },
        }
    }
}

pub fn route(req: http.Request) Response {
    if (req.method != http.Method.GET) {
        return .{ .body = "", .status = 405, .content_type = "text/plain" };
    }

    const search_url_index = std.mem.findScalar(u8, req.target, '?') orelse req.target.len;
    if (std.mem.eql(u8, "/healthz", req.target[0..search_url_index])) {
        return .{ .body = "ok", .status = 200, .content_type = "text/plain" };
    }

    return .{ .body = "", .status = 404, .content_type = "text/plain" };
}
pub fn errorResponse(err: http.ParseError) Response {
    const status: u16 = switch (err) {
        http.ParseError.BadRequestLine => 400,
        http.ParseError.BadHeader => 400,
        http.ParseError.BadContentLength => 400,
        http.ParseError.TooManyHeaders => 431,
        http.ParseError.HeaderTooLarge => 431,
        http.ParseError.LengthRequired => 411,
        http.ParseError.BodyTooLarge => 413,
        http.ParseError.UnsupportedMethod => 501,
        http.ParseError.UnsupportedTransferEncoding => 501,
        http.ParseError.UnsupportedVersion => 505,
    };

    return .{ .body = "", .status = status, .content_type = "" };
}
pub fn reason(status: u16) []const u8 {
    const reason_text: []const u8 = switch (status) {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Content Too Large",
        431 => "Request Header Fields Too Large",
        501 => "Not Implemented",
        505 => "HTTP Version Not Supported",
        503 => "Service Unavailable",
        else => unreachable,
    };

    return reason_text;
}
pub fn writeResponse(w: *std.Io.Writer, res: Response) !void {
    try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ res.status, reason(res.status), res.content_type, res.body.len, res.body });
    w.flush() catch |err| {
        std.log.err("Failed to flush writer: {s}", .{@errorName(err)});
    };
}

pub const ConnLimiter = struct {
    count: std.atomic.Value(usize),
    max_connections: usize,

    pub fn init(max: usize) ConnLimiter {
        return .{ .count = std.atomic.Value(usize).init(0), .max_connections = max };
    }

    pub fn tryAcquire(self: *ConnLimiter) bool {
        const current = active(self);
        if (current < self.max_connections) {
            _ = self.count.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) orelse return true;
        }

        return false;
    }

    pub fn release(self: *ConnLimiter) void {
        _ = self.count.fetchSub(1, .release);
    }
    pub fn active(self: *const ConnLimiter) usize {
        return self.count.load(.acquire);
    }
};

pub const ServeOptions = struct {
    max_connections: usize = 64,
    max_accepts: ?usize = null, // test hook: stop after N accepts, wait for handlers, return
};

fn writeErrResponse(io: std.Io, stream: std.Io.net.Stream) !void {
    defer stream.close(io);
    const kb_limit = 1024 * 4;
    var write_buffer: [kb_limit]u8 = undefined;
    var stream_writer = stream.writer(io, &write_buffer);
    const writer = &stream_writer.interface;
    try writeResponse(writer, .{ .body = "", .status = 503 });
    try writer.flush();
}

fn worker(io: std.Io, stream: std.Io.net.Stream, limiter: *ConnLimiter) void {
    defer limiter.release();

    handleConnection(io, stream);
}
pub fn serve(io: std.Io, server: *std.Io.net.Server, opts: ServeOptions) !void {
    var limiter = ConnLimiter.init(opts.max_connections);

    var group = std.Io.Group.init;
    defer group.cancel(io);

    var accepted: usize = 0;
    while (true) {
        const stream = try server.accept(io);
        if (limiter.tryAcquire()) {
            try group.concurrent(io, worker, .{ io, stream, &limiter });
        } else {
            writeErrResponse(io, stream) catch |e| std.debug.print("{s} \n", .{@errorName(e)});
        }

        accepted += 1;
        if (opts.max_accepts) |max| {
            if (accepted == max) break;
        }
    }

    try group.await(io);
}
