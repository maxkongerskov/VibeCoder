//
//  ShellApprovalInThread.swift
//
//  Composer-row Allow / Deny / Always + faded transcript receipt.
//  Same ShellApprovalCoordinatorService as the old sheet — no second path.
//  Command detail scrolls; it is never truncated.
//

import SwiftUI
import AgentCore

// MARK: - Coordinator → composer

struct ShellApprovalComposerBinder<Content: View>: View {
    @ObservedObject var coordinator: ShellApprovalCoordinatorService
    let content: (ShellApprovalPending?, Int, @escaping (ShellApprovalSheetDecision) -> Void) -> Content

    init(
        coordinator: ShellApprovalCoordinatorService,
        @ViewBuilder content: @escaping (
            ShellApprovalPending?,
            Int,
            @escaping (ShellApprovalSheetDecision) -> Void
        ) -> Content
    ) {
        self.coordinator = coordinator
        self.content = content
    }

    var body: some View {
        content(coordinator.pending, coordinator.queuedCount) { choice in
            coordinator.resolveSheet(choice)
        }
    }
}

// MARK: - Composer strip (takes over the prompt)

struct ShellApprovalComposerPanel: View {
    let request: ShellApprovalRequest
    var originTag: String? = nil
    var queuedCount: Int = 0

    private var isDangerous: Bool { ShellApprovalCopy.isDangerous(request) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(ShellApprovalCopy.pendingEyebrow)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.tertiary)
                    .textCase(.uppercase)
                    .tracking(0.8)
                if let pos = ShellApprovalCopy.positionLabel(index: 0, count: queuedCount + 1) {
                    Text(pos)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.Palette.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.Palette.hover, in: Capsule())
                }
                Text(ShellApprovalCopy.wantsToHeader(toolName: request.toolName))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.Palette.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if !ShellApprovalCopy.isConfirmCardFamily(toolName: request.toolName) {
                    Text(request.toolName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.Palette.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let origin = originTag?.trimmingCharacters(in: .whitespacesAndNewlines),
               !origin.isEmpty {
                Text("Request from subagent: \(origin)")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.Palette.secondary)
            }

            ScrollView {
                Text(request.detail)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Theme.Palette.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .accessibilityLabel(ShellApprovalCopy.detailAccessibilityLabel(toolName: request.toolName))
            .accessibilityIdentifier("composer-approval-detail")

            if !ShellApprovalCopy.isConfirmCardFamily(toolName: request.toolName) {
                HStack(spacing: 8) {
                    Text("Applies to:")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.tertiary)
                    Text(ShellApprovalCopy.appliesTo(request))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.Palette.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.Palette.subtle)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().strokeBorder(Theme.Palette.divider, lineWidth: 0.5)
                        )
                    Spacer(minLength: 0)
                }
            }

            if isDangerous {
                Text(ShellApprovalCopy.dangerousNote)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.tertiary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ShellApprovalCopy.wantsToHeader(toolName: request.toolName))
        .accessibilityIdentifier("composer-approval-panel")
    }
}

// MARK: - Decision row (replaces Send)

struct ShellApprovalDecisionRow: View {
    let request: ShellApprovalRequest
    let onDecide: (ShellApprovalSheetDecision) -> Void
    var isRunning: Bool = false
    var onStop: () -> Void = {}

    @State private var focusedIndex: Int = 0
    @FocusState private var keysActive: Bool

    private var isDangerous: Bool { ShellApprovalCopy.isDangerous(request) }
    private var confirmOnly: Bool {
        isDangerous || ShellApprovalCopy.isConfirmCardFamily(toolName: request.toolName)
    }

    private var actions: [ShellApprovalSheetDecision] {
        if confirmOnly { return [.deny, .once] }
        return [.never, .session, .deny, .always, .once]
    }

    var body: some View {
        HStack(spacing: 8) {
            if isRunning {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color.red.opacity(0.9)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .help(EmptyChatCopy.stopHelp)
                .accessibilityLabel(EmptyChatCopy.stopLabel)
            }

            Spacer(minLength: 8)

            if !confirmOnly {
                quietButton(.never, title: ShellApprovalCopy.never)
                quietButton(.session, title: ShellApprovalCopy.session)
            }

            outlinedButton(
                .deny,
                title: ShellApprovalCopy.deny,
                identifier: "composer-approval-deny",
                destructive: true
            )
            if !confirmOnly {
                outlinedButton(
                    .always,
                    title: ShellApprovalCopy.always,
                    identifier: "composer-approval-always",
                    destructive: false
                )
            }
            allowButton
        }
        .focusable()
        .focusEffectDisabled()
        .focused($keysActive)
        .onAppear {
            focusedIndex = max(0, actions.count - 1)
            keysActive = true
        }
        .onKeyPress(keys: [.tab], phases: .down) { press in
            moveFocus(press.modifiers.contains(.shift) ? -1 : 1)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            moveFocus(-1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            moveFocus(1)
            return .handled
        }
        .onKeyPress(.return) {
            confirmFocused()
            return .handled
        }
        .onKeyPress(.escape) {
            onDecide(.deny)
            return .handled
        }
    }

    private var allowButton: some View {
        let focused = isFocused(.once)
        return Button {
            onDecide(.once)
        } label: {
            Text(ShellApprovalCopy.allow)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Theme.Palette.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Allow only this call")
        .accessibilityLabel(ShellApprovalCopy.allow)
        .accessibilityIdentifier("composer-approval-allow")
        .overlay(
            Capsule().strokeBorder(focused ? Theme.Palette.primary.opacity(0.35) : Color.clear, lineWidth: 1.5)
        )
    }

    private func outlinedButton(
        _ choice: ShellApprovalSheetDecision,
        title: String,
        identifier: String,
        destructive: Bool
    ) -> some View {
        let focused = isFocused(choice)
        return Button {
            onDecide(choice)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(destructive ? Theme.Palette.error : Theme.Palette.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .overlay(
                    Capsule().strokeBorder(
                        destructive ? Theme.Palette.error.opacity(0.45) : Theme.Palette.divider,
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
        .help(helpText(choice))
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .overlay(
            Capsule().strokeBorder(focused ? Theme.Palette.accent : Color.clear, lineWidth: 1.5)
        )
    }

    private func quietButton(_ choice: ShellApprovalSheetDecision, title: String) -> some View {
        let focused = isFocused(choice)
        return Button {
            onDecide(choice)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.Palette.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .help(helpText(choice))
        .accessibilityLabel(title)
        .accessibilityIdentifier(choice == .session ? "composer-approval-session" : "composer-approval-never")
        .overlay(
            Capsule().strokeBorder(focused ? Theme.Palette.accent : Color.clear, lineWidth: 1.5)
        )
    }

    private func isFocused(_ choice: ShellApprovalSheetDecision) -> Bool {
        guard actions.indices.contains(focusedIndex) else { return false }
        return actions[focusedIndex] == choice
    }

    private func moveFocus(_ delta: Int) {
        let count = actions.count
        guard count > 0 else { return }
        let next = (focusedIndex + delta) % count
        focusedIndex = next < 0 ? next + count : next
        keysActive = true
    }

    private func confirmFocused() {
        guard actions.indices.contains(focusedIndex) else { return }
        onDecide(actions[focusedIndex])
    }

    private func helpText(_ choice: ShellApprovalSheetDecision) -> String {
        switch choice {
        case .once: return "Allow only this call"
        case .session:
            return isDangerous
                ? "Dangerous shell cannot use session allow"
                : "Remember only until you quit the app"
        case .always:
            return isDangerous
                ? "Dangerous shell cannot use Always allow"
                : "Allow and remember for this project"
        case .never:
            return isDangerous
                ? "Dangerous shell never writes Never grants"
                : "Deny and remember never for this project"
        case .deny: return "Deny this call"
        }
    }
}

// MARK: - Faded transcript receipt

struct ShellApprovalReceiptCard: View {
    let receipt: ShellApprovalReceipt

    var body: some View {
        let settled = receipt.isSettled
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(ShellApprovalCopy.wantsToHeader(toolName: receipt.request.toolName))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.Palette.primary)
                Spacer(minLength: 0)
                if !ShellApprovalCopy.isConfirmCardFamily(toolName: receipt.request.toolName) {
                    Text(receipt.request.toolName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.Palette.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            ScrollView {
                Text(receipt.request.detail)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Theme.Palette.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.Palette.subtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 6) {
                Image(systemName: statusIcon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(statusColor)
                Text(statusLabel)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Palette.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    settled ? Theme.Palette.divider : Theme.Palette.accent.opacity(0.4),
                    lineWidth: 1
                )
        )
        .opacity(settled ? 0.7 : 1)
        .animation(.easeOut(duration: 0.22), value: settled)
        .accessibilityIdentifier("approval-receipt")
        .accessibilityLabel(
            "\(ShellApprovalCopy.wantsToHeader(toolName: receipt.request.toolName)). \(statusLabel)"
        )
    }

    private var statusLabel: String {
        if let decision = receipt.decision {
            return ShellApprovalCopy.settledStatus(
                decision, toolName: receipt.request.toolName)
        }
        return ShellApprovalCopy.waitingStatus
    }

    private var statusIcon: String {
        switch receipt.decision {
        case .once, .always: return "checkmark"
        case .deny, .never: return "xmark"
        case nil: return "hand.raised.fill"
        }
    }

    private var statusColor: Color {
        switch receipt.decision {
        case .once, .always: return Theme.Palette.success
        case .deny, .never: return Theme.Palette.secondary
        case nil: return Theme.Palette.accent
        }
    }
}
