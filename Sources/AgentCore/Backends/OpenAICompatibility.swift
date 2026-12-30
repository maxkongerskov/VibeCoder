//
//  OpenAICompatibility.swift
//  AgentCore
//
//  Request/response quirks of an OpenAI-compatible endpoint. Modeled on the
//  compatibility settings OpenCode documents, with conservative defaults that
//  preserve AgentCore's existing wire shape.
//

import Foundation

public struct OpenAICompatibility: Sendable, Equatable, Codable {
    /// Body field carrying the output token limit: `max_tokens` or `max_completion_tokens`.
    public var maxTokensField: String
    /// Ask streaming responses for a final usage chunk via `stream_options.include_usage`.
    public var streamUsage: Bool
    /// Assistant-message field used when replaying prior reasoning (e.g. `reasoning_content`).
    /// Nil leaves prior reasoning out of subsequent requests.
    public var reasoningField: String?
    /// Send `reasoningField` on every prior assistant message, as an empty string when
    /// that message has no reasoning.
    public var requireReasoning: Bool
    /// Insert an assistant message between a tool result and the next user message
    /// (some Mistral-family endpoints reject that order).
    public var requireAssistantAfterTool: Bool
    /// Treat a streaming response that ends without `finish_reason` as incomplete.
    public var requireFinishReason: Bool

    public init(
        maxTokensField: String = "max_tokens",
        streamUsage: Bool = true,
        reasoningField: String? = nil,
        requireReasoning: Bool = false,
        requireAssistantAfterTool: Bool = false,
        requireFinishReason: Bool = false
    ) {
        self.maxTokensField = Self.normalizedMaxTokensField(maxTokensField) ?? "max_tokens"
        self.streamUsage = streamUsage
        self.reasoningField = Self.normalizedReasoningField(reasoningField)
        self.requireReasoning = requireReasoning
        self.requireAssistantAfterTool = requireAssistantAfterTool
        self.requireFinishReason = requireFinishReason
    }

    public static let `default` = OpenAICompatibility()

    public static let reservedReasoningFields: Set<String> = [
        "role", "content", "refusal", "tool_calls"
    ]

    public static func normalizedMaxTokensField(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        switch raw {
        case "max_tokens", "max_completion_tokens": return raw
        default: return nil
        }
    }

    public static func normalizedReasoningField(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard raw.count <= 64,
              raw.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
              !reservedReasoningFields.contains(raw.lowercased()) else {
            return nil
        }
        return raw
    }
}
