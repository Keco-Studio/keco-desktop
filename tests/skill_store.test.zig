const std = @import("std");
const store = @import("store");
const types = @import("types");

fn digest(fill: u8) [32]u8 {
    return [_]u8{fill} ** 32;
}

fn record(id: []const u8, active: []const u8, previous: ?[]const u8) store.RecordInput {
    return .{
        .id = id,
        .active_version = active,
        .previous_version = previous,
        .enabled = true,
        .status = .ready,
        .accepted_manifest_digest = digest(0x11),
        .accepted_permissions_digest = digest(0x22),
    };
}

test "store initializes an empty durable registry and preserves committed skills" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var first = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer first.deinit();
    var empty = try first.list();
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.skills.len);

    try first.commitSkill(record("keco-create-map", "1.1.0", null));
    var reopened = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer reopened.deinit();
    var installed = try reopened.list();
    defer installed.deinit();
    try std.testing.expectEqual(@as(usize, 1), installed.skills.len);
    try std.testing.expectEqualStrings("keco-create-map", installed.skills[0].id);
    try std.testing.expectEqualStrings("1.1.0", installed.skills[0].active_version);
    try std.testing.expect(installed.skills[0].enabled);
    try std.testing.expectEqual(types.InstalledStatus.ready, installed.skills[0].status);
}

test "version pin binds the active version and blocks removal until release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer subject.deinit();
    try subject.commitSkill(record("keco-create-map", "1.1.0", null));

    var pin = try subject.pin("keco-create-map");
    try std.testing.expectEqualStrings("1.1.0", pin.version());
    try std.testing.expectError(error.OperationBusy, subject.removeSkill("keco-create-map"));
    pin.release();
    try subject.removeSkill("keco-create-map");

    var installed = try subject.list();
    defer installed.deinit();
    try std.testing.expectEqual(@as(usize, 0), installed.skills.len);
}

test "store rejects malformed durable state instead of replacing it with empty state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "installed.json", .data = "{}" });
    try std.testing.expectError(error.InvalidInstalledState, store.Store.open(std.testing.allocator, std.testing.io, tmp.dir));
}

test "mutation lock rejects a second writer while read-only listing remains available" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer first.deinit();
    var second = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer second.deinit();

    var guard = try first.acquireMutation();
    defer guard.release();
    try std.testing.expectError(error.OperationBusy, second.acquireMutation());
    var readable = try second.list();
    defer readable.deinit();
    try std.testing.expectEqual(@as(usize, 0), readable.skills.len);
}

test "journal accepts only the fixed operation-relative staging path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer subject.deinit();
    try std.testing.expectError(error.InvalidJournal, subject.writeJournal(.{
        .operation_id = "op-1",
        .kind = .install,
        .skill_id = "keco-create-map",
        .target_version = "1.0.0",
        .manifest_digest = digest(0x11),
        .phase = .extracting,
        .staging_path = "/tmp/escape",
        .pre_registry_digest = digest(0x22),
    }));
}

test "moving a staged version never reuses an existing immutable package" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer subject.deinit();
    try tmp.dir.createDirPath(std.testing.io, "staging/op-1");
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-map/1.0.0");

    try std.testing.expectError(error.VersionAlreadyExists, subject.moveStagedVersion("op-1", "keco-create-map", "1.0.0"));

    var staging = try tmp.dir.openDir(std.testing.io, "staging/op-1", .{});
    staging.close(std.testing.io);
}
