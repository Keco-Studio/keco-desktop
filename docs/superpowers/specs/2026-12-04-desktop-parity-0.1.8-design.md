# Keco Studio Desktop Parity 0.1.8 Design

## Goal

Release a desktop compatibility update that preserves the shared Keco Studio
web product while making external links, checkout, small-file downloads, and
Windows shortcuts behave predictably on Windows and macOS.

This design covers coordinated changes in two repositories:

- `keco-desktop`: the Native SDK shell, native bridge, installer, packaging,
  and release documentation;
- `keco-studio`: the shared web UI, desktop runtime adapter, call-site
  migrations, and web-side tests.

The desktop shell continues to load the deployed Keco Studio origin. It does
not bundle a second frontend or application server.

## Scope

Version 0.1.8 will:

1. create Windows Start Menu and desktop shortcuts with the Keco icon;
2. route desktop checkout, support contact, media links, and document links
   through one native external-link command;
3. save generated and fetched files through a bounded native file-transfer
   bridge and the operating system save dialog;
4. retain ordinary browser behavior outside the desktop shell;
5. update desktop documentation and add cross-repository contract tests.

Local API hosting, local model providers, Skills execution, MCP client/server
lifecycle, offline operation, automatic updates, signing, and notarization are
out of scope. They remain separate projects so this release has one reviewable
security boundary.

## Approaches considered

### Adopted: native external-link command plus chunked native save bridge

The web application detects the existing desktop bridge. External URLs are
validated by the shell and opened in the system browser. Files no larger than
64 MiB are passed to the shell in ordered 256 KiB chunks and written only to a
path selected through the operating system save dialog.

This is the only approach that handles browser-generated Blob exports and has
the same observable behavior on Windows WebView2 and macOS WKWebView.

### Rejected: rely on WebView download behavior

This would require few web changes, but Native SDK 0.10.1 does not install a
cross-platform download delegate. Windows and macOS would not have equivalent
behavior, and macOS downloads would remain unverified.

### Rejected: pass a URL to a native downloader

This would be efficient for public and signed URLs but cannot reliably reuse
the WebView's authenticated cookies and cannot save client-generated Blob
exports. It would also create two download paths with different authorization
and error behavior.

## Architecture

### Web runtime adapter

`keco-studio` will add one client-only desktop runtime module. No feature
component will call `window.zero` directly.

The adapter exposes these logical operations:

- `openExternalUrl(url, purpose, webTarget)`;
- `saveBlob(blob, suggestedName, mimeType)`;
- `isDesktopRuntime()`.

`purpose` is one of `payment`, `support`, or `content`. `webTarget` preserves
existing browser behavior (`same-window` or `new-tab`) and is ignored by the
desktop implementation.

In a normal browser, external links continue to use same-window navigation,
new tabs, or `mailto:` as appropriate. Downloads continue to use an object URL
and an anchor with `download`.

In the desktop shell, the adapter invokes only the native commands defined in
this document. The adapter converts native cancellation into a non-error
result and converts all other native failures into stable user-facing error
messages. Feature components remain responsible for their existing toast or
inline error presentation.

### Native external-link boundary

The shell adds `desktop.open_external_url` with this payload:

```json
{
  "url": "https://example.com/path",
  "purpose": "content"
}
```

The command is callable only from
`https://keco-studio-main.vercel.app`. Direct WebView navigation remains
restricted to that production origin, and popup creation remains blocked.
External navigation is possible only through this command or the existing
Google OAuth flow.

The handler applies these rules before calling the platform URL service:

- URLs are at most 8 KiB and must parse without embedded credentials;
- `payment` accepts HTTPS URLs on `checkout.stripe.com` only;
- `support` accepts only `mailto:sales@keco.studio` with an optional subject;
- `content` accepts HTTPS only;
- the production Keco origin is rejected as external and must stay in-app;
- the configured Supabase project host may open without confirmation;
- other content hosts require a native confirmation dialog that displays the
  hostname but never displays or logs query parameters;
- fragments and query strings are preserved only after the scheme and host
  checks pass.

The bridge handler is the authorization boundary for arbitrary HTTPS content
links. It may call the platform service after its own validation rather than
loosening the WebView navigation allowlist to `*`. Rejected or cancelled URLs
do not open any application and return a stable status to the web adapter.

### Native file-save protocol

The shell adds four commands:

1. `desktop.save_file_begin`
2. `desktop.save_file_chunk`
3. `desktop.save_file_finish`
4. `desktop.save_file_cancel`

Only the production Keco origin may invoke them. The bridge grants dialog and
filesystem permissions only to this command family.

#### Begin

The web adapter sends a sanitized suggested filename, MIME type, and exact byte
length. The shell rejects negative, missing, or greater-than-64-MiB lengths,
empty filenames, path separators, control characters, and MIME types longer
than 128 bytes.

The shell opens the operating system save dialog. Cancellation returns
`{"status":"cancelled"}`. Acceptance creates one sibling temporary file and
returns an opaque 128-bit transfer ID. The selected path never crosses back to
JavaScript.

Only one transfer may be active. A second begin request returns `busy` rather
than replacing or corrupting the first transfer.

#### Chunk

The adapter reads the Blob sequentially and sends raw chunks of at most 256
KiB as Base64 with the transfer ID and absolute byte offset. The encoded JSON
stays below Native SDK's 1 MiB bridge-message limit.

The shell requires the expected transfer ID and the exact next offset. It
decodes directly into a bounded buffer and appends to the temporary file.
Out-of-order, duplicate, malformed, oversized, or over-total chunks abort the
transfer and remove the temporary file.

#### Finish

Finish succeeds only when the number of written bytes exactly matches the
declared total. The shell flushes and closes the temporary file, then performs
the platform-safe replacement already authorized by the save dialog's
overwrite confirmation. Success returns `{"status":"saved"}`.

#### Cancel and shutdown

Explicit cancellation closes and removes the temporary file and clears all
in-memory transfer state. Application shutdown performs the same cleanup. A
failed response never includes a local path.

The transfer state machine lives in a focused native module independent from
OAuth. URL policy and payload parsing live in a second focused module. `main.zig`
only registers commands and connects those modules to Native SDK services.

## Call-site migration

The web adapter will replace direct external behavior in these flows:

- Stripe Checkout and enterprise sales contact;
- non-image media preview and "Open in new tab";
- document editor external links;
- assistant-rendered links;
- game asset and generated-map downloads;
- document, table, and level-design exports.

Blob-producing exports call `saveBlob` directly. URL-backed downloads fetch the
authorized resource as a Blob in the web session and then call `saveBlob`. If a
URL-backed fetch is rejected by CORS or authentication, the adapter reports a
download error; it does not silently open a potentially sensitive signed URL
in another application.

Same-origin application navigation remains ordinary Next.js or browser
navigation and never crosses the bridge.

## Installer behavior

The Inno Setup manifest will create:

- a Start Menu shortcut named `Keco Studio`;
- a desktop shortcut named `Keco Studio`.

Both target `{app}\bin\keco-studio.exe`, start in `{app}\bin`, and explicitly
use `{app}\app-icon.ico`. Uninstall removes installer-owned shortcuts through
normal Inno Setup bookkeeping.

No shortcut points to the WebView2 bootstrapper or uninstaller.

## Error handling and user experience

- Unknown or denied external URLs show a concise web error and remain closed.
- Unknown HTTPS content hosts show one native confirmation per invocation.
- User cancellation of an external-link confirmation or save dialog is not an
  error and does not show a failure toast.
- Files over 64 MiB fail before the save dialog with a clear size-limit error.
- Bridge unavailability tells the user to restart Keco Studio.
- Transfer failures remove partial files and allow the next transfer to start.
- Payment opens in the system browser; the desktop WebView remains on the
  billing page and learns account changes through the existing server state.
- Native diagnostics record error categories and command names, never complete
  external URLs, signed query parameters, file bytes, or local paths.

## Security model

- The production Keco origin is the only bridge caller.
- Direct external navigation and new windows remain denied.
- URL policy is purpose-specific and HTTPS-only except for the exact sales
  mailbox.
- The web layer never supplies a filesystem path.
- Every filesystem write follows an explicit save-dialog choice.
- Transfer IDs are unguessable and only one transfer exists at a time.
- Chunk size, total size, offsets, names, MIME values, and bridge payload sizes
  are bounded and validated.
- Temporary files are removed on cancel, failure, or shutdown.
- No credential, API key, authentication token, or persistent native session
  storage is added.

## Testing

Implementation follows test-driven development.

### Desktop automated tests

- URL policy accepts the exact payment, support, and known content cases and
  rejects scheme, host-confusion, embedded-credential, oversized, and
  production-origin cases.
- Unknown HTTPS content requires confirmation and does not log the full URL.
- File-transfer tests cover begin cancellation, single-transfer enforcement,
  ordered chunks, invalid Base64, offset mismatch, size overflow, exact finish,
  cancellation cleanup, write failure, and shutdown cleanup.
- Static contract tests assert every bridge command is origin-scoped and only
  the save commands receive the required permissions.
- Installer tests assert both shortcuts, targets, working directory, and icon.
- `npm run check` remains the desktop static gate.

### Web automated tests

- Browser and desktop adapter branches are tested independently.
- Desktop tests assert exact command names, payloads, 256 KiB chunking,
  cancellation, sequential offsets, 64 MiB rejection, and native failure
  mapping.
- Browser tests assert existing same-window, new-tab, mail, and anchor-download
  behavior.
- Focused call-site tests prevent the migrated flows from reintroducing direct
  `window.open`, external `window.location`, or popup download targets.
- Existing auth, payment, media, document, export, MCP, and plugin tests remain
  green, along with TypeScript typechecking.

### Release acceptance

GitHub Actions must build and validate Windows x64, macOS x64, and macOS arm64.
Before publishing 0.1.8, installed-app acceptance covers:

1. installer shortcuts and icon;
2. email/password and Google login plus session restoration;
3. Stripe test-mode Checkout in the system browser;
4. support email and known/unknown content links;
5. document, table, level-design, map, and game-asset downloads;
6. save cancellation, overwrite, transfer failure, and application shutdown;
7. uninstall cleanup.

Paid production operations are not part of ordinary automated tests.

## Delivery boundaries

Product code and tests may be prepared locally, but publishing a public GitHub
release occurs only after all platform jobs and installed-app acceptance pass.
The release workflow keeps its existing three-artifact contract:

- `Keco-Studio-Setup-0.1.8-windows-x64.exe`
- `Keco-Studio-0.1.8-macos-x64.dmg`
- `Keco-Studio-0.1.8-macos-arm64.dmg`

The implementation must not weaken navigation policy to make a failing test
pass and must not publish a partial platform release.
