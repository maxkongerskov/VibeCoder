//
//  CompactBoundaryTests.swift
//
//  Regression tests for manual /compact boundary placement.
//
//  The bug (2026-12-26 audit, P1): `handleCompact` looked up the fresh-UUID
//  summary message in the original transcript, never found it, and fell to a
//  fallback that appended the summary at the END — so
//  `Conversation.activeMessages` (model context) collapsed to a single
//  summary message, silently discarding the recent tail the compactor
//  promised to keep.
//
//  The fix pins the boundary identity-based: the first compacted message
//  whose id exists in the original transcript (`Conversation
//  .applyManualCompactionBoundary`). These tests pin both compaction paths.
//

import XCTest
import AgentCore
@testable import VibeCoderApp

@MainActor
final class CompactBoundaryTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // /compact persists via ChatViewModel → ConversationStore.shared.
        // Sandbox it: never write into the user's real conversations dir.
        isolateConversationStore()
    }

    override func tearDown() {
        restoreConversationStore()
        super.tearDown()
    }

    // MARK: - Manual /compact through the view model (summary path)
    func testManualCompactKeepsRecentTailInModelContext() async throws {
        let app = AppViewModel()
        var convo = Conversation()
        // 12 alternating messages: safeCutIndex lands the cut on the user
        // message at index 6 — older prefix [0..<6], recent tail [6..<12].
        for i in 0..<12 {
            convo.messages.append(ChatMessage(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                content: "Message \(i) — turn \(i / 2) context. "
                    + String(repeating: "detail ", count: 40)))
        }
        let originalIDs = convo.messages.map(\.id)
        let vm = ChatViewModel(conversation: convo, app: app)

        _ = vm.handleSlashCommand("/compact")

        // The rewrite runs in a spawned MainActor task; poll for completion.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if vm.statusLine.contains("Compacted —") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(
            vm.statusLine.contains("Compacted —"),
            "compaction did not complete; statusLine: \(vm.statusLine)")

        // Boundary must exist and sit BEFORE the recent tail — not at the end.
        let boundaryID = try XCTUnwrap(
            vm.conversation.compactionBoundaryMessageId,
            "manual /compact must set a compaction boundary")
        let messages = vm.conversation.messages
        let boundaryIndex = try XCTUnwrap(
            messages.firstIndex(where: { $0.id == boundaryID }))
        XCTAssertLessThan(
            boundaryIndex, messages.count - 1,
            "boundary must sit before the recent tail, not at the transcript end")
        XCTAssertTrue(
            messages[boundaryIndex].content.hasPrefix("[Compacted:"),
            "boundary message must be the inserted summary marker")

        // UI keeps everything: 12 originals + 1 inserted summary.
        XCTAssertEqual(messages.count, originalIDs.count + 1)
        XCTAssertEqual(
            Set(messages.map(\.id)),
            Set(originalIDs).union([boundaryID]),
            "no original message may be removed from the visible transcript")

        // Model context = summary + the kept recent tail (last 6 originals),
        // not just the summary.
        let active = vm.conversation.activeMessages
        XCTAssertEqual(active.count, 7, "expected summary + 6 kept messages")
        let activeIDs = Set(active.map(\.id))
        XCTAssertTrue(
            originalIDs.suffix(6).allSatisfy { activeIDs.contains($0) },
            "the kept recent tail must stay in model context")
        XCTAssertFalse(
            originalIDs.prefix(6).contains { activeIDs.contains($0) },
            "the compacted prefix must be excluded from model context")
    }

    // MARK: - /undo after manual /compact (Wave C2 restore)

    func testUndoAfterManualCompactRestoresPreCompactTranscript() async throws {
        let app = AppViewModel()
        var convo = Conversation()
        for i in 0..<12 {
            convo.messages.append(ChatMessage(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                content: "Message \(i) — turn \(i / 2) context. "
                    + String(repeating: "detail ", count: 40)))
        }
        let originalIDs = convo.messages.map(\.id)
        let vm = ChatViewModel(conversation: convo, app: app)

        // Compact, wait for the rewrite to land.
        _ = vm.handleSlashCommand("/compact")
        try await waitForStatusLine(vm, containing: "Compacted —")
        XCTAssertNotNil(vm.conversation.compactionBoundaryMessageId)

        // /undo must restore the pre-compact transcript exactly.
        _ = vm.handleSlashCommand("/undo")
        try await waitForStatusLine(vm, containing: "Undid last send")
        XCTAssertNil(
            vm.conversation.compactionBoundaryMessageId,
            "/undo must clear the compaction boundary")
        XCTAssertEqual(
            vm.conversation.messages.map(\.id), originalIDs,
            "/undo must restore the exact pre-compact message list")
        XCTAssertEqual(
            vm.conversation.activeMessages.count, 12,
            "restored conversation must have full model context again")
    }

    /// Poll the status line until it contains `containing` (the /compact and
    /// /undo handlers run their work in spawned MainActor tasks).
    private func waitForStatusLine(
        _ vm: ChatViewModel, containing: String
    ) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if vm.statusLine.contains(containing) { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail(
            "status line never contained '\(containing)'; last: \(vm.statusLine)")
    }


    func testApplyBoundaryKeepsIDPreservingElisionOutput() {
        var convo = Conversation()
        for i in 0..<10 {
            convo.messages.append(ChatMessage(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                content: "elided message \(i)"))
        }
        let originalIDs = convo.messages.map(\.id)

        // Elision fallback shape: same IDs, content trimmed in place
        // (ChatLoop.compactHistory mutates content, never identity).
        let elided = convo.messages.map { msg in
            ChatMessage(id: msg.id, role: msg.role, content: String(msg.content.prefix(7)))
        }

        let summary = convo.applyManualCompactionBoundary(
            compacted: elided,
            summaryText: "elision summary")

        // Boundary is the inserted summary at index 0 (first kept message is
        // the original first message) — nothing may drop out of model context.
        XCTAssertEqual(summary.content, "[Compacted: elision summary]")
        XCTAssertEqual(convo.compactionBoundaryMessageId, summary.id)
        XCTAssertEqual(convo.messages.count, 11)
        XCTAssertEqual(
            Set(convo.activeMessages.map(\.id)),
            Set(originalIDs).union([summary.id]),
            "ID-preserving compaction must keep every message in model context")
    }

    // MARK: - Boundary placement (summary path: fresh-UUID summary head)

    func testApplyBoundaryHandlesFreshSummaryHead() throws {
        var convo = Conversation()
        for i in 0..<10 {
            convo.messages.append(ChatMessage(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                content: "summary-path message \(i)"))
        }
        let originalIDs = convo.messages.map(\.id)

        // SemanticCompactor output shape: fresh-UUID summary + kept originals.
        let compacted = [ChatMessage(role: .user, content: "fresh summary")]
            + convo.messages.suffix(4)

        let summary = convo.applyManualCompactionBoundary(
            compacted: compacted,
            summaryText: "fresh summary")

        // The boundary must be found BEFORE the kept tail (identity match on
        // the first kept original), never fall to the end.
        let boundaryIndex = try XCTUnwrap(
            convo.messages.firstIndex(where: { $0.id == summary.id }))
        XCTAssertLessThan(
            boundaryIndex, convo.messages.count - 1,
            "boundary must sit before the kept tail, not at the end")
        XCTAssertEqual(convo.activeMessages.count, 5, "summary + 4 kept originals")
        let activeIDs = Set(convo.activeMessages.map(\.id))
        XCTAssertTrue(
            originalIDs.suffix(4).allSatisfy { activeIDs.contains($0) },
            "kept originals must stay in model context")
        XCTAssertFalse(
            originalIDs.prefix(6).contains { activeIDs.contains($0) },
            "compacted prefix must be excluded")
    }
}
