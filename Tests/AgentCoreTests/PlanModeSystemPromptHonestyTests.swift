//
//  PlanModeSystemPromptHonestyTests.swift
//
//  Plan-mode copy is injected into the model (systemPromptSummary,
//  planModeCadence) and shown on denials. App Approve lands on Ask;
//  file edits then wait in the composer — not Auto/Full.
//

import XCTest
@testable import AgentCore

final class PlanModeSystemPromptHonestyTests: XCTestCase {

    func testPlanSystemPromptSummaryApprovesToAskNotAutoOrFull() {
        let summary = ExecutionMode.plan.systemPromptSummary
        let lower = summary.lowercased()
        XCTAssertFalse(
            lower.contains("auto or full"),
            "Plan prompt must not tell the model to switch to Auto or Full, got: \(summary)")
        XCTAssertTrue(
            lower.contains("ask"),
            "Plan prompt must name Ask as the post-approve mode, got: \(summary)")
        XCTAssertTrue(
            lower.contains("composer"),
            "Plan prompt must mention the composer, got: \(summary)")
        XCTAssertFalse(lower.contains("review sheet"))
        XCTAssertTrue(ExecutionMode.plan.isReadOnly)
        XCTAssertFalse(ExecutionMode.plan.enablesPatchReview)
        XCTAssertEqual(ExecutionMode.build.shortLabel, "Ask")
    }

    func testPlanModeCadenceApprovesToAskNotAutoOrFull() {
        let cadence = SystemReminder.planModeCadence
        let lower = cadence.lowercased()
        XCTAssertFalse(
            lower.contains("auto or full") || lower.contains("ask, auto, or full"),
            "Plan cadence must not offer Auto/Full as the approve destination, got: \(cadence)")
        XCTAssertTrue(lower.contains("ask"), "got: \(cadence)")
        XCTAssertTrue(lower.contains("composer"), "got: \(cadence)")
    }

    func testPlanDenyStringsPointToAskNotAutoOrFull() {
        let ctx = ToolContext(
            projectRoot: FileManager.default.temporaryDirectory,
            conversationID: UUID(),
            executionMode: .plan,
            authorization: AuthorizationConfig(useInlineRememberedOnly: true)
        )
        let config = AuthorizationConfig(useInlineRememberedOnly: true)

        let cases: [(String, ToolPermission, ToolArguments)] = [
            ("apply_patch", .mutates, ToolArguments(dictionary: ["patch": "*** Begin Patch\n"])),
            ("write_file", .mutates, ToolArguments(dictionary: [
                "path": "/tmp/not-the-session-plan.swift",
                "content": "nope",
            ])),
            ("run_shell", .executes, ToolArguments(dictionary: ["command": "touch /tmp/plan-nope"])),
            ("cron_create", .mutates, ToolArguments(dictionary: [
                "name": "x",
                "prompt": "y",
                "frequency": "daily",
            ])),
        ]

        for (tool, permission, args) in cases {
            let outcome = ToolAuthorization.evaluate(
                toolName: tool,
                permission: permission,
                arguments: args,
                context: ctx,
                config: config
            )
            guard case .deny(let reason) = outcome else {
                return XCTFail("\(tool) in Plan must deny, got \(outcome)")
            }
            let lower = reason.lowercased()
            XCTAssertFalse(
                lower.contains("auto or full"),
                "\(tool) deny must not send the model to Auto/Full: \(reason)")
            XCTAssertTrue(
                lower.contains("ask"),
                "\(tool) deny must name Ask, got: \(reason)")
        }
    }
}
