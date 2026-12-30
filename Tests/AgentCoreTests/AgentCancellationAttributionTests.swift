import XCTest
@testable import AgentCore

final class AgentCancellationAttributionTests: XCTestCase {
    func testCancellationMessagesDistinguishUserFromLifecycleTeardown() {
        let conversation = UUID()
        defer { AgentCancellationRegistry.shared.clear(conversationID: conversation) }

        AgentCancellationRegistry.shared.set(.user, conversationID: conversation)
        XCTAssertEqual(AgentCancellation.beforeExecutionMessage(for: conversation), "Cancelled by user before execution.")
        XCTAssertTrue(AgentCancellation.shellNote(for: conversation).contains("cancelled by user"))

        AgentCancellationRegistry.shared.set(.sessionClosed, conversationID: conversation)
        XCTAssertEqual(
            AgentCancellation.beforeExecutionMessage(for: conversation),
            "Cancelled because the session closed before execution.")
        XCTAssertTrue(AgentCancellation.shellNote(for: conversation).contains("session closed"))
        XCTAssertFalse(AgentCancellation.shellNote(for: conversation).contains("by user"))

        AgentCancellationRegistry.shared.set(.shutdown, conversationID: conversation)
        XCTAssertTrue(AgentCancellation.beforeExecutionMessage(for: conversation).contains("shutting down"))
        XCTAssertFalse(AgentCancellation.beforeExecutionMessage(for: conversation).contains("by user"))

        AgentCancellationRegistry.shared.clear(conversationID: conversation)
        XCTAssertTrue(AgentCancellation.beforeExecutionMessage(for: conversation).contains("interrupted"))
        XCTAssertFalse(AgentCancellation.beforeExecutionMessage(for: conversation).contains("by user"))
    }

    func testShellRunnerUsesHostSuppliedCancellationNote() {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func cancel() { lock.lock(); value = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let flag = Flag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { flag.cancel() }
        let result = ShellRunner.run(
            executable: "/bin/zsh",
            arguments: ["-c", "sleep 5"],
            timeout: 10,
            shouldCancel: { flag.isCancelled },
            cancellationNote: { "[cancelled because the session closed — process terminated]" })
        XCTAssertEqual(result.exitCode, 130)
        XCTAssertTrue(result.stderr.contains("session closed"))
        XCTAssertFalse(result.stderr.contains("by user"))
    }

    func testCheckpointStoreUsesHostAssignedTurnID() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentcore-cancel-turn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CheckpointStore(rootDirectory: root)
        let conversation = UUID()
        let assigned = UUID()
        let returned = await store.beginTurn(conversationID: conversation, projectRoot: nil, turnID: assigned)
        XCTAssertEqual(returned, assigned)
        let latest = await store.latestTurn(for: conversation)
        XCTAssertEqual(latest?.id, assigned)
    }
}
