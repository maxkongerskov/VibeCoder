//
//  ShellApprovalInThreadTests.swift
//
//  Composer-row Allow/Deny/Always + faded receipt bound to AgentEvent.
//  Same ShellApprovalCoordinatorService — no covering sheet.
//

import XCTest
import AgentCore
@testable import VibeCoderApp

@MainActor
final class ShellApprovalInThreadTests: XCTestCase {

    override func setUp() {
        super.setUp()
        isolateConversationStore()   // never persist into the real store
    }

    override func tearDown() {
        restoreConversationStore()
        super.tearDown()
    }

    func testWantsToHeaderIsHumanNotWireName() {
        XCTAssertEqual(
            ShellApprovalCopy.wantsToHeader(toolName: "run_shell"),
            "VibeCoder wants to run a command"
        )
        XCTAssertEqual(
            ShellApprovalCopy.wantsToHeader(toolName: "run_shell_command"),
            "VibeCoder wants to run a command"
        )
        XCTAssertEqual(
            ShellApprovalCopy.actionPhrase(toolName: "task"),
            "run a subagent"
        )
        let mcp = ShellApprovalCopy.wantsToHeader(toolName: "ogb__computer_batch")
        XCTAssertTrue(mcp.contains("VibeCoder wants to"))
        XCTAssertFalse(mcp.contains("mcp__"))
        XCTAssertFalse(mcp.contains("ogb__computer_batch"))
        XCTAssertFalse(mcp.localizedCaseInsensitiveContains("allow mcp tool"))
        XCTAssertEqual(ShellApprovalCopy.allow, "Allow")
        XCTAssertEqual(ShellApprovalCopy.deny, "Deny")
        XCTAssertEqual(ShellApprovalCopy.always, "Always")
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.once), "Allowed")
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.always), "Always allowed")
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.deny), "Denied")
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.never), "Never allowed")
        XCTAssertEqual(ShellApprovalCopy.positionLabel(index: 0, count: 2), "1 of 2")
        XCTAssertNil(ShellApprovalCopy.positionLabel(index: 0, count: 1))
    }

    func testScheduleConfirmCardFamilyCopy() {
        XCTAssertTrue(ShellApprovalCopy.isConfirmCardFamily(toolName: "cron_create"))
        XCTAssertTrue(ShellApprovalCopy.isConfirmCardFamily(toolName: "cron_update"))
        XCTAssertTrue(ShellApprovalCopy.isConfirmCardFamily(toolName: "cron_delete"))
        XCTAssertFalse(ShellApprovalCopy.isConfirmCardFamily(toolName: "cron_list"))
        XCTAssertFalse(ShellApprovalCopy.isConfirmCardFamily(toolName: "run_shell"))

        XCTAssertEqual(
            ShellApprovalCopy.wantsToHeader(toolName: "cron_create"),
            "VibeCoder wants to schedule a task"
        )
        XCTAssertEqual(
            ShellApprovalCopy.actionPhrase(toolName: "cron_update"),
            "update a schedule"
        )
        XCTAssertEqual(
            ShellApprovalCopy.actionPhrase(toolName: "cron_delete"),
            "delete a schedule"
        )
        XCTAssertFalse(
            ShellApprovalCopy.wantsToHeader(toolName: "cron_create")
                .localizedCaseInsensitiveContains("cron_create")
        )

        XCTAssertEqual(
            ShellApprovalCopy.settledStatus(.once, toolName: "cron_create"),
            "Scheduled"
        )
        XCTAssertEqual(
            ShellApprovalCopy.settledStatus(.always, toolName: "cron_update"),
            "Schedule updated"
        )
        XCTAssertEqual(
            ShellApprovalCopy.settledStatus(.once, toolName: "cron_delete"),
            "Schedule deleted"
        )
        XCTAssertEqual(
            ShellApprovalCopy.settledStatus(.deny, toolName: "cron_create"),
            "Denied"
        )
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.once), "Allowed")
        XCTAssertEqual(
            ShellApprovalCopy.detailAccessibilityLabel(toolName: "cron_create"),
            "Schedule details"
        )
        XCTAssertEqual(
            ShellApprovalCopy.detailAccessibilityLabel(toolName: "run_shell"),
            "Command details"
        )
    }

    func testScheduleConfirmCardIsAllowDenyOnly() throws {
        let thread = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/ShellApprovalInThread.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(thread.contains("isConfirmCardFamily"), thread)
        XCTAssertTrue(thread.contains("confirmOnly"), thread)
        XCTAssertTrue(
            thread.contains("if confirmOnly { return [.deny, .once] }"),
            "schedule mutations must not offer Always / Session / Never"
        )
    }

    func testConsumeRequestedThenSettledFadesReceipt() {
        let app = AppViewModel()
        let vm = ChatViewModel(conversation: Conversation(), app: app)
        let request = ShellApprovalRequest(
            toolName: "run_shell",
            reason: "Ask mode requires approval",
            command: "swift test",
            detail: "swift test"
        )

        vm.consume(event: .approvalRequested(request))
        XCTAssertEqual(vm.approvalReceipts.count, 1)
        XCTAssertEqual(vm.approvalReceipts[0].id, request.id)
        XCTAssertNil(vm.approvalReceipts[0].decision)
        XCTAssertEqual(vm.statusLine, ShellApprovalCopy.waitingActivity)
        XCTAssertFalse(vm.approvalReceipts[0].isSettled)

        vm.consume(event: .approvalSettled(id: request.id, decision: .once))
        XCTAssertEqual(vm.approvalReceipts.count, 1)
        XCTAssertEqual(vm.approvalReceipts[0].decision, .once)
        XCTAssertTrue(vm.approvalReceipts[0].isSettled)
        XCTAssertEqual(ShellApprovalCopy.settledStatus(.once), "Allowed")
    }

    func testQueuedCountTracksFIFO() async {
        let service = ShellApprovalCoordinatorService()
        let r1 = ShellApprovalRequest(toolName: "run_shell", reason: "first", command: "a")
        let r2 = ShellApprovalRequest(toolName: "run_shell", reason: "second", command: "b")

        async let d1 = service.review(r1)
        await Task.yield()
        XCTAssertEqual(service.queuedCount, 0)
        XCTAssertNotNil(service.pending)

        async let d2 = service.review(r2)
        await Task.yield()
        XCTAssertEqual(service.queuedCount, 1)

        service.resolve(.once)
        _ = await d1
        await Task.yield()
        await Task.yield()
        if service.pending != nil {
            service.resolve(.deny)
        } else {
            service.denyPendingAndDrain()
        }
        _ = await d2
        XCTAssertEqual(service.queuedCount, 0)
        XCTAssertNil(service.pending)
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
            chat.contains("ShellApprovalSheetMount"),
            "C2-follow-on: sheet covers the work; composer row owns the decision"
        )
        XCTAssertTrue(chat.contains("ShellApprovalReceiptCard"), chat)
        XCTAssertFalse(chat.contains("ShellApprovalSheet("))
    }

    func testComposerTakesOverSendRow() throws {
        let src = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/InputBarViewV2.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(src.contains("ShellApprovalComposerPanel"), src)
        XCTAssertTrue(src.contains("ShellApprovalDecisionRow"), src)
        XCTAssertTrue(src.contains("composer-approval-allow") || src.contains("onApprovalDecide"), src)

        let thread = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/ShellApprovalInThread.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(thread.contains("composer-approval-allow"), thread)
        XCTAssertTrue(thread.contains("composer-approval-deny"), thread)
        XCTAssertTrue(thread.contains("composer-approval-always"), thread)
        XCTAssertTrue(thread.contains("maxHeight: 160"), "command must scroll, never truncate")
        XCTAssertTrue(thread.contains("opacity(settled ? 0.7 : 1)"), thread)
    }
}
