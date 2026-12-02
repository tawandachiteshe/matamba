const std = @import("std");

const ParserError = std.json.ParseFromValueError;

pub const Role = enum { system, user, assistant };
pub const Message = struct { role: Role, content: []const u8 };
pub const ChatRequest = struct {
    model: []const u8,
    messages: []const Message,
    stream: bool = false,
    max_tokens: ?u32 = null,
    session_id: ?[]const u8 = null,
};

pub const FinishReason = enum { stop, length };
pub const Delta = struct { content: ?[]const u8 = null };
pub const Choice = struct { index: u32 = 0, delta: Delta = .{}, finish_reason: ?FinishReason = null };
pub const Chunk = struct {
    id: []const u8,
    object: []const u8 = "chat.completion.chunk",
    choices: []const Choice,
};

pub const ChatError = error{ BadJson, MissingModel, NoMessages, BadRole, OutOfMemory };

const RawRequest = struct {
    model: ?[]const u8 = null,
    messages: ?[]const Message = null,
    stream: bool = false,
    max_tokens: ?u32 = null,
    session_id: ?[]const u8 = null,
};

pub fn parseChatRequest(arena: std.mem.Allocator, body: []const u8) ChatError!ChatRequest {
    const result = std.json.parseFromSlice(RawRequest, arena, body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch |e| {
        switch (e) {
            ParserError.OutOfMemory => return ChatError.OutOfMemory,
            ParserError.InvalidEnumTag => return ChatError.BadRole,
            else => return ChatError.BadJson,
        }
    };

    defer result.deinit();

    const chat_req = result.value;

    const model_name = chat_req.model orelse return ChatError.MissingModel;

    if (model_name.len == 0) return ChatError.MissingModel;

    const messages = chat_req.messages orelse return ChatError.NoMessages;

    if (messages.len == 0) return ChatError.NoMessages;

    return ChatRequest{ .model = model_name, .messages = messages, .stream = chat_req.stream, .max_tokens = chat_req.max_tokens, .session_id = chat_req.session_id };
}

pub fn writeChunk(w: *std.Io.Writer, chunk: Chunk) std.Io.Writer.Error!void {
    try w.writeAll("data: ");
    try std.json.Stringify.value(chunk, .{
        .emit_null_optional_fields = false,
        .whitespace = .minified,
    }, w);
    try w.writeAll("\n\n");
}

pub fn writeDelta(w: *std.Io.Writer, id: []const u8, text: []const u8) std.Io.Writer.Error!void {
    const chunk: Chunk = .{ .id = id, .choices = &[_]Choice{.{ .delta = .{ .content = text } }} };
    try w.writeAll("data: ");
    try std.json.Stringify.value(chunk, .{
        .emit_null_optional_fields = false,
        .whitespace = .minified,
    }, w);
    try w.writeAll("\n\n");
}

pub fn writeFinish(w: *std.Io.Writer, id: []const u8, reason: FinishReason) std.Io.Writer.Error!void {
    const chunk: Chunk = .{ .id = id, .choices = &[_]Choice{.{ .delta = .{}, .finish_reason = reason }} };
    try w.writeAll("data: ");
    try std.json.Stringify.value(chunk, .{
        .emit_null_optional_fields = false,
        .whitespace = .minified,
    }, w);
    try w.writeAll("\n\n");
}
pub fn writeDone(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("data: [DONE]\n\n");
}
