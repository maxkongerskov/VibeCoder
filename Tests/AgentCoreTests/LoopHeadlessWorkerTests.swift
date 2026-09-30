//
//  LoopHeadlessWorkerTests.swift
//
//  Both loop roles keep the composer permission chip and the same
//  approval coordinators as a normal send. A permission-denied worker
//  result must become a blocked task.
//

import XCTest
@testable import AgentCore

final class LoopHeadlessWorkerTests: XCTestCase {

    func testLoopTurnsKeepComposerPermissionsAndApprovals() {
        let shell = ShellApprovalReviewer { _ in .deny }
        let patch = PatchReviewer { _ in .rejectAll }
        let question = UserQuestionReviewer { _ in "no" }
        let plan = PlanApprovalReviewer { _ in false }
        let harnessTools = [
            "write_file", "edit_file", "apply_patch", "run_shell", "fetch_url", "web_search",
        ]

        for mode in ExecutionMode.allCases {
            let base = AgentLoop.Configuration(
                patchReviewer: patch,
                userQuestionReviewer: question,
                planApprovalReviewer: plan,
                shellApprovalCoordinator: shell,
                headlessMode: true,
                rawMode: true,
                executionMode: mode,
                loopTurnRole: .userFacing)
            for role in [LoopTurnRole.worker, LoopTurnRole.orchestrator] {
                let turned = LoopHeadlessTurn.apply(to: base, role: role)
                XCTAssertEqual(turned.loopTurnRole, role)
                XCTAssertEqual(
                    turned.executionMode,
                    mode,
                    "\(role) keeps the composer chip \(mode.shortLabel)")
                XCTAssertFalse(turned.headlessMode, "\(role) must not skip composer prompts")
                XCTAssertFalse(turned.rawMode, "\(role) keeps the agent harness tool set")
                XCTAssertNotNil(turned.shellApprovalCoordinator, "\(role) keeps shell approval")
                XCTAssertNotNil(turned.patchReviewer, "\(role) keeps patch approval")
                XCTAssertNotNil(turned.userQuestionReviewer, "\(role) keeps question approval")
                XCTAssertNotNil(turned.planApprovalReviewer, "\(role) keeps plan approval")
                XCTAssertNotEqual(turned.executionMode, forcedFullAccess(from: mode))
                for tool in harnessTools {
                    XCTAssertFalse(
                        LoopToolGate.denies(tool: tool, role: turned.loopTurnRole),
                        "\(role) is offered \(tool)")
                }
            }
        }

        let auto = LoopHeadlessTurn.apply(
            to: AgentLoop.Configuration(
                shellApprovalCoordinator: shell,
                headlessMode: true,
                executionMode: .edit),
            role: .worker)
        let autoOutcome = shellOutcome(auto)
        guard case .ask = autoOutcome else {
            XCTFail("Auto must ask in the composer, not run as Full access: \(autoOutcome)")
            return
        }

        let planTurn = LoopHeadlessTurn.apply(
            to: AgentLoop.Configuration(
                shellApprovalCoordinator: shell,
                headlessMode: true,
                executionMode: .plan),
            role: .orchestrator)
        let planOutcome = shellOutcome(planTurn)
        guard case .deny = planOutcome else {
            XCTFail("Plan must deny the shell call: \(planOutcome)")
            return
        }
    }

    /// Full access is only the chip the caller already selected.
    private func forcedFullAccess(from mode: ExecutionMode) -> ExecutionMode? {
        mode == .yolo ? nil : .yolo
    }

    func testPermissionDeniedWorkerResultMapsToBlocked() async throws {
        let denial = """
        Permission denied: Auto mode requires approval for 'run_shell' (switch to Full access to run commands with fewer confirmations)
        """
        let doc = try await runWorkerResult(denial)
        XCTAssertEqual(doc.tasks.first?.status, LoopTaskStatus.blocked)
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.completedCount, 0)
        XCTAssertEqual(doc.tasks.first?.failureCount, 1)
        XCTAssertTrue(doc.findings.contains("Permission denied"))
        XCTAssertEqual(doc.verifierCalls, 0)
    }

    func testBlockedLineMapsToBlocked() async throws {
        let doc = try await runWorkerResult("BLOCKED no network egress\n")
        XCTAssertEqual(doc.tasks.first?.status, LoopTaskStatus.blocked)
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.completedCount, 0)
        XCTAssertGreaterThan(doc.tasks.first?.failureCount ?? 0, 0)
        XCTAssertTrue(doc.findings.contains("BLOCKED no network egress"))
        XCTAssertEqual(doc.verifierCalls, 0)
    }

    func testChatHostUsesComposerPermissionsAndShowsTheBlock() throws {
        let source = try String(contentsOf: chatViewURL, encoding: .utf8)
        let runTurn = region(source, from: "private static func runTurn(", to: "private enum LoopTranscriptMoment")
        XCTAssertTrue(runTurn.contains("let mode = app.executionMode"), "the composer chip is read for the turn")
        XCTAssertTrue(runTurn.contains("mode.enablesPatchReview"))
        XCTAssertTrue(runTurn.contains("mode.enablesSafeMode"))
        XCTAssertTrue(runTurn.contains("app.patchReviewCoordinator.makeReviewer()"))
        XCTAssertTrue(runTurn.contains("app.userQuestionCoordinator.makeReviewer()"))
        XCTAssertTrue(runTurn.contains("app.planApprovalCoordinator.makeReviewer()"))
        XCTAssertTrue(runTurn.contains("app.shellApprovalCoordinatorService.makeCoordinator()"))
        XCTAssertTrue(runTurn.contains("headless: false"), "a loop turn is not marked headless")
        XCTAssertTrue(runTurn.contains("executionMode: mode"), "Plan, Ask, Auto, or Full is passed through")
        XCTAssertTrue(runTurn.contains("LoopHeadlessTurn.apply"))
        XCTAssertFalse(runTurn.contains("executionMode: .yolo"), "Full access is not hardcoded")
        XCTAssertFalse(runTurn.contains("executionMode: .edit"), "Auto is not hardcoded")
        XCTAssertFalse(runTurn.contains("headless: true"))
        XCTAssertFalse(runTurn.contains("shellApprovalCoordinator: nil"))
        XCTAssertFalse(runTurn.contains("patchReviewer: nil"))
        XCTAssertFalse(runTurn.contains("userQuestionReviewer: nil"))
        XCTAssertFalse(runTurn.contains("planApprovalReviewer: nil"))
        let row = region(source, from: "private struct LoopLiveTurnRow", to: "private final class TextBox")
        XCTAssertTrue(row.contains("LoopWorkerReport.isBlocked"), "the renderer treats a block as settled")
        XCTAssertTrue(row.contains("showsBlock"), "a blocked worker result does not keep the working animation")
        let card = region(source, from: "private struct LoopProgressCard", to: "final class CodingLoopHost")
        XCTAssertTrue(card.contains("blockedCount"), "the lower-right card shows the blocked count")
        XCTAssertTrue(card.contains("completedCount"), "the lower-right card shows the done count")
    }

    private func shellOutcome(_ config: AgentLoop.Configuration) -> AuthorizationOutcome {
        ToolAuthorization.evaluate(
            toolName: "run_shell",
            permission: .executes,
            arguments: ToolArguments(dictionary: ["command": "python3 spacex-news/fetch.py"]),
            context: ToolContext(
                projectRoot: URL(fileURLWithPath: "/tmp"),
                shellApprovalCoordinator: config.shellApprovalCoordinator,
                conversationID: UUID(),
                executionMode: config.executionMode,
                authorization: AuthorizationConfig(useInlineRememberedOnly: true)),
            config: AuthorizationConfig(useInlineRememberedOnly: true),
            remembered: [:])
    }

    private func runWorkerResult(_ text: String) async throws -> WorkerRun {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("coding-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tasks = [LoopTask(id: "1", severity: "high", path: root.path, goal: "fetch", status: .open)]
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("ultracode") else { return }
            session.emit(.text(text.hasSuffix("\n") ? text : text + "\n"))
            session.emit(.finished)
        }
        let verifier = FixedLoopVerifier(codes: [0])
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: LoopPlanner { _ in tasks },
            verifier: verifier,
            modelName: "TestModel",
            now: { Date(timeIntervalSince1970: 1_780_000_000) })
        try await loop.setup()
        try await loop.submit(problem: "fetch headlines")
        let handoff = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        let findings = try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8)
        return WorkerRun(
            tasks: handoff.tasks,
            blockedCount: handoff.blockedCount,
            completedCount: handoff.completedCount,
            findings: findings,
            verifierCalls: verifier.calls)
    }

    private func region(_ source: String, from startMarker: String, to endMarker: String) -> String {
        guard let start = source.range(of: startMarker) else { return "" }
        let rest = source[start.lowerBound...]
        guard let end = rest.range(of: endMarker) else { return String(rest) }
        return String(rest[..<end.lowerBound])
    }

    private var chatViewURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("App/Views/ChatView.swift")
    }
}

private struct WorkerRun {
    var tasks: [LoopTask]
    var blockedCount: Int
    var completedCount: Int
    var findings: String
    var verifierCalls: Int
}

private final class FixedLoopVerifier: LoopVerifying, @unchecked Sendable {
    let codes: [Int32]
    private(set) var calls = 0

    init(codes: [Int32]) {
        self.codes = codes
    }

    func verify(projectRoot: URL) async -> LoopVerifyOutcome {
        let code = codes[min(calls, codes.count - 1)]
        calls += 1
        return LoopVerifyOutcome(
            exitCode: code,
            output: "exit \(code) simulated\n",
            command: "swift test",
            missingCommand: false)
    }
}
