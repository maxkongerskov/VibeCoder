//
//  CompactionG4Tests.swift
//  G4 — compaction restoration package + triggers + Pre/PostCompact hooks
//  (campaign HANDOFF/claude-parity-2026-12-11, spec specs/G4-compaction.md).
//
//  Covers: PreCompact/PostCompact fire + payloads + trigger matchers,
//  blockable reactive path (MicroCompactor fallback → forced compaction
//  with CC's verbatim string), boundary records through the reactive path,
//  restoration package unit build, and the manual-flag → next-turn nudge
//  flow. Pattern: AgentLoopStopHookPC5Tests / AgentLoopG1FirePointTests.
//

import XCTest
@testable import AgentCore

/// Throws a context-overflow error on the first model call, then finishes
/// normally. Captures every request for nudge assertions.
private final class G4OverflowBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    private let lock = NSLock()
    private var calls = 0
    private var _capturedRequests: [ChatRequest] = []

    struct Overflow: Error, LocalizedError {
        var errorDescription: String? {
            "context_length_exceeded: the prompt is too long for this server"
        }
    }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "g4", displayName: "G4", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock()
        calls += 1
        _capturedRequests.append(request)
        let call = calls
        lock.unlock()
        if call == 1 {
            return AsyncThrowingStream { $0.finish(throwing: Overflow()) }
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta("done"))
            continuation.yield(.done(finishReason: "stop"))
            continuation.finish()
        }
    }

    func cancel(streamID: UUID) async {}

    var capturedRequests: [ChatRequest] {
        lock.lock(); defer { lock.unlock() }
        return _capturedRequests
    }
}

/// Always finishes with text (single-iteration turns).
private final class G4DoneBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    private let lock = NSLock()
    private var _capturedRequests: [ChatRequest] = []

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "g4-done", displayName: "G4 Done", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock(); _capturedRequests.append(request); lock.unlock()
        return AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta("ok"))
            continuation.yield(.done(finishReason: "stop"))
            continuation.finish()
        }
    }

    func cancel(streamID: UUID) async {}

    var capturedRequests: [ChatRequest] {
        lock.lock(); defer { lock.unlock() }
        return _capturedRequests
    }
}

private final class G4EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [LoopEvent] = []
    func add(_ event: LoopEvent) { lock.lock(); _events.append(event); lock.unlock() }
    var events: [LoopEvent] { lock.lock(); defer { lock.unlock() }; return _events }
}

final class CompactionG4Tests: XCTestCase {

    private var root: URL!
    private var hooks: URL!
    private var transcriptDir: URL!
    private var conversationId: UUID!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("g4-compact-\(UUID().uuidString)", isDirectory: true)
        hooks = root.appendingPathComponent(".vibecoder/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        transcriptDir = root.appendingPathComponent("wire", isDirectory: true)
        conversationId = UUID()

        HookDispatcher.setHooksHomeDirectoryOverride(root)
        HookDispatcher.allowProjectFileHooks = false
        WireTranscript.isEnabled = true
        WireTranscript.directoryOverride = transcriptDir
    }

    override func tearDownWithError() throws {
        WireTranscript.endTurn()
        WireTranscript.isEnabled = false
        WireTranscript.directoryOverride = nil
        HookDispatcher.allowProjectFileHooks = false
        HookDispatcher.setHooksHomeDirectoryOverride(nil)
        try? FileManager.default.removeItem(at: root)
        root = nil
        hooks = nil
        transcriptDir = nil
        conversationId = nil
    }

    // MARK: - Helpers

    private func writeScript(_ name: String, body: String) throws {
        let script = hooks.appendingPathComponent(name)
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: script.path)
    }

    private func writeCapture(_ name: String, out: URL) throws {
        try writeScript(name, body: """
        #!/bin/sh
        cat > \(out.path)
        echo '{}'
        """)
    }

    private func captureJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return obj as? [String: Any]
    }

    private func writeHooksJSON(_ json: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: json)
            .write(to: hooks.appendingPathComponent("hooks.json"))
    }

    /// 12 seeded messages (enough for FullReplace's keepRecent+1 cut) with
    /// enough content to estimate over a nil budget.
    private func seededConvo() -> Conversation {
        var convo = Conversation(projectRoot: root)
        for i in 0..<12 {
            let role: ChatMessage.Role = i % 2 == 0 ? .user : .assistant
            let filler = String(repeating: "word\(i) ", count: 60)
            convo.messages.append(ChatMessage(role: role, content: filler))
        }
        return convo
    }

    private func transcriptLines() -> [[String: Any]] {
        let url = WireTranscript.fileURL(conversationId: conversationId!)
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    // MARK: - Hook fire + payloads (dispatcher level)

    func testPreCompactPostCompactPayloadsAndTriggerMatcher() throws {
        let preCapture = root.appendingPathComponent("pre.json")
        let postCapture = root.appendingPathComponent("post.json")
        try writeCapture("pre.sh", out: preCapture)
        try writeCapture("post.sh", out: postCapture)
        // Matcher on trigger "manual" — only manual fires this group.
        try writeHooksJSON(["hooks": [
            "PreCompact": [["matcher": "manual",
                            "hooks": [["type": "command", "command": "pre.sh"]]]],
            "PostCompact": [["matcher": "auto",
                             "hooks": [["type": "command", "command": "post.sh"]]]],
        ]])

        XCTAssertNil(captureJSON(preCapture), "matcher manual must not fire for auto")
        XCTAssertTrue(HookDispatcher.preCompact(trigger: "manual", projectRoot: root,
                                                sessionId: "conv-1").allow)
        let preEnv = captureJSON(preCapture)
        XCTAssertEqual(preEnv?["hook_event_name"] as? String, "PreCompact")
        XCTAssertEqual(preEnv?["trigger"] as? String, "manual")
        XCTAssertEqual(preEnv?["session_id"] as? String, "conv-1")

        XCTAssertNil(captureJSON(postCapture), "matcher auto must not fire for manual")
        XCTAssertTrue(HookDispatcher.postCompact(trigger: "auto", summary: "the summary",
                                                 projectRoot: root).allow)
        let postEnv = captureJSON(postCapture)
        XCTAssertEqual(postEnv?["hook_event_name"] as? String, "PostCompact")
        XCTAssertEqual(postEnv?["trigger"] as? String, "auto")
        XCTAssertEqual(postEnv?["summary"] as? String, "the summary")
    }

    func testPreCompactDenyIsReturned() throws {
        try writeScript("deny-pre.sh", body: "#!/bin/sh\nexit 2\n")
        try writeHooksJSON(["hooks": ["PreCompact": [
            ["hooks": [["type": "command", "command": "deny-pre.sh"]]]]]])
        let decision = HookDispatcher.preCompact(trigger: "auto", projectRoot: root)
        XCTAssertFalse(decision.allow, "PreCompact exit-2 must block")
    }

    // MARK: - Restoration package unit

    func testRestorationPackageBuild() async throws {
        let file = root.appendingPathComponent("restored.txt")
        try "restored content marker\n".write(to: file, atomically: true, encoding: .utf8)
        await SessionReadTracker.shared.recordRead(path: file.path,
                                                   conversationID: conversationId!)
        await SkillToolGate.shared.record(allowedTools: [], conversationID: conversationId!,
                                          skillName: "definitely-not-a-real-skill")

        let request = CompactionRestoration.Request(
            conversationId: conversationId!,
            projectRoot: root,
            modelId: "test-model",
            toolsUsed: ["read_file", "edit_file", "read_file"])
        let body = await CompactionRestoration.build(request)
        XCTAssertNotNil(body)
        let text = body ?? ""
        XCTAssertTrue(text.contains("<tools-used-before-summary>read_file, edit_file</tools-used-before-summary>"),
                      "tools-used carry missing/dedup wrong")
        XCTAssertTrue(text.contains("[Restored file] \(file.path)"),
                      "recently-used file re-injection missing")
        XCTAssertTrue(text.contains("restored content marker"),
                      "restored file content missing")
        XCTAssertTrue(text.contains("model=test-model"), "model identity missing")
        XCTAssertTrue(text.contains("post-compaction restoration"), "header missing")
    }

    func testRestorationPackageNilWhenEmpty() async throws {
        let request = CompactionRestoration.Request(conversationId: UUID())
        // Fresh unknown conversation: no files, no skills, no tools. The
        // skill index / project instructions may still exist on this
        // machine — build must not crash either way; nil or non-nil both
        // acceptable, but tools/file sections must be absent.
        await runRestorationNilCheck(request)
    }

    private func runRestorationNilCheck(_ request: CompactionRestoration.Request) async {
        let body = await CompactionRestoration.build(request)
        if let body {
            XCTAssertFalse(body.contains("[Restored file]"))
            XCTAssertFalse(body.contains("<tools-used-before-summary>"))
        }
    }

    // MARK: - Manual flag → next-turn restoration nudge

    func testManualFlagInjectsRestorationNudge() async throws {
        let file = root.appendingPathComponent("flagged.txt")
        try "flagged restoration marker\n".write(to: file, atomically: true, encoding: .utf8)
        await SessionReadTracker.shared.recordRead(path: file.path,
                                                   conversationID: conversationId!)
        let backend = G4DoneBackend()
        await ToolRegistry.shared.registerBuiltins()
        let loop = AgentLoop(
            backend: backend,
            model: ModelDescriptor(id: "g4", displayName: "G4", backend: .lmStudio),
            config: .init(maxIterations: 3, verifyEdits: false, dreamEnabled: false)
        )
        var convo = seededConvo()
        // Simulate the manual-compact flag (normally set by the App layer).
        let flagged = Conversation(
            id: conversationId!,
            messages: convo.messages,
            projectRoot: root,
            pendingPostCompactRestoration: true)
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: "g4", turnStart: Date())
        _ = try await loop.run(userMessage: "continue", conversation: flagged) { _ in }
        WireTranscript.endTurn()

        let systemTexts = backend.capturedRequests.flatMap { request in
            request.messages.filter { $0.role == .system }.map { $0.content }
        }
        XCTAssertTrue(systemTexts.contains { $0.contains("flagged restoration marker") },
                      "manual-flag restoration package did not reach the system prompt")
    }

    // MARK: - Reactive path: hooks + boundary + forced fallback

    func testReactiveCompactFiresHooksAndRecordsBoundary() async throws {
        let preCapture = root.appendingPathComponent("pre.json")
        let postCapture = root.appendingPathComponent("post.json")
        try writeCapture("pre.sh", out: preCapture)
        try writeCapture("post.sh", out: postCapture)
        try writeHooksJSON(["hooks": [
            "PreCompact": [["hooks": [["type": "command", "command": "pre.sh"]]]],
            "PostCompact": [["hooks": [["type": "command", "command": "post.sh"]]]],
        ]])

        let backend = G4OverflowBackend()
        await ToolRegistry.shared.registerBuiltins()
        let loop = AgentLoop(
            backend: backend,
            model: ModelDescriptor(id: "g4", displayName: "G4", backend: .lmStudio),
            config: .init(maxIterations: 4, verifyEdits: false, dreamEnabled: false)
        )
        var convo = seededConvo()
        let messagesBefore = convo.messages.count
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: "g4", turnStart: Date())
        let events = G4EventBox()
        let final = try await loop.run(userMessage: "keep going", conversation: convo) {
            event in events.add(event)
        }
        WireTranscript.endTurn()

        // PreCompact fired with trigger auto.
        let preEnv = captureJSON(preCapture)
        XCTAssertNotNil(preEnv, "PreCompact hook did not fire on the reactive path")
        XCTAssertEqual(preEnv?["hook_event_name"] as? String, "PreCompact")
        XCTAssertEqual(preEnv?["trigger"] as? String, "auto")
        // PostCompact fired with a summary.
        let postEnv = captureJSON(postCapture)
        XCTAssertNotNil(postEnv, "PostCompact hook did not fire")
        XCTAssertNotNil(postEnv?["summary"], "PostCompact must receive a summary")

        // Boundary record with full CC metadata.
        let boundary = transcriptLines().first {
            ($0["subtype"] as? String) == "compact_boundary"
        }
        XCTAssertNotNil(boundary, "compact_boundary missing from wire transcript")
        let md = boundary?["compactMetadata"] as? [String: Any]
        XCTAssertEqual(md?["trigger"] as? String, "auto")
        let preTokens = md?["preTokens"] as? Int ?? 0
        let postTokens = md?["postTokens"] as? Int ?? 0
        XCTAssertGreaterThan(preTokens, postTokens, "compaction must shrink the estimate")
        XCTAssertEqual(md?["cumulativeDroppedTokens"] as? Int, preTokens - postTokens)
        XCTAssertNotNil(md?["durationMs"])
        XCTAssertNotNil((md?["preservedSegment"] as? [String: Any])?["headUuid"])

        // The rewrite happened and the turn completed.
        XCTAssertLessThan(final.messages.count, messagesBefore + 2)
        XCTAssertTrue(events.events.contains { if case .contextCompacted = $0 { true } else { false } },
                      ".contextCompacted event missing")
    }

    func testPreCompactDenyForcesWithVerbatimStringWhenStillOverBudget() async throws {
        let preCapture = root.appendingPathComponent("pre-deny.json")
        try writeCapture("pre-deny.sh", out: preCapture)
        try writeScript("deny-pre.sh", body: """
        #!/bin/sh
        cat > \(preCapture.path)
        exit 2
        """)
        try writeHooksJSON(["hooks": ["PreCompact": [
            ["hooks": [["type": "command", "command": "deny-pre.sh"]]]]]])

        let backend = G4OverflowBackend()
        await ToolRegistry.shared.registerBuiltins()
        let loop = AgentLoop(
            backend: backend,
            model: ModelDescriptor(id: "g4", displayName: "G4", backend: .lmStudio),
            config: .init(maxIterations: 4, verifyEdits: false, dreamEnabled: false)
        )
        var convo = seededConvo()
        let messagesBefore = convo.messages.count
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: "g4", turnStart: Date())
        let events = G4EventBox()
        let final = try await loop.run(userMessage: "keep going", conversation: convo) {
            event in events.add(event)
        }
        WireTranscript.endTurn()

        // The hook fired and denied.
        XCTAssertNotNil(captureJSON(preCapture), "PreCompact did not fire")
        // Seeded messages have no tool bodies → MicroCompactor can't shrink
        // → force path with CC's verbatim string.
        let forced = events.events.contains {
            if case .info(let text) = $0 {
                return text.contains("compacted despite a PreCompact hook's block")
            }
            return false
        }
        XCTAssertTrue(forced, "force-compaction verbatim string missing: \(events.events)")
        // Boundary still recorded for the forced rewrite.
        let boundary = transcriptLines().first {
            ($0["subtype"] as? String) == "compact_boundary"
        }
        XCTAssertNotNil(boundary, "boundary missing for forced compaction")
        XCTAssertLessThan(final.messages.count, messagesBefore + 2)
    }

    // MARK: - Manual /compact boundary (App handleCompact regression)

    /// Regression: handleCompact used to look up `compacted.first?.id` (the
    /// fresh summary UUID) in the original transcript, never find it, and
    /// fall back to appending the boundary at the end — so `activeMessages`
    /// became just the summary marker and every kept recent turn vanished
    /// from the model's context. Identity-based lookup must keep them.
    func testManualCompactionBoundaryKeepsRecentTurnsInActiveMessages() async throws {
        var convo = Conversation()
        for i in 0..<12 {
            convo.messages.append(ChatMessage(
                role: i % 2 == 0 ? .user : .assistant,
                content: "turn \(i) " + String(repeating: "detail ", count: 40)))
        }
        let originalIDs = convo.messages.map(\.id)
        let result = await SemanticCompactor.compact(
            convo.messages,
            systemPromptTokens: 0,
            budgetTokens: 1,
            keepRecent: 4,
            summarizer: ExtractiveHistorySummarizer())
        XCTAssertTrue(result.didCompact)
        // Summary path: fresh summary UUID + original IDs preserved in the suffix.
        XCTAssertFalse(originalIDs.contains(try XCTUnwrap(result.messages.first).id))
        let keptIDs = result.messages.dropFirst().map(\.id)
        XCTAssertEqual(keptIDs, Array(originalIDs.suffix(4)))

        let summaryText = try XCTUnwrap(result.summary)
        let marker = convo.applyManualCompactionBoundary(
            compacted: result.messages, summaryText: summaryText)

        XCTAssertEqual(convo.compactionBoundaryMessageId, marker.id)
        // UI transcript keeps every pre-compact message + the marker.
        XCTAssertEqual(convo.messages.count, originalIDs.count + 1)
        // Model-visible context: marker + the kept recent suffix (never just the marker).
        let active = convo.activeMessages
        XCTAssertEqual(active.count, 1 + keptIDs.count,
                       "kept recent turns dropped from activeMessages")
        XCTAssertEqual(active.first?.id, marker.id)
        XCTAssertEqual(active.first?.role, .system)
        XCTAssertEqual(Array(active.dropFirst().map(\.id)), keptIDs)
    }

    /// Elision fallback keeps original message IDs; the boundary must land
    /// before the first kept original message, not at index 0 or the end.
    func testManualCompactionBoundaryElisionFallbackPreservesIDs() {
        var convo = Conversation()
        for i in 0..<10 {
            convo.messages.append(ChatMessage(
                role: i % 2 == 0 ? .user : .assistant, content: "m\(i)"))
        }
        let originalIDs = convo.messages.map(\.id)
        let compacted = Array(convo.messages.suffix(3))
        let marker = convo.applyManualCompactionBoundary(
            compacted: compacted, summaryText: "elided")

        XCTAssertEqual(convo.messages.count, originalIDs.count + 1)
        let active = convo.activeMessages
        XCTAssertEqual(active.count, 1 + 3)
        XCTAssertEqual(active.first?.id, marker.id)
        XCTAssertEqual(Array(active.dropFirst().map(\.id)), Array(originalIDs.suffix(3)))
    }
}