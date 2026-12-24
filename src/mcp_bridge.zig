const std = @import("std");
const credentials = @import("mcp_credentials");

const max_agent_response_bytes: usize = 4 * 1024;

pub const AgentCaller = struct {
    context: *anyopaque,
    callFn: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) anyerror![]u8,

    fn call(
        self: AgentCaller,
        allocator: std.mem.Allocator,
        method: []const u8,
        body: []const u8,
    ) ![]u8 {
        return self.callFn(self.context, allocator, method, body);
    }
};

pub const CredentialStore = struct {
    context: *anyopaque,
    getFn: *const fn (*anyopaque, []u8) anyerror!?[]const u8,
    setFn: *const fn (*anyopaque, []const u8) anyerror!void,
    deleteFn: *const fn (*anyopaque) anyerror!bool,

    pub fn get(self: CredentialStore, output: []u8) !?[]const u8 {
        return self.getFn(self.context, output);
    }

    fn set(self: CredentialStore, value: []const u8) !void {
        return self.setFn(self.context, value);
    }

    fn delete(self: CredentialStore) !bool {
        return self.deleteFn(self.context);
    }
};

pub const Confirmation = struct {
    context: *anyopaque,
    askFn: *const fn (*anyopaque) anyerror!bool,

    fn ask(self: Confirmation) !bool {
        return self.askFn(self.context);
    }
};

pub const DisconnectResult = enum { disconnected, cancelled };

pub fn save(store: CredentialStore, record: credentials.Record) !void {
    var encoded_buffer: [credentials.max_record_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &encoded_buffer);
    const encoded = try credentials.encode(record, &encoded_buffer);
    try store.set(encoded);
}

pub fn load(
    allocator: std.mem.Allocator,
    store: CredentialStore,
) !?credentials.Decoded {
    var encoded_buffer: [credentials.max_record_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &encoded_buffer);
    const encoded = try store.get(&encoded_buffer) orelse return null;
    const decoded = try credentials.decode(allocator, encoded);
    return decoded;
}

pub fn probe(
    allocator: std.mem.Allocator,
    agent: AgentCaller,
    record: credentials.Record,
) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .accessToken = record.access_token,
    }, .{});
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    const reply = try agent.call(allocator, "mcp.probe", body);
    defer allocator.free(reply);
    return canonicalPublicStatus(allocator, reply);
}

pub fn ensureConnected(source: []const u8) !void {
    const public = try canonicalPublicStatus(std.heap.page_allocator, source);
    defer std.heap.page_allocator.free(public);
    if (std.mem.startsWith(u8, public, "{\"status\":\"connected\",")) return;
    if (std.mem.eql(u8, public, "{\"status\":\"error\",\"reason\":\"login_required\"}"))
        return error.AuthorizationDenied;
    if (std.mem.eql(u8, public, "{\"status\":\"error\",\"reason\":\"network_unavailable\"}"))
        return error.NetworkUnreachable;
    if (std.mem.eql(u8, public, "{\"status\":\"error\",\"reason\":\"service_unavailable\"}"))
        return error.HttpRequestFailed;
    return error.InvalidMcpResponse;
}

pub fn status(allocator: std.mem.Allocator, agent: AgentCaller) ![]u8 {
    const reply = try agent.call(allocator, "mcp.status", "{}");
    defer allocator.free(reply);
    return canonicalPublicStatus(allocator, reply);
}

pub fn disconnect(
    allocator: std.mem.Allocator,
    store: CredentialStore,
    agent: AgentCaller,
    confirmation: Confirmation,
) !DisconnectResult {
    if (!try confirmation.ask()) return .cancelled;
    _ = try store.delete();
    const reply = try agent.call(allocator, "mcp.disconnect", "{}");
    defer allocator.free(reply);
    const public = try canonicalPublicStatus(allocator, reply);
    defer allocator.free(public);
    if (!std.mem.eql(u8, public, "{\"status\":\"disconnected\"}"))
        return error.InvalidAgentResponse;
    return .disconnected;
}

fn canonicalPublicStatus(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    if (source.len == 0 or source.len > max_agent_response_bytes or !std.unicode.utf8ValidateSlice(source))
        return error.InvalidAgentResponse;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{
        .allocate = .alloc_always,
        .max_value_len = max_agent_response_bytes,
    }) catch return error.InvalidAgentResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAgentResponse;
    const object = parsed.value.object;
    const status_value = object.get("status") orelse return error.InvalidAgentResponse;
    if (status_value != .string) return error.InvalidAgentResponse;

    if (std.mem.eql(u8, status_value.string, "disconnected")) {
        if (object.count() != 1) return error.InvalidAgentResponse;
        return allocator.dupe(u8, "{\"status\":\"disconnected\"}");
    }
    if (std.mem.eql(u8, status_value.string, "connected")) {
        if (object.count() != 2) return error.InvalidAgentResponse;
        const count = object.get("toolCount") orelse return error.InvalidAgentResponse;
        if (count != .integer or count.integer < 0 or count.integer > std.math.maxInt(u16))
            return error.InvalidAgentResponse;
        return std.json.Stringify.valueAlloc(allocator, .{
            .status = "connected",
            .toolCount = @as(u16, @intCast(count.integer)),
        }, .{});
    }
    if (std.mem.eql(u8, status_value.string, "error")) {
        if (object.count() != 2) return error.InvalidAgentResponse;
        const reason = object.get("reason") orelse return error.InvalidAgentResponse;
        if (reason != .string or !validReason(reason.string)) return error.InvalidAgentResponse;
        return std.json.Stringify.valueAlloc(allocator, .{
            .status = "error",
            .reason = reason.string,
        }, .{});
    }
    return error.InvalidAgentResponse;
}

fn validReason(value: []const u8) bool {
    inline for (.{
        "login_required",
        "network_unavailable",
        "service_unavailable",
        "invalid_server_response",
    }) |expected| if (std.mem.eql(u8, value, expected)) return true;
    return false;
}
