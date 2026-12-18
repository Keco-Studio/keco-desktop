const std = @import("std");
const builtin = @import("builtin");
const agent_client = @import("agent_client");
const protocol = @import("protocol");

pub const max_endpoint_name_bytes = 96;
const max_profile_bytes = 32;

pub const Platform = enum {
    macos,
    windows,
};

pub const windows_pipe_policy = .{
    .current_user_only = true,
    .reject_remote_clients = true,
    // Protected DACL granting generic-all only to the token owner.
    .security_descriptor = "D:P(A;;GA;;;OW)",
};

pub fn readInheritedSecret(reader: *std.Io.Reader) ![protocol.secret_length]u8 {
    var secret: [protocol.secret_length]u8 = undefined;
    errdefer std.crypto.secureZero(u8, &secret);
    reader.readSliceAll(&secret) catch return error.InvalidSecretChannel;
    _ = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => return secret,
        error.ReadFailed => return error.InvalidSecretChannel,
    };
    std.crypto.secureZero(u8, &secret);
    return error.InvalidSecretChannel;
}

pub fn readInheritedSecretFile(
    io: std.Io,
    file: std.Io.File,
    scratch: *[64]u8,
) ![protocol.secret_length]u8 {
    defer std.crypto.secureZero(u8, scratch);
    var reader = file.readerStreaming(io, scratch);
    return readInheritedSecret(&reader.interface);
}

pub fn validateLaunch(argv: []const []const u8, environment: []const []const u8) !void {
    if (argv.len != 1) {
        for (argv[1..]) |argument| {
            if (containsSensitiveLabel(argument)) return error.SecretExposure;
        }
        return error.UnexpectedArgument;
    }
    for (environment) |entry| {
        const separator = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        try validateEnvironmentName(entry[0..separator]);
    }
}

pub fn validateEnvironmentName(name: []const u8) !void {
    inline for (.{
        "KECO_AGENT_SECRET",
        "KECO_AGENT_SESSION_SECRET",
        "KECO_AGENT_APPROVAL_TOKEN",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
    }) |forbidden| {
        if (std.ascii.eqlIgnoreCase(name, forbidden)) return error.SecretExposure;
    }
}

pub fn readFrame(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var header: [4]u8 = undefined;
    reader.readSliceAll(&header) catch return error.InvalidFrame;
    const payload_length = std.mem.readInt(u32, &header, .big);
    if (payload_length > protocol.max_frame_bytes) return error.FrameTooLarge;

    const frame = try allocator.alloc(u8, 4 + @as(usize, payload_length));
    errdefer allocator.free(frame);
    @memcpy(frame[0..4], &header);
    reader.readSliceAll(frame[4..]) catch return error.InvalidFrame;
    return frame;
}

pub fn writeFrame(writer: *std.Io.Writer, frame: []const u8) !void {
    if (frame.len < 4) return error.InvalidFrame;
    const payload_length = std.mem.readInt(u32, frame[0..4], .big);
    if (payload_length > protocol.max_frame_bytes) return error.FrameTooLarge;
    if (frame.len != 4 + @as(usize, payload_length)) return error.InvalidFrame;
    try writer.writeAll(frame);
    try writer.flush();
}

pub fn endpointName(platform: Platform, profile: []const u8, output: []u8) ![]const u8 {
    try validateProfile(profile);
    return switch (platform) {
        .macos => std.fmt.bufPrint(output, "keco-agent-{s}.sock", .{profile}) catch error.NameTooLong,
        .windows => std.fmt.bufPrint(output, "\\\\.\\pipe\\KecoAgent-{s}", .{profile}) catch error.NameTooLong,
    };
}

pub const ClientConnection = if (builtin.os.tag == .windows)
    WindowsClientConnection
else
    UnixClientConnection;

pub const UnixClientConnection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    closed: bool = false,

    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        runtime_path: []const u8,
        profile: []const u8,
    ) !UnixClientConnection {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
        if (!std.mem.eql(u8, profile, "default")) return error.InvalidProfile;

        var endpoint_buffer: [max_endpoint_name_bytes]u8 = undefined;
        const endpoint = try endpointName(.macos, profile, &endpoint_buffer);
        var absolute_socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const absolute_socket = std.fmt.bufPrint(
            &absolute_socket_buffer,
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, runtime_path, "/"), endpoint },
        ) catch return error.NameTooLong;
        const address = try std.Io.net.UnixAddress.init(absolute_socket);
        return .{
            .allocator = allocator,
            .io = io,
            .stream = try address.connect(io),
        };
    }

    pub fn transport(self: *UnixClientConnection) agent_client.Transport {
        return .{
            .context = self,
            .exchangeFn = exchangeTransport,
            .closeFn = closeTransport,
        };
    }

    pub fn close(self: *UnixClientConnection) void {
        if (self.closed) return;
        self.stream.close(self.io);
        self.closed = true;
    }

    fn exchangeTransport(context: *anyopaque, allocator: std.mem.Allocator, frame: []const u8) ![]u8 {
        const self: *UnixClientConnection = @ptrCast(@alignCast(context));
        if (self.closed) return error.ConnectionClosed;
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = self.stream.reader(self.io, &read_buffer);
        var writer = self.stream.writer(self.io, &write_buffer);
        writeFrame(&writer.interface, frame) catch |err| {
            self.close();
            return err;
        };
        return readFrame(allocator, &reader.interface) catch |err| {
            self.close();
            return err;
        };
    }

    fn closeTransport(context: *anyopaque) void {
        const self: *UnixClientConnection = @ptrCast(@alignCast(context));
        self.close();
    }
};

pub const WindowsClientConnection = if (builtin.os.tag == .windows) struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    closed: bool = false,

    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        _: []const u8,
        profile: []const u8,
    ) !WindowsClientConnection {
        const windows = std.os.windows;
        if (!std.mem.eql(u8, profile, "default")) return error.InvalidProfile;
        var endpoint_buffer: [max_endpoint_name_bytes]u8 = undefined;
        const endpoint = try endpointName(.windows, profile, &endpoint_buffer);
        const endpoint_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, endpoint);
        defer allocator.free(endpoint_w);
        var security_attributes = windows.SECURITY_ATTRIBUTES{
            .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = null,
            .bInheritHandle = .FALSE,
        };
        const handle = CreateFileW(
            endpoint_w,
            generic_read | generic_write,
            0,
            &security_attributes,
            open_existing,
            file_attribute_normal,
            null,
        );
        if (handle == windows.INVALID_HANDLE_VALUE) return error.NamedPipeUnavailable;
        return .{
            .allocator = allocator,
            .io = io,
            .file = .{ .handle = handle, .flags = .{ .nonblocking = false } },
        };
    }

    pub fn transport(self: *WindowsClientConnection) agent_client.Transport {
        return .{
            .context = self,
            .exchangeFn = exchangeTransport,
            .closeFn = closeTransport,
        };
    }

    pub fn close(self: *WindowsClientConnection) void {
        if (self.closed) return;
        self.file.close(self.io);
        self.closed = true;
    }

    fn exchangeTransport(context: *anyopaque, allocator: std.mem.Allocator, frame: []const u8) ![]u8 {
        const self: *WindowsClientConnection = @ptrCast(@alignCast(context));
        if (self.closed) return error.ConnectionClosed;
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = self.file.readerStreaming(self.io, &read_buffer);
        var writer = self.file.writerStreaming(self.io, &write_buffer);
        writeFrame(&writer.interface, frame) catch |err| {
            self.close();
            return err;
        };
        return readFrame(allocator, &reader.interface) catch |err| {
            self.close();
            return err;
        };
    }

    fn closeTransport(context: *anyopaque) void {
        const self: *WindowsClientConnection = @ptrCast(@alignCast(context));
        self.close();
    }
} else struct {
    pub fn connect(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) !WindowsClientConnection {
        return error.UnsupportedPlatform;
    }

    pub fn close(_: *WindowsClientConnection) void {}
};

pub const UnixListener = struct {
    io: std.Io,
    runtime_dir: std.Io.Dir,
    lock_file: std.Io.File,
    server: std.Io.net.Server,
    socket_name: [max_endpoint_name_bytes]u8,
    socket_name_length: usize,

    pub fn open(
        io: std.Io,
        runtime_dir: std.Io.Dir,
        socket_root: []const u8,
        profile: []const u8,
    ) !UnixListener {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;

        try std.Io.Dir.cwd().setFilePermissions(
            io,
            socket_root,
            std.Io.File.Permissions.fromMode(0o700),
            .{},
        );

        var socket_name_buffer: [max_endpoint_name_bytes]u8 = undefined;
        const socket_name = try endpointName(.macos, profile, &socket_name_buffer);
        var lock_name_buffer: [max_endpoint_name_bytes]u8 = undefined;
        const lock_name = std.fmt.bufPrint(&lock_name_buffer, "keco-agent-{s}.lock", .{profile}) catch
            return error.NameTooLong;

        const lock_file = runtime_dir.createFile(io, lock_name, .{
            .read = true,
            .truncate = false,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.AgentAlreadyRunning,
            else => return err,
        };
        errdefer {
            lock_file.unlock(io);
            lock_file.close(io);
        }

        runtime_dir.deleteFile(io, socket_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        var absolute_socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const absolute_socket = std.fmt.bufPrint(
            &absolute_socket_buffer,
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, socket_root, "/"), socket_name },
        ) catch return error.NameTooLong;
        const address = try std.Io.net.UnixAddress.init(absolute_socket);
        var server = address.listen(io, .{}) catch |err| switch (err) {
            error.AddressInUse => return error.AgentAlreadyRunning,
            else => return err,
        };
        errdefer server.deinit(io);
        errdefer runtime_dir.deleteFile(io, socket_name) catch {};
        try runtime_dir.setFilePermissions(
            io,
            socket_name,
            std.Io.File.Permissions.fromMode(0o600),
            .{ .follow_symlinks = false },
        );

        var result: UnixListener = .{
            .io = io,
            .runtime_dir = runtime_dir,
            .lock_file = lock_file,
            .server = server,
            .socket_name = undefined,
            .socket_name_length = socket_name.len,
        };
        @memcpy(result.socket_name[0..socket_name.len], socket_name);
        return result;
    }

    pub fn accept(self: *UnixListener) !std.Io.net.Stream {
        return self.server.accept(self.io);
    }

    pub fn deinit(self: *UnixListener) void {
        if (comptime builtin.os.tag == .windows) return;
        self.server.deinit(self.io);
        self.runtime_dir.deleteFile(self.io, self.socket_name[0..self.socket_name_length]) catch {};
        self.lock_file.unlock(self.io);
        self.lock_file.close(self.io);
        self.* = undefined;
    }
};

pub const WindowsListener = if (builtin.os.tag == .windows) struct {
    handle: std.os.windows.HANDLE,

    pub fn open(allocator: std.mem.Allocator, profile: []const u8) !WindowsListener {
        const windows = std.os.windows;
        var name_buffer: [max_endpoint_name_bytes]u8 = undefined;
        const name = try endpointName(.windows, profile, &name_buffer);
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, name);
        defer allocator.free(name_w);

        const sddl_w = comptime std.unicode.utf8ToUtf16LeStringLiteral(windows_pipe_policy.security_descriptor);
        var descriptor: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl_w,
            security_descriptor_revision,
            &descriptor,
            null,
        ) == .FALSE) return error.SecurityDescriptorUnavailable;
        defer _ = LocalFree(descriptor);

        var security_attributes = windows.SECURITY_ATTRIBUTES{
            .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = descriptor,
            .bInheritHandle = .FALSE,
        };
        const handle = CreateNamedPipeW(
            name_w,
            pipe_access_duplex | file_flag_first_pipe_instance,
            pipe_type_byte | pipe_readmode_byte | pipe_wait | pipe_reject_remote_clients,
            1,
            protocol.max_frame_bytes + 4,
            protocol.max_frame_bytes + 4,
            0,
            &security_attributes,
        );
        if (handle == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
            .ACCESS_DENIED, .PIPE_BUSY => error.AgentAlreadyRunning,
            else => error.NamedPipeUnavailable,
        };
        return .{ .handle = handle };
    }

    pub fn accept(self: *WindowsListener) !std.Io.File {
        if (ConnectNamedPipe(self.handle, null) == .FALSE) switch (std.os.windows.GetLastError()) {
            .PIPE_CONNECTED => {},
            else => return error.NamedPipeUnavailable,
        };
        return .{ .handle = self.handle, .flags = .{ .nonblocking = false } };
    }

    pub fn disconnect(self: *WindowsListener) void {
        _ = FlushFileBuffers(self.handle);
        _ = DisconnectNamedPipe(self.handle);
    }

    pub fn deinit(self: *WindowsListener) void {
        std.os.windows.CloseHandle(self.handle);
        self.* = undefined;
    }
} else struct {
    pub fn open(_: std.mem.Allocator, _: []const u8) !WindowsListener {
        return error.UnsupportedPlatform;
    }

    pub fn deinit(_: *WindowsListener) void {}
};

const security_descriptor_revision: u32 = 1;
const generic_read: u32 = 0x8000_0000;
const generic_write: u32 = 0x4000_0000;
const open_existing: u32 = 3;
const file_attribute_normal: u32 = 0x0000_0080;
const pipe_access_duplex: u32 = 0x0000_0003;
const file_flag_first_pipe_instance: u32 = 0x0008_0000;
const pipe_type_byte: u32 = 0;
const pipe_readmode_byte: u32 = 0;
const pipe_wait: u32 = 0;
const pipe_reject_remote_clients: u32 = 0x0000_0008;

extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(
    string_security_descriptor: [*:0]const u16,
    string_sd_revision: u32,
    security_descriptor: *?*anyopaque,
    security_descriptor_size: ?*u32,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    desired_access: u32,
    share_mode: u32,
    security_attributes: ?*std.os.windows.SECURITY_ATTRIBUTES,
    creation_disposition: u32,
    flags_and_attributes: u32,
    template_file: ?std.os.windows.HANDLE,
) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn CreateNamedPipeW(
    name: [*:0]const u16,
    open_mode: u32,
    pipe_mode: u32,
    max_instances: u32,
    out_buffer_size: u32,
    in_buffer_size: u32,
    default_timeout_ms: u32,
    security_attributes: *std.os.windows.SECURITY_ATTRIBUTES,
) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn ConnectNamedPipe(
    pipe: std.os.windows.HANDLE,
    overlapped: ?*anyopaque,
) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn DisconnectNamedPipe(pipe: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn FlushFileBuffers(file: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;

fn validateProfile(profile: []const u8) !void {
    if (profile.len == 0 or profile.len > max_profile_bytes) return error.InvalidProfile;
    for (profile) |byte| {
        if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '_'))
            return error.InvalidProfile;
    }
}

fn containsSensitiveLabel(text: []const u8) bool {
    const labels = [_][]const u8{ "secret", "token", "api_key", "credential" };
    inline for (labels) |label| {
        if (containsIgnoreCase(text, label)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var offset: usize = 0;
    while (offset + needle.len <= haystack.len) : (offset += 1) {
        var matches = true;
        for (needle, 0..) |expected, index| {
            if (std.ascii.toLower(haystack[offset + index]) != std.ascii.toLower(expected)) {
                matches = false;
                break;
            }
        }
        if (matches) return true;
    }
    return false;
}
