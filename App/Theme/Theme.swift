//
//  Theme.swift
//  AgentOS — NEW DAY
//
//  Single source of truth for visual tokens.
//  Palette + typography adopt the Unsloth Studio design language
//  (2026-12 restyle): green #17b88b primary accent, #181818 dark /
//  #fefefd light backgrounds, Inter + JetBrains Mono type.
//

import SwiftUI
import AppKit

enum Theme {

    // MARK: - Color tokens
    //
    // Dark hierarchy:
    //   canvas #161616  <  surface #222222  <  input/sidebar #2B2B2B (subtle)
    // Sidebar matches the composer input card (same `subtle` token).
    // Text is soft gray (#D2), not pure white — easier on the eyes.

    enum Palette {

        // ── Surfaces (Unsloth Studio palette, 2026-12 restyle) ─────
        // Dark: bg #181818 · card/sidebar #272727 · secondary #303030 · border #3a3a3a
        // Light: bg #fefefd · card/sidebar #ffffff · secondary #f2f2f2 · border #ececec

        /// Main chat / code pane background. Dark: #181818 · Light: #FEFEFD
        static let canvas = Color(dynamicLight: NSColor(red: 0xFE / 255.0, green: 0xFE / 255.0, blue: 0xFD / 255.0, alpha: 1),
                                  dynamicDark:  NSColor(white: 0x18 / 255.0, alpha: 1))

        /// Generic card / panel / elevated chrome. Dark: #272727 · Light: #FFFFFF
        static let surface = Color(dynamicLight: NSColor(white: 1.0, alpha: 1),
                                   dynamicDark:  NSColor(white: 0x27 / 255.0, alpha: 1))

        /// Input composer card + sidebar — same plane so chrome feels unified.
        /// Dark: #272727 · Light: #F2F2F2
        static let subtle = Color(dynamicLight: NSColor(white: 0xF2 / 255.0, alpha: 1),
                                  dynamicDark:  NSColor(white: 0x27 / 255.0, alpha: 1))

        /// Elevated secondary chrome. Dark: #303030 · Light: #F2F2F2
        static let muted = Color(dynamicLight: NSColor(white: 0xF2 / 255.0, alpha: 1),
                                 dynamicDark:  NSColor(white: 0x30 / 255.0, alpha: 1))

        /// Hover/pressed state tint.
        static let hover = Color(dynamicLight: NSColor(white: 0, alpha: 0.05),
                                 dynamicDark:  NSColor(white: 1, alpha: 0.06))

        /// Flat user message row tint (restyle kept the token for hover states).
        static let bubbleUser = Color(dynamicLight: NSColor(white: 0, alpha: 0.05),
                                      dynamicDark:  NSColor(white: 1, alpha: 0.05))

        // ── Foreground (text + icons) ──────────────────────────────
        // Dark: #FCFCFC body · #B0B0B0 muted. Light: #0F1114 body.

        /// Body / title text. Dark: #FCFCFC · Light: #0F1114
        static let primary = Color(dynamicLight: NSColor(white: 0x0F / 255.0, alpha: 1),
                                   dynamicDark:  NSColor(white: 0xFC / 255.0, alpha: 1))

        /// Secondary labels. Dark: #C6C6C6 · Light: #4B4B4B
        static let secondary = Color(dynamicLight: NSColor(white: 0x4B / 255.0, alpha: 1),
                                     dynamicDark:  NSColor(white: 0xC6 / 255.0, alpha: 1))

        /// Tertiary / timestamps. Dark: #9A9A9A · Light: #737373
        static let tertiary = Color(dynamicLight: NSColor(white: 0x73 / 255.0, alpha: 1),
                                    dynamicDark:  NSColor(white: 0x9A / 255.0, alpha: 1))

        /// Placeholder text. Dark: #B0B0B0 · Light: oklch(55%) ≈ #8B8B8B
        static let mutedFg = Color(dynamicLight: NSColor(white: 0x8B / 255.0, alpha: 1),
                                   dynamicDark:  NSColor(white: 0xB0 / 255.0, alpha: 1))

        // ── Divider / border ────────────────────────────────────────
        // Unsloth border tokens: dark #3a3a3a · light #ececec

        static let divider = Color(dynamicLight: NSColor(white: 0xEC / 255.0, alpha: 1),
                                   dynamicDark:  NSColor(white: 0x3A / 255.0, alpha: 1))

        // ── Accent (Unsloth green #17B88B) ─────────────────────────

        static let accent = Color(
            dynamicLight: NSColor(red: 0x17 / 255.0, green: 0xB8 / 255.0, blue: 0x8B / 255.0, alpha: 1),
            dynamicDark:  NSColor(red: 0x17 / 255.0, green: 0xB8 / 255.0, blue: 0x8B / 255.0, alpha: 1)
        )
        static let accentHover = Color(
            dynamicLight: NSColor(red: 0x13 / 255.0, green: 0xA3 / 255.0, blue: 0x7A / 255.0, alpha: 1),
            dynamicDark:  NSColor(red: 0x2F / 255.0, green: 0xCD / 255.0, blue: 0xA2 / 255.0, alpha: 1)
        )
        static let accentSubtle = Color(
            dynamicLight: NSColor(red: 0x17 / 255.0, green: 0xB8 / 255.0, blue: 0x8B / 255.0, alpha: 0.10),
            dynamicDark:  NSColor(red: 0x17 / 255.0, green: 0xB8 / 255.0, blue: 0x8B / 255.0, alpha: 0.14)
        )

        // ── Semantic chromatic tokens (Unsloth set) ────────────────

        static let success = Color(red: 0x11 / 255.0, green: 0xB6 / 255.0, blue: 0x86 / 255.0) // #11B686
        static let warning = Color(dynamicLight: NSColor(red: 0xEA / 255.0, green: 0xB3 / 255.0, blue: 0x08 / 255.0, alpha: 1),
                                   dynamicDark:  NSColor(red: 0xFB / 255.0, green: 0xBF / 255.0, blue: 0x24 / 255.0, alpha: 1))
        static let error   = Color(red: 0xEF / 255.0, green: 0x44 / 255.0, blue: 0x44 / 255.0) // #EF4444
        static let info    = Color(red: 0x60 / 255.0, green: 0xA5 / 255.0, blue: 0xFA / 255.0) // #60A5FA

        /// Permission-mode chips (Unsloth: full-access #EB6702, bypass #C99D00).
        static let fullAccess = Color(red: 0xEB / 255.0, green: 0x67 / 255.0, blue: 0x02 / 255.0)
        static let bypass     = Color(red: 0xC9 / 255.0, green: 0x9D / 255.0, blue: 0x00 / 255.0)

        // ── Diff ────────────────────────────────────────────────────
        // Keep the doc-mockup greens/reds; they sit well on the new neutrals.

        /// Added lines / "+" gutter.
        static let diffAdd = Color(red: 0.420, green: 0.796, blue: 0.553) // #6BCB8D
        /// Removed lines / "−" gutter.
        static let diffRemove = Color(red: 0.878, green: 0.478, blue: 0.478) // #E07A7A
        /// Soft row fill behind additions.
        static let diffAddBg = Color(red: 0.420, green: 0.796, blue: 0.553).opacity(0.14)
        /// Soft row fill behind deletions.
        static let diffRemoveBg = Color(red: 0.878, green: 0.478, blue: 0.478).opacity(0.14)
        /// Added line body text.
        static let diffAddText = Color(red: 0.722, green: 0.902, blue: 0.784) // #B8E6C8
        /// Removed line body text.
        static let diffRemoveText = Color(red: 0.910, green: 0.690, blue: 0.690) // #E8B0B0

        /// Capability chips (tool/reason/vision badges).
        static let violet  = Color(red: 0.65, green: 0.55, blue: 0.82)

        // ── Send button accent ─────────────────────────────────────

        /// Send rides the primary green (Unsloth composer).
        static let sendAccent: Color = accent

        // ── Reasoning + activity ────────────────────────────────────

        static let thinkingBorder      = accent.opacity(0.55)
        static let thinkingBorderLive  = accent.opacity(0.85)

        static let activityVerb   = accent
        static let activityStatus = secondary
        static let activityDivider = tertiary

        /// Subagent type label in transcript.
        static let subagentType = Color(
            dynamicLight: NSColor(red: 0.20, green: 0.48, blue: 0.85, alpha: 1),
            dynamicDark:  NSColor(red: 0.45, green: 0.68, blue: 0.95, alpha: 1)
        )
    }

    // MARK: - Spacing (UI_DESIGN.md §2.2 — 8-pt base)

    enum Spacing {
        static let xxs:  CGFloat = 2
        static let xs:   CGFloat = 4
        static let s:    CGFloat = 8
        static let m:    CGFloat = 12
        static let ml:   CGFloat = 16
        static let l:    CGFloat = 24
        static let xl:   CGFloat = 32
        static let xxl:  CGFloat = 48
        static let xxxl: CGFloat = 64
    }

    // MARK: - Chat column (BuildCode-aligned measure)
    //
    // Transcript + input card share one EXACT width driven by pane size:
    //   column = clamp(pane − 2×adaptiveGutter, min…max)
    // Inspired by Claude.ai: the chat + composer grow with the window instead
    // of sitting at a fixed 720pt island with huge empty side bands. Gutters
    // scale with pane width but are capped so ultra-wide screens still look
    // intentional; prose max stays readable (~1040pt).
    //
    // Call sites must use `.frame(width:)` (not only maxWidth) — ScrollView
    // content and composer ideal-size otherwise stay narrow and never grow.

    enum ChatLayout {
        /// Soft max for transcript + input card on wide panes (was 720 —
        /// felt stuck-in-the-middle on large windows).
        static let maxContentWidth: CGFloat = 1040
        /// Floor so the column stays usable in a very narrow split.
        static let minContentWidth: CGFloat = 320
        /// Minimum outer gutter on each side (narrow panes).
        static let sideGutter: CGFloat = 24
        /// Cap side gutters so wide windows reinvest space into the column
        /// (Claude-like) instead of endless empty margin.
        static let maxSideGutter: CGFloat = 96
        /// Body text in transcript + composer (parity).
        static let bodyFontSize: CGFloat = 15

        // ── Input card (BuildCode ChatTheme dimensions) ──────────────
        /// Composer card corner radius.
        static let inputCornerRadius: CGFloat = 18
        /// Horizontal inset of text / toolbar inside the input card.
        static let inputHorizontalInset: CGFloat = 14
        /// Vertical padding inside the input card.
        static let inputVerticalPad: CGFloat = 14
        /// Lift of the composer from the window bottom.
        static let inputBottomLift: CGFloat = 18
        /// Resting outer height of the card (padding + one-line field + toolbar).
        /// BuildCode: inputCardMinHeight (56) + 20 chrome = 76. Floor only —
        /// actual idle content is `idleCardContentMinHeight` (~106).
        static let inputCardMinHeight: CGFloat = 76
        /// Single-line text field floor (15pt body + chrome, not a 6-line panel).
        static let inputEditorMinHeight: CGFloat = 36
        /// Extra-line step when the draft grows. Capped by `inputEditorMaxHeight`.
        static let inputEditorLineHeight: CGFloat = 18
        /// Cap multi-line growth so the card stays BuildCode-thick, not a panel.
        static let inputEditorMaxHeight: CGFloat = 100
        /// Soft max lines before the field stops growing (≈ editor max height).
        static let inputEditorMaxLines: Int = 6
        /// VStack gap between editor and toolbar (queue/slash collapse to 0).
        static let inputStackSpacing: CGFloat = 10
        /// Idle toolbar row — send button is the tallest control (32).
        static let inputToolbarRowHeight: CGFloat = 32

        /// Vertical gap between consecutive transcript blocks (Chat + Code).
        /// Shared so both modes feel the same rhythm.
        static let messageGap: CGFloat = 12
        /// Air under a finished user turn (pill ± copy) before the next block.
        /// Applied on the user row itself — Chat and Code both use this.
        /// Generous enough that wrapped long prompts never feel flush
        /// against the following assistant prose.
        static let afterUserTurn: CGFloat = 20
        /// Small top inset on assistant prose so it never collides with the
        /// user pill above (Chat + Code).
        static let beforeAssistant: CGFloat = 8
        /// Hard gap between message body and its Copy chip (Chat).
        static let bodyToCopyGap: CGFloat = 16
        /// @available legacy aliases (older call sites).
        static let afterUserGap: CGFloat = afterUserTurn
        static let copyChipGap: CGFloat = bodyToCopyGap

        /// Adaptive side gutter: grows gently with the pane, then caps so
        /// resizing a large window fills the column instead of the margins.
        ///
        /// Invariants (see `ChatLayoutContentWidthTests`):
        /// - result ∈ [sideGutter, maxSideGutter] for pane ≥ 0
        /// - proportional knee: 0.06×pane hits min at pane=400, max at pane=1600
        static func sideGutter(forPaneWidth paneWidth: CGFloat) -> CGFloat {
            // ~6% of pane per side, within [sideGutter, maxSideGutter].
            let proportional = max(0, paneWidth) * 0.06
            return min(maxSideGutter, max(sideGutter, proportional))
        }

        /// Shared column width for transcript + input given the chat pane width
        /// (detail width minus artifact rail / code tree when present).
        /// Grows with the window (Claude-style); soft-capped for readability.
        ///
        /// Formula: `column = min(maxContentWidth, pane − 2×sideGutter(pane))`,
        /// floored at 0. Below `minContentWidth` we still return available
        /// (usable narrow split) rather than forcing a wider-than-pane frame.
        ///
        /// Worked examples (pane → column):
        /// - 280 → 232  (narrow: gutters 24+24, use all available)
        /// - 800 → 704  (mid: gutters 48+48, grows with pane)
        /// - 1200 → 1040 (hits soft max; visual sides ≈ 80pt each)
        /// - 2000 → 1040 (soft max; visual sides larger — intentional readability cap)
        ///
        /// Call sites must pass the same value to transcript + composer
        /// (`.chatFluidColumn` / `maxCardWidth`) with `sideGutter: 0` so
        /// centering provides the outer air — do not double-apply gutters.
        static func contentWidth(paneWidth: CGFloat) -> CGFloat {
            let pane = max(0, paneWidth)
            guard pane > 0 else { return 0 }
            // Cannot fit two minimum gutters — use the full pane (no negative width).
            if pane <= sideGutter * 2 { return pane }
            let gutter = sideGutter(forPaneWidth: pane)
            let available = pane - 2 * gutter
            // Prefer filling available width up to the soft max; never wider than pane.
            return min(maxContentWidth, max(0, available))
        }

        /// Newline-based line count. Empty draft is one line; a trailing newline counts.
        static func draftLineCount(_ text: String) -> Int {
            let parts = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            return max(1, parts.count)
        }

        /// Soft-wrapped line count at `width` (long tokens break; newlines still count).
        /// Empty draft or unusable width falls back to newline count.
        static func wrappedLineCount(
            _ text: String,
            width: CGFloat,
            fontSize: CGFloat = bodyFontSize
        ) -> Int {
            let newlines = draftLineCount(text)
            guard width > 8, !text.isEmpty else { return newlines }
            let font = NSFont.systemFont(ofSize: fontSize)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: style,
            ]
            let metrics = font.ascender - font.descender + font.leading
            let lineHeight = metrics > 1 ? metrics : max(1, font.pointSize * 1.2)
            let paragraphs = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            var total = 0
            for para in paragraphs {
                if para.isEmpty {
                    total += 1
                    continue
                }
                let bounds = (String(para) as NSString).boundingRect(
                    with: NSSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs
                )
                total += max(1, Int(ceil(bounds.height / lineHeight - 0.05)))
            }
            return max(newlines, total)
        }

        /// Line count clamped to `1...inputEditorMaxLines` (newlines only).
        static func clampedEditorLineCount(_ text: String) -> Int {
            min(inputEditorMaxLines, draftLineCount(text))
        }

        /// Visible editor lines: wrap at `width`, then clamp to the 6-line cap.
        static func editorLineCount(
            _ text: String,
            wrappingInWidth width: CGFloat,
            fontSize: CGFloat = bodyFontSize
        ) -> Int {
            min(inputEditorMaxLines, wrappedLineCount(text, width: width, fontSize: fontSize))
        }

        /// `lineLimit` range that grows with the draft instead of reserving max lines.
        static func inputEditorLineLimit(forLineCount lines: Int) -> ClosedRange<Int> {
            let n = min(max(1, lines), inputEditorMaxLines)
            return 1 ... n
        }

        /// Editor frame height for a clamped line count. Idle is one body line;
        /// `inputEditorMaxLines` always equals `inputEditorMaxHeight`.
        static func inputEditorHeight(forLineCount lines: Int) -> CGFloat {
            let n = min(max(1, lines), inputEditorMaxLines)
            if n >= inputEditorMaxLines {
                return inputEditorMaxHeight
            }
            let raw = inputEditorMinHeight + CGFloat(n - 1) * inputEditorLineHeight
            return min(inputEditorMaxHeight, max(inputEditorMinHeight, raw))
        }

        /// Resting inner height: vertical pad + 1-line editor + stack gap + toolbar.
        static var idleCardContentMinHeight: CGFloat {
            (inputVerticalPad * 2)
                + inputEditorHeight(forLineCount: 1)
                + inputStackSpacing
                + inputToolbarRowHeight
        }
    }

    // MARK: - Corner radii (UI_DESIGN.md §2.4)

    enum Radius {
        // Unsloth scale: sm 8 · md 12 · lg 16 · xl 20
        static let button: CGFloat = 8
        static let card: CGFloat = 12
        static let codeBlock: CGFloat = 12
        static let chip: CGFloat = 999    // pill
        static let sheet: CGFloat = 16
        static let bubble: CGFloat = 16
        static let modal: CGFloat = 16
        /// Composer / floating input card.
        static let inputCard: CGFloat = 16
    }

    // MARK: - Typography
    //
    // Unsloth Studio voice (2026-12 restyle):
    //   • Inter — all UI + chat prose + markdown headings
    //   • JetBrains Mono — code, diffs, paths, tool data only
    // Hierarchy is size + weight, not a second typeface family.
    // Falls back to SF Pro / SF Mono when fonts fail to register.

    enum Typography {
        // ── Scale (pt) ──────────────────────────────────────────────
        static let sizeCaption: CGFloat = 12
        static let sizeUI: CGFloat = 13
        static let sizeBody: CGFloat = ChatLayout.bodyFontSize // 15
        static let sizeTitle: CGFloat = 20
        static let sizeDisplay: CGFloat = 32
        static let sizeMono: CGFloat = 13
        static let sizeMonoSmall: CGFloat = 12

        // ── Inter / JetBrains Mono (Unsloth restyle) ────────────────
        // Variable fonts registered at launch (`Font.registerAppFonts`).
        // Every factory falls back to SF Pro / SF Mono when registration
        // failed (e.g. font files stripped from a debug build).

        /// True when the bundled Inter variable font registered OK.
        static var interAvailable: Bool { Font.interAvailable }
        /// True when the bundled JetBrains Mono variable font registered OK.
        static var jbmAvailable: Bool { Font.jbmAvailable }

        private static func inter(_ size: CGFloat, _ weight: Font.Weight) -> Font {
            guard interAvailable else {
                return .system(size: size, weight: weight, design: .default)
            }
            return .custom("Inter Variable", size: size)
                .weight(weight)
        }

        private static func jbm(_ size: CGFloat, _ weight: Font.Weight) -> Font {
            guard jbmAvailable else {
                return .system(size: size, weight: weight, design: .monospaced)
            }
            return .custom("JetBrains Mono", size: size)
                .weight(weight)
        }

        static let display      = inter(sizeDisplay, .semibold)
        static let title        = inter(sizeTitle, .semibold)
        static let body         = inter(sizeBody, .regular)
        static let bodyEmphasis = inter(sizeBody, .semibold)
        static let bodyMedium   = inter(sizeBody, .medium)
        /// Sidebar rows, chips, dense chrome.
        static let ui           = inter(sizeUI, .regular)
        static let uiMedium     = inter(sizeUI, .medium)
        static let uiSemibold   = inter(sizeUI, .semibold)
        static let caption      = inter(sizeCaption, .regular)
        static let captionEmph  = inter(sizeCaption, .medium)
        static let captionSemi  = inter(sizeCaption, .semibold)

        // ── JetBrains Mono (code-like only) ─────────────────────────
        static let monoBody     = jbm(sizeMono, .regular)
        static let monoSmall    = jbm(sizeMonoSmall, .regular)
        static let monoMedium   = jbm(sizeMonoSmall, .medium)

        /// Marketing/welcome screen extra-large title.
        static let heroDisplay  = inter(48, .semibold)

        /// Markdown heading sizes — modest steps, same family as body.
        static func markdownHeading(level: Int, base: CGFloat = sizeBody) -> Font {
            let size: CGFloat
            let weight: Font.Weight
            switch level {
            case 1: size = base + 4; weight = .semibold
            case 2: size = base + 2; weight = .semibold
            case 3: size = base + 1; weight = .semibold
            case 4: size = base;     weight = .semibold
            case 5: size = base;     weight = .medium
            default: size = base;    weight = .medium
            }
            return inter(size, weight)
        }

        static func body(size: CGFloat, weight: Font.Weight = .regular) -> Font {
            inter(size, weight)
        }

        static func mono(size: CGFloat, weight: Font.Weight = .regular) -> Font {
            jbm(size, weight)
        }
    }

    // MARK: - Glass surfaces (Unsloth restyle)
    //
    // Unsloth's signature look: translucent panes with a soft blur, an
    // inset top-rim highlight, a hairline border, and layered shadows.
    // Tokens below mirror the extracted `--glass-*` / shadow CSS.

    enum Glass {
        /// Shadow per elevation level (Unsloth extracted values).
        enum Level {
            /// Inline cards inside content (tool calls, artifacts).
            case card
            /// Docked chrome (composer, sidebar header rows).
            case pane
            /// Floating chrome (popovers, palettes, dropdowns).
            case popup
        }

        /// Fill opacity over the canvas. Dark panes sit closer to `surface`
        /// (#272727); light panes are near-white.
        static let fillOpacity: CGFloat = 0.86
        /// Inset top-rim highlight strength (white, top 1px).
        static let rimHighlight: CGFloat = 0.10
        /// Hairline border opacity over `Palette.divider`.
        static let borderOpacity: CGFloat = 0.6
    }

    // MARK: - Motion (UI_DESIGN.md §2.5)

    enum Motion {
        /// Instant when the user asked for reduced motion; otherwise `base`.
        private static func motion(_ base: Animation) -> Animation {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? .linear(duration: 0)
                : base
        }

        /// 150 ms easeOut — hover, focus, button press.
        static var quick: Animation { motion(.easeOut(duration: 0.15)) }
        /// 250 ms easeOut — sheets, sidebar selection, tab switch.
        static var standard: Animation { motion(.easeOut(duration: 0.25)) }
        /// 300 ms easeInOut — disclosure, patch hunk reveal.
        static var gentle: Animation { motion(.easeInOut(duration: 0.30)) }
        /// Spring — chip pulse, build pass.
        static var pulse: Animation {
            motion(.spring(response: 0.4, dampingFraction: 0.65, blendDuration: 0))
        }
        /// Per-token stream — 80 ms easeOut.
        static var stream: Animation { motion(.easeOut(duration: 0.08)) }
    }
}

// MARK: - Glass surface modifiers (Unsloth restyle)

extension View {
    /// Unsloth-style glass surface: translucent fill, inset top-rim
    /// highlight, hairline border, soft layered shadow per level.
    @ViewBuilder
    func glassPane(level: Theme.Glass.Level = .card) -> some View {
        modifier(GlassPaneModifier(level: level))
    }

    /// Convenience alias — cards inside chat content.
    func glassCard() -> some View {
        glassPane(level: .card)
    }
}

/// Glass surface implementation. Fill + rim + border + shadow are layered
/// in one background so content stays fully interactive.
struct GlassPaneModifier: ViewModifier {
    let level: Theme.Glass.Level

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    // Base fill — surface tint over a translucent canvas.
                    Theme.Palette.surface
                        .opacity(Theme.Glass.fillOpacity)
                    // Inset top-rim highlight (1px, white gradient).
                    LinearGradient(
                        colors: [
                            Color.white.opacity(Theme.Glass.rimHighlight),
                            .clear,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            )
            .overlay(
                // Hairline border.
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(
                        Theme.Palette.divider.opacity(Theme.Glass.borderOpacity),
                        lineWidth: 1
                    )
            )
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
    }

    private var radius: CGFloat {
        switch level {
        case .card: Theme.Radius.card
        case .pane, .popup: Theme.Radius.card
        }
    }

    private var shadowColor: Color {
        Color.black.opacity(shadowOpacity)
    }

    private var shadowOpacity: Double {
        switch level {
        case .card: 0.10
        case .pane: 0.16
        case .popup: 0.25
        }
    }

    private var shadowRadius: CGFloat {
        switch level {
        case .card: 4
        case .pane: 8
        case .popup: 16
        }
    }

    private var shadowY: CGFloat {
        switch level {
        case .card: 2
        case .pane: 3
        case .popup: 8
        }
    }
}

// MARK: - Fluid chat column helper

extension View {
    /// Pin this view to the shared chat column width and center it in the pane.
    /// Uses a hard `width` so ScrollView / composer content actually grow/shrink
    /// with window resize (maxWidth alone only caps and often stays at ideal size).
    func chatFluidColumn(width: CGFloat, alignment: Alignment = .leading) -> some View {
        self
            .frame(width: width, alignment: alignment)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - Color helpers

extension Color {

    /// Compatibility shim for iteration-1 hex literals.
    init(light: Int, dark: Int) {
        let nsColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark, .vibrantLight]) == .darkAqua
                       || appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark, .vibrantLight]) == .vibrantDark
            let hex = isDark ? dark : light
            return NSColor(
                red:   CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >>  8) & 0xFF) / 255.0,
                blue:  CGFloat( hex        & 0xFF) / 255.0,
                alpha: 1.0
            )
        }
        self.init(nsColor: nsColor)
    }

    /// Initialize a dynamic Color from two NSColors (one for light, one
    /// for dark appearance). This is what DEV PLAN uses for its three-
    /// tone surfaces.
    init(dynamicLight light: NSColor, dynamicDark dark: NSColor) {
        let ns = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
            return isDark ? dark : light
        }
        self.init(nsColor: ns)
    }
}

// MARK: - Bundled app fonts (Inter + JetBrains Mono — Unsloth restyle)

import CoreText
import Foundation

extension Font {

    /// True when the bundled Inter variable font registered successfully.
    nonisolated(unsafe) static var interAvailable: Bool = false
    /// True when the bundled JetBrains Mono variable font registered successfully.
    nonisolated(unsafe) static var jbmAvailable: Bool = false

    /// Call once from `VibeCoderApp.init()` before any views render.
    /// Registers the bundled variable TTFs (App/Resources/Fonts/) with
    /// CoreText so `.custom("Inter Variable" / "JetBrains Mono", ...)`
    /// resolves. Registration is per-process and idempotent.
    static func registerAppFonts() {
        interAvailable = registerFontBundleResource("InterVariable.ttf")
        jbmAvailable = registerFontBundleResource("JetBrainsMonoVariable.ttf")
    }

    private static func registerFontBundleResource(_ resourceName: String) -> Bool {
        // Files are copied into the app bundle's Resources root, so the
        // name already carries the .ttf extension; look it up extension-less.
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: nil)
            ?? Bundle.main.url(forResource: (resourceName as NSString).deletingPathExtension,
                               withExtension: "ttf")
        else { return false }
        return CTFontManagerRegisterFontsForURLs([url] as CFArray, .process, nil)
    }
}

