//
//  ProductCodingLoop.swift
//
//  In-process orchestrator and worker. The worker is a session object
//  with an output stream. No terminal and no external app.
//

import Foundation

public enum CodingLoopPhase: String, Sendable, Equatable {
    case idle
    case awaitingTask
    case awaitingConfirmation
    case running
    case stopped
}

/// What the loop icon shows. First match wins.
public enum LoopIconStatus: String, Sendable, Equatable {
    case off
    case running
    case blocked
    case rotated
    case idle
}

public enum WorkerSignal: Sendable, Equatable {
    case text(String)
    case finished
    case contextFull
    case missingUltracode
}

public protocol LoopWorkerSession: Sendable {
    var id: String { get }
    var modelName: String { get }
    func send(_ prompt: String) async
    func nextSignal() async -> WorkerSignal?
    func cancel() async
}

public protocol LoopWorkerDriving: Sendable {
    func spawn(sessionID: String, modelName: String) async -> any LoopWorkerSession
}

public struct LoopPlanner: Sendable {
    public var dissect: @Sendable (String) async -> [LoopTask]
    /// Orchestrator turn text. `LOOP-CONTEXT-PERCENT` at 50 or more refreshes this loop.
    public var orchestratorTurn: @Sendable (String) async -> String

    public init(
        dissect: @escaping @Sendable (String) async -> [LoopTask],
        orchestratorTurn: @escaping @Sendable (String) async -> String = { _ in "" }
    ) {
        self.dissect = dissect
        self.orchestratorTurn = orchestratorTurn
    }
}

public actor ProductCodingLoop {
    public static let failureCap = 3
    public static let respawnCap = 3
    public static let exchangeRotate = 15

    /// Splits a problem into tasks. The worker prompt is `taskPrompt` and starts with `ultracode`.
    public static func orchestratorPrompt(problem: String, path: String) -> String {
        """
        You are the orchestrator. You never write code yourself. Every implementation task goes to the worker agent.
        Split this problem into the smallest testable tasks.
        Reply with one line per task and no other text:
        TASK <id> | <severity> | <path> | <goal>
        Use path \(path) when a file is not known.
        Problem:
        \(problem)
        """
    }

    /// One line of worker output when the turn reported both usage and an advertised context length.
    public static func contextMeterLine(percent: Int) -> String {
        "\(contextMeterPrefix)\(percent)"
    }

    /// `promptTokens / advertisedContextLength`, only when the model advertised a length.
    public static func contextPercent(promptTokens: Int, advertisedContextLength: Int?) -> Int? {
        guard let advertisedContextLength, advertisedContextLength > 0 else { return nil }
        return Int((Int64(promptTokens) * 100) / Int64(advertisedContextLength))
    }

    private static let contextMeterPrefix = "LOOP-CONTEXT-PERCENT "

    /// Last meter the worker actually wrote. Nil when that turn reported none.
    static func reportedContextPercent(in output: String) -> Int? {
        var found: Int?
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(contextMeterPrefix) else { continue }
            let rest = line.dropFirst(contextMeterPrefix.count).trimmingCharacters(in: .whitespaces)
            if let value = Int(rest) {
                found = value
            }
        }
        return found
    }

    /// Handoff status for a session refresh. Nil when neither role rotated.
    /// A non-nil line is the `.rotated` icon class. The words name the role.
    public static func rotateStatusLine(orchestrator: Bool, worker: Bool) -> String? {
        switch (orchestrator, worker) {
        case (false, false):
            return nil
        case (true, false):
            return "orchestrator handoff refreshed"
        case (false, true):
            return "worker handoff refreshed"
        case (true, true):
            return "orchestrator handoff refreshed; worker handoff refreshed"
        }
    }

    /// Either role's refresh is the same icon class.
    public static func showsRotated(orchestrator: Bool, worker: Bool) -> Bool {
        rotateStatusLine(orchestrator: orchestrator, worker: worker) != nil
    }

    /// Handoff status once a task is blocked. The chat banner uses a longer sentence.
    public static let blockedStatusLine = "blocked"

    /// Handoff status when the only planned task is a short greeting.
    public static let needsRealProblemStatus = "awaiting a task. Code mode needs a real problem"

    public private(set) var phase: CodingLoopPhase = .idle
    /// True only after this submit respawned a worker for a finished task at 50 percent or more.
    public private(set) var workerRotated = false
    /// True after `rotateSelf` in this submit. Cleared when the next submit starts.
    public private(set) var orchestratorRotated = false
    public private(set) var sessionID: String = ""
    public let projectRoot: URL

    private let paths: LoopPaths
    private let driver: any LoopWorkerDriving
    private let planner: LoopPlanner
    private let verifier: any LoopVerifying
    private let modelName: String
    private let now: @Sendable () -> Date
    private var worker: (any LoopWorkerSession)?
    private var document: HandoffDocument
    /// Fired after a blocked task is written to handoff.md, so the host can refresh the icon.
    private var blockedRefresh: (@Sendable () -> Void)?
    private var exchanges = 0
    private var sentPrompts: [String] = []
    /// First findings.md line that belongs to the problem passed to `submit`.
    private var readFromLine = 1

    public init(
        projectRoot: URL,
        driver: any LoopWorkerDriving,
        planner: LoopPlanner,
        verifier: any LoopVerifying,
        modelName: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.projectRoot = projectRoot
        self.paths = try LoopStore.ensure(projectRoot: projectRoot)
        self.driver = driver
        self.planner = planner
        self.verifier = verifier
        self.modelName = modelName
        self.now = now
        let existing = try LoopStore.read(paths.handoff)
        self.document = HandoffDocument.parse(existing)
    }

    public func promptsSent() -> [String] { sentPrompts }

    public func handoff() -> HandoffDocument { document }

    /// Host hook. Runs after the blocked task is already in the handoff file.
    public func setBlockedRefresh(_ hook: @escaping @Sendable () -> Void) {
        blockedRefresh = hook
    }

    /// Icon status for this loop. Mode off wins, then running, blocked, either role's rotate, otherwise idle.
    public func iconStatus(mode: LoopSessionMode) -> LoopIconStatus {
        if !mode.enabled {
            return .off
        }
        if phase == .running {
            return .running
        }
        if document.tasks.contains(where: { $0.status == .blocked }) {
            return .blocked
        }
        if Self.showsRotated(orchestrator: orchestratorRotated, worker: workerRotated) {
            return .rotated
        }
        return .idle
    }

    /// Create the loop files if needed, spawn an idle worker, and wait.
    /// Parked tasks are left untouched.
    public func setup() async throws {
        let existing = try LoopStore.read(paths.handoff)
        document = HandoffDocument.parse(existing)
        sessionID = try LoopStore.nextSessionID(paths: paths)
        worker = await driver.spawn(sessionID: sessionID, modelName: modelName)
        let idle = idlePrompt()
        sentPrompts.append(idle)
        await worker?.send(idle)
        _ = await collect(applyTo: nil)
        let unfinished = document.tasks.contains {
            $0.status == .open || $0.status == .inProgress
        }
        if unfinished {
            document.statusLine = "parked tasks are waiting for confirmation"
            phase = .awaitingConfirmation
        } else if document.tasks.contains(where: { $0.status == .blocked }) {
            document.statusLine = Self.blockedStatusLine
            if document.findingsPointer.isEmpty {
                document.findingsPointer = findingsPointerText()
            }
            phase = .awaitingTask
        } else {
            document.statusLine = "awaiting a task"
            if document.findingsPointer.isEmpty {
                document.findingsPointer = findingsPointerText()
            }
            phase = .awaitingTask
        }
        try persistHandoff()
    }

    /// Resume parked tasks. Does nothing when a new problem is required.
    public func confirmParked() async throws {
        guard phase == .awaitingConfirmation || phase == .awaitingTask else { return }
        phase = .running
        try await driveOpenTasks()
    }

    /// A new human problem. Replaces the task list and runs it.
    /// Leftover `findings.md.*` files are archived first so the new pointer
    /// does not treat them as this problem. `confirmParked` does not archive.
    public func submit(problem: String) async throws {
        workerRotated = false
        orchestratorRotated = false
        try archivePriorSessions()
        let tasks = await planner.dissect(problem)
        let orchestratorTurn = await planner.orchestratorTurn(problem)
        let parked = document.tasks
            .filter { $0.status == .open || $0.status == .inProgress }
            .map(\.id)
        if Self.isGreetingFallback(tasks) {
            try archivePriorSessions()
            document.tasks = []
            document.findingsPointer = findingsPointerText()
            document.statusLine = Self.needsRealProblemStatus
            phase = .awaitingTask
            try persistHandoff()
            return
        }
        document.tasks = tasks
        if parked.isEmpty {
            document.statusLine = "working"
        } else {
            document.statusLine = "new problem replaced parked tasks: \(parked.joined(separator: ", "))"
        }
        document.findingsPointer = findingsPointerText()
        phase = .running
        try persistHandoff()
        if let percent = Self.reportedContextPercent(in: orchestratorTurn), percent >= 50 {
            try rotateSelf()
        }
        try await driveOpenTasks()
    }

    // MARK: - Drive

    private func driveOpenTasks() async throws {
        while let index = document.tasks.firstIndex(where: {
            $0.status == .open || $0.status == .inProgress
        }) {
            try await runOne(index: index)
            if exchanges >= Self.exchangeRotate {
                try rotateSelf()
            }
        }
        if phase != .stopped {
            if document.tasks.contains(where: { $0.status == .blocked }) {
                document.statusLine = Self.blockedStatusLine
            } else if let line = Self.rotateStatusLine(orchestrator: orchestratorRotated, worker: workerRotated) {
                document.statusLine = line
            } else {
                document.statusLine = "awaiting a task"
            }
            phase = .awaitingTask
            try persistHandoff()
        }
    }

    private func runOne(index: Int) async throws {
        document.tasks[index].status = .inProgress
        try persistHandoff()
        var failures = document.tasks[index].failureCount
        var respawns = document.tasks[index].respawnCount

        while document.tasks[index].status == .inProgress {
            let task = document.tasks[index]
            let prompt = taskPrompt(task)
            guard prompt.contains("ultracode"),
                  let ultra = prompt.range(of: "ultracode"),
                  let taskWord = prompt.range(of: "Task \(task.id)"),
                  ultra.lowerBound < taskWord.lowerBound else {
                respawns += 1
                document.tasks[index].respawnCount = respawns
                if respawns >= Self.respawnCap {
                    try markBlocked(index: index)
                    return
                }
                try await respawnWorker()
                continue
            }

            try LoopStore.appendSession(
                paths: paths,
                id: sessionID,
                text: LoopStore.sessionHeader(
                    id: sessionID,
                    model: modelName,
                    date: now(),
                    task: "\(task.id) \(task.goal)"))
            sentPrompts.append(prompt)
            exchanges += 1
            await worker?.send(prompt)
            let outcome = await collect(applyTo: index)

            let finishedText: String
            switch outcome {
            case .missingUltracode, .contextFull:
                respawns += 1
                document.tasks[index].respawnCount = respawns
                try persistHandoff()
                if respawns >= Self.respawnCap {
                    try markBlocked(index: index)
                    return
                }
                try await respawnWorker()
                continue
            case .finished(let text) where LoopWorkerReport.isBlocked(text):
                failures += 1
                document.tasks[index].failureCount = failures
                let recorded = text.hasSuffix("\n") ? text : text + "\n"
                try LoopStore.appendSession(paths: paths, id: sessionID, text: recorded)
                try markBlocked(index: index)
                try rotateSessions()
                try persistHandoff()
                return
            case .finished(let text):
                finishedText = text
            }

            let verify = await verifier.verify(projectRoot: projectRoot)
            if verify.missingCommand {
                try LoopStore.appendSession(
                    paths: paths,
                    id: sessionID,
                    text: verify.output + "\n")
                try markBlocked(index: index)
                try rotateSessions()
                try persistHandoff()
                return
            }
            if verify.exitCode == 0 {
                document.tasks[index].status = .done
                try persistHandoff()
                try rotateSessions()
                if let percent = Self.reportedContextPercent(in: finishedText), percent >= 50 {
                    try await respawnWorker()
                    workerRotated = true
                    try publishRotateStatus()
                }
                return
            }
            failures += 1
            document.tasks[index].failureCount = failures
            try LoopStore.appendSession(
                paths: paths,
                id: sessionID,
                text: verify.output)
            try persistHandoff()
            if failures >= Self.failureCap {
                try markBlocked(index: index)
                try rotateSessions()
                try persistHandoff()
                return
            }
        }
    }

    private enum Delivery {
        case finished(String)
        case contextFull
        case missingUltracode
    }

    private func collect(applyTo index: Int?) async -> Delivery {
        guard let worker else { return .finished("") }
        var pending = ""
        var all = ""
        while let signal = await worker.nextSignal() {
            switch signal {
            case .text(let chunk):
                all += chunk
                pending += chunk
                if let index {
                    pending = applyLines(pending, taskIndex: index)
                }
            case .finished:
                if let index, !pending.isEmpty {
                    _ = applyLines(pending + "\n", taskIndex: index)
                }
                return .finished(all)
            case .contextFull:
                if let index, !pending.isEmpty {
                    _ = applyLines(pending + "\n", taskIndex: index)
                }
                return .contextFull
            case .missingUltracode:
                return .missingUltracode
            }
        }
        return .finished(all)
    }

    private func applyLines(_ buffer: String, taskIndex: Int) -> String {
        var rest = buffer
        while let newline = rest.firstIndex(of: "\n") {
            let line = String(rest[..<newline])
            rest = String(rest[rest.index(after: newline)...])
            if HandoffDocument.applyWorkerLine(line, to: &document.tasks[taskIndex]) {
                try? persistHandoff()
            }
        }
        return rest
    }

    private func respawnWorker() async throws {
        await worker?.cancel()
        try rotateSessions()
        sessionID = try LoopStore.nextSessionID(paths: paths)
        worker = await driver.spawn(sessionID: sessionID, modelName: modelName)
        exchanges = 0
    }

    private func rotateSelf() throws {
        try rotateSessions()
        sessionID = try LoopStore.nextSessionID(paths: paths)
        exchanges = 0
        orchestratorRotated = true
        try publishRotateStatus()
    }

    /// Writes the shared rotate status for whichever flags are set.
    private func publishRotateStatus() throws {
        guard let line = Self.rotateStatusLine(orchestrator: orchestratorRotated, worker: workerRotated) else {
            return
        }
        document.statusLine = line
        try persistHandoff()
    }

    private func rotateSessions() throws {
        try LoopStore.rotateSessionFiles(paths: paths)
        document.findingsPointer = findingsPointerText()
    }

    /// Writes the task as blocked, then tells the host. The file is updated before the hook runs.
    private func markBlocked(index: Int) throws {
        guard document.tasks.indices.contains(index) else { return }
        document.tasks[index].status = .blocked
        document.statusLine = Self.blockedStatusLine
        try persistHandoff()
        blockedRefresh?()
    }

    private func persistHandoff() throws {
        try LoopStore.writeHandoff(paths: paths, text: document.render())
    }

    /// Merges leftover session files into findings.md and moves the read
    /// boundary to the first line that is not that archive.
    private func archivePriorSessions() throws {
        try LoopStore.rotateSessionFiles(paths: paths)
        let findings = (try? LoopStore.read(paths.findings)) ?? ""
        readFromLine = Self.nextFindingsLine(after: findings)
    }

    static func nextFindingsLine(after findings: String) -> Int {
        if findings.isEmpty { return 1 }
        var parts = findings.components(separatedBy: "\n")
        if findings.hasSuffix("\n"), parts.last?.isEmpty == true {
            parts.removeLast()
        }
        return parts.count + 1
    }

    /// True when the planner produced only the fallback T1 and its goal is a short hello.
    static func isGreetingFallback(_ tasks: [LoopTask]) -> Bool {
        guard tasks.count == 1, let task = tasks.first else { return false }
        guard task.id == "T1", task.subitems.isEmpty else { return false }
        guard task.status == .open || task.status == .inProgress else { return false }
        return isTrivialGreetingGoal(task.goal)
    }

    static func isTrivialGreetingGoal(_ raw: String) -> Bool {
        let tokens = greetingTokens(raw)
        guard (1...6).contains(tokens.count) else { return false }
        if greetingPhrases.contains(tokens.joined(separator: " ")) { return true }
        guard tokens.contains(where: { greetingCores.contains($0) }) else { return false }
        return tokens.allSatisfy { greetingCores.contains($0) || greetingFillers.contains($0) }
    }

    private static func greetingTokens(_ raw: String) -> [String] {
        let cleaned = raw.lowercased().map { character -> Character in
            if character.isLetter || character.isNumber { return character }
            return " "
        }
        return String(cleaned).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static let greetingCores: Set<String> = [
        "hey", "hi", "hii", "hello", "hiya", "heya", "bro", "bros",
        "thanks", "thank", "thankyou", "yo", "sup", "howdy", "hola",
        "cheers", "ty", "thx", "gm", "wassup", "whatsup", "whats",
    ]

    private static let greetingFillers: Set<String> = [
        "you", "there", "ya", "yah", "man", "dude", "guys", "good",
        "morning", "afternoon", "evening", "night", "what", "up",
        "is", "it", "for", "the", "a", "an", "your", "all", "so",
        "much", "very", "please", "pls", "u", "mate", "friend",
        "buddy", "pal", "help", "and", "my", "just", "saying", "to",
        "too", "again", "how", "are", "doing", "going", "today",
    ]

    private static let greetingPhrases: Set<String> = [
        "good morning", "good afternoon", "good evening", "good night",
        "how are you", "hows it going", "how is it going",
        "whats up", "what is up", "thank you",
    ]

    private func findingsPointerText() -> String {
        let findings = (try? LoopStore.read(paths.findings)) ?? ""
        let lines = findings.isEmpty ? 0 : findings.components(separatedBy: "\n").count
        if lines == 0 {
            return ".loop/findings.md is empty. Read it from the start."
        }
        let detail = "Detail for session \(sessionID) is in .loop/findings.md.\(sessionID) until rotation."
        if readFromLine <= 1 {
            return ".loop/findings.md has \(lines) lines. Read it from the start. \(detail)"
        }
        return ".loop/findings.md has \(lines) lines. Read it from line \(readFromLine). Do not treat earlier lines as this problem. \(detail)"
    }

    private func idlePrompt() -> String {
        "Session \(sessionID). You are the in-process worker. No task is assigned. Do not edit files. Reply READY \(sessionID)."
    }

    private func taskPrompt(_ task: LoopTask) -> String {
        """
        ultracode
        Session \(sessionID). Pointer: \(document.findingsPointer) Write only .loop/findings.md.\(sessionID). Do not write findings.md or handoff.md. Do not modify files outside \(task.path).
        Task \(task.id): \(task.goal)
        Before other work, emit one line per sub-item: SUBITEM <id> | <goal> | open
        When a sub-item finishes: SUBITEM-UPDATE <id> | done
        When the task work is finished emit LOOP-TASK-DONE
        """
    }
}

// MARK: - In-process worker

public final class CallbackLoopDriver: LoopWorkerDriving, @unchecked Sendable {
    public var modelName: String
    private let run: @Sendable (String) async -> String

    public init(modelName: String, run: @escaping @Sendable (String) async -> String) {
        self.modelName = modelName
        self.run = run
    }

    public func spawn(sessionID: String, modelName: String) async -> any LoopWorkerSession {
        CallbackLoopSession(id: sessionID, modelName: modelName, run: run)
    }
}

final class CallbackLoopSession: LoopWorkerSession, @unchecked Sendable {
    let id: String
    let modelName: String
    private let run: @Sendable (String) async -> String
    private var continuation: AsyncStream<WorkerSignal>.Continuation?
    private let stream: AsyncStream<WorkerSignal>
    private var iterator: AsyncStream<WorkerSignal>.AsyncIterator?

    init(id: String, modelName: String, run: @escaping @Sendable (String) async -> String) {
        self.id = id
        self.modelName = modelName
        self.run = run
        var captured: AsyncStream<WorkerSignal>.Continuation?
        self.stream = AsyncStream { captured = $0 }
        self.continuation = captured
    }

    func nextSignal() async -> WorkerSignal? {
        if iterator == nil {
            iterator = stream.makeAsyncIterator()
        }
        guard var iter = iterator else { return nil }
        let value = await iter.next()
        iterator = iter
        return value
    }

    func send(_ prompt: String) async {
        if prompt.contains("Task ") && !prompt.contains("ultracode") {
            continuation?.yield(.missingUltracode)
            return
        }
        if prompt.contains("No task is assigned") {
            continuation?.yield(.text("READY \(id)\n"))
            continuation?.yield(.finished)
            return
        }
        let text = await run(prompt)
        let lower = text.lowercased()
        if lower.contains("context") && (lower.contains("exhaust") || lower.contains("context length")) {
            continuation?.yield(.text(text))
            continuation?.yield(.contextFull)
            return
        }
        continuation?.yield(.text(text))
        continuation?.yield(.finished)
    }

    func cancel() async {
        continuation?.finish()
        continuation = nil
    }
}

/// Test double. Each `send` runs `handle`, which may yield signals.
public final class ScriptedLoopDriver: LoopWorkerDriving, @unchecked Sendable {
    public var spawned: [ScriptedLoopSession] = []
    public var handle: @Sendable (ScriptedLoopSession, String) -> Void

    public init(handle: @escaping @Sendable (ScriptedLoopSession, String) -> Void) {
        self.handle = handle
    }

    public func spawn(sessionID: String, modelName: String) async -> any LoopWorkerSession {
        let session = ScriptedLoopSession(id: sessionID, modelName: modelName, handle: handle)
        spawned.append(session)
        return session
    }
}

public final class ScriptedLoopSession: LoopWorkerSession, @unchecked Sendable {
    public let id: String
    public let modelName: String
    public private(set) var prompts: [String] = []
    private let handle: @Sendable (ScriptedLoopSession, String) -> Void
    private var continuation: AsyncStream<WorkerSignal>.Continuation?
    private let stream: AsyncStream<WorkerSignal>
    private var iterator: AsyncStream<WorkerSignal>.AsyncIterator?

    init(id: String, modelName: String, handle: @escaping @Sendable (ScriptedLoopSession, String) -> Void) {
        self.id = id
        self.modelName = modelName
        self.handle = handle
        var captured: AsyncStream<WorkerSignal>.Continuation?
        self.stream = AsyncStream { captured = $0 }
        self.continuation = captured
    }

    public func nextSignal() async -> WorkerSignal? {
        if iterator == nil {
            iterator = stream.makeAsyncIterator()
        }
        guard var iter = iterator else { return nil }
        let value = await iter.next()
        iterator = iter
        return value
    }

    public func emit(_ signal: WorkerSignal) {
        continuation?.yield(signal)
    }

    public func send(_ prompt: String) async {
        prompts.append(prompt)
        if prompt.contains("No task is assigned") {
            emit(.text("READY \(id)\n"))
            emit(.finished)
            return
        }
        handle(self, prompt)
    }

    public func cancel() async {
        continuation?.finish()
    }
}
