# Skill Management Integration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Connect the native official-Skill lifecycle to an origin-scoped desktop bridge and a shared Keco Studio UI that remains read-only in browsers.

**Architecture:** The shell supervises `KecoAgent`, translates fixed commands to authenticated IPC, owns native confirmation, and exposes cursor-based long polling. The web app uses one typed adapter; components never inspect `window.zero` or send URLs, paths, versions, permissions, or files.

**Tech Stack:** Zig 0.16, Native SDK 0.10.1, TypeScript 5.9, React 19, Next.js 16, Jest/Testing Library, Playwright.

**Spec:** `docs/superpowers/specs/2026-12-15-official-skill-installation-upgrade-design.md`

## Global Constraints

- Complete the native installer plan first and use its exact IPC method/event types.
- Preserve user changes in `../keco-studio/next-env.d.ts` and `../keco-studio/supabase/config.toml`.
- All commands allow only `https://keco-studio-main.vercel.app` and reject unknown JSON fields.
- JavaScript supplies only `skillId`, `enabled`, `operationId`, and event cursor.
- Long polls wait at most 25 seconds, return at most 32 events, and allow one outstanding poll per operation/session.
- Browser mutations return `desktop_required` and never simulate installed state.
- Native confirmation uses verified Host intent, never WebView display text.

## File map

- `src/agent_client.zig`: shell-side Host lifecycle, IPC correlation, polling, and restart.
- `src/skill_bridge.zig`: strict bridge payloads, stable errors, and confirmation.
- `src/main.zig`: handler registration only; no installer logic.
- `app.json` / `desktop-protocol.json`: origin-scoped `desktop.skills.v1` contract.
- `../keco-studio/src/lib/desktopRuntime/{types,bridge,skills}.ts`: the sole native boundary.
- `../keco-studio/src/components/account/DesktopSkillsSection.tsx`: management UI.

---

### Task 1: Origin-scoped desktop Skills bridge

**Files:**
- Create: `src/agent_client.zig`
- Create: `src/skill_bridge.zig`
- Create: `tests/skill_bridge.test.zig`
- Modify: `src/main.zig`
- Modify: `app.json`
- Modify: `desktop-protocol.json`
- Modify: `tests/desktop-shell-static.test.mjs`
- Modify: `build.zig`

**Interfaces:**
- Consumes: Agent IPC from the native installer plan.
- Produces: `desktop.skills_list`, `desktop.skills_refresh_catalog`, `desktop.skills_install`, `desktop.skills_upgrade`, `desktop.skills_set_enabled`, `desktop.skills_uninstall`, `desktop.skills_cancel_operation`, `desktop.skills_operation_events`.

- [ ] **Step 1: Add RED bridge tests**

```zig
test "install accepts only a Skill id" {
    var fake = FakeAgent.init();
    try bridge.handleInstall(fake.client(), "{\"skillId\":\"keco-create-map\"}", responder.writer());
    try std.testing.expectEqualStrings("keco-create-map", fake.last_skill_id);
    try std.testing.expectError(error.InvalidPayload,
        bridge.handleInstall(fake.client(), "{\"skillId\":\"keco-create-map\",\"url\":\"https://evil\"}", responder.writer()));
}
```

Extend static tests to require protocol version 3, capability `desktop.skills.v1`, all eight exact-origin commands, and absence of URL/path/archive/signature/permission inputs.

- [ ] **Step 2: Run RED**

Run: `zig build test && npm run test:static`

Expected: FAIL because commands and modules are absent.

- [ ] **Step 3: Implement proxy, long polling, and native confirmation**

Keep handlers in `skill_bridge.zig`. `AgentClient` retries one idempotent list/refresh after a Host crash but reconciles mutation IDs before retry. Prepare install/upgrade/uninstall/permission-changing enable through the Host, render `showMessageDialog` from verified intent, and approve with operation ID plus manifest digest.

`operation_events` accepts only:

```json
{"operationId":"opaque-id","afterSequence":12}
```

It returns at most 32 events after at most 25 seconds and rejects concurrent polls for that operation/session. Shutdown cancels polls and closes IPC without interrupting a commit.

- [ ] **Step 4: Run GREEN**

Run: `zig build test && npm run check`

Expected: PASS; malformed requests expose stable codes only.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/main.zig src/agent_client.zig src/skill_bridge.zig app.json desktop-protocol.json tests/skill_bridge.test.zig tests/desktop-shell-static.test.mjs
git commit -m "feat: expose official skills through desktop bridge"
```

### Task 2: Typed web runtime adapter

**Files:**
- Create: `../keco-studio/src/lib/desktopRuntime/types.ts`
- Create: `../keco-studio/src/lib/desktopRuntime/bridge.ts`
- Create: `../keco-studio/src/lib/desktopRuntime/skills.ts`
- Create: `../keco-studio/tests/unit/desktop/skills-runtime.test.ts`
- Modify: `../keco-studio/src/lib/desktopGoogleOAuth.ts`

**Interfaces:**
- Produces: `listSkills`, `refreshSkillCatalog`, `installSkill`, `upgradeSkill`, `setSkillEnabled`, `uninstallSkill`, `cancelSkillOperation`, `watchSkillOperation`.
- `watchSkillOperation(operationId, signal, onEvent)` owns the cursor and stops on `completed`, `failed`, `cancelled`, or `rolled_back`.

- [ ] **Step 1: Add RED adapter tests**

```ts
it('sends only the stable id to native install', async () => {
  const invoke = jest.fn(async () => ({ status: 'started', operationId: 'op-1' }));
  setDesktopBridgeForTest({ invoke });
  await installSkill('keco-create-map');
  expect(invoke).toHaveBeenCalledWith('desktop.skills_install', { skillId: 'keco-create-map' });
});

it('rejects local mutation in a browser', async () => {
  setDesktopBridgeForTest(undefined);
  await expect(installSkill('keco-create-map')).rejects.toMatchObject({ code: 'desktop_required' });
});
```

Add ordered-cursor, duplicate, gap, abort, stale-cursor, terminal-event, and unknown-response-field tests.

- [ ] **Step 2: Run RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/desktop/skills-runtime.test.ts`

Expected: FAIL because the adapter is absent.

- [ ] **Step 3: Implement the sole typed bridge boundary**

Move the shared `window.zero` declaration/guard from `desktopGoogleOAuth.ts` to `desktopRuntime/bridge.ts` while retaining OAuth behavior. Enumerate all allowed states, phases, permissions, and errors and reject unknown fields. `watchSkillOperation` advances strict sequence cursors, requests batches of 32, and aborts only the outstanding poll—not the native operation.

- [ ] **Step 4: Run GREEN**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/desktop/skills-runtime.test.ts tests/unit/auth/desktop-mode.test.ts tests/unit/auth/desktop-google-oauth.test.ts && npm run typecheck`

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add src/lib/desktopRuntime src/lib/desktopGoogleOAuth.ts tests/unit/desktop/skills-runtime.test.ts
git commit -m "feat: add typed desktop skills runtime"
```

### Task 3: Account-page Skills management UI

**Files:**
- Create: `../keco-studio/src/components/account/DesktopSkillsSection.tsx`
- Create: `../keco-studio/src/components/account/DesktopSkillsSection.module.css`
- Create: `../keco-studio/tests/unit/account/desktop-skills-section.test.tsx`
- Modify: `../keco-studio/src/app/(dashboard)/account/page.tsx`

**Interfaces:**
- Consumes: Task 2 adapter only.
- Produces: official/installed lists, details, dependencies, progress, cancel, install, upgrade, enable, disable, uninstall, and browser explanation.

- [ ] **Step 1: Add RED UI tests**

```tsx
it('shows desktop-required state without install controls in a browser', async () => {
  render(<DesktopSkillsSection runtime={browserRuntime} />);
  expect(await screen.findByText('Use Keco Desktop to install and run Skills.')).toBeInTheDocument();
  expect(screen.queryByRole('button', { name: /install/i })).toBeNull();
});

it('shows missing MCP and prevents enable', async () => {
  render(<DesktopSkillsSection runtime={runtimeWithMissingKeco} />);
  expect(await screen.findByText('Keco MCP required')).toBeInTheDocument();
  expect(screen.getByRole('button', { name: 'Enable' })).toBeDisabled();
});
```

Add install/upgrade progress, pre-commit cancel, commit lock, terminal errors, permission summary, plain-text changelog, enable/disable, uninstall, and unmount-abort cases.

- [ ] **Step 2: Run RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/account/desktop-skills-section.test.tsx`

Expected: FAIL because the component is absent.

- [ ] **Step 3: Implement accessible state-driven UI**

Mount in the account page narrow column. Load through `listSkills`, render catalog text without `dangerouslySetInnerHTML`, permit one mutation, attach `AbortController` to polling, disable cancel during commit, refresh after terminal events, and map only stable errors to copy. Native dialog remains consent authority.

- [ ] **Step 4: Run GREEN**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/account/desktop-skills-section.test.tsx tests/unit/auth/account-navigation.test.ts tests/unit/auth/desktop-mode.test.ts && npm run lint -- --quiet && npm run typecheck`

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add src/components/account/DesktopSkillsSection.tsx src/components/account/DesktopSkillsSection.module.css 'src/app/(dashboard)/account/page.tsx' tests/unit/account/desktop-skills-section.test.tsx
git commit -m "feat: manage desktop skills from account page"
```

### Task 4: Cross-repository and packaged acceptance

**Files:**
- Create: `tests/skill_bridge_acceptance.test.mjs`
- Create: `../keco-studio/tests/e2e/specs/desktop-skills.spec.ts`
- Modify: `.github/workflows/release-desktop.yml`
- Modify: `../keco-studio/.github/workflows/ci.yml`

**Interfaces:**
- Produces: one shared protocol fixture proving commands, shapes, phases, and errors agree across repositories.

- [ ] **Step 1: Add RED acceptance tests**

The Node test compares `desktop-protocol.json` with the web-exported fixture: protocol 3, eight commands, all terminal phases, all stable errors. Playwright injects a fake typed bridge and covers browser read-only, install progress, cancellation, missing MCP, upgrade, and uninstall without GitHub or disk writes.

- [ ] **Step 2: Run RED**

Run: `node --test tests/skill_bridge_acceptance.test.mjs`

Run: `cd ../keco-studio && npx playwright test tests/e2e/specs/desktop-skills.spec.ts --workers=1`

Expected: FAIL until fixtures and CI are wired.

- [ ] **Step 3: Wire deterministic CI and packaged checks**

Run desktop unit/static tests in all three target jobs before packaging. Add focused web unit and mocked Playwright tests to web CI. Packaged checks require both executables, a temporary profile and local signed fixture catalog, install/upgrade/crash recovery, and a prohibited-data log scan. Never use production keys/catalog.

- [ ] **Step 4: Run final gates**

Run: `zig build test && npm run check`

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/desktop/skills-runtime.test.ts tests/unit/account/desktop-skills-section.test.tsx && npx playwright test tests/e2e/specs/desktop-skills.spec.ts --workers=1 && npm run typecheck`

Expected: PASS; unrelated web-repository changes remain untouched.

- [ ] **Step 5: Commit separately**

```bash
git add tests/skill_bridge_acceptance.test.mjs .github/workflows/release-desktop.yml
git commit -m "test: verify packaged desktop skill management"

cd ../keco-studio
git add tests/e2e/specs/desktop-skills.spec.ts .github/workflows/ci.yml src/lib/desktopRuntime
git commit -m "test: verify desktop skills management flow"
```

### Task 5: Three-platform installed-application acceptance

**Files:**
- Create: `docs/qa/2026-12-15-official-skill-installation-verification.md`
- Modify only implementation files when an observed failure has a focused regression test.

**Interfaces:**
- Consumes: packaged Windows x64, macOS Intel, and macOS Apple Silicon artifacts from Task 4.
- Produces: one evidence table with artifact digest, machine architecture, scenario result, and sanitized diagnostic reference for every required platform.

- [ ] **Step 1: Prepare a controlled signed test catalog**

Generate a catalog with a test-only key trusted only by acceptance builds. Include one initial package, one greater SemVer upgrade, one bad signature, one missing-Keco-MCP package, and one package that adds `mcp:keco:write`. Record SHA-256 digests in the QA document; do not record local paths or the private test key.

- [ ] **Step 2: Run the same matrix on all three platforms**

On Windows x64, macOS Intel, and macOS Apple Silicon: install the packaged app; install the valid Skill; reject the bad signature; upgrade; terminate `KecoAgent` during downloading and committing; restart; verify exactly one valid active version; verify missing MCP stays disabled; verify added permission and uninstall show native confirmation; verify ordinary browser mode has no install control.

Expected: every scenario passes on every platform, installed state survives an application restart, and no partial package becomes active.

- [ ] **Step 3: Inspect lifecycle and diagnostics**

Verify the Host exits with the desktop user session, stale sockets/pipes are unavailable to another user, application upgrade preserves the Skill root, and captured logs contain no absolute user path, full URL, file body, credential, OAuth token, signing key, session secret, or approval token.

- [ ] **Step 4: Run final automated gates after any repair**

Run: `zig build test && npm run check`

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/desktop/skills-runtime.test.ts tests/unit/account/desktop-skills-section.test.tsx && npm run typecheck`

Expected: PASS and the QA table contains no unresolved failure.

- [ ] **Step 5: Commit the acceptance evidence**

```bash
git add docs/qa/2026-12-15-official-skill-installation-verification.md
git commit -m "docs: verify official skill installation platforms"
```
