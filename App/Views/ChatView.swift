//
//  ChatView.swift
//
//  Real (un-mocked) chat pane. Drives `ChatViewModel`, which fronts the
//  AgentLoop + spawned backend. Visually mirrors `MockChatView`: same
//  ChatHeaderView, same EngineLoadBar strip, fluid transcript column
//  column, same InputBarViewV2 card. The only differences from the mock
//  are dynamic state (live message list, streaming bubble, statusLine
//  pill, cancel affordance).
//

import SwiftUI
import AppKit
import AgentCore

struct ChatView: View {
    @ObservedObject var viewModel: ChatViewModel
    var codeMode: Bool = false
    @EnvironmentObject var app: AppViewModel
    @State private var draftInput: String = ""
    @State private var showWorktreeReview: Bool = false
    @State private var worktreeReviewFiles: [WorktreeFileChange] = []
    @State private var worktreeReviewBranch: String = ""

    /// When true, streaming/new messages keep the transcript pinned to the
    /// live edge. A trackpad nudge upward detaches; scrolling back to the
    /// bottom re-attaches (see StickToBottomTracker).
    @State private var stickToBottom: Bool = true

    // BuildCode-style working header timer — "Working for Ns"
    @State private var elapsedSeconds: Int = 0

    /// Synchronous re-entry guard for send. Prevents the Return key
    /// handler and Send button from both dispatching a send on a single
    /// keypress. Stored as `@State` so SwiftUI's framework-managed
    /// storage backs the flag — writes are immediate at the cell level,
    /// so a second handler firing in the same event batch sees the
    /// updated value (unlike `draftInput` clearing, whose *view*
    /// update is batched). A plain stored property would not compile:
    /// a `View` struct's non-mutating methods cannot assign to its
    /// own properties.
    @State private var isSending: Bool = false
    /// User hid the floating plan panel (✕). Reappears when the plan identity changes.
    @State private var planPanelDismissedIdentity: String? = nil
    @State private var detectedLoopback: [LoopbackDetectHit] = []

    /// In-process coding loop. The worker is not a terminal.
    @StateObject private var codingLoop = CodingLoopHost()

    /// Find in task (⌘F) — overlay + current match in this transcript.
    @State private var showFindInTask = false
    @State private var findQuery = ""
    @State private var findScope: FindInTaskScope = .messages
    @State private var findCurrentIndex = 0
    @State private var findFocusNonce = 0

    // MARK: - Derived header state

    /// The `ModelDescriptor` for the conversation's current model, if the
    /// active backend has surfaced it. Used to drive header chips + the
    /// context-usage gauge without falling back to mocks.
    private var activeModel: ModelDescriptor? {
        let id = viewModel.conversation.modelID ?? app.selectedModelID
        guard let id else { return nil }
        return app.availableModels.first { $0.id == id }
    }

    private var headerCapabilities: [ModelCapability] {
        // LMModel's capability heuristic is name-based (matches "qwen",
        // "gemma", "vision", etc. against the id string). If the model id
        // is unknown we keep `tools + reasoning` as the conservative
        // default that almost every modern instruct model supports.
        if let id = viewModel.conversation.modelID ?? app.selectedModelID {
            let caps = LMModel(id: id).capabilities
            if !caps.isEmpty { return caps }
        }
        // The backend also surfaces capabilities via supportsTools on
        // ModelDescriptor; reflect that into the chip set.
        if let desc = activeModel {
            var caps: [ModelCapability] = []
            if desc.supportsTools { caps.append(.toolCalling) }
            caps.append(.reasoning)
            return caps
        }
        return [.toolCalling, .reasoning]
    }

    private var contextTokens: Int { viewModel.liveContextTokens }

    /// Effective model context window (not auto-compact budget) for used/window meter.
    /// Server advertised length only. No invented 1M.
    private var contextLimit: Int {
        if let w = viewModel.liveContextWindow, w > 0 { return w }
        if let advertised = activeModel?.contextLength, advertised > 0 {
            return ContextBudget.cappedWindow(
                modelWindow: advertised,
                maxContextWindowTokens: app.settings.maxContextWindowTokens)
        }
        return 32_768
    }

    var body: some View {
        GeometryReader { geo in
            // Artifact rail retired — diffs are inline in the transcript.
            // Shared fluid column: grows with the pane (soft max 1040 via
            // Theme.ChatLayout.contentWidth) so transcript + composer never
            // sit as a stuck ~720 island with huge empty side bands.
            let columnWidth = Theme.ChatLayout.contentWidth(paneWidth: geo.size.width)
            // Side gutter matches contentWidth math so the floating plan
            // aligns with the transcript column, not the raw window edge.
            let sideGutter = max(
                Theme.ChatLayout.sideGutter,
                (geo.size.width - columnWidth) / 2
            )

            chatColumn(columnWidth: columnWidth)
                .frame(width: geo.size.width, height: geo.size.height)
                .overlay(alignment: .top) {
                    if showFindInTask {
                        FindInTaskOverlay(
                            query: $findQuery,
                            scope: $findScope,
                            currentIndex: safeFindIndex,
                            matchCount: findHits.count,
                            focusNonce: findFocusNonce,
                            onPrevious: findGoPrevious,
                            onNext: findGoNext,
                            onClear: {
                                findQuery = ""
                                findCurrentIndex = 0
                            },
                            onClose: closeFindInTask
                        )
                        .frame(maxWidth: columnWidth)
                        .padding(.top, 8)
                        .padding(.horizontal, sideGutter)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(60)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    floatingPlanPanel(columnWidth: columnWidth)
                        .padding(.top, 52)
                        .padding(.trailing, sideGutter)
                }
                .overlay(alignment: .bottomTrailing) {
                    if codingLoop.mode.routesToOrchestrator {
                        LoopProgressCard(
                            projectRoot: codingLoop.armedFolder ?? loopProjectRoot,
                            status: codingLoop.iconStatus
                        )
                            .padding(.trailing, max(16, sideGutter))
                            .padding(.bottom, 176)
                    }
                }
                .onChange(of: codingLoop.phase) { _, _ in
                    syncLoopBanner()
                }
                .onChange(of: codingLoop.iconStatus) { _, _ in
                    syncLoopBanner()
                }
        }
        .background(Theme.Palette.canvas)
        .onReceive(NotificationCenter.default.publisher(for: .exportConversationRequested)) { note in
            // Only export when this chat is the target (or object is nil).
            if let id = note.object as? UUID, id != viewModel.conversation.id { return }
            exportMarkdownToFile()
        }
        .onReceive(NotificationCenter.default.publisher(for: .findInTaskRequested)) { _ in
            withAnimation(.easeOut(duration: 0.15)) {
                showFindInTask = true
            }
            findFocusNonce += 1
        }
        .onChange(of: findQuery) { _, _ in
            findCurrentIndex = 0
        }
        .onChange(of: findScope) { _, _ in
            findCurrentIndex = 0
        }
        .onChange(of: viewModel.conversation.id) { _, _ in
            findCurrentIndex = 0
        }
        .onChange(of: findHits.count) { _, count in
            if count == 0 {
                findCurrentIndex = 0
            } else if findCurrentIndex >= count {
                findCurrentIndex = 0
            }
        }
        // Worktree review sheet — real `git diff` / status from the worktree.
        .sheet(isPresented: $showWorktreeReview) {
            WorktreeReviewSheet(
                branchName: worktreeReviewBranch.isEmpty
                    ? (viewModel.conversation.worktreeBranch ?? "worktree")
                    : worktreeReviewBranch,
                files: worktreeReviewFiles,
                onDismiss: { showWorktreeReview = false },
                onMerge: { message in
                    showWorktreeReview = false
                    app.mergeWorktree(for: viewModel.conversation.id, commitMessage: message)
                },
                onDiscard: {
                    showWorktreeReview = false
                    app.discardWorktree(for: viewModel.conversation.id)
                }
            )
        }
        // Error alert — surfaces "not a git repository", merge conflicts,
        // etc. Cleared as soon as the user dismisses.
        //
        // The setter and the OK button both defer the @Published mutation
        // via `Task { @MainActor in ... }`. SwiftUI sometimes calls the
        // binding's `set` closure while the alert is still in a render
        // pass; mutating `@Published` synchronously from there triggers
        // "Publishing changes from within view updates is not allowed."
        // Deferring lands the write on the next runloop tick.
        .alert(
            worktreeAlertTitle,
            isPresented: Binding(
                get: { app.worktreeError != nil },
                set: { newValue in
                    if !newValue {
                        Task { @MainActor in app.worktreeError = nil }
                    }
                }
            ),
            presenting: app.worktreeError
        ) { _ in
            Button("OK", role: .cancel) {
                Task { @MainActor in app.worktreeError = nil }
            }
        } message: { msg in
            Text(msg)
        }
        // Patch review is a composer row + faded receipt, not a covering sheet.
        // Shell approval is the same family. Worktree merge/discard stays a sheet.

        // Live timer — ticks every second while a turn is in flight,
        // driving the WorkingHeader "Working for Ns" display.
        .task(id: viewModel.workStartedAt) {
            if let started = viewModel.workStartedAt {
                elapsedSeconds = 0
                while !Task.isCancelled && viewModel.isRunning {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { break }
                    await MainActor.run { elapsedSeconds = Int(Date().timeIntervalSince(started)) }
                }
            } else {
                elapsedSeconds = 0
            }
        }
        .onChange(of: viewModel.conversation.modelID) { _, id in
            codingLoop.noteComposerModel(id ?? app.selectedModelID)
        }
        .onChange(of: app.selectedModelID) { _, id in
            codingLoop.noteComposerModel(viewModel.conversation.modelID ?? id)
        }
        .task(id: codeModeTaskID) {
            await codingLoop.applyCodeMode(
                codeMode,
                app: app,
                projectRoot: loopProjectRoot,
                composerModelID: viewModel.conversation.modelID ?? app.selectedModelID)
        }
        .task(id: codingLoop.liveGeneration) {
            guard codingLoop.hasLiveTurn else { return }
            while !Task.isCancelled && codingLoop.hasLiveTurn {
                codingLoop.pullLive()
                await codingLoop.refreshIconIfBlockedPing()
                syncLoopBanner()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            await codingLoop.refreshIconIfBlockedPing()
            syncLoopBanner()
        }
    }

    @ViewBuilder
    private func chatColumn(columnWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            ChatHeaderView(
                title: viewModel.conversation.title.isEmpty
                    ? "New conversation"
                    : viewModel.conversation.title,
                projectName: viewModel.conversation.projectRoot?.lastPathComponent,
                capabilities: headerCapabilities,
                // Real worktree state — pill lights when a worktree branch
                // is persisted on the conversation. Toggling routes to
                // WorktreeService via AppViewModel.
                worktreeActive: viewModel.conversation.worktreeBranch != nil,
                cloudBotsEnabled: app.settings.cloudBotsEnabled,
                computerUseEnabled: app.settings.computerUseEnabled,
                contextTokens: contextTokens > 0 ? contextTokens : nil,
                contextLimit: contextLimit,
                onRename: { newTitle in
                    app.renameConversation(id: viewModel.conversation.id, to: newTitle)
                },
                onDuplicate: {
                    app.duplicateConversation(viewModel.conversation.id)
                },
                onExportMarkdown: { exportMarkdownToFile() },
                onCopyMarkdown: { copyMarkdownToClipboard() },
                worktreeBranch: viewModel.conversation.worktreeBranch,
                onEnableWorktree: { handleEnableWorktree() },
                onReviewWorktree: { handleReviewWorktree() },
                onDisableWorktree: { handleDisableWorktree() },
                onDelete: {
                    app.deleteConversation(viewModel.conversation.id)
                },
                // Defer the @Published write: `.onChange` inside
                // ChatHeaderView can fire mid-update on rapid toggle
                // transitions; bouncing through `Task { @MainActor in }`
                // guarantees we mutate on a clean runloop tick.
                onSafeModeChanged: { isOn in
                    Task { @MainActor in
                        // Writing safeModeOn syncs executionMode via didSet.
                        app.safeModeOn = isOn
                    }
                },
                onHeadlessModeChanged: { isOn in
                    Task { @MainActor in app.headlessModeOn = isOn }
                },
                safeModeAllowedPaths: $app.safeModeAllowedPaths,
                safeModeAllowedShellPrefixes: $app.safeModeAllowedShellPrefixes
            )
            // ZCode: ⇧Tab cycles execution mode (Plan → Ask → Auto → Full).
            .onKeyPress(keys: [.tab], phases: .down) { press in
                if press.modifiers.contains(.shift) {
                    app.cycleExecutionMode()
                    return .handled
                }
                return .ignored
            }

            // Engine-load bar reflects both subprocess startup and per-turn
            // streaming. Either keeps the strip lit so the user always has
            // a visual answer to "is something happening?".
            // No hairline under the title chrome — canvas is continuous.
            EngineLoadBar(isLoading: isEngineBusy || app.isLoadingModel)
                .background(Theme.Palette.canvas)

            StatusCapsuleView(
                cwd: viewModel.conversation.worktreeRootURL
                    ?? viewModel.conversation.projectRoot,
                conversationID: viewModel.conversation.id,
                isRunning: viewModel.isRunning,
                changeSummary: latestCompletedTurnChanges,
                todoDone: statusCapsuleTodoDone,
                todoTotal: statusCapsuleTodoTotal
            )

            // oMLX / backend load failure when the user picks a model.
            if let loadErr = app.modelLoadError, !loadErr.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.Palette.error)
                    Text(loadErr)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.Palette.error)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        app.modelLoadError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.Palette.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Theme.Palette.error.opacity(0.08))
            }

            // Honest send/error status (e.g. no model selected). Hidden while
            // running. Idle success ("Done.") is never painted here.
            if ChatViewModel.showsHeaderStatusBanner(
                viewModel.statusLine,
                isRunning: viewModel.isRunning
            ) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(Theme.Palette.secondary)
                    Text(ChatViewModel.humanStatus(viewModel.statusLine))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.Palette.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        viewModel.statusLine = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.Palette.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss status")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Theme.Palette.subtle)
                .accessibilityLabel(ChatViewModel.humanStatus(viewModel.statusLine))
            }

            // Goal stall / premature-stop / pause — slides in from the top.
            if let status = viewModel.goalStatusText {
                GoalStatusBanner(
                    statusText: status,
                    goalDescription: viewModel.goalDescription
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Background shell + subagent jobs (killable while running).
            if !viewModel.backgroundJobs.isEmpty {
                BackgroundJobsBanner(
                    jobs: viewModel.backgroundJobs,
                    onKill: { viewModel.killBackgroundJob($0) }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Plan UI is a floating overlay (see floatingPlanPanel) — not a
            // full-width sticky bar, so the transcript stays uncluttered.

            // Model · mode · context chrome removed from chat; pickers live
            // in the composer / Settings. Quiet run status only when needed
            // is optional via statusLine inside the transcript flow.

            transcript(columnWidth: columnWidth)

            QuestionCardMount(coordinator: app.userQuestionCoordinator)
                .chatFluidColumn(width: columnWidth)
                .padding(.bottom, 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.spring(response: 0.35, dampingFraction: 0.82),
                           value: app.userQuestionCoordinator.pendingQuestion != nil)

            PlanApprovalCardMount(coordinator: app.planApprovalCoordinator)
                .chatFluidColumn(width: columnWidth)
                .padding(.bottom, 4)
                .animation(.spring(response: 0.35, dampingFraction: 0.82),
                           value: app.planApprovalCoordinator.pendingPlan != nil)

            // No ProcessingStatusBar above the composer — run/thinking state
            // already lives in the transcript (Working header, ReasoningBlock,
            // PendingAssistantBubble). Docked bar was redundant chrome.
            // Long-running shells still get Atlas's "Running for Ns" chip here.
            if let chip = longRunningShellChip {
                Text(chip)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.secondary)
                    .frame(maxWidth: columnWidth, alignment: .leading)
                    .accessibilityLabel(chip)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }

            // Live fluid column — same width as transcript (`columnWidth` from
            // Theme.ChatLayout.contentWidth). Composer also re-measures the
            // pane so the input card cannot stick at a stale default.
            MentionAwareComposer(
                text: $draftInput,
                attachments: $viewModel.pendingAttachments,
                stickyPins: $viewModel.stickyContextPins,
                // Prefer worktree when active so @-mentions / path UX match
                // where ToolContext.workingDirectory writes (Wave C W13).
                projectRoot: viewModel.conversation.worktreeRootURL
                    ?? viewModel.conversation.projectRoot,
                onSend: handleSend,
                isRunning: viewModel.isRunning,
                isEmptyChat: !viewModel.conversation.messages.contains {
                    $0.role == .user || $0.role == .assistant
                },
                onCancel: { viewModel.cancel() },
                hasSelectedModel: composerHasModel,
                promptHistory: viewModel.promptHistory,
                maxCardWidth: columnWidth,
                sideGutter: 0, // gutters baked into contentWidth; card self-centers
                contextTokens: contextTokens > 0 ? contextTokens : nil,
                contextLimit: contextLimit,
                contextBreakdown: viewModel.contextUsageBreakdown,
                thinkingCapability: viewModel.activeThinkingCapability,
                thinkingEffort: $viewModel.thinkingEffort,
                loopStatus: codingLoop.iconStatus,
                onToggleLoop: {
                    Task {
                        await codingLoop.toggle(
                            app: app,
                            projectRoot: loopProjectRoot,
                            composerModelID: viewModel.conversation.modelID ?? app.selectedModelID)
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .onAppear {
                viewModel.ensurePromptHistoryLoaded()
                viewModel.syncPlanFromStore()
            }
            .onChange(of: viewModel.conversation.id) { _, _ in
                viewModel.syncPlanFromStore()
            }
        }
    }

    // MARK: - Floating plan / todo

    /// Floating plan card. Width tracks the fluid chat column (`contentWidth`)
    /// so narrow splits don't overflow and wide panes stay aligned with gutters.
    @ViewBuilder
    private func floatingPlanPanel(columnWidth: CGFloat) -> some View {
        if viewModel.planIsLive, let plan = viewModel.activePlan {
            let identity = plan.panelIdentity
            let dismissed = planPanelDismissedIdentity == identity
            if !dismissed {
                // Compact card; never wider than the fluid transcript column.
                let plannerWidth = min(320, max(200, columnWidth))
                StickyPlannerView(
                    plan: plan,
                    panelWidth: plannerWidth,
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.15)) {
                            planPanelDismissedIdentity = identity
                        }
                    },
                    showApprovalActions: viewModel.planNeedsApproval,
                    onApprove: {
                        planPanelDismissedIdentity = nil
                        viewModel.approvePlanAndContinue()
                    },
                    onRejectStay: {
                        viewModel.rejectPlanStayInPlan()
                    },
                    onToggleTodo: viewModel.planNeedsApproval
                        ? { viewModel.togglePlanTodo(id: $0) }
                        : nil
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .zIndex(50)
            }
        }
    }

    // MARK: - Worktree

    /// Non-git bind is a skip, not a failure — don't title that alert "error".
    private var worktreeAlertTitle: String {
        WorktreeBindCopy.alertTitle(forMessage: app.worktreeError)
    }

    private func handleEnableWorktree() {
        guard viewModel.conversation.worktreeBranch == nil else { return }
        app.enableWorktree(for: viewModel.conversation.id)
    }

    /// Persist opt-out so later sends do not recreate a worktree. Leaves the
    /// sibling git worktree on disk — Discard on the review sheet is the delete path.
    private func handleDisableWorktree() {
        app.disableWorktree(for: viewModel.conversation.id)
    }

    /// Review / merge / discard / continue — does not opt out of isolation.
    private func handleReviewWorktree() {
        worktreeReviewBranch = viewModel.conversation.worktreeBranch ?? "worktree"
        if let root = viewModel.conversation.worktreeRootURL?.path {
            worktreeReviewFiles = WorktreeFileChange.from(worktreePath: root)
        } else {
            worktreeReviewFiles = []
        }
        showWorktreeReview = true
    }

    // MARK: - Engine-busy heuristic

    private var isEngineBusy: Bool {
        viewModel.isRunning
    }

    /// Empty-chat brand watermark — hide as soon as anything transcript-worthy appears.
    static func shouldShowEmptyBrandHero(
        messages: [ChatMessage],
        isRunning: Bool,
        streamingContent: String,
        noticesEmpty: Bool
    ) -> Bool {
        guard noticesEmpty else { return false }
        guard !isRunning else { return false }
        if !streamingContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        // Only real user/assistant bubbles count — system/tool/reminder
        // noise shouldn't clear the hero.
        let visible = messages.contains { $0.appearsInTranscript }
        return !visible
    }

    /// Stamp approximate "Worked for Ns" for older transcripts that never
    /// persisted `workDurationSeconds` (user message → assistant message).
    private static func messageWithDurationFallback(
        _ message: ChatMessage,
        precedingBlocks: [RenderBlock]
    ) -> ChatMessage {
        guard message.role == .assistant, message.workDurationSeconds == nil else {
            return message
        }
        guard let userTS = precedingBlocks.last(where: { $0.displayMessage.role == .user })?
            .displayMessage.timestamp else {
            return message
        }
        let secs = Int(message.timestamp.timeIntervalSince(userTS).rounded())
        guard secs > 0 else { return message }
        var copy = message
        copy.workDurationSeconds = min(secs, 24 * 3600)
        return copy
    }

    // MARK: - Status pill

    private var statusPill: some View {
        // Cancel moved into the input bar — when isRunning, the Send
        // button morphs to a square stop button. This keeps the status
        // line as quiet running commentary ("Iteration 2…", tool ✓/✗,
        // errors) without competing affordances.
        HStack(spacing: 6) {
            Text(viewModel.statusLine)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.Palette.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    /// Empty-chat copy: guide first-run when no backend/model is ready.
    private var composerHasModel: Bool {
        if let id = viewModel.conversation.modelID, !id.isEmpty { return true }
        if let id = app.selectedModelID, !id.isEmpty { return true }
        if app.orchestrationActive { return app.executingRole() != nil }
        return false
    }

    private var emptyHeroTitle: String {
        EmptyChatCopy.title(
            availableModelsEmpty: app.availableModels.isEmpty,
            hasSelectedModel: composerHasModel
        )
    }

    private var emptyHeroSubtitle: String {
        EmptyChatCopy.subtitle(
            availableModelsEmpty: app.availableModels.isEmpty,
            hasSelectedModel: composerHasModel
        )
    }

    // MARK: - Transcript
    //
    // Identical column geometry to MockChatView so the visual treatment
    // stays consistent across the demo path and the real path: max card
    // fluid column via Theme.ChatLayout.contentWidth(pane) (Claude-style
    // growth with capped gutters). Auto-scrolls to the latest message
    // as the stream grows.

    // MARK: - Render-block grouping
    //
    // Walks the visible (non-tool/non-system) message list and
    // produces an array of blocks. User messages are 1:1. Consecutive
    // assistant messages collapse into ONE block whose
    // displayMessage is the last in the run (its content is the final
    // prose response, the only one users care about visually) and
    // whose aggregatedToolCalls is the union of every tool call from
    // every message in the run. The downstream MessageBubbleViewV2
    // then renders one ToolUseBanner spanning the whole turn.

    private struct RenderBlock: Identifiable {
        let id: UUID
        let displayMessage: ChatMessage
        let aggregatedToolCalls: [ToolCallUIState]
        /// Full assistant run for chronological think→tool→think layout.
        let assistantTurnMessages: [ChatMessage]
        /// Tools keyed by assistant message id (same run only).
        let toolsByMessageID: [UUID: [ToolCallUIState]]
        /// First assistant message of this run — seed file contents from tools *before* it.
        let runStartMessageID: UUID?
    }

    /// Check if a block contains the compaction boundary message.
    private static func shouldShowCompactionDivider(block: RenderBlock, boundaryID: UUID?) -> Bool {
        guard let boundaryID else { return false }
        // Check the display message (user messages or main assistant message).
        if block.displayMessage.id == boundaryID { return true }
        // Check all messages in the assistant turn.
        return block.assistantTurnMessages.contains { $0.id == boundaryID }
    }

    /// Visual divider shown at the compaction boundary.
    private var compactionDividerView: some View {
        VStack(spacing: 4) {
            Text("Compacted")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.secondary)
            Divider()
        }
        .padding(.vertical, 8)
    }

    private var renderBlocks: [RenderBlock] {
        let visible = viewModel.conversation.messages.filter(\.appearsInTranscript)
        var out: [RenderBlock] = []
        var assistantRun: [ChatMessage] = []

        func flushRun() {
            guard let last = assistantRun.last else { return }
            // Tools only for messages in THIS run (between user prompts).
            var byID: [UUID: [ToolCallUIState]] = [:]
            for msg in assistantRun {
                let calls = viewModel.toolCalls(forMessageID: msg.id)
                if !calls.isEmpty { byID[msg.id] = calls }
            }
            let calls = assistantRun.flatMap { viewModel.toolCalls(forMessageID: $0.id) }
            // Find the most recent non-empty content in the run — that's
            // what the user wants to read. Earlier iterations often have
            // empty content (pure tool-call turns) or scratch text like
            // "Let me try X" that no longer matters once the final
            // answer has arrived.
            var display = last
            if display.content.isEmpty,
               let withText = assistantRun.reversed().first(where: { !$0.content.isEmpty }) {
                display = withText
            }
            out.append(RenderBlock(id: last.id,
                                   displayMessage: display,
                                   aggregatedToolCalls: calls,
                                   assistantTurnMessages: assistantRun,
                                   toolsByMessageID: byID,
                                   runStartMessageID: assistantRun.first?.id))
            assistantRun.removeAll(keepingCapacity: true)
        }

        for msg in visible {
            switch msg.role {
            case .assistant:
                assistantRun.append(msg)
            case .user:
                flushRun()
                out.append(RenderBlock(id: msg.id,
                                       displayMessage: msg,
                                       aggregatedToolCalls: [],
                                       assistantTurnMessages: [],
                                       toolsByMessageID: [:],
                                       runStartMessageID: nil))
            default:
                break   // .tool and .system already filtered above
            }
        }
        flushRun()
        return out
    }


    /// Composer chip when a shell is in flight (Atlas `longRunningChipLabel`).
    private var longRunningShellChip: String? {
        guard viewModel.isRunning else { return nil }
        let live = viewModel.liveTurnToolStates
        let events: [ToolCallEvent] = live.map { state in
            let running = state.status == .running || state.status == .pending
            let cmd: String? = (state.toolName == "run_shell" || state.toolName == "run_shell_command")
                ? state.input : nil
            return ToolCallEvent(
                name: state.toolName,
                isRunning: running,
                parsedCommand: cmd,
                startedAt: running ? viewModel.workStartedAt : nil)
        }
        guard !ToolCallGrouping.longRunningShells(events).isEmpty else { return nil }
        return ToolCallGrouping.longRunningChipLabel(elapsedSeconds: max(0, elapsedSeconds))
    }

    @ViewBuilder
    private func pendingAssistantBubble(scaledFont: CGFloat) -> some View {
        let liveTools = viewModel.liveTurnToolStates
        let orchCaption: String? = app.orchestrationActive
            ? "\(ModelPickerButton.prettyModelName(app.settings.orchestratorModelID)) → \(ModelPickerButton.prettyModelName(app.settings.workerModelID))"
            : nil
        PendingAssistantBubble(
            streamBuffer: viewModel.streamingContent,
            reasoningBuffer: viewModel.streamingReasoning,
            reasoningStartedAt: viewModel.reasoningStartedAt,
            activityLabel: viewModel.currentActivityLabel,
            hasProcess: !liveTools.isEmpty,
            playfulLabels: app.settings.playfulWaitingLabels && liveTools.isEmpty,
            cleanModelChrome: app.settings.cleanModelChrome,
            fontSize: scaledFont,
            activityLine: viewModel.currentActivityLine,
            liveToolStates: liveTools,
            orchestrationCaption: orchCaption,
            priorFileContents: viewModel.fileContentsBeforeCurrentTurn(),
            onKillJob: { viewModel.killBackgroundJob($0) },
            backgroundJobs: viewModel.backgroundJobs,
            elapsedSeconds: elapsedSeconds,
            rolledBackHunkIDs: viewModel.rolledBackHunkIDs,
            onUndoEdit: { edit in
                Task { @MainActor in
                    await viewModel.undoFileEdits(
                        hunkIDs: edit.hunkIDs,
                        shortPath: edit.shortPath
                    )
                }
            }
        )
        .padding(.top, Theme.ChatLayout.beforeAssistant)
        .findInTaskCurrentMatch(isCurrentFindPending)
        .id("pending")
    }

    /// Isolated so the main transcript VStack type-checks in reasonable time.
    @ViewBuilder
    private func transcriptBlock(
        block: RenderBlock,
        index: Int,
        blocks: [RenderBlock],
        running: Bool,
        scaledFont: CGFloat
    ) -> some View {
        // While a turn is live, the last assistant block is the in-flight turn
        // already painted by PendingAssistantBubble — skip the finished twin.
        let isLiveAssistant = running
            && index == blocks.count - 1
            && block.displayMessage.role == .assistant
        if !isLiveAssistant {
            let priorFiles: [String: String] = {
                guard let start = block.runStartMessageID else { return [:] }
                return viewModel.fileContents(beforeMessageID: start)
            }()
            let displayMsg = Self.messageWithDurationFallback(
                block.displayMessage,
                precedingBlocks: Array(blocks.prefix(index))
            )
            MessageBubbleViewV2(
                message: displayMsg,
                attachedToolCalls: block.aggregatedToolCalls,
                assistantTurnMessages: block.assistantTurnMessages,
                toolsByMessageID: block.toolsByMessageID,
                isStreaming: false,
                isActiveTurn: false,
                fontSize: scaledFont,
                priorFileContents: priorFiles,
                onKillJob: { viewModel.killBackgroundJob($0) },
                backgroundJobs: viewModel.backgroundJobs,
                rolledBackHunkIDs: viewModel.rolledBackHunkIDs,
                onUndoEdit: { edit in
                    Task { @MainActor in
                        await viewModel.undoFileEdits(
                            hunkIDs: edit.hunkIDs,
                            shortPath: edit.shortPath
                        )
                    }
                },
                cleanModelChrome: app.settings.cleanModelChrome
            )
            .findInTaskCurrentMatch(isCurrentFindMatch(block))
            .id(block.id)

            let changeSummary = Self.turnChangeSummary(
                for: block,
                messages: viewModel.conversation.messages
            )
            if !changeSummary.isEmpty {
                TurnChangeSummaryView(
                    summary: changeSummary,
                    conversationID: viewModel.conversation.id,
                    reviewLinesByPath: Self.reviewLines(
                        block: block,
                        priorFiles: priorFiles
                    ),
                    highlightedPathKey: currentFindFilePathKey
                )
                .padding(.top, 6)
            }
        }

        if block.displayMessage.role == .user,
           let brief = viewModel.conversation.orchestratorBriefs[block.id.uuidString],
           !brief.isEmpty {
            OrchestratorPlanView(brief: brief)
        }
    }

    private func transcript(columnWidth: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Fixed gap between transcript blocks so the trailing user
                // pill never sits flush against flat LLM prose (and vice
                // versa). Extra after-user / before-assistant padding lives
                // on MessageBubbleViewV2.
                //
                // We also filter `.tool` and `.system` messages out of
                // the rendered list entirely. Returning `EmptyView()`
                // from MessageBubbleViewV2 wasn't enough — SwiftUI
                // still allots VStack spacing around each child slot.
                // Skipping them in the ForEach removes the slot, so
                // the gap collapses with them.
                VStack(alignment: .leading, spacing: Theme.ChatLayout.messageGap) {
                    // Build render blocks: each block is either a single
                    // user message OR a *group* of consecutive assistant
                    // messages that together represent one logical
                    // "turn". The agent loop emits one assistant message
                    // per iteration — for tool-heavy turns that's 5-10
                    // separate ChatMessage rows. Rendering each as its
                    // own bubble produced the "stack of 'Used 1 tool'
                    // banners" misery. Merging gives the Claude Cowork
                    // pattern: one banner aggregating every tool call
                    // of the turn + the FINAL prose response below it.
                    // The LAST block during an active run is treated as
                    // "still streaming" — even if its underlying message
                    // is technically persisted. Without this, the
                    // agent loop's intermediate iterations would render
                    // their "done" treatment (static sparkle + Copy
                    // chip) underneath an active in-flight turn.
                    let blocks = renderBlocks
                    // ZCode body ~15pt; chatFontScale multiplies from that base.
                    // Same base as the composer so transcript + input stay on parity.
                    let scaledFont: CGFloat = Theme.ChatLayout.bodyFontSize
                        * CGFloat(app.settings.chatFontScale)
                    let running = viewModel.isRunning
                    let showBrandHero = codingLoop.liveMoment == nil && Self.shouldShowEmptyBrandHero(
                        messages: viewModel.conversation.messages,
                        isRunning: running,
                        streamingContent: viewModel.streamingContent,
                        noticesEmpty: viewModel.transcriptNotices.isEmpty
                            && viewModel.approvalReceipts.isEmpty
                    )

                    // ZCode-style empty chat: outline monogram fills the
                    // pane until the first user turn (or stream) starts.
                    if showBrandHero {
                        EmptyChatBrandHero(
                            title: emptyHeroTitle,
                            subtitle: emptyHeroSubtitle,
                            detected: detectedLoopback,
                            onUseDetected: { target in
                                app.activateBackend(target.backend)
                                Task { await app.refreshModels() }
                            },
                            onOpenSettings: {
                                NotificationCenter.default.post(
                                    name: .settingsRequested, object: "connection")
                            }
                        )
                        .task {
                            let snap = app.settings
                            detectedLoopback = await Task.detached {
                                LoopbackServerProbe.scan(settings: snap)
                            }.value
                        }
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 220)
                            .padding(.top, 48)
                    }

                    // Compaction / harness notices — narrate silent wire work.
                    // User-stop markers render under the assistant turn instead.
                    let filteredNotices = viewModel.transcriptNotices.filter { $0.kind != .userStopped }
                    ForEach(filteredNotices) { notice in
                        TranscriptNoticeCard(notice: notice) {
                            viewModel.dismissTranscriptNotice(notice.id)
                        }
                        .id(notice.id)
                        .padding(.bottom, 8)
                    }

                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        // Insert a "Compacted" divider before the block that contains
                        // the compaction boundary message (if any).
                        if Self.shouldShowCompactionDivider(
                            block: block,
                            boundaryID: viewModel.conversation.compactionBoundaryMessageId
                        ) {
                            compactionDividerView
                        }

                        transcriptBlock(
                            block: block,
                            index: index,
                            blocks: blocks,
                            running: running,
                            scaledFont: scaledFont
                        )
                    }

                    if let moment = codingLoop.liveMoment {
                        LoopLiveTurnRow(
                            moment: moment,
                            text: Self.loopVisibleText(codingLoop.liveText),
                            shell: app.shellApprovalCoordinatorService,
                            patch: app.patchReviewCoordinator,
                            plan: app.planApprovalCoordinator,
                            question: app.userQuestionCoordinator
                        )
                        .id("loop-live")
                        .padding(.top, Theme.ChatLayout.beforeAssistant)
                    }

                    if running {
                        pendingAssistantBubble(scaledFont: scaledFont)
                    }

                    ForEach(viewModel.approvalReceipts) { receipt in
                        ShellApprovalReceiptCard(receipt: receipt)
                            .id(receipt.id)
                            .padding(.top, 8)
                    }

                    PatchReviewReceiptList(coordinator: app.patchReviewCoordinator)

                    // Stop button → quiet marker under the LLM reply.
                    ForEach(viewModel.transcriptNotices.filter { $0.kind == .userStopped }) { notice in
                        TurnEndedByUserLabel(notice: notice) {
                            viewModel.dismissTranscriptNotice(notice.id)
                        }
                        .id(notice.id)
                        .padding(.top, 4)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // Live-edge anchor used by stick-to-bottom follow.
                    Color.clear
                        .frame(height: 1)
                        .id("transcript-bottom")
                }
                .padding(.vertical, 20)
                // Hard width so ScrollView content actually tracks resize
                // (maxWidth alone leaves the stack at ideal text width).
                .chatFluidColumn(width: columnWidth)
                // Probe lives inside the scroll content so it can find NSScrollView.
                .background(
                    StickToBottomTracker(isPinned: $stickToBottom, threshold: 72)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                )
            }
            .onChange(of: viewModel.conversation.id) { _, _ in
                // Fresh conversation → re-attach follow.
                stickToBottom = true
                scrollToLatest(proxy: proxy, animated: false)
            }
            .onChange(of: findNavigateToken) { _, _ in
                guard showFindInTask, let id = findScrollAnchorID() else { return }
                stickToBottom = false
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onChange(of: viewModel.conversation.messages.count) { _, _ in
                // Sending a new user turn always re-pins (ChatGPT behavior).
                if viewModel.conversation.messages.last?.appearsInTranscript == true,
                   viewModel.conversation.messages.last?.role == .user {
                    stickToBottom = true
                }
                guard stickToBottom else { return }
                scrollToLatest(proxy: proxy)
            }
            .onChange(of: viewModel.streamingContent) { _, _ in
                guard stickToBottom else { return }
                // Instant follow while streaming — animated scroll fights the
                // trackpad and makes the whole pane feel like it's bucking.
                scrollToLatest(proxy: proxy, animated: false)
            }
            .onChange(of: codingLoop.liveText) { _, _ in
                syncLoopBanner()
                guard stickToBottom else { return }
                scrollToLatest(proxy: proxy, animated: false)
            }
            .onChange(of: codingLoop.liveMoment) { _, moment in
                syncLoopBanner()
                guard stickToBottom else { return }
                scrollToLatest(proxy: proxy, animated: moment == nil)
            }
            .onChange(of: viewModel.streamingReasoning) { _, _ in
                guard stickToBottom else { return }
                scrollToLatest(proxy: proxy, animated: false)
            }
            .onChange(of: viewModel.liveTurnToolStates.count) { _, _ in
                // Tool rows / edit cards grow without content tokens — keep pin.
                guard stickToBottom else { return }
                scrollToLatest(proxy: proxy, animated: false)
            }
            .onChange(of: viewModel.isRunning) { _, running in
                // When a turn finishes, settle on the final bubble if still pinned.
                guard stickToBottom, !running else { return }
                scrollToLatest(proxy: proxy, animated: true)
            }
            .onAppear {
                stickToBottom = true
                // First paint of a long user prompt: land on its start,
                // not scrolled past into the middle of the bubble.
                scrollToLatest(proxy: proxy, animated: false)
            }
        }
    }

    /// Latest *completed* assistant turn — skip the in-flight last block
    /// so the capsule does not pick up a still-running turn.
    private var latestCompletedTurnChanges: TurnChangeSummary {
        let blocks = renderBlocks
        let running = viewModel.isRunning
        let messages = viewModel.conversation.messages
        for (index, block) in blocks.enumerated().reversed() {
            let isLiveAssistant = running
                && index == blocks.count - 1
                && block.displayMessage.role == .assistant
            if isLiveAssistant { continue }
            guard block.displayMessage.role == .assistant else { continue }
            return Self.turnChangeSummary(for: block, messages: messages)
        }
        return .empty
    }

    private var statusCapsuleTodoDone: Int {
        guard let plan = viewModel.activePlan else { return 0 }
        return plan.todos.filter { $0.status == .done || $0.status == .skipped }.count
    }

    private var statusCapsuleTodoTotal: Int {
        viewModel.activePlan?.todos.count ?? 0
    }

    /// File changes for a completed assistant turn (ZCode turn-end card).
    private static func turnChangeSummary(
        for block: RenderBlock,
        messages: [ChatMessage]
    ) -> TurnChangeSummary {
        guard block.displayMessage.role == .assistant else { return .empty }
        let summaries = TurnChangeSummary.summarizeEachTurn(in: messages)
        if let start = block.runStartMessageID,
           let startIdx = messages.firstIndex(where: { $0.id == start }) {
            let userID = messages[..<startIdx].last(where: {
                $0.role == .user && !$0.isWireOnlySystemReminder
            })?.id
            if let userID, let match = summaries.first(where: { $0.userMessageID == userID }) {
                return match
            }
        }
        return TurnChangeSummary.summarize(turnMessages: block.assistantTurnMessages)
    }

    /// Inline Review diffs — reuse the same parse as edit cards.
    private static func reviewLines(
        block: RenderBlock,
        priorFiles: [String: String]
    ) -> [String: [CodeDiffLine]] {
        let parts = ChatToolPartition.split(
            block.aggregatedToolCalls,
            seedContents: priorFiles
        )
        var map: [String: [CodeDiffLine]] = [:]
        for edit in parts.edits {
            let key = TurnChangeSummary.pathKey(edit.path)
            map[key, default: []].append(contentsOf: edit.lines)
        }
        return map
    }

    /// Scroll policy (only called when `stickToBottom` is true, except
    /// forced paths like conversation switch / first appear):
    /// - Streaming → follow the pending assistant bubble (bottom).
    /// - Last message is user → pin to the **top** of that bubble so a
    ///   long first prompt's start is visible (never mid-clipped).
    /// - Last message is assistant → pin to bottom of the turn.
    private func scrollToLatest(proxy: ScrollViewProxy, animated: Bool = true) {
        let run: () -> Void = {
            if codingLoop.liveMoment != nil {
                proxy.scrollTo("loop-live", anchor: .bottom)
            } else if viewModel.isRunning {
                proxy.scrollTo("pending", anchor: .bottom)
            } else if let last = viewModel.conversation.messages.last(where: { $0.appearsInTranscript }) {
                if last.role == .user {
                    proxy.scrollTo(last.id, anchor: .top)
                } else {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            } else {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        }
        if animated {
            withAnimation(.easeOut(duration: 0.15), run)
        } else {
            run()
        }
    }

    // MARK: - Find in task

    private var findHits: [FindInTaskHit] {
        switch findScope {
        case .messages:
            return FindInTaskSearch.hits(
                query: findQuery,
                messages: viewModel.conversation.messages,
                streamingContent: viewModel.streamingContent
            )
        case .fileChanges:
            return FindInTaskFileChangeSearch.hits(
                query: findQuery,
                messages: viewModel.conversation.messages
            )
        }
    }

    private var currentFindFilePathKey: String? {
        guard showFindInTask, findScope == .fileChanges,
              let hit = currentFindHit else { return nil }
        return FindInTaskFileChangeSearch.pathKey(fromHitID: hit.id)
    }

    private var safeFindIndex: Int {
        let count = findHits.count
        guard count > 0 else { return 0 }
        return min(max(findCurrentIndex, 0), count - 1)
    }

    private var currentFindHit: FindInTaskHit? {
        let hits = findHits
        guard hits.indices.contains(safeFindIndex) else { return nil }
        return hits[safeFindIndex]
    }

    /// Changes when the active hit or overlay visibility changes so ScrollViewReader can follow.
    private var findNavigateToken: String {
        guard showFindInTask else { return "" }
        guard let hit = currentFindHit else { return "open-empty" }
        return "\(hit.id)#\(safeFindIndex)"
    }

    private func findGoNext() {
        findCurrentIndex = FindInTaskSearch.nextIndex(findCurrentIndex, count: findHits.count)
    }

    private func findGoPrevious() {
        findCurrentIndex = FindInTaskSearch.previousIndex(findCurrentIndex, count: findHits.count)
    }

    private func closeFindInTask() {
        withAnimation(.easeOut(duration: 0.12)) {
            showFindInTask = false
        }
    }

    private func findBlockContains(_ block: RenderBlock, messageID: UUID) -> Bool {
        block.id == messageID
            || block.displayMessage.id == messageID
            || block.assistantTurnMessages.contains { $0.id == messageID }
    }

    private func isCurrentFindMatch(_ block: RenderBlock) -> Bool {
        guard showFindInTask, findScope == .messages, let hit = currentFindHit else { return false }
        if hit.id == FindInTaskSearch.pendingHitID { return false }
        guard let messageID = hit.messageID else { return false }
        return findBlockContains(block, messageID: messageID)
    }

    private var isCurrentFindPending: Bool {
        guard showFindInTask, let hit = currentFindHit else { return false }
        if hit.id == FindInTaskSearch.pendingHitID { return true }
        guard viewModel.isRunning,
              let messageID = hit.messageID,
              let last = renderBlocks.last,
              last.displayMessage.role == .assistant else { return false }
        return findBlockContains(last, messageID: messageID)
    }

    private func findScrollAnchorID() -> AnyHashable? {
        guard let hit = currentFindHit else { return nil }
        if FindInTaskFileChangeSearch.isFileChangeHitID(hit.id) {
            return hit.id
        }
        if hit.id == FindInTaskSearch.pendingHitID {
            return FindInTaskSearch.pendingHitID
        }
        guard let messageID = hit.messageID else { return hit.id }
        let blocks = renderBlocks
        if viewModel.isRunning,
           let last = blocks.last,
           last.displayMessage.role == .assistant,
           findBlockContains(last, messageID: messageID) {
            return FindInTaskSearch.pendingHitID
        }
        if let block = blocks.first(where: { findBlockContains($0, messageID: messageID) }) {
            return block.id
        }
        return messageID
    }

    /// Banner follows the live row, then a settled blocked icon, then the phase.
    private func syncLoopBanner() {
        guard codingLoop.ownsComposer || codingLoop.hasLiveTurn else { return }
        let approval = LoopLiveTurnCopy.approvalPending(
            shell: app.shellApprovalCoordinatorService.pending != nil
                || app.shellApprovalCoordinatorService.queuedCount > 0,
            patch: app.patchReviewCoordinator.pendingBatch != nil
                || app.patchReviewCoordinator.queuedCount > 0,
            plan: app.planApprovalCoordinator.pendingPlan != nil,
            question: app.userQuestionCoordinator.pendingQuestion != nil)
        let liveRow: String?
        if let moment = codingLoop.liveMoment {
            liveRow = LoopLiveTurnCopy.statusLine(
                isWorker: moment.isWorker,
                text: Self.loopVisibleText(codingLoop.liveText),
                approvalPending: approval)
        } else {
            liveRow = nil
        }
        guard let line = LoopChatStatusCopy.line(
            phase: codingLoop.phase,
            icon: codingLoop.iconStatus,
            liveRow: liveRow) else { return }
        if viewModel.statusLine != line {
            viewModel.statusLine = line
        }
    }

    private var loopProjectRoot: URL? {
        viewModel.conversation.worktreeRootURL
            ?? viewModel.conversation.projectRoot
            ?? app.openedProject?.url
    }

    private var codeModeTaskID: String {
        "\(codeMode)|\(loopProjectRoot?.path ?? "")"
    }

    static func loopVisibleText(_ raw: String) -> String {
        raw.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("LOOP-CONTEXT-PERCENT ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Send

    private func handleSend() {
        // Synchronous re-entry guard: the Return key handler in
        // InputBarViewV2 and the Send button can both fire on a single
        // keypress. `@State` text-clearing is deferred by SwiftUI's
        // batching, so checking for empty text doesn't work — both
        // handlers see the same non-empty draft. This flag is set
        // synchronously and cleared when the send Task completes.
        guard !isSending else { return }
        let text = draftInput
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isSending = true

        // ZCode parity: intercept slash commands before sending as a
        // normal message. The handler may clear state, open pickers, or
        // show status feedback — in which case we don't call send().
        let result = viewModel.handleSlashCommand(text)
        if case .handled(let message) = result {
            if let message, !message.isEmpty {
                viewModel.statusLine = message
            }
            draftInput = ""
            isSending = false
            return
        }

        if codingLoop.ownsComposer {
            let outgoing: String
            if case .expandToMessage(let expanded) = result {
                outgoing = expanded
            } else {
                outgoing = text
            }
            let trimmed = outgoing.trimmingCharacters(in: .whitespacesAndNewlines)
            if codingLoop.phase == .running || codingLoop.hasLiveTurn {
                syncLoopBanner()
                isSending = false
                return
            }
            draftInput = ""
            let existingRoot = loopProjectRoot
            let composerModelID = viewModel.conversation.modelID ?? app.selectedModelID
            Task { @MainActor in
                defer { isSending = false }
                viewModel.postLoopUserPrompt(trimmed)
                let opening: LoopTranscriptMoment =
                    (codingLoop.phase == .awaitingConfirmation && trimmed.lowercased() == "continue")
                    ? .workerWorking
                    : .orchestratorWorking
                codingLoop.prepareVisibleTurn(composerModelID: composerModelID, moment: opening)
                if !codingLoop.isArmed {
                    let root: URL
                    if let existingRoot {
                        root = existingRoot
                    } else {
                        let fallback = FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("VibeCoder Projects/Default Workspace", isDirectory: true)
                        do {
                            try FileManager.default.createDirectory(
                                at: fallback,
                                withIntermediateDirectories: true)
                        } catch {
                            viewModel.statusLine = "Coding loop could not create a workspace."
                            codingLoop.finishVisibleTurn()
                            viewModel.postLoopOrchestratorReply("Coding loop could not create a workspace.")
                            return
                        }
                        root = fallback
                    }
                    let armed = await codingLoop.arm(app: app, projectRoot: root)
                    if !armed {
                        viewModel.statusLine = "Coding loop could not start."
                        codingLoop.finishVisibleTurn()
                        viewModel.postLoopOrchestratorReply("Coding loop could not start.")
                        return
                    }
                }
                if codingLoop.phase == .awaitingConfirmation,
                   trimmed.lowercased() == "continue" {
                    await codingLoop.confirm()
                } else {
                    await codingLoop.submit(trimmed)
                }
                let reply = codingLoop.finishVisibleTurn()
                viewModel.postLoopOrchestratorReply(
                    reply.isEmpty ? "Orchestrator finished without a reply." : reply)
            }
            return
        }

        if case .expandToMessage(let expanded) = result {
            draftInput = ""
            Task { @MainActor in
                let accepted = viewModel.send(expanded)
                if !accepted {
                    draftInput = text
                }
                isSending = false
            }
            return
        }

        // Clear draft only after we know send will run. Restore if send
        // rejects early (no model / hook deny) so user text is not lost.
        draftInput = ""

        // Defer to a fresh runloop tick. `viewModel.send` synchronously
        // mutates four @Published properties (isRunning, streamingContent,
        // statusLine, conversation) before kicking off the agent task.
        // Hitting Return inside `TextEditor` fires `.onKeyPress` during
        // SwiftUI's body update pass on macOS 14+ — mutating @Published
        // from there triggers "Publishing changes from within view
        // updates is not allowed." Bouncing through `Task { @MainActor }`
        // lands the prefix mutations on the next tick, after the current
        // body finishes. Same code path covers Send-button taps and
        // accessibility default-action invocations.
        Task { @MainActor in
            let accepted = viewModel.send(text)
            if !accepted {
                // Restore draft when send bailed without starting a turn.
                if self.draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.draftInput = text
                }
            }
            self.isSending = false
        }
    }

    // MARK: - Title-menu helpers

    /// Renders the conversation as plain markdown (S6 pure helper).
    private func renderMarkdown() -> String {
        ConversationMarkdownExport.render(
            conversation: viewModel.conversation,
            streamingContent: viewModel.streamingContent,
            streamingReasoning: viewModel.streamingReasoning
        )
    }

    /// Copies the rendered markdown to the system clipboard.
    private func copyMarkdownToClipboard() {
        let md = renderMarkdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        viewModel.statusLine = "Copied conversation Markdown (\(md.utf8.count) bytes)"
    }

    /// Presents an NSSavePanel and writes the rendered markdown to the
    /// selected URL. Surfaces write failures in the status line.
    private func exportMarkdownToFile() {
        let panel = NSSavePanel()
        panel.title = "Export conversation as Markdown"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = ConversationMarkdownExport.suggestedFilename(
            for: viewModel.conversation)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else {
            viewModel.statusLine = "Export cancelled"
            return
        }
        let md = renderMarkdown()
        do {
            try md.write(to: url, atomically: true, encoding: .utf8)
            viewModel.statusLine = "Exported Markdown → \(url.lastPathComponent)"
        } catch {
            viewModel.statusLine = "Export failed: \(error.localizedDescription)"
        }
    }

}



// MARK: - Orchestrator plan block

/// Collapsible card shown under a user prompt in two-model mode: the plan
/// the orchestrator model produced and handed to the worker. Collapsed by
/// default so it never crowds the transcript, expandable to read the full
/// handoff. Left-aligned and narrower than a message bubble — it reads as
/// a meta annotation on the turn, not a chat message.
private struct OrchestratorPlanView: View {
    let brief: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.Palette.accent)
                    Text("Orchestrator plan")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.Palette.secondary)
                    Text("· handed to worker")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.Palette.tertiary)
                    Spacer(minLength: 8)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.Palette.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)

            if expanded {
                Divider().opacity(0.4)
                ScrollView {
                    Text(brief)
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.Palette.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                }
                .frame(maxHeight: 300)
            }
        }
        .background(Theme.Palette.subtle.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.Palette.divider, lineWidth: 0.5)
        )
        // Fill the fluid transcript column (no hard 680/720 island).
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - QuestionCardMount

private struct PlanApprovalCardMount: View {
    @ObservedObject var coordinator: PlanApprovalCoordinator

    var body: some View {
        if let plan = coordinator.pendingPlan {
            VStack(alignment: .leading, spacing: 8) {
                Text(SwitchModeCardCopy.approve)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.Palette.activityVerb)
                Text(plan)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.Palette.secondary)
                    .lineLimit(8)
                Text(SwitchModeCardCopy.approveDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.tertiary)
                HStack(spacing: 8) {
                    Button("Stay in Plan") {
                        coordinator.resolve(approved: false)
                    }
                    .buttonStyle(.bordered)
                    Button(SwitchModeCardCopy.approve) {
                        coordinator.resolve(approved: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(12)
            .background(Theme.Palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityLabel("\(SwitchModeCardCopy.approve) · plan waiting")
        }
    }
}

// MARK: - Coding loop card

/// Chat banner. A live Blocked or waiting row wins over "working".
enum LoopChatStatusCopy {
    static let working = "Coding loop is working."
    static let blocked = "Coding loop is blocked."
    static let waitingForApproval = "Coding loop is waiting for approval."
    static let ready = "Coding loop ready. The next message is the task."
    static let parked = "Coding loop has unfinished tasks. Send continue, or send a new problem."

    static func line(phase: CodingLoopPhase, icon: LoopIconStatus, liveRow: String?) -> String? {
        if liveRow == "Blocked" { return blocked }
        if liveRow == LoopLiveTurnCopy.waitingForApproval { return waitingForApproval }
        switch phase {
        case .running:
            return working
        case .awaitingTask:
            if icon == .blocked { return blocked }
            return ready
        case .awaitingConfirmation:
            return parked
        case .idle, .stopped:
            return nil
        }
    }
}

/// Corner label. "Loop on · blocked" only when the loaded handoff has a blocked task.
enum LoopCardStatusCopy {
    static func icon(proposed: LoopIconStatus, blockedCount: Int, hasOpenWork: Bool) -> LoopIconStatus {
        if proposed == .blocked && blockedCount == 0 {
            return hasOpenWork ? .running : .idle
        }
        return proposed
    }
}

private struct LoopProgressCard: View {
    let projectRoot: URL?
    let status: LoopIconStatus
    @State private var document: HandoffDocument?

    private var displayedStatus: LoopIconStatus {
        LoopCardStatusCopy.icon(
            proposed: status,
            blockedCount: document?.blockedCount ?? 0,
            hasOpenWork: document?.tasks.contains {
                $0.status == .inProgress || $0.status == .open
            } ?? false)
    }

    private var statusLabel: String {
        switch displayedStatus {
        case .off: return "Loop off"
        case .idle: return "Loop on · idle"
        case .running: return "Loop on · running"
        case .rotated: return "Loop on · rotated"
        case .blocked: return "Loop on · blocked"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(statusLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.primary)
                Spacer(minLength: 8)
                progressCount
            }
            progressPortion
            taskList
        }
        .padding(10)
        .frame(width: 280, alignment: .leading)
        .background(Theme.Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.Palette.divider, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .task(id: projectRoot?.path ?? "") {
            while !Task.isCancelled {
                reload()
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        .onChange(of: status) { _, _ in
            reload()
        }
    }

    @ViewBuilder
    private var progressCount: some View {
        if let document, document.totalCount > 0 {
            Text("\(document.completedCount) done · \(document.blockedCount) blocked")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.secondary)
        }
    }

    /// Filled portion of tasks done. An in-progress task fills half a step while the worker runs.
    @ViewBuilder
    private var progressPortion: some View {
        let total = document?.totalCount ?? 0
        let done = document?.completedCount ?? 0
        let active = document?.tasks.filter { $0.status == .inProgress }.count ?? 0
        if total > 0 {
            let fraction = min(
                1,
                CGFloat(done) / CGFloat(total) + (active > 0 ? 0.5 / CGFloat(total) : 0))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.Palette.divider)
                    Capsule()
                        .fill(Theme.Palette.accent)
                        .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
                }
            }
            .frame(height: 6)
            .accessibilityLabel("\(done) of \(total) filled")
        }
    }

    @ViewBuilder
    private var taskList: some View {
        if let document, !document.tasks.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(document.cardLines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if line.linedOut {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(Theme.Palette.secondary)
                            }
                            Text(line.title)
                                .font(.system(size: 12))
                                .foregroundStyle(line.linedOut ? Theme.Palette.secondary : Theme.Palette.primary)
                                .strikethrough(line.linedOut, color: Theme.Palette.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.leading, line.isSubitem ? 14 : 0)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    private func reload() {
        guard let projectRoot else {
            document = nil
            return
        }
        let url = projectRoot.appendingPathComponent(".loop/handoff.md")
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else {
            document = nil
            return
        }
        document = HandoffDocument.parse(text)
    }

    private var accessibilityText: String {
        guard let document, document.totalCount > 0 else { return statusLabel }
        let lines = document.cardLines.map(\.title).joined(separator: ", ")
        return "\(statusLabel). \(document.completedCount) done. \(document.blockedCount) blocked. \(lines)"
    }
}

@MainActor
private final class CodingLoopHost: ObservableObject {
    @Published private(set) var phase: CodingLoopPhase = .idle
    @Published private(set) var mode = LoopSessionMode()
    @Published private(set) var iconStatus: LoopIconStatus = .off
    @Published private(set) var liveMoment: LoopTranscriptMoment?
    @Published private(set) var liveText: String = ""
    @Published private(set) var liveGeneration: Int = 0
    private var loop: ProductCodingLoop?
    @Published private(set) var armedFolder: URL?
    private let liveBox = LoopLiveBox()
    private let blockedPing = LoopIconPing()
    private let modelBox = ComposerModelBox()

    var isArmed: Bool { loop != nil }

    var hasLiveTurn: Bool { liveMoment != nil }

    var ownsComposer: Bool {
        mode.routesToOrchestrator
    }

    func noteComposerModel(_ id: String?) {
        modelBox.set(id)
    }

    func prepareVisibleTurn(composerModelID: String?, moment: LoopTranscriptMoment) {
        modelBox.set(composerModelID)
        liveBox.show(moment, text: "")
        liveMoment = moment
        liveText = ""
        liveGeneration += 1
    }

    func pullLive() {
        let snap = liveBox.snapshot()
        if snap.moment != liveMoment { liveMoment = snap.moment }
        if snap.text != liveText { liveText = snap.text }
    }

    /// Drains the settled live turn and returns its visible reply.
    /// `@discardableResult`: the drain (side effect) is sometimes all the
    /// caller wants (e.g. aborting a loop arm keeps the box clean).
    @discardableResult
    func finishVisibleTurn() -> String {
        let raw = liveBox.drainSettled()
        liveMoment = nil
        liveText = ""
        return Self.visibleReply(raw)
    }

    func applyCodeMode(
        _ codeMode: Bool,
        app: AppViewModel,
        projectRoot: URL?,
        composerModelID: String?
    ) async {
        modelBox.set(composerModelID)
        if codeMode != mode.routesToOrchestrator {
            mode.toggle()
        }
        if mode.routesToOrchestrator, let projectRoot {
            _ = await arm(app: app, projectRoot: projectRoot)
        }
        await refreshIconStatus()
    }

    func arm(app: AppViewModel, projectRoot: URL) async -> Bool {
        guard armedFolder != projectRoot else { return loop != nil }
        armedFolder = projectRoot
        let root = projectRoot
        let live = liveBox
        let models = modelBox
        let model = await Self.resolveModel(app: app, composerModelID: models.get())
        let name = model?.displayName ?? "loaded"
        let driver = CallbackLoopDriver(modelName: name) { prompt in
            await Self.runTurn(
                app: app,
                projectRoot: root,
                prompt: prompt,
                role: LoopTurnRole.worker,
                composerModelID: models.get(),
                live: live,
                moment: .workerWorking)
        }
        let planner = LoopPlanner { problem in
            let raw = await Self.runTurn(
                app: app,
                projectRoot: root,
                prompt: Self.dissectPrompt(problem, path: root.path),
                role: LoopTurnRole.orchestrator,
                composerModelID: models.get(),
                live: live,
                moment: .orchestratorWorking)
            let tasks = HandoffDocument.tasks(
                fromPlannerOutput: raw,
                fallbackProblem: problem,
                fallbackPath: root.path)
            let plan = tasks.map { "\($0.id)  \($0.goal)" }.joined(separator: "\n")
            live.show(.handingToWorker, text: plan.isEmpty ? raw : plan)
            try? await Task.sleep(nanoseconds: 450_000_000)
            return tasks
        }
        var armed = false
        do {
            let created = try ProductCodingLoop(
                projectRoot: root,
                driver: driver,
                planner: planner,
                verifier: ShellLoopVerifier(),
                modelName: name)
            let ping = blockedPing
            await created.setBlockedRefresh { ping.ping() }
            loop = created
            try await created.setup()
            phase = await created.phase
            armed = true
        } catch {
            loop = nil
            armedFolder = nil
            phase = .idle
            armed = false
        }
        await refreshIconStatus()
        return armed
    }

    /// One click. Turning the mode on arms once for this project. Turning
    /// it off stops routing. Loop files already on disk stay there.
    func toggle(app: AppViewModel, projectRoot: URL?, composerModelID: String? = nil) async {
        if let composerModelID {
            modelBox.set(composerModelID)
        }
        mode.toggle()
        if mode.routesToOrchestrator, let projectRoot {
            _ = await arm(app: app, projectRoot: projectRoot)
        }
        await refreshIconStatus()
    }

    func submit(_ problem: String) async {
        phase = .running
        // Do not read the loop icon yet. The previous handoff can still be blocked
        // while this run's task is only in_progress.
        if mode.enabled {
            iconStatus = .running
        }
        try? await loop?.submit(problem: problem)
        await refreshIconStatus()
        phase = await loop?.phase ?? .idle
    }

    func confirm() async {
        phase = .running
        if mode.enabled {
            iconStatus = .running
        }
        try? await loop?.confirmParked()
        await refreshIconStatus()
        phase = await loop?.phase ?? .idle
    }

    /// The loop persisted a block. Refresh once the actor can report the new icon.
    func refreshIconIfBlockedPing() async {
        guard blockedPing.take() else { return }
        await refreshIconStatus()
    }

    private func refreshIconStatus() async {
        if let loop {
            iconStatus = await loop.iconStatus(mode: mode)
        } else {
            iconStatus = mode.routesToOrchestrator ? .idle : .off
        }
    }

    private static func dissectPrompt(_ problem: String, path: String) -> String {
        ProductCodingLoop.orchestratorPrompt(problem: problem, path: path)
    }

    private static func visibleReply(_ raw: String) -> String {
        ChatView.loopVisibleText(raw)
    }

    /// The composer picker. Loop turns do not consult two-model roles.
    private static func resolveModel(app: AppViewModel, composerModelID: String?) async -> ModelDescriptor? {
        let preferred = composerModelID ?? app.selectedModelID
        guard let preferred, !preferred.isEmpty else { return nil }
        if let cached = app.availableModels.first(where: { $0.id == preferred }) {
            return cached
        }
        let models = (try? await app.currentBackend().listModels()) ?? []
        return models.first { $0.id == preferred }
    }

    private static func runTurn(
        app: AppViewModel,
        projectRoot: URL,
        prompt: String,
        role: LoopTurnRole,
        composerModelID: String?,
        live: LoopLiveBox,
        moment: LoopTranscriptMoment
    ) async -> String {
        live.show(moment, text: "")
        guard let model = await resolveModel(app: app, composerModelID: composerModelID) else {
            let blocked = "BLOCKED no model loaded"
            if moment == .workerWorking {
                live.appendSettled(blocked)
            }
            return blocked
        }
        let mode = app.executionMode
        var projectRoots = [projectRoot]
        if let opened = app.openedProject?.url {
            projectRoots.append(opened)
        }
        let resolvedSafeMode: SafeModeConfig? = mode.enablesSafeMode
            ? app.settings.safeModeConfig(projectRoots: projectRoots)
            : nil
        let patchReviewer: PatchReviewer? = mode.enablesPatchReview
            ? app.patchReviewCoordinator.makeReviewer()
            : nil
        let questionReviewer = app.userQuestionCoordinator.makeReviewer()
        let planApprovalReviewer = app.planApprovalCoordinator.makeReviewer()
        let shellApprover = app.shellApprovalCoordinatorService.makeCoordinator()
        var (config, sampling, _) = await AgentRunBootstrap.prepareChatRun(
            workerModel: model,
            settings: app.settings,
            store: ModelSettingsStore.shared,
            xcodeMCPLive: app.xcodeMCPLive,
            headless: false,
            safeMode: resolvedSafeMode,
            patchReviewer: patchReviewer,
            userQuestionReviewer: questionReviewer,
            planApprovalReviewer: planApprovalReviewer,
            shellApprovalCoordinator: shellApprover,
            orchestratorBrief: nil,
            thinking: nil,
            samplingOverride: nil,
            executionMode: mode)
        config = LoopHeadlessTurn.apply(to: config, role: role)
        let backend = app.currentBackend()
        let definition = AgentDefinition(
            backend: backend,
            model: model,
            loopConfig: config,
            sampling: sampling,
            displayName: model.displayName)
        let session = AgentSession(definition: definition)
        let box = TextBox()
        do {
            _ = try await session.execute(
                userMessage: prompt,
                conversation: Conversation(projectRoot: projectRoot)
            ) { event in
                if case .textDelta(let delta) = event {
                    box.add(delta)
                    live.show(moment, text: box.value)
                } else if case .assistantMessage(let message) = event, box.isEmpty {
                    box.add(message.content)
                    live.show(moment, text: box.value)
                } else if case .usage(let promptTokens, _) = event {
                    box.setPromptTokens(promptTokens)
                } else if case .toolResult(_, let result) = event,
                          result.isError || LoopWorkerReport.isBlocked(result.content) {
                    if !box.isEmpty && !box.value.hasSuffix("\n") {
                        box.add("\n")
                    }
                    box.add(result.content)
                    if !result.content.hasSuffix("\n") {
                        box.add("\n")
                    }
                    live.show(moment, text: box.value)
                }
            }
        } catch {
            box.add(error.localizedDescription)
        }
        var text = box.value
        if let promptTokens = box.promptTokens,
           let percent = ProductCodingLoop.contextPercent(
            promptTokens: promptTokens,
            advertisedContextLength: model.contextLength) {
            if !text.isEmpty && !text.hasSuffix("\n") {
                text += "\n"
            }
            text += ProductCodingLoop.contextMeterLine(percent: percent) + "\n"
        }
        if text.isEmpty { text = "BLOCKED no model loaded" }
        if moment == .workerWorking {
            live.appendSettled(text)
        }
        return text
    }
}

private enum LoopTranscriptMoment: Equatable, Sendable {
    case orchestratorWorking
    case handingToWorker
    case workerWorking

    var isWorker: Bool { self == .workerWorking }

    var isWorkingMoment: Bool {
        self == .orchestratorWorking || self == .workerWorking
    }
}

enum LoopLiveTurnCopy {
    static let waitingForApproval = "waiting-for-approval"
    static let visibleLineCap = 12
    static let visibleCharCap = 800

    /// Tail shown on the mid-chat card. Settled replies stay on `drainSettled`.
    static func visibleLiveText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var lines = trimmed.components(separatedBy: "\n")
        var truncated = false
        if lines.count > visibleLineCap {
            lines = Array(lines.suffix(visibleLineCap))
            truncated = true
        }
        var body = lines.joined(separator: "\n")
        if body.count > visibleCharCap {
            body = String(body.suffix(visibleCharCap))
            truncated = true
        }
        guard truncated else { return body }
        return "…" + body
    }

    static func approvalPending(shell: Bool, patch: Bool, plan: Bool, question: Bool) -> Bool {
        shell || patch || plan || question
    }

    static func statusLine(isWorker: Bool, text: String, approvalPending: Bool) -> String? {
        if LoopWorkerReport.isBlocked(text) { return "Blocked" }
        if approvalPending { return waitingForApproval }
        if isWorker { return "Working" }
        return nil
    }

    static func animates(isWorkingMoment: Bool, text: String, approvalPending: Bool) -> Bool {
        if LoopWorkerReport.isBlocked(text) || approvalPending { return false }
        return isWorkingMoment
    }
}

private final class ComposerModelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?

    func set(_ id: String?) {
        lock.lock()
        self.id = id
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return id
    }
}

private final class LoopIconPing: @unchecked Sendable {
    private let lock = NSLock()
    private var flagged = false

    func ping() {
        lock.lock()
        flagged = true
        lock.unlock()
    }

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let value = flagged
        flagged = false
        return value
    }
}

private final class LoopLiveBox: @unchecked Sendable {
    private let lock = NSLock()
    private var moment: LoopTranscriptMoment?
    private var text: String = ""
    private var settled: [String] = []

    func show(_ moment: LoopTranscriptMoment, text: String) {
        lock.lock()
        self.moment = moment
        self.text = text
        lock.unlock()
    }

    func snapshot() -> (moment: LoopTranscriptMoment?, text: String) {
        lock.lock()
        defer { lock.unlock() }
        return (moment, text)
    }

    func appendSettled(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        settled.append(trimmed)
        lock.unlock()
    }

    func drainSettled() -> String {
        lock.lock()
        let joined = settled.joined(separator: "\n\n")
        settled.removeAll()
        moment = nil
        text = ""
        lock.unlock()
        return joined
    }
}

private struct LoopLiveTurnRow: View {
    let moment: LoopTranscriptMoment
    let text: String
    @ObservedObject var shell: ShellApprovalCoordinatorService
    @ObservedObject var patch: PatchReviewCoordinator
    @ObservedObject var plan: PlanApprovalCoordinator
    @ObservedObject var question: UserQuestionCoordinator

    private var title: String {
        switch moment {
        case .orchestratorWorking: return "Orchestrator"
        case .handingToWorker: return "Handing the task to the worker"
        case .workerWorking: return "Worker"
        }
    }

    private var approvalPending: Bool {
        LoopLiveTurnCopy.approvalPending(
            shell: shell.pending != nil || shell.queuedCount > 0,
            patch: patch.pendingBatch != nil || patch.queuedCount > 0,
            plan: plan.pendingPlan != nil,
            question: question.pendingQuestion != nil)
    }

    private var showsBlock: Bool {
        LoopWorkerReport.isBlocked(text)
    }

    private var statusLine: String? {
        LoopLiveTurnCopy.statusLine(
            isWorker: moment.isWorker,
            text: text,
            approvalPending: approvalPending)
    }

    private var animates: Bool {
        if showsBlock { return false }
        return LoopLiveTurnCopy.animates(
            isWorkingMoment: moment.isWorkingMoment,
            text: text,
            approvalPending: approvalPending)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animates)) { context in
                let speed = moment == .workerWorking ? 6.0 : 2.8
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { index in
                        let wave = animates ? sin(t * speed + Double(index) * 0.9) : 0
                        Circle()
                            .fill(Theme.Palette.accent)
                            .frame(width: moment == .workerWorking ? 8 : 6, height: moment == .workerWorking ? 8 : 6)
                            .offset(y: CGFloat(wave) * (moment == .workerWorking ? -5 : -2))
                            .opacity(animates ? 0.35 + 0.65 * (wave + 1) / 2 : 0.9)
                    }
                }
                .frame(width: 32, height: 18)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.accent)
                if let statusLine {
                    Text(statusLine)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.Palette.secondary)
                }
                if !text.isEmpty {
                    Text(LoopLiveTurnCopy.visibleLiveText(text))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.Palette.primary)
                        .textSelection(.enabled)
                        .lineLimit(LoopLiveTurnCopy.visibleLineCap)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityLabel(statusLine.map { "\(title). \($0)" } ?? title)
    }
}

private final class TextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    private var reportedPromptTokens: Int?

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var promptTokens: Int? {
        lock.lock()
        defer { lock.unlock() }
        return reportedPromptTokens
    }

    func setPromptTokens(_ count: Int) {
        lock.lock()
        reportedPromptTokens = count
        lock.unlock()
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage.isEmpty
    }

    func add(_ text: String) {
        lock.lock()
        storage += text
        lock.unlock()
    }
}

private struct QuestionCardMount: View {
    @ObservedObject var coordinator: UserQuestionCoordinator

    var body: some View {
        if let question = coordinator.pendingQuestion {
            QuestionCardView(
                question: question,
                queuedCount: coordinator.queuedCount
            ) { answer in
                coordinator.resolve(answer: answer)
            }
        }
    }
}
