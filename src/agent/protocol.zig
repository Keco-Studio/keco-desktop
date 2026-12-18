const std = @import("std");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const secret_length = 32;
pub const max_frame_bytes: u32 = 1024 * 1024;
const max_method_bytes = 128;

pub const DecodedFrame = struct {
    allocator: std.mem.Allocator,
    request_id: u64,
    method: []u8,
    body: []u8,

    pub fn deinit(self: *DecodedFrame) void {
        self.allocator.free(self.method);
        self.allocator.free(self.body);
        self.* = undefined;
    }
};

pub const Session = struct {
    secret: [secret_length]u8,
    last_request_id: ?u64 = null,

    pub fn init(secret: [secret_length]u8) Session {
        return .{ .secret = secret };
    }

    pub fn decodeAndAccept(self: *Session, allocator: std.mem.Allocator, frame: []const u8) !DecodedFrame {
        var decoded = try decode(allocator, self.secret, frame);
        errdefer decoded.deinit();
        if (self.last_request_id) |last| {
            if (decoded.request_id == last) return error.DuplicateRequest;
            if (decoded.request_id < last) return error.StaleRequest;
        }
        self.last_request_id = decoded.request_id;
        return decoded;
    }
};

pub fn encode(
    allocator: std.mem.Allocator,
    secret: [secret_length]u8,
    request_id: u64,
    method: []const u8,
    body: []const u8,
) ![]u8 {
    try validateMethod(method);
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidFrame;
    const mac = authenticationCode(secret, request_id, method, body);
    const mac_hex = std.fmt.bytesToHex(mac, .lower);
    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .requestId = request_id,
        .method = method,
        .body = body,
        .mac = &mac_hex,
    }, .{});
    defer allocator.free(payload);
    if (payload.len > max_frame_bytes) return error.FrameTooLarge;

    const frame = try allocator.alloc(u8, 4 + payload.len);
    std.mem.writeInt(u32, frame[0..4], @intCast(payload.len), .big);
    @memcpy(frame[4..], payload);
    return frame;
}

pub fn decode(allocator: std.mem.Allocator, secret: [secret_length]u8, frame: []const u8) !DecodedFrame {
    if (frame.len < 4) return error.InvalidFrame;
    const payload_length = std.mem.readInt(u32, frame[0..4], .big);
    if (payload_length > max_frame_bytes) return error.FrameTooLarge;
    if (frame.len != 4 + @as(usize, payload_length)) return error.InvalidFrame;
    const payload = frame[4..];
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{
        .allocate = .alloc_always,
        .max_value_len = max_frame_bytes,
    }) catch return error.InvalidFrame;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidFrame;
    const object = parsed.value.object;
    try exactFields(object, &.{ "requestId", "method", "body", "mac" });
    const request_value = object.get("requestId").?;
    if (request_value != .integer or request_value.integer < 0) return error.InvalidFrame;
    const request_id: u64 = @intCast(request_value.integer);
    const method = try stringField(object, "method");
    try validateMethod(method);
    const body = try stringField(object, "body");
    const mac_text = try stringField(object, "mac");
    if (mac_text.len != HmacSha256.mac_length * 2) return error.InvalidAuthentication;
    var supplied_mac: [HmacSha256.mac_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&supplied_mac, mac_text) catch return error.InvalidAuthentication;
    for (mac_text) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f'))
            return error.InvalidAuthentication;
    }
    const expected_mac = authenticationCode(secret, request_id, method, body);
    if (!std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, supplied_mac, expected_mac))
        return error.InvalidAuthentication;

    return .{
        .allocator = allocator,
        .request_id = request_id,
        .method = try allocator.dupe(u8, method),
        .body = try allocator.dupe(u8, body),
    };
}

pub fn assertSanitized(text: []const u8) !void {
    const forbidden = [_][]const u8{
        "://",
        "session_secret",
        "approval_token",
        "api_key",
        "token=",
        "path=",
        "/users/",
        "/home/",
        "\\\\",
    };
    inline for (forbidden) |needle| {
        if (containsIgnoreCase(text, needle)) return error.UnsafeDiagnostic;
    }
    for (text, 0..) |byte, index| {
        if (byte == ':' and index + 1 < text.len and (text[index + 1] == '\\' or text[index + 1] == '/'))
            return error.UnsafeDiagnostic;
    }
}

fn authenticationCode(
    secret: [secret_length]u8,
    request_id: u64,
    method: []const u8,
    body: []const u8,
) [HmacSha256.mac_length]u8 {
    var id_bytes: [8]u8 = undefined;
    var method_length: [4]u8 = undefined;
    var body_length: [4]u8 = undefined;
    std.mem.writeInt(u64, &id_bytes, request_id, .big);
    std.mem.writeInt(u32, &method_length, @intCast(method.len), .big);
    std.mem.writeInt(u32, &body_length, @intCast(body.len), .big);
    var hmac = HmacSha256.init(&secret);
    hmac.update(&id_bytes);
    hmac.update(&method_length);
    hmac.update(method);
    hmac.update(&body_length);
    hmac.update(body);
    var result: [HmacSha256.mac_length]u8 = undefined;
    hmac.final(&result);
    return result;
}

fn validateMethod(method: []const u8) !void {
    if (method.len == 0 or method.len > max_method_bytes) return error.InvalidMethod;
    for (method) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_')) return error.InvalidMethod;
    }
}

fn exactFields(object: std.json.ObjectMap, expected: []const []const u8) !void {
    if (object.count() != expected.len) return error.InvalidFrame;
    for (expected) |field| if (!object.contains(field)) return error.InvalidFrame;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidFrame;
    if (value != .string or !std.unicode.utf8ValidateSlice(value.string)) return error.InvalidFrame;
    return value.string;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var offset: usize = 0;
    while (offset + needle.len <= haystack.len) : (offset += 1) {
        var matched = true;
        for (needle, 0..) |expected, index| {
            if (std.ascii.toLower(haystack[offset + index]) != std.ascii.toLower(expected)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}
