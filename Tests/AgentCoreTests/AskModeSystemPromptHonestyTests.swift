//
//  AskModeSystemPromptHonestyTests.swift
//
//  Ask-mode systemPromptSummary is injected into the model. It must
//  describe host review in the composer (Apply / Reject), not a
//  covering review sheet. Full still mentions the confirm-card family.
//

import XCTest
@testable import AgentCore

final class AskModeSystemPromptHonestyTests: XCTestCase {

    func testAskSystemPromptSummaryDescribesComposerHostReview() {
        let summary = ExecutionMode.build.systemPromptSummary
        let lower = summary.lowercased()
        XCTAssertFalse(
            lower.contains("review sheet"),
            "Ask prompt must not tell the model to expect a covering review sheet")
        XCTAssertTrue(
            lower.contains("composer") || lower.contains("host review"),
            "Ask prompt must mention composer or host review, got: \(summary)")
        XCTAssertTrue(
            summary.contains("Apply") && summary.contains("Reject"),
            "Ask prompt should name Apply / Reject, got: \(summary)")
        XCTAssertTrue(ExecutionMode.build.enablesPatchReview)
    }

    func testFullSystemPromptSummaryMentionsConfirmCardFamily() {
        let summary = ExecutionMode.yolo.systemPromptSummary
        let lower = summary.lowercased()
        XCTAssertTrue(
            lower.contains("confirm card") || lower.contains("cron_create"),
            "Full prompt must mention that schedule confirm cards still wait, got: \(summary)")
        XCTAssertFalse(lower.contains("review sheet"))
        XCTAssertFalse(ExecutionMode.yolo.enablesPatchReview)
    }
}
