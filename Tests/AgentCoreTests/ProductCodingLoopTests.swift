//
//  ProductCodingLoopTests.swift
//
//  In-process coding loop: files, one task at a time, exit codes,
//  failure and respawn caps, card lines.
//

import XCTest
@testable import AgentCore

final class ProductCodingLoopTests: XCTestCase {

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("coding-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func planner(_ tasks: [LoopTask]) -> LoopPlanner {
        LoopPlanner { _ in tasks }
    }

    private func passingVerifier() -> FixedVerifier {
        FixedVerifier(codes: [0])
    }

    func testOrchestratorPromptStartsWithNeverWriteCode() {
        let sentence = "You are the orchestrator. You never write code yourself. Every implementation task goes to the worker agent."
        let prompt = ProductCodingLoop.orchestratorPrompt(problem: "paint the barn", path: "/tmp/barn")
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.first, sentence)
        XCTAssertEqual(lines.dropFirst().first, "Split this problem into the smallest testable tasks.")
        XCTAssertTrue(prompt.contains("Reply with one line per task and no other text:"))
        XCTAssertTrue(prompt.contains("TASK <id> | <severity> | <path> | <goal>"))
        XCTAssertTrue(prompt.contains("Use path /tmp/barn when a file is not known."))
        XCTAssertTrue(prompt.contains("paint the barn"))
        XCTAssertFalse(prompt.hasPrefix("ultracode"))
    }

    func testContextPercentUsesReportedUsageOnly() {
        XCTAssertEqual(
            ProductCodingLoop.contextPercent(promptTokens: 50, advertisedContextLength: 100),
            50)
        XCTAssertEqual(
            ProductCodingLoop.contextPercent(promptTokens: 49, advertisedContextLength: 100),
            49)
        XCTAssertNil(ProductCodingLoop.contextPercent(promptTokens: 80, advertisedContextLength: nil))
        XCTAssertNil(ProductCodingLoop.contextPercent(promptTokens: 80, advertisedContextLength: 0))
        XCTAssertNil(ProductCodingLoop.reportedContextPercent(
            in: "Context usage: ~50 / 100 tokens (~50% used)."))
        XCTAssertEqual(
            ProductCodingLoop.reportedContextPercent(
                in: "note\n\(ProductCodingLoop.contextMeterLine(percent: 50))\n"),
            50)
    }

    func testFiftyPercentContextRespawnsBeforeTheNextTask() async throws {
        let run = try await runTwoTasks(meter: ProductCodingLoop.contextMeterLine(percent: 50))
        XCTAssertEqual(run.workerIDs, ["sc-001", "sc-002"])
        XCTAssertEqual(run.spawnedIDs, ["sc-001", "sc-002"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertTrue(run.findings.contains("Task: T1 first"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.sessionOne.path))
    }

    func testFortyNinePercentContextKeepsTheSameWorker() async throws {
        let run = try await runTwoTasks(meter: ProductCodingLoop.contextMeterLine(percent: 49))
        XCTAssertEqual(run.workerIDs, ["sc-001", "sc-001"])
        XCTAssertEqual(run.spawnedIDs, ["sc-001"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
    }

    func testMissingContextMeterDoesNotRespawn() async throws {
        let run = try await runTwoTasks(meter: nil)
        XCTAssertEqual(run.workerIDs, ["sc-001", "sc-001"])
        XCTAssertEqual(run.spawnedIDs, ["sc-001"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertFalse(run.findings.contains("LOOP-CONTEXT-PERCENT"))
    }

    func testSetupCreatesEmptyFilesAndDoesNotInventWork() async throws {
        let root = try tempRoot()
        let driver = ScriptedLoopDriver { _, _ in }
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner([]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel",
            now: { Date(timeIntervalSince1970: 1_780_000_000) })
        try await loop.setup()
        let findings = try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8)
        XCTAssertEqual(findings, "")
        let handoff = try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8)
        let doc = HandoffDocument.parse(handoff)
        XCTAssertTrue(doc.tasks.isEmpty)
        XCTAssertEqual(doc.statusLine, "awaiting a task")
        let phase = await loop.phase
        XCTAssertEqual(phase, .awaitingTask)
        let prompts = await loop.promptsSent()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertFalse(prompts[0].contains("ultracode"))
        XCTAssertTrue(prompts[0].contains("No task is assigned"))
    }

    func testParkedTasksStayPutUntilConfirmed() async throws {
        let root = try tempRoot()
        let paths = try LoopStore.ensure(projectRoot: root)
        let parked = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read findings",
            tasks: [LoopTask(id: "OLD", severity: "high", path: root.path, goal: "old work", status: .open)])
        try LoopStore.writeHandoff(paths: paths, text: parked.render())
        let driver = ScriptedLoopDriver { session, _ in
            session.emit(.text("SUBITEM OLD.1 | step | done\nLOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner([]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        try await loop.setup()
        let phase = await loop.phase
        XCTAssertEqual(phase, .awaitingConfirmation)
        let prompts = await loop.promptsSent()
        XCTAssertEqual(prompts.count, 1)
        let after = HandoffDocument.parse(try LoopStore.read(paths.handoff))
        XCTAssertEqual(after.tasks.map(\.status), [.open])
    }

    func testOneTaskAtATimeAndUltracodeBeforeTheTask() async throws {
        let root = try tempRoot()
        let tasks = [
            LoopTask(id: "T1", severity: "high", path: root.path, goal: "first", status: .open),
            LoopTask(id: "T2", severity: "low", path: root.path, goal: "second", status: .open),
        ]
        let order = OrderBox()
        let driver = ScriptedLoopDriver { session, prompt in
            order.add("prompt \(prompt.contains("Task T1") ? "T1" : "T2")")
            let id = prompt.contains("Task T1") ? "T1" : "T2"
            session.emit(.text("SUBITEM \(id).1 | do \(id) | open\n"))
            session.emit(.text("SUBITEM-UPDATE \(id).1 | done\n"))
            session.emit(.finished)
        }
        let verifier = FixedVerifier(codes: [0, 0]) { order.add("verify") }
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner(tasks),
            verifier: verifier,
            modelName: "TestModel")
        try await loop.setup()
        try await loop.submit(problem: "two steps")
        XCTAssertEqual(order.values, ["prompt T1", "verify", "prompt T2", "verify"])
        let prompts = await loop.promptsSent().filter { $0.contains("ultracode") }
        XCTAssertEqual(prompts.count, 2)
        for prompt in prompts {
            let ultra = try XCTUnwrap(prompt.range(of: "ultracode"))
            let task = try XCTUnwrap(prompt.range(of: "Task T"))
            XCTAssertLessThan(ultra.lowerBound, task.lowerBound)
        }
        let doc = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(doc.tasks.map(\.status), [.done, .done])
        XCTAssertEqual(doc.completedCount, 2)
        XCTAssertEqual(doc.totalCount, 2)
        let sub = try XCTUnwrap(doc.cardLines.first { $0.id == "T1/T1.1" })
        XCTAssertTrue(sub.linedOut)
        XCTAssertTrue(sub.isSubitem)
        let master = try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8)
        XCTAssertTrue(master.contains("## Session sc-001 — TestModel —"))
        XCTAssertTrue(master.contains("Task: T1 first"))
        XCTAssertTrue(master.contains("Task: T2 second"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".loop/findings.md.sc-001").path))
    }

    func testThirdVerifyFailureBlocksAndKeepsTheError() async throws {
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let driver = ScriptedLoopDriver { session, _ in
            session.emit(.finished)
        }
        let verifier = FixedVerifier(codes: [7, 7, 7])
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner(tasks),
            verifier: verifier,
            modelName: "TestModel")
        try await loop.setup()
        try await loop.submit(problem: "fix")
        let doc = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(doc.tasks.first?.status, .blocked)
        XCTAssertEqual(doc.tasks.first?.failureCount, 3)
        XCTAssertEqual(doc.completedCount, 0)
        XCTAssertEqual(doc.totalCount, 1)
        let master = try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8)
        XCTAssertTrue(master.contains("exit 7 simulated"))
        XCTAssertEqual(verifier.calls, 3)
    }

    func testMissingCommandBlocksWithoutAFakeRunner() async throws {
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let driver = ScriptedLoopDriver { session, _ in session.emit(.finished) }
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner(tasks),
            verifier: ShellLoopVerifier(),
            modelName: "TestModel")
        try await loop.setup()
        try await loop.submit(problem: "fix")
        let doc = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(doc.tasks.first?.status, .blocked)
        XCTAssertEqual(doc.tasks.first?.failureCount, 0)
        XCTAssertNil(ProjectVerifyCommand.discover(projectRoot: root))
    }

    func testThirdRespawnBlocks() async throws {
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let driver = ScriptedLoopDriver { session, _ in
            session.emit(.missingUltracode)
        }
        let verifier = FixedVerifier(codes: [0])
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner(tasks),
            verifier: verifier,
            modelName: "TestModel")
        try await loop.setup()
        try await loop.submit(problem: "fix")
        let doc = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(doc.tasks.first?.status, .blocked)
        XCTAssertEqual(doc.tasks.first?.respawnCount, 3)
        XCTAssertEqual(verifier.calls, 0)
        XCTAssertEqual(driver.spawned.count, 3)
    }

    func testSessionAppendDoesNotTouchMasterUntilRotate() throws {
        let root = try tempRoot()
        let paths = try LoopStore.ensure(projectRoot: root)
        try LoopStore.appendSession(paths: paths, id: "sc-002", text: "second\n")
        try LoopStore.appendSession(paths: paths, id: "sc-001", text: "first\n")
        XCTAssertEqual(try LoopStore.read(paths.findings), "")
        let merged = try LoopStore.rotateSessionFiles(paths: paths)
        XCTAssertEqual(merged, ["findings.md.sc-001", "findings.md.sc-002"])
        XCTAssertEqual(try LoopStore.read(paths.findings), "first\nsecond\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.sessionFile(id: "sc-001").path))
    }

    func testHandoffRoundTripAndBlockedStaysVisible() {
        var task = LoopTask(id: "T1", severity: "high", path: "/tmp/A.swift", goal: "fix range", status: .blocked)
        task.failureCount = 3
        task.subitems = [
            LoopSubItem(id: "T1.1", goal: "write the test", status: .done),
            LoopSubItem(id: "T1.2", goal: "apply it", status: .blocked),
        ]
        let doc = HandoffDocument(statusLine: "working", findingsPointer: "read findings", tasks: [task])
        let parsed = HandoffDocument.parse(doc.render())
        XCTAssertEqual(parsed, doc)
        XCTAssertEqual(parsed.cardLines.map(\.status), [.blocked, .done, .blocked])
        XCTAssertEqual(parsed.cardLines.filter(\.linedOut).map(\.id), ["T1/T1.1"])
        XCTAssertEqual(parsed.completedCount, 0)
        XCTAssertEqual(parsed.totalCount, 1)
    }

    func testDiscoverUsesTheProjectCommand() throws {
        let root = try tempRoot()
        XCTAssertNil(ProjectVerifyCommand.discover(projectRoot: root))
        try Data("import PackageDescription\n".utf8).write(to: root.appendingPathComponent("Package.swift"))
        XCTAssertEqual(ProjectVerifyCommand.discover(projectRoot: root), "swift test")
        try FileManager.default.removeItem(at: root.appendingPathComponent("Package.swift"))
        let package = #"{"scripts":{"test":"vitest"}}"#
        try Data(package.utf8).write(to: root.appendingPathComponent("package.json"))
        XCTAssertEqual(ProjectVerifyCommand.discover(projectRoot: root), "npm test")
    }

    func testShellVerifierReportsTheExitCode() async throws {
        let root = try tempRoot()
        let verifier = ShellLoopVerifier(commandOverride: "echo full-error; exit 9")
        let outcome = await verifier.verify(projectRoot: root)
        XCTAssertEqual(outcome.exitCode, 9)
        XCTAssertTrue(outcome.output.contains("full-error"))
        XCTAssertFalse(outcome.missingCommand)
    }

    func testLoopSourcesDoNotLaunchATerminal() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCore/Loop")
        let files = try FileManager.default.contentsOfDirectory(atPath: source.path)
        XCTAssertFalse(files.isEmpty)
        for name in files where name.hasSuffix(".swift") {
            let text = try String(contentsOf: source.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains("osascript"), name)
            XCTAssertFalse(text.contains("Terminal.app"), name)
            XCTAssertFalse(text.contains("tail -"), name)
        }
    }
}

private struct TwoTaskRun {
    var workerIDs: [String]
    var spawnedIDs: [String]
    var tasks: [LoopTask]
    var findings: String
    var sessionOne: URL
}

private func runTwoTasks(meter: String?) async throws -> TwoTaskRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("coding-loop-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let tasks = [
        LoopTask(id: "T1", severity: "high", path: root.path, goal: "first", status: .open),
        LoopTask(id: "T2", severity: "low", path: root.path, goal: "second", status: .open),
    ]
    let seen = OrderBox()
    let driver = ScriptedLoopDriver { session, prompt in
        guard prompt.contains("Task ") else { return }
        seen.add(session.id)
        if prompt.contains("Task T1"), let meter {
            session.emit(.text(meter + "\n"))
        }
        session.emit(.text("LOOP-TASK-DONE\n"))
        session.emit(.finished)
    }
    let loop = try ProductCodingLoop(
        projectRoot: root,
        driver: driver,
        planner: LoopPlanner { _ in tasks },
        verifier: FixedVerifier(codes: [0]),
        modelName: "TestModel",
        now: { Date(timeIntervalSince1970: 1_780_000_000) })
    try await loop.setup()
    try await loop.submit(problem: "two steps")
    let handoff = HandoffDocument.parse(
        try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
    let findings = try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8)
    return TwoTaskRun(
        workerIDs: seen.values,
        spawnedIDs: driver.spawned.map(\.id),
        tasks: handoff.tasks,
        findings: findings,
        sessionOne: root.appendingPathComponent(".loop/findings.md.sc-001"))
}

private final class FixedVerifier: LoopVerifying, @unchecked Sendable {
    let codes: [Int32]
    private let onCall: @Sendable () -> Void
    private(set) var calls = 0

    init(codes: [Int32], onCall: @escaping @Sendable () -> Void = {}) {
        self.codes = codes
        self.onCall = onCall
    }

    func verify(projectRoot: URL) async -> LoopVerifyOutcome {
        let code = codes[min(calls, codes.count - 1)]
        calls += 1
        onCall()
        return LoopVerifyOutcome(
            exitCode: code,
            output: "exit \(code) simulated\n",
            command: "swift test",
            missingCommand: false)
    }
}

private final class OrderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
