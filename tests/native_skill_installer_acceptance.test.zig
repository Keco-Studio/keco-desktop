const std = @import("std");
const catalog = @import("catalog");
const host = @import("host");
const installer = @import("installer");
const protocol = @import("protocol");
const service = @import("service");
const store = @import("store");
const types = @import("types");
const verifier = @import("verifier");

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const skill_id = "keco-create-map";
const session_secret = [_]u8{0x6b} ** protocol.secret_length;

extern fn keco_miniz_writer_open() ?*anyopaque;
extern fn keco_miniz_writer_add(handle: *anyopaque, name: [*:0]const u8, body: [*]const u8, body_length: usize) i32;
extern fn keco_miniz_writer_finalize(handle: *anyopaque, output: *?*anyopaque, output_length: *usize) i32;
extern fn keco_miniz_writer_close(handle: *anyopaque) void;
extern fn keco_miniz_free(memory: ?*anyopaque) void;

const ZipEntry = struct { name: [:0]const u8, body: []const u8 };

const Package = struct {
    allocator: std.mem.Allocator,
    version: []const u8,
    archive: []u8,
    signature: [Ed25519.Signature.encoded_length]u8,
    archive_digest: [Sha256.digest_length]u8,
    manifest_digest: [Sha256.digest_length]u8,

    fn create(allocator: std.mem.Allocator, key_pair: Ed25519.KeyPair, version: []const u8, marker: []const u8) !Package {
        const skill_markdown = try std.fmt.allocPrint(
            allocator,
            "---\nname: {s}\n---\n{s}\n",
            .{ skill_id, marker },
        );
        defer allocator.free(skill_markdown);
        var skill_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(skill_markdown, &skill_digest, .{});
        const skill_digest_hex = std.fmt.bytesToHex(skill_digest, .lower);
        const manifest = try std.fmt.allocPrint(
            allocator,
            "{{\"schemaVersion\":1,\"id\":\"{s}\",\"displayName\":\"Keco Create Map\",\"version\":\"{s}\",\"description\":\"Map\",\"entry\":\"SKILL.md\",\"minRuntimeVersion\":\"1.0.0\",\"requiredMcp\":[\"keco\"],\"permissions\":[\"prompt:inject\"],\"files\":{{\"SKILL.md\":\"sha256:{s}\"}}}}",
            .{ skill_id, version, &skill_digest_hex },
        );
        defer allocator.free(manifest);

        const archive = try zip(allocator, &.{
            .{ .name = "keco-skill.json", .body = manifest },
            .{ .name = "SKILL.md", .body = skill_markdown },
        });
        errdefer allocator.free(archive);
        var archive_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(archive, &archive_digest, .{});
        var manifest_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(manifest, &manifest_digest, .{});
        return .{
            .allocator = allocator,
            .version = version,
            .archive = archive,
            .signature = (try key_pair.sign(archive, null)).toBytes(),
            .archive_digest = archive_digest,
            .manifest_digest = manifest_digest,
        };
    }

    fn deinit(self: *Package) void {
        self.allocator.free(self.archive);
        self.* = undefined;
    }
};

const LocalPipeline = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    key_pair: Ed25519.KeyPair,
    packages: [2]*Package,
    registry_json: ?[]u8 = null,
    registry_signature: [Ed25519.Signature.encoded_length]u8 = undefined,
    client: catalog.CatalogClient,
    current_catalog: ?catalog.Catalog = null,
    event_count: usize = 0,

    fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        root: std.Io.Dir,
        key_pair: Ed25519.KeyPair,
        first: *Package,
        second: *Package,
    ) LocalPipeline {
        return .{
            .allocator = allocator,
            .io = io,
            .root = root,
            .key_pair = key_pair,
            .packages = .{ first, second },
            .client = .{ .public_key = key_pair.public_key.toBytes() },
        };
    }

    fn deinit(self: *LocalPipeline) void {
        if (self.current_catalog) |*value| value.deinit();
        if (self.registry_json) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    fn interface(self: *LocalPipeline) installer.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidateInstalled,
        };
    }

    fn selectCatalog(self: *LocalPipeline, sequence: u64, package: *const Package) !void {
        if (self.registry_json) |bytes| self.allocator.free(bytes);
        const archive_hex = std.fmt.bytesToHex(package.archive_digest, .lower);
        self.registry_json = try std.fmt.allocPrint(
            self.allocator,
            "{{\"schemaVersion\":1,\"sequence\":{d},\"generatedAt\":\"2026-12-18T20:00:00Z\",\"skills\":[{{\"id\":\"{s}\",\"name\":\"Keco Create Map\",\"description\":\"Map\",\"latestVersion\":\"{s}\",\"archiveSha256\":\"sha256:{s}\",\"archiveUrl\":\"https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/{s}-{s}.zip\",\"signatureUrl\":\"https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/{s}-{s}.zip.sig\",\"changelog\":\"Acceptance\"}}]}}",
            .{ sequence, skill_id, package.version, &archive_hex, skill_id, package.version, skill_id, package.version },
        );
        self.registry_signature = (try self.key_pair.sign(self.registry_json.?, null)).toBytes();
    }

    fn refresh(self: *LocalPipeline) !void {
        const refreshed = try self.client.refresh(self.allocator, .{ .context = self, .getFn = transportGet });
        if (self.current_catalog) |*value| value.deinit();
        self.current_catalog = refreshed;
    }

    fn transportGet(context: *anyopaque, url: catalog.OfficialUrl, _: usize) anyerror![]const u8 {
        const self: *LocalPipeline = @ptrCast(@alignCast(context));
        if (std.mem.endsWith(u8, url.slice(), ".sig")) return &self.registry_signature;
        return self.registry_json orelse error.CatalogUnavailable;
    }

    fn resolve(context: *anyopaque, _: installer.OperationKind, id: []const u8) anyerror!installer.Candidate {
        const self: *LocalPipeline = @ptrCast(@alignCast(context));
        const active_catalog = self.current_catalog orelse return error.CatalogUnavailable;
        for (active_catalog.entries) |entry| {
            if (!std.mem.eql(u8, entry.id.slice(), id)) continue;
            const package = self.packageFor(entry.latest_version.value) orelse return error.UnknownSkill;
            return .{
                .version = entry.latest_version.value,
                .manifest_digest = package.manifest_digest,
                .permissions_digest = [_]u8{0x52} ** Sha256.digest_length,
                .runtime_compatible = true,
                .dependency_available = true,
            };
        }
        return error.UnknownSkill;
    }

    fn runPhase(
        context: *anyopaque,
        phase: installer.OperationPhase,
        operation_id: []const u8,
        id: []const u8,
        candidate: installer.Candidate,
    ) anyerror!void {
        const self: *LocalPipeline = @ptrCast(@alignCast(context));
        var event_buffer: [96]u8 = undefined;
        const event = try std.fmt.bufPrint(&event_buffer, "operation={s} phase={s} code=ok", .{ operation_id, @tagName(phase) });
        try protocol.assertSanitized(event);
        self.event_count += 1;
        if (phase != .extracting) return;

        const package = self.packageFor(candidate.version) orelse return error.UnknownSkill;
        const active_catalog = self.current_catalog orelse return error.CatalogUnavailable;
        var entry: ?catalog.Entry = null;
        for (active_catalog.entries) |value| if (std.mem.eql(u8, value.id.slice(), id)) {
            entry = value;
            break;
        };
        var staging_buffer: [128]u8 = undefined;
        const staging = try std.fmt.bufPrint(&staging_buffer, "staging/{s}", .{operation_id});
        try self.root.createDirPath(self.io, staging);
        var staging_dir = try self.root.openDir(self.io, staging, .{});
        defer staging_dir.close(self.io);
        try verifier.Verifier.init(self.key_pair.public_key.toBytes()).verifyAndExtract(
            self.allocator,
            self.io,
            package.archive,
            &package.signature,
            entry orelse return error.UnknownSkill,
            staging_dir,
        );
    }

    fn revalidateInstalled(context: *anyopaque, _: []const u8, version: []const u8) anyerror!installer.Revalidation {
        const self: *LocalPipeline = @ptrCast(@alignCast(context));
        const package = self.packageFor(version) orelse return error.UnknownSkill;
        return .{
            .manifest_digest = package.manifest_digest,
            .permissions_digest = [_]u8{0x52} ** Sha256.digest_length,
            .runtime_compatible = true,
            .dependency_available = true,
        };
    }

    fn packageFor(self: *LocalPipeline, version: []const u8) ?*Package {
        for (self.packages) |package| if (std.mem.eql(u8, package.version, version)) return package;
        return null;
    }
};

const RefreshingService = struct {
    base: host.SkillService,
    pipeline: *LocalPipeline,

    fn interface(self: *RefreshingService) host.SkillService {
        return .{ .context = self, .recoverFn = recover, .dispatchFn = dispatch };
    }

    fn recover(context: *anyopaque) anyerror!void {
        const self: *RefreshingService = @ptrCast(@alignCast(context));
        return self.base.recoverFn(self.base.context);
    }

    fn dispatch(context: *anyopaque, method: host.Method, body: []const u8) anyerror![]const u8 {
        const self: *RefreshingService = @ptrCast(@alignCast(context));
        if (method == .skills_refresh) {
            if (!std.mem.eql(u8, body, "{}")) return error.InvalidRequest;
            try self.pipeline.refresh();
            return "{}";
        }
        return self.base.dispatchFn(self.base.context, method, body);
    }
};

test "native host accepts the signed install upgrade pin and uninstall lifecycle and rejects a tampered package" {
    const allocator = std.testing.allocator;
    const key_pair = try Ed25519.KeyPair.generateDeterministic([_]u8{0x42} ** 32);
    var first = try Package.create(allocator, key_pair, "1.0.0", "first");
    defer first.deinit();
    var second = try Package.create(allocator, key_pair, "1.1.0", "second");
    defer second.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var pipeline = LocalPipeline.init(allocator, std.testing.io, tmp.dir, key_pair, &first, &second);
    defer pipeline.deinit();
    var engine = installer.Installer.init(allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var native_service = service.NativeSkillService.init(allocator, &durable, &engine);
    defer native_service.deinit();
    var refreshing = RefreshingService{ .base = native_service.interface(), .pipeline = &pipeline };
    var agent = host.KecoAgent.init(allocator, session_secret, refreshing.interface());
    defer agent.deinit();
    try agent.start();

    try pipeline.selectCatalog(1, &first);
    try expectOk(allocator, &agent, 1, "skills.refresh", "{}");
    const install_id = try prepare(allocator, &agent, 2, "skills.prepare_install");
    defer allocator.free(install_id);
    try approve(allocator, &agent, 3, install_id, first.manifest_digest);
    try expectActiveVersion(&durable, "1.0.0");
    var pin = try durable.pin(skill_id);
    try std.testing.expectEqualStrings("1.0.0", pin.version());

    try pipeline.selectCatalog(2, &second);
    try expectOk(allocator, &agent, 4, "skills.refresh", "{}");
    const upgrade_id = try prepare(allocator, &agent, 5, "skills.prepare_upgrade");
    defer allocator.free(upgrade_id);
    try approve(allocator, &agent, 6, upgrade_id, second.manifest_digest);
    try expectActiveVersion(&durable, "1.1.0");
    try std.testing.expectEqualStrings("1.0.0", pin.version());
    pin.release();
    try expectOk(allocator, &agent, 7, "skills.uninstall", "{\"skillId\":\"keco-create-map\"}");
    var empty = try durable.list();
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.skills.len);

    try pipeline.selectCatalog(3, &first);
    try expectOk(allocator, &agent, 8, "skills.refresh", "{}");
    first.archive[first.archive.len / 2] ^= 1;
    defer first.archive[first.archive.len / 2] ^= 1;
    const failure = try call(allocator, &agent, 9, "skills.prepare_install", "{\"skillId\":\"keco-create-map\"}");
    defer allocator.free(failure);
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"error\":\"hash_mismatch\"") != null);
    try protocol.assertSanitized(failure);
    try std.testing.expect(pipeline.event_count >= 10);
}

test "native host restart recovers an interrupted committing upgrade without exposing a partial version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    try durable.commitSkill(record("1.0.0"));
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-map/1.0.0");
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-map/1.1.0");
    try durable.writeJournal(.{
        .operation_id = "0123456789abcdef0123456789abcdef",
        .kind = .upgrade,
        .skill_id = skill_id,
        .target_version = "1.1.0",
        .manifest_digest = [_]u8{0x31} ** 32,
        .phase = .committing,
        .staging_path = "staging/0123456789abcdef0123456789abcdef",
        .pre_registry_digest = try durable.registryDigest(),
    });
    var recovery = RecoveryPipeline{};
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, recovery.interface());
    defer engine.deinit();
    var native_service = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer native_service.deinit();
    var agent = host.KecoAgent.init(std.testing.allocator, session_secret, native_service.interface());
    defer agent.deinit();
    try agent.start();

    try expectActiveVersion(&durable, "1.0.0");
    try std.testing.expect(!durable.packageExists(skill_id, "1.1.0"));
    try std.testing.expect((try durable.readJournal()) == null);
    const listed = try call(std.testing.allocator, &agent, 1, "skills.list", "{}");
    defer std.testing.allocator.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"activeVersion\":\"1.0.0\"") != null);
    try protocol.assertSanitized(listed);
}

const RecoveryPipeline = struct {
    fn interface(self: *RecoveryPipeline) installer.Pipeline {
        return .{ .context = self, .resolveFn = resolve, .runPhaseFn = runPhase, .revalidateInstalledFn = revalidate };
    }
    fn resolve(_: *anyopaque, _: installer.OperationKind, _: []const u8) anyerror!installer.Candidate {
        return error.CatalogUnavailable;
    }
    fn runPhase(_: *anyopaque, _: installer.OperationPhase, _: []const u8, _: []const u8, _: installer.Candidate) anyerror!void {}
    fn revalidate(_: *anyopaque, _: []const u8, _: []const u8) anyerror!installer.Revalidation {
        return error.CatalogUnavailable;
    }
};

fn zip(allocator: std.mem.Allocator, entries: []const ZipEntry) ![]u8 {
    const writer = keco_miniz_writer_open() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(writer);
    for (entries) |entry| if (keco_miniz_writer_add(writer, entry.name.ptr, entry.body.ptr, entry.body.len) == 0)
        return error.ZipFixtureFailed;
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(writer, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(output.?))[0..output_len]);
}

fn call(allocator: std.mem.Allocator, agent: *host.KecoAgent, request_id: u64, method: []const u8, body: []const u8) ![]u8 {
    const frame = try protocol.encode(allocator, session_secret, request_id, method, body);
    defer allocator.free(frame);
    const response = try agent.handle(frame, 1_000);
    defer allocator.free(response);
    var decoded = try protocol.decode(allocator, session_secret, response);
    defer decoded.deinit();
    return allocator.dupe(u8, decoded.body);
}

fn expectOk(allocator: std.mem.Allocator, agent: *host.KecoAgent, request_id: u64, method: []const u8, body: []const u8) !void {
    const response = try call(allocator, agent, request_id, method, body);
    defer allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"ok\":true") != null);
    try protocol.assertSanitized(response);
}

fn prepare(allocator: std.mem.Allocator, agent: *host.KecoAgent, request_id: u64, method: []const u8) ![]u8 {
    const response = try call(allocator, agent, request_id, method, "{\"skillId\":\"keco-create-map\"}");
    defer allocator.free(response);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    const body = parsed.value.object.get("body") orelse return error.InvalidResponse;
    const operation = body.object.get("operationId") orelse return error.InvalidResponse;
    return allocator.dupe(u8, operation.string);
}

fn approve(allocator: std.mem.Allocator, agent: *host.KecoAgent, request_id: u64, operation_id: []const u8, digest: [32]u8) !void {
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"operationId\":\"{s}\",\"manifestDigest\":\"sha256:{s}\",\"expiresAtNs\":2000}}",
        .{ operation_id, &digest_hex },
    );
    defer allocator.free(body);
    try expectOk(allocator, agent, request_id, "skills.approve", body);
}

fn expectActiveVersion(durable: *store.Store, expected: []const u8) !void {
    var snapshot = try durable.list();
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot.skills.len);
    try std.testing.expectEqualStrings(expected, snapshot.skills[0].active_version);
    try std.testing.expect(durable.packageExists(skill_id, expected));
}

fn record(version: []const u8) store.RecordInput {
    return .{
        .id = skill_id,
        .active_version = version,
        .previous_version = null,
        .enabled = true,
        .status = types.InstalledStatus.ready,
        .accepted_manifest_digest = [_]u8{0x31} ** 32,
        .accepted_permissions_digest = [_]u8{0x52} ** 32,
    };
}
