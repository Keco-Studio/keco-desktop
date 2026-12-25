const std = @import("std");
const verifier = @import("verifier");
const catalog = @import("catalog");
const types = @import("types");
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

extern fn keco_miniz_writer_open() ?*anyopaque;
extern fn keco_miniz_writer_add(handle: *anyopaque, name: [*:0]const u8, body: [*]const u8, body_length: usize) i32;
extern fn keco_miniz_writer_finalize(handle: *anyopaque, output: *?*anyopaque, output_length: *usize) i32;
extern fn keco_miniz_writer_close(handle: *anyopaque) void;
extern fn keco_miniz_free(memory: ?*anyopaque) void;

const Entry = struct { name: [:0]const u8, body: []const u8 };
fn zip(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    const writer = keco_miniz_writer_open() orelse return error.ZipFixtureFailed;
    defer keco_miniz_writer_close(writer);
    for (entries) |entry| if (keco_miniz_writer_add(writer, entry.name.ptr, entry.body.ptr, entry.body.len) == 0)
        return error.ZipFixtureFailed;
    var output: ?*anyopaque = null;
    var output_len: usize = 0;
    if (keco_miniz_writer_finalize(writer, &output, &output_len) == 0) return error.ZipFixtureFailed;
    defer keco_miniz_free(output);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(output.?))[0..output_len]);
}

fn keyPair() !Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic([_]u8{0x42} ** 32);
}

fn entryFor(bytes: []const u8, id: []const u8, version: []const u8) !catalog.Entry {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return .{
        .id = try types.SkillId.parse(id),
        .name = "Map",
        .description = "Map",
        .latest_version = try types.StableVersion.parse(version),
        .archive_sha256 = digest,
        .archive_url = try catalog.OfficialUrl.fromCatalog("https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip"),
        .signature_url = try catalog.OfficialUrl.fromCatalog("https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog/a.zip.sig"),
        .changelog = "Update",
    };
}

fn manifestFor(allocator: std.mem.Allocator, skill_body: []const u8, id: []const u8, version: []const u8, extra_file: ?[]const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(skill_body, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, "{{\"schemaVersion\":1,\"id\":\"{s}\",\"displayName\":\"Map\",\"version\":\"{s}\",\"description\":\"Map\",\"entry\":\"SKILL.md\",\"minRuntimeVersion\":\"1.0.0\",\"requiredMcp\":[\"keco\"],\"permissions\":[\"prompt:inject\"],\"files\":{{\"SKILL.md\":\"sha256:{s}\"{s}}}}}", .{ id, version, &digest_hex, extra_file orelse "" });
}

test "verifier rejects archive hash mismatch before writing" {
    const kp = try keyPair();
    const bytes = "tampered";
    var entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    entry.archive_sha256[0] ^= 1;
    const signature = (try kp.sign(bytes, null)).toBytes();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    try std.testing.expectError(error.HashMismatch, checked.verifyAndExtract(std.testing.allocator, std.testing.io, bytes, &signature, entry, tmp.dir));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "SKILL.md", .{}));
}

test "verifier validates every declared file before extraction" {
    const allocator = std.testing.allocator;
    const skill = "---\nname: keco-create-map\n---\n";
    const manifest = try manifestFor(allocator, skill, "keco-create-map", "1.2.0", null);
    defer allocator.free(manifest);
    const bytes = try zip(allocator, &.{ .{ .name = "keco-skill.json", .body = manifest }, .{ .name = "SKILL.md", .body = skill } });
    defer allocator.free(bytes);
    const kp = try keyPair();
    const signature = (try kp.sign(bytes, null)).toBytes();
    const entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    try checked.verifyAndExtract(allocator, std.testing.io, bytes, &signature, entry, tmp.dir);
    const output = try tmp.dir.openFile(std.testing.io, "SKILL.md", .{});
    output.close(std.testing.io);
}

test "verifier rejects undeclared and missing files" {
    const allocator = std.testing.allocator;
    const skill = "---\nname: keco-create-map\n---\n";
    const manifest = try manifestFor(allocator, skill, "keco-create-map", "1.2.0", null);
    defer allocator.free(manifest);
    const bytes = try zip(allocator, &.{ .{ .name = "keco-skill.json", .body = manifest }, .{ .name = "SKILL.md", .body = skill }, .{ .name = "extra.md", .body = "x" } });
    defer allocator.free(bytes);
    const kp = try keyPair();
    const signature = (try kp.sign(bytes, null)).toBytes();
    const entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    try std.testing.expectError(error.UndeclaredFile, checked.verifyAndExtract(allocator, std.testing.io, bytes, &signature, entry, tmp.dir));

    const missing_manifest = try manifestFor(allocator, skill, "keco-create-map", "1.2.0", ",\"references/missing.md\":\"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"");
    defer allocator.free(missing_manifest);
    const missing_bytes = try zip(allocator, &.{ .{ .name = "keco-skill.json", .body = missing_manifest }, .{ .name = "SKILL.md", .body = skill } });
    defer allocator.free(missing_bytes);
    const missing_signature = (try kp.sign(missing_bytes, null)).toBytes();
    const missing_entry = try entryFor(missing_bytes, "keco-create-map", "1.2.0");
    try std.testing.expectError(error.MissingFile, checked.verifyAndExtract(allocator, std.testing.io, missing_bytes, &missing_signature, missing_entry, tmp.dir));
}

test "verifier rejects catalog and manifest identity mismatch" {
    const allocator = std.testing.allocator;
    const skill = "---\nname: another-skill\n---\n";
    const manifest = try manifestFor(allocator, skill, "another-skill", "1.2.0", null);
    defer allocator.free(manifest);
    const bytes = try zip(allocator, &.{ .{ .name = "keco-skill.json", .body = manifest }, .{ .name = "SKILL.md", .body = skill } });
    defer allocator.free(bytes);
    const kp = try keyPair();
    const signature = (try kp.sign(bytes, null)).toBytes();
    const entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    try std.testing.expectError(error.PackageIdentityMismatch, checked.verifyAndExtract(allocator, std.testing.io, bytes, &signature, entry, tmp.dir));
}

test "verifier rejects malformed and one-byte-tampered package signatures" {
    const kp = try keyPair();
    const bytes = "package";
    var signature = (try kp.sign(bytes, null)).toBytes();
    const entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    try std.testing.expectError(error.InvalidPackageSignature, checked.verifyAndExtract(std.testing.allocator, std.testing.io, bytes, signature[0..63], entry, tmp.dir));
    signature[0] ^= 1;
    try std.testing.expectError(error.InvalidPackageSignature, checked.verifyAndExtract(std.testing.allocator, std.testing.io, bytes, &signature, entry, tmp.dir));
}

test "packaging fixture package verifies and extracts without translation" {
    const der = @embedFile("fixtures/skills/test-public-key.der");
    const json = @embedFile("fixtures/skills/registry-v1.json");
    const registry_signature = @embedFile("fixtures/skills/registry-v1.json.sig");
    const public_key = try catalog.publicKeyFromDer(der);
    var parsed = try catalog.Catalog.parseVerified(std.testing.allocator, json, registry_signature, public_key, null);
    defer parsed.deinit();
    const skill_id = "keco-create-character-animation";
    var catalog_entry: ?catalog.Entry = null;
    for (parsed.entries) |entry| if (std.mem.eql(u8, entry.id.slice(), skill_id)) {
        catalog_entry = entry;
        break;
    };
    const bytes = @embedFile("fixtures/skills/keco-create-character-animation-1.0.0.zip");
    const signature = @embedFile("fixtures/skills/keco-create-character-animation-1.0.0.zip.sig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(public_key);
    const metadata = try checked.inspectPackage(
        std.testing.allocator,
        bytes,
        signature,
        catalog_entry.?,
        "1.0.0",
    );
    var expected_manifest_digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_manifest_digest, "93975761b6747d15eec317d4b09cf6cd2fa408b524033ee8c3a98849684ab811");
    try std.testing.expectEqual(expected_manifest_digest, metadata.manifest_digest);
    var expected_permissions_digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_permissions_digest, "e35ae10a5ee2c92d59d3d94e93cf047312c35b09acb94ffdc955e23ad720ba29");
    try std.testing.expectEqual(expected_permissions_digest, metadata.permissions_digest);
    try std.testing.expect(metadata.runtime_compatible);
    try std.testing.expect(metadata.requires_keco_mcp);
    try checked.verifyAndExtract(std.testing.allocator, std.testing.io, bytes, signature, catalog_entry.?, tmp.dir);
    const output = try tmp.dir.openFile(std.testing.io, "SKILL.md", .{});
    output.close(std.testing.io);

    var installed_dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer installed_dir.close(std.testing.io);
    const installed = try checked.inspectInstalled(
        std.testing.allocator,
        std.testing.io,
        installed_dir,
        skill_id,
        "1.0.0",
        "1.0.0",
    );
    try std.testing.expectEqual(metadata.manifest_digest, installed.manifest_digest);
    try std.testing.expectEqual(metadata.permissions_digest, installed.permissions_digest);
    try std.testing.expect(installed.runtime_compatible);
    try std.testing.expect(installed.requires_keco_mcp);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "SKILL.md",
        .data = "---\nname: keco-create-character-animation\n---\ntampered\n",
    });
    try std.testing.expectError(error.FileDigestMismatch, checked.inspectInstalled(
        std.testing.allocator,
        std.testing.io,
        installed_dir,
        skill_id,
        "1.0.0",
        "1.0.0",
    ));
}

test "installed packages verify nested portable paths and still reject tampering" {
    const allocator = std.testing.allocator;
    const skill = "---\nname: keco-create-map\n---\n";
    const nested_body = "Nested reference content\n";
    var nested_digest: [32]u8 = undefined;
    Sha256.hash(nested_body, &nested_digest, .{});
    const nested_hex = std.fmt.bytesToHex(nested_digest, .lower);
    const extra_file = try std.fmt.allocPrint(allocator, ",\"references/shared/contract.md\":\"sha256:{s}\"", .{&nested_hex});
    defer allocator.free(extra_file);
    const manifest = try manifestFor(allocator, skill, "keco-create-map", "1.2.0", extra_file);
    defer allocator.free(manifest);
    const bytes = try zip(allocator, &.{
        .{ .name = "keco-skill.json", .body = manifest },
        .{ .name = "SKILL.md", .body = skill },
        .{ .name = "references/shared/contract.md", .body = nested_body },
    });
    defer allocator.free(bytes);
    const kp = try keyPair();
    const signature = (try kp.sign(bytes, null)).toBytes();
    const entry = try entryFor(bytes, "keco-create-map", "1.2.0");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const checked = verifier.Verifier.init(kp.public_key.toBytes());
    const metadata = try checked.inspectPackage(allocator, bytes, &signature, entry, "1.0.0");
    try checked.verifyAndExtract(allocator, std.testing.io, bytes, &signature, entry, tmp.dir);
    var installed_dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer installed_dir.close(std.testing.io);
    const installed = try checked.inspectInstalled(allocator, std.testing.io, installed_dir, "keco-create-map", "1.2.0", "1.0.0");
    try std.testing.expectEqual(metadata.manifest_digest, installed.manifest_digest);
    try std.testing.expectEqual(metadata.permissions_digest, installed.permissions_digest);
    try std.testing.expect(installed.runtime_compatible);
    try std.testing.expect(installed.requires_keco_mcp);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "references/shared/contract.md", .data = "tampered" });
    try std.testing.expectError(error.FileDigestMismatch, checked.inspectInstalled(allocator, std.testing.io, installed_dir, "keco-create-map", "1.2.0", "1.0.0"));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "references/shared/contract.md", .data = nested_body });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "references/shared/extra.md", .data = "undeclared" });
    try std.testing.expectError(error.UndeclaredFile, checked.inspectInstalled(allocator, std.testing.io, installed_dir, "keco-create-map", "1.2.0", "1.0.0"));
    try tmp.dir.deleteFile(std.testing.io, "references/shared/extra.md");
    try tmp.dir.deleteFile(std.testing.io, "references/shared/contract.md");
    try std.testing.expectError(error.MissingFile, checked.inspectInstalled(allocator, std.testing.io, installed_dir, "keco-create-map", "1.2.0", "1.0.0"));
}
