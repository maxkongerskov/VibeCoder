//
//  AgentLoopG1FirePointTests.swift
//  G1 — loop-level fire points: PostToolBatch after a real dispatch batch,
//  StopFailure on the API-error exit path. Pattern: AgentLoopStopHookPC5Tests.
//

import XCTest
@testable import AgentCore

/// One scripted tool turn, then a text finish.
private final class G1ScriptedBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    private let turns: [[ChatChunk]]
    private var turnIndex = 0
    private let lock = NSLock()

    init(turns: [[ChatChunk]]) { self.turns = turns }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "g1", displayName: "G1", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock()
        let chunks = turns.isEmpty ? [] : turns[min(turnIndex, turns.count - 1)]
        turnIndex += 1
        lock.unlock()
        return AsyncThrowingStream { continuation in
            for c in chunks { continuation.yield(c) }
            continuation.finish()
        }
    }

    func cancel(streamID: UUID) async {}
}

/// Fails every model step immediately — drives the AgentLoop error path.
private final class G1ThrowingBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    struct Boom: Error, LocalizedError {
        var errorDescription: String? { "g1 simulated API failure" }
    }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "g1-boom", displayName: "G1 Boom", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: Boom())
        }
    }

    func cancel(streamID: UUID) async {}
}

final class AgentLoopG1FirePointTests: XCTestCase {

    private var root: URL!
    private var hooks: URL!
    private var batchCapture: URL!
    private var failureCapture: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("g1-fire-\(UUID().uuidString)", isDirectory: true)
        hooks = root.appendingPathComponent(".vibecoder/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        batchCapture = hooks.appendingPathComponent("batch-raw.json")
        failureCapture = hooks.appendingPathComponent("failure-raw.json")

        try writeCapture(name: "capture-batch.sh", out: batchCapture)
        try writeCapture(name: "capture-failure.sh", out: failureCapture)

        let config: [String: Any] = [
            "hooks": [
                "PostToolBatch": [
                    ["hooks": [["type": "command", "command": "capture-batch.sh", "timeout": 5]]]
                ],
                "StopFailure": [
                    ["hooks": [["type": "command", "command": "capture-failure.sh", "timeout": 5]]]
                ],
            ]
        ]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: hooks.appendingPathComponent("hooks.json"))
        HookDispatcher.setHooksHomeDirectoryOverride(root)
        HookDispatcher.allowProjectFileHooks = false
    }

    override func tearDownWithError() throws {
        HookDispatcher.allowProjectFileHooks = false
        HookDispatcher.setHooksHomeDirectoryOverride(nil)
        try? FileManager.default.removeItem(at: root)
        root = nil
        hooks = nil
    }

    private func writeCapture(name: String, out: URL) throws {
        let script = hooks.appendingPathComponent(name)
        try """
        #!/bin/sh
        cat > "\(out.path)"
        echo '{}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    private var model: ModelDescriptor {
        ModelDescriptor(id: "g1", displayName: "G1", backend: .lmStudio)
    }

    // MARK: - PostToolBatch

    func testPostToolBatchFiresAfterDispatchBatch() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let toolTurn: [ChatChunk] = [
            .toolCallDelta(index: 0, id: "c1", name: "list_directory",
                           argumentsAppend: "{\"path\": \".\"}"),
            .done(finishReason: "tool_calls")
        ]
        let doneTurn: [ChatChunk] = [
            .contentDelta("listed"),
            .done(finishReason: "stop")
        ]
        let backend = G1ScriptedBackend(turns: [toolTurn, doneTurn])
        let loop = AgentLoop(
            backend: backend,
            model: model,
            config: .init(maxIterations: 4, verifyEdits: false, dreamEnabled: false)
        )
        var convo = Conversation(projectRoot: root)
        // Pre-seed so SessionStart does not fire (PC5 pattern).
        convo.messages.append(ChatMessage(role: .user, content: "prior"))

        _ = try await loop.run(userMessage: "list the dir", conversation: convo) { _ in }

        XCTAssertTrue(FileManager.default.fileExists(atPath: batchCapture.path),
                      "PostToolBatch hook did not fire after the dispatch batch")
        let raw = try String(contentsOf: batchCapture, encoding: .utf8)
        XCTAssertTrue(raw.contains("PostToolBatch"), "wrong event captured: \(raw.prefix(200))")
        XCTAssertTrue(raw.contains("list_directory"), "batch tool_names missing: \(raw.prefix(300))")
        XCTAssertTrue(raw.contains("batch_resolved"))
    }

    // MARK: - StopFailure

    func testStopFailureFiresOnErrorPath() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let backend = G1ThrowingBackend()
        let loop = AgentLoop(
            backend: backend,
            model: model,
            config: .init(maxIterations: 2, verifyEdits: false, dreamEnabled: false)
        )
        var convo = Conversation(projectRoot: root)
        convo.messages.append(ChatMessage(role: .user, content: "prior"))

        do {
            _ = try await loop.run(userMessage: "boom", conversation: convo) { _ in }
            XCTFail("loop should rethrow the model-step error")
        } catch {
            // expected
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: failureCapture.path),
                      "StopFailure hook did not fire on the error path")
        let raw = try String(contentsOf: failureCapture, encoding: .utf8)
        XCTAssertTrue(raw.contains("StopFailure"), "wrong event captured: \(raw.prefix(200))")
        XCTAssertTrue(raw.contains("simulated API failure"),
                      "error summary missing: \(raw.prefix(300))")
    }
}