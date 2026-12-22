const std = @import("std");

const max_payload_bytes = 4 * 1024;
const max_agent_response_bytes = 64 * 1024;

pub const Reply = union(enum) {
    success: []u8,
    failure: []u8,

    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |body| allocator.free(body),
            .failure => |code| allocator.free(code),
        }
        self.* = undefined;
    }
};

pub const Command = enum {
    list,
    refresh_catalog,
    install,
    upgrade,
    set_enabled,
    uninstall,
    cancel_operation,
};

pub const AgentCaller = struct {
    context: *anyopaque,
    call_fn: *const fn (
        *anyopaque,
        std.mem.Allocator,
        []const u8,
        []const u8,
    ) anyerror!Reply,

    fn call(
        self: AgentCaller,
        allocator: std.mem.Allocator,
        method: []const u8,
        body: []const u8,
    ) !Reply {
        return self.call_fn(self.context, allocator, method, body);
    }
};

pub const ConfirmationIntent = struct {
    skill_id: []const u8,
    target_version: []const u8,
    manifest_digest: []const u8,
};

pub const Confirmation = struct {
    context: *anyopaque,
    ask_fn: *const fn (*anyopaque, ConfirmationIntent) anyerror!bool,

    fn ask(self: Confirmation, intent: ConfirmationIntent) !bool {
        return self.ask_fn(self.context, intent);
    }
};

const PreparedIntent = struct {
    operation_id: []const u8,
    skill_id: []const u8,
    target_version: []const u8,
    manifest_digest: []const u8,
};

pub fn dispatch(
    allocator: std.mem.Allocator,
    agent: AgentCaller,
    command: Command,
    payload: []const u8,
) !Reply {
    if (payload.len > max_payload_bytes or !std.unicode.utf8ValidateSlice(payload))
        return error.InvalidPayload;

    return switch (command) {
        .list => callEmpty(agent, allocator, "skills.list", payload),
        .refresh_catalog => callEmpty(agent, allocator, "skills.refresh", payload),
        .install => callSkill(agent, allocator, "skills.prepare_install", payload),
        .upgrade => callSkill(agent, allocator, "skills.prepare_upgrade", payload),
        .set_enabled => callSetEnabled(agent, allocator, payload),
        .uninstall => callSkill(agent, allocator, "skills.uninstall", payload),
        .cancel_operation => callCancel(agent, allocator, payload),
    };
}

pub fn executePreparedMutation(
    allocator: std.mem.Allocator,
    agent: AgentCaller,
    command: Command,
    payload: []const u8,
    now_ns: i128,
    confirmation: Confirmation,
) !Reply {
    if (command != .install and command != .upgrade) return error.InvalidCommand;
    const expected_skill_id = try parseSkillId(allocator, payload);
    defer allocator.free(expected_skill_id);

    var prepared = try dispatch(allocator, agent, command, payload);
    if (prepared == .failure) return prepared;
    defer prepared.deinit(allocator);

    var parsed = parsePreparedIntent(allocator, prepared.success, expected_skill_id) catch
        return error.InvalidAgentResponse;
    defer parsed.deinit();
    const intent = preparedIntent(parsed.value.object) catch return error.InvalidAgentResponse;
    const approved = try confirmation.ask(.{
        .skill_id = intent.skill_id,
        .target_version = intent.target_version,
        .manifest_digest = intent.manifest_digest,
    });

    const second_method = if (approved) "skills.approve" else "skills.cancel";
    const second_body = if (approved) blk: {
        const expires_at_ns = std.math.add(i128, now_ns, 60 * std.time.ns_per_s) catch
            return error.InvalidClock;
        break :blk try std.json.Stringify.valueAlloc(allocator, .{
            .operationId = intent.operation_id,
            .manifestDigest = intent.manifest_digest,
            .expiresAtNs = expires_at_ns,
        }, .{});
    } else try std.json.Stringify.valueAlloc(allocator, .{
        .operationId = intent.operation_id,
    }, .{});
    defer allocator.free(second_body);

    var second = try agent.call(allocator, second_method, second_body);
    if (second == .failure) return second;
    second.deinit(allocator);

    const status = if (approved) "completed" else "cancelled";
    const response = try std.json.Stringify.valueAlloc(allocator, .{
        .status = status,
        .operationId = intent.operation_id,
    }, .{});
    return .{ .success = response };
}

pub fn executeUninstall(
    allocator: std.mem.Allocator,
    agent: AgentCaller,
    payload: []const u8,
    confirmation: Confirmation,
) !Reply {
    const expected_skill_id = try parseSkillId(allocator, payload);
    defer allocator.free(expected_skill_id);

    var listed = try agent.call(allocator, "skills.list", "{}");
    if (listed == .failure) return listed;
    defer listed.deinit(allocator);
    var parsed = parseAgentObject(allocator, listed.success) catch return error.InvalidAgentResponse;
    defer parsed.deinit();
    const installed = findInstalledSkill(parsed.value.object, expected_skill_id) catch
        return error.InvalidAgentResponse;
    if (installed == null) return error.UnknownSkill;

    const approved = try confirmation.ask(.{
        .skill_id = installed.?.skill_id,
        .target_version = installed.?.active_version,
        .manifest_digest = "",
    });
    if (!approved) {
        return .{ .success = try std.json.Stringify.valueAlloc(allocator, .{
            .status = "cancelled",
            .skillId = installed.?.skill_id,
        }, .{}) };
    }

    const body = try std.json.Stringify.valueAlloc(allocator, .{ .skillId = installed.?.skill_id }, .{});
    defer allocator.free(body);
    var removed = try agent.call(allocator, "skills.uninstall", body);
    if (removed == .failure) return removed;
    removed.deinit(allocator);
    return .{ .success = try std.json.Stringify.valueAlloc(allocator, .{
        .status = "completed",
        .skillId = installed.?.skill_id,
    }, .{}) };
}

fn callEmpty(
    agent: AgentCaller,
    allocator: std.mem.Allocator,
    method: []const u8,
    payload: []const u8,
) !Reply {
    var parsed = parseObject(allocator, payload) catch return error.InvalidPayload;
    defer parsed.deinit();
    if (parsed.value.object.count() != 0) return error.InvalidPayload;
    return agent.call(allocator, method, "{}");
}

fn callSkill(
    agent: AgentCaller,
    allocator: std.mem.Allocator,
    method: []const u8,
    payload: []const u8,
) !Reply {
    var parsed = parseObject(allocator, payload) catch return error.InvalidPayload;
    defer parsed.deinit();
    const object = parsed.value.object;
    if (object.count() != 1) return error.InvalidPayload;
    const skill_id = stringField(object, "skillId") catch return error.InvalidPayload;
    if (!validSkillId(skill_id)) return error.InvalidPayload;
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .skillId = skill_id }, .{});
    defer allocator.free(body);
    return agent.call(allocator, method, body);
}

fn parseSkillId(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len > max_payload_bytes or !std.unicode.utf8ValidateSlice(payload))
        return error.InvalidPayload;
    var parsed = parseObject(allocator, payload) catch return error.InvalidPayload;
    defer parsed.deinit();
    const object = parsed.value.object;
    if (object.count() != 1) return error.InvalidPayload;
    const skill_id = stringField(object, "skillId") catch return error.InvalidPayload;
    if (!validSkillId(skill_id)) return error.InvalidPayload;
    return allocator.dupe(u8, skill_id);
}

fn parsePreparedIntent(
    allocator: std.mem.Allocator,
    body: []const u8,
    expected_skill_id: []const u8,
) !std.json.Parsed(std.json.Value) {
    var parsed = parseObject(allocator, body) catch return error.InvalidAgentResponse;
    errdefer parsed.deinit();
    const object = parsed.value.object;
    if (object.count() != 4) return error.InvalidAgentResponse;
    const intent = preparedIntent(object) catch return error.InvalidAgentResponse;
    if (!std.mem.eql(u8, intent.skill_id, expected_skill_id)) return error.InvalidAgentResponse;
    return parsed;
}

fn preparedIntent(object: std.json.ObjectMap) !PreparedIntent {
    const operation_id = try stringField(object, "operationId");
    const skill_id = try stringField(object, "skillId");
    const target_version = try stringField(object, "targetVersion");
    const manifest_digest = try stringField(object, "manifestDigest");
    if (operation_id.len != 32 or !lowerHex(operation_id)) return error.InvalidAgentResponse;
    if (!validSkillId(skill_id)) return error.InvalidAgentResponse;
    if (!validVersion(target_version)) return error.InvalidAgentResponse;
    if (manifest_digest.len != 71 or
        !std.mem.startsWith(u8, manifest_digest, "sha256:") or
        !lowerHex(manifest_digest[7..])) return error.InvalidAgentResponse;
    return .{
        .operation_id = operation_id,
        .skill_id = skill_id,
        .target_version = target_version,
        .manifest_digest = manifest_digest,
    };
}

fn callSetEnabled(
    agent: AgentCaller,
    allocator: std.mem.Allocator,
    payload: []const u8,
) !Reply {
    var parsed = parseObject(allocator, payload) catch return error.InvalidPayload;
    defer parsed.deinit();
    const object = parsed.value.object;
    if (object.count() != 2) return error.InvalidPayload;
    const skill_id = stringField(object, "skillId") catch return error.InvalidPayload;
    if (!validSkillId(skill_id)) return error.InvalidPayload;
    const enabled = object.get("enabled") orelse return error.InvalidPayload;
    if (enabled != .bool) return error.InvalidPayload;
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .skillId = skill_id,
        .enabled = enabled.bool,
    }, .{});
    defer allocator.free(body);
    return agent.call(allocator, "skills.set_enabled", body);
}

fn callCancel(
    agent: AgentCaller,
    allocator: std.mem.Allocator,
    payload: []const u8,
) !Reply {
    var parsed = parseObject(allocator, payload) catch return error.InvalidPayload;
    defer parsed.deinit();
    const object = parsed.value.object;
    if (object.count() != 1) return error.InvalidPayload;
    const operation_id = stringField(object, "operationId") catch return error.InvalidPayload;
    if (operation_id.len != 32 or !lowerHex(operation_id)) return error.InvalidPayload;
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .operationId = operation_id }, .{});
    defer allocator.free(body);
    return agent.call(allocator, "skills.cancel", body);
}

fn parseObject(
    allocator: std.mem.Allocator,
    payload: []const u8,
) !std.json.Parsed(std.json.Value) {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{
        .allocate = .alloc_always,
        .max_value_len = max_payload_bytes,
    }) catch return error.InvalidPayload;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPayload;
    return parsed;
}

fn parseAgentObject(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(std.json.Value) {
    if (body.len > max_agent_response_bytes or !std.unicode.utf8ValidateSlice(body))
        return error.InvalidAgentResponse;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{
        .allocate = .alloc_always,
        .max_value_len = max_agent_response_bytes,
    }) catch return error.InvalidAgentResponse;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAgentResponse;
    return parsed;
}

const InstalledSkill = struct {
    skill_id: []const u8,
    active_version: []const u8,
};

fn findInstalledSkill(object: std.json.ObjectMap, expected_skill_id: []const u8) !?InstalledSkill {
    if (object.count() != 1) return error.InvalidAgentResponse;
    const skills = object.get("skills") orelse return error.InvalidAgentResponse;
    if (skills != .array or skills.array.items.len > 1000) return error.InvalidAgentResponse;
    var match: ?InstalledSkill = null;
    for (skills.array.items) |value| {
        if (value != .object or value.object.count() != 4) return error.InvalidAgentResponse;
        const skill_id = stringField(value.object, "id") catch return error.InvalidAgentResponse;
        const active_version = stringField(value.object, "activeVersion") catch return error.InvalidAgentResponse;
        const enabled = value.object.get("enabled") orelse return error.InvalidAgentResponse;
        const status = stringField(value.object, "status") catch return error.InvalidAgentResponse;
        if (!validSkillId(skill_id) or !validVersion(active_version) or enabled != .bool or
            status.len == 0 or status.len > 64) return error.InvalidAgentResponse;
        if (std.mem.eql(u8, skill_id, expected_skill_id)) {
            if (match != null) return error.InvalidAgentResponse;
            match = .{ .skill_id = skill_id, .active_version = active_version };
        }
    }
    return match;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidPayload;
    if (value != .string or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidPayload;
    return value.string;
}

fn validSkillId(value: []const u8) bool {
    if (value.len == 0 or value.len > 64 or !std.ascii.isAlphanumeric(value[0]) or
        !std.ascii.isAlphanumeric(value[value.len - 1])) return false;
    var previous_hyphen = false;
    for (value) |byte| {
        if (byte >= 'a' and byte <= 'z' or std.ascii.isDigit(byte)) {
            previous_hyphen = false;
            continue;
        }
        if (byte != '-' or previous_hyphen) return false;
        previous_hyphen = true;
    }
    return true;
}

fn validVersion(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    var dots: u8 = 0;
    var segment_empty = true;
    for (value) |byte| {
        if (std.ascii.isDigit(byte)) {
            segment_empty = false;
        } else if (byte == '.' and !segment_empty and dots < 2) {
            dots += 1;
            segment_empty = true;
        } else return false;
    }
    return dots == 2 and !segment_empty;
}

fn lowerHex(value: []const u8) bool {
    for (value) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}
