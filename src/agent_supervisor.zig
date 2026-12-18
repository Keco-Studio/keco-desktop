const std = @import("std");
const agent_client = @import("agent_client");
const protocol = @import("protocol");

pub const Backend = struct {
    context: *anyopaque,
    randomFn: *const fn (*anyopaque, []u8) anyerror!void,
    launchFn: *const fn (*anyopaque, [protocol.secret_length]u8) anyerror!void,
    connectFn: *const fn (*anyopaque) anyerror!agent_client.Transport,
    stopFn: *const fn (*anyopaque) void,
    waitFn: *const fn (*anyopaque, u64) anyerror!void,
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
