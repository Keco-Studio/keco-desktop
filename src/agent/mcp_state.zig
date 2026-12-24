const std = @import("std");
const mcp_client = @import("mcp_client");

pub const Reason = enum {
    login_required,
    network_unavailable,
    service_unavailable,
    invalid_server_response,
};

pub const PublicState = union(enum) {
    disconnected,
    connected: struct { tool_count: u16, checked_at_ns: i128 },
    failure: Reason,
};

pub const State = struct {
    value: PublicState = .disconnected,

    pub fn recordProbe(self: *State, result: mcp_client.ProbeResult, now_ns: i128) void {
        self.value = .{ .connected = .{ .tool_count = result.tool_count, .checked_at_ns = now_ns } };
    }

    pub fn recordFailure(self: *State, err: anyerror) void {
        self.value = .{ .failure = switch (err) {
            error.McpLoginRequired => .login_required,
            error.NetworkUnreachable => .network_unavailable,
            error.HttpRequestFailed, error.McpServiceUnavailable => .service_unavailable,
            else => .invalid_server_response,
        } };
    }

    pub fn disconnect(self: *State) void {
        self.value = .disconnected;
    }

    pub fn writePublicJson(self: State, output: *std.Io.Writer) !void {
        switch (self.value) {
            .disconnected => try output.writeAll("{\"status\":\"disconnected\"}"),
            .connected => |connected| try output.print(
                "{{\"status\":\"connected\",\"toolCount\":{d}}}",
                .{connected.tool_count},
            ),
            .failure => |reason| try output.print(
                "{{\"status\":\"error\",\"reason\":\"{s}\"}}",
                .{@tagName(reason)},
            ),
        }
    }
};
