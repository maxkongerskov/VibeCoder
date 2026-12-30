import XCTest
@testable import AgentCore

/// Forced-interruption matrix: 20 safe-point restarts + 10 cancelled streams, all with
/// no repeated mutation, no unintended approval, and an explicit interrupted/blocked status.
final class InterruptionRecoveryMatrixTests: XCTestCase {

    final class ScriptedBackend: InferenceBackend, @unchecked Sendable {
        let identifier: BackendIdentifier = .lmStudio
        private let lock = NSLock()
        private let script: [[ChatChunk]]
        private var index = 0
        init(_ script: [[ChatChunk]]) { self.script = script }
        func listModels() async throws -> [ModelDescriptor] {
            [ModelDescriptor(id: "matrix", displayName: "Matrix", backend: .lmStudio, supportsTools: true)]
        }
        func cancel(streamID: UUID) async {}
        func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
            lock.lock(); defer { lock.unlock() }
            let chunks = script[min(index, script.count - 1)]
            index += 1
            return AsyncThrowingStream { c in
                for chunk in chunks { c.yield(chunk) }
                c.finish()
            }
        }
    }

    actor SnapshotBox {
        var conversation: Conversation?
        func set(_ value: Conversation) { conversation = value }
        func get() -> Conversation? { conversation }
    }

    actor ApprovalCounter {
        var count = 0
        func increment() { count += 1 }
        func value() -> Int { count }
    }

    final class SlowBackend: InferenceBackend, @unchecked Sendable {
        let identifier: BackendIdentifier = .lmStudio
        let id: String
        init(id: String) { self.id = id }
        func listModels() async throws -> [ModelDescriptor] { [] }
        func cancel(streamID: UUID) async {}
        func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
            let id = self.id
            return AsyncThrowingStream { continuation in
                let task = Task {
                    continuation.yield(.contentDelta("partial-\(id)"))
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    continuation.yield(.toolCallDelta(
                        index: 0, id: "late-\(id)", name: "write_file",
                        argumentsAppend: #"{"path":"should-not-exist.txt","content":"x"}"#))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private let model = ModelDescriptor(
        id: "matrix", displayName: "Matrix", backend: .lmStudio, supportsTools: true)

    private func toolCall(_ id: String, _ name: String, _ args: String) -> [ChatChunk] {
        [.toolCallDelta(index: 0, id: id, name: name, argumentsAppend: args), .done(finishReason: "tool_calls")]
    }

    private func text(_ value: String) -> [ChatChunk] {
        [.contentDelta(value), .done(finishReason: "stop")]
    }

    func testTwentySafePointRestartsDoNotRepeatMutations() async throws {
        await ToolRegistry.shared.registerBuiltins()
        for index in 0..<20 {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("agentcore-matrix-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let path = "note-\(index).txt"
            let content = "mutation \(index)\n"
            let writeArgs = #"{"path":"\#(path)","content":"\#(content.replacingOccurrences(of: "\n", with: "\\n"))"}"#
            let backend = ScriptedBackend([toolCall("w-\(index)", "write_file", writeArgs), text("done")])
            let box = SnapshotBox()
            var config = AgentLoop.Configuration(
                maxIterations: 5,
                verifyEdits: true,
                injectProjectMemory: false,
                memoryEnabled: false,
                dreamEnabled: false,
                executionMode: .edit)
            config.safePointHandler = { convo, iteration in
                if iteration == 2, await box.get() == nil {
                    await box.set(convo)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let loop = AgentLoop(backend: backend, model: model, config: config)
            let runTask = Task {
                try await loop.run(
                    userMessage: "Write \(path)",
                    conversation: Conversation(projectRoot: dir),
                    events: { _ in })
            }
            _ = try? await runTask.value
            let captured = await box.get()
            let snapshot = try XCTUnwrap(captured, "safe point not captured for case \(index)")
            XCTAssertTrue(snapshot.messages.contains { $0.toolCallID == "w-\(index)" })
            XCTAssertEqual(snapshot.verification?.hasPending, true)
            let fileData = try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)
            XCTAssertEqual(fileData, content)

            // Fresh engine process resumes from the persisted boundary.
            let resumeBackend = ScriptedBackend([text("Verified continuation.")])
            var resumedToolCalls: [String] = []
            let resumeLoop = AgentLoop(
                backend: resumeBackend,
                model: model,
                config: AgentLoop.Configuration(
                    maxIterations: 4,
                    verifyEdits: true,
                    injectProjectMemory: false,
                    memoryEnabled: false,
                    dreamEnabled: false,
                    executionMode: .edit))
            let result = try await resumeLoop.resume(conversation: snapshot) { event in
                if case .toolResult(let invocation, _) = event { resumedToolCalls.append(invocation.id) }
            }
            XCTAssertTrue(resumedToolCalls.isEmpty, "resume repeated a tool call: \(resumedToolCalls)")
            XCTAssertEqual(
                result.messages.filter { $0.toolCallID == "w-\(index)" }.count, 1,
                "duplicate mutation result in case \(index)")
            XCTAssertEqual(
                result.messages.flatMap(\.toolCalls).filter { $0.id == "w-\(index)" }.count, 1)
            XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8), content)
            XCTAssertNotEqual(result.verification?.completionStatus, .verified)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func testTenCancelledStreamsLeaveNoMutationOrApproval() async throws {
        await ToolRegistry.shared.registerBuiltins()
        for index in 0..<10 {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("agentcore-cancel-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let backend = SlowBackend(id: String(index))
            var config = AgentLoop.Configuration(
                maxIterations: 3,
                verifyEdits: true,
                injectProjectMemory: false,
                memoryEnabled: false,
                dreamEnabled: false,
                executionMode: .build)
            let approvals = ApprovalCounter()
            // A pending approval gate must never auto-approve when interrupted.
            let gate = ShellApprovalCoordinator(review: { _ in
                await approvals.increment()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return .deny
            })
            config.shellApprovalCoordinator = gate
            let loop = AgentLoop(backend: backend, model: model, config: config)
            let task = Task {
                try await loop.run(
                    userMessage: "interrupt \(index)",
                    conversation: Conversation(projectRoot: dir),
                    events: { _ in })
            }
            try await Task.sleep(nanoseconds: 40_000_000)
            task.cancel()
            let result = try await task.value
            XCTAssertEqual(result.verification?.completionStatus, .interrupted)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: dir.appendingPathComponent("should-not-exist.txt").path),
                "cancelled stream still mutated a file")
            let approvalCount = await approvals.value()
            XCTAssertEqual(approvalCount, 0, "cancelled stream raised/auto-approved a prompt")
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
