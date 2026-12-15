# Native Skill Installer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a separately packaged Native Agent Host that securely verifies, installs, upgrades, enables, disables, recovers, and uninstalls official Skills.

**Architecture:** Pure Zig modules validate signed catalog/package contracts and drive a journaled installer through injected network, filesystem, confirmation, and event interfaces. `KecoAgent` owns local state and communicates with the desktop shell through authenticated, length-prefixed per-user IPC; it never accepts a URL or path from the WebView.

**Tech Stack:** Zig 0.16.0, Zig standard crypto/HTTP/JSON APIs, vendored miniz 3.1.0 for in-process ZIP decompression, Native SDK 0.10.1 build/packaging.

**Spec:** `docs/superpowers/specs/2026-12-15-official-skill-installation-upgrade-design.md`

## Global Constraints

- Keep the existing WebView shell behavior unchanged until the bridge plan.
- Never run a shell/system unzip command; miniz extracts one already-validated regular entry at a time.
- Embed only the production Ed25519 public key. Test keys live under `tests/fixtures/skills/`.
- Enforce registry 4 MiB/1,000 entries; archive 32 MiB; expanded 128 MiB/2,048 files/32 MiB per file; path 512 bytes/128 bytes per segment.
- Only one mutation runs at a time. Reads remain available. Active Agent tasks pin an exact immutable version.
- No diagnostic, IPC response, or test snapshot may contain local absolute paths, full URLs, file bodies, credentials, session keys, or approval tokens.
- Preserve untracked `.worktrees/`; never stage it.
- Every implementation step begins with a failing focused test and ends with `zig build test` or the named narrower gate.

## File map

- `src/skills/types.zig`: closed IDs, permissions, MCP names, statuses, errors, and limits.
- `src/skills/manifest.zig`: strict manifest and `SKILL.md` frontmatter parsing.
- `src/skills/catalog.zig`: strict verified registry parsing, sequence replay state, and URL policy.
- `src/skills/portable_path.zig`: cross-platform archive path validation/collision keys.
- `src/skills/archive.zig`: miniz wrapper, bounded inspection, and safe extraction.
- `src/skills/verifier.zig`: SHA-256 and Ed25519 verification plus complete file-digest validation.
- `src/skills/store.zig`: user data layout, atomic JSON state, lock, version pins, and cleanup.
- `src/skills/installer.zig`: operation state machine, journal, recovery, and mutations.
- `src/agent/protocol.zig`: bounded authenticated request/response/event frames.
- `src/agent/ipc.zig`: Windows named-pipe and macOS Unix-socket transport.
- `src/agent_main.zig`: `KecoAgent` lifecycle and dispatch loop.
- `third_party/miniz/`: pinned source, header, and license.
- `tests/skill_*.test.zig`: unit and fake-I/O transaction tests.

---

### Task 1: Closed contracts, manifest parsing, and portable paths

**Files:**
- Create: `src/skills/types.zig`
- Create: `src/skills/manifest.zig`
- Create: `src/skills/portable_path.zig`
- Create: `tests/skill_manifest.test.zig`
- Create: `tests/skill_portable_path.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Produces: `SkillId.parse`, `StableVersion.parse`, `Permission.parse`, `McpServer.parse`, `Manifest.parse`, `validateSkillMarkdown`, `PortablePath.parse`, and `CollisionSet.add`.

- [ ] **Step 1: Add RED table-driven tests**

```zig
test "manifest accepts one closed official contract" {
    var parsed = try manifest.Manifest.parse(std.testing.allocator,
        \\{"schemaVersion":1,"id":"keco-create-map","displayName":"Keco Create Map","version":"1.2.0","description":"Map","entry":"SKILL.md","minRuntimeVersion":"1.0.0","requiredMcp":["keco"],"permissions":["prompt:inject","mcp:keco:write"],"files":{"SKILL.md":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("keco-create-map", parsed.id.slice());
}

test "portable collisions are platform independent" {
    var set = portable_path.CollisionSet.init(std.testing.allocator);
    defer set.deinit();
    try set.add(try portable_path.PortablePath.parse("references/Readme.md"));
    try std.testing.expectError(error.PortablePathCollision,
        set.add(try portable_path.PortablePath.parse("references/README.md")));
}
```

Cover unknown JSON fields, unknown permissions/MCPs, unstable SemVer, bad frontmatter name, traversal, backslashes, ADS, reserved devices, trailing dot/space, invalid UTF-8, NFC collisions, count and byte limits.

- [ ] **Step 2: Run and confirm RED**

Run: `zig build test`

Expected: FAIL because the modules/imports are absent.

- [ ] **Step 3: Implement strict owned types and parsers**

Use fixed enums:

```zig
pub const Permission = enum { prompt_inject, mcp_keco_read, mcp_keco_write };
pub const McpServer = enum { keco };
pub const InstalledStatus = enum { ready, disabled, update_available, missing_dependency, incompatible, failed };
pub const Limits = struct {
    pub const registry_bytes = 4 * 1024 * 1024;
    pub const registry_entries = 1000;
    pub const archive_bytes = 32 * 1024 * 1024;
    pub const expanded_bytes = 128 * 1024 * 1024;
    pub const files = 2048;
    pub const file_bytes = 32 * 1024 * 1024;
};
```

Parse with `ignore_unknown_fields = false`, reject duplicates in arrays/maps, own all retained bytes, and zero/deinit partial allocations on error. Portable collision keys combine NFC-normalized, ASCII case-folded, trailing-dot/space-trimmed segments; reject rather than rewrite an input path.

- [ ] **Step 4: Run focused and full tests**

Run: `zig build test && npm run test:static`

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/skills/types.zig src/skills/manifest.zig src/skills/portable_path.zig tests/skill_manifest.test.zig tests/skill_portable_path.test.zig
git commit -m "feat: validate official skill contracts"
```

### Task 2: Bounded in-process ZIP inspection and extraction

**Files:**
- Create: `third_party/miniz/miniz.c`
- Create: `third_party/miniz/miniz.h`
- Create: `third_party/miniz/LICENSE`
- Create: `third_party/miniz/VERSION`
- Create: `src/skills/archive.zig`
- Create: `tests/skill_archive.test.zig`
- Modify: `build.zig`
- Modify: `build.zig.zon`

**Interfaces:**
- Consumes: `PortablePath` and `Limits` from Task 1.
- Produces: `Archive.inspect(allocator, archive_bytes): !Inspection` and `Inspection.extractInto(io, destination_dir): !void`.

- [ ] **Step 1: Add RED archive tests using miniz's test writer**

```zig
test "archive rejects traversal before creating output" {
    const bytes = try fixtureZip(std.testing.allocator, &.{.{ .name = "../escape", .body = "x" }});
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(error.InvalidPackagePath,
        archive.Archive.inspect(std.testing.allocator, bytes));
}

test "archive extracts declared regular files only" {
    const bytes = try fixtureZip(std.testing.allocator, &.{
        .{ .name = "SKILL.md", .body = "---\nname: good\n---\n" },
        .{ .name = "references/a.md", .body = "a" },
    });
    var inspection = try archive.Archive.inspect(std.testing.allocator, bytes);
    defer inspection.deinit();
    try std.testing.expectEqual(@as(usize, 2), inspection.files.len);
}
```

Add cases for encrypted entries, ZIP64, links/external attributes, duplicate central-directory entries, unsupported compression, expanded overflow, file-count overflow, and portable collisions.

- [ ] **Step 2: Run and confirm RED**

Run: `zig build test`

Expected: FAIL because archive support is absent.

- [ ] **Step 3: Vendor miniz 3.1.0 and implement the wrapper**

Commit the unmodified upstream `miniz.c`, `miniz.h`, and license under `third_party/miniz/`; write the exact text `3.1.0` plus a newline to `third_party/miniz/VERSION`, and include `third_party` in `build.zig.zon` paths. Link miniz only into the Agent/archive test modules with libc. Inspect every central-directory entry first, validate all metadata and aggregate limits, and only then create the fresh staging directory. Extract each regular file to an allocated buffer bounded by 32 MiB, verify the reported extracted length, and write it through a directory handle using the validated relative segments. Create files as user-only and non-executable. Never call `extract_to_file` with an archive-controlled path.

- [ ] **Step 4: Run sanitizer-shaped Debug tests and cross-target compilation**

Run: `zig build test && zig build -Dtarget=x86_64-windows-gnu -Dplatform=windows -Doptimize=Debug && zig build -Dtarget=x86_64-macos -Dplatform=macos -Doptimize=Debug`

Expected: PASS with no external unzip process.

- [ ] **Step 5: Commit**

```bash
git add third_party/miniz build.zig build.zig.zon src/skills/archive.zig tests/skill_archive.test.zig
git commit -m "feat: safely inspect official skill archives"
```

### Task 3: Signed catalog client and complete package verifier

**Files:**
- Create: `src/skills/catalog.zig`
- Create: `src/skills/verifier.zig`
- Create: `tests/skill_catalog.test.zig`
- Create: `tests/skill_verifier.test.zig`
- Create: `tests/fixtures/skills/test-public-key.der`
- Modify: `build.zig`

**Interfaces:**
- Produces: `Catalog.parseVerified(allocator, json, signature, public_key, previous_state)`, `CatalogClient.refresh(transport)`, and `Verifier.verifyAndExtract(archive, signature, entry, staging)`.
- `Transport.get` accepts only a native-owned `OfficialUrl` created by catalog policy; it is impossible to construct from a bridge payload.

- [ ] **Step 1: Add RED signature, replay, redirect, and digest tests**

```zig
test "catalog rejects a valid older sequence" {
    const previous = catalog.State{ .sequence = 8, .digest = [_]u8{1} ** 32 };
    try std.testing.expectError(error.CatalogReplayed,
        catalog.Catalog.parseVerified(std.testing.allocator, signedSeven.json, signedSeven.sig, test_public_key, previous));
}

test "verifier rejects archive hash mismatch before extraction" {
    try std.testing.expectError(error.HashMismatch,
        verifier.verifyAndExtract(std.testing.allocator, "tampered", valid_sig, catalog_entry, fake_staging.writer()));
    try std.testing.expectEqual(@as(usize, 0), fake_staging.write_count);
}
```

Test equal-sequence/different-digest, malformed 64-byte signatures, non-HTTPS/IP/credential/port URLs, more than five redirects, wrong redirect host, manifest/catalog mismatch, and undeclared/missing file hashes.

- [ ] **Step 2: Run and confirm RED**

Run: `zig build test`

Expected: FAIL because catalog/verifier modules are absent.

- [ ] **Step 3: Implement exact-byte Ed25519 verification and official URL policy**

Verify registry bytes before JSON parsing. Hash with SHA-256 while streaming downloads to the operation file, stop at the byte limit even when `Content-Length` is absent, and compare digests in constant time. Compile the catalog base and GitHub redirect host allowlist into the Agent binary. Persist only verified catalog bytes/digest/sequence through the store interface; refresh failure returns the cached catalog separately from the error.

- [ ] **Step 4: Run tests**

Run: `zig build test && npm run test:static`

Expected: PASS; fixtures produced by the packaging plan verify, and one-byte mutations fail.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/skills/catalog.zig src/skills/verifier.zig tests/skill_catalog.test.zig tests/skill_verifier.test.zig tests/fixtures/skills/test-public-key.der
git commit -m "feat: verify signed official skill catalogs"
```

### Task 4: Durable registry, transaction state machine, and recovery

**Files:**
- Create: `src/skills/store.zig`
- Create: `src/skills/installer.zig`
- Create: `tests/skill_store.test.zig`
- Create: `tests/skill_installer.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Produces: `Store.open`, `Store.list`, `Store.pin`, `VersionPin.release`, `Installer.prepare`, `Installer.approve`, `Installer.cancel`, `Installer.setEnabled`, `Installer.uninstall`, and `Installer.recover`.
- Operation states are `queued`, `downloading`, `verifying`, `extracting`, `validating`, `awaiting_confirmation`, `committing`, `completed`, `failed`, `cancelled`, `rolled_back`.

- [ ] **Step 1: Add RED fake-filesystem transaction tests**

```zig
test "upgrade switches only after durable package and journal" {
    var rig = try TestRig.init(std.testing.allocator, .{ .installed = "1.1.0" });
    defer rig.deinit();
    const op = try rig.installer.prepare(.upgrade, "keco-create-map");
    try rig.runUntil(op, .awaiting_confirmation);
    try std.testing.expectEqualStrings("1.1.0", (try rig.store.list()).skills[0].active_version);
    try rig.installer.approve(op, rig.intentDigest(op));
    try rig.runToCompletion(op);
    try std.testing.expectEqualStrings("1.2.0", (try rig.store.list()).skills[0].active_version);
}

test "recovery abandons every precommit journal phase" {
    inline for (.{ .downloading, .verifying, .extracting, .validating, .awaiting_confirmation }) |phase| {
        var rig = try TestRig.withJournal(std.testing.allocator, phase);
        defer rig.deinit();
        try rig.installer.recover();
        try std.testing.expect(!rig.stagingExists());
        try std.testing.expectEqualStrings("1.1.0", rig.activeVersion());
    }
}
```

Add failure injection for every flush/rename/delete point, disk full, lock contention, cancel boundaries, missing MCP, runtime incompatibility, expanded permissions, pin-protected cleanup/uninstall, corrupt rollback target, and unrelated-Skill isolation.

- [ ] **Step 2: Run and confirm RED**

Run: `zig build test`

Expected: FAIL because store/installer modules are absent.

- [ ] **Step 3: Implement atomic state and journal transitions**

Resolve the platform application-data root natively. All journal paths are relative to the fixed Skill root. Write sibling temp JSON, sync file, replace, and sync parent directory where supported. Record the pre-operation registry digest before commit. Install versions beside each other, update `installed.json` last, keep current/previous/pinned versions, and never mutate a version directory. Enable revalidates hashes/dependencies/accepted digests. Uninstall rejects pins, removes registry state first, and retries orphan cleanup on startup.

- [ ] **Step 4: Run the full deterministic failure matrix**

Run: `zig build test`

Expected: PASS with no test writing outside its unique temporary directory.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/skills/store.zig src/skills/installer.zig tests/skill_store.test.zig tests/skill_installer.test.zig
git commit -m "feat: install official skills transactionally"
```

### Task 5: Authenticated Agent Host IPC and packaging

**Files:**
- Create: `src/agent/protocol.zig`
- Create: `src/agent/ipc.zig`
- Create: `src/agent_main.zig`
- Create: `tests/agent_protocol.test.zig`
- Create: `tests/agent_ipc.test.zig`
- Create: `tests/agent_host.test.zig`
- Modify: `build.zig`
- Modify: `installer/KecoStudio.iss`
- Modify: `tests/packaged-version-static.test.mjs`

**Interfaces:**
- Consumes: `Installer` and `Store` from Task 4.
- Produces: `KecoAgent`, authenticated request methods `skills.list`, `skills.refresh`, `skills.prepare_install`, `skills.prepare_upgrade`, `skills.approve`, `skills.cancel`, `skills.set_enabled`, and `skills.uninstall`.

- [ ] **Step 1: Add RED protocol and host lifecycle tests**

```zig
test "frame authentication binds id method and body" {
    const frame = try protocol.encode(std.testing.allocator, test_secret, 7, "skills.list", "{}");
    defer std.testing.allocator.free(frame);
    try std.testing.expect((try protocol.decode(std.testing.allocator, test_secret, frame)).request_id == 7);
    var tampered = try std.testing.allocator.dupe(u8, frame);
    defer std.testing.allocator.free(tampered);
    tampered[tampered.len - 1] ^= 1;
    try std.testing.expectError(error.InvalidAuthentication, protocol.decode(std.testing.allocator, test_secret, tampered));
}
```

Test 1 MiB frame rejection, duplicate request IDs, stale sessions, expired approvals, approval/manifest mismatch, socket/pipe permissions, crash during each journal phase, restart recovery before dispatch, and sanitized events.

- [ ] **Step 2: Run and confirm RED**

Run: `zig build test && npm run test:static`

Expected: FAIL because Agent protocol, executable, and installer packaging are absent.

- [ ] **Step 3: Implement per-launch authenticated IPC and Host dispatch**

Use a random 256-bit secret delivered through an inherited private handle, never argv/environment. Frames are `u32` big-endian length plus JSON envelope plus HMAC-SHA256 over request ID, method, and exact body. Windows uses a current-user-only named pipe; macOS uses a mode-`0600` Unix socket in the user application-data runtime directory. Reject a second live Host for the same profile. Run recovery before accepting requests. Map internal errors to the stable spec codes and emit only sanitized events.

Add a `KecoAgent` executable in `build.zig`, install it beside `KecoStudio`, include it in both package paths and Inno Setup, and add a build-time test proving both binaries carry the same product version.

- [ ] **Step 4: Run unit, static, and cross-target package checks**

Run: `zig build test && npm run check && zig build -Dtarget=x86_64-windows-gnu -Dplatform=windows -Doptimize=ReleaseFast && zig build -Dtarget=x86_64-macos -Dplatform=macos -Doptimize=ReleaseFast && zig build -Dtarget=aarch64-macos -Dplatform=macos -Doptimize=ReleaseFast`

Expected: PASS; package inspection finds `KecoAgent` and no session secret in process arguments or logs.

- [ ] **Step 5: Commit**

```bash
git add build.zig installer/KecoStudio.iss src/agent src/agent_main.zig tests/agent_protocol.test.zig tests/agent_ipc.test.zig tests/agent_host.test.zig tests/packaged-version-static.test.mjs
git commit -m "feat: add native agent host for official skills"
```

### Task 6: Native installer acceptance gate

**Files:**
- Create: `tests/native_skill_installer_acceptance.test.zig`
- Modify only native installer files if the acceptance test exposes a defect.

**Interfaces:**
- Produces: a test-only end-to-end Host run using signed packaging fixtures and a local fake transport.

- [ ] **Step 1: Add the end-to-end test**

Drive `refresh -> prepare_install -> approve -> completed -> pin -> prepare_upgrade -> approve -> completed -> release pin -> uninstall`, then repeat with a one-byte-tampered archive and with process termination during `committing`. Assert the active version is always either the complete old version or complete new version and every event payload passes `protocol.assertSanitized`.

- [ ] **Step 2: Run the native acceptance test**

Run: `zig build test`

Expected: PASS.

- [ ] **Step 3: Run the repository gate**

Run: `npm run check`

Expected: PASS.

- [ ] **Step 4: Inspect scope and secrets**

Run: `git diff --check && git status --short && rg -n "PRIVATE KEY|session_secret|approval_token" src tests -g '!tests/fixtures/skills/**'`

Expected: no production private key or logged secret; `.worktrees/` remains untracked and unstaged.

- [ ] **Step 5: Commit**

```bash
git add tests/native_skill_installer_acceptance.test.zig build.zig src/skills src/agent src/agent_main.zig
git commit -m "test: verify native official skill lifecycle"
```
