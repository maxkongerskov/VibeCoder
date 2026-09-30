//
//  PatchReviewInThreadTests.swift
//
//  Composer-row Apply/Reject + faded receipt bound to PatchReviewCoordinator.
//  Same coordinator — no covering sheet.
//

import XCTest
import AgentCore
@testable import VibeCoderApp

@MainActor
final class PatchReviewInThreadTests: XCTestCase {

    func testWantsToHeaderIsHumanNotSheetTitle() {
        XCTAssertEqual(PatchReviewCopy.wantsToHeader, "VibeCoder wants to apply a patch")
        XCTAssertEqual(PatchReviewCopy.apply, "Apply")
        XCTAssertEqual(PatchReviewCopy.rejectAll, "Reject all")
        XCTAssertEqual(PatchReviewCopy.alwaysFolder, "Always allow folder")
        XCTAssertEqual(PatchReviewCopy.settledStatus(.acceptAll, alwaysAllowFolder: false), "Applied")
        XCTAssertEqual(PatchReviewCopy.settledStatus(.rejectAll, alwaysAllowFolder: false), "Rejected")
        XCTAssertEqual(
            PatchReviewCopy.settledStatus(.acceptAll, alwaysAllowFolder: true),
            "Always allowed folder"
        )
        XCTAssertEqual(
            PatchReviewCopy.settledStatus(.partial(acceptedFileIDs: [UUID()]), alwaysAllowFolder: false),
            "Applied 1 file"
        )
        XCTAssertEqual(PatchReviewCopy.positionLabel(index: 0, count: 2), "1 of 2")
        XCTAssertNil(PatchReviewCopy.positionLabel(index: 0, count: 1))
    }

    func testReviewThenResolveFadesReceipt() async {
        let coord = PatchReviewCoordinator()
        let preview = PatchPreview(
            path: "Sources/Hello.swift",
            originalContent: "a",
            updatedContent: "b",
            hunks: []
        )

        async let decision = coord.review([preview])
        await Task.yield()
        await Task.yield()
        XCTAssertNotNil(coord.pendingBatch)
        XCTAssertEqual(coord.receipts.count, 1)
        XCTAssertFalse(coord.receipts[0].isSettled)
        XCTAssertEqual(coord.receipts[0].paths, ["Sources/Hello.swift"])

        coord.resolve(.acceptAll)
        let settled = await decision
        XCTAssertEqual(settled, .acceptAll)
        XCTAssertNil(coord.pendingBatch)
        XCTAssertEqual(coord.receipts.count, 1)
        XCTAssertTrue(coord.receipts[0].isSettled)
        XCTAssertEqual(coord.receipts[0].decision, .acceptAll)
        XCTAssertEqual(
            PatchReviewCopy.settledStatus(.acceptAll, alwaysAllowFolder: false),
            "Applied"
        )
    }

    func testCancelDrainsQueuedBatch() async {
        let coord = PatchReviewCoordinator()
        let p1 = [PatchPreview(path: "A.swift", originalContent: "a", updatedContent: "b", hunks: [])]
        let p2 = [PatchPreview(path: "B.swift", originalContent: "c", updatedContent: "d", hunks: [])]

        async let first = coord.review(p1)
        await Task.yield()
        async let second = coord.review(p2)
        await Task.yield()
        XCTAssertEqual(coord.queuedCount, 1)
        XCTAssertNotNil(coord.pendingBatch)

        coord.rejectIfStillPending()
        let d1 = await first
        let d2 = await second
        XCTAssertEqual(d1, .rejectAll)
        XCTAssertEqual(d2, .rejectAll)
        XCTAssertEqual(coord.queuedCount, 0)
        XCTAssertNil(coord.pendingBatch)
    }

    func testChatViewDoesNotMountCoveringSheet() throws {
        let chat = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/ChatView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            chat.contains("PatchReviewSheetMount"),
            "Ask-mode patch covers the work if a sheet is mounted"
        )
        XCTAssertFalse(chat.contains("PatchReviewSheetV2("))
        XCTAssertTrue(chat.contains("PatchReviewReceiptList"), chat)

        let root = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/RootView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            root.contains("PatchReviewSheetV2("),
            "Debug patch review must not remount a covering sheet"
        )
        XCTAssertTrue(root.contains("presentDebugSample"), root)
    }

    func testPresentDebugSampleTakesOverComposer() async {
        let coord = PatchReviewCoordinator()
        coord.presentDebugSample()
        let deadline = Date().addingTimeInterval(1)
        while coord.pendingBatch == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(coord.pendingBatch?.previews.first?.path, "debug/sample.swift")
        coord.rejectIfStillPending()
        XCTAssertNil(coord.pendingBatch)
    }

    func testComposerTakesOverSendRow() throws {
        let src = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/InputBarViewV2.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(src.contains("PatchReviewComposerPanel"), src)
        XCTAssertTrue(src.contains("PatchReviewDecisionRow"), src)
        XCTAssertTrue(src.contains("composer-no-model") || src.contains("selectModelFirst"), src)

        let thread = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/PatchReviewInThread.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(thread.contains("composer-patch-apply"), thread)
        XCTAssertTrue(thread.contains("composer-patch-reject"), thread)
        XCTAssertTrue(thread.contains("maxHeight: 280") || thread.contains("maxHeight: 160"), "diff must scroll, never truncate")
        XCTAssertTrue(thread.contains("opacity(settled ? 0.7 : 1)"), thread)
    }

    func testSelectModelFirstIsVisibleCopy() {
        XCTAssertEqual(EmptyChatCopy.selectModelFirst, "Select a model first")
        XCTAssertFalse(
            ComposerSendGate.sendEnabled(hasDraft: true, hasModel: false, isRunning: false)
        )
    }

    func testProductClaimsDoNotDescribeCoveringPatchSheet() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let architecture = try String(
            contentsOf: repo.appendingPathComponent("ARCHITECTURE.md"),
            encoding: .utf8
        )
        XCTAssertFalse(
            architecture.contains("**Patch review sheet.**"),
            "ARCHITECTURE §4.4 must not claim a covering patch review sheet"
        )
        XCTAssertTrue(
            architecture.contains("In-thread patch review (composer)"),
            architecture
        )

        let uiDesign = try String(
            contentsOf: repo.appendingPathComponent("UI_DESIGN.md"),
            encoding: .utf8
        )
        XCTAssertFalse(
            uiDesign.contains("Debug **Review patch** sheet may still exist"),
            "UI_DESIGN must not say the debug menu remounts a covering patch sheet"
        )
        XCTAssertFalse(
            uiDesign.contains("| Patch sheet |"),
            "UI_DESIGN layout table must not keep a covering patch sheet size"
        )
        XCTAssertFalse(
            uiDesign.contains("patch sheet"),
            "UI_DESIGN must not name a covering patch sheet"
        )
        XCTAssertTrue(uiDesign.contains("presentDebugSample"), uiDesign)
        XCTAssertTrue(uiDesign.contains("Composer patch row"), uiDesign)
    }
}
