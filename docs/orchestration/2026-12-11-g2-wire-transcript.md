# Evidence — G2 wire transcript landed (2026-12-11)

Campaign: `HANDOFF/claude-parity-2026-12-11/` Phase 1. Contract:
`docs/parity-wip/wire-transcript.md`. Index: `docs/PARITY_WITH_CLAUDE_CODE.md`.

## Changed files (all additive; zero overlap with product-coding-loop WIP)

- NEW `Sources/AgentCore/Diagnostics/WireTranscript.swift`
- NEW `Tests/AgentCoreTests/WireTranscriptTests.swift`
- NEW `Tests/Fixtures/cc-baseline-2.1.341.jsonl` (captured CC 2.1.341 baseline, 36 lines)
- `Sources/AgentCore/Agent/AgentSession.swift` (+beginTurn/defer endTurn/+ingest)
- `Sources/AgentCore/Events/EventStreamProvider.swift` (+beginTurn/defer endTurn/+ingest)
- `Sources/AgentCore/Backends/OpenAICompatibleClient.swift` (+recordSettledRequest gate in recordSettledModelIO)
- `Sources/AgentCore/Settings/AppSettings.swift` (+wireTranscriptEnabled, default false)
- `Sources/AgentCore/Agent/AgentRunBootstrap.swift` (+settings→isEnabled pass-through)
- NEW `docs/parity-wip/wire-transcript.md`, `docs/PARITY_WITH_CLAUDE_CODE.md`

## Commands + results

| Command | Result |
|---|---|
| `swift build` | **Build complete! (5.05s)** — no new warnings |
| `swift test --filter WireTranscriptTests` | **7/7 passed** (gate-off silence; turn lifecycle + parentUuid chain + batched tool results; blob/shape dedup + tail/digest/usage; unbound fallback; compact_boundary stub; fixture conformance; perf guard) |
| `./scripts/eval-gate.sh` | **passed (15 filters, 30s)** — no regressions |
| Perf guard detail | 500 synthetic cycles → 2003 entries in **0.31s** (< 5s bar) |
| Fixture conformance detail | structural contract verified both directions vs captured CC baseline; CC envelope-per-type ground truth (uuid on conversation entries only; request uses `id`; blob minimal) encoded in assertions |

## Notes

- Default OFF (`wireTranscriptEnabled = false`); enable via settings → writes
  `rollout/wire-<conversationId>.jsonl`.
- Full `ci-pr.sh` (swift test + mock T0/012/013) deferred to first PR per
  campaign orient brief (suite has historical hang risk in BugHuntMCPTests).
- Phase 3 (G4) will expand `compact_boundary` metadata; Phase 2 (G1) adds hook
  attachments; both noted in the contract doc's "Extending" section.