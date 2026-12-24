const std = @import("std");

const PlatformOption = enum {
    auto,
    null,
    macos,
    linux,
    windows,
};

const TraceOption = enum {
    off,
    events,
    runtime,
    all,
};

const WebEngineOption = enum {
    system,
    chromium,
};

const WebLayerOption = enum {
    auto,
    include,
    exclude,
};

const PackageTarget = enum {
    macos,
    windows,
    linux,
};

const default_native_sdk_path = "node_modules/@native-sdk/cli";
const app_exe_name = "KecoStudio";
const agent_exe_name = "KecoAgent";

pub fn build(b: *std.Build) void {
    const target = nativeSdkTarget(b);
    // -Doptimize is registered by hand (not the std helper) so the
    // graph can tell "unset" from "explicit": run/dev default to
    // Debug for the edit loop, while `zig build package` wraps its own
    // release-shaped exe — the same split `native dev`/`native build`
    // apply. An explicit -Doptimize (or --release) pins both roles.
    const optimize_request = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size");
    const optimize = optimizeMode(b, optimize_request, .Debug);
    const package_optimize = optimizeMode(b, optimize_request, .ReleaseFast);
    const platform_option = b.option(PlatformOption, "platform", "Desktop backend: auto, null, macos, linux, windows") orelse .auto;
    const trace_option = b.option(TraceOption, "trace", "Trace output: off, events, runtime, all") orelse .events;
    const debug_overlay = b.option(bool, "debug-overlay", "Enable debug overlay output") orelse false;
    const automation_enabled = b.option(bool, "automation", "Enable Native SDK automation artifacts") orelse false;
    const js_bridge_enabled = b.option(bool, "js-bridge", "Enable optional JavaScript bridge stubs") orelse false;
    const web_engine_override = b.option(WebEngineOption, "web-engine", "Override app.zon web engine: system, chromium");
    const web_layer_override = b.option(WebLayerOption, "web-layer", "Override app.zon webview_layer: auto, include, exclude");
    const cef_dir_override = b.option([]const u8, "cef-dir", "Override CEF root directory for Chromium builds");
    const cef_auto_install_override = b.option(bool, "cef-auto-install", "Override app.zon CEF auto-install setting");
    const package_target = b.option(PackageTarget, "package-target", "Package target: macos, windows, linux") orelse .macos;
    const native_sdk_path = b.option([]const u8, "native-sdk-path", "Path to the Native SDK framework checkout") orelse default_native_sdk_path;
    const product_version = b.option([]const u8, "product-version", "Product SemVer") orelse "0.0.0";
    const skill_public_key_hex = b.option(
        []const u8,
        "skill-public-key-hex",
        "Trusted official Skill Ed25519 public key as 64 lowercase hex characters",
    ) orelse "";
    if (skill_public_key_hex.len != 0 and !validLowerHexBytes(skill_public_key_hex, 32)) {
        @panic("-Dskill-public-key-hex must be empty or exactly 64 lowercase hex characters");
    }
    const parsed_product_version = std.SemanticVersion.parse(product_version) catch {
        @panic("-Dproduct-version must be stable SemVer without a leading v");
    };
    if (parsed_product_version.pre != null or parsed_product_version.build != null) {
        @panic("-Dproduct-version must be stable SemVer without prerelease or build metadata");
    }
    const package_optimize_name = @tagName(package_optimize);
    const selected_platform: PlatformOption = switch (platform_option) {
        .auto => if (target.result.os.tag == .macos) .macos else if (target.result.os.tag == .linux) .linux else if (target.result.os.tag == .windows) .windows else .null,
        else => platform_option,
    };
    if (selected_platform == .macos and target.result.os.tag != .macos) {
        @panic("-Dplatform=macos requires a macOS target");
    }
    if (selected_platform == .linux and target.result.os.tag != .linux) {
        @panic("-Dplatform=linux requires a Linux target");
    }
    if (selected_platform == .windows and target.result.os.tag != .windows) {
        @panic("-Dplatform=windows requires a Windows target");
    }
    const app_config = appManifestBuildConfig(b);
    const web_engine = web_engine_override orelse app_config.web_engine;
    if (app_config.updates_enabled and selected_platform == .macos and web_engine == .chromium) {
        @panic("\nnative updates currently require the system macOS host; use web_engine = \"system\" or remove the updates block\n");
    }
    const cef_dir = cef_dir_override orelse defaultCefDir(selected_platform, app_config.cef_dir);
    const cef_auto_install = cef_auto_install_override orelse app_config.cef_auto_install;
    if (web_engine == .chromium and selected_platform != .macos) {
        @panic("-Dweb-engine=chromium currently requires -Dplatform=macos");
    }
    const web_layer = resolveWebLayer(app_config, web_engine, web_layer_override);

    const native_sdk_mod = nativeSdkModule(b, target, optimize, native_sdk_path);
    const relational_migrations_source = if (app_config.relational_capability)
        sqliteMigrationsSource(b, native_sdk_path)
    else
        nativeSdkPath(b, native_sdk_path, "src/app_runner/no_migrations.zig");
    const options = b.addOptions();
    options.addOption([]const u8, "platform", switch (selected_platform) {
        .auto => unreachable,
        .null => "null",
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
    });
    options.addOption([]const u8, "trace", @tagName(trace_option));
    options.addOption([]const u8, "web_engine", @tagName(web_engine));
    options.addOption(bool, "debug_overlay", debug_overlay);
    options.addOption(bool, "automation", automation_enabled);
    options.addOption(bool, "js_bridge", js_bridge_enabled);
    options.addOption(bool, "web_layer", web_layer);
    options.addOption([]const u8, "supabase_anon_key", b.option([]const u8, "supabase-anon-key", "Public Supabase anon key for desktop PKCE exchange") orelse "");
    options.addOption([]const u8, "product_version", product_version);
    options.addOption([]const u8, "skill_public_key_hex", skill_public_key_hex);
    options.addOption([]const u8, "skill_runtime_version", "1.0.0");
    options.addOption([]const u8, "web_commit", b.option([]const u8, "web-commit", "Keco Studio web commit") orelse "development");
    options.addOption([]const u8, "release_id", b.option([]const u8, "release-id", "Unified release correlation ID") orelse "development");
    options.addOption(bool, "agent_test_data_path", false);
    const options_mod = options.createModule();

    const runner_mod = localModule(b, target, optimize, "src/runner.zig");
    runner_mod.addImport("native_sdk", native_sdk_mod);
    runner_mod.addImport("build_options", options_mod);
    runner_mod.addImport("app_manifest_zon", appManifestModule(b));
    const migrations_mod = b.createModule(.{ .root_source_file = relational_migrations_source, .target = target, .optimize = optimize });
    migrations_mod.addImport("native_sdk", native_sdk_mod);
    runner_mod.addImport("relational_migrations", migrations_mod);

    const agent_status_mod = localModule(b, target, optimize, "src/agent_status.zig");
    const skill_bridge_mod = localModule(b, target, optimize, "src/skill_bridge.zig");
    const app_oauth_mod = localModule(b, target, optimize, "src/oauth.zig");
    const app_mcp_oauth_mod = localModule(b, target, optimize, "src/mcp/oauth.zig");
    app_mcp_oauth_mod.addImport("oauth", app_oauth_mod);
    const app_mcp_credentials_mod = localModule(b, target, optimize, "src/mcp/credentials.zig");
    const app_mcp_bridge_mod = localModule(b, target, optimize, "src/mcp_bridge.zig");
    app_mcp_bridge_mod.addImport("mcp_credentials", app_mcp_credentials_mod);
    const app_mod = localModule(b, target, optimize, "src/main.zig");
    app_mod.addImport("native_sdk", native_sdk_mod);
    app_mod.addImport("runner", runner_mod);
    app_mod.addImport("build_options", options_mod);
    app_mod.addImport("agent_supervisor", agentSupervisorModule(b, target, optimize));
    app_mod.addImport("agent_status", agent_status_mod);
    app_mod.addImport("skill_bridge", skill_bridge_mod);
    app_mod.addImport("oauth", app_oauth_mod);
    app_mod.addImport("mcp_bridge", app_mcp_bridge_mod);
    app_mod.addImport("mcp_credentials", app_mcp_credentials_mod);
    app_mod.addImport("mcp_oauth", app_mcp_oauth_mod);
    linkAgentBackendSystemDependencies(app_mod, target);
    if (app_config.sqlite_capability) addSqliteEngine(b, app_mod, native_sdk_path);
    addMacosInfoPlist(b, app_mod, target, app_config, product_version);
    const exe = b.addExecutable(.{
        .name = app_exe_name,
        .root_module = app_mod,
        // Zig 0.16.0's self-hosted x86_64 backend (the Debug default)
        // miscompiles the SysV C calling convention for the long
        // mixed-argument signatures the platform hosts use, shifting
        // stack-passed pointers by one slot (a Debug dev run on
        // x86_64 Linux crashes creating its first shell view). Force
        // LLVM there, mirroring the Native SDK build graph; Release
        // modes already use LLVM, so only Debug changes.
        .use_llvm = useLlvmWorkaround(target),
    });
    // Windows subsystem posture (mirrors the Native SDK build graph):
    // release-shaped exes are GUI-subsystem so the app never flashes a
    // console behind its window; Debug keeps the console for dev logs.
    // Redirected logging still works on GUI exes - only console
    // AUTO-allocation is subsystem-gated.
    if (target.result.os.tag == .windows and optimize != .Debug) {
        exe.subsystem = .windows;
    }
    if (target.result.os.tag == .windows) {
        exe.win32_manifest = nativeSdkPath(b, native_sdk_path, "assets/native-sdk.manifest");
    }
    linkPlatform(b, target, app_mod, exe, selected_platform, web_engine, web_layer, native_sdk_path, cef_dir, cef_auto_install);
    b.installArtifact(exe);

    const agent_exe = addAgentExecutable(b, target, optimize, options_mod, native_sdk_path);
    b.installArtifact(agent_exe);
    const agent_step = b.step("agent", "Build the native Agent Host");
    agent_step.dependOn(&agent_exe.step);

    const run = b.addRunArtifact(exe);
    const stage_run_agent = b.addSystemCommand(&.{
        "node",
        "scripts/stage-agent-package.mjs",
        "--run-sibling",
        @tagName(target.result.os.tag),
    });
    stage_run_agent.addFileArg(exe.getEmittedBin());
    stage_run_agent.addFileArg(agent_exe.getEmittedBin());
    run.step.dependOn(&stage_run_agent.step);
    addCefRuntimeRunFiles(b, target, run, exe, web_engine, cef_dir);
    addWebView2RuntimeRunFiles(b, target, run, web_engine, web_layer, native_sdk_path);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run.step);

    // `zig build package` wraps its own exe: release-shaped by default
    // (ReleaseFast, GUI subsystem on Windows) so the packaged artifact
    // is never a Debug console binary just because the dev loop
    // defaults to Debug. When -Doptimize/--release pinned one mode for
    // everything, the roles agree and the dev exe is reused as-is.
    const package_exe = if (package_optimize == optimize) exe else pkg: {
        const package_sdk_mod = nativeSdkModule(b, target, package_optimize, native_sdk_path);
        const package_runner_mod = localModule(b, target, package_optimize, "src/runner.zig");
        package_runner_mod.addImport("native_sdk", package_sdk_mod);
        package_runner_mod.addImport("build_options", options_mod);
        package_runner_mod.addImport("app_manifest_zon", appManifestModule(b));
        const package_migrations_mod = b.createModule(.{ .root_source_file = relational_migrations_source, .target = target, .optimize = package_optimize });
        package_migrations_mod.addImport("native_sdk", package_sdk_mod);
        package_runner_mod.addImport("relational_migrations", package_migrations_mod);
        const package_app_mod = localModule(b, target, package_optimize, "src/main.zig");
        package_app_mod.addImport("native_sdk", package_sdk_mod);
        package_app_mod.addImport("runner", package_runner_mod);
        package_app_mod.addImport("build_options", options_mod);
        package_app_mod.addImport("agent_supervisor", agentSupervisorModule(b, target, package_optimize));
        package_app_mod.addImport("agent_status", localModule(b, target, package_optimize, "src/agent_status.zig"));
        package_app_mod.addImport("skill_bridge", localModule(b, target, package_optimize, "src/skill_bridge.zig"));
        linkAgentBackendSystemDependencies(package_app_mod, target);
        if (app_config.sqlite_capability) addSqliteEngine(b, package_app_mod, native_sdk_path);
        addMacosInfoPlist(b, package_app_mod, target, app_config, product_version);
        const built = b.addExecutable(.{
            .name = app_exe_name,
            .root_module = package_app_mod,
            // Same self-hosted x86_64 workaround as the dev exe above
            // (only reachable when -Doptimize pins Debug for both roles).
            .use_llvm = useLlvmWorkaround(target),
        });
        // Same subsystem posture as the dev exe above, keyed on this
        // exe's own mode: release-shaped Windows exes are GUI-subsystem.
        if (target.result.os.tag == .windows and package_optimize != .Debug) {
            built.subsystem = .windows;
        }
        if (target.result.os.tag == .windows) {
            built.win32_manifest = nativeSdkPath(b, native_sdk_path, "assets/native-sdk.manifest");
        }
        linkPlatform(b, target, package_app_mod, built, selected_platform, web_engine, web_layer, native_sdk_path, cef_dir, cef_auto_install);
        break :pkg built;
    };

    const package_agent_exe = if (package_optimize == optimize)
        agent_exe
    else
        addAgentExecutable(b, target, package_optimize, options_mod, native_sdk_path);
    const package_output = b.fmt("zig-out/package/{s}-{s}-{s}-{s}{s}", .{
        app_exe_name,
        product_version,
        @tagName(package_target),
        package_optimize_name,
        packageSuffix(package_target),
    });

    const package = b.addSystemCommand(&.{
        "native",
        "package",
        "--target",
        @tagName(package_target),
        "--manifest",
        "app.json",
        "--optimize",
        package_optimize_name,
        "--output",
        package_output,
        "--binary",
    });
    // The CLI resolves SDK-owned package inputs (the vendored WebView2
    // loader) from the framework root; a PATH-resolved `native` could
    // belong to a different checkout than the one this build compiled
    // against, so hand the same root over explicitly.
    package.setEnvironmentVariable("NATIVE_SDK_PATH", b.pathFromRoot(native_sdk_path));
    package.addFileArg(package_exe.getEmittedBin());
    package.addArgs(&.{ "--web-engine", @tagName(web_engine), "--cef-dir", cef_dir });
    // Forward the RESOLVED web-layer decision, never the raw inputs:
    // this graph already decided web vs native-only for the exe it is
    // packaging (app.zon declarations plus -Dweb-layer/-Dweb-engine),
    // and the CLI re-inferring from app.zon alone would miss a
    // flag-driven override. Handing over the decision itself makes
    // exe/package agreement structural.
    package.addArgs(&.{ "--web-layer", if (web_layer) "include" else "exclude" });
    if (cef_auto_install) package.addArg("--cef-auto-install");
    if (app_config.updates_enabled and package_target == .macos and b.graph.host.result.os.tag == .macos) package.addArg("--update-archive");
    package.step.dependOn(&package_exe.step);
    const package_step = b.step("package", "Create a local package artifact");
    if (package_target == .windows or package_target == .macos) {
        const stage_agent = b.addSystemCommand(&.{
            "node",
            "scripts/stage-agent-package.mjs",
            @tagName(package_target),
            package_output,
        });
        stage_agent.addFileArg(package_agent_exe.getEmittedBin());
        stage_agent.step.dependOn(&package.step);
        package_step.dependOn(&stage_agent.step);
    } else {
        package_step.dependOn(&package.step);
    }

    // This target runs Keco Desktop's own unit suites below. The Native SDK
    // owns its framework test graph; importing its test root here would also
    // pull framework-only platform helpers into every app release build.
    const test_step = b.step("test", "Run tests");

    const oauth_mod = localModule(b, target, optimize, "src/oauth.zig");
    const oauth_tests_mod = localModule(b, target, optimize, "tests/oauth.test.zig");
    oauth_tests_mod.addImport("oauth", oauth_mod);
    const oauth_tests = b.addTest(.{ .root_module = oauth_tests_mod });
    test_step.dependOn(&b.addRunArtifact(oauth_tests).step);

    const mcp_oauth_mod = localModule(b, target, optimize, "src/mcp/oauth.zig");
    mcp_oauth_mod.addImport("oauth", oauth_mod);
    const mcp_oauth_tests_mod = localModule(b, target, optimize, "tests/mcp_oauth.test.zig");
    mcp_oauth_tests_mod.addImport("mcp_oauth", mcp_oauth_mod);
    mcp_oauth_tests_mod.addImport("oauth", oauth_mod);
    const mcp_oauth_tests = b.addTest(.{ .root_module = mcp_oauth_tests_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_oauth_tests).step);

    const mcp_credentials_mod = localModule(b, target, optimize, "src/mcp/credentials.zig");
    const mcp_credentials_tests_mod = localModule(b, target, optimize, "tests/mcp_credentials.test.zig");
    mcp_credentials_tests_mod.addImport("mcp_credentials", mcp_credentials_mod);
    const mcp_credentials_tests = b.addTest(.{ .root_module = mcp_credentials_tests_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_credentials_tests).step);

    const mcp_bridge_mod = localModule(b, target, optimize, "src/mcp_bridge.zig");
    mcp_bridge_mod.addImport("mcp_credentials", mcp_credentials_mod);
    const mcp_bridge_tests_mod = localModule(b, target, optimize, "tests/mcp_bridge.test.zig");
    mcp_bridge_tests_mod.addImport("mcp_bridge", mcp_bridge_mod);
    mcp_bridge_tests_mod.addImport("mcp_credentials", mcp_credentials_mod);
    const mcp_bridge_tests = b.addTest(.{ .root_module = mcp_bridge_tests_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_bridge_tests).step);

    const mcp_client_mod = localModule(b, target, optimize, "src/mcp/client.zig");
    const mcp_client_tests_mod = localModule(b, target, optimize, "tests/mcp_client.test.zig");
    mcp_client_tests_mod.addImport("mcp_client", mcp_client_mod);
    const mcp_client_tests = b.addTest(.{ .root_module = mcp_client_tests_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_client_tests).step);

    const mcp_state_mod = localModule(b, target, optimize, "src/agent/mcp_state.zig");
    mcp_state_mod.addImport("mcp_client", mcp_client_mod);
    const mcp_state_tests_mod = localModule(b, target, optimize, "tests/mcp_state.test.zig");
    mcp_state_tests_mod.addImport("mcp_client", mcp_client_mod);
    mcp_state_tests_mod.addImport("mcp_state", mcp_state_mod);
    const mcp_state_tests = b.addTest(.{ .root_module = mcp_state_tests_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_state_tests).step);

    const url_policy_mod = localModule(b, target, optimize, "src/url_policy.zig");
    const url_policy_tests_mod = localModule(b, target, optimize, "tests/url_policy.test.zig");
    url_policy_tests_mod.addImport("url_policy", url_policy_mod);
    const url_policy_tests = b.addTest(.{ .root_module = url_policy_tests_mod });
    test_step.dependOn(&b.addRunArtifact(url_policy_tests).step);

    const file_transfer_mod = localModule(b, target, optimize, "src/file_transfer.zig");
    const file_transfer_tests_mod = localModule(b, target, optimize, "tests/file_transfer.test.zig");
    file_transfer_tests_mod.addImport("file_transfer", file_transfer_mod);
    const file_transfer_tests = b.addTest(.{ .root_module = file_transfer_tests_mod });
    test_step.dependOn(&b.addRunArtifact(file_transfer_tests).step);

    const ai_credentials_mod = localModule(b, target, optimize, "src/ai_credentials.zig");
    const ai_credentials_tests_mod = localModule(b, target, optimize, "tests/ai_credentials.test.zig");
    ai_credentials_tests_mod.addImport("ai_credentials", ai_credentials_mod);
    const ai_credentials_tests = b.addTest(.{ .root_module = ai_credentials_tests_mod });
    test_step.dependOn(&b.addRunArtifact(ai_credentials_tests).step);

    const runtime_info_mod = localModule(b, target, optimize, "src/runtime_info.zig");
    const runtime_info_tests_mod = localModule(b, target, optimize, "tests/runtime_info.test.zig");
    runtime_info_tests_mod.addImport("runtime_info", runtime_info_mod);
    const runtime_info_tests = b.addTest(.{ .root_module = runtime_info_tests_mod });
    test_step.dependOn(&b.addRunArtifact(runtime_info_tests).step);

    const skill_types_mod = localModule(b, target, optimize, "src/skills/types.zig");
    const skill_trusted_key_mod = localModule(b, target, optimize, "src/skills/trusted_key.zig");
    const skill_trusted_key_tests_mod = localModule(b, target, optimize, "tests/skill_trusted_key.test.zig");
    skill_trusted_key_tests_mod.addImport("trusted_key", skill_trusted_key_mod);
    const skill_trusted_key_tests = b.addTest(.{ .root_module = skill_trusted_key_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_trusted_key_tests).step);
    const skill_path_mod = localModule(b, target, optimize, "src/skills/portable_path.zig");
    skill_path_mod.addImport("types", skill_types_mod);
    const skill_manifest_mod = localModule(b, target, optimize, "src/skills/manifest.zig");
    skill_manifest_mod.addImport("types", skill_types_mod);
    skill_manifest_mod.addImport("portable_path", skill_path_mod);
    const skill_manifest_tests_mod = localModule(b, target, optimize, "tests/skill_manifest.test.zig");
    skill_manifest_tests_mod.addImport("skill_manifest", skill_manifest_mod);
    const skill_manifest_tests = b.addTest(.{ .root_module = skill_manifest_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_manifest_tests).step);

    const skill_path_tests_mod = localModule(b, target, optimize, "tests/skill_portable_path.test.zig");
    skill_path_tests_mod.addImport("portable_path", skill_path_mod);
    const skill_path_tests = b.addTest(.{ .root_module = skill_path_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_path_tests).step);

    const skill_archive_mod = localModule(b, target, optimize, "src/skills/archive.zig");
    skill_archive_mod.addImport("types", skill_types_mod);
    skill_archive_mod.addImport("portable_path", skill_path_mod);
    skill_archive_mod.addIncludePath(b.path("third_party/miniz"));
    skill_archive_mod.link_libc = true;
    const skill_archive_tests_mod = localModule(b, target, optimize, "tests/skill_archive.test.zig");
    skill_archive_tests_mod.addImport("archive", skill_archive_mod);
    skill_archive_tests_mod.addIncludePath(b.path("third_party/miniz"));
    skill_archive_tests_mod.addCSourceFile(.{ .file = b.path("third_party/miniz/miniz.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    skill_archive_tests_mod.addCSourceFile(.{ .file = b.path("src/skills/miniz_bridge.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME", "-DKECO_MINIZ_TEST_WRITER" } });
    skill_archive_tests_mod.link_libc = true;
    const skill_archive_tests = b.addTest(.{ .root_module = skill_archive_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_archive_tests).step);

    const skill_catalog_mod = localModule(b, target, optimize, "src/skills/catalog.zig");
    skill_catalog_mod.addImport("types", skill_types_mod);
    const skill_catalog_tests_mod = localModule(b, target, optimize, "tests/skill_catalog.test.zig");
    skill_catalog_tests_mod.addImport("catalog", skill_catalog_mod);
    const skill_catalog_tests = b.addTest(.{ .root_module = skill_catalog_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_catalog_tests).step);

    const skill_http_transport_mod = localModule(b, target, optimize, "src/skills/http_transport.zig");
    skill_http_transport_mod.addImport("catalog", skill_catalog_mod);
    const skill_http_transport_tests_mod = localModule(b, target, optimize, "tests/skill_http_transport.test.zig");
    skill_http_transport_tests_mod.addImport("catalog", skill_catalog_mod);
    skill_http_transport_tests_mod.addImport("http_transport", skill_http_transport_mod);
    const skill_http_transport_tests = b.addTest(.{ .root_module = skill_http_transport_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_http_transport_tests).step);

    const skill_verifier_mod = localModule(b, target, optimize, "src/skills/verifier.zig");
    skill_verifier_mod.addImport("archive", skill_archive_mod);
    skill_verifier_mod.addImport("catalog", skill_catalog_mod);
    skill_verifier_mod.addImport("manifest", skill_manifest_mod);
    skill_verifier_mod.addImport("types", skill_types_mod);
    const skill_verifier_tests_mod = localModule(b, target, optimize, "tests/skill_verifier.test.zig");
    skill_verifier_tests_mod.addImport("verifier", skill_verifier_mod);
    skill_verifier_tests_mod.addImport("catalog", skill_catalog_mod);
    skill_verifier_tests_mod.addImport("types", skill_types_mod);
    skill_verifier_tests_mod.addIncludePath(b.path("third_party/miniz"));
    skill_verifier_tests_mod.addCSourceFile(.{ .file = b.path("third_party/miniz/miniz.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    skill_verifier_tests_mod.addCSourceFile(.{ .file = b.path("src/skills/miniz_bridge.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME", "-DKECO_MINIZ_TEST_WRITER" } });
    skill_verifier_tests_mod.link_libc = true;
    const skill_verifier_tests = b.addTest(.{ .root_module = skill_verifier_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_verifier_tests).step);

    const skill_store_mod = localModule(b, target, optimize, "src/skills/store.zig");
    skill_store_mod.addImport("types", skill_types_mod);
    const skill_store_tests_mod = localModule(b, target, optimize, "tests/skill_store.test.zig");
    skill_store_tests_mod.addImport("store", skill_store_mod);
    skill_store_tests_mod.addImport("types", skill_types_mod);
    const skill_store_tests = b.addTest(.{ .root_module = skill_store_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_store_tests).step);

    const skill_installer_mod = localModule(b, target, optimize, "src/skills/installer.zig");
    skill_installer_mod.addImport("store", skill_store_mod);
    skill_installer_mod.addImport("types", skill_types_mod);
    const skill_installer_tests_mod = localModule(b, target, optimize, "tests/skill_installer.test.zig");
    skill_installer_tests_mod.addImport("installer", skill_installer_mod);
    skill_installer_tests_mod.addImport("store", skill_store_mod);
    const skill_installer_tests = b.addTest(.{ .root_module = skill_installer_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_installer_tests).step);

    const official_skill_pipeline_mod = localModule(b, target, optimize, "src/skills/official_pipeline.zig");
    official_skill_pipeline_mod.addImport("catalog", skill_catalog_mod);
    official_skill_pipeline_mod.addImport("installer", skill_installer_mod);
    official_skill_pipeline_mod.addImport("store", skill_store_mod);
    official_skill_pipeline_mod.addImport("types", skill_types_mod);
    official_skill_pipeline_mod.addImport("verifier", skill_verifier_mod);
    const official_skill_pipeline_tests_mod = localModule(b, target, optimize, "tests/official_skill_pipeline.test.zig");
    official_skill_pipeline_tests_mod.addImport("catalog", skill_catalog_mod);
    official_skill_pipeline_tests_mod.addImport("installer", skill_installer_mod);
    official_skill_pipeline_tests_mod.addImport("official_pipeline", official_skill_pipeline_mod);
    official_skill_pipeline_tests_mod.addIncludePath(b.path("third_party/miniz"));
    official_skill_pipeline_tests_mod.addCSourceFile(.{ .file = b.path("third_party/miniz/miniz.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    official_skill_pipeline_tests_mod.addCSourceFile(.{ .file = b.path("src/skills/miniz_bridge.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    official_skill_pipeline_tests_mod.link_libc = true;
    const official_skill_pipeline_tests = b.addTest(.{ .root_module = official_skill_pipeline_tests_mod });
    test_step.dependOn(&b.addRunArtifact(official_skill_pipeline_tests).step);

    const agent_protocol_mod = localModule(b, target, optimize, "src/agent/protocol.zig");
    const agent_protocol_tests_mod = localModule(b, target, optimize, "tests/agent_protocol.test.zig");
    agent_protocol_tests_mod.addImport("protocol", agent_protocol_mod);
    const agent_protocol_tests = b.addTest(.{ .root_module = agent_protocol_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_protocol_tests).step);

    const agent_client_mod = localModule(b, target, optimize, "src/agent_client.zig");
    agent_client_mod.addImport("protocol", agent_protocol_mod);
    const agent_client_tests_mod = localModule(b, target, optimize, "tests/agent_client.test.zig");
    agent_client_tests_mod.addImport("agent_client", agent_client_mod);
    agent_client_tests_mod.addImport("protocol", agent_protocol_mod);
    const agent_client_tests = b.addTest(.{ .root_module = agent_client_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_client_tests).step);

    const agent_status_tests_mod = localModule(b, target, optimize, "tests/agent_status.test.zig");
    agent_status_tests_mod.addImport("agent_status", agent_status_mod);
    const agent_status_tests = b.addTest(.{ .root_module = agent_status_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_status_tests).step);

    const skill_bridge_tests_mod = localModule(b, target, optimize, "tests/skill_bridge.test.zig");
    skill_bridge_tests_mod.addImport("skill_bridge", skill_bridge_mod);
    const skill_bridge_tests = b.addTest(.{ .root_module = skill_bridge_tests_mod });
    test_step.dependOn(&b.addRunArtifact(skill_bridge_tests).step);

    const agent_supervisor_mod = localModule(b, target, optimize, "src/agent_supervisor.zig");
    agent_supervisor_mod.addImport("agent_client", agent_client_mod);
    agent_supervisor_mod.addImport("protocol", agent_protocol_mod);
    const agent_supervisor_ipc_mod = localModule(b, target, optimize, "src/agent/ipc.zig");
    agent_supervisor_ipc_mod.addImport("agent_client", agent_client_mod);
    agent_supervisor_ipc_mod.addImport("protocol", agent_protocol_mod);
    agent_supervisor_mod.addImport("ipc", agent_supervisor_ipc_mod);
    const agent_supervisor_data_path_mod = localModule(b, target, optimize, "src/agent/data_path.zig");
    agent_supervisor_mod.addImport("data_path", agent_supervisor_data_path_mod);
    const agent_supervisor_tests_mod = localModule(b, target, optimize, "tests/agent_supervisor.test.zig");
    agent_supervisor_tests_mod.addImport("agent_supervisor", agent_supervisor_mod);
    agent_supervisor_tests_mod.addImport("agent_client", agent_client_mod);
    agent_supervisor_tests_mod.addImport("protocol", agent_protocol_mod);
    const agent_supervisor_tests = b.addTest(.{ .root_module = agent_supervisor_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_supervisor_tests).step);

    const agent_host_mod = localModule(b, target, optimize, "src/agent/host.zig");
    agent_host_mod.addImport("protocol", agent_protocol_mod);
    const agent_host_tests_mod = localModule(b, target, optimize, "tests/agent_host.test.zig");
    agent_host_tests_mod.addImport("host", agent_host_mod);
    agent_host_tests_mod.addImport("protocol", agent_protocol_mod);
    const agent_host_tests = b.addTest(.{ .root_module = agent_host_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_host_tests).step);

    const agent_ipc_mod = localModule(b, target, optimize, "src/agent/ipc.zig");
    agent_ipc_mod.addImport("protocol", agent_protocol_mod);
    agent_ipc_mod.addImport("agent_client", agent_client_mod);
    const agent_ipc_tests_mod = localModule(b, target, optimize, "tests/agent_ipc.test.zig");
    agent_ipc_tests_mod.addImport("ipc", agent_ipc_mod);
    agent_ipc_tests_mod.addImport("protocol", agent_protocol_mod);
    const agent_ipc_tests = b.addTest(.{ .root_module = agent_ipc_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_ipc_tests).step);

    const agent_data_path_mod = localModule(b, target, optimize, "src/agent/data_path.zig");
    const agent_data_path_tests_mod = localModule(b, target, optimize, "tests/agent_data_path.test.zig");
    agent_data_path_tests_mod.link_libc = true;
    agent_data_path_tests_mod.addImport("data_path", agent_data_path_mod);
    const agent_data_path_tests = b.addTest(.{ .root_module = agent_data_path_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_data_path_tests).step);

    const agent_service_mod = localModule(b, target, optimize, "src/agent/service.zig");
    agent_service_mod.addImport("host", agent_host_mod);
    agent_service_mod.addImport("installer", skill_installer_mod);
    agent_service_mod.addImport("mcp_client", mcp_client_mod);
    agent_service_mod.addImport("mcp_state", mcp_state_mod);
    agent_service_mod.addImport("store", skill_store_mod);
    const agent_service_tests_mod = localModule(b, target, optimize, "tests/agent_service.test.zig");
    agent_service_tests_mod.addImport("service", agent_service_mod);
    agent_service_tests_mod.addImport("host", agent_host_mod);
    agent_service_tests_mod.addImport("installer", skill_installer_mod);
    agent_service_tests_mod.addImport("mcp_client", mcp_client_mod);
    agent_service_tests_mod.addImport("store", skill_store_mod);
    const agent_service_tests = b.addTest(.{ .root_module = agent_service_tests_mod });
    test_step.dependOn(&b.addRunArtifact(agent_service_tests).step);

    const native_installer_acceptance_mod = localModule(b, target, optimize, "tests/native_skill_installer_acceptance.test.zig");
    native_installer_acceptance_mod.addImport("archive", skill_archive_mod);
    native_installer_acceptance_mod.addImport("catalog", skill_catalog_mod);
    native_installer_acceptance_mod.addImport("host", agent_host_mod);
    native_installer_acceptance_mod.addImport("installer", skill_installer_mod);
    native_installer_acceptance_mod.addImport("protocol", agent_protocol_mod);
    native_installer_acceptance_mod.addImport("service", agent_service_mod);
    native_installer_acceptance_mod.addImport("store", skill_store_mod);
    native_installer_acceptance_mod.addImport("types", skill_types_mod);
    native_installer_acceptance_mod.addImport("verifier", skill_verifier_mod);
    native_installer_acceptance_mod.addIncludePath(b.path("third_party/miniz"));
    native_installer_acceptance_mod.addCSourceFile(.{ .file = b.path("third_party/miniz/miniz.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    native_installer_acceptance_mod.addCSourceFile(.{ .file = b.path("src/skills/miniz_bridge.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME", "-DKECO_MINIZ_TEST_WRITER" } });
    native_installer_acceptance_mod.link_libc = true;
    const native_installer_acceptance = b.addTest(.{ .root_module = native_installer_acceptance_mod });
    test_step.dependOn(&b.addRunArtifact(native_installer_acceptance).step);

    const agent_lifecycle_acceptance_mod = localModule(b, target, optimize, "tests/agent_lifecycle_acceptance.test.zig");
    agent_lifecycle_acceptance_mod.addImport("agent_client", agent_client_mod);
    agent_lifecycle_acceptance_mod.addImport("agent_supervisor", agent_supervisor_mod);
    agent_lifecycle_acceptance_mod.addImport("host", agent_host_mod);
    agent_lifecycle_acceptance_mod.addImport("ipc", agent_supervisor_ipc_mod);
    agent_lifecycle_acceptance_mod.addImport("protocol", agent_protocol_mod);
    const agent_lifecycle_acceptance = b.addTest(.{ .root_module = agent_lifecycle_acceptance_mod });
    test_step.dependOn(&b.addRunArtifact(agent_lifecycle_acceptance).step);

    const process_test_options = b.addOptions();
    process_test_options.addOption([]const u8, "product_version", "0.0.0-test");
    process_test_options.addOption([]const u8, "skill_public_key_hex", "");
    process_test_options.addOption([]const u8, "skill_runtime_version", "1.0.0");
    process_test_options.addOption(bool, "agent_test_data_path", true);
    const process_test_agent = addAgentExecutable(
        b,
        target,
        optimize,
        process_test_options.createModule(),
        native_sdk_path,
    );
    const agent_process_acceptance_mod = localModule(
        b,
        target,
        optimize,
        "tests/agent_process_lifecycle_acceptance.test.zig",
    );
    agent_process_acceptance_mod.addImport("agent_client", agent_client_mod);
    agent_process_acceptance_mod.addImport("agent_supervisor", agent_supervisor_mod);
    if (target.result.os.tag == .windows) {
        agent_process_acceptance_mod.linkSystemLibrary("ole32", .{});
        agent_process_acceptance_mod.linkSystemLibrary("shell32", .{});
    } else {
        agent_process_acceptance_mod.link_libc = true;
    }
    const agent_process_acceptance = b.addTest(.{ .root_module = agent_process_acceptance_mod });
    const stage_process_test_agent = b.addSystemCommand(&.{
        "node",
        "scripts/stage-agent-package.mjs",
        "--run-sibling",
        @tagName(target.result.os.tag),
    });
    stage_process_test_agent.addFileArg(agent_process_acceptance.getEmittedBin());
    stage_process_test_agent.addFileArg(process_test_agent.getEmittedBin());
    const run_agent_process_acceptance = b.addRunArtifact(agent_process_acceptance);
    run_agent_process_acceptance.step.dependOn(&stage_process_test_agent.step);
    test_step.dependOn(&run_agent_process_acceptance.step);
}

fn agentSupervisorModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const protocol_mod = localModule(b, target, optimize, "src/agent/protocol.zig");
    const client_mod = localModule(b, target, optimize, "src/agent_client.zig");
    client_mod.addImport("protocol", protocol_mod);
    const ipc_mod = localModule(b, target, optimize, "src/agent/ipc.zig");
    ipc_mod.addImport("agent_client", client_mod);
    ipc_mod.addImport("protocol", protocol_mod);
    const data_path_mod = localModule(b, target, optimize, "src/agent/data_path.zig");
    const supervisor_mod = localModule(b, target, optimize, "src/agent_supervisor.zig");
    supervisor_mod.addImport("agent_client", client_mod);
    supervisor_mod.addImport("data_path", data_path_mod);
    supervisor_mod.addImport("ipc", ipc_mod);
    supervisor_mod.addImport("protocol", protocol_mod);
    return supervisor_mod;
}

fn linkAgentBackendSystemDependencies(
    app_mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
) void {
    if (target.result.os.tag == .windows) {
        app_mod.linkSystemLibrary("ole32", .{});
        app_mod.linkSystemLibrary("shell32", .{});
    } else {
        app_mod.link_libc = true;
    }
}

fn addAgentExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options_mod: *std.Build.Module,
    native_sdk_path: []const u8,
) *std.Build.Step.Compile {
    const protocol_mod = localModule(b, target, optimize, "src/agent/protocol.zig");
    const data_path_mod = localModule(b, target, optimize, "src/agent/data_path.zig");
    const host_mod = localModule(b, target, optimize, "src/agent/host.zig");
    host_mod.addImport("protocol", protocol_mod);
    const ipc_mod = localModule(b, target, optimize, "src/agent/ipc.zig");
    ipc_mod.addImport("protocol", protocol_mod);
    const client_mod = localModule(b, target, optimize, "src/agent_client.zig");
    client_mod.addImport("protocol", protocol_mod);
    ipc_mod.addImport("agent_client", client_mod);
    const types_mod = localModule(b, target, optimize, "src/skills/types.zig");
    const trusted_key_mod = localModule(b, target, optimize, "src/skills/trusted_key.zig");
    const path_mod = localModule(b, target, optimize, "src/skills/portable_path.zig");
    path_mod.addImport("types", types_mod);
    const manifest_mod = localModule(b, target, optimize, "src/skills/manifest.zig");
    manifest_mod.addImport("types", types_mod);
    manifest_mod.addImport("portable_path", path_mod);
    const archive_mod = localModule(b, target, optimize, "src/skills/archive.zig");
    archive_mod.addImport("types", types_mod);
    archive_mod.addImport("portable_path", path_mod);
    archive_mod.addIncludePath(b.path("third_party/miniz"));
    archive_mod.link_libc = true;
    const catalog_mod = localModule(b, target, optimize, "src/skills/catalog.zig");
    catalog_mod.addImport("types", types_mod);
    const http_transport_mod = localModule(b, target, optimize, "src/skills/http_transport.zig");
    http_transport_mod.addImport("catalog", catalog_mod);
    const verifier_mod = localModule(b, target, optimize, "src/skills/verifier.zig");
    verifier_mod.addImport("archive", archive_mod);
    verifier_mod.addImport("catalog", catalog_mod);
    verifier_mod.addImport("manifest", manifest_mod);
    verifier_mod.addImport("types", types_mod);
    const store_mod = localModule(b, target, optimize, "src/skills/store.zig");
    store_mod.addImport("types", types_mod);
    const installer_mod = localModule(b, target, optimize, "src/skills/installer.zig");
    installer_mod.addImport("store", store_mod);
    installer_mod.addImport("types", types_mod);
    const official_pipeline_mod = localModule(b, target, optimize, "src/skills/official_pipeline.zig");
    official_pipeline_mod.addImport("catalog", catalog_mod);
    official_pipeline_mod.addImport("installer", installer_mod);
    official_pipeline_mod.addImport("store", store_mod);
    official_pipeline_mod.addImport("types", types_mod);
    official_pipeline_mod.addImport("verifier", verifier_mod);
    const service_mod = localModule(b, target, optimize, "src/agent/service.zig");
    service_mod.addImport("host", host_mod);
    service_mod.addImport("installer", installer_mod);
    const mcp_client_mod = localModule(b, target, optimize, "src/mcp/client.zig");
    const mcp_state_mod = localModule(b, target, optimize, "src/agent/mcp_state.zig");
    mcp_state_mod.addImport("mcp_client", mcp_client_mod);
    service_mod.addImport("mcp_client", mcp_client_mod);
    service_mod.addImport("mcp_state", mcp_state_mod);
    service_mod.addImport("store", store_mod);
    const main_mod = localModule(b, target, optimize, "src/agent_main.zig");
    main_mod.addImport("build_options", options_mod);
    main_mod.addImport("data_path", data_path_mod);
    main_mod.addImport("host", host_mod);
    main_mod.addImport("http_transport", http_transport_mod);
    main_mod.addImport("ipc", ipc_mod);
    main_mod.addImport("installer", installer_mod);
    main_mod.addImport("mcp_client", mcp_client_mod);
    main_mod.addImport("official_pipeline", official_pipeline_mod);
    main_mod.addImport("protocol", protocol_mod);
    main_mod.addImport("service", service_mod);
    main_mod.addImport("store", store_mod);
    main_mod.addImport("trusted_key", trusted_key_mod);
    main_mod.addIncludePath(b.path("third_party/miniz"));
    main_mod.addCSourceFile(.{ .file = b.path("third_party/miniz/miniz.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    main_mod.addCSourceFile(.{ .file = b.path("src/skills/miniz_bridge.c"), .flags = &.{ "-DMINIZ_NO_STDIO", "-DMINIZ_NO_TIME" } });
    main_mod.link_libc = true;
    const agent_exe = b.addExecutable(.{
        .name = agent_exe_name,
        .root_module = main_mod,
        .use_llvm = useLlvmWorkaround(target),
    });
    if (target.result.os.tag == .windows and optimize != .Debug) {
        agent_exe.subsystem = .windows;
    }
    if (target.result.os.tag == .windows) {
        agent_exe.win32_manifest = nativeSdkPath(b, native_sdk_path, "assets/native-sdk.manifest");
        main_mod.linkSystemLibrary("advapi32", .{});
        main_mod.linkSystemLibrary("ole32", .{});
        main_mod.linkSystemLibrary("shell32", .{});
    } else {
        main_mod.link_libc = true;
    }
    return agent_exe;
}

// Zig 0.16.0's self-hosted x86_64 backend miscompiles the SysV C
// calling convention for long mixed int/pointer/double signatures
// (the platform hosts' view-create calls) and f32-heavy ones (the
// embed viewport ABI): stack-passed arguments arrive shifted, so a
// Debug x86_64 build crashes at the first platform call that passes
// strings on the stack. Force the LLVM backend on x86_64 until the
// upstream backend is fixed; Release modes already default to LLVM,
// so this only changes Debug builds.
fn useLlvmWorkaround(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.cpu.arch == .x86_64) true else null;
}

/// Bare Mach-O dev executables have no bundle Info.plist. Embed product
/// version, launch policy, and capture usage strings so the binary carries
/// the same release identity as the richer external package plist.
fn addMacosInfoPlist(b: *std.Build, app_mod: *std.Build.Module, target: std.Build.ResolvedTarget, config: AppManifestBuildConfig, product_version: []const u8) void {
    if (target.result.os.tag != .macos) return;

    const launch_policy = if (!config.dock_visible)
        "  <key>LSUIElement</key>\\n  <true/>\\n"
    else
        "";
    const microphone = if (config.microphone_permission)
        "  <key>NSMicrophoneUsageDescription</key>\\n  <string>This app captures microphone audio when you start recording.</string>\\n"
    else
        "";
    const system_audio = if (config.system_audio_permission)
        "  <key>NSAudioCaptureUsageDescription</key>\\n  <string>This app captures system audio when you start recording.</string>\\n" ++
            "  <key>NSScreenCaptureUsageDescription</key>\\n  <string>This app captures system audio when you start recording.</string>\\n"
    else
        "";
    const source = b.fmt(
        \\#define NATIVE_SDK_INFO_PLIST "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" "<plist version=\"1.0\">\n<dict>\n{s}{s}{s}  <key>CFBundleShortVersionString</key>\n  <string>{s}</string>\n  <key>CFBundleVersion</key>\n  <string>{s}</string>\n</dict>\n</plist>\n"
        \\__attribute__((used, section("__TEXT,__info_plist")))
        \\static const unsigned char native_sdk_info_plist[sizeof(NATIVE_SDK_INFO_PLIST) - 1] = NATIVE_SDK_INFO_PLIST;
        \\
    , .{ launch_policy, microphone, system_audio, product_version, product_version });
    const generated = b.addWriteFiles().add("native_sdk_macos_info_plist.c", source);
    app_mod.addCSourceFile(.{ .file = generated, .flags = &.{} });
}

// Resolve the optimize mode for one exe role (mirrors the Native SDK
// build graph): an explicit -Doptimize wins for every role, --release
// resolves through zig's release_mode, and only when neither was
// passed does the role keep its own default — Debug for the dev loop,
// ReleaseFast for the exe `zig build package` wraps.
fn optimizeMode(b: *std.Build, requested: ?std.builtin.OptimizeMode, default_mode: std.builtin.OptimizeMode) std.builtin.OptimizeMode {
    if (requested) |mode| return mode;
    return switch (b.release_mode) {
        .off => default_mode,
        .any, .fast => .ReleaseFast,
        .safe => .ReleaseSafe,
        .small => .ReleaseSmall,
    };
}

fn validLowerHexBytes(value: []const u8, byte_count: usize) bool {
    if (value.len != byte_count * 2) return false;
    for (value) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

fn nativeSdkTarget(b: *std.Build) std.Build.ResolvedTarget {
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .macos) return target;

    if (b.sysroot == null) {
        b.sysroot = macosSdkPath(b) orelse b.sysroot;
    }

    var query = target.query;
    query.os_tag = .macos;
    query.os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } };
    return b.resolveTargetQuery(query);
}

fn macosSdkPath(b: *std.Build) ?[]const u8 {
    if (b.graph.environ_map.get("SDKROOT")) |sdkroot| {
        if (sdkroot.len > 0) return sdkroot;
    }

    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer b.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        b.allocator.free(result.stdout);
        return null;
    }
    return std.mem.trimEnd(u8, result.stdout, "\r\n");
}

fn localModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
}

fn nativeSdkPath(b: *std.Build, native_sdk_path: []const u8, sub_path: []const u8) std.Build.LazyPath {
    return .{ .cwd_relative = b.pathJoin(&.{ native_sdk_path, sub_path }) };
}

fn nativeSdkModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, native_sdk_path: []const u8) *std.Build.Module {
    const geometry_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/geometry/root.zig");
    const assets_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/assets/root.zig");
    const app_dirs_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/app_dirs/root.zig");
    const trace_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/trace/root.zig");
    const app_manifest_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/app_manifest/root.zig");
    const diagnostics_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/diagnostics/root.zig");
    const platform_info_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/platform_info/root.zig");
    const json_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/json/root.zig");
    const canvas_mod = externalModule(b, target, optimize, native_sdk_path, "src/primitives/canvas/root.zig");
    canvas_mod.addImport("geometry", geometry_mod);
    canvas_mod.addImport("json", json_mod);
    const debug_mod = externalModule(b, target, optimize, native_sdk_path, "src/debug/root.zig");
    debug_mod.addImport("app_dirs", app_dirs_mod);
    debug_mod.addImport("trace", trace_mod);

    const native_sdk_mod = externalModule(b, target, optimize, native_sdk_path, "src/root.zig");
    native_sdk_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/sqlite"));
    native_sdk_mod.addImport("geometry", geometry_mod);
    native_sdk_mod.addImport("assets", assets_mod);
    native_sdk_mod.addImport("app_dirs", app_dirs_mod);
    native_sdk_mod.addImport("trace", trace_mod);
    native_sdk_mod.addImport("app_manifest", app_manifest_mod);
    native_sdk_mod.addImport("diagnostics", diagnostics_mod);
    native_sdk_mod.addImport("platform_info", platform_info_mod);
    native_sdk_mod.addImport("json", json_mod);
    native_sdk_mod.addImport("canvas", canvas_mod);
    native_sdk_mod.addImport("terminal_vt", externalModule(b, target, optimize, native_sdk_path, "src/runtime/terminal_vt_stub.zig"));
    return native_sdk_mod;
}

fn sqliteMigrationsSource(b: *std.Build, native_sdk_path: []const u8) std.Build.LazyPath {
    const generate = b.addSystemCommand(&.{"node"});
    generate.addFileArg(nativeSdkPath(b, native_sdk_path, "build/ts_run.mjs"));
    generate.addFileArg(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_cli.ts"));
    generate.addArg("--src");
    generate.addDirectoryArg(b.path("src"));
    generate.addArg("--zig-out");
    const migrations = generate.addOutputFileArg("migrations.zig");
    generate.addArgs(&.{ "--state", "src/schema/migrations.lock.json" });
    if (b.build_root.handle.access(b.graph.io, "src/schema/migrations.lock.json", .{})) |_| {
        generate.addFileInput(b.path("src/schema/migrations.lock.json"));
    } else |_| {}
    generate.addFileInput(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_codegen.ts"));
    generate.addFileInput(nativeSdkPath(b, native_sdk_path, "packages/core/src/sqlite_runtime_policy.ts"));
    addAppSqlDirInputs(b, generate, "src");
    return migrations;
}

fn addAppSqlDirInputs(b: *std.Build, run: *std.Build.Step.Run, src_path: []const u8) void {
    var dir = b.build_root.handle.openDir(b.graph.io, src_path, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    var walker = dir.walk(b.allocator) catch return;
    defer walker.deinit();
    while (walker.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".sql")) continue;
        run.addFileInput(b.path(b.fmt("{s}/{s}", .{ src_path, entry.path })));
    }
}

fn addSqliteEngine(b: *std.Build, app_mod: *std.Build.Module, native_sdk_path: []const u8) void {
    app_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/sqlite"));
    app_mod.addCSourceFile(.{
        .file = nativeSdkPath(b, native_sdk_path, "third_party/sqlite/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=2", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_DQS=0", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_ENABLE_JSON1", "-DSQLITE_ENABLE_UPDATE_HOOK", "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1", "-DSQLITE_DEFAULT_MEMSTATUS=0" },
    });
    app_mod.link_libc = true;
}

fn externalModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, native_sdk_path: []const u8, path: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = nativeSdkPath(b, native_sdk_path, path),
        .target = target,
        .optimize = optimize,
    });
}

fn linkPlatform(b: *std.Build, target: std.Build.ResolvedTarget, app_mod: *std.Build.Module, exe: *std.Build.Step.Compile, platform: PlatformOption, web_engine: WebEngineOption, web_layer: bool, native_sdk_path: []const u8, cef_dir: []const u8, cef_auto_install: bool) void {
    if (platform == .macos) {
        switch (web_engine) {
            .system => {
                const sdk_include = if (b.sysroot) |sysroot| b.fmt("-I{s}/usr/include", .{sysroot}) else "";
                const flags: []const []const u8 = if (b.sysroot) |sysroot| &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", "-mmacosx-version-min=11.0", "-isysroot", sysroot, sdk_include } else &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", "-mmacosx-version-min=11.0" };
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/macos/appkit_host.m"), .flags = flags });
                app_mod.linkFramework("WebKit", .{});
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                // The SDK's usr/include must stay a system include dir (searched after zig's
                // bundled libc++/libc headers). A plain -I shadows libc++'s <string.h>/<math.h>
                // wrappers in ObjC++ and surfaces SDK nullability gaps as a diagnostic flood.
                const sdk_include = if (b.sysroot) |sysroot| b.fmt("-isystem{s}/usr/include", .{sysroot}) else "";
                const flags: []const []const u8 = if (b.sysroot) |sysroot| &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC++", "-std=c++17", "-stdlib=libc++", "-mmacosx-version-min=11.0", "-isysroot", sysroot, sdk_include, include_arg, define_arg } else &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC++", "-std=c++17", "-stdlib=libc++", "-mmacosx-version-min=11.0", include_arg, define_arg };
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/macos/cef_host.mm"), .flags = flags });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.a", .{cef_dir})));
                app_mod.addFrameworkPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
                app_mod.linkFramework("Chromium Embedded Framework", .{});
                app_mod.addRPath(.{ .cwd_relative = "@executable_path/Frameworks" });
            },
        }
        if (b.sysroot) |sysroot| {
            app_mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }) });
        }
        app_mod.linkFramework("AppKit", .{});
        app_mod.linkFramework("AVFoundation", .{});
        app_mod.linkFramework("CoreMedia", .{});
        app_mod.linkFramework("ScreenCaptureKit", .{ .weak = true });
        app_mod.linkFramework("CoreVideo", .{});
        app_mod.linkFramework("MediaToolbox", .{});
        app_mod.linkFramework("Accelerate", .{});
        app_mod.linkFramework("Foundation", .{});
        app_mod.linkFramework("CoreText", .{});
        app_mod.linkFramework("UniformTypeIdentifiers", .{});
        app_mod.linkFramework("Security", .{});
        app_mod.linkFramework("Metal", .{});
        app_mod.linkFramework("QuartzCore", .{});
        app_mod.linkSystemLibrary("c", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("c++", .{});
    } else if (platform == .linux) {
        switch (web_engine) {
            .system => if (web_layer) {
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/gtk_host.c"), .flags = &.{} });
                app_mod.linkSystemLibrary("gtk4", .{});
                app_mod.linkSystemLibrary("webkitgtk-6.0", .{});
                app_mod.linkSystemLibrary("dl", .{});
            } else {
                // Native-only app (nothing in app.zon declares web use):
                // compile the GTK host without the embedded web layer.
                // The stub define excludes the layer outright — the host
                // honors it before probing for the WebKitGTK header, so
                // the layer stays out even on machines where the
                // development package is installed — libwebkitgtk is
                // neither linked nor required at runtime, and the
                // executable carries no WebKit reference at all. This
                // is the expected, configured state of every canvas
                // app on Linux, so the stub compile is deliberately
                // silent — no build note, no compiler diagnostic (the
                // host's seam comment explains why even an
                // informational pragma is dangerous); a stubbed host
                // teaches at runtime by reporting WebViewNotFound the
                // moment an app actually uses a WebView.
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/gtk_host.c"), .flags = &.{"-DNATIVE_SDK_ALLOW_WEBKITGTK_STUB"} });
                app_mod.linkSystemLibrary("gtk4", .{});
                app_mod.linkSystemLibrary("dl", .{});
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/linux/cef_host.cpp"), .flags = &.{ "-std=c++17", include_arg, define_arg } });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.a", .{cef_dir})));
                app_mod.addLibraryPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
                app_mod.linkSystemLibrary("cef", .{});
                app_mod.addRPath(.{ .cwd_relative = "$ORIGIN" });
            },
        }
        app_mod.linkSystemLibrary("c", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("stdc++", .{});
    } else if (platform == .windows) {
        switch (web_engine) {
            .system => if (web_layer) {
                // The vendored WebView2 SDK header (third_party/webview2)
                // turns on the host's embedded-WebView layer; the host
                // fails the compile by design if it cannot be found.
                app_mod.addIncludePath(nativeSdkPath(b, native_sdk_path, "third_party/webview2/include"));
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/webview2_host.cpp"), .flags = &.{"-std=c++17"} });
                // WebView2Loader.dll rides next to the installed app
                // executable: the host loads it at runtime to discover
                // the machine's WebView2 runtime. Canvas apps never
                // touch it.
                const loader = b.addInstallBinFile(nativeSdkPath(b, native_sdk_path, webView2LoaderSubPath(target)), "WebView2Loader.dll");
                b.getInstallStep().dependOn(&loader.step);
            } else {
                // Native-only app (nothing in app.zon declares web use):
                // compile the host without the embedded-WebView layer.
                // The stub define excludes the layer outright — the host
                // honors it before probing for the WebView2 header, so
                // the layer stays out even on machines where the SDK
                // headers are reachable through the system include paths
                // — no WebView2Loader.dll is installed or path-wired,
                // and the executable carries no reference to it at all.
                // This is the expected, configured state of every
                // canvas app on Windows, so the stub compile is
                // deliberately silent — no build note, no compiler
                // diagnostic (the host's seam comment explains why
                // even an informational pragma is dangerous); a
                // stubbed host teaches at runtime by reporting
                // WebViewNotFound the moment an app actually uses a
                // WebView.
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/webview2_host.cpp"), .flags = &.{ "-std=c++17", "-DNATIVE_SDK_ALLOW_WEBVIEW2_STUB" } });
            },
            .chromium => {
                const cef_check = addCefCheck(b, target, cef_dir);
                if (cef_auto_install) {
                    const cef_auto = b.addSystemCommand(&.{ "native", "cef", "install", "--dir", cef_dir });
                    cef_check.step.dependOn(&cef_auto.step);
                }
                exe.step.dependOn(&cef_check.step);
                const include_arg = b.fmt("-I{s}", .{cef_dir});
                const define_arg = b.fmt("-DNATIVE_SDK_CEF_DIR=\"{s}\"", .{cef_dir});
                app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/cef_host.cpp"), .flags = &.{ "-std=c++17", include_arg, define_arg } });
                app_mod.addObjectFile(b.path(b.fmt("{s}/libcef_dll_wrapper/libcef_dll_wrapper.lib", .{cef_dir})));
                app_mod.addLibraryPath(b.path(b.fmt("{s}/Release", .{cef_dir})));
            },
        }
        app_mod.addCSourceFile(.{ .file = nativeSdkPath(b, native_sdk_path, "src/platform/windows/gpu_surface_renderer.cpp"), .flags = &.{"-std=c++17"} });
        app_mod.linkSystemLibrary("c", .{});
        app_mod.linkSystemLibrary("c++", .{});
        app_mod.linkSystemLibrary("user32", .{});
        app_mod.linkSystemLibrary("gdi32", .{});
        app_mod.linkSystemLibrary("d2d1", .{});
        app_mod.linkSystemLibrary("dwrite", .{});
        app_mod.linkSystemLibrary("imm32", .{});
        app_mod.linkSystemLibrary("comctl32", .{});
        app_mod.linkSystemLibrary("ole32", .{});
        app_mod.linkSystemLibrary("oleacc", .{});
        app_mod.linkSystemLibrary("shell32", .{});
        // TypeScript cores link ScriptC's host runtime, whose network-interface
        // helpers use GetAdaptersAddresses and Winsock address conversion.
        app_mod.linkSystemLibrary("iphlpapi", .{});
        app_mod.linkSystemLibrary("ws2_32", .{});
        // The audio backend: Media Foundation (session + source resolver
        // + streaming audio renderer) and WinHTTP (the cache fill).
        app_mod.linkSystemLibrary("mf", .{});
        app_mod.linkSystemLibrary("mfplat", .{});
        app_mod.linkSystemLibrary("winhttp", .{});
        if (web_engine == .chromium) app_mod.linkSystemLibrary("libcef", .{});
    }
}

/// The vendored WebView2Loader.dll for the target architecture, relative
/// to the framework root.
fn webView2LoaderSubPath(target: std.Build.ResolvedTarget) []const u8 {
    return if (target.result.cpu.arch == .aarch64)
        "third_party/webview2/arm64/WebView2Loader.dll"
    else
        "third_party/webview2/x64/WebView2Loader.dll";
}

/// `zig build run` and `zig build dev` execute the cached artifact, which
/// has no installed WebView2Loader.dll beside it; the vendored loader's
/// directory goes on the step's PATH so the host's LoadLibrary resolves it
/// (`native dev` passes its environment on to the app it spawns). A
/// native-only build never loads the library, so its PATH stays clean.
fn addWebView2RuntimeRunFiles(b: *std.Build, target: std.Build.ResolvedTarget, run: *std.Build.Step.Run, web_engine: WebEngineOption, web_layer: bool, native_sdk_path: []const u8) void {
    if (web_engine != .system) return;
    if (!web_layer) return;
    if (target.result.os.tag != .windows) return;
    const loader_dir = std.fs.path.dirname(webView2LoaderSubPath(target)).?;
    run.addPathDir(b.pathFromRoot(b.pathJoin(&.{ native_sdk_path, loader_dir })));
}

fn addCefRuntimeRunFiles(b: *std.Build, target: std.Build.ResolvedTarget, run: *std.Build.Step.Run, exe: *std.Build.Step.Compile, web_engine: WebEngineOption, cef_dir: []const u8) void {
    if (web_engine != .chromium) return;
    if (target.result.os.tag != .macos) return;
    const copy = b.addSystemCommand(&.{
        "sh", "-c",
        b.fmt(
            \\set -e
            \\exe="$0"
            \\exe_dir="$(dirname "$exe")"
            \\rm -rf "zig-out/Frameworks/Chromium Embedded Framework.framework" "zig-out/bin/Frameworks/Chromium Embedded Framework.framework" ".zig-cache/o/Frameworks/Chromium Embedded Framework.framework" &&
            \\mkdir -p "zig-out/Frameworks" "zig-out/bin/Frameworks" ".zig-cache/o/Frameworks" "$exe_dir" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" "zig-out/Frameworks/" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" "zig-out/bin/Frameworks/" &&
            \\cp -R "{s}/Release/Chromium Embedded Framework.framework" ".zig-cache/o/Frameworks/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libEGL.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libGLESv2.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/libvk_swiftshader.dylib" "$exe_dir/" &&
            \\cp "{s}/Release/Chromium Embedded Framework.framework/Libraries/vk_swiftshader_icd.json" "$exe_dir/"
        , .{ cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir }),
    });
    copy.addFileArg(exe.getEmittedBin());
    run.step.dependOn(&copy.step);
}

fn addCefCheck(b: *std.Build, target: std.Build.ResolvedTarget, cef_dir: []const u8) *std.Build.Step.Run {
    const script = switch (target.result.os.tag) {
        .macos => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -d "{s}/Release/Chromium Embedded Framework.framework" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.a" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Expected:" >&2
            \\  echo "  {s}/include/cef_app.h" >&2
            \\  echo "  {s}/Release/Chromium Embedded Framework.framework" >&2
            \\  echo "  {s}/libcef_dll_wrapper/libcef_dll_wrapper.a" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  echo "Or rerun with: -Dcef-auto-install=true" >&2
            \\  echo "Pass -Dcef-dir=/path/to/cef if your bundle lives elsewhere." >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir, cef_dir }),
        .linux => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -f "{s}/Release/libcef.so" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.a" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir }),
        .windows => b.fmt(
            \\test -f "{s}/include/cef_app.h" &&
            \\test -f "{s}/Release/libcef.dll" &&
            \\test -f "{s}/libcef_dll_wrapper/libcef_dll_wrapper.lib" || {{
            \\  echo "missing CEF dependency for -Dweb-engine=chromium" >&2
            \\  echo "Fix with: native cef install --dir {s}" >&2
            \\  exit 1
            \\}}
        , .{ cef_dir, cef_dir, cef_dir, cef_dir }),
        else => "echo unsupported CEF target >&2; exit 1",
    };
    return b.addSystemCommand(&.{ "sh", "-c", script });
}

fn packageSuffix(target: PackageTarget) []const u8 {
    return switch (target) {
        .macos => ".app",
        .windows, .linux => "",
    };
}

/// What this build graph reads out of app.zon: the web-engine/CEF
/// knobs and the web-layer inference inputs. An unreadable or
/// unparsable manifest falls back to the system engine WITH the web
/// layer kept — over-inclusion is a size cost, wrong exclusion is a
/// broken app.
const AppManifestBuildConfig = struct {
    web_engine: WebEngineOption = .system,
    cef_dir: []const u8 = "third_party/cef/macos",
    cef_auto_install: bool = false,
    webview_layer: WebLayerOption = .auto,
    dock_visible: bool = true,
    microphone_permission: bool = false,
    system_audio_permission: bool = false,
    sqlite_capability: bool = false,
    relational_capability: bool = false,
    updates_enabled: bool = false,
    /// The first web declaration found (for teaching messages), or
    /// null when app.zon declares no web use. `web_engine = "system"`
    /// alone is NOT web intent — it is the default in many canvas
    /// manifests.
    web_declaration: ?[]const u8 = null,
};

/// The lenient app.zon shape parsed for inference: only the fields
/// that decide the web layer and the web engine; everything else is
/// ignored. Full schema validation stays with `native validate`.
const InferenceManifest = struct {
    capabilities: []const []const u8 = &.{},
    permissions: []const []const u8 = &.{},
    dock_visible: bool = true,
    web_engine: []const u8 = "system",
    webview_layer: []const u8 = "auto",
    cef: struct {
        dir: []const u8 = "third_party/cef/macos",
        auto_install: bool = false,
    } = .{},
    frontend: ?struct {} = null,
    updates: ?struct {} = null,
    shell: struct {
        windows: []const struct {
            views: []const struct {
                kind: []const u8 = "",
            } = &.{},
        } = &.{},
    } = .{},
};

fn defaultCefDir(platform: PlatformOption, configured: []const u8) []const u8 {
    if (!std.mem.eql(u8, configured, "third_party/cef/macos")) return configured;
    return switch (platform) {
        .linux => "third_party/cef/linux",
        .windows => "third_party/cef/windows",
        else => configured,
    };
}

fn appManifestBuildConfig(b: *std.Build) AppManifestBuildConfig {
    // The fallback for a manifest this lenient parse cannot read
    // keeps the web layer (see AppManifestBuildConfig): a shape
    // mismatch here is not proof the app declares no web use.
    const fallback: AppManifestBuildConfig = .{ .web_declaration = "an app.json this build graph could not parse" };
    const source = @embedFile("app.json");
    @setEvalBranchQuota(4000);
    const raw = std.json.parseFromSliceLeaky(InferenceManifest, b.allocator, source, .{ .ignore_unknown_fields = true }) catch return fallback;
    var config: AppManifestBuildConfig = .{
        .web_engine = parseWebEngine(raw.web_engine) orelse .system,
        .cef_dir = raw.cef.dir,
        .cef_auto_install = raw.cef.auto_install,
        .webview_layer = parseWebLayer(raw.webview_layer) orelse @panic("app.zon .webview_layer must be \"auto\", \"include\", or \"exclude\""),
        .dock_visible = raw.dock_visible,
        .microphone_permission = hasManifestPermission(raw.permissions, "microphone"),
        .system_audio_permission = hasManifestPermission(raw.permissions, "system_audio"),
        .sqlite_capability = hasManifestCapability(raw.capabilities, "store") or hasManifestCapability(raw.capabilities, "sqlite"),
        .relational_capability = hasManifestCapability(raw.capabilities, "sqlite"),
        .updates_enabled = raw.updates != null,
    };
    config.web_declaration = blk: {
        if (raw.frontend != null) break :blk "a .frontend block";
        for (raw.capabilities) |capability| {
            if (std.mem.eql(u8, capability, "webview")) break :blk "the \"webview\" capability";
        }
        for (raw.shell.windows) |window| {
            for (window.views) |view| {
                if (std.mem.eql(u8, view.kind, "webview")) break :blk "a .shell webview view";
            }
        }
        break :blk null;
    };
    return config;
}

fn appManifestModule(b: *std.Build) *std.Build.Module {
    const root = std.json.parseFromSliceLeaky(std.json.Value, b.allocator, @embedFile("app.json"), .{ .parse_numbers = false }) catch
        @panic("cannot parse app.json; run `native check` for a precise diagnostic");
    if (root != .object) @panic("app.json must contain one object");
    var out = std.Io.Writer.Allocating.init(b.allocator);
    writeManifestValue(&out.writer, root, 0) catch |err| switch (err) {
        error.NullNotAllowed => @panic("app.json cannot contain null values; omit optional fields instead"),
        else => @panic("out of memory converting app.json"),
    };
    const generated = b.addWriteFiles().add("app_manifest.zon", out.written());
    return b.createModule(.{ .root_source_file = generated });
}

fn writeManifestValue(writer: *std.Io.Writer, value: std.json.Value, depth: usize) !void {
    switch (value) {
        .null => return error.NullNotAllowed,
        .bool => |v| try writer.writeAll(if (v) "true" else "false"),
        .integer => |v| try writer.print("{d}", .{v}),
        .float => |v| try writer.print("{d}", .{v}),
        .number_string => |v| try writer.writeAll(v),
        .string => |v| try writer.print("\"{f}\"", .{std.zig.fmtString(v)}),
        .array => |array| {
            try writer.writeAll(".{");
            for (array.items) |item| {
                try writeManifestValue(writer, item, depth + 1);
                try writer.writeByte(',');
            }
            try writer.writeByte('}');
        },
        .object => |object| {
            try writer.writeAll(".{");
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (depth == 0 and std.mem.eql(u8, entry.key_ptr.*, "$schema")) continue;
                try writer.print(".{f}=", .{std.zig.fmtId(entry.key_ptr.*)});
                try writeManifestValue(writer, entry.value_ptr.*, depth + 1);
                try writer.writeByte(',');
            }
            try writer.writeByte('}');
        },
    }
}

fn hasManifestPermission(permissions: []const []const u8, name: []const u8) bool {
    for (permissions) |permission| {
        if (std.mem.eql(u8, permission, name)) return true;
    }
    return false;
}

fn hasManifestCapability(capabilities: []const []const u8, name: []const u8) bool {
    for (capabilities) |capability| {
        if (std.mem.eql(u8, capability, name)) return true;
    }
    return false;
}

/// The web-layer decision for this build — the same declare-to-use
/// contract the Native SDK's standard build graph, CLI, and runner
/// apply: an app is WEB when app.zon declares web use (a .frontend
/// block, the "webview" capability, a .shell webview view) or the
/// build resolves to the Chromium engine; otherwise it is
/// NATIVE-ONLY and the platform host compiles without the
/// embedded-WebView layer. `.webview_layer` (and `-Dweb-layer`)
/// override the inference — but an exclude that contradicts a web
/// declaration is a hard configure error, never a silently broken
/// app.
fn resolveWebLayer(config: AppManifestBuildConfig, web_engine: WebEngineOption, override: ?WebLayerOption) bool {
    const setting = override orelse config.webview_layer;
    const declaration: ?[]const u8 = config.web_declaration orelse
        (if (web_engine == .chromium) "the Chromium web engine" else null);
    return switch (setting) {
        .include => true,
        .auto => declaration != null,
        .exclude => {
            if (declaration) |reason| {
                std.debug.panic(
                    "the web layer is excluded ({s}) but the app declares web use ({s}); remove the exclude or drop the web declaration",
                    .{ if (override != null) "-Dweb-layer=exclude" else "app.zon .webview_layer = \"exclude\"", reason },
                );
            }
            return false;
        },
    };
}

fn parseWebEngine(value: []const u8) ?WebEngineOption {
    if (std.mem.eql(u8, value, "system")) return .system;
    if (std.mem.eql(u8, value, "chromium")) return .chromium;
    return null;
}

fn parseWebLayer(value: []const u8) ?WebLayerOption {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "include")) return .include;
    if (std.mem.eql(u8, value, "exclude")) return .exclude;
    return null;
}
