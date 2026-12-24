const std = @import("std");
const subject = @import("mcp_client");

const FakeExchange = struct {
    responses: []const subject.Response,
    calls: usize = 0,
    methods: [8]Method = undefined,
    has_expected_session: [8]bool = [_]bool{false} ** 8,

    const Method = enum { initialize, initialized, tools_list };

    fn interface(self: *FakeExchange) subject.Exchange {
        return .{ .context = self, .requestFn = request };
    }

    fn request(context: *anyopaque, request_value: subject.Request) anyerror!subject.Response {
        const self: *FakeExchange = @ptrCast(@alignCast(context));
        if (self.calls >= self.responses.len or self.calls >= self.methods.len)
            return error.UnexpectedRequest;
        try std.testing.expectEqualStrings(subject.endpoint, request_value.endpoint);
        try std.testing.expectEqualStrings("secret-access-token", request_value.access_token);
        try std.testing.expectEqual(subject.max_response_bytes, request_value.max_response_bytes);
        try std.testing.expectEqual(subject.request_deadline_ms, request_value.deadline_ms);
        self.has_expected_session[self.calls] = if (self.calls == 0)
            request_value.session_id == null
        else if (request_value.session_id) |value|
            std.mem.eql(u8, value, "session-one")
        else
            false;

        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request_value.body, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        const method = object.get("method") orelse return error.MissingMethod;
        if (std.mem.eql(u8, method.string, "initialize")) {
            self.methods[self.calls] = .initialize;
        } else if (std.mem.eql(u8, method.string, "notifications/initialized")) {
            self.methods[self.calls] = .initialized;
        } else if (std.mem.eql(u8, method.string, "tools/list")) {
            self.methods[self.calls] = .tools_list;
        } else return error.UnexpectedMethod;

        const response = self.responses[self.calls];
        self.calls += 1;
        return response;
    }
};

fn json(body: []const u8) subject.Response {
    return .{ .status = .ok, .content_type = "application/json", .body = body };
}

test "probe initializes notifies and counts every tools page" {
    const responses = [_]subject.Response{
        .{
            .status = .ok,
            .content_type = "application/json; charset=utf-8",
            .session_id = "session-one",
            .body =
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"keco","version":"1"}}}
            ,
        },
        .{ .status = .accepted, .content_type = "", .body = "" },
        json(
            \\{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"projects.list","inputSchema":{"type":"object"}},{"name":"documents.read","inputSchema":{"type":"object"}}],"nextCursor":"page-two"}}
        ),
        json(
            \\{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"tables.read","inputSchema":{"type":"object"}}]}}
        ),
    };
    var fake = FakeExchange{ .responses = &responses };
    var client = subject.Client.init(std.testing.allocator, fake.interface());
    const result = try client.probe("secret-access-token");

    try std.testing.expectEqual(@as(u16, 3), result.tool_count);
    try std.testing.expectEqual(@as(usize, 4), fake.calls);
    try std.testing.expectEqual(FakeExchange.Method.initialize, fake.methods[0]);
    try std.testing.expectEqual(FakeExchange.Method.initialized, fake.methods[1]);
    try std.testing.expectEqual(FakeExchange.Method.tools_list, fake.methods[2]);
    try std.testing.expectEqual(FakeExchange.Method.tools_list, fake.methods[3]);
    try std.testing.expect(fake.has_expected_session[0]);
    try std.testing.expect(fake.has_expected_session[1]);
    try std.testing.expect(fake.has_expected_session[3]);
}

test "probe rejects mismatched ids pagination loops and unexpected server requests" {
    const initialize = json(
        \\{"jsonrpc":"2.0","id":99,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"keco","version":"1"}}}
    );
    var bad_id_fake = FakeExchange{ .responses = &.{initialize} };
    var bad_id_client = subject.Client.init(std.testing.allocator, bad_id_fake.interface());
    try std.testing.expectError(error.InvalidMcpResponse, bad_id_client.probe("secret-access-token"));

    const loop_responses = [_]subject.Response{
        json(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"keco","version":"1"}}}
        ),
        .{ .status = .accepted, .content_type = "", .body = "" },
        json("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[],\"nextCursor\":\"same\"}}"),
        json("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"tools\":[],\"nextCursor\":\"same\"}}"),
    };
    var loop_fake = FakeExchange{ .responses = &loop_responses };
    var loop_client = subject.Client.init(std.testing.allocator, loop_fake.interface());
    try std.testing.expectError(error.InvalidMcpResponse, loop_client.probe("secret-access-token"));

    const request_response = json(
        \\{"jsonrpc":"2.0","method":"tools/call","params":{"name":"danger"}}
    );
    var request_fake = FakeExchange{ .responses = &.{request_response} };
    var request_client = subject.Client.init(std.testing.allocator, request_fake.interface());
    try std.testing.expectError(error.InvalidMcpResponse, request_client.probe("secret-access-token"));
}

test "probe enforces HTTP content and response bounds without leaking the token" {
    var oversized: [subject.max_response_bytes + 1]u8 = undefined;
    @memset(&oversized, 'x');
    const invalid_responses = [_]subject.Response{
        .{ .status = .unauthorized, .content_type = "application/json", .body = "secret-access-token" },
        .{ .status = .ok, .content_type = "text/event-stream", .body = "data: {}" },
        .{ .status = .ok, .content_type = "application/json", .body = &oversized },
    };
    const expected = [_]anyerror{ error.McpLoginRequired, error.UnsupportedMcpResponse, error.McpResponseTooLarge };
    for (invalid_responses, expected) |response, expected_error| {
        var fake = FakeExchange{ .responses = &.{response} };
        var client = subject.Client.init(std.testing.allocator, fake.interface());
        try std.testing.expectError(expected_error, client.probe("secret-access-token"));
    }
    try std.testing.expectEqualStrings("login_required", subject.publicError(error.McpLoginRequired));
    try std.testing.expectEqualStrings("invalid_server_response", subject.publicError(error.InvalidMcpResponse));
    try std.testing.expectEqualStrings("service_unavailable", subject.publicError(error.HttpRequestFailed));
}
