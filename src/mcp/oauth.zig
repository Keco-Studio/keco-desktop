const std = @import("std");
const oauth = @import("oauth");

pub const resource_url = "https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp";
pub const authorization_server = "https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1";
pub const authorization_endpoint = authorization_server ++ "/oauth/authorize";
pub const token_endpoint = authorization_server ++ "/oauth/token";
pub const registration_endpoint = authorization_server ++ "/oauth/clients/register";

const max_client_id_bytes: usize = 512;
const max_token_bytes: usize = 2048;

pub const Metadata = struct {
    resource: []const u8 = resource_url,
    authorization_server: []const u8 = authorization_server,
};

pub const TokenSet = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    expires_in: u32,
};

pub const MainThreadGate = struct {
    thread_id: std.Thread.Id,

    pub fn capture() MainThreadGate {
        return .{ .thread_id = std.Thread.getCurrentId() };
    }

    pub fn assertCurrent(self: MainThreadGate) !void {
        if (std.Thread.getCurrentId() != self.thread_id) return error.WrongThread;
    }
};

pub const PendingSession = struct {
    client_id: [max_client_id_bytes]u8 = [_]u8{0} ** max_client_id_bytes,
    client_id_len: usize = 0,
    access_token: [max_token_bytes]u8 = [_]u8{0} ** max_token_bytes,
    access_token_len: usize = 0,
    refresh_token: [max_token_bytes]u8 = [_]u8{0} ** max_token_bytes,
    refresh_token_len: usize = 0,
    expires_at_unix: i64 = 0,

    pub fn init(client_id: []const u8, tokens: TokenSet, now_unix: i64) !PendingSession {
        try validateValue(client_id, max_client_id_bytes);
        try validateValue(tokens.access_token, max_token_bytes);
        try validateValue(tokens.refresh_token, max_token_bytes);
        if (tokens.expires_in == 0) return error.InvalidTokenResponse;

        var pending = PendingSession{
            .client_id_len = client_id.len,
            .access_token_len = tokens.access_token.len,
            .refresh_token_len = tokens.refresh_token.len,
            .expires_at_unix = std.math.add(
                i64,
                now_unix,
                @as(i64, @intCast(tokens.expires_in)),
            ) catch return error.InvalidTokenResponse,
        };
        @memcpy(pending.client_id[0..client_id.len], client_id);
        @memcpy(pending.access_token[0..tokens.access_token.len], tokens.access_token);
        @memcpy(pending.refresh_token[0..tokens.refresh_token.len], tokens.refresh_token);
        return pending;
    }

    pub fn clientId(self: *const PendingSession) []const u8 {
        return self.client_id[0..self.client_id_len];
    }

    pub fn accessToken(self: *const PendingSession) []const u8 {
        return self.access_token[0..self.access_token_len];
    }

    pub fn refreshToken(self: *const PendingSession) []const u8 {
        return self.refresh_token[0..self.refresh_token_len];
    }

    pub fn clear(self: *PendingSession) void {
        std.crypto.secureZero(u8, &self.client_id);
        std.crypto.secureZero(u8, &self.access_token);
        std.crypto.secureZero(u8, &self.refresh_token);
        self.client_id_len = 0;
        self.access_token_len = 0;
        self.refresh_token_len = 0;
        self.expires_at_unix = 0;
    }
};

pub fn parseMetadata(source: []const u8) !Metadata {
    const Wire = struct {
        resource: []const u8,
        authorization_servers: []const []const u8,
        bearer_methods_supported: []const []const u8,
    };
    var parsed = std.json.parseFromSlice(Wire, std.heap.page_allocator, source, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .max_value_len = 4096,
    }) catch return error.InvalidOAuthMetadata;
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.resource, resource_url) or
        parsed.value.authorization_servers.len != 1 or
        !std.mem.eql(u8, parsed.value.authorization_servers[0], authorization_server) or
        parsed.value.bearer_methods_supported.len != 1 or
        !std.mem.eql(u8, parsed.value.bearer_methods_supported[0], "header"))
        return error.UntrustedOAuthMetadata;
    return .{};
}

pub fn registrationPayload(redirect_uri: []const u8, output: []u8) ![]const u8 {
    try validateLoopbackRedirect(redirect_uri);
    var writer = std.Io.Writer.fixed(output);
    std.json.Stringify.value(.{
        .client_name = "Keco Desktop",
        .redirect_uris = [_][]const u8{redirect_uri},
        .token_endpoint_auth_method = "none",
        .grant_types = [_][]const u8{ "authorization_code", "refresh_token" },
        .response_types = [_][]const u8{"code"},
    }, .{}, &writer) catch return error.BufferTooSmall;
    return writer.buffered();
}

pub fn authorizationUrl(
    transaction: *const oauth.Transaction,
    client_id: []const u8,
    output: []u8,
) ![]const u8 {
    try validateValue(client_id, max_client_id_bytes);
    var redirect_buffer: [128]u8 = undefined;
    const redirect_uri = try transaction.callbackUrl(&redirect_buffer);
    try validateLoopbackRedirect(redirect_uri);
    var challenge_buffer: [64]u8 = undefined;
    const challenge = try oauth.pkceChallenge(transaction.verifierValue(), &challenge_buffer);

    var writer = std.Io.Writer.fixed(output);
    try writer.writeAll(authorization_endpoint ++ "?response_type=code&client_id=");
    try appendPercentEncoded(&writer, client_id);
    try writer.writeAll("&redirect_uri=");
    try appendPercentEncoded(&writer, redirect_uri);
    try writer.writeAll("&code_challenge=");
    try appendPercentEncoded(&writer, challenge);
    try writer.writeAll("&code_challenge_method=S256&state=");
    try appendPercentEncoded(&writer, transaction.stateValue());
    try writer.writeAll("&scope=openid%20profile%20email%20offline_access&resource=");
    try appendPercentEncoded(&writer, resource_url);
    return writer.buffered();
}

pub fn tokenExchangePayload(
    client_id: []const u8,
    code: []const u8,
    verifier: []const u8,
    redirect_uri: []const u8,
    output: []u8,
) ![]const u8 {
    try validateValue(client_id, max_client_id_bytes);
    try validateValue(code, 4096);
    try validateValue(verifier, oauth.verifier_bytes);
    try validateLoopbackRedirect(redirect_uri);
    return formPayload(&.{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", client_id },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", redirect_uri },
        .{ "resource", resource_url },
    }, output);
}

pub fn refreshPayload(
    client_id: []const u8,
    refresh_token: []const u8,
    output: []u8,
) ![]const u8 {
    try validateValue(client_id, max_client_id_bytes);
    try validateValue(refresh_token, max_token_bytes);
    return formPayload(&.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", client_id },
        .{ "refresh_token", refresh_token },
        .{ "resource", resource_url },
    }, output);
}

pub fn parseClientRegistration(source: []const u8, output: []u8) ![]const u8 {
    const Wire = struct { client_id: []const u8 };
    var parsed = std.json.parseFromSlice(Wire, std.heap.page_allocator, source, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .max_value_len = 4096,
    }) catch return error.InvalidClientRegistration;
    defer parsed.deinit();
    validateValue(parsed.value.client_id, max_client_id_bytes) catch return error.InvalidClientRegistration;
    if (parsed.value.client_id.len > output.len) return error.ClientRegistrationTooLarge;
    @memcpy(output[0..parsed.value.client_id.len], parsed.value.client_id);
    return output[0..parsed.value.client_id.len];
}

pub fn parseTokenResponse(source: []const u8, output: []u8) !TokenSet {
    const Wire = struct {
        access_token: []const u8,
        refresh_token: []const u8,
        expires_in: u32,
        token_type: []const u8,
    };
    var parsed = std.json.parseFromSlice(Wire, std.heap.page_allocator, source, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .max_value_len = 8192,
    }) catch return error.InvalidTokenResponse;
    defer parsed.deinit();
    validateValue(parsed.value.access_token, max_token_bytes) catch return error.InvalidTokenResponse;
    validateValue(parsed.value.refresh_token, max_token_bytes) catch return error.InvalidTokenResponse;
    if (!std.mem.eql(u8, parsed.value.token_type, "bearer") or parsed.value.expires_in == 0)
        return error.InvalidTokenResponse;
    const total = std.math.add(usize, parsed.value.access_token.len, parsed.value.refresh_token.len) catch
        return error.TokenResponseTooLarge;
    if (total > output.len) return error.TokenResponseTooLarge;
    @memcpy(output[0..parsed.value.access_token.len], parsed.value.access_token);
    @memcpy(output[parsed.value.access_token.len..total], parsed.value.refresh_token);
    return .{
        .access_token = output[0..parsed.value.access_token.len],
        .refresh_token = output[parsed.value.access_token.len..total],
        .expires_in = parsed.value.expires_in,
    };
}

pub fn publicError(err: anyerror) []const u8 {
    return switch (err) {
        error.AuthorizationDenied => "authorization_denied",
        error.InvalidOAuthMetadata,
        error.UntrustedOAuthMetadata,
        error.InvalidClientRegistration,
        error.InvalidTokenResponse,
        error.StateMismatch,
        error.InvalidCallback,
        => "invalid_oauth_response",
        else => "oauth_unavailable",
    };
}

fn formPayload(fields: []const [2][]const u8, output: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    for (fields, 0..) |field, index| {
        if (index != 0) try writer.writeByte('&');
        try appendPercentEncoded(&writer, field[0]);
        try writer.writeByte('=');
        try appendPercentEncoded(&writer, field[1]);
    }
    return writer.buffered();
}

fn appendPercentEncoded(writer: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try writer.writeByte(byte);
        } else {
            try writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        }
    }
}

fn validateLoopbackRedirect(value: []const u8) !void {
    if (!std.mem.startsWith(u8, value, "http://127.0.0.1:") or
        !std.mem.endsWith(u8, value, "/auth/desktop/callback") or
        std.mem.indexOfAny(u8, value, "?#") != null)
        return error.InvalidRedirectUri;
}

fn validateValue(value: []const u8, max_bytes: usize) !void {
    if (value.len == 0 or value.len > max_bytes or !std.unicode.utf8ValidateSlice(value) or
        std.mem.indexOfScalar(u8, value, 0) != null)
        return error.InvalidOAuthValue;
}
