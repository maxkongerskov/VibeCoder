//
//  GoogleGeminiBackend.swift
//  AgentCore
//
//  Native Google Gemini generateContent adapter (SSE streaming). Keeps Gemini
//  functionCall/functionResponse and usage metadata native instead of forcing
//  every provider through the OpenAI-compatible transformation.
//

import Foundation

public actor GoogleGeminiBackend: InferenceBackend {
    public let identifier: BackendIdentifier = .custom
    private let baseURL: URL
    private let apiKey: String?
    private let session: URLSession
    private static let registry = BackendTaskRegistry()

    /// `baseURL` is the versioned API root, e.g. `https://generativelanguage.googleapis.com/v1beta`.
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
            struct Item: Decodable {
                let name: String
                let displayName: String?
                let inputTokenLimit: Int?
            }
            let models: [Item]
        }
        let decoded = try JSONDecoder().decode(Models.self, from: data)
        return decoded.models.map { item in
            let id = item.name.hasPrefix("models/") ? String(item.name.dropFirst(7)) : item.name
            return ModelDescriptor(
                id: id,
                displayName: item.displayName ?? id,
                backend: .custom,
                supportsTools: true,
                contextLength: item.inputTokenLimit)
        }
    }

    public nonisolated func stream(request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var emittedDone = false
                var stopReason = "stop"
                var toolIndex = 0
                var emittedAny = false
                func emitChunks(from json: Any) throws -> Bool {
                    let chunks: [[String: Any]]
                    if let single = json as? [String: Any] {
                        chunks = [single]
                    } else if let list = json as? [[String: Any]] {
                        chunks = list
                    } else {
                        return false
                    }
                    for chunk in chunks {
                        if let usage = chunk["usageMetadata"] as? [String: Any] {
                            let input = usage["promptTokenCount"] as? Int ?? 0
                            let output = usage["candidatesTokenCount"] as? Int ?? 0
                            continuation.yield(.usage(promptTokens: input, completionTokens: output))
                        }
                        guard let candidates = chunk["candidates"] as? [[String: Any]] else { continue }
                        for candidate in candidates {
                            if let content = candidate["content"] as? [String: Any],
                               let parts = content["parts"] as? [[String: Any]] {
                                for part in parts {
                                    if let text = part["text"] as? String, !text.isEmpty {
                                        if (part["thought"] as? Bool) == true {
                                            continuation.yield(.reasoningDelta(text))
                                        } else {
                                            continuation.yield(.contentDelta(text))
                                        }
                                        emittedAny = true
                                    }
                                    if let call = part["functionCall"] as? [String: Any],
                                       let name = call["name"] as? String {
                                        let argsObject = call["args"] as? [String: Any] ?? [:]
                                        let argsString = (try? JSONSerialization.data(withJSONObject: argsObject))
                                            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                                        let id = "call_\(UUID().uuidString.prefix(8))"
                                        continuation.yield(.toolCallDelta(
                                            index: toolIndex, id: id, name: name, argumentsAppend: argsString))
                                        toolIndex += 1
                                        emittedAny = true
                                    }
                                }
                            }
                            if let reason = candidate["finishReason"] as? String {
                                stopReason = Self.mapFinishReason(reason)
                            }
                        }
                    }
                    return true
                }

                do {
                    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
                        throw BackendError.transport("Invalid Gemini base URL")
                    }
                    let modelPath = request.model.id.hasPrefix("models/")
                        ? request.model.id : "models/\(request.model.id)"
                    var path = components.path
                    while path.hasSuffix("/") { path.removeLast() }
                    components.path = "\(path)/\(modelPath):streamGenerateContent"
                    components.queryItems = [URLQueryItem(name: "alt", value: "sse")]
                    guard let url = components.url else { throw BackendError.transport("Invalid Gemini URL") }
                    var urlRequest = URLRequest(url: url)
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
                        _ = try emitChunks(from: json)
                    } else {
                        for try await line in bytes.lines {
                            if Task.isCancelled { throw BackendError.cancelled }
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            guard trimmed.hasPrefix("data:") else { continue }
                            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            guard !payload.isEmpty, payload != "[DONE]" else { continue }
                            guard let data = payload.data(using: .utf8),
                                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
                            _ = try emitChunks(from: json)
                        }
                    }
                    guard emittedAny else {
                        throw BackendError.decoding("Gemini response produced no chunks")
                    }
                    if !emittedDone {
                        continuation.yield(.done(finishReason: stopReason))
                        emittedDone = true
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
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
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
        let system = request.messages.filter { $0.role == .system }.map(\.content)
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        var toolNamesByID: [String: String] = [:]
        for message in request.messages where message.role == .assistant {
            for call in message.toolCalls { toolNamesByID[call.id] = call.name }
        }
        var contents: [[String: Any]] = []
        func appendParts(role: String, parts: [[String: Any]]) {
            guard !parts.isEmpty else { return }
            if let last = contents.last, (last["role"] as? String) == role,
               var existing = last["parts"] as? [[String: Any]] {
                existing.append(contentsOf: parts)
                contents[contents.count - 1]["parts"] = existing
            } else {
                contents.append(["role": role, "parts": parts])
            }
        }
        for message in request.messages {
            switch message.role {
            case .system:
                continue
            case .user:
                var parts: [[String: Any]] = []
                if !message.content.isEmpty { parts.append(["text": message.content]) }
                for image in message.images {
                    if let comma = image.dataURL.firstIndex(of: ","),
                       let headerRange = image.dataURL.range(of: "data:") {
                        let mediaType = String(image.dataURL[headerRange.upperBound..<comma])
                            .replacingOccurrences(of: ";base64", with: "")
                        let data = String(image.dataURL[image.dataURL.index(after: comma)...])
                        parts.append(["inlineData": ["mimeType": mediaType.isEmpty ? "image/png" : mediaType, "data": data]])
                    }
                }
                appendParts(role: "user", parts: parts)
            case .assistant:
                var parts: [[String: Any]] = []
                if !message.content.isEmpty { parts.append(["text": message.content]) }
                for call in message.toolCalls {
                    let args = (try? JSONSerialization.jsonObject(
                        with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
                    parts.append(["functionCall": ["name": call.name, "args": args]])
                }
                appendParts(role: "model", parts: parts)
            case .tool:
                if message.isWireOnlySystemReminder { continue }
                let id = message.toolCallID ?? ""
                let name = toolNamesByID[id] ?? "tool"
                appendParts(role: "user", parts: [[
                    "functionResponse": [
                        "name": name,
                        "response": ["content": message.content]
                    ]
                ]])
            }
        }
        var body: [String: Any] = ["contents": contents]
        if !system.isEmpty {
            body["systemInstruction"] = ["parts": [["text": system]]]
        }
        if !request.tools.isEmpty {
            let declarations: [[String: Any]] = request.tools.map { tool in
                let parameters = (try? JSONSerialization.jsonObject(
                    with: { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try e.encode(tool.parameters) }())) as? [String: Any] ?? [:]
                return [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": parameters
                ]
            }
            body["tools"] = [["functionDeclarations": declarations]]
        }
        var generationConfig: [String: Any] = [
            "temperature": request.sampling.temperature,
            "topP": request.sampling.topP
        ]
        if let maxTokens = request.sampling.maxTokens, maxTokens > 0 {
            generationConfig["maxOutputTokens"] = maxTokens
        }
        body["generationConfig"] = generationConfig
        return body
    }

    static func mapFinishReason(_ reason: String) -> String {
        switch reason {
        case "STOP": return "stop"
        case "MAX_TOKENS": return "length"
        default: return reason.lowercased()
        }
    }
}
