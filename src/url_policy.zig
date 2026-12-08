const std = @import("std");

pub const max_url_bytes: usize = 8 * 1024;

pub const Purpose = enum {
    payment,
    support,
    content,
};

pub const Decision = union(enum) {
    allow,
    confirm: struct {
        hostname: []const u8,
    },
};

const HttpsUrl = struct {
    hostname: []const u8,
};

pub fn classify(url: []const u8, purpose: Purpose) !Decision {
    if (url.len == 0) return error.InvalidUrl;
    if (url.len > max_url_bytes) return error.UrlTooLarge;
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidUrl;
    }

    return switch (purpose) {
        .payment => classifyPayment(url),
        .support => classifySupport(url),
        .content => classifyContent(url),
    };
}

fn classifyPayment(url: []const u8) !Decision {
    const parsed = try parseHttps(url);
    if (!std.ascii.eqlIgnoreCase(parsed.hostname, "checkout.stripe.com")) return error.UrlDenied;
    return .allow;
}

fn classifySupport(url: []const u8) !Decision {
    const prefix = "mailto:";
    if (url.len < prefix.len or !std.ascii.eqlIgnoreCase(url[0..prefix.len], prefix)) return error.UrlDenied;
    const address_and_query = url[prefix.len..];
    if (std.mem.indexOfScalar(u8, address_and_query, '#') != null) return error.UrlDenied;
    const query_index = std.mem.indexOfScalar(u8, address_and_query, '?');
    const address = if (query_index) |index| address_and_query[0..index] else address_and_query;
    if (!std.ascii.eqlIgnoreCase(address, "sales@keco.studio")) return error.UrlDenied;
    if (query_index) |index| {
        const query = address_and_query[index + 1 ..];
        if (!std.mem.startsWith(u8, query, "subject=")) return error.UrlDenied;
        if (std.mem.indexOfScalar(u8, query, '&') != null) return error.UrlDenied;
        try validateMailSubject(query["subject=".len..]);
    }
    return .allow;
}

fn classifyContent(url: []const u8) !Decision {
    const parsed = try parseHttps(url);
    if (std.ascii.eqlIgnoreCase(parsed.hostname, "keco-studio-main.vercel.app")) return error.UrlDenied;
    if (std.ascii.eqlIgnoreCase(parsed.hostname, "lulrcirmwwvvnupmwqcq.supabase.co")) return .allow;
    return .{ .confirm = .{ .hostname = parsed.hostname } };
}

fn parseHttps(url: []const u8) !HttpsUrl {
    const prefix = "https://";
    if (url.len <= prefix.len or !std.ascii.eqlIgnoreCase(url[0..prefix.len], prefix)) return error.UrlDenied;
    const rest = url[prefix.len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;

    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        if (close == 1) return error.InvalidUrl;
        try validateIpv6(authority[1..close]);
        const suffix = authority[close + 1 ..];
        if (suffix.len > 0) try validatePort(suffix);
        return .{ .hostname = authority[1..close] };
    }

    const colon = std.mem.indexOfScalar(u8, authority, ':');
    const hostname = if (colon) |index| authority[0..index] else authority;
    if (colon) |index| try validatePort(authority[index..]);
    try validateHostname(hostname);
    return .{ .hostname = hostname };
}

fn validatePort(suffix: []const u8) !void {
    if (suffix.len < 2 or suffix[0] != ':') return error.InvalidUrl;
    for (suffix[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidUrl;
    const port = std.fmt.parseUnsigned(u16, suffix[1..], 10) catch return error.InvalidUrl;
    if (port == 0) return error.InvalidUrl;
}

fn validateIpv6(hostname: []const u8) !void {
    _ = std.Io.net.IpAddress.parseIp6(hostname, 0) catch return error.InvalidUrl;
}

fn validateMailSubject(subject: []const u8) !void {
    var index: usize = 0;
    while (index < subject.len) {
        var byte = subject[index];
        if (byte == '%') {
            if (index + 2 >= subject.len) return error.InvalidUrl;
            const high = hexValue(subject[index + 1]) orelse return error.InvalidUrl;
            const low = hexValue(subject[index + 2]) orelse return error.InvalidUrl;
            byte = high * 16 + low;
            index += 3;
        } else {
            index += 1;
        }
        if (byte < 0x20 or byte == 0x7f or byte == '&' or byte == '=') return error.UrlDenied;
    }
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn validateHostname(hostname: []const u8) !void {
    if (hostname.len == 0 or hostname[0] == '.' or hostname[hostname.len - 1] == '.') return error.InvalidUrl;
    for (hostname) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-')) return error.InvalidUrl;
    }
}
