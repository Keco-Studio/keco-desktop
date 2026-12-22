const std = @import("std");

pub const endpoint = "https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp";
pub const protocol_version = "2025-06-18";
pub const max_response_bytes: usize = 256 * 1024;
pub const request_deadline_ms: u32 = 15_000;
const max_tools: usize = 1000;
const max_pages: usize = 32;
const max_cursor_bytes: usize = 128;
const max_session_id_bytes: usize = 256;
const max_access_token_bytes: usize = 2048;

pub const Request = struct {
    endpoint: []const u8 = endpoint,
    access_token: []const u8,
    session_id: ?[]const u8 = null,
    body: []const u8,
    max_response_bytes: usize = max_response_bytes,
    deadline_ms: u32 = request_deadline_ms,
};

pub const Response = struct {
    status: std.http.Status,
    content_type: []const u8,
    session_id: ?[]const u8 = null,
    body: []const u8,
};

pub const Exchange = struct {
    context: *anyopaque,
    requestFn: *const fn (*anyopaque, Request) anyerror!Response,

    fn request(self: Exchange, request_value: Request) !Response {
        return self.requestFn(self.context, request_value);
    }
};

pub const ProbeResult = struct { tool_count: u16 };

pub const Client = struct {
    allocator: std.mem.Allocator,
    exchange: Exchange,

    pub fn init(allocator: std.mem.Allocator, exchange: Exchange) Client {
        return .{ .allocator = allocator, .exchange = exchange };
    }

    pub fn probe(self: *Client, access_token: []const u8) !ProbeResult {
        try validateSecret(access_token);

        const initialize_body =
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{" ++
            "\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{}," ++
            "\"clientInfo\":{\"name\":\"Keco Desktop Agent\",\"version\":\"0.5.0\"}}}";
        const initialize_response = try self.exchange.request(.{
            .access_token = access_token,
            .body = initialize_body,
        });
        try validateResponseEnvelope(initialize_response, false);
        try validateInitialize(initialize_response.body);

        var session_storage: [max_session_id_bytes]u8 = undefined;
        const session_id: ?[]const u8 = if (initialize_response.session_id) |value| blk: {
            try validateSessionId(value);
            @memcpy(session_storage[0..value.len], value);
            break :blk session_storage[0..value.len];
        } else null;

        const initialized_response = try self.exchange.request(.{
            .access_token = access_token,
            .session_id = session_id,
            .body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        });
        try validateNotificationResponse(initialized_response);

        var cursor_storage: [max_pages][max_cursor_bytes]u8 = undefined;
        var cursor_lengths: [max_pages]u8 = [_]u8{0} ** max_pages;
        var cursor_count: usize = 0;
        var cursor: ?[]const u8 = null;
        var total: usize = 0;
        var page: usize = 0;
        var request_id: u32 = 2;

        while (page < max_pages) : (page += 1) {
            var request_buffer: [512]u8 = undefined;
            const body = try toolsListBody(request_id, cursor, &request_buffer);
            const response = try self.exchange.request(.{
                .access_token = access_token,
                .session_id = session_id,
                .body = body,
            });
            try validateResponseEnvelope(response, false);
            var parsed = try parseRpcResponse(self.allocator, response.body, request_id);
            defer parsed.deinit();

            const result = parsed.value.object.get("result") orelse return error.InvalidMcpResponse;
            if (result != .object) return error.InvalidMcpResponse;
            const tools = result.object.get("tools") orelse return error.InvalidMcpResponse;
            if (tools != .array) return error.InvalidMcpResponse;
            for (tools.array.items) |tool| {
                if (tool != .object) return error.InvalidMcpResponse;
                const name = tool.object.get("name") orelse return error.InvalidMcpResponse;
                if (name != .string or name.string.len == 0 or name.string.len > 256 or
                    !std.unicode.utf8ValidateSlice(name.string)) return error.InvalidMcpResponse;
                total = std.math.add(usize, total, 1) catch return error.TooManyMcpTools;
                if (total > max_tools) return error.TooManyMcpTools;
            }

            const next_value = result.object.get("nextCursor") orelse break;
            if (next_value != .string or next_value.string.len == 0 or
                next_value.string.len > max_cursor_bytes or !std.unicode.utf8ValidateSlice(next_value.string))
                return error.InvalidMcpResponse;
            if (page + 1 >= max_pages) return error.TooManyMcpPages;
            for (cursor_storage[0..cursor_count], cursor_lengths[0..cursor_count]) |known, length| {
                if (std.mem.eql(u8, known[0..length], next_value.string))
                    return error.InvalidMcpResponse;
            }
            @memcpy(cursor_storage[cursor_count][0..next_value.string.len], next_value.string);
            cursor_lengths[cursor_count] = @intCast(next_value.string.len);
            cursor = cursor_storage[cursor_count][0..next_value.string.len];
            cursor_count += 1;
            request_id = std.math.add(u32, request_id, 1) catch return error.TooManyMcpPages;
        }

        return .{ .tool_count = @intCast(total) };
    }
};

pub fn publicError(err: anyerror) []const u8 {
    return switch (err) {
        error.McpLoginRequired => "login_required",
        error.HttpRequestFailed, error.McpServiceUnavailable => "service_unavailable",
        error.NetworkUnreachable => "network_unavailable",
        else => "invalid_server_response",
    };
}

fn validateSecret(value: []const u8) !void {
    if (value.len == 0 or value.len > max_access_token_bytes or
        !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null)
        return error.InvalidAccessToken;
}

fn validateSessionId(value: []const u8) !void {
    if (value.len == 0 or value.len > max_session_id_bytes or !std.unicode.utf8ValidateSlice(value))
        return error.InvalidMcpResponse;
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidMcpResponse;
}

fn validateResponseEnvelope(response: Response, allow_empty: bool) !void {
    if (response.status == .unauthorized or response.status == .forbidden)
        return error.McpLoginRequired;
    if (response.status.class() != .success) return error.McpServiceUnavailable;
    if (response.body.len > max_response_bytes) return error.McpResponseTooLarge;
    if (response.body.len == 0) {
        if (allow_empty) return;
        return error.InvalidMcpResponse;
    }
    if (std.ascii.startsWithIgnoreCase(response.content_type, "text/event-stream"))
        return error.UnsupportedMcpResponse;
    if (!jsonContentType(response.content_type)) return error.UnsupportedMcpResponse;
}

fn validateNotificationResponse(response: Response) !void {
    try validateResponseEnvelope(response, true);
    if (response.body.len != 0) return error.InvalidMcpResponse;
}

fn jsonContentType(value: []const u8) bool {
    const expected = "application/json";
    if (!std.ascii.startsWithIgnoreCase(value, expected)) return false;
    return value.len == expected.len or value[expected.len] == ';';
}

fn validateInitialize(source: []const u8) !void {
    var parsed = try parseRpcResponse(std.heap.page_allocator, source, 1);
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return error.InvalidMcpResponse;
    if (result != .object) return error.InvalidMcpResponse;
    const version = result.object.get("protocolVersion") orelse return error.InvalidMcpResponse;
    const capabilities = result.object.get("capabilities") orelse return error.InvalidMcpResponse;
    const server_info = result.object.get("serverInfo") orelse return error.InvalidMcpResponse;
    if (version != .string or !std.mem.eql(u8, version.string, protocol_version) or
        capabilities != .object or server_info != .object) return error.InvalidMcpResponse;
}

fn parseRpcResponse(
    allocator: std.mem.Allocator,
    source: []const u8,
    expected_id: u32,
) !std.json.Parsed(std.json.Value) {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{
        .allocate = .alloc_always,
        .max_value_len = max_response_bytes,
    }) catch return error.InvalidMcpResponse;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMcpResponse;
    const object = parsed.value.object;
    const jsonrpc = object.get("jsonrpc") orelse return error.InvalidMcpResponse;
    const id = object.get("id") orelse return error.InvalidMcpResponse;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, "2.0") or
        id != .integer or id.integer != expected_id or object.contains("method") or
        object.contains("error") or !object.contains("result")) return error.InvalidMcpResponse;
    return parsed;
}

fn toolsListBody(id: u32, cursor: ?[]const u8, output: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{", .{id});
    if (cursor) |value| {
        try writer.writeAll("\"cursor\":");
        try std.json.Stringify.value(value, .{}, &writer);
    }
    try writer.writeAll("}}");
    return writer.buffered();
}
