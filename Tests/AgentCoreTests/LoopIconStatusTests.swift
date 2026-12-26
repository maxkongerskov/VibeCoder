//
//  LoopIconStatusTests.swift
//
//  Loop icon status. First match wins: off, running, blocked, rotated, idle.
//

import XCTest
@testable import AgentCore

final class LoopIconStatusTests: XCTestCase {

    func testOffBeatsRunningBlockedAndRotated() async throws {
        let on = modeOn()
        XCTAssertTrue(on.enabled)
        XCTAssertTrue(on.routesToOrchestrator)
        let off = LoopSessionMode()
        XCTAssertFalse(off.enabled)

        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let gate = StepGate()
        let prompts = Counter()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            prompts.value += 1
            if prompts.value == 2 {
                gate.pause(step: 2)
            }
            if prompts.value == 1 {
                session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 50) + "\n"))
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(root: root, tasks: tasks, driver: driver, verifier: FixedVerifier(codes: [0, 0]))
        try await loop.setup()

        async let submit: Void = loop.submit(problem: "two steps")
        await gate.wait(step: 2)
        let phase = await loop.phase
        let rotatedWhileRunning = await loop.workerRotated
        let offWhileRunning = await loop.iconStatus(mode: off)
        let onWhileRunning = await loop.iconStatus(mode: on)
        XCTAssertEqual(phase, .running)
        XCTAssertTrue(rotatedWhileRunning)
        XCTAssertEqual(offWhileRunning, .off)
        XCTAssertEqual(onWhileRunning, .running)
        gate.resume(step: 2)
        try await submit

        let offAfter = await loop.iconStatus(mode: off)
        let onAfter = await loop.iconStatus(mode: on)
        var toggledOff = modeOn()
        toggledOff.toggle()
        let toggledOffStatus = await loop.iconStatus(mode: toggledOff)
        XCTAssertEqual(offAfter, .off)
        XCTAssertEqual(onAfter, .rotated)
        XCTAssertEqual(toggledOffStatus, .off)
    }

    func testRunningBeatsABlockedTask() async throws {
        let on = modeOn()
        let off = LoopSessionMode()
        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let gate = StepGate()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            if prompt.contains("Task T2") {
                gate.pause(step: 1)
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(
            root: root,
            tasks: tasks,
            driver: driver,
            verifier: FixedVerifier(codes: [7, 7, 7, 0]))
        try await loop.setup()

        async let submit: Void = loop.submit(problem: "block then continue")
        await gate.wait(step: 1)
        let phase = await loop.phase
        let statuses = await loop.handoff().tasks.map(\.status)
        let rotated = await loop.workerRotated
        let onStatus = await loop.iconStatus(mode: on)
        let offStatus = await loop.iconStatus(mode: off)
        let file = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(phase, .running)
        XCTAssertEqual(statuses, [.blocked, .inProgress])
        XCTAssertEqual(file.tasks.map(\.status), [.blocked, .inProgress])
        XCTAssertEqual(file.blockedCount, 1)
        XCTAssertEqual(file.statusLine, ProductCodingLoop.blockedStatusLine)
        XCTAssertFalse(rotated)
        XCTAssertEqual(onStatus, .running)
        XCTAssertEqual(offStatus, .off)
        gate.resume(step: 1)
        try await submit

        let afterPhase = await loop.phase
        let afterOn = await loop.iconStatus(mode: on)
        let afterOff = await loop.iconStatus(mode: off)
        let settledLine = await loop.handoff().statusLine
        XCTAssertEqual(afterPhase, .awaitingTask)
        XCTAssertEqual(afterOn, .blocked)
        XCTAssertEqual(afterOff, .off)
        XCTAssertEqual(settledLine, ProductCodingLoop.blockedStatusLine)
    }

    func testBlockedBeatsRotatedAndALaterTaskDoesNotClearIt() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            if prompt.contains("Task T1") {
                session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 50) + "\n"))
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(
            root: root,
            tasks: tasks,
            driver: driver,
            verifier: FixedVerifier(codes: [0, 7, 7, 7]))
        try await loop.setup()
        try await loop.submit(problem: "rotate then block")

        let rotated = await loop.workerRotated
        let statuses = await loop.handoff().tasks.map(\.status)
        let phase = await loop.phase
        let onStatus = await loop.iconStatus(mode: on)
        let offStatus = await loop.iconStatus(mode: LoopSessionMode())
        XCTAssertTrue(rotated)
        XCTAssertEqual(statuses, [.done, .blocked])
        let settledLine = await loop.handoff().statusLine
        XCTAssertEqual(phase, .awaitingTask)
        XCTAssertEqual(onStatus, .blocked)
        XCTAssertEqual(offStatus, .off)
        XCTAssertEqual(settledLine, ProductCodingLoop.blockedStatusLine)
    }

    func testFiftyPercentRunIsRotatedUntilTheNextSubmitStarts() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let gate = StepGate()
        let prompts = Counter()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            prompts.value += 1
            let step = prompts.value
            if step == 2 || step == 3 {
                gate.pause(step: step)
            }
            if step == 1 {
                session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 50) + "\n"))
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(root: root, tasks: tasks, driver: driver, verifier: FixedVerifier(codes: [0]))
        try await loop.setup()
        let setupPhase = await loop.phase
        let setupRotated = await loop.workerRotated
        let setupStatus = await loop.iconStatus(mode: on)
        XCTAssertEqual(setupPhase, .awaitingTask)
        XCTAssertFalse(setupRotated)
        XCTAssertEqual(setupStatus, .idle)

        async let first: Void = loop.submit(problem: "fifty")
        await gate.wait(step: 2)
        let midRotated = await loop.workerRotated
        let midStatus = await loop.iconStatus(mode: on)
        XCTAssertTrue(midRotated)
        XCTAssertEqual(midStatus, .running)
        gate.resume(step: 2)
        try await first

        let afterRotated = await loop.workerRotated
        let afterPhase = await loop.phase
        let afterOn = await loop.iconStatus(mode: on)
        let afterOff = await loop.iconStatus(mode: LoopSessionMode())
        XCTAssertTrue(afterRotated)
        XCTAssertEqual(afterPhase, .awaitingTask)
        XCTAssertEqual(afterOn, .rotated)
        XCTAssertEqual(afterOff, .off)

        async let second: Void = loop.submit(problem: "again")
        await gate.wait(step: 3)
        let nextPhase = await loop.phase
        let nextRotated = await loop.workerRotated
        let nextStatus = await loop.iconStatus(mode: on)
        XCTAssertEqual(nextPhase, .running)
        XCTAssertFalse(nextRotated)
        XCTAssertEqual(nextStatus, .running)
        gate.resume(step: 3)
        try await second

        let cleared = await loop.workerRotated
        let clearedStatus = await loop.iconStatus(mode: on)
        XCTAssertFalse(cleared)
        XCTAssertEqual(clearedStatus, .idle)
    }

    func testFortyNinePercentRunStaysIdle() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            if prompt.contains("Task T1") {
                session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 49) + "\n"))
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(root: root, tasks: tasks, driver: driver, verifier: FixedVerifier(codes: [0]))
        try await loop.setup()
        try await loop.submit(problem: "forty nine")

        let rotated = await loop.workerRotated
        let statuses = await loop.handoff().tasks.map(\.status)
        let phase = await loop.phase
        let status = await loop.iconStatus(mode: on)
        XCTAssertFalse(rotated)
        XCTAssertEqual(statuses, [.done, .done])
        XCTAssertEqual(phase, .awaitingTask)
        XCTAssertEqual(status, .idle)
    }

    func testAwaitingPhasesAreIdleUnlessATaskIsBlocked() async throws {
        let on = modeOn()
        let empty = try tempRoot()
        let idleDriver = ScriptedLoopDriver { _, _ in }
        let idleLoop = try makeLoop(
            root: empty,
            tasks: [],
            driver: idleDriver,
            verifier: FixedVerifier(codes: [0]))
        let idlePhase = await idleLoop.phase
        let idleOn = await idleLoop.iconStatus(mode: on)
        let idleOff = await idleLoop.iconStatus(mode: LoopSessionMode())
        XCTAssertEqual(idlePhase, .idle)
        XCTAssertEqual(idleOn, .idle)
        XCTAssertEqual(idleOff, .off)
        try await idleLoop.setup()
        let awaitingPhase = await idleLoop.phase
        let awaitingStatus = await idleLoop.iconStatus(mode: on)
        XCTAssertEqual(awaitingPhase, .awaitingTask)
        XCTAssertEqual(awaitingStatus, .idle)

        let parkedRoot = try tempRoot()
        let paths = try LoopStore.ensure(projectRoot: parkedRoot)
        let parked = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read findings",
            tasks: [LoopTask(id: "OLD", severity: "high", path: parkedRoot.path, goal: "old work", status: .open)])
        try LoopStore.writeHandoff(paths: paths, text: parked.render())
        let parkedLoop = try makeLoop(
            root: parkedRoot,
            tasks: [],
            driver: ScriptedLoopDriver { _, _ in },
            verifier: FixedVerifier(codes: [0]))
        try await parkedLoop.setup()
        let parkedPhase = await parkedLoop.phase
        let parkedRotated = await parkedLoop.workerRotated
        let parkedStatus = await parkedLoop.iconStatus(mode: on)
        XCTAssertEqual(parkedPhase, .awaitingConfirmation)
        XCTAssertFalse(parkedRotated)
        XCTAssertEqual(parkedStatus, .idle)

        let blockedRoot = try tempRoot()
        let blockedPaths = try LoopStore.ensure(projectRoot: blockedRoot)
        let blocked = HandoffDocument(
            statusLine: "old",
            findingsPointer: "read findings",
            tasks: [LoopTask(id: "OLD", severity: "high", path: blockedRoot.path, goal: "stuck", status: .blocked)])
        try LoopStore.writeHandoff(paths: blockedPaths, text: blocked.render())
        let blockedLoop = try makeLoop(
            root: blockedRoot,
            tasks: [],
            driver: ScriptedLoopDriver { _, _ in },
            verifier: FixedVerifier(codes: [0]))
        try await blockedLoop.setup()
        let blockedPhase = await blockedLoop.phase
        let blockedStatus = await blockedLoop.iconStatus(mode: on)
        let blockedLine = await blockedLoop.handoff().statusLine
        XCTAssertEqual(blockedPhase, .awaitingTask)
        XCTAssertEqual(blockedStatus, .blocked)
        XCTAssertEqual(blockedLine, ProductCodingLoop.blockedStatusLine)
    }

    func testNewRunStaysRunningWhileTheReplacementTaskIsOnlyInProgress() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let paths = try LoopStore.ensure(projectRoot: root)
        let old = HandoffDocument(
            statusLine: "blocked",
            findingsPointer: "old",
            tasks: [LoopTask(id: "OLD", severity: "high", path: root.path, goal: "stuck", status: .blocked)])
        try LoopStore.writeHandoff(paths: paths, text: old.render())
        let gate = StepGate()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            gate.pause(step: 1)
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(
            root: root,
            tasks: [LoopTask(id: "T1", severity: "high", path: root.path, goal: "ship the parser", status: .open)],
            driver: driver,
            verifier: FixedVerifier(codes: [0]))
        try await loop.setup()
        let before = await loop.iconStatus(mode: on)
        XCTAssertEqual(before, .blocked)

        async let submit: Void = loop.submit(problem: "ship the parser")
        await gate.wait(step: 1)
        let phase = await loop.phase
        let icon = await loop.iconStatus(mode: on)
        let file = HandoffDocument.parse(
            try String(contentsOf: root.appendingPathComponent(".loop/handoff.md"), encoding: .utf8))
        XCTAssertEqual(phase, .running)
        XCTAssertEqual(icon, .running)
        XCTAssertEqual(file.blockedCount, 0)
        XCTAssertEqual(file.tasks.map(\.status), [.inProgress])
        XCTAssertEqual(file.tasks.first?.goal, "ship the parser")
        gate.resume(step: 1)
        try await submit
    }

    func testNonMeterRespawnDoesNotRotate() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let prompts = Counter()
        let driver = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            prompts.value += 1
            if prompts.value == 1 {
                session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 80) + "\n"))
                session.emit(.contextFull)
                return
            }
            session.emit(.text("LOOP-TASK-DONE\n"))
            session.emit(.finished)
        }
        let loop = try makeLoop(root: root, tasks: tasks, driver: driver, verifier: FixedVerifier(codes: [0]))
        try await loop.setup()
        try await loop.submit(problem: "context")
        let rotated = await loop.workerRotated
        let statuses = await loop.handoff().tasks.map(\.status)
        let status = await loop.iconStatus(mode: on)
        XCTAssertFalse(rotated)
        XCTAssertEqual(statuses, [.done])
        XCTAssertEqual(status, .idle)

        let missingRoot = try tempRoot()
        let missing = ScriptedLoopDriver { session, prompt in
            guard prompt.contains("Task ") else { return }
            session.emit(.missingUltracode)
        }
        let missingLoop = try makeLoop(
            root: missingRoot,
            tasks: [LoopTask(id: "T1", severity: "high", path: missingRoot.path, goal: "fix", status: .open)],
            driver: missing,
            verifier: FixedVerifier(codes: [0]))
        try await missingLoop.setup()
        try await missingLoop.submit(problem: "missing")
        let missingRotated = await missingLoop.workerRotated
        let missingTask = await missingLoop.handoff().tasks.first?.status
        let missingOn = await missingLoop.iconStatus(mode: on)
        let missingOff = await missingLoop.iconStatus(mode: LoopSessionMode())
        XCTAssertFalse(missingRotated)
        XCTAssertEqual(missingTask, .blocked)
        XCTAssertEqual(missingOn, .blocked)
        XCTAssertEqual(missingOff, .off)
    }

    func testOrchestratorContextAtFiftyShowsRotated() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "first", status: .open)]
        let loop = try makeLoop(
            root: root,
            tasks: tasks,
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [0]),
            orchestratorTurn: { _ in ProductCodingLoop.contextMeterLine(percent: 50) })
        try await loop.setup()
        try await loop.submit(problem: "orch fifty")
        let orchestratorRotated = await loop.orchestratorRotated
        let workerRotated = await loop.workerRotated
        let phase = await loop.phase
        let onStatus = await loop.iconStatus(mode: on)
        let offStatus = await loop.iconStatus(mode: LoopSessionMode())
        XCTAssertTrue(orchestratorRotated)
        XCTAssertFalse(workerRotated)
        XCTAssertEqual(phase, .awaitingTask)
        XCTAssertEqual(onStatus, .rotated)
        XCTAssertEqual(offStatus, .off)
    }

    func testBlockedBeatsOrchestratorContextRotate() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = [LoopTask(id: "T1", severity: "high", path: root.path, goal: "fix", status: .open)]
        let loop = try makeLoop(
            root: root,
            tasks: tasks,
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [7, 7, 7]),
            orchestratorTurn: { _ in ProductCodingLoop.contextMeterLine(percent: 50) })
        try await loop.setup()
        try await loop.submit(problem: "orch fifty then block")
        let orchestratorRotated = await loop.orchestratorRotated
        let statuses = await loop.handoff().tasks.map(\.status)
        let onStatus = await loop.iconStatus(mode: on)
        let offStatus = await loop.iconStatus(mode: LoopSessionMode())
        let settledLine = await loop.handoff().statusLine
        XCTAssertTrue(orchestratorRotated)
        XCTAssertEqual(statuses, [.blocked])
        XCTAssertEqual(onStatus, .blocked)
        XCTAssertEqual(offStatus, .off)
        XCTAssertEqual(settledLine, ProductCodingLoop.blockedStatusLine)
    }

    func testOrchestratorContextAtFortyNineStaysIdle() async throws {
        let on = modeOn()
        let root = try tempRoot()
        let tasks = twoTasks(root: root)
        let loop = try makeLoop(
            root: root,
            tasks: tasks,
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [0]),
            orchestratorTurn: { _ in ProductCodingLoop.contextMeterLine(percent: 49) })
        try await loop.setup()
        try await loop.submit(problem: "orch forty nine")
        let orchestratorRotated = await loop.orchestratorRotated
        let workerRotated = await loop.workerRotated
        let status = await loop.iconStatus(mode: on)
        XCTAssertFalse(orchestratorRotated)
        XCTAssertFalse(workerRotated)
        XCTAssertEqual(status, .idle)
    }

    func testContextRotateSignalsShareTheRotatedIconAndDistinctStatusLines() async throws {
        let on = modeOn()
        let off = LoopSessionMode()

        let workerRoot = try tempRoot()
        let workerLoop = try makeLoop(
            root: workerRoot,
            tasks: twoTasks(root: workerRoot),
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                if prompt.contains("Task T1") {
                    session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 50) + "\n"))
                }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [0, 0]))
        try await workerLoop.setup()
        try await workerLoop.submit(problem: "worker fifty")
        let workerIcon = await workerLoop.iconStatus(mode: on)
        let workerOff = await workerLoop.iconStatus(mode: off)
        let workerStatus = await workerLoop.handoff().statusLine
        let workerFlag = await workerLoop.workerRotated
        let workerOrchFlag = await workerLoop.orchestratorRotated

        let orchRoot = try tempRoot()
        let orchLoop = try makeLoop(
            root: orchRoot,
            tasks: [LoopTask(id: "T1", severity: "high", path: orchRoot.path, goal: "first", status: .open)],
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [0]),
            orchestratorTurn: { _ in ProductCodingLoop.contextMeterLine(percent: 50) })
        try await orchLoop.setup()
        try await orchLoop.submit(problem: "orch fifty")
        let orchIcon = await orchLoop.iconStatus(mode: on)
        let orchOff = await orchLoop.iconStatus(mode: off)
        let orchStatus = await orchLoop.handoff().statusLine
        let orchFlag = await orchLoop.orchestratorRotated
        let orchWorkerFlag = await orchLoop.workerRotated

        let bothRoot = try tempRoot()
        let bothLoop = try makeLoop(
            root: bothRoot,
            tasks: twoTasks(root: bothRoot),
            driver: ScriptedLoopDriver { session, prompt in
                guard prompt.contains("Task ") else { return }
                if prompt.contains("Task T1") {
                    session.emit(.text(ProductCodingLoop.contextMeterLine(percent: 50) + "\n"))
                }
                session.emit(.text("LOOP-TASK-DONE\n"))
                session.emit(.finished)
            },
            verifier: FixedVerifier(codes: [0, 0]),
            orchestratorTurn: { _ in
                let paths = try? LoopStore.ensure(projectRoot: bothRoot)
                if let paths {
                    try? LoopStore.appendSession(paths: paths, id: "sc-001", text: "orch note sc-001\n")
                }
                return ProductCodingLoop.contextMeterLine(percent: 50)
            })
        try await bothLoop.setup()
        try await bothLoop.submit(problem: "both fifty")
        let bothIcon = await bothLoop.iconStatus(mode: on)
        let bothOff = await bothLoop.iconStatus(mode: off)
        let bothStatus = await bothLoop.handoff().statusLine
        let bothWorker = await bothLoop.workerRotated
        let bothOrch = await bothLoop.orchestratorRotated

        XCTAssertEqual(workerIcon, .rotated)
        XCTAssertEqual(orchIcon, .rotated)
        XCTAssertEqual(bothIcon, .rotated)
        XCTAssertEqual(workerIcon, orchIcon)
        XCTAssertEqual(bothIcon, workerIcon)
        XCTAssertEqual(workerOff, .off)
        XCTAssertEqual(orchOff, .off)
        XCTAssertEqual(bothOff, .off)
        XCTAssertTrue(workerFlag)
        XCTAssertFalse(workerOrchFlag)
        XCTAssertTrue(orchFlag)
        XCTAssertFalse(orchWorkerFlag)
        XCTAssertTrue(bothWorker)
        XCTAssertTrue(bothOrch)
        XCTAssertEqual(workerStatus, "worker handoff refreshed")
        XCTAssertEqual(orchStatus, "orchestrator handoff refreshed")
        XCTAssertNotEqual(workerStatus, orchStatus)
        XCTAssertEqual(bothStatus, "orchestrator handoff refreshed; worker handoff refreshed")
        XCTAssertEqual(workerStatus, ProductCodingLoop.rotateStatusLine(orchestrator: false, worker: true))
        XCTAssertEqual(orchStatus, ProductCodingLoop.rotateStatusLine(orchestrator: true, worker: false))
        XCTAssertEqual(bothStatus, ProductCodingLoop.rotateStatusLine(orchestrator: true, worker: true))
        XCTAssertNil(ProductCodingLoop.rotateStatusLine(orchestrator: false, worker: false))
        XCTAssertTrue(ProductCodingLoop.showsRotated(orchestrator: false, worker: true))
        XCTAssertTrue(ProductCodingLoop.showsRotated(orchestrator: true, worker: false))
        XCTAssertTrue(ProductCodingLoop.showsRotated(orchestrator: true, worker: true))
        XCTAssertFalse(ProductCodingLoop.showsRotated(orchestrator: false, worker: false))
    }
}

private func modeOn() -> LoopSessionMode {
    var mode = LoopSessionMode()
    mode.toggle()
    return mode
}

private func tempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("icon-status-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func twoTasks(root: URL) -> [LoopTask] {
    [
        LoopTask(id: "T1", severity: "high", path: root.path, goal: "first", status: .open),
        LoopTask(id: "T2", severity: "low", path: root.path, goal: "second", status: .open),
    ]
}

private func makeLoop(
    root: URL,
    tasks: [LoopTask],
    driver: ScriptedLoopDriver,
    verifier: FixedVerifier,
    orchestratorTurn: @escaping @Sendable (String) async -> String = { _ in "" }
) throws -> ProductCodingLoop {
    try ProductCodingLoop(
        projectRoot: root,
        driver: driver,
        planner: LoopPlanner(dissect: { _ in tasks }, orchestratorTurn: orchestratorTurn),
        verifier: verifier,
        modelName: "TestModel",
        now: { Date(timeIntervalSince1970: 1_780_000_000) })
}

private final class Counter: @unchecked Sendable {
    var value = 0
}

private final class StepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var releases: [Int: DispatchSemaphore] = [:]

    func pause(step: Int) {
        let semaphore = DispatchSemaphore(value: 0)
        lock.lock()
        releases[step] = semaphore
        arrived.insert(step)
        let waiter = waiters.removeValue(forKey: step)
        lock.unlock()
        waiter?.resume()
        semaphore.wait()
    }

    func wait(step: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if arrived.contains(step) {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters[step] = continuation
            lock.unlock()
        }
    }

    func resume(step: Int) {
        lock.lock()
        let semaphore = releases.removeValue(forKey: step)
        lock.unlock()
        semaphore?.signal()
    }
}

private final class FixedVerifier: LoopVerifying, @unchecked Sendable {
    let codes: [Int32]
    private var calls = 0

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
