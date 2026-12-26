# Evidence — Unsloth Studio restyle (2026-12-26)

Full visual overhaul adopting the Unsloth Studio design language, extracted
from the live local install (`localhost:8888` CSS bundle — real tokens, not
approximations).

## What changed

### Phase 1 — Fonts (Inter + JetBrains Mono, both OFL)
- `App/Resources/Fonts/` — NEW: InterVariable (+Italic), JetBrainsMono
  variable (+Italic), both licenses. Registered in the xcodeproj Resources
  build phase (~2.4 MB).
- `App/Theme/Theme.swift` — replaced the dormant Geist block with
  `Font.registerAppFonts()` (CoreText `CTFontManagerRegisterFontsForURLs`),
  called from `VibeCoderApp.init()`.
- `Theme.Typography` factories → `.custom("Inter Variable"/"JetBrains Mono")`
  with automatic SF Pro/SF Mono fallback when registration fails. All 96
  view files inherit.

### Phase 2 — Palette + radii (`Theme.swift`)
- `Palette` rewritten to extracted Unsloth tokens: dark `#181818` bg /
  `#272727` cards / `#3a3a3a` borders; light `#fefefd` / white / `#ececec`;
  fg `#fcfcfc` / `#0f1114`. Accent `#17b88b` (green) replaces the old
  orange, `sendAccent` rides it. Status set: success `#11b686`, danger
  `#ef4444`, warning `#fbbf24`, info `#60a5fa`. New permission tokens
  `fullAccess` `#eb6702`, `bypass` `#c99d00`.
- `Radius`: button 6→8, card 8→12, codeBlock 6→12, sheet/modal 12→16,
  bubble 12→16, inputCard 18→16 (Unsloth scale sm 8 / md 12 / lg 16).
- Hardcoded-color audit: only ToolsSettingsView (per-tool category hues)
  and ArtifactDiffView (syntax highlighting) — both intentional systems,
  left as-is. TerminalBuffer ANSI colors untouched.

### Phase 3 — Glass surface system
- `Theme.Glass` tokens + `View.glassPane(level:)` / `glassCard()`:
  surface-tinted translucent fill (86%), inset top-rim white highlight,
  hairline border (60% divider), shadow per level (card/pane/popup from
  extracted CSS shadows).

### Phase 4 — Chat stream (flat Unsloth thread)
- `MessageBubbleViewV2.userBubble` — bubble fill removed; flat
  right-aligned Inter-medium text block, hover-tint only, Copy chip on
  hover. Dead code removed: `UserSpeechPill` + `WrappingBubbleLayout`
  (~2.8 KB).
- `InputBarViewV2` — composer card is now `glassPane(level: .pane)` with
  a green-tint focus ring.
- `ToolCallView` — card corners 7→8 radius (sm scale).
- `PlanCardView` — glass card. `ArtifactCardView` was already flat.
- Reasoning rail + shimmer inherit green automatically via
  `thinkingBorder`/`accent` tokens.

### Phase 5 — Settings + sidebar
- `settingsCard` (single shared surface for all 14 settings panes) →
  `glassCard()`.
- Sidebar structure (hover fills, 8px rows) already token-driven —
  inherits the new palette.

## Verification

| Check | Result |
|---|---|
| `xcodebuild build` (Debug + Release) | **BUILD SUCCEEDED** |
| `xcodebuild test` full App suite | **527 tests, 0 failures** — no restyle casualties (structure tests assert semantics, not colors) |
| Fonts in bundle | `Contents/Resources/InterVariable.ttf`, `JetBrainsMonoVariable.ttf` confirmed |
| Flat thread E2E | Real multi-turn conversation renders: flat user rows, "Thought for Ns" blocks, Copy chips — verified via accessibility tree on the installed Release build |
| Live usage | The user chat-tested the restyled build mid-verification (streaming, web search, context meter all rendering) |

Screenshots: `docs/evidence/unsloth-restyle/vibecoder-dark-*.png` (dark
mode; system was in Dark during capture).

## Notes + follow-ups

- Light/dark both ride the existing dynamic-`NSColor` infrastructure —
  one palette definition covers both (user decisions honored).
- Unsloth's 28-color palette picker is now cheap to add later
  (`AppearanceSettingsView` already has the picker pattern).
- `fullAccess`/`bypass` tokens added but no UI chip renders them yet
  (only status-line text today) — available for the permission-chip
  restyle.
