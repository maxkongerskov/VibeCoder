# Parity with Claude Code — index

Campaign: `HANDOFF/claude-parity-2026-12-11/` (orient brief first).
Research base: `~/orca/projects/Chat/research/` — CC 2.1.341 wire-level
reverse-engineering (evidence log `research/claude-code/notes/live-session-qa.md`
S1–S15, ≥95% confidence verdict) + **chatd** (frozen Rust clean-room reference:
`~/orca/projects/Chat/chatd/`). Specs port; no code ports.

This index is the map. Per-subsystem contract docs live in `docs/parity-wip/`
(extended in place as gaps land — repo convention). ZCode parity docs remain
historical; this line of work is user-directed CC-mechanics parity, not a ZCode wave.

## Gap status

| Gap | What | Contract doc | Status |
|---|---|---|---|
| **G2** | CC-shaped wire transcript (audit JSONL) | `parity-wip/wire-transcript.md` | **LANDED 2026-12-11** (Phase 1; 7/7 tests + fixture conformance; evidence `docs/orchestration/2026-12-11-g2-wire-transcript.md`) |
| G1 | Hook events +5 landed (PostToolBatch, SessionEnd, StopFailure, SubagentStart/Stop) + shared CC-syntax matcher; Pre/PostCompact ride with G4 | `parity-wip/hooks.md` §3b | **LANDED 2026-12-11** (Phase 2; 14+2 tests, evidence `docs/orchestration/2026-12-11-g1-hooks.md`) |
| G4 | Compaction restoration package + triggers + Pre/PostCompact hooks + boundary records | `parity-wip/compact.md` §7 | **LANDED 2026-12-11** (Phase 3; 7+2 tests, full suite green, evidence `docs/orchestration/2026-12-11-g4-compaction.md`) |
| G3-T1 | Rule-grammar conformance (S4 corpus) + file-tool path rules (`Edit(/**)`) + precedence documented + recently-blocked log | `parity-wip/perms.md` G3-T1 section | **LANDED 2026-12-11** (Phase 4; evidence `docs/orchestration/2026-12-11-g3t1-g5.md`) |
| G5 | Changed-on-disk reminder (FileChangeTracker + SystemReminder.changedOnDisk) | (campaign `specs/G5-changed-on-disk.md`) | **LANDED 2026-12-11** (Phase 4; T6c reproduced at loop level) |
| G3-T2 | Auto-mode NL layer | — | **deferred** (evals-gated) |
| G6/G7 | Fidelity options / subagent push-vs-poll verification | — | product-decided / verification-only |

## Permission-mode mapping (VC ↔ CC)

| VibeCoder (ExecutionMode) | CC 2.1.341 analog | Notes |
|---|---|---|
| `plan` | plan mode | VC enforces read-only at dispatch (engine-level); CC's is prompt-level (S11) — VC is stricter |
| `build` | manual / accept-edits-ish default | ask-gated mutations |
| `edit` | accept edits | auto-accept file edits |
| `yolo` | bypass permissions | no gates |
| — | auto mode (5th CC mode) | no VC analog; G3-T2 deferred |

## Ground rules

- Evidence discipline per `RELEASE_BAR.md`: every landed item gets a dated
  proof-pack row (`docs/orchestration/`) — command + result, not vibes.
- Never loosen an existing permission gate without evidence rows.
- CC-compatible names/config keys wherever semantics match (hook scripts and
  `.claude/settings.json` rules stay interchangeable).
- No growth of `AgentLoop.swift`/`ChatViewModel.swift` except to move code out.