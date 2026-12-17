# Keco Desktop Official Skill Installation and Upgrade Design

## Goal

Add a secure, independently updateable installation and upgrade path for Keco
official Skills. The shared Keco Studio web application provides the management
interface, while the desktop-native Agent Host owns every download, validation,
filesystem mutation, and installed-Skill lookup.

This design deliberately separates presentation from local authority:

```text
Keco Studio web UI
        |
        | fixed, origin-scoped commands
        v
Keco Desktop shell
        |
        | authenticated local IPC
        v
Native Agent Host
        |
        +-- official catalog client
        +-- package verifier
        +-- Skill validator
        +-- transactional installer
        +-- installed-Skill registry
```

In a normal browser, the page may display public Skill descriptions, but it
cannot install, upgrade, enable, disable, or run a local Skill. Those controls
show that Keco Desktop is required. The browser never receives a fallback local
installation path and does not run a server-side substitute Agent.

## Scope

This work will:

1. install only Keco official Skills from a fixed official catalog;
2. allow Skills to be updated independently of the desktop application;
3. authenticate the catalog and every Skill package with Ed25519 signatures;
4. validate the Skill manifest, `SKILL.md`, declared files, permissions, MCP
   dependencies, and runtime compatibility before installation;
5. install new versions alongside old versions and switch them atomically;
6. recover safely from cancellation, process crashes, and interrupted writes;
7. preserve one previous version for automatic rollback;
8. expose install, upgrade, enable, disable, and uninstall operations through a
   narrow desktop bridge;
9. show installed state, permissions, dependency problems, and operation
   progress in the shared Keco Studio interface;
10. keep Skill paths, download URLs, archive bytes, and file contents out of
    web JavaScript.

This work will not:

- install third-party Skills, local folders, arbitrary archives, or user-supplied
  URLs;
- execute a Skill script during installation or validation;
- automatically upgrade Skills in the background;
- allow the WebView to read an installed `SKILL.md` or enumerate local paths;
- implement model inference, Agent tool-call execution, MCP transport, or
  project filesystem authorization;
- add a cloud-hosted Agent for ordinary web browsers;
- treat installing a Skill as permission to execute its scripts, tools, MCP
  writes, commands, or filesystem writes.

The installer belongs to the Native Agent Host and depends on its authenticated
IPC foundation. Pure catalog, validation, and transaction modules can be built
and tested before the complete Agent execution loop exists.

## Decisions and approaches

### Adopted: signed static catalog and signed packages on GitHub Releases

The first catalog is a static signed file hosted with Keco-controlled GitHub
Release assets. This avoids blocking the installer on a new Keco backend API
while allowing Skills to update independently of the desktop application.

The download source is behind an internal catalog-provider interface. A future
Keco API can replace the provider without changing package validation, local
storage, bridge commands, or the management UI.

### Rejected: bundle all Skills with the desktop application

Bundling would simplify authenticity and offline installation, but a Skill
could not update independently. It would also couple urgent workflow changes to
a full desktop application update.

### Rejected: build a Keco catalog API first

A dedicated service could later provide account-aware availability and staged
rollouts. It is not necessary for the first official-only installer and would
expand this work into backend authentication, storage, and CDN operations.

## Official catalog contract

The catalog consists of two assets:

```text
registry-v1.json
registry-v1.json.sig
```

The desktop application embeds one Keco production Ed25519 public key. The
private key exists only in the protected package-generation environment. Key
rotation requires a desktop trust-store update and is outside this design.

The Agent Host downloads both assets with bounded response sizes, verifies the
signature over the exact `registry-v1.json` bytes, and parses JSON only after
verification succeeds. The registry is limited to 4 MiB and 1,000 Skill
entries.

A registry contains:

```json
{
  "schemaVersion": 1,
  "sequence": 42,
  "generatedAt": "2026-12-15T20:00:00Z",
  "skills": [
    {
      "id": "keco-create-map",
      "name": "Keco Create Map",
      "description": "Create and revise Keco maps.",
      "latestVersion": "1.2.0",
      "archiveSha256": "...",
      "archiveUrl": "https://github.com/Keco-Studio/.../keco-create-map-1.2.0.zip",
      "signatureUrl": "https://github.com/Keco-Studio/.../keco-create-map-1.2.0.zip.sig",
      "changelog": "..."
    }
  ]
}
```

`sequence` is a monotonically increasing unsigned integer. The Agent Host
stores the greatest successfully accepted value and rejects a lower value even
when its signature is valid. This prevents replay of an older official catalog.
Equal sequences are accepted only when their verified byte digest matches the
previously accepted catalog.

The last verified catalog bytes, digest, and sequence are stored in
`catalog-state.json`. A refresh failure keeps that verified catalog available
for listing and installation and reports the refresh failure separately. With
no verified catalog, installed Skills remain listable and disableable, but no
install or upgrade may begin. A catalog entry disappearing does not uninstall
or disable an already installed Skill.

The registry and package requests must begin at the compiled official HTTPS
base URL. Redirects are limited to five and may target only the compiled set of
GitHub release-asset HTTPS hosts. Credentials in URLs, scheme changes, IP
literals, non-default ports, and redirects outside that set are rejected. The
WebView cannot supply or override a URL.

## Skill package contract

Each Skill has an archive and detached signature:

```text
keco-create-map-1.2.0.zip
keco-create-map-1.2.0.zip.sig
```

The ZIP root contains:

```text
keco-skill.json
SKILL.md
references/       optional
assets/           optional
scripts/          optional
agents/           optional
```

`keco-skill.json` contains:

```json
{
  "schemaVersion": 1,
  "id": "keco-create-map",
  "displayName": "Keco Create Map",
  "version": "1.2.0",
  "description": "Create and revise Keco maps.",
  "entry": "SKILL.md",
  "minRuntimeVersion": "1.0.0",
  "requiredMcp": ["keco"],
  "permissions": [
    "prompt:inject",
    "mcp:keco:read",
    "mcp:keco:write"
  ],
  "files": {
    "SKILL.md": "sha256:...",
    "references/map-contract.md": "sha256:..."
  }
}
```

The manifest is limited to 256 KiB. `id` uses lowercase ASCII letters,
digits, and single hyphens, starts and ends with an alphanumeric character, and
is at most 64 bytes. It is the stable identity across upgrades. Versions are
stable SemVer without prerelease or build metadata. `entry` is exactly
`SKILL.md` in schema version 1.

`permissions` and `requiredMcp` use closed, runtime-owned identifiers. Unknown
values make a package invalid rather than silently granting or ignoring a
capability. `files` lists every regular file in the archive other than
`keco-skill.json`; undeclared files, missing files, or digest mismatches are
invalid. The `SKILL.md` frontmatter name must equal the manifest ID.

The package is accepted only when all of these checks pass:

1. the archive download is no larger than 32 MiB;
2. its SHA-256 matches the signed registry entry;
3. its detached Ed25519 signature over the exact archive bytes is valid;
4. the registry ID and version match the package manifest;
5. its manifest and `SKILL.md` satisfy their schemas;
6. every declared file digest matches;
7. the runtime compatibility constraint is satisfied;
8. archive safety validation succeeds.

Archive extraction is limited to 2,048 regular files, 128 MiB total expanded
bytes, 32 MiB per file, 512 UTF-8 bytes per relative path, and 128 UTF-8 bytes
per path segment. The extractor rejects absolute paths, empty segments, `.` or
`..`, backslash ambiguity, NUL and control characters, invalid UTF-8, symbolic
links, hard links, device files, alternate data streams, and duplicate paths.
It also rejects paths that collide after Windows case folding, Windows trailing
dot/space normalization, or macOS Unicode normalization. Windows reserved
device names are invalid on every platform so one official package has the same
meaning everywhere.

Installed regular files are created without executable permission. Files under
`scripts/` remain inert resources until the later Agent execution policy
explicitly authorizes an interpreter and obtains any required user approval.
The installer never invokes a shell or system archive command.

## Local storage model

The Agent Host obtains the application-data root from the operating-system
platform API rather than an environment variable supplied by the WebView.
Windows uses the current user's local application-data directory and macOS uses
the current user's Application Support directory. The Skill subtree is private
to the current OS user.

```text
skills/
|-- installed.json
|-- catalog-state.json
|-- install-journal.json
|-- packages/
|   `-- keco-create-map/
|       |-- 1.1.0/
|       `-- 1.2.0/
|-- downloads/
`-- staging/
```

The implementation does not use symlinks or junctions to select an active
version. `installed.json` contains the authoritative mapping:

```json
{
  "schemaVersion": 1,
  "skills": {
    "keco-create-map": {
      "activeVersion": "1.2.0",
      "previousVersion": "1.1.0",
      "enabled": true,
      "status": "ready",
      "acceptedManifestDigest": "sha256:...",
      "acceptedPermissionsDigest": "sha256:..."
    }
  }
}
```

The Agent runtime resolves a Skill ID through this registry and then opens the
exact immutable version directory. It never searches arbitrary directories.
An Agent task pins the resolved version for its lifetime, so a concurrent
upgrade cannot change instructions halfway through a task.

State files are written to a sibling temporary file, flushed, and replaced with
the operating system's safe replacement operation. A single process lock
protects all Skill mutations. Only one install, upgrade, or uninstall may be in
progress; read-only listing remains available.

After a successful switch, the current and one previous version are retained.
Older unreferenced versions and completed temporary files are removed only
after the new registry state is durable and no running task pins them.

## Installation and upgrade transaction

The mutation state machine is:

```text
queued
  -> downloading
  -> verifying
  -> extracting
  -> validating
  -> awaiting_confirmation
  -> committing
  -> completed
```

Before `committing`, cancellation removes the operation's download and staging
directories and leaves installed state unchanged. Once commit begins, the Host
must finish the registry switch or restore the previous registry; cancellation
cannot interrupt this section.

For a new installation:

1. capture one verified catalog entry;
2. download the archive and detached signature to operation-specific temporary
   files with streaming size limits;
3. verify hashes and signatures before extraction;
4. extract into an operation-specific staging directory;
5. validate the complete package and compute its permission summary;
6. obtain native user confirmation bound to the operation ID and verified
   manifest digest;
7. move the validated directory to `packages/<id>/<version>`;
8. atomically update `installed.json`;
9. remove temporary artifacts.

For an upgrade, the new package is installed beside the current version. The
active mapping changes only after all validation and confirmation passes. The
current version becomes `previousVersion`. If the registry switch fails, the
old active mapping remains authoritative. If post-switch startup validation of
the new Skill fails, the Host restores the previous mapping and reports a
rollback; it never edits either version directory in place.

An upgrade must have a SemVer greater than the active version. Registry replay
cannot cause a downgrade. Automatic rollback may select only the recorded
previous version whose installed manifest and file digests still validate.

`install-journal.json` records the operation ID, Skill ID, target version,
verified manifest digest, current phase, staging path relative to the Skill
root, and pre-operation registry digest. On Agent Host startup:

- phases before `committing` are abandoned and their operation-specific
  temporary artifacts are removed;
- a `committing` operation is reconciled against the durable registry and
  package directory, then either completed or restored to the recorded
  pre-operation mapping;
- recovery never trusts an absolute path from the journal;
- an irreconcilable state returns `recovery_required` and disables the affected
  Skill without altering unrelated Skills.

Missing MCP dependencies do not prevent a valid official package from being
stored. The installed status becomes `missing_dependency`, `enabled` remains
false, and the Agent cannot match or load it. Once dependencies become
available, the user may enable it. Runtime incompatibility prevents commit
because the installed files could not be used safely.

Enable and disable are smaller durable registry transactions. Disabling sets
`enabled` to false atomically and immediately prevents new Agent tasks from
pinning the Skill; it does not interrupt a task that already pinned a version.
Enabling first revalidates the installed manifest and file digests, confirms
that runtime and MCP dependencies are available, and checks that the accepted
manifest and permission digests match. A mismatch requires a new native
confirmation before the enabled flag can be committed.

Uninstall requires the Skill to have no task-pinned version. If a task still
uses it, the operation returns `operation_busy` without changing installed
state. After native confirmation, uninstall first removes the Skill from
`installed.json` atomically so no new task can resolve it, then deletes its
unreferenced package directories. A crash after the registry removal leaves the
Skill uninstalled; startup cleanup completes the file deletion. Failure to
delete an unreferenced directory is reported for cleanup retry and never
restores an already removed registry entry.

## Native confirmation and permissions

The WebView is not a trusted source of consent. Mutations use a two-stage native
flow:

1. the WebView asks the shell to prepare an operation using only a Skill ID;
2. the Agent Host resolves and validates signed metadata and returns a bounded
   operation intent;
3. the desktop shell displays a native confirmation using the verified Skill
   name, version, dependency summary, and permissions;
4. approval is bound to the operation ID, manifest digest, desktop session, and
   a short expiry;
5. the Host starts or resumes the prepared operation only when that approval
   matches.

Install and uninstall always require native confirmation. Upgrade requires
native confirmation and highlights newly added permissions. Enabling requires
confirmation when permissions have not already been accepted for that exact
manifest digest. Disabling needs no confirmation because it reduces authority.

Installing or enabling a Skill records accepted declared permissions, but does
not bypass runtime confirmation policies. MCP writes, file writes, commands,
and script execution still require the separate permissions and confirmations
owned by their runtimes.

## Desktop and Agent communication

The WebView talks only to origin-scoped desktop bridge commands. It cannot open
a socket to the Agent Host. The desktop shell launches and supervises the Host,
then communicates over a user-private Windows named pipe or macOS Unix-domain
socket. Each Host launch receives a random 256-bit session secret through an
inherited private channel rather than command-line arguments. IPC frames are
length-prefixed, size-bounded, request-ID-based, and authenticated to that
session.

The bridge exposes these logical commands:

```text
desktop.skills_list
desktop.skills_refresh_catalog
desktop.skills_install
desktop.skills_upgrade
desktop.skills_set_enabled
desktop.skills_uninstall
desktop.skills_cancel_operation
desktop.skills_operation_events
```

Mutation requests accept only a `skillId`; enabling additionally accepts one
boolean. Unknown JSON fields are rejected. URLs, versions, paths, archives,
permission grants, signatures, and shell commands are not accepted from
JavaScript.

Install and upgrade return a random operation ID when the request is accepted,
before network work begins. Verified intent and native confirmation occur later
in the same event-driven operation. Native SDK's application bridge is
request/response based, so the adapter consumes progress through bounded long
polls to `desktop.skills_operation_events` instead of native-to-page JavaScript
injection. A poll supplies the operation ID and last accepted event sequence,
waits at most 25 seconds, and returns at most 32 ordered events plus the next
sequence cursor. Only one outstanding poll is allowed per operation and desktop
session. Disconnecting the page ends its poll but does not cancel the native
operation. The shell returns these sanitized progress events:

```text
queued
downloading
verifying
extracting
validating
awaiting_confirmation
committing
completed
failed
cancelled
rolled_back
```

Events contain the operation ID, Skill ID, phase, an optional bounded progress
percentage, a strictly increasing sequence, and a stable error code. They never
contain a local path, URL, archive name, file contents, raw parser error, or
signature material. An unknown operation ID and a cursor older than the bounded
retained event window return stable errors rather than another operation's
data. After a Host crash, the shell restarts it, recovery runs before new
mutations, and the WebView receives the reconciled final operation state.

## Web runtime adapter and management interface

Keco Studio adds one typed client-only Skills API to its desktop runtime
adapter. Components do not inspect WebView globals or call bridge commands
directly.

In Keco Desktop, the adapter lists local state, starts operations, receives
progress, and cancels pre-commit work. In an ordinary browser it reports
`desktop_required` for every local mutation. Public descriptions may still be
shown, but the browser has no installed-state claim and no simulated success.

The management interface has:

- an **Official Skills** list for available installation and upgrades;
- an **Installed Skills** list for local state;
- a detail view containing description, installed and latest versions,
  changelog, required MCP connections, and declared permissions;
- install, upgrade, enable, disable, and uninstall actions;
- operation progress and cancellation before commit;
- explicit missing-MCP and runtime-incompatibility explanations.

Signed catalog and manifest descriptions are rendered as plain text, never raw
HTML. UI state is one of:

```text
not_installed
installing
ready
disabled
update_available
missing_dependency
incompatible
failed
```

The Agent may discover and load only installed Skills whose durable state is
`ready` and `enabled`, whose exact manifest and files still validate, and whose
declared MCP dependencies are currently available.

## Stable failures and diagnostics

The desktop boundary maps internal failures to these stable codes:

```text
desktop_required
catalog_unavailable
catalog_replayed
unknown_skill
invalid_signature
hash_mismatch
invalid_package
incompatible_runtime
missing_dependency
permission_denied
disk_full
operation_busy
cancelled
recovery_required
agent_unavailable
```

`missing_dependency` is normally an installed state rather than an installation
failure. Diagnostics may contain command name, operation phase, Skill ID,
version, duration, and stable error code. They must not contain local paths,
full download URLs or redirect query strings, file bodies, archive bytes,
credentials, OAuth tokens, API keys, IPC secrets, or user confirmation tokens.

## Package generation

Keco Studio owns the current official Skill sources under
`plugins/keco-codex/skills/`. A deterministic package-generation script will:

1. validate every selected official Skill source;
2. create its explicit `keco-skill.json` from reviewed distribution metadata;
3. enumerate files in stable UTF-8 byte order;
4. normalize ZIP timestamps and non-security metadata for reproducible output;
5. calculate every file digest and the archive digest;
6. generate a registry with a strictly increasing sequence;
7. sign the exact registry and archive bytes with the protected Ed25519 key;
8. publish only the expected registry, signature, archive, and archive-signature
   artifacts.

An independently installable Skill package must be self-contained. Some current
official Skills reference plugin-level files through paths such as
`../../references/...`, so their source directories cannot be archived as-is.
Reviewed distribution metadata explicitly maps each required shared source file
to a package-local `references/shared/` destination and declares exact Markdown
link substitutions from the repository-relative path to that package-local
path. The generator permits only those literal substitutions; it does not run
an open-ended template or rewrite program. The resulting `SKILL.md` and copied
references are the bytes covered by the package manifest and signature.

Generation rejects an undeclared path that leaves the Skill source root, a
missing declared shared reference, an unresolved relative Markdown link in the
resulting package, or a destination collision. Tests compare every mapped
shared file with its canonical repository source so an independently installed
Skill cannot silently retain a stale shared contract.

The generation job fails if source and distribution metadata disagree, a
dependency or permission is unknown, two paths normalize to the same portable
path, output is not reproducible, or a private key is unavailable. Test and
production keys are separate. No private signing key enters either repository,
desktop package, CI artifact, or log.

## Implementation boundaries

The desktop repository keeps the WebView shell thin and puts Agent and Skill
responsibilities in focused modules:

```text
keco-desktop/
  src/agent_main.zig
  src/agent/ipc.zig
  src/skills/catalog.zig
  src/skills/manifest.zig
  src/skills/verifier.zig
  src/skills/archive.zig
  src/skills/installer.zig
  src/skills/store.zig
```

`src/main.zig` registers the fixed bridge, performs native confirmation, and
forwards bounded requests and events. It does not download, extract, or mutate
Skill packages. The build installs `KecoAgent` beside the desktop executable
and the installer includes both executables.

The web repository owns the package input, schema, typed adapter, and UI:

```text
keco-studio/
  contracts/skills/
  scripts/build-skill-registry.mjs
  src/lib/desktopRuntime/
  src/components/account/DesktopSkillsSection.tsx
```

Exact component placement may follow the existing account/settings navigation,
but all components consume the typed adapter rather than native bridge globals.

## Testing

Implementation follows test-driven development. Core modules use injected
network, filesystem, clock, confirmation, and event sinks so unit tests do not
contact GitHub or modify a real user profile.

### Package and catalog tests

- valid registry and package signatures;
- tampered registry, archive, signature, manifest, and individual files;
- unknown signing key material and malformed signature length;
- lower sequence replay and equal-sequence digest mismatch;
- wrong Skill ID or version between catalog, archive name, and manifest;
- invalid SemVer, runtime constraint, permission, dependency, and `SKILL.md`
  frontmatter;
- archive byte, expanded byte, file count, single-file, path, and segment limits;
- ZIP traversal, absolute paths, links, device files, alternate data streams,
  duplicate entries, invalid UTF-8, Windows reserved names, case-folding
  collisions, trailing-dot collisions, and macOS normalization collisions;
- redirect loops, excessive redirects, non-HTTPS redirects, URL credentials,
  IP literals, and non-official hosts.

### Transaction and recovery tests

- new installation, same-version idempotence, and valid upgrade;
- attempted downgrade and catalog replay;
- missing MCP installation with disabled state;
- incompatible runtime rejection before commit;
- unchanged and expanded permission summaries;
- cancellation in every pre-commit phase;
- simulated process death after every journal transition;
- failure to flush, rename, replace, delete, or create a directory;
- disk full and transient file-lock behavior;
- one-writer enforcement and concurrent read-only listing;
- previous-version rollback and corrupt-previous-version refusal;
- active task pinning while an upgrade or cleanup occurs;
- cleanup retaining only current, previous, and task-pinned versions;
- recovery of one affected Skill without mutating unrelated entries.

### Bridge and IPC tests

- exact production-origin command policies;
- rejection of unknown JSON fields, URLs, paths, versions, archives, and
  oversized payloads from the WebView;
- IPC session authentication, frame limits, request correlation, duplicate
  request IDs, expired approvals, and approval/manifest digest mismatch;
- forged bridge requests cannot bypass native confirmation;
- sanitized event and failure payloads contain no paths, URLs, secrets, or file
  content;
- Host crash, shell restart, operation reconciliation, and event resumption;
- browser adapter returns `desktop_required` and never reports a local install.

### Cross-platform acceptance

Windows x64, macOS Intel, and macOS Apple Silicon must each demonstrate:

1. install a valid official Skill from a controlled test catalog;
2. reject a tampered catalog and package;
3. upgrade without editing or deleting the active version before commit;
4. terminate the Host during an upgrade and recover to one valid active
   version;
5. retain installed Skills across desktop application restart and application
   update;
6. display and enforce missing MCP dependencies;
7. require confirmation for installation, upgrade, uninstall, and new
   permissions;
8. keep ordinary browser use read-only and free of local installation claims;
9. verify that logs and bridge responses contain none of the prohibited data.

## Implementation order

1. Define schemas, portable-path rules, signing fixtures, and malicious archive
   fixtures.
2. Build pure manifest, catalog, signature, digest, archive-safety, permission,
   dependency, and compatibility modules with unit tests.
3. Add the independently packaged Agent Host and authenticated desktop IPC.
4. Build the durable local registry, journal, transaction state machine,
   recovery, version pinning, and cleanup.
5. Add deterministic official package and catalog generation.
6. Connect the fixed desktop bridge, native confirmation, progress events, and
   cancellation.
7. Add the typed web runtime adapter and Skills management interface.
8. Run integration, adversarial security, packaged-app, and three-platform
   acceptance tests.

This order keeps the WebView outside the filesystem authority from the first
working slice and prevents a temporary direct-install path from becoming a
permanent security boundary.
