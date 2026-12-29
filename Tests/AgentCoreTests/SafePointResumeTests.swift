import XCTest
@testable import AgentCore

private final class ResumeScriptedBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    private let lock = NSLock()
    private var captured: [ChatRequest] = []
    private let chunks: [ChatChunk]

    init(chunks: [ChatChunk]) { self.chunks = chunks }

    var requests: [ChatRequest] {
        lock.lock(); defer { lock.unlock() }; return captured
    }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "resume-model", displayName: "Resume", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock(); captured.append(request); lock.unlock()
        return AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }

    func cancel(streamID: UUID) async {}
}

final class SafePointResumeTests: XCTestCase {
    private let model = ModelDescriptor(id: "resume-model", displayName: "Resume", backend: .lmStudio)

    func testSafePointSnapshotAndResumeWithoutReplayingUserMessage() async throws {
        let snapshots = SnapshotBox()
        let config = AgentLoop.Configuration(
            verifyEdits: false,
            safePointHandler: { conversation, iteration in
                snapshots.append(conversation, iteration)
            })
        let first = ResumeScriptedBackend(chunks: [.contentDelta("First."), .done(finishReason: "stop")])
        let loop = AgentLoop(backend: first, model: model, config: config)
        let convo = try await loop.run(userMessage: "hello", conversation: Conversation()) { _ in }
        let captured = snapshots.values()
        XCTAssertEqual(captured.first?.iteration, 1)
        XCTAssertEqual(captured.first?.conversation.messages.count, 1)
        XCTAssertEqual(captured.first?.conversation.messages.first?.content, "hello")

        let resumedConversation = Conversation(messages: [ChatMessage(role: .user, content: "hello")])
        let second = ResumeScriptedBackend(chunks: [.contentDelta("Resumed."), .done(finishReason: "stop")])
        let resumeLoop = AgentLoop(backend: second, model: model, config: AgentLoop.Configuration(verifyEdits: false))
        let events = SnapshotBox()
        let result = try await resumeLoop.resume(conversation: resumedConversation) { event in
            events.appendEvent(event)
        }
        XCTAssertEqual(second.requests.first?.messages.filter { $0.role == .user }.count, 1)
        XCTAssertFalse(events.hasUserMessage())
        XCTAssertEqual(result.messages.first?.content, "hello")
        XCTAssertEqual(result.messages.last?.content, "Resumed.")
        XCTAssertEqual(convo.messages.count, 2)
    }

    func testResumeRejectsEmptyConversation() async throws {
        let backend = ResumeScriptedBackend(chunks: [.contentDelta("x"), .done(finishReason: "stop")])
        let loop = AgentLoop(backend: backend, model: model, config: AgentLoop.Configuration(verifyEdits: false))
        do {
            _ = try await loop.resume(conversation: Conversation()) { _ in }
            XCTFail("Expected empty resume to throw")
        } catch let error as AgentLoopError {
            XCTAssertEqual(error.errorDescription, "Cannot resume an empty conversation")
        }
    }

    func testCheckpointStoreReportsPrimaryWriteFailure() async throws {
        let rootFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkpoint-root-file-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: rootFile)
        defer { try? FileManager.default.removeItem(at: rootFile) }
        let store = CheckpointStore(rootDirectory: rootFile)
        let convo = UUID()
        _ = await store.beginTurn(conversationID: convo)
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkpoint-target-\(UUID().uuidString).txt")
        try "before".write(to: target, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: target) }
        let status = await store.snapshotPath(target, conversationID: convo)
        XCTAssertEqual(status?.primaryWritten, false)
        XCTAssertNotNil(status?.error)
    }

    func testCheckpointStoreReportsSuccessfulPrimaryAndMirror() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkpoint-ok-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CheckpointStore(rootDirectory: root.appendingPathComponent("store"))
        let convo = UUID()
        let turnID = await store.beginTurn(conversationID: convo, projectRoot: project)
        let target = project.appendingPathComponent("note.txt")
        try "before".write(to: target, atomically: true, encoding: .utf8)
        let status = await store.snapshotPath(target, conversationID: convo)
        XCTAssertEqual(status?.primaryWritten, true)
        XCTAssertEqual(status?.mirrorWritten, true)
        XCTAssertNil(status?.error)
        let recorded = await store.persistenceStatus(turnID: turnID)
        XCTAssertEqual(recorded?.primaryWritten, true)
    }
}

private final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [(conversation: Conversation, iteration: Int)] = []
    private var events: [LoopEvent] = []

    func append(_ conversation: Conversation, _ iteration: Int) {
        lock.lock(); snapshots.append((conversation, iteration)); lock.unlock()
    }

    func values() -> [(conversation: Conversation, iteration: Int)] {
        lock.lock(); defer { lock.unlock() }; return snapshots
    }

    func appendEvent(_ event: LoopEvent) {
        lock.lock(); events.append(event); lock.unlock()
    }

    func hasUserMessage() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return events.contains {
            if case .userMessage = $0 { return true }
            return false
        }
    }
}
