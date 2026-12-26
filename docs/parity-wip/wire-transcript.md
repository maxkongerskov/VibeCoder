# Wire transcript (`wire-transcript`) — G2 contract

Owner: `Sources/AgentCore/Diagnostics/WireTranscript.swift`.
Campaign: `HANDOFF/claude-parity-2026-12-11/` (spec: `specs/G2-wire-transcript.md`;
CC wire truth: `~/orca/projects/Chat/research/claude-code/notes/live-session-qa.md` S6–S14).
Landed: 2026-12-11, Phase 1. Evidence: `docs/orchestration/2026-12-11-g2-wire-transcript.md`.

## What it is

A CC-shaped, append-only JSONL **audit** transcript per conversation, written
alongside (never replacing) AgentTraceService and ModelIORecorder:

```
~/Library/Application Support/VibeCoder/rollout/wire-<conversationId>.jsonl
~/Library/Application Support/VibeCoder/rollout/wire-unbound.jsonl   (fallback)
```

Correlates with `model-io-<streamID>.jsonl` via the `streamID` field on every
`api-request` entry.

## Gate + wiring (observer-only)

- `AppSettings.wireTranscriptEnabled` (default **false**; additive Codable
  pattern) → `AgentRunBootstrap.buildLoopConfiguration` sets
  `WireTranscript.isEnabled`.
- Conversation entries: `AgentSession.execute` and `LoopEventStreamProvider.runTurn`
  call `beginTurn` / `ingest(AgentEvent)` / `endTurn` (defer — cancel/throw safe).
- Wire entries: `OpenAICompatibleClient.recordSettledModelIO` calls
  `recordSettledRequest` next to the ModelIORecorder gate.
- **Zero AgentLoop logic changes.** Writes never throw; failures are silent.
- Concurrency: lock-guarded statics (ModelIORecorder pattern). Single-slot turn
  binding — concurrent turns across conversations bind last-writer-wins
  (documented limitation).

## Entry types (Phase 1)

`permission-mode` (per turn boundary; VC ExecutionMode rawValues) ·
`user` (promptId, rowSource) · `assistant` (**one line per content block**
sharing `message.id`: thinking/text/tool_use; tool_use `input` parsed when the
arguments are valid JSON, else raw string) · batched `tool_result` user entries
(ONE entry, N blocks — CC wire shape) · `tools-used` (deduped, carries within
conversation) · `system/turn_duration` (reason) · `system/compact_boundary`
(stub — full CC metadata lands with G4/Phase 3) · `system/error` ·
`api-request-blob` (sha256 content-addressed, deduped) · `api-request-shape`
(once per unique {system,tools}; shapeHash16 referenced by requests) ·
`api-request` (scalars + tail/keep/requestDigest/usage/finishReason — no
messages/tools inline).

Envelope: every entry stamped `uuid`/`sessionId`/`timestamp`/`parentUuid` chain/
`version` (`vibecoder-wire-0.1`). CC fixture ground truth: conversation entries
carry uuid/parentUuid; wire entries are leaner (shape/request: no uuid — request
uses `id`; blob: sessionId only). VC stamps the full envelope on everything —
deliberate superset, harmless for audit.

## Privacy, retention & purge

The wire transcript is **opt-in debug tooling** (`wireTranscriptEnabled`,
default **false**) — not a product data store. If it is never enabled, nothing
is written, ever.

When enabled, it records the **full conversation verbatim** — every prompt,
response, thinking block, and tool payload (including file contents read or
written by tools), plus resolved request shapes and environment details —
unencrypted, append-only, to:

```
~/Library/Application Support/VibeCoder/rollout/wire-<conversationId>.jsonl
```

**What that means:**

- **No redaction.** Secrets, credentials, and local paths that appear in
  prompts or tool payloads are captured as-is. Do not enable wire transcripts
  on projects where prompt content must stay off disk.
- **No retention limit / rotation.** Files grow per conversation and persist
  until deleted manually. There is no automatic expiry (a follow-up, not a
  current feature — do not assume otherwise).
- **No network.** Files stay local; nothing is uploaded anywhere.

**To purge** (disable first, or the file keeps appending):

```sh
rm "$HOME/Library/Application Support/VibeCoder/rollout/"wire-*.jsonl
```

When sharing a transcript (bug reports, CC-parity comparisons), treat it the
same as the shipped fixture: scrub local paths, usernames, and session
content first. The baseline fixture in `Tests/Fixtures/` is the redacted
reference for what a shareable file looks like.

## Documented deviations (do not "fix")

1. No `cacheControl` breakpoints — BYO OpenAI-compatible HTTP is locked
   (LEAD_PLAN/RELEASE_BAR); Anthropic-wire-only concept.
2. `permission-mode` values = plan/build/edit/yolo (CC's five names mapped in
   `docs/PARITY_WITH_CLAUDE_CODE.md`).
3. No `ai-title`, no cwd/gitBranch envelope fields yet.
4. No top-level structured `toolUseResult` stamps in Phase 1 (ToolResult has no
   structured payload; block-level `is_error` only). Lands with tool-surface work.
5. `base` emitted on api-request (S6 ground truth; absent from the baseline
   fixture — superset).
6. Full-envelope stamping on blob entries (see above).

## Tests

`Tests/AgentCoreTests/WireTranscriptTests.swift` (7): gate-off silence; full turn
lifecycle shape + parentUuid chain + batched results; blob/shape dedup + tail/
digest/usage; unbound fallback; compact_boundary stub; **fixture conformance vs
`Tests/Fixtures/cc-baseline-2.1.341.jsonl`** (captured CC 2.1.341 baseline,
structural contract both directions); perf guard (500 cycles / 2003 entries < 5s;
measured 0.31s).

## Extending (Phase 3/G4 and beyond)

- `compact_boundary` full metadata (preTokens/postTokens/cumulativeDropped/
  durationMs/preservedSegment) — G4.
- `file-history-snapshot` / `file-history-delta` from checkpoint/hunk sites.
- Hook `attachment` records (hook_success) from HookDispatcher — G1.
- queue-operation entries from InterjectionBuffer — optional.