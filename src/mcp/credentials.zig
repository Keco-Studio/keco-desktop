const std = @import("std");

pub const service = "dev.keco.studio";
pub const account = "mcp.keco.oauth-session";
pub const max_record_bytes: usize = 2560;
const refresh_early_seconds: i64 = 60;

pub const Record = struct {
    client_id: []const u8,
    access_token: []const u8,
    refresh_token: []const u8,
    expires_at_unix: i64,

    pub fn needsRefresh(self: Record, now_unix: i64) bool {
        return now_unix >= self.expires_at_unix - refresh_early_seconds;
    }
};

pub fn formatWriteDiagnostic(record: Record, encoded_len: usize, output: []u8) ![]const u8 {
    return std.fmt.bufPrint(
        output,
        "mcp_credential_set.encoded_{d}.client_{d}.access_{d}.refresh_{d}",
        .{
            encoded_len,
            record.client_id.len,
            record.access_token.len,
            record.refresh_token.len,
        },
    );
}

const Wire = struct {
    schemaVersion: u8,
    clientId: []const u8,
    accessToken: []const u8,
    refreshToken: []const u8,
    expiresAtUnix: i64,
};

pub const Decoded = struct {
    parsed: std.json.Parsed(Wire),
    record: Record,

    pub fn clearAndDeinit(self: *Decoded) void {
        wipeWire(&self.parsed.value);
        self.parsed.deinit();
        self.* = undefined;
    }
};

pub fn encode(record: Record, output: []u8) ![]const u8 {
    if (record.client_id.len > 512 or record.access_token.len > 2048 or record.refresh_token.len > 2048)
        return error.CredentialTooLarge;
    try validateRecord(record);
    const bounded = output[0..@min(output.len, max_record_bytes)];
    var writer = std.Io.Writer.fixed(bounded);
    std.json.Stringify.value(Wire{
        .schemaVersion = 1,
        .clientId = record.client_id,
        .accessToken = record.access_token,
        .refreshToken = record.refresh_token,
        .expiresAtUnix = record.expires_at_unix,
    }, .{}, &writer) catch return error.CredentialTooLarge;
    return writer.buffered();
}

pub fn decode(allocator: std.mem.Allocator, source: []const u8) !Decoded {
    if (source.len == 0 or source.len > max_record_bytes) return error.InvalidCredentialRecord;
    var parsed = std.json.parseFromSlice(Wire, allocator, source, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .max_value_len = max_record_bytes,
    }) catch return error.InvalidCredentialRecord;
    errdefer {
        wipeWire(&parsed.value);
        parsed.deinit();
    }
    if (parsed.value.schemaVersion != 1) return error.InvalidCredentialRecord;
    const record = Record{
        .client_id = parsed.value.clientId,
        .access_token = parsed.value.accessToken,
        .refresh_token = parsed.value.refreshToken,
        .expires_at_unix = parsed.value.expiresAtUnix,
    };
    validateRecord(record) catch return error.InvalidCredentialRecord;
    return .{ .parsed = parsed, .record = record };
}

fn validateRecord(record: Record) !void {
    try validateField(record.client_id, 512);
    try validateField(record.access_token, 2048);
    try validateField(record.refresh_token, 2048);
    if (record.expires_at_unix <= 0) return error.InvalidCredentialRecord;
}

fn validateField(value: []const u8, max_bytes: usize) !void {
    if (value.len == 0 or value.len > max_bytes or !std.unicode.utf8ValidateSlice(value) or
        std.mem.indexOfScalar(u8, value, 0) != null)
        return error.InvalidCredentialRecord;
}

fn wipeWire(wire: *Wire) void {
    std.crypto.secureZero(u8, @constCast(wire.clientId));
    std.crypto.secureZero(u8, @constCast(wire.accessToken));
    std.crypto.secureZero(u8, @constCast(wire.refreshToken));
}
