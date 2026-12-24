const std = @import("std");
const host = @import("host");
const protocol = @import("protocol");

const secret = [_]u8{0x5a} ** protocol.secret_length;

const FakeService = struct {
    recovered: bool = false,
    calls: usize = 0,
    fail_recovery: bool = false,
    dispatch_error: ?anyerror = null,

    fn interface(self: *FakeService) host.SkillService {
        return .{ .context = self, .recoverFn = recover, .dispatchFn = dispatch };
    }

    fn recover(context: *anyopaque) anyerror!void {
        const self: *FakeService = @ptrCast(@alignCast(context));
        if (self.fail_recovery) return error.RecoveryRequired;
        self.recovered = true;
    }

    fn dispatch(context: *anyopaque, method: host.Method, body: []const u8) anyerror![]const u8 {
        const self: *FakeService = @ptrCast(@alignCast(context));
        if (!self.recovered) return error.DispatchedBeforeRecovery;
        if (self.dispatch_error) |err| return err;
        self.calls += 1;
        return switch (method) {
            .skills_list => if (std.mem.eql(u8, body, "{}")) "{\"skills\":[]}" else error.InvalidRequest,
            else => "{}",
        };
    }
};

test "host refuses requests until startup recovery succeeds" {
    var service = FakeService{ .fail_recovery = true };
    var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
    defer subject.deinit();
    try std.testing.expectError(error.RecoveryRequired, subject.start());

    const frame = try protocol.encode(std.testing.allocator, secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(frame);
    try std.testing.expectError(error.AgentUnavailable, subject.handle(frame, 0));
    try std.testing.expectEqual(@as(usize, 0), service.calls);
}

test "host recovers before dispatching one authenticated fixed method" {
    var service = FakeService{};
    var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
    defer subject.deinit();
    try subject.start();

    const frame = try protocol.encode(std.testing.allocator, secret, 7, "skills.list", "{}");
    defer std.testing.allocator.free(frame);
    const response = try subject.handle(frame, 0);
    defer std.testing.allocator.free(response);
    var decoded_response = try protocol.decode(std.testing.allocator, secret, response);
    defer decoded_response.deinit();
    try std.testing.expect(service.recovered);
    try std.testing.expectEqual(@as(usize, 1), service.calls);
    try std.testing.expectEqual(@as(u64, 7), decoded_response.request_id);
    try std.testing.expectEqualStrings("response", decoded_response.method);
    try std.testing.expectEqualStrings(
        "{\"requestId\":7,\"ok\":true,\"body\":{\"skills\":[]}}",
        decoded_response.body,
    );
}

test "host rejects methods outside the closed skills surface" {
    var service = FakeService{};
    var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
    defer subject.deinit();
    try subject.start();
    const frame = try protocol.encode(std.testing.allocator, secret, 2, "shell.exec", "{}");
    defer std.testing.allocator.free(frame);
    try std.testing.expectError(error.UnknownMethod, subject.handle(frame, 0));
    try std.testing.expectEqual(@as(usize, 0), service.calls);
}

test "host maps internal failures to stable sanitized codes" {
    var service = FakeService{ .dispatch_error = error.DiskFull };
    var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
    defer subject.deinit();
    try subject.start();
    const frame = try protocol.encode(std.testing.allocator, secret, 3, "skills.list", "{}");
    defer std.testing.allocator.free(frame);
    const response = try subject.handle(frame, 0);
    defer std.testing.allocator.free(response);
    var decoded_response = try protocol.decode(std.testing.allocator, secret, response);
    defer decoded_response.deinit();
    try std.testing.expectEqualStrings(
        "{\"requestId\":3,\"ok\":false,\"error\":\"disk_full\"}",
        decoded_response.body,
    );
    try protocol.assertSanitized(decoded_response.body);
}

test "host maps real catalog and package failures to stable public codes" {
    const cases = [_]struct { err: anyerror, code: []const u8 }{
        .{ .err = error.HttpStatusRejected, .code = "catalog_unavailable" },
        .{ .err = error.ResponseTooLarge, .code = "catalog_unavailable" },
        .{ .err = error.InvalidCatalogSignature, .code = "invalid_signature" },
        .{ .err = error.InvalidPackageSignature, .code = "invalid_signature" },
        .{ .err = error.CatalogEquivocation, .code = "catalog_replayed" },
        .{ .err = error.FileDigestMismatch, .code = "invalid_package" },
    };
    for (cases, 0..) |case, index| {
        var service = FakeService{ .dispatch_error = case.err };
        var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
        defer subject.deinit();
        try subject.start();
        const request_id: u64 = @intCast(index + 20);
        const frame = try protocol.encode(std.testing.allocator, secret, request_id, "skills.refresh", "{}");
        defer std.testing.allocator.free(frame);
        const response = try subject.handle(frame, 0);
        defer std.testing.allocator.free(response);
        var decoded = try protocol.decode(std.testing.allocator, secret, response);
        defer decoded.deinit();
        var expected_buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(
            &expected_buffer,
            "{{\"requestId\":{d},\"ok\":false,\"error\":\"{s}\"}}",
            .{ request_id, case.code },
        );
        try std.testing.expectEqualStrings(expected, decoded.body);
    }
}

test "all documented skills methods are closed enum values" {
    inline for (.{
        "skills.list",
        "skills.refresh",
        "skills.prepare_install",
        "skills.prepare_upgrade",
        "skills.approve",
        "skills.cancel",
        "skills.set_enabled",
        "skills.uninstall",
    }) |name| {
        try std.testing.expect(host.Method.parse(name) != null);
    }
    try std.testing.expect(host.Method.parse("skills.read_file") == null);
}

test "host exposes only the three closed MCP methods" {
    try std.testing.expectEqual(host.Method.mcp_probe, host.Method.parse("mcp.probe").?);
    try std.testing.expectEqual(host.Method.mcp_status, host.Method.parse("mcp.status").?);
    try std.testing.expectEqual(host.Method.mcp_disconnect, host.Method.parse("mcp.disconnect").?);
    try std.testing.expect(host.Method.parse("mcp.tools_call") == null);
    try std.testing.expect(host.Method.parse("mcp.connect_remote") == null);
}

test "host rejects an expired native approval before installer dispatch" {
    var service = FakeService{};
    var subject = host.KecoAgent.init(std.testing.allocator, secret, service.interface());
    defer subject.deinit();
    try subject.start();
    const body =
        \\{"operationId":"0123456789abcdef0123456789abcdef","manifestDigest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","expiresAtNs":999}
    ;
    const frame = try protocol.encode(std.testing.allocator, secret, 9, "skills.approve", body);
    defer std.testing.allocator.free(frame);
    const response = try subject.handle(frame, 1000);
    defer std.testing.allocator.free(response);
    var decoded_response = try protocol.decode(std.testing.allocator, secret, response);
    defer decoded_response.deinit();
    try std.testing.expectEqualStrings(
        "{\"requestId\":9,\"ok\":false,\"error\":\"permission_denied\"}",
        decoded_response.body,
    );
    try std.testing.expectEqual(@as(usize, 0), service.calls);
}
