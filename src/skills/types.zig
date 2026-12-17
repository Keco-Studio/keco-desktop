const std = @import("std");

pub const SkillId = struct {
    value: []const u8,

    pub fn parse(value: []const u8) !SkillId {
        if (value.len == 0 or value.len > 64) return error.InvalidSkillId;
        for (value, 0..) |byte, index| {
            const valid = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or
                (byte == '-' and index > 0 and index + 1 < value.len);
            if (!valid) return error.InvalidSkillId;
        }
        return .{ .value = value };
    }

    pub fn slice(self: SkillId) []const u8 {
        return self.value;
    }
};

pub const StableVersion = struct {
    value: []const u8,

    pub fn parse(value: []const u8) !StableVersion {
        var parts = std.mem.splitScalar(u8, value, '.');
        var count: usize = 0;
        while (parts.next()) |part| {
            if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.InvalidVersion;
            for (part) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidVersion;
            count += 1;
        }
        if (count != 3) return error.InvalidVersion;
        return .{ .value = value };
    }
};

pub const Permission = enum {
    prompt_inject,
    mcp_keco_read,
    mcp_keco_write,

    pub fn parse(value: []const u8) !Permission {
        if (std.mem.eql(u8, value, "prompt:inject")) return .prompt_inject;
        if (std.mem.eql(u8, value, "mcp:keco:read")) return .mcp_keco_read;
        if (std.mem.eql(u8, value, "mcp:keco:write")) return .mcp_keco_write;
        return error.UnknownPermission;
    }
};

pub const McpServer = enum {
    keco,

    pub fn parse(value: []const u8) !McpServer {
        if (std.mem.eql(u8, value, "keco")) return .keco;
        return error.UnknownMcpServer;
    }
};

pub const InstalledStatus = enum { ready, disabled, update_available, missing_dependency, incompatible, failed };

pub const Limits = struct {
    pub const registry_bytes = 4 * 1024 * 1024;
    pub const registry_entries = 1000;
    pub const archive_bytes = 32 * 1024 * 1024;
    pub const expanded_bytes = 128 * 1024 * 1024;
    pub const files = 2048;
    pub const file_bytes = 32 * 1024 * 1024;
    pub const manifest_bytes = 256 * 1024;
    pub const path_bytes = 512;
    pub const segment_bytes = 128;
};
