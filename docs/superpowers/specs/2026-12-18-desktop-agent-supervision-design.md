# Keco Desktop Agent Supervision Design

## Goal

Connect the existing Keco Desktop shell to the existing `KecoAgent` executable
without exposing Agent authority to the WebView. The desktop shell starts one
Agent for the current application session, gives it a fresh authenticated
session secret through a private stdin pipe, communicates through the existing
local IPC protocol, restarts it after a detected crash within a strict budget,
and always reaps it during desktop shutdown.

This is the native lifecycle layer between the already implemented Agent Host
and the later Skills bridge:

```text
Keco Desktop process
        |
        +-- AgentSupervisor: start, readiness, restart, stop
        |
        `-- AgentClient: authenticated request/response IPC
                    |
                    v
              KecoAgent process
```

## Scope

This work will:

1. locate the packaged `KecoAgent` executable beside the desktop executable;
2. start it without command-line secrets or secret-bearing environment values;
3. generate a new cryptographically random 32-byte session secret per launch;
4. send exactly those 32 bytes through the child's private stdin pipe and then
   close the pipe;
5. wait a bounded amount of time for the local endpoint to become ready;
6. connect to the current-user Unix socket or Windows named pipe;
7. encode, authenticate, send, receive, and validate bounded IPC frames;
8. correlate every response with a monotonically increasing request ID;
9. recover on the next native request after a detected Agent or IPC failure;
10. cap consecutive restart attempts at three and avoid an infinite loop;
11. terminate and reap the child when Keco Desktop exits;
12. preserve the current WebView behavior and command surface.

This work will not:

- add Skills commands to `app.json` or expose Agent methods to JavaScript;
- add the shared Keco Studio Skills management interface;
- implement a real remote catalog transport;
- add model providers, model inference, MCP clients, or the Agent execution
  loop;
- install `KecoAgent` as an operating-system service;
- place session secrets in logs, arguments, environment variables, files, or
  WebView memory.

## Decisions and alternatives

### Adopted: desktop-owned child process

The desktop process owns one sibling `KecoAgent` child. This preserves crash
isolation while giving the shell an unambiguous lifecycle boundary. Existing
package staging already puts both executables together on Windows and macOS;
the development build will do the same before launching the desktop binary.

### Rejected: embed the Agent in the desktop process

Embedding would avoid process supervision, but a fault in Skill or Agent code
could terminate the desktop UI. It would also erase the security and lifecycle
boundary already established by the Agent Host.

### Rejected: install an operating-system service

A service would survive the desktop application and require additional
installer privileges, user-session routing, upgrade coordination, and cleanup.
None of those capabilities is needed for the first local runtime.

## Components

### AgentSupervisor

`AgentSupervisor` owns the child handle, current session secret, endpoint
identity, restart budget, and lifecycle state. `src/main.zig` only constructs,
starts, and stops this component; it does not contain process or IPC details.

Startup follows one ordered transaction:

1. resolve `KecoAgent` beside the running desktop executable;
2. verify it is a regular executable file, not a caller-supplied path;
3. fill a 32-byte buffer from the operating-system CSPRNG;
4. spawn the child with stdin set to a pipe, stdout ignored, and stderr
   inherited only in debug builds;
5. write exactly 32 bytes to stdin, flush, close the parent pipe, and securely
   zero temporary secret buffers that are no longer needed;
6. probe the fixed current-user endpoint with bounded retry and backoff;
7. mark the supervisor ready only after a connection succeeds.

Any failure before readiness kills and reaps the partial child, closes handles,
zeros the secret, and returns a stable native error. The application may still
open when Agent startup fails; later native Agent calls report
`agent_unavailable`. This keeps an optional local runtime from making the
existing desktop/web experience unusable.

Shutdown is idempotent. It prevents new requests, closes the active IPC
connection, kills the owned child if it is still present, waits for process
cleanup, zeros the session secret, and releases synchronization state. It is
called from the existing `App.stop` hook before other application memory is
released.

### AgentClient

`AgentClient` uses the existing `src/agent/protocol.zig` authentication format
and `src/agent/ipc.zig` frame limits. It owns a single connection and serializes
requests; the first version does not multiplex concurrent calls.

For each call it:

1. allocates the next nonzero request ID without wrapping;
2. encodes the method and JSON body with the current session secret;
3. writes one bounded length-prefixed frame;
4. reads one bounded response frame;
5. verifies the HMAC, response method, embedded request ID, and JSON shape;
6. returns the response body or the Agent's stable error code.

Unknown fields, oversized frames, authentication failures, mismatched request
IDs, truncated frames, and invalid UTF-8 close the connection. Raw payloads,
paths, secrets, and authentication codes are never logged.

### Client-side IPC connectors

The existing server endpoint policy remains authoritative:

- Windows connects only to `\\.\pipe\KecoAgent-default`, whose server DACL is
  restricted to the current user and rejects remote clients.
- macOS and other Unix test hosts connect only to the socket inside the
  operating-system-derived private Keco runtime directory.

The WebView cannot choose the profile, socket path, pipe name, executable path,
or session secret.

## Crash recovery

The first version uses bounded, demand-driven recovery rather than a permanent
background monitor. A crash is detected when endpoint connection, frame write,
or frame read fails during a native Agent request. The supervisor then closes
the stale connection, kills/reaps any remaining child handle, generates a new
secret, and launches a fresh Agent.

At most three consecutive recovery launches are allowed. A successful
authenticated request resets the consecutive-failure count. Exhausting the
budget leaves the Agent stopped and returns `agent_unavailable`; it never spins
or continually relaunches in the background.

Automatic request replay is not part of this layer. A caller may retry only
after applying method-specific idempotency rules. This prevents a broken
connection after a completed write from silently repeating a mutation.

Because the current stage does not expose Agent calls to the WebView, this
recovery path is exercised by native tests and becomes available to the later
Skills bridge without changing the browser contract.

## Executable discovery and packaging

Release builds derive the current desktop executable directory with the native
operating-system API and append the fixed filename `KecoAgent` or
`KecoAgent.exe`. No environment override or `PATH` lookup is accepted.

The existing package script already stages the Agent beside the desktop binary
on Windows and in `Contents/MacOS` on macOS. The Zig development run step will
stage the Agent beside the cached desktop executable before launch so local
development exercises the same sibling lookup rule. Installed `zig-out/bin`
artifacts already share a directory.

## Application integration

`App` gains one optional supervisor field. Startup attempts to initialize it
before the native window runner begins. Failure is recorded only as a sanitized
native diagnostic and does not block the existing desktop UI. `App.stop`
deinitializes the supervisor before transfer and credential managers.

No bridge handler, bridge policy, manifest capability, protocol version, or
WebView adapter changes in this stage. This preserves the separation between
native runtime foundations and the later Skills-management release.

## Error handling and diagnostics

Externally meaningful failures collapse to a small native set:

- `agent_missing`
- `agent_start_failed`
- `agent_start_timeout`
- `agent_unavailable`
- `agent_protocol_error`

Internal errors may be recorded through the native runtime only after passing
the existing diagnostic sanitizer. Diagnostics identify the lifecycle phase,
not executable paths, endpoint paths, request bodies, HMAC values, or secrets.

## Testing

Unit tests use fake process, clock, connector, and byte-stream interfaces to
verify:

- exactly 32 random bytes are sent through stdin and then the pipe closes;
- failed startup kills and reaps the partial child and zeros secret material;
- readiness polling is bounded;
- request IDs are increasing and responses must correlate exactly;
- malformed, oversized, unauthenticated, and truncated frames are rejected;
- a detected crash launches a new session with a different secret;
- three consecutive recovery failures stop further restart attempts;
- a successful authenticated request resets the recovery budget;
- mutation requests are never automatically replayed;
- repeated shutdown is safe and leaves no child or open connection.

Integration tests launch the real `KecoAgent` in a temporary private data root,
perform an authenticated `skills.list`, terminate the Agent, verify one bounded
recovery, and confirm desktop shutdown removes the child and local endpoint.
Static package tests continue to verify that Windows x64, macOS Intel, and
macOS Apple Silicon artifacts contain both executables in the expected sibling
location.

## Completion criteria

The stage is complete when:

1. desktop startup can launch and authenticate a packaged sibling Agent;
2. one real authenticated native request completes over each platform-specific
   IPC implementation;
3. crash detection produces a fresh session and respects the restart budget;
4. desktop shutdown leaves no owned Agent process or endpoint behind;
5. tests pass for the native/null host plus Windows x64 and both macOS target
   builds;
6. the WebView command surface and browser behavior are unchanged.
