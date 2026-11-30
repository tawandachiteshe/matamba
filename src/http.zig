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

    const method_index = std.mem.findScalar(u8, line, ' ') orelse return ParseError.BadRequestLine;
    const method_buf = line[0..method_index];

    const method = std.meta.stringToEnum(Method, method_buf) orelse return ParseError.UnsupportedMethod;

    const target_index = std.mem.findScalarPos(u8, line, method_index + 1, ' ') orelse return ParseError.BadRequestLine;
    const target_buf = line[method_index + 1 .. target_index];

    if (!std.mem.startsWith(u8, target_buf, "/")) {
        return ParseError.BadRequestLine;
    }

    const http_version_buf = line[target_index + 1 ..];

    if (!std.mem.eql(u8, http_version_buf, "HTTP/1.1")) {
        return ParseError.UnsupportedVersion;
    }

    return RequestLine{ .method = method, .target = target_buf };
}

fn parseHeader(line: []const u8) ParseError!Header {
    const colon_index = std.mem.findScalar(u8, line, ':') orelse return ParseError.BadHeader;

    var name: []const u8 = line[0..colon_index];

    if (name.len == 0) {
        return ParseError.BadHeader;
    }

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

fn isDigit(buf: []const u8) bool {
    for (buf) |byte| {
        if (!std.ascii.isDigit(byte)) {
            return false;
        }
    }

    return true;
}

pub fn parse(buf: []const u8, headers_out: []Header, limits: Limits) ParseError!Result {
    var request_line_index: usize = std.mem.find(u8, buf, "\r\n") orelse return .incomplete;

    const request_line_and_headers_index = std.mem.find(u8, buf, "\r\n\r\n");
    const header_request_buf = if (request_line_and_headers_index) |index| buf[0..index] else buf;

    const request_line_buf = header_request_buf[0..request_line_index];

    if (header_request_buf.len > limits.max_header_bytes) {
        return ParseError.HeaderTooLarge;
    }

    const request_line = try parseRequestLine(request_line_buf);
    if (!(request_line_index == header_request_buf.len)) {
        request_line_index += 2;
    }

    const header_buf = header_request_buf[request_line_index..];

    var headers_list_buf = std.mem.splitSequence(u8, header_buf, "\r\n");

    var consumed = header_request_buf.len;

    if (request_line_and_headers_index) |_| {
        consumed += 4;
    } else {
        return .incomplete;
    }

    var header_count: usize = 0;
    var header_bytes: usize = 0;
    while (headers_list_buf.next()) |header_value| {
        if (header_value.len == 0) {
            break;
        }

        const parsed_header = try parseHeader(header_value);
        const single_header_len = parsed_header.name.len + parsed_header.value.len;

        if (header_count >= headers_out.len) {
            return ParseError.TooManyHeaders;
        }

        if (single_header_len > limits.max_header_bytes) {
            return ParseError.HeaderTooLarge;
        }

        if (header_bytes > limits.max_header_bytes) {
            return ParseError.HeaderTooLarge;
        }
        headers_out[header_count] = parsed_header;
        header_count += 1;

        header_bytes += single_header_len;
    }

    var request = Request{ .body = "", .method = request_line.method, .target = request_line.target, .headers = headers_out[0..header_count] };

    if (header(request, "Transfer-Encoding")) |_| return ParseError.UnsupportedTransferEncoding;

    if (request_line.method == Method.POST) {
        const content_len = header(request, "Content-Length") orelse return ParseError.LengthRequired;

        if (!isDigit(content_len)) {
            return ParseError.BadContentLength;
        }

        const body_content_len = std.fmt.parseUnsigned(usize, content_len, 10) catch return ParseError.BadContentLength;

        if (body_content_len > limits.max_body_bytes) {
            return ParseError.BodyTooLarge;
        }

        var body: []const u8 = if (request_line_and_headers_index) |index| buf[index + 4 ..] else "";

        if (body_content_len > body.len) {
            return .incomplete;
        }

        request.body = body[0..body_content_len];
        consumed += request.body.len;
    }

    return Result{ .done = Parsed{ .consumed = consumed, .request = request } };
}
pub fn header(req: Request, name: []const u8) ?[]const u8 {
    for (req.headers) |header_value| {
        if (std.ascii.eqlIgnoreCase(header_value.name, name)) {
            return header_value.value;
        }
    }

    return null;
}
