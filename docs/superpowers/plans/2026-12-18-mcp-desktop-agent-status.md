# MCP Page Desktop Agent Status Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a desktop-only Local Agent section to Keco Studio's `/mcp` page that shows real desktop runtime, Agent reachability, Skills Runtime state, and installed Skills through one fixed read-only native command.

**Architecture:** The desktop shell owns a narrow `desktop.get_agent_status` bridge handler that always calls `skills.list` with `{}`, validates and bounds the Agent reply, and serializes only public status fields. The web runtime strictly parses that bridge result and a focused client component renders it only after `desktop.get_runtime_info` proves the page is running in Desktop. Browser behavior, persistence, MCP configuration, and all Skill write operations remain unchanged.

**Tech Stack:** Zig 0.16.0, Native SDK bridge, Node.js 24 static tests, TypeScript 5.9, React 19, Next.js 16, Jest 30, Testing Library.

**Spec:** `docs/superpowers/specs/2026-12-18-mcp-desktop-agent-status-design.md`

## Global Constraints

- Keep the desktop product version at `0.5.0`; do not edit version metadata or publish a release.
- Permit `desktop.get_agent_status` only for `https://keco-studio-main.vercel.app`.
- Accept only the exact request payload `{}` and call only Agent method `skills.list` with body `{}`.
- Bound the native Agent reply before parsing and reject unknown JSON fields.
- Return no secrets, paths, process IDs, logs, or raw native errors to the WebView.
- Add no generic Agent RPC, write operation, approval flow, server API, database table, or persisted web state.
- Browser `/mcp` must render exactly the existing page without a Local Agent section.

---

### Task 1: Native Agent status response boundary

**Files:**
- Create: `src/agent_status.zig`
- Create: `tests/agent_status.test.zig`
- Modify: `build.zig` in the test-module registration section

**Interfaces:**
- Consumes: Agent `skills.list` JSON with top-level shape `{ "skills": Skill[] }` where each Skill has `id`, `activeVersion`, `enabled`, and `status`.
- Produces: `pub const max_agent_response_bytes`, `pub const UnavailableReason`, and `pub fn mapAgentReply(allocator: std.mem.Allocator, reply: []const u8) ![]u8`; callers own and free the returned JSON.
- Produces JSON: connected `{status:"connected",skillsRuntime:"available",skills:[...]}` or caller-selected stable unavailable JSON from `pub fn unavailable(reason: UnavailableReason) []const u8`.

- [ ] **Step 1: Write failing native contract tests**

Create table-driven Zig tests that pass literal Agent replies to `mapAgentReply` and assert literal public JSON for zero and two Skills. Add rejection tests for an oversized reply, missing fields, extra fields, invalid field types, and duplicate Skill IDs. Assert `unavailable(.agent_unavailable)` and `unavailable(.invalid_agent_response)` contain only the stable public reason.

```zig
test "maps a valid skills list to the public connected response" {
    const output = try agent_status.mapAgentReply(std.testing.allocator,
        \\{"skills":[{"id":"keco-create-map","activeVersion":"1.2.0","enabled":true,"status":"ready"}]}
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings(
        "{\"status\":\"connected\",\"skillsRuntime\":\"available\",\"skills\":[{\"id\":\"keco-create-map\",\"activeVersion\":\"1.2.0\",\"enabled\":true,\"status\":\"ready\"}]}",
        output,
    );
}
```

- [ ] **Step 2: Run the focused Zig test and verify RED**

Run: `zig build test --summary all`

Expected: FAIL because `src/agent_status.zig` and its exported functions do not exist.

- [ ] **Step 3: Implement strict bounded parsing and public serialization**

Define exact Zig structs for the Agent input and public output. Reject replies larger than `max_agent_response_bytes`, use `std.json.parseFromSlice` with `.ignore_unknown_fields = false`, validate non-empty bounded strings, reject duplicate IDs, and serialize the public struct with `std.json.Stringify.valueAlloc`. Keep the two unavailable JSON strings static and free of internal error text.

```zig
pub fn mapAgentReply(allocator: std.mem.Allocator, reply: []const u8) ![]u8 {
    if (reply.len > max_agent_response_bytes) return error.AgentResponseTooLarge;
    var parsed = try std.json.parseFromSlice(AgentReply, allocator, reply, .{
        .ignore_unknown_fields = false,
    });
    defer parsed.deinit();
    try validateSkills(parsed.value.skills);
    return std.json.Stringify.valueAlloc(allocator, PublicResponse{
        .status = .connected,
        .skillsRuntime = .available,
        .skills = parsed.value.skills,
    }, .{});
}
```

- [ ] **Step 4: Register and run the test module**

Add the module and `b.addTest` artifact to `build.zig`, then run `zig build test --summary all`.

Expected: PASS, including empty, multiple, malformed, oversized, and duplicate-ID cases.

- [ ] **Step 5: Commit the native response boundary**

```bash
git add src/agent_status.zig tests/agent_status.test.zig build.zig
git commit -m "feat: validate public desktop agent status"
```

### Task 2: Fixed read-only desktop bridge command

**Files:**
- Modify: `src/main.zig` imports, handler array, dispatcher, and bridge policy
- Modify: `app.json` bridge command manifest
- Modify: `tests/desktop-shell-static.test.mjs`

**Interfaces:**
- Consumes: `agent_status.mapAgentReply`, `agent_status.unavailable`, and `App.agent_supervisor`.
- Produces: async command `desktop.get_agent_status` accepting exact `{}` and returning the spec's connected or unavailable response.
- Security boundary: invokes only `supervisor.call("skills.list", "{}")`; the WebView supplies neither method nor Agent arguments.

- [ ] **Step 1: Update static tests first**

Add assertions that the manifest, policy, and `[11]` handler registry include exactly one `desktop.get_agent_status` entry scoped to the production origin. Replace the old assertion that Agent lifecycle adds no WebView surface with assertions that the only Agent-facing surface is this fixed status command, its payload is compared with `{}`, and its call contains literal `"skills.list", "{}"`.

- [ ] **Step 2: Run static tests and verify RED**

Run: `npm run test:static`

Expected: FAIL because the manifest, handler, policy, and fixed Agent call are absent.

- [ ] **Step 3: Add the minimal bridge handler**

Import `agent_status`, grow `bridge_handlers` to 11, register the new handler, and implement this behavior:

```zig
fn getAgentStatus(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
    if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
    const self: *App = @ptrCast(@alignCast(context));
    const supervisor = self.agent_supervisor orelse {
        try responder.success(invocation.request.id, agent_status.unavailable(.agent_unavailable));
        return;
    };
    const reply = supervisor.call("skills.list", "{}") catch {
        try responder.success(invocation.request.id, agent_status.unavailable(.agent_unavailable));
        return;
    };
    defer self.allocator.free(reply);
    const public_json = agent_status.mapAgentReply(self.allocator, reply) catch {
        try responder.success(invocation.request.id, agent_status.unavailable(.invalid_agent_response));
        return;
    };
    defer self.allocator.free(public_json);
    try responder.success(invocation.request.id, public_json);
}
```

Add the command to `bridge_policies` and `app.json` with only `https://keco-studio-main.vercel.app`. Add the `agent_status` import to both executable module graphs in `build.zig` if the direct Zig import is not used.

- [ ] **Step 4: Run desktop verification**

Run: `npm run test:static && zig build test --summary all`

Expected: PASS with 11 registered handlers, a fixed read-only Agent method, and no version metadata changes.

- [ ] **Step 5: Commit the bridge command**

```bash
git add src/main.zig app.json tests/desktop-shell-static.test.mjs build.zig
git commit -m "feat: expose desktop agent status"
```

### Task 3: Strict web runtime contract

**Files:**
- Modify: `/home/ltt/project/keco-studio/src/lib/desktopRuntime.ts`
- Modify: `/home/ltt/project/keco-studio/tests/unit/desktop-runtime.test.ts`

**Interfaces:**
- Consumes: native command `desktop.get_agent_status` with `{}`.
- Produces: `DesktopSkillView`, `DesktopAgentStatus`, and `getDesktopAgentStatus(): Promise<DesktopAgentStatus>`.
- Status union: connected `{kind:"connected",skillsRuntime:"available",skills:DesktopSkillView[]}`, unavailable `{kind:"unavailable",skillsRuntime:"unavailable",reason:"agent_unavailable"|"invalid_agent_response"}`, or `{kind:"legacy-unknown"}` for bridge error code `unknown_command`.

- [ ] **Step 1: Write failing parser tests**

Add tests that install the real bridge shim, invoke `getDesktopAgentStatus`, and assert the exact command and `{}` payload. Cover connected zero/multiple Skills, both unavailable reasons, and `unknown_command`. Add table-driven rejection cases for missing fields, extra fields at every object level, wrong literal values, wrong types, malformed arrays, empty or duplicate Skill IDs, and unsafe string lengths.

```ts
await expect(getDesktopAgentStatus()).resolves.toEqual({
  kind: 'connected',
  skillsRuntime: 'available',
  skills: [{ id: 'keco-create-map', activeVersion: '1.2.0', enabled: true, status: 'ready' }],
});
expect(invoke).toHaveBeenCalledWith('desktop.get_agent_status', {});
```

- [ ] **Step 2: Run focused runtime tests and verify RED**

Run: `npm test -- --runInBand tests/unit/desktop-runtime.test.ts`

Expected: FAIL because `getDesktopAgentStatus` and its types do not exist.

- [ ] **Step 3: Implement the strict command parser**

Add `desktop.get_agent_status` to `DesktopCommand`. Validate objects with exact-key helpers, literal statuses, bounded strings, unique Skill IDs, booleans, and arrays before returning the discriminated union. Catch only a bridge error with code `unknown_command` as `legacy-unknown`; allow other invocation and contract failures to reject so the component can show retry.

```ts
export async function getDesktopAgentStatus(): Promise<DesktopAgentStatus> {
  try {
    const value = await requireDesktopBridge().invoke('desktop.get_agent_status', {});
    return parseDesktopAgentStatus(value);
  } catch (error) {
    if (isUnknownCommandError(error)) return { kind: 'legacy-unknown' };
    throw error;
  }
}
```

- [ ] **Step 4: Run runtime tests and typecheck**

Run: `npm test -- --runInBand tests/unit/desktop-runtime.test.ts && npm run typecheck`

Expected: PASS with malformed or over-permissive native data rejected.

- [ ] **Step 5: Commit the web runtime contract**

```bash
git add src/lib/desktopRuntime.ts tests/unit/desktop-runtime.test.ts
git commit -m "feat: read desktop agent status"
```

### Task 4: Desktop-only Local Agent UI on the MCP page

**Files:**
- Create: `/home/ltt/project/keco-studio/src/components/mcp/DesktopAgentStatus.tsx`
- Create: `/home/ltt/project/keco-studio/tests/unit/mcp/desktop-agent-status.test.tsx`
- Modify: `/home/ltt/project/keco-studio/src/app/(dashboard)/mcp/page.tsx`
- Modify: `/home/ltt/project/keco-studio/src/app/(dashboard)/mcp/page.module.css`
- Modify: `/home/ltt/project/keco-studio/tests/unit/mcp/mcp-account-page.test.ts`

**Interfaces:**
- Consumes: `getDesktopRuntimeInfo()` and `getDesktopAgentStatus()` from `desktopRuntime`.
- Produces: client component `DesktopAgentStatus` that renders `null` in browsers and a native status section in supported or legacy Desktop.
- Render order: page header, `DesktopAgentStatus`, `McpConnectionCommands`, `McpConnectionsList`.

- [ ] **Step 1: Load the frontend-design guidance**

Read `frontend-design/SKILL.md` and constrain the visual treatment to the existing MCP page's typography, separators, button treatment, error colors, spacing, and responsive breakpoint.

- [ ] **Step 2: Write failing component behavior tests**

Using Testing Library, test the real component with only `desktopRuntime` calls mocked at the native boundary. Cover browser hidden; runtime loading; supported Desktop identity shown before Agent resolves; connected zero Skills; connected multiple Skills with version/enabled/status; Agent unavailable; invalid response unavailable; legacy Desktop upgrade message; thrown check failure; retry success; and an older overlapping request being ignored after a newer retry.

```tsx
render(<DesktopAgentStatus />);
expect(await screen.findByText('Keco Desktop 0.5.0 · Windows x64')).toBeInTheDocument();
expect(await screen.findByText('Agent connected')).toBeInTheDocument();
expect(screen.getByText('keco-create-map')).toBeInTheDocument();
```

Update the page wiring test to assert the component appears before `McpConnectionCommands` and that the browser-only path has no server-side native call.

- [ ] **Step 3: Run focused UI tests and verify RED**

Run: `npm test -- --runInBand tests/unit/mcp/desktop-agent-status.test.tsx tests/unit/mcp/mcp-account-page.test.ts`

Expected: FAIL because the component and page mount do not exist.

- [ ] **Step 4: Implement the client component and restrained styles**

Use a request generation counter and mounted cleanup flag so stale calls cannot overwrite current state. Return `null` after a browser runtime result. Render a section titled `Local Agent`, status rows, a compact Skill list, concise empty/error/legacy text, and a `Check again` button. Add CSS classes under the existing module using current colors, borders, 13–14 px text, 6–7 px radii, focus-visible outlines, and the 680 px responsive breakpoint.

```tsx
const checkAgent = useCallback(async () => {
  const requestId = ++requestIdRef.current;
  setAgentState({ kind: 'loading' });
  try {
    const result = await getDesktopAgentStatus();
    if (mountedRef.current && requestId === requestIdRef.current) setAgentState(result);
  } catch {
    if (mountedRef.current && requestId === requestIdRef.current) setAgentState({ kind: 'failed' });
  }
}, []);
```

- [ ] **Step 5: Run focused UI tests and typecheck**

Run: `npm test -- --runInBand tests/unit/mcp/desktop-agent-status.test.tsx tests/unit/mcp/mcp-account-page.test.ts && npm run typecheck`

Expected: PASS for browser hiding, desktop states, retry, stale-result protection, order, and responsive wiring.

- [ ] **Step 6: Commit the MCP page UI**

```bash
git add src/components/mcp/DesktopAgentStatus.tsx tests/unit/mcp/desktop-agent-status.test.tsx 'src/app/(dashboard)/mcp/page.tsx' 'src/app/(dashboard)/mcp/page.module.css' tests/unit/mcp/mcp-account-page.test.ts
git commit -m "feat: show local agent on MCP page"
```

### Task 5: Cross-repository verification and handoff

**Files:**
- Verify only; update implementation or tests only when a verification exposes a real defect.

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces: a verified desktop branch and web branch ready for review without release or version changes.

- [ ] **Step 1: Run desktop verification from the desktop worktree**

Run: `npm run test:static && zig build test --summary all`

Expected: PASS with no failures.

- [ ] **Step 2: Run focused and repository-level web verification from the Studio worktree**

Run: `npm test -- --runInBand tests/unit/desktop-runtime.test.ts tests/unit/mcp/desktop-agent-status.test.tsx tests/unit/mcp/mcp-account-page.test.ts`

Run: `npm run typecheck`

Run: `npm run build`

Expected: all commands PASS. If the production build requires unavailable remote configuration, record the exact external failure after focused tests and typecheck pass; do not weaken the build or tests.

- [ ] **Step 3: Confirm scope and security invariants**

Run: `git diff --check` in both repositories, inspect both branch diffs, and confirm there is no product-version edit, no generic method forwarding, no Agent payload forwarding, no secret/path/PID/log field, no browser-visible section, and no write operation.

- [ ] **Step 4: Request code review and apply only verified findings**

Use `superpowers:requesting-code-review`, review against the spec and plan, and run the affected focused tests after every correction.

- [ ] **Step 5: Complete the development branches without publishing**

Use `superpowers:verification-before-completion` and `superpowers:finishing-a-development-branch`. Report both commit IDs and the exact later demonstration sequence: deploy Studio, merge Desktop, then rebuild the unchanged `0.5.0` installer against that deployed web commit.
