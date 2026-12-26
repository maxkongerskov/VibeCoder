//
//  RulesRemindersG3G5Tests.swift
//  Campaign HANDOFF/claude-parity-2026-12-11 — Phase 4:
//  G3-T1 (rule-grammar conformance, path-glob file rules, recently-blocked
//  log, precedence smoke) + G5 (FileChangeTracker, changed-on-disk
//  reminder, loop-level T6c reproduction).
//

import XCTest
@testable import AgentCore

// MARK: - G5 loop backend (mutates the watched file between calls)

private final class G5ReadTwiceBackend: InferenceBackend, @unchecked Sendable {
    let identifier: BackendIdentifier = .lmStudio
    /// Distinct argument sets per read — the loop's identical-consecutive-
    /// tool-call stall guard blocks byte-identical repeats.
    private let readArgsByCall: [Int: String]
    private let lock = NSLock()
    private var calls = 0
    private var _requests: [ChatRequest] = []
    /// Invoked at the START of stream() for call N (before the tool dispatch
    /// of that iteration) — the external mutation seam.
    var onCall: ((Int) -> Void)?

    init(readPath: String) {
        readArgsByCall = [
            1: "{\"path\": \"\(readPath)\"}",
            2: "{\"path\": \"\(readPath)\", \"maxLines\": 100}",
        ]
    }

    func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: "g5", displayName: "G5", backend: .lmStudio)]
    }

    func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        lock.lock()
        calls += 1
        _requests.append(request)
        let call = calls
        lock.unlock()
        onCall?(call)
        if call <= 2, let args = readArgsByCall[call] {
            return AsyncThrowingStream { continuation in
                continuation.yield(.toolCallDelta(index: 0, id: "c\(call)",
                                                  name: "read_file",
                                                  argumentsAppend: args))
                continuation.yield(.done(finishReason: "tool_calls"))
                continuation.finish()
            }
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta("done"))
            continuation.yield(.done(finishReason: "stop"))
            continuation.finish()
        }
    }

    func cancel(streamID: UUID) async {}

    var requests: [ChatRequest] {
        lock.lock(); defer { lock.unlock() }
        return _requests
    }
}

final class RulesRemindersG3G5Tests: XCTestCase {

    private var root: URL!
    private var blockedDir: URL!
    private var hooks: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("g3g5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        hooks = root.appendingPathComponent(".vibecoder/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        blockedDir = root.appendingPathComponent("blocked", isDirectory: true)

        HookDispatcher.setHooksHomeDirectoryOverride(root)
        HookDispatcher.allowProjectFileHooks = false
        BlockedActionLog.directoryOverride = blockedDir
    }

    override func tearDownWithError() throws {
        BlockedActionLog.directoryOverride = nil
        HookDispatcher.allowProjectFileHooks = false
        HookDispatcher.setHooksHomeDirectoryOverride(nil)
        try? FileManager.default.removeItem(at: root)
        root = nil
    }

    private func ctx(
        mode: ExecutionMode? = .yolo,
        auth: AuthorizationConfig = .empty,
        conversationID: UUID = UUID()
    ) -> ToolContext {
        ToolContext(
            projectRoot: root,
            safeMode: nil,
            patchReviewer: nil,
            conversationID: conversationID,
            executionMode: mode,
            authorization: auth,
            planModeExited: false
        )
    }

    // MARK: - G3-T1: rule grammar conformance (S4 corpus)

    func testS4ConformanceCorpus() throws {
        // (matcher entry, kind, tool, arguments-json, expected)
        let cases: [(String, AuthorizationRule.Kind, String, String, Bool)] = [
            // Bash wildcard + prefix forms.
            ("Bash(git *)", .allow, "run_shell",
             "{\"command\":\"git push origin main\"}", true),
            ("Bash(git status)", .allow, "run_shell",
             "{\"command\":\"git status -sb\"}", true),
            ("Bash(git status)", .allow, "run_shell",
             "{\"command\":\"git log\"}", false),
            ("Bash(npm run build)", .allow, "run_shell",
             "{\"command\":\"npm run build\"}", true),
            // Colon-prefix variant.
            ("Bash(rm:*)", .deny, "run_shell",
             "{\"command\":\"rm -rf /tmp/x\"}", true),
            // Chain case: rule-level matching is per-subject by design; the
            // every-segment gate for ALLOW rules lives in
            // ToolAuthorization.allowRulesCover (covered by
            // ToolAuthorizationTests.testFingerprintCoversFullChainNotJustFirstSegment).
            ("Bash(git status)", .allow, "run_shell",
             "{\"command\":\"git status && rm -rf /\"}", true),
            // File-tool path globs (the G3-T1 delta). "path" is the key the
            // real EditFileTool reads.
            ("Edit(/**)", .deny, "edit_file",
             "{\"path\":\"/tmp/deep/main.swift\"}", true),
            ("Edit(src/**)", .deny, "edit_file",
             "{\"path\":\"src/deep/file.swift\"}", true),
            ("Edit(src/**)", .deny, "edit_file",
             "{\"path\":\"App/Views/x.swift\"}", false),
            ("Edit(ONBOARDING.md)", .deny, "edit_file",
             "{\"path\":\"ONBOARDING.md\"}", true),
            ("Edit(ONBOARDING.md)", .deny, "edit_file",
             "{\"path\":\"ONBOARDING.md.bak\"}", false),
            // Host glob for network tools.
            ("WebFetch(*.example.com)", .deny, "fetch_url",
             "{\"url\":\"https://api.example.com/x\"}", true),
            ("WebFetch(*.example.com)", .deny, "fetch_url",
             "{\"url\":\"https://other.org/x\"}", false),
            // Bare tool names via Claude-name mapping.
            ("Read", .allow, "read_file", "{\"path\":\"/tmp/x\"}", true),
            ("Read", .allow, "edit_file", "{\"file_path\":\"/tmp/x\"}", false),
        ]
        for (entry, kind, tool, argsJSON, expected) in cases {
            let rules = PermissionRules.rulesFromClaudeStyleEntry(entry, kind: kind)
            XCTAssertFalse(rules.isEmpty, "parse produced no rules for \(entry)")
            let arguments = try ToolArguments(json: argsJSON)
            let matched = rules.contains { $0.matches(tool: tool, arguments: arguments) }
            XCTAssertEqual(matched, expected,
                           "rule \(entry) vs \(tool) \(argsJSON): expected \(expected)")
        }
    }

    func testPathGlobDenyRuleEndToEnd() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let auth = AuthorizationConfig(rules: [
            AuthorizationRule(kind: .deny, toolName: "edit_file", ruleContent: "/**"),
        ], useInlineRememberedOnly: true)
        let context = ctx(auth: auth)
        do {
            _ = try await ToolRegistry.shared.execute(
                name: "edit_file",
                arguments: ToolArguments(dictionary: [
                    "path": root.appendingPathComponent("whatever.swift").path,
                    "old_string": "a", "new_string": "b",
                ]),
                context: context)
            XCTFail("Edit(/**)-style deny rule must block in yolo")
        } catch let e as ToolError {
            guard case .permissionDenied = e else { return XCTFail("\(e)") }
        }
        // Recently-blocked recorded the denial.
        let entries = BlockedActionLog.recentEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0]["tool"] as? String, "edit_file")
        XCTAssertEqual(entries[0]["outcome"] as? String, "denied")
    }

    func testPrecedenceDenyBeatsAllow() {
        // Both rules match "git status -sb"; deny must win (single-scan
        // precedence, documented in parity-wip/perms.md).
        let config = AuthorizationConfig(rules: [
            AuthorizationRule(kind: .allow, toolName: "run_shell", ruleContent: "git *"),
            AuthorizationRule(kind: .deny, toolName: "run_shell", ruleContent: "git status"),
        ], useInlineRememberedOnly: true)
        let outcome = ToolAuthorization.evaluate(
            toolName: "run_shell",
            permission: .executes,
            arguments: ToolArguments(dictionary: ["command": "git status -sb"]),
            context: ctx(),
            config: config,
            remembered: [:])
        guard case .deny = outcome else {
            return XCTFail("deny must beat allow, got \(outcome)")
        }
    }

    func testMalformedRuleFailsOpenPerRule() throws {
        // Junk input must not crash; valid siblings still parse (documented
        // parse posture in perms.md: per-rule fail-open, never a panic).
        _ = PermissionRules.rulesFromClaudeStyleEntry(":::)))", kind: .deny)
        let valid = PermissionRules.rulesFromClaudeStyleEntry("Bash(git *)", kind: .deny)
        XCTAssertEqual(valid.count, 1)
    }

    // MARK: - G5: FileChangeTracker

    func testTrackerDetectsExternalChange() async throws {
        let file = root.appendingPathComponent("watched.txt")
        try "line one\nline two\n".write(to: file, atomically: true, encoding: .utf8)
        let convo = UUID()
        await FileChangeTracker.shared.noteObserved(path: file.path, conversationID: convo)

        // No change yet.
        var change = await FileChangeTracker.shared.detectExternalChange(
            path: file.path, conversationID: convo)
        XCTAssertNil(change)

        // External mutation (size change guarantees detection).
        try "line one\nline two\nline three\n".write(to: file, atomically: true, encoding: .utf8)
        change = await FileChangeTracker.shared.detectExternalChange(
            path: file.path, conversationID: convo)
        XCTAssertNotNil(change, "external change must be detected")
        XCTAssertEqual(change?.path, SafeModeConfig.normalizePath(file.path))
        XCTAssertTrue(change?.preview.contains("3\tline three") == true,
                      "preview must be line-numbered: \(change?.preview ?? "")")

        // Re-observed after detection: silent again.
        change = await FileChangeTracker.shared.detectExternalChange(
            path: file.path, conversationID: convo)
        XCTAssertNil(change)
    }

    func testTrackerFirstObservationIsSilent() async throws {
        let file = root.appendingPathComponent("fresh.txt")
        try "v1\n".write(to: file, atomically: true, encoding: .utf8)
        let convo = UUID()
        var change = await FileChangeTracker.shared.detectExternalChange(
            path: file.path, conversationID: convo)
        XCTAssertNil(change, "first detection must only establish the baseline")
        try "v2\n".write(to: file, atomically: true, encoding: .utf8)
        change = await FileChangeTracker.shared.detectExternalChange(
            path: file.path, conversationID: convo)
        XCTAssertNotNil(change)
    }

    func testTrackerCapEviction() async throws {
        let convo = UUID()
        var paths: [String] = []
        for i in 0..<(FileChangeTracker.cap + 5) {
            let file = root.appendingPathComponent("cap-\(i).txt")
            try "v\(i)\n".write(to: file, atomically: true, encoding: .utf8)
            paths.append(file.path)
            await FileChangeTracker.shared.noteObserved(path: file.path, conversationID: convo)
        }
        // Mutate the OLDEST (evicted) and the NEWEST file.
        try "mutated-old\n".write(to: URL(fileURLWithPath: paths[0]),
                                  atomically: true, encoding: .utf8)
        try "mutated-new\n".write(to: URL(fileURLWithPath: paths[paths.count - 1]),
                                  atomically: true, encoding: .utf8)
        let old = await FileChangeTracker.shared.detectExternalChange(
            path: paths[0], conversationID: convo)
        let new = await FileChangeTracker.shared.detectExternalChange(
            path: paths[paths.count - 1], conversationID: convo)
        XCTAssertNil(old, "evicted path must have no baseline (cap eviction)")
        XCTAssertNotNil(new, "recent path must still detect")
    }

    func testChangedOnDiskReminderText() {
        let text = SystemReminder.changedOnDisk(path: "/tmp/x.swift",
                                                preview: "1\tlet a = 1")
        XCTAssertTrue(text.hasPrefix("# System reminder — file changed on disk"),
                      "must carry the wire-only reminder prefix")
        XCTAssertTrue(SystemReminder.isWireOnly(text),
                      "reminder must render as wire-only, never a chat bubble")
        // CC-verbatim guidance (S15/T6c).
        XCTAssertTrue(text.contains("take it as the current state rather than reverting it"))
        XCTAssertTrue(text.contains("say so rather than undoing it yourself"))
        XCTAssertTrue(text.contains("/tmp/x.swift"))
        XCTAssertTrue(text.contains("1\tlet a = 1"))
    }

    // MARK: - G5 loop level (T6c reproduction)

    func testLoopFiresChangedOnDiskReminderBetweenReads() async throws {
        await ToolRegistry.shared.registerBuiltins()
        let file = root.appendingPathComponent("stale.txt")
        try "original\n".write(to: file, atomically: true, encoding: .utf8)

        let backend = G5ReadTwiceBackend(readPath: file.path)
        backend.onCall = { call in
            if call == 2 {
                // External mutation between the two reads (T6c scenario).
                try? "original\nchanged externally\n".write(
                    to: file, atomically: true, encoding: .utf8)
            }
        }
        let loop = AgentLoop(
            backend: backend,
            model: ModelDescriptor(id: "g5", displayName: "G5", backend: .lmStudio),
            config: .init(maxIterations: 4, verifyEdits: false, dreamEnabled: false)
        )
        var convo = Conversation(projectRoot: root)
        convo.messages.append(ChatMessage(role: .user, content: "read it twice"))

        _ = try await loop.run(userMessage: "go", conversation: convo) { _ in }

        // read → read → finish, possibly plus a continuation iteration
        // (StopDetector may nudge once more — scan all post-read requests).
        XCTAssertGreaterThanOrEqual(backend.requests.count, 3,
                                    "expected read → read → finish")
        let laterRequests = Array(backend.requests.dropFirst(2))
        let laterSystem = laterRequests.flatMap { req in
            req.messages.filter { $0.role == .system }.map { $0.content }
        }.joined(separator: "\n")
        XCTAssertTrue(laterSystem.contains("changed on disk"),
                      "changed-on-disk reminder missing from post-read system prompts")
        XCTAssertTrue(laterSystem.contains("changed externally"),
                      "line-numbered preview of the new content missing")
    }
}