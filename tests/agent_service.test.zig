const std = @import("std");
const host = @import("host");
const installer = @import("installer");
const service = @import("service");
const store = @import("store");

const FakePipeline = struct {
    fn interface(self: *FakePipeline) installer.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidate,
        };
    }

    fn resolve(_: *anyopaque, _: store.OperationKind, _: []const u8) anyerror!installer.Candidate {
        return error.CatalogUnavailable;
    }

    fn runPhase(_: *anyopaque, _: store.OperationPhase, _: []const u8, _: []const u8, _: installer.Candidate) anyerror!void {}

    fn revalidate(_: *anyopaque, _: []const u8, _: []const u8) anyerror!installer.Revalidation {
        return .{
            .manifest_digest = [_]u8{0x11} ** 32,
            .permissions_digest = [_]u8{0x22} ** 32,
            .runtime_compatible = true,
            .dependency_available = true,
        };
    }
};

fn record() store.RecordInput {
    return .{
        .id = "keco-create-map",
        .active_version = "1.0.0",
        .previous_version = null,
        .enabled = true,
        .status = .ready,
        .accepted_manifest_digest = [_]u8{0x11} ** 32,
        .accepted_permissions_digest = [_]u8{0x22} ** 32,
    };
}

test "native service recovers durable installer state before listing skills" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(record());
    try tmp.dir.createDirPath(std.testing.io, "staging/op-crashed");
    try durable.writeJournal(.{
        .operation_id = "op-crashed",
        .kind = .upgrade,
        .skill_id = "keco-create-map",
        .target_version = "1.1.0",
        .manifest_digest = [_]u8{0x33} ** 32,
        .phase = .extracting,
        .staging_path = "staging/op-crashed",
        .pre_registry_digest = try durable.registryDigest(),
    });

    var pipeline = FakePipeline{};
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var subject = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer subject.deinit();
    const api = subject.interface();
    try api.recoverFn(api.context);

    const response = try api.dispatchFn(api.context, host.Method.skills_list, "{}");
    try std.testing.expect(std.mem.indexOf(u8, response, "\"id\":\"keco-create-map\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"enabled\":true") != null);
    try std.testing.expect((try durable.readJournal()) == null);
}

test "native service rejects unknown request fields and performs local disable and uninstall" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(record());
    var pipeline = FakePipeline{};
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var subject = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer subject.deinit();
    const api = subject.interface();

    try std.testing.expectError(
        error.InvalidRequest,
        api.dispatchFn(api.context, .skills_set_enabled, "{\"skillId\":\"keco-create-map\",\"enabled\":false,\"path\":\"/tmp\"}"),
    );
    _ = try api.dispatchFn(api.context, .skills_set_enabled, "{\"skillId\":\"keco-create-map\",\"enabled\":false}");
    var disabled = try durable.list();
    defer disabled.deinit();
    try std.testing.expect(!disabled.skills[0].enabled);

    _ = try api.dispatchFn(api.context, .skills_uninstall, "{\"skillId\":\"keco-create-map\"}");
    var empty = try durable.list();
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.skills.len);
}
