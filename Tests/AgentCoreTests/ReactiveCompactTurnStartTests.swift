//
//  ReactiveCompactTurnStartTests.swift
//
//  Reactive FullReplace replaces convo.messages with a shorter array, but
//  turnStartIndex is captured once before the loop. The overflow retry
//  stays on iteration 1. The following iteration slices
//  convo.messages[turnStartIndex...] and traps when that index is past
//  the new end (AgentLoop.swift:569).
//

import XCTest
@testable import AgentCore

private enum ScriptedStream: Sendable {
    case chunks([ChatChunk])
    case failure(Error)
}

private final class ShrinkScriptedBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    private let turns: [ScriptedStream]
    private var turnIndex = 0
    private let lock = NSLock()
    private(set) var streamAttempts = 0
    private var _captured: [ChatRequest] = []

    init(turns: [ScriptedStream]) { self.turns = turns }

    var capturedRequests: [ChatRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _captured
    }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "shrink-turn", displayName: "Shrink Turn", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock()
        streamAttempts += 1
        _captured.append(request)
        let idx = turnIndex
        turnIndex += 1
        lock.unlock()
        return AsyncThrowingStream { continuation in
            guard idx < turns.count else {
                continuation.yield(.contentDelta("extra-stream"))
                continuation.yield(.done(finishReason: "stop"))
                continuation.finish()
                return
            }
            switch turns[idx] {
            case .chunks(let chunks):
                for c in chunks { continuation.yield(c) }
                continuation.finish()
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
    }

    func cancel(streamID: UUID) async {}
}

final class ReactiveCompactTurnStartTests: XCTestCase {

    private var model: ModelDescriptor {
        ModelDescriptor(id: "shrink-turn", displayName: "Shrink Turn", backend: .lmStudio)
    }

    /// 24 seeded messages plus the user message `run` appends is 25.
    /// FullReplace keepRecent is 6, so the replacement is 7 messages.
    /// turnStartIndex is 24, which is above that count.
    private func longHistory() -> [ChatMessage] {
        (0..<24).map { i in
            ChatMessage(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                content: "m\(i) decided to keep going " + String(repeating: "x", count: 120))
        }
    }

    func testReactiveShrinkBelowTurnStartDoesNotTrapOnNextIteration() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let overflow = BackendError.http(
            status: 400,
            body: "context_length_exceeded: prompt too large")
        let backend = ShrinkScriptedBackend(turns: [
            .failure(overflow),
            .chunks([
                .toolCallDelta(
                    index: 0,
                    id: "call-ask",
                    name: "ask_user",
                    argumentsAppend: #"{"question":"which file?"}"#),
                .done(finishReason: "tool_calls"),
            ]),
            .chunks([
                .contentDelta("survived the slice"),
                .done(finishReason: "stop"),
            ]),
        ])
        let loop = AgentLoop(
            backend: backend,
            model: model,
            config: .init(
                maxIterations: 6,
                verifyEdits: false,
                memoryEnabled: false,
                dreamEnabled: false,
                fullReplaceCompactEnabled: true,
                rawMode: false))
        var convo = Conversation()
        convo.messages = longHistory()

        let result = try await loop.run(
            userMessage: "continue after overflow",
            conversation: convo
        ) { _ in }

        XCTAssertGreaterThanOrEqual(
            backend.streamAttempts, 3,
            "iteration 2 must stream; a trap at messages[turnStartIndex...] dies before this")
        XCTAssertTrue(
            result.messages.contains {
                $0.content.contains(FullReplaceCompactor.continuationPreamble)
            },
            "reactive FullReplace must have shortened the persisted transcript")
        let iterationTwoTools = backend.capturedRequests.dropFirst(2).first?.tools.map(\.name) ?? []
        XCTAssertTrue(
            iterationTwoTools.contains("ask_user"),
            "the tool used on the retry must stay visible after the index moves; got \(iterationTwoTools)")
        XCTAssertTrue(
            result.messages.contains {
                $0.role == .assistant && $0.content.contains("survived the slice")
            })
    }
}
