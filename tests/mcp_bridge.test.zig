const std = @import("std");
const credentials = @import("mcp_credentials");
const subject = @import("mcp_bridge");

const FakeAgent = struct {
    connected: bool = false,
    saw_secret: bool = false,
    disconnected: bool = false,

    fn interface(self: *FakeAgent) subject.AgentCaller {
        return .{ .context = self, .callFn = call };
    }

    fn call(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method: []const u8,
        body: []const u8,
    ) anyerror![]u8 {
        const self: *FakeAgent = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "mcp.probe")) {
            self.saw_secret = std.mem.eql(u8, body, "{\"accessToken\":\"secret-access-token\"}");
            self.connected = true;
            return allocator.dupe(u8, "{\"status\":\"connected\",\"toolCount\":7}");
        }
        if (std.mem.eql(u8, method, "mcp.status")) {
            return allocator.dupe(u8, if (self.connected)
                "{\"status\":\"connected\",\"toolCount\":7}"
            else
                "{\"status\":\"disconnected\"}");
        }
        if (std.mem.eql(u8, method, "mcp.disconnect")) {
            if (!std.mem.eql(u8, body, "{}")) return error.InvalidRequest;
            self.connected = false;
            self.disconnected = true;
            return allocator.dupe(u8, "{\"status\":\"disconnected\"}");
        }
        return error.UnknownMethod;
    }
};

const FakeStore = struct {
    encoded: [credentials.max_record_bytes]u8 = undefined,
    encoded_len: usize = 0,
    deleted: bool = false,

    fn interface(self: *FakeStore) subject.CredentialStore {
        return .{ .context = self, .getFn = get, .setFn = set, .deleteFn = delete };
    }

    fn get(context: *anyopaque, output: []u8) anyerror!?[]const u8 {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        if (self.encoded_len == 0) return null;
        if (output.len < self.encoded_len) return error.BufferTooSmall;
        @memcpy(output[0..self.encoded_len], self.encoded[0..self.encoded_len]);
        return output[0..self.encoded_len];
    }

    fn set(context: *anyopaque, value: []const u8) anyerror!void {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        if (value.len > self.encoded.len) return error.BufferTooSmall;
        @memcpy(self.encoded[0..value.len], value);
        self.encoded_len = value.len;
    }

    fn delete(context: *anyopaque) anyerror!bool {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.deleted = true;
        self.encoded_len = 0;
        return true;
    }
};

const FakeConfirmation = struct {
    accepted: bool,

    fn interface(self: *FakeConfirmation) subject.Confirmation {
        return .{ .context = self, .askFn = ask };
    }

    fn ask(context: *anyopaque) anyerror!bool {
        const self: *FakeConfirmation = @ptrCast(@alignCast(context));
        return self.accepted;
    }
};

fn record() credentials.Record {
    return .{
        .client_id = "client-one",
        .access_token = "secret-access-token",
        .refresh_token = "secret-refresh-token",
        .expires_at_unix = 1797956016,
    };
}

test "MCP probe returns a strict public status without exposing credentials" {
    var agent = FakeAgent{};
    const public = try subject.probe(std.testing.allocator, agent.interface(), record());
    defer std.testing.allocator.free(public);

    try std.testing.expectEqualStrings("{\"status\":\"connected\",\"toolCount\":7}", public);
    try std.testing.expect(agent.saw_secret);
    try std.testing.expect(std.mem.indexOf(u8, public, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, public, "token") == null);
}

test "saved MCP credentials load through the optional store contract" {
    var store = FakeStore{};
    try subject.save(store.interface(), record());
    var loaded = (try subject.load(std.testing.allocator, store.interface())).?;
    defer loaded.clearAndDeinit();

    try std.testing.expectEqualStrings("client-one", loaded.record.client_id);
    try std.testing.expectEqualStrings("secret-access-token", loaded.record.access_token);
}

test "MCP status rejects extra fields from the Agent" {
    const MalformedAgent = struct {
        fn call(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: []const u8) anyerror![]u8 {
            return allocator.dupe(u8, "{\"status\":\"connected\",\"toolCount\":7,\"accessToken\":\"leak\"}");
        }
    };
    var context: u8 = 0;
    const agent = subject.AgentCaller{ .context = &context, .callFn = MalformedAgent.call };
    try std.testing.expectError(error.InvalidAgentResponse, subject.status(std.testing.allocator, agent));
}

test "MCP connected check maps safe Agent error statuses" {
    try std.testing.expectError(
        error.AuthorizationDenied,
        subject.ensureConnected("{\"status\":\"error\",\"reason\":\"login_required\"}"),
    );
    try std.testing.expectError(
        error.NetworkUnreachable,
        subject.ensureConnected("{\"status\":\"error\",\"reason\":\"network_unavailable\"}"),
    );
    try std.testing.expectError(
        error.HttpRequestFailed,
        subject.ensureConnected("{\"status\":\"error\",\"reason\":\"service_unavailable\"}"),
    );
    try std.testing.expectError(
        error.InvalidMcpResponse,
        subject.ensureConnected("{\"status\":\"error\",\"reason\":\"invalid_server_response\"}"),
    );
}

test "disconnect deletes credentials only after confirmation and clears Agent state" {
    var store = FakeStore{};
    try subject.save(store.interface(), record());
    var agent = FakeAgent{ .connected = true };
    var denied = FakeConfirmation{ .accepted = false };
    try std.testing.expectEqual(
        subject.DisconnectResult.cancelled,
        try subject.disconnect(std.testing.allocator, store.interface(), agent.interface(), denied.interface()),
    );
    try std.testing.expect(!store.deleted);
    try std.testing.expect(!agent.disconnected);

    var accepted = FakeConfirmation{ .accepted = true };
    try std.testing.expectEqual(
        subject.DisconnectResult.disconnected,
        try subject.disconnect(std.testing.allocator, store.interface(), agent.interface(), accepted.interface()),
    );
    try std.testing.expect(store.deleted);
    try std.testing.expect(agent.disconnected);
}
