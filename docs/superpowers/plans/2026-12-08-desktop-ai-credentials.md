# Desktop AI Credentials Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add fixed-provider, OS-backed AI credential management to Keco Desktop and expose a write-only configuration surface on the shared `/account` page.

**Architecture:** `keco-desktop` implements a focused credential manager over a narrow injectable store interface, then registers status/set/delete bridge commands restricted to the production Keco origin. `keco-studio` extends `desktopRuntime` with typed credential functions and renders a desktop-only account section; stored secret values never cross from native code back to JavaScript.

**Tech Stack:** Zig 0.16, Native SDK 0.10.1, Windows Credential Manager, macOS Keychain, TypeScript 5.9, React 19, Next.js 16, Jest 30, Testing Library.

**Spec:** `docs/superpowers/specs/2026-12-08-desktop-ai-credentials-design.md`

## Global Constraints

- Providers are exactly `openai`, `anthropic`, and `keco`.
- Credential accounts are fixed native constants under service `dev.keco.studio`; JavaScript never supplies an account or service name.
- Bridge operations are status, set, and delete only. No stored-secret read command or browser fallback may exist.
- Secrets are valid UTF-8 of 1 through 2,560 encoded bytes, with no NUL and no leading or trailing Unicode whitespace.
- Native confirmation is required before set, replace, or delete; cancellation must preserve existing state.
- Secrets never enter logs, files, URLs, analytics, browser persistence, React Query, server actions, or network requests.
- Automated native tests use an in-memory credential store, never the developer or CI machine's live credential store.
- Existing OAuth, link, download, account, MCP, and browser behavior must remain unchanged.

---

### Task 1: Native credential domain and hermetic store contract

**Files:**
- Create: `src/ai_credentials.zig`
- Create: `tests/ai_credentials.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Produces `Provider`, `providerLabel`, `providerAccount`, `validateSecret`, `CredentialStore`, `Manager`, `Status`, `MutationResult`, and stable credential errors.
- `Manager.status(store)`, `Manager.set(store, provider, secret, confirm)`, and `Manager.delete(store, provider, confirm)` are consumed by Task 2.

- [ ] **Step 1: Write failing provider and secret-validation tests**

Create table-driven tests with literal expected accounts:

```zig
test "providers map only fixed ids to stable accounts" {
    try std.testing.expectEqualStrings("ai-provider.openai.api-key", ai.providerAccount(try ai.Provider.parse("openai")));
    try std.testing.expectEqualStrings("ai-provider.anthropic.api-key", ai.providerAccount(try ai.Provider.parse("anthropic")));
    try std.testing.expectEqualStrings("ai-provider.keco.api-token", ai.providerAccount(try ai.Provider.parse("keco")));
    try std.testing.expectError(error.InvalidProvider, ai.Provider.parse("gemini"));
}

test "secret validation enforces the cross-platform boundary" {
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(""));
    try ai.validateSecret(&([_]u8{'a'} ** 2560));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(&([_]u8{'a'} ** 2561)));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret(" key"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("key\x00tail"));
    try std.testing.expectError(error.InvalidSecret, ai.validateSecret("\xff"));
}
```

- [ ] **Step 2: Wire and run the native test target to verify RED**

Add an `ai_credentials` module and `tests/ai_credentials.test.zig` artifact beside the existing focused test artifacts in `build.zig`.

Run: `node_modules/.bin/native test . --yes -Dplatform=null`

Expected: FAIL because `src/ai_credentials.zig` does not exist or the required declarations are absent.

- [ ] **Step 3: Implement the fixed provider and validation API**

Implement:

```zig
pub const Provider = enum {
    openai,
    anthropic,
    keco,

    pub fn parse(value: []const u8) !Provider {
        if (std.mem.eql(u8, value, "openai")) return .openai;
        if (std.mem.eql(u8, value, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, value, "keco")) return .keco;
        return error.InvalidProvider;
    }
};

pub const service = "dev.keco.studio";
pub const max_secret_bytes: usize = 2560;

pub fn providerAccount(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "ai-provider.openai.api-key",
        .anthropic => "ai-provider.anthropic.api-key",
        .keco => "ai-provider.keco.api-token",
    };
}

pub fn providerLabel(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "OpenAI API Key",
        .anthropic => "Anthropic API Key",
        .keco => "Keco API Token",
    };
}

pub fn validateSecret(secret: []const u8) !void {
    if (secret.len == 0 or secret.len > max_secret_bytes) return error.InvalidSecret;
    if (!std.unicode.utf8ValidateSlice(secret)) return error.InvalidSecret;
    if (std.mem.indexOfScalar(u8, secret, 0) != null) return error.InvalidSecret;
    if (isUnicodeWhitespace(firstCodepoint(secret)) or isUnicodeWhitespace(lastCodepoint(secret))) {
        return error.InvalidSecret;
    }
}
```

Implement `firstCodepoint` and `lastCodepoint` with
`std.unicode.utf8ByteSequenceLength`/`utf8Decode`. Implement
`isUnicodeWhitespace` as an explicit switch covering U+0009–U+000D, U+0020,
U+0085, U+00A0, U+1680, U+2000–U+200A, U+2028, U+2029, U+202F, U+205F,
and U+3000; do not trim or normalize.

- [ ] **Step 4: Run focused tests to verify GREEN**

Run: `node_modules/.bin/native test . --yes -Dplatform=null`

Expected: provider and validation tests pass.

- [ ] **Step 5: Write failing manager behavior tests with a fake store**

The fake store implements real in-memory set/get/delete effects and exposes no
production-only cleanup methods. Use a literal seeded credential and assert
the store's resulting value, not mock call counts. The central cancellation
test is:

```zig
test "cancelled replacement preserves the old secret" {
    var fake = FakeStore.init();
    defer fake.deinit();
    try fake.seed(.openai, "old-secret");
    var manager = ai.Manager{};
    defer manager.deinit();
    var confirmation = ConfirmationRecorder{ .answer = false };

    try std.testing.expectEqual(
        ai.MutationResult.cancelled,
        try manager.set(fake.store(), .openai, "new-secret", confirmation.callback()),
    );
    try std.testing.expectEqualStrings("old-secret", fake.value(.openai).?);
    try std.testing.expectEqual(ai.ConfirmationAction.replace, confirmation.last_action.?);
}
```

Add separate tests named `status returns only configured booleans`, `save and
replace require confirmation`, `delete is confirmed and absent delete is
idempotent`, `locked denied and unavailable outcomes remain distinct`, `an
overlapping operation fails busy`, and `owned secret scratch is zero after
every exit`. The mutation each test catches is a missing store effect,
incorrect account, mutation before confirmation, collapsed platform failure,
missing busy guard, or missing wipe. For the wipe test, the fake store records
the borrowed secret slice passed to `set_fn`; after `Manager.set` returns,
assert every byte in that still-live manager scratch slice is zero.

- [ ] **Step 6: Run tests to verify RED**

Run: `node_modules/.bin/native test . --yes -Dplatform=null`

Expected: FAIL because `CredentialStore` and `Manager` behavior is absent.

- [ ] **Step 7: Implement the manager and injected store**

Use a function-pointer store that mirrors only the needed effects:

```zig
pub const CredentialStore = struct {
    context: *anyopaque,
    get_fn: *const fn (*anyopaque, Provider, []u8) anyerror!?[]const u8,
    set_fn: *const fn (*anyopaque, Provider, []const u8) anyerror!void,
    delete_fn: *const fn (*anyopaque, Provider) anyerror!bool,
};

pub const ConfirmationAction = enum { save, replace, delete };

pub const Confirmation = struct {
    context: *anyopaque,
    ask_fn: *const fn (*anyopaque, Provider, ConfirmationAction) anyerror!bool,
};

pub const Manager = struct {
    busy: bool = false,
    scratch: [max_secret_bytes]u8 = [_]u8{0} ** max_secret_bytes,

    pub fn status(self: *Manager, store: CredentialStore) !Status;
    pub fn set(self: *Manager, store: CredentialStore, provider: Provider, secret: []const u8, confirmation: Confirmation) !MutationResult;
    pub fn delete(self: *Manager, store: CredentialStore, provider: Provider, confirmation: Confirmation) !MutationResult;
    pub fn deinit(self: *Manager) void;
};
```

Define each declared method in the same file. Acquire/release `busy` with
`defer`, wipe scratch with `defer`, and translate store errors into
`CredentialLocked`, `CredentialDenied`, or `CredentialUnavailable` without
including platform text. `status` checks all three provider accounts; `set`
checks existence before asking `.save` or `.replace`, then copies the validated
secret into scratch and writes it; `delete` asks `.delete` before an idempotent
store deletion. All paths release `busy` and clear scratch.

- [ ] **Step 8: Run native tests and commit Task 1**

Run: `node_modules/.bin/native test . --yes -Dplatform=null`

Expected: all native focused tests pass.

Commit:

```bash
git add src/ai_credentials.zig tests/ai_credentials.test.zig build.zig
git commit -m "feat: add native AI credential manager"
```

### Task 2: Origin-scoped credential bridge and OS store adapter

**Files:**
- Modify: `app.json`
- Modify: `src/main.zig`
- Modify: `tests/desktop-shell-static.test.mjs`
- Test: `tests/ai_credentials.test.zig`

**Interfaces:**
- Consumes Task 1's fixed `Provider`, `Manager`, and `CredentialStore`.
- Produces `desktop.ai_credentials_status`, `desktop.ai_credentials_set`, and `desktop.ai_credentials_delete` for Task 3.

- [ ] **Step 1: Write failing static bridge tests**

Assert observable manifest and shell behavior:

```js
assert.deepEqual(manifest.permissions, ['credentials']);
assert.ok(manifest.capabilities.includes('credentials'));
for (const name of ['desktop.ai_credentials_status', 'desktop.ai_credentials_set', 'desktop.ai_credentials_delete']) {
  assert.deepEqual(manifest.bridge.commands.find((command) => command.name === name), {
    name,
    origins: ['https://keco-studio-main.vercel.app'],
  });
}
assert.equal(manifest.bridge.commands.some(({ name }) => /credentials_get|credential_read/.test(name)), false);
```

Also assert native registration, fixed service/account usage through the domain module, and stable `responder.fail` error codes rather than raw error strings.

- [ ] **Step 2: Run static tests to verify RED**

Run: `npm run test:static`

Expected: FAIL because the manifest and handlers do not contain credential support.

- [ ] **Step 3: Add credential capability, permission, and bridge declarations**

Update `app.json` to add only `credentials` to permissions and capabilities and add the three origin-scoped command declarations. Do not add `filesystem` or a read command.

- [ ] **Step 4: Implement production store and handlers**

In `main.zig`:

- add one `ai_credentials.Manager` field and expand the handler array;
- adapt `runtime.options.platform.services.getCredential`, `setCredential`, and `deleteCredential` to the fixed service/account mapping;
- treat `CredentialNotFound` as absent and map locked/denied/all-other failures through Task 1;
- status returns the exact three booleans;
- set parses with owned allocation, copies into the manager's bounded buffer, wipes owned secret bytes on every exit, asks native Save/Replace confirmation, then writes;
- delete asks native Delete confirmation before mutation;
- bridge failures call `responder.fail` with a stable code/message pair and do not return raw `@errorName` or platform messages;
- `stop` calls `credentials.deinit()` without deleting stored entries.

- [ ] **Step 5: Run static and native tests to verify GREEN**

Run: `npm run check`

Run: `node_modules/.bin/native test . --yes -Dplatform=null`

Expected: all desktop tests pass and the manifest validates.

- [ ] **Step 6: Commit Task 2**

```bash
git add app.json src/main.zig tests/desktop-shell-static.test.mjs
git commit -m "feat: expose secure AI credential bridge"
```

### Task 3: Typed web runtime credential adapter

**Files:**
- Modify: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/src/lib/desktopRuntime.ts`
- Modify: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/tests/unit/desktop-runtime.test.ts`

**Interfaces:**
- Consumes Task 2 bridge command/result names.
- Produces `DesktopAiProvider`, `DesktopAiCredentialStatus`, `DesktopCredentialError`, `getDesktopAiCredentialStatus`, `setDesktopAiCredential`, and `deleteDesktopAiCredential` for Task 4.

- [ ] **Step 1: Write failing adapter tests**

Add tests that verify exact payloads and real returned values:

```ts
await expect(getDesktopAiCredentialStatus()).resolves.toEqual({ openai: true, anthropic: false, keco: true });
expect(invoke).toHaveBeenCalledWith('desktop.ai_credentials_status', {});

await expect(setDesktopAiCredential('openai', 'sk-local')).resolves.toBe('saved');
expect(invoke).toHaveBeenCalledWith('desktop.ai_credentials_set', { provider: 'openai', secret: 'sk-local' });

await expect(deleteDesktopAiCredential('keco')).resolves.toBe('deleted');
expect(invoke).toHaveBeenCalledWith('desktop.ai_credentials_delete', { provider: 'keco' });
```

Separate tests cover cancellation, browser unavailability, invalid provider through runtime input, empty/whitespace/NUL/2,561-byte/multibyte limits, malformed native responses, and native codes `busy`, `credential_locked`, `credential_denied`, and `credential_unavailable`.

- [ ] **Step 2: Run focused web tests to verify RED**

Run: `npx jest --runInBand tests/unit/desktop-runtime.test.ts`

Expected: FAIL because credential exports and command union entries are absent.

- [ ] **Step 3: Implement focused adapter functions**

Add closed types and validate with `TextEncoder().encode(secret).byteLength`. Reject leading/trailing Unicode whitespace with `secret.trim() !== secret` and reject NUL. Validate every response structurally. Map a native rejection's stable `code` or message token to a `DesktopCredentialError` whose `code` is one of the documented values; never interpolate the rejected error or secret into user-facing text.

Do not add a credential read function or browser fallback.

- [ ] **Step 4: Run focused and call-site tests to verify GREEN**

Run:

```bash
npx jest --runInBand tests/unit/desktop-runtime.test.ts tests/unit/desktop-runtime-browser-navigation.test.ts tests/unit/desktop-runtime-call-sites.test.ts
```

Expected: all adapter and existing migration tests pass.

- [ ] **Step 5: Commit Task 3**

```bash
git add src/lib/desktopRuntime.ts tests/unit/desktop-runtime.test.ts
git commit -m "feat: add desktop AI credential adapter"
```

### Task 4: Desktop AI Providers account section

**Files:**
- Create: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/src/components/account/DesktopAiProviders.tsx`
- Create: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/src/components/account/DesktopAiProviders.module.css`
- Create: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/tests/unit/account/desktop-ai-providers.test.tsx`
- Modify: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8/src/app/(dashboard)/account/page.tsx`

**Interfaces:**
- Consumes Task 3 adapter functions and types.
- Produces the user-visible account configuration workflow; no further task consumes secret values.

- [ ] **Step 1: Write failing browser and desktop rendering tests**

Use the real component and mock only the bridge boundary. The browser contract
test is:

```tsx
it('shows only the desktop explanation in a browser', () => {
  render(<DesktopAiProviders />);
  expect(screen.getByText('Local AI provider credentials can only be configured in Keco Desktop.')).toBeTruthy();
  expect(screen.queryAllByRole('textbox')).toHaveLength(0);
  expect(screen.queryByRole('button', { name: /save|replace|delete/i })).toBeNull();
});
```

Add separate tests named `loads three provider rows without rendering a stored
secret`, `saves a new secret clears the input and refreshes status`, `replaces
a configured secret through the same write-only flow`, `deletes a configured
secret and refreshes status`, `treats native cancellation as silent and clears
the input`, `shows retry without claiming status when status loading fails`,
and `shows stable locked denied unavailable and busy errors without the
secret`. Desktop tests assert password inputs are initially and finally empty,
and the DOM never contains the literal `sk-local-secret` after completion.

- [ ] **Step 2: Run the component test to verify RED**

Run: `npx jest --runInBand tests/unit/account/desktop-ai-providers.test.tsx`

Expected: FAIL because the component does not exist.

- [ ] **Step 3: Implement the account section**

Render a fixed provider definition array with labels `OpenAI`, `Anthropic`, and `Keco self-hosted service`. On browser render, show only `Local AI provider credentials can only be configured in Keco Desktop.`

On desktop:

- load status in `useEffect` without caching;
- keep one controlled password value per provider only while editing;
- disable all mutation controls during a mutation;
- call Save or Replace according to status and Delete only when configured;
- clear the relevant password value in `finally`, including cancellation and failure;
- refresh native status only after `saved` or `deleted`;
- ignore cancellation without an error;
- render stable adapter error messages and a status Retry action;
- disclose device/OS-user scope and persistence after Keco logout.

Use a focused CSS module matching the existing account typography and spacing. Do not add a new route or alter global navigation.

- [ ] **Step 4: Mount the section on `/account` and run tests**

Insert `<DesktopAiProviders />` in the existing narrow account column before email settings.

Run:

```bash
npx jest --runInBand tests/unit/account/desktop-ai-providers.test.tsx tests/unit/auth/account-email-settings.test.tsx tests/unit/desktop-runtime.test.ts tests/unit/desktop-runtime-browser-navigation.test.ts tests/unit/desktop-runtime-call-sites.test.ts
npm run typecheck
```

Expected: all focused tests and typechecking pass.

- [ ] **Step 5: Commit Task 4**

```bash
git add src/components/account/DesktopAiProviders.tsx src/components/account/DesktopAiProviders.module.css tests/unit/account/desktop-ai-providers.test.tsx 'src/app/(dashboard)/account/page.tsx'
git commit -m "feat: add desktop AI provider settings"
```

### Task 5: Cross-repository regression and documentation

**Files:**
- Modify: `docs/desktop.md`
- Modify: `docs/qa/2026-12-05-desktop-parity-0.1.8-verification.md`

**Interfaces:**
- Consumes the complete native and web feature.
- Produces release-facing limitations and fresh verification evidence.

- [ ] **Step 1: Update product documentation**

Document that the desktop app can locally store three provider credentials in the OS credential store, that web content cannot retrieve them, and that no local AI, Skills, or MCP execution has been added yet.

- [ ] **Step 2: Run fresh desktop verification**

Run:

```bash
npm run check
node_modules/.bin/native test . --yes -Dplatform=null
```

Expected: all desktop static and Zig tests pass. If Zig 0.16 remains unavailable, record that exact environment limitation and do not claim the Zig suite ran.

- [ ] **Step 3: Run fresh web verification**

Run the focused account/runtime suite, the previous phase-one 28-suite regression groups, and `npm run typecheck`. Record exact suite and test counts from output.

- [ ] **Step 4: Check diffs and secret guards**

Run `git diff --check` in both repositories and search the changed feature for credential read commands, browser persistence, fetch, and secret logging. Inspect matches; only intentional test assertions or explanatory prose may remain.

- [ ] **Step 5: Commit documentation and verification evidence**

```bash
git add docs/desktop.md docs/qa/2026-12-05-desktop-parity-0.1.8-verification.md
git commit -m "docs: verify desktop AI credential foundation"
```
