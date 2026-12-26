//
//  HookDispatcherG1Tests.swift
//  G1 — hook surface +5 events (PostToolBatch, SessionEnd, StopFailure,
//  SubagentStart, SubagentStop) + shared CC-syntax matcher.
//  Campaign HANDOFF/claude-parity-2026-12-11, spec specs/G1-hooks.md.
//

import XCTest
@testable import AgentCore

final class HookDispatcherG1Tests: XCTestCase {

    private var root: URL!
    private var hooks: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hooks-g1-\(UUID().uuidString)", isDirectory: true)
        hooks = root.appendingPathComponent(".vibecoder/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        HookDispatcher.setHooksHomeDirectoryOverride(root)
        HookDispatcher.allowProjectFileHooks = false
    }

    override func tearDownWithError() throws {
        HookDispatcher.allowProjectFileHooks = false
        HookDispatcher.setHooksHomeDirectoryOverride(nil)
        try? FileManager.default.removeItem(at: root)
        root = nil
        hooks = nil
    }

    // MARK: - Helpers

    private func writeScript(_ name: String, body: String) throws -> URL {
        let script = hooks.appendingPathComponent(name)
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: script.path)
        return script
    }

    /// Script that captures stdin JSON to `capture` and prints `{}`.
    private func writeCaptureScript(_ name: String, capture: URL) throws {
        try writeScript(name, body: """
        #!/bin/sh
        cat > \(capture.path)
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

    // MARK: - HookMatcherRule unit

    func testMatcherRuleParsing() {
        // Wildcards.
        for wildcard: String? in [nil, "", "*"] {
            let rules = HookMatcherRule.parse(wildcard)
            XCTAssertEqual(rules.count, 1)
            XCTAssertNil(rules[0].toolName)
            XCTAssertNil(rules[0].pattern)
        }
        // Bare tool.
        let bare = HookMatcherRule.parse("run_shell")
        XCTAssertEqual(bare, [HookMatcherRule(toolName: "run_shell", pattern: nil)])
        // CC rule syntax.
        let cc = HookMatcherRule.parse("Bash(git *)")
        XCTAssertEqual(cc, [HookMatcherRule(toolName: "Bash", pattern: "git *")])
        let colon = HookMatcherRule.parse("run_shell(git status:*)")
        XCTAssertEqual(colon, [HookMatcherRule(toolName: "run_shell", pattern: "git status:*")])
        // Lists (legacy + rule syntax mixed; parens protected).
        let list = HookMatcherRule.parse("read_file,edit_file")
        XCTAssertEqual(list.map(\.toolName), ["read_file", "edit_file"])
        let pipeList = HookMatcherRule.parse("Bash(git status),Read")
        XCTAssertEqual(pipeList.count, 2)
        XCTAssertEqual(pipeList[0], HookMatcherRule(toolName: "Bash", pattern: "git status"))
        XCTAssertEqual(pipeList[1], HookMatcherRule(toolName: "Read", pattern: nil))

        // Rule-syntax detection.
        XCTAssertTrue(HookMatcherRule.isRuleSyntax("Bash(git *)"))
        XCTAssertFalse(HookMatcherRule.isRuleSyntax("run_shell"))
        XCTAssertFalse(HookMatcherRule.isRuleSyntax("a|b"))
        XCTAssertFalse(HookMatcherRule.isRuleSyntax("Bash(git *"))  // unbalanced
    }

    func testMatcherRuleMatching() {
        // Tool alias: CC-style "Bash(...)" matcher filters VC's run_shell.
        let bashGit = HookMatcherRule.parse("Bash(git *)")[0]
        XCTAssertTrue(bashGit.matches(toolName: "run_shell",
                                      payload: "{\"command\":\"git status -sb\"}"))
        XCTAssertFalse(bashGit.matches(toolName: "run_shell",
                                       payload: "{\"command\":\"npm test\"}"))
        XCTAssertFalse(bashGit.matches(toolName: "read_file", payload: nil))
        // Fail-closed: pattern rule with no payload.
        XCTAssertFalse(bashGit.matches(toolName: "run_shell", payload: nil))
        // Bare tool rule.
        let readRule = HookMatcherRule.parse("read_file")[0]
        XCTAssertTrue(readRule.matches(toolName: "read_file", payload: nil))
        XCTAssertFalse(readRule.matches(toolName: "edit_file", payload: nil))
        // File-path pattern subject extraction.
        let editRule = HookMatcherRule.parse("edit_file(src/**)")[0]
        XCTAssertTrue(editRule.matches(toolName: "edit_file",
                                       payload: "{\"file_path\":\"src/main.swift\"}"))
        XCTAssertFalse(editRule.matches(toolName: "edit_file",
                                        payload: "{\"file_path\":\"App/Views/x.swift\"}"))
        // Whole-string evaluation with any-rule semantics.
        XCTAssertTrue(HookMatcherRule.matches("Bash(git *),Read",
                                              toolName: "read_file", payload: nil))
        XCTAssertFalse(HookMatcherRule.matches("Bash(git *)",
                                               toolName: "run_shell",
                                               payload: "{\"command\":\"ls\"}"))
    }

    func testLegacyMatcherMatchesUnchanged() {
        // Empty / * → all.
        XCTAssertTrue(HookDispatcher.matcherMatches(nil, toolName: "run_shell"))
        XCTAssertTrue(HookDispatcher.matcherMatches("*", toolName: "anything"))
        // Exact + list.
        XCTAssertTrue(HookDispatcher.matcherMatches("run_shell", toolName: "run_shell"))
        XCTAssertFalse(HookDispatcher.matcherMatches("run_shell", toolName: "edit_file"))
        XCTAssertTrue(HookDispatcher.matcherMatches("read_file|edit_file", toolName: "edit_file"))
        // Regex fallthrough (no parens → legacy path).
        XCTAssertTrue(HookDispatcher.matcherMatches(".*shell", toolName: "run_shell"))
        // Payload-aware overload with legacy-style matchers == legacy behavior.
        XCTAssertTrue(HookDispatcher.matcherMatches("run_shell", toolName: "run_shell",
                                                    payload: "anything"))
        XCTAssertFalse(HookDispatcher.matcherMatches("run_shell", toolName: "edit_file",
                                                     payload: "anything"))
    }

    // MARK: - Config parse / encode / store round-trips

    func testParseNewEventKeysNestedAndFlat() throws {
        let nested: [String: Any] = [
            "hooks": [
                "PostToolBatch": [[ "hooks": [["type": "command", "command": "b.sh"]]]],
                "SessionEnd": [[ "hooks": [["type": "command", "command": "e.sh"]]]],
                "StopFailure": [[ "hooks": [["type": "command", "command": "f.sh"]]]],
                "SubagentStart": [[ "matcher": "Explore",
                                    "hooks": [["type": "command", "command": "s.sh"]]]],
                "SubagentStop": [[ "hooks": [["type": "command", "command": "t.sh"]]]],
            ]
        ]
        let cfg = HookDispatcher.parseConfigJSON(nested)
        XCTAssertEqual(cfg.postToolBatch.count, 1)
        XCTAssertEqual(cfg.sessionEnd.count, 1)
        XCTAssertEqual(cfg.stopFailure.count, 1)
        XCTAssertEqual(cfg.subagentStart.count, 1)
        XCTAssertEqual(cfg.subagentStart[0].matcher, "Explore")
        XCTAssertEqual(cfg.subagentStop.count, 1)

        // Flat aliases.
        let flat: [String: Any] = [
            "post_tool_batch": [["type": "command", "command": "b.sh"]],
            "session_end": [["type": "command", "command": "e.sh"]],
            "stopFailure": [["type": "command", "command": "f.sh"]],
            "subagent_start": [["type": "command", "command": "s.sh"]],
            "subagent_stop": [["type": "command", "command": "t.sh"]],
        ]
        let cfg2 = HookDispatcher.parseConfigJSON(flat)
        XCTAssertEqual(cfg2.postToolBatch.count, 1)
        XCTAssertEqual(cfg2.sessionEnd.count, 1)
        XCTAssertEqual(cfg2.stopFailure.count, 1)
        XCTAssertEqual(cfg2.subagentStart.count, 1)
        XCTAssertEqual(cfg2.subagentStop.count, 1)

        // Unknown event keys still fail-open (empty, no crash).
        let cfg3 = HookDispatcher.parseConfigJSON(["hooks": ["NonexistentEvent": "junk"]])
        XCTAssertEqual(cfg3, .empty)
    }

    func testEncodeRoundTrip() throws {
        let group = HookMatcherGroup(
            matcher: "run_shell",
            handlers: [HookHandlerSpec(type: "command", command: "b.sh",
                                       timeoutSeconds: 5, name: "command-0")])
        let cfg = HookConfigFile(postToolBatch: [group],
                                 sessionEnd: [group],
                                 stopFailure: [group],
                                 subagentStart: [group],
                                 subagentStop: [group])
        let obj = HookDispatcher.encodeConfigObject(cfg)
        let hooksDict = obj["hooks"] as? [String: Any]
        XCTAssertNotNil(hooksDict?["PostToolBatch"])
        XCTAssertNotNil(hooksDict?["SessionEnd"])
        XCTAssertNotNil(hooksDict?["StopFailure"])
        XCTAssertNotNil(hooksDict?["SubagentStart"])
        XCTAssertNotNil(hooksDict?["SubagentStop"])
        let decoded = HookDispatcher.parseConfigJSON(obj)
        XCTAssertEqual(decoded.postToolBatch.count, 1)
        XCTAssertEqual(decoded.subagentStop.count, 1)
    }

    func testStoreEventNameMaps() {
        XCTAssertEqual(HookConfigStore.canonicalEventName("post_tool_batch"), "PostToolBatch")
        XCTAssertEqual(HookConfigStore.canonicalEventName("sessionEnd"), "SessionEnd")
        XCTAssertEqual(HookConfigStore.canonicalEventName("stop_failure"), "StopFailure")
        XCTAssertEqual(HookConfigStore.canonicalEventName("subagent_start"), "SubagentStart")
        XCTAssertEqual(HookConfigStore.canonicalEventName("SubagentStop"), "SubagentStop")
        // Unknown names pass through.
        XCTAssertEqual(HookConfigStore.canonicalEventName("Whatever"), "Whatever")

        // Entries round-trip through the store with new events.
        var cfg = HookConfigFile.empty
        cfg.sessionEnd = [HookMatcherGroup(matcher: nil,
                                           handlers: [HookHandlerSpec(type: "command",
                                                                      command: "e.sh",
                                                                      timeoutSeconds: 5,
                                                                      name: "command-0")])]
        let entries = HookConfigStore.entries(from: cfg)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].event, "SessionEnd")
        let rebuilt = HookConfigStore.config(from: entries)
        XCTAssertEqual(rebuilt.sessionEnd.count, 1)
    }

    // MARK: - Fire methods + payload capture (S16 schema)

    func testPostToolBatchFiresWithPayload() throws {
        let capture = root.appendingPathComponent("batch-stdin.json")
        try writeCaptureScript("batch.sh", capture: capture)
        try writeHooksJSON(["hooks": ["PostToolBatch": [
            ["hooks": [["type": "command", "command": "batch.sh"]]]]]])

        let decision = HookDispatcher.postToolBatch(
            toolNames: ["read_file", "edit_file"],
            toolUseIDs: ["toolu_1", "toolu_2"],
            batchSummary: "iteration 1: read_file, edit_file",
            projectRoot: root,
            sessionId: "conv-123")
        XCTAssertTrue(decision.allow)

        let env = captureJSON(capture)
        XCTAssertNotNil(env, "hook script did not receive stdin")
        XCTAssertEqual(env?["hook_event_name"] as? String, "PostToolBatch")
        XCTAssertEqual(env?["tool_name"] as? String, "read_file")
        XCTAssertEqual(env?["tool_names"] as? [String], ["read_file", "edit_file"])
        XCTAssertEqual(env?["tool_use_ids"] as? [String], ["toolu_1", "toolu_2"])
        XCTAssertEqual(env?["reason"] as? String, "batch_resolved")
        XCTAssertEqual(env?["session_id"] as? String, "conv-123")
        XCTAssertNotNil(env?["cwd"] as? String)
    }

    func testPostToolBatchMatcherFiltersByAnyTool() throws {
        let capture = root.appendingPathComponent("batch2-stdin.json")
        try writeCaptureScript("batch2.sh", capture: capture)
        try writeHooksJSON(["hooks": ["PostToolBatch": [
            ["matcher": "edit_file", "hooks": [["type": "command", "command": "batch2.sh"]]]]]])

        // Batch contains edit_file → fires.
        HookDispatcher.postToolBatch(toolNames: ["read_file", "edit_file"],
                                     batchSummary: "s", projectRoot: root)
        XCTAssertNotNil(captureJSON(capture), "matcher edit_file should fire on mixed batch")

        // Batch without edit_file → does not fire.
        try? FileManager.default.removeItem(at: capture)
        HookDispatcher.postToolBatch(toolNames: ["read_file"],
                                     batchSummary: "s", projectRoot: root)
        XCTAssertNil(captureJSON(capture), "matcher edit_file must not fire without edit_file")
    }

    func testSessionEndAndStopFailurePayloads() throws {
        let endCapture = root.appendingPathComponent("end-stdin.json")
        let failCapture = root.appendingPathComponent("fail-stdin.json")
        try writeCaptureScript("end.sh", capture: endCapture)
        try writeCaptureScript("fail.sh", capture: failCapture)
        try writeHooksJSON(["hooks": [
            "SessionEnd": [["hooks": [["type": "command", "command": "end.sh"]]]],
            "StopFailure": [["hooks": [["type": "command", "command": "fail.sh"]]]],
        ]])

        XCTAssertTrue(HookDispatcher.sessionEnd(reason: "logout",
                                                projectRoot: root,
                                                sessionId: "conv-9").allow)
        let endEnv = captureJSON(endCapture)
        XCTAssertEqual(endEnv?["hook_event_name"] as? String, "SessionEnd")
        XCTAssertEqual(endEnv?["reason"] as? String, "logout")
        XCTAssertEqual(endEnv?["session_id"] as? String, "conv-9")

        XCTAssertTrue(HookDispatcher.stopFailure(errorSummary: "HTTP 529 overloaded",
                                                 projectRoot: root).allow)
        let failEnv = captureJSON(failCapture)
        XCTAssertEqual(failEnv?["hook_event_name"] as? String, "StopFailure")
        XCTAssertEqual(failEnv?["error"] as? String, "HTTP 529 overloaded")
    }

    func testSubagentStartDenyAndStopPayload() throws {
        // SubagentStart: exit 2 → deny (TaskTool must not spawn).
        try writeScript("deny-start.sh", body: "#!/bin/sh\nexit 2\n")
        // SubagentStop: capture payload.
        let stopCapture = root.appendingPathComponent("stop-stdin.json")
        try writeCaptureScript("stop.sh", capture: stopCapture)
        try writeHooksJSON(["hooks": [
            "SubagentStart": [["hooks": [["type": "command", "command": "deny-start.sh"]]]],
            "SubagentStop": [["hooks": [["type": "command", "command": "stop.sh"]]]],
        ]])

        let start = HookDispatcher.subagentStart(agentId: "agent_abc",
                                                 agentType: "Explore",
                                                 projectRoot: root)
        XCTAssertFalse(start.allow, "SubagentStart exit-2 must deny the spawn")

        XCTAssertTrue(HookDispatcher.subagentStop(agentId: "agent_abc",
                                                  agentType: "Explore",
                                                  agentTranscriptPath: "/tmp/sub.jsonl",
                                                  projectRoot: root).allow)
        let env = captureJSON(stopCapture)
        XCTAssertEqual(env?["hook_event_name"] as? String, "SubagentStop")
        XCTAssertEqual(env?["agent_id"] as? String, "agent_abc")
        XCTAssertEqual(env?["agent_type"] as? String, "Explore")
        XCTAssertEqual(env?["agent_transcript_path"] as? String, "/tmp/sub.jsonl")
    }

    func testSubagentStartMatcherByAgentType() throws {
        let capture = root.appendingPathComponent("sub-stdin.json")
        try writeCaptureScript("sub.sh", capture: capture)
        try writeHooksJSON(["hooks": ["SubagentStart": [
            ["matcher": "Explore", "hooks": [["type": "command", "command": "sub.sh"]]]]]])

        HookDispatcher.subagentStart(agentId: "agent_x", agentType: "general-purpose",
                                     projectRoot: root)
        XCTAssertNil(captureJSON(capture), "matcher Explore must not fire for other agent types")
        HookDispatcher.subagentStart(agentId: "agent_x", agentType: "Explore",
                                     projectRoot: root)
        XCTAssertNotNil(captureJSON(capture), "matcher Explore fires for Explore")
    }

    // MARK: - CC rule-syntax matcher end-to-end (PreToolUse)

    func testCCRuleSyntaxMatcherFiltersPreToolUse() throws {
        try writeScript("deny-all.sh", body: """
        #!/bin/sh
        echo '{"decision":"deny","reason":"policy: git denied"}'
        """)
        try writeHooksJSON(["hooks": ["PreToolUse": [
            ["matcher": "run_shell(git status)",
             "hooks": [["type": "command", "command": "deny-all.sh"]]]]]])

        // Matching command → group fires → deny.
        let denied = HookDispatcher.preToolDetailed(
            toolName: "run_shell",
            argumentsSummary: "{\"command\":\"git status -sb\"}",
            projectRoot: root)
        XCTAssertFalse(denied.allow)
        XCTAssertEqual(denied.permissionDecision, "deny")

        // Non-matching command → group skipped → allow.
        let allowed = HookDispatcher.preToolDetailed(
            toolName: "run_shell",
            argumentsSummary: "{\"command\":\"npm test\"}",
            projectRoot: root)
        XCTAssertTrue(allowed.allow)

        // CC-style alias: "Bash(git status)" matcher maps to run_shell.
        try writeHooksJSON(["hooks": ["PreToolUse": [
            ["matcher": "Bash(git status)",
             "hooks": [["type": "command", "command": "deny-all.sh"]]]]]])
        let deniedAlias = HookDispatcher.preToolDetailed(
            toolName: "run_shell",
            argumentsSummary: "{\"command\":\"git status\"}",
            projectRoot: root)
        XCTAssertFalse(deniedAlias.allow)
    }

    func testRuleSyntaxMatcherWildcardPattern() throws {
        try writeScript("deny-all.sh", body: "#!/bin/sh\nexit 2\n")
        try writeHooksJSON(["hooks": ["PreToolUse": [
            ["matcher": "Bash(git *)",
             "hooks": [["type": "command", "command": "deny-all.sh"]]]]]])

        let denied = HookDispatcher.preToolDetailed(
            toolName: "run_shell",
            argumentsSummary: "{\"command\":\"git push origin main\"}",
            projectRoot: root)
        XCTAssertFalse(denied.allow, "Bash(git *) must match any git subcommand")

        let allowed = HookDispatcher.preToolDetailed(
            toolName: "run_shell",
            argumentsSummary: "{\"command\":\"gitstatus-check\"}",
            projectRoot: root)
        XCTAssertTrue(allowed.allow,
                      "Bash(git *) must not match commands without the git-prefix boundary")
    }

    // MARK: - Fail-open regression (unchanged posture)

    func testMissingScriptFailsOpen() throws {
        try writeHooksJSON(["hooks": ["SessionEnd": [
            ["hooks": [["type": "command", "command": "does-not-exist.sh"]]]]]])
        XCTAssertTrue(HookDispatcher.sessionEnd(reason: "test", projectRoot: root).allow,
                      "spawn failure must fail open (unchanged discipline)")
    }
}