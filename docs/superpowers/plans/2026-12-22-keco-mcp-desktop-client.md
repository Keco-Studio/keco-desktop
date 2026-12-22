# Keco MCP Desktop Client Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Connect Keco Desktop's native Agent to the existing account-scoped Keco MCP service, report a verified tool count, and make installed Skills dependency-ready without executing tools.

**Architecture:** The desktop shell performs OAuth and stores one bounded credential record in the OS credential store. It brokers a current access token over the existing authenticated native IPC channel to a closed Agent-side MCP probe client; the Agent performs only `initialize`, `notifications/initialized`, and paginated `tools/list`, then reconciles installed Skill dependency state. The deployed web UI adds desktop-only connection controls over three narrow bridge commands.

**Tech Stack:** Zig 0.16.0, Native SDK 0.10.1, Streamable HTTP MCP 2025-06-18, Supabase OAuth 2.1 with dynamic client registration and PKCE S256, React/Next.js/TypeScript, Windows Credential Manager, macOS Keychain.

**Spec:** `docs/superpowers/specs/2026-12-22-keco-mcp-desktop-client-design.md`

## Global Constraints

- Keep the desktop product version `0.5.0`; do not modify tracked development version placeholders.
- The only MCP resource is `https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp`.
- The first slice must not expose or implement `tools/call`, resources, prompts, stdio MCP, or arbitrary remote servers.
- OAuth codes and tokens never enter WebView JavaScript, public status JSON, logs, URLs emitted after callback processing, or test snapshots.
- Connecting does not enable a Skill automatically; disconnecting does not uninstall a Skill.
- All web bridge commands remain restricted to the fixed Keco Studio production origin.
- Every production behavior is introduced by a failing test first.

---

### Task 1: OAuth contracts and bounded credential record

**Files:**
- Create: `src/mcp/oauth.zig`
- Create: `src/mcp/credentials.zig`
- Create: `tests/mcp_oauth.test.zig`
- Create: `tests/mcp_credentials.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: `oauth.Transaction`, `oauth.pkceChallenge`, and the shell's existing loopback callback listener.
- Produces: `mcp_oauth.Metadata`, `mcp_oauth.ClientRegistration`, `mcp_oauth.TokenSet`, request builders/parsers, and `mcp_credentials.Record` serialization bounded by 2,560 bytes.

- [ ] **Step 1: Write failing OAuth metadata, registration, authorization URL, token, and redaction tests**

```zig
test "Keco metadata accepts only the pinned resource and authorization server" {
    const metadata = try mcp_oauth.parseMetadata(valid_metadata);
    try std.testing.expectEqualStrings(mcp_oauth.resource_url, metadata.resource);
    try std.testing.expectError(error.UntrustedOAuthMetadata, mcp_oauth.parseMetadata(other_origin));
}

test "authorization URL binds public client redirect state resource and S256" {
    const url = try mcp_oauth.authorizationUrl(&transaction, "client-1", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "resource=https%3A%2F%2Flulrcirmwwvvnupmwqcq.supabase.co%2Ffunctions%2Fv1%2Fmcp") != null);
}

test "public errors never include OAuth response bodies" {
    try std.testing.expectEqualStrings("invalid_oauth_response", mcp_oauth.publicError(error.InvalidTokenResponse));
}
```

- [ ] **Step 2: Run OAuth tests and verify RED**

Run: `zig build test --summary all`

Expected: compilation fails because `src/mcp/oauth.zig` and its exported contracts do not exist.

- [ ] **Step 3: Implement fixed metadata validation and OAuth request/response codecs**

```zig
pub const resource_url = "https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp";
pub const authorization_server = "https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1";
pub const registration_endpoint = authorization_server ++ "/oauth/clients/register";

pub const TokenSet = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    expires_in: u32,
};

pub fn parseMetadata(source: []const u8) !Metadata;
pub fn registrationPayload(redirect_uri: []const u8, output: []u8) ![]const u8;
pub fn authorizationUrl(transaction: *const oauth.Transaction, client_id: []const u8, output: []u8) ![]const u8;
pub fn tokenExchangePayload(client_id: []const u8, code: []const u8, verifier: []const u8, redirect_uri: []const u8, output: []u8) ![]const u8;
pub fn refreshPayload(client_id: []const u8, refresh_token: []const u8, output: []u8) ![]const u8;
```

Only exact JSON objects and HTTPS endpoints under the pinned origin are accepted. Unknown fields may be ignored only in OAuth server responses, never in locally persisted records.

- [ ] **Step 4: Write failing credential round-trip, bounds, expiry, and zeroization tests**

```zig
test "credential record round trips without returning token fields in status" {
    const encoded = try credentials.encode(record, &buffer);
    var decoded = try credentials.decode(encoded, &scratch);
    defer decoded.clear();
    try std.testing.expectEqualStrings("client-1", decoded.client_id);
    try std.testing.expect(!std.mem.containsAtLeast(u8, credentials.publicStatus(.connected), 1, "access"));
}

test "credential record rejects values beyond the native 2560 byte limit" {
    try std.testing.expectError(error.CredentialTooLarge, credentials.encode(oversized, &buffer));
}
```

- [ ] **Step 5: Implement `credentials.Record` and run focused/full tests**

```zig
pub const account = "mcp.keco.oauth-session";
pub const max_record_bytes: usize = 2560;

pub const Record = struct {
    client_id: []const u8,
    access_token: []const u8,
    refresh_token: []const u8,
    expires_at_unix: i64,

    pub fn clear(self: *Record) void;
    pub fn needsRefresh(self: Record, now_unix: i64) bool;
};
```

Run: `zig build test && npm run check`

Expected: all tests pass.

- [ ] **Step 6: Commit**

```bash
git add build.zig src/mcp/oauth.zig src/mcp/credentials.zig tests/mcp_oauth.test.zig tests/mcp_credentials.test.zig
git commit -m "feat: define secure Keco MCP OAuth session"
```

### Task 2: Closed Agent-side MCP probe client

**Files:**
- Create: `src/mcp/client.zig`
- Create: `tests/mcp_client.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: an injected `Exchange` that sends a fixed-endpoint HTTP request and returns status, bounded headers, and bounded bytes.
- Produces: `Client.probe(access_token) !ProbeResult`, where `ProbeResult` contains only `tool_count: u16`.

- [ ] **Step 1: Write failing protocol sequence and pagination tests**

```zig
test "probe initializes notifies and counts every tools page" {
    var fake = FakeExchange.init(&.{ initialize_response, initialized_response, tools_page_one, tools_page_two });
    var client = mcp_client.Client.init(std.testing.allocator, fake.interface());
    const result = try client.probe("secret-access-token");
    try std.testing.expectEqual(@as(u16, 3), result.tool_count);
    try std.testing.expectEqualStrings("initialize", fake.method(0));
    try std.testing.expectEqualStrings("notifications/initialized", fake.method(1));
    try std.testing.expectEqualStrings("tools/list", fake.method(2));
}

test "probe rejects tools call responses pagination loops and oversized bodies" {
    try std.testing.expectError(error.InvalidMcpResponse, subject.probe("token"));
}
```

- [ ] **Step 2: Run the focused test and verify RED**

Run: `zig build test --summary all`

Expected: compilation fails because `mcp_client.Client` is missing.

- [ ] **Step 3: Implement the closed protocol client and parser**

```zig
pub const protocol_version = "2025-06-18";
pub const ProbeResult = struct { tool_count: u16 };

pub const Client = struct {
    allocator: std.mem.Allocator,
    exchange: Exchange,

    pub fn probe(self: *Client, access_token: []const u8) !ProbeResult;
};
```

Set fixed limits: 256 KiB response, 1,000 tools, 32 pages, 128-byte cursor,
256-byte tool name, and 15-second request deadline. Reject response IDs that
do not match, JSON-RPC values other than `2.0`, unexpected result shapes,
duplicate cursors, non-2xx HTTP statuses, and SSE responses in this JSON-only
first slice. Never store or format the bearer token into an error.

- [ ] **Step 4: Run focused/full tests and commit**

Run: `zig build test && npm run check`

```bash
git add build.zig src/mcp/client.zig tests/mcp_client.test.zig
git commit -m "feat: probe the fixed Keco MCP service"
```

### Task 3: Agent MCP state and Skill dependency reconciliation

**Files:**
- Create: `src/agent/mcp_state.zig`
- Create: `tests/mcp_state.test.zig`
- Modify: `src/agent/host.zig`
- Modify: `src/agent/service.zig`
- Modify: `src/agent_main.zig`
- Modify: `src/skills/verifier.zig`
- Modify: `src/skills/official_pipeline.zig`
- Modify: `src/skills/installer.zig`
- Modify: `src/skills/store.zig`
- Modify: `tests/agent_host.test.zig`
- Modify: `tests/agent_service.test.zig`
- Modify: `tests/skill_installer.test.zig`
- Modify: `tests/native_skill_installer_acceptance.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: `mcp_client.Client.probe`, installed `keco-skill.json` files, accepted manifest/permission digests, and current runtime version.
- Produces: closed Agent methods `mcp.probe`, `mcp.status`, `mcp.disconnect`; `Installer.reconcileDependencies(bool)`; public-safe Agent JSON containing MCP state.

- [ ] **Step 1: Write failing closed-method and status-transition tests**

```zig
test "host accepts only the three documented MCP methods" {
    try std.testing.expectEqual(host.Method.mcp_probe, host.Method.parse("mcp.probe").?);
    try std.testing.expect(host.Method.parse("mcp.tools_call") == null);
}

test "successful probe reports tool count and marks Keco Skills dependency ready" {
    const response = try service.dispatch(.mcp_probe, "{\"accessToken\":\"secret\"}");
    try std.testing.expectEqualStrings("{\"mcp\":{\"status\":\"connected\",\"toolCount\":7}}", response);
    const installed = try store.list();
    try std.testing.expectEqual(types.InstalledStatus.disabled, installed.skills[0].status);
    try std.testing.expect(!installed.skills[0].enabled);
}
```

- [ ] **Step 2: Run tests and verify RED**

Run: `zig build test --summary all`

Expected: assertions fail because MCP methods and reconciliation do not exist.

- [ ] **Step 3: Implement bounded in-memory MCP state**

```zig
pub const PublicState = union(enum) {
    disconnected,
    connected: struct { tool_count: u16, checked_at_ns: i128 },
    failure: Reason,
};

pub const State = struct {
    value: PublicState = .disconnected,
    pub fn recordProbe(self: *State, result: mcp_client.ProbeResult, now_ns: i128) void;
    pub fn disconnect(self: *State) void;
    pub fn writePublicJson(self: State, output: *std.Io.Writer) !void;
};
```

Map errors only to `login_required`, `network_unavailable`,
`service_unavailable`, or `invalid_server_response`. Securely clear the parsed
access token after each synchronous probe.

- [ ] **Step 4: Implement installed-package revalidation and dependency reconciliation**

Add `Verifier.inspectInstalled(...)` to read the installed manifest and every
declared file, recompute file, manifest, and permission digests, validate Skill
identity/runtime, and return `Revalidation`. Add:

```zig
pub fn reconcileDependencies(self: *Installer, keco_mcp_available: bool) !void;
pub fn setDependencyStatus(self: *Store, id: []const u8, available: bool) !void;
pub fn setKecoMcpAvailable(self: *OfficialPipeline, available: bool) void;
```

`setDependencyStatus` preserves `enabled`; unavailable forces
`missing_dependency`, while available maps a disabled record to `disabled`.
Probe success and disconnect call reconciliation under the existing mutation
lock.

- [ ] **Step 5: Run all native tests and commit**

Run: `zig build test && npm run check`

```bash
git add build.zig src/agent src/agent_main.zig src/mcp src/skills tests
git commit -m "feat: track Keco MCP availability in the Agent"
```

### Task 4: Desktop OAuth worker, credential broker, and bridge

**Files:**
- Create: `src/mcp_bridge.zig`
- Create: `tests/mcp_bridge.test.zig`
- Modify: `src/main.zig`
- Modify: `src/agent_status.zig`
- Modify: `src/runtime_info.zig`
- Modify: `desktop-protocol.json`
- Modify: `app.json`
- Modify: `tests/agent_status.test.zig`
- Modify: `tests/runtime_info.test.zig`
- Modify: `tests/desktop-shell-static.test.mjs`
- Modify: `build.zig`

**Interfaces:**
- Consumes: platform credential services, system browser opening, OAuth codecs, and authenticated Agent calls.
- Produces: `desktop.mcp.v1`, `desktop.mcp_status`, `desktop.mcp_connect`, and `desktop.mcp_disconnect`.

- [ ] **Step 1: Write failing bridge/capability/status tests**

```zig
test "MCP bridge status never exposes credentials" {
    const public = try bridge.status(fake_store, fake_agent);
    try std.testing.expectEqualStrings("{\"status\":\"connected\",\"toolCount\":7}", public);
    try std.testing.expect(std.mem.indexOf(u8, public, "token") == null);
}

test "disconnect deletes credentials only after confirmation and clears Agent state" {
    try std.testing.expectEqual(mcp_bridge.DisconnectResult.disconnected, try bridge.disconnect(...));
}
```

Extend static tests to require exactly the three origin-scoped commands and
the `desktop.mcp.v1` capability.

- [ ] **Step 2: Run tests and verify RED**

Run: `zig build test && npm run test:static`

Expected: bridge and capability assertions fail.

- [ ] **Step 3: Implement native credential adapter and OAuth worker**

Use service `dev.keco.studio`, account `mcp.keco.oauth-session`, and a
2,560-byte scratch buffer. The worker sequence is metadata fetch, dynamic
registration, PKCE authorization URL, loopback callback, code exchange,
credential persistence, Agent probe, then completion. Existing credentials
are refreshed before probing when they expire within 60 seconds.

```zig
const McpOAuthWorker = struct {
    thread: ?std.Thread,
    transaction: oauth.Transaction,
    control: oauth.CallbackControl,
    outcome: Outcome,
    fn run(self: *McpOAuthWorker) void;
    fn cancel(self: *McpOAuthWorker) void;
    fn deinit(self: *McpOAuthWorker) void;
};
```

Only the native shell receives or persists tokens. The WebView response to
connect is exactly `{"status":"started"}`.

- [ ] **Step 4: Implement bridge handlers and public status mapping**

Add the three command descriptors in both development and packaged bridge
surfaces. `desktop.mcp_status` reads/refreshes the credential and probes the
Agent. `desktop.mcp_disconnect` presents a native confirmation, deletes the
credential, and calls `mcp.disconnect`.

- [ ] **Step 5: Run native/static tests and commit**

Run: `zig build test && npm run check`

```bash
git add app.json desktop-protocol.json build.zig src tests
git commit -m "feat: expose secure Keco MCP desktop connection"
```

### Task 5: Desktop-only MCP connection UI in the Keco Studio web repository

**Files (repository `/home/ltt/project/keco-studio`, based on `origin/main`):**
- Create: `src/components/mcp/DesktopMcpConnection.tsx`
- Create: `src/components/mcp/__tests__/DesktopMcpConnection.test.tsx`
- Modify: `src/components/mcp/DesktopAgentStatus.tsx`
- Modify: `src/lib/desktopRuntime.ts`
- Modify: `src/lib/__tests__/desktopRuntime.test.ts`
- Modify: `src/app/(dashboard)/mcp/page.module.css`
- Modify: `config/desktop-required-capabilities.json`

**Interfaces:**
- Consumes: capability `desktop.mcp.v1` and the three exact native bridge commands.
- Produces: desktop-only disconnected/connecting/connected/error UI; browser UI remains unchanged.

- [ ] **Step 1: Create an isolated web worktree from `origin/main` and verify baseline**

```bash
git worktree add .worktrees/keco-mcp-desktop-ui -b codex/keco-mcp-desktop-ui origin/main
npm ci
npm run type-check
```

- [ ] **Step 2: Write failing runtime contract and component tests**

```tsx
it('connects Keco MCP only when desktop.mcp.v1 is advertised', async () => {
  render(<DesktopMcpConnection />);
  await user.click(screen.getByRole('button', { name: 'Connect Keco MCP' }));
  expect(bridge.invoke).toHaveBeenCalledWith('desktop.mcp_connect', {});
});

it('does not render MCP controls in a browser session', () => {
  render(<DesktopAgentStatus />);
  expect(screen.queryByText('Keco MCP')).not.toBeInTheDocument();
});
```

- [ ] **Step 3: Run focused tests and verify RED**

Run the repository's existing desktop runtime and MCP component test commands
selected from `package.json`; expected failure is the missing capability,
commands, and component.

- [ ] **Step 4: Implement strict runtime parsers and desktop-only component**

```ts
export type DesktopMcpStatus =
  | { status: 'disconnected' }
  | { status: 'connecting' }
  | { status: 'connected'; toolCount: number }
  | { status: 'error'; reason: DesktopMcpErrorReason };

export async function getDesktopMcpStatus(): Promise<DesktopMcpStatus>;
export async function connectDesktopMcp(): Promise<{ status: 'started' }>;
export async function disconnectDesktopMcp(): Promise<{ status: 'disconnected' | 'cancelled' }>;
```

Mount the component inside `DesktopAgentStatus` only when
`desktop.mcp.v1` is present. Poll only while connecting; otherwise refresh on
the existing `Check again` action. Never render response data outside the
strict union.

- [ ] **Step 5: Run web tests, commit, push, and open the web PR**

Run: `npm run type-check` plus focused MCP/desktop tests and the repository's
required check command.

```bash
git add config src
git commit -m "feat: manage Keco MCP desktop connection"
git push -u origin codex/keco-mcp-desktop-ui
```

### Task 6: Cross-platform verification and delivery

**Files:**
- Modify only if a verification defect requires a tested fix.

**Interfaces:**
- Consumes: completed native and web branches.
- Produces: reproducible evidence for Windows x64, macOS Intel, and macOS Apple Silicon without changing version `0.5.0`.

- [ ] **Step 1: Run complete desktop verification**

```bash
npm ci
npm run check
zig build test
zig build -Dtarget=x86_64-windows-gnu -Dplatform=windows -Doptimize=ReleaseSafe -Dproduct-version=0.5.0
```

- [ ] **Step 2: Run complete web verification on the web branch**

Run the repository type check and the existing desktop/MCP test suites. Record
the exact commands and pass counts in the PR.

- [ ] **Step 3: Perform Windows acceptance**

Build a `0.5.0` installer, install it, and verify this sequence: Skill shows
`missing_dependency`; Connect opens the system browser; authorization returns;
tool count is positive; Skill becomes `disabled`; Enable succeeds; Disconnect
requires confirmation and restores `missing_dependency` without uninstalling.

- [ ] **Step 4: Verify secret absence**

Search desktop logs, Agent logs, WebView developer tools responses, and public
status payloads for the test authorization code and token sent by the fake
server. The values must be absent.

- [ ] **Step 5: Request code review, fix findings, and rerun verification**

Review must cover OAuth redirect binding, token lifetime/zeroization, fixed
endpoint enforcement, closed Agent method surface, response bounds, Skill
status transitions, and browser/legacy Desktop behavior.

- [ ] **Step 6: Push native branch and open the desktop PR**

```bash
git push -u origin codex/keco-mcp-client
```

The desktop PR must reference the web PR and state merge order: desktop may
merge first because the web treats `desktop.mcp.v1` as optional; web controls
become active only after the new Desktop build is installed.
