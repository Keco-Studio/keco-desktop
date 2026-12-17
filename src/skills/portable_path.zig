const std = @import("std");
const types = @import("types");

pub const PortablePath = struct {
    value: []const u8,

    pub fn parse(value: []const u8) !PortablePath {
        if (value.len == 0 or value.len > types.Limits.path_bytes or !std.unicode.utf8ValidateSlice(value)) return error.InvalidPackagePath;
        if (value[0] == '/' or value[value.len - 1] == '/' or std.mem.indexOfScalar(u8, value, '\\') != null) return error.InvalidPackagePath;
        var segments = std.mem.splitScalar(u8, value, '/');
        while (segments.next()) |segment| {
            if (segment.len == 0 or segment.len > types.Limits.segment_bytes or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidPackagePath;
            if (segment[segment.len - 1] == '.' or segment[segment.len - 1] == ' ' or std.mem.indexOfScalar(u8, segment, ':') != null) return error.InvalidPackagePath;
            for (segment) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidPackagePath;
            const stem = if (std.mem.indexOfScalar(u8, segment, '.')) |dot| segment[0..dot] else segment;
            if (isReserved(stem)) return error.InvalidPackagePath;
        }
        return .{ .value = value };
    }
};

pub const CollisionSet = struct {
    allocator: std.mem.Allocator,
    keys: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) CollisionSet {
        return .{ .allocator = allocator, .keys = std.StringHashMap(void).init(allocator) };
    }

    pub fn deinit(self: *CollisionSet) void {
        var iter = self.keys.keyIterator();
        while (iter.next()) |key| self.allocator.free(key.*);
        self.keys.deinit();
    }

    pub fn add(self: *CollisionSet, path: PortablePath) !void {
        const key = try collisionKey(self.allocator, path.value);
        errdefer self.allocator.free(key);
        const result = try self.keys.getOrPut(key);
        if (result.found_existing) return error.PortablePathCollision;
    }
};

fn collisionKey(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var key = std.ArrayList(u8).empty;
    errdefer key.deinit(allocator);
    var index: usize = 0;
    while (index < path.len) {
        // Canonically decompose the Latin characters most commonly used in
        // portable filenames. The comparison key never rewrites the path.
        if (index + 1 < path.len and path[index] == 0xc3) {
            const replacement: ?[]const u8 = switch (path[index + 1]) {
                0x80, 0xa0 => "a\xcc\x80", 0x81, 0xa1 => "a\xcc\x81",
                0x88, 0xa8 => "e\xcc\x80", 0x89, 0xa9 => "e\xcc\x81",
                0x8c, 0xac => "i\xcc\x80", 0x8d, 0xad => "i\xcc\x81",
                0x92, 0xb2 => "o\xcc\x80", 0x93, 0xb3 => "o\xcc\x81",
                0x99, 0xb9 => "u\xcc\x80", 0x9a, 0xba => "u\xcc\x81",
                0x87, 0xa7 => "c\xcc\xa7", 0x91, 0xb1 => "n\xcc\x83",
                else => null,
            };
            if (replacement) |bytes| {
                try key.appendSlice(allocator, bytes);
                index += 2;
                continue;
            }
        }
        const byte = path[index];
        try key.append(allocator, if (byte < 0x80) std.ascii.toLower(byte) else byte);
        index += 1;
    }
    return key.toOwnedSlice(allocator);
}

fn isReserved(stem: []const u8) bool {
    const reserved = [_][]const u8{ "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9" };
    for (reserved) |name| if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    return false;
}
