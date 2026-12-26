//
//  WireTranscriptTests.swift
//  G2 — CC-shaped wire transcript (HANDOFF/claude-parity-2026-12-11, Phase 1).
//
//  Coverage: envelope/chain discipline, per-block assistant split, batched
//  tool results, blob/shape dedup, api-request scalars, unbound fallback,
//  compact_boundary stub, fixture conformance vs the captured CC 2.1.341
//  baseline, and a write-amplification perf guard.
//

import XCTest
@testable import AgentCore

final class WireTranscriptTests: XCTestCase {

    private var tempDir: URL!
    private var conversationId: UUID!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wire-transcript-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        conversationId = UUID()
        WireTranscript.isEnabled = true
        WireTranscript.directoryOverride = tempDir
    }

    override func tearDown() {
        WireTranscript.endTurn()
        WireTranscript.isEnabled = false
        WireTranscript.directoryOverride = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        conversationId = nil
    }

    // MARK: - Helpers

    private func transcriptURL() -> URL {
        WireTranscript.fileURL(conversationId: conversationId!)
    }

    private func readLines(_ url: URL) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    private func readTranscript() -> [[String: Any]] {
        readLines(transcriptURL())
    }

    private func assistantLines(_ lines: [[String: Any]]) -> [[String: Any]] {
        lines.filter { $0["type"] as? String == "assistant" }
    }

    private func sampleBody() -> ChatCompletionRequestBody {
        let system = ChatCompletionRequestBody.WireMessage(role: "system",
                                                           content: .text("you are helpful"))
        let user = ChatCompletionRequestBody.WireMessage(role: "user",
                                                         content: .text("hi"))
        return ChatCompletionRequestBody(model: "test-model",
                                         messages: [system, user],
                                         sampling: SamplingParams())
    }

    // MARK: - Gate

    func testDisabledWritesNothing() {
        WireTranscript.isEnabled = false
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: "build", modelId: "m", turnStart: Date())
        WireTranscript.ingest(.userMessage(ChatMessage(role: .user, content: "hello")))
        WireTranscript.recordSettledRequest(streamID: UUID(), body: sampleBody(),
                                            finishReason: "stop",
                                            promptTokens: 1, completionTokens: 1, error: nil)
        WireTranscript.endTurn()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "disabled recorder must write nothing, got \(files)")
    }

    // MARK: - Turn lifecycle shape

    func testTurnLifecycleShape() throws {
        let turnStart = Date().addingTimeInterval(-10)
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: "build", modelId: "test-model",
                                 turnStart: turnStart)

        let userMsg = ChatMessage(role: .user, content: "fix the bug")
        WireTranscript.ingest(.userMessage(userMsg))

        let call1 = ToolCallInvocation(id: "toolu_a1", name: "read_file",
                                       arguments: "{\"path\":\"/tmp/a\"}")
        let call2 = ToolCallInvocation(id: "toolu_a2", name: "edit_file",
                                       arguments: "not-json")
        let asstID = UUID()
        WireTranscript.ingest(.assistantMessage(ChatMessage(
            id: asstID, role: .assistant, content: "Let me look.",
            reasoningContent: "thinking about it", toolCalls: [call1, call2])))

        WireTranscript.ingest(.toolStarted(id: "toolu_a1", name: "read_file", label: "Reading"))
        WireTranscript.ingest(.toolStarted(id: "toolu_a2", name: "edit_file", label: "Editing"))
        WireTranscript.ingest(.toolResult(invocation: call1,
                                          result: ToolResult(content: "file contents")))
        WireTranscript.ingest(.toolResult(invocation: call2,
                                          result: ToolResult(content: "boom", isError: true)))
        WireTranscript.ingest(.finished(reason: "end_turn"))
        WireTranscript.endTurn()

        let lines = readTranscript()
        XCTAssertEqual(lines.count, 9, "expected 9 entries, got \(lines.count): \(lines.map { $0["type"] })")

        // 0: permission-mode (re-logged at turn boundary, CC segment semantics)
        XCTAssertEqual(lines[0]["type"] as? String, "permission-mode")
        XCTAssertEqual(lines[0]["permissionMode"] as? String, "build")
        XCTAssertEqual(lines[0]["sessionId"] as? String, conversationId?.uuidString)

        // 1: user entry
        XCTAssertEqual(lines[1]["type"] as? String, "user")
        XCTAssertEqual(lines[1]["promptId"] as? String, userMsg.id.uuidString)

        // 2–5: assistant — ONE LINE PER CONTENT BLOCK sharing message.id
        let aLines = Array(lines[2...5])
        for line in aLines {
            XCTAssertEqual(line["type"] as? String, "assistant")
            let message = line["message"] as? [String: Any]
            XCTAssertEqual(message?["id"] as? String, asstID.uuidString)
            XCTAssertEqual(message?["role"] as? String, "assistant")
            XCTAssertEqual(message?["model"] as? String, "test-model")
            let content = message?["content"] as? [[String: Any]]
            XCTAssertEqual(content?.count, 1, "each line carries exactly one block")
        }
        let blockTypes = aLines.compactMap {
            ($0["message"] as? [String: Any])?["content"] as? [[String: Any]]
        }.flatMap { $0 }.compactMap { $0["type"] as? String }
        XCTAssertEqual(blockTypes, ["thinking", "text", "tool_use", "tool_use"])

        // tool_use inputs: valid JSON parsed to object; invalid kept as raw string
        let toolBlocks = aLines[2...3].flatMap {
            (($0["message"] as? [String: Any])?["content"] as? [[String: Any]])!
        }
        XCTAssertEqual(toolBlocks[0]["id"] as? String, "toolu_a1")
        XCTAssertEqual(toolBlocks[0]["name"] as? String, "read_file")
        XCTAssertEqual((toolBlocks[0]["input"] as? [String: Any])?["path"] as? String, "/tmp/a")
        XCTAssertEqual(toolBlocks[1]["id"] as? String, "toolu_a2")
        XCTAssertEqual(toolBlocks[1]["input"] as? String, "not-json")

        // 6: batched tool results — ONE user entry, N tool_result blocks
        XCTAssertEqual(lines[6]["type"] as? String, "user")
        let resultMsg = lines[6]["message"] as? [String: Any]
        let resultBlocks = resultMsg?["content"] as? [[String: Any]]
        XCTAssertEqual(resultBlocks?.count, 2)
        XCTAssertEqual(resultBlocks?[0]["tool_use_id"] as? String, "toolu_a1")
        XCTAssertEqual(resultBlocks?[0]["is_error"] as? Bool, false)
        XCTAssertEqual(resultBlocks?[0]["content"] as? String, "file contents")
        XCTAssertEqual(resultBlocks?[1]["tool_use_id"] as? String, "toolu_a2")
        XCTAssertEqual(resultBlocks?[1]["is_error"] as? Bool, true)

        // 7: tools-used (deduped, ordered)
        XCTAssertEqual(lines[7]["type"] as? String, "tools-used")
        XCTAssertEqual(lines[7]["tools"] as? [String], ["read_file", "edit_file"])

        // 8: turn_duration
        XCTAssertEqual(lines[8]["type"] as? String, "system")
        XCTAssertEqual(lines[8]["subtype"] as? String, "turn_duration")
        XCTAssertEqual(lines[8]["reason"] as? String, "end_turn")
        let duration = lines[8]["durationMs"] as? Int
        XCTAssertNotNil(duration)
        XCTAssertGreaterThanOrEqual(duration!, 9_000, "turnStart was 10s ago")

        // Envelope: every line stamped; uuid/parentUuid chain intact.
        var previousUUID: String? = nil
        for (index, line) in lines.enumerated() {
            XCTAssertNotNil(line["uuid"] as? String, "line \(index) missing uuid")
            XCTAssertNotNil(line["timestamp"] as? String, "line \(index) missing timestamp")
            XCTAssertEqual(line["version"] as? String, WireTranscript.version)
            if index == 0 {
                XCTAssertTrue(line["parentUuid"] is NSNull, "first line parentUuid must be null")
            } else {
                XCTAssertEqual(line["parentUuid"] as? String, previousUUID,
                               "line \(index) parentUuid chain broken")
            }
            previousUUID = line["uuid"] as? String
        }
    }

    // MARK: - Wire request path: blobs, shape, api-request

    func testBlobDedupAndShapeLoggedOnce() throws {
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: nil, turnStart: Date())
        let body = sampleBody()
        WireTranscript.recordSettledRequest(streamID: UUID(), body: body,
                                            finishReason: "stop",
                                            promptTokens: 10, completionTokens: 5, error: nil)
        WireTranscript.recordSettledRequest(streamID: UUID(), body: body,
                                            finishReason: "tool_calls",
                                            promptTokens: 12, completionTokens: 7, error: nil)
        WireTranscript.endTurn()

        let lines = readTranscript()
        let blobs = lines.filter { $0["type"] as? String == "api-request-blob" }
        let shapes = lines.filter { $0["type"] as? String == "api-request-shape" }
        let requests = lines.filter { $0["type"] as? String == "api-request" }

        XCTAssertEqual(blobs.count, 2, "identical messages across attempts must dedup (2 unique)")
        XCTAssertEqual(shapes.count, 1, "shape logged once per unique {system,tools}")
        XCTAssertEqual(requests.count, 2, "every settled attempt gets an api-request entry")

        // tail = newest-first hashes of the request's messages, matching blobs.
        let blobHashes = Set(blobs.compactMap { $0["hash"] as? String })
        for request in requests {
            let tail = request["tail"] as? [String]
            XCTAssertEqual(tail?.count, 2)
            for hash in tail ?? [] {
                XCTAssertTrue(blobHashes.contains(hash), "tail hash must reference a blob")
            }
        }
        XCTAssertEqual(requests[0]["tail"] as? [String], requests[1]["tail"] as? [String],
                       "same body → same tail")

        // Digest differs when finishReason differs; streamID + usage recorded.
        XCTAssertNotEqual(requests[0]["requestDigest"] as? String,
                          requests[1]["requestDigest"] as? String)
        XCTAssertNotNil(requests[0]["streamID"] as? String)
        let usage = requests[0]["usage"] as? [String: Any]
        XCTAssertEqual(usage?["promptTokens"] as? Int, 10)
        XCTAssertEqual(usage?["completionTokens"] as? Int, 5)

        // params are scalars only (CC S6: no messages/tools inline).
        let params = requests[0]["params"] as? [String: Any]
        XCTAssertEqual(params?["model"] as? String, "test-model")
        XCTAssertEqual(params?["message_count"] as? Int, 2)
        XCTAssertEqual(params?["tool_count"] as? Int, 0)
        XCTAssertNil(params?["messages"], "params must not inline messages")

        // Envelope covers wire entries too.
        for line in lines {
            XCTAssertNotNil(line["uuid"] as? String)
            XCTAssertEqual(line["sessionId"] as? String, conversationId?.uuidString)
        }
    }

    func testUnboundRequestFallsBack() throws {
        // No beginTurn: settled requests land in the unbound fallback file.
        WireTranscript.recordSettledRequest(streamID: UUID(), body: sampleBody(),
                                            finishReason: "stop",
                                            promptTokens: 1, completionTokens: 1, error: nil)
        let unbound = WireTranscript.unboundFileURL
        XCTAssertEqual(unbound.lastPathComponent, "wire-unbound.jsonl")
        let lines = readLines(unbound)
        // 2 blobs + 1 shape + 1 api-request — wire entries follow the request.
        XCTAssertEqual(lines.count, 4)
        let req = lines.first { $0["type"] as? String == "api-request" }
        XCTAssertNotNil(req)
        XCTAssertEqual(req?["querySource"] as? String, "unbound")
        for line in lines {
            XCTAssertEqual(line["sessionId"] as? String, "unbound")
        }
        XCTAssertNil(try? Data(contentsOf: transcriptURL()),
                     "no conversation file should exist when unbound")
    }

    // MARK: - Compaction boundary (G4 full metadata)

    func testRecordCompactionBoundary() {
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: nil, turnStart: Date())
        WireTranscript.recordCompactionBoundary(
            trigger: "auto",
            preTokens: 103_096, postTokens: 13_197,
            durationMs: 238_765, droppedMessages: 12,
            summaryPreview: "summarized 40 turns",
            preservedHeadUuid: "head-uuid",
            preservedAnchorUuid: "anchor-uuid",
            preservedTailUuid: "tail-uuid")
        // Second boundary: cumulative dropped tokens accumulate.
        WireTranscript.recordCompactionBoundary(
            trigger: "manual",
            preTokens: 20_000, postTokens: 5_000,
            durationMs: 100, droppedMessages: 3,
            summaryPreview: "second")
        WireTranscript.endTurn()

        let boundaries = readTranscript().filter {
            ($0["subtype"] as? String) == "compact_boundary"
        }
        XCTAssertEqual(boundaries.count, 2)

        let first = boundaries[0]
        XCTAssertEqual(first["content"] as? String, "Conversation compacted")
        let md = first["compactMetadata"] as? [String: Any]
        XCTAssertEqual(md?["trigger"] as? String, "auto")
        XCTAssertEqual(md?["preTokens"] as? Int, 103_096)
        XCTAssertEqual(md?["postTokens"] as? Int, 13_197)
        XCTAssertEqual(md?["cumulativeDroppedTokens"] as? Int, 103_096 - 13_197)
        XCTAssertEqual(md?["durationMs"] as? Int, 238_765)
        XCTAssertEqual(md?["droppedMessages"] as? Int, 12)
        XCTAssertEqual(md?["summaryPreview"] as? String, "summarized 40 turns")
        let segment = md?["preservedSegment"] as? [String: Any]
        XCTAssertEqual(segment?["headUuid"] as? String, "head-uuid")
        XCTAssertEqual(segment?["anchorUuid"] as? String, "anchor-uuid")
        XCTAssertEqual(segment?["tailUuid"] as? String, "tail-uuid")

        let md2 = boundaries[1]["compactMetadata"] as? [String: Any]
        XCTAssertEqual(md2?["trigger"] as? String, "manual")
        XCTAssertEqual(md2?["cumulativeDroppedTokens"] as? Int,
                       (103_096 - 13_197) + (20_000 - 5_000))
    }

    func testRecordCompactionBoundaryCrossTurnUnbound() {
        // No beginTurn: manual-compact style record with explicit
        // conversationId lands in that conversation's file.
        let conv = UUID()
        WireTranscript.recordCompactionBoundary(
            trigger: "manual",
            preTokens: 1_000, postTokens: 400,
            durationMs: 10, droppedMessages: 2,
            summaryPreview: "manual",
            conversationId: conv)
        let url = WireTranscript.fileURL(conversationId: conv)
        let lines = readLines(url)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0]["sessionId"] as? String, conv.uuidString)
        let md = lines[0]["compactMetadata"] as? [String: Any]
        XCTAssertEqual(md?["trigger"] as? String, "manual")
        // Binding must NOT have leaked.
        XCTAssertNil(WireTranscript.bindingSnapshot().conversationId)
    }

    // MARK: - Fixture conformance (captured CC 2.1.341 baseline)

    func testFixtureConformance() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let fixture = thisFile.deletingLastPathComponent()  // AgentCoreTests
            .deletingLastPathComponent()                    // Tests
            .appendingPathComponent("Fixtures/cc-baseline-2.1.341.jsonl")
        let ccLines = readLines(fixture)
        XCTAssertEqual(ccLines.count, 36, "baseline fixture drifted")

        let ccTypes = Set(ccLines.compactMap { $0["type"] as? String })
        // Phase-1 scope types must all be present in the captured baseline.
        for required in ["user", "assistant", "api-request-blob", "api-request-shape", "api-request"] {
            XCTAssertTrue(ccTypes.contains(required), "fixture missing \(required)")
        }

        // Structural contract, both directions: CC fixture lines carry the
        // keys our writer also emits for the same type.
        let ccAssistant = ccLines.first { $0["type"] as? String == "assistant" }
        let ccBlob = ccLines.first { $0["type"] as? String == "api-request-blob" }
        let ccShape = ccLines.first { $0["type"] as? String == "api-request-shape" }
        let ccRequest = ccLines.first { $0["type"] as? String == "api-request" }
        XCTAssertNotNil(ccAssistant); XCTAssertNotNil(ccBlob)
        XCTAssertNotNil(ccShape); XCTAssertNotNil(ccRequest)

        // CC envelope per fixture ground truth: conversation entries carry
        // uuid/parentUuid/timestamp; wire entries are leaner — shape and
        // request carry sessionId/timestamp (no uuid), blobs carry only
        // sessionId. (VC stamps the full envelope on everything — superset.)
        XCTAssertNotNil(ccAssistant!["uuid"] as? String)
        XCTAssertNotNil(ccAssistant!["parentUuid"])
        XCTAssertNotNil(ccAssistant!["timestamp"] as? String)
        XCTAssertNotNil(ccShape!["sessionId"] as? String)
        XCTAssertNotNil(ccShape!["timestamp"] as? String)
        XCTAssertNil(ccShape!["uuid"], "CC shape entries carry no uuid")
        XCTAssertNotNil(ccRequest!["sessionId"] as? String)
        XCTAssertNotNil(ccRequest!["timestamp"] as? String)
        XCTAssertNil(ccRequest!["uuid"], "CC api-request entries use `id`, not `uuid`")
        XCTAssertNotNil(ccBlob!["sessionId"] as? String)

        // Now generate our own entries and compare structural keys.
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: "build", modelId: "test-model",
                                 turnStart: Date())
        let call = ToolCallInvocation(id: "toolu_x", name: "read_file", arguments: "{}")
        WireTranscript.ingest(.userMessage(ChatMessage(role: .user, content: "hi")))
        WireTranscript.ingest(.assistantMessage(ChatMessage(
            role: .assistant, content: "ok", toolCalls: [call])))
        WireTranscript.recordSettledRequest(streamID: UUID(), body: sampleBody(),
                                            finishReason: "stop",
                                            promptTokens: 3, completionTokens: 1, error: nil)
        WireTranscript.endTurn()

        let ours = readTranscript()
        let ourAssistant = ours.first { $0["type"] as? String == "assistant" }!
        let ourBlob = ours.first { $0["type"] as? String == "api-request-blob" }!
        let ourShape = ours.first { $0["type"] as? String == "api-request-shape" }!
        let ourRequest = ours.first { $0["type"] as? String == "api-request" }!

        // assistant: message.{id,role,content[].type} on both sides.
        let ccMsg = ccAssistant?["message"] as? [String: Any]
        let ourMsg = ourAssistant["message"] as? [String: Any]
        for key in ["id", "role", "content"] {
            XCTAssertNotNil(ccMsg?[key], "CC assistant message missing \(key)")
            XCTAssertNotNil(ourMsg?[key], "our assistant message missing \(key)")
        }
        let ccContent = ccMsg?["content"] as? [[String: Any]]
        let ourContent = ourMsg?["content"] as? [[String: Any]]
        XCTAssertNotNil(ccContent?.first?["type"])
        XCTAssertEqual(ourContent?.count, 1)
        XCTAssertNotNil(ourContent?.first?["type"])

        // blob: hash + message on both sides.
        XCTAssertNotNil(ccBlob?["hash"] as? String)
        XCTAssertNotNil(ourBlob["hash"] as? String)
        XCTAssertNotNil(ccBlob?["message"])
        XCTAssertNotNil(ourBlob["message"])

        // shape: shapeHash + shape on both sides.
        XCTAssertNotNil(ccShape?["shapeHash"] as? String)
        XCTAssertNotNil(ourShape["shapeHash"] as? String)
        XCTAssertNotNil(ccShape?["shape"])
        XCTAssertNotNil(ourShape["shape"])

        // api-request: shared scalar/reference keys.
        // Documented deviations: no cacheControl (BYO-HTTP), no
        // echoWireToolInputs (Phase 1); additions: streamID (correlates with
        // model-io files).
        // (`base` is absent from the baseline fixture's api-request — S6
        // observed it in a later transcript segment; VC emits it as a
        // superset, so it is not part of the conformance contract.)
        for key in ["shapeHash", "params", "keep", "tail", "requestDigest",
                    "querySource", "thread", "id"] {
            XCTAssertNotNil(ccRequest?[key], "CC api-request missing \(key)")
            XCTAssertNotNil(ourRequest[key], "our api-request missing \(key)")
        }
        XCTAssertNil(ourRequest["cacheControl"],
                     "cacheControl is a documented deviation (never emitted)")
    }

    // MARK: - Perf guard (write amplification)

    func testPerfGuardLongSession() {
        let cycles = 500
        let start = Date()
        WireTranscript.beginTurn(conversationId: conversationId!,
                                 executionMode: nil, modelId: "m", turnStart: start)
        for i in 0..<cycles {
            let call = ToolCallInvocation(id: "toolu_\(i)", name: "run_shell",
                                          arguments: "{\"command\":\"echo \(i)\"}")
            WireTranscript.ingest(.userMessage(ChatMessage(role: .user, content: "q\(i)")))
            WireTranscript.ingest(.assistantMessage(ChatMessage(
                role: .assistant, content: "a\(i)", toolCalls: [call])))
            WireTranscript.ingest(.toolStarted(id: "toolu_\(i)", name: "run_shell", label: "Running"))
            WireTranscript.ingest(.toolResult(invocation: call,
                                              result: ToolResult(content: String(repeating: "x", count: 200))))
        }
        WireTranscript.ingest(.finished(reason: "end_turn"))
        WireTranscript.endTurn()
        let elapsed = Date().timeIntervalSince(start)

        let lines = readTranscript()
        // 500 × (user + assistant×2 [text+tool_use] + batched tool_result)
        // + permission-mode + tools-used + turn_duration = 2003.
        XCTAssertEqual(lines.count, cycles * 4 + 3)
        XCTAssertLessThan(elapsed, 5.0, "write amplification too high: \(elapsed)s for \(cycles) cycles")
    }
}