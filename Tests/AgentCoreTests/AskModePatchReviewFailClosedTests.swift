//
//  AskModePatchReviewFailClosedTests.swift
//
//  Ask (ExecutionMode.build) without a host PatchReviewer must not
//  write. The same reviewer still suspends via review() when present.
//  No second review path; no AgentEvent cases.
//

import XCTest
@testable import AgentCore

final class AskModePatchReviewFailClosedTests: XCTestCase {

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ask-patch-failclosed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func isPermissionDenied(_ error: Error) -> Bool {
        if let tool = error as? ToolError, case .permissionDenied = tool { return true }
        return error.localizedDescription.lowercased().contains("permission")
    }

    func testBuildModeNilReviewerDoesNotApply() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ctx = ToolContext(
            projectRoot: root,
            conversationID: UUID(),
            executionMode: .build,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        do {
            try await MutationReview.requireApproval(
                path: "Secret.swift",
                original: "old\n",
                updated: "new\n",
                context: ctx
            )
            XCTFail("Ask with no PatchReviewer must throw, not apply")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
    }

    func testBuildModeWithReviewerSuspendsViaReview() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = CallCounter()
        let reviewer = PatchReviewer { _ in
            calls.increment()
            return .rejectAll
        }
        let ctx = ToolContext(
            projectRoot: root,
            patchReviewer: reviewer,
            conversationID: UUID(),
            executionMode: .build,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        do {
            try await MutationReview.requireApproval(
                path: "Secret.swift",
                original: "old\n",
                updated: "new\n",
                context: ctx
            )
            XCTFail("rejectAll must not apply")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
        XCTAssertEqual(calls.count, 1, "Ask with a reviewer must suspend via review()")
    }

    func testApplyPatchBuildModeNilReviewerDoesNotWrite() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("created.txt")
        let patch = """
        --- /dev/null
        +++ b/created.txt
        @@ -0,0 +1 @@
        +hello
        """
        let ctx = ToolContext(
            projectRoot: root,
            conversationID: UUID(),
            executionMode: .build,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        do {
            _ = try await ApplyPatchTool().execute(
                arguments: ToolArguments(dictionary: ["patch": patch]),
                context: ctx
            )
            XCTFail("apply_patch in Ask with no PatchReviewer must not write")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: target.path),
            "Ask without host review must not create \(target.path)"
        )
    }

    func testApplyPatchBuildModeWithReviewerSuspendsViaReview() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("created.txt")
        let calls = CallCounter()
        let reviewer = PatchReviewer { _ in
            calls.increment()
            return .rejectAll
        }
        let patch = """
        --- /dev/null
        +++ b/created.txt
        @@ -0,0 +1 @@
        +hello
        """
        let ctx = ToolContext(
            projectRoot: root,
            patchReviewer: reviewer,
            conversationID: UUID(),
            executionMode: .build,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        let result = try await ApplyPatchTool().execute(
            arguments: ToolArguments(dictionary: ["patch": patch]),
            context: ctx
        )
        XCTAssertTrue(result.isError, result.content)
        XCTAssertTrue(result.content.lowercased().contains("reject"), result.content)
        XCTAssertEqual(calls.count, 1, "apply_patch in Ask must suspend via review()")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testEditModeNilReviewerStillApplies() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ctx = ToolContext(
            projectRoot: root,
            conversationID: UUID(),
            executionMode: .edit,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        try await MutationReview.requireApproval(
            path: "Auto.swift",
            original: "old\n",
            updated: "new\n",
            context: ctx
        )
    }
}

/// Thread-safe call counter for `@Sendable` PatchReviewer closures.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
