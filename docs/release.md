# Desktop Release

## Required configuration

Configure the `NEXT_PUBLIC_SUPABASE_ANON_KEY` Actions secret in the
`Keco-Studio/keco-desktop` repository. The release workflow supplies this
public client key to Zig with `-Dsupabase-anon-key` so the desktop shell can
exchange a PKCE authorization code with Supabase.

Configure the cross-repository release GitHub App as the
`KECO_RELEASE_APP_ID` Actions variable and `KECO_RELEASE_APP_PRIVATE_KEY`
Actions secret. Its installation must be scoped to `keco-studio` and
`keco-desktop`; personal access tokens are not accepted by the workflow.

In Supabase Auth URL Configuration, add this redirect URL pattern:

```text
http://127.0.0.1:*/auth/desktop/callback
```

This is an Auth dashboard configuration change, not a database migration.
Do not add a service-role key or any database credentials to this repository.

## Release workflow

`desktop-protocol.json` is the machine-readable native compatibility contract.
Protocol version `2` declares `desktop.begin_google_oauth`,
`desktop.open_external_url`, and `desktop.save_file.v1`. The save capability is
implemented by begin, chunk, finish, and cancel bridge commands. A web change
that requires a new capability must wait until a backward-compatible desktop
implementation and contract are present on `keco-desktop/main`.

`desktop.get_runtime_info` returns the compiled product version, protocol,
platform, architecture, and capabilities. Release builds must supply the
reserved product version, exact web commit, and release correlation ID as Zig
build options. Development builds use explicit placeholder values.

The Keco Studio release controller dispatches `Release Desktop Apps` with the
reserved product version, exact web and desktop commits, protocol version,
release ID, and `publish_mode=draft`. The desktop workflow authenticates that
request against the matching reserved Studio release, builds the exact desktop
commit, and creates or reuses an identical draft. It never publishes a release;
publication remains owned by the Studio controller after web deployment.

The workflow builds and validates exactly these assets:

- `Keco-Studio-Setup-<version>-windows-x64.exe`
- `Keco-Studio-<version>-macos-x64.dmg`
- `Keco-Studio-<version>-macos-arm64.dmg`
- `desktop-release.json`

Retries reuse a draft only when its product version, release ID, web commit,
desktop commit, protocol version, asset names, sizes, and SHA-256 checksums all
match. A conflict fails closed and requires investigation.

Desktop tags `v0.1.4` through `v0.1.7` are immutable legacy release records.
Do not move, delete, or reuse them. Unified product version allocation starts at
`v0.5.1`, shared by the web deployment and all desktop installers.

## Installation and sign-in

Windows users run the setup executable once, then launch `keco-studio.exe`
from the Keco Studio desktop or Start Menu shortcut. Both installer-owned
shortcuts use the packaged Keco icon. macOS users open the DMG matching their
CPU architecture and move Keco Studio to Applications.

An existing WebView session opens Projects. Google sign-in opens the system
browser, returns through the local loopback callback, and then restores the
session in the running desktop window. Cancelled or failed sign-in returns to
the desktop login page with a retryable error.

Stripe Checkout, support mail, media previews, and external document links open
through the system application after native validation. Unknown HTTPS content
hosts require confirmation. Downloads up to 64 MiB use the operating system
save dialog and are written in bounded chunks; cancellation leaves no partial
destination file.

The MCP page still provides setup commands for external Codex and Claude
clients. The desktop application does not include a local Skills runtime, MCP
client, or local model provider.

## Acceptance gates

Before publishing, validate Windows x64, macOS x64, and macOS arm64 builds, then
install each artifact and check authentication, Stripe test checkout, support
mail, known and confirmed external links, all supported exports, save cancel and
overwrite, shutdown cleanup, shortcut/icon creation, and uninstall cleanup.
