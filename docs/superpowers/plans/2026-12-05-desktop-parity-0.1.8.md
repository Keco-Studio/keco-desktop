# Keco Studio Desktop Parity 0.1.8 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the shared Keco Studio web application behave correctly inside the desktop shell for external links, small-file downloads, and Windows shortcuts without adding a local Agent, Skills, or MCP runtime.

**Architecture:** The web repository owns a client-only `desktopRuntime` adapter that preserves normal browser behavior and invokes a narrow native bridge only in Keco Desktop. The desktop repository owns purpose-specific URL validation and a one-transfer-at-a-time native save state machine; `main.zig` only registers the commands and connects them to Native SDK platform services.

**Tech Stack:** Next.js 16, React 19, TypeScript 5.9, Jest 30, Zig 0.16, Native SDK 0.10.1, Inno Setup, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-12-04-desktop-parity-0.1.8-design.md`

## Global Constraints

- The only trusted bridge caller is `https://keco-studio-main.vercel.app`.
- In-WebView navigation remains restricted to the Keco production origin; popups remain blocked.
- External URL payloads are at most 8 KiB and reject embedded credentials.
- `payment` permits only `https://checkout.stripe.com`; `support` permits only `mailto:sales@keco.studio` with optional subject; `content` permits HTTPS and confirms unknown hosts.
- File saves are limited to 64 MiB total and 256 KiB per decoded chunk.
- JavaScript never receives or supplies a local filesystem path.
- Only one native transfer may exist at a time; partial files are removed on cancel, failure, and shutdown.
- Browser behavior outside Keco Desktop remains unchanged.
- Skills execution, MCP client/server lifecycle, local model providers, offline support, signing, notarization, automatic updates, and public release publishing are out of scope.
- Do not publish release artifacts until Windows x64, macOS x64, macOS arm64, and installed-app acceptance pass.

## Repository Workspaces

- Desktop: `/home/ltt/project/keco-desktop`, branch `codex/desktop-parity-0.1.8`.
- Web: `/home/ltt/project/keco-studio/.worktrees/desktop-parity-0.1.8`, branch `codex/desktop-parity-0.1.8-web`, based on `origin/main`.

---

### Task 1: Native URL Policy and External-Link Bridge

**Files:**
- Create: `src/url_policy.zig`
- Create: `tests/url_policy.test.zig`
- Modify: `src/main.zig`
- Modify: `build.zig`
- Modify: `app.json`
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Consumes: Native SDK `Runtime.openExternalUrl` and `Runtime.showMessageDialog`.
- Produces: `url_policy.classify(url, purpose) !Decision`, where `Decision` is `allow`, `confirm` with a hostname, or a validation error; bridge command `desktop.open_external_url` with `{url, purpose}` and result `{status:"opened"|"cancelled"}`.

- [ ] Write failing Zig policy tests for exact Stripe checkout, sales mail, configured Supabase HTTPS, unknown HTTPS confirmation, production-origin rejection, HTTP rejection, userinfo rejection, host confusion, and 8-KiB rejection.
- [ ] Add failing static assertions for the command name, origin scope, and the absence of wildcard navigation rules.
- [ ] Run `npm run test:static` and the Zig test on a Zig 0.16 runner; verify failures are caused by the missing module and command.
- [ ] Implement `url_policy.zig` with bounded parsing and purpose-specific classification. Never return or log the full URL from the policy.
- [ ] Register `desktop.open_external_url` in `main.zig`; use a native warning dialog for `confirm`, display only the hostname, and open only after the primary response.
- [ ] Update `app.json` to declare the command without widening `external_links.allowed_urls`.
- [ ] Run `npm run check` and `zig build test`; expect all policy and shell checks to pass.
- [ ] Commit desktop changes with `feat: add secure desktop external link bridge`.

### Task 2: Native Bounded File-Transfer State Machine

**Files:**
- Create: `src/file_transfer.zig`
- Create: `tests/file_transfer.test.zig`
- Modify: `src/main.zig`
- Modify: `build.zig`
- Modify: `app.json`
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Consumes: a path selected by `Runtime.showSaveDialog`, sequential Base64 chunks, and `std.Io` file operations.
- Produces: `TransferManager.begin`, `appendChunk`, `finish`, `cancel`, and `deinit`; bridge commands `desktop.save_file_begin`, `desktop.save_file_chunk`, `desktop.save_file_finish`, and `desktop.save_file_cancel`.

- [ ] Write failing unit tests covering invalid names, invalid MIME values, size over 64 MiB, dialog cancellation, busy begin, exact offsets, invalid Base64, decoded chunks over 256 KiB, total overflow, premature finish, successful replacement, explicit cancel, write failure, and shutdown cleanup.
- [ ] Add failing static assertions that all four commands are origin-scoped and the native source enforces the size constants.
- [ ] Run the focused tests and confirm they fail because `TransferManager` and the commands do not exist.
- [ ] Implement a one-active-transfer manager. Create a sibling temporary file only after dialog acceptance, generate an opaque 128-bit transfer ID, write sequentially, flush before close, and replace the selected destination only on exact completion.
- [ ] On every validation or I/O failure, close and delete the partial file before clearing memory state; responses and diagnostics must omit paths and bytes.
- [ ] Register all save handlers in `main.zig`, route shutdown through `TransferManager.deinit`, and update the manifest command contract.
- [ ] Run `npm run check` and `zig build test`; expect all file-transfer and prior URL tests to pass.
- [ ] Commit desktop changes with `feat: add bounded native file save bridge`.

### Task 3: Browser/Desktop Runtime Adapter

**Files:**
- Create in web repo: `src/lib/desktopRuntime.ts`
- Create in web repo: `tests/unit/desktop-runtime.test.ts`
- Modify in web repo: `src/lib/desktopGoogleOAuth.ts`

**Interfaces:**
- Produces: `isDesktopRuntime(): boolean`, `openExternalUrl(url, purpose, webTarget): Promise<OpenResult>`, `saveBlob(blob, suggestedName, mimeType?): Promise<SaveResult>`, `saveUrl(url, suggestedName, mimeType?): Promise<SaveResult>`.
- Native command payloads exactly match Tasks 1 and 2. `OpenResult` is `{status:'opened'|'cancelled'}` and `SaveResult` is `{status:'saved'|'cancelled'}`.

- [ ] Write failing Jest tests for browser same-window, browser new-tab, browser mail, browser anchor download, desktop exact command payloads, cancellation, 256-KiB sequential chunks, exact offsets, 64-MiB preflight rejection, and stable native-error mapping.
- [ ] Verify the focused Jest suite fails because `desktopRuntime` is absent.
- [ ] Implement a single typed `window.zero.invoke` bridge shared with Google OAuth. Detect desktop only when the required bridge exists; do not use the `desktop=1` query alone as an authorization signal.
- [ ] Implement sequential `Blob.slice(...).arrayBuffer()` reads and Base64 encoding without constructing one whole-file Base64 string.
- [ ] Implement browser fallbacks using `window.location.assign`, `window.open(..., 'noopener,noreferrer')`, and a temporary object-URL anchor; always revoke object URLs.
- [ ] Implement `saveUrl` as authenticated `fetch` followed by `saveBlob`; surface fetch/CORS failures and never fall back to exposing a signed URL externally.
- [ ] Run `npx jest --runInBand tests/unit/desktop-runtime.test.ts` and `npm run typecheck`.
- [ ] Commit web changes with `feat: add shared desktop runtime adapter`.

### Task 4: Payment, Support, Media, and Document Links

**Files:**
- Modify in web repo: `src/components/billing/BillingPlansPage.tsx`
- Modify in web repo: `src/components/media/MediaFileUpload.tsx`
- Modify in web repo: `src/components/documents/MdxDocumentEditor.tsx`
- Modify in web repo: `src/components/agent/AssistantMarkdown.tsx`
- Modify in web repo: `src/components/agent/ChatMessage.tsx`
- Create/modify focused tests under `tests/unit/` and colocated component tests.

**Interfaces:**
- Consumes: `openExternalUrl` from Task 3.
- Produces: no direct external `window.open`, external `window.location`, or `_blank` navigation in migrated flows when the desktop bridge is present.

- [ ] Write failing component/static tests proving Stripe uses purpose `payment`, sales mail uses `support`, and media/document/assistant links use `content`.
- [ ] Verify tests fail on the current direct-navigation implementations.
- [ ] Replace direct navigation with awaited adapter calls while preserving existing browser target behavior and existing error/toast presentation.
- [ ] Ensure same-origin document/application links remain ordinary in-app navigation.
- [ ] Run the focused tests plus existing billing, media, document, assistant-message, MCP, and plugin tests.
- [ ] Commit web changes with `feat: route external links through desktop runtime`.

### Task 5: Export and Download Call-Site Migration

**Files:**
- Modify in web repo: `src/features/level-design/hooks/useLevelDesignExport.ts`
- Modify in web repo: `src/features/level-design/model/exportScene.ts`
- Modify in web repo: `src/components/documents/DocumentEditor.tsx`
- Modify in web repo: `src/components/libraries/LibraryHeader.tsx`
- Modify in web repo: `src/components/admin/GameAssetsPage.tsx`
- Modify in web repo: `src/components/agent/MapToolResultCard.tsx`
- Modify any additional production download call sites identified by the migration guard.
- Create/modify focused tests under `tests/unit/` and colocated test files.

**Interfaces:**
- Consumes: `saveBlob` and `saveUrl` from Task 3.
- Produces: all selected export/download flows save through the OS dialog in desktop and retain browser download behavior elsewhere.

- [ ] Add a failing migration-guard test that scans the agreed production paths for popup downloads, direct object-URL anchor clicks, and `_blank` download anchors.
- [ ] Add focused behavior tests for document, table, level-design, map, and game-asset downloads.
- [ ] Verify tests fail against current call sites.
- [ ] Migrate Blob producers to `saveBlob`; migrate authorized URL downloads to `saveUrl`; retain meaningful filenames and MIME types.
- [ ] Ensure cancellation produces no failure toast while actual fetch/bridge errors use the existing component error surface.
- [ ] Run focused export/download tests, the migration guard, and TypeScript typecheck.
- [ ] Commit web changes with `feat: save desktop exports through native dialog`.

### Task 6: Windows Shortcuts and Icon

**Files:**
- Modify: `installer/KecoStudio.iss`
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Produces: Start Menu and desktop shortcuts named `Keco Studio`, both targeting `{app}\bin\keco-studio.exe`, working in `{app}\bin`, and using `{app}\app-icon.ico`.

- [ ] Add failing installer assertions for both shortcut locations, target, working directory, and icon.
- [ ] Run `npm run test:static` and confirm the installer test fails on the missing desktop shortcut/icon.
- [ ] Add the two explicit Inno Setup `[Icons]` entries; rely on installer bookkeeping for uninstall cleanup.
- [ ] Run `npm run check`; expect all static checks to pass.
- [ ] Commit desktop changes with `fix: install desktop shortcut with Keco icon`.

### Task 7: Documentation and Cross-Repository Contract

**Files:**
- Modify: `docs/release.md`
- Modify in web repo: `docs/desktop.md`
- Create in web repo: `tests/unit/desktop-runtime-call-sites.test.ts`
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Consumes: exact bridge command names and payload fields from Tasks 1–3.
- Produces: matching static contracts in both repositories and accurate installation, login, external-link, download, and limitation documentation.

- [ ] Add failing cross-repository contract assertions for every command name and payload field.
- [ ] Update desktop and web documentation, including the current Google OAuth flow and the explicit exclusion of local Skills/MCP Runtime.
- [ ] Run both contract suites and confirm all command schemas match.
- [ ] Commit documentation and tests in their respective repositories.

### Task 8: Verification and Release Readiness

**Files:**
- Modify if needed: `.github/workflows/release-desktop.yml`
- Create: `docs/qa/2026-12-05-desktop-parity-0.1.8-verification.md`

**Interfaces:**
- Produces: repeatable automated evidence and a manual acceptance checklist; does not publish a release.

- [ ] Run desktop `npm run check` and, where Zig 0.16 is available, `zig build test`.
- [ ] Run web focused desktop, billing, media, document, export, MCP, and plugin suites.
- [ ] Run web `npm run typecheck` and inspect `git diff --check` in both repositories.
- [ ] Review the release workflow for Windows x64, macOS x64, and macOS arm64 artifact names without triggering publication.
- [ ] Record commands, results, environment limitations, and the installed-app acceptance checklist in the QA report.
- [ ] Use `superpowers:requesting-code-review`, resolve verified findings, then use `superpowers:verification-before-completion` before claiming completion.
- [ ] Do not publish 0.1.8; hand off the exact platform and installed-app gates still required.
