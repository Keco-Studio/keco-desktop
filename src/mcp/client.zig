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

pub const StdHttpExchange = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    storage: ?[]u8 = null,
    content_type: [128]u8 = undefined,
    content_type_len: usize = 0,
    session_id: [max_session_id_bytes]u8 = undefined,
    session_id_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) StdHttpExchange {
        return .{
            .allocator = allocator,
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *StdHttpExchange) void {
        self.clearStorage();
        self.client.deinit();
        self.* = undefined;
    }

    pub fn interface(self: *StdHttpExchange) Exchange {
        return .{ .context = self, .requestFn = request };
    }

    pub fn requestOptions(headers: []const std.http.Header) std.http.Client.RequestOptions {
        return .{
            .keep_alive = false,
            .redirect_behavior = .not_allowed,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
        };
    }

    pub fn requestHeaders(
        headers: *[5]std.http.Header,
        authorization_value: []const u8,
        session_id: ?[]const u8,
    ) []const std.http.Header {
        headers[0] = .{ .name = "authorization", .value = authorization_value };
        headers[1] = .{ .name = "content-type", .value = "application/json" };
        headers[2] = .{ .name = "accept", .value = "application/json, text/event-stream" };
        headers[3] = .{ .name = "MCP-Protocol-Version", .value = protocol_version };
        if (session_id) |value| {
            headers[4] = .{ .name = "MCP-Session-Id", .value = value };
            return headers;
        }
        return headers[0..4];
    }

    fn request(context: *anyopaque, request_value: Request) anyerror!Response {
        const self: *StdHttpExchange = @ptrCast(@alignCast(context));
        self.clearStorage();
        if (!std.mem.eql(u8, request_value.endpoint, endpoint)) return error.UntrustedMcpEndpoint;
        try validateSecret(request_value.access_token);
        if (request_value.body.len == 0 or request_value.body.len > 64 * 1024)
            return error.InvalidMcpRequest;
        if (request_value.session_id) |value| try validateSessionId(value);

        var authorization: [max_access_token_bytes + 7]u8 = undefined;
        defer std.crypto.secureZero(u8, &authorization);
        const authorization_value = try std.fmt.bufPrint(
            &authorization,
            "Bearer {s}",
            .{request_value.access_token},
        );
        var headers: [5]std.http.Header = undefined;
        const request_headers = requestHeaders(&headers, authorization_value, request_value.session_id);

        const uri = try std.Uri.parse(endpoint);
        var http_request = try self.client.request(.POST, uri, requestOptions(request_headers));
        defer http_request.deinit();
        http_request.transfer_encoding = .{ .content_length = request_value.body.len };
        var request_body = try http_request.sendBodyUnflushed(&.{});
        try request_body.writer.writeAll(request_value.body);
        try request_body.end();
        try http_request.connection.?.flush();

        var response_head_buffer: [16 * 1024]u8 = undefined;
        var response = try http_request.receiveHead(&response_head_buffer);
        if (response.head.content_encoding != .identity)
            return error.UnsupportedMcpResponse;
        const content_type = response.head.content_type orelse "";
        if (content_type.len > self.content_type.len) return error.InvalidMcpResponse;
        @memcpy(self.content_type[0..content_type.len], content_type);
        self.content_type_len = content_type.len;
        const response_session = findHeader(response.head.bytes, "mcp-session-id");
        if (response_session) |value| {
            try validateSessionId(value);
            @memcpy(self.session_id[0..value.len], value);
            self.session_id_len = value.len;
        }
        if (response.head.content_length) |length| {
            if (length > request_value.max_response_bytes) return error.McpResponseTooLarge;
        }

        const capacity = std.math.add(usize, request_value.max_response_bytes, 1) catch
            return error.McpResponseTooLarge;
        const storage = try self.allocator.alloc(u8, capacity);
        errdefer self.allocator.free(storage);
        var writer = std.Io.Writer.fixed(storage);
        var transfer_buffer: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        _ = reader.streamRemaining(&writer) catch |err| switch (err) {
            error.WriteFailed => return error.McpResponseTooLarge,
            error.ReadFailed => return response.bodyErr() orelse error.HttpRequestFailed,
        };
        const body_len = writer.buffered().len;
        if (body_len > request_value.max_response_bytes) return error.McpResponseTooLarge;
        self.storage = storage;
        return .{
            .status = response.head.status,
            .content_type = self.content_type[0..self.content_type_len],
            .session_id = if (response_session != null)
                self.session_id[0..self.session_id_len]
            else
                null,
            .body = storage[0..body_len],
        };
    }

    fn clearStorage(self: *StdHttpExchange) void {
        if (self.storage) |bytes| self.allocator.free(bytes);
        self.storage = null;
        self.content_type_len = 0;
        self.session_id_len = 0;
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
        !std.unicode.utf8ValidateSlice(value))
        return error.InvalidAccessToken;
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidAccessToken;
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

fn findHeader(head: []const u8, expected_name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], expected_name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}
