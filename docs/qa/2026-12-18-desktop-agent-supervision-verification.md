# Desktop Agent Supervision Verification

**Date:** 2026-12-18

**Branch:** `codex/official-skill-installer`

**Verification base commit:** `592720f75e0fc8128491c316f9d30b36f4824e8c`

**Verified changes:** The base commit above plus the Task 5 changes in
`build.zig`, `tests/agent_lifecycle_acceptance.test.zig`, and this verification
record.

**Release status:** Source verification only; no artifact was published.

## Scope

This verification covers the native desktop-to-Agent lifecycle introduced by
the desktop Agent supervision work. It exercises real local IPC framing and
authentication in-process, then compiles the desktop and Agent targets used by
the supported release matrix. The acceptance fixture uses an in-memory
`SkillService`; it never resolves, reads, or writes Keco's real application-data
directory.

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
`1/1`. The final full native run passed `141/146` tests with five intentional
platform skips.

## Automated verification matrix

| Command | Target | Result |
| --- | --- | --- |
| `zig build test --summary all` | native `x86_64-linux.5.10...6.19-gnu.2.35` host | Passed; 43/43 build steps, 141 passed, 5 skipped, 0 failed |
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

The repeatable source-level lifecycle and cross-compilation gates are green.
This evidence does not replace installed-application acceptance, code signing,
macOS notarization, Windows installer validation, or a real-user data-directory
test on each release runner. Those remain release gates before publication.
