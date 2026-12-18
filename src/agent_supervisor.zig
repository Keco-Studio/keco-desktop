const std = @import("std");
const builtin = @import("builtin");
const agent_client = @import("agent_client");
const data_path = @import("data_path");
const ipc = @import("ipc");
const protocol = @import("protocol");

pub fn siblingAgentPath(
    platform: std.Target.Os.Tag,
    executable_dir: []const u8,
    output: []u8,
) ![]const u8 {
    return switch (platform) {
        .windows => std.fmt.bufPrint(output, "{s}\\KecoAgent.exe", .{executable_dir}),
        else => std.fmt.bufPrint(output, "{s}/KecoAgent", .{executable_dir}),
    } catch error.NameTooLong;
}

pub fn validateAgentExecutable(io: std.Io, agent_file: std.Io.File) !void {
    const stat = try agent_file.stat(io);
    if (stat.kind != .file) return error.AgentExecutableNotRegularFile;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o111 == 0) return error.AgentExecutableNotExecutable;
    }
}

pub fn writeSecretToFile(
    io: std.Io,
    file: std.Io.File,
    secret: *const [protocol.secret_length]u8,
    scratch: *[protocol.secret_length]u8,
) !void {
    defer std.crypto.secureZero(u8, scratch);
    var writer = file.writerStreaming(io, scratch);
    try writer.interface.writeAll(secret);
    try writer.interface.flush();
}

pub const Backend = struct {
    context: *anyopaque,
    randomFn: *const fn (*anyopaque, []u8) anyerror!void,
    launchFn: *const fn (*anyopaque, [protocol.secret_length]u8) anyerror!void,
    connectFn: *const fn (*anyopaque) anyerror!agent_client.Transport,
    stopFn: *const fn (*anyopaque) void,
    waitFn: *const fn (*anyopaque, u64) anyerror!void,
};

pub const NativeBackend = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: ?std.process.Child = null,
    connection: ?ipc.ClientConnection = null,
    runtime_path: []u8,
    owns_runtime_path: bool = true,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !NativeBackend {
        var executable_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const executable_dir_len = try std.process.executableDirPath(io, &executable_dir_buffer);
        var agent_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const agent_path = try siblingAgentPath(
            builtin.os.tag,
            executable_dir_buffer[0..executable_dir_len],
            &agent_path_buffer,
        );
        const agent_file = try std.Io.Dir.cwd().openFile(io, agent_path, .{});
        defer agent_file.close(io);
        try validateAgentExecutable(io, agent_file);

        const agent_data_path = try data_path.resolve(allocator);
        defer allocator.free(agent_data_path);
        const runtime_path = try std.fs.path.join(allocator, &.{ agent_data_path, "runtime" });
        errdefer allocator.free(runtime_path);
        return .{
            .allocator = allocator,
            .io = io,
            .runtime_path = runtime_path,
        };
    }

    pub fn interface(self: *NativeBackend) Backend {
        return .{
            .context = self,
            .randomFn = random,
            .launchFn = launch,
            .connectFn = connect,
            .stopFn = stop,
            .waitFn = wait,
        };
    }

    pub fn deinit(self: *NativeBackend) void {
        self.stopOwnedSession();
        if (!self.owns_runtime_path) return;
        self.allocator.free(self.runtime_path);
        self.owns_runtime_path = false;
    }

    fn random(context: *anyopaque, output: []u8) anyerror!void {
        const self: *NativeBackend = @ptrCast(@alignCast(context));
        try std.Io.randomSecure(self.io, output);
    }

    fn launch(context: *anyopaque, secret: [protocol.secret_length]u8) anyerror!void {
        const self: *NativeBackend = @ptrCast(@alignCast(context));
        if (self.child != null) return error.AgentAlreadyRunning;

        var executable_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const executable_dir_len = try std.process.executableDirPath(self.io, &executable_dir_buffer);
        var agent_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const agent_path = try siblingAgentPath(
            builtin.os.tag,
            executable_dir_buffer[0..executable_dir_len],
            &agent_path_buffer,
        );
        var child = try std.process.spawn(self.io, .{
            .argv = &.{agent_path},
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = if (builtin.mode == .Debug) .inherit else .ignore,
            .create_no_window = builtin.os.tag == .windows,
        });
        errdefer child.kill(self.io);

        {
            const secret_pipe = child.stdin orelse return error.SecretChannelUnavailable;
            child.stdin = null;
            defer secret_pipe.close(self.io);
            var write_buffer: [protocol.secret_length]u8 = undefined;
            try writeSecretToFile(self.io, secret_pipe, &secret, &write_buffer);
        }
        self.child = child;
    }

    fn connect(context: *anyopaque) anyerror!agent_client.Transport {
        const self: *NativeBackend = @ptrCast(@alignCast(context));
        if (self.connection != null) return error.AgentConnectionAlreadyOpen;
        self.connection = try ipc.ClientConnection.connect(
            self.allocator,
            self.io,
            self.runtime_path,
            "default",
        );
        return self.connection.?.transport();
    }

    fn stop(context: *anyopaque) void {
        const self: *NativeBackend = @ptrCast(@alignCast(context));
        self.stopOwnedSession();
    }

    fn wait(context: *anyopaque, delay_ns: u64) anyerror!void {
        const self: *NativeBackend = @ptrCast(@alignCast(context));
        try std.Io.sleep(self.io, std.Io.Duration.fromNanoseconds(delay_ns), .awake);
    }

    fn stopOwnedSession(self: *NativeBackend) void {
        if (self.connection) |*connection| connection.close();
        self.connection = null;
        if (self.child) |*child| child.kill(self.io);
        self.child = null;
    }
};

const State = enum {
    stopped,
    starting,
    ready,
    closed,
};

pub const Supervisor = struct {
    pub const max_recovery_launches: u8 = 3;
    pub const readiness_attempts: u8 = 20;
    pub const readiness_delay_ns: u64 = 25 * std.time.ns_per_ms;

    allocator: std.mem.Allocator,
    backend: Backend,
    state: State = .stopped,
    client: ?agent_client.Client = null,
    client_active: bool = false,
    consecutive_recovery_launches: u8 = 0,

    pub fn init(allocator: std.mem.Allocator, backend: Backend) Supervisor {
        return .{
            .allocator = allocator,
            .backend = backend,
        };
    }

    pub fn start(self: *Supervisor) !void {
        if (self.state != .stopped) return error.AgentUnavailable;
        try self.startSession();
    }

    pub fn call(self: *Supervisor, method: []const u8, body: []const u8) !agent_client.Reply {
        if (self.state != .ready or !self.client_active) return error.AgentUnavailable;

        const reply = self.client.?.call(method, body) catch {
            self.closeSession();
            self.consecutive_recovery_launches += 1;
            if (self.consecutive_recovery_launches <= max_recovery_launches) {
                self.startSession() catch return error.AgentUnavailable;
            }
            return error.AgentUnavailable;
        };

        self.consecutive_recovery_launches = 0;
        return reply;
    }

    pub fn deinit(self: *Supervisor) void {
        if (self.state == .closed) return;
        if (self.client_active) self.closeSession();
        if (self.state == .starting) self.backend.stopFn(self.backend.context);
        self.state = .closed;
    }

    fn startSession(self: *Supervisor) !void {
        self.state = .starting;
        var secret = [_]u8{0} ** protocol.secret_length;

        self.backend.randomFn(self.backend.context, &secret) catch {
            self.cleanupFailedStart(&secret);
            return error.AgentStartFailed;
        };
        self.backend.launchFn(self.backend.context, secret) catch {
            self.cleanupFailedStart(&secret);
            return error.AgentStartFailed;
        };

        var attempt: u8 = 0;
        while (attempt < readiness_attempts) : (attempt += 1) {
            const transport = self.backend.connectFn(self.backend.context) catch {
                if (attempt + 1 == readiness_attempts) {
                    self.cleanupFailedStart(&secret);
                    return error.AgentStartTimeout;
                }
                self.backend.waitFn(self.backend.context, readiness_delay_ns) catch {
                    self.cleanupFailedStart(&secret);
                    return error.AgentStartFailed;
                };
                continue;
            };

            self.client = agent_client.Client.init(self.allocator, secret, transport);
            self.client_active = true;
            self.state = .ready;
            std.crypto.secureZero(u8, &secret);
            return;
        }
        unreachable;
    }

    fn cleanupFailedStart(self: *Supervisor, secret: *[protocol.secret_length]u8) void {
        std.crypto.secureZero(u8, secret);
        self.backend.stopFn(self.backend.context);
        self.state = .stopped;
    }

    fn closeSession(self: *Supervisor) void {
        if (!self.client_active) return;
        self.client.?.transport.close();
        self.client.?.deinit();
        self.client_active = false;
        self.backend.stopFn(self.backend.context);
        self.state = .stopped;
    }
};
