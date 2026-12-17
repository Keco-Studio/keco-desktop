const std = @import("std");
const archive = @import("archive");

extern fn keco_miniz_writer_open() ?*anyopaque;
extern fn keco_miniz_writer_open_zip64() ?*anyopaque;
extern fn keco_miniz_writer_add(handle: *anyopaque, name: [*:0]const u8, body: [*]const u8, body_length: usize) i32;
extern fn keco_miniz_writer_add_claimed(handle: *anyopaque, name: [*:0]const u8, uncompressed_length: u64) i32;
extern fn keco_miniz_writer_finalize(handle: *anyopaque, output: *?*anyopaque, output_length: *usize) i32;
extern fn keco_miniz_writer_close(handle: *anyopaque) void;
extern fn keco_miniz_free(memory: ?*anyopaque) void;

const Entry = struct { name: [:0]const u8, body: []const u8 };

fn fixtureZip(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    const zip = keco_miniz_writer_open() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(zip);
    for (entries) |entry| {
        if (keco_miniz_writer_add(zip, entry.name.ptr, entry.body.ptr, entry.body.len) == 0)
            return error.ZipFixtureFailed;
    }
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(zip, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(output.?))[0..output_len]);
}

fn fixtureZip64(allocator: std.mem.Allocator) ![]u8 {
    const zip = keco_miniz_writer_open_zip64() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(zip);
    if (keco_miniz_writer_add(zip, "SKILL.md", "x", 1) == 0) return error.ZipFixtureFailed;
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(zip, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(output.?))[0..output_len]);
}

const Mutation = enum { encrypted, unsupported_method, unix_symlink };

fn mutateCentralEntries(bytes: []u8, mutation: Mutation) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index + 46 <= bytes.len) : (index += 1) {
        if (!std.mem.eql(u8, bytes[index .. index + 4], "PK\x01\x02")) continue;
        count += 1;
        switch (mutation) {
            .encrypted => bytes[index + 8] |= 1,
            .unsupported_method => {
                bytes[index + 10] = 99;
                bytes[index + 11] = 0;
            },
            .unix_symlink => {
                bytes[index + 4] = 20;
                bytes[index + 5] = 3;
                const mode: u16 = 0o120777;
                bytes[index + 40] = @truncate(mode);
                bytes[index + 41] = @truncate(mode >> 8);
            },
        }
        index += 45;
    }
    return count;
}

test "archive rejects traversal before producing an inspection" {
    const bytes = try fixtureZip(std.testing.allocator, &.{.{ .name = "../escape", .body = "x" }});
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(error.InvalidPackagePath,
        archive.Archive.inspect(std.testing.allocator, bytes));
}

test "archive inspects declared regular files" {
    const bytes = try fixtureZip(std.testing.allocator, &.{
        .{ .name = "SKILL.md", .body = "---\nname: good\n---\n" },
        .{ .name = "references/a.md", .body = "a" },
    });
    defer std.testing.allocator.free(bytes);
    var inspection = try archive.Archive.inspect(std.testing.allocator, bytes);
    defer inspection.deinit();
    try std.testing.expectEqual(@as(usize, 2), inspection.files.len);
    try std.testing.expectEqualStrings("SKILL.md", inspection.files[0].path.value);
}

test "archive rejects portable collisions" {
    const bytes = try fixtureZip(std.testing.allocator, &.{
        .{ .name = "Readme.md", .body = "a" },
        .{ .name = "README.md", .body = "b" },
    });
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(error.PortablePathCollision,
        archive.Archive.inspect(std.testing.allocator, bytes));
}

test "archive rejects exact duplicate entries" {
    const bytes = try fixtureZip(std.testing.allocator, &.{
        .{ .name = "SKILL.md", .body = "a" },
        .{ .name = "SKILL.md", .body = "b" },
    });
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(error.PortablePathCollision,
        archive.Archive.inspect(std.testing.allocator, bytes));
}

test "archive rejects encrypted unsupported and link entries" {
    inline for (.{ Mutation.encrypted, Mutation.unsupported_method, Mutation.unix_symlink }) |mutation| {
        const bytes = try fixtureZip(std.testing.allocator, &.{.{ .name = "SKILL.md", .body = "x" }});
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), mutateCentralEntries(bytes, mutation));
        try std.testing.expectError(error.UnsupportedArchiveEntry,
            archive.Archive.inspect(std.testing.allocator, bytes));
    }
}

test "archive rejects ZIP64 and expanded-size overflow" {
    const zip64 = try fixtureZip64(std.testing.allocator);
    defer std.testing.allocator.free(zip64);
    try std.testing.expectError(error.UnsupportedArchive,
        archive.Archive.inspect(std.testing.allocator, zip64));

    const writer = keco_miniz_writer_open() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(writer);
    inline for (.{ "a", "b", "c", "d", "e" }) |name| {
        if (keco_miniz_writer_add_claimed(writer, name, 32 * 1024 * 1024) == 0) return error.ZipFixtureFailed;
    }
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(writer, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    const expanded = @as([*]const u8, @ptrCast(output.?))[0..output_len];
    try std.testing.expectError(error.ArchiveLimitExceeded,
        archive.Archive.inspect(std.testing.allocator, expanded));
}

test "archive rejects file-count overflow before inspecting entries" {
    const zip = keco_miniz_writer_open() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(zip);
    var name_buffer: [32:0]u8 = undefined;
    for (0..2049) |index| {
        const name = try std.fmt.bufPrintZ(&name_buffer, "f-{d}", .{index});
        if (keco_miniz_writer_add(zip, name.ptr, "", 0) == 0) return error.ZipFixtureFailed;
    }
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(zip, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    const bytes = @as([*]const u8, @ptrCast(output.?))[0..output_len];
    try std.testing.expectError(error.ArchiveLimitExceeded,
        archive.Archive.inspect(std.testing.allocator, bytes));
}

test "archive rejects compressed input above the package limit" {
    const oversized = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024 + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);
    try std.testing.expectError(error.ArchiveLimitExceeded,
        archive.Archive.inspect(std.testing.allocator, oversized));
}

test "archive extracts through a directory handle" {
    const bytes = try fixtureZip(std.testing.allocator, &.{
        .{ .name = "SKILL.md", .body = "skill" },
        .{ .name = "references/a.md", .body = "reference" },
    });
    defer std.testing.allocator.free(bytes);
    var inspection = try archive.Archive.inspect(std.testing.allocator, bytes);
    defer inspection.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try inspection.extractInto(std.testing.io, tmp.dir);
    const file = try tmp.dir.openFile(std.testing.io, "references/a.md", .{});
    defer file.close(std.testing.io);
    var body: [16]u8 = undefined;
    const read = try file.readPositionalAll(std.testing.io, &body, 0);
    try std.testing.expectEqualStrings("reference", body[0..read]);
}
