const std = @import("std");
const builtin = @import("builtin");
const agent_client = @import("agent_client");
const agent_supervisor = @import("agent_supervisor");
const host = @import("host");
const ipc = @import("ipc");
const protocol = @import("protocol");

const profile = "default";
const socket_name = "keco-agent-default.sock";

const MemorySkillService = struct {
    recover_count: std.atomic.Value(usize) = .init(0),
    list_count: std.atomic.Value(usize) = .init(0),

    fn interface(self: *MemorySkillService) host.SkillService {
        return .{
            .context = self,
            .recoverFn = recover,
            .dispatchFn = dispatch,
        };
    }

    fn recover(context: *anyopaque) !void {
        const self: *MemorySkillService = @ptrCast(@alignCast(context));
        _ = self.recover_count.fetchAdd(1, .acq_rel);
    }

    fn dispatch(context: *anyopaque, method: host.Method, body: []const u8) ![]const u8 {
        const self: *MemorySkillService = @ptrCast(@alignCast(context));
        if (method != .skills_list or !std.mem.eql(u8, body, "{}"))
            return error.UnexpectedAcceptanceRequest;
        _ = self.list_count.fetchAdd(1, .acq_rel);
        return "{\"skills\":[]}";
    }
};

const SocketControl = struct {
    const invalid_handle = std.math.maxInt(usize);
    const SocketHandle = std.Io.net.Socket.Handle;

    listener_handle: std.atomic.Value(usize) = .init(invalid_handle),
    stream_handle: std.atomic.Value(usize) = .init(invalid_handle),

    fn init(listener: *const ipc.UnixListener) SocketControl {
        var control: SocketControl = .{};
        control.listener_handle.store(encodeHandle(listener.server.socket.handle), .release);
        return control;
    }

    fn setStream(self: *SocketControl, stream: *const std.Io.net.Stream) void {
        self.stream_handle.store(encodeHandle(stream.socket.handle), .release);
    }

    fn closeAll(self: *SocketControl, io: std.Io) void {
        closeSocket(io, self.listener_handle.swap(invalid_handle, .acq_rel));
        self.closeStream(io);
    }

    fn closeStream(self: *SocketControl, io: std.Io) void {
        const handle = self.stream_handle.swap(invalid_handle, .acq_rel);
        if (handle == invalid_handle) return;
        const stream = std.Io.net.Stream{ .socket = socketForHandle(handle) };
        stream.shutdown(io, .both) catch {};
        stream.close(io);
    }

    fn closeSocket(io: std.Io, handle: usize) void {
        if (handle == invalid_handle) return;
        const stream = std.Io.net.Stream{ .socket = socketForHandle(handle) };
        stream.shutdown(io, .both) catch {};
        stream.close(io);
    }

    fn encodeHandle(handle: SocketHandle) usize {
        return switch (@typeInfo(SocketHandle)) {
            .pointer => @intFromPtr(handle),
            .int => @intCast(handle),
            else => @compileError("unsupported socket handle type"),
        };
    }

    fn socketForHandle(handle: usize) std.Io.net.Socket {
        return .{
            .handle = switch (@typeInfo(SocketHandle)) {
                .pointer => @ptrFromInt(handle),
                .int => @intCast(handle),
                else => @compileError("unsupported socket handle type"),
            },
            .address = undefined,
        };
    }
};

const DirectClient = struct {
    allocator: std.mem.Allocator,
    connection: ipc.UnixClientConnection,
    inner: agent_client.Client,

    fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        runtime_path: []const u8,
        secret: [protocol.secret_length]u8,
    ) !*DirectClient {
        const self = try allocator.create(DirectClient);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.connection = try ipc.UnixClientConnection.connect(
            allocator,
            io,
            runtime_path,
            profile,
        );
        self.inner = agent_client.Client.init(allocator, io, secret, self.connection.transport());
        return self;
    }

    fn call(self: *DirectClient, method: []const u8, body: []const u8) !agent_client.Reply {
        return self.inner.call(method, body);
    }

    fn deinit(self: *DirectClient) void {
        self.inner.deinit();
        self.connection.close();
        self.allocator.destroy(self);
    }
};

const RealHostFixture = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    temporary: std.testing.TmpDir,
    runtime_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    runtime_path_length: usize = 0,
    service: MemorySkillService = .{},
    listener: ?ipc.UnixListener = null,
    agent: ?host.KecoAgent = null,
    socket_control: SocketControl = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    worker_error: ?anyerror = null,
    connection_result_mutex: std.Io.Mutex = .init,
    connection_error: ?anyerror = null,
    pending_supervisor_secret: ?[protocol.secret_length]u8 = null,
    supervisor_connection: ?*ipc.UnixClientConnection = null,

    fn init(allocator: std.mem.Allocator, io: std.Io) !RealHostFixture {
        var self = RealHostFixture{
            .allocator = allocator,
            .io = io,
            .temporary = std.testing.tmpDir(.{}),
        };
        errdefer self.temporary.cleanup();
        const runtime_path = try std.fmt.bufPrint(
            &self.runtime_path_buffer,
            ".zig-cache/tmp/{s}",
            .{self.temporary.sub_path},
        );
        self.runtime_path_length = runtime_path.len;
        return self;
    }

    fn runtimePath(self: *const RealHostFixture) []const u8 {
        return self.runtime_path_buffer[0..self.runtime_path_length];
    }

    fn supervisor(self: *RealHostFixture, secret: [protocol.secret_length]u8) agent_supervisor.Supervisor {
        self.pending_supervisor_secret = secret;
        return agent_supervisor.Supervisor.init(self.allocator, self.io, self.backend());
    }

    fn backend(self: *RealHostFixture) agent_supervisor.Backend {
        return .{
            .context = self,
            .randomFn = backendRandom,
            .launchFn = backendLaunch,
            .connectFn = backendConnect,
            .stopFn = backendStop,
            .waitFn = backendWait,
        };
    }

    fn client(
        self: *RealHostFixture,
        secret: [protocol.secret_length]u8,
    ) !*DirectClient {
        return DirectClient.create(self.allocator, self.io, self.runtimePath(), secret);
    }

    fn rotate(self: *RealHostFixture, secret: [protocol.secret_length]u8) !void {
        if (self.supervisor_connection) |connection| connection.close();
        try self.stopHost();
        try self.startHost(secret);
    }

    fn reconnectSupervisorTransport(self: *RealHostFixture) !void {
        const connection = self.supervisor_connection orelse return error.SupervisorNotConnected;
        connection.close();
        connection.* = try ipc.UnixClientConnection.connect(
            self.allocator,
            self.io,
            self.runtimePath(),
            profile,
        );
    }

    fn startHost(self: *RealHostFixture, secret: [protocol.secret_length]u8) !void {
        if (self.listener != null or self.agent != null or self.worker != null)
            return error.HostAlreadyStarted;

        self.listener = try ipc.UnixListener.open(
            self.io,
            self.temporary.dir,
            self.runtimePath(),
            profile,
        );
        errdefer {
            self.listener.?.deinit();
            self.listener = null;
        }

        self.agent = host.KecoAgent.init(self.allocator, secret, self.service.interface());
        errdefer {
            self.agent.?.deinit();
            self.agent = null;
        }
        try self.agent.?.start();

        self.socket_control = SocketControl.init(&self.listener.?);
        self.stopping.store(false, .release);
        self.worker_error = null;
        self.connection_result_mutex.lockUncancelable(self.io);
        self.connection_error = null;
        self.connection_result_mutex.unlock(self.io);
        self.worker = std.Thread.spawn(.{}, serve, .{self}) catch |err| {
            self.socket_control = .{};
            return err;
        };
    }

    fn serve(self: *RealHostFixture) void {
        self.serveLoop() catch |err| {
            if (!self.stopping.load(.acquire)) self.worker_error = err;
        };
    }

    fn serveLoop(self: *RealHostFixture) !void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.?.accept() catch |err| {
                if (self.stopping.load(.acquire)) return;
                return err;
            };
            self.socket_control.setStream(&stream);
            if (self.stopping.load(.acquire)) {
                self.socket_control.closeStream(self.io);
                return;
            }
            self.processConnection(stream) catch |err| {
                if (!self.stopping.load(.acquire)) {
                    self.connection_result_mutex.lockUncancelable(self.io);
                    self.connection_error = err;
                    self.connection_result_mutex.unlock(self.io);
                }
            };
            self.socket_control.closeStream(self.io);
        }
    }

    fn takeConnectionResult(self: *RealHostFixture) anyerror!void {
        self.connection_result_mutex.lockUncancelable(self.io);
        defer self.connection_result_mutex.unlock(self.io);
        const connection_error = self.connection_error;
        self.connection_error = null;
        if (connection_error) |err| return err;
    }

    fn processConnection(self: *RealHostFixture, stream: std.Io.net.Stream) !void {
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var writer = stream.writer(self.io, &write_buffer);
        while (!self.stopping.load(.acquire)) {
            const request = try ipc.readFrame(self.allocator, &reader.interface);
            defer self.allocator.free(request);
            const now_ns: i128 = @intCast(std.Io.Clock.awake.now(self.io).nanoseconds);
            const response = try self.agent.?.handle(request, now_ns);
            defer self.allocator.free(response);
            try ipc.writeFrame(&writer.interface, response);
        }
    }

    fn stopHost(self: *RealHostFixture) !void {
        if (self.worker) |thread| {
            self.stopping.store(true, .release);
            self.socket_control.closeAll(self.io);
            thread.join();
            self.worker = null;
            self.releaseClosedListener();
        } else if (self.listener) |*listener| {
            listener.deinit();
            self.listener = null;
        }
        if (self.agent) |*agent| {
            agent.deinit();
            self.agent = null;
        }
        self.socket_control = .{};
        if (self.worker_error) |err| {
            self.worker_error = null;
            return err;
        }
    }

    fn releaseClosedListener(self: *RealHostFixture) void {
        const listener = &(self.listener orelse return);
        listener.runtime_dir.deleteFile(
            self.io,
            listener.socket_name[0..listener.socket_name_length],
        ) catch {};
        listener.lock_file.unlock(self.io);
        listener.lock_file.close(self.io);
        self.listener = null;
    }

    fn backendRandom(context: *anyopaque, output: []u8) anyerror!void {
        const self: *RealHostFixture = @ptrCast(@alignCast(context));
        if (output.len != protocol.secret_length) return error.InvalidSecretLength;
        const secret = self.pending_supervisor_secret orelse return error.MissingSupervisorSecret;
        @memcpy(output, &secret);
        self.pending_supervisor_secret = null;
    }

    fn backendLaunch(context: *anyopaque, secret: [protocol.secret_length]u8) anyerror!void {
        const self: *RealHostFixture = @ptrCast(@alignCast(context));
        try self.startHost(secret);
    }

    fn backendConnect(context: *anyopaque) anyerror!agent_client.Transport {
        const self: *RealHostFixture = @ptrCast(@alignCast(context));
        if (self.supervisor_connection != null) return error.SupervisorAlreadyConnected;
        const connection = try self.allocator.create(ipc.UnixClientConnection);
        errdefer self.allocator.destroy(connection);
        connection.* = try ipc.UnixClientConnection.connect(
            self.allocator,
            self.io,
            self.runtimePath(),
            profile,
        );
        self.supervisor_connection = connection;
        return connection.transport();
    }

    fn backendStop(context: *anyopaque) void {
        const self: *RealHostFixture = @ptrCast(@alignCast(context));
        if (self.supervisor_connection) |connection| {
            connection.close();
            self.allocator.destroy(connection);
            self.supervisor_connection = null;
        }
        self.stopHost() catch |err| {
            self.worker_error = err;
        };
    }

    fn backendWait(_: *anyopaque, _: u64) anyerror!void {}

    fn deinit(self: *RealHostFixture) void {
        if (self.supervisor_connection) |connection| {
            connection.close();
            self.allocator.destroy(connection);
            self.supervisor_connection = null;
        }
        self.stopHost() catch {};
        self.temporary.cleanup();
    }
};

fn expectCallFailure(client: *agent_client.Client) !void {
    if (client.call("skills.list", "{}")) |reply_value| {
        var reply = reply_value;
        defer reply.deinit(std.testing.allocator);
        return error.StaleSessionAuthenticated;
    } else |_| {}
}

fn expectListSuccess(reply: *agent_client.Reply) !void {
    switch (reply.*) {
        .success => |body| try std.testing.expectEqualStrings("{\"skills\":[]}", body),
        .failure => return error.UnexpectedAgentFailure,
    }
}

test "desktop client completes a real authenticated Host request and rotates sessions" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const first_secret = [_]u8{0x71} ** protocol.secret_length;
    const second_secret = [_]u8{0x72} ** protocol.secret_length;
    var fixture = try RealHostFixture.init(std.testing.allocator, std.testing.io);
    defer fixture.deinit();

    var supervisor = fixture.supervisor(first_secret);
    defer supervisor.deinit();
    try supervisor.start();

    const directory_stat = try fixture.temporary.dir.stat(std.testing.io);
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o700),
        directory_stat.permissions.toMode() & 0o777,
    );
    const socket_stat = try fixture.temporary.dir.statFile(std.testing.io, socket_name, .{});
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o600),
        socket_stat.permissions.toMode() & 0o777,
    );

    {
        var reply = try supervisor.call("skills.list", "{}");
        defer reply.deinit(std.testing.allocator);
        try expectListSuccess(&reply);
    }

    try fixture.rotate(second_secret);
    try fixture.reconnectSupervisorTransport();
    try expectCallFailure(&supervisor.client.?);
    try std.testing.expectError(
        error.InvalidAuthentication,
        fixture.takeConnectionResult(),
    );

    {
        const second = try fixture.client(second_secret);
        defer second.deinit();
        var second_reply = try second.call("skills.list", "{}");
        defer second_reply.deinit(std.testing.allocator);
        try expectListSuccess(&second_reply);
    }

    supervisor.deinit();
    if (fixture.worker_error) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), fixture.service.recover_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), fixture.service.list_count.load(.acquire));
    try std.testing.expectError(
        error.FileNotFound,
        fixture.temporary.dir.statFile(std.testing.io, socket_name, .{}),
    );
}
