# Evidence — 2026-12-26 audit fixes + restyle reconciliation

Trigger: second-opinion audit of the 52-item uncommitted working tree
(2026-12-26, verified in code). Fixes below land with the parity campaign
commit; the Dec 11 App UI restyle batch (previously undocumented) is
recorded here per the ground rule "every landed item gets a dated
proof-pack row".

## Fix 1 — Manual /compact boundary (audit P1)

`handleCompact` looked up the compactor's fresh-UUID summary message in the
original transcript, never found it, and fell to a fallback that appended
the summary at the END — so `Conversation.activeMessages` (model context)
collapsed to a single summary message, silently discarding the recent tail
the compactor promised to keep. The bug only fired on the summarizer happy
path (the elision fallback preserves IDs), which is why it survived testing.

- `Sources/AgentCore/Conversation/Conversation.swift` — NEW
  `applyManualCompactionBoundary(compacted:summaryText:)`: pins the boundary
  identity-based (first compacted message whose id exists in the original
  transcript), works for both the summary path and the ID-preserving
  elision path. (The audit's suggested `dropFirst().first?.id` fix would
  have broken the elision path — do not revive it.)
- `App/ViewModels/ChatViewModel+SlashCommands.swift` — `handleCompact` now
  calls the boundary helper instead of inline lookup.
- NEW `App/Tests/CompactBoundaryTests.swift` (3 tests): full `/compact`
  through the view model (summary path: boundary before the tail,
  `activeMessages` = summary + kept 6, UI keeps all 12 originals), plus
  direct boundary-application tests for the elision (IDs preserved, nothing
  drops from model context) and fresh-summary-head paths.

## Fix 2 — Hook dispatch off MainActor / AgentLoop actor (audit P2)

Hook handlers block on a process semaphore (default 5s/handler, serial);
firing them synchronously on the MainActor (manual /compact) or inside the
AgentLoop actor froze UI/loop for up to N×5s per hook run.

- `App/ViewModels/ChatViewModel+SlashCommands.swift` — PreCompact/PostCompact
  fire inside `Task.detached` awaited from the MainActor task.
- `Sources/AgentCore/Agent/AgentLoop.swift` — NEW `preCompactHook` helper;
  `firePostCompact` now async; all 8 fire sites await detached tasks;
  PostToolBatch fires detached (locals extracted first — `context` is inout
  at that site). Fail-open semantics unchanged (deliberate, CC-compatible).

## Fix 3 — Restyle reconciliation (audit P1) + Dec 11 restyle record

The Dec 11 evening App UI restyle (18:48–21:36, after the parity evidence
docs were written) was undocumented. This row records it:

- Bubbles (`MessageBubbleViewV2`, `PendingAssistantBubble`) drop the
  `WorkingHeader` mount and `ZCodeActivityStack`; tool/edit cards become
  inline (`InlineToolStatusView`, `InlineEditStatusView` defined in
  `MessageBubbleViewV2.swift`). Settings/sidebar/cards restyled
  (`SettingsViewV2`, `AdvancedSettingsView`, `ZCodeSidebar`,
  `ArtifactCardView`, `PlanCardView`).
- `App/Tests/LiveStreamSlice1CopyTests.swift` — the 3 assertions expecting
  `WorkingHeader` in the bubbles now characterize the new chrome
  (rail → markdown → inline tools ordering; history reasoning never
  live-streams).
- `App/Views/Chat/CodeBlockView.swift:13` — comment reworded to drop the
  literal `ChatViewModel` that tripped the no-ChromeViewModel assertion
  (pre-existing test failure, fails on HEAD too).
- Known follow-up (out of scope): `InlineToolStatusView` has no error state
  for failed tools.

## Fix 4 — Wire-transcript fixture sanitized (audit P2)

`Tests/Fixtures/cc-baseline-2.1.341.jsonl` was a 338 KB real captured
session (local paths, session content). Replaced with a redacted
structure-preserving fixture (63 KB; zero `/Users/` paths, usernames, or
emails — verified by scan). `WireTranscriptTests` (8) still pass against it.

## Commands + results

| Command | Result |
|---|---|
| `swift build` | Build complete (9s) |
| `swift test` (full SPM suite) | **1790 tests, 0 failures** (was 1788 pre-fixes) |
| `xcodebuild test -project App/VibeCoder.xcodeproj -scheme VibeCoder -destination 'platform=macOS'` | **TEST SUCCEEDED — 526 tests, 0 failures** (was 523 tests, 4 assertion failures in 3 tests) |

## Git hygiene

- Stale root `HANDOFF.md` (Sep 30 orchestration log, dead PIDs/tmp paths)
  archived to gitignored `HANDOFF/orchestration-2026-09-30-loop-faces.md`.
- Working tree split into three thematic commits: parity campaign (G1–G5),
  coding-loop polish, App UI restyle.
