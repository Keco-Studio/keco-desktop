# Desktop Agent Supervision Verification

**Date:** 2026-12-18

**Branch:** `codex/official-skill-installer`

**Verification base commit:** `da6ff21a07b938865aa1c465e533492217d1313a`

**Verified changes:** The base commit above plus the final native-backend,
concurrency, secret-zeroing, and real-process acceptance hardening in the
working tree recorded by this document.

**Release status:** Source verification only; no artifact was published.

## Scope

This verification covers the native desktop-to-Agent lifecycle introduced by
the desktop Agent supervision work. It exercises real local IPC framing and
authentication both in-process and through a spawned sibling `KecoAgent`, then
compiles the desktop and Agent targets used by the supported release matrix.
Both acceptance fixtures use temporary test data; they never resolve, read, or
write Keco's real application-data directory.

## Real IPC acceptance evidence

`tests/agent_lifecycle_acceptance.test.zig` starts a real owner-only
`UnixListener` and a real `host.KecoAgent` on a worker thread. A real
`AgentSupervisor` connects through the production `AgentClient` transport and
completes `skills.list`. The fixture then stops the first Host, starts a second
Host on the same endpoint with a different 32-byte session secret, and verifies
that the old client is rejected while a client holding the new secret succeeds.

The same test verifies the temporary runtime directory mode is `0700`, the
Unix-domain socket mode is `0600`, and the socket is removed after shutdown.
Shutdown first closes the listener and active connection, then joins the worker,
so both a blocked `accept` and a blocked frame read terminate deterministically.
Every allocated request, response, decoded frame, reply, connection, and
temporary directory is released by its owner.

The TDD RED run reached the new test target but failed to compile because its
production modules were not yet injected by `build.zig`:

```text
error: no module named 'protocol' available within module 'root'
Build Summary: 40/43 steps succeeded (1 failed); 140/145 tests passed (5 skipped)
```

After wiring the five production imports, the focused acceptance run passed
`1/1`.

## Real sibling-process lifecycle evidence

`tests/agent_process_lifecycle_acceptance.test.zig` uses the production
`NativeBackend` to launch the built sibling `KecoAgent`. The 32-byte session
secret is delivered through the child's private stdin, the supervisor connects
to the production Unix socket, and an authenticated `skills.list` call returns
the expected `skills` object.

The fixture then kills the child process. The request that observes the broken
connection triggers a demand-driven recovery launch, but still returns
`AgentUnavailable` without being replayed. The next request uses that recovered
sibling and completes `skills.list` in the new session. Final shutdown verifies
that the child handle and IPC connection are cleared and the owned Unix socket
has been removed.

The shutdown-admission regression tests also hold one request inside the
transport, begin shutdown, and prove that a later request is rejected before it
can enter the transport. Removing the pre-lock `closing` check makes both tests
fail; restoring it makes the focused shutdown suite pass. Secret-channel tests
directly verify that the 64-byte file-reader scratch is cleared on successful
and failed reads. The implementation's `errdefer` clears the partially filled
32-byte local secret on failure; after a successful read, `agent_main` clears
the returned secret with its own `defer`.

The final full native run passed `149/154` tests with five intentional platform
skips.

## Automated verification matrix

| Command | Target | Result |
| --- | --- | --- |
| `zig build test --summary all` | native `x86_64-linux.5.10...6.19-gnu.2.35` host | Passed; 48/48 build steps, 149 passed, 5 skipped, 0 failed |
| `npm run check` | Node/static contracts | Passed; 64/64 tests |
| `zig build -Dplatform=null` | native `x86_64-linux.5.10...6.19-gnu.2.35`, null desktop backend | Passed; desktop and Agent emitted |
| `zig build -Dtarget=x86_64-windows -Dplatform=windows` | `x86_64-windows` | Passed; desktop and Agent emitted |
| `zig build agent -Dtarget=x86_64-macos -Dplatform=macos` | `x86_64-macos.11.0` | Passed; Mach-O x86_64 Agent emitted |
| `zig build agent -Dtarget=aarch64-macos -Dplatform=macos` | `aarch64-macos.11.0` | Passed; Mach-O arm64 Agent emitted |
| `git diff --exit-code -- app.json desktop-protocol.json` | tracked protocol/manifest inputs | Passed; no diff |
| `git diff --check` | changed source and evidence | Passed |

## Sanitized artifact locations

The full native builds emitted these repository-relative install artifacts:

- null/Linux desktop: `zig-out/bin/KecoStudio`
- null/Linux Agent: `zig-out/bin/KecoAgent`
- Windows x64 desktop: `zig-out/bin/KecoStudio.exe`
- Windows x64 Agent: `zig-out/bin/KecoAgent.exe`

The macOS Agent-only gates emitted their binaries under Zig's local cache as
`.zig-cache/o/<cache-key>/KecoAgent`. `file` identified the x86_64 target as a
Mach-O 64-bit x86_64 executable and the aarch64 target as a Mach-O 64-bit arm64
executable. Cache keys and absolute workstation paths are intentionally omitted.

## Release decision

The repeatable source-level lifecycle and cross-compilation gates are green on
the Linux verification host. Native Windows named-pipe behavior still requires
the Windows release runner; cross-compilation alone does not execute that code.
This evidence also does not replace installed Windows/macOS package acceptance,
code signing, macOS notarization, installer upgrade/uninstall validation, or a
real-user data-directory test on each release runner. Those remain release
gates before publication.
