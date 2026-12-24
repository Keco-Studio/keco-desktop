# Keco MCP Desktop Client Design

## Goal

Connect the bundled Keco desktop Agent to the existing account-scoped Keco
MCP service so Desktop can prove the remote dependency is available and allow
installed Keco Skills to be enabled. The first slice authenticates, performs
MCP initialization, lists tools, reports connection state, and reconciles
Skill dependency state. It does not execute tools.

The product version remains `0.5.0`.

## User experience

The existing desktop-only Local Agent section on `/mcp` gains a Keco MCP
connection row:

- Disconnected: `Keco MCP unavailable` and a `Connect Keco MCP` button.
- Connecting: the button is disabled and the row says `Waiting for browser authorization`.
- Connected: `Keco MCP connected · <count> tools` and a `Disconnect` button.
- Recoverable failure: a stable message for network failure, expired login,
  denied authorization, unavailable credential store, or invalid MCP response,
  plus `Try again` or `Reconnect` as appropriate.

Connecting opens the operating-system browser. The user signs in to Keco and
approves the account-scoped MCP authorization. The WebView never receives an
OAuth authorization code, access token, refresh token, client secret, or raw
MCP response.

When the MCP probe succeeds, an installed Skill whose only missing dependency
is `requiredMcp: ["keco"]` changes from `missing_dependency` to `disabled`.
The user must explicitly enable the Skill. Connecting never enables a Skill
automatically. Disconnecting changes affected disabled Skills back to
`missing_dependency`; it never uninstalls a Skill.

## Fixed remote service

The client supports one fixed server in this slice:

```text
https://lulrcirmwwvvnupmwqcq.supabase.co/functions/v1/mcp
```

It discovers the authorization server from the fixed protected-resource
metadata endpoint and requires the returned resource and authorization-server
origins to match the fixed expected Supabase project. The observed production
metadata advertises:

- authorization endpoint: `/auth/v1/oauth/authorize`
- token endpoint: `/auth/v1/oauth/token`
- dynamic registration endpoint: `/auth/v1/oauth/clients/register`
- authorization-code and refresh-token grants
- PKCE `S256`

No WebView payload may select an MCP URL, OAuth endpoint, redirect URL, scope,
or client registration value.

## Native architecture

The desktop shell owns the interactive OAuth transaction because it already
has the system-browser, loopback-listener, message-dialog, and platform
credential services. A focused `mcp_oauth.zig` module performs metadata
validation, dynamic public-client registration, state and PKCE generation,
loopback callback validation, code exchange, and refresh-response parsing.

The credentials are stored as one bounded JSON record under the existing
`dev.keco.studio` service and a new fixed account name
`mcp.keco.oauth-session`. The record contains only the registered public
`client_id`, access token, refresh token, and expiration time. The platform's
2,560-byte credential limit is enforced before persistence. All temporary
buffers that contain credentials are zeroed after use. Logs and public error
responses contain no URL query, authorization code, token, or credential
record.

The shell communicates with `KecoAgent` through the existing authenticated,
framed local IPC channel. For this first slice, the shell reads the credential
record and supplies only a current access token to the Agent in a private
`mcp.probe` request. This token never crosses the WebView bridge. The Agent
keeps it only for the duration of the probe and securely clears its request
storage afterward. Refresh is performed by the shell before a probe when the
stored access token is expired or close to expiry.

This brokered credential boundary avoids duplicating Windows Credential
Manager and macOS Keychain code inside the Agent. A later autonomous execution
slice may introduce a dedicated native credential channel; it is not needed
for connection discovery.

## MCP protocol client

A focused Agent-side `mcp/client.zig` sends bounded Streamable HTTP JSON-RPC
requests to the fixed endpoint. It supports only this sequence:

1. `initialize` with protocol version `2025-06-18`, empty client capabilities,
   and `Keco Desktop` client information.
2. `notifications/initialized`.
3. `tools/list`, following a returned pagination cursor until exhausted or a
   fixed maximum page count is reached.

The client sends `Authorization: Bearer`, `Content-Type: application/json`,
`Accept: application/json, text/event-stream`, and the negotiated
`MCP-Protocol-Version`. The current Keco server enables JSON responses and is
sessionless, but the client validates an optional `MCP-Session-Id` and returns
it on later requests for protocol compatibility. Response bodies, tool count,
tool name lengths, and page count are bounded before allocation.

The method surface is closed. `tools/call`, resources, prompts, local stdio
servers, arbitrary headers, and arbitrary MCP URLs are not implemented or
accepted in this slice.

## Agent state and Skill reconciliation

The Agent service adds closed methods for `mcp.probe`, `mcp.status`, and
`mcp.disconnect`. Public MCP state is one of:

- `disconnected`
- `connected`, with a bounded tool count and last successful probe time
- `error`, with one stable non-sensitive reason

Successful probing sets the in-memory Keco MCP capability to available and
asks the Skill installer to revalidate installed packages. Revalidation reads
the verified installed package manifest, confirms the package identity and
runtime compatibility again, and updates only dependency-derived status.
It does not change `enabled` from false to true. Disconnect clears MCP state
and performs the inverse reconciliation.

The existing Local Agent public status response is extended with an `mcp`
object. It exposes state, tool count, and stable reason only. No tool schema,
token, endpoint, request body, session identifier, or filesystem path is
returned to JavaScript.

## Desktop bridge and web integration

The desktop protocol adds a versioned `desktop.mcp.v1` capability with three
origin-scoped commands:

- `desktop.mcp_status`
- `desktop.mcp_connect`
- `desktop.mcp_disconnect`

All are callable only by the fixed production Keco Studio origin. Connect and
disconnect accept exactly `{}`. Status accepts no user-selected endpoint.
Connect starts one OAuth worker at a time and immediately reports `started`;
the page polls the status command using its existing Local Agent refresh
pattern. Disconnect requires an operating-system confirmation dialog before
deleting credentials and clearing Agent state.

The browser version of `/mcp` does not render these desktop controls. Legacy
Desktop builds without `desktop.mcp.v1` continue to show the existing Local
Agent section without claiming MCP support.

## Failure handling

- OAuth denial or state mismatch discards the transaction and stores nothing.
- Registration, token exchange, refresh, and MCP calls use bounded deadlines.
- Refresh failure deletes an unusable access token only after the server
  definitively rejects the refresh grant; transient network failure preserves
  the stored session for retry.
- HTTP 401 maps to `login_required`; 429 and 5xx map to `service_unavailable`;
  network timeout maps to `network_unavailable`; invalid JSON-RPC or MCP
  negotiation maps to `invalid_server_response`.
- Partial credential writes never replace a previously valid credential.
- Agent restart begins disconnected until the shell supplies and successfully
  probes a current token. Installed Skill files remain intact.

## Testing and acceptance

Unit tests cover metadata pinning, OAuth state and PKCE, token parsing and
redaction, credential record bounds, MCP JSON-RPC parsing, pagination limits,
status mapping, and dependency reconciliation. Integration tests use local
fake HTTP exchanges and fake credential stores; tests never require production
tokens.

Static bridge tests verify the exact capability and origin-scoped command
surface. Web tests verify that browser sessions hide native controls and
Desktop sessions render connected, disconnected, and error states without
exposing credentials.

Release acceptance on Windows x64, macOS Intel, and macOS Apple Silicon is:

1. Install an official Skill requiring Keco MCP; it is `missing_dependency`.
2. Connect through the system browser and approve Keco OAuth.
3. Desktop displays `Keco MCP connected · <count> tools`.
4. The installed Skill becomes disabled but dependency-ready and can be
   enabled manually.
5. Disconnect after native confirmation; the Skill returns to
   `missing_dependency` and remains installed.
6. Inspect logs and WebView responses and confirm that no OAuth or MCP secret
   appears.

## Explicitly deferred

- `tools/call` and every read or write operation
- Agent model-provider execution loops
- resources and prompts
- local stdio MCP servers
- user-configurable remote MCP servers
- per-tool permissions and write confirmation
- background execution after the desktop application exits
