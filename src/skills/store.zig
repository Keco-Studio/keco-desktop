const std = @import("std");
const builtin = @import("builtin");
const types = @import("types");

const Sha256 = std.crypto.hash.sha2.Sha256;
const installed_file = "installed.json";
const journal_file = "install-journal.json";
const max_state_bytes = 4 * 1024 * 1024;

pub const InstalledStatus = types.InstalledStatus;
pub const OperationKind = enum { install, upgrade };
pub const OperationPhase = enum {
    queued,
    downloading,
    verifying,
    extracting,
    validating,
    awaiting_confirmation,
    committing,
    completed,
    failed,
    cancelled,
    rolled_back,
};

pub const RecordInput = struct {
    id: []const u8,
    active_version: []const u8,
    previous_version: ?[]const u8,
    enabled: bool,
    status: InstalledStatus,
    accepted_manifest_digest: [Sha256.digest_length]u8,
    accepted_permissions_digest: [Sha256.digest_length]u8,
};

pub const InstalledSkill = struct {
    id: []u8,
    active_version: []u8,
    previous_version: ?[]u8,
    enabled: bool,
    status: InstalledStatus,
    accepted_manifest_digest: [Sha256.digest_length]u8,
    accepted_permissions_digest: [Sha256.digest_length]u8,
};

pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    skills: []InstalledSkill,

    pub fn deinit(self: *Snapshot) void {
        for (self.skills) |skill| {
            self.allocator.free(skill.id);
            self.allocator.free(skill.active_version);
            if (skill.previous_version) |previous| self.allocator.free(previous);
        }
        self.allocator.free(self.skills);
        self.* = undefined;
    }

    pub fn find(self: Snapshot, id: []const u8) ?InstalledSkill {
        for (self.skills) |skill| if (std.mem.eql(u8, skill.id, id)) return skill;
        return null;
    }
};

pub const JournalInput = struct {
    operation_id: []const u8,
    kind: OperationKind,
    skill_id: []const u8,
    target_version: []const u8,
    manifest_digest: [Sha256.digest_length]u8,
    phase: OperationPhase,
    staging_path: []const u8,
    pre_registry_digest: [Sha256.digest_length]u8,
};

pub const Journal = struct {
    allocator: std.mem.Allocator,
    operation_id: []u8,
    kind: OperationKind,
    skill_id: []u8,
    target_version: []u8,
    manifest_digest: [Sha256.digest_length]u8,
    phase: OperationPhase,
    staging_path: []u8,
    pre_registry_digest: [Sha256.digest_length]u8,

    pub fn deinit(self: *Journal) void {
        self.allocator.free(self.operation_id);
        self.allocator.free(self.skill_id);
        self.allocator.free(self.target_version);
        self.allocator.free(self.staging_path);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    pins: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Store {
        try restrictDirectory(root, io, ".");
        inline for (.{ "packages", "downloads", "staging" }) |name| {
            _ = try root.createDirPathStatus(io, name, privateDirectoryPermissions());
            try restrictDirectory(root, io, name);
        }
        if (root.statFile(io, installed_file, .{})) |_| {} else |err| switch (err) {
            error.FileNotFound => try atomicWrite(root, io, installed_file, "{\"schemaVersion\":1,\"skills\":{}}"),
            else => return err,
        }
        try restrictControlFile(root, io, installed_file);
        if (root.statFile(io, journal_file, .{})) |_| {
            try restrictControlFile(root, io, journal_file);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var result = Store{ .allocator = allocator, .io = io, .root = root };
        errdefer result.deinit();
        var checked = try result.list();
        checked.deinit();
        return result;
    }

    pub fn deinit(self: *Store) void {
        var iterator = self.pins.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.pins.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn list(self: *Store) !Snapshot {
        const bytes = self.root.readFileAlloc(self.io, installed_file, self.allocator, .limited(max_state_bytes)) catch
            return error.InvalidInstalledState;
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{
            .allocate = .alloc_always,
            .max_value_len = max_state_bytes,
        }) catch return error.InvalidInstalledState;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidInstalledState;
        const root_object = parsed.value.object;
        try exactFields(root_object, &.{ "schemaVersion", "skills" }, error.InvalidInstalledState);
        const schema = root_object.get("schemaVersion").?;
        const skills_value = root_object.get("skills").?;
        if (schema != .integer or schema.integer != 1 or skills_value != .object)
            return error.InvalidInstalledState;

        var skills = try std.ArrayList(InstalledSkill).initCapacity(self.allocator, skills_value.object.count());
        errdefer {
            for (skills.items) |skill| deinitSkill(self.allocator, skill);
            skills.deinit(self.allocator);
        }
        var iterator = skills_value.object.iterator();
        while (iterator.next()) |entry| {
            const id = entry.key_ptr.*;
            _ = types.SkillId.parse(id) catch return error.InvalidInstalledState;
            if (entry.value_ptr.* != .object) return error.InvalidInstalledState;
            const object = entry.value_ptr.object;
            try exactFields(object, &.{
                "activeVersion",          "previousVersion",           "enabled", "status",
                "acceptedManifestDigest", "acceptedPermissionsDigest",
            }, error.InvalidInstalledState);
            const active = try stateString(object, "activeVersion");
            _ = types.StableVersion.parse(active) catch return error.InvalidInstalledState;
            const previous_value = object.get("previousVersion").?;
            var previous: ?[]u8 = null;
            if (previous_value != .null) {
                if (previous_value != .string) return error.InvalidInstalledState;
                _ = types.StableVersion.parse(previous_value.string) catch return error.InvalidInstalledState;
                previous = try self.allocator.dupe(u8, previous_value.string);
            }
            errdefer if (previous) |value| self.allocator.free(value);
            const enabled_value = object.get("enabled").?;
            if (enabled_value != .bool) return error.InvalidInstalledState;
            const status_text = try stateString(object, "status");
            const status = std.meta.stringToEnum(InstalledStatus, status_text) orelse return error.InvalidInstalledState;
            try skills.append(self.allocator, .{
                .id = try self.allocator.dupe(u8, id),
                .active_version = try self.allocator.dupe(u8, active),
                .previous_version = previous,
                .enabled = enabled_value.bool,
                .status = status,
                .accepted_manifest_digest = parseDigest(try stateString(object, "acceptedManifestDigest")) catch return error.InvalidInstalledState,
                .accepted_permissions_digest = parseDigest(try stateString(object, "acceptedPermissionsDigest")) catch return error.InvalidInstalledState,
            });
        }
        std.mem.sort(InstalledSkill, skills.items, {}, lessSkill);
        return .{ .allocator = self.allocator, .skills = try skills.toOwnedSlice(self.allocator) };
    }

    pub fn commitSkill(self: *Store, input: RecordInput) !void {
        try validateRecord(input);
        var current = try self.list();
        defer current.deinit();
        var records = try std.ArrayList(RecordInput).initCapacity(self.allocator, current.skills.len + 1);
        defer records.deinit(self.allocator);
        var replaced = false;
        for (current.skills) |skill| {
            if (std.mem.eql(u8, skill.id, input.id)) {
                try records.append(self.allocator, input);
                replaced = true;
            } else try records.append(self.allocator, inputFromSkill(skill));
        }
        if (!replaced) try records.append(self.allocator, input);
        std.mem.sort(RecordInput, records.items, {}, lessRecord);
        try self.writeRecords(records.items);
    }

    pub fn removeSkill(self: *Store, id: []const u8) !void {
        _ = try types.SkillId.parse(id);
        if (self.isPinned(id)) return error.OperationBusy;
        var current = try self.list();
        defer current.deinit();
        var records = try std.ArrayList(RecordInput).initCapacity(self.allocator, current.skills.len);
        defer records.deinit(self.allocator);
        var found = false;
        for (current.skills) |skill| {
            if (std.mem.eql(u8, skill.id, id)) found = true else try records.append(self.allocator, inputFromSkill(skill));
        }
        if (!found) return error.UnknownSkill;
        try self.writeRecords(records.items);
    }

    pub fn setEnabled(self: *Store, id: []const u8, enabled: bool) !void {
        var current = try self.list();
        defer current.deinit();
        const found = current.find(id) orelse return error.UnknownSkill;
        try self.commitSkill(.{
            .id = found.id,
            .active_version = found.active_version,
            .previous_version = found.previous_version,
            .enabled = enabled,
            .status = if (enabled) .ready else .disabled,
            .accepted_manifest_digest = found.accepted_manifest_digest,
            .accepted_permissions_digest = found.accepted_permissions_digest,
        });
    }

    pub fn setDependencyStatus(self: *Store, id: []const u8, available: bool) !void {
        var current = try self.list();
        defer current.deinit();
        const found = current.find(id) orelse return error.UnknownSkill;
        try self.commitSkill(.{
            .id = found.id,
            .active_version = found.active_version,
            .previous_version = found.previous_version,
            .enabled = found.enabled,
            .status = if (available)
                if (found.enabled) .ready else .disabled
            else
                .missing_dependency,
            .accepted_manifest_digest = found.accepted_manifest_digest,
            .accepted_permissions_digest = found.accepted_permissions_digest,
        });
    }

    pub fn markFailed(self: *Store, id: []const u8) !void {
        var current = try self.list();
        defer current.deinit();
        const found = current.find(id) orelse return error.UnknownSkill;
        try self.commitSkill(.{
            .id = found.id,
            .active_version = found.active_version,
            .previous_version = found.previous_version,
            .enabled = false,
            .status = .failed,
            .accepted_manifest_digest = found.accepted_manifest_digest,
            .accepted_permissions_digest = found.accepted_permissions_digest,
        });
    }

    pub fn pin(self: *Store, id: []const u8) !VersionPin {
        var current = try self.list();
        defer current.deinit();
        const skill = current.find(id) orelse return error.UnknownSkill;
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ id, skill.active_version });
        errdefer self.allocator.free(key);
        const entry = try self.pins.getOrPut(self.allocator, key);
        if (entry.found_existing) {
            self.allocator.free(key);
            entry.value_ptr.* += 1;
        } else entry.value_ptr.* = 1;
        return .{
            .store = self,
            .key = entry.key_ptr.*,
            .version_value = try self.allocator.dupe(u8, skill.active_version),
        };
    }

    pub fn acquireMutation(self: *Store) !MutationGuard {
        const file = self.root.createFile(self.io, "mutation.lock", .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = privateFilePermissions(),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.OperationBusy,
            else => return err,
        };
        errdefer file.close(self.io);
        try restrictControlFile(self.root, self.io, "mutation.lock");
        return .{ .file = file, .io = self.io };
    }

    pub fn registryDigest(self: *Store) ![Sha256.digest_length]u8 {
        const bytes = try self.root.readFileAlloc(self.io, installed_file, self.allocator, .limited(max_state_bytes));
        defer self.allocator.free(bytes);
        var result: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &result, .{});
        return result;
    }

    pub fn writeJournal(self: *Store, input: JournalInput) !void {
        try validateJournal(input);
        const manifest_hex = std.fmt.bytesToHex(input.manifest_digest, .lower);
        const pre_hex = std.fmt.bytesToHex(input.pre_registry_digest, .lower);
        var manifest_text: [71]u8 = undefined;
        var pre_text: [71]u8 = undefined;
        @memcpy(manifest_text[0..7], "sha256:");
        @memcpy(manifest_text[7..], &manifest_hex);
        @memcpy(pre_text[0..7], "sha256:");
        @memcpy(pre_text[7..], &pre_hex);
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, .{
            .schemaVersion = 1,
            .operationId = input.operation_id,
            .kind = input.kind,
            .skillId = input.skill_id,
            .targetVersion = input.target_version,
            .manifestDigest = &manifest_text,
            .phase = input.phase,
            .stagingPath = input.staging_path,
            .preRegistryDigest = &pre_text,
        }, .{});
        defer self.allocator.free(bytes);
        try atomicWrite(self.root, self.io, journal_file, bytes);
    }

    pub fn readJournal(self: *Store) !?Journal {
        const bytes = self.root.readFileAlloc(self.io, journal_file, self.allocator, .limited(max_state_bytes)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return error.InvalidJournal,
        };
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{
            .allocate = .alloc_always,
            .max_value_len = max_state_bytes,
        }) catch return error.InvalidJournal;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidJournal;
        const object = parsed.value.object;
        try exactFields(object, &.{
            "schemaVersion",  "operationId", "kind",        "skillId",           "targetVersion",
            "manifestDigest", "phase",       "stagingPath", "preRegistryDigest",
        }, error.InvalidJournal);
        const schema = object.get("schemaVersion").?;
        if (schema != .integer or schema.integer != 1) return error.InvalidJournal;
        const operation_id = try journalString(object, "operationId");
        const kind = std.meta.stringToEnum(OperationKind, try journalString(object, "kind")) orelse return error.InvalidJournal;
        const skill_id = try journalString(object, "skillId");
        const target_version = try journalString(object, "targetVersion");
        const phase = std.meta.stringToEnum(OperationPhase, try journalString(object, "phase")) orelse return error.InvalidJournal;
        const staging_path = try journalString(object, "stagingPath");
        const input = JournalInput{
            .operation_id = operation_id,
            .kind = kind,
            .skill_id = skill_id,
            .target_version = target_version,
            .manifest_digest = parseDigest(try journalString(object, "manifestDigest")) catch return error.InvalidJournal,
            .phase = phase,
            .staging_path = staging_path,
            .pre_registry_digest = parseDigest(try journalString(object, "preRegistryDigest")) catch return error.InvalidJournal,
        };
        validateJournal(input) catch return error.InvalidJournal;
        return .{
            .allocator = self.allocator,
            .operation_id = try self.allocator.dupe(u8, operation_id),
            .kind = kind,
            .skill_id = try self.allocator.dupe(u8, skill_id),
            .target_version = try self.allocator.dupe(u8, target_version),
            .manifest_digest = input.manifest_digest,
            .phase = phase,
            .staging_path = try self.allocator.dupe(u8, staging_path),
            .pre_registry_digest = input.pre_registry_digest,
        };
    }

    pub fn clearJournal(self: *Store) !void {
        self.root.deleteFile(self.io, journal_file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn removeTree(self: *Store, relative_path: []const u8) !void {
        if (!safeInternalPath(relative_path)) return error.InvalidInternalPath;
        try self.root.deleteTree(self.io, relative_path);
    }

    pub fn moveStagedVersion(self: *Store, operation_id: []const u8, skill_id: []const u8, version: []const u8) !void {
        _ = try types.SkillId.parse(skill_id);
        _ = try types.StableVersion.parse(version);
        if (!safeComponent(operation_id)) return error.InvalidInternalPath;
        var parent_buffer: [256]u8 = undefined;
        const parent = try std.fmt.bufPrint(&parent_buffer, "packages/{s}", .{skill_id});
        _ = try self.root.createDirPathStatus(self.io, parent, privateDirectoryPermissions());
        try restrictDirectory(self.root, self.io, parent);
        var source_buffer: [256]u8 = undefined;
        const source = try std.fmt.bufPrint(&source_buffer, "staging/{s}", .{operation_id});
        var destination_buffer: [256]u8 = undefined;
        const destination = try std.fmt.bufPrint(&destination_buffer, "packages/{s}/{s}", .{ skill_id, version });
        self.root.renamePreserve(source, self.root, destination, self.io) catch |err| switch (err) {
            error.PathAlreadyExists => return error.VersionAlreadyExists,
            else => return err,
        };
    }

    pub fn packageExists(self: *Store, skill_id: []const u8, version: []const u8) bool {
        var buffer: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "packages/{s}/{s}", .{ skill_id, version }) catch return false;
        var dir = self.root.openDir(self.io, path, .{}) catch return false;
        dir.close(self.io);
        return true;
    }

    pub fn cleanupOrphanedPackages(self: *Store) !void {
        var installed = try self.list();
        defer installed.deinit();
        var packages = try self.root.openDir(self.io, "packages", .{ .iterate = true });
        defer packages.close(self.io);
        var iterator = packages.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            _ = types.SkillId.parse(entry.name) catch continue;
            if (installed.find(entry.name) != null or self.isPinned(entry.name)) continue;
            var path_buffer: [128]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "packages/{s}", .{entry.name});
            try self.removeTree(path);
        }
    }

    fn writeRecords(self: *Store, records: []const RecordInput) !void {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        var stringify: std.json.Stringify = .{ .writer = &output.writer };
        try stringify.beginObject();
        try stringify.objectField("schemaVersion");
        try stringify.write(1);
        try stringify.objectField("skills");
        try stringify.beginObject();
        for (records) |record| {
            try validateRecord(record);
            const manifest_hex = std.fmt.bytesToHex(record.accepted_manifest_digest, .lower);
            const permissions_hex = std.fmt.bytesToHex(record.accepted_permissions_digest, .lower);
            var manifest_text: [71]u8 = undefined;
            var permissions_text: [71]u8 = undefined;
            @memcpy(manifest_text[0..7], "sha256:");
            @memcpy(manifest_text[7..], &manifest_hex);
            @memcpy(permissions_text[0..7], "sha256:");
            @memcpy(permissions_text[7..], &permissions_hex);
            try stringify.objectField(record.id);
            try stringify.write(.{
                .activeVersion = record.active_version,
                .previousVersion = record.previous_version,
                .enabled = record.enabled,
                .status = record.status,
                .acceptedManifestDigest = &manifest_text,
                .acceptedPermissionsDigest = &permissions_text,
            });
        }
        try stringify.endObject();
        try stringify.endObject();
        try atomicWrite(self.root, self.io, installed_file, output.written());
    }

    fn isPinned(self: *Store, id: []const u8) bool {
        var iterator = self.pins.iterator();
        while (iterator.next()) |entry| {
            const separator = std.mem.indexOfScalar(u8, entry.key_ptr.*, 0) orelse continue;
            if (std.mem.eql(u8, entry.key_ptr.*[0..separator], id) and entry.value_ptr.* > 0) return true;
        }
        return false;
    }
};

pub const MutationGuard = struct {
    file: std.Io.File,
    io: std.Io,
    released: bool = false,

    pub fn release(self: *MutationGuard) void {
        if (self.released) return;
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.released = true;
    }
};

pub const VersionPin = struct {
    store: *Store,
    key: []const u8,
    version_value: []u8,
    released: bool = false,

    pub fn version(self: VersionPin) []const u8 {
        return self.version_value;
    }

    pub fn release(self: *VersionPin) void {
        if (self.released) return;
        if (self.store.pins.getPtr(self.key)) |count| {
            if (count.* > 1) count.* -= 1 else {
                const removed = self.store.pins.fetchRemove(self.key).?;
                self.store.allocator.free(removed.key);
            }
        }
        self.store.allocator.free(self.version_value);
        self.released = true;
    }
};

fn atomicWrite(dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var atomic = try dir.createFileAtomic(io, path, .{
        .replace = true,
        .permissions = privateFilePermissions(),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn privateFilePermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_file;
    return .fromMode(0o600);
}

fn privateDirectoryPermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_dir;
    return .fromMode(0o700);
}

fn restrictDirectory(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    try dir.setFilePermissions(io, path, privateDirectoryPermissions(), .{});
}

fn restrictControlFile(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    try dir.setFilePermissions(io, path, privateFilePermissions(), .{});
}

fn validateRecord(record: RecordInput) !void {
    _ = try types.SkillId.parse(record.id);
    _ = try types.StableVersion.parse(record.active_version);
    if (record.previous_version) |previous| _ = try types.StableVersion.parse(previous);
    if (record.enabled and record.status != .ready and record.status != .update_available)
        return error.InvalidInstalledState;
}

fn validateJournal(input: JournalInput) !void {
    if (!safeComponent(input.operation_id)) return error.InvalidJournal;
    _ = types.SkillId.parse(input.skill_id) catch return error.InvalidJournal;
    _ = types.StableVersion.parse(input.target_version) catch return error.InvalidJournal;
    var expected_buffer: [256]u8 = undefined;
    const expected = std.fmt.bufPrint(&expected_buffer, "staging/{s}", .{input.operation_id}) catch return error.InvalidJournal;
    if (!std.mem.eql(u8, input.staging_path, expected)) return error.InvalidJournal;
}

fn safeComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    for (value) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-')) return false;
    return true;
}

fn safeInternalPath(value: []const u8) bool {
    return (std.mem.startsWith(u8, value, "staging/") or
        std.mem.startsWith(u8, value, "downloads/") or
        std.mem.startsWith(u8, value, "packages/")) and
        std.mem.indexOf(u8, value, "..") == null and
        std.mem.indexOfScalar(u8, value, '\\') == null and
        !std.mem.endsWith(u8, value, "/");
}

fn exactFields(object: std.json.ObjectMap, expected: []const []const u8, comptime failure: anyerror) !void {
    if (object.count() != expected.len) return failure;
    for (expected) |field| if (!object.contains(field)) return failure;
}

fn stateString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidInstalledState;
    if (value != .string or value.string.len == 0 or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidInstalledState;
    return value.string;
}

fn journalString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidJournal;
    if (value != .string or value.string.len == 0 or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidJournal;
    return value.string;
}

fn parseDigest(text: []const u8) ![Sha256.digest_length]u8 {
    if (text.len != 71 or !std.mem.startsWith(u8, text, "sha256:")) return error.InvalidDigest;
    var result: [Sha256.digest_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, text[7..]) catch return error.InvalidDigest;
    for (text[7..]) |byte| if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return error.InvalidDigest;
    return result;
}

fn inputFromSkill(skill: InstalledSkill) RecordInput {
    return .{
        .id = skill.id,
        .active_version = skill.active_version,
        .previous_version = skill.previous_version,
        .enabled = skill.enabled,
        .status = skill.status,
        .accepted_manifest_digest = skill.accepted_manifest_digest,
        .accepted_permissions_digest = skill.accepted_permissions_digest,
    };
}

fn deinitSkill(allocator: std.mem.Allocator, skill: InstalledSkill) void {
    allocator.free(skill.id);
    allocator.free(skill.active_version);
    if (skill.previous_version) |previous| allocator.free(previous);
}

fn lessSkill(_: void, left: InstalledSkill, right: InstalledSkill) bool {
    return std.mem.order(u8, left.id, right.id) == .lt;
}

fn lessRecord(_: void, left: RecordInput, right: RecordInput) bool {
    return std.mem.order(u8, left.id, right.id) == .lt;
}
