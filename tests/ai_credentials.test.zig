const std = @import("std");
const ai = @import("ai_credentials");

test "providers map only fixed ids to stable accounts" {
    try std.testing.expectEqualStrings("ai-provider.openai.api-key", ai.providerAccount(try ai.Provider.parse("openai")));
    try std.testing.expectEqualStrings("ai-provider.anthropic.api-key", ai.providerAccount(try ai.Provider.parse("anthropic")));
    try std.testing.expectEqualStrings("ai-provider.keco.api-token", ai.providerAccount(try ai.Provider.parse("keco")));
    try std.testing.expectError(error.InvalidProvider, ai.Provider.parse("gemini"));
    try std.testing.expectError(error.InvalidProvider, ai.Provider.parse("OpenAI"));
}

test "provider labels never include credential values" {
    try std.testing.expectEqualStrings("OpenAI API Key", ai.providerLabel(.openai));
    try std.testing.expectEqualStrings("Anthropic API Key", ai.providerLabel(.anthropic));
    try std.testing.expectEqualStrings("Keco API Token", ai.providerLabel(.keco));
}

test "secret validation enforces byte utf8 nul and whitespace boundaries" {
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(""));
    try ai.validateSecret(&([_]u8{'a'} ** 2560));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(&([_]u8{'a'} ** 2561)));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(" key"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("key "));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("\xc2\xa0key"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("key\xe3\x80\x80"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("key\x00tail"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("\xff"));
    try ai.validateSecret("sk-\xe5\xaf\x86\xe9\x92\xa5");
}

const FakeStore = struct {
    values: [3][ai.max_secret_bytes]u8 = undefined,
    lengths: [3]usize = .{ 0, 0, 0 },
    present: [3]bool = .{ false, false, false },
    failure: enum { none, locked, denied, unavailable } = .none,

    fn store(self: *FakeStore) ai.CredentialStore {
        return .{
            .context = self,
            .get_fn = get,
            .set_fn = set,
            .delete_fn = delete,
        };
    }

    fn seed(self: *FakeStore, provider: ai.Provider, secret: []const u8) void {
        const index = @intFromEnum(provider);
        @memcpy(self.values[index][0..secret.len], secret);
        self.lengths[index] = secret.len;
        self.present[index] = true;
    }

    fn value(self: *const FakeStore, provider: ai.Provider) ?[]const u8 {
        const index = @intFromEnum(provider);
        if (!self.present[index]) return null;
        return self.values[index][0..self.lengths[index]];
    }

    fn maybeFail(self: *const FakeStore) !void {
        return switch (self.failure) {
            .none => {},
            .locked => error.CredentialLocked,
            .denied => error.CredentialDenied,
            .unavailable => error.CredentialUnavailable,
        };
    }

    fn get(context: *anyopaque, provider: ai.Provider, output: []u8) anyerror!?[]const u8 {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        try self.maybeFail();
        const existing = self.value(provider) orelse return null;
        if (existing.len > output.len) return error.NoSpaceLeft;
        @memcpy(output[0..existing.len], existing);
        return output[0..existing.len];
    }

    fn set(context: *anyopaque, provider: ai.Provider, secret: []const u8) anyerror!void {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        try self.maybeFail();
        self.seed(provider, secret);
    }

    fn delete(context: *anyopaque, provider: ai.Provider) anyerror!bool {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        try self.maybeFail();
        const index = @intFromEnum(provider);
        const existed = self.present[index];
        @memset(&self.values[index], 0);
        self.lengths[index] = 0;
        self.present[index] = false;
        return existed;
    }
};

const ConfirmationRecorder = struct {
    answer: bool,
    last_provider: ?ai.Provider = null,
    last_action: ?ai.ConfirmationAction = null,

    fn confirmation(self: *ConfirmationRecorder) ai.Confirmation {
        return .{ .context = self, .ask_fn = ask };
    }

    fn ask(context: *anyopaque, provider: ai.Provider, action: ai.ConfirmationAction) anyerror!bool {
        const self: *ConfirmationRecorder = @ptrCast(@alignCast(context));
        self.last_provider = provider;
        self.last_action = action;
        return self.answer;
    }
};

test "status returns only configured booleans" {
    var fake = FakeStore{};
    fake.seed(.openai, "openai-secret");
    fake.seed(.keco, "keco-secret");
    var manager = ai.Manager{};
    defer manager.deinit();

    const status = try manager.status(fake.store());

    try std.testing.expect(status.openai);
    try std.testing.expect(!status.anthropic);
    try std.testing.expect(status.keco);
    try std.testing.expect(std.mem.allEqual(u8, &manager.scratch, 0));
}

test "save and replace require confirmation" {
    var fake = FakeStore{};
    var manager = ai.Manager{};
    defer manager.deinit();
    var confirmation = ConfirmationRecorder{ .answer = true };

    try std.testing.expectEqual(
        ai.MutationResult.saved,
        try manager.set(fake.store(), .openai, "first-secret", confirmation.confirmation()),
    );
    try std.testing.expectEqual(ai.ConfirmationAction.save, confirmation.last_action.?);
    try std.testing.expectEqualStrings("first-secret", fake.value(.openai).?);

    try std.testing.expectEqual(
        ai.MutationResult.saved,
        try manager.set(fake.store(), .openai, "replacement", confirmation.confirmation()),
    );
    try std.testing.expectEqual(ai.ConfirmationAction.replace, confirmation.last_action.?);
    try std.testing.expectEqualStrings("replacement", fake.value(.openai).?);
}

test "cancelled replacement preserves the old secret" {
    var fake = FakeStore{};
    fake.seed(.openai, "old-secret");
    var manager = ai.Manager{};
    defer manager.deinit();
    var confirmation = ConfirmationRecorder{ .answer = false };

    try std.testing.expectEqual(
        ai.MutationResult.cancelled,
        try manager.set(fake.store(), .openai, "new-secret", confirmation.confirmation()),
    );
    try std.testing.expectEqualStrings("old-secret", fake.value(.openai).?);
    try std.testing.expectEqual(ai.ConfirmationAction.replace, confirmation.last_action.?);
}

test "delete is confirmed and absent delete is idempotent" {
    var fake = FakeStore{};
    fake.seed(.anthropic, "secret");
    var manager = ai.Manager{};
    defer manager.deinit();
    var cancelled = ConfirmationRecorder{ .answer = false };
    var accepted = ConfirmationRecorder{ .answer = true };

    try std.testing.expectEqual(
        ai.MutationResult.cancelled,
        try manager.delete(fake.store(), .anthropic, cancelled.confirmation()),
    );
    try std.testing.expectEqualStrings("secret", fake.value(.anthropic).?);
    try std.testing.expectEqual(
        ai.MutationResult.deleted,
        try manager.delete(fake.store(), .anthropic, accepted.confirmation()),
    );
    try std.testing.expect(fake.value(.anthropic) == null);
    try std.testing.expectEqual(
        ai.MutationResult.deleted,
        try manager.delete(fake.store(), .anthropic, accepted.confirmation()),
    );
    try std.testing.expectEqual(ai.ConfirmationAction.delete, accepted.last_action.?);
}

test "locked denied and unavailable outcomes remain distinct" {
    var fake = FakeStore{};
    var manager = ai.Manager{};
    defer manager.deinit();

    fake.failure = .locked;
    try std.testing.expectError(error.CredentialLocked, manager.status(fake.store()));
    fake.failure = .denied;
    try std.testing.expectError(error.CredentialDenied, manager.status(fake.store()));
    fake.failure = .unavailable;
    try std.testing.expectError(error.CredentialUnavailable, manager.status(fake.store()));
}

test "an overlapping operation fails busy" {
    var fake = FakeStore{};
    var manager = ai.Manager{ .busy = true };
    defer manager.deinit();
    var confirmation = ConfirmationRecorder{ .answer = true };

    try std.testing.expectError(error.CredentialBusy, manager.status(fake.store()));
    try std.testing.expectError(
        error.CredentialBusy,
        manager.set(fake.store(), .keco, "secret", confirmation.confirmation()),
    );
    try std.testing.expectError(
        error.CredentialBusy,
        manager.delete(fake.store(), .keco, confirmation.confirmation()),
    );
}

test "owned secret scratch is zero after success failure and shutdown" {
    var fake = FakeStore{};
    var manager = ai.Manager{};
    var confirmation = ConfirmationRecorder{ .answer = true };

    _ = try manager.set(fake.store(), .keco, "saved-secret", confirmation.confirmation());
    try std.testing.expect(std.mem.allEqual(u8, &manager.scratch, 0));

    fake.failure = .unavailable;
    try std.testing.expectError(
        error.CredentialUnavailable,
        manager.set(fake.store(), .keco, "failed-secret", confirmation.confirmation()),
    );
    try std.testing.expect(std.mem.allEqual(u8, &manager.scratch, 0));

    @memset(&manager.scratch, 0x7f);
    manager.deinit();
    try std.testing.expect(std.mem.allEqual(u8, &manager.scratch, 0));
}
