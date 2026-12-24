const std = @import("std");
const oauth = @import("oauth");
const subject = @import("mcp_oauth");

const valid_metadata =
    \\{"resource":"https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp","authorization_servers":["https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1"],"bearer_methods_supported":["header"]}
;

test "protected resource metadata accepts only the fixed Keco endpoints" {
    const metadata = try subject.parseMetadata(valid_metadata);
    try std.testing.expectEqualStrings(subject.resource_url, metadata.resource);
    try std.testing.expectEqualStrings(subject.authorization_server, metadata.authorization_server);

    const wrong_resource =
        \\{"resource":"https://evil.example/mcp","authorization_servers":["https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1"],"bearer_methods_supported":["header"]}
    ;
    const wrong_authorization_server =
        \\{"resource":"https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp","authorization_servers":["https://evil.example/auth"],"bearer_methods_supported":["header"]}
    ;
    try std.testing.expectError(error.UntrustedOAuthMetadata, subject.parseMetadata(wrong_resource));
    try std.testing.expectError(error.UntrustedOAuthMetadata, subject.parseMetadata(wrong_authorization_server));
}

test "registration and authorization bind the loopback redirect resource and PKCE S256" {
    var transaction = oauth.Transaction.forTest("state-value", "verifier-value");
    transaction.callback_port = 43123;
    var redirect_buffer: [128]u8 = undefined;
    const redirect_uri = try transaction.callbackUrl(&redirect_buffer);

    var registration_buffer: [512]u8 = undefined;
    const registration = try subject.registrationPayload(redirect_uri, &registration_buffer);
    try std.testing.expectEqualStrings(
        "{\"client_name\":\"Keco Desktop\",\"redirect_uris\":[\"http://127.0.0.1:43123/auth/desktop/callback\"],\"token_endpoint_auth_method\":\"none\",\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"]}",
        registration,
    );

    var authorization_buffer: [1024]u8 = undefined;
    const authorization = try subject.authorizationUrl(&transaction, "client-one", &authorization_buffer);
    try std.testing.expect(std.mem.startsWith(u8, authorization, subject.authorization_endpoint ++ "?"));
    try std.testing.expect(std.mem.indexOf(u8, authorization, "client_id=client-one") != null);
    try std.testing.expect(std.mem.indexOf(u8, authorization, "redirect_uri=http%3A%2F%2F127.0.0.1%3A43123%2Fauth%2Fdesktop%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, authorization, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.indexOf(u8, authorization, "state=state-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, authorization, "resource=https%3A%2F%2Flulrcirmwwvvnupmwqcq.supabase.co%2Ffunctions%2Fv1%2Fmcp") != null);
}

test "authorization requests match the production Keco OAuth contract" {
    var transaction = oauth.Transaction.forTest("state-value", "verifier-value");
    transaction.callback_port = 43123;

    var authorization_buffer: [2048]u8 = undefined;
    const authorization = try subject.authorizationUrl(&transaction, "client-one", &authorization_buffer);
    try std.testing.expect(std.mem.indexOf(u8, authorization, "scope=") == null);

    var redirect_buffer: [128]u8 = undefined;
    const redirect_uri = try transaction.callbackUrl(&redirect_buffer);
    var exchange_buffer: [1024]u8 = undefined;
    const exchange = try subject.tokenExchangePayload(
        "client-one",
        "authorization-code",
        "verifier-value",
        redirect_uri,
        &exchange_buffer,
    );
    try std.testing.expect(std.mem.indexOf(u8, exchange, "resource=") == null);
}

test "MCP callback requires the exact OAuth state" {
    var transaction = oauth.Transaction.forTest("state-value", "verifier-value");
    try std.testing.expectError(
        error.StateRequired,
        transaction.consumeCallbackRequiringState("/auth/desktop/callback?code=code-value"),
    );
    try std.testing.expectError(
        error.StateMismatch,
        transaction.consumeCallbackRequiringState("/auth/desktop/callback?code=code-value&state=wrong"),
    );
    try std.testing.expectEqualStrings(
        "code-value",
        try transaction.consumeCallbackRequiringState(
            "/auth/desktop/callback?code=code-value&state=state-value",
        ),
    );
}

test "OAuth response parsers copy only bounded public client and token values" {
    var client_buffer: [128]u8 = undefined;
    const client_id = try subject.parseClientRegistration(
        "{\"client_id\":\"registered-client\",\"client_id_issued_at\":1797952416}",
        &client_buffer,
    );
    try std.testing.expectEqualStrings("registered-client", client_id);

    var token_buffer: [256]u8 = undefined;
    const tokens = try subject.parseTokenResponse(
        "{\"access_token\":\"access-value\",\"refresh_token\":\"refresh-value\",\"expires_in\":3600,\"token_type\":\"bearer\"}",
        &token_buffer,
    );
    try std.testing.expectEqualStrings("access-value", tokens.access_token);
    try std.testing.expectEqualStrings("refresh-value", tokens.refresh_token);
    try std.testing.expectEqual(@as(u32, 3600), tokens.expires_in);
    try std.testing.expectError(error.InvalidTokenResponse, subject.parseTokenResponse(
        "{\"access_token\":\"access-value\",\"refresh_token\":\"refresh-value\",\"expires_in\":3600,\"token_type\":\"mac\"}",
        &token_buffer,
    ));
}

test "pending OAuth session owns token bytes until the main thread stores them" {
    var client_id = [_]u8{ 'c', 'l', 'i', 'e', 'n', 't' };
    var access_token = [_]u8{ 'a', 'c', 'c', 'e', 's', 's' };
    var refresh_token = [_]u8{ 'r', 'e', 'f', 'r', 'e', 's', 'h' };
    var pending = try subject.PendingSession.init(
        &client_id,
        .{
            .access_token = &access_token,
            .refresh_token = &refresh_token,
            .expires_in = 3600,
        },
        1798120000,
    );
    defer pending.clear();

    @memset(&client_id, 0);
    @memset(&access_token, 0);
    @memset(&refresh_token, 0);

    try std.testing.expectEqualStrings("client", pending.clientId());
    try std.testing.expectEqualStrings("access", pending.accessToken());
    try std.testing.expectEqualStrings("refresh", pending.refreshToken());
    try std.testing.expectEqual(@as(i64, 1798123600), pending.expires_at_unix);
}

test "MCP OAuth finalization rejects a worker thread" {
    const Context = struct {
        gate: *const subject.MainThreadGate,
        result: ?anyerror = null,

        fn run(self: *@This()) void {
            self.gate.assertCurrent() catch |err| {
                self.result = err;
                return;
            };
        }
    };

    const gate = subject.MainThreadGate.capture();
    try gate.assertCurrent();

    var context = Context{ .gate = &gate };
    const worker = try std.Thread.spawn(.{}, Context.run, .{&context});
    worker.join();
    try std.testing.expectEqual(error.WrongThread, context.result.?);
}

test "public OAuth errors are stable and never include response bodies" {
    try std.testing.expectEqualStrings("authorization_denied", subject.publicError(error.AuthorizationDenied));
    try std.testing.expectEqualStrings("invalid_oauth_response", subject.publicError(error.InvalidTokenResponse));
    try std.testing.expectEqualStrings("oauth_unavailable", subject.publicError(error.HttpRequestFailed));
}
