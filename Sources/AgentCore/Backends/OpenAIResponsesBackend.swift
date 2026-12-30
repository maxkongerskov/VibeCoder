//
//  OpenAIResponsesBackend.swift
//  AgentCore
//
//  Native OpenAI Responses API adapter (`/responses`, streaming SSE + JSON fallback).
//  Keeps function_call / function_call_output items and reasoning summaries native
//  instead of translating every turn through Chat Completions.
//

import Foundation

public actor OpenAIResponsesBackend: InferenceBackend {
    public let identifier: BackendIdentifier = .custom
    private let baseURL: URL
    private let apiKey: String?
    private let session: URLSession
    private static let registry = BackendTaskRegistry()

    public init(baseURL: URL, apiKey: String?, session: URLSession? = nil, timeout: TimeInterval = 600) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = timeout
            cfg.timeoutIntervalForResource = timeout
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    public func listModels() async throws -> [ModelDescriptor] {
        var request = URLRequest(url: baseURL.appendingPathComponent("models"))
        applyHeaders(&request)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)
        struct Models: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]
        }
        let decoded = try JSONDecoder().decode(Models.self, from: data)
        return decoded.data.map {
            ModelDescriptor(id: $0.id, displayName: $0.id, backend: .custom, supportsTools: true)
        }
    }

    public nonisolated func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var emittedDone = false
                var stopReason = "stop"
                var usageInput: Int?
                var usageOutput: Int?
                var emittedAny = false
                var emittedTextDelta = false
                var emittedToolCall = false
                var nextToolIndex = 0
                var toolByItemID: [String: (index: Int, id: String, name: String)] = [:]
                var toolIndexByCallID: [String: Int] = [:]
                var toolArgumentsByItemID: [String: String] = [:]
                var completedText = ""

                func flushTerminal() {
                    guard !emittedDone else { return }
                    if let usageInput, let usageOutput {
                        continuation.yield(.usage(promptTokens: usageInput, completionTokens: usageOutput))
                    }
                    if emittedToolCall, stopReason == "stop" { stopReason = "tool_calls" }
                    continuation.yield(.done(finishReason: stopReason))
                    emittedDone = true
                }

                func processJSON(_ json: Any) throws {
                    if let list = json as? [[String: Any]] {
                        for item in list { try processJSON(item) }
                        return
                    }
                    guard let event = json as? [String: Any] else { return }
                    let type = (event["type"] as? String) ?? ""
                    switch type {
                    case "response.output_text.delta":
                        if let delta = event["delta"] as? String, !delta.isEmpty {
                            continuation.yield(.contentDelta(delta))
                            emittedAny = true
                            emittedTextDelta = true
                        }
                    case "response.reasoning_summary_text.delta", "response.reasoning_text.delta",
                         "response.reasoning.delta":
                        if let delta = event["delta"] as? String, !delta.isEmpty {
                            continuation.yield(.reasoningDelta(delta))
                            emittedAny = true
                        }
                    case "response.output_text.done":
                        if !emittedTextDelta, let text = event["text"] as? String, !text.isEmpty {
                            continuation.yield(.contentDelta(text))
                            emittedAny = true
                            emittedTextDelta = true
                        }
                    case "response.output_item.added":
                        guard let item = event["item"] as? [String: Any] else { return }
                        try recordToolItem(item, final: false)
                    case "response.output_item.done":
                        guard let item = event["item"] as? [String: Any] else { return }
                        try recordToolItem(item, final: true)
                    case "response.function_call_arguments.delta":
                        let itemID = (event["item_id"] as? String) ?? (event["call_id"] as? String) ?? ""
                        let delta = (event["delta"] as? String) ?? ""
                        guard !delta.isEmpty else { return }
                        if let tool = toolByItemID[itemID] {
                            toolArgumentsByItemID[itemID, default: ""] += delta
                            continuation.yield(.toolCallDelta(
                                index: tool.index, id: nil, name: nil, argumentsAppend: delta))
                            emittedAny = true
                            emittedToolCall = true
                        } else if let callID = event["call_id"] as? String, let index = toolIndexByCallID[callID] {
                            // Rare: delta arrives before output_item.added mapped its item id.
                            toolArgumentsByItemID[callID, default: ""] += delta
                            continuation.yield(.toolCallDelta(
                                index: index, id: nil, name: nil, argumentsAppend: delta))
                            emittedAny = true
                            emittedToolCall = true
                        }
                    case "response.function_call_arguments.done":
                        let itemID = (event["item_id"] as? String) ?? (event["call_id"] as? String) ?? ""
                        if let args = event["arguments"] as? String, !args.isEmpty {
                            let already = toolArgumentsByItemID[itemID] ?? ""
                            if already.isEmpty, let tool = toolByItemID[itemID] {
                                toolArgumentsByItemID[itemID] = args
                                continuation.yield(.toolCallDelta(
                                    index: tool.index, id: nil, name: nil, argumentsAppend: args))
                                emittedAny = true
                                emittedToolCall = true
                            }
                        }
                    case "response.reasoning_summary_text.done", "response.reasoning_text.done":
                        break
                    case "response.completed", "response.incomplete":
                        if let response = event["response"] as? [String: Any] {
                            recordUsage(response)
                            if let status = response["status"] as? String, status == "incomplete" {
                                let details = response["incomplete_details"] as? [String: Any]
                                let reason = (details?["reason"] as? String) ?? ""
                                stopReason = reason.contains("max_output") ? "length" : "incomplete"
                            }
                            // Some compatible servers only include output items in the final payload.
                            if let output = response["output"] as? [[String: Any]] {
                                for item in output { try recordToolItem(item, final: true) }
                            }
                        }
                        flushTerminal()
                    case "response.failed", "error":
                        let nested = (event["response"] as? [String: Any])?["error"] as? [String: Any]
                        let message = (nested?["message"] as? String)
                            ?? (event["error"] as? [String: Any])?["message"] as? String
                            ?? (event["message"] as? String)
                            ?? "Responses API stream error"
                        throw BackendError.transport(message)
                    default:
                        // Full non-stream JSON fallback when a server returns a single response object.
                        if event["output"] != nil, type.isEmpty {
                            try processFullResponse(event)
                        }
                    }
                }

                func recordUsage(_ response: [String: Any]) {
                    if let usage = response["usage"] as? [String: Any] {
                        if let input = usage["input_tokens"] as? Int { usageInput = input }
                        if let output = usage["output_tokens"] as? Int { usageOutput = output }
                    }
                }

                func recordToolItem(_ item: [String: Any], final: Bool) throws {
                    guard (item["type"] as? String) == "function_call" else { return }
                    let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? "call_\(UUID().uuidString.prefix(8))"
                    let itemID = (item["id"] as? String) ?? callID
                    let name = (item["name"] as? String) ?? ""
                    let index: Int
                    if let existing = toolByItemID[itemID] {
                        index = existing.index
                    } else if let existingIndex = toolIndexByCallID[callID] {
                        index = existingIndex
                        toolByItemID[itemID] = (index, callID, name)
                    } else {
                        index = nextToolIndex
                        nextToolIndex += 1
                        toolByItemID[itemID] = (index, callID, name)
                        toolIndexByCallID[callID] = index
                        continuation.yield(.toolCallDelta(
                            index: index, id: callID, name: name, argumentsAppend: ""))
                        emittedAny = true
                        emittedToolCall = true
                    }
                    if final {
                        let full = (item["arguments"] as? String) ?? ""
                        let already = toolArgumentsByItemID[itemID] ?? ""
                        if !full.isEmpty, already != full {
                            let append = full.hasPrefix(already) ? String(full.dropFirst(already.count)) : full
                            if !append.isEmpty {
                                toolArgumentsByItemID[itemID] = already + append
                                continuation.yield(.toolCallDelta(
                                    index: index, id: nil, name: nil, argumentsAppend: append))
                                emittedAny = true
                                emittedToolCall = true
                            }
                        }
                    }
                }

                func processFullResponse(_ response: [String: Any]) throws {
                    recordUsage(response)
                    if let status = response["status"] as? String, status == "incomplete" {
                        stopReason = "length"
                    }
                    if let output = response["output"] as? [[String: Any]] {
                        for item in output {
                            switch item["type"] as? String {
                            case "message":
                                if let content = item["content"] as? [[String: Any]] {
                                    for block in content {
                                        if let text = block["text"] as? String, !text.isEmpty {
                                            completedText += text
                                        }
                                    }
                                }
                            case "reasoning":
                                if let summary = item["summary"] as? [[String: Any]] {
                                    for block in summary {
                                        if let text = block["text"] as? String, !text.isEmpty {
                                            continuation.yield(.reasoningDelta(text))
                                            emittedAny = true
                                        }
                                    }
                                }
                            case "function_call":
                                try recordToolItem(item, final: true)
                            default:
                                break
                            }
                        }
                    }
                    if !completedText.isEmpty {
                        continuation.yield(.contentDelta(completedText))
                        emittedAny = true
                    }
                    incomeMarkCompleted()
                }

                func incomeMarkCompleted() {
                    if emittedToolCall { stopReason = "tool_calls" }
                }

                do {
                    var urlRequest = URLRequest(url: baseURL.appendingPathComponent("responses"))
                    urlRequest.httpMethod = "POST"
                    applyHeaders(&urlRequest)
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    urlRequest.httpBody = try JSONSerialization.data(withJSONObject: Self.requestBody(request))

                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count > 8192 { break }
                        }
                        throw BackendError.http(status: http.statusCode, body: String(data: body, encoding: .utf8) ?? "")
                    }
                    let contentType = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if contentType.contains("application/json") && !contentType.contains("event-stream") {
                        var data = Data()
                        for try await byte in bytes { data.append(byte) }
                        let json = try JSONSerialization.jsonObject(with: data)
                        if let dict = json as? [String: Any], dict["output"] != nil {
                            try processFullResponse(dict)
                        } else {
                            try processJSON(json)
                        }
                        incomeMarkCompleted()
                    } else {
                        for try await line in bytes.lines {
                            if Task.isCancelled { throw BackendError.cancelled }
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            guard trimmed.hasPrefix("data:") else { continue }
                            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            guard !payload.isEmpty, payload != "[DONE]" else { continue }
                            if let data = payload.data(using: .utf8),
                               let json = try? JSONSerialization.jsonObject(with: data) {
                                try processJSON(json)
                            }
                        }
                        incomeMarkCompleted()
                    }
                    guard emittedAny else {
                        throw BackendError.decoding("Responses API returned no chunks")
                    }
                    flushTerminal()
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: BackendError.cancelled)
                } catch let error as BackendError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: BackendError.transport(error.localizedDescription))
                }
            }
            Self.registry.set(task, for: request.streamID)
            continuation.onTermination = { [task] _ in task.cancel() }
        }
    }

    public func cancel(streamID: UUID) async {
        Self.registry.cancel(streamID)
    }

    // MARK: - Native compaction (opt-in)

    /// Ask the Responses API's native compaction endpoint to condense the older
    /// conversation prefix. The caller owns retention of recent turns and local state;
    /// on any error the caller falls back to its own summary path.
    public func compact(request: ChatRequest) async throws -> String {
        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("responses/compact"))
        urlRequest.httpMethod = "POST"
        applyHeaders(&urlRequest)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: Self.compactionBody(request))
        let (data, response) = try await session.data(for: urlRequest)
        try Self.validate(response: response, data: data)
        let json = try JSONSerialization.jsonObject(with: data)
        guard let summary = Self.extractCompactionText(json),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BackendError.decoding("Responses compact response contained no summary text")
        }
        return summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func compactionBody(_ request: ChatRequest) -> [String: Any] {
        var body = requestBody(request)
        body["stream"] = false
        body.removeValue(forKey: "tools")
        body.removeValue(forKey: "reasoning")
        body.removeValue(forKey: "prompt_cache_key")
        let compactionRule = "Compaction request: preserve the user's objective, requirements, decisions, file paths, commands, errors, verification evidence, blockers, pending tasks and next step. Do not invent anything."
        if let instructions = body["instructions"] as? String, !instructions.isEmpty {
            body["instructions"] = instructions + "\n\n" + compactionRule
        } else {
            body["instructions"] = compactionRule
        }
        return body
    }

    /// Extract human-readable summary text from either `{ summary/output_text: "..." }`
    /// or a Responses `output` item array. Encrypted-only payloads return nil so callers
    /// fall back to the local summary instead of leaking opaque blobs into the prompt.
    static func extractCompactionText(_ json: Any) -> String? {
        if let dict = json as? [String: Any] {
            if let text = dict["summary"] as? String, !text.isEmpty { return text }
            if let text = dict["output_text"] as? String, !text.isEmpty { return text }
            if let output = dict["output"] as? [Any] {
                var pieces: [String] = []
                func collect(_ value: Any) {
                    if let text = value as? String {
                        if !text.isEmpty { pieces.append(text) }
                        return
                    }
                    if let array = value as? [Any] {
                        for item in array { collect(item) }
                        return
                    }
                    guard let object = value as? [String: Any] else { return }
                    let type = object["type"] as? String ?? ""
                    if type.contains("encrypted") || type.contains("reasoning") { return }
                    if let text = object["text"] as? String, !text.isEmpty {
                        pieces.append(text)
                        return
                    }
                    for key in ["content", "summary", "output"] {
                        if let nested = object[key] { collect(nested) }
                    }
                }
                collect(output)
                let joined = pieces.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { return joined }
            }
            if let text = dict["text"] as? String, !text.isEmpty { return text }
        }
        return nil
    }

    // MARK: - Wire encoding

    private nonisolated func applyHeaders(_ request: inout URLRequest) {
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    private static func validate(response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw BackendError.transport("Non-HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw BackendError.http(status: http.statusCode, body: body)
        }
    }

    static func requestBody(_ request: ChatRequest) -> [String: Any] {
        let system = request.messages.filter { $0.role == .system }
            .map(\.content).filter { !$0.isEmpty }.joined(separator: "\n\n")
        var input: [[String: Any]] = []
        for message in request.messages {
            switch message.role {
            case .system:
                continue
            case .user:
                var content: [[String: Any]] = []
                if !message.content.isEmpty {
                    content.append(["type": "input_text", "text": message.content])
                }
                for image in message.images {
                    content.append(["type": "input_image", "image_url": image.dataURL])
                }
                if !content.isEmpty {
                    input.append(["type": "message", "role": "user", "content": content])
                }
            case .assistant:
                if !message.content.isEmpty {
                    input.append([
                        "type": "message", "role": "assistant",
                        "content": [["type": "output_text", "text": message.content]]
                    ])
                }
                for call in message.toolCalls {
                    input.append([
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.name,
                        "arguments": call.arguments
                    ])
                }
            case .tool:
                if message.isWireOnlySystemReminder { continue }
                input.append([
                    "type": "function_call_output",
                    "call_id": message.toolCallID ?? "",
                    "output": message.content
                ])
            }
        }
        var body: [String: Any] = [
            "model": request.model.id,
            "input": input,
            "stream": true,
            "store": false
        ]
        if !system.isEmpty { body["instructions"] = system }
        let maxTokens = max(1, request.sampling.maxTokens ?? 4096)
        body["max_output_tokens"] = maxTokens
        body["temperature"] = request.sampling.temperature
        body["top_p"] = request.sampling.topP
        if let cacheKey = request.promptCacheKey, !cacheKey.isEmpty {
            body["prompt_cache_key"] = cacheKey
        }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(
                    with: { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try e.encode(tool.parameters) }())) as? [String: Any] ?? [:]
                return [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": schema
                ]
            }
        }
        if let thinking = request.thinking, thinking.capability.style == .openaiReasoningEffort {
            let level = thinking.capability.clamp(thinking.effort)
            if level != .off {
                let effort: String
                switch level {
                case .low: effort = "low"
                case .medium: effort = "medium"
                case .high: effort = "high"
                case .max: effort = "high"
                case .off: effort = "low"
                }
                body["reasoning"] = ["effort": effort]
            }
        }
        return body
    }
}
