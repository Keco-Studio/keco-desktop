# Keco Studio Desktop Parity 0.1.8 Verification

**Date:** 2026-12-05; final verification refreshed 2026-12-06

**Desktop branch:** `codex/desktop-parity-0.1.8`

**Web branch:** `codex/desktop-parity-0.1.8-web`

**Release status:** Not published

## Scope

This verification covers the first desktop-parity phase: secure external-link
handling, bounded native saves for small files, migrated web call sites,
Windows shortcuts and icon metadata, cross-repository contracts, and release
documentation.

This phase does not add a local Agent, Skills runtime, MCP client/server
lifecycle, local model provider, offline mode, signing, notarization, or
automatic updates.

## Local automated evidence

| Check | Result |
| --- | --- |
| Desktop static contract: `npm run check` | Passed; 11/11 tests |
| Web desktop/link/download focused suites | Passed; 9 suites, 82 tests |
| Web payment/MCP/plugin focused suites | Passed; 13 suites, 183 tests |
| Web media/library/admin/OAuth regression suites | Passed; 6 suites, 11 tests |
| Web TypeScript: `npm run typecheck` | Passed |
| Desktop `git diff --check` | Passed |
| Web `git diff --check` | Passed |
| Zig unit tests: `zig build test` | Not run locally; Zig 0.16.0 is unavailable on this host |

The focused web commands cover the shared desktop runtime adapter, Google
OAuth bridge typing, migrated external links, document/library/map/asset
downloads, payment routes, the MCP account page, and Keco plugin/Skill
contracts. They do not replace installed-application acceptance.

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
10. Open the MCP account page and verify its Codex/Claude setup commands still
    render and copy correctly; confirm the desktop app does not claim to run a
    local Skill or MCP runtime.
11. Uninstall and verify installed shortcuts and application files are removed.

Paid generation and real Stripe purchases must not be triggered by ordinary
automation. Use test-mode or controlled acceptance evidence.

## Release decision

The source implementation can be handed off for platform verification, but
0.1.8 is not release-ready until all three native jobs pass and the installed
application checklist is completed on Windows x64, macOS x64, and macOS
arm64. Do not publish a GitHub Release before those gates are recorded.
