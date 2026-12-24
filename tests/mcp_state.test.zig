const std = @import("std");
const mcp_client = @import("mcp_client");
const subject = @import("mcp_state");

test "MCP state exposes only a bounded public connection summary" {
    var state = subject.State{};
    var output: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    try state.writePublicJson(&writer);
    try std.testing.expectEqualStrings("{\"status\":\"disconnected\"}", writer.buffered());

    state.recordProbe(mcp_client.ProbeResult{ .tool_count = 7 }, 1234);
    writer = std.Io.Writer.fixed(&output);
    try state.writePublicJson(&writer);
    try std.testing.expectEqualStrings("{\"status\":\"connected\",\"toolCount\":7}", writer.buffered());
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "token") == null);

    state.recordFailure(error.McpLoginRequired);
    writer = std.Io.Writer.fixed(&output);
    try state.writePublicJson(&writer);
    try std.testing.expectEqualStrings("{\"status\":\"error\",\"reason\":\"login_required\"}", writer.buffered());

    state.disconnect();
    writer = std.Io.Writer.fixed(&output);
    try state.writePublicJson(&writer);
    try std.testing.expectEqualStrings("{\"status\":\"disconnected\"}", writer.buffered());
}
