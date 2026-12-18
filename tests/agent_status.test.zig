const std = @import("std");
const agent_status = @import("agent_status");

test "maps an empty skills list to a connected public response" {
    const output = try agent_status.mapAgentReply(std.testing.allocator, "{\"skills\":[]}");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "{\"status\":\"connected\",\"skillsRuntime\":\"available\",\"skills\":[]}",
        output,
    );
}

test "maps every public skill field without exposing agent internals" {
    const reply =
        \\{"skills":[{"id":"keco-create-map","activeVersion":"1.2.0","enabled":true,"status":"ready"},{"id":"keco-evaluate-game","activeVersion":"2.0.1","enabled":false,"status":"disabled"}]}
    ;
    const output = try agent_status.mapAgentReply(std.testing.allocator, reply);
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "{\"status\":\"connected\",\"skillsRuntime\":\"available\",\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.2.0\",\"enabled\":true,\"status\":\"ready\"},{\"id\":\"keco-evaluate-game\",\"activeVersion\":\"2.0.1\",\"enabled\":false,\"status\":\"disabled\"}]}",
        output,
    );
    try std.testing.expect(std.mem.indexOf(u8, output, "path") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "pid") == null);
}

test "rejects malformed or over-permissive agent replies" {
    const invalid_replies = [_][]const u8{
        "{}",
        "{\"skills\":{},\"extra\":true}",
        "{\"skills\":[{}]}",
        "{\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.2.0\",\"enabled\":true,\"status\":\"ready\",\"path\":\"/private\"}]}",
        "{\"skills\":[{\"id\":\"\",\"activeVersion\":\"1.2.0\",\"enabled\":true,\"status\":\"ready\"}]}",
        "{\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":1,\"enabled\":true,\"status\":\"ready\"}]}",
        "{\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.2.0\",\"enabled\":\"yes\",\"status\":\"ready\"}]}",
        "{\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.2.0\",\"enabled\":true,\"status\":\"\"}]}",
        "{\"skills\":[{\"id\":\"same\",\"activeVersion\":\"1.0.0\",\"enabled\":true,\"status\":\"ready\"},{\"id\":\"same\",\"activeVersion\":\"2.0.0\",\"enabled\":false,\"status\":\"disabled\"}]}",
    };

    for (invalid_replies) |reply| {
        try std.testing.expectError(error.InvalidAgentResponse, agent_status.mapAgentReply(std.testing.allocator, reply));
    }
}

test "rejects replies and fields beyond public bounds" {
    const oversized = try std.testing.allocator.alloc(u8, agent_status.max_agent_response_bytes + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.AgentResponseTooLarge, agent_status.mapAgentReply(std.testing.allocator, oversized));

    const long_id = "a" ** (agent_status.max_skill_field_bytes + 1);
    const reply = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"skills\":[{{\"id\":\"{s}\",\"activeVersion\":\"1.0.0\",\"enabled\":true,\"status\":\"ready\"}}]}}",
        .{long_id},
    );
    defer std.testing.allocator.free(reply);
    try std.testing.expectError(error.InvalidAgentResponse, agent_status.mapAgentReply(std.testing.allocator, reply));
}

test "unavailable responses expose only stable public reasons" {
    try std.testing.expectEqualStrings(
        "{\"status\":\"unavailable\",\"skillsRuntime\":\"unavailable\",\"reason\":\"agent_unavailable\"}",
        agent_status.unavailable(.agent_unavailable),
    );
    try std.testing.expectEqualStrings(
        "{\"status\":\"unavailable\",\"skillsRuntime\":\"unavailable\",\"reason\":\"invalid_agent_response\"}",
        agent_status.unavailable(.invalid_agent_response),
    );
}
