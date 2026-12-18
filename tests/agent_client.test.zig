const std = @import("std");
const agent_client = @import("agent_client");
const protocol = @import("protocol");

const ResponseKind = enum {
    success,
    failure,
    mismatched_request_id,
    wrong_method,
    unknown_envelope_field,
    invalid_success_body,
    invalid_utf8,
    invalid_failure_code,
};

const FakeTransport = struct {
    secret: [protocol.secret_length]u8,
    request_ids: [8]u64 = undefined,
    request_count: usize = 0,
    response_id_delta: u64 = 0,
    response_kind: ResponseKind = .success,
    closed: bool = false,

    fn init(secret: [protocol.secret_length]u8) FakeTransport {
        return .{ .secret = secret };
    }

    fn interface(self: *FakeTransport) agent_client.Transport {
        return .{
            .context = self,
            .exchangeFn = exchange,
            .closeFn = close,
        };
    }

    fn exchange(context: *anyopaque, allocator: std.mem.Allocator, frame: []const u8) anyerror![]u8 {
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        var request = try protocol.decode(allocator, self.secret, frame);
        defer request.deinit();
        if (self.request_count == self.request_ids.len) return error.TooManyRequests;
        self.request_ids[self.request_count] = request.request_id;
        self.request_count += 1;

        const response_id = request.request_id +% self.response_id_delta;
        const outer_method: []const u8 = if (self.response_kind == .wrong_method) "event" else "response";
        const response_body = switch (self.response_kind) {
            .success, .wrong_method, .invalid_utf8 => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":true,\"body\":{{}}}}",
                .{response_id},
            ),
            .failure => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":false,\"error\":\"catalog_unavailable\"}}",
                .{response_id},
            ),
            .mismatched_request_id => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":true,\"body\":{{}}}}",
                .{response_id +% 1},
            ),
            .unknown_envelope_field => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":true,\"body\":{{}},\"extra\":true}}",
                .{response_id},
            ),
            .invalid_success_body => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":true,\"body\":",
                .{response_id},
            ),
            .invalid_failure_code => try std.fmt.allocPrint(
                allocator,
                "{{\"requestId\":{d},\"ok\":false,\"error\":\"CatalogUnavailable\"}}",
                .{response_id},
            ),
        };
        defer allocator.free(response_body);
        const response = try protocol.encode(allocator, self.secret, response_id, outer_method, response_body);
        if (self.response_kind == .invalid_utf8) response[4] = 0xff;
        return response;
    }

    fn close(context: *anyopaque) void {
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        self.closed = true;
    }
};

test "client correlates authenticated replies and increments request ids" {
    var fake = FakeTransport.init([_]u8{0x41} ** protocol.secret_length);
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    var first = try client.call("skills.list", "{}");
    defer first.deinit(std.testing.allocator);
    var second = try client.call("skills.list", "{}");
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), fake.request_count);
    try std.testing.expectEqual(@as(u64, 1), fake.request_ids[0]);
    try std.testing.expectEqual(@as(u64, 2), fake.request_ids[1]);
    try std.testing.expectEqualStrings("{}", first.success);
    try std.testing.expectEqualStrings("{}", second.success);
}

test "client returns a validated failure reply" {
    var fake = FakeTransport.init([_]u8{0x43} ** protocol.secret_length);
    fake.response_kind = .failure;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    var reply = try client.call("skills.list", "{}");
    defer reply.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("catalog_unavailable", reply.failure);
}

test "client rejects a response for another request and closes transport" {
    var fake = FakeTransport.init([_]u8{0x42} ** protocol.secret_length);
    fake.response_kind = .mismatched_request_id;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.ResponseMismatch, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects a non-response outer method and closes transport" {
    var fake = FakeTransport.init([_]u8{0x44} ** protocol.secret_length);
    fake.response_kind = .wrong_method;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidResponse, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects unknown response envelope fields and closes transport" {
    var fake = FakeTransport.init([_]u8{0x45} ** protocol.secret_length);
    fake.response_kind = .unknown_envelope_field;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidResponse, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects invalid success body JSON and closes transport" {
    var fake = FakeTransport.init([_]u8{0x46} ** protocol.secret_length);
    fake.response_kind = .invalid_success_body;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidResponse, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects invalid UTF-8 response frames and closes transport" {
    var fake = FakeTransport.init([_]u8{0x47} ** protocol.secret_length);
    fake.response_kind = .invalid_utf8;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidFrame, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects invalid failure codes and closes transport" {
    var fake = FakeTransport.init([_]u8{0x48} ** protocol.secret_length);
    fake.response_kind = .invalid_failure_code;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidResponse, client.call("skills.list", "{}"));
    try std.testing.expect(fake.closed);
}

test "client rejects request id exhaustion before exchange" {
    var fake = FakeTransport.init([_]u8{0x49} ** protocol.secret_length);
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();
    client.next_request_id = std.math.maxInt(u64);

    try std.testing.expectError(error.RequestIdExhausted, client.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 0), fake.request_count);
}

test "client closes transport when request frame encoding fails" {
    var fake = FakeTransport.init([_]u8{0x4a} ** protocol.secret_length);
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();

    try std.testing.expectError(error.InvalidMethod, client.call("skills list", "{}"));
    try std.testing.expect(fake.closed);
    try std.testing.expectEqual(@as(usize, 0), fake.request_count);
}

test "client deinit leaves the secret zeroed and is idempotent" {
    var fake = FakeTransport.init([_]u8{0x4b} ** protocol.secret_length);
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    const zero_secret = [_]u8{0} ** protocol.secret_length;

    client.deinit();
    try std.testing.expectEqualSlices(u8, &zero_secret, &client.secret);
    client.deinit();
    try std.testing.expectEqualSlices(u8, &zero_secret, &client.secret);
}
