//
//  LoopModeComposerTests.swift
//
//  Loop mode is a composer toggle. The project-open task must not arm it.
//  The planner turn is the orchestrator. The worker turn is the worker.
//

import XCTest
import AgentCore
@testable import VibeCoderApp

final class LoopModeComposerTests: XCTestCase {

    func testComposerIconLabelsAndPlacement() throws {
        let bar = try appSource("Views/Chat/InputBarViewV2.swift")
        XCTAssertTrue(bar.contains("arrow.triangle.2.circlepath"))
        for label in ["Loop off", "Loop on · idle", "Loop on · running", "Loop on · rotated", "Loop on · blocked"] {
            XCTAssertTrue(bar.contains("\"\(label)\""), label)
        }
        for retired in ["Loop idle", "Loop running", "Loop rotated", "Loop blocked"] {
            XCTAssertFalse(bar.contains("\"\(retired)\""), "retired label \(retired)")
        }
        XCTAssertTrue(
            bar.contains("loopStatus == .off ? Theme.Palette.secondary : Theme.Palette.accent"),
            "the icon stays accent-colored whenever the mode is on")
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
        XCTAssertTrue(body.contains("mode.routesToOrchestrator"), "ownsComposer returns mode.routesToOrchestrator")
        XCTAssertFalse(body.contains("phase"), "ownsComposer must not consult phase")
        XCTAssertFalse(body.contains(".awaitingTask"), "ownsComposer must not require .awaitingTask")
        XCTAssertFalse(body.contains(".awaitingConfirmation"), "ownsComposer must not require .awaitingConfirmation")
        XCTAssertFalse(body.contains(".running"), "ownsComposer must not require .running")
        XCTAssertTrue(chat.contains("LoopSessionMode()"), "CodingLoopHost starts off")
    }

    func testHandleSendArmsThenSubmitsBeforeNormalAgent() throws {
        let chat = try appSource("Views/ChatView.swift")
        let send = region(chat, from: "private func handleSend()", to: "private func renderMarkdown()")
        XCTAssertFalse(send.isEmpty, "handleSend missing")
        XCTAssertTrue(send.contains("ownsComposer"), "mode on owns the composer")
        XCTAssertTrue(send.contains("isArmed"), "arm only when the loop is not armed yet")
        XCTAssertTrue(send.contains("arm("))
        XCTAssertTrue(send.contains("submit("))
        XCTAssertTrue(send.contains("homeDirectoryForCurrentUser"), "fallback directory is under the home folder")
        XCTAssertTrue(send.contains("\"VibeCoder Projects/Default Workspace\""))
        XCTAssertTrue(send.contains("createDirectory"), "create the fallback directory when it is missing")
        XCTAssertTrue(send.contains("statusLine"), "an arm failure is a status line")
        guard let arm = send.range(of: "arm("), let normal = send.range(of: "viewModel.send") else {
            XCTFail("handleSend must arm and must still contain viewModel.send after the mode-on return")
            return
        }
        XCTAssertTrue(
            send.distance(from: send.startIndex, to: arm.lowerBound)
                < send.distance(from: send.startIndex, to: normal.lowerBound),
            "the mode-on path arms before viewModel.send")
        let between = String(send[arm.upperBound..<normal.lowerBound])
        XCTAssertTrue(between.contains("submit"), "arm, then submit")
        XCTAssertTrue(between.contains("return"), "mode on returns before viewModel.send")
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

        let card = region(chat, from: "private struct LoopProgressCard", to: "final class CodingLoopHost")
        XCTAssertFalse(card.isEmpty, "LoopProgressCard missing")
        XCTAssertTrue(card.contains(".loop/handoff.md"), "a handoff is still read")
        XCTAssertTrue(card.contains("cardLines"), "a handoff still lists the tasks")
        for label in ["Loop on · idle", "Loop on · running", "Loop on · rotated", "Loop on · blocked"] {
            XCTAssertTrue(card.contains("\"\(label)\""), label)
        }
        guard let bodyStart = card.range(of: "var body: some View") else {
            XCTFail("LoopProgressCard body missing")
            return
        }
        let head = String(card[bodyStart.lowerBound...].prefix(900))
        XCTAssertTrue(head.contains("Theme.Palette.surface"), "the card is visible as soon as it is mounted")
        XCTAssertFalse(head.contains("if let document"), "a missing handoff must not hide the card")
        XCTAssertFalse(head.contains("Self.visible"), "a missing handoff must not hide the card")
    }

    func testProgressCardReadsArmedFolder() throws {
        let chat = try appSource("Views/ChatView.swift")
        let overlay = region(chat, from: ".overlay(alignment: .bottomTrailing)", to: "onChange(of: codingLoop.phase)")
        XCTAssertTrue(overlay.contains("LoopProgressCard"))
        XCTAssertTrue(overlay.contains("codingLoop.armedFolder"), "LoopProgressCard receives the armed folder")
        guard let armed = overlay.range(of: "armedFolder"),
              let fallback = overlay.range(of: "loopProjectRoot") else {
            XCTFail("pass the armed folder, and use loopProjectRoot only when nothing is armed yet")
            return
        }
        XCTAssertTrue(
            overlay.distance(from: overlay.startIndex, to: armed.lowerBound)
                < overlay.distance(from: overlay.startIndex, to: fallback.lowerBound),
            "loopProjectRoot is only the fallback")
        XCTAssertTrue(overlay.contains("??"))
        guard let host = chat.range(of: "final class CodingLoopHost") else {
            XCTFail("CodingLoopHost missing")
            return
        }
        let hostHead = String(chat[host.lowerBound...].prefix(800))
        XCTAssertTrue(hostHead.contains("var armedFolder"), "CodingLoopHost publishes the armed folder")
    }

    func testCodeModeTurnsLoopOn() throws {
        let chat = try appSource("Views/ChatView.swift")
        guard let decl = chat.range(of: "struct ChatView: View") else {
            XCTFail("ChatView missing")
            return
        }
        let head = String(chat[decl.lowerBound...].prefix(600))
        XCTAssertTrue(
            head.contains("codeMode: Bool = false"),
            "ChatView accepts codeMode, default false")
        guard let apply = chat.range(of: "func applyCodeMode(") else {
            XCTFail("when codeMode is true the loop mode is turned on")
            return
        }
        let body = String(chat[apply.lowerBound...].prefix(600))
        XCTAssertTrue(body.contains("codeMode"))
        XCTAssertTrue(body.contains("routesToOrchestrator"))
        XCTAssertTrue(body.contains("mode.toggle()"), "code mode turns the loop mode on")
    }

    func testLiveRowShowsWaitingForApprovalInsteadOfWorking() throws {
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(isWorker: true, text: "fetching", approvalPending: true),
            "waiting-for-approval")
        XCTAssertFalse(
            LoopLiveTurnCopy.animates(isWorkingMoment: true, text: "fetching", approvalPending: true),
            "a pending approval does not keep the working animation")
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(isWorker: false, text: "", approvalPending: true),
            "waiting-for-approval",
            "an orchestrator approval is the same waiting row")
        XCTAssertFalse(
            LoopLiveTurnCopy.animates(isWorkingMoment: true, text: "", approvalPending: true))
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(isWorker: true, text: "still going", approvalPending: false),
            "Working")
        XCTAssertTrue(
            LoopLiveTurnCopy.animates(isWorkingMoment: true, text: "still going", approvalPending: false))
        XCTAssertNil(
            LoopLiveTurnCopy.statusLine(isWorker: false, text: "planning", approvalPending: false))

        let denied = "Permission denied: User denied 'run_shell': Auto mode requires approval"
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(isWorker: true, text: denied, approvalPending: false),
            "Blocked")
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(isWorker: true, text: denied, approvalPending: true),
            "Blocked",
            "a denial stays Blocked")
        XCTAssertFalse(
            LoopLiveTurnCopy.animates(isWorkingMoment: true, text: denied, approvalPending: false))
        XCTAssertEqual(
            LoopLiveTurnCopy.statusLine(
                isWorker: true,
                text: "BLOCKED no network egress",
                approvalPending: false),
            "Blocked")

        XCTAssertTrue(LoopLiveTurnCopy.approvalPending(shell: true, patch: false, plan: false, question: false))
        XCTAssertTrue(LoopLiveTurnCopy.approvalPending(shell: false, patch: true, plan: false, question: false))
        XCTAssertTrue(LoopLiveTurnCopy.approvalPending(shell: false, patch: false, plan: true, question: false))
        XCTAssertTrue(LoopLiveTurnCopy.approvalPending(shell: false, patch: false, plan: false, question: true))
        XCTAssertFalse(LoopLiveTurnCopy.approvalPending(shell: false, patch: false, plan: false, question: false))

        let chat = try appSource("Views/ChatView.swift")
        let call = region(chat, from: "LoopLiveTurnRow(", to: ".id(\"loop-live\")")
        XCTAssertTrue(call.contains("shellApprovalCoordinatorService"), "shell approval reaches the live row")
        XCTAssertTrue(call.contains("patchReviewCoordinator"), "patch approval reaches the live row")
        XCTAssertTrue(call.contains("planApprovalCoordinator"), "plan approval reaches the live row")
        XCTAssertTrue(call.contains("userQuestionCoordinator"), "question approval reaches the live row")
        let row = region(chat, from: "private struct LoopLiveTurnRow", to: "private final class TextBox")
        XCTAssertTrue(row.contains("@ObservedObject"), "the row observes the approval coordinators")
        XCTAssertTrue(row.contains("shell.pending"))
        XCTAssertTrue(row.contains("pendingBatch"))
        XCTAssertTrue(row.contains("pendingPlan"))
        XCTAssertTrue(row.contains("pendingQuestion"))
        XCTAssertTrue(row.contains("LoopLiveTurnCopy.statusLine"))
        XCTAssertTrue(row.contains("LoopLiveTurnCopy.approvalPending"))
        XCTAssertTrue(row.contains("LoopLiveTurnCopy.animates"))
        XCTAssertTrue(row.contains("showsBlock"))
        XCTAssertTrue(row.contains("LoopWorkerReport.isBlocked"))
        XCTAssertTrue(chat.contains("\"waiting-for-approval\""))
    }

    func testVisibleLiveTextCapsTheMidChatCardOnly() throws {
        XCTAssertEqual(LoopLiveTurnCopy.visibleLineCap, 12)
        XCTAssertEqual(LoopLiveTurnCopy.visibleCharCap, 800)

        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText(""), "")
        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText("  \n"), "")
        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText("hello"), "hello")

        let twelve = (1...12).map { "row \($0)" }.joined(separator: "\n")
        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText(twelve), twelve)

        let thirteen = (1...13).map { "row \($0)" }.joined(separator: "\n")
        let lastTwelve = (2...13).map { "row \($0)" }.joined(separator: "\n")
        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText(thirteen), "…" + lastTwelve)
        XCTAssertFalse(LoopLiveTurnCopy.visibleLiveText(thirteen).contains("row 1\n"))
        XCTAssertEqual(
            LoopLiveTurnCopy.visibleLiveText(thirteen)
                .components(separatedBy: "\n").count,
            12)

        let exact = String(repeating: "c", count: LoopLiveTurnCopy.visibleCharCap)
        XCTAssertEqual(LoopLiveTurnCopy.visibleLiveText(exact), exact)
        let over = String(repeating: "d", count: LoopLiveTurnCopy.visibleCharCap + 1)
        XCTAssertEqual(
            LoopLiveTurnCopy.visibleLiveText(over),
            "…" + String(repeating: "d", count: LoopLiveTurnCopy.visibleCharCap))

        let longLines = (1...20).map { index in
            String(format: "%03d-", index) + String(repeating: "x", count: 90)
        }.joined(separator: "\n")
        let both = LoopLiveTurnCopy.visibleLiveText(longLines)
        XCTAssertTrue(both.hasPrefix("…"))
        XCTAssertLessThanOrEqual(both.count, LoopLiveTurnCopy.visibleCharCap + 1)
        XCTAssertTrue(longLines.hasSuffix(String(both.dropFirst())))
        XCTAssertTrue(both.contains("020-"))
        XCTAssertFalse(both.contains("001-"))
        XCTAssertLessThanOrEqual(
            both.components(separatedBy: "\n").count,
            LoopLiveTurnCopy.visibleLineCap)

        let chat = try appSource("Views/ChatView.swift")
        let row = region(chat, from: "private struct LoopLiveTurnRow", to: "private final class TextBox")
        XCTAssertTrue(row.contains("LoopLiveTurnCopy.visibleLiveText(text)"))
        XCTAssertTrue(row.contains("lineLimit(LoopLiveTurnCopy.visibleLineCap)"))
        XCTAssertTrue(row.contains("truncationMode(.head)"))
        XCTAssertTrue(
            row.contains("text: text"),
            "Working / waiting-for-approval / Blocked still see the full live text")
        let finish = region(chat, from: "func finishVisibleTurn()", to: "func applyCodeMode(")
        XCTAssertTrue(finish.contains("drainSettled()"))
        XCTAssertTrue(finish.contains("visibleReply"))
        XCTAssertFalse(finish.contains("visibleLiveText"))
        let reply = region(chat, from: "private static func visibleReply(", to: "func resolveModel(")
        XCTAssertTrue(reply.contains("loopVisibleText"))
        XCTAssertFalse(reply.contains("visibleLiveText"))
        let settled = region(chat, from: "func drainSettled()", to: "private struct LoopLiveTurnRow")
        XCTAssertTrue(settled.contains("settled.joined"))
        XCTAssertFalse(settled.contains("visibleLiveText"))
        XCTAssertFalse(settled.contains("visibleCharCap"))
    }

    func testBannerFollowsBlockedAndWaitingAndSettlesBlocked() throws {
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .running, icon: .running, liveRow: "Blocked"),
            LoopChatStatusCopy.blocked)
        XCTAssertNotEqual(
            LoopChatStatusCopy.line(phase: .running, icon: .running, liveRow: "Blocked"),
            LoopChatStatusCopy.working)
        XCTAssertEqual(
            LoopChatStatusCopy.line(
                phase: .running,
                icon: .running,
                liveRow: LoopLiveTurnCopy.waitingForApproval),
            LoopChatStatusCopy.waitingForApproval)
        XCTAssertNotEqual(
            LoopChatStatusCopy.line(
                phase: .running,
                icon: .running,
                liveRow: LoopLiveTurnCopy.waitingForApproval),
            LoopChatStatusCopy.working)
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .running, icon: .running, liveRow: "Working"),
            LoopChatStatusCopy.working)
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .running, icon: .running, liveRow: nil),
            LoopChatStatusCopy.working)
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .awaitingTask, icon: .blocked, liveRow: nil),
            LoopChatStatusCopy.blocked)
        XCTAssertNotEqual(
            LoopChatStatusCopy.line(phase: .awaitingTask, icon: .blocked, liveRow: nil),
            LoopChatStatusCopy.working)
        XCTAssertNotEqual(
            LoopChatStatusCopy.line(phase: .awaitingTask, icon: .blocked, liveRow: nil),
            LoopChatStatusCopy.ready)
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .awaitingTask, icon: .idle, liveRow: nil),
            LoopChatStatusCopy.ready)
        XCTAssertEqual(
            LoopChatStatusCopy.line(phase: .awaitingConfirmation, icon: .idle, liveRow: nil),
            LoopChatStatusCopy.parked)

        XCTAssertEqual(
            LoopCardStatusCopy.icon(proposed: .blocked, blockedCount: 0, hasOpenWork: true),
            .running)
        XCTAssertEqual(
            LoopCardStatusCopy.icon(proposed: .blocked, blockedCount: 0, hasOpenWork: false),
            .idle)
        XCTAssertEqual(
            LoopCardStatusCopy.icon(proposed: .blocked, blockedCount: 1, hasOpenWork: true),
            .blocked)
        XCTAssertEqual(
            LoopCardStatusCopy.icon(proposed: .running, blockedCount: 0, hasOpenWork: true),
            .running)

        let chat = try appSource("Views/ChatView.swift")
        let phaseChange = region(chat, from: ".onChange(of: codingLoop.phase)", to: "exportConversationRequested")
        XCTAssertTrue(phaseChange.contains("syncLoopBanner()"))
        XCTAssertFalse(phaseChange.contains("Coding loop is working."))
        let card = region(chat, from: "private struct LoopProgressCard", to: "final class CodingLoopHost")
        XCTAssertTrue(card.contains("LoopCardStatusCopy.icon"))
        XCTAssertTrue(card.contains("blockedCount"))
        XCTAssertTrue(card.contains("onChange(of: status)"))
        let submit = region(chat, from: "func submit(_ problem: String)", to: "func confirm()")
        guard let running = submit.range(of: "iconStatus = .running"),
              let call = submit.range(of: "loop?.submit") else {
            XCTFail("submit must publish running before the loop replaces the handoff")
            return
        }
        XCTAssertLessThan(running.lowerBound, call.lowerBound)
        XCTAssertFalse(
            String(submit[..<call.lowerBound]).contains("refreshIconStatus"),
            "a pre-submit icon read can still be blocked while the new task is in progress")
        XCTAssertTrue(chat.contains("setBlockedRefresh"))
        XCTAssertTrue(chat.contains("refreshIconIfBlockedPing"))
        XCTAssertTrue(chat.contains("LoopChatStatusCopy.line"))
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
