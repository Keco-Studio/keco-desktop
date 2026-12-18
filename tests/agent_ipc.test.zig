const std = @import("std");
const ipc = @import("ipc");
const protocol = @import("protocol");

test "launch contract accepts a session secret only from the inherited private channel" {
    const expected = [_]u8{0xa5} ** protocol.secret_length;
    var secret_reader = std.Io.Reader.fixed(&expected);
    const actual = try ipc.readInheritedSecret(&secret_reader);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    var short_reader = std.Io.Reader.fixed(expected[0 .. expected.len - 1]);
    try std.testing.expectError(error.InvalidSecretChannel, ipc.readInheritedSecret(&short_reader));

    var oversized = expected ++ [_]u8{0xff};
    var oversized_reader = std.Io.Reader.fixed(&oversized);
    try std.testing.expectError(error.InvalidSecretChannel, ipc.readInheritedSecret(&oversized_reader));

    try ipc.validateLaunch(&.{"KecoAgent"}, &.{});
    try std.testing.expectError(
        error.SecretExposure,
        ipc.validateLaunch(&.{ "KecoAgent", "--session-secret=visible" }, &.{}),
    );
    try std.testing.expectError(
        error.SecretExposure,
        ipc.validateLaunch(&.{"KecoAgent"}, &.{"KECO_AGENT_SECRET=visible"}),
    );
}

test "IPC reads one bounded length-prefixed frame without trusting its body" {
    const secret = [_]u8{0x31} ** protocol.secret_length;
    const encoded = try protocol.encode(std.testing.allocator, secret, 8, "skills.list", "{}");
    defer std.testing.allocator.free(encoded);

    var reader = std.Io.Reader.fixed(encoded);
    const frame = try ipc.readFrame(std.testing.allocator, &reader);
    defer std.testing.allocator.free(frame);
    try std.testing.expectEqualSlices(u8, encoded, frame);

    var oversized_header: [4]u8 = undefined;
    std.mem.writeInt(u32, &oversized_header, protocol.max_frame_bytes + 1, .big);
    var oversized_reader = std.Io.Reader.fixed(&oversized_header);
    try std.testing.expectError(error.FrameTooLarge, ipc.readFrame(std.testing.allocator, &oversized_reader));
}

test "native endpoint policy rejects caller controlled paths and isolates profiles" {
    var unix_name: [ipc.max_endpoint_name_bytes]u8 = undefined;
    const macos = try ipc.endpointName(.macos, "default", &unix_name);
    try std.testing.expectEqualStrings("keco-agent-default.sock", macos);

    var pipe_name: [ipc.max_endpoint_name_bytes]u8 = undefined;
    const windows = try ipc.endpointName(.windows, "default", &pipe_name);
    try std.testing.expectEqualStrings("\\\\.\\pipe\\KecoAgent-default", windows);
    try std.testing.expect(ipc.windows_pipe_policy.current_user_only);
    try std.testing.expect(ipc.windows_pipe_policy.reject_remote_clients);
    try std.testing.expectEqualStrings("D:P(A;;GA;;;OW)", ipc.windows_pipe_policy.security_descriptor);

    try std.testing.expectError(error.InvalidProfile, ipc.endpointName(.macos, "../escape", &unix_name));
    try std.testing.expectError(error.InvalidProfile, ipc.endpointName(.windows, "profile/path", &pipe_name));
}

test "unix endpoint is owner-only and a second host for the profile is rejected" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var first = try ipc.UnixListener.open(
        std.testing.io,
        tmp.dir,
        socket_root,
        "default",
    );
    defer first.deinit();

    const socket_stat = try tmp.dir.statFile(std.testing.io, "keco-agent-default.sock", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), socket_stat.permissions.toMode() & 0o777);
    const directory_stat = try tmp.dir.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), directory_stat.permissions.toMode() & 0o777);

    try std.testing.expectError(
        error.AgentAlreadyRunning,
        ipc.UnixListener.open(std.testing.io, tmp.dir, socket_root, "default"),
    );
}
