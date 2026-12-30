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

    private actor Recorder {
        var tools: [String] = []
        var deltas = ""
        var messages: [String] = []
        var saved: Conversation?

        func record(_ event: LoopEvent) {
            if case .toolResult(let invocation, _) = event { tools.append(invocation.id) }
            if case .contentDelta(let text) = event { deltas += text }
            if case .assistantMessage(let msg) = event, !msg.content.isEmpty { messages.append(msg.content) }
        }

        func save(_ conversation: Conversation) { saved = conversation }
    }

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
        let recorder = Recorder()
        let events: @Sendable (LoopEvent) async -> Void = { await recorder.record($0) }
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
        return (result, await recorder.tools)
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
        let recorder = Recorder()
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
            if iteration == 2 { await recorder.save(convo) }
        }
        let firstLoop = AgentLoop(backend: firstBackend, model: model, config: firstConfig)
        _ = try await firstLoop.run(
            userMessage: task,
            conversation: Conversation(projectRoot: dir),
            events: { _ in })
        let saved = await recorder.saved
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

    func testWrongImplementationAndUnsuccessfulCheckCannotSupportSuccess() async throws {
        let steps: [[ChatChunk]] = [
            tools([wrong]),
            tools([("t1", "run_shell", #"{"command":"python3 check.py"}"#)]),
            text("Done. All tests passed."),
            tools([("w2", "write_file", #"{"path":"total.py","content":"def total(a, b):\n    return a + b\n"}"#)]),
            text("Done. All tests passed.")
        ]
        let (convo, _) = try await run(steps)
        // Subtraction cannot satisfy the fixture's addition test. The later edit
        // also needs a fresh verification before reporting success.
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

    func testNoEditAndToolPreambleCannotClaimSuccess() async throws {
        let (empty, _) = try await run([text("All tests passed.")])
        XCTAssertEqual(empty.verification?.completionStatus, .unverified)
        XCTAssertEqual(lastAssistant(empty), "I could not verify a passing test run.")
        let preamble = [ChatChunk.contentDelta("Build succeeded.")] + tools([listing])
        let (withTool, _) = try await run([preamble, text("I couldn't check the build.")])
        let message = try XCTUnwrap(withTool.messages.first { !$0.toolCalls.isEmpty })
        XCTAssertEqual(message.content, "I could not verify a successful build.")
    }

    func testVerificationRetriesDoNotRepeatVisibleOrSavedAnswers() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = "I could not verify a passing test run."
        let different = expected + " The file needs review."
        for changed in [false, true] {
            let retry: [ChatChunk] = [.contentDelta("All te"), .contentDelta("sts passed."), .done(finishReason: "stop")]
            let last: [ChatChunk] = [.contentDelta(expected), .contentDelta(" The file needs review."), .done(finishReason: "stop")]
            let backend = Fixture([tools([wrong]), text(claim), retry, changed ? last : retry])
            let config = AgentLoop.Configuration(maxIterations: 8, verifyEdits: false,
                injectProjectMemory: false, memoryEnabled: false, dreamEnabled: false, executionMode: .edit)
            let recorder = Recorder()
            let loop = AgentLoop(backend: backend, model: model, config: config)
            let convo = try await loop.run(userMessage: task, conversation: Conversation(projectRoot: root)) { event in
                await recorder.record(event)
            }
            let answers = changed ? [expected, different] : [expected]
            let deltas = await recorder.deltas
            let messages = await recorder.messages
            XCTAssertEqual(deltas, answers.joined())
            XCTAssertEqual(messages, answers)
            XCTAssertEqual(convo.messages.filter { $0.role == .assistant && !$0.content.isEmpty }.map(\.content), answers)
            XCTAssertTrue(convo.verification?.hasPending == true)
            try FileManager.default.removeItem(at: root.appendingPathComponent("total.py"))
        }
    }

    func testClaimsAreScreenedAcrossChunkBoundariesWithoutRewritingDenials() {
        for text in ["All tests passed.", "build succeeded!", "Tests are green.", "Test suite passed.", "Compiled successfully."] {
            var stream = VerificationLedger.TextStream(state: nil)
            var visible = ""
            for char in text { visible += stream.append(String(char)) }
            visible += stream.flush()
            XCTAssertEqual(visible, VerificationLedger.sanitizeUnsupportedClaim(text, state: nil))
            XCTAssertTrue(visible.contains("I could not verify"))
            XCTAssertEqual(VerificationLedger.sanitizeUnsupportedClaim(visible, state: nil), visible)
        }
        for text in ["No tests passed.", "0 tests passed.", "I cannot say ‘all tests passed’. ",
                     "I didn't verify that the build succeeded.", "Check whether tests pass.", "Tests passed?"] {
            XCTAssertFalse(VerificationLedger.hasUnsupportedClaim(content: text, state: nil), text)
        }
        var stream = VerificationLedger.TextStream(state: nil)
        XCTAssertEqual(stream.append("Hello "), "Hello ")
        XCTAssertEqual(stream.append("world.\nAll tests passed.\nNext."), "world.\nI could not verify a passing test run.\nNext.")
        XCTAssertEqual(VerificationLedger.sanitizeUnsupportedClaim(claim, state: nil), "I could not verify a passing test run.")
    }

    func testPartialReadAndPastEndLeaveTheEditedFilePending() async throws {
        for range in [#""maxLines":1"#, #""maxLines":0"#, #""offset":99"#] {
            let read = ("partial", "read_file", "{\"path\":\"total.py\",\(range)}")
            let (conversation, _) = try await run([tools([wrong]), tools([read]), text(concession)])
            XCTAssertEqual(conversation.verification?.pendingFiles.map { ($0 as NSString).lastPathComponent }, ["total.py"])
            XCTAssertFalse(conversation.verification?.evidence.contains { $0.passed } ?? true)
        }
        let (conversation, _) = try await run([tools([wrong]), tools([reread]), text(concession)])
        XCTAssertEqual(conversation.verification?.pendingFiles, [])
        XCTAssertEqual(conversation.verification?.completionStatus, .partiallyVerified)
    }

    func testLaterFailureAndNewPathInvalidateProjectEvidence() {
        var state = VerificationState()
        XCTAssertEqual(state.computedStatus, .unverified)
        state.recordMutation(paths: ["A"], toolCallID: "w1")
        state.recordCheck(.test, passed: true, toolCallID: "t1")
        XCTAssertFalse(VerificationLedger.hasUnsupportedClaim(content: claim, state: state))
        state.recordCheck(.test, passed: false, toolCallID: "t2")
        state.recordRead(path: "A", toolCallID: "r1", passed: true)
        XCTAssertEqual(state.computedStatus, .failed)
        XCTAssertTrue(VerificationLedger.hasUnsupportedClaim(content: claim, state: state))
        state.recordCheck(.test, passed: true, toolCallID: "t3")
        XCTAssertEqual(state.computedStatus, .verified)
        state.recordMutation(paths: ["B"], toolCallID: "w2")
        state.recordRead(path: "B", toolCallID: "r2", passed: true)
        XCTAssertFalse(state.hasPassedCheck(.test))
        XCTAssertEqual(state.computedStatus, .partiallyVerified)
        state.recordCheck(.diagnostics, passed: true, toolCallID: "d1")
        XCTAssertTrue(VerificationLedger.hasUnsupportedClaim(content: "Build passed.", state: state))
        state.recordMutation(paths: ["A", "B"], toolCallID: "w3")
        state.recordCheck(.build, passed: true, files: ["B"], toolCallID: "b1")
        XCTAssertEqual(state.pendingFiles, ["A"])
        XCTAssertFalse(state.hasPassedCheck(.build))
    }

    func testEveryStreamSplitAgreesWithFinalIncludingPrefixesAndCode() {
        let literal = "```swift\nprint(\"Tests passed.\")\n// All tests passed.\n```\n"
        let samples = [claim, "I ran the tests and all tests passed!", "\(literal)All 42 tests passed.",
                       "Result: 12 tests passed.\nBuild succeeded.", "I passed all tests.", "It’s fine.\nI can’t say ‘tests passed’.",
                       "Use `Tests passed.` as a fixture.\nThen run it.", "No tests passed.", "Hello.\nAll tests passed."]
        for sample in samples {
            let expected = VerificationLedger.sanitizeUnsupportedClaim(sample, state: nil)
            for cut in sample.indices {
                var stream = VerificationLedger.TextStream(state: nil)
                let first = stream.append(String(sample[..<cut]))
                let second = stream.append(String(sample[cut...]))
                XCTAssertEqual(first + second + stream.flush(), expected, sample)
            }
            var incremental = VerificationLedger.TextStream(state: nil)
            var output = ""
            for char in sample { output += incremental.append(String(char)) }
            XCTAssertEqual(output + incremental.flush(), expected, sample)
        }
        XCTAssertEqual(VerificationLedger.sanitizeUnsupportedClaim(literal, state: nil), literal)
        XCTAssertFalse(VerificationLedger.hasUnsupportedClaim(content: "I can’t say ‘tests passed’.", state: nil))
        var stream = VerificationLedger.TextStream(state: nil)
        XCTAssertEqual(stream.append("A small callback works."), "A small callback works.")
    }

    func testOnlyAnActualMatchingForegroundExitSupportsTestClaims() {
        var state = VerificationState()
        let extras = ["shell_command": "npm test", "shell_exit_code": "0"]
        let receipt = ToolResult(content: "ok", extras: extras)
        state.recordShell(command: "npm test", background: false, result: receipt, id: "success")
        XCTAssertTrue(state.hasPassedCheck(.test))
        for (id, background, result) in [
            ("background", true, receipt), ("missing", false, ToolResult(content: "[exit 0]")),
            ("cancelled", false, ToolResult(content: "cancelled", isError: true, extras: extras)),
            ("no-tests", false, ToolResult(content: "Ran 0 tests in 0 seconds", extras: extras)),
            ("rewritten", false, ToolResult(content: "ok", extras: ["shell_command": "echo ok", "shell_exit_code": "0"]))
        ] {
            state.recordShell(command: "npm test", background: background, result: result, id: id)
            XCTAssertFalse(state.hasPassedCheck(.test), id)
        }
    }

    func testSelectedDiagnosticsOnlyCoverFilesActuallyChecked() {
        var state = VerificationState()
        let root = URL(fileURLWithPath: "/project", isDirectory: true)
        state.recordMutation(paths: ["/project/a.py", "/project/b.py"], toolCallID: "w1")
        let selected = ToolResult(content: "green", extras: ["diagnostics_files": #"["a.py"]"#])
        state.recordDiagnostics(selected, id: "d1", root: root)
        XCTAssertEqual(state.pendingFiles, ["/project/b.py"])
        XCTAssertFalse(state.hasPassedCheck(.diagnostics))
        state.recordRead(path: "/project/b.py", toolCallID: "r2", passed: true)
        XCTAssertEqual(state.computedStatus, .partiallyVerified)
        state.recordDiagnostics(ToolResult(content: "No errors"), id: "no scope", root: root)
        XCTAssertFalse(state.hasPassedCheck(.diagnostics))
    }

    func testAutomaticCheckUsesApprovalAndDoesNotReadEditedFilesDirectly() async throws {
        let dir = try makeProject()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "// fixture".write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        await ToolRegistry.shared.registerBuiltins()
        let reviewer = ShellApprovalCoordinator(review: { request in
            XCTAssertEqual(request.toolName, "run_shell")
            XCTAssertEqual(request.command, "swift build --disable-automatic-resolution")
            return .deny
        })
        let config = AgentLoop.Configuration(maxIterations: 5, verifyEdits: true, shellApprovalCoordinator: reviewer,
                                             injectProjectMemory: false, memoryEnabled: false, dreamEnabled: false, executionMode: .edit)
        let loop = AgentLoop(backend: Fixture([tools([wrong]), text("Build succeeded.")]), model: model, config: config)
        actor Receipts {
            var count = 0
            func record(_ event: LoopEvent) {
                if case .toolResult(let invocation, let result) = event, invocation.name == "run_shell" {
                    count += 1
                    XCTAssertTrue(result.isError)
                    XCTAssertNil(result.extras["shell_exit_code"])
                }
            }
        }
        let receipts = Receipts()
        let result = try await loop.run(userMessage: task, conversation: Conversation(projectRoot: dir)) { await receipts.record($0) }
        let count = await receipts.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(result.messages.contains { $0.content.contains("[AutoVerify]") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".build").path))
        XCTAssertNotEqual(result.verification?.completionStatus, .verified)
        XCTAssertFalse(lastAssistant(result).contains("Build succeeded"))
    }

    func testCheckClassificationRejectsMentionOnlyAndNonRunningCommands() throws {
        for command in ["echo npm test", "cat check.py", "pytest --help", "npm test || true", "swift test --list-tests",
                        "vitest --version", "python3 check.py &", "echo hi\npytest", "cargo build | cat", "make clean"] {
            XCTAssertNil(VerificationLedger.classifyShellCommand(command), command)
        }
        XCTAssertEqual(VerificationLedger.classifyShellCommand("python3 -m pytest -q"), .test)
        XCTAssertEqual(VerificationLedger.classifyShellCommand("npm test"), .test)
        XCTAssertEqual(VerificationLedger.classifyShellCommand("swift build"), .build)
        XCTAssertEqual(VerificationLedger.classifyShellCommand("tsc --noEmit"), .diagnostics)
        let dir = try makeProject()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("check.py"))
        XCTAssertNil(VerificationLedger.suggestedVerificationCommand(projectRoot: dir, pendingFiles: ["README.txt"]))
    }

    func testForegroundTestProducesEvidenceAndNextTurnNeedsFreshCheck() async throws {
        let dir = try makeProject()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "def total(a,b): return a+b\n".write(to: dir.appendingPathComponent("total.py"), atomically: true, encoding: .utf8)
        await ToolRegistry.shared.registerBuiltins()
        let backend = Fixture([tools([("t1", "run_shell", #"{"command":"python3 check.py"}"#)]), text(claim), text(claim)])
        let config = AgentLoop.Configuration(maxIterations: 5, injectProjectMemory: false, memoryEnabled: false,
                                             dreamEnabled: false, executionMode: .yolo)
        let loop = AgentLoop(backend: backend, model: model, config: config)
        let first = try await loop.run(userMessage: "Run check.py", conversation: Conversation(projectRoot: dir), events: { _ in })
        XCTAssertEqual(first.verification?.completionStatus, .verified)
        XCTAssertEqual(lastAssistant(first), claim)
        let second = try await loop.run(userMessage: "Check again", conversation: first, events: { _ in })
        XCTAssertEqual(second.verification?.completionStatus, .unverified)
        XCTAssertEqual(lastAssistant(second), "I could not verify a passing test run.")
    }
}
