const std = @import("std");
const store_module = @import("store");
const types = @import("types");

pub const OperationKind = store_module.OperationKind;
pub const OperationPhase = store_module.OperationPhase;

pub const Candidate = struct {
    version: []const u8,
    manifest_digest: [32]u8,
    permissions_digest: [32]u8,
    runtime_compatible: bool,
    dependency_available: bool,
};

pub const Revalidation = struct {
    manifest_digest: [32]u8,
    permissions_digest: [32]u8,
    runtime_compatible: bool,
    dependency_available: bool,
    requires_keco_mcp: bool = false,
};

pub const PreparedIntent = struct {
    operation_id: []const u8,
    skill_id: []const u8,
    target_version: []const u8,
    manifest_digest: [32]u8,
};

pub const Pipeline = struct {
    context: *anyopaque,
    resolveFn: *const fn (*anyopaque, OperationKind, []const u8) anyerror!Candidate,
    runPhaseFn: *const fn (*anyopaque, OperationPhase, []const u8, []const u8, Candidate) anyerror!void,
    revalidateInstalledFn: *const fn (*anyopaque, []const u8, []const u8) anyerror!Revalidation,

    fn resolve(self: Pipeline, kind: OperationKind, id: []const u8) !Candidate {
        return self.resolveFn(self.context, kind, id);
    }

    fn runPhase(self: Pipeline, phase_value: OperationPhase, operation_id: []const u8, id: []const u8, candidate: Candidate) !void {
        return self.runPhaseFn(self.context, phase_value, operation_id, id, candidate);
    }

    fn revalidateInstalled(self: Pipeline, id: []const u8, version: []const u8) !Revalidation {
        return self.revalidateInstalledFn(self.context, id, version);
    }
};

const ActiveOperation = struct {
    kind: OperationKind,
    skill_id: []u8,
    candidate: Candidate,
    owned_version: []u8,
    pre_registry_digest: [32]u8,

    fn deinit(self: *ActiveOperation, allocator: std.mem.Allocator) void {
        allocator.free(self.skill_id);
        allocator.free(self.owned_version);
        self.* = undefined;
    }
};

pub const Installer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *store_module.Store,
    pipeline: Pipeline,
    active: ?ActiveOperation = null,
    operation_id: [32]u8 = [_]u8{0} ** 32,
    operation_phase: OperationPhase = .completed,
    has_operation: bool = false,
    mutation: ?store_module.MutationGuard = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, durable_store: *store_module.Store, pipeline: Pipeline) Installer {
        return .{ .allocator = allocator, .io = io, .store = durable_store, .pipeline = pipeline };
    }

    pub fn deinit(self: *Installer) void {
        if (self.active) |*active| active.deinit(self.allocator);
        self.active = null;
        self.releaseMutation();
    }

    pub fn prepare(self: *Installer, kind: OperationKind, skill_id: []const u8) ![]const u8 {
        if (self.active != null) return error.OperationBusy;
        self.mutation = try self.store.acquireMutation();
        const pending_journal = self.store.readJournal() catch |err| {
            self.releaseMutation();
            return err;
        };
        if (pending_journal) |value| {
            var journal = value;
            journal.deinit();
            self.releaseMutation();
            return error.RecoveryRequired;
        }
        errdefer self.cleanupFailed();
        _ = try types.SkillId.parse(skill_id);
        var candidate = try self.pipeline.resolve(kind, skill_id);
        _ = try types.StableVersion.parse(candidate.version);
        if (!candidate.runtime_compatible) return error.IncompatibleRuntime;
        try self.checkVersion(kind, skill_id, candidate.version);

        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        self.operation_id = std.fmt.bytesToHex(random, .lower);
        self.has_operation = true;
        const owned_version = try self.allocator.dupe(u8, candidate.version);
        var ownership_transferred = false;
        errdefer if (!ownership_transferred) self.allocator.free(owned_version);
        const owned_skill_id = try self.allocator.dupe(u8, skill_id);
        errdefer if (!ownership_transferred) self.allocator.free(owned_skill_id);
        candidate.version = owned_version;
        const pre_registry_digest = try self.store.registryDigest();
        self.active = .{
            .kind = kind,
            .skill_id = owned_skill_id,
            .candidate = candidate,
            .owned_version = owned_version,
            .pre_registry_digest = pre_registry_digest,
        };
        ownership_transferred = true;
        try self.transition(.queued);
        inline for (.{ .downloading, .verifying, .extracting, .validating }) |next| {
            try self.transition(next);
            try self.pipeline.runPhase(next, &self.operation_id, skill_id, candidate);
        }
        try self.transition(.awaiting_confirmation);
        return &self.operation_id;
    }

    pub fn approve(self: *Installer, operation_id: []const u8, manifest_digest: [32]u8) !void {
        const active = if (self.active) |*value| value else return error.UnknownOperation;
        try self.requireOperation(operation_id);
        if (self.operation_phase != .awaiting_confirmation) return error.InvalidOperationPhase;
        if (!std.crypto.timing_safe.eql([32]u8, manifest_digest, active.candidate.manifest_digest))
            return error.ApprovalMismatch;
        try self.transition(.committing);
        try self.store.moveStagedVersion(operation_id, active.skill_id, active.candidate.version);

        var existing = try self.store.list();
        defer existing.deinit();
        const previous = if (existing.find(active.skill_id)) |record| record.active_version else null;
        try self.store.commitSkill(.{
            .id = active.skill_id,
            .active_version = active.candidate.version,
            .previous_version = previous,
            .enabled = active.candidate.dependency_available,
            .status = if (active.candidate.dependency_available) .ready else .missing_dependency,
            .accepted_manifest_digest = active.candidate.manifest_digest,
            .accepted_permissions_digest = active.candidate.permissions_digest,
        });
        try self.store.clearJournal();
        try self.removeOperationTree("downloads", operation_id);
        self.operation_phase = .completed;
        active.deinit(self.allocator);
        self.active = null;
        self.releaseMutation();
    }

    pub fn preparedIntent(self: *Installer, operation_id: []const u8) !PreparedIntent {
        const active = if (self.active) |*value| value else return error.UnknownOperation;
        try self.requireOperation(operation_id);
        if (self.operation_phase != .awaiting_confirmation) return error.InvalidOperationPhase;
        return .{
            .operation_id = &self.operation_id,
            .skill_id = active.skill_id,
            .target_version = active.candidate.version,
            .manifest_digest = active.candidate.manifest_digest,
        };
    }

    pub fn cancel(self: *Installer, operation_id: []const u8) !void {
        const active = if (self.active) |*value| value else return error.UnknownOperation;
        try self.requireOperation(operation_id);
        if (self.operation_phase == .committing or self.operation_phase == .completed)
            return error.CannotCancelCommit;
        try self.removeOperationTree("staging", operation_id);
        try self.removeOperationTree("downloads", operation_id);
        try self.store.clearJournal();
        self.operation_phase = .cancelled;
        active.deinit(self.allocator);
        self.active = null;
        self.releaseMutation();
    }

    pub fn phase(self: *Installer, operation_id: []const u8) !OperationPhase {
        try self.requireOperation(operation_id);
        return self.operation_phase;
    }

    pub fn setEnabled(self: *Installer, skill_id: []const u8, enabled: bool) !void {
        if (self.active != null) return error.OperationBusy;
        var mutation = try self.store.acquireMutation();
        defer mutation.release();
        if (enabled) {
            var installed = try self.store.list();
            defer installed.deinit();
            const record = installed.find(skill_id) orelse return error.UnknownSkill;
            const validation = try self.pipeline.revalidateInstalled(record.id, record.active_version);
            if (!validation.runtime_compatible) return error.IncompatibleRuntime;
            if (!validation.dependency_available) return error.MissingDependency;
            if (!std.crypto.timing_safe.eql([32]u8, validation.manifest_digest, record.accepted_manifest_digest) or
                !std.crypto.timing_safe.eql([32]u8, validation.permissions_digest, record.accepted_permissions_digest))
                return error.ApprovalRequired;
        }
        try self.store.setEnabled(skill_id, enabled);
    }

    pub fn reconcileDependencies(self: *Installer, keco_mcp_available: bool) !void {
        if (self.active != null) return error.OperationBusy;
        var mutation = try self.store.acquireMutation();
        defer mutation.release();
        var installed = try self.store.list();
        defer installed.deinit();
        for (installed.skills) |record| {
            const validation = try self.pipeline.revalidateInstalled(record.id, record.active_version);
            if (!validation.requires_keco_mcp) continue;
            if (!validation.runtime_compatible) return error.IncompatibleRuntime;
            if (!std.crypto.timing_safe.eql([32]u8, validation.manifest_digest, record.accepted_manifest_digest) or
                !std.crypto.timing_safe.eql([32]u8, validation.permissions_digest, record.accepted_permissions_digest))
                return error.ApprovalRequired;
            try self.store.setDependencyStatus(record.id, keco_mcp_available);
        }
    }

    pub fn uninstall(self: *Installer, skill_id: []const u8) !void {
        if (self.active != null) return error.OperationBusy;
        var mutation = try self.store.acquireMutation();
        defer mutation.release();
        try self.store.removeSkill(skill_id);
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "packages/{s}", .{skill_id});
        self.store.removeTree(path) catch {};
    }

    pub fn recover(self: *Installer) !void {
        if (self.active != null) return error.OperationBusy;
        var mutation = try self.store.acquireMutation();
        defer mutation.release();
        const maybe_journal = try self.store.readJournal();
        if (maybe_journal == null) {
            try self.store.cleanupOrphanedPackages();
            return;
        }
        var journal = maybe_journal.?;
        defer journal.deinit();
        switch (journal.phase) {
            .queued, .downloading, .verifying, .extracting, .validating, .awaiting_confirmation => {
                try self.store.removeTree(journal.staging_path);
                try self.removeOperationTree("downloads", journal.operation_id);
                try self.store.clearJournal();
            },
            .committing => {
                var installed = try self.store.list();
                defer installed.deinit();
                if (installed.find(journal.skill_id)) |record| {
                    if (!std.mem.eql(u8, record.active_version, journal.target_version)) {
                        var target_buffer: [256]u8 = undefined;
                        const target = try std.fmt.bufPrint(&target_buffer, "packages/{s}/{s}", .{ journal.skill_id, journal.target_version });
                        try self.store.removeTree(target);
                    } else if (!self.store.packageExists(journal.skill_id, journal.target_version)) {
                        try self.store.markFailed(journal.skill_id);
                        return error.RecoveryRequired;
                    }
                } else {
                    var target_buffer: [256]u8 = undefined;
                    const target = try std.fmt.bufPrint(&target_buffer, "packages/{s}/{s}", .{ journal.skill_id, journal.target_version });
                    try self.store.removeTree(target);
                }
                try self.store.clearJournal();
            },
            .completed, .failed, .cancelled, .rolled_back => try self.store.clearJournal(),
        }
        try self.store.cleanupOrphanedPackages();
    }

    fn transition(self: *Installer, next: OperationPhase) !void {
        const active = if (self.active) |*value| value else return error.UnknownOperation;
        self.operation_phase = next;
        var staging_buffer: [128]u8 = undefined;
        const staging = try std.fmt.bufPrint(&staging_buffer, "staging/{s}", .{&self.operation_id});
        try self.store.writeJournal(.{
            .operation_id = &self.operation_id,
            .kind = active.kind,
            .skill_id = active.skill_id,
            .target_version = active.candidate.version,
            .manifest_digest = active.candidate.manifest_digest,
            .phase = next,
            .staging_path = staging,
            .pre_registry_digest = active.pre_registry_digest,
        });
    }

    fn checkVersion(self: *Installer, kind: OperationKind, skill_id: []const u8, target: []const u8) !void {
        var installed = try self.store.list();
        defer installed.deinit();
        const current = installed.find(skill_id);
        switch (kind) {
            .install => if (current != null) return error.AlreadyInstalled,
            .upgrade => {
                const existing = current orelse return error.UnknownSkill;
                if (compareVersions(target, existing.active_version) != .gt) return error.InvalidUpgradeVersion;
            },
        }
    }

    fn requireOperation(self: *Installer, operation_id: []const u8) !void {
        if (!self.has_operation or !std.mem.eql(u8, operation_id, &self.operation_id))
            return error.UnknownOperation;
    }

    fn removeOperationTree(self: *Installer, prefix: []const u8, operation_id: []const u8) !void {
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ prefix, operation_id });
        try self.store.removeTree(path);
    }

    fn cleanupFailed(self: *Installer) void {
        if (self.has_operation) {
            self.removeOperationTree("staging", &self.operation_id) catch {};
            self.removeOperationTree("downloads", &self.operation_id) catch {};
        }
        self.store.clearJournal() catch {};
        self.operation_phase = .failed;
        if (self.active) |*active| active.deinit(self.allocator);
        self.active = null;
        self.releaseMutation();
    }

    fn releaseMutation(self: *Installer) void {
        if (self.mutation) |*mutation| mutation.release();
        self.mutation = null;
    }
};

fn compareVersions(left: []const u8, right: []const u8) std.math.Order {
    var left_parts = std.mem.splitScalar(u8, left, '.');
    var right_parts = std.mem.splitScalar(u8, right, '.');
    while (left_parts.next()) |left_part| {
        const right_part = right_parts.next().?;
        const left_number = std.fmt.parseInt(u64, left_part, 10) catch unreachable;
        const right_number = std.fmt.parseInt(u64, right_part, 10) catch unreachable;
        if (left_number < right_number) return .lt;
        if (left_number > right_number) return .gt;
    }
    return .eq;
}
