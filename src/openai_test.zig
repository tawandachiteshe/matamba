// M3 test suite, part 1: the OpenAI request shape and SSE frames (no sockets).
// Put next to src/openai.zig and add `_ = @import("openai_test.zig");` to main's test block.
// Checked against the Zig 0.17.1 std source.
//
// You implement in src/openai.zig:
//
//     pub const Role = enum { system, user, assistant };
//     pub const Message = struct { role: Role, content: []const u8 };
//     pub const ChatRequest = struct {
//         model: []const u8,
//         messages: []const Message,
//         stream: bool = false,
//         max_tokens: ?u32 = null,
//         session_id: ?[]const u8 = null,
//     };
//     pub const ChatError = error{ BadJson, MissingModel, NoMessages, BadRole, OutOfMemory };
//     pub fn parseChatRequest(arena: std.mem.Allocator, body: []const u8) ChatError!ChatRequest
//
//     pub const FinishReason = enum { stop, length };
//
//     // One SSE payload, as structs. Copy these exactly: field order = JSON order.
//     pub const Delta = struct { content: ?[]const u8 = null };
//     pub const Choice = struct { index: u32 = 0, delta: Delta = .{}, finish_reason: ?FinishReason = null };
//     pub const Chunk = struct {
//         id: []const u8,
//         object: []const u8 = "chat.completion.chunk",
//         choices: []const Choice,
//     };
//
//     // Writes `data: ` + the chunk as JSON + `\n\n`. Null fields are left out,
//     // so an empty Delta prints as {}. (std.json.Stringify.value, emit_null_optional_fields)
//     pub fn writeChunk(w: *std.Io.Writer, chunk: Chunk) std.Io.Writer.Error!void
//
//     // Small helpers on top of writeChunk:
//     pub fn writeDelta(w: *std.Io.Writer, id: []const u8, text: []const u8) std.Io.Writer.Error!void
//     pub fn writeFinish(w: *std.Io.Writer, id: []const u8, reason: FinishReason) std.Io.Writer.Error!void
//     pub fn writeDone(w: *std.Io.Writer) std.Io.Writer.Error!void
//
// Heads-up: std.json can't parse straight into ChatRequest and still pass these
// tests, because a missing required field is just error.MissingField (it won't
// say which one). Parse into a private loose struct first, then validate:
//
//     const RawRequest = struct {
//         model: ?[]const u8 = null,
//         messages: ?[]const Message = null,
//         stream: bool = false,
//         max_tokens: ?u32 = null,
//         session_id: ?[]const u8 = null,
//     };
//
// Rules:
//   - Everything in the returned ChatRequest lives in `arena`. It must stay valid
//     after the caller frees or overwrites `body`.
//   - Unknown fields (temperature, top_p, ...) are ignored, like OpenAI does.
//   - Running out of memory is error.OutOfMemory, never error.BadJson.
//   - Every SSE event is `data: <payload>\n\n`. Text inside the JSON is escaped,
//     so a newline in a token can never end an event early.

const std = @import("std");
const testing = std.testing;
const openai = @import("openai.zig");

fn parse(arena: *std.heap.ArenaAllocator, body: []const u8) openai.ChatError!openai.ChatRequest {
    return openai.parseChatRequest(arena.allocator(), body);
}

// ---------------------------------------------------------------- parsing the request

test "minimal request gets the defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try parse(&arena,
        \\{"model":"fast","messages":[{"role":"user","content":"hi"}]}
    );
    try testing.expectEqualStrings("fast", r.model);
    try testing.expectEqual(@as(usize, 1), r.messages.len);
    try testing.expectEqual(openai.Role.user, r.messages[0].role);
    try testing.expectEqualStrings("hi", r.messages[0].content);
    try testing.expectEqual(false, r.stream);
    try testing.expectEqual(@as(?u32, null), r.max_tokens);
    try testing.expectEqual(@as(?[]const u8, null), r.session_id);
}

test "the spec's example request, with every field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try parse(&arena,
        \\{
        \\  "model": "fast",
        \\  "messages": [
        \\    {"role": "system", "content": "Be brief."},
        \\    {"role": "user", "content": "Summarise this invoice"},
        \\    {"role": "assistant", "content": "Sure."}
        \\  ],
        \\  "stream": true,
        \\  "max_tokens": 512,
        \\  "session_id": "crm-ticket-8812"
        \\}
    );
    try testing.expectEqualStrings("fast", r.model);
    try testing.expectEqual(@as(usize, 3), r.messages.len);
    try testing.expectEqual(openai.Role.system, r.messages[0].role);
    try testing.expectEqual(openai.Role.user, r.messages[1].role);
    try testing.expectEqual(openai.Role.assistant, r.messages[2].role);
    try testing.expectEqualStrings("Summarise this invoice", r.messages[1].content);
    try testing.expectEqual(true, r.stream);
    try testing.expectEqual(@as(?u32, 512), r.max_tokens);
    try testing.expectEqualStrings("crm-ticket-8812", r.session_id.?);
}

test "unknown fields are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try parse(&arena,
        \\{"model":"fast","temperature":0.2,"top_p":1,"user":"bob","n":1,
        \\ "messages":[{"role":"user","content":"hi","name":"bob"}]}
    );
    try testing.expectEqualStrings("fast", r.model);
    try testing.expectEqualStrings("hi", r.messages[0].content);
}

test "escapes in content are decoded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try parse(&arena,
        \\{"model":"fast","messages":[{"role":"user","content":"line1\nline2 \"quoted\" caf\u00e9"}]}
    );
    try testing.expectEqualStrings("line1\nline2 \"quoted\" café", r.messages[0].content);
}

test "the parsed request does not point into the body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // The body lives in a buffer the connection will reuse for the next request.
    const body = try testing.allocator.dupe(u8,
        \\{"model":"fast","session_id":"s-1","messages":[{"role":"user","content":"hello"}]}
    );
    const r = try parse(&arena, body);
    @memset(body, 'x');
    testing.allocator.free(body);

    try testing.expectEqualStrings("fast", r.model);
    try testing.expectEqualStrings("s-1", r.session_id.?);
    try testing.expectEqualStrings("hello", r.messages[0].content);
}

test "out of memory is reported as OutOfMemory, not BadJson" {
    try testing.expectError(error.OutOfMemory, openai.parseChatRequest(testing.failing_allocator,
        \\{"model":"fast","messages":[{"role":"user","content":"hi"}]}
    ));
}

const Case = struct { body: []const u8, err: openai.ChatError };

test "bad requests get a specific error" {
    const cases = [_]Case{
        // not JSON, or not the right shape
        .{ .body = "", .err = error.BadJson },
        .{ .body = "{", .err = error.BadJson },
        .{ .body = "[]", .err = error.BadJson },
        .{ .body = "null", .err = error.BadJson },
        .{ .body = "{\"model\":5,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.BadJson },
        .{ .body = "{\"model\":\"fast\",\"stream\":\"yes\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.BadJson },
        .{ .body = "{\"model\":\"fast\",\"max_tokens\":-1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.BadJson },
        .{ .body = "{\"model\":\"fast\",\"messages\":[{\"role\":\"user\"}]}", .err = error.BadJson },
        .{ .body = "{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]} trailing", .err = error.BadJson },
        // model
        .{ .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.MissingModel },
        .{ .body = "{\"model\":null,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.MissingModel },
        .{ .body = "{\"model\":\"\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .err = error.MissingModel },
        // messages
        .{ .body = "{\"model\":\"fast\"}", .err = error.NoMessages },
        .{ .body = "{\"model\":\"fast\",\"messages\":[]}", .err = error.NoMessages },
        // role
        .{ .body = "{\"model\":\"fast\",\"messages\":[{\"role\":\"robot\",\"content\":\"hi\"}]}", .err = error.BadRole },
        .{ .body = "{\"model\":\"fast\",\"messages\":[{\"role\":\"User\",\"content\":\"hi\"}]}", .err = error.BadRole },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        testing.expectError(c.err, parse(&arena, c.body)) catch |e| {
            std.debug.print("failing body: {s}\n", .{c.body});
            return e;
        };
    }
}

// ---------------------------------------------------------------- writing SSE frames

test "writeChunk: a hand-built chunk, exact bytes" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeChunk(&w, .{ .id = "chatcmpl-1", .choices = &.{.{ .delta = .{ .content = "The" } }} });
    try testing.expectEqualStrings(
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"The\"}}]}\n\n",
        w.buffered(),
    );
}

test "writeChunk: null fields are left out, so an empty delta is {}" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeChunk(&w, .{ .id = "c", .choices = &.{.{}} });
    try testing.expectEqualStrings(
        "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{}}]}\n\n",
        w.buffered(),
    );
}

test "writeChunk: several choices keep their order and index" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeChunk(&w, .{ .id = "c", .choices = &.{
        .{ .index = 0, .delta = .{ .content = "a" } },
        .{ .index = 1, .finish_reason = .length },
    } });
    try testing.expectEqualStrings(
        "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[" ++
            "{\"index\":0,\"delta\":{\"content\":\"a\"}}," ++
            "{\"index\":1,\"delta\":{},\"finish_reason\":\"length\"}" ++
            "]}\n\n",
        w.buffered(),
    );
}

test "one delta, exact bytes" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeDelta(&w, "chatcmpl-1", "The");
    try testing.expectEqualStrings(
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"The\"}}]}\n\n",
        w.buffered(),
    );
}

test "the id is the one you pass" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeDelta(&w, "chatcmpl-42", " world");
    try testing.expectEqualStrings(
        "data: {\"id\":\"chatcmpl-42\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\" world\"}}]}\n\n",
        w.buffered(),
    );
}

test "token text is JSON-escaped" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeDelta(&w, "c", "say \"hi\"\n\tback\\slash\x01");
    try testing.expectEqualStrings(
        "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":" ++
            "\"say \\\"hi\\\"\\n\\tback\\\\slash\\u0001\"" ++
            "}}]}\n\n",
        w.buffered(),
    );
}

test "non-ASCII text passes through as UTF-8" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeDelta(&w, "c", "café ✓");
    try testing.expectEqualStrings(
        "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"café ✓\"}}]}\n\n",
        w.buffered(),
    );
}

test "finish frames, exact bytes" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeFinish(&w, "chatcmpl-1", .stop);
    try testing.expectEqualStrings(
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
        w.buffered(),
    );

    w = .fixed(&buf);
    try openai.writeFinish(&w, "chatcmpl-1", .length);
    try testing.expectEqualStrings(
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n",
        w.buffered(),
    );
}

test "done frame, exact bytes" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try openai.writeDone(&w);
    try testing.expectEqualStrings("data: [DONE]\n\n", w.buffered());
}

test "a whole stream reads back as valid JSON, the way a client sees it" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const tokens = [_][]const u8{ "Hel", "lo", ",\n", " \"world\"", " ✓" };
    for (tokens) |t| try openai.writeDelta(&w, "chatcmpl-7", t);
    try openai.writeFinish(&w, "chatcmpl-7", .stop);
    try openai.writeDone(&w);

    // A client splits on the blank line, strips "data: ", and parses each payload.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var events: usize = 0;
    var saw_done = false;
    var saw_finish = false;

    const all = w.buffered();
    try testing.expect(std.mem.endsWith(u8, all, "\n\n"));
    var it = std.mem.splitSequence(u8, all[0 .. all.len - 2], "\n\n");
    while (it.next()) |event| {
        events += 1;
        try testing.expect(!saw_done); // nothing may come after [DONE]
        try testing.expect(std.mem.startsWith(u8, event, "data: "));
        try testing.expect(std.mem.indexOfScalar(u8, event, '\n') == null); // one line per event
        const payload = event["data: ".len..];
        if (std.mem.eql(u8, payload, "[DONE]")) {
            saw_done = true;
            continue;
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, payload, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("chatcmpl-7", obj.get("id").?.string);
        try testing.expectEqualStrings("chat.completion.chunk", obj.get("object").?.string);
        const choice = obj.get("choices").?.array.items[0].object;
        const delta = choice.get("delta").?.object;
        if (delta.get("content")) |c| {
            try testing.expect(!saw_finish);
            try text.appendSlice(testing.allocator, c.string);
        } else {
            try testing.expectEqualStrings("stop", choice.get("finish_reason").?.string);
            saw_finish = true;
        }
    }
    try testing.expectEqual(@as(usize, tokens.len + 2), events);
    try testing.expect(saw_finish);
    try testing.expect(saw_done);
    try testing.expectEqualStrings("Hello,\n \"world\" ✓", text.items);
}
