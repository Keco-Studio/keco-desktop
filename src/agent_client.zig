const std = @import("std");
const protocol = @import("protocol");

pub const Transport = struct {
    context: *anyopaque,
    exchangeFn: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror![]u8,
    closeFn: *const fn (*anyopaque) void,

    pub fn exchange(self: Transport, allocator: std.mem.Allocator, frame: []const u8) ![]u8 {
        return self.exchangeFn(self.context, allocator, frame);
    }

    pub fn close(self: Transport) void {
        self.closeFn(self.context);
    }
};

pub const Reply = union(enum) {
    success: []u8,
    failure: []u8,

    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |body| allocator.free(body),
            .failure => |code| allocator.free(code),
        }
        self.* = undefined;
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    secret: [protocol.secret_length]u8,
    next_request_id: u64 = 1,
    transport: Transport,
    closing: std.atomic.Value(bool) = .init(false),
    deinitialized: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        secret: [protocol.secret_length]u8,
        transport: Transport,
    ) Client {
        return .{
            .allocator = allocator,
            .io = io,
            .secret = secret,
            .transport = transport,
        };
    }

    pub fn deinit(self: *Client) void {
        self.closing.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.deinitialized) return;
        std.crypto.secureZero(u8, &self.secret);
        self.deinitialized = true;
    }

    pub fn call(self: *Client, method: []const u8, body: []const u8) !Reply {
        if (self.closing.load(.acquire)) return error.AgentUnavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire) or self.deinitialized) return error.AgentUnavailable;
        const request_id = self.next_request_id;
        if (request_id == 0 or request_id == std.math.maxInt(u64)) return error.RequestIdExhausted;
        self.next_request_id = request_id + 1;

        const request_frame = protocol.encode(self.allocator, self.secret, request_id, method, body) catch |err| {
            self.transport.close();
            return err;
        };
        defer self.allocator.free(request_frame);
        const response_frame = try self.transport.exchange(self.allocator, request_frame);
        defer self.allocator.free(response_frame);

        var decoded = protocol.decode(self.allocator, self.secret, response_frame) catch |err| {
            self.transport.close();
            return err;
        };
        defer decoded.deinit();
        if (!std.mem.eql(u8, decoded.method, "response")) return self.rejectResponse();
        if (decoded.request_id != request_id) return self.rejectResponse();

        return self.parseReply(decoded.body, request_id) catch |err| {
            self.transport.close();
            return err;
        };
    }

    fn rejectResponse(self: *Client) error{InvalidResponse} {
        self.transport.close();
        return error.InvalidResponse;
    }

    fn parseReply(self: *Client, body: []const u8, request_id: u64) !Reply {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{
            .allocate = .alloc_always,
            .max_value_len = protocol.max_frame_bytes,
        }) catch return error.InvalidResponse;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidResponse;
        const object = parsed.value.object;
        if (object.count() != 3) return error.InvalidResponse;
        const id_value = object.get("requestId") orelse return error.InvalidResponse;
        if (id_value != .integer or id_value.integer < 0) return error.InvalidResponse;
        const response_id: u64 = @intCast(id_value.integer);
        if (response_id != request_id) return error.ResponseMismatch;
        const ok_value = object.get("ok") orelse return error.InvalidResponse;
        if (ok_value != .bool) return error.InvalidResponse;

        if (ok_value.bool) {
            if (!object.contains("body") or object.contains("error")) return error.InvalidResponse;
            const value = object.get("body").?;
            return .{ .success = try std.json.Stringify.valueAlloc(self.allocator, value, .{}) };
        }

        if (!object.contains("error") or object.contains("body")) return error.InvalidResponse;
        const error_value = object.get("error").?;
        if (error_value != .string or !isFailureCode(error_value.string)) return error.InvalidResponse;
        return .{ .failure = try self.allocator.dupe(u8, error_value.string) };
    }
};

fn isFailureCode(code: []const u8) bool {
    if (code.len == 0 or !std.unicode.utf8ValidateSlice(code)) return false;
    for (code) |byte| {
        if (!((byte >= 'a' and byte <= 'z') or byte == '_')) return false;
    }
    return true;
}
