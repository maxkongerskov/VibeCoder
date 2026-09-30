//
//  PatchReviewInThread.swift
//
//  Composer-row Accept / Reject / Apply + faded transcript receipt.
//  Same PatchReviewCoordinator as the old covering sheet — no second path.
//  Diff detail scrolls; it is never truncated.
//

import SwiftUI
import AgentCore

// MARK: - Coordinator → composer

struct PatchReviewComposerBinder<Content: View>: View {
    @ObservedObject var coordinator: PatchReviewCoordinator
    var projectRoot: URL?
    let content: (
        PatchReviewBatch?,
        Int,
        @escaping ([String: FilePatchDecision]) -> Void,
        @escaping () -> Void,
        @escaping ([String: FilePatchDecision]) -> Void
    ) -> Content

    var body: some View {
        content(
            coordinator.pendingBatch,
            coordinator.queuedCount,
            { decisions in resolve(decisions, alwaysAllowFolder: false) },
            { coordinator.resolve(.rejectAll) },
            { decisions in resolve(decisions, alwaysAllowFolder: true) }
        )
    }

    private func resolve(
        _ fileDecisions: [String: FilePatchDecision],
        alwaysAllowFolder: Bool
    ) {
        guard let batch = coordinator.pendingBatch else { return }
        let pathToPreviewID: [String: UUID] = Dictionary(
            uniqueKeysWithValues: batch.previews.map { ($0.path, $0.id) }
        )
        if alwaysAllowFolder {
            let acceptedPaths = fileDecisions
                .filter { $0.value == .accepted }
                .map { URL(fileURLWithPath: $0.key) }
            if let dir = PathConfinement.commonDirectory(for: acceptedPaths) {
                let grantProjectKey = SafeModeConfig.normalizePath(
                    (projectRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path
                )
                Task {
                    await RememberedGrants.shared.alwaysAllowDirectory(
                        dir,
                        projectKey: grantProjectKey
                    )
                }
            }
        }
        let decision = PatchReviewApplyMapping.toPatchDecision(
            decisions: fileDecisions,
            pathToPreviewID: pathToPreviewID,
            previewCount: batch.previews.count
        )
        coordinator.resolve(decision, alwaysAllowFolder: alwaysAllowFolder)
    }
}

// MARK: - Composer strip (takes over the prompt)

struct PatchReviewComposerPanel: View {
    let batch: PatchReviewBatch
    var queuedCount: Int = 0
    @Binding var decisions: [String: FilePatchDecision]

    @State private var patches: [FilePatch] = []
    @State private var expandedPaths: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(PatchReviewCopy.pendingEyebrow)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.tertiary)
                    .textCase(.uppercase)
                    .tracking(0.8)
                if let pos = PatchReviewCopy.positionLabel(index: 0, count: queuedCount + 1) {
                    Text(pos)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.Palette.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.Palette.hover, in: Capsule())
                }
                Text(PatchReviewCopy.wantsToHeader)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.Palette.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Text(PatchReviewCopy.fileCountLabel(patches.count))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.Palette.tertiary)
            }

            Text(PatchReviewCopy.hunksReadOnly)
                .font(.system(size: 11))
                .foregroundStyle(Theme.Palette.tertiary)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(patches, id: \.path) { patch in
                        fileBlock(patch)
                    }
                }
            }
            .frame(maxHeight: 280)
            .accessibilityLabel("Patch details")
            .accessibilityIdentifier("composer-patch-detail")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(PatchReviewCopy.wantsToHeader)
        .accessibilityIdentifier("composer-patch-panel")
        .onAppear(perform: rebuildPatches)
        .onChange(of: batch.id) { _, _ in rebuildPatches() }
    }

    private func rebuildPatches() {
        patches = batch.previews.map(FilePatch.from(preview:))
        for path in patches.map(\.path) where decisions[path] == nil {
            decisions[path] = .pending
        }
        expandedPaths = Set(patches.map(\.path))
    }

    @ViewBuilder
    private func fileBlock(_ patch: FilePatch) -> some View {
        let isExpanded = expandedPaths.contains(patch.path)
        let decision = decisions[patch.path] ?? .pending
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if isExpanded {
                        expandedPaths.remove(patch.path)
                    } else {
                        expandedPaths.insert(patch.path)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Theme.Palette.tertiary)
                            .frame(width: 12)
                        Text(patch.path)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.Palette.primary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        Text(PatchReviewCopy.hunkCountLabel(patch.hunks.count))
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.Palette.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                fileToggle("Reject", selected: decision == .rejected) {
                    decisions[patch.path] = decision == .rejected ? .pending : .rejected
                }
                fileToggle("Accept", selected: decision == .accepted, accent: true) {
                    decisions[patch.path] = decision == .accepted ? .pending : .accepted
                }
            }
            .padding(.bottom, isExpanded ? 6 : 0)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(patch.hunks) { hunk in
                        hunkBlock(hunk)
                    }
                }
            }
        }
        .padding(8)
        .background(Theme.Palette.subtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(fileBorder(decision))
                .frame(width: 3)
        }
    }

    private func fileToggle(_ title: String, selected: Bool, accent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    selected
                        ? (accent ? Theme.Palette.accent : Theme.Palette.error)
                        : Theme.Palette.secondary
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .overlay(
                    Capsule().strokeBorder(
                        selected
                            ? (accent ? Theme.Palette.accent.opacity(0.5) : Theme.Palette.error.opacity(0.45))
                            : Theme.Palette.divider,
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func hunkBlock(_ hunk: PatchHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(hunk.header)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.Palette.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Palette.accentSubtle)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(hunk.lines) { line in
                    diffLineRow(line)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func diffLineRow(_ line: DiffLine) -> some View {
        let (bg, fg, prefix): (Color, Color, String) = {
            switch line.kind {
            case .added:
                return (Theme.Palette.success.opacity(0.10), Theme.Palette.success, "+")
            case .removed:
                return (Theme.Palette.error.opacity(0.10), Theme.Palette.error, "-")
            case .context:
                return (.clear, Theme.Palette.secondary, " ")
            }
        }()
        return HStack(alignment: .top, spacing: 0) {
            Text(prefix)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(fg)
                .frame(width: 16)
            Text(line.text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(line.kind == .context ? Theme.Palette.primary : fg)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
        .background(bg)
    }

    private func fileBorder(_ decision: FilePatchDecision) -> Color {
        switch decision {
        case .accepted: return Theme.Palette.success.opacity(0.40)
        case .rejected: return Theme.Palette.error.opacity(0.35)
        case .pending: return Theme.Palette.divider
        }
    }
}

// MARK: - Decision row (replaces Send)

struct PatchReviewDecisionRow: View {
    let decisions: [String: FilePatchDecision]
    let onApply: ([String: FilePatchDecision]) -> Void
    let onRejectAll: () -> Void
    var onAlwaysAllowFolder: (([String: FilePatchDecision]) -> Void)? = nil
    var onAcceptAll: () -> Void = {}
    var onKeyboardApply: () -> Void = {}
    var isRunning: Bool = false
    var onStop: () -> Void = {}

    @FocusState private var keysActive: Bool

    private var acceptedCount: Int {
        decisions.values.filter { $0 == .accepted }.count
    }

    private var canApply: Bool { acceptedCount > 0 }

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

            quietButton(title: PatchReviewCopy.acceptAll, identifier: "composer-patch-accept-all") {
                onAcceptAll()
            }
            if onAlwaysAllowFolder != nil {
                quietButton(
                    title: PatchReviewCopy.alwaysFolder,
                    identifier: "composer-patch-always-folder",
                    disabled: !canApply
                ) {
                    onAlwaysAllowFolder?(decisions)
                }
            }
            outlinedButton(
                title: PatchReviewCopy.rejectAll,
                identifier: "composer-patch-reject",
                destructive: true
            ) {
                onRejectAll()
            }
            applyButton
        }
        .focusable()
        .focusEffectDisabled()
        .focused($keysActive)
        .onAppear { keysActive = true }
        .onKeyPress(.escape) {
            onRejectAll()
            return .handled
        }
        .onKeyPress(.return) {
            onKeyboardApply()
            return .handled
        }
        .accessibilityIdentifier("composer-patch-decision-row")
    }

    private var applyButton: some View {
        Button {
            onApply(decisions)
        } label: {
            Text(PatchReviewCopy.apply)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Theme.Palette.accent.opacity(canApply ? 1 : 0.35),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .disabled(!canApply)
        .help("Apply accepted files")
        .accessibilityLabel(PatchReviewCopy.apply)
        .accessibilityIdentifier("composer-patch-apply")
    }

    private func outlinedButton(
        title: String,
        identifier: String,
        destructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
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
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func quietButton(
        title: String,
        identifier: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.Palette.secondary)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Faded transcript receipt

struct PatchReviewReceiptCard: View {
    let receipt: PatchReviewReceipt

    var body: some View {
        let settled = receipt.isSettled
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(PatchReviewCopy.wantsToHeader)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.Palette.primary)
                Spacer(minLength: 0)
                Text(PatchReviewCopy.fileCountLabel(receipt.paths.count))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.Palette.tertiary)
            }

            ScrollView {
                Text(receipt.paths.joined(separator: "\n"))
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
        .accessibilityIdentifier("patch-receipt")
        .accessibilityLabel("\(PatchReviewCopy.wantsToHeader). \(statusLabel)")
    }

    private var statusLabel: String {
        guard let decision = receipt.decision else {
            return PatchReviewCopy.waitingActivity
        }
        return PatchReviewCopy.settledStatus(decision, alwaysAllowFolder: receipt.alwaysAllowFolder)
    }

    private var statusIcon: String {
        if receipt.alwaysAllowFolder { return "folder.badge.checkmark" }
        switch receipt.decision {
        case .acceptAll: return "checkmark.circle.fill"
        case .partial: return "checkmark.circle.fill"
        case .rejectAll: return "xmark.circle.fill"
        case .none: return "clock"
        }
    }

    private var statusColor: Color {
        if receipt.alwaysAllowFolder { return Theme.Palette.accent }
        switch receipt.decision {
        case .acceptAll: return Theme.Palette.success
        case .partial: return Theme.Palette.success
        case .rejectAll: return Theme.Palette.error
        case .none: return Theme.Palette.secondary
        }
    }
}

struct PatchReviewReceiptList: View {
    @ObservedObject var coordinator: PatchReviewCoordinator

    var body: some View {
        ForEach(coordinator.receipts) { receipt in
            PatchReviewReceiptCard(receipt: receipt)
                .id(receipt.id)
                .padding(.top, 8)
        }
    }
}
