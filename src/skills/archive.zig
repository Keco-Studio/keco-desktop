const std = @import("std");
const builtin = @import("builtin");
const types = @import("types");
const portable_path = @import("portable_path");

const MinizStat = extern struct {
    version_made_by: u16,
    bit_flag: u16,
    method: u16,
    external_attributes: u32,
    compressed_bytes: u64,
    uncompressed_bytes: u64,
    is_directory: i32,
    is_encrypted: i32,
    is_supported: i32,
};

extern fn keco_miniz_reader_open(bytes: [*]const u8, length: usize) ?*anyopaque;
extern fn keco_miniz_reader_close(handle: *anyopaque) void;
extern fn keco_miniz_reader_file_count(handle: *anyopaque) u32;
extern fn keco_miniz_reader_is_zip64(handle: *anyopaque) i32;
extern fn keco_miniz_reader_stat(handle: *anyopaque, index: u32, output: *MinizStat) i32;
extern fn keco_miniz_reader_filename(handle: *anyopaque, index: u32, buffer: ?[*]u8, buffer_length: usize) usize;
extern fn keco_miniz_reader_extract(handle: *anyopaque, index: u32, buffer: [*]u8, buffer_length: usize) i32;

pub const File = struct {
    path: portable_path.PortablePath,
    archive_index: u32,
    compressed_bytes: u64,
    uncompressed_bytes: u64,
};

pub const Inspection = struct {
    allocator: std.mem.Allocator,
    archive_bytes: []u8,
    files: []File,

    pub fn deinit(self: *Inspection) void {
        for (self.files) |file| self.allocator.free(file.path.value);
        self.allocator.free(self.files);
        self.allocator.free(self.archive_bytes);
        self.* = undefined;
    }

    pub fn extractInto(self: *const Inspection, io: std.Io, destination_dir: std.Io.Dir) !void {
        const zip = keco_miniz_reader_open(self.archive_bytes.ptr, self.archive_bytes.len) orelse return error.InvalidArchive;
        defer keco_miniz_reader_close(zip);

        for (self.files) |entry| {
            const size: usize = std.math.cast(usize, entry.uncompressed_bytes) orelse return error.ArchiveLimitExceeded;
            const body = try self.allocator.alloc(u8, size);
            defer self.allocator.free(body);
            if (keco_miniz_reader_extract(zip, entry.archive_index, body.ptr, body.len) == 0)
                return error.ArchiveExtractionFailed;

            if (std.fs.path.dirname(entry.path.value)) |parent| {
                _ = try destination_dir.createDirPathStatus(io, parent, directoryPermissions());
            }
            const output = try destination_dir.createFile(io, entry.path.value, .{
                .exclusive = true,
                .permissions = filePermissions(),
                .resolve_beneath = true,
            });
            defer output.close(io);
            try output.writePositionalAll(io, body, 0);
            try output.sync(io);
        }
    }

    pub fn readFile(self: *const Inspection, allocator: std.mem.Allocator, entry: File) ![]u8 {
        const size: usize = std.math.cast(usize, entry.uncompressed_bytes) orelse return error.ArchiveLimitExceeded;
        const body = try allocator.alloc(u8, size);
        errdefer allocator.free(body);
        const zip = keco_miniz_reader_open(self.archive_bytes.ptr, self.archive_bytes.len) orelse return error.InvalidArchive;
        defer keco_miniz_reader_close(zip);
        if (keco_miniz_reader_extract(zip, entry.archive_index, body.ptr, body.len) == 0)
            return error.ArchiveExtractionFailed;
        return body;
    }
};

pub const Archive = struct {
    pub fn inspect(allocator: std.mem.Allocator, bytes: []const u8) !Inspection {
        if (bytes.len == 0) return error.InvalidArchive;
        if (bytes.len > types.Limits.archive_bytes) return error.ArchiveLimitExceeded;

        const zip = keco_miniz_reader_open(bytes.ptr, bytes.len) orelse return error.InvalidArchive;
        defer keco_miniz_reader_close(zip);
        if (keco_miniz_reader_is_zip64(zip) != 0) return error.UnsupportedArchive;

        const file_count: usize = @intCast(keco_miniz_reader_file_count(zip));
        if (file_count == 0 or file_count > types.Limits.files) return error.ArchiveLimitExceeded;

        var files = try std.ArrayList(File).initCapacity(allocator, file_count);
        errdefer {
            for (files.items) |file| allocator.free(file.path.value);
            files.deinit(allocator);
        }
        var collisions = portable_path.CollisionSet.init(allocator);
        defer collisions.deinit();
        var expanded_bytes: u64 = 0;

        for (0..file_count) |index| {
            var stat: MinizStat = undefined;
            if (keco_miniz_reader_stat(zip, @intCast(index), &stat) == 0) return error.InvalidArchive;
            if (stat.is_directory != 0) return error.UnsupportedArchiveEntry;
            if (stat.is_encrypted != 0 or stat.is_supported == 0) return error.UnsupportedArchiveEntry;
            if (stat.method != 0 and stat.method != 8) return error.UnsupportedArchiveEntry;
            try validateExternalAttributes(stat.version_made_by, stat.external_attributes);
            if (stat.uncompressed_bytes > types.Limits.file_bytes) return error.ArchiveLimitExceeded;
            expanded_bytes = std.math.add(u64, expanded_bytes, stat.uncompressed_bytes) catch return error.ArchiveLimitExceeded;
            if (expanded_bytes > types.Limits.expanded_bytes) return error.ArchiveLimitExceeded;

            const required = keco_miniz_reader_filename(zip, @intCast(index), null, 0);
            if (required <= 1 or required > types.Limits.path_bytes + 1) return error.InvalidPackagePath;
            var name_buffer: [types.Limits.path_bytes + 1]u8 = undefined;
            const actual = keco_miniz_reader_filename(zip, @intCast(index), &name_buffer, name_buffer.len);
            if (actual != required or name_buffer[required - 1] != 0) return error.InvalidArchive;
            const name = name_buffer[0 .. required - 1];
            const validated = try portable_path.PortablePath.parse(name);
            try collisions.add(validated);
            const owned_name = try allocator.dupe(u8, validated.value);
            errdefer allocator.free(owned_name);
            try files.append(allocator, .{
                .path = .{ .value = owned_name },
                .archive_index = @intCast(index),
                .compressed_bytes = stat.compressed_bytes,
                .uncompressed_bytes = stat.uncompressed_bytes,
            });
        }

        const owned_archive = try allocator.dupe(u8, bytes);
        errdefer allocator.free(owned_archive);
        return .{
            .allocator = allocator,
            .archive_bytes = owned_archive,
            .files = try files.toOwnedSlice(allocator),
        };
    }
};

fn validateExternalAttributes(version_made_by: u16, external_attributes: u32) !void {
    const creator_os = version_made_by >> 8;
    if (creator_os != 3) return;
    const mode = external_attributes >> 16;
    const kind = mode & 0o170000;
    if (kind != 0 and kind != 0o100000) return error.UnsupportedArchiveEntry;
    if (mode & 0o111 != 0) return error.UnsupportedArchiveEntry;
}

fn filePermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_file;
    return .fromMode(0o600);
}

fn directoryPermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_dir;
    return .fromMode(0o700);
}
