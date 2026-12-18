const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc");
const protocol = @import("protocol");

const exchange_secret = [_]u8{0x6b} ** protocol.secret_length;

const UnixServer = struct {
    fn serveOne(listener: *ipc.UnixListener, server_error: *?anyerror) void {
        serve(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serve(listener: *ipc.UnixListener) !void {
        const stream = try listener.accept();
        defer stream.close(listener.io);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(listener.io, &read_buffer);
        var writer = stream.writer(listener.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var decoded = try protocol.decode(std.testing.allocator, exchange_secret, request);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("skills.list", decoded.method);

        const response = try protocol.encode(
            std.testing.allocator,
            exchange_secret,
            decoded.request_id,
            "response",
            "{\"requestId\":1,\"ok\":true,\"body\":{}}",
        );
        defer std.testing.allocator.free(response);
        try ipc.writeFrame(&writer.interface, response);
    }

    fn serveOversizedHeader(listener: *ipc.UnixListener, server_error: *?anyerror) void {
        serveOversized(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serveOversized(listener: *ipc.UnixListener) !void {
        const stream = try listener.accept();
        defer stream.close(listener.io);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [4]u8 = undefined;
        var reader = stream.reader(listener.io, &read_buffer);
        var writer = stream.writer(listener.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var oversized_header: [4]u8 = undefined;
        std.mem.writeInt(u32, &oversized_header, protocol.max_frame_bytes + 1, .big);
        try writer.interface.writeAll(&oversized_header);
        try writer.interface.flush();
    }

    fn serveTruncatedFrame(listener: *ipc.UnixListener, server_error: *?anyerror) void {
        serveTruncated(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serveTruncated(listener: *ipc.UnixListener) !void {
        const stream = try listener.accept();
        defer stream.close(listener.io);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [8]u8 = undefined;
        var reader = stream.reader(listener.io, &read_buffer);
        var writer = stream.writer(listener.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, 8, .big);
        try writer.interface.writeAll(&header);
        try writer.interface.writeAll("short");
        try writer.interface.flush();
    }
};

const WindowsServer = if (builtin.os.tag == .windows) struct {
    fn serveOne(listener: *ipc.WindowsListener, server_error: *?anyerror) void {
        serve(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serve(listener: *ipc.WindowsListener) !void {
        const file = try listener.accept();
        defer listener.disconnect();
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = file.readerStreaming(std.testing.io, &read_buffer);
        var writer = file.writerStreaming(std.testing.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var decoded = try protocol.decode(std.testing.allocator, exchange_secret, request);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("skills.list", decoded.method);
        const response = try protocol.encode(
            std.testing.allocator,
            exchange_secret,
            decoded.request_id,
            "response",
            "{\"requestId\":1,\"ok\":true,\"body\":{}}",
        );
        defer std.testing.allocator.free(response);
        try ipc.writeFrame(&writer.interface, response);
    }

    fn serveOversizedHeader(listener: *ipc.WindowsListener, server_error: *?anyerror) void {
        serveOversized(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serveOversized(listener: *ipc.WindowsListener) !void {
        const file = try listener.accept();
        defer listener.disconnect();
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [4]u8 = undefined;
        var reader = file.readerStreaming(std.testing.io, &read_buffer);
        var writer = file.writerStreaming(std.testing.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var oversized_header: [4]u8 = undefined;
        std.mem.writeInt(u32, &oversized_header, protocol.max_frame_bytes + 1, .big);
        try writer.interface.writeAll(&oversized_header);
        try writer.interface.flush();
    }

    fn serveTruncatedFrame(listener: *ipc.WindowsListener, server_error: *?anyerror) void {
        serveTruncated(listener) catch |err| {
            server_error.* = err;
        };
    }

    fn serveTruncated(listener: *ipc.WindowsListener) !void {
        const file = try listener.accept();
        defer listener.disconnect();
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [8]u8 = undefined;
        var reader = file.readerStreaming(std.testing.io, &read_buffer);
        var writer = file.writerStreaming(std.testing.io, &write_buffer);
        const request = try ipc.readFrame(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(request);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, 8, .big);
        try writer.interface.writeAll(&header);
        try writer.interface.writeAll("short");
        try writer.interface.flush();
    }
} else struct {};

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

test "inherited secret file reading clears buffered copies on every exit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const expected = [_]u8{0xa6} ** protocol.secret_length;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret", .data = &expected });

    var success_scratch = [_]u8{0xcc} ** 64;
    const secret_file = try tmp.dir.openFile(std.testing.io, "secret", .{});
    defer secret_file.close(std.testing.io);
    const actual = try ipc.readInheritedSecretFile(std.testing.io, secret_file, &success_scratch);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expect(std.mem.allEqual(u8, &success_scratch, 0));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "short", .data = expected[0..8] });
    var failure_scratch = [_]u8{0xcc} ** 64;
    const short_file = try tmp.dir.openFile(std.testing.io, "short", .{});
    defer short_file.close(std.testing.io);
    try std.testing.expectError(
        error.InvalidSecretChannel,
        ipc.readInheritedSecretFile(std.testing.io, short_file, &failure_scratch),
    );
    try std.testing.expect(std.mem.allEqual(u8, &failure_scratch, 0));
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

test "unix client exchanges one bounded frame with the owner-only listener" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var listener = try ipc.UnixListener.open(std.testing.io, tmp.dir, socket_root, "default");
    defer listener.deinit();

    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, UnixServer.serveOne, .{ &listener, &server_error });
    var connection = try ipc.UnixClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        socket_root,
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const response = try connection.transport().exchange(std.testing.allocator, request);
    defer std.testing.allocator.free(response);
    try std.testing.expect(response.len <= protocol.max_frame_bytes + 4);
    connection.close();

    thread.join();
    if (server_error) |err| return err;
}

test "unix production client accepts only the default profile" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.expectError(
        error.InvalidProfile,
        ipc.UnixClientConnection.connect(std.testing.allocator, std.testing.io, socket_root, "other"),
    );
}

test "unix client reports a missing default socket" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.expectError(
        error.FileNotFound,
        ipc.UnixClientConnection.connect(std.testing.allocator, std.testing.io, socket_root, "default"),
    );
}

test "unix client closes after an oversized response header" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var listener = try ipc.UnixListener.open(std.testing.io, tmp.dir, socket_root, "default");
    defer listener.deinit();
    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, UnixServer.serveOversizedHeader, .{ &listener, &server_error });
    var connection = try ipc.UnixClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        socket_root,
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const transport = connection.transport();
    try std.testing.expectError(
        error.FrameTooLarge,
        transport.exchange(std.testing.failing_allocator, request),
    );
    try std.testing.expectError(error.ConnectionClosed, transport.exchange(std.testing.allocator, request));

    thread.join();
    if (server_error) |err| return err;
}

test "unix client closes after a truncated response frame" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var socket_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_root = try std.fmt.bufPrint(&socket_root_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var listener = try ipc.UnixListener.open(std.testing.io, tmp.dir, socket_root, "default");
    defer listener.deinit();
    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, UnixServer.serveTruncatedFrame, .{ &listener, &server_error });
    var connection = try ipc.UnixClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        socket_root,
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const transport = connection.transport();
    try std.testing.expectError(error.InvalidFrame, transport.exchange(std.testing.allocator, request));
    try std.testing.expectError(error.ConnectionClosed, transport.exchange(std.testing.allocator, request));

    thread.join();
    if (server_error) |err| return err;
}

test "windows client exchanges one bounded frame with the protected named pipe" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var listener = try ipc.WindowsListener.open(std.testing.allocator, "default");
    defer listener.deinit();
    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, WindowsServer.serveOne, .{ &listener, &server_error });
    var connection = try ipc.WindowsClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        "ignored-runtime-path",
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const response = try connection.transport().exchange(std.testing.allocator, request);
    defer std.testing.allocator.free(response);
    try std.testing.expect(response.len <= protocol.max_frame_bytes + 4);
    try std.testing.expect(ipc.windows_pipe_policy.current_user_only);
    try std.testing.expect(ipc.windows_pipe_policy.reject_remote_clients);
    connection.close();

    thread.join();
    if (server_error) |err| return err;
}

test "windows production client accepts only the default profile" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expectError(
        error.InvalidProfile,
        ipc.WindowsClientConnection.connect(
            std.testing.allocator,
            std.testing.io,
            "ignored-runtime-path",
            "other",
        ),
    );
}

test "windows client reports a missing default pipe" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    try std.testing.expectError(
        error.NamedPipeUnavailable,
        ipc.WindowsClientConnection.connect(
            std.testing.allocator,
            std.testing.io,
            "ignored-runtime-path",
            "default",
        ),
    );
}

test "windows client closes after an oversized response header" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var listener = try ipc.WindowsListener.open(std.testing.allocator, "default");
    defer listener.deinit();
    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, WindowsServer.serveOversizedHeader, .{ &listener, &server_error });
    var connection = try ipc.WindowsClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        "ignored-runtime-path",
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const transport = connection.transport();
    try std.testing.expectError(
        error.FrameTooLarge,
        transport.exchange(std.testing.failing_allocator, request),
    );
    try std.testing.expectError(error.ConnectionClosed, transport.exchange(std.testing.allocator, request));

    thread.join();
    if (server_error) |err| return err;
}

test "windows client closes after a truncated response frame" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    var listener = try ipc.WindowsListener.open(std.testing.allocator, "default");
    defer listener.deinit();
    var server_error: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, WindowsServer.serveTruncatedFrame, .{ &listener, &server_error });
    var connection = try ipc.WindowsClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        "ignored-runtime-path",
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, exchange_secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const transport = connection.transport();
    try std.testing.expectError(error.InvalidFrame, transport.exchange(std.testing.allocator, request));
    try std.testing.expectError(error.ConnectionClosed, transport.exchange(std.testing.allocator, request));

    thread.join();
    if (server_error) |err| return err;
}
