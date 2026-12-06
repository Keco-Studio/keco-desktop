const std = @import("std");
const file_transfer = @import("file_transfer");

fn testPath(tmp: *const std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], name });
}

test "metadata rejects unsafe names, long MIME values, and oversized files" {
    try std.testing.expectError(error.InvalidFilename, file_transfer.validateMetadata("../report.txt", "text/plain", 1));
    try std.testing.expectError(error.InvalidFilename, file_transfer.validateMetadata("folder/report.txt", "text/plain", 1));
    const long_mime = [_]u8{'a'} ** 129;
    try std.testing.expectError(error.InvalidMimeType, file_transfer.validateMetadata("report.txt", &long_mime, 1));
    try std.testing.expectError(error.FileTooLarge, file_transfer.validateMetadata("report.txt", "text/plain", file_transfer.max_file_bytes + 1));
}

test "cancelled begin creates no transfer" {
    var manager = file_transfer.TransferManager.init(std.testing.io);
    defer manager.deinit();
    try std.testing.expectEqual(file_transfer.BeginResult.cancelled, try manager.begin(null, "report.txt", "text/plain", 5));
    try std.testing.expect(!manager.hasActiveTransfer());
}

test "a second begin is busy and preserves the active transfer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first_path_buffer: [512]u8 = undefined;
    var second_path_buffer: [512]u8 = undefined;
    const first = try testPath(&tmp, "first.txt", &first_path_buffer);
    const second = try testPath(&tmp, "second.txt", &second_path_buffer);
    var manager = file_transfer.TransferManager.init(std.testing.io);
    defer manager.deinit();

    const begun = try manager.begin(first, "first.txt", "text/plain", 1);
    try std.testing.expectError(error.TransferBusy, manager.begin(second, "second.txt", "text/plain", 1));
    try manager.appendChunk(begun.started.transfer_id, 0, "YQ==");
    try manager.finish(begun.started.transfer_id);
}

test "decoded chunks over 256 KiB abort the active transfer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const path = try testPath(&tmp, "large.bin", &path_buffer);
    var manager = file_transfer.TransferManager.init(std.testing.io);
    defer manager.deinit();
    const begun = try manager.begin(path, "large.bin", "application/octet-stream", file_transfer.max_chunk_bytes + 1);
    const encoded = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(file_transfer.max_chunk_bytes + 1));
    defer std.testing.allocator.free(encoded);
    @memset(encoded, 'A');

    try std.testing.expectError(error.ChunkTooLarge, manager.appendChunk(begun.started.transfer_id, 0, encoded));
    try std.testing.expect(!manager.hasActiveTransfer());
}

test "ordered chunks finish into the selected destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const path = try testPath(&tmp, "report.txt", &path_buffer);
    var manager = file_transfer.TransferManager.init(std.testing.io);
    defer manager.deinit();

    const begun = try manager.begin(path, "report.txt", "text/plain", 11);
    const id = begun.started.transfer_id;
    try manager.appendChunk(id, 0, "aGVsbG8g");
    try manager.appendChunk(id, 6, "d29ybGQ=");
    try manager.finish(id);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("hello world", bytes);
}

test "invalid chunk aborts and allows the next transfer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first_path_buffer: [512]u8 = undefined;
    var second_path_buffer: [512]u8 = undefined;
    const first = try testPath(&tmp, "first.txt", &first_path_buffer);
    const second = try testPath(&tmp, "second.txt", &second_path_buffer);
    var manager = file_transfer.TransferManager.init(std.testing.io);
    defer manager.deinit();

    const begun = try manager.begin(first, "first.txt", "text/plain", 1);
    try std.testing.expectError(error.InvalidChunk, manager.appendChunk(begun.started.transfer_id, 0, "%%%"));
    try std.testing.expect(!manager.hasActiveTransfer());
    _ = try manager.begin(second, "second.txt", "text/plain", 0);
    try std.testing.expect(manager.hasActiveTransfer());
}

test "offset mismatch, overflow, premature finish, explicit cancel, and shutdown clean up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const path = try testPath(&tmp, "partial.txt", &path_buffer);
    var manager = file_transfer.TransferManager.init(std.testing.io);

    var begun = try manager.begin(path, "partial.txt", "text/plain", 2);
    try std.testing.expectError(error.InvalidTransferId, manager.appendChunk("00000000000000000000000000000000", 0, "YQ=="));
    try std.testing.expect(!manager.hasActiveTransfer());
    begun = try manager.begin(path, "partial.txt", "text/plain", 2);
    try std.testing.expectError(error.OffsetMismatch, manager.appendChunk(begun.started.transfer_id, 1, "YQ=="));
    begun = try manager.begin(path, "partial.txt", "text/plain", 1);
    try std.testing.expectError(error.SizeOverflow, manager.appendChunk(begun.started.transfer_id, 0, "YWI="));
    begun = try manager.begin(path, "partial.txt", "text/plain", 2);
    try manager.appendChunk(begun.started.transfer_id, 0, "YQ==");
    try std.testing.expectError(error.IncompleteTransfer, manager.finish(begun.started.transfer_id));
    begun = try manager.begin(path, "partial.txt", "text/plain", 1);
    try manager.cancel(begun.started.transfer_id);
    try std.testing.expect(!manager.hasActiveTransfer());
    _ = try manager.begin(path, "partial.txt", "text/plain", 1);
    manager.deinit();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, path, .{}));
}
