const std = @import("std");
const builtin = @import("builtin");

pub const Platform = enum { windows, macos, linux };

pub fn resolve(allocator: std.mem.Allocator) ![]u8 {
    return switch (builtin.os.tag) {
        .windows => resolveWindows(allocator),
        .macos => resolveUnix(allocator, .macos),
        else => resolveUnix(allocator, .linux),
    };
}

pub fn appendProductPath(
    allocator: std.mem.Allocator,
    platform: Platform,
    os_user_directory: []const u8,
) ![]u8 {
    if (os_user_directory.len == 0 or std.mem.indexOfScalar(u8, os_user_directory, 0) != null)
        return error.DataDirectoryUnavailable;
    return switch (platform) {
        .windows => std.fmt.allocPrint(allocator, "{s}\\Keco Studio\\Agent", .{os_user_directory}),
        .macos => std.fmt.allocPrint(
            allocator,
            "{s}/Library/Application Support/Keco Studio/Agent",
            .{os_user_directory},
        ),
        .linux => std.fmt.allocPrint(allocator, "{s}/.local/share/keco-studio/agent", .{os_user_directory}),
    };
}

fn resolveUnix(allocator: std.mem.Allocator, platform: Platform) ![]u8 {
    var password: std.c.passwd = undefined;
    var scratch: [16 * 1024]u8 = undefined;
    var result: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(std.c.getuid(), &password, &scratch, scratch.len, &result) != 0 or
        result == null or password.dir == null) return error.DataDirectoryUnavailable;
    return appendProductPath(allocator, platform, std.mem.span(password.dir.?));
}

fn resolveWindows(allocator: std.mem.Allocator) ![]u8 {
    var wide_path: ?[*:0]u16 = null;
    const result = SHGetKnownFolderPath(&folder_id_local_app_data, 0, null, &wide_path);
    if (result < 0 or wide_path == null) return error.DataDirectoryUnavailable;
    defer CoTaskMemFree(wide_path);
    const base = std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.span(wide_path.?)) catch
        return error.DataDirectoryUnavailable;
    defer allocator.free(base);
    return appendProductPath(allocator, .windows, base);
}

const folder_id_local_app_data = std.os.windows.GUID{
    .Data1 = 0xf1b32785,
    .Data2 = 0x6fba,
    .Data3 = 0x4fcf,
    .Data4 = .{ 0x9d, 0x55, 0x7b, 0x8e, 0x7f, 0x15, 0x70, 0x91 },
};

extern "shell32" fn SHGetKnownFolderPath(
    folder_id: *const std.os.windows.GUID,
    flags: u32,
    token: ?std.os.windows.HANDLE,
    path: *?[*:0]u16,
) callconv(.winapi) i32;

extern "ole32" fn CoTaskMemFree(memory: ?*anyopaque) callconv(.winapi) void;
