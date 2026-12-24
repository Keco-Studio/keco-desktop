const std = @import("std");
const subject = @import("mcp_credentials");

test "credential record round trips through a bounded canonical encoding" {
    const record = subject.Record{
        .client_id = "registered-client",
        .access_token = "access-value",
        .refresh_token = "refresh-value",
        .expires_at_unix = 1797956016,
    };
    var encoded_buffer: [subject.max_record_bytes]u8 = undefined;
    const encoded = try subject.encode(record, &encoded_buffer);
    try std.testing.expectEqualStrings(
        "{\"schemaVersion\":1,\"clientId\":\"registered-client\",\"accessToken\":\"access-value\",\"refreshToken\":\"refresh-value\",\"expiresAtUnix\":1797956016}",
        encoded,
    );

    var decoded = try subject.decode(std.testing.allocator, encoded);
    defer decoded.clearAndDeinit();
    try std.testing.expectEqualStrings(record.client_id, decoded.record.client_id);
    try std.testing.expectEqualStrings(record.access_token, decoded.record.access_token);
    try std.testing.expectEqualStrings(record.refresh_token, decoded.record.refresh_token);
    try std.testing.expectEqual(record.expires_at_unix, decoded.record.expires_at_unix);
}

test "credential record rejects unknown fields empty secrets and oversized values" {
    try std.testing.expectError(error.InvalidCredentialRecord, subject.decode(
        std.testing.allocator,
        "{\"schemaVersion\":1,\"clientId\":\"c\",\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAtUnix\":1,\"extra\":true}",
    ));
    try std.testing.expectError(error.InvalidCredentialRecord, subject.decode(
        std.testing.allocator,
        "{\"schemaVersion\":1,\"clientId\":\"c\",\"accessToken\":\"\",\"refreshToken\":\"r\",\"expiresAtUnix\":1}",
    ));

    const oversized = subject.Record{
        .client_id = "client",
        .access_token = &([_]u8{'a'} ** subject.max_record_bytes),
        .refresh_token = "refresh",
        .expires_at_unix = 1,
    };
    var output: [subject.max_record_bytes]u8 = undefined;
    try std.testing.expectError(error.CredentialTooLarge, subject.encode(oversized, &output));
}

test "refresh threshold is one minute before access token expiry" {
    const record = subject.Record{
        .client_id = "client",
        .access_token = "access",
        .refresh_token = "refresh",
        .expires_at_unix = 1000,
    };
    try std.testing.expect(!record.needsRefresh(939));
    try std.testing.expect(record.needsRefresh(940));
    try std.testing.expect(record.needsRefresh(1001));
}

test "write diagnostics expose only credential field lengths" {
    const record = subject.Record{
        .client_id = "client-secret-value",
        .access_token = "access-secret-value",
        .refresh_token = "refresh-secret-value",
        .expires_at_unix = 1797956016,
    };
    var output: [160]u8 = undefined;
    const diagnostic = try subject.formatWriteDiagnostic(record, 137, &output);

    try std.testing.expectEqualStrings(
        "mcp_credential_set.encoded_137.client_19.access_19.refresh_20",
        diagnostic,
    );
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, record.access_token) == null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, record.refresh_token) == null);
}
