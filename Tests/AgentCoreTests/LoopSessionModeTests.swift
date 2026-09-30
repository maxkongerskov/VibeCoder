//
//  LoopSessionModeTests.swift
//
//  Chat-session loop mode: off by default, sticky until toggled again.
//

import XCTest
@testable import AgentCore

final class LoopSessionModeTests: XCTestCase {

    func testStartsDisabledAndDoesNotRoute() {
        let mode = LoopSessionMode()
        XCTAssertFalse(mode.enabled)
        XCTAssertFalse(mode.routesToOrchestrator)
    }

    func testToggleFlipsEnabledAndRoutingStaysUntilToggledAgain() {
        var mode = LoopSessionMode()
        XCTAssertFalse(mode.enabled)
        XCTAssertFalse(mode.routesToOrchestrator)

        mode.toggle()
        XCTAssertTrue(mode.enabled)
        XCTAssertTrue(mode.routesToOrchestrator)
        XCTAssertTrue(mode.routesToOrchestrator)

        mode.toggle()
        XCTAssertFalse(mode.enabled)
        XCTAssertFalse(mode.routesToOrchestrator)
    }
}
