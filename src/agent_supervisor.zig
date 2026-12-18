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

pub fn initAgentEnvironment(allocator: std.mem.Allocator) std.process.Environ.Map {
    return std.process.Environ.Map.init(allocator);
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
    test_data_path: ?[]u8 = null,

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

    pub fn initForTest(
        allocator: std.mem.Allocator,
        io: std.Io,
        test_data_path: []const u8,
    ) !NativeBackend {
        var self = try init(allocator, io);
        errdefer self.deinit();
        const runtime_path = try std.fs.path.join(allocator, &.{ test_data_path, "runtime" });
        errdefer allocator.free(runtime_path);
        const owned_test_data_path = try allocator.dupe(u8, test_data_path);
        errdefer allocator.free(owned_test_data_path);
        allocator.free(self.runtime_path);
        self.runtime_path = runtime_path;
        self.test_data_path = owned_test_data_path;
        return self;
    }

    pub fn deinit(self: *NativeBackend) void {
        if (!self.owns_runtime_path) return;
        self.stopOwnedSession();
        self.allocator.free(self.runtime_path);
        if (self.test_data_path) |path| self.allocator.free(path);
        self.test_data_path = null;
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
        var environment = initAgentEnvironment(self.allocator);
        defer environment.deinit();
        if (self.test_data_path) |path| try environment.put("KECO_AGENT_TEST_DATA_PATH", path);
        var child = try std.process.spawn(self.io, .{
            .argv = &.{agent_path},
            .environ_map = &environment,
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
        if (comptime builtin.os.tag != .windows) self.cleanupUnixEndpoint();
    }

    fn cleanupUnixEndpoint(self: *NativeBackend) void {
        var lock_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const lock_path = std.fmt.bufPrint(
            &lock_path_buffer,
            "{s}/keco-agent-default.lock",
            .{std.mem.trimEnd(u8, self.runtime_path, "/")},
        ) catch return;
        const lock_file = std.Io.Dir.cwd().createFile(self.io, lock_path, .{
            .read = true,
            .truncate = false,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch return;
        defer {
            lock_file.unlock(self.io);
            lock_file.close(self.io);
        }

        var endpoint_buffer: [ipc.max_endpoint_name_bytes]u8 = undefined;
        const endpoint = ipc.endpointName(.macos, "default", &endpoint_buffer) catch return;
        var endpoint_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const endpoint_path = std.fmt.bufPrint(
            &endpoint_path_buffer,
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, self.runtime_path, "/"), endpoint },
        ) catch return;
        std.Io.Dir.cwd().deleteFile(self.io, endpoint_path) catch {};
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
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    backend: Backend,
    state: State = .stopped,
    client: ?agent_client.Client = null,
    client_active: bool = false,
    consecutive_recovery_launches: u8 = 0,
    recovery_pending: bool = false,
    closing: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, backend: Backend) Supervisor {
        return .{
            .allocator = allocator,
            .io = io,
            .backend = backend,
        };
    }

    pub fn start(self: *Supervisor) !void {
        if (self.closing.load(.acquire)) return error.AgentUnavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire) or self.state != .stopped) return error.AgentUnavailable;
        try self.startSession();
    }

    pub fn call(self: *Supervisor, method: []const u8, body: []const u8) !agent_client.Reply {
        if (self.closing.load(.acquire)) return error.AgentUnavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire)) return error.AgentUnavailable;
        if (self.state != .ready or !self.client_active) {
            if (!self.recovery_pending or !self.attemptRecovery()) return error.AgentUnavailable;
        }

        const reply = self.client.?.call(method, body) catch {
            self.closeSession();
            self.recovery_pending = true;
            _ = self.attemptRecovery();
            return error.AgentUnavailable;
        };

        self.consecutive_recovery_launches = 0;
        self.recovery_pending = false;
        return reply;
    }

    pub fn deinit(self: *Supervisor) void {
        self.closing.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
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

            self.client = agent_client.Client.init(self.allocator, self.io, secret, transport);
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

    fn attemptRecovery(self: *Supervisor) bool {
        if (self.consecutive_recovery_launches >= max_recovery_launches) return false;
        self.consecutive_recovery_launches += 1;
        self.startSession() catch {
            self.recovery_pending = true;
            return false;
        };
        self.recovery_pending = false;
        return true;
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
