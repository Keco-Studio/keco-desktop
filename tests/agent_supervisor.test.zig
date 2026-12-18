const std = @import("std");
const builtin = @import("builtin");
const agent_client = @import("agent_client");
const agent_supervisor = @import("agent_supervisor");
const protocol = @import("protocol");

const FakeBackend = struct {
    const max_sessions = 16;

    random_calls: usize = 0,
    launch_count: usize = 0,
    connect_calls: usize = 0,
    connect_failures: usize = 0,
    wait_calls: usize = 0,
    last_wait_ns: u64 = 0,
    stop_calls: usize = 0,
    close_calls: usize = 0,
    request_count: usize = 0,
    fail_random: bool = false,
    fail_launch: bool = false,
    fail_wait: bool = false,
    fail_next_exchange: bool = false,
    block_exchange: bool = false,
    exchange_entered: std.atomic.Value(bool) = .init(false),
    release_exchange: std.atomic.Value(bool) = .init(false),
    send_invalid_response: bool = false,
    observe_random_zeroing: bool = false,
    observed_random_ptr: ?[*]u8 = null,
    observed_random_len: usize = 0,
    zeroed_secret_observations: usize = 0,
    last_secret: [protocol.secret_length]u8 = [_]u8{0} ** protocol.secret_length,
    secrets: [max_sessions][protocol.secret_length]u8 = undefined,

    fn init() FakeBackend {
        return .{};
    }

    fn interface(self: *FakeBackend) agent_supervisor.Backend {
        return .{
            .context = self,
            .randomFn = random,
            .launchFn = launch,
            .connectFn = connect,
            .stopFn = stop,
            .waitFn = wait,
        };
    }

    fn random(context: *anyopaque, output: []u8) anyerror!void {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.random_calls += 1;
        const fill: u8 = @intCast(self.random_calls);
        @memset(output, fill);
        if (self.observe_random_zeroing) {
            self.observed_random_ptr = output.ptr;
            self.observed_random_len = output.len;
        }
        if (self.fail_random) return error.RandomUnavailable;
    }

    fn launch(context: *anyopaque, secret: [protocol.secret_length]u8) anyerror!void {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        if (self.launch_count == self.secrets.len) return error.TooManyLaunches;
        self.last_secret = secret;
        self.secrets[self.launch_count] = secret;
        self.launch_count += 1;
        if (self.fail_launch) return error.LaunchFailed;
    }

    fn connect(context: *anyopaque) anyerror!agent_client.Transport {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.connect_calls += 1;
        if (self.connect_failures > 0) {
            self.connect_failures -= 1;
            return error.NotReady;
        }
        return .{
            .context = self,
            .exchangeFn = exchange,
            .closeFn = close,
        };
    }

    fn stop(context: *anyopaque) void {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.stop_calls += 1;
        if (self.observed_random_ptr) |ptr| {
            const observed = ptr[0..self.observed_random_len];
            if (std.mem.allEqual(u8, observed, 0)) self.zeroed_secret_observations += 1;
        }
    }

    fn wait(context: *anyopaque, delay_ns: u64) anyerror!void {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.wait_calls += 1;
        self.last_wait_ns = delay_ns;
        if (self.fail_wait) return error.WaitFailed;
    }

    fn exchange(context: *anyopaque, allocator: std.mem.Allocator, frame: []const u8) anyerror![]u8 {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.request_count += 1;
        if (self.block_exchange) {
            self.exchange_entered.store(true, .release);
            while (!self.release_exchange.load(.acquire)) std.Thread.yield() catch {};
        }
        if (self.fail_next_exchange) {
            self.fail_next_exchange = false;
            return error.TransportFailure;
        }

        var request = try protocol.decode(allocator, self.last_secret, frame);
        defer request.deinit();
        if (self.send_invalid_response) return allocator.dupe(u8, "invalid");
        const response_body = try std.fmt.allocPrint(
            allocator,
            "{{\"requestId\":{d},\"ok\":true,\"body\":{{}}}}",
            .{request.request_id},
        );
        defer allocator.free(response_body);
        return protocol.encode(allocator, self.last_secret, request.request_id, "response", response_body);
    }

    fn close(context: *anyopaque) void {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        self.close_calls += 1;
    }
};

const SupervisorCallWorker = struct {
    supervisor: *agent_supervisor.Supervisor,
    call_error: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SupervisorCallWorker) void {
        defer self.done.store(true, .release);
        if (self.supervisor.call("skills.list", "{}")) |reply_value| {
            var reply = reply_value;
            reply.deinit(std.testing.allocator);
        } else |err| {
            self.call_error = err;
        }
    }
};

const SupervisorDeinitWorker = struct {
    supervisor: *agent_supervisor.Supervisor,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SupervisorDeinitWorker) void {
        self.supervisor.deinit();
        self.done.store(true, .release);
    }
};

test "agent path is always the fixed sibling executable" {
    var output: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const unix = try agent_supervisor.siblingAgentPath(
        .macos,
        "/Applications/Keco Studio.app/Contents/MacOS",
        &output,
    );
    try std.testing.expectEqualStrings(
        "/Applications/Keco Studio.app/Contents/MacOS/KecoAgent",
        unix,
    );
    const windows = try agent_supervisor.siblingAgentPath(
        .windows,
        "C:\\Program Files\\Keco",
        &output,
    );
    try std.testing.expectEqualStrings("C:\\Program Files\\Keco\\KecoAgent.exe", windows);
}

test "native Agent launches with an empty environment" {
    var environment = agent_supervisor.initAgentEnvironment(std.testing.allocator);
    defer environment.deinit();

    try std.testing.expectEqual(@as(usize, 0), environment.keys().len);
    try std.testing.expect(environment.get("OPENAI_API_KEY") == null);
    try std.testing.expect(environment.get("ANTHROPIC_API_KEY") == null);
    try std.testing.expect(environment.get("KECO_AGENT_SECRET") == null);
}

test "start sends a fresh 32-byte secret and waits for readiness" {
    var fake = FakeBackend.init();
    fake.connect_failures = 2;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();

    try supervisor.start();

    try std.testing.expectEqual(@as(usize, protocol.secret_length), fake.last_secret.len);
    try std.testing.expectEqual(@as(usize, 1), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 3), fake.connect_calls);
    try std.testing.expectEqual(@as(usize, 2), fake.wait_calls);
    try std.testing.expectEqual(agent_supervisor.Supervisor.readiness_delay_ns, fake.last_wait_ns);
}

test "readiness timeout stops the launch and zeroes pending secret material" {
    var fake = FakeBackend.init();
    fake.connect_failures = agent_supervisor.Supervisor.readiness_attempts;
    fake.observe_random_zeroing = true;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();

    try std.testing.expectError(error.AgentStartTimeout, supervisor.start());

    try std.testing.expectEqual(@as(usize, 1), fake.launch_count);
    try std.testing.expectEqual(@as(usize, agent_supervisor.Supervisor.readiness_attempts), fake.connect_calls);
    try std.testing.expectEqual(@as(usize, agent_supervisor.Supervisor.readiness_attempts - 1), fake.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.zeroed_secret_observations);
}

test "launch failure stops the backend and reports start failure" {
    var fake = FakeBackend.init();
    fake.fail_launch = true;
    fake.observe_random_zeroing = true;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();

    try std.testing.expectError(error.AgentStartFailed, supervisor.start());

    try std.testing.expectEqual(@as(usize, 0), fake.connect_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.zeroed_secret_observations);
}

test "random failure stops the backend and zeroes partial secret material" {
    var fake = FakeBackend.init();
    fake.fail_random = true;
    fake.observe_random_zeroing = true;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();

    try std.testing.expectError(error.AgentStartFailed, supervisor.start());

    try std.testing.expectEqual(@as(usize, 0), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.zeroed_secret_observations);
}

test "transport failure recovers without replaying the request" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();

    fake.fail_next_exchange = true;
    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.uninstall", "{\"skillId\":\"keco-create-map\"}"));

    try std.testing.expectEqual(@as(usize, 1), fake.request_count);
    try std.testing.expectEqual(@as(usize, 2), fake.launch_count);
    try std.testing.expect(!std.mem.eql(u8, &fake.secrets[0], &fake.secrets[1]));
}

test "failed recovery launches remain demand driven until the budget is exhausted" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();

    fake.fail_launch = true;
    fake.fail_next_exchange = true;
    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 2), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);

    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 3), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);

    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 4), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);

    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 4), fake.launch_count);
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);
}

test "protocol failure recovers without replaying the request" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();

    fake.send_invalid_response = true;
    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));

    try std.testing.expectEqual(@as(usize, 1), fake.request_count);
    try std.testing.expectEqual(@as(usize, 2), fake.launch_count);
}

test "only three consecutive recovery launches are allowed" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();

    var failure_index: usize = 0;
    while (failure_index < agent_supervisor.Supervisor.max_recovery_launches + 1) : (failure_index += 1) {
        fake.fail_next_exchange = true;
        try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    }
    try std.testing.expectEqual(@as(usize, 1 + agent_supervisor.Supervisor.max_recovery_launches), fake.launch_count);
    try std.testing.expectEqual(@as(usize, agent_supervisor.Supervisor.max_recovery_launches + 1), fake.request_count);

    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    try std.testing.expectEqual(@as(usize, 1 + agent_supervisor.Supervisor.max_recovery_launches), fake.launch_count);
    try std.testing.expectEqual(@as(usize, agent_supervisor.Supervisor.max_recovery_launches + 1), fake.request_count);
}

test "a successful authenticated call resets the recovery launch budget" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();

    var first_failures: usize = 0;
    while (first_failures < agent_supervisor.Supervisor.max_recovery_launches) : (first_failures += 1) {
        fake.fail_next_exchange = true;
        try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    }

    var reply = try supervisor.call("skills.list", "{}");
    defer reply.deinit(std.testing.allocator);

    var second_failures: usize = 0;
    while (second_failures < agent_supervisor.Supervisor.max_recovery_launches + 1) : (second_failures += 1) {
        fake.fail_next_exchange = true;
        try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.list", "{}"));
    }

    try std.testing.expectEqual(@as(usize, 1 + 2 * agent_supervisor.Supervisor.max_recovery_launches), fake.launch_count);
}

test "wait failure cleans up and reports start failure" {
    var fake = FakeBackend.init();
    fake.connect_failures = 1;
    fake.fail_wait = true;
    fake.observe_random_zeroing = true;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    defer supervisor.deinit();

    try std.testing.expectError(error.AgentStartFailed, supervisor.start());

    try std.testing.expectEqual(@as(usize, 1), fake.connect_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.zeroed_secret_observations);
}

test "deinit zeroes the active secret and is idempotent" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, std.testing.io, fake.interface());
    try supervisor.start();
    const active_secret = &supervisor.client.?.secret;
    const zero_secret = [_]u8{0} ** protocol.secret_length;
    try std.testing.expect(!std.mem.eql(u8, &zero_secret, active_secret));

    supervisor.deinit();
    try std.testing.expectEqualSlices(u8, &zero_secret, active_secret);
    try std.testing.expectEqual(@as(usize, 1), fake.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);

    supervisor.deinit();
    try std.testing.expectEqualSlices(u8, &zero_secret, active_secret);
    try std.testing.expectEqual(@as(usize, 1), fake.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.stop_calls);
}

test "shutdown waits for an active request and rejects later calls" {
    var fake = FakeBackend.init();
    fake.block_exchange = true;
    var supervisor = agent_supervisor.Supervisor.init(
        std.testing.allocator,
        std.testing.io,
        fake.interface(),
    );
    try supervisor.start();

    var call_worker = SupervisorCallWorker{ .supervisor = &supervisor };
    var later_call_worker = SupervisorCallWorker{ .supervisor = &supervisor };
    var deinit_worker = SupervisorDeinitWorker{ .supervisor = &supervisor };
    const call_thread = try std.Thread.spawn(.{}, SupervisorCallWorker.run, .{&call_worker});
    while (!fake.exchange_entered.load(.acquire)) std.Thread.yield() catch {};
    const deinit_thread = try std.Thread.spawn(.{}, SupervisorDeinitWorker.run, .{&deinit_worker});
    while (!supervisor.closing.load(.acquire)) std.Thread.yield() catch {};
    const later_call_thread = try std.Thread.spawn(.{}, SupervisorCallWorker.run, .{&later_call_worker});
    var joined = false;
    defer if (!joined) {
        fake.release_exchange.store(true, .release);
        call_thread.join();
        later_call_thread.join();
        deinit_thread.join();
    };

    var wait_attempt: usize = 0;
    while (!later_call_worker.done.load(.acquire) and wait_attempt < 50) : (wait_attempt += 1) {
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(later_call_worker.done.load(.acquire));
    try std.testing.expectEqual(error.AgentUnavailable, later_call_worker.call_error.?);
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);
    try std.testing.expect(!deinit_worker.done.load(.acquire));

    fake.release_exchange.store(true, .release);
    call_thread.join();
    later_call_thread.join();
    deinit_thread.join();
    joined = true;
    if (call_worker.call_error) |err| return err;
    try std.testing.expect(deinit_worker.done.load(.acquire));
}

test "native backend deinit releases its runtime path only once" {
    var backend = agent_supervisor.NativeBackend{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .runtime_path = try std.testing.allocator.dupe(u8, "runtime"),
    };

    backend.deinit();
    backend.deinit();
}

test "native backend never removes an endpoint owned by another process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const lock_file = try temporary.dir.createFile(
        std.testing.io,
        "keco-agent-default.lock",
        .{ .read = true, .lock = .exclusive, .lock_nonblocking = true },
    );
    defer {
        lock_file.unlock(std.testing.io);
        lock_file.close(std.testing.io);
    }
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "keco-agent-default.sock",
        .data = "owned",
    });
    var runtime_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const runtime_path = try std.fmt.bufPrint(
        &runtime_path_buffer,
        ".zig-cache/tmp/{s}",
        .{temporary.sub_path},
    );
    var backend = agent_supervisor.NativeBackend{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .runtime_path = try std.testing.allocator.dupe(u8, runtime_path),
    };

    backend.deinit();

    const endpoint = try temporary.dir.openFile(std.testing.io, "keco-agent-default.sock", .{});
    endpoint.close(std.testing.io);
}

test "native backend requires an executable regular file outside Windows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_file = try tmp.dir.createFile(std.testing.io, "KecoAgent", .{});
    defer agent_file.close(std.testing.io);

    try agent_file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o600));
    try std.testing.expectError(
        error.AgentExecutableNotExecutable,
        agent_supervisor.validateAgentExecutable(std.testing.io, agent_file),
    );

    try agent_file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o700));
    try agent_supervisor.validateAgentExecutable(std.testing.io, agent_file);
}

test "writing the launch secret clears writer scratch after success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const secret = [_]u8{0x5a} ** protocol.secret_length;
    var scratch = [_]u8{0xa5} ** protocol.secret_length;

    const secret_file = try tmp.dir.createFile(std.testing.io, "secret", .{});
    defer secret_file.close(std.testing.io);
    try agent_supervisor.writeSecretToFile(std.testing.io, secret_file, &secret, &scratch);

    try std.testing.expect(std.mem.allEqual(u8, &scratch, 0));
    const written = try tmp.dir.readFileAlloc(
        std.testing.io,
        "secret",
        std.testing.allocator,
        .limited(protocol.secret_length + 1),
    );
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualSlices(u8, &secret, written);
}

test "writing the launch secret clears writer scratch after failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "read-only", .data = "" });
    const read_only_file = try tmp.dir.openFile(std.testing.io, "read-only", .{});
    defer read_only_file.close(std.testing.io);
    const secret = [_]u8{0x5a} ** protocol.secret_length;
    var scratch = [_]u8{0xa5} ** protocol.secret_length;

    if (agent_supervisor.writeSecretToFile(
        std.testing.io,
        read_only_file,
        &secret,
        &scratch,
    )) |_| {
        return error.ExpectedWriteFailure;
    } else |_| {}

    try std.testing.expect(std.mem.allEqual(u8, &scratch, 0));
}
