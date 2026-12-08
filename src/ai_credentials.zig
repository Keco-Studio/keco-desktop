const std = @import("std");

pub const service = "dev.keco.studio";
pub const max_secret_bytes: usize = 2560;

pub const Provider = enum {
    openai,
    anthropic,
    keco,

    pub fn parse(value: []const u8) !Provider {
        if (std.mem.eql(u8, value, "openai")) return .openai;
        if (std.mem.eql(u8, value, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, value, "keco")) return .keco;
        return error.InvalidProvider;
    }
};

pub fn providerAccount(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "ai-provider.openai.api-key",
        .anthropic => "ai-provider.anthropic.api-key",
        .keco => "ai-provider.keco.api-token",
    };
}

pub fn providerLabel(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "OpenAI API Key",
        .anthropic => "Anthropic API Key",
        .keco => "Keco API Token",
    };
}

pub fn validateSecret(secret: []const u8) !void {
    if (secret.len == 0 or secret.len > max_secret_bytes) return error.InvalidSecret;
    if (!std.unicode.utf8ValidateSlice(secret)) return error.InvalidSecret;
    if (std.mem.indexOfScalar(u8, secret, 0) != null) return error.InvalidSecret;
    if (isUnicodeWhitespace(firstCodepoint(secret)) or isUnicodeWhitespace(lastCodepoint(secret))) {
        return error.InvalidSecret;
    }
}

fn firstCodepoint(value: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(value[0]) catch unreachable;
    return std.unicode.utf8Decode(value[0..len]) catch unreachable;
}

fn lastCodepoint(value: []const u8) u21 {
    var start = value.len - 1;
    while (start > 0 and value[start] & 0xc0 == 0x80) start -= 1;
    return std.unicode.utf8Decode(value[start..]) catch unreachable;
}

fn isUnicodeWhitespace(value: u21) bool {
    return switch (value) {
        0x0009...0x000d,
        0x0020,
        0x0085,
        0x00a0,
        0x1680,
        0x2000...0x200a,
        0x2028,
        0x2029,
        0x202f,
        0x205f,
        0x3000,
        => true,
        else => false,
    };
}

pub const Status = struct {
    openai: bool,
    anthropic: bool,
    keco: bool,
};

pub const MutationResult = enum {
    saved,
    deleted,
    cancelled,
};

pub const ConfirmationAction = enum {
    save,
    replace,
    delete,
};

pub const Confirmation = struct {
    context: *anyopaque,
    ask_fn: *const fn (*anyopaque, Provider, ConfirmationAction) anyerror!bool,

    fn ask(self: Confirmation, provider: Provider, action: ConfirmationAction) !bool {
        return self.ask_fn(self.context, provider, action);
    }
};

pub const CredentialStore = struct {
    context: *anyopaque,
    get_fn: *const fn (*anyopaque, Provider, []u8) anyerror!?[]const u8,
    set_fn: *const fn (*anyopaque, Provider, []const u8) anyerror!void,
    delete_fn: *const fn (*anyopaque, Provider) anyerror!bool,

    fn get(self: CredentialStore, provider: Provider, output: []u8) !?[]const u8 {
        return self.get_fn(self.context, provider, output);
    }

    fn set(self: CredentialStore, provider: Provider, secret: []const u8) !void {
        return self.set_fn(self.context, provider, secret);
    }

    fn delete(self: CredentialStore, provider: Provider) !bool {
        return self.delete_fn(self.context, provider);
    }
};

pub const Manager = struct {
    busy: bool = false,
    scratch: [max_secret_bytes]u8 = [_]u8{0} ** max_secret_bytes,

    pub fn status(self: *Manager, store: CredentialStore) !Status {
        try self.enter();
        defer self.leave();

        return .{
            .openai = try self.configured(store, .openai),
            .anthropic = try self.configured(store, .anthropic),
            .keco = try self.configured(store, .keco),
        };
    }

    pub fn set(
        self: *Manager,
        store: CredentialStore,
        provider: Provider,
        secret: []const u8,
        confirmation: Confirmation,
    ) !MutationResult {
        try validateSecret(secret);
        try self.enter();
        defer self.leave();

        const exists = try self.configured(store, provider);
        const action: ConfirmationAction = if (exists) .replace else .save;
        const accepted = confirmation.ask(provider, action) catch return error.CredentialUnavailable;
        if (!accepted) return .cancelled;

        @memcpy(self.scratch[0..secret.len], secret);
        store.set(provider, self.scratch[0..secret.len]) catch |err| return storeFailure(err);
        return .saved;
    }

    pub fn delete(
        self: *Manager,
        store: CredentialStore,
        provider: Provider,
        confirmation: Confirmation,
    ) !MutationResult {
        try self.enter();
        defer self.leave();

        const accepted = confirmation.ask(provider, .delete) catch return error.CredentialUnavailable;
        if (!accepted) return .cancelled;
        _ = store.delete(provider) catch |err| return storeFailure(err);
        return .deleted;
    }

    pub fn deinit(self: *Manager) void {
        self.busy = false;
        std.crypto.secureZero(u8, &self.scratch);
    }

    fn enter(self: *Manager) !void {
        if (self.busy) return error.CredentialBusy;
        self.busy = true;
        std.crypto.secureZero(u8, &self.scratch);
    }

    fn leave(self: *Manager) void {
        std.crypto.secureZero(u8, &self.scratch);
        self.busy = false;
    }

    fn configured(self: *Manager, store: CredentialStore, provider: Provider) !bool {
        std.crypto.secureZero(u8, &self.scratch);
        const value = store.get(provider, &self.scratch) catch |err| return storeFailure(err);
        const present = value != null;
        std.crypto.secureZero(u8, &self.scratch);
        return present;
    }
};

fn storeFailure(err: anyerror) anyerror {
    return switch (err) {
        error.CredentialLocked => error.CredentialLocked,
        error.CredentialDenied => error.CredentialDenied,
        else => error.CredentialUnavailable,
    };
}
