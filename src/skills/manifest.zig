const std = @import("std");
const types = @import("types");

pub const Manifest = struct {
    allocator: std.mem.Allocator,
    parsed: std.json.Parsed(std.json.Value),
    id: types.SkillId,

    pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Manifest {
        if (source.len > types.Limits.manifest_bytes) return error.ManifestTooLarge;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, source, .{
            .allocate = .alloc_always,
            .max_value_len = types.Limits.manifest_bytes,
        });
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.InvalidManifest;
        const object = parsed.value.object;
        const allowed = [_][]const u8{ "schemaVersion", "id", "displayName", "version", "description", "entry", "minRuntimeVersion", "requiredMcp", "permissions", "files" };
        for (object.keys()) |key| {
            var found = false;
            for (allowed) |expected| if (std.mem.eql(u8, key, expected)) {
                found = true;
                break;
            };
            if (!found) return error.UnknownManifestField;
        }
        if (object.count() != allowed.len) return error.InvalidManifest;
        const schema_version = object.get("schemaVersion").?;
        if (schema_version != .integer or schema_version.integer != 1) return error.InvalidManifest;
        const id_value = try stringField(object, "id");
        const id = try types.SkillId.parse(id_value);
        _ = try types.StableVersion.parse(try stringField(object, "version"));
        _ = try types.StableVersion.parse(try stringField(object, "minRuntimeVersion"));
        if (!std.mem.eql(u8, try stringField(object, "entry"), "SKILL.md")) return error.InvalidManifest;
        const display_name = try stringField(object, "displayName");
        const description = try stringField(object, "description");
        if ((std.unicode.utf8CountCodepoints(display_name) catch return error.InvalidManifest) > 256 or
            (std.unicode.utf8CountCodepoints(description) catch return error.InvalidManifest) > 4096) return error.InvalidManifest;
        try validateStringArray(object, "requiredMcp", .mcp);
        try validateStringArray(object, "permissions", .permission);
        const files = object.get("files").?;
        if (files != .object or files.object.count() == 0 or files.object.count() > types.Limits.files) return error.InvalidManifest;
        var collisions = @import("portable_path").CollisionSet.init(allocator);
        defer collisions.deinit();
        var found_entry = false;
        for (files.object.keys(), files.object.values()) |path, digest| {
            if (std.mem.eql(u8, path, "keco-skill.json")) return error.InvalidManifest;
            if (std.mem.eql(u8, path, "SKILL.md")) found_entry = true;
            try collisions.add(try @import("portable_path").PortablePath.parse(path));
            if (digest != .string or !validDigest(digest.string)) return error.InvalidManifest;
        }
        if (!found_entry) return error.InvalidManifest;
        return .{ .allocator = allocator, .parsed = parsed, .id = id };
    }

    pub fn deinit(self: *Manifest) void {
        self.parsed.deinit();
        self.* = undefined;
    }

    pub fn version(self: *const Manifest) []const u8 {
        return self.parsed.value.object.get("version").?.string;
    }

    pub fn fileCount(self: *const Manifest) usize {
        return self.parsed.value.object.get("files").?.object.count();
    }

    pub fn fileDigest(self: *const Manifest, path: []const u8) ?[32]u8 {
        const value = self.parsed.value.object.get("files").?.object.get(path) orelse return null;
        var digest: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, value.string[7..]) catch return null;
        return digest;
    }
};

fn stringField(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidManifest;
    if (value != .string or value.string.len == 0) return error.InvalidManifest;
    return value.string;
}

const ArrayKind = enum { mcp, permission };
fn validateStringArray(object: std.json.ObjectMap, key: []const u8, kind: ArrayKind) !void {
    const value = object.get(key) orelse return error.InvalidManifest;
    if (value != .array) return error.InvalidManifest;
    for (value.array.items, 0..) |item, index| {
        if (item != .string) return error.InvalidManifest;
        switch (kind) {
            .mcp => _ = try types.McpServer.parse(item.string),
            .permission => _ = try types.Permission.parse(item.string),
        }
        for (value.array.items[0..index]) |previous| if (std.mem.eql(u8, previous.string, item.string)) return error.DuplicateCapability;
    }
}

fn validDigest(value: []const u8) bool {
    if (value.len != 71 or !std.mem.startsWith(u8, value, "sha256:")) return false;
    for (value[7..]) |byte| if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return false;
    return true;
}

pub fn validateSkillMarkdown(source: []const u8, expected_id: []const u8) !void {
    if (!std.mem.startsWith(u8, source, "---\n")) return error.InvalidSkillMarkdown;
    const end = std.mem.indexOfPos(u8, source, 4, "\n---") orelse return error.InvalidSkillMarkdown;
    const frontmatter = source[4..end];
    const prefix = "name: ";
    var lines = std.mem.splitScalar(u8, frontmatter, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        if (!std.mem.eql(u8, line[prefix.len..], expected_id)) return error.SkillNameMismatch;
        return;
    }
    return error.InvalidSkillMarkdown;
}
