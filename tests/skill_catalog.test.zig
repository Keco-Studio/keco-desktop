const std = @import("std");
const catalog = @import("catalog");
const Ed25519 = std.crypto.sign.Ed25519;

const registry_seven =
    \\{"schemaVersion":1,"sequence":7,"generatedAt":"2026-12-15T20:00:00Z","skills":[{"id":"keco-create-map","name":"Keco Create Map","description":"Map","latestVersion":"1.2.0","archiveSha256":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","archiveUrl":"https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/keco-create-map-1.2.0.zip","signatureUrl":"https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/keco-create-map-1.2.0.zip.sig","changelog":"Safe update"}]}
;

fn signedRegistry(bytes: []const u8) !struct { signature: [64]u8, public_key: [32]u8 } {
    const key_pair = try Ed25519.KeyPair.generateDeterministic([_]u8{0x42} ** 32);
    return .{
        .signature = (try key_pair.sign(bytes, null)).toBytes(),
        .public_key = key_pair.public_key.toBytes(),
    };
}

test "catalog verifies exact bytes before parsing" {
    const signed = try signedRegistry(registry_seven);
    var parsed = try catalog.Catalog.parseVerified(std.testing.allocator, registry_seven, &signed.signature, signed.public_key, null);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 7), parsed.state.sequence);
    try std.testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try std.testing.expectEqualStrings("keco-create-map", parsed.entries[0].id.slice());

    var changed = try std.testing.allocator.dupe(u8, registry_seven);
    defer std.testing.allocator.free(changed);
    changed[changed.len - 2] ^= 1;
    try std.testing.expectError(error.InvalidCatalogSignature, catalog.Catalog.parseVerified(std.testing.allocator, changed, &signed.signature, signed.public_key, null));
}

test "catalog rejects replay and equal-sequence equivocation" {
    const signed = try signedRegistry(registry_seven);
    const older = catalog.State{ .sequence = 8, .digest = [_]u8{1} ** 32 };
    try std.testing.expectError(error.CatalogReplayed, catalog.Catalog.parseVerified(std.testing.allocator, registry_seven, &signed.signature, signed.public_key, older));
    const equivocation = catalog.State{ .sequence = 7, .digest = [_]u8{1} ** 32 };
    try std.testing.expectError(error.CatalogEquivocation, catalog.Catalog.parseVerified(std.testing.allocator, registry_seven, &signed.signature, signed.public_key, equivocation));
}

test "catalog rejects malformed detached signatures" {
    const signed = try signedRegistry(registry_seven);
    try std.testing.expectError(error.InvalidCatalogSignature, catalog.Catalog.parseVerified(std.testing.allocator, registry_seven, signed.signature[0..63], signed.public_key, null));
}

test "official URL policy rejects unsafe authorities" {
    const invalid = [_][]const u8{
        "http://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
        "https://user@github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
        "https://github.com:444/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
        "https://127.0.0.1/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
        "https://github.com.evil.test/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip",
    };
    for (invalid) |value| try std.testing.expectError(error.InvalidOfficialUrl, catalog.OfficialUrl.fromCatalog(value));
}

test "redirect policy is host-bound and limited to five" {
    const initial = try catalog.OfficialUrl.fromCatalog("https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip");
    _ = try initial.followRedirect("https://release-assets.githubusercontent.com/github-production-release-asset/a", 5);
    try std.testing.expectError(error.TooManyRedirects, initial.followRedirect("https://release-assets.githubusercontent.com/a", 6));
    try std.testing.expectError(error.InvalidOfficialUrl, initial.followRedirect("https://objects.example.test/a", 1));
}

test "DER public key fixture is the exact Ed25519 SPKI shape" {
    const der = @embedFile("fixtures/skills/test-public-key.der");
    const key = try catalog.publicKeyFromDer(der);
    try std.testing.expectEqual(@as(usize, 32), key.len);
    try std.testing.expectError(error.InvalidPublicKey, catalog.publicKeyFromDer(der[0 .. der.len - 1]));
}

test "packaging fixture catalog verifies without translation" {
    const der = @embedFile("fixtures/skills/test-public-key.der");
    const json = @embedFile("fixtures/skills/registry-v1.json");
    const signature = @embedFile("fixtures/skills/registry-v1.json.sig");
    var parsed = try catalog.Catalog.parseVerified(std.testing.allocator, json, signature, try catalog.publicKeyFromDer(der), null);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 14), parsed.entries.len);
}

test "catalog refresh owns the registry while transport reuses its response buffer" {
    const ReusingTransport = struct {
        buffer: [registry_seven.len]u8 = undefined,
        signature: [Ed25519.Signature.encoded_length]u8,
        calls: usize = 0,

        fn get(context: *anyopaque, _: catalog.OfficialUrl, _: usize) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            defer self.calls += 1;
            if (self.calls == 0) {
                @memcpy(self.buffer[0..registry_seven.len], registry_seven);
                return self.buffer[0..registry_seven.len];
            }
            @memcpy(self.buffer[0..self.signature.len], &self.signature);
            return self.buffer[0..self.signature.len];
        }
    };

    const signed = try signedRegistry(registry_seven);
    var transport = ReusingTransport{ .signature = signed.signature };
    var client = catalog.CatalogClient{ .public_key = signed.public_key };
    var parsed = try client.refresh(std.testing.allocator, .{
        .context = &transport,
        .getFn = ReusingTransport.get,
    });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 7), parsed.state.sequence);
}
