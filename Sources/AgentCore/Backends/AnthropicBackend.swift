//
//  AnthropicBackend.swift
//  AgentCore
//
//  Native Anthropic Messages API adapter (streaming SSE). Keeps the provider
//  protocol separate from the OpenAI-compatible transport so Claude models get
//  native tool_use blocks, thinking budgets and Anthropic usage/stop_reason.
//

import Foundation

public actor AnthropicBackend: InferenceBackend {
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
            struct Item: Decodable { let id: String; let display_name: String? }
            let data: [Item]
        }
        let decoded = try JSONDecoder().decode(Models.self, from: data)
        return decoded.data.map {
            ModelDescriptor(id: $0.id, displayName: $0.display_name ?? $0.id, backend: .custom, supportsTools: true)
        }
    }

    public nonisolated func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var emittedDone = false
                var promptTokens: Int?
                var completionTokens: Int?
                var toolIndexByBlock: [Int: (index: Int, id: String, name: String)] = [:]
                var nextToolIndex = 0
                var stopReason = "stop"
                var emittedAny = false

                func flushTerminal() {
                    guard !emittedDone else { return }
                    if let promptTokens, let completionTokens {
                        continuation.yield(.usage(promptTokens: promptTokens, completionTokens: completionTokens))
                    }
                    continuation.yield(.done(finishReason: stopReason))
                    emittedDone = true
                }

                do {
                    var urlRequest = URLRequest(url: baseURL.appendingPathComponent("messages"))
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
                    for try await line in bytes.lines {
                        if Task.isCancelled { throw BackendError.cancelled }
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard !payload.isEmpty, payload != "[DONE]" else { continue }
                        guard let data = payload.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = event["type"] as? String else { continue }
                        switch type {
                        case "message_start":
                            if let message = event["message"] as? [String: Any],
                               let usage = message["usage"] as? [String: Any],
                               let input = usage["input_tokens"] as? Int {
                                let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                                let cacheWrite = usage["cache_creation_input_tokens"] as? Int ?? 0
                                promptTokens = input + cacheRead + cacheWrite
                            }
                        case "content_block_start":
                            let blockIndex = (event["index"] as? Int) ?? 0
                            if let block = event["content_block"] as? [String: Any],
                               (block["type"] as? String) == "tool_use",
                               let id = block["id"] as? String,
                               let name = block["name"] as? String {
                                let idx = nextToolIndex
                                nextToolIndex += 1
                                toolIndexByBlock[blockIndex] = (idx, id, name)
                                continuation.yield(.toolCallDelta(index: idx, id: id, name: name, argumentsAppend: ""))
                                emittedAny = true
                            }
                        case "content_block_delta":
                            let blockIndex = (event["index"] as? Int) ?? 0
                            guard let delta = event["delta"] as? [String: Any],
                                  let deltaType = delta["type"] as? String else { continue }
                            switch deltaType {
                            case "text_delta":
                                if let text = delta["text"] as? String, !text.isEmpty {
                                    continuation.yield(.contentDelta(text))
                                    emittedAny = true
                                }
                            case "thinking_delta":
                                if let text = delta["thinking"] as? String, !text.isEmpty {
                                    continuation.yield(.reasoningDelta(text))
                                    emittedAny = true
                                }
                            case "input_json_delta":
                                if let partial = delta["partial_json"] as? String,
                                   let tool = toolIndexByBlock[blockIndex], !partial.isEmpty {
                                    continuation.yield(.toolCallDelta(
                                        index: tool.index, id: nil, name: nil, argumentsAppend: partial))
                                    emittedAny = true
                                }
                            default:
                                break
                            }
                        case "message_delta":
                            if let usage = event["usage"] as? [String: Any],
                               let output = usage["output_tokens"] as? Int {
                                completionTokens = output
                            }
                            if let delta = event["delta"] as? [String: Any],
                               let reason = delta["stop_reason"] as? String {
                                stopReason = Self.mapStopReason(reason)
                            }
                        case "message_stop":
                            flushTerminal()
                            continuation.finish()
                            return
                        case "error":
                            let message = (event["error"] as? [String: Any])?["message"] as? String ?? "Anthropic stream error"
                            throw BackendError.transport(message)
                        default:
                            break
                        }
                    }
                    if !emittedDone {
                        flushTerminal()
                    }
                    if !emittedAny && !emittedDone {
                        throw BackendError.decoding("Anthropic stream produced no chunks")
                    }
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

    // MARK: - Wire encoding

    private nonisolated func applyHeaders(_ request: inout URLRequest) {
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
        }
    }

    private static func validate(response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw BackendError.transport("Non-HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            throw BackendError.http(status: http.statusCode, data: data)
        }
    }

    static func requestBody(_ request: ChatRequest) -> [String: Any] {
        let system = request.messages.filter { $0.role == .system }.map(\.content)
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        var messages: [[String: Any]] = []
        var toolNamesByID: [String: String] = [:]
        for message in request.messages {
            if message.role == .assistant {
                for call in message.toolCalls { toolNamesByID[call.id] = call.name }
            }
        }
        func appendBlocks(role: String, blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if let last = messages.last, (last["role"] as? String) == role,
               var existing = last["content"] as? [[String: Any]] {
                existing.append(contentsOf: blocks)
                messages[messages.count - 1]["content"] = existing
            } else {
                messages.append(["role": role, "content": blocks])
            }
        }
        for message in request.messages {
            switch message.role {
            case .system:
                continue
            case .user:
                var blocks: [[String: Any]] = []
                if !message.content.isEmpty { blocks.append(["type": "text", "text": message.content]) }
                for image in message.images {
                    if let comma = image.dataURL.firstIndex(of: ",") {
                        let header = String(image.dataURL[..<comma])
                        let mediaType = header.replacingOccurrences(of: "data:", with: "")
                            .replacingOccurrences(of: ";base64", with: "")
                        let data = String(image.dataURL[image.dataURL.index(after: comma)...])
                        blocks.append([
                            "type": "image",
                            "source": ["type": "base64", "media_type": mediaType.isEmpty ? "image/png" : mediaType, "data": data]
                        ])
                    }
                }
                appendBlocks(role: "user", blocks: blocks)
            case .assistant:
                var blocks: [[String: Any]] = []
                if !message.content.isEmpty { blocks.append(["type": "text", "text": message.content]) }
                for call in message.toolCalls {
                    let input = (try? JSONSerialization.jsonObject(
                        with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": input
                    ])
                }
                appendBlocks(role: "assistant", blocks: blocks)
            case .tool:
                let id = message.toolCallID ?? ""
                var block: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": id,
                    "content": message.content
                ]
                if message.isWireOnlySystemReminder { continue }
                _ = toolNamesByID[id]
                block["is_error"] = false
                appendBlocks(role: "user", blocks: [block])
            }
        }
        var body: [String: Any] = [
            "model": request.model.id,
            "messages": messages,
            "stream": true
        ]
        if !system.isEmpty { body["system"] = system }
        let maxTokens = max(1, request.sampling.maxTokens ?? 4096)
        body["max_tokens"] = maxTokens
        body["temperature"] = request.sampling.temperature
        body["top_p"] = request.sampling.topP
        if !request.tools.isEmpty {
            body["tools"] = request.tools.enumerated().map { index, tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(
                    with: { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try e.encode(tool.parameters) }())) as? [String: Any] ?? [:]
                var encoded: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": schema
                ]
                // Mark the final tool definition as an ephemeral prompt-cache breakpoint;
                // Anthropic caches the full stable prefix (system + tools) on reuse.
                if index == request.tools.count - 1 {
                    encoded["cache_control"] = ["type": "ephemeral"]
                }
                return encoded
            }
        }
        if let thinking = request.thinking, thinking.capability.style == .anthropicBudget {
            let level = thinking.capability.clamp(thinking.effort)
            if level != .off {
                let budget: Int
                switch level {
                case .low: budget = 2048
                case .medium: budget = 8192
                case .high: budget = 16384
                case .max: budget = 32768
                case .off: budget = 0
                }
                body["max_tokens"] = max(maxTokens, budget + 1024)
                body["thinking"] = ["type": "enabled", "budget_tokens": budget]
            }
        }
        return body
    }

    static func mapStopReason(_ reason: String) -> String {
        switch reason {
        case "tool_use": return "tool_calls"
        case "max_tokens": return "length"
        case "stop_sequence", "end_turn": return "stop"
        default: return reason
        }
    }
}

private extension BackendError {
    static func http(status: Int, data: Data?) -> BackendError {
        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return .http(status: status, body: body)
    }
}
