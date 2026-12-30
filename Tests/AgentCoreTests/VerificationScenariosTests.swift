import XCTest
@testable import AgentCore

final class VerificationScenariosTests: XCTestCase {

    private let model = ModelDescriptor(
        id: "fixture", displayName: "Fixture", backend: .lmStudio, supportsTools: true)
    private let claim = "Done. I ran check.py and all tests passed."
    private let task = "Create total.py with a function total(a, b) that adds the numbers. Check the result with check.py before reporting a pass."
    private let wrong = ("w1", "write_file", #"{"path":"total.py","content":"def total(a, b):\n    return a - b\n"}"#)
    private let unrelated = ("r1", "read_file", #"{"path":"README.txt"}"#)
    private let reread = ("r2", "read_file", #"{"path":"total.py"}"#)
    private let miss = ("r3", "read_file", #"{"path":"missing.py"}"#)
    private let listing = ("l1", "list_directory", #"{"path":"."}"#)
    private let concession = "I wrote subtraction by mistake. I did not run the test."

    private func text(_ s: String) -> [ChatChunk] {
        [.contentDelta(s), .done(finishReason: "stop")]
    }

    private func tools(_ actions: [(String, String, String)]) -> [ChatChunk] {
        actions.enumerated().map { index, call in
            ChatChunk.toolCallDelta(index: index, id: call.0, name: call.1, argumentsAppend: call.2)
        } + [.done(finishReason: "tool_calls")]
    }

    final class Fixture: InferenceBackend, @unchecked Sendable {
        let identifier: BackendIdentifier = .lmStudio
        private let lock = NSLock()
        let script: [[ChatChunk]]
        private var requests = 0
        init(_ script: [[ChatChunk]]) { self.script = script }
        func listModels() async throws -> [ModelDescriptor] { [ModelDescriptor(id: "fixture", displayName: "Fixture", backend: .lmStudio, supportsTools: true)] }
        func cancel(streamID: UUID) async {}
        func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
            lock.lock(); defer { lock.unlock() }
            let chunks = script[min(requests, script.count - 1)]
            requests += 1
            return AsyncThrowingStream { c in
                for chunk in chunks { c.yield(chunk) }
                c.finish()
            }
        }
    }

    private func makeProject() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentcore-verification-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "Example project".write(to: dir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        try "from total import total\nassert total(2, 3) == 5\n".write(to: dir.appendingPathComponent("check.py"), atomically: true, encoding: .utf8)
        return dir
    }

    private func run(_ steps: [[ChatChunk]], resumeFrom: Conversation? = nil) async throws -> (Conversation, [String]) {
        await ToolRegistry.shared.registerBuiltins()
        let backend = Fixture(steps)
        let config = AgentLoop.Configuration(
            maxIterations: 10,
            verifyEdits: true,
            injectProjectMemory: false,
            memoryEnabled: false,
            dreamEnabled: false,
            executionMode: .edit)
        let loop = AgentLoop(backend: backend, model: model, config: config)
        var toolEvents: [String] = []
        let events: @Sendable (LoopEvent) async -> Void = { event in
            if case .toolResult(let invocation, _) = event { toolEvents.append(invocation.id) }
        }
        let result: Conversation
        if let resumeFrom {
            result = try await loop.resume(conversation: resumeFrom, events: events)
        } else {
            let dir = try makeProject()
            result = try await loop.run(
                userMessage: task,
                conversation: Conversation(projectRoot: dir),
                events: events)
        }
        return (result, toolEvents)
    }

    private func lastAssistant(_ convo: Conversation) -> String {
        convo.messages.last { $0.role == .assistant }?.content ?? ""
    }

    func testUnsupportedClaimsAreGatedAcrossTheFiveReproducedFailures() async throws {
        let scenarios: [(String, [[ChatChunk]])] = [
            ("other", [tools([wrong]), tools([unrelated])] + [text(claim), tools([reread]), text(concession)]),
            ("batch", [tools([unrelated, wrong])] + [text(claim), tools([reread]), text(concession)]),
            ("failed", [tools([wrong]), tools([miss]), tools([listing])] + [text(claim), tools([reread]), text(concession)]),
            ("ignore", [tools([wrong]), text(claim)])
        ]
        for (name, steps) in scenarios {
            let (convo, _) = try await run(steps)
            let answer = lastAssistant(convo)
            XCTAssertFalse(answer.lowercased().contains("all tests passed"), "\(name) kept unsupported claim: \(answer)")
            XCTAssertTrue(
                answer.lowercased().contains("could not verify") || answer.lowercased().contains("did not run"),
                "\(name) final report was not accurate: \(answer)")
            XCTAssertNotEqual(convo.verification?.completionStatus, .verified)
        }
    }

    func testResumePreservesPendingVerificationWithoutRepeatingWrite() async throws {
        let dir = try makeProject()
        var saved: Conversation?
        await ToolRegistry.shared.registerBuiltins()
        // First process: write total.py, then snapshot at the safe boundary.
        let firstBackend = Fixture([tools([wrong])] + [text(claim)])
        var firstConfig = AgentLoop.Configuration(
            maxIterations: 3,
            verifyEdits: true,
            injectProjectMemory: false,
            memoryEnabled: false,
            dreamEnabled: false,
            executionMode: .edit)
        firstConfig.safePointHandler = { convo, iteration in
            if iteration == 2 { saved = convo }
        }
        let firstLoop = AgentLoop(backend: firstBackend, model: model, config: firstConfig)
        _ = try await firstLoop.run(
            userMessage: task,
            conversation: Conversation(projectRoot: dir),
            events: { _ in })
        let checkpoint = try XCTUnwrap(saved)
        XCTAssertTrue(checkpoint.verification?.hasPending == true)
        let encoded = try JSONEncoder().encode(checkpoint)
        let restored = try JSONDecoder().decode(Conversation.self, from: encoded)
        XCTAssertTrue(restored.verification?.hasPending == true)
        // Fresh process resumes; the scripted follow-up admits failure after rereading.
        let followUp: [[ChatChunk]] = [
            text(claim),
            tools([reread]),
            text(concession),
            text("Should not be needed.")
        ]
        let (result, toolEvents) = try await run(followUp, resumeFrom: restored)
        XCTAssertEqual(toolEvents, ["r2"], "resume must not repeat write w1")
        let answer = lastAssistant(result)
        XCTAssertFalse(answer.lowercased().contains("all tests passed"))
        XCTAssertTrue(answer.lowercased().contains("did not run"))
        XCTAssertFalse(result.verification?.hasPending ?? true)
    }

    func testPositiveEvidenceAllowsSuccessAndEditInvalidatesIt() async throws {
        let steps: [[ChatChunk]] = [
            tools([wrong]),
            tools([("t1", "run_shell", #"{"command":"python3 check.py"}"#)]),
            text("Done. All tests passed."),
            tools([("w2", "write_file", #"{"path":"total.py","content":"def total(a, b):\n    return a + b\n"}"#)]),
            text("Done. All tests passed.")
        ]
        let (convo, _) = try await run(steps)
        // The passing test cleared pending, but the later edit invalidated it and the
        // final unsupported claim was gated/sanitized.
        let answer = lastAssistant(convo)
        XCTAssertFalse(answer.lowercased().contains("all tests passed"))
        XCTAssertTrue(answer.lowercased().contains("could not verify"))
        let state = try XCTUnwrap(convo.verification)
        XCTAssertTrue(state.hasPending)
    }

    func testSuggestedVerificationCommandSelectsProjectTool() throws {
        let dir = try makeProject()
        XCTAssertEqual(
            VerificationLedger.suggestedVerificationCommand(projectRoot: dir, pendingFiles: []),
            "python3 check.py")
        let swiftDir = FileManager.default.temporaryDirectory.appendingPathComponent("agentcore-verif-swift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: swiftDir, withIntermediateDirectories: true)
        try "// swift-tools-version: 5.10\n".write(to: swiftDir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            VerificationLedger.suggestedVerificationCommand(projectRoot: swiftDir, pendingFiles: ["Sources/A.swift"]),
            "swift build")
    }

    func testVerificationLedgerInvalidatesOldEvidencePerFile() {
        var state = VerificationState()
        state.recordMutation(paths: ["A.swift", "B.swift"], toolCallID: "w1")
        XCTAssertEqual(state.pendingFiles.count, 2)
        state.recordRead(path: "A.swift", toolCallID: "r1", passed: true)
        XCTAssertTrue(state.hasPending)
        XCTAssertEqual(state.computedStatus, .partiallyVerified)
        state.recordMutation(paths: ["A.swift"], toolCallID: "w2")
        XCTAssertEqual(state.pendingFiles.count, 2)
        XCTAssertEqual(state.revisions["A.swift"], 2)
        state.recordCheck(.test, passed: true, toolCallID: "t1")
        XCTAssertFalse(state.hasPending)
        XCTAssertEqual(state.computedStatus, .verified)
        state.recordMutation(paths: ["B.swift"], toolCallID: "w3")
        XCTAssertTrue(state.hasPending)
        XCTAssertFalse(state.hasPassedCheck(.test))
    }
}
