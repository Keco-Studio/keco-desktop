const std = @import("std");
const catalog = @import("catalog");
const installer = @import("installer");
const official_pipeline = @import("official_pipeline");

const FakeTransport = struct {
    fn interface(self: *FakeTransport) catalog.Transport {
        return .{ .context = self, .getFn = get };
    }

    fn get(_: *anyopaque, url: catalog.OfficialUrl, _: usize) anyerror![]const u8 {
        const value = url.slice();
        if (std.mem.endsWith(u8, value, "/registry-v1.json"))
            return @embedFile("fixtures/skills/registry-v1.json");
        if (std.mem.endsWith(u8, value, "/registry-v1.json.sig"))
            return @embedFile("fixtures/skills/registry-v1.json.sig");
        if (std.mem.endsWith(u8, value, "/keco-create-character-animation-1.0.0.zip"))
            return @embedFile("fixtures/skills/keco-create-character-animation-1.0.0.zip");
        if (std.mem.endsWith(u8, value, "/keco-create-character-animation-1.0.0.zip.sig"))
            return @embedFile("fixtures/skills/keco-create-character-animation-1.0.0.zip.sig");
        return error.UnexpectedUrl;
    }
};

test "official pipeline refreshes resolves verifies and extracts a signed fixture" {
    const allocator = std.testing.allocator;
    const public_key = try catalog.publicKeyFromDer(@embedFile("fixtures/skills/test-public-key.der"));
    var transport = FakeTransport{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = official_pipeline.OfficialPipeline.init(
        allocator,
        std.testing.io,
        tmp.dir,
        transport.interface(),
        public_key,
        "1.0.0",
        true,
    );
    defer subject.deinit();

    try subject.refresh();
    const pipeline = subject.interface();
    const candidate = try pipeline.resolveFn(
        pipeline.context,
        .install,
        "keco-create-character-animation",
    );
    try std.testing.expectEqualStrings("1.0.0", candidate.version);
    try std.testing.expect(candidate.runtime_compatible);
    try std.testing.expect(candidate.dependency_available);
    var expected_manifest_digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_manifest_digest, "93975761b6747d15eec317d4b09cf6cd2fa408b524033ee8c3a98849684ab811");
    try std.testing.expectEqual(expected_manifest_digest, candidate.manifest_digest);
    var expected_permissions_digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_permissions_digest, "e35ae10a5ee2c92d59d3d94e93cf047312c35b09acb94ffdc955e23ad720ba29");
    try std.testing.expectEqual(expected_permissions_digest, candidate.permissions_digest);

    const operation_id = "0123456789abcdef0123456789abcdef";
    try pipeline.runPhaseFn(
        pipeline.context,
        .extracting,
        operation_id,
        "keco-create-character-animation",
        candidate,
    );
    const extracted = try tmp.dir.openFile(
        std.testing.io,
        "staging/0123456789abcdef0123456789abcdef/SKILL.md",
        .{},
    );
    extracted.close(std.testing.io);
    try pipeline.runPhaseFn(
        pipeline.context,
        .validating,
        operation_id,
        "keco-create-character-animation",
        candidate,
    );
    try tmp.dir.createDirPath(std.testing.io, "packages/keco-create-character-animation");
    try tmp.dir.rename(
        "staging/0123456789abcdef0123456789abcdef",
        tmp.dir,
        "packages/keco-create-character-animation/1.0.0",
        std.testing.io,
    );
    const installed = try pipeline.revalidateInstalledFn(
        pipeline.context,
        "keco-create-character-animation",
        "1.0.0",
    );
    try std.testing.expect(installed.requires_keco_mcp);
    try std.testing.expect(installed.dependency_available);

    subject.setKecoMcpAvailable(false);
    const disconnected = try pipeline.revalidateInstalledFn(
        pipeline.context,
        "keco-create-character-animation",
        "1.0.0",
    );
    try std.testing.expect(!disconnected.dependency_available);
}

test "official pipeline performs a verified refresh on first resolve" {
    const public_key = try catalog.publicKeyFromDer(@embedFile("fixtures/skills/test-public-key.der"));
    var transport = FakeTransport{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = official_pipeline.OfficialPipeline.init(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        transport.interface(),
        public_key,
        "1.0.0",
        false,
    );
    defer subject.deinit();
    const pipeline = subject.interface();
    const candidate = try pipeline.resolveFn(
        pipeline.context,
        .install,
        "keco-create-character-animation",
    );
    try std.testing.expectEqualStrings("1.0.0", candidate.version);
    try std.testing.expect(!candidate.dependency_available);
}
