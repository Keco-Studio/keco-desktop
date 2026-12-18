const std = @import("std");
const protocol = @import("protocol");

const first_secret = [_]u8{0x11} ** protocol.secret_length;
const second_secret = [_]u8{0x22} ** protocol.secret_length;

test "frame authentication binds request id method and exact body" {
    const frame = try protocol.encode(std.testing.allocator, first_secret, 7, "skills.list", "{}");
    defer std.testing.allocator.free(frame);

    var decoded = try protocol.decode(std.testing.allocator, first_secret, frame);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 7), decoded.request_id);
    try std.testing.expectEqualStrings("skills.list", decoded.method);
    try std.testing.expectEqualStrings("{}", decoded.body);

    var tampered = try std.testing.allocator.dupe(u8, frame);
    defer std.testing.allocator.free(tampered);
    const body_offset = std.mem.indexOf(u8, tampered, "\"body\":\"{}\"") orelse
        return error.InvalidTestFixture;
    const exact_body = body_offset + "\"body\":\"".len;
    tampered[exact_body] = '[';
    tampered[exact_body + 1] = ']';
    try std.testing.expectError(error.InvalidAuthentication, protocol.decode(std.testing.allocator, first_secret, tampered));
}

test "session rejects duplicate request ids and frames from an old launch" {
    var first = protocol.Session.init(first_secret);
    const frame = try protocol.encode(std.testing.allocator, first_secret, 41, "skills.list", "{}");
    defer std.testing.allocator.free(frame);

    var accepted = try first.decodeAndAccept(std.testing.allocator, frame);
    accepted.deinit();
    try std.testing.expectError(error.DuplicateRequest, first.decodeAndAccept(std.testing.allocator, frame));

    var restarted = protocol.Session.init(second_secret);
    try std.testing.expectError(error.InvalidAuthentication, restarted.decodeAndAccept(std.testing.allocator, frame));
}

test "decoder rejects a frame larger than one mebibyte before parsing" {
    var frame: [4]u8 = undefined;
    std.mem.writeInt(u32, &frame, protocol.max_frame_bytes + 1, .big);
    try std.testing.expectError(error.FrameTooLarge, protocol.decode(std.testing.allocator, first_secret, &frame));
}

test "sanitized diagnostics reject paths urls and secret labels" {
    try protocol.assertSanitized("operation=abc phase=failed code=invalid_package");
    inline for (.{
        "path=/Users/alice/Library/Application Support/Keco",
        "download=https://github.com/Keco-Studio/private?token=x",
        "session_secret=abcd",
        "approval_token=abcd",
        "api_key=abcd",
    }) |unsafe| {
        try std.testing.expectError(error.UnsafeDiagnostic, protocol.assertSanitized(unsafe));
    }
}
