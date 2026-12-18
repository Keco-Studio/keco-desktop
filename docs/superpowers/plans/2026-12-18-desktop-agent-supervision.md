# Desktop Agent Supervision Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make Keco Desktop start, authenticate, connect to, recover, and stop its packaged sibling `KecoAgent` process without changing the WebView command surface.

**Architecture:** A transport-independent `AgentClient` validates authenticated request/response envelopes. Platform IPC connectors implement Unix-socket and Windows named-pipe frame exchange. `AgentSupervisor` owns the child, current secret, connection, readiness retries, and restart budget; `src/main.zig` only starts and stops that supervisor.

**Tech Stack:** Zig 0.16.0, Native SDK 0.10.1, HMAC-SHA-256, Unix domain sockets, Windows named pipes, Node.js 24 static tests.

**Spec:** `docs/superpowers/specs/2026-12-18-desktop-agent-supervision-design.md`

## Global Constraints

- Generate a fresh cryptographically random 32-byte secret for every Agent launch.
- Send the secret only as the exact contents of the child's private stdin pipe, then close that pipe.
- Never place the secret in arguments, environment variables, files, JavaScript, diagnostics, stdout, or stderr.
- Resolve only the fixed sibling executable name `KecoAgent` or `KecoAgent.exe`; do not search `PATH` or accept an environment override.
- Keep IPC frames at or below the existing 1 MiB `protocol.max_frame_bytes` limit.
- Use monotonically increasing nonzero request IDs and reject mismatched responses.
- Never automatically replay a failed request.
- Permit at most three consecutive recovery launches; reset the counter only after an authenticated request succeeds.
- Preserve `app.json`, `desktop-protocol.json`, bridge policies, and all existing WebView behavior.
- Agent startup failure must not prevent the existing desktop window from opening.
- Shutdown must be idempotent and leave no owned child or open IPC connection.

## File map

- `src/agent_client.zig`: authenticated request construction and strict response validation; no process or platform knowledge.
- `src/agent/ipc.zig`: existing server endpoints plus client-side Unix socket and Windows named-pipe connections.
- `src/agent_supervisor.zig`: process backend interface, readiness policy, session ownership, bounded recovery, and production child-process backend.
- `src/main.zig`: optional supervisor ownership and lifecycle hooks only.
- `tests/agent_client.test.zig`: protocol correlation and malformed-response tests.
- `tests/agent_ipc.test.zig`: platform client connection and bounded framing tests.
- `tests/agent_supervisor.test.zig`: fake-backend lifecycle, secret, restart, and cleanup tests.
- `tests/desktop-shell-static.test.mjs`: unchanged bridge surface and sibling-Agent build/package assertions.
- `build.zig`: module wiring, test wiring, and development sibling staging.

---

### Task 1: Strict authenticated Agent client

**Files:**
- Create: `src/agent_client.zig`
- Create: `tests/agent_client.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: `protocol.encode`, `protocol.decode`, and `protocol.secret_length` from `src/agent/protocol.zig`.
- Produces: `Transport`, `Reply`, and `Client.init`, `Client.deinit`, `Client.call`.

The public shape is:

```zig
pub const Transport = struct {
    context: *anyopaque,
    exchangeFn: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror![]u8,
    closeFn: *const fn (*anyopaque) void,

    pub fn exchange(self: Transport, allocator: std.mem.Allocator, frame: []const u8) ![]u8;
    pub fn close(self: Transport) void;
};

pub const Reply = union(enum) {
    success: []u8,
    failure: []u8,

    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void;
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    secret: [protocol.secret_length]u8,
    next_request_id: u64 = 1,
    transport: Transport,

    pub fn init(allocator: std.mem.Allocator, secret: [protocol.secret_length]u8, transport: Transport) Client;
    pub fn deinit(self: *Client) void;
    pub fn call(self: *Client, method: []const u8, body: []const u8) !Reply;
};
```

- [ ] **Step 1: Write failing correlation and validation tests**

Create a fake `Transport` that decodes the request, records its request ID, and returns a response encoded with the same secret. Cover two increasing calls, a mismatched inner `requestId`, an outer method other than `response`, unknown envelope fields, invalid success-body JSON, invalid UTF-8, and request-ID exhaustion.

```zig
test "client correlates authenticated replies and increments request ids" {
    var fake = FakeTransport.init([_]u8{0x41} ** protocol.secret_length);
    var client = agent_client.Client.init(
        std.testing.allocator,
        fake.secret,
        fake.interface(),
    );
    defer client.deinit();

    var first = try client.call("skills.list", "{}");
    defer first.deinit(std.testing.allocator);
    var second = try client.call("skills.list", "{}");
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u64, 1), fake.request_ids[0]);
    try std.testing.expectEqual(@as(u64, 2), fake.request_ids[1]);
    try std.testing.expectEqualStrings("{}", first.success);
}

test "client rejects a response for another request" {
    var fake = FakeTransport.init([_]u8{0x42} ** protocol.secret_length);
    fake.response_id_delta = 1;
    var client = agent_client.Client.init(std.testing.allocator, fake.secret, fake.interface());
    defer client.deinit();
    try std.testing.expectError(error.ResponseMismatch, client.call("skills.list", "{}"));
}
```

- [ ] **Step 2: Run the focused tests and verify RED**

Run: `zig build test`

Expected: FAIL because `src/agent_client.zig` and its build module do not exist.

- [ ] **Step 3: Implement strict reply decoding**

`Client.call` must reserve the current nonzero ID, reject `maxInt(u64)` before increment, encode one protocol frame, call `Transport.exchange`, decode the returned frame, require outer method `response`, and parse an exact JSON envelope:

```json
{"requestId":1,"ok":true,"body":{}}
```

or:

```json
{"requestId":1,"ok":false,"error":"catalog_unavailable"}
```

Require exactly `requestId`, `ok`, and one of `body`/`error`. Serialize the successful body back to owned compact JSON. Copy the failure code to owned memory after validating lowercase ASCII letters and underscores. Close the transport on every protocol or correlation failure. Securely zero the client secret in `deinit`.

- [ ] **Step 4: Run focused and full tests**

Run: `zig build test && npm run test:static`

Expected: PASS with the new client suite included.

- [ ] **Step 5: Commit the client**

```bash
git add build.zig src/agent_client.zig tests/agent_client.test.zig
git commit -m "feat: add authenticated native agent client"
```

---

### Task 2: Platform IPC client connections

**Files:**
- Modify: `src/agent/ipc.zig`
- Modify: `tests/agent_ipc.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: existing `endpointName`, `readFrame`, `writeFrame`, `protocol.max_frame_bytes`.
- Produces: `ClientConnection.connect`, `ClientConnection.transport`, `ClientConnection.close` for use by `AgentSupervisor`.

The cross-platform wrapper is:

```zig
pub const ClientConnection = if (builtin.os.tag == .windows)
    WindowsClientConnection
else
    UnixClientConnection;

pub const UnixClientConnection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, runtime_path: []const u8, profile: []const u8) !UnixClientConnection;
    pub fn transport(self: *UnixClientConnection) agent_client.Transport;
    pub fn close(self: *UnixClientConnection) void;
};
```

Windows implements the same methods around a `std.Io.File` opened with
`CreateFileW`. It uses the fixed endpoint from `endpointName(.windows, profile)`
and never accepts a raw caller-provided pipe name.

- [ ] **Step 1: Extend IPC tests with a real Unix client/server exchange**

On non-Windows, open `UnixListener` in a temporary owner-only directory, run one accept/exchange in a test thread, connect `UnixClientConnection`, and pass an authenticated `skills.list` frame through `transport.exchange`.

```zig
test "unix client exchanges one bounded frame with the owner-only listener" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var harness = try UnixHarness.init();
    defer harness.deinit();
    const thread = try std.Thread.spawn(.{}, UnixHarness.serveOne, .{&harness});
    defer thread.join();

    var connection = try ipc.UnixClientConnection.connect(
        std.testing.allocator,
        std.testing.io,
        harness.socket_root,
        "default",
    );
    defer connection.close();
    const request = try protocol.encode(std.testing.allocator, harness.secret, 1, "skills.list", "{}");
    defer std.testing.allocator.free(request);
    const response = try connection.transport().exchange(std.testing.allocator, request);
    defer std.testing.allocator.free(response);
    try std.testing.expect(response.len <= protocol.max_frame_bytes + 4);
}
```

Also verify a missing socket returns a connection error and an oversized server header is rejected before allocation.

On Windows, run the equivalent test with `WindowsListener` on one thread and
`WindowsClientConnection` on the test thread. Exchange the same authenticated
frame and assert that `windows_pipe_policy.current_user_only` and
`windows_pipe_policy.reject_remote_clients` remain true. The existing
`build-windows` release job runs `zig build test` natively on Windows, so this
test exercises the named-pipe implementation rather than only cross-compiling
it.

- [ ] **Step 2: Run the IPC suite and verify RED**

Run: `zig build test`

Expected: FAIL because `UnixClientConnection` and `WindowsClientConnection` are absent.

- [ ] **Step 3: Implement both client connectors**

Unix builds `<runtime_path>/<endpointName>` into a `std.Io.net.UnixAddress`, calls `connect(io)`, writes with `writeFrame`, and reads with `readFrame`. Windows converts the fixed pipe name to UTF-16, opens it with read/write access and no handle inheritance, wraps the handle in `std.Io.File`, and uses the same frame helpers. Each `close` is idempotent. Add `agent_client` as an import of the IPC build module.

- [ ] **Step 4: Run native and cross-target compile gates**

Run: `zig build test`

Run: `zig build agent -Dtarget=x86_64-windows -Dplatform=windows`

Run: `zig build agent -Dtarget=x86_64-macos -Dplatform=macos`

Run: `zig build agent -Dtarget=aarch64-macos -Dplatform=macos`

Expected: all commands PASS, proving both platform branches compile.

- [ ] **Step 5: Commit the connectors**

```bash
git add build.zig src/agent/ipc.zig tests/agent_ipc.test.zig
git commit -m "feat: connect desktop shell to native agent ipc"
```

---

### Task 3: Bounded Agent supervision policy

**Files:**
- Create: `src/agent_supervisor.zig`
- Create: `tests/agent_supervisor.test.zig`
- Modify: `build.zig`

**Interfaces:**
- Consumes: `agent_client.Client`, `agent_client.Transport`, `protocol.secret_length`.
- Produces: `Backend`, `Supervisor.init`, `Supervisor.start`, `Supervisor.call`, `Supervisor.deinit`.

Use a dependency-injected backend so lifecycle rules can be proved without creating real processes:

```zig
pub const Backend = struct {
    context: *anyopaque,
    randomFn: *const fn (*anyopaque, []u8) anyerror!void,
    launchFn: *const fn (*anyopaque, [protocol.secret_length]u8) anyerror!void,
    connectFn: *const fn (*anyopaque) anyerror!agent_client.Transport,
    stopFn: *const fn (*anyopaque) void,
    waitFn: *const fn (*anyopaque, u64) anyerror!void,
};

pub const Supervisor = struct {
    pub const max_recovery_launches: u8 = 3;
    pub const readiness_attempts: u8 = 20;
    pub const readiness_delay_ns: u64 = 25 * std.time.ns_per_ms;

    pub fn init(allocator: std.mem.Allocator, backend: Backend) Supervisor;
    pub fn start(self: *Supervisor) !void;
    pub fn call(self: *Supervisor, method: []const u8, body: []const u8) !agent_client.Reply;
    pub fn deinit(self: *Supervisor) void;
};
```

- [ ] **Step 1: Write fake-backend lifecycle tests**

Cover these exact state transitions:

```zig
test "start sends a fresh 32-byte secret and waits for readiness" {
    var fake = FakeBackend.init();
    fake.connect_failures = 2;
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();
    try std.testing.expectEqual(@as(usize, protocol.secret_length), fake.last_secret.len);
    try std.testing.expectEqual(@as(usize, 3), fake.connect_calls);
    try std.testing.expectEqual(@as(usize, 2), fake.wait_calls);
}

test "transport failure recovers without replaying the request" {
    var fake = FakeBackend.init();
    var supervisor = agent_supervisor.Supervisor.init(std.testing.allocator, fake.interface());
    defer supervisor.deinit();
    try supervisor.start();
    fake.fail_next_exchange = true;
    try std.testing.expectError(error.AgentUnavailable, supervisor.call("skills.uninstall", "{\"skillId\":\"keco-create-map\"}"));
    try std.testing.expectEqual(@as(usize, 1), fake.request_count);
    try std.testing.expectEqual(@as(usize, 2), fake.launch_count);
    try std.testing.expect(!std.mem.eql(u8, &fake.secrets[0], &fake.secrets[1]));
}
```

Add tests for readiness timeout cleanup, exactly three recovery launches, no fourth launch, successful-call budget reset, secret zeroing through a test observer, and double `deinit` safety.

- [ ] **Step 2: Run the supervisor suite and verify RED**

Run: `zig build test`

Expected: FAIL because `agent_supervisor.zig` is absent.

- [ ] **Step 3: Implement the lifecycle state machine**

Use explicit states `stopped`, `starting`, `ready`, and `closed`. `startSession` fills a local secret, launches the backend, attempts `connectFn` at most 20 times with `waitFn(25ms)` between failures, constructs `AgentClient`, and transfers secret ownership only on success. Every failure calls `stopFn`, zeros local secret material, and returns one of `AgentStartFailed` or `AgentStartTimeout`.

`call` requires `ready`. On success it resets `consecutive_recovery_launches` to zero. On transport/protocol failure it closes the client, calls `stopFn`, increments the counter, starts one new session if the counter is at most three, and always returns `error.AgentUnavailable` without replaying the method. `deinit` is valid in every state and may be called repeatedly.

- [ ] **Step 4: Run focused, full, and leak tests**

Run: `zig build test && npm run check`

Expected: PASS with no `std.testing.allocator` leaks and no bridge/static changes.

- [ ] **Step 5: Commit the policy**

```bash
git add build.zig src/agent_supervisor.zig tests/agent_supervisor.test.zig
git commit -m "feat: supervise native agent sessions"
```

---

### Task 4: Production child backend and desktop lifecycle

**Files:**
- Modify: `src/agent_supervisor.zig`
- Modify: `src/main.zig`
- Modify: `build.zig`
- Modify: `scripts/stage-agent-package.mjs`
- Modify: `tests/agent_supervisor.test.zig`
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Consumes: `std.process.executableDirPath`, `std.process.spawn`, `std.process.Child.kill`, `data_path.resolve`, and `ipc.ClientConnection`.
- Produces: `NativeBackend.init`, `NativeBackend.interface`, `NativeBackend.deinit`, and `App.agent_supervisor` lifecycle ownership.

The production owner is:

```zig
pub const NativeBackend = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: ?std.process.Child = null,
    connection: ?ipc.ClientConnection = null,
    runtime_path: []u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !NativeBackend;
    pub fn interface(self: *NativeBackend) Backend;
    pub fn deinit(self: *NativeBackend) void;
};
```

- [ ] **Step 1: Add executable-resolution and shell-lifecycle tests**

Unit-test a pure helper that accepts an executable directory and returns only
the fixed sibling filename:

```zig
test "agent path is always the fixed sibling executable" {
    var output: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const unix = try agent_supervisor.siblingAgentPath(.macos, "/Applications/Keco Studio.app/Contents/MacOS", &output);
    try std.testing.expectEqualStrings("/Applications/Keco Studio.app/Contents/MacOS/KecoAgent", unix);
    const windows = try agent_supervisor.siblingAgentPath(.windows, "C:\\Program Files\\Keco", &output);
    try std.testing.expectEqualStrings("C:\\Program Files\\Keco\\KecoAgent.exe", windows);
}
```

Extend the static shell test to require one supervisor field, startup before `runner.runWithOptions`, cleanup inside `App.stop`, unchanged bridge handler count and names, no `KECO_AGENT_PATH`, and no new command/capability in `app.json`.

- [ ] **Step 2: Run unit/static tests and verify RED**

Run: `zig build test && npm run test:static`

Expected: FAIL because the production backend and `App` integration are absent.

- [ ] **Step 3: Implement secure sibling launch**

In `NativeBackend.init`, resolve the current executable directory with
`std.process.executableDirPath`, append the fixed platform filename, open/stat
the sibling as a regular file, and resolve the private runtime directory using
the same `data_path` module as the Agent. Do not read `PATH` or any environment
override.

Launch with:

```zig
var child = try std.process.spawn(self.io, .{
    .argv = &.{agent_path},
    .stdin = .pipe,
    .stdout = .ignore,
    .stderr = if (builtin.mode == .Debug) .inherit else .ignore,
    .create_no_window = builtin.os.tag == .windows,
});
```

Write exactly `protocol.secret_length` bytes to `child.stdin`, flush, close the pipe immediately, and set `child.stdin = null`. On any later launch failure call `child.kill(io)`, which also waits and releases resources. `connectFn` creates the fixed-profile `ipc.ClientConnection`. `stopFn` closes the connection and calls `kill` on an owned child; it must tolerate an already-exited child.

- [ ] **Step 4: Integrate optional startup into `App`**

Add optional owned pointers or fields for `NativeBackend` and `Supervisor`. Attempt startup before `runner.runWithOptions`; if it fails, retain only a stable phase code for `runtimeReady` to record. In `App.stop`, deinitialize the supervisor/backend before transfer and credential cleanup. Do not register an Agent bridge handler.

Update the development run graph so the built `KecoAgent` is copied beside the cached `KecoStudio` executable before the run step. Keep the existing package staging destination unchanged and add a static test proving Windows uses `bin/KecoAgent.exe` and macOS uses `Contents/MacOS/KecoAgent`.

- [ ] **Step 5: Run native, static, and complete desktop builds**

Run: `zig build test && npm run check`

Run: `zig build -Dplatform=null`

Run: `zig build -Dtarget=x86_64-windows -Dplatform=windows`

Expected: all commands PASS and `app.json`/`desktop-protocol.json` remain byte-for-byte unchanged.

- [ ] **Step 6: Commit lifecycle integration**

```bash
git add build.zig src/main.zig src/agent_supervisor.zig scripts/stage-agent-package.mjs tests/agent_supervisor.test.zig tests/desktop-shell-static.test.mjs
git commit -m "feat: start and stop native agent with desktop"
```

---

### Task 5: Real IPC smoke test and final platform gates

**Files:**
- Create: `tests/agent_lifecycle_acceptance.test.zig`
- Modify: `build.zig`
- Create: `docs/qa/2026-12-18-desktop-agent-supervision-verification.md`

**Interfaces:**
- Consumes: real `UnixListener`, `KecoAgent`, `AgentClient`, and `AgentSupervisor` production framing.
- Produces: repeatable native acceptance evidence without changing production data paths or WebView behavior.

- [ ] **Step 1: Add a real in-process Host acceptance test**

On non-Windows, create an owner-only temporary runtime directory, run a real
`UnixListener` and real `host.KecoAgent` on a worker thread, connect using the
real client transport, and complete `skills.list`. Then stop the first server,
start a second Host with a different secret, and prove the old client cannot
authenticate while the new client succeeds.

```zig
test "desktop client completes a real authenticated Host request and rotates sessions" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture = try RealHostFixture.init(std.testing.allocator, std.testing.io);
    defer fixture.deinit();
    try fixture.start([_]u8{0x71} ** protocol.secret_length);
    var first = try fixture.client([_]u8{0x71} ** protocol.secret_length);
    defer first.deinit();
    var reply = try first.call("skills.list", "{}");
    defer reply.deinit(std.testing.allocator);
    switch (reply) {
        .success => {},
        .failure => return error.UnexpectedAgentFailure,
    }
    try fixture.rotate([_]u8{0x72} ** protocol.secret_length);
    try std.testing.expectError(error.AgentProtocolError, first.call("skills.list", "{}"));
    var second = try fixture.client([_]u8{0x72} ** protocol.secret_length);
    defer second.deinit();
    var second_reply = try second.call("skills.list", "{}");
    defer second_reply.deinit(std.testing.allocator);
    switch (second_reply) {
        .success => {},
        .failure => return error.UnexpectedAgentFailure,
    }
}
```

The fixture uses an in-memory `SkillService`, so it never reads or writes the
real Keco application-data directory.

- [ ] **Step 2: Run the acceptance test and verify RED**

Run: `zig build test`

Expected: FAIL until the fixture is wired to all four native modules in `build.zig`.

- [ ] **Step 3: Wire and pass the acceptance suite**

Add the test module imports for `agent_client`, `agent_supervisor`, `host`,
`ipc`, and `protocol`. Ensure worker shutdown closes the listener before join,
temporary sockets are deleted, and every allocated reply/frame is freed.

- [ ] **Step 4: Run final verification matrix**

Run: `zig build test`

Run: `npm run check`

Run: `zig build -Dplatform=null`

Run: `zig build -Dtarget=x86_64-windows -Dplatform=windows`

Run: `zig build agent -Dtarget=x86_64-macos -Dplatform=macos`

Run: `zig build agent -Dtarget=aarch64-macos -Dplatform=macos`

Expected: every command PASS. Record exact counts, target triples, commit ID,
and sanitized artifact locations in the QA document. Confirm
`git diff -- app.json desktop-protocol.json` is empty.

- [ ] **Step 5: Commit acceptance evidence**

```bash
git add build.zig tests/agent_lifecycle_acceptance.test.zig docs/qa/2026-12-18-desktop-agent-supervision-verification.md
git commit -m "test: verify desktop agent lifecycle"
```
