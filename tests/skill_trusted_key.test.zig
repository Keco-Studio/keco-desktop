const std = @import("std");
const trusted_key = @import("trusted_key");

test "trusted key parser keeps an empty build value safely unavailable" {
    try std.testing.expect((try trusted_key.parseHex("")) == null);
}

test "trusted key parser accepts exactly 32 lowercase hex bytes" {
    const parsed = (try trusted_key.parseHex(
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
    )).?;
    try std.testing.expectEqual(@as(u8, 0x00), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x1f), parsed[31]);
}

test "trusted key parser rejects malformed or uppercase configured values" {
    try std.testing.expectError(error.InvalidPublicKey, trusted_key.parseHex("00"));
    try std.testing.expectError(
        error.InvalidPublicKey,
        trusted_key.parseHex("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F"),
    );
}
