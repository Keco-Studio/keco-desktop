const std = @import("std");
const catalog = @import("catalog");

pub const ExchangeResponse = union(enum) {
    redirect: []const u8,
    body: struct {
        status: std.http.Status,
        bytes: []const u8,
    },
};

pub const Exchange = struct {
    context: *anyopaque,
    requestFn: *const fn (*anyopaque, catalog.OfficialUrl, usize) anyerror!ExchangeResponse,

    fn request(self: Exchange, url: catalog.OfficialUrl, max_bytes: usize) !ExchangeResponse {
        return self.requestFn(self.context, url, max_bytes);
    }
};

pub const HttpTransport = struct {
    allocator: std.mem.Allocator,
    exchange: Exchange,
    response: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, exchange: Exchange) HttpTransport {
        return .{ .allocator = allocator, .exchange = exchange };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.clearResponse();
        self.* = undefined;
    }

    pub fn interface(self: *HttpTransport) catalog.Transport {
        return .{ .context = self, .getFn = get };
    }

    fn get(context: *anyopaque, initial: catalog.OfficialUrl, max_bytes: usize) anyerror![]const u8 {
        const self: *HttpTransport = @ptrCast(@alignCast(context));
        self.clearResponse();
        var current = initial;
        var owned_redirect: ?[]u8 = null;
        defer if (owned_redirect) |bytes| self.allocator.free(bytes);
        var redirect_count: u8 = 0;

        while (true) {
            const response = try self.exchange.request(current, max_bytes);
            switch (response) {
                .redirect => |location| {
                    redirect_count = std.math.add(u8, redirect_count, 1) catch
                        return error.TooManyRedirects;
                    const next_location = try self.allocator.dupe(u8, location);
                    errdefer self.allocator.free(next_location);
                    const next = try current.followRedirect(next_location, redirect_count);
                    if (owned_redirect) |bytes| self.allocator.free(bytes);
                    owned_redirect = next_location;
                    current = next;
                },
                .body => |body| {
                    if (body.status.class() != .success) return error.HttpStatusRejected;
                    if (body.bytes.len > max_bytes) return error.ResponseTooLarge;
                    const owned = try self.allocator.dupe(u8, body.bytes);
                    self.response = owned;
                    return owned;
                },
            }
        }
    }

    fn clearResponse(self: *HttpTransport) void {
        if (self.response) |bytes| self.allocator.free(bytes);
        self.response = null;
    }
};

pub const StdHttpExchange = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    storage: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) StdHttpExchange {
        return .{
            .allocator = allocator,
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *StdHttpExchange) void {
        self.clearStorage();
        self.client.deinit();
        self.* = undefined;
    }

    pub fn interface(self: *StdHttpExchange) Exchange {
        return .{ .context = self, .requestFn = request };
    }

    fn request(
        context: *anyopaque,
        url: catalog.OfficialUrl,
        max_bytes: usize,
    ) anyerror!ExchangeResponse {
        const self: *StdHttpExchange = @ptrCast(@alignCast(context));
        self.clearStorage();
        const uri = try std.Uri.parse(url.slice());
        var request_value = try self.client.request(.GET, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer request_value.deinit();
        try request_value.sendBodiless();

        var response_head: [8192]u8 = undefined;
        var response = try request_value.receiveHead(&response_head);
        if (response.head.status.class() == .redirect) {
            const location = response.head.location orelse return error.MissingRedirectLocation;
            const owned = try self.allocator.dupe(u8, location);
            self.storage = owned;
            return .{ .redirect = owned };
        }
        if (response.head.content_encoding != .identity)
            return error.UnsupportedContentEncoding;
        if (response.head.content_length) |length| {
            if (length > max_bytes) return error.ResponseTooLarge;
        }

        const capacity = std.math.add(usize, max_bytes, 1) catch return error.ResponseTooLarge;
        const storage = try self.allocator.alloc(u8, capacity);
        errdefer self.allocator.free(storage);
        var writer = std.Io.Writer.fixed(storage);
        var transfer_buffer: [4096]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        _ = reader.streamRemaining(&writer) catch |err| switch (err) {
            error.WriteFailed => return error.ResponseTooLarge,
            error.ReadFailed => return response.bodyErr() orelse error.HttpReadFailed,
        };
        const body_len = writer.buffered().len;
        if (body_len > max_bytes) return error.ResponseTooLarge;
        self.storage = storage;
        return .{ .body = .{ .status = response.head.status, .bytes = storage[0..body_len] } };
    }

    fn clearStorage(self: *StdHttpExchange) void {
        if (self.storage) |bytes| self.allocator.free(bytes);
        self.storage = null;
    }
};
