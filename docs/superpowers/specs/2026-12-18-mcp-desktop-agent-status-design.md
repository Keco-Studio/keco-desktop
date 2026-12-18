# MCP Page Desktop Agent Status Design

**Date:** 2026-12-18

## Goal

Make the native desktop work visibly and honestly demonstrable from Keco Studio's existing `/mcp` page. A person opening the page in Keco Desktop must be able to confirm that the page is running inside Desktop, that the bundled native Agent is reachable, that the Skills Runtime responds, and which Skills are installed. The browser version must keep its current MCP page without desktop-only decoration.

## Scope

This slice adds one read-only native status boundary and one desktop-only web section. It does not expose a generic Agent RPC bridge and does not add Skill installation, upgrade, enable, disable, uninstall, MCP configuration, or model execution controls.

## User Experience

On `/mcp`, immediately below the page heading and before “Connect a client,” Keco Desktop shows a section titled “Local Agent.” It contains:

- Desktop product version, platform, and architecture.
- Agent connection state: connected, unavailable, or check failed.
- Skills Runtime state.
- Installed Skill count and a compact list containing Skill ID, active version, enabled state, and runtime status.
- A “Check again” button that performs a fresh native read.

The section uses the existing MCP page spacing, borders, typography, loading skeletons, and error presentation. Empty Skills is a successful state and says that no local Skills are installed. Browser sessions render no Local Agent section. A legacy Desktop build that lacks the new command shows an upgrade-oriented unavailable state rather than a false success.

## Native Boundary

Add one origin-scoped asynchronous command:

`desktop.get_agent_status`

The command accepts an exact empty object and returns one of two strict response shapes.

Success:

```json
{
  "status": "connected",
  "skillsRuntime": "available",
  "skills": [
    {
      "id": "keco-create-map",
      "activeVersion": "1.2.0",
      "enabled": true,
      "status": "ready"
    }
  ]
}
```

Unavailable:

```json
{
  "status": "unavailable",
  "skillsRuntime": "unavailable",
  "reason": "agent_unavailable"
}
```

The desktop shell calls its owned Agent supervisor with the fixed method `skills.list` and fixed body `{}`. The webpage cannot select an Agent method or supply Agent arguments. Native response parsing is bounded and validated before the result crosses the WebView bridge. Internal paths, authentication secrets, process identifiers, logs, and raw native errors never cross the boundary.

The command is allowed only for `https://keco-studio-main.vercel.app`, matching all existing desktop bridge commands.

## Web Runtime Contract

Extend `desktopRuntime` with a typed `getDesktopAgentStatus()` function and strict runtime parsing. The function distinguishes:

- Browser: no native bridge, so the component renders nothing.
- Supported Desktop: returns validated Agent and Skill state.
- Legacy Desktop: the bridge reports `unknown_command`; the UI reports that a newer Desktop build is required.
- Failed check: the UI offers “Check again.”

The existing `desktop.get_runtime_info` call remains the source for product version, platform, and architecture. The new status call supplies only Agent and Skill state.

## Components and Data Flow

Create a focused client component under `src/components/mcp` and mount it in the existing MCP page:

1. Component calls `getDesktopRuntimeInfo()` after mount.
2. Browser state returns `null`, preserving the existing web page exactly.
3. Desktop state is rendered immediately with its version and platform while Agent status loads.
4. Component calls `getDesktopAgentStatus()`.
5. Native shell calls the fixed Agent `skills.list` method.
6. The component renders connected, empty, unavailable, or failed state.
7. “Check again” repeats steps 4–6 without reloading the page.

No server API, database table, or persisted web state is introduced.

## Error Handling

- Agent missing, failed to start, disconnected, or failed after one supervisor recovery attempt: return the stable `agent_unavailable` reason.
- Invalid Agent response: return a stable `invalid_agent_response` reason.
- Unknown Desktop command: identify the Desktop as legacy and recommend reinstalling the current build.
- Bridge invocation or contract failure: show a local check failure with retry.
- Component unmount or overlapping retries: ignore stale results.

User-facing messages remain concise and do not reveal native implementation details.

## Security

- Read-only fixed command; no generic Agent method proxy.
- Exact empty request body.
- Existing production-origin restriction remains in force.
- Bounded response and strict field validation on both native and web sides.
- No secrets, file paths, process details, or raw logs returned.
- No write operation or approval flow is added in this slice.

## Testing

Desktop tests cover:

- Bridge manifest and policy contain only the new fixed read-only command.
- Empty payload enforcement.
- Connected Agent response with zero and multiple Skills.
- Agent unavailable and malformed Agent response mapping.
- The WebView cannot choose arbitrary Agent methods.

Web tests cover:

- Runtime response parsing and rejection of extra, missing, or malformed fields.
- Browser session hides the Local Agent section.
- Desktop loading, connected, empty, unavailable, legacy, error, and retry states.
- `/mcp` mounts the component ahead of the existing MCP sections.

Verification runs the focused desktop Zig tests, desktop static tests, focused web Jest tests, web typecheck, and production builds required by each repository.

## Release Note

This changes desktop and web together but does not change the product version during development. A demonstrable installed build requires deploying the web commit and rebuilding the desktop installer against that deployed web commit after both repository changes are merged.
