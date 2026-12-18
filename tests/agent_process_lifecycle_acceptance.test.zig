const std = @import("std");
const builtin = @import("builtin");
const agent_client = @import("agent_client");
const agent_supervisor = @import("agent_supervisor");

fn expectListSuccess(reply: *agent_client.Reply) !void {
    switch (reply.*) {
        .success => |body| {
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value == .object);
            try std.testing.expect(parsed.value.object.contains("skills"));
        },
        .failure => return error.UnexpectedAgentFailure,
    }
}

test "production backend launches recovers and stops a real sibling Agent" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var data_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data_path = try std.fmt.bufPrint(
        &data_path_buffer,
        ".zig-cache/tmp/{s}",
        .{temporary.sub_path},
    );

    var backend = try agent_supervisor.NativeBackend.initForTest(
        std.testing.allocator,
        std.testing.io,
        data_path,
    );
    defer backend.deinit();
    var supervisor = agent_supervisor.Supervisor.init(
        std.testing.allocator,
        std.testing.io,
        backend.interface(),
    );
    defer supervisor.deinit();

    try supervisor.start();
    {
        var reply = try supervisor.call("skills.list", "{}");
        defer reply.deinit(std.testing.allocator);
        try expectListSuccess(&reply);
    }

    backend.child.?.kill(std.testing.io);
    backend.child = null;
    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));

    {
        var reply = try supervisor.call("skills.list", "{}");
        defer reply.deinit(std.testing.allocator);
        try expectListSuccess(&reply);
    }

    supervisor.deinit();
    try std.testing.expect(backend.child == null);
    try std.testing.expect(backend.connection == null);
    try std.testing.expectError(
        error.FileNotFound,
        temporary.dir.statFile(std.testing.io, "runtime/keco-agent-default.sock", .{}),
    );
}
