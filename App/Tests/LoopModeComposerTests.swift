//
//  LoopModeComposerTests.swift
//
//  Loop mode is a composer toggle. The project-open task must not arm it.
//  The planner turn is the orchestrator. The worker turn is the worker.
//

import XCTest

final class LoopModeComposerTests: XCTestCase {

    func testComposerIconLabelsAndPlacement() throws {
        let bar = try appSource("Views/Chat/InputBarViewV2.swift")
        XCTAssertTrue(bar.contains("arrow.triangle.2.circlepath"))
        for label in ["Loop off", "Loop idle", "Loop running", "Loop rotated", "Loop blocked"] {
            XCTAssertTrue(bar.contains("\"\(label)\""), label)
        }
        guard let toggle = bar.range(of: "ChatAgentModeToggle(chatMode: chatModeBinding)") else {
            XCTFail("ChatAgentModeToggle call site missing")
            return
        }
        let following = String(bar[toggle.upperBound...].prefix(900))
        let symbol = following.range(of: "arrow.triangle.2.circlepath")
        let meter = following.range(of: "showContextMeter")
        XCTAssertNotNil(symbol, "loop icon belongs immediately after ChatAgentModeToggle")
        if let symbol, let meter {
            XCTAssertTrue(
                symbol.lowerBound < meter.lowerBound,
                "loop icon belongs before the context meter")
        }
        if let symbol {
            let around = String(following[symbol.lowerBound...].prefix(400))
            XCTAssertTrue(around.contains("width: 26"))
            XCTAssertTrue(around.contains("height: 26"))
        }
    }

    func testOwnsComposerRequiresOrchestratorRoute() throws {
        let chat = try appSource("Views/ChatView.swift")
        guard let owns = chat.range(of: "var ownsComposer") else {
            XCTFail("ownsComposer missing")
            return
        }
        let rest = chat[owns.lowerBound...]
        guard let arm = rest.range(of: "func arm(") else {
            XCTFail("arm missing")
            return
        }
        let body = String(rest[..<arm.lowerBound])
        XCTAssertTrue(body.contains("routesToOrchestrator"), "ownsComposer must be gated by routesToOrchestrator")
        XCTAssertTrue(body.contains(".awaitingTask"))
        XCTAssertTrue(body.contains(".awaitingConfirmation"))
        XCTAssertTrue(body.contains(".running"))
        XCTAssertTrue(chat.contains("LoopSessionMode()"), "CodingLoopHost starts off")
    }

    func testPlannerIsOrchestratorAndWorkerIsWorker() throws {
        let chat = try appSource("Views/ChatView.swift")
        let driver = region(chat, from: "CallbackLoopDriver", to: "LoopPlanner")
        XCTAssertTrue(driver.contains("LoopTurnRole.worker"), "worker callback sets LoopTurnRole.worker")
        XCTAssertFalse(driver.contains("LoopTurnRole.orchestrator"))
        let planner = region(chat, from: "LoopPlanner", to: "ProductCodingLoop(")
        XCTAssertTrue(planner.contains("LoopTurnRole.orchestrator"), "planner turn sets LoopTurnRole.orchestrator")
        XCTAssertFalse(planner.contains("LoopTurnRole.worker"))
    }

    func testArmOnlyWhenToggleTurnsModeOn() throws {
        let chat = try appSource("Views/ChatView.swift")
        XCTAssertFalse(
            closureCallsArm(chat, marker: ".task(id: loopProjectRoot"),
            "project-open task must not arm the loop")
        XCTAssertFalse(
            closureCallsArm(chat, marker: ".onAppear"),
            "appear must not arm the loop")
        guard let toggle = chat.range(of: "func toggle(") else {
            XCTFail("toggle must arm when the mode turns on")
            return
        }
        let body = String(chat[toggle.lowerBound...].prefix(700))
        XCTAssertTrue(body.contains("mode.toggle()"))
        XCTAssertTrue(body.contains("routesToOrchestrator"))
        XCTAssertTrue(body.contains("arm("))
        XCTAssertFalse(body.contains("removeItem"))
    }

    func testProgressCardFollowsRouteAndStillReadsHandoff() throws {
        let chat = try appSource("Views/ChatView.swift")
        let overlay = region(chat, from: ".overlay(alignment: .bottomTrailing)", to: "floatingPlanPanel")
        XCTAssertTrue(overlay.contains("routesToOrchestrator"))
        XCTAssertTrue(overlay.contains("LoopProgressCard"))
        XCTAssertTrue(chat.contains(".loop/handoff.md"))
    }

    private func closureCallsArm(_ source: String, marker: String) -> Bool {
        var search = source.startIndex
        while let found = source.range(of: marker, range: search..<source.endIndex) {
            let window = String(source[found.upperBound...].prefix(500))
            if window.contains("arm(") { return true }
            search = found.upperBound
        }
        return false
    }

    private func region(_ source: String, from startMarker: String, to endMarker: String) -> String {
        guard let start = source.range(of: startMarker) else { return "" }
        let rest = source[start.lowerBound...]
        guard let end = rest.range(of: endMarker) else { return String(rest.prefix(1500)) }
        return String(rest[..<end.lowerBound])
    }

    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: appRoot.appendingPathComponent(relative), encoding: .utf8)
    }
}
