# Keco Studio Desktop/Web Parity Audit

**Date:** 2026-12-04
**Desktop baseline:** `keco-desktop` `f7fe87f`, release `v0.1.7`
**Web baseline:** `keco-studio` `origin/main` `8797df66`; working branch `af063759`

## Executive summary

The desktop application still loads the deployed Keco Studio web product, so
normal web UI and server changes do not require a new desktop export. A new
desktop release is required only when the native shell, installer, permissions,
bridge commands, or navigation behavior changes.

The current shell passes its static contract and the web application's focused
desktop tests pass. The audit found two deterministic compatibility gaps and
one installer UX defect:

1. Stripe Checkout and `mailto:` navigation are outside the shell's only
   allowed origin and are not on its external-link allowlist.
2. `window.open` and `target="_blank"` are deliberately blocked, while the
   current web product uses them for media previews, document links, and some
   downloads.
3. The Windows installer creates a Start Menu shortcut only. It creates no
   desktop shortcut, and the shortcut does not explicitly use the installed
   `app-icon.ico`.

Local API hosting, local Skills execution, and a desktop MCP client are not
parity defects. They are new native capabilities and need separate designs.

## Automated evidence

| Check | Result |
| --- | --- |
| Desktop dependency install | Passed; 0 audit vulnerabilities |
| Desktop static contract (`npm run check`) | Passed; 7/7 tests |
| Web desktop auth/mode tests | Passed; 4 suites, 15 tests |
| Web focused payment/media/export/MCP/plugin tests | Passed; 11 suites, 112 tests |
| Web TypeScript typecheck | Passed |
| Production `/projects?desktop=1` reachability | Passed; HTTP 200 on 3/3 retries |
| Published desktop workflow | `v0.1.7` succeeded for Windows x64, macOS x64, and macOS arm64 |

The local host did not have Zig 0.16.0 or a GUI browser. Downloading a temporary
Zig toolchain from the official host was stopped after the transfer rate made
the attempt impractical. Cross-platform packaging evidence therefore comes
from the existing successful GitHub Actions workflow, which builds on the
required Windows and macOS runners.

## Compatibility matrix

| Area | Shared with web | Desktop-specific result |
| --- | --- | --- |
| Account, projects, tables, documents, GDS/GDD, Create Map, agent chat | Yes | Same deployed web UI and APIs; focused static/type tests pass |
| Email/password authentication | Yes | Designed to work; requires installed-app session acceptance |
| Google authentication | Web UI plus native bridge | Automated bridge/handoff tests pass; real browser callback remains a controlled acceptance |
| File upload | Web file input | No native filesystem permission is needed for the WebView file chooser, but Windows/macOS runtime acceptance is still required |
| Blob/document/scene download | Web download APIs | Compatibility is not proven; popup-based downloads are at risk |
| Media preview and document external links | Web `window.open` | Blocked by the shell's popup policy |
| Billing | Web Stripe Checkout | Checkout navigation is outside the allowed origin and is at high risk of being blocked |
| Enterprise contact | Web `mailto:` navigation | Not present in the external-link allowlist |
| Remote Keco MCP | Existing account-scoped HTTPS MCP | Web page can show/copy Codex and Claude setup commands; the desktop app does not run either client |
| Keco Skills/plugins | Stored in the web repository for external agent clients | No local desktop Skill runtime |
| Local API and local MCP servers | No | Not implemented; requires a new native capability host |
| Offline mode | No | Not supported by design |

## Confirmed source findings

### Installer and icon

`installer/KecoStudio.iss` declares only an `{autoprograms}` shortcut. It has no
`{autodesktop}` entry and no `IconFilename`, which matches the observed manual
shortcut and generic icon experience.

### Navigation policy

`app.json` permits in-window navigation only to
`https://keco-studio-main.vercel.app`. Its system-browser allowlist contains
only the Supabase Google authorization URL. The pinned Windows host patch marks
every new-window request handled without opening it.

The current web product directly uses external navigation or popup behavior in
these user-facing flows:

- Stripe Checkout and enterprise email contact;
- non-image media preview and "Open in new tab";
- document links;
- map, asset, and other download links that may request a new window.

### Documentation drift

The web repository's `docs/desktop.md` still describes the initial
email/password-only release and says Google login remains in the browser. The
current desktop shell and web integration now implement native Google OAuth,
so that document is stale.

## Required installed-app acceptance

Run these checks on Windows x64 and both supported macOS architectures before a
new release:

1. Install as a normal user; confirm Start Menu/Applications and desktop icons.
2. Sign in with email/password, restart, verify session restoration, and log out.
3. Complete Google sign-in in the system browser and verify immediate handoff.
4. Upload every supported file class through the WebView chooser.
5. Export a table, document, scene, and map; verify the downloaded bytes.
6. Open image, audio/video/file previews and document links.
7. Start Stripe test-mode Checkout and return through success/cancel URLs.
8. Open the MCP page and verify copied Codex/Claude commands.
9. Uninstall and confirm the application directory is removed.

Paid generation and real Stripe purchases must not be triggered by ordinary
automation. Record them as controlled acceptance evidence.

## Recommended next release scope

Release `0.1.8` should be created only after these bounded changes are approved
and implemented:

1. Create Start Menu and desktop shortcuts with the explicit Keco icon.
2. Add one reviewed external-navigation adapter shared by the web UI and native
   shell; remove direct desktop use of `window.open` and unrestricted external
   `window.location` calls.
3. Define and test download behavior separately from ordinary external links.
4. Update desktop installation and Google OAuth documentation.
5. Add cross-repository compatibility tests for the adapter contract.

After that parity release, design the local capability host as a separate
project: secure key storage, provider adapters, local project/filesystem
permissions, Skills runtime, MCP client/server lifecycle, audit logs, and user
approval boundaries.
