const std = @import("std");
const runtime_info = @import("runtime_info");

test "runtime information serializes the trusted compatibility contract" {
    var output: [512]u8 = undefined;
    const response = runtime_info.init("0.5.1", "windows", .x86_64);
    const json = try runtime_info.serialize(response, &output);

    try std.testing.expectEqualStrings(
        "{\"productVersion\":\"0.5.1\",\"protocolVersion\":3,\"platform\":\"windows\",\"arch\":\"x64\",\"capabilities\":[\"desktop.begin_google_oauth\",\"desktop.open_external_url\",\"desktop.save_file.v1\",\"desktop.skills.v1\",\"desktop.mcp.v1\"]}",
        json,
    );
    try std.testing.expect(std.mem.indexOf(u8, json, "webCommit") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "releaseId") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "supabase") == null);
}

test "runtime architecture names match the web contract" {
    try std.testing.expectEqualStrings("x64", runtime_info.architectureName(.x86_64));
    try std.testing.expectEqualStrings("arm64", runtime_info.architectureName(.aarch64));
}
