const std = @import("std");
const data_path = @import("data_path");

test "Agent data path is derived from an OS-owned user directory" {
    const windows = try data_path.appendProductPath(std.testing.allocator, .windows, "C:\\Users\\alice\\AppData\\Local");
    defer std.testing.allocator.free(windows);
    try std.testing.expectEqualStrings(
        "C:\\Users\\alice\\AppData\\Local\\Keco Studio\\Agent",
        windows,
    );

    const macos = try data_path.appendProductPath(std.testing.allocator, .macos, "/Users/alice");
    defer std.testing.allocator.free(macos);
    try std.testing.expectEqualStrings(
        "/Users/alice/Library/Application Support/Keco Studio/Agent",
        macos,
    );

    try std.testing.expectError(
        error.DataDirectoryUnavailable,
        data_path.appendProductPath(std.testing.allocator, .macos, ""),
    );
}
