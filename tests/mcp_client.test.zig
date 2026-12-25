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

test "HTTP requests deliver bearer and MCP headers to the server" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/functions/v1/mcp", .{listener.socket.address.getPort()});

    for ([_]?[]const u8{ null, "session-one" }) |session_id| {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
        defer client.deinit();
        const expected_headers = [_]std.http.Header{
            .{ .name = "authorization", .value = "Bearer regression-test-token" },
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "accept", .value = "application/json, text/event-stream" },
            .{ .name = "MCP-Protocol-Version", .value = "2025-06-18" },
            .{ .name = "MCP-Session-Id", .value = "session-one" },
        };
        var header_storage: [5]std.http.Header = undefined;
        const headers = subject.StdHttpExchange.requestHeaders(&header_storage, "Bearer regression-test-token", session_id);
        var outgoing = try client.request(.POST, try std.Uri.parse(url), subject.StdHttpExchange.requestOptions(headers));
        defer outgoing.deinit();
        var body = [_]u8{ '{', '}' };
        try outgoing.sendBodyComplete(&body);

        const stream = try listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var incoming = try server.receiveHead();
        try std.testing.expectEqual(.POST, incoming.head.method);
        try std.testing.expectEqualStrings("/functions/v1/mcp", incoming.head.target);
        var received: [5]bool = @splat(false);
        var iterator = incoming.iterateHeaders();
        while (iterator.next()) |header| {
            for (expected_headers, 0..) |expected, index| {
                if (std.ascii.eqlIgnoreCase(header.name, expected.name)) {
                    try std.testing.expectEqualStrings(expected.value, header.value);
                    received[index] = true;
                }
            }
        }
        try incoming.respond("{}", .{ .keep_alive = false });
        var response_buffer: [4096]u8 = undefined;
        const response = try outgoing.receiveHead(&response_buffer);
        try std.testing.expectEqual(.ok, response.head.status);
        for (received[0..headers.len]) |present| try std.testing.expect(present);
        try std.testing.expectEqual(session_id != null, received[4]);
    }
}

test "probe completes JSON HTTP handshake with both required Accept media types" {
    const LoopbackExchange = struct {
        io: std.Io,
        listener: *std.Io.net.Server,
        url: []const u8,
        calls: usize = 0,
        response_storage: [4096]u8 = undefined,

        fn request(context: *anyopaque, request_value: subject.Request) anyerror!subject.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = self.io };
            defer client.deinit();
            var authorization: [128]u8 = undefined;
            const bearer = try std.fmt.bufPrint(&authorization, "Bearer {s}", .{request_value.access_token});
            var header_storage: [5]std.http.Header = undefined;
            const headers = subject.StdHttpExchange.requestHeaders(&header_storage, bearer, request_value.session_id);
            var outgoing = try client.request(.POST, try std.Uri.parse(self.url), subject.StdHttpExchange.requestOptions(headers));
            defer outgoing.deinit();
            var body_storage: [4096]u8 = undefined;
            const body = body_storage[0..request_value.body.len];
            @memcpy(body, request_value.body);
            try outgoing.sendBodyComplete(body);

            const stream = try self.listener.accept(self.io);
            defer stream.close(self.io);
            var read_buffer: [4096]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &read_buffer);
            var writer = stream.writer(self.io, &write_buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var incoming = try server.receiveHead();
            var accepts_json = false;
            var accepts_events = false;
            var iterator = incoming.iterateHeaders();
            while (iterator.next()) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "accept")) continue;
                var media_types = std.mem.splitScalar(u8, header.value, ',');
                while (media_types.next()) |media_type| {
                    const value = std.mem.trim(u8, media_type, " \t");
                    accepts_json = accepts_json or std.mem.eql(u8, value, "application/json");
                    accepts_events = accepts_events or std.mem.eql(u8, value, "text/event-stream");
                }
            }
            var request_buffer: [4096]u8 = undefined;
            const request_reader = try incoming.readerExpectContinue(&request_buffer);
            const request_body = try request_reader.allocRemaining(std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(request_body);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request_body, .{});
            defer parsed.deinit();
            const methods = [_][]const u8{ "initialize", "notifications/initialized", "tools/list" };
            if (self.calls >= methods.len) return error.UnexpectedRequest;
            try std.testing.expectEqualStrings(methods[self.calls], parsed.value.object.get("method").?.string);
            const responses = [_][]const u8{
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"keco\",\"version\":\"1\"}}}",
                "",
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"diagnostic-tool\",\"inputSchema\":{\"type\":\"object\"}}]}}",
            };
            const accepted = accepts_json and accepts_events;
            try incoming.respond(if (accepted) responses[self.calls] else "Not Acceptable", .{
                .status = if (!accepted) .not_acceptable else if (self.calls == 1) .accepted else .ok,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
            self.calls += 1;
            var response_head_buffer: [4096]u8 = undefined;
            var response = try outgoing.receiveHead(&response_head_buffer);
            var transfer_buffer: [4096]u8 = undefined;
            var response_writer = std.Io.Writer.fixed(&self.response_storage);
            _ = try response.reader(&transfer_buffer).streamRemaining(&response_writer);
            return .{ .status = response.head.status, .content_type = "application/json", .body = response_writer.buffered() };
        }
    };
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/functions/v1/mcp", .{listener.socket.address.getPort()});
    var loopback = LoopbackExchange{ .io = io, .listener = &listener, .url = url };
    var client = subject.Client.init(std.testing.allocator, .{ .context = &loopback, .requestFn = LoopbackExchange.request });
    const result = try client.probe("regression-test-token");
    try std.testing.expectEqual(@as(u16, 1), result.tool_count);
    try std.testing.expectEqual(@as(usize, 3), loopback.calls);
}

test "HTTP request options never follow redirects carrying the bearer token" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/functions/v1/mcp", .{listener.socket.address.getPort()});
    const headers = [_]std.http.Header{
        .{ .name = "authorization", .value = "Bearer regression-test-token" },
    };
    const options = subject.StdHttpExchange.requestOptions(&headers);
    try std.testing.expectEqual(.not_allowed, options.redirect_behavior);
    try std.testing.expect(!options.keep_alive);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var outgoing = try client.request(.POST, try std.Uri.parse(url), options);
    defer outgoing.deinit();
    var body = [_]u8{ '{', '}' };
    try outgoing.sendBodyComplete(&body);

    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var incoming = try server.receiveHead();
    try incoming.respond("", .{
        .status = .temporary_redirect,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "location", .value = "http://127.0.0.1:1/must-not-receive-token" }},
    });
    var response_buffer: [4096]u8 = undefined;
    try std.testing.expectError(error.TooManyHttpRedirects, outgoing.receiveHead(&response_buffer));
}

test "HTTP exchange rejects noncanonical endpoints before opening a connection" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var exchange = subject.StdHttpExchange.init(std.testing.allocator, threaded.io());
    defer exchange.deinit();
    const transport = exchange.interface();
    for ([_][]const u8{
        "http://127.0.0.1:1/functions/v1/mcp",
        "https://evil.example/functions/v1/mcp",
        subject.endpoint ++ "/",
        subject.endpoint ++ "?redirect=1",
    }) |untrusted| {
        try std.testing.expectError(error.UntrustedMcpEndpoint, transport.requestFn(transport.context, .{
            .endpoint = untrusted,
            .access_token = "regression-test-token",
            .body = "{}",
        }));
    }
}

test "probe rejects control characters in bearer tokens before calling the transport" {
    const RejectingExchange = struct {
        calls: usize = 0,

        fn request(context: *anyopaque, _: subject.Request) anyerror!subject.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return error.UnexpectedRequest;
        }
    };
    var rejecting: RejectingExchange = .{};
    var client = subject.Client.init(std.testing.allocator, .{
        .context = &rejecting,
        .requestFn = RejectingExchange.request,
    });
    for ([_][]const u8{
        "token\r\nx-injected: value",
        "token\rvalue",
        "token\nvalue",
        "token\tvalue",
        "token\x1fvalue",
        "token\x7fvalue",
        "token\x00value",
    }) |invalid_token| {
        try std.testing.expectError(error.InvalidAccessToken, client.probe(invalid_token));
    }
    try std.testing.expectEqual(@as(usize, 0), rejecting.calls);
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
