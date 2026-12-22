const std = @import("std");
const catalog = @import("catalog");
const http_transport = @import("http_transport");

const FakeExchange = struct {
    responses: []const http_transport.ExchangeResponse,
    calls: usize = 0,

    fn interface(self: *FakeExchange) http_transport.Exchange {
        return .{ .context = self, .requestFn = request };
    }

    fn request(
        context: *anyopaque,
        _: catalog.OfficialUrl,
        _: usize,
    ) anyerror!http_transport.ExchangeResponse {
        const self: *FakeExchange = @ptrCast(@alignCast(context));
        if (self.calls >= self.responses.len) return error.UnexpectedRequest;
        const response = self.responses[self.calls];
        self.calls += 1;
        return response;
    }
};

test "HTTP transport manually follows only approved release redirects" {
    const responses = [_]http_transport.ExchangeResponse{
        .{ .redirect = "https://release-assets.githubusercontent.com/github-production-release-asset/file" },
        .{ .body = .{ .status = .ok, .bytes = "verified bytes" } },
    };
    var exchange = FakeExchange{ .responses = &responses };
    var subject = http_transport.HttpTransport.init(std.testing.allocator, exchange.interface());
    defer subject.deinit();
    const initial = try catalog.OfficialUrl.fromCatalog(
        "https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
    );
    const body = try subject.interface().get(initial, 64);
    try std.testing.expectEqualStrings("verified bytes", body);
    try std.testing.expectEqual(@as(usize, 2), exchange.calls);
}

test "HTTP transport rejects an unapproved redirect before the next request" {
    const responses = [_]http_transport.ExchangeResponse{
        .{ .redirect = "https://evil.example/file" },
    };
    var exchange = FakeExchange{ .responses = &responses };
    var subject = http_transport.HttpTransport.init(std.testing.allocator, exchange.interface());
    defer subject.deinit();
    const initial = try catalog.OfficialUrl.fromCatalog(
        "https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
    );
    try std.testing.expectError(
        error.InvalidOfficialUrl,
        subject.interface().get(initial, 64),
    );
    try std.testing.expectEqual(@as(usize, 1), exchange.calls);
}

test "HTTP transport enforces its response limit and success status" {
    const oversized = [_]http_transport.ExchangeResponse{
        .{ .body = .{ .status = .ok, .bytes = "12345" } },
    };
    var oversized_exchange = FakeExchange{ .responses = &oversized };
    var oversized_subject = http_transport.HttpTransport.init(
        std.testing.allocator,
        oversized_exchange.interface(),
    );
    defer oversized_subject.deinit();
    const initial = try catalog.OfficialUrl.fromCatalog(
        "https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
    );
    try std.testing.expectError(
        error.ResponseTooLarge,
        oversized_subject.interface().get(initial, 4),
    );

    const missing = [_]http_transport.ExchangeResponse{
        .{ .body = .{ .status = .not_found, .bytes = "missing" } },
    };
    var missing_exchange = FakeExchange{ .responses = &missing };
    var missing_subject = http_transport.HttpTransport.init(
        std.testing.allocator,
        missing_exchange.interface(),
    );
    defer missing_subject.deinit();
    try std.testing.expectError(
        error.HttpStatusRejected,
        missing_subject.interface().get(initial, 64),
    );
}
