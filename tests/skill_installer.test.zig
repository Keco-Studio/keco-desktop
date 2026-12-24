const std = @import("std");
const installer = @import("installer");
const store = @import("store");

fn digest(fill: u8) [32]u8 {
    return [_]u8{fill} ** 32;
}

const FakePipeline = struct {
    dir: std.Io.Dir,
    io: std.Io,
    version: []const u8 = "1.2.0",
    compatible: bool = true,
    dependency_available: bool = true,
    requires_keco_mcp: bool = false,
    installed_manifest_digest: [32]u8 = digest(0x33),
    installed_permissions_digest: [32]u8 = digest(0x44),
    fail_phase: ?installer.OperationPhase = null,

    fn interface(self: *FakePipeline) installer.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidateInstalled,
        };
    }

    fn resolve(context: *anyopaque, kind: installer.OperationKind, id: []const u8) anyerror!installer.Candidate {
        const self: *FakePipeline = @ptrCast(@alignCast(context));
        _ = kind;
        _ = id;
        return .{
            .version = self.version,
            .manifest_digest = digest(0x33),
            .permissions_digest = digest(0x44),
            .runtime_compatible = self.compatible,
            .dependency_available = self.dependency_available,
        };
    }

    fn runPhase(
        context: *anyopaque,
        phase: installer.OperationPhase,
        operation_id: []const u8,
        id: []const u8,
        candidate: installer.Candidate,
    ) anyerror!void {
        const self: *FakePipeline = @ptrCast(@alignCast(context));
        _ = id;
        _ = candidate;
        if (self.fail_phase == phase) return error.InjectedPipelineFailure;
        if (phase != .extracting) return;
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "staging/{s}", .{operation_id});
        try self.dir.createDirPath(self.io, path);
        var file_buffer: [160]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&file_buffer, "{s}/SKILL.md", .{path});
        try self.dir.writeFile(self.io, .{ .sub_path = file_path, .data = "---\nname: keco-create-map\n---\n" });
    }

    fn revalidateInstalled(context: *anyopaque, id: []const u8, version: []const u8) anyerror!installer.Revalidation {
        const self: *FakePipeline = @ptrCast(@alignCast(context));
        _ = id;
        _ = version;
        return .{
            .manifest_digest = self.installed_manifest_digest,
            .permissions_digest = self.installed_permissions_digest,
            .runtime_compatible = self.compatible,
            .dependency_available = self.dependency_available,
            .requires_keco_mcp = self.requires_keco_mcp,
        };
    }
};

fn installedRecord(id: []const u8, version: []const u8) store.RecordInput {
    return .{
        .id = id,
        .active_version = version,
        .previous_version = null,
        .enabled = true,
        .status = .ready,
        .accepted_manifest_digest = digest(0x11),
        .accepted_permissions_digest = digest(0x22),
    };
}

test "upgrade switches active version only after matching approval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(installedRecord("keco-create-map", "1.1.0"));
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    const operation_id = try subject.prepare(.upgrade, "keco-create-map");
    try std.testing.expectEqual(installer.OperationPhase.awaiting_confirmation, try subject.phase(operation_id));
    var before = try durable.list();
    defer before.deinit();
    try std.testing.expectEqualStrings("1.1.0", before.skills[0].active_version);

    try std.testing.expectError(error.ApprovalMismatch, subject.approve(operation_id, digest(0xff)));
    try subject.approve(operation_id, digest(0x33));
    try std.testing.expectEqual(installer.OperationPhase.completed, try subject.phase(operation_id));
    var after = try durable.list();
    defer after.deinit();
    try std.testing.expectEqualStrings("1.2.0", after.skills[0].active_version);
    try std.testing.expectEqualStrings("1.1.0", after.skills[0].previous_version.?);
}

test "cancel before commit removes staging and leaves installed state unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(installedRecord("keco-create-map", "1.1.0"));
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    const operation_id = try subject.prepare(.upgrade, "keco-create-map");
    try subject.cancel(operation_id);
    try std.testing.expectEqual(installer.OperationPhase.cancelled, try subject.phase(operation_id));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expectEqualStrings("1.1.0", installed.skills[0].active_version);
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "staging/{s}", .{operation_id});
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(std.testing.io, path, .{}));
}

test "recovery abandons every precommit journal phase without changing active version" {
    inline for (.{ .downloading, .verifying, .extracting, .validating, .awaiting_confirmation }) |phase| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
        defer durable.deinit();
        try durable.commitSkill(installedRecord("keco-create-map", "1.1.0"));
        try tmp.dir.createDirPath(std.testing.io, "staging/recover-op");
        try durable.writeJournal(.{
            .operation_id = "recover-op",
            .kind = .upgrade,
            .skill_id = "keco-create-map",
            .target_version = "1.2.0",
            .manifest_digest = digest(0x33),
            .phase = phase,
            .staging_path = "staging/recover-op",
            .pre_registry_digest = try durable.registryDigest(),
        });
        var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
        var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
        defer subject.deinit();
        try subject.recover();

        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(std.testing.io, "staging/recover-op", .{}));
        var installed = try durable.list();
        defer installed.deinit();
        try std.testing.expectEqualStrings("1.1.0", installed.skills[0].active_version);
        try std.testing.expect((try durable.readJournal()) == null);
    }
}

test "missing dependency installs disabled and a version pin blocks uninstall" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io, .version = "1.0.0", .dependency_available = false };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    const operation_id = try subject.prepare(.install, "keco-create-map");
    try subject.approve(operation_id, digest(0x33));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expect(!installed.skills[0].enabled);
    try std.testing.expectEqual(store.InstalledStatus.missing_dependency, installed.skills[0].status);

    var pin = try durable.pin("keco-create-map");
    try std.testing.expectError(error.OperationBusy, subject.uninstall("keco-create-map"));
    pin.release();
    try subject.uninstall("keco-create-map");
}

test "enable keeps a skill disabled until its dependency is available" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io, .version = "1.0.0", .dependency_available = false };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();
    const operation_id = try subject.prepare(.install, "keco-create-map");
    try subject.approve(operation_id, digest(0x33));

    try std.testing.expectError(error.MissingDependency, subject.setEnabled("keco-create-map", true));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expect(!installed.skills[0].enabled);
    try std.testing.expectEqual(store.InstalledStatus.missing_dependency, installed.skills[0].status);
}

test "dependency reconciliation unlocks without enabling and relocks without uninstalling" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(.{
        .id = "keco-create-map",
        .active_version = "1.0.0",
        .previous_version = null,
        .enabled = false,
        .status = .missing_dependency,
        .accepted_manifest_digest = digest(0x33),
        .accepted_permissions_digest = digest(0x44),
    });
    var fake = FakePipeline{
        .dir = tmp.dir,
        .io = std.testing.io,
        .installed_manifest_digest = digest(0x33),
        .installed_permissions_digest = digest(0x44),
        .requires_keco_mcp = true,
    };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try subject.reconcileDependencies(true);
    var connected = try durable.list();
    try std.testing.expectEqual(store.InstalledStatus.disabled, connected.skills[0].status);
    try std.testing.expect(!connected.skills[0].enabled);
    connected.deinit();

    try subject.reconcileDependencies(false);
    var disconnected = try durable.list();
    defer disconnected.deinit();
    try std.testing.expectEqual(store.InstalledStatus.missing_dependency, disconnected.skills[0].status);
    try std.testing.expect(!disconnected.skills[0].enabled);
    try std.testing.expectEqualStrings("keco-create-map", disconnected.skills[0].id);
}

test "enable requires new approval when revalidated digests differ" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(.{
        .id = "keco-create-map",
        .active_version = "1.0.0",
        .previous_version = null,
        .enabled = false,
        .status = .disabled,
        .accepted_manifest_digest = digest(0x33),
        .accepted_permissions_digest = digest(0x44),
    });
    var fake = FakePipeline{
        .dir = tmp.dir,
        .io = std.testing.io,
        .installed_permissions_digest = digest(0x99),
    };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try std.testing.expectError(error.ApprovalRequired, subject.setEnabled("keco-create-map", true));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expect(!installed.skills[0].enabled);
}

test "runtime incompatibility is rejected before staging or durable mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io, .compatible = false };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try std.testing.expectError(error.IncompatibleRuntime, subject.prepare(.install, "keco-create-map"));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expectEqual(@as(usize, 0), installed.skills.len);
    try std.testing.expect((try durable.readJournal()) == null);
}

test "a pending recovery journal blocks a new operation without being deleted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.writeJournal(.{
        .operation_id = "recover-op",
        .kind = .install,
        .skill_id = "keco-create-map",
        .target_version = "1.0.0",
        .manifest_digest = digest(0x33),
        .phase = .extracting,
        .staging_path = "staging/recover-op",
        .pre_registry_digest = try durable.registryDigest(),
    });
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io, .compatible = false };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try std.testing.expectError(error.RecoveryRequired, subject.prepare(.install, "keco-create-map"));
    var journal = (try durable.readJournal()).?;
    defer journal.deinit();
    try std.testing.expectEqualStrings("recover-op", journal.operation_id);
}

test "phase failure removes journal and staging and releases the mutation lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io, .fail_phase = .validating };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try std.testing.expectError(error.InjectedPipelineFailure, subject.prepare(.install, "keco-create-map"));
    try std.testing.expect((try durable.readJournal()) == null);
    var staging = try tmp.dir.openDir(std.testing.io, "staging", .{ .iterate = true });
    defer staging.close(std.testing.io);
    var entries = staging.iterate();
    try std.testing.expect((try entries.next(std.testing.io)) == null);

    var lock = try durable.acquireMutation();
    lock.release();
}

test "recovery removes a moved target when the durable registry still names the old version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(installedRecord("keco-create-map", "1.1.0"));
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-map/1.2.0");
    try durable.writeJournal(.{
        .operation_id = "commit-op",
        .kind = .upgrade,
        .skill_id = "keco-create-map",
        .target_version = "1.2.0",
        .manifest_digest = digest(0x33),
        .phase = .committing,
        .staging_path = "staging/commit-op",
        .pre_registry_digest = try durable.registryDigest(),
    });
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();
    try subject.recover();

    try std.testing.expect(!durable.packageExists("keco-create-map", "1.2.0"));
    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expectEqualStrings("1.1.0", installed.skills[0].active_version);
    try std.testing.expect((try durable.readJournal()) == null);
}

test "recovery refuses a registry switch whose target package is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(installedRecord("keco-create-map", "1.2.0"));
    try durable.writeJournal(.{
        .operation_id = "commit-op",
        .kind = .upgrade,
        .skill_id = "keco-create-map",
        .target_version = "1.2.0",
        .manifest_digest = digest(0x33),
        .phase = .committing,
        .staging_path = "staging/commit-op",
        .pre_registry_digest = digest(0x55),
    });
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();
    try std.testing.expectError(error.RecoveryRequired, subject.recover());

    var installed = try durable.list();
    defer installed.deinit();
    try std.testing.expectEqualStrings("1.2.0", installed.skills[0].active_version);
    try std.testing.expect(!installed.skills[0].enabled);
    try std.testing.expectEqual(store.InstalledStatus.failed, installed.skills[0].status);
    var journal = (try durable.readJournal()).?;
    journal.deinit();
}

test "recovery retries cleanup of a package left after uninstall" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-map/1.0.0");
    var fake = FakePipeline{ .dir = tmp.dir, .io = std.testing.io };
    var subject = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, fake.interface());
    defer subject.deinit();

    try subject.recover();

    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(std.testing.io, "packages/keco-create-map", .{}));
}
