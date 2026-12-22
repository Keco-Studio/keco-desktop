const std = @import("std");
const archive = @import("archive");
const catalog = @import("catalog");
const manifest_module = @import("manifest");
const types = @import("types");

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const VerifiedPackage = struct {
    manifest_digest: [Sha256.digest_length]u8,
    permissions_digest: [Sha256.digest_length]u8,
    runtime_compatible: bool,
    requires_keco_mcp: bool,
};

const VerifiedArchive = struct {
    inspected: archive.Inspection,
    metadata: VerifiedPackage,

    fn deinit(self: *VerifiedArchive) void {
        self.inspected.deinit();
        self.* = undefined;
    }
};

pub const Verifier = struct {
    public_key: [Ed25519.PublicKey.encoded_length]u8,

    pub fn init(public_key: [Ed25519.PublicKey.encoded_length]u8) Verifier {
        return .{ .public_key = public_key };
    }

    pub fn verifyAndExtract(
        self: Verifier,
        allocator: std.mem.Allocator,
        io: std.Io,
        archive_bytes: []const u8,
        signature_bytes: []const u8,
        entry: catalog.Entry,
        staging_dir: std.Io.Dir,
    ) !void {
        var verified = try self.inspectVerified(allocator, archive_bytes, signature_bytes, entry, null);
        defer verified.deinit();
        try verified.inspected.extractInto(io, staging_dir);
    }

    pub fn inspectPackage(
        self: Verifier,
        allocator: std.mem.Allocator,
        archive_bytes: []const u8,
        signature_bytes: []const u8,
        entry: catalog.Entry,
        current_runtime_version: []const u8,
    ) !VerifiedPackage {
        var verified = try self.inspectVerified(allocator, archive_bytes, signature_bytes, entry, current_runtime_version);
        defer verified.deinit();
        return verified.metadata;
    }

    fn inspectVerified(
        self: Verifier,
        allocator: std.mem.Allocator,
        archive_bytes: []const u8,
        signature_bytes: []const u8,
        entry: catalog.Entry,
        current_runtime_version: ?[]const u8,
    ) !VerifiedArchive {
        var archive_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(archive_bytes, &archive_digest, .{});
        if (!std.crypto.timing_safe.eql([Sha256.digest_length]u8, archive_digest, entry.archive_sha256))
            return error.HashMismatch;
        try verifySignature(archive_bytes, signature_bytes, self.public_key);

        var inspected = try archive.Archive.inspect(allocator, archive_bytes);
        errdefer inspected.deinit();
        var manifest_entry: ?archive.File = null;
        for (inspected.files) |file| {
            if (std.mem.eql(u8, file.path.value, "keco-skill.json")) manifest_entry = file;
        }
        const package_manifest_entry = manifest_entry orelse return error.MissingManifest;
        if (package_manifest_entry.uncompressed_bytes > types.Limits.manifest_bytes) return error.ManifestTooLarge;
        const manifest_bytes = try inspected.readFile(allocator, package_manifest_entry);
        defer allocator.free(manifest_bytes);
        var package_manifest = try manifest_module.Manifest.parse(allocator, manifest_bytes);
        defer package_manifest.deinit();

        if (!std.mem.eql(u8, package_manifest.id.slice(), entry.id.slice()) or
            !std.mem.eql(u8, package_manifest.version(), entry.latest_version.value))
            return error.PackageIdentityMismatch;

        var package_file_count: usize = 0;
        for (inspected.files) |file| {
            if (std.mem.eql(u8, file.path.value, "keco-skill.json")) continue;
            package_file_count += 1;
            const expected_digest = package_manifest.fileDigest(file.path.value) orelse return error.UndeclaredFile;
            try verifyFile(allocator, &inspected, file, expected_digest, package_manifest.id.slice());
        }
        if (package_file_count != package_manifest.fileCount()) return error.MissingFile;
        var manifest_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(manifest_bytes, &manifest_digest, .{});
        return .{
            .inspected = inspected,
            .metadata = .{
                .manifest_digest = manifest_digest,
                .permissions_digest = package_manifest.permissionsDigest(),
                .runtime_compatible = if (current_runtime_version) |version|
                    try package_manifest.runtimeCompatible(version)
                else
                    true,
                .requires_keco_mcp = package_manifest.requiresMcp(.keco),
            },
        };
    }
};

fn verifyFile(allocator: std.mem.Allocator, inspected: *const archive.Inspection, file: archive.File, expected_digest: [32]u8, skill_id: []const u8) !void {
    const body = try inspected.readFile(allocator, file);
    defer allocator.free(body);
    var actual_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(body, &actual_digest, .{});
    if (!std.crypto.timing_safe.eql([Sha256.digest_length]u8, actual_digest, expected_digest))
        return error.FileDigestMismatch;
    if (std.mem.eql(u8, file.path.value, "SKILL.md"))
        try manifest_module.validateSkillMarkdown(body, skill_id);
}

fn verifySignature(bytes: []const u8, signature_bytes: []const u8, public_key_bytes: [32]u8) !void {
    if (signature_bytes.len != Ed25519.Signature.encoded_length) return error.InvalidPackageSignature;
    const public_key = Ed25519.PublicKey.fromBytes(public_key_bytes) catch return error.InvalidPackageSignature;
    const signature = Ed25519.Signature.fromBytes(signature_bytes[0..Ed25519.Signature.encoded_length].*);
    signature.verifyStrict(bytes, public_key) catch return error.InvalidPackageSignature;
}
