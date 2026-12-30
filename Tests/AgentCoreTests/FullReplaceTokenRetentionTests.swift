import XCTest
@testable import AgentCore

final class FullReplaceTokenRetentionTests: XCTestCase {

    private func message(_ role: ChatMessage.Role, _ chars: Int, id: UUID = UUID()) -> ChatMessage {
        ChatMessage(id: id, role: role, content: String(repeating: "x", count: chars))
    }

    func testSafeCutIndexRetainsRecentMessagesWithinTokenBudget() {
        // Each 400-char message is ~100 tokens; keepRecentTokens 250 should keep ~2-3 recent.
        let messages = (0..<8).map { index in
            message(index % 2 == 0 ? .user : .assistant, 400)
        }
        let cut = FullReplaceCompactor.safeCutIndex(messages, keepRecentTokens: 250)
        XCTAssertGreaterThan(cut, 0)
        XCTAssertLessThan(cut, messages.count)
        XCTAssertLessThanOrEqual(messages.count - cut, 3)
        let kept = ChatLoop.estimateTotalTokens(systemPromptTokens: 0, messages: Array(messages[cut...]))
        XCTAssertLessThanOrEqual(kept, 350)
    }

    func testSafeCutIndexNeverStartsKeptSuffixOnToolResult() {
        let call = ToolCallInvocation(id: "c1", name: "read_file", arguments: "{}")
        let messages: [ChatMessage] = [
            message(.user, 100),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage.toolResult(ToolResult(content: String(repeating: "t", count: 400), isError: false), callID: "c1"),
            message(.user, 100),
            message(.assistant, 100)
        ]
        let cut = FullReplaceCompactor.safeCutIndex(messages, keepRecentTokens: 80)
        XCTAssertNotEqual(messages[cut].role, .tool)
        XCTAssertGreaterThan(cut, 0)
    }

    func testCompactUsesSummarizerAndKeepsRecentTokenBudget() async {
        struct FixedSummarizer: HistorySummarizing {
            func summarize(messages: [ChatMessage], systemHint: String) async throws -> String {
                "1. Primary Request and Intent:\n   Summarized \(messages.count) older turns"
            }
        }
        let messages = (0..<10).map { index in
            message(index % 2 == 0 ? .user : .assistant, 400)
        }
        let result = await FullReplaceCompactor.compact(
            messages,
            systemPromptTokens: 0,
            budgetTokens: 0,
            keepRecent: 6,
            keepRecentTokens: 250,
            summarizer: FixedSummarizer())
        XCTAssertGreaterThan(result.droppedCount, 0)
        XCTAssertTrue(result.summary.contains("Summarized"))
        let kept = ChatLoop.estimateTotalTokens(
            systemPromptTokens: 0,
            messages: Array(result.messages.dropFirst()))
        XCTAssertLessThanOrEqual(kept, 350)
        XCTAssertTrue(result.messages.first?.content.contains("[Compacted") == false)
    }

    func testShortHistoryFallsBackToMessageCountRetention() async {
        let messages = (0..<10).map { index in
            message(index % 2 == 0 ? .user : .assistant, 40)
        }
        let cut = FullReplaceCompactor.safeCutIndex(messages, keepRecent: 6, keepRecentTokens: 15_000)
        XCTAssertEqual(cut, 4)
    }
}
