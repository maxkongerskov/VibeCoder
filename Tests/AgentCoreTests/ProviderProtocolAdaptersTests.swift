import XCTest
@testable import AgentCore

final class ProviderProtocolAdaptersTests: XCTestCase {

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data, [String: String]?))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            do {
                let (code, data, headers) = try handler(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: code,
                    httpVersion: nil, headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        override func stopLoading() {}
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private let model = ModelDescriptor(
        id: "claude-sonnet-4-5", displayName: "Claude", backend: .custom, supportsTools: true)

    private func sampleRequest(modelID: String = "claude-sonnet-4-5") -> ChatRequest {
        let tool = ToolSchema(
            name: "read_file",
            description: "Read a file",
            parameters: .init(properties: [
                "path": .init(type: "string", description: "File path")
            ], required: ["path"]))
        let thinking = ThinkingModelScanner.detect(modelId: modelID).map {
            ThinkingRequestConfig(capability: $0, effort: .high)
        }
        return ChatRequest(
            model: ModelDescriptor(id: modelID, displayName: modelID, backend: .custom, supportsTools: true),
            messages: [
                ChatMessage(role: .system, content: "Be careful."),
                ChatMessage(role: .user, content: "Read hello.txt"),
                ChatMessage(role: .assistant, content: "", toolCalls: [
                    ToolCallInvocation(id: "call_1", name: "read_file", arguments: #"{"path":"hello.txt"}"#)
                ]),
                ChatMessage.toolResult(ToolResult(content: "hello"), callID: "call_1"),
                ChatMessage(role: .assistant, content: "Done.")
            ],
            tools: [tool],
            sampling: SamplingParams(temperature: 0.2, topP: 0.9, maxTokens: 1024),
            thinking: thinking)
    }

    func testAnthropicRequestEncodesSystemToolsToolResultAndThinkingBudget() throws {
        let body = AnthropicBackend.requestBody(sampleRequest())
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-4-5")
        XCTAssertEqual(body["system"] as? String, "Be careful.")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["max_tokens"] as? Int ?? 0) >= 9216, true)
        XCTAssertEqual(body["thinking"] as? [String: AnyHashable], ["type": "enabled", "budget_tokens": 16384])
        let messages = body["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.map { $0["role"] as? String ?? "" }, ["user", "assistant", "user", "assistant"])
        let assistantBlocks = messages[1]["content"] as? [[String: Any]] ?? []
        XCTAssertEqual(assistantBlocks.first?["type"] as? String, "tool_use")
        XCTAssertEqual(assistantBlocks.first?["id"] as? String, "call_1")
        let userToolResult = messages[2]["content"] as? [[String: Any]] ?? []
        XCTAssertEqual(userToolResult.first?["type"] as? String, "tool_result")
        XCTAssertEqual(userToolResult.first?["tool_use_id"] as? String, "call_1")
        let tools = body["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.first?["name"] as? String, "read_file")
        XCTAssertEqual((tools.first?["input_schema"] as? [String: Any])?["type"] as? String, "object")
    }

    func testAnthropicStreamDecodesTextThinkingToolUseUsageAndStopReason() async throws {
        let events = [
            #"{"type":"message_start","message":{"usage":{"input_tokens":10}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"consider"}}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text"}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"#,
            #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file"}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"x\"}"}}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}"#,
            #"{"type":"message_stop"}"#
        ].map { "data: \($0)\n\n" }.joined()
        var headersSeen: [String: String] = [:]
        MockURLProtocol.handler = { req in
            XCTAssertTrue(req.url?.path.hasSuffix("/messages") ?? false)
            headersSeen["key"] = req.value(forHTTPHeaderField: "x-api-key")
            headersSeen["version"] = req.value(forHTTPHeaderField: "anthropic-version")
            return (200, Data(events.utf8), ["Content-Type": "text/event-stream"])
        }
        let backend = AnthropicBackend(
            baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
            apiKey: "test-key",
            session: makeSession())
        var chunks: [ChatChunk] = []
        for try await chunk in backend.stream(request: sampleRequest()) { chunks.append(chunk) }
        XCTAssertEqual(headersSeen["key"], "test-key")
        XCTAssertEqual(headersSeen["version"], "2023-06-01")
        let texts = chunks.compactMap { chunk -> String? in if case .contentDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(texts, ["Hi"])
        let reasoning = chunks.compactMap { chunk -> String? in if case .reasoningDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(reasoning, ["consider"])
        let tool = chunks.compactMap { chunk -> (String?, String?, String?)? in
            if case .toolCallDelta(_, let id, let name, let args) = chunk { return (id, name, args) }
            return nil
        }
        XCTAssertEqual(tool.first?.0 ?? nil, "toolu_1")
        XCTAssertEqual(tool.first?.1 ?? nil, "read_file")
        XCTAssertEqual(tool.last?.2 ?? nil, #"{"path":"x"}"#)
        let usage = chunks.compactMap { chunk -> (Int, Int)? in if case .usage(let p, let c) = chunk { return (p, c) }; return nil }
        XCTAssertEqual(usage.first?.0, 10)
        XCTAssertEqual(usage.first?.1, 5)
        let done = chunks.compactMap { chunk -> String? in if case .done(let r) = chunk { return r }; return nil }
        XCTAssertEqual(done, ["tool_calls"])
    }

    func testGeminiRequestEncodesSystemFunctionResponseAndTools() throws {
        let body = GoogleGeminiBackend.requestBody(sampleRequest(modelID: "gemini-2.5-pro"))
        let contents = body["contents"] as? [[String: Any]] ?? []
        XCTAssertEqual(contents.map { $0["role"] as? String ?? "" }, ["user", "model", "user", "model"])
        let modelParts = contents[1]["parts"] as? [[String: Any]] ?? []
        XCTAssertEqual((modelParts.first?["functionCall"] as? [String: Any])?["name"] as? String, "read_file")
        let toolParts = contents[2]["parts"] as? [[String: Any]] ?? []
        XCTAssertEqual((toolParts.first?["functionResponse"] as? [String: Any])?["name"] as? String, "read_file")
        let system = body["systemInstruction"] as? [String: Any]
        XCTAssertEqual((system?["parts"] as? [[String: Any]])?.first?["text"] as? String, "Be careful.")
        let tools = body["tools"] as? [[String: Any]] ?? []
        let declarations = tools.first?["functionDeclarations"] as? [[String: Any]] ?? []
        XCTAssertEqual(declarations.first?["name"] as? String, "read_file")
    }

    func testGeminiStreamDecodesTextThoughtFunctionCallUsageAndFinish() async throws {
        let payloads = [
            #"{"candidates":[{"content":{"parts":[{"text":"thinking","thought":true},{"text":"Hello"}]} }]}"#,
            #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"read_file","args":{"path":"x"}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":3}}"#
        ].map { "data: \($0)\n\n" }.joined()
        MockURLProtocol.handler = { req in
            XCTAssertTrue(req.url?.absoluteString.contains(":streamGenerateContent") ?? false)
            XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "gem-key")
            return (200, Data(payloads.utf8), ["Content-Type": "text/event-stream"])
        }
        let backend = GoogleGeminiBackend(
            baseURL: URL(string: "http://127.0.0.1:8080/v1beta")!,
            apiKey: "gem-key",
            session: makeSession())
        var chunks: [ChatChunk] = []
        for try await chunk in backend.stream(request: sampleRequest(modelID: "gemini-2.5-pro")) {
            chunks.append(chunk)
        }
        let texts = chunks.compactMap { chunk -> String? in if case .contentDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(texts, ["Hello"])
        let reasoning = chunks.compactMap { chunk -> String? in if case .reasoningDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(reasoning, ["thinking"])
        let tool = chunks.compactMap { chunk -> (String?, String?)? in
            if case .toolCallDelta(_, _, let name, let args) = chunk { return (name, args) }
            return nil
        }
        XCTAssertEqual(tool.first?.0, "read_file")
        XCTAssertEqual(tool.first?.1, #"{"path":"x"}"#)
        let usage = chunks.compactMap { chunk -> (Int, Int)? in if case .usage(let p, let c) = chunk { return (p, c) }; return nil }
        XCTAssertEqual(usage.first?.0, 12)
        XCTAssertEqual(usage.first?.1, 3)
        let done = chunks.compactMap { chunk -> String? in if case .done(let r) = chunk { return r }; return nil }
        XCTAssertEqual(done, ["stop"])
    }
    func testOpenAIResponsesRequestEncodesInstructionsToolsCallsOutputsAndCacheKey() throws {
        let request = ChatRequest(
            model: ModelDescriptor(id: "gpt-5-codex", displayName: "GPT", backend: .custom, supportsTools: true),
            messages: [
                ChatMessage(role: .system, content: "Be careful."),
                ChatMessage(role: .user, content: "Read hello.txt"),
                ChatMessage(role: .assistant, content: "Working", toolCalls: [
                    ToolCallInvocation(id: "call_1", name: "read_file", arguments: #"{"path":"hello.txt"}"#)
                ]),
                ChatMessage.toolResult(ToolResult(content: "hello"), callID: "call_1")
            ],
            tools: [ToolSchema(
                name: "read_file", description: "Read a file",
                parameters: .init(properties: ["path": .init(type: "string", description: "File path")], required: ["path"]))],
            sampling: SamplingParams(temperature: 0.2, topP: 0.9, maxTokens: 1024),
            thinking: ThinkingModelScanner.detect(modelId: "gpt-5-codex").map {
                ThinkingRequestConfig(capability: $0, effort: .high)
            },
            promptCacheKey: "session-cache-1")
        let body = OpenAIResponsesBackend.requestBody(request)
        XCTAssertEqual(body["model"] as? String, "gpt-5-codex")
        XCTAssertEqual(body["instructions"] as? String, "Be careful.")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["max_output_tokens"] as? Int, 1024)
        XCTAssertEqual(body["prompt_cache_key"] as? String, "session-cache-1")
        let input = body["input"] as? [[String: Any]] ?? []
        XCTAssertEqual(input.map { $0["type"] as? String ?? "" }, ["message", "message", "function_call", "function_call_output"])
        XCTAssertEqual(input[3]["call_id"] as? String, "call_1")
        XCTAssertEqual(input[3]["output"] as? String, "hello")
        let tools = body["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.first?["type"] as? String, "function")
        XCTAssertEqual(tools.first?["name"] as? String, "read_file")
        XCTAssertEqual((tools.first?["parameters"] as? [String: Any])?["type"] as? String, "object")
        let reasoning = body["reasoning"] as? [String: String]
        XCTAssertNotNil(reasoning?["effort"])
    }

    func testOpenAIResponsesStreamDecodesTextReasoningToolArgsUsageAndDone() async throws {
        let events = [
            #"{"type":"response.created","response":{"id":"resp_1"}}"#,
            #"{"type":"response.reasoning_summary_text.delta","delta":"think"}"#,
            #"{"type":"response.output_text.delta","delta":"Hi"}"#,
            #"{"type":"response.output_item.added","item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"read_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"path\":"}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"\"x\"}"}"#,
            #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":12,"output_tokens":4}}}"#
        ].map { "data: \($0)\n\n" }.joined()
        MockURLProtocol.handler = { req in
            XCTAssertTrue(req.url?.path.hasSuffix("/responses") ?? false)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer resp-key")
            return (200, Data(events.utf8), ["Content-Type": "text/event-stream"])
        }
        let backend = OpenAIResponsesBackend(
            baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
            apiKey: "resp-key",
            session: makeSession())
        var chunks: [ChatChunk] = []
        for try await chunk in backend.stream(request: sampleRequest(modelID: "gpt-5-codex")) {
            chunks.append(chunk)
        }
        let texts = chunks.compactMap { chunk -> String? in if case .contentDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(texts, ["Hi"])
        let reasoning = chunks.compactMap { chunk -> String? in if case .reasoningDelta(let t) = chunk { return t }; return nil }
        XCTAssertEqual(reasoning, ["think"])
        let toolChunks: [(String?, String?, String?)] = chunks.compactMap { chunk in
            if case .toolCallDelta(_, let id, let name, let args) = chunk { return (id, name, args) }
            return nil
        }
        XCTAssertEqual(toolChunks.first?.0, "call_1")
        XCTAssertEqual(toolChunks.first?.1, "read_file")
        XCTAssertEqual(toolChunks.compactMap(\.2).joined(), #"{"path":"x"}"#)
        let usage = chunks.compactMap { chunk -> (Int, Int)? in if case .usage(let p, let c) = chunk { return (p, c) }; return nil }
        XCTAssertEqual(usage.first?.0, 12)
        XCTAssertEqual(usage.first?.1, 4)
        let done = chunks.compactMap { chunk -> String? in if case .done(let r) = chunk { return r }; return nil }
        XCTAssertEqual(done, ["tool_calls"])
    }

    func testOpenAIResponsesJSONFallbackAndErrorEvent() async throws {
        let full = #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Hello"}]},{"type":"function_call","id":"fc_9","call_id":"call_9","name":"read_file","arguments":"{\"path\":\"y\"}"}],"usage":{"input_tokens":7,"output_tokens":2}}"#
        MockURLProtocol.handler = { _ in
            (200, Data(full.utf8), ["Content-Type": "application/json"])
        }
        let backend = OpenAIResponsesBackend(
            baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
            apiKey: "k",
            session: makeSession())
        var chunks: [ChatChunk] = []
        for try await chunk in backend.stream(request: sampleRequest(modelID: "gpt-5-codex")) { chunks.append(chunk) }
        XCTAssertTrue(chunks.contains { if case .contentDelta(let t) = $0 { return t == "Hello" }; return false })
        let toolId = chunks.compactMap { chunk -> String? in if case .toolCallDelta(_, let id, _, _) = chunk { return id }; return nil }
        let toolName = chunks.compactMap { chunk -> String? in if case .toolCallDelta(_, _, let name, _) = chunk { return name }; return nil }
        let toolArgs = chunks.compactMap { chunk -> String? in if case .toolCallDelta(_, _, _, let args) = chunk { return args }; return nil }
        XCTAssertEqual(toolId, ["call_9"])
        XCTAssertEqual(toolName, ["read_file"])
        XCTAssertEqual(toolArgs.joined(), #"{"path":"y"}"#)
        XCTAssertTrue(chunks.contains { if case .done(let r) = $0 { return r == "tool_calls" }; return false })

        let errorSSE = "data: {\"type\":\"error\",\"error\":{\"message\":\"bad request\"}}\n\n"
        MockURLProtocol.handler = { _ in (200, Data(errorSSE.utf8), ["Content-Type": "text/event-stream"]) }
        do {
            for try await _ in backend.stream(request: sampleRequest(modelID: "gpt-5-codex")) {}
            XCTFail("expected error event to throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("bad request"), "\(error)")
        }
    }

    func testOpenAIResponsesNativeCompactionUsesCompactEndpointAndExtractsSummary() async throws {
        MockURLProtocol.handler = { req in
            XCTAssertTrue(req.url?.path.hasSuffix("/responses/compact") ?? false)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer k")
            var bodyData = req.httpBody ?? Data()
            if bodyData.isEmpty, let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    bodyData.append(buffer, count: n)
                }
            }
            let body = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]
            XCTAssertEqual(body["model"] as? String, "gpt-5-codex")
            XCTAssertEqual(body["stream"] as? Bool, false)
            XCTAssertNil(body["tools"])
            let response = #"{"output":[{"type":"message","content":[{"type":"output_text","text":"FILE: a.txt\nDECISION: keep summary"}]}]}"#
            return (200, Data(response.utf8), ["Content-Type": "application/json"])
        }
        let backend = OpenAIResponsesBackend(
            baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
            apiKey: "k",
            session: makeSession())
        let summary = try await backend.compact(request: sampleRequest(modelID: "gpt-5-codex"))
        XCTAssertEqual(summary, "FILE: a.txt\nDECISION: keep summary")

        let encryptedOnly = #"{"output":[{"type":"reasoning","encrypted_content":"opaque"}]}"#
        XCTAssertNil(OpenAIResponsesBackend.extractCompactionText(
            try JSONSerialization.jsonObject(with: Data(encryptedOnly.utf8))))
        XCTAssertEqual(
            OpenAIResponsesBackend.extractCompactionText(["summary": "native summary"]),
            "native summary")
    }

}
