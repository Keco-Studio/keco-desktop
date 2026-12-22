const std = @import("std");
const types = @import("types");

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const official_base = "https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/";

pub fn publicKeyFromDer(der: []const u8) ![Ed25519.PublicKey.encoded_length]u8 {
    const prefix = [_]u8{ 0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00 };
    if (der.len != prefix.len + Ed25519.PublicKey.encoded_length or !std.mem.eql(u8, der[0..prefix.len], &prefix))
        return error.InvalidPublicKey;
    return der[prefix.len..][0..Ed25519.PublicKey.encoded_length].*;
}

pub const State = struct {
    sequence: u64,
    digest: [Sha256.digest_length]u8,
};

pub const OfficialUrl = struct {
    value: []const u8,

    pub fn fromCatalog(value: []const u8) !OfficialUrl {
        const parts = try parseHttps(value);
        if (!std.mem.eql(u8, parts.host, "github.com") or !std.mem.startsWith(u8, value, official_base) or
            value.len == official_base.len) return error.InvalidOfficialUrl;
        return .{ .value = value };
    }

    pub fn followRedirect(self: OfficialUrl, location: []const u8, redirect_count: u8) !OfficialUrl {
        _ = self;
        if (redirect_count > 5) return error.TooManyRedirects;
        const parts = try parseHttps(location);
        const allowed = std.mem.eql(u8, parts.host, "release-assets.githubusercontent.com") or
            std.mem.eql(u8, parts.host, "objects.githubusercontent.com") or
            std.mem.eql(u8, parts.host, "github-releases.githubusercontent.com");
        if (!allowed) return error.InvalidOfficialUrl;
        return .{ .value = location };
    }

    pub fn slice(self: OfficialUrl) []const u8 {
        return self.value;
    }

    fn catalogAsset(name: []const u8) OfficialUrl {
        if (std.mem.eql(u8, name, "registry-v1.json")) return .{ .value = official_base ++ "registry-v1.json" };
        return .{ .value = official_base ++ "registry-v1.json.sig" };
    }
};

pub const Transport = struct {
    context: *anyopaque,
    getFn: *const fn (context: *anyopaque, url: OfficialUrl, max_bytes: usize) anyerror![]const u8,

    pub fn get(self: Transport, url: OfficialUrl, max_bytes: usize) ![]const u8 {
        const bytes = try self.getFn(self.context, url, max_bytes);
        if (bytes.len > max_bytes) return error.ResponseTooLarge;
        return bytes;
    }
};

pub const CatalogClient = struct {
    public_key: [Ed25519.PublicKey.encoded_length]u8,
    previous_state: ?State = null,

    pub fn refresh(self: *CatalogClient, allocator: std.mem.Allocator, transport: Transport) !Catalog {
        const downloaded_json = try transport.get(OfficialUrl.catalogAsset("registry-v1.json"), types.Limits.registry_bytes);
        const json = try allocator.dupe(u8, downloaded_json);
        defer allocator.free(json);
        const downloaded_signature = try transport.get(OfficialUrl.catalogAsset("registry-v1.json.sig"), Ed25519.Signature.encoded_length);
        const signature = try allocator.dupe(u8, downloaded_signature);
        defer allocator.free(signature);
        const result = try Catalog.parseVerified(allocator, json, signature, self.public_key, self.previous_state);
        self.previous_state = result.state;
        return result;
    }
};

pub const Entry = struct {
    id: types.SkillId,
    name: []const u8,
    description: []const u8,
    latest_version: types.StableVersion,
    archive_sha256: [Sha256.digest_length]u8,
    archive_url: OfficialUrl,
    signature_url: OfficialUrl,
    changelog: []const u8,
};

pub const Catalog = struct {
    allocator: std.mem.Allocator,
    parsed: std.json.Parsed(std.json.Value),
    entries: []Entry,
    state: State,

    pub fn parseVerified(
        allocator: std.mem.Allocator,
        json: []const u8,
        signature_bytes: []const u8,
        public_key_bytes: [Ed25519.PublicKey.encoded_length]u8,
        previous_state: ?State,
    ) !Catalog {
        if (json.len == 0 or json.len > types.Limits.registry_bytes) return error.CatalogTooLarge;
        try verifyExact(json, signature_bytes, public_key_bytes);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(json, &digest, .{});

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{
            .allocate = .alloc_always,
            .max_value_len = types.Limits.registry_bytes,
        });
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.InvalidCatalog;
        const root = parsed.value.object;
        try requireFields(root, &.{ "schemaVersion", "sequence", "generatedAt", "skills" });
        if (root.get("schemaVersion").? != .integer or root.get("schemaVersion").?.integer != 1) return error.InvalidCatalog;
        const sequence_value = root.get("sequence").?;
        if (sequence_value != .integer or sequence_value.integer < 0) return error.InvalidCatalog;
        const sequence: u64 = @intCast(sequence_value.integer);
        const generated_at = try requiredString(root, "generatedAt", 64);
        if (!validRfc3339(generated_at)) return error.InvalidCatalog;
        const skills = root.get("skills").?;
        if (skills != .array or skills.array.items.len > types.Limits.registry_entries) return error.InvalidCatalog;

        if (previous_state) |previous| {
            if (sequence < previous.sequence) return error.CatalogReplayed;
            if (sequence == previous.sequence and !std.crypto.timing_safe.eql([Sha256.digest_length]u8, digest, previous.digest))
                return error.CatalogEquivocation;
        }

        var entries = try std.ArrayList(Entry).initCapacity(allocator, skills.array.items.len);
        errdefer entries.deinit(allocator);
        for (skills.array.items) |item| {
            if (item != .object) return error.InvalidCatalog;
            const object = item.object;
            try requireFields(object, &.{ "id", "name", "description", "latestVersion", "archiveSha256", "archiveUrl", "signatureUrl", "changelog" });
            const id = try types.SkillId.parse(try requiredString(object, "id", 64));
            for (entries.items) |existing| if (std.mem.eql(u8, existing.id.slice(), id.slice())) return error.InvalidCatalog;
            const name = try requiredString(object, "name", 256);
            const description = try requiredString(object, "description", 4096);
            const version = try types.StableVersion.parse(try requiredString(object, "latestVersion", 128));
            const archive_digest = try parseSha256(try requiredString(object, "archiveSha256", 71));
            const archive_url = try OfficialUrl.fromCatalog(try requiredString(object, "archiveUrl", 2048));
            const signature_url = try OfficialUrl.fromCatalog(try requiredString(object, "signatureUrl", 2048));
            const changelog = try requiredString(object, "changelog", 16 * 1024);
            try entries.append(allocator, .{
                .id = id,
                .name = name,
                .description = description,
                .latest_version = version,
                .archive_sha256 = archive_digest,
                .archive_url = archive_url,
                .signature_url = signature_url,
                .changelog = changelog,
            });
        }

        return .{
            .allocator = allocator,
            .parsed = parsed,
            .entries = try entries.toOwnedSlice(allocator),
            .state = .{ .sequence = sequence, .digest = digest },
        };
    }

    pub fn deinit(self: *Catalog) void {
        self.allocator.free(self.entries);
        self.parsed.deinit();
        self.* = undefined;
    }
};

fn verifyExact(bytes: []const u8, signature_bytes: []const u8, public_key_bytes: [32]u8) !void {
    if (signature_bytes.len != Ed25519.Signature.encoded_length) return error.InvalidCatalogSignature;
    const public_key = Ed25519.PublicKey.fromBytes(public_key_bytes) catch return error.InvalidCatalogSignature;
    const signature = Ed25519.Signature.fromBytes(signature_bytes[0..Ed25519.Signature.encoded_length].*);
    signature.verifyStrict(bytes, public_key) catch return error.InvalidCatalogSignature;
}

fn requireFields(object: std.json.ObjectMap, expected: []const []const u8) !void {
    for (object.keys()) |actual| {
        var known = false;
        for (expected) |name| if (std.mem.eql(u8, actual, name)) {
            known = true;
            break;
        };
        if (!known) return error.InvalidCatalog;
    }
    if (object.count() != expected.len) return error.InvalidCatalog;
}

fn requiredString(object: std.json.ObjectMap, key: []const u8, max_bytes: usize) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidCatalog;
    if (value != .string or value.string.len == 0 or value.string.len > max_bytes or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidCatalog;
    return value.string;
}

fn parseSha256(text: []const u8) ![Sha256.digest_length]u8 {
    if (text.len != 7 + Sha256.digest_length * 2 or !std.mem.startsWith(u8, text, "sha256:")) return error.InvalidCatalog;
    const hex = text[7..];
    var result: [Sha256.digest_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, hex) catch return error.InvalidCatalog;
    for (hex) |byte| if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return error.InvalidCatalog;
    return result;
}

const UrlParts = struct { host: []const u8 };
fn parseHttps(value: []const u8) !UrlParts {
    if (value.len == 0 or value.len > 4096 or !std.mem.startsWith(u8, value, "https://")) return error.InvalidOfficialUrl;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidOfficialUrl;
    const authority_start = "https://".len;
    const authority_end = std.mem.indexOfScalarPos(u8, value, authority_start, '/') orelse return error.InvalidOfficialUrl;
    const authority = value[authority_start..authority_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null or
        std.mem.indexOfScalar(u8, authority, ':') != null or authority[0] == '[' or
        std.mem.indexOfScalar(u8, value, '#') != null) return error.InvalidOfficialUrl;
    for (authority) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '.' or byte == '-'))
        return error.InvalidOfficialUrl;
    return .{ .host = authority };
}

fn validRfc3339(value: []const u8) bool {
    if (value.len < 20 or value[4] != '-' or value[7] != '-' or value[10] != 'T' or
        value[13] != ':' or value[16] != ':') return false;
    const positions = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 };
    for (positions) |position| if (!std.ascii.isDigit(value[position])) return false;
    const year = parseDecimal(value[0..4]) orelse return false;
    const month = parseDecimal(value[5..7]) orelse return false;
    const day = parseDecimal(value[8..10]) orelse return false;
    const hour = parseDecimal(value[11..13]) orelse return false;
    const minute = parseDecimal(value[14..16]) orelse return false;
    const second = parseDecimal(value[17..19]) orelse return false;
    if (month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59) return false;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const days = [_]u16{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day < 1 or day > days[month - 1]) return false;
    var suffix = value[19..];
    if (suffix.len > 0 and suffix[0] == '.') {
        var fraction_end: usize = 1;
        while (fraction_end < suffix.len and std.ascii.isDigit(suffix[fraction_end])) fraction_end += 1;
        if (fraction_end == 1) return false;
        suffix = suffix[fraction_end..];
    }
    if (std.mem.eql(u8, suffix, "Z")) return true;
    if (suffix.len != 6 or (suffix[0] != '+' and suffix[0] != '-') or suffix[3] != ':') return false;
    const offset_hour = parseDecimal(suffix[1..3]) orelse return false;
    const offset_minute = parseDecimal(suffix[4..6]) orelse return false;
    return offset_hour <= 23 and offset_minute <= 59;
}

fn parseDecimal(bytes: []const u8) ?u16 {
    var result: u16 = 0;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        result = result * 10 + (byte - '0');
    }
    return result;
}
