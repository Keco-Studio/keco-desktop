const std = @import("std");
const host = @import("host");
const installer_module = @import("installer");
const mcp_client = @import("mcp_client");
const mcp_state = @import("mcp_state");
const store_module = @import("store");

const max_request_bytes = 64 * 1024;

pub const CatalogRefresher = struct {
    context: *anyopaque,
    refreshFn: *const fn (*anyopaque) anyerror!void,

    fn refresh(self: CatalogRefresher) !void {
        try self.refreshFn(self.context);
    }
};

pub const McpProbe = struct {
    context: *anyopaque,
    probeFn: *const fn (*anyopaque, []const u8) anyerror!mcp_client.ProbeResult,

    fn probe(self: McpProbe, access_token: []const u8) !mcp_client.ProbeResult {
        return self.probeFn(self.context, access_token);
    }
};

pub const McpAvailability = struct {
    context: *anyopaque,
    setFn: *const fn (*anyopaque, bool) void,

    fn set(self: McpAvailability, available: bool) void {
        self.setFn(self.context, available);
    }
};

pub const NativeSkillService = struct {
    allocator: std.mem.Allocator,
    store: *store_module.Store,
    installer: *installer_module.Installer,
    catalog_refresher: ?CatalogRefresher = null,
    mcp_probe: ?McpProbe = null,
    mcp_availability: ?McpAvailability = null,
    mcp: mcp_state.State = .{},
    response: ?[]u8 = null,

    pub fn init(
        allocator: std.mem.Allocator,
        store: *store_module.Store,
        installer: *installer_module.Installer,
    ) NativeSkillService {
        return .{ .allocator = allocator, .store = store, .installer = installer };
    }

    pub fn deinit(self: *NativeSkillService) void {
        if (self.response) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    pub fn interface(self: *NativeSkillService) host.SkillService {
        return .{ .context = self, .recoverFn = recover, .dispatchFn = dispatch };
    }

    pub fn setCatalogRefresher(self: *NativeSkillService, refresher: CatalogRefresher) void {
        self.catalog_refresher = refresher;
    }

    pub fn setMcpProbe(self: *NativeSkillService, probe: McpProbe, availability: McpAvailability) void {
        self.mcp_probe = probe;
        self.mcp_availability = availability;
    }

    fn recover(context: *anyopaque) anyerror!void {
        const self: *NativeSkillService = @ptrCast(@alignCast(context));
        try self.installer.recover();
    }

    fn dispatch(context: *anyopaque, method: host.Method, body: []const u8) anyerror![]const u8 {
        const self: *NativeSkillService = @ptrCast(@alignCast(context));
        if (body.len > max_request_bytes) return error.InvalidRequest;
        self.clearResponse();
        return switch (method) {
            .skills_list => self.list(body),
            .skills_refresh => self.refreshCatalog(body),
            .skills_prepare_install => self.prepare(.install, body),
            .skills_prepare_upgrade => self.prepare(.upgrade, body),
            .skills_approve => self.approve(body),
            .skills_cancel => self.cancel(body),
            .skills_set_enabled => self.setEnabled(body),
            .skills_uninstall => self.uninstall(body),
            .mcp_probe => self.probeMcp(body),
            .mcp_status => self.mcpStatus(body),
            .mcp_disconnect => self.disconnectMcp(body),
        };
    }

    fn probeMcp(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{"accessToken"});
        defer parsed.deinit();
        const access_token = try stringField(parsed.value.object, "accessToken");
        defer std.crypto.secureZero(u8, @constCast(access_token));
        const probe = self.mcp_probe orelse return error.McpUnavailable;
        const result = probe.probe(access_token) catch |err| {
            self.mcp.recordFailure(err);
            return self.mcpStatusJson();
        };
        if (self.mcp_availability) |availability| availability.set(true);
        self.installer.reconcileDependencies(true) catch |err| {
            if (self.mcp_availability) |availability| availability.set(false);
            return err;
        };
        self.mcp.recordProbe(result, 0);
        return self.mcpStatusJson();
    }

    fn mcpStatus(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{});
        defer parsed.deinit();
        return self.mcpStatusJson();
    }

    fn disconnectMcp(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{});
        defer parsed.deinit();
        if (self.mcp_availability) |availability| availability.set(false);
        try self.installer.reconcileDependencies(false);
        self.mcp.disconnect();
        return self.mcpStatusJson();
    }

    fn mcpStatusJson(self: *NativeSkillService) ![]const u8 {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();
        try self.mcp.writePublicJson(&output.writer);
        return self.own(try output.toOwnedSlice());
    }

    fn refreshCatalog(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{});
        defer parsed.deinit();
        const refresher = self.catalog_refresher orelse return error.CatalogUnavailable;
        try refresher.refresh();
        return "{}";
    }

    fn list(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{});
        defer parsed.deinit();
        var snapshot = try self.store.list();
        defer snapshot.deinit();
        const View = struct {
            id: []const u8,
            activeVersion: []const u8,
            enabled: bool,
            status: []const u8,
        };
        var views = try std.ArrayList(View).initCapacity(self.allocator, snapshot.skills.len);
        defer views.deinit(self.allocator);
        for (snapshot.skills) |skill| try views.append(self.allocator, .{
            .id = skill.id,
            .activeVersion = skill.active_version,
            .enabled = skill.enabled,
            .status = @tagName(skill.status),
        });
        return self.own(try std.json.Stringify.valueAlloc(self.allocator, .{ .skills = views.items }, .{}));
    }

    fn prepare(self: *NativeSkillService, kind: store_module.OperationKind, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{"skillId"});
        defer parsed.deinit();
        const id = try stringField(parsed.value.object, "skillId");
        const operation_id = try self.installer.prepare(kind, id);
        const intent = try self.installer.preparedIntent(operation_id);
        const manifest_hex = std.fmt.bytesToHex(intent.manifest_digest, .lower);
        var manifest_buffer: [71]u8 = undefined;
        const manifest_digest = try std.fmt.bufPrint(&manifest_buffer, "sha256:{s}", .{&manifest_hex});
        return self.own(try std.json.Stringify.valueAlloc(self.allocator, .{
            .operationId = intent.operation_id,
            .skillId = intent.skill_id,
            .targetVersion = intent.target_version,
            .manifestDigest = manifest_digest,
        }, .{}));
    }

    fn approve(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{ "operationId", "manifestDigest", "expiresAtNs" });
        defer parsed.deinit();
        if (parsed.value.object.get("expiresAtNs").? != .integer) return error.InvalidRequest;
        const operation_id = try stringField(parsed.value.object, "operationId");
        const digest = try parseDigest(try stringField(parsed.value.object, "manifestDigest"));
        try self.installer.approve(operation_id, digest);
        return "{}";
    }

    fn cancel(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{"operationId"});
        defer parsed.deinit();
        try self.installer.cancel(try stringField(parsed.value.object, "operationId"));
        return "{}";
    }

    fn setEnabled(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{ "skillId", "enabled" });
        defer parsed.deinit();
        const object = parsed.value.object;
        const enabled = object.get("enabled") orelse return error.InvalidRequest;
        if (enabled != .bool) return error.InvalidRequest;
        try self.installer.setEnabled(try stringField(object, "skillId"), enabled.bool);
        return "{}";
    }

    fn uninstall(self: *NativeSkillService, body: []const u8) ![]const u8 {
        var parsed = try parseObject(self.allocator, body, &.{"skillId"});
        defer parsed.deinit();
        try self.installer.uninstall(try stringField(parsed.value.object, "skillId"));
        return "{}";
    }

    fn own(self: *NativeSkillService, bytes: []u8) []const u8 {
        self.response = bytes;
        return bytes;
    }

    fn clearResponse(self: *NativeSkillService) void {
        if (self.response) |bytes| self.allocator.free(bytes);
        self.response = null;
    }
};

fn parseObject(
    allocator: std.mem.Allocator,
    body: []const u8,
    expected_fields: []const []const u8,
) !std.json.Parsed(std.json.Value) {
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidRequest;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{
        .allocate = .alloc_always,
        .max_value_len = max_request_bytes,
    }) catch return error.InvalidRequest;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;
    const object = parsed.value.object;
    if (object.count() != expected_fields.len) return error.InvalidRequest;
    for (expected_fields) |field| if (!object.contains(field)) return error.InvalidRequest;
    return parsed;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidRequest;
    if (value != .string or value.string.len == 0 or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidRequest;
    return value.string;
}

fn parseDigest(text: []const u8) ![32]u8 {
    if (text.len != 71 or !std.mem.startsWith(u8, text, "sha256:")) return error.InvalidRequest;
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, text[7..]) catch return error.InvalidRequest;
    for (text[7..]) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return error.InvalidRequest;
    }
    return digest;
}
