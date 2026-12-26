# Evidence — G4 compaction landed (2026-12-11)

Campaign: `HANDOFF/claude-parity-2026-12-11/` Phase 3. Contract:
`docs/parity-wip/compact.md` §7 (+ `hooks.md` §3c). Index:
`docs/PARITY_WITH_CLAUDE_CODE.md`.

## Changed files (all additive; zero overlap with product-coding-loop WIP)

- NEW `Sources/AgentCore/Compaction/CompactionRestoration.swift` — CC-shaped
  restoration package builder (tools-used carry, recently-used files re-read,
  invoked skills re-resolved, environment line, skill index + instructions)
- `Sources/AgentCore/Agent/AgentLoop.swift` — PreCompact gating (proactive +
  reactive with MicroCompactor fallback and CC's verbatim force string),
  PostCompact fires, boundary records, restoration pending-state, manual-flag
  consumption at turn start, `toolsUsedIn`/`firePostCompact`/`recordBoundary`
  helpers
- `Sources/AgentCore/Diagnostics/WireTranscript.swift` —
  `recordCompactionBoundary` (full S14 metadata + cumulative dropped-token
  accumulator + cross-turn `conversationId` override); contextCompacted stub
  replaced (boundary now comes from the rewrite sites)
- `Sources/AgentCore/Safety/SessionReadTracker.swift` — ordered recency
  (capped 50, most-recent-first `recentPaths`)
- `Sources/AgentCore/Skills/SkillToolGate.swift` — invoked-skill names
  (additive `record(...skillName:)`, `invokedSkillNames`, clear)
- `Sources/AgentCore/Tools/Builtins/LoadSkillTool.swift` — records skill name
- `Sources/AgentCore/Conversation/Conversation.swift` —
  `pendingPostCompactRestoration` (additive Codable, default false)
- `Sources/AgentCore/Hooks/HookDispatcher.swift` + `HookConfigStore.swift` —
  PreCompact/PostCompact constants, fire methods, config slots, parse/encode
  aliases (bare `pre`/`post` stay Pre/PostToolUse), store mappings
- `App/ViewModels/ChatViewModel+SlashCommands.swift` — manual /compact:
  PreCompact gate (deny → no rewrite), boundary record, PostCompact,
  restoration flag before persist
- NEW `Tests/AgentCoreTests/CompactionG4Tests.swift` (7 tests)
- `Tests/AgentCoreTests/WireTranscriptTests.swift` — boundary tests replace
  the Phase-1 stub test (8 tests now)

## Commands + results

| Command | Result |
|---|---|
| `swift build` | **Build complete! (8.74s)** |
| `xcodebuild -scheme VibeCoder build` (App target) | **BUILD SUCCEEDED** |
| `swift test --filter "CompactionG4Tests\|WireTranscriptTests"` | **15/15 passed** |
| `swift test --filter "HookDispatcherG1Tests\|AgentLoopG1FirePointTests"` | **16/16 passed** (post-AgentLoop-edit regression) |
| **`swift test` (FULL suite)** | **All tests passed, exit 0** (~3.5 min) — the strongest signal; compaction changes touch core loop behavior |
| `./scripts/eval-gate.sh` | **passed (15 filters, 30s)** |

## Coverage highlights

- Reactive overflow path: PreCompact fires (trigger "auto"), PostCompact
  receives the summary, boundary record carries pre/post tokens with correct
  `cumulativeDroppedTokens` math, `preservedSegment` uuids, `.contextCompacted`
  event, persisted history shrinks, turn completes via retry.
- **PreCompact deny → forced fallback**: with no tool bodies to micro-compact,
  the loop force-compacts and emits CC's verbatim
  "Conversation too long, so it was compacted despite a PreCompact hook's block."
  as an `.info` event; boundary still recorded.
- Restoration package: `<tools-used-before-summary>` carry (deduped),
  `[Restored file]` re-reads with on-disk content, `model=` identity, header;
  empty conversation → no crash, sections absent.
- Manual flag flow: `pendingPostCompactRestoration=true` → next turn's first
  request system prompt contains the package (verified via request capture).
- Trigger matchers: PreCompact group matched "manual" does not fire for "auto".
- Cross-turn boundary records (unbound) route to the conversation's file and
  do not leak a binding.

## Documented deviations (compact.md §7)

- Wire-only proactive compaction: hooks fire, NO boundary record (persisted
  transcript untouched).
- Restoration rides the nudges → system-prompt channel (no in-loop attachment
  channel exists; ContextAttachment is App-layer only).
- Tools-used carry lives in the package, not the summary carrier message.
- Idle-compaction trigger deferred (greenfield; CC never live-observed it).
- Proximity trigger = existing `autoCompactThresholdPercent` setting (default
  70%, user-settable to CC-like 96) — behavior preserved, mapping documented.

## Follow-ups

- Full `ci-pr.sh` (mock T0/012/013 evals) at first PR.
- Golden-session eval task with `oracle.sh` for post-compact task continuation
  (plan §4 Phase 3 done-when) — needs an eval-runner task definition.
- Live dogfood: manual /compact in-app → inspect
  `rollout/wire-<conversationId>.jsonl` boundary + next-turn restoration.