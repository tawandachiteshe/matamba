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
    var server = try Io.net.IpAddress.listen(&address, io, .{ .reuse_address = true });
    defer server.deinit(io);
    const stream = try server.accept(io);
    defer stream.close(io);

    const mb_limit = 1024 * 1024;
    const kb_limit = 1024 * 4;
    var read_buffer: [mb_limit]u8 = undefined;
    var write_buffer: [kb_limit]u8 = undefined;

    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);

    const reader = &stream_reader.interface;
    var writer = &stream_writer.interface;

    while (true) {
        const reader_buffered = reader.buffered();

        var headers: [16]http.Header = undefined;
        const result = try http.parse(reader_buffered, &headers, .{});

        switch (result) {
            .done => {
                std.debug.print("{any}", .{result.done});
                try writeResponse(writer, .{ .body = "ok", .status = 200 });
                try writer.flush();

                reader.toss(result.done.consumed);
            },
            .incomplete => {
                reader.fillMore() catch |e| {
                    std.debug.print("{s}", .{@errorName(e)});
                    break;
                };
            },
        }
    }
}

pub fn route(req: http.Request) Response {
    if (req.method != http.Method.GET) {
        return .{ .body = reason(405), .status = 405, .content_type = "text/plain" };
    }

    const search_url_index = std.mem.findScalar(u8, req.target, '?') orelse req.target.len;
    if (std.mem.eql(u8, "/healthz", req.target[0..search_url_index])) {
        return .{ .body = "ok", .status = 200, .content_type = "text/plain" };
    }

    return .{ .body = "not found", .status = 404, .content_type = "text/plain" };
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

    return .{ .body = "", .status = status, .content_type = "text/plain" };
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
        else => unreachable,
    };

    return reason_text;
}
pub fn writeResponse(w: *std.Io.Writer, res: Response) !void {
    try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ res.status, reason(res.status), res.content_type, res.body.len, res.body });
}
