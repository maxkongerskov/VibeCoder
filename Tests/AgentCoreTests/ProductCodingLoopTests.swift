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

    func testOrchestratorContextAtFiftyRotatesSelfAndShowsRotated() async throws {
        let run = try await runOrchestratorContext(meter: ProductCodingLoop.contextMeterLine(percent: 50))
        XCTAssertEqual(run.notes, [
            "T1 sc-002 refreshed absent worker sc-001",
            "T2 sc-002 refreshed absent worker sc-001",
        ])
        XCTAssertEqual(run.spawnedIDs, ["sc-001"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertTrue(run.findings.contains("orch note sc-001"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.sessionOne.path))
        XCTAssertTrue(run.orchestratorRotated)
        XCTAssertFalse(run.workerRotated)
        XCTAssertEqual(run.phase, .awaitingTask)
        XCTAssertEqual(run.iconOn, .rotated)
        XCTAssertEqual(run.iconOff, .off)
        XCTAssertEqual(run.statusLine, "orchestrator handoff refreshed")
        XCTAssertEqual(run.statusLine, ProductCodingLoop.rotateStatusLine(orchestrator: true, worker: false))
        let firstPrompt = try XCTUnwrap(run.taskPrompts.first)
        XCTAssertTrue(firstPrompt.contains("Session sc-002"))
        XCTAssertTrue(firstPrompt.contains("Detail for session sc-001"))
        XCTAssertTrue(run.taskPrompts.allSatisfy { $0.contains("Session sc-002") })

        try await run.loop.submit(problem: "again")
        let cleared = await run.loop.orchestratorRotated
        var on = LoopSessionMode()
        on.toggle()
        let clearedIcon = await run.loop.iconStatus(mode: on)
        let spawned = run.driver.spawned.map(\.id)
        XCTAssertFalse(cleared)
        XCTAssertEqual(clearedIcon, .idle)
        XCTAssertEqual(spawned, ["sc-001"])
    }

    func testOrchestratorContextAtFortyNineDoesNotRotateSelf() async throws {
        let run = try await runOrchestratorContext(meter: ProductCodingLoop.contextMeterLine(percent: 49))
        XCTAssertEqual(run.notes, [
            "T1 sc-001 working kept worker sc-001",
            "T2 sc-001 working kept worker sc-001",
        ])
        XCTAssertEqual(run.spawnedIDs, ["sc-001"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertFalse(run.orchestratorRotated)
        XCTAssertFalse(run.workerRotated)
        XCTAssertEqual(run.iconOn, .idle)
        XCTAssertEqual(run.iconOff, .off)
        XCTAssertEqual(run.statusLine, "awaiting a task")
        XCTAssertTrue(run.taskPrompts.allSatisfy { $0.contains("Session sc-001") })
        XCTAssertFalse(run.findingsPointerAtPrompts.contains { $0.contains("orchestrator handoff refreshed") })
        XCTAssertFalse(run.statusLine.contains("worker handoff refreshed"))
    }

    func testOrchestratorTurnWithoutMeterDoesNotRotateSelf() async throws {
        let run = try await runOrchestratorContext(meter: nil)
        XCTAssertEqual(run.notes, [
            "T1 sc-001 working kept worker sc-001",
            "T2 sc-001 working kept worker sc-001",
        ])
        XCTAssertEqual(run.spawnedIDs, ["sc-001"])
        XCTAssertFalse(run.orchestratorRotated)
        XCTAssertEqual(run.iconOn, .idle)
        XCTAssertEqual(run.statusLine, "awaiting a task")
        XCTAssertFalse(run.findings.contains("LOOP-CONTEXT-PERCENT"))
        XCTAssertFalse(run.findings.contains("orch note sc-001"))
    }

    func testWorkerFiftyPercentStatusLineParallelsTheOrchestratorRotateLine() async throws {
        let run = try await runTwoTasks(meter: ProductCodingLoop.contextMeterLine(percent: 50))
        XCTAssertEqual(run.spawnedIDs, ["sc-001", "sc-002"])
        XCTAssertEqual(run.workerIDs, ["sc-001", "sc-002"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertTrue(run.workerRotated)
        XCTAssertFalse(run.orchestratorRotated)
        XCTAssertEqual(run.iconOn, .rotated)
        XCTAssertEqual(run.statusLine, "worker handoff refreshed")
        XCTAssertEqual(run.statusLine, ProductCodingLoop.rotateStatusLine(orchestrator: false, worker: true))
        XCTAssertFalse(run.statusLine.contains("orchestrator"))
    }

    func testBothContextRotatesKeepOneIconAndNameBothRoles() async throws {
        let run = try await runOrchestratorContext(
            meter: ProductCodingLoop.contextMeterLine(percent: 50),
            workerMeter: ProductCodingLoop.contextMeterLine(percent: 50))
        XCTAssertEqual(run.spawnedIDs, ["sc-001", "sc-003"])
        XCTAssertEqual(run.tasks.map(\.status), [.done, .done])
        XCTAssertTrue(run.orchestratorRotated)
        XCTAssertTrue(run.workerRotated)
        XCTAssertEqual(run.iconOn, .rotated)
        XCTAssertEqual(run.iconOff, .off)
        XCTAssertEqual(run.phase, .awaitingTask)
        XCTAssertEqual(run.statusLine, "orchestrator handoff refreshed; worker handoff refreshed")
        XCTAssertEqual(run.statusLine, ProductCodingLoop.rotateStatusLine(orchestrator: true, worker: true))
        XCTAssertTrue(run.statusLine.contains("orchestrator handoff refreshed"))
        XCTAssertTrue(run.statusLine.contains("worker handoff refreshed"))
        let secondPrompt = try XCTUnwrap(run.taskPrompts.dropFirst().first)
        XCTAssertTrue(secondPrompt.contains("Session sc-003"))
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
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.statusLine, ProductCodingLoop.blockedStatusLine)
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
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.statusLine, ProductCodingLoop.blockedStatusLine)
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
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.statusLine, ProductCodingLoop.blockedStatusLine)
        XCTAssertEqual(verifier.calls, 0)
        XCTAssertEqual(driver.spawned.count, 3)
    }

    func testBlockedWorkerResultPersistsBeforeTheHostIsTold() async throws {
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let driver = ScriptedLoopDriver { session, _ in
            session.emit(.text("BLOCKED no network egress\n"))
            session.emit(.finished)
        }
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner(tasks),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        let hits = HitCounter()
        await loop.setBlockedRefresh {
            let handoff = (try? String(
                contentsOf: root.appendingPathComponent(".loop/handoff.md"),
                encoding: .utf8)) ?? ""
            let doc = HandoffDocument.parse(handoff)
            if doc.blockedCount == 1, doc.tasks.first?.status == .blocked {
                hits.increment()
            }
        }
        try await loop.setup()
        try await loop.submit(problem: "fix")
        let doc = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(hits.value, 1)
        XCTAssertEqual(doc.blockedCount, 1)
        XCTAssertEqual(doc.tasks.first?.status, .blocked)
        XCTAssertEqual(doc.statusLine, ProductCodingLoop.blockedStatusLine)
        var on = LoopSessionMode()
        on.toggle()
        let icon = await loop.iconStatus(mode: on)
        XCTAssertEqual(icon, .blocked)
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

    func testSubmitRotatesSessionFilesAndResetsTheLivePointer() async throws {
        let root = try tempRoot()
        let paths = try LoopStore.ensure(projectRoot: root)
        let essay = "BLOCKED SpaceX TSLA essay stays archived\n"
        let sessionPoison = "BLOCKED TSLA session file\n"
        try essay.write(to: paths.findings, atomically: true, encoding: .utf8)
        try LoopStore.appendSession(paths: paths, id: "sc-009", text: sessionPoison)
        let poisoned = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read from the start BLOCKED SpaceX TSLA essay",
            tasks: [])
        try LoopStore.writeHandoff(paths: paths, text: poisoned.render())
        let archived = essay + sessionPoison
        XCTAssertEqual(ProductCodingLoop.nextFindingsLine(after: archived), 3)
        let atPrompt = OrderBox()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            let live = FileManager.default.fileExists(atPath: paths.sessionFile(id: "sc-009").path)
            atPrompt.add(live ? "live" : "archived")
            atPrompt.add(prompt)
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let task = LoopTask(id: "T1", severity: "high", path: root.path, goal: "add a parser", status: .open)
        let loop = try ProductCodingLoop(
            projectRoot: root,
            driver: driver,
            planner: planner([task]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        try await loop.setup()
        try await loop.submit(problem: "add a parser")
        XCTAssertEqual(atPrompt.values.first, "archived")
        let prompt = try XCTUnwrap(atPrompt.values.dropFirst().first)
        XCTAssertFalse(prompt.contains("SpaceX"))
        XCTAssertFalse(prompt.contains("TSLA"))
        XCTAssertFalse(prompt.contains("BLOCKED"))
        XCTAssertFalse(prompt.contains("Read it from the start"))
        XCTAssertTrue(prompt.contains("Read it from line 3"))
        XCTAssertTrue(prompt.contains("Do not treat earlier lines as this problem"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.sessionFile(id: "sc-009").path))
        let master = try LoopStore.read(paths.findings)
        XCTAssertTrue(master.contains("BLOCKED SpaceX TSLA essay stays archived"))
        XCTAssertTrue(master.contains("BLOCKED TSLA session file"))
        let doc = await loop.handoff()
        XCTAssertFalse(doc.findingsPointer.contains("SpaceX"))
        XCTAssertFalse(doc.findingsPointer.contains("TSLA"))
        XCTAssertFalse(doc.findingsPointer.contains("BLOCKED"))
        XCTAssertFalse(doc.findingsPointer.contains("Read it from the start"))
        XCTAssertTrue(doc.findingsPointer.contains("Read it from line 3"))
        XCTAssertTrue(doc.findingsPointer.contains("Do not treat earlier lines as this problem"))
        XCTAssertEqual(doc.tasks.map(\.status), [.done])
    }

    func testGreetingFallbackDoesNotDriveTheWorker() async throws {
        let fallback = HandoffDocument.tasks(
            fromPlannerOutput: "sure thing",
            fallbackProblem: "hey",
            fallbackPath: "/tmp/project")
        XCTAssertEqual(fallback.map(\.id), ["T1"])
        XCTAssertEqual(fallback.map(\.goal), ["hey"])
        XCTAssertTrue(ProductCodingLoop.isGreetingFallback(fallback))
        let coded = HandoffDocument.tasks(
            fromPlannerOutput: "TASK T1 | high | /tmp/project | fix the login",
            fallbackProblem: "hey",
            fallbackPath: "/tmp/project")
        XCTAssertFalse(ProductCodingLoop.isGreetingFallback(coded))
        XCTAssertFalse(ProductCodingLoop.isGreetingFallback([
            LoopTask(id: "T2", severity: "high", path: "/tmp", goal: "hey", status: .open),
        ]))

        let greetings = [
            "hey", "Hi", "hello", "hiya", "bro", "thanks", "yo",
            "Hey bro", "thanks!", "good morning", "thank you", "yo bro",
        ]
        for greeting in greetings {
            XCTAssertTrue(ProductCodingLoop.isTrivialGreetingGoal(greeting), greeting)
            let root = try tempRoot()
            let sent = HitCounter()
            let driver = ScriptedLoopDriver { session, prompt in
                if prompt.contains("ultracode") || prompt.contains("Task ") {
                    sent.increment()
                }
                session.emit(.finished)
            }
            let task = LoopTask(id: "T1", severity: "high", path: root.path, goal: greeting, status: .open)
            let loop = try ProductCodingLoop(
                projectRoot: root,
                driver: driver,
                planner: planner([task]),
                verifier: FixedVerifier(codes: [0]),
                modelName: "TestModel")
            try await loop.setup()
            let spawned = driver.spawned.count
            try await loop.submit(problem: greeting)
            XCTAssertEqual(sent.value, 0, greeting)
            XCTAssertEqual(driver.spawned.count, spawned, greeting)
            let doc = await loop.handoff()
            XCTAssertEqual(doc.statusLine, ProductCodingLoop.needsRealProblemStatus, greeting)
            XCTAssertTrue(doc.statusLine.contains("awaiting a task"), greeting)
            XCTAssertTrue(doc.statusLine.contains("Code mode needs a real problem"), greeting)
            XCTAssertFalse(doc.tasks.contains { $0.status == .open || $0.status == .inProgress }, greeting)
            let phase = await loop.phase
            XCTAssertEqual(phase, .awaitingTask, greeting)
            let prompts = await loop.promptsSent()
            XCTAssertFalse(prompts.contains { $0.contains("ultracode") }, greeting)
        }
    }

    func testRealSingleTaskStillDrivesTheWorker() async throws {
        let goals = ["hey, fix the login", "hello world", "add a test", "ship the parser"]
        for goal in goals {
            XCTAssertFalse(ProductCodingLoop.isTrivialGreetingGoal(goal), goal)
            let root = try tempRoot()
            let sent = HitCounter()
            let driver = ScriptedLoopDriver { session, prompt in
                if prompt.contains("ultracode") {
                    sent.increment()
                }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            }
            let task = LoopTask(id: "T1", severity: "high", path: root.path, goal: goal, status: .open)
            let loop = try ProductCodingLoop(
                projectRoot: root,
                driver: driver,
                planner: planner([task]),
                verifier: FixedVerifier(codes: [0]),
                modelName: "TestModel")
            try await loop.setup()
            try await loop.submit(problem: goal)
            XCTAssertEqual(sent.value, 1, goal)
            let doc = await loop.handoff()
            XCTAssertEqual(doc.tasks.map(\.id), ["T1"], goal)
            XCTAssertEqual(doc.tasks.map(\.status), [.done], goal)
        }
    }

    func testConfirmParkedDrivesWithoutArchivingAndSubmitReplaces() async throws {
        let confirmRoot = try tempRoot()
        let confirmPaths = try LoopStore.ensure(projectRoot: confirmRoot)
        try LoopStore.appendSession(paths: confirmPaths, id: "sc-009", text: "BLOCKED TSLA session file\n")
        let parked = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read from the start BLOCKED SpaceX TSLA essay",
            tasks: [LoopTask(id: "OLD", severity: "high", path: confirmRoot.path, goal: "old work", status: .open)])
        try LoopStore.writeHandoff(paths: confirmPaths, text: parked.render())
        let atPrompt = OrderBox()
        let confirmDriver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            let live = FileManager.default.fileExists(atPath: confirmPaths.sessionFile(id: "sc-009").path)
            atPrompt.add(live ? "live" : "archived")
            atPrompt.add(prompt)
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let confirmLoop = try ProductCodingLoop(
            projectRoot: confirmRoot,
            driver: confirmDriver,
            planner: planner([]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        try await confirmLoop.setup()
        let confirmPhase = await confirmLoop.phase
        XCTAssertEqual(confirmPhase, .awaitingConfirmation)
        try await confirmLoop.confirmParked()
        XCTAssertEqual(atPrompt.values.first, "live")
        let confirmPrompt = try XCTUnwrap(atPrompt.values.dropFirst().first)
        XCTAssertTrue(confirmPrompt.contains("Task OLD"))
        XCTAssertTrue(confirmPrompt.contains("BLOCKED SpaceX TSLA essay"))
        let confirmed = await confirmLoop.handoff()
        XCTAssertEqual(confirmed.tasks.map(\.id), ["OLD"])
        XCTAssertEqual(confirmed.tasks.map(\.status), [.done])

        let replaceRoot = try tempRoot()
        let replacePaths = try LoopStore.ensure(projectRoot: replaceRoot)
        let waiting = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read findings",
            tasks: [LoopTask(id: "OLD", severity: "high", path: replaceRoot.path, goal: "old work", status: .open)])
        try LoopStore.writeHandoff(paths: replacePaths, text: waiting.render())
        let seen = OrderBox()
        let replaceDriver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            seen.add(prompt.contains("Task OLD") ? "OLD" : "NEW")
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let replacement = LoopTask(id: "T9", severity: "high", path: replaceRoot.path, goal: "ship the parser", status: .open)
        let replaceLoop = try ProductCodingLoop(
            projectRoot: replaceRoot,
            driver: replaceDriver,
            planner: planner([replacement]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        try await replaceLoop.setup()
        try await replaceLoop.submit(problem: "ship the parser")
        XCTAssertEqual(seen.values, ["NEW"])
        let replaced = await replaceLoop.handoff()
        XCTAssertEqual(replaced.tasks.map(\.id), ["T9"])
        XCTAssertEqual(replaced.tasks.map(\.status), [.done])

        let greetRoot = try tempRoot()
        let greetPaths = try LoopStore.ensure(projectRoot: greetRoot)
        try "BLOCKED SpaceX TSLA essay stays archived\n".write(to: greetPaths.findings, atomically: true, encoding: .utf8)
        try LoopStore.appendSession(paths: greetPaths, id: "sc-009", text: "BLOCKED TSLA session file\n")
        let greetParked = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read from the start BLOCKED SpaceX TSLA essay",
            tasks: [LoopTask(id: "OLD", severity: "high", path: greetRoot.path, goal: "old work", status: .open)])
        try LoopStore.writeHandoff(paths: greetPaths, text: greetParked.render())
        let greetSent = HitCounter()
        let greetDriver = ScriptedLoopDriver { session, prompt in
            if prompt.contains("Task ") {
                greetSent.increment()
                session.emit(.text("LOOP-TASK-DONE\n"))
            }
            session.emit(.finished)
        }
        let greeting = LoopTask(id: "T1", severity: "high", path: greetRoot.path, goal: "Hey bro", status: .open)
        let greetLoop = try ProductCodingLoop(
            projectRoot: greetRoot,
            driver: greetDriver,
            planner: planner([greeting]),
            verifier: FixedVerifier(codes: [0]),
            modelName: "TestModel")
        try await greetLoop.setup()
        try await greetLoop.submit(problem: "Hey bro")
        XCTAssertEqual(greetSent.value, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: greetPaths.sessionFile(id: "sc-009").path))
        let greeted = await greetLoop.handoff()
        XCTAssertEqual(greeted.statusLine, ProductCodingLoop.needsRealProblemStatus)
        XCTAssertTrue(greeted.tasks.isEmpty)
        XCTAssertFalse(greeted.findingsPointer.contains("SpaceX"))
        XCTAssertFalse(greeted.findingsPointer.contains("TSLA"))
        XCTAssertFalse(greeted.findingsPointer.contains("BLOCKED"))
        XCTAssertTrue(greeted.findingsPointer.contains("Do not treat earlier lines as this problem"))
        let master = try LoopStore.read(greetPaths.findings)
        XCTAssertTrue(master.contains("BLOCKED SpaceX TSLA essay stays archived"))
        XCTAssertTrue(master.contains("BLOCKED TSLA session file"))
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

private final class HitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private struct OrchestratorContextRun {
    var loop: ProductCodingLoop
    var driver: ScriptedLoopDriver
    var taskPrompts: [String]
    var notes: [String]
    var spawnedIDs: [String]
    var tasks: [LoopTask]
    var findings: String
    var findingsPointerAtPrompts: [String]
    var iconOn: LoopIconStatus
    var iconOff: LoopIconStatus
    var orchestratorRotated: Bool
    var workerRotated: Bool
    var phase: CodingLoopPhase
    var sessionOne: URL
    var statusLine: String
}

private func runOrchestratorContext(meter: String?, workerMeter: String? = nil) async throws -> OrchestratorContextRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("coding-loop-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let tasks = [
        LoopTask(id: "T1", severity: "high", path: root.path, goal: "first", status: .open),
        LoopTask(id: "T2", severity: "low", path: root.path, goal: "second", status: .open),
    ]
    let notes = OrderBox()
    let pointers = OrderBox()
    let calls = CallBox()
    let sessionOne = root.appendingPathComponent(".loop/findings.md.sc-001")
    let driver = ScriptedLoopDriver { session, prompt in
        guard prompt.contains("Task ") else { return }
        let handoff = (try? String(
            contentsOf: root.appendingPathComponent(".loop/handoff.md"),
            encoding: .utf8)) ?? ""
        pointers.add(handoff)
        let which = prompt.contains("Task T1") ? "T1" : "T2"
        let promptSession: String
        if prompt.contains("Session sc-002") {
            promptSession = "sc-002"
        } else if prompt.contains("Session sc-001") {
            promptSession = "sc-001"
        } else {
            promptSession = "other"
        }
        let refreshed = handoff.contains("orchestrator handoff refreshed") ? "refreshed" : "working"
        let file = FileManager.default.fileExists(atPath: sessionOne.path) ? "kept" : "absent"
        notes.add("\(which) \(promptSession) \(refreshed) \(file) worker \(session.id)")
        if which == "T1", let workerMeter {
            session.emit(.text(workerMeter + "\n"))
        }
        session.emit(.text("LOOP-TASK-DONE\n"))
        session.emit(.finished)
    }
    let loop = try ProductCodingLoop(
        projectRoot: root,
        driver: driver,
        planner: LoopPlanner(
            dissect: { _ in tasks },
            orchestratorTurn: { _ in
                calls.value += 1
                guard calls.value == 1, let meter else { return "" }
                let paths = try? LoopStore.ensure(projectRoot: root)
                if let paths {
                    try? LoopStore.appendSession(paths: paths, id: "sc-001", text: "orch note sc-001\n")
                }
                return meter
            }),
        verifier: FixedVerifier(codes: [0]),
        modelName: "TestModel",
        now: { Date(timeIntervalSince1970: 1_780_000_000) })
    try await loop.setup()
    try await loop.submit(problem: "orchestrator context")
    var on = LoopSessionMode()
    on.toggle()
    let handoff = HandoffDocument.parse(
        try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
    return OrchestratorContextRun(
        loop: loop,
        driver: driver,
        taskPrompts: await loop.promptsSent().filter { $0.contains("ultracode") },
        notes: notes.values,
        spawnedIDs: driver.spawned.map(\.id),
        tasks: handoff.tasks,
        findings: try String(contentsOf: root.appendingPathComponent(".loop/findings.md"), encoding: .utf8),
        findingsPointerAtPrompts: pointers.values,
        iconOn: await loop.iconStatus(mode: on),
        iconOff: await loop.iconStatus(mode: LoopSessionMode()),
        orchestratorRotated: await loop.orchestratorRotated,
        workerRotated: await loop.workerRotated,
        phase: await loop.phase,
        sessionOne: sessionOne,
        statusLine: handoff.statusLine)
}

private struct TwoTaskRun {
    var workerIDs: [String]
    var spawnedIDs: [String]
    var tasks: [LoopTask]
    var findings: String
    var sessionOne: URL
    var statusLine: String
    var workerRotated: Bool
    var orchestratorRotated: Bool
    var iconOn: LoopIconStatus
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
    var on = LoopSessionMode()
    on.toggle()
    return TwoTaskRun(
        workerIDs: seen.values,
        spawnedIDs: driver.spawned.map(\.id),
        tasks: handoff.tasks,
        findings: findings,
        sessionOne: root.appendingPathComponent(".loop/findings.md.sc-001"),
        statusLine: handoff.statusLine,
        workerRotated: await loop.workerRotated,
        orchestratorRotated: await loop.orchestratorRotated,
        iconOn: await loop.iconStatus(mode: on))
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

private final class CallBox: @unchecked Sendable {
    var value = 0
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
