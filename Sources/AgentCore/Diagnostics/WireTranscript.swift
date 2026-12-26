//
//  WireTranscript.swift
//  AgentCore
//
//  G2 — CC-shaped JSONL audit transcript (campaign HANDOFF/claude-parity-2026-12-11,
//  spec: specs/G2-wire-transcript.md).
//
//  Observer-only: consumes the converted `AgentEvent` stream (conversation
//  entries) and the settled-model-IO path in `OpenAICompatibleClient`
//  (wire request entries). Never affects loop behavior; writes never throw
//  (AgentTraceService discipline).
//
//  Output: `~/Library/Application Support/VibeCoder/rollout/wire-<conversationId>.jsonl`
//  alongside ModelIORecorder's `model-io-<sessionId>.jsonl` (correlated by the
//  `streamID` field on every api-request entry).
//
//  Documented deviations from CC (spec §5 — intentional):
//  - No `cacheControl` breakpoints (BYO OpenAI-compatible HTTP is locked).
//  - `permission-mode` values are VC's ExecutionMode rawValues (plan/build/edit/yolo).
//  - No `ai-title` (no titling subsystem); no cwd/gitBranch envelope fields yet.
//  - `tools-used` carries within a conversation (CC segment-carry semantics).
//  - Stamps: block-level `is_error` only in Phase 1; top-level structured
//    `toolUseResult` stamps land when the tool surface exposes them.
//
//  Concurrency: process-wide lock-guarded statics (ModelIORecorder pattern).
//  Single-slot turn binding — concurrent turns across conversations bind
//  last-writer-wins; documented limitation. NSLock is NOT reentrant: no
//  lock-acquiring helper may be called while `lock` is held (see
//  appendLineLocked for the inlined-URL discipline).
//

import Foundation
import CryptoKit

public enum WireTranscript {

    /// Schema version stamped on every entry.
    public static let version = "vibecoder-wire-0.1"

    // MARK: - Gate + test seams (ModelIORecorder pattern)

    nonisolated(unsafe) private static var _isEnabled = false
    nonisolated(unsafe) private static var _directoryOverride: URL?
    private static let lock = NSLock()

    /// Master opt-in gate. Off by default; wired from
    /// `AppSettings.wireTranscriptEnabled` via `AgentRunBootstrap`.
    public static var isEnabled: Bool {
        get { lock.withLock { _isEnabled } }
        set { lock.withLock { _isEnabled = newValue } }
    }

    /// Test seam: redirect output to a temporary directory.
    public static var directoryOverride: URL? {
        get { lock.withLock { _directoryOverride } }
        set { lock.withLock { _directoryOverride = newValue } }
    }

    public static let directoryName = "rollout"

    public static func defaultDirectoryURL() -> URL {
        AppSupport.directory(directoryName)
    }

    /// Transcript file for a conversation (respects `directoryOverride`).
    /// Safe to call without holding `lock`.
    public static func fileURL(conversationId: UUID) -> URL {
        resolvedDirectoryURL().appendingPathComponent("wire-\(conversationId.uuidString).jsonl")
    }

    /// Fallback file for settled requests that arrive without a bound
    /// conversation (e.g. Local API opt-in loop without AgentSession).
    /// Safe to call without holding `lock`.
    public static var unboundFileURL: URL {
        resolvedDirectoryURL().appendingPathComponent("wire-unbound.jsonl")
    }

    private static func resolvedDirectoryURL() -> URL {
        lock.withLock { _directoryOverride } ?? defaultDirectoryURL()
    }

    // MARK: - Turn binding state (all under `lock`)

    nonisolated(unsafe) private static var _boundConversationId: UUID?
    nonisolated(unsafe) private static var _boundExecutionMode: String?
    nonisolated(unsafe) private static var _boundModelId: String?
    nonisolated(unsafe) private static var _turnStartDate: Date?
    nonisolated(unsafe) private static var _lastFinishReason: String?
    nonisolated(unsafe) private static var _lastUuid: String?
    nonisolated(unsafe) private static var _toolsUsed: [String] = []
    nonisolated(unsafe) private static var _pendingToolResults: [PendingToolResult] = []
    nonisolated(unsafe) private static var _blobHashes: Set<String> = []
    nonisolated(unsafe) private static var _shapeHashes: Set<String> = []
    /// G4: CC `cumulativeDroppedTokens` accumulator (session-scoped).
    nonisolated(unsafe) private static var _cumulativeDroppedTokens: Int = 0

    private struct PendingToolResult {
        let id: String
        let isError: Bool
        let content: String
    }

    // MARK: - Turn lifecycle (call from AgentSession.execute / runTurn)

    /// Bind the transcript to a conversation for one turn. Re-logs the
    /// permission-mode entry at each turn boundary (CC segment semantics).
    /// Resets dedup caches when the conversation changes.
    public static func beginTurn(conversationId: UUID,
                                 executionMode: String?,
                                 modelId: String?,
                                 turnStart: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if _boundConversationId != conversationId {
            // New conversation: CC dedups blobs per transcript file.
            _blobHashes.removeAll()
            _shapeHashes.removeAll()
            _toolsUsed.removeAll()
            _pendingToolResults.removeAll()
            _cumulativeDroppedTokens = 0
            _lastUuid = nil
        }
        _boundConversationId = conversationId
        _boundExecutionMode = executionMode
        _boundModelId = modelId
        _turnStartDate = turnStart
        _lastFinishReason = nil
        pushLocked(["type": "permission-mode",
                    "permissionMode": executionMode ?? "unknown"])
    }

    /// Flush pending tool results, write tools-used + turn_duration, unbind.
    /// Safe to call when unbound (no-op). Call via `defer` so cancel and
    /// throw paths still close the turn record.
    public static func endTurn() {
        lock.lock()
        defer { lock.unlock() }
        guard _boundConversationId != nil else { return }
        flushPendingToolResultsLocked()
        if !_toolsUsed.isEmpty {
            pushLocked(["type": "tools-used", "tools": _toolsUsed])
        }
        let durationMs = _turnStartDate.map { max(0, Int(Date().timeIntervalSince($0) * 1000)) } ?? 0
        pushLocked(["type": "system", "subtype": "turn_duration",
                    "durationMs": durationMs,
                    "reason": _lastFinishReason ?? "unknown"])
        _boundConversationId = nil
        _boundExecutionMode = nil
        _boundModelId = nil
        _turnStartDate = nil
        _lastFinishReason = nil
        _pendingToolResults.removeAll()
    }

    // MARK: - Conversation-event ingestion

    /// Consume one converted `AgentEvent`. Synchronous, fire-and-forget;
    /// writes never throw. No-op when disabled or unbound.
    public static func ingest(_ event: AgentEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard _isEnabled, _boundConversationId != nil else { return }

        switch event {
        case .userMessage(let msg):
            flushPendingToolResultsLocked()
            let content: [[String: Any]] = [["type": "text", "text": msg.content]]
            pushLocked([
                "type": "user",
                "promptId": msg.id.uuidString,
                "rowSource": "user-input",
                "message": ["role": "user", "content": content],
            ])

        case .assistantMessage(let msg):
            flushPendingToolResultsLocked()
            pushAssistantLocked(msg)

        case .toolResult(let invocation, let result):
            // Buffered; flushed as ONE user entry with N tool_result blocks
            // (CC wire shape: batched results in one user message).
            _pendingToolResults.append(PendingToolResult(id: invocation.id,
                                                         isError: result.isError,
                                                         content: result.content))

        case .toolStarted(_, let name, _):
            if !_toolsUsed.contains(name) { _toolsUsed.append(name) }

        case .contextCompacted:
            // G4: boundary records now arrive via recordCompactionBoundary
            // (full CC metadata, called from the persisted-rewrite sites).
            // The UI event itself carries no transcript entry.
            break

        case .finished(let reason):
            _lastFinishReason = reason

        case .error(let description):
            _lastFinishReason = "error"
            pushLocked(["type": "system", "subtype": "error",
                        "content": description])

        default:
            // Deltas, iteration/step markers, approvals, build guards, usage
            // (the request path records usage), info, background jobs: not
            // part of the Phase 1 transcript shape. Deliberately do NOT
            // flush the tool-result buffer here — only conversation-bearing
            // events do, so mid-batch noise can't split a batch.
            break
        }
    }

    /// Convenience for hosts that consume `LoopEvent` directly (the raw
    /// AgentLoop output — e.g. VibeCoderCLILib's TurnRunner): converts via
    /// the module-internal `AgentEvent.from` and ingests each event.
    public static func ingestLoopEvent(_ event: LoopEvent) {
        for converted in AgentEvent.from(event) {
            ingest(converted)
        }
    }

    // MARK: - Compaction boundary (G4)

    /// CC `system/compact_boundary` with full metadata (QA log S14). Called
    /// from PERSISTED-rewrite sites (reactive compact in AgentLoop; manual
    /// /compact in the App layer). Wire-only proactive compaction does not
    /// record boundaries — the persisted transcript was not rewritten
    /// (documented deviation).
    ///
    /// - Parameter conversationId: target for cross-turn records (manual
    ///   compaction runs outside a bound turn). A live turn binding wins.
    public static func recordCompactionBoundary(
        trigger: String,
        preTokens: Int,
        postTokens: Int,
        durationMs: Int,
        droppedMessages: Int,
        summaryPreview: String,
        preservedHeadUuid: String? = nil,
        preservedAnchorUuid: String? = nil,
        preservedTailUuid: String? = nil,
        conversationId: UUID? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard _isEnabled else { return }
        // Cross-turn records: temporarily bind so pushLocked routes to the
        // right file + sessionId. Never clobbers a live turn binding.
        let tempBind = _boundConversationId == nil && conversationId != nil
        if tempBind { _boundConversationId = conversationId }
        defer { if tempBind { _boundConversationId = nil } }

        _cumulativeDroppedTokens += max(0, preTokens - postTokens)
        let segment: [String: Any] = [
            "headUuid": preservedHeadUuid.map { $0 as Any } ?? NSNull(),
            "anchorUuid": preservedAnchorUuid.map { $0 as Any } ?? NSNull(),
            "tailUuid": preservedTailUuid.map { $0 as Any } ?? NSNull(),
        ]
        let metadata: [String: Any] = [
            "trigger": trigger,
            "preTokens": preTokens,
            "postTokens": postTokens,
            "cumulativeDroppedTokens": _cumulativeDroppedTokens,
            "durationMs": durationMs,
            "droppedMessages": droppedMessages,
            "summaryPreview": String(summaryPreview.prefix(240)),
            "preservedSegment": segment,
        ]
        flushPendingToolResultsLocked()
        pushLocked([
            "type": "system", "subtype": "compact_boundary",
            "content": "Conversation compacted",
            "compactMetadata": metadata,
        ])
    }

    // MARK: - Wire-request ingestion (OpenAICompatibleClient settle path)

    /// Record one settled HTTP attempt: content-addressed message blobs,
    /// the {system, tools} shape entry (once per unique shape), and the
    /// scalar api-request entry. Mirrors CC's api-request-blob /
    /// api-request-shape / api-request trio (QA log S6).
    public static func recordSettledRequest(streamID: UUID,
                                            body: ChatCompletionRequestBody,
                                            finishReason: String?,
                                            promptTokens: Int?,
                                            completionTokens: Int?,
                                            error: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard _isEnabled else { return }

        // 1. Content-addressed blobs (dedup by sha256 of canonical JSON).
        var hashes: [String] = []
        for message in body.messages {
            guard let data = canonicalData(message) else { continue }
            let hash = sha256Hex(data)
            hashes.append(hash)
            if !_blobHashes.contains(hash) {
                _blobHashes.insert(hash)
                let object = (try? JSONSerialization.jsonObject(with: data)) ?? NSNull()
                pushLocked(["type": "api-request-blob", "hash": hash, "message": object])
            }
        }
        // CC `tail` = hashes of the newest messages, newest first.
        let tail = Array(hashes.suffix(2).reversed())

        // 2. Shape entry — once per unique {system, tools}.
        let systemMessages = body.messages.filter { $0.role == "system" }
        let tools = body.tools ?? []
        var shapeHash16 = ""
        if let shapeData = canonicalData(ShapePayload(system: systemMessages, tools: tools)) {
            let shapeHash = sha256Hex(shapeData)
            shapeHash16 = String(shapeHash.prefix(16))
            if !_shapeHashes.contains(shapeHash16) {
                _shapeHashes.insert(shapeHash16)
                let shapeObject = (try? JSONSerialization.jsonObject(with: shapeData)) ?? NSNull()
                pushLocked(["type": "api-request-shape",
                            "shapeHash": shapeHash,
                            "shape": shapeObject])
            }
        }

        // 3. The request entry — scalars + references only (CC S6: no
        //    system/tools/messages inline; they live in blobs/shape).
        let params: [String: Any] = [
            "model": body.model,
            "max_tokens": valueOrNSNull(body.maxTokens),
            "temperature": body.temperature,
            "top_p": body.topP,
            "message_count": body.messages.count,
            "tool_count": tools.count,
        ]
        let digestInput = "\(shapeHash16)|\(canonicalString(params))|\(finishReason ?? "")|\(completionTokens ?? 0)"
        let requestDigest = String(sha256Hex(digestInput).prefix(16))

        let usage: [String: Any] = [
            "promptTokens": valueOrNSNull(promptTokens),
            "completionTokens": valueOrNSNull(completionTokens),
        ]
        var request: [String: Any] = [
            "type": "api-request",
            "id": UUID().uuidString,
            "version": version,
            "querySource": _boundConversationId == nil ? "unbound" : "agent_loop",
            "streamID": streamID.uuidString,   // correlates with model-io-<streamID>.jsonl
            "shapeHash": shapeHash16,
            "params": params,
            "thread": ["type": "none"],
            "base": UUID().uuidString,
            "keep": body.messages.count,
            "tail": tail,
            "requestDigest": requestDigest,
            "usage": usage,
            "finishReason": valueOrNSNull(finishReason),
            "error": valueOrNSNull(error),
        ]
        _ = request
        pushLocked(request)
    }

    /// Canonical {system, tools} payload for shape hashing.
    private struct ShapePayload: Encodable {
        let system: [ChatCompletionRequestBody.WireMessage]
        let tools: [ChatCompletionRequestBody.WireTool]
    }

    // MARK: - Internals (all callers hold `lock`)

    private static func pushAssistantLocked(_ msg: ChatMessage) {
        let messageId = msg.id.uuidString
        var blocks: [[String: Any]] = []
        if let reasoning = msg.reasoningContent, !reasoning.isEmpty {
            blocks.append(["type": "thinking", "thinking": reasoning])
        }
        if !msg.content.isEmpty {
            blocks.append(["type": "text", "text": msg.content])
        }
        for call in msg.toolCalls {
            // Wire fidelity: `input` is the parsed arguments object when the
            // model emitted valid JSON; otherwise the raw string (auditable).
            var input: Any = call.arguments
            if let data = call.arguments.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data),
               object is [String: Any] {
                input = object
            }
            blocks.append(["type": "tool_use", "id": call.id,
                           "name": call.name, "input": input])
        }
        // CC format: ONE line per content block, all sharing message.id.
        for block in blocks {
            let message: [String: Any] = [
                "id": messageId,
                "type": "message",
                "role": "assistant",
                "model": _boundModelId ?? "unknown",
                "content": [block],
            ]
            pushLocked(["type": "assistant", "message": message])
        }
    }

    private static func flushPendingToolResultsLocked() {
        guard !_pendingToolResults.isEmpty else { return }
        let blocks: [[String: Any]] = _pendingToolResults.map { pending in
            ["type": "tool_result",
             "tool_use_id": pending.id,
             "is_error": pending.isError,
             "content": pending.content]
        }
        _pendingToolResults.removeAll()
        pushLocked([
            "type": "user",
            "rowSource": "harness",
            "message": ["role": "user", "content": blocks],
        ])
    }

    /// Append one envelope-stamped entry. Must hold `lock`; must not call
    /// any lock-acquiring helper (NSLock is not reentrant) — URLs are
    /// inlined below.
    private static func pushLocked(_ entry: [String: Any]) {
        guard _isEnabled else { return }
        let uuid = UUID().uuidString
        var stamped = entry
        stamped["uuid"] = uuid
        stamped["sessionId"] = _boundConversationId?.uuidString ?? "unbound"
        stamped["timestamp"] = nowRFC3339()
        stamped["parentUuid"] = _lastUuid.map { $0 as Any } ?? NSNull()
        stamped["version"] = version
        _lastUuid = uuid
        guard let data = try? JSONSerialization.data(withJSONObject: stamped,
                                                     options: [.sortedKeys]) else { return }
        appendLineLocked(data: data)
    }

    private static func appendLineLocked(data: Data) {
        var line = data
        line.append(0x0A)
        // Inlined URL resolution — resolvedDirectoryURL()/fileURL() take the
        // lock and would deadlock here.
        let base = _directoryOverride ?? AppSupport.directory(directoryName)
        let url: URL
        if let conversationId = _boundConversationId {
            url = base.appendingPathComponent("wire-\(conversationId.uuidString).jsonl")
        } else {
            url = base.appendingPathComponent("wire-unbound.jsonl")
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                // Silent — recording must never break the loop.
            }
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }

    // MARK: - Deterministic encoding + hashing

    private static func valueOrNSNull<T>(_ value: T?) -> Any {
        if let value { return value }
        return NSNull()
    }

    private static func canonicalData<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(value)
    }

    private static func canonicalString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "" }
        return string
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    private static func nowRFC3339() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter.string(from: Date())
    }

    // MARK: - Test/debug snapshot

    /// Current binding state (for tests and diagnostics; snapshot under lock).
    public static func bindingSnapshot() -> (conversationId: UUID?, executionMode: String?, modelId: String?) {
        lock.withLock { (_boundConversationId, _boundExecutionMode, _boundModelId) }
    }
}