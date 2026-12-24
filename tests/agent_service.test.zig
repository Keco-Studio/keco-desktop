const std = @import("std");
const host = @import("host");
const installer = @import("installer");
const mcp_client = @import("mcp_client");
const service = @import("service");
const store = @import("store");

const FakePipeline = struct {
    available: bool = false,

    fn interface(self: *FakePipeline) installer.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidate,
        };
    }

    fn resolve(context: *anyopaque, _: store.OperationKind, _: []const u8) anyerror!installer.Candidate {
        const self: *FakePipeline = @ptrCast(@alignCast(context));
        if (!self.available) return error.CatalogUnavailable;
        return .{
            .version = "1.1.0",
            .manifest_digest = [_]u8{0x33} ** 32,
            .permissions_digest = [_]u8{0x44} ** 32,
            .runtime_compatible = true,
            .dependency_available = true,
        };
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

const FakeRefresher = struct {
    refresh_count: usize = 0,

    fn interface(self: *FakeRefresher) service.CatalogRefresher {
        return .{ .context = self, .refreshFn = refresh };
    }

    fn refresh(context: *anyopaque) anyerror!void {
        const self: *FakeRefresher = @ptrCast(@alignCast(context));
        self.refresh_count += 1;
    }
};

const FakeMcpProbe = struct {
    calls: usize = 0,
    available: bool = false,

    fn interface(self: *FakeMcpProbe) service.McpProbe {
        return .{ .context = self, .probeFn = probe };
    }

    fn probe(context: *anyopaque, token: []const u8) anyerror!mcp_client.ProbeResult {
        const self: *FakeMcpProbe = @ptrCast(@alignCast(context));
        try std.testing.expectEqualStrings("secret-token", token);
        self.calls += 1;
        return .{ .tool_count = 7 };
    }

    fn availabilityInterface(self: *FakeMcpProbe) service.McpAvailability {
        return .{ .context = self, .setFn = setAvailable };
    }

    fn setAvailable(context: *anyopaque, available: bool) void {
        const self: *FakeMcpProbe = @ptrCast(@alignCast(context));
        self.available = available;
    }
};

test "native service delegates a strict empty catalog refresh request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var pipeline = FakePipeline{};
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var subject = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer subject.deinit();
    var refresher = FakeRefresher{};
    subject.setCatalogRefresher(refresher.interface());
    const api = subject.interface();

    try std.testing.expectEqualStrings(
        "{}",
        try api.dispatchFn(api.context, .skills_refresh, "{}"),
    );
    try std.testing.expectEqual(@as(usize, 1), refresher.refresh_count);
    try std.testing.expectError(
        error.InvalidRequest,
        api.dispatchFn(api.context, .skills_refresh, "{\"url\":\"https://evil.example\"}"),
    );
}

test "prepare returns only verified confirmation intent fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var pipeline = FakePipeline{ .available = true };
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var subject = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer subject.deinit();
    const api = subject.interface();

    const response = try api.dispatchFn(
        api.context,
        .skills_prepare_install,
        "{\"skillId\":\"keco-create-map\"}",
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 4), object.count());
    try std.testing.expectEqualStrings("keco-create-map", object.get("skillId").?.string);
    try std.testing.expectEqualStrings("1.1.0", object.get("targetVersion").?.string);
    try std.testing.expectEqualStrings(
        "sha256:3333333333333333333333333333333333333333333333333333333333333333",
        object.get("manifestDigest").?.string,
    );
    const operation_id = object.get("operationId").?.string;
    try std.testing.expectEqual(@as(usize, 32), operation_id.len);
    try std.testing.expect(std.mem.indexOf(u8, response, "path") == null);
    try std.testing.expect(std.mem.indexOf(u8, response, "permission") == null);
}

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

test "native service probes MCP and returns only public state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var durable = try store.Store.open(std.testing.allocator, std.testing.io, tmp.dir);
    defer durable.deinit();
    var pipeline = FakePipeline{};
    var engine = installer.Installer.init(std.testing.allocator, std.testing.io, &durable, pipeline.interface());
    defer engine.deinit();
    var subject = service.NativeSkillService.init(std.testing.allocator, &durable, &engine);
    defer subject.deinit();
    var probe = FakeMcpProbe{};
    subject.setMcpProbe(probe.interface(), probe.availabilityInterface());
    const api = subject.interface();

    const connected = try api.dispatchFn(api.context, .mcp_probe, "{\"accessToken\":\"secret-token\"}");
    try std.testing.expectEqualStrings("{\"status\":\"connected\",\"toolCount\":7}", connected);
    try std.testing.expect(std.mem.indexOf(u8, connected, "secret-token") == null);
    try std.testing.expect(probe.available);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqualStrings(
        "{\"status\":\"connected\",\"toolCount\":7}",
        try api.dispatchFn(api.context, .mcp_status, "{}"),
    );

    try std.testing.expectEqualStrings(
        "{\"status\":\"disconnected\"}",
        try api.dispatchFn(api.context, .mcp_disconnect, "{}"),
    );
    try std.testing.expect(!probe.available);
}
