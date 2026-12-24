import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';

const desktopRoot = path.resolve(import.meta.dirname, '..');
const read = (relativePath) => readFileSync(path.join(desktopRoot, relativePath), 'utf8').replaceAll('\r\n', '\n');

test('desktop runtime protocol declares only implemented origin-scoped capabilities', () => {
  const manifest = JSON.parse(read('app.json'));
  const protocol = JSON.parse(read('desktop-protocol.json'));

  assert.deepEqual(protocol, {
    schemaVersion: 1,
    protocolVersion: 3,
    capabilities: [
      'desktop.begin_google_oauth',
      'desktop.open_external_url',
      'desktop.save_file.v1',
      'desktop.skills.v1',
      'desktop.mcp.v1',
    ],
  });
  assert.deepEqual(
    manifest.bridge.commands.find(({ name }) => name === 'desktop.get_runtime_info'),
    { name: 'desktop.get_runtime_info', origins: ['https://keco-studio-main.vercel.app'] },
  );
  assert.deepEqual(
    manifest.bridge.commands.find(({ name }) => name === 'desktop.get_agent_status'),
    { name: 'desktop.get_agent_status', origins: ['https://keco-studio-main.vercel.app'] },
  );

  const capabilityCommands = {
    'desktop.begin_google_oauth': ['desktop.begin_google_oauth'],
    'desktop.open_external_url': ['desktop.open_external_url'],
    'desktop.save_file.v1': [
      'desktop.save_file_begin',
      'desktop.save_file_chunk',
      'desktop.save_file_finish',
      'desktop.save_file_cancel',
    ],
    'desktop.skills.v1': [
      'desktop.skills_list',
      'desktop.skills_refresh_catalog',
      'desktop.skills_install',
      'desktop.skills_upgrade',
      'desktop.skills_set_enabled',
      'desktop.skills_uninstall',
    ],
    'desktop.mcp.v1': [
      'desktop.mcp_status',
      'desktop.mcp_connect',
      'desktop.mcp_disconnect',
    ],
  };
  for (const capability of protocol.capabilities) {
    for (const name of capabilityCommands[capability] ?? []) {
      assert.deepEqual(manifest.bridge.commands.find((command) => command.name === name), {
        name,
        origins: ['https://keco-studio-main.vercel.app'],
      });
    }
    assert.ok(capabilityCommands[capability], `No manifest command mapping for ${capability}`);
  }
});

test('desktop manifest has one narrow remote WebView and origin-scoped bridge surface', () => {
  const manifest = JSON.parse(read('app.json'));

  assert.deepEqual(manifest.platforms, ['macos', 'windows']);
  assert.deepEqual(manifest.permissions, ['credentials']);
  assert.deepEqual(manifest.capabilities, ['webview', 'js_bridge', 'open_url', 'credentials']);
  assert.deepEqual(manifest.bridge.commands, [
    {
      name: 'desktop.get_runtime_info',
      origins: ['https://keco-studio-main.vercel.app'],
    },
    {
      name: 'desktop.get_agent_status',
      origins: ['https://keco-studio-main.vercel.app'],
    },
    {
      name: 'desktop.begin_google_oauth',
      origins: ['https://keco-studio-main.vercel.app'],
    },
    {
      name: 'desktop.open_external_url',
      origins: ['https://keco-studio-main.vercel.app'],
    },
    ...[
      'desktop.save_file_begin',
      'desktop.save_file_chunk',
      'desktop.save_file_finish',
      'desktop.save_file_cancel',
    ].map((name) => ({ name, origins: ['https://keco-studio-main.vercel.app'] })),
    ...[
      'desktop.ai_credentials_status',
      'desktop.ai_credentials_set',
      'desktop.ai_credentials_delete',
    ].map((name) => ({ name, origins: ['https://keco-studio-main.vercel.app'] })),
    ...[
      'desktop.mcp_status',
      'desktop.mcp_connect',
      'desktop.mcp_disconnect',
    ].map((name) => ({ name, origins: ['https://keco-studio-main.vercel.app'] })),
    ...[
      'desktop.skills_list',
      'desktop.skills_refresh_catalog',
      'desktop.skills_install',
      'desktop.skills_upgrade',
      'desktop.skills_set_enabled',
      'desktop.skills_uninstall',
    ].map((name) => ({ name, origins: ['https://keco-studio-main.vercel.app'] })),
  ]);
  assert.deepEqual(manifest.security.navigation.allowed_origins, ['https://keco-studio-main.vercel.app']);
  assert.deepEqual(manifest.security.navigation.external_links, {
    action: 'open_system_browser',
    allowed_urls: [
      'https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1/authorize*',
      'https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1/oauth/authorize*',
    ],
  });
  assert.deepEqual(manifest.windows, [{
    label: 'main', title: 'Keco Studio', width: 1280, height: 800, restore_state: true,
  }]);
});

test('AI credentials use a fixed write-only origin-scoped bridge', () => {
  const manifest = JSON.parse(read('app.json'));
  const source = read('src/main.zig');
  const runnerSource = read('src/runner.zig');
  const credentialSource = read('src/ai_credentials.zig');
  const names = [
    'desktop.ai_credentials_status',
    'desktop.ai_credentials_set',
    'desktop.ai_credentials_delete',
  ];

  for (const name of names) {
    assert.deepEqual(manifest.bridge.commands.find((command) => command.name === name), {
      name,
      origins: ['https://keco-studio-main.vercel.app'],
    });
    assert.match(source, new RegExp(name.replaceAll('.', '\\.')));
  }
  assert.equal(manifest.bridge.commands.some(({ name }) => /credentials_get|credential_read/.test(name)), false);
  assert.match(credentialSource, /ai-provider\.openai\.api-key/);
  assert.match(credentialSource, /ai-provider\.anthropic\.api-key/);
  assert.match(credentialSource, /ai-provider\.keco\.api-token/);
  assert.doesNotMatch(source, /desktop\.ai_credentials_get|desktop\.ai_credential_read/);
  assert.doesNotMatch(source, /native-sdk\.credentials\.(?:get|set|delete)/);
  assert.doesNotMatch(source, /\.builtin_bridge\s*=/);
  assert.doesNotMatch(source, /\.js_window_api\s*=\s*true/);
  assert.match(runnerSource, /builtin_bridge:\s*native_sdk\.BridgePolicy\s*=\s*\.\{\}/);
  assert.match(runnerSource, /js_window_api:\s*bool\s*=\s*false/);
  assert.doesNotMatch(source, /std\.debug\.print/);
});

test('Keco MCP uses three fixed origin-scoped commands without a token read command', () => {
  const manifest = JSON.parse(read('app.json'));
  const source = read('src/main.zig');
  const names = ['desktop.mcp_status', 'desktop.mcp_connect', 'desktop.mcp_disconnect'];
  for (const name of names) {
    assert.deepEqual(manifest.bridge.commands.find((command) => command.name === name), {
      name,
      origins: ['https://keco-studio-main.vercel.app'],
    });
    assert.match(source, new RegExp(name.replaceAll('.', '\\.')));
  }
  assert.equal(manifest.bridge.commands.some(({ name }) => /mcp.*token|token.*mcp/i.test(name)), false);
  assert.doesNotMatch(source, /desktop\.mcp_(?:get_token|read_credential)/);
});

test('desktop shell opens the fixed production URL with one narrow OAuth bridge command', () => {
  const source = read('src/main.zig');

  assert.match(source, /https:\/\/keco-studio-main\.vercel\.app\/projects\?desktop=1/);
  assert.match(source, /desktop\.begin_google_oauth/);
  assert.match(source, /native_sdk\.bridge\.AsyncHandler/);
  assert.match(source, /\{\\"status\\":\\"started\\"\}/);
  assert.match(source, /\.async_registry\s*=\s*\.\{\s*\.handlers\s*=\s*&self\.bridge_handlers\s*\}/);
  assert.match(source, /self\.finished\.store\(true, \.release\);\s*self\.wake\.wake\(\) catch \{\};/);
  assert.match(source, /defer @memset\(&handoff_url, 0\);/);
  assert.match(source, /oauth\.exchangeCodeWithTimeout\(/);
  assert.match(read('src/oauth.zig'), /select\.concurrent\(\.deadline, exchangeDeadlineTask, \.\{io\}\);/);
  assert.doesNotMatch(source, /native_sdk\.bridge\.Handler/);
  assert.doesNotMatch(source, /window\.zero|frontend\/|productionSource|std\.debug\.print/);
});

test('desktop exposes fixed Agent status and Skill management commands', () => {
  const source = read('src/main.zig');
  const build = read('build.zig');
  const staging = read('scripts/stage-agent-package.mjs');
  const manifest = JSON.parse(read('app.json'));
  const commandNames = [
    'desktop.get_runtime_info',
    'desktop.get_agent_status',
    'desktop.begin_google_oauth',
    'desktop.open_external_url',
    'desktop.save_file_begin',
    'desktop.save_file_chunk',
    'desktop.save_file_finish',
    'desktop.save_file_cancel',
    'desktop.ai_credentials_status',
    'desktop.ai_credentials_set',
    'desktop.ai_credentials_delete',
    'desktop.mcp_status',
    'desktop.mcp_connect',
    'desktop.mcp_disconnect',
    'desktop.skills_list',
    'desktop.skills_refresh_catalog',
    'desktop.skills_install',
    'desktop.skills_upgrade',
    'desktop.skills_set_enabled',
    'desktop.skills_uninstall',
  ];

  assert.equal((source.match(/agent_supervisor:\s*\?[^=\n]*Supervisor\s*=\s*null/g) ?? []).length, 1);
  const startup = source.indexOf('app.startAgent(');
  const run = source.indexOf('runner.runWithOptions(');
  assert.ok(startup >= 0 && run > startup, 'Agent startup must be attempted before the desktop runner');
  assert.match(source, /app\.startAgent\(\);\s*defer app\.stopAgent\(\);\s*try runner\.runWithOptions\(/);

  const stop = source.slice(source.indexOf('fn stop('), source.indexOf('fn consumeOAuthResult('));
  assert.match(stop, /self\.stopAgent\(\);[\s\S]*self\.transfers\.deinit\(\);[\s\S]*self\.credentials\.deinit\(\);/);
  const stopAgent = source.slice(source.indexOf('fn stopAgent('), source.indexOf('fn event('));
  const stopSupervisor = stopAgent.indexOf('supervisor.deinit()');
  const stopBackend = stopAgent.indexOf('backend.deinit()');
  assert.ok(stopSupervisor >= 0 && stopBackend > stopSupervisor, 'Supervisor must release its transport before the backend child');
  assert.match(source, /AgentBackendInitFailed/);
  assert.match(source, /AgentSupervisorStartFailed/);
  assert.match(source, /runtime\.recordDispatchError\("agent_start", failure\.diagnostic\(\)\);/);

  const bridge = source.slice(source.indexOf('fn bridge('), source.indexOf('fn getRuntimeInfo('));
  const handlerNames = [...bridge.matchAll(/\.name = "([^"]+)"/g)].map((match) => match[1]);
  assert.deepEqual(handlerNames, commandNames);
  assert.match(source, /bridge_handlers: \[20\]native_sdk\.bridge\.AsyncHandler/);
  assert.deepEqual(manifest.bridge.commands.map(({ name }) => name), commandNames);
  assert.deepEqual(manifest.capabilities, ['webview', 'js_bridge', 'open_url', 'credentials']);
  const agentHandler = source.slice(source.indexOf('fn getAgentStatus('), source.indexOf('fn beginGoogleOAuth('));
  assert.match(agentHandler, /std\.mem\.eql\(u8, invocation\.request\.payload, "\{\}"\)/);
  assert.match(agentHandler, /supervisor\.call\("skills\.list", "\{\}"\)/);
  assert.doesNotMatch(agentHandler, /supervisor\.call\([^\n]*invocation\.request\.payload/);
  assert.deepEqual(
    manifest.bridge.commands.filter(({ name }) => /agent/i.test(name)),
    [{ name: 'desktop.get_agent_status', origins: ['https://keco-studio-main.vercel.app'] }],
  );
  assert.deepEqual(
    manifest.bridge.commands.filter(({ name }) => /skills_/i.test(name)),
    commandNames.slice(-6).map((name) => ({
      name,
      origins: ['https://keco-studio-main.vercel.app'],
    })),
  );
  assert.match(source, /skill_bridge\.executePreparedMutation/);
  assert.doesNotMatch(source, /supervisor\.call\([^\n]*invocation\.request\.payload/);
  assert.doesNotMatch(`${source}\n${build}\n${staging}`, /KECO_AGENT_PATH/);
});

test('development and package staging keep the Agent beside the matching desktop executable', () => {
  const build = read('build.zig');
  const staging = read('scripts/stage-agent-package.mjs');

  assert.match(build, /stage-agent-package\.mjs[\s\S]*--run-sibling/);
  assert.match(staging, /path\.join\(path\.dirname\(desktopBinaryPath\), platform === 'windows' \? 'KecoAgent\.exe' : 'KecoAgent'\)/);
  assert.match(staging, /path\.join\(packagePath, 'bin', 'KecoAgent\.exe'\)/);
  assert.match(staging, /path\.join\(packagePath, 'Contents', 'MacOS', 'KecoAgent'\)/);
});

test('desktop external links use one origin-scoped command without widening navigation', () => {
  const manifest = JSON.parse(read('app.json'));
  const source = read('src/main.zig');
  const policy = read('src/url_policy.zig');

  assert.deepEqual(manifest.bridge.commands.find(({ name }) => name === 'desktop.open_external_url'), {
    name: 'desktop.open_external_url',
    origins: ['https://keco-studio-main.vercel.app'],
  });
  assert.match(source, /desktop\.open_external_url/);
  assert.match(source, /showMessageDialog/);
  assert.match(policy, /checkout\.stripe\.com/);
  assert.match(policy, /sales@keco\.studio/);
  assert.match(policy, /keco-studio-main\.vercel\.app/);
  assert.match(policy, /lulrcirmwwvvnupmwqcq\.supabase\.co/);
  assert.doesNotMatch(JSON.stringify(manifest.security.navigation), /"\*"/);
});

test('desktop file saves are origin scoped and enforce bounded sequential transfer', () => {
  const manifest = JSON.parse(read('app.json'));
  const source = read('src/main.zig');
  const transfer = read('src/file_transfer.zig');
  const saveCommands = [
    'desktop.save_file_begin',
    'desktop.save_file_chunk',
    'desktop.save_file_finish',
    'desktop.save_file_cancel',
  ];

  for (const name of saveCommands) {
    assert.deepEqual(manifest.bridge.commands.find((command) => command.name === name), {
      name,
      origins: ['https://keco-studio-main.vercel.app'],
    });
    assert.match(source, new RegExp(name.replaceAll('.', '\\.')));
  }
  assert.match(transfer, /64 \* 1024 \* 1024/);
  assert.match(transfer, /256 \* 1024/);
  assert.match(transfer, /writePositionalAll/);
  assert.match(transfer, /createFileAtomic/);
  assert.match(transfer, /\.sync\(self\.io\)/);
  assert.match(transfer, /\.replace\(self\.io\)/);
});

test('desktop save handlers roll back observable begin and chunk failures', () => {
  const source = read('src/main.zig');

  assert.match(source, /if \(self\.transfers\.hasActiveTransfer\(\)\) return error\.TransferBusy;[\s\S]*showSaveDialog/);
  assert.match(source, /responder\.success\(invocation\.request\.id, response\) catch \|err\| \{[\s\S]*self\.transfers\.abortActive\(\);[\s\S]*return err;/);
  assert.match(source, /parseFromSlice\(Request,[\s\S]*\) catch \{[\s\S]*self\.transfers\.abortActive\(\);[\s\S]*return error\.InvalidPayload;/);
});

test('desktop OAuth preserves a worker failure category for runtime diagnostics', () => {
  const source = read('src/main.zig');

  assert.match(source, /failure: anyerror,/);
  assert.match(source, /self\.outcome = \.\{ \.failure = err \};/);
  assert.match(source, /runtime\.recordDispatchError\("oauth", err\);/);
});

test('MCP OAuth maps a safe Agent error status instead of discarding it', () => {
  const source = read('src/main.zig');

  assert.match(source, /try mcp_bridge\.ensureConnected\(public\);/);
});

test('loopback callback describes pending completion instead of claiming sign-in success', () => {
  const source = read('src/oauth.zig');

  assert.match(source, /Finishing sign-in/);
  assert.doesNotMatch(source, /You can return to Keco Studio/);
});

test('desktop dependencies and popup patch are pinned to Native SDK 0.10.1', () => {
  const packageJson = JSON.parse(read('package.json'));
  const patch = read('patches/native-sdk-0.10.1-popup-block.patch');

  assert.equal(packageJson.devDependencies['@native-sdk/cli'], '0.10.1');
  assert.match(patch, /add_NewWindowRequested/);
  assert.match(patch, /ICoreWebView2NewWindowRequestedEventArgs/);
  assert.match(patch, /put_Handled\(TRUE\)/);
});

test('Windows credentials honor the Native SDK 2560-byte cross-platform contract', () => {
  const source = read('node_modules/@native-sdk/cli/src/platform/windows/webview2_host.cpp');

  assert.match(source, /constexpr size_t kNativeSdkCredentialBlobMaxBytes = 5 \* 512;/);
  assert.match(source, /if \(secret_len > kNativeSdkCredentialBlobMaxBytes\) return -4;/);
  assert.doesNotMatch(source, /secret_len > CRED_MAX_CREDENTIAL_BLOB_SIZE/);
});

test('desktop build package fingerprint matches the Native SDK template for keco_studio', () => {
  assert.match(read('build.zig.zon'), /\.fingerprint = 0x6ded5f995a707070,/);
});

test('desktop release workflow is owned at the repository root', () => {
  const workflow = read('.github/workflows/release-desktop.yml');
  const build = read('build.zig');

  assert.doesNotMatch(workflow, /(?:^|[\s"'])desktop\//);
  assert.match(workflow, /zig build -Dtarget=x86_64-windows-gnu -Dplatform=windows -Doptimize=ReleaseFast/);
  assert.match(workflow, /zig build -Dtarget=x86_64-macos -Dplatform=macos -Doptimize=ReleaseFast/);
  assert.match(workflow, /zig build -Dtarget=aarch64-macos -Dplatform=macos -Doptimize=ReleaseFast/);
  assert.match(workflow, /hdiutil detach -quiet -force "\$mount_point" \|\| true/);
  assert.equal((build.match(/\.win32_manifest = nativeSdkPath\(b, native_sdk_path, "assets\/native-sdk\.manifest"\);/g) ?? []).length, 3);
  assert.match(workflow, /-Dsupabase-anon-key="\$\{\{ secrets\.NEXT_PUBLIC_SUPABASE_ANON_KEY \}\}"/);
  assert.match(workflow, /SKILL_PUBLIC_KEY_HEX: "\$\{\{ vars\.KECO_SKILL_ED25519_PUBLIC_KEY_HEX \}\}"/);
  assert.equal((workflow.match(/-Dskill-public-key-hex=/g) ?? []).length, 6);
  assert.match(workflow, /\^\[0-9a-f\]\{64\}\$/);
  assert.equal((workflow.match(/zig build test /g) ?? []).length, 3);
});

test('desktop release workflow exposes the correlation id in its run identity', () => {
  const workflow = read('.github/workflows/release-desktop.yml');

  assert.match(workflow, /^run-name: .*\$\{\{ inputs\.release_id \}\}/m);
});

test('desktop release workflow only creates authenticated idempotent drafts', () => {
  const workflow = read('.github/workflows/release-desktop.yml');
  const draftJob = workflow.slice(workflow.indexOf('  draft:'));
  const requiredInputs = [
    'product_version',
    'web_commit',
    'desktop_commit',
    'desktop_protocol_version',
    'release_id',
    'publish_mode',
  ];

  for (const input of requiredInputs) {
    assert.match(workflow, new RegExp(`^      ${input}:\\n(?:        .+\\n)*        required: true$`, 'm'));
  }
  assert.doesNotMatch(workflow, /^      version:/m);
  assert.match(workflow, /PUBLISH_MODE.*draft/);
  assert.match(workflow, /parseReleaseInputs/);
  assert.match(workflow, /ref: "?\$\{\{ inputs\.desktop_commit \}\}"?/);
  assert.match(workflow, /git merge-base --is-ancestor "\$DESKTOP_COMMIT" origin\/main/);
  assert.match(workflow, /desktop-protocol\.json/);
  assert.match(workflow, /DESKTOP_PROTOCOL_VERSION/);

  assert.match(workflow, /actions\/create-github-app-token@v2/);
  assert.match(workflow, /permission-contents:\s*write/);
  assert.match(workflow, /vars\.KECO_RELEASE_APP_ID/);
  assert.match(workflow, /secrets\.KECO_RELEASE_APP_PRIVATE_KEY/);
  assert.match(workflow, /Keco-Studio\/keco-studio/);
  assert.match(workflow, /product-release\.json/);
  assert.match(workflow, /releases\/tags\/v\$\{PRODUCT_VERSION\}/);
  assert.match(workflow, /git\/matching-refs\/tags\/v\$\{PRODUCT_VERSION\}/);
  assert.match(workflow, /commits\/v\$\{PRODUCT_VERSION\}/);
  for (const field of ['draft', 'prerelease', 'tag_name', 'assets']) {
    assert.match(workflow, new RegExp(field));
  }
  assert.match(workflow, /targetCommitish/);
  assert.match(workflow, /reserved/);
  assert.match(workflow, /desktop_ready/);

  assert.match(workflow, /RUNNER_TEMP|runner\.temp/);
  assert.doesNotMatch(workflow, /create-release-manifest\.mjs[^\n]* app\.json/);
  assert.equal((workflow.match(/-Dproduct-version=/g) ?? []).length, 6);
  assert.equal((workflow.match(/-Dweb-commit=/g) ?? []).length, 6);
  assert.equal((workflow.match(/-Drelease-id=/g) ?? []).length, 6);
  assert.equal((workflow.match(/verify-packaged-version\.mjs/g) ?? []).length, 3);
  assert.match(workflow, /create-desktop-release-metadata\.mjs/);
  assert.match(workflow, /verify-desktop-release-metadata\.mjs/);
  assert.match(workflow, /assert-release-assets\.mjs/);

  assert.match(draftJob, /--method POST "repos\/Keco-Studio\/keco-desktop\/releases" --input create-release\.json/);
  assert.match(draftJob, /draft: true/);
  assert.match(workflow, /git\/refs[^\n]*ref=refs\/tags\/\$\{tag\}[^\n]*sha=\$DESKTOP_COMMIT/);
  assert.match(workflow, /releases\?per_page=100/);
  assert.match(workflow, /release\.releaseId === process\.env\.RELEASE_ID/);
  assert.match(workflow, /repos\/Keco-Studio\/keco-desktop\/releases\/\$RECOVERY_RELEASE_ID/);
  const lockDesktopTag = workflow.indexOf('ref=refs/tags/${tag}');
  const createDraft = workflow.indexOf('--method POST "repos/Keco-Studio/keco-desktop/releases"');
  assert.ok(lockDesktopTag >= 0 && createDraft > lockDesktopTag, 'desktop tag must be locked before creating its draft release');
  assert.doesNotMatch(workflow, /--generate-notes/);
  assert.doesNotMatch(draftJob, /gh release (?:view|download|upload)/);
  assert.match(draftJob, /Accept: application\/octet-stream/);
  assert.match(draftJob, /upload_url/);
  assert.match(draftJob, /--input "\$path"/);
  assert.match(workflow, /plan-desktop-draft-assets\.mjs/);
  assert.match(workflow, /verify-desktop-draft-attestation\.mjs/);
  assert.match(workflow, /missing-release-assets\.txt/);
  assert.match(workflow, /databaseId/);
  assert.match(workflow, /body/);
  const planner = workflow.indexOf('node scripts/plan-desktop-draft-assets.mjs');
  const finalMetadata = workflow.indexOf('node scripts/create-desktop-release-metadata.mjs', planner);
  const bodyUpdate = workflow.indexOf('--method PATCH', finalMetadata);
  const installerUpload = workflow.indexOf('for path in "${missing_assets[@]}"');
  const metadataUpload = workflow.indexOf('upload_release_asset release-assets/desktop-release.json');
  assert.ok(planner >= 0 && finalMetadata > planner, 'final metadata must be regenerated after merging existing assets');
  assert.ok(bodyUpdate > finalMetadata && installerUpload > bodyUpdate, 'draft attestation body must be updated before installer upload');
  assert.ok(installerUpload >= 0 && metadataUpload > installerUpload, 'desktop-release.json must be uploaded after all installers');
  assert.doesNotMatch(workflow, /--draft=false/);
  assert.doesNotMatch(workflow, /gh release edit/);
});

test('desktop workflow scopes each GitHub App token to the one repository and permission it needs', () => {
  const workflow = read('.github/workflows/release-desktop.yml');
  const validateJob = workflow.slice(workflow.indexOf('  validate:'), workflow.indexOf('  build-windows:'));
  const draftJob = workflow.slice(workflow.indexOf('  draft:'));

  assert.match(validateJob, /permission-contents:\s*read/);
  assert.match(validateJob, /repositories:\s*\|\s*\n\s+keco-studio/);
  assert.doesNotMatch(validateJob, /repositories:[\s\S]*keco-desktop/);
  assert.match(draftJob, /permission-contents:\s*write/);
  assert.match(draftJob, /repositories:\s*\|\s*\n\s+keco-desktop/);
  assert.doesNotMatch(draftJob, /repositories:[\s\S]*keco-studio/);
});

test('desktop workflow dry runs upload verified artifacts without touching releases', () => {
  const workflow = read('.github/workflows/release-desktop.yml');

  assert.match(workflow, /^      dry_run:\n(?:        .+\n)*        type: boolean$/m);
  assert.match(workflow, /dry_run:[\s\S]*default: false/);
  assert.match(workflow, /name: Verify desktop commit belongs to main\n        if: \$\{\{ !inputs\.dry_run \}\}/);
  assert.match(workflow, /name: Validate Studio release reservation\n        if: \$\{\{ !inputs\.dry_run \}\}/);
  assert.match(workflow, /name: Upload dry-run release artifacts\n        if: \$\{\{ inputs\.dry_run \}\}/);
  assert.match(workflow, /name: desktop-release-dry-run/);
  assert.match(workflow, /path: release-assets\/\*/);
  assert.match(workflow, /name: Create or reuse exact draft release\n        if: \$\{\{ !inputs\.dry_run \}\}/);
});

test('Windows installer creates Start Menu and desktop shortcuts with the Keco icon', () => {
  const installer = read('installer/KecoStudio.iss');
  const shortcutContract = /Filename: "\{app\}\\bin\\keco-studio\.exe"; WorkingDir: "\{app\}\\bin"; IconFilename: "\{app\}\\app-icon\.ico"/g;

  assert.match(installer, /Name: "\{autoprograms\}\\Keco Studio"/);
  assert.match(installer, /Name: "\{autodesktop\}\\Keco Studio"/);
  assert.equal((installer.match(shortcutContract) ?? []).length, 2);
});

test('tracked manifests use development versions and packaging uses the release input', () => {
  const packageJson = JSON.parse(read('package.json'));
  const packageLock = JSON.parse(read('package-lock.json'));
  const manifest = JSON.parse(read('app.json'));
  const build = read('build.zig');

  assert.equal(packageJson.version, '0.0.0-development');
  assert.equal(packageLock.version, '0.0.0-development');
  assert.equal(packageLock.packages[''].version, '0.0.0-development');
  assert.equal(manifest.version, '0.0.0');
  assert.doesNotMatch(build, /0\.1\.0/);
  assert.match(build, /const product_version =/);
  assert.match(build, /options\.addOption\(\[\]const u8, "product_version", product_version\)/);
  assert.match(build, /b\.fmt\("zig-out\/package\/\{s\}-\{s\}-\{s\}-\{s\}\{s\}"[\s\S]*product_version/);
});
