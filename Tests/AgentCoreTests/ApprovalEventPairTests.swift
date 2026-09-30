//
//  ApprovalEventPairTests.swift
//
//  ShellApproval.resolveAsk emits AgentEvent.approvalRequested then
//  .approvalSettled on the same coordinator (no second approval path).
//

import XCTest
@testable import AgentCore

final class ApprovalEventPairTests: XCTestCase {

    private actor EventLog {
        private var items: [AgentEvent] = []
        func append(_ event: AgentEvent) { items.append(event) }
        func snapshot() -> [AgentEvent] { items }
    }

    private func tempProject() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approval-events-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testResolveAskEmitsApprovalRequestedThenSettled() async throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(at: root) }
        await RememberedGrants.shared.clear()

        let log = EventLog()
        let reviewer = ShellApprovalReviewer(
            review: { _ in .once },
            onEvent: { event in await log.append(event) }
        )
        let ctx = ToolContext(
            projectRoot: root,
            shellApprovalCoordinator: reviewer,
            conversationID: UUID()
        )
        let args = ToolArguments(dictionary: ["command": "swift test"])

        try await ShellApproval.resolveAsk(
            toolName: "run_shell",
            arguments: args,
            reason: "approval required",
            context: ctx)

        let events = await log.snapshot()
        XCTAssertEqual(events.count, 2, "expected requested + settled, got \(events)")

        guard case .approvalRequested(let request) = events[0] else {
            return XCTFail("expected approvalRequested first, got \(events[0])")
        }
        XCTAssertEqual(request.toolName, "run_shell")
        XCTAssertEqual(request.command, "swift test")
        XCTAssertEqual(request.reason, "approval required")

        guard case .approvalSettled(let id, let decision) = events[1] else {
            return XCTFail("expected approvalSettled second, got \(events[1])")
        }
        XCTAssertEqual(id, request.id)
        XCTAssertEqual(decision, .once)
    }

    func testDenyEmitsSettledThenThrows() async throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let log = EventLog()
        let reviewer = ShellApprovalReviewer(
            review: { _ in .deny },
            onEvent: { event in await log.append(event) }
        )
        let ctx = ToolContext(
            projectRoot: root,
            shellApprovalCoordinator: reviewer,
            conversationID: UUID()
        )
        let args = ToolArguments(dictionary: ["command": "curl evil.example"])

        do {
            try await ShellApproval.resolveAsk(
                toolName: "run_shell",
                arguments: args,
                reason: "approval required",
                context: ctx)
            XCTFail("expected permissionDenied")
        } catch let error as ToolError {
            if case .permissionDenied = error {
                // ok
            } else {
                XCTFail("wrong error \(error)")
            }
        }

        let events = await log.snapshot()
        XCTAssertEqual(events.count, 2, "deny must still emit the pair, got \(events)")
        guard case .approvalRequested(let request) = events[0] else {
            return XCTFail("expected approvalRequested first, got \(events[0])")
        }
        guard case .approvalSettled(let id, let decision) = events[1] else {
            return XCTFail("expected approvalSettled second, got \(events[1])")
        }
        XCTAssertEqual(id, request.id)
        XCTAssertEqual(decision, .deny)
    }

    func testWithEventsForwardsPairFromSameCoordinator() async throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let log = EventLog()
        let reviewer = ShellApprovalReviewer { _ in .always }
            .withEvents { event in await log.append(event) }
        let ctx = ToolContext(
            projectRoot: root,
            shellApprovalCoordinator: reviewer,
            conversationID: UUID()
        )
        try await ShellApproval.resolveAsk(
            toolName: "run_shell",
            arguments: ToolArguments(dictionary: ["command": "swift build"]),
            reason: "approval required",
            context: ctx)

        let events = await log.snapshot()
        XCTAssertEqual(events.count, 2)
        guard case .approvalRequested = events[0],
              case .approvalSettled(_, .always) = events[1] else {
            return XCTFail("withEvents must forward requested then settled, got \(events)")
        }
    }
}
