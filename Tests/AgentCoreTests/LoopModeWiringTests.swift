//
//  LoopModeWiringTests.swift
//
//  The product loop role has to reach the assembler from AgentLoop.
//  Orchestrator turns stay empty because LoopToolGate already denies
//  every tool for that role. This test only checks the call site.
//

import XCTest

final class LoopModeWiringTests: XCTestCase {

    func testAgentLoopPassesLoopTurnRoleIntoAssembler() throws {
        let source = try String(contentsOf: agentLoopURL, encoding: .utf8)
        XCTAssertTrue(
            source.contains("var loopTurnRole: LoopTurnRole"),
            "AgentLoop.Configuration must store loopTurnRole")
        XCTAssertTrue(
            source.contains("loopTurnRole: LoopTurnRole = .userFacing"),
            "loopTurnRole must default to userFacing")
        XCTAssertTrue(
            source.contains("role: config.loopTurnRole"),
            "baseSchemas must be called with role: config.loopTurnRole")
    }

    private var agentLoopURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCore/Agent/AgentLoop.swift")
    }
}
