const std = @import("std");
const skill_bridge = @import("skill_bridge");

const FakeAgent = struct {
    called: bool = false,
    method: [64]u8 = undefined,
    method_len: usize = 0,
    body: [256]u8 = undefined,
    body_len: usize = 0,

    fn caller(self: *FakeAgent) skill_bridge.AgentCaller {
        return .{ .context = self, .call_fn = call };
    }

    fn call(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        body_json: []const u8,
    ) anyerror!skill_bridge.Reply {
        const self: *FakeAgent = @ptrCast(@alignCast(context));
        self.called = true;
        self.method_len = method_name.len;
        @memcpy(self.method[0..method_name.len], method_name);
        self.body_len = body_json.len;
        @memcpy(self.body[0..body_json.len], body_json);
        return .{ .success = try allocator.dupe(u8, "{}") };
    }

    fn lastMethod(self: *const FakeAgent) []const u8 {
        return self.method[0..self.method_len];
    }

    fn lastBody(self: *const FakeAgent) []const u8 {
        return self.body[0..self.body_len];
    }
};

test "install forwards only a validated stable Skill id" {
    var fake = FakeAgent{};
    var reply = try skill_bridge.dispatch(
        std.testing.allocator,
        fake.caller(),
        .install,
        "{\"skillId\":\"keco-create-map\"}",
    );
    defer reply.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("skills.prepare_install", fake.lastMethod());
    try std.testing.expectEqualStrings("{\"skillId\":\"keco-create-map\"}", fake.lastBody());

    const invalid = [_][]const u8{
        "{\"skillId\":\"keco-create-map\",\"url\":\"https://evil.example\"}",
        "{\"skillId\":\"../skill\"}",
        "{\"skillId\":\"Keco-Create-Map\"}",
        "{\"skillId\":\"\"}",
    };
    for (invalid) |payload| {
        fake.called = false;
        try std.testing.expectError(
            error.InvalidPayload,
            skill_bridge.dispatch(std.testing.allocator, fake.caller(), .install, payload),
        );
        try std.testing.expect(!fake.called);
    }
}

test "fixed commands map to fixed Agent methods and strict payloads" {
    const cases = [_]struct {
        command: skill_bridge.Command,
        payload: []const u8,
        method: []const u8,
        body: []const u8,
    }{
        .{ .command = .list, .payload = "{}", .method = "skills.list", .body = "{}" },
        .{ .command = .refresh_catalog, .payload = "{}", .method = "skills.refresh", .body = "{}" },
        .{ .command = .upgrade, .payload = "{\"skillId\":\"keco-create-map\"}", .method = "skills.prepare_upgrade", .body = "{\"skillId\":\"keco-create-map\"}" },
        .{ .command = .set_enabled, .payload = "{\"skillId\":\"keco-create-map\",\"enabled\":false}", .method = "skills.set_enabled", .body = "{\"skillId\":\"keco-create-map\",\"enabled\":false}" },
        .{ .command = .uninstall, .payload = "{\"skillId\":\"keco-create-map\"}", .method = "skills.uninstall", .body = "{\"skillId\":\"keco-create-map\"}" },
        .{ .command = .cancel_operation, .payload = "{\"operationId\":\"0123456789abcdef0123456789abcdef\"}", .method = "skills.cancel", .body = "{\"operationId\":\"0123456789abcdef0123456789abcdef\"}" },
    };

    for (cases) |case| {
        var fake = FakeAgent{};
        var reply = try skill_bridge.dispatch(
            std.testing.allocator,
            fake.caller(),
            case.command,
            case.payload,
        );
        defer reply.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.method, fake.lastMethod());
        try std.testing.expectEqualStrings(case.body, fake.lastBody());
    }
}

test "strict payload validation rejects extra fields before Agent IPC" {
    const cases = [_]struct {
        command: skill_bridge.Command,
        payload: []const u8,
    }{
        .{ .command = .list, .payload = "{\"path\":\"C:/Users\"}" },
        .{ .command = .refresh_catalog, .payload = "{\"url\":\"https://evil.example\"}" },
        .{ .command = .set_enabled, .payload = "{\"skillId\":\"keco-create-map\",\"enabled\":false,\"permission\":\"all\"}" },
        .{ .command = .set_enabled, .payload = "{\"skillId\":\"keco-create-map\",\"enabled\":\"yes\"}" },
        .{ .command = .cancel_operation, .payload = "{\"operationId\":\"not-an-operation\"}" },
        .{ .command = .uninstall, .payload = "{\"skillId\":\"keco-create-map\",\"force\":true}" },
    };

    for (cases) |case| {
        var fake = FakeAgent{};
        try std.testing.expectError(
            error.InvalidPayload,
            skill_bridge.dispatch(std.testing.allocator, fake.caller(), case.command, case.payload),
        );
        try std.testing.expect(!fake.called);
    }
}

const MutationAgent = struct {
    call_count: usize = 0,
    methods: [2][64]u8 = undefined,
    method_lengths: [2]usize = .{ 0, 0 },
    bodies: [2][512]u8 = undefined,
    body_lengths: [2]usize = .{ 0, 0 },

    fn caller(self: *MutationAgent) skill_bridge.AgentCaller {
        return .{ .context = self, .call_fn = call };
    }

    fn call(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        body_json: []const u8,
    ) anyerror!skill_bridge.Reply {
        const self: *MutationAgent = @ptrCast(@alignCast(context));
        const index = self.call_count;
        if (index >= self.methods.len) return error.TooManyCalls;
        self.call_count += 1;
        self.method_lengths[index] = method_name.len;
        @memcpy(self.methods[index][0..method_name.len], method_name);
        self.body_lengths[index] = body_json.len;
        @memcpy(self.bodies[index][0..body_json.len], body_json);
        if (index == 0) return .{ .success = try allocator.dupe(
            u8,
            "{\"operationId\":\"0123456789abcdef0123456789abcdef\",\"skillId\":\"keco-create-map\",\"targetVersion\":\"1.1.0\",\"manifestDigest\":\"sha256:3333333333333333333333333333333333333333333333333333333333333333\"}",
        ) };
        return .{ .success = try allocator.dupe(u8, "{}") };
    }

    fn method(self: *const MutationAgent, index: usize) []const u8 {
        return self.methods[index][0..self.method_lengths[index]];
    }

    fn body(self: *const MutationAgent, index: usize) []const u8 {
        return self.bodies[index][0..self.body_lengths[index]];
    }
};

const ConfirmationRecorder = struct {
    answer: bool,
    calls: usize = 0,
    skill_id: [64]u8 = undefined,
    skill_id_len: usize = 0,
    target_version: [64]u8 = undefined,
    target_version_len: usize = 0,

    fn confirmation(self: *ConfirmationRecorder) skill_bridge.Confirmation {
        return .{ .context = self, .ask_fn = ask };
    }

    fn ask(context: *anyopaque, intent: skill_bridge.ConfirmationIntent) anyerror!bool {
        const self: *ConfirmationRecorder = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.skill_id_len = intent.skill_id.len;
        @memcpy(self.skill_id[0..intent.skill_id.len], intent.skill_id);
        self.target_version_len = intent.target_version.len;
        @memcpy(self.target_version[0..intent.target_version.len], intent.target_version);
        return self.answer;
    }
};

test "verified prepare intent is confirmed before approval" {
    var agent = MutationAgent{};
    var confirmation = ConfirmationRecorder{ .answer = true };
    var reply = try skill_bridge.executePreparedMutation(
        std.testing.allocator,
        agent.caller(),
        .install,
        "{\"skillId\":\"keco-create-map\"}",
        1_000,
        confirmation.confirmation(),
    );
    defer reply.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), confirmation.calls);
    try std.testing.expectEqualStrings("keco-create-map", confirmation.skill_id[0..confirmation.skill_id_len]);
    try std.testing.expectEqualStrings("1.1.0", confirmation.target_version[0..confirmation.target_version_len]);
    try std.testing.expectEqualStrings("skills.prepare_install", agent.method(0));
    try std.testing.expectEqualStrings("skills.approve", agent.method(1));
    try std.testing.expectEqualStrings(
        "{\"operationId\":\"0123456789abcdef0123456789abcdef\",\"manifestDigest\":\"sha256:3333333333333333333333333333333333333333333333333333333333333333\",\"expiresAtNs\":60000001000}",
        agent.body(1),
    );
    try std.testing.expectEqualStrings(
        "{\"status\":\"completed\",\"operationId\":\"0123456789abcdef0123456789abcdef\"}",
        reply.success,
    );
}

test "declined native confirmation cancels the prepared operation" {
    var agent = MutationAgent{};
    var confirmation = ConfirmationRecorder{ .answer = false };
    var reply = try skill_bridge.executePreparedMutation(
        std.testing.allocator,
        agent.caller(),
        .upgrade,
        "{\"skillId\":\"keco-create-map\"}",
        1_000,
        confirmation.confirmation(),
    );
    defer reply.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("skills.prepare_upgrade", agent.method(0));
    try std.testing.expectEqualStrings("skills.cancel", agent.method(1));
    try std.testing.expectEqualStrings(
        "{\"operationId\":\"0123456789abcdef0123456789abcdef\"}",
        agent.body(1),
    );
    try std.testing.expectEqualStrings(
        "{\"status\":\"cancelled\",\"operationId\":\"0123456789abcdef0123456789abcdef\"}",
        reply.success,
    );
}

const UninstallAgent = struct {
    call_count: usize = 0,
    last_method: [64]u8 = undefined,
    last_method_len: usize = 0,
    last_body: [256]u8 = undefined,
    last_body_len: usize = 0,

    fn caller(self: *UninstallAgent) skill_bridge.AgentCaller {
        return .{ .context = self, .call_fn = call };
    }

    fn call(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method_name: []const u8,
        body_json: []const u8,
    ) anyerror!skill_bridge.Reply {
        const self: *UninstallAgent = @ptrCast(@alignCast(context));
        self.call_count += 1;
        self.last_method_len = method_name.len;
        @memcpy(self.last_method[0..method_name.len], method_name);
        self.last_body_len = body_json.len;
        @memcpy(self.last_body[0..body_json.len], body_json);
        if (self.call_count == 1) return .{ .success = try allocator.dupe(
            u8,
            "{\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.1.0\",\"enabled\":true,\"status\":\"ready\"}]}",
        ) };
        return .{ .success = try allocator.dupe(u8, "{}") };
    }
};

test "uninstall confirmation uses the installed Agent record before mutation" {
    var agent = UninstallAgent{};
    var confirmation = ConfirmationRecorder{ .answer = true };
    var reply = try skill_bridge.executeUninstall(
        std.testing.allocator,
        agent.caller(),
        "{\"skillId\":\"keco-create-map\"}",
        confirmation.confirmation(),
    );
    defer reply.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), agent.call_count);
    try std.testing.expectEqualStrings("keco-create-map", confirmation.skill_id[0..confirmation.skill_id_len]);
    try std.testing.expectEqualStrings("1.1.0", confirmation.target_version[0..confirmation.target_version_len]);
    try std.testing.expectEqualStrings("skills.uninstall", agent.last_method[0..agent.last_method_len]);
    try std.testing.expectEqualStrings(
        "{\"skillId\":\"keco-create-map\"}",
        agent.last_body[0..agent.last_body_len],
    );
    try std.testing.expectEqualStrings(
        "{\"status\":\"completed\",\"skillId\":\"keco-create-map\"}",
        reply.success,
    );
}
