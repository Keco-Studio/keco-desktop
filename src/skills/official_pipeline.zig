const std = @import("std");
const catalog = @import("catalog");
const installer = @import("installer");
const types = @import("types");
const verifier_module = @import("verifier");

const Ed25519 = std.crypto.sign.Ed25519;

const PendingPackage = struct {
    id: []u8,
    version: []u8,
    entry: catalog.Entry,
    archive_bytes: []u8,
    signature_bytes: []u8,
    metadata: verifier_module.VerifiedPackage,

    fn deinit(self: *PendingPackage, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.version);
        allocator.free(self.archive_bytes);
        allocator.free(self.signature_bytes);
        self.* = undefined;
    }
};

pub const OfficialPipeline = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    transport: catalog.Transport,
    client: catalog.CatalogClient,
    verifier: verifier_module.Verifier,
    current_runtime_version: []const u8,
    keco_mcp_available: bool,
    current_catalog: ?catalog.Catalog = null,
    pending: ?PendingPackage = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        root: std.Io.Dir,
        transport: catalog.Transport,
        public_key: [Ed25519.PublicKey.encoded_length]u8,
        current_runtime_version: []const u8,
        keco_mcp_available: bool,
    ) OfficialPipeline {
        return .{
            .allocator = allocator,
            .io = io,
            .root = root,
            .transport = transport,
            .client = .{ .public_key = public_key },
            .verifier = verifier_module.Verifier.init(public_key),
            .current_runtime_version = current_runtime_version,
            .keco_mcp_available = keco_mcp_available,
        };
    }

    pub fn deinit(self: *OfficialPipeline) void {
        self.clearPending();
        if (self.current_catalog) |*value| value.deinit();
        self.* = undefined;
    }

    pub fn refresh(self: *OfficialPipeline) !void {
        const refreshed = try self.client.refresh(self.allocator, self.transport);
        if (self.current_catalog) |*value| value.deinit();
        self.current_catalog = refreshed;
    }

    pub fn interface(self: *OfficialPipeline) installer.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidateInstalled,
        };
    }

    pub fn setKecoMcpAvailable(self: *OfficialPipeline, available: bool) void {
        self.keco_mcp_available = available;
    }

    fn resolve(
        context: *anyopaque,
        _: installer.OperationKind,
        skill_id: []const u8,
    ) anyerror!installer.Candidate {
        const self: *OfficialPipeline = @ptrCast(@alignCast(context));
        self.clearPending();
        if (self.current_catalog == null) try self.refresh();
        const active_catalog = self.current_catalog orelse return error.CatalogUnavailable;
        const entry = findEntry(active_catalog, skill_id) orelse return error.UnknownSkill;

        const downloaded_archive = try self.transport.get(entry.archive_url, types.Limits.archive_bytes);
        const archive_bytes = try self.allocator.dupe(u8, downloaded_archive);
        errdefer self.allocator.free(archive_bytes);
        const downloaded_signature = try self.transport.get(
            entry.signature_url,
            Ed25519.Signature.encoded_length,
        );
        const signature_bytes = try self.allocator.dupe(u8, downloaded_signature);
        errdefer self.allocator.free(signature_bytes);
        const metadata = try self.verifier.inspectPackage(
            self.allocator,
            archive_bytes,
            signature_bytes,
            entry,
            self.current_runtime_version,
        );
        const owned_id = try self.allocator.dupe(u8, skill_id);
        errdefer self.allocator.free(owned_id);
        const owned_version = try self.allocator.dupe(u8, entry.latest_version.value);
        errdefer self.allocator.free(owned_version);
        self.pending = .{
            .id = owned_id,
            .version = owned_version,
            .entry = entry,
            .archive_bytes = archive_bytes,
            .signature_bytes = signature_bytes,
            .metadata = metadata,
        };
        return .{
            .version = owned_version,
            .manifest_digest = metadata.manifest_digest,
            .permissions_digest = metadata.permissions_digest,
            .runtime_compatible = metadata.runtime_compatible,
            .dependency_available = !metadata.requires_keco_mcp or self.keco_mcp_available,
        };
    }

    fn runPhase(
        context: *anyopaque,
        phase: installer.OperationPhase,
        operation_id: []const u8,
        skill_id: []const u8,
        candidate: installer.Candidate,
    ) anyerror!void {
        const self: *OfficialPipeline = @ptrCast(@alignCast(context));
        const pending = if (self.pending) |*value| value else return error.PackageUnavailable;
        try requireCandidate(pending, skill_id, candidate);
        switch (phase) {
            .extracting => {
                var staging_buffer: [64]u8 = undefined;
                const staging_path = try std.fmt.bufPrint(
                    &staging_buffer,
                    "staging/{s}",
                    .{operation_id},
                );
                try self.root.createDirPath(self.io, staging_path);
                var staging_dir = try self.root.openDir(self.io, staging_path, .{});
                defer staging_dir.close(self.io);
                try self.verifier.verifyAndExtract(
                    self.allocator,
                    self.io,
                    pending.archive_bytes,
                    pending.signature_bytes,
                    pending.entry,
                    staging_dir,
                );
            },
            .validating => self.clearPending(),
            else => {},
        }
    }

    fn revalidateInstalled(
        context: *anyopaque,
        id: []const u8,
        version: []const u8,
    ) anyerror!installer.Revalidation {
        const self: *OfficialPipeline = @ptrCast(@alignCast(context));
        _ = try types.SkillId.parse(id);
        _ = try types.StableVersion.parse(version);
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "packages/{s}/{s}", .{ id, version });
        var package_dir = try self.root.openDir(self.io, path, .{ .iterate = true });
        defer package_dir.close(self.io);
        const checked = try self.verifier.inspectInstalled(
            self.allocator,
            self.io,
            package_dir,
            id,
            version,
            self.current_runtime_version,
        );
        return .{
            .manifest_digest = checked.manifest_digest,
            .permissions_digest = checked.permissions_digest,
            .runtime_compatible = checked.runtime_compatible,
            .dependency_available = !checked.requires_keco_mcp or self.keco_mcp_available,
            .requires_keco_mcp = checked.requires_keco_mcp,
        };
    }

    fn clearPending(self: *OfficialPipeline) void {
        if (self.pending) |*value| value.deinit(self.allocator);
        self.pending = null;
    }
};

fn findEntry(active_catalog: catalog.Catalog, skill_id: []const u8) ?catalog.Entry {
    for (active_catalog.entries) |entry| {
        if (std.mem.eql(u8, entry.id.slice(), skill_id)) return entry;
    }
    return null;
}

fn requireCandidate(
    pending: *const PendingPackage,
    skill_id: []const u8,
    candidate: installer.Candidate,
) !void {
    if (!std.mem.eql(u8, pending.id, skill_id) or
        !std.mem.eql(u8, pending.version, candidate.version) or
        !std.crypto.timing_safe.eql([32]u8, pending.metadata.manifest_digest, candidate.manifest_digest) or
        !std.crypto.timing_safe.eql([32]u8, pending.metadata.permissions_digest, candidate.permissions_digest))
        return error.PackageChanged;
}
