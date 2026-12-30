import XCTest
@testable import AgentCore

final class OpenAICompatibilityTests: XCTestCase {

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

    private func makeClient(compatibility: OpenAICompatibility) -> OpenAICompatibleClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return OpenAICompatibleClient(
            config: .init(
                baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
                compatibility: compatibility),
            session: URLSession(configuration: config))
    }

    private func encodeBody(_ body: ChatCompletionRequestBody) throws -> [String: Any] {
        let data = try JSONEncoder().encode(body)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    func testMaxTokensFieldAndStreamUsageAreConfigurable() throws {
        var body = ChatCompletionRequestBody(
            model: "m",
            messages: [.init(role: "user", content: "hi")],
            sampling: .coder,
            stream: true)
        body.maxTokensField = "max_completion_tokens"
        body.includeStreamUsage = false
        let json = try encodeBody(body)
        XCTAssertEqual(json["max_completion_tokens"] as? Int, body.maxTokens)
        XCTAssertNil(json["max_tokens"])
        XCTAssertNil(json["stream_options"])
    }

    func testReasoningFieldReplaysPriorReasoningAndRequiresItWhenAsked() throws {
        let compatibility = OpenAICompatibility(
            reasoningField: "reasoning_content",
            requireReasoning: true)
        let messages: [ChatMessage] = [
            ChatMessage(role: .user, content: "start"),
            ChatMessage(role: .assistant, content: "one", reasoningContent: "plan"),
            ChatMessage(role: .user, content: "more"),
            ChatMessage(role: .assistant, content: "two")
        ]
        let wire = ChatCompletionRequestBody.assembledWireMessages(
            from: messages,
            compatibility: compatibility)
        let data = try JSONEncoder().encode(wire)
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        XCTAssertEqual(rows[1]["reasoning_content"] as? String, "plan")
        XCTAssertEqual(rows[3]["reasoning_content"] as? String, "")
    }

    func testRequireAssistantAfterToolInsertsAssistantBetweenToolAndUser() {
        let call = ToolCallInvocation(id: "call_1", name: "read_file", arguments: "{}")
        let messages: [ChatMessage] = [
            ChatMessage(role: .user, content: "read"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage.toolResult(ToolResult(content: "ok", isError: false), callID: "call_1"),
            ChatMessage(role: .user, content: "next")
        ]
        let compatibility = OpenAICompatibility(requireAssistantAfterTool: true)
        let wire = ChatCompletionRequestBody.assembledWireMessages(
            from: messages,
            compatibility: compatibility)
        XCTAssertEqual(wire.map(\.role), ["user", "assistant", "tool", "assistant", "user"])
    }

    func testStreamRecognizesReasoningAndReasoningTextAliases() async throws {
        let chunk1 = #"{"choices":[{"delta":{"reasoning":"first"}}]}"#
        let chunk2 = #"{"choices":[{"delta":{"reasoning_text":" second"}}]}"#
        let sse = "data: \(chunk1)\n\ndata: \(chunk2)\n\ndata: [DONE]\n\n"
        MockURLProtocol.handler = { _ in
            (200, Data(sse.utf8), ["Content-Type": "text/event-stream"])
        }
        let client = makeClient(compatibility: .default)
        let body = ChatCompletionRequestBody(
            model: "m",
            messages: [.init(role: "user", content: "hi")],
            sampling: .coder)
        var reasoning = ""
        for try await chunk in await client.streamChatCompletion(streamID: UUID(), body: body) {
            if case .reasoningDelta(let text) = chunk { reasoning += text }
        }
        XCTAssertEqual(reasoning, "first second")
    }

    func testRequireFinishReasonRejectsStreamWithoutFinishReason() async {
        let sse = #"data: {"choices":[{"delta":{"content":"partial"}}]}"# + "\n\ndata: [DONE]\n\n"
        MockURLProtocol.handler = { _ in
            (200, Data(sse.utf8), ["Content-Type": "text/event-stream"])
        }
        let client = makeClient(compatibility: OpenAICompatibility(requireFinishReason: true))
        let body = ChatCompletionRequestBody(
            model: "m",
            messages: [.init(role: "user", content: "hi")],
            sampling: .coder)
        do {
            for try await _ in await client.streamChatCompletion(streamID: UUID(), body: body) {}
            XCTFail("expected incomplete stream to throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("finish_reason"), "\(error)")
        }
    }

    func testCompatibilityValidationRejectsReservedFieldsAndUnknownTokenFields() {
        let compat = OpenAICompatibility(
            maxTokensField: "bogus",
            reasoningField: "tool_calls")
        XCTAssertEqual(compat.maxTokensField, "max_tokens")
        XCTAssertNil(compat.reasoningField)
        XCTAssertEqual(OpenAICompatibility.normalizedReasoningField("reasoning_text"), "reasoning_text")
        XCTAssertNil(OpenAICompatibility.normalizedReasoningField("bad-key"))
    }
}
