# Keco Desktop AI Credentials Design

## Goal

Add the first foundation of Keco Desktop's local AI runtime: a narrow,
OS-backed credential boundary for OpenAI, Anthropic, and a self-hosted Keco
service. A user can configure, replace, inspect the presence of, or delete
these credentials from the existing Keco account page without allowing the
shared web application to read a stored secret.

This design coordinates two repositories:

- `keco-desktop` owns the native bridge, provider allowlist, confirmation
  dialogs, credential validation, OS credential access, memory cleanup, and
  desktop contract tests;
- `keco-studio` owns the `/account` user interface, the typed
  `desktopRuntime` adapter, browser fallback presentation, and web tests.

The credential feature is local to the operating-system user and device. It
is not synchronized with a Keco account, uploaded to Keco, or removed on Keco
logout. The account page must say this explicitly.

## Scope

This phase will:

1. support exactly three provider identifiers: `openai`, `anthropic`, and
   `keco`;
2. store one API secret per provider in the operating system's credential
   store;
3. return only configured/not-configured status to the web application;
4. require native confirmation before adding, replacing, or deleting a
   credential;
5. add a desktop-only provider section to the existing `/account` page;
6. preserve an explanatory, non-interactive state in ordinary browsers;
7. establish interfaces that a later native API Provider runtime can consume
   without adding a secret-reading bridge command.

This phase does not:

- call OpenAI, Anthropic, or Keco APIs;
- configure models, base URLs, organization IDs, projects, or headers;
- implement an API Provider runtime, local task runtime, Skills runtime, MCP
  client, local MCP server, or authorized project filesystem;
- test whether a credential is accepted by its provider;
- synchronize credentials between devices or Keco accounts;
- import credentials from environment variables, browser storage, files, or
  existing Codex/Claude installations;
- expose a generic credential name or a credential read operation to
  JavaScript.

The Keco self-hosted service URL is non-secret provider configuration and will
be designed with the later API Provider phase. This phase stores only its
token.

## Approaches considered

### Adopted: fixed-provider, write-only native bridge

JavaScript can name one of three providers and can request status, set, or
delete. It cannot choose a credential-store account name and cannot retrieve a
stored secret. Native code maps provider identifiers to private credential
accounts and performs every credential-store operation.

This approach gives the future native AI runtime access to secrets while
keeping the WebView outside the read boundary. Adding another provider later
requires an intentional desktop and web release.

### Rejected: generic credential bridge

A generic `set/get/delete(name)` API would make provider additions easier but
would give compromised web content a credential namespace and, if `get` were
present, a secret-exfiltration path. Origin checks alone do not justify that
authority.

### Rejected: encrypted local configuration file

An encrypted file introduces a separate master-key lifecycle, file permission
and migration work. Keeping its master key secure would still require an OS
credential store. Native SDK already provides Windows Credential Manager and
macOS Keychain integration, so a second persistence design adds risk without
benefit.

## Architecture

```text
/account: Desktop AI Providers
              |
              v
desktopRuntime typed credential API
              |
              v
origin-scoped native bridge commands
              |
              v
provider allowlist + validation + native confirmation
              |
              v
Windows Credential Manager / macOS Keychain
```

The existing deployed Keco web application remains the only WebView content.
The desktop shell remains the sole owner of native authority. The WebView gets
no general credential capability.

## Provider contract

The shared logical provider type is:

```ts
type DesktopAiProvider = 'openai' | 'anthropic' | 'keco';
```

Native code defines the same closed enum and maps it internally to these
accounts under the stable `dev.keco.studio` service namespace:

| Provider | Credential account |
| --- | --- |
| `openai` | `ai-provider.openai.api-key` |
| `anthropic` | `ai-provider.anthropic.api-key` |
| `keco` | `ai-provider.keco.api-token` |

The account strings never come from JavaScript. Credential account names are
an internal persistence contract and must remain stable across upgrades.

The desktop manifest declares the Native SDK `credentials` capability and
permission. No `filesystem` permission is added. Native SDK maps the app
service namespace to Windows Credential Manager and macOS Keychain.

## Bridge contract

Three new commands are allowed only from
`https://keco-studio-main.vercel.app`.

### `desktop.ai_credentials_status`

Request:

```json
{}
```

Success response:

```json
{
  "status": "ok",
  "providers": {
    "openai": true,
    "anthropic": false,
    "keco": true
  }
}
```

The native side checks all fixed accounts and immediately zeroes each scratch
buffer. It returns no secret value, length, prefix, suffix, credential-store
account, timestamp, or provider validation result. A missing credential is a
normal `false` value. A locked, denied, or unavailable store fails the whole
request so the page never mistakes an inaccessible credential for a missing
one.

Status is the only operation that does not need a confirmation dialog because
it neither reveals a credential nor changes local state.

### `desktop.ai_credentials_set`

Request:

```json
{
  "provider": "openai",
  "secret": "user-entered value"
}
```

Success or cancellation response:

```json
{ "status": "saved" }
```

```json
{ "status": "cancelled" }
```

Native code validates the provider and secret, checks whether that fixed
credential account already exists, and then displays one native confirmation:

- absent credential: `Save OpenAI API Key?` with `Save` and `Cancel`;
- existing credential: `Replace OpenAI API Key?` with `Replace` and `Cancel`.

The dialog identifies the provider and explains that the secret will be saved
for the current operating-system user on this device. It never displays any
part of the secret. Cancellation leaves the previous credential unchanged.
Only confirmation permits the OS credential write.

### `desktop.ai_credentials_delete`

Request:

```json
{ "provider": "openai" }
```

Success or cancellation response:

```json
{ "status": "deleted" }
```

```json
{ "status": "cancelled" }
```

Native code displays `Delete OpenAI API Key?` with `Delete` and `Cancel` before
touching the store. Confirmation deletes the fixed account. Deleting an
already absent account is idempotent and returns `deleted`; cancellation does
not change it.

## Secret validation and lifetime

Secrets are treated as opaque UTF-8 bytes subject to Native SDK's
cross-platform credential limit:

- encoded length is 1 through 2,560 bytes;
- leading or trailing Unicode whitespace is rejected rather than trimmed;
- embedded NUL and invalid UTF-8 are rejected;
- empty values are rejected;
- no provider-specific prefix is required because providers may change token
  formats and Keco tokens are deployment-defined.

The web form uses a password input with autocomplete disabled for this local
credential workflow. Its value exists only in component memory while the user
edits and during the single set invocation. It is never written to
`localStorage`, `sessionStorage`, IndexedDB, cookies, URLs, React Query,
analytics, error reporting, server actions, or network requests. The input is
cleared after saved, cancelled, or failed completion and when the component
unmounts.

The native handler parses a set request into owned mutable memory, and cleanup
zeroes the request payload copy, parsed secret storage, existence-check
scratch buffer, and credential-operation scratch buffer on every exit path.
Native diagnostics may record only command name, provider, operation, and a
stable outcome category. Bridge errors, dialogs, traces, panic context, and
response JSON must never contain the secret.

The bridge transport necessarily carries a newly entered secret once from the
trusted WebView to native code. A stored secret never travels from native code
back into the WebView.

## Concurrency and operation ordering

Credential-store operations are serialized by one native credential manager.
Only one status, set, or delete operation may interact with the store at a
time. This makes the existence check, confirmation, and subsequent mutation a
single logical operation and prevents two replacement dialogs from racing.

While a native confirmation dialog or credential operation is active, another
credential bridge request receives the stable `busy` error. It does not queue
a secret-bearing payload. The web UI also disables all provider mutation
buttons while a mutation is active. A fresh status request runs after every
successful save or delete.

Application shutdown clears all in-memory credential buffers and state. It
does not delete OS-stored credentials.

## Web runtime adapter

`src/lib/desktopRuntime.ts` adds the three command names to its closed command
union and exposes focused functions rather than a general bridge wrapper:

```ts
getDesktopAiCredentialStatus(): Promise<DesktopAiCredentialStatus>
setDesktopAiCredential(provider: DesktopAiProvider, secret: string): Promise<'saved' | 'cancelled'>
deleteDesktopAiCredential(provider: DesktopAiProvider): Promise<'deleted' | 'cancelled'>
```

The adapter validates the provider and secret before invocation, validates
every native response, and maps native error codes to stable user-facing
errors. It never offers a read function and never accepts a free-form
credential key.

These operations have no browser fallback. Calling them without a desktop
bridge returns `bridge_unavailable`; it never stores a secret in browser
storage or sends it to a server.

## Account page experience

The existing `/account` page adds a section titled `Desktop AI Providers`.
The page keeps its current account, credits, storage, and email behavior.

In Keco Desktop, the section renders one row each for OpenAI, Anthropic, and
Keco self-hosted service. Each row has:

- provider name and a short purpose description;
- `Configured` or `Not configured` status;
- an empty password input that never displays the stored value;
- `Save` when absent or `Replace` when configured;
- `Delete` only when configured.

The section explains that credentials are stored for the current OS user on
this device, are not synchronized to the Keco account, and remain after Keco
logout. It does not claim the provider has accepted the credential because
this phase performs no provider request.

On initial desktop render, the section displays a neutral loading state until
native status resolves. A status failure displays a retry action and no
configured/not-configured claims. A save or delete cancellation is silent
apart from restoring enabled controls. Success updates status after a native
status refresh. Failure keeps the form available and shows the mapped error.

In an ordinary browser, the same section displays only:

`Local AI provider credentials can only be configured in Keco Desktop.`

No password input or mutation button is rendered in the browser state.

## Error model

Native errors cross the bridge as stable codes. They contain no platform error
text or secret-bearing values.

| Code | Meaning | Web behavior |
| --- | --- | --- |
| `invalid_provider` | Provider is outside the fixed enum | Generic unsupported-provider error |
| `invalid_secret` | Secret violates format or size rules | Ask user to enter a valid key/token |
| `busy` | Another credential operation is active | Ask user to wait and retry |
| `credential_locked` | OS credential store is locked | Ask user to unlock the device/store |
| `credential_denied` | OS denied credential access | Explain that credential access was denied |
| `credential_unavailable` | Store or native service failed | Ask user to retry |
| `bridge_unavailable` | Browser or old desktop build | Explain that a current desktop build is required |
| `invalid_response` | Native response violates the adapter contract | Generic retry/restart error |

User cancellation is a successful `cancelled` result, not an error. Unknown
native failures map to `credential_unavailable` at the boundary and retain
only a non-secret diagnostic category locally.

## Security model

- The production Keco origin is the only bridge caller.
- Provider identifiers are a closed native and TypeScript enum.
- JavaScript cannot supply a credential account or service namespace.
- No bridge command reads a stored secret.
- Native confirmation gates every persistent mutation.
- OS credential storage is the only persistent secret store.
- Secret values never enter browser persistence, application persistence,
  files, logs, analytics, URLs, server APIs, or source control.
- Status reveals only one boolean per fixed provider.
- OS-user/device scope is disclosed in the UI; Keco logout is not represented
  as credential deletion.
- The later API Provider runtime must consume secrets entirely on the native
  side and must not weaken this bridge contract.

Native confirmation mitigates an authenticated production page attempting an
unexpected mutation. The design does not claim to protect a newly typed secret
from a fully compromised renderer before it crosses the bridge; preventing
that would require a native secret-entry UI, which is outside this phase.

## Testing

Implementation follows test-driven development.

### Desktop tests

- provider parsing accepts only `openai`, `anthropic`, and `keco` and maps
  each to its exact private account;
- secret validation covers empty, 2,560-byte, 2,561-byte, leading/trailing
  whitespace, NUL, invalid UTF-8, and multibyte boundary cases;
- status returns only booleans and distinguishes missing credentials from
  locked, denied, and unavailable storage;
- save covers first write, replacement, confirmation cancellation, write
  failure, and preservation of the old credential after cancellation;
- delete covers configured, absent, cancellation, locked, denied, and
  unavailable cases;
- overlapping operations fail with `busy` and do not mutate credentials;
- secret-bearing buffers are wiped on success, cancellation, validation
  failure, platform failure, responder failure, and shutdown;
- serialized responses and captured diagnostics never contain the test
  secret, its length, prefix, or suffix;
- static contract tests assert all three bridge commands are origin-scoped,
  the manifest declares only the required `credentials` addition, and no
  credential-get command exists;
- existing OAuth, external-link, file-transfer, installer, and shell tests
  remain green.

Credential tests use hermetic fake backing. Automated tests never access a
developer or CI worker's live Credential Manager or Keychain.

### Web tests

- desktop status renders all three provider rows and boolean states;
- ordinary browser rendering shows only the desktop explanation and no secret
  inputs or mutation buttons;
- save and replacement invoke the exact command and payload, clear the input
  on every completion path, and refresh status only after success;
- delete invokes the exact provider payload and refreshes status after
  success;
- cancellation does not display an error or change the asserted status;
- locked, denied, unavailable, busy, old-client, and malformed native
  responses show stable messages without secret data;
- provider and secret validation reject bad input before bridge invocation;
- source guards prevent `localStorage`, `sessionStorage`, IndexedDB, cookies,
  fetch, server actions, free-form credential names, and credential read APIs
  from entering the feature;
- existing account, desktop runtime, authentication, MCP, and plugin tests,
  plus TypeScript typechecking, remain green.

### Installed-app acceptance

Before release, Windows and macOS testing verifies:

1. each provider can be saved, replaced, detected after restart, and deleted;
2. native confirmation wording is correct and never displays the secret;
3. cancellation preserves an existing credential;
4. Keco logout and login do not silently delete or expose credentials;
5. an ordinary browser cannot configure local credentials;
6. Windows Credential Manager and macOS Keychain contain app-namespaced
   entries and no plaintext credential file is created;
7. existing login, external link, and file-save behavior is unaffected.

## Delivery boundary

Completion of this phase means Keco Desktop has a safe local credential
foundation and an account-page control surface. It does not mean local AI,
Codex, Claude, Skills, or MCP can run yet.

The next API Provider phase may add native provider configuration, connection
testing, streaming requests, cancellation, timeout handling, and usage/error
events. It must read credentials only inside native code and return only model
output and non-secret metadata through a separately reviewed bridge contract.
