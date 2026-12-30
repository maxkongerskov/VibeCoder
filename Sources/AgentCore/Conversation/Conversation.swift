//
//  Conversation.swift
//
//  Persisted shape of a chat. The original AgentOS stored one JSON file
//  per conversation under Application Support — we keep that format
//  (decode-compatible) so users can migrate without data loss.
//
//  All fields use `decodeIfPresent` + default fallbacks. Adding a new
//  field never wipes existing state.
//

import Foundation


/// Persisted sticky @-context pin (file/folder/symbol). Re-injected each turn.
public struct StickyContextPinRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// "file" | "folder" | "symbol"
    public var kind: String
    public var path: String
    public var displayName: String
    public var symbolName: String?
    public var byteSize: Int?

    public init(id: UUID = UUID(),
                kind: String,
                path: String,
                displayName: String,
                symbolName: String? = nil,
                byteSize: Int? = nil) {
        self.id = id
        self.kind = kind
        self.path = path
        self.displayName = displayName
        self.symbolName = symbolName
        self.byteSize = byteSize
    }
}

public struct Conversation: Codable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var messages: [ChatMessage]

    /// The model selected at conversation creation. May be changed mid-
    /// conversation; we don't rewrite history when that happens.
    public var modelID: String?

    /// Optional path bound to this conversation. When set, MEMORY.md /
    /// DECISIONS.md auto-inject from this folder. nil means "untethered".
    public var projectRoot: URL?

    /// Worktree branch name when worktree mode is on; nil otherwise.
    public var worktreeBranch: String?

    /// User chose the escape hatch: edit the main checkout, do not
    /// auto-create an `agentcore/<shortId>` worktree. Missing in old
    /// JSON → `false` (daily-driver isolation, not silent main edits).
    public var worktreeOptOut: Bool

    /// Per-conversation override of the system prompt. nil falls through
    /// to project → global.
    public var systemPromptOverride: String?

    /// Per-conversation override of sampling params. nil falls through
    /// to project → global → catalog-recommended.
    public var samplingOverride: SamplingParams?

    /// Tools unlocked by `tool_search` during this conversation. Persists
    /// so we don't re-search across restarts.
    public var unlockedDeferredTools: [String]

    /// Floats this conversation to the top of the sidebar Recents list,
    /// above non-pinned chats. Pinned-among-pinned order falls back to
    /// `updatedAt` desc. Toggled via the sidebar context menu's "Pin"
    /// / "Unpin" item.
    public var pinned: Bool

    /// Hides this conversation from the sidebar Recents list. Stays on
    /// disk and remains accessible from the Tasks landing page (when
    /// that ships). Toggled via the sidebar context menu's "Archive"
    /// item — there's no UI yet to unarchive (lands with the Tasks
    /// view's All/Archived filters).
    public var archived: Bool

    /// Two-model mode: the orchestrator's execution plan ("brief") for a
    /// turn, keyed by the UUID string of the USER message that triggered
    /// it. Stored alongside the transcript (NOT inside `messages`, so the
    /// agent loop never re-injects it) purely so the UI can show what the
    /// orchestrator handed to the worker — collapsible in the chat. Empty
    /// for single-model conversations.
    public var orchestratorBriefs: [String: String]

    /// User override for artifact rail visibility. `nil` = auto (open on mutating tools).
    public var railUserPreference: Bool?

    /// Legacy attached skill IDs (skills feature removed). Kept so older
    /// conversation JSON still decodes; never injected into prompts.
    public var attachedSkillIds: [UUID]

    /// Sticky @ pins re-injected each turn until dismissed (survive reload).
    public var stickyContextPins: [StickyContextPinRecord]

    /// Absolute paths `read_file` recorded this conversation. Persisted so
    /// read-before-edit survives process restart (SessionReadTracker is
    /// otherwise in-memory only).
    public var sessionReadPaths: Set<String>

    /// G4: set by manual /compact (App layer, persisted rewrite between
    /// turns) so the next loop turn re-injects the post-compaction
    /// restoration package (recent files, invoked skills, tools-used
    /// carry). Cleared by the loop when consumed; additive Codable,
    /// default false.
    public var pendingPostCompactRestoration: Bool

    /// Compaction boundary marker: the UUID of the first message in the
    /// "active" (post-compaction) set. Messages before this are preserved
    /// in the UI but excluded from model context. nil = no compaction yet.
    /// Set by manual /compact; additive Codable, default nil.
    public var compactionBoundaryMessageId: UUID?

    /// Structured verification record (evidence, revisions, pending checks).
    /// Additive Codable: older conversations decode nil and start a fresh ledger.
    public var verification: VerificationState?

    public init(id: UUID = UUID(),
                title: String = "New conversation",
                createdAt: Date = Date(),
                updatedAt: Date = Date(),
                messages: [ChatMessage] = [],
                modelID: String? = nil,
                projectRoot: URL? = nil,
                worktreeBranch: String? = nil,
                worktreeOptOut: Bool = false,
                systemPromptOverride: String? = nil,
                samplingOverride: SamplingParams? = nil,
                unlockedDeferredTools: [String] = [],
                pinned: Bool = false,
                archived: Bool = false,
                orchestratorBriefs: [String: String] = [:],
                railUserPreference: Bool? = nil,
                attachedSkillIds: [UUID] = [],
                stickyContextPins: [StickyContextPinRecord] = [],
                sessionReadPaths: Set<String> = [],
                pendingPostCompactRestoration: Bool = false,
                compactionBoundaryMessageId: UUID? = nil,
                verification: VerificationState? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.modelID = modelID
        self.projectRoot = projectRoot
        self.worktreeBranch = worktreeBranch
        self.worktreeOptOut = worktreeOptOut
        self.systemPromptOverride = systemPromptOverride
        self.samplingOverride = samplingOverride
        self.unlockedDeferredTools = unlockedDeferredTools
        self.pinned = pinned
        self.archived = archived
        self.orchestratorBriefs = orchestratorBriefs
        self.railUserPreference = railUserPreference
        self.attachedSkillIds = attachedSkillIds
        self.stickyContextPins = stickyContextPins
        self.sessionReadPaths = sessionReadPaths
        self.pendingPostCompactRestoration = pendingPostCompactRestoration
        self.compactionBoundaryMessageId = compactionBoundaryMessageId
        self.verification = verification
    }

    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, messages, modelID, projectRoot,
             worktreeBranch, worktreeOptOut, systemPromptOverride,
             samplingOverride, unlockedDeferredTools,
             pinned, archived, orchestratorBriefs, railUserPreference,
             attachedSkillIds, stickyContextPins, sessionReadPaths,
             pendingPostCompactRestoration, compactionBoundaryMessageId, verification
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "New conversation"
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.messages = try c.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        self.modelID = try c.decodeIfPresent(String.self, forKey: .modelID)
        self.projectRoot = try c.decodeIfPresent(URL.self, forKey: .projectRoot)
        self.worktreeBranch = try c.decodeIfPresent(String.self, forKey: .worktreeBranch)
        self.worktreeOptOut = try c.decodeIfPresent(Bool.self, forKey: .worktreeOptOut) ?? false
        // pinnedSkills was removed in the Notes pivot. Older conversation
        // JSON files on disk may still have the key; we intentionally don't
        // decode it (Codable silently ignores unknown keys), so they load
        // fine and the field is dropped on next save.
        self.systemPromptOverride = try c.decodeIfPresent(String.self, forKey: .systemPromptOverride)
        self.samplingOverride = try c.decodeIfPresent(SamplingParams.self, forKey: .samplingOverride)
        self.unlockedDeferredTools = try c.decodeIfPresent([String].self, forKey: .unlockedDeferredTools) ?? []
        self.pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        self.archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        self.orchestratorBriefs = try c.decodeIfPresent([String: String].self, forKey: .orchestratorBriefs) ?? [:]
        self.railUserPreference = try c.decodeIfPresent(Bool.self, forKey: .railUserPreference)
        self.attachedSkillIds = try c.decodeIfPresent([UUID].self, forKey: .attachedSkillIds) ?? []
        self.stickyContextPins = try c.decodeIfPresent([StickyContextPinRecord].self, forKey: .stickyContextPins) ?? []
        self.sessionReadPaths = try c.decodeIfPresent(Set<String>.self, forKey: .sessionReadPaths) ?? []
        self.pendingPostCompactRestoration = try c.decodeIfPresent(Bool.self, forKey: .pendingPostCompactRestoration) ?? false
        self.compactionBoundaryMessageId = try c.decodeIfPresent(UUID.self, forKey: .compactionBoundaryMessageId)
        self.verification = try c.decodeIfPresent(VerificationState.self, forKey: .verification)
    }

    /// Returns the "active" messages for model context: from the compaction
    /// boundary onward. When no boundary is set, returns all messages.
    /// Messages before the boundary remain visible in the UI but are excluded
    /// from model context after manual /compact.
    public var activeMessages: [ChatMessage] {
        guard let boundaryID = compactionBoundaryMessageId,
              let boundaryIndex = messages.firstIndex(where: { $0.id == boundaryID }) else {
            return messages
        }
        return Array(messages[boundaryIndex...])
    }

    /// Applies the result of a manual `/compact` while keeping every
    /// pre-compact message visible in the UI.
    ///
    /// `compacted` is `SemanticCompactor.compact` output. Depending on the
    /// path it is either `[fresh summary] + kept original suffix` (summary
    /// path — the summary has a NEW id) or ID-preserving elided originals
    /// (elision fallback). The boundary is pinned to the first compacted
    /// message whose identity exists in the original transcript; without
    /// this identity check the fresh summary id is never found and the
    /// boundary falls to the end, leaving `activeMessages` as just the
    /// summary marker (silently dropping every kept recent turn).
    /// Returns the inserted summary-boundary message.
    @discardableResult
    public mutating func applyManualCompactionBoundary(
        compacted: [ChatMessage],
        summaryText: String
    ) -> ChatMessage {
        let summaryMessage = ChatMessage(
            role: .system,
            content: "[Compacted: \(summaryText)]")
        let originalIDs = Set(messages.map(\.id))
        if let firstKeptID = compacted.first(where: { originalIDs.contains($0.id) })?.id,
           let boundaryIndex = messages.firstIndex(where: { $0.id == firstKeptID }) {
            messages.insert(summaryMessage, at: boundaryIndex)
        } else {
            // Compactor kept no original message (e.g. summary-only result).
            messages.append(summaryMessage)
        }
        compactionBoundaryMessageId = summaryMessage.id
        return summaryMessage
    }

    /// The on-disk path of the worktree associated with this conversation,
    /// derived deterministically from `projectRoot` + the suffix of
    /// `worktreeBranch`. Returns `nil` when worktree mode is off or
    /// either piece is missing.
    ///
    /// Convention matches `WorktreeService.createOrReuseWorktree`:
    ///   * branch = "agentcore/<shortid>"
    ///   * path   = "<projectFolder>-agentcore-<shortid>"
    public var worktreeRootURL: URL? {
        guard let project = projectRoot,
              let branch = worktreeBranch,
              !branch.isEmpty else { return nil }
        // Branch may carry an "agentcore/" prefix; strip it to get the
        // shortid. If the prefix is missing we fall back to the whole
        // branch — keeps the helper robust against renamed conventions.
        let shortid: String = {
            if let slash = branch.firstIndex(of: "/") {
                return String(branch[branch.index(after: slash)...])
            }
            return branch
        }()
        let trimmedProject = project.path.hasSuffix("/")
            ? String(project.path.dropLast())
            : project.path
        return URL(fileURLWithPath: "\(trimmedProject)-agentcore-\(shortid)")
    }
}

public struct ChatMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let role: Role
    public var content: String
    /// Optional reasoning / thinking stream persisted for transcript replay.
    public var reasoningContent: String?
    public var toolCalls: [ToolCallInvocation]
    public var toolCallID: String?     // when role == .tool, the call we satisfied
    public var timestamp: Date
    /// Wall-clock seconds the agent spent on this turn (user send → finish).
    /// Set on the final assistant message of a run for "Worked for Ns" UI.
    /// Optional for back-compat with older conversation JSON.
    public var workDurationSeconds: Int?
    /// Wall-clock seconds spent in the thinking/reasoning channel for this
    /// assistant message (first thinking token → message finalize).
    /// Drives accurate "Thought for Ns" in history; optional for back-compat.
    public var thinkingDurationSeconds: Int?
    /// Vision image parts for this message (user turns). Empty for text-only.
    /// Encoded on the wire as OpenAI-style `image_url` content parts.
    public var images: [ChatImagePayload]

    public enum Role: String, Codable, Sendable, Equatable {
        case system, user, assistant, tool
    }

    enum CodingKeys: String, CodingKey {
        case id, role, content, reasoningContent, toolCalls, toolCallID, timestamp
        case workDurationSeconds, thinkingDurationSeconds, images
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        if let rawRole = try c.decodeIfPresent(String.self, forKey: .role) {
            role = Role(rawValue: rawRole) ?? .assistant
        } else {
            role = .assistant
        }
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        reasoningContent = try c.decodeIfPresent(String.self, forKey: .reasoningContent)
        toolCalls = try c.decodeIfPresent([ToolCallInvocation].self, forKey: .toolCalls) ?? []
        toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        workDurationSeconds = try c.decodeIfPresent(Int.self, forKey: .workDurationSeconds)
        thinkingDurationSeconds = try c.decodeIfPresent(Int.self, forKey: .thinkingDurationSeconds)
        images = try c.decodeIfPresent([ChatImagePayload].self, forKey: .images) ?? []
    }

    /// Tool-role message for one invocation, including any vision parts.
    public static func toolResult(_ result: ToolResult, callID: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: result.content,
            toolCallID: callID,
            images: result.images
        )
    }

    public init(id: UUID = UUID(),
                role: Role,
                content: String,
                reasoningContent: String? = nil,
                toolCalls: [ToolCallInvocation] = [],
                toolCallID: String? = nil,
                timestamp: Date = Date(),
                workDurationSeconds: Int? = nil,
                thinkingDurationSeconds: Int? = nil,
                images: [ChatImagePayload] = []) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.timestamp = timestamp
        self.workDurationSeconds = workDurationSeconds
        self.thinkingDurationSeconds = thinkingDurationSeconds
        self.images = images
    }

    /// User-role BuildGuard / AutoVerify / memory / interjection injections.
    public var isWireOnlySystemReminder: Bool {
        role == .user && SystemReminder.isWireOnly(content)
    }

    /// Whether this message should appear as a chat bubble.
    public var appearsInTranscript: Bool {
        switch role {
        case .system, .tool:
            return false
        case .assistant:
            return true
        case .user:
            return !isWireOnlySystemReminder
        }
    }
}

extension Array where Element == ChatMessage {
    /// Last real user prompt, skipping harness system-reminder rows.
    public func lastVisibleUserIndex() -> Int? {
        lastIndex { $0.role == .user && !$0.isWireOnlySystemReminder }
    }
}

public struct ToolCallInvocation: Codable, Identifiable, Sendable, Equatable {
    public let id: String              // stable across streaming chunks
    public let name: String
    public let arguments: String       // JSON string as the model emitted it
    public init(id: String, name: String, arguments: String) {
        self.id = id; self.name = name; self.arguments = arguments
    }
}

public struct SamplingParams: Codable, Sendable, Equatable {
    public var temperature: Double
    public var topP: Double
    public var topK: Int
    public var repeatPenalty: Double
    public var maxTokens: Int?

    public init(temperature: Double = 0.7,
                topP: Double = 0.95,
                topK: Int = 40,
                repeatPenalty: Double = 1.10,
                maxTokens: Int? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.repeatPenalty = repeatPenalty
        self.maxTokens = maxTokens
    }

    /// Defaults tuned for code generation: lower temperature, less
    /// creative top-p. Used by the "Coder" workflow preset.
    public static let coder = SamplingParams(temperature: 0.3, topP: 0.95, topK: 40, repeatPenalty: 1.05)

    // MARK: - Model-class presets

    /// Small models (≤7B). Higher temperature to compensate for lower
    /// capacity; tighter repeat penalty to reduce looping.
    public static let small = SamplingParams(temperature: 0.4, topP: 0.95, topK: 40, repeatPenalty: 1.10)

    /// Mid-size models (8B–20B). Balanced defaults.
    public static let medium = SamplingParams(temperature: 0.3, topP: 0.95, topK: 40, repeatPenalty: 1.05)

    /// Large models (21B+). Lower temperature — big models are precise
    /// enough that extra randomness hurts more than it helps.
    public static let large = SamplingParams(temperature: 0.2, topP: 0.95, topK: 40, repeatPenalty: 1.05)

    /// Pick the right preset for a model given its parameter count.
    /// Falls back to `.medium` when the count is unknown (0).
    public static func preset(forParameterCountB count: Double) -> SamplingParams {
        switch count {
        case ..<8:   return count == 0 ? .medium : .small
        case 8..<21: return .medium
        default:     return .large
        }
    }
}
