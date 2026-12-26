# Hooks — AgentLoop call contract (wave 2)

Owner: `hooks` (`Sources/AgentCore/Hooks/HookDispatcher.swift`).
Do **not** edit `AgentLoop.swift` from this track. Wave-2 `loop` must switch
the call sites below.

ZCode semantics (`agent-loop.md` §5): Stop `continue: true` + additionalContext
forces ≤3 more model steps; PreToolUse may deny / ask / allow and rewrite
`tool_input` via `updatedInput`; exit 2 / `decision: block` still deny.

---

## Constants

| Symbol | Value | Meaning |
|---|---|---|
| `HookDispatcher.maxStopContinuations` | `3` | Honor Stop-continue at most this many times per turn |
| `HookDispatcher.denyExitCode` | `2` | Process exit → deny |
| `HookDispatcher.eventPermissionRequest` | `"PermissionRequest"` | Config key; optional fire |
| `HookDispatcher.eventPostToolUseFailure` | `"PostToolUseFailure"` | Config key; optional fire |
| `HookDispatcher.eventPreToolUse` | `"PreToolUse"` | |
| `HookDispatcher.eventStop` | `"Stop"` | |
| `HookDispatcher.eventSessionStart` | `"SessionStart"` | |
| `HookDispatcher.eventUserPromptSubmit` | `"UserPromptSubmit"` | |
| `HookDispatcher.eventPostToolUse` | `"PostToolUse"` | |
| `HookDispatcher.eventNotification` | `"Notification"` | |
| `HookDispatcher.eventPostToolBatch` | `"PostToolBatch"` | G1: after a tool batch resolves |
| `HookDispatcher.eventSessionEnd` | `"SessionEnd"` | G1: session ending (CLI wired; App follow-up) |
| `HookDispatcher.eventStopFailure` | `"StopFailure"` | G1: turn ends on API error |
| `HookDispatcher.eventSubagentStart` | `"SubagentStart"` | G1: subagent spawned (deny-capable) |
| `HookDispatcher.eventSubagentStop` | `"SubagentStop"` | G1: subagent concluded |
| `HookDispatcher.eventPreCompact` | `"PreCompact"` | G4: before compaction; matcher = trigger ("manual"/"auto"); deny-capable |
| `HookDispatcher.eventPostCompact` | `"PostCompact"` | G4: after compaction; receives summary |

PreCompact/PostCompact landed with G4 (Phase 3, 2026-12-11) — see §3c and
`parity-wip/compact.md` §7 for the compaction-path contract.

`config.json` / `hooks.json` may declare `PermissionRequest` and
`PostToolUseFailure` (nested or snake_case). Parse is fail-open; declaring
them does not crash.

---

## 1. Stop continuation (required)

When a model step ends with **no tool calls** (natural `stop` / `end_turn`),
**do not** call `HookDispatcher.stop`. That wrapper only returns
`HookDecision` and **drops** `continue` / `additionalContext`.

Call:

```swift
let stop = HookDispatcher.stopDetailed(
    reason: reason,                          // e.g. "finished"
    projectRoot: conversation.projectRoot,
    worktreeRoot: conversation.worktreeRootURL
)

if HookDispatcher.shouldContinueAfterStop(stop, continuationCount: n) {
    let body = HookDispatcher.formatHookAdditionalContext(
        [stop.additionalContext].compactMap { $0 }
    )
    // Inject `body` as a hook_context user/system-reminder attachment.
    // Treat hook output as user feedback (system-prompt already says so).
    n += 1
    // continue the model loop (do not break)
} else {
    // break / finish the turn
}
```

`shouldContinueAfterStop` is the ZCode gate:

- `stop.allow == true`
- `stop.shouldContinue == true` (`continue: true` in hook JSON)
- `stop.additionalContext` non-empty (`additionalContext` or `additional_context`)
- `continuationCount < HookDispatcher.maxStopContinuations` (3)

A deny (`decision: "block"` / `"deny"`, or exit 2) sets `allow = false` and
**never** continues.

Keep `HookDispatcher.stop` (or `fireStopHook`) for paths where the turn is
**already ending**: iteration cap, cancel, SessionStart deny, halt. Those must
not honor `continue`.

---

## 2. PreToolUse (required)

Before permission check + tool execute (both `ToolRegistry.execute` and
AgentLoop MCP path), **do not** stay on `HookDispatcher.preTool` if you need
input rewrite or ask. Call:

```swift
let pre = HookDispatcher.preToolDetailed(
    toolName: name,
    argumentsSummary: argumentsJSON,         // prefer raw tool-input JSON
    projectRoot: context.projectRoot,
    worktreeRoot: context.worktreeRoot
)
```

Then, in order:

1. If `pre.allow == false` **or** `pre.permissionDecision == "deny"` →
   do not run the tool. Surface `pre.message` as the error result.
2. If `pre.updatedInputJSON != nil` → replace the tool arguments with that
   JSON object **before** authorize / execute.
3. If `pre.permissionDecision == "ask"` → escalate to the user (permission
   ask) even if the current mode would auto-allow.
4. If `pre.additionalContext` is non-empty → inject via
   `formatHookAdditionalContext` (same hook_context channel as Stop).
5. Otherwise proceed (`permissionDecision` `allow` / nil).

`HookDispatcher.preTool` still wraps `preToolDetailed` and preserves
deny-still-deny / allow-still-allow. `ask` maps to **allow** on the old
`HookDecision` path (no ask bit). Wave-2 loop must use the detailed API.

---

## 3. Optional later (config already parses)

Fire when the pipeline is about to ask the user:

```swift
_ = HookDispatcher.permissionRequest(
    toolName: name,
    payload: argumentsJSON,
    projectRoot: context.projectRoot,
    worktreeRoot: context.worktreeRoot
)
```

Fire after a failed tool (in addition to `postTool`):

```swift
_ = HookDispatcher.postToolUseFailure(
    toolName: name,
    errorSummary: String(result.content.prefix(200)),
    projectRoot: context.projectRoot,
    worktreeRoot: context.worktreeRoot
)
```

---

## 3b. G1 events (landed 2026-12-11 — campaign HANDOFF/claude-parity-2026-12-11)

CC 2.1.341-compatible additions. Payload field names follow the CC binary-docs
schema (research S16: `~/orca/projects/Chat/research/claude-code/notes/live-session-qa.md`).
Stdin envelope keeps the existing fields (`hook_event_name`, `tool_name`, `phase`,
`payload`, `cwd`, …) and adds `session_id` when the fire site has a conversation.

| Fire method | Semantics | Extra envelope fields |
|---|---|---|
| `postToolBatch(toolNames:toolUseIDs:batchSummary:projectRoot:worktreeRoot:sessionId:)` | Once per dispatch batch (AgentLoop, after the dispatch loop; partial cancelled batches skipped). Group matcher fires when ANY batch tool matches. Informational; deny returned for telemetry. | `tool_names`, `tool_use_ids`, `reason: "batch_resolved"` |
| `sessionEnd(reason:…)` | CLI REPL exit only today (`eof` / `user_exit`). App-lifecycle wiring is a documented follow-up (no terminate observer exists yet). | `reason` |
| `stopFailure(errorSummary:…)` | AgentLoop API-error exit path; fires ALONGSIDE Stop (existing behavior unchanged). Harness halts (rapid-refill) keep Stop only. | `error` |
| `subagentStart(agentId:agentType:…)` | TaskTool, BEFORE job registration — DENY-CAPABLE: deny returns an error ToolResult and no job is created (CC `subagent_spawn_denied_by_hook` posture). Matcher subject: agent type. | `agent_id`, `agent_type` |
| `subagentStop(agentId:agentType:agentTranscriptPath:…)` | TaskTool `runAndComplete` — every completion mode converges (completed/failed/cancelled/stalled). Transcript path empty (VC keeps subagent transcripts in the session store). | `agent_id`, `agent_type`, `agent_transcript_path` |

### 3c. PreCompact / PostCompact (landed with G4, 2026-12-11)

| Fire method | Semantics | Extra envelope fields |
|---|---|---|
| `preCompact(trigger:projectRoot:worktreeRoot:sessionId:)` | Before any compaction (proactive/reactive/manual). Matcher subject = trigger `"manual"`/`"auto"`. **DENY-CAPABLE**: reactive deny → MicroCompactor fallback → forced FullReplace with CC's verbatim string only when still over budget; proactive deny → elision-only; manual deny → no rewrite. | `trigger` |
| `postCompact(trigger:summary:projectRoot:worktreeRoot:sessionId:)` | After every successful compaction incl. fallbacks. Receives the summary (S16). | `trigger`, `summary` (≤8KB) |

Config aliases: `PreCompact`/`pre_compact`/`preCompact`,
`PostCompact`/`post_compact`/`postCompact`. Bare `pre`/`post` remain
Pre/PostToolUse aliases. Contract details: `parity-wip/compact.md` §7.

### Shared matcher (Safety/HookMatcher.swift)

CC `Tool(pattern)` rule-syntax matchers (`Bash(git *)`, `run_shell(git status:*)`)
now work on hook groups: `HookMatcherRule.parse` handles bare names, `|`/`,` lists
(paren-protected), and `Tool(pattern)`; pattern matching delegates to
`PermissionRuleMatch.commandMatches` (one wildcard/prefix implementation shared
with G3 authorization rules — CC shares its matcher the same way). Pattern
subject extraction: `command` / `file_path` / `path` fields from JSON payloads,
else raw payload text. Fail-closed: a pattern rule with no payload never
matches. Detection: balanced parentheses ⇒ rule syntax; every legacy matcher
style (bare, list, raw regex) keeps its exact prior behavior.

Tests: `Tests/AgentCoreTests/HookDispatcherG1Tests.swift` (14) +
`AgentLoopG1FirePointTests.swift` (2, loop-level). Evidence:
`docs/orchestration/2026-12-11-g1-hooks.md`.

---

## Hook stdout JSON (what the dispatcher already parses)

Stop:

```json
{ "continue": true, "additionalContext": "run the test suite" }
```

(`additional_context` alias accepted.)

PreToolUse:

```json
{
  "permissionDecision": "allow",
  "updatedInput": { "path": "/tmp/x" },
  "additionalContext": "rewrote path"
}
```

(`updated_input` as object **or** JSON string; also under `hookSpecificOutput`.)

Deny (any event): `{ "decision": "block" }` / `"deny"`, or process **exit 2**.

---

## Result types

```swift
public struct StopHookResult: Sendable {
    public var allow: Bool
    public var shouldContinue: Bool
    public var additionalContext: String?
    public var message: String?
}

public struct PreToolHookResult: Sendable {
    public var allow: Bool
    public var permissionDecision: String? // allow|ask|deny
    public var updatedInputJSON: String?
    public var additionalContext: String?
    public var message: String?
}
```
