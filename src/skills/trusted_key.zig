const std = @import("std");

pub fn parseHex(value: []const u8) !?[32]u8 {
    if (value.len == 0) return null;
    if (value.len != 64) return error.InvalidPublicKey;
    for (value) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f'))
            return error.InvalidPublicKey;
    }
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, value) catch return error.InvalidPublicKey;
    return result;
}
