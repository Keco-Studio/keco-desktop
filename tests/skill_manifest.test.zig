const std = @import("std");
const manifest = @import("skill_manifest");

const valid =
    \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco"],"permissions":["prompt:inject","mcp:keco:write"],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
;

test "manifest accepts one closed official contract" {
    var parsed = try manifest.Manifest.parse(std.testing.allocator, valid);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("keco-create-map", parsed.id.slice());
}

test "manifest rejects unknown and duplicate JSON fields" {
    const unknown = valid[0 .. valid.len - 1] ++ ",\"extra\":true}";
    try std.testing.expectError(error.UnknownManifestField, manifest.Manifest.parse(std.testing.allocator, unknown));
    const duplicate =
        \\{"schemaVersion":1,"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco"],"permissions":[],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    ;
    try std.testing.expectError(error.DuplicateField, manifest.Manifest.parse(std.testing.allocator, duplicate));
}

test "manifest rejects unstable versions and duplicate capabilities" {
    const unstable =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0-beta","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco"],"permissions":[],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    ;
    try std.testing.expectError(error.InvalidVersion, manifest.Manifest.parse(std.testing.allocator, unstable));
    const duplicate =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco","keco"],"permissions":[],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    ;
    try std.testing.expectError(error.DuplicateCapability, manifest.Manifest.parse(std.testing.allocator, duplicate));
}

test "manifest rejects portable file collisions" {
    const source =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":[],"permissions":[],"files":{"Readme.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","README.md":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
    ;
    try std.testing.expectError(error.PortablePathCollision, manifest.Manifest.parse(std.testing.allocator, source));
}

test "manifest requires its entry digest and excludes the manifest itself" {
    const missing_entry =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":[],"permissions":[],"files":{"references/a.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    ;
    try std.testing.expectError(error.InvalidManifest, manifest.Manifest.parse(std.testing.allocator, missing_entry));
    const self_declared =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":[],"permissions":[],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","keco-skill.json":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
    ;
    try std.testing.expectError(error.InvalidManifest, manifest.Manifest.parse(std.testing.allocator, self_declared));
}

test "manifest accepts only lowercase SHA-256 digests" {
    const uppercase =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":[],"permissions":[],"files":{"SKILL.md":"sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}}
    ;
    try std.testing.expectError(error.InvalidManifest, manifest.Manifest.parse(std.testing.allocator, uppercase));
}

test "skill markdown requires exact frontmatter name field" {
    try manifest.validateSkillMarkdown("---\nname: keco-create-map\nversion: 1\n---\n", "keco-create-map");
    try std.testing.expectError(error.SkillNameMismatch,
        manifest.validateSkillMarkdown("---\nname: another-skill\n---\n", "keco-create-map"));
    try std.testing.expectError(error.InvalidSkillMarkdown,
        manifest.validateSkillMarkdown("---\ndisplayname: keco-create-map\n---\n", "keco-create-map"));
}

test "manifest rejects unknown permissions" {
    const source =
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco"],"permissions":["shell:execute"],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    ;
    try std.testing.expectError(error.UnknownPermission, manifest.Manifest.parse(std.testing.allocator, source));
}
