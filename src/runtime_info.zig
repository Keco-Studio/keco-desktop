const std = @import("std");

pub const protocol_version: u32 = 3;
pub const capabilities = [_][]const u8{
    "desktop.begin_google_oauth",
    "desktop.open_external_url",
    "desktop.save_file.v1",
    "desktop.skills.v1",
    "desktop.mcp.v1",
};

pub const RuntimeInfoResponse = struct {
    productVersion: []const u8,
    protocolVersion: u32,
    platform: []const u8,
    arch: []const u8,
    capabilities: []const []const u8,
};

pub fn init(product_version: []const u8, platform: []const u8, arch: std.Target.Cpu.Arch) RuntimeInfoResponse {
    return .{
        .productVersion = product_version,
        .protocolVersion = protocol_version,
        .platform = platform,
        .arch = architectureName(arch),
        .capabilities = &capabilities,
    };
}

pub fn architectureName(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => "unsupported",
    };
}

pub fn serialize(response: RuntimeInfoResponse, output: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try std.json.Stringify.value(response, .{}, &writer);
    return writer.buffered();
}
