//
//  CronScheduleConfirmCardTests.swift
//
//  cron_create / cron_update / cron_delete suspend on the same
//  ShellApprovalCoordinator before persist (Ask, Auto, and Full).
//  Nil coordinator fail-closes. Prompt in makeRequest.detail is never
//  truncated. cron_list is not a card.
//

import XCTest
@testable import AgentCore

final class CronScheduleConfirmCardTests: XCTestCase {

    private var dir: URL!
    private var store: ScheduledTaskStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cron-confirm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = ScheduledTaskStore(directoryURL: dir)
        CronToolStore.override = store
    }

    override func tearDownWithError() throws {
        CronToolStore.override = nil
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
        dir = nil
        store = nil
    }

    private func isPermissionDenied(_ error: Error) -> Bool {
        if let tool = error as? ToolError, case .permissionDenied = tool { return true }
        return error.localizedDescription.lowercased().contains("permission")
    }

    private func ctx(
        mode: ExecutionMode?,
        coordinator: ShellApprovalCoordinator? = nil
    ) -> ToolContext {
        ToolContext(
            projectRoot: dir,
            shellApprovalCoordinator: coordinator,
            conversationID: UUID(),
            executionMode: mode,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
    }

    private func createArgs(prompt: String = "run the tests") -> ToolArguments {
        ToolArguments(dictionary: [
            "name": "Morning tests",
            "prompt": prompt,
            "frequency": "daily",
            "timeOfDayMinutes": 540,
        ])
    }

    private func evaluate(
        _ toolName: String,
        mode: ExecutionMode?,
        permission: ToolPermission = .mutates
    ) -> AuthorizationOutcome {
        ToolAuthorization.evaluate(
            toolName: toolName,
            permission: permission,
            arguments: createArgs(),
            context: ctx(mode: mode),
            config: AuthorizationConfig(useInlineRememberedOnly: true)
        )
    }

    func testAskNilCoordinatorDoesNotPersistCronCreate() async throws {
        do {
            _ = try await CronCreateTool().execute(
                arguments: createArgs(),
                context: ctx(mode: .build))
            XCTFail("Ask with no ShellApprovalCoordinator must not persist")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
        let tasks = await store.load()
        XCTAssertTrue(tasks.isEmpty, "nil coordinator must not persist cron_create")
    }

    func testCoordinatorDenyDoesNotPersist() async throws {
        let coordinator = ShellApprovalReviewer { _ in .deny }
        do {
            _ = try await CronCreateTool().execute(
                arguments: createArgs(),
                context: ctx(mode: .build, coordinator: coordinator))
            XCTFail("deny must not persist")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
        let tasks = await store.load()
        XCTAssertTrue(tasks.isEmpty, "coordinator deny must not persist cron_create")
    }

    func testCoordinatorOnceDoesPersist() async throws {
        let calls = CallCounter()
        let coordinator = ShellApprovalReviewer { _ in
            calls.increment()
            return .once
        }
        let result = try await CronCreateTool().execute(
            arguments: createArgs(),
            context: ctx(mode: .build, coordinator: coordinator))
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(calls.count, 1, "cron_create must suspend via ShellApproval.review")
        let tasks = await store.load()
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.name, "Morning tests")
    }

    func testAutoDenyDoesNotPersist() async throws {
        let coordinator = ShellApprovalReviewer { _ in .deny }
        do {
            _ = try await CronCreateTool().execute(
                arguments: createArgs(),
                context: ctx(mode: .edit, coordinator: coordinator))
            XCTFail("Auto + deny must not persist")
        } catch {
            XCTAssertTrue(isPermissionDenied(error), "expected permissionDenied, got \(error)")
        }
        let tasks = await store.load()
        XCTAssertTrue(tasks.isEmpty, "Auto + deny must not persist cron_create")
    }

    func testMakeRequestDetailIncludesFullUntruncatedPrompt() {
        let prompt = String(repeating: "never-truncate-this-schedule-prompt-", count: 5)
        XCTAssertGreaterThan(prompt.count, 40)
        let id = UUID().uuidString
        let request = ShellApproval.makeRequest(
            toolName: "cron_create",
            arguments: ToolArguments(dictionary: [
                "name": "Morning tests",
                "prompt": prompt,
                "frequency": "daily",
                "timeOfDayMinutes": 540,
                "id": id,
            ]),
            reason: "Schedule mutation requires confirmation for 'cron_create'")
        XCTAssertTrue(request.detail.contains("name: Morning tests"), request.detail)
        XCTAssertTrue(request.detail.contains("frequency: daily"), request.detail)
        XCTAssertTrue(request.detail.contains("time: 09:00"), request.detail)
        XCTAssertTrue(request.detail.contains("prompt: \(prompt)"), request.detail)
        XCTAssertTrue(request.detail.contains("id: \(id)"), request.detail)
        XCTAssertFalse(
            request.detail.contains("prompt=\(prompt.prefix(40))"),
            "must not use the 40-char truncated k=v fallback: \(request.detail)"
        )
        XCTAssertEqual(request.detail.contains(prompt), true)
    }

    func testEvaluateAsksInAskAutoAndFull() {
        for mode: ExecutionMode? in [.build, .edit, .yolo, nil] {
            let outcome = evaluate("cron_create", mode: mode)
            guard case .ask = outcome else {
                return XCTFail("cron_create in \(String(describing: mode)) must .ask, got \(outcome)")
            }
            let update = evaluate("cron_update", mode: mode)
            guard case .ask = update else {
                return XCTFail("cron_update in \(String(describing: mode)) must .ask, got \(update)")
            }
            let delete = evaluate("cron_delete", mode: mode)
            guard case .ask = delete else {
                return XCTFail("cron_delete in \(String(describing: mode)) must .ask, got \(delete)")
            }
        }
    }

    func testEvaluateDeniesInPlanAndCronListDoesNotAsk() {
        let create = evaluate("cron_create", mode: .plan)
        guard case .deny(let reason) = create else {
            return XCTFail("plan must deny cron_create, got \(create)")
        }
        XCTAssertTrue(reason.lowercased().contains("plan"), reason)

        let list = evaluate("cron_list", mode: .build)
        guard case .allow = list else {
            return XCTFail("cron_list must not be a card, got \(list)")
        }
        let listPlan = evaluate("cron_list", mode: .plan)
        guard case .allow = listPlan else {
            return XCTFail("cron_list stays a list in plan, got \(listPlan)")
        }
    }

    func testCronListNilCoordinatorStillLists() async throws {
        let listed = try await CronListTool().execute(
            arguments: ToolArguments(dictionary: [:]),
            context: ctx(mode: .build))
        XCTAssertFalse(listed.isError, listed.content)
        XCTAssertEqual(listed.content, "No scheduled tasks.")
    }
}

/// Thread-safe call counter for `@Sendable` ShellApprovalReviewer closures.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
