const std = @import("std");

pub const Method = enum { GET, POST, DELETE };

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct { method: Method, target: []const u8, headers: []const Header, body: []const u8 };

pub const Limits = struct { max_header_bytes: usize = 8 * 1024, max_body_bytes: usize = 1024 * 1024 };

pub const Parsed = struct { request: Request, consumed: usize };

pub const Result = union(enum) { incomplete, done: Parsed };

pub const ParseError = error{ BadRequestLine, UnsupportedMethod, UnsupportedVersion, BadHeader, HeaderTooLarge, TooManyHeaders, LengthRequired, BadContentLength, BodyTooLarge, UnsupportedTransferEncoding };

const RequestLine = struct { method: Method, target: []const u8 };

fn parseRequestLine(line: []const u8) ParseError!RequestLine {
    const sp_count = std.mem.countScalar(u8, line, ' ');

    if (sp_count != 2) {
        return ParseError.BadRequestLine;
    }
    var req_it = std.mem.splitScalar(u8, line, ' ');
    var target: []const u8 = undefined;
    var method: ?Method = null;

    var count: usize = 0;
    const RequestLinePart = enum(usize) { METHOD, TARGET, VERSION };
    while (req_it.next()) |part| {
        const typePart: RequestLinePart = @fromBackingInt(@intCast(count));
        switch (typePart) {
            RequestLinePart.METHOD => {
                method = std.meta.stringToEnum(Method, part);
                if (method == null) {
                    return ParseError.UnsupportedMethod;
                }
            },
            RequestLinePart.TARGET => {
                const start_with_slash = std.mem.startsWith(u8, part, "/");

                if (!start_with_slash) {
                    return ParseError.BadRequestLine;
                } else {
                    target = part;
                }
            },
            RequestLinePart.VERSION => {
                if (!std.mem.eql(u8, part, "HTTP/1.1")) {
                    return ParseError.UnsupportedVersion;
                }
            },
        }

        count += 1;
    }

    return RequestLine{ .method = method orelse Method.GET, .target = target };
}

fn parseHeader(line: []const u8) ParseError!Header {
    const colon_index = std.mem.indexOfScalar(u8, line, ':') orelse return ParseError.BadHeader;

    var name: []const u8 = line[0..colon_index];
    if (std.mem.countScalar(u8, name, ' ') > 0) {
        return ParseError.BadHeader;
    }
    var value: []const u8 = line[colon_index + 1 ..];
    value = std.mem.trim(u8, value, " \t");
    if (std.mem.eql(u8, name, "Content-Length")) {
        if (value.len == 0) {
            return ParseError.BadContentLength;
        }

        _ = std.fmt.parseUnsigned(usize, value, 10) catch return ParseError.BadContentLength;
    }

    name = std.mem.trim(u8, name, "\n");

    return Header{ .name = name, .value = value };
}

pub fn parse(buf: []const u8, headers_out: []Header, limits: Limits) ParseError!Result {
    const request_line_and_headers_index = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .incomplete;
    const header_request_buf = buf[0..request_line_and_headers_index];

    const body = buf[request_line_and_headers_index + 4 ..];

    const request_line_index = std.mem.indexOf(u8, buf, "\r\n") orelse return ParseError.BadRequestLine;
    const request_line_buf = header_request_buf[0..request_line_index];

    if (request_line_index == header_request_buf.len) {
        return .incomplete;
    }

    const header_buf = header_request_buf[request_line_index + 2 ..];

    const request_line = try parseRequestLine(request_line_buf);

    var headers_list_buf = std.mem.splitSequence(u8, header_buf, "\r\n");

    var header_count: usize = 0;
    while (headers_list_buf.next()) |header_value| {
        const parsed_header = try parseHeader(header_value);

        if (header_count >= headers_out.len) {
            return ParseError.TooManyHeaders;
        }

        headers_out[header_count] = parsed_header;
        header_count += 1;
    }

    if (body.len > limits.max_body_bytes) {
        return ParseError.BodyTooLarge;
    }

    var request = Request{ .body = "", .method = request_line.method, .target = request_line.target, .headers = headers_out[0..header_count] };
    const body_content_len = std.fmt.parseUnsigned(usize, header(request, "Content-Length") orelse "0", 10) catch return .incomplete;

    if (body_content_len > body.len) {
        return ParseError.BodyTooLarge;
    }

    request.body = body[0..body_content_len];

    return Result{ .done = Parsed{ .consumed = header_request_buf.len + body.len + 4, .request = request } };
}
pub fn header(req: Request, name: []const u8) ?[]const u8 {
    for (req.headers) |header_value| {
        var buf_req_name: [64]u8 = undefined;
        var buf_name: [64]u8 = undefined;
        const req_header_name = std.ascii.lowerString(&buf_req_name, header_value.name);
        const header_name = std.ascii.lowerString(&buf_name, name);

        if (std.mem.eql(u8, req_header_name, header_name)) {
            return header_value.value;
        }
    }

    return null;
}
