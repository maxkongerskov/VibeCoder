//
//  CompactionRestoration.swift
//  AgentCore — Compaction
//
//  G4 — post-compaction restoration package (campaign
//  HANDOFF/claude-parity-2026-12-11, spec specs/G4-compaction.md §4;
//  CC wire truth: QA log S14).
//
//  After a PERSISTED compaction rewrite, Claude Code re-injects a package
//  so the model can re-ground without re-reading everything: recently-used
//  files (re-read from disk), invoked skills, skill listing, environment
//  snapshot, model identity, and a tools-used carry. This builder produces
//  that package as text; the loop rides it on the established
//  `pendingNudges` → system-prompt channel (the same channel the existing
//  `SystemReminder.postCompactRefresh` uses — VC has no in-loop attachment
//  channel; ContextAttachment machinery is App-layer only).
//
//  Deviations from CC (documented in docs/parity-wip/compact.md):
//  - Text package via nudges, not wire attachments.
//  - Tools-used carry rides the package, not the summary carrier message.
//  - Skill listing / project instructions reuse the existing refresh
//    components (superset of CC's skill_listing attachment).
//

import Foundation

public enum CompactionRestoration {

    /// What the loop knows at compaction time; registries (recent files,
    /// invoked skills) are read fresh at build time.
    public struct Request: Sendable {
        public var conversationId: UUID
        public var projectRoot: URL?
        public var worktreeRoot: URL?
        public var modelId: String?
        /// Tool names used before the compaction (CC
        /// `<tools-used-before-summary>` carry).
        public var toolsUsed: [String]

        public init(conversationId: UUID,
                    projectRoot: URL? = nil,
                    worktreeRoot: URL? = nil,
                    modelId: String? = nil,
                    toolsUsed: [String] = []) {
            self.conversationId = conversationId
            self.projectRoot = projectRoot
            self.worktreeRoot = worktreeRoot
            self.modelId = modelId
            self.toolsUsed = toolsUsed
        }
    }

    /// Matches ContextAttachmentFormatter.defaultMaxBytesPerFile — restored
    /// files stay within the same per-file budget as @-mentions.
    public static let defaultMaxFiles = 5
    public static let defaultMaxBytesPerFile = 32_768
    public static let defaultMaxInvokedSkills = 3

    /// Build the package. Returns nil when there is nothing to re-inject
    /// (caller then falls back to the plain post-compact refresh).
    public static func build(
        _ request: Request,
        skillIndex: String? = nil,
        projectInstructions: String? = nil,
        maxFiles: Int = defaultMaxFiles,
        maxBytesPerFile: Int = defaultMaxBytesPerFile,
        maxInvokedSkills: Int = defaultMaxInvokedSkills
    ) async -> String? {
        let recentFiles = await SessionReadTracker.shared.recentPaths(
            conversationID: request.conversationId, limit: maxFiles)
        let invokedSkills = await SkillToolGate.shared.invokedSkillNames(
            conversationID: request.conversationId)

        var sections: [String] = []

        // 1. Tools-used carry (CC <tools-used-before-summary>).
        let tools = orderedUnique(request.toolsUsed)
        if !tools.isEmpty {
            sections.append("""
            <system-reminder><tools-used-before-summary>\(tools.joined(separator: ", "))</tools-used-before-summary>
            The tools used before compaction are listed above. The earlier transcript was summarized — continue with the same tools and conventions; do not re-litigate settled decisions.
            </system-reminder>
            """)
        }

        // 2. Recently-used files, re-read from disk (CC file attachments).
        var fileBlocks: [String] = []
        for path in recentFiles {
            guard let data = FileManager.default.contents(atPath: path),
                  data.count <= maxBytesPerFile,
                  let text = String(data: data, encoding: .utf8) else { continue }
            fileBlocks.append("[Restored file] \(path)\n\(text)")
        }
        if !fileBlocks.isEmpty {
            sections.append("""
            <system-reminder>Recent files were re-read automatically after compaction. Treat these as the current state rather than re-reading them:

            \(fileBlocks.joined(separator: "\n\n"))
            </system-reminder>
            """)
        }

        // 3. Invoked skills, re-resolved (CC invoked_skills). Unknown names
        //    (removed from disk since invocation) are skipped silently.
        var skillBlocks: [String] = []
        for name in invokedSkills.suffix(maxInvokedSkills) {
            if let skill = SkillDiscovery.byName(name,
                                                 projectRoot: request.projectRoot,
                                                 worktreeRoot: request.worktreeRoot) {
                skillBlocks.append(SkillDiscovery.formatSkillMessage(skill, args: nil))
            }
        }
        if !skillBlocks.isEmpty {
            sections.append("""
            <system-reminder>The following skills were invoked EARLIER in this session and are re-injected after compaction:

            \(skillBlocks.joined(separator: "\n\n"))
            </system-reminder>
            """)
        }

        // 4. Environment + model identity (CC environment/model attachments).
        var env: [String] = []
        if let root = request.worktreeRoot ?? request.projectRoot {
            env.append("workingDirectory=\(root.path)")
            env.append("isWorktree=\(request.worktreeRoot != nil)")
            env.append("isGitRepo=\(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path))")
        }
        if let modelId = request.modelId { env.append("model=\(modelId)") }
        if !env.isEmpty {
            sections.append("<system-reminder>Environment: \(env.joined(separator: " · "))</system-reminder>")
        }

        // 5. Skill listing + project instructions (existing refresh components).
        let skills = skillIndex ?? SkillDiscovery.indexBlock(
            projectRoot: request.projectRoot,
            worktreeRoot: request.worktreeRoot)
        let instructions = projectInstructions
            ?? ChatLoop.loadProjectInstructions(projectRoot: request.projectRoot)
        if let body = ChatLoop.postCompactRefreshBody(
            skillIndex: skills, projectInstructions: instructions) {
            sections.append(body)
        }

        guard !sections.isEmpty else { return nil }
        let header = """
        # System reminder — post-compaction restoration
        Conversation history was compacted. Re-ground using the package below before continuing. It reflects state at compaction time; do not fabricate content that was dropped — if a detail matters and is not in the package, re-read the file or re-run the command.
        """
        return header + "\n\n" + sections.joined(separator: "\n\n")
    }

    private static func orderedUnique(_ names: [String]) -> [String] {
        var seen: [String] = []
        for name in names where !name.isEmpty && !seen.contains(name) {
            seen.append(name)
        }
        return seen
    }
}