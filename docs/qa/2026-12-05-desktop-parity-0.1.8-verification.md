# Keco Studio Desktop Parity 0.1.8 Verification

**Date:** 2026-12-05; credential-foundation verification refreshed 2026-12-08

**Desktop branch:** `codex/desktop-parity-0.1.8`

**Web branch:** `codex/desktop-parity-0.1.8-web`

**Release status:** Not published

## Scope

This verification covers the first desktop-parity phase plus the local AI
credential foundation: secure external-link handling, bounded native saves for
small files, migrated web call sites, Windows shortcuts and icon metadata,
fixed-provider OS credential storage, the shared Account configuration UI,
cross-repository contracts, and release documentation.

The credential foundation stores OpenAI, Anthropic, and self-hosted Keco
secrets for the current OS user in Windows Credential Manager or macOS
Keychain. Web content receives configured/not-configured booleans only. This
phase does not add a local Agent, provider request runtime, Skills runtime, MCP
client/server lifecycle, offline mode, signing, notarization, or automatic
updates.

## Local automated evidence

| Check | Result |
| --- | --- |
| Desktop static contract: `npm run check` | Passed; 12/12 tests |
| Web credential/account focused suites | Passed; 5 suites, 46 tests |
| Web phase-one regression plus credential UI | Passed; 29 suites, 312 tests |
| Web desktop/link/download focused suites | Passed; 9 suites, 82 tests |
| Web payment/MCP/plugin focused suites | Passed; 13 suites, 183 tests |
| Web media/library/admin/OAuth regression suites | Passed; 6 suites, 11 tests |
| Web TypeScript: `npm run typecheck` | Passed |
| Desktop `git diff --check` | Passed |
| Web `git diff --check` | Passed |
| Zig unit tests: `native test . --yes -Dplatform=null` | Passed; 13/13 build steps, 36/36 tests |
| ReleaseFast null build: `native build . --yes -Dplatform=null` | Passed; 5/5 build steps, executable produced |

The focused web commands cover the shared desktop runtime adapter, the Desktop
AI Providers section, Google OAuth bridge typing, migrated external links,
document/library/map/asset downloads, payment routes, the MCP account page,
and Keco plugin/Skill contracts. They do not replace installed-application
acceptance.

Credential security checks confirm that the manifest adds no filesystem
permission, app-defined bridge commands expose status/set/delete only, Native
SDK's generic credential bridge remains disabled, JavaScript cannot choose a
credential service/account, and no credential value is persisted in browser
storage, logged, fetched, or returned from native code.

The first host-default native test attempt compiled 25 existing tests but could
not link the Linux application test because this workstation does not install
GTK4 or WebKitGTK 6.0. Re-running the same test graph with the SDK's hermetic
null platform compiled `main.zig`, ran all 36 tests, and avoided both live OS
credential access and unrelated Linux GUI dependencies. Windows and macOS
platform linkage remains a release-workflow and installed-artifact gate.

## Code review

The independent whole-change review found no Critical issue and identified six
Important and four Minor findings. The repair wave covered browser-only file
size behavior, delayed object-URL cleanup, same-origin absolute links, native
transfer rollback, malformed chunk cleanup, URL parsing hardening, user-visible
errors, and broader migration tests. A scoped read-only re-review marked all
ten findings addressed and found no new Critical or Important regression.

Native SDK rejects raw bridge envelopes larger than 1 MiB before the
application handler is selected. Consequently, application code cannot map
that transport-level rejection to an active transfer. Official desktop chunks
are 256 KiB before Base64 encoding and remain well below this limit; malformed
payloads that reach the application handler abort the active transfer. A
timeout or SDK pre-dispatch cleanup hook would be a separate hardening design.

## Native build gates

The release workflow now runs `zig build test` before packaging each supported
artifact:

- Windows x64;
- macOS x64;
- macOS arm64.

The workflow has been reviewed but not triggered. No 0.1.8 artifact has been
published. A successful run on all three jobs is required before release.

## Installed-application acceptance checklist

Run the following checks against the artifacts produced by the successful
three-platform workflow:

1. Install as a normal user and verify the Start Menu/Applications entry.
2. On Windows, verify the desktop shortcut is named `Keco Studio`, launches
   from the installed `bin` directory, and displays the Keco icon.
3. Sign in with email/password, restart, verify session restoration, and log
   out.
4. Complete Google sign-in in the system browser and verify immediate handoff
   to the installed application.
5. Open Stripe test Checkout, enterprise email, trusted Supabase content, and
   an unknown HTTPS link; verify unknown hosts show only the hostname in the
   native confirmation dialog.
6. Reject the unknown-host prompt and verify no browser opens.
7. Save representative document, table, map, and game-asset files; verify
   filenames and bytes, and verify cancellation produces no error toast.
8. Attempt a file larger than 64 MiB and verify it is rejected before native
   transfer begins.
9. Upload each supported file class through the WebView chooser.
10. In an ordinary browser, open Account and verify Desktop AI Providers shows
    an explanatory notice without credential inputs or mutation controls.
11. In the installed desktop app, save each provider credential, verify the
    native Save confirmation, and verify only `Configured` appears after save.
12. Cancel a Replace confirmation and verify the prior credential remains;
    then replace and delete it through the corresponding native confirmations.
13. Verify the OS credential store contains only the fixed Keco entries, no
    plaintext credential file is created, logout does not delete the entries,
    and the UI never displays a saved value.
14. Open the MCP account page and verify its Codex/Claude setup commands still
    render and copy correctly; confirm the desktop app does not claim to run a
    local Skill or MCP runtime.
15. Uninstall and verify installed shortcuts and application files are removed.

Paid generation and real Stripe purchases must not be triggered by ordinary
automation. Use test-mode or controlled acceptance evidence.

## Release decision

The source implementation can be handed off for platform verification, but
0.1.8 is not release-ready until all three native jobs pass and the installed
application checklist is completed on Windows x64, macOS x64, and macOS
arm64. Do not publish a GitHub Release before those gates are recorded.
