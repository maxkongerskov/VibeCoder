# perms — ZCode-parity permission rule syntax

Owner: `perms`. Files: `Sources/AgentCore/Safety/PermissionRules.swift`,
`Sources/AgentCore/Safety/ToolAuthorization.swift`. Did not touch AgentLoop,
tools, RememberedGrants, SwiftUI, or existing tests.

## What landed

Structured **command-prefix** rules for `run_shell` and **domain** rules for
`fetch_url` / `web_search`, plus a public **suggested-update** type for wave-2
approval sheets. Existing rule file paths and Claude `allow|deny|ask` still
parse; `commandContains` substring matching is unchanged.

## On-disk format (extend, do not replace)

Same files as before:

- `~/.vibecoder/permissions.json` / `~/.agentos/permissions.json`
- `<project>/.vibecoder/permissions.json` / `.agentos/permissions.json`
- `<project>/.claude/settings.json` → `permissions.allow|deny|ask`

New optional fields on a rule object (ignored by older readers):

```json
{ "kind": "allow", "tool": "run_shell", "ruleContent": "git status" }
{ "kind": "deny", "tool": "fetch_url", "ruleContent": "*.example.com" }
```

Aliases: `commandPrefix` → prefix `ruleContent`; `host` / `domain` → host
`ruleContent`. Do **not** add a new JSON schema version or a second store.

Claude-compatible:

- `Bash(git status)` / `Bash(git status:*)` → `run_shell` + `ruleContent`
  (still sets `commandContains` for the existing parse test)
- `WebFetch(*.example.com)` → `fetch_url` + host `ruleContent`

`alwaysAllow` / `alwaysDeny` grants stay fingerprint-exact (RememberedGrants).
Prefix “always allow `git status`” is a **rule**, not a new grant key.

## Match semantics

`AuthorizationRule.matches(tool:command:url:query:)`:

| Tool | `ruleContent` | Subject | Match |
|---|---|---|---|
| `run_shell` | `git status`, `git status:*`, `npm run` | `command` (and each `SafeBash` segment) | equals prefix **or** starts with `prefix + space/tab` |
| `run_shell` | glob with `*` (not `:*`) | same | `wildcardToRegExp` (`^….*…$`) |
| `fetch_url` / `web_search` | host or `domain:host` or `*.example.com` | URL host; `web_search` also `site:` in `query` | case-insensitive host; `*.example.com` is suffix (apex + subdomains) |

Allow rules apply only when **every** shell segment matches (so
`git status && npm install` cannot ride a `git status` prefix). Deny/ask fire
if any segment / host matches. Deny still beats ask; ask still beats allow.
Dangerous shell, plan mode, and path confinement still run after an allow.

Command-prefix normalizer (`CommandPrefixNormalizer`, first 1–2 tokens):

- `git`, `kubectl` → `git status`, `kubectl get`
- `npm run` / `pnpm|yarn|bun run` → `npm run`
- `docker compose` → `docker compose`

## SuggestedPermissionUpdate (wave-2 UI)

Public type on the auth surface (do **not** bind SwiftUI in this wave):

```swift
public struct SuggestedPermissionUpdate: Sendable, Equatable {
    public var toolName: String
    public var ruleContent: String?
    public var behavior: AuthorizationRule.Kind  // allow | deny | ask
    public var approvalLabel: String             // "Always allow git status"
    public var asRule: AuthorizationRule
}

ToolAuthorization.suggestions(forShellCommand: "git status -sb")
// → [{ toolName: "run_shell", ruleContent: "git status", behavior: .allow }]
```

Wave-2 sheet: when the pipeline returns `.ask` for `run_shell`, call
`suggestions(forShellCommand:)`. “Always allow” appends `update.asRule` to
`AuthorizationConfig.rules` (or writes the same object into
`permissions.json` `rules`). Once/Never stay on RememberedGrants.

No grant-suggestion hook existed in `ToolAuthorization`; this is that hook.

## Tests

`Tests/AgentCoreTests/ParityPermissionRulesTests.swift` — prefix match/non-match,
glob host, suggestions for `git status -sb`.

---

## G3-T1 — precedence, path rules, recently-blocked (landed 2026-12-11)

Campaign `HANDOFF/claude-parity-2026-12-11/`, spec `specs/G3-rules.md`.
Evidence: `docs/orchestration/2026-12-11-g3t1-g5.md`.

### Precedence (the ACTUAL enforced order in `ToolAuthorization.evaluate`)

Documented from code, not proposals — this is the tested reality:

1. **PreTool hook denials** (`context.preToolHookDenials`, first match wins).
2. **Single scan of ALL rules** — any `deny` match returns deny immediately
   (deny beats ask even when ask is listed first); otherwise ask/allow flags.
3. **Schedule confirm-card family** (cron create/update/delete: ask; plan: deny).
4. **Dangerous-shell check** (`SafeBash.isDangerous` — plan: hard deny;
   approver/build: ask; else deny). **Remembered grants can NEVER bypass it.**
5. **Remembered grants** (`.never` → deny; `.allow` → still passes through
   plan-mode/confinement/SafeMode re-checks).
6. **Allow rules** — only when `allowRulesCover`: every shell segment must be
   covered (`git status && rm` cannot ride a prefix).
7. **Built-in read-only auto-approve** / SafeBash read-only shell / plan-mode
   task gate.
8. **Execution-mode policy** (plan/build/edit/yolo).
9. **Path confinement + SafeMode** — applied to EVERY allow return
   (`applyPlanAndSafeMode`), even in yolo with SafeMode off.

In short: **deny > ask > dangerous-shell > remembered grants > allow rules >
RO auto > mode policy**, with confinement/SafeMode as an always-on post-gate.
Full/yolo never skips deny rules, dangerous checks, or confinement. Parse
posture: malformed rule entries are skipped per-rule (fail-open on the junk
entry, valid siblings still evaluate) — never a panic, never a silent
whole-file rejection.

### File-tool path rules (G3-T1 delta — CC `Edit(/**)` parity)

`AuthorizationRule.matches(tool:arguments:)` now extracts `file_path` /
`path` / `project_path` and matches `ruleContent` as a path glob through
`PermissionRuleMatch.commandMatches` (same wildcard/`:*`/prefix semantics as
shell rules) when no `command` argument is present. The `evaluate` deny/ask/
allow scan and the non-shell `allowRulesCover` branch route through the
arguments surface, so CC-syntax rules from `.claude/settings.json` work:
`Edit(/**)`, `Edit(src/**)`, `Edit(ONBOARDING.md)`. Shell/network matching is
byte-identical (path branch requires `command == nil`). Conformance corpus:
`RulesRemindersG3G5Tests.testS4ConformanceCorpus` (15 rows from QA-log S4).

### Recently-blocked log (`Safety/BlockedActionLog.swift`)

CC's /permissions "Recently blocked" surface, AgentCore-only per the adopted
campaign default (no Settings UI this phase). Append-only JSONL at
`~/Library/Application Support/VibeCoder/blocked/recently-blocked.jsonl`
(`AppSupport.directory("blocked")`; `directoryOverride` test seam; never
throws; lock-guarded like HookDispatcher.appendLog). Entries:
`{timestamp, tool, subject, outcome, reason, project}` — outcome `denied`
(rule/mode/hook/dangerous/confinement) or `ask_denied` (user rejected the
prompt). Recorded at all five choke points: `ToolRegistry.checkPermission`
(deny + both gate-denial paths) and the AgentLoop MCP switch (deny +
gate-denial). `recentEntries(limit:)` for future UI.

### Shared matcher

Hook matchers and authorization rules share ONE primitive set:
`Safety/HookMatcher.swift` (G1) delegates pattern semantics to
`PermissionRuleMatch.commandMatches` — the same function authorization rules
use. No second grammar implementation exists (CC shares its matcher the same
way).

### Deferred

Auto-mode NL layer (G3 Tier 2): soft-allow/soft-deny/hard-deny sentence rules
+ Environment document — requires an eval harness for judge quality before
ship. Not implemented; see spec §6 for the CC truth table when it is.
