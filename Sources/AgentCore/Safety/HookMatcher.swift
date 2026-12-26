//
//  HookMatcher.swift
//  AgentCore — Safety
//
//  Shared hook-matcher grammar (G1, campaign HANDOFF/claude-parity-2026-12-11,
//  spec specs/G1-hooks.md §2). CC 2.1.341 hook matchers use permission-rule
//  syntax: bare tool names, `Tool(pattern)` (e.g. `Bash(git *)`), and the
//  list forms VC configs already use (`a|b`, `a,b`).
//
//  VC's existing `HookDispatcher.matcherMatches` handles bare names, lists,
//  and raw regex — but a `Tool(pattern)` matcher falls through to its
//  unanchored-regex path, where `(` opens a capture group and the pattern
//  silently misbehaves. This module adds the CC rule-syntax layer; pattern
//  semantics delegate to `PermissionRuleMatch.commandMatches` so there is ONE
//  wildcard/prefix implementation shared with G3 authorization rules (CC
//  shares its matcher between hooks and permissions for exactly this reason).
//
//  Matcher detection: strings containing balanced parentheses are rule-syntax
//  and route here exclusively; everything else keeps the legacy
//  matcherMatches behavior untouched (zero-regression layering).
//

import Foundation

public struct HookMatcherRule: Sendable, Equatable {

    /// nil toolName = any tool. nil pattern = no payload filter.
    public let toolName: String?
    public let pattern: String?

    public init(toolName: String?, pattern: String?) {
        self.toolName = toolName
        self.pattern = pattern
    }

    // MARK: - Parsing

    /// Parse one matcher string into rules.
    /// - nil / empty / `"*"` → a single wildcard rule (matches everything)
    /// - `a|b`, `a,b` → split on top-level separators (parentheses protected),
    ///   each part parsed as below
    /// - `Tool(pattern)` → tool + pattern (CC syntax; CC names like `Bash`
    ///   map to VC tools via `PermissionRuleMatch.toolNamesMatch` aliases)
    /// - bare token → tool name only
    public static func parse(_ matcher: String?) -> [HookMatcherRule] {
        guard let raw = matcher?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw != "*" else {
            return [HookMatcherRule(toolName: nil, pattern: nil)]
        }
        let parts = splitTopLevel(raw)
        guard !parts.isEmpty else {
            return [HookMatcherRule(toolName: nil, pattern: nil)]
        }
        return parts.map(parsePart)
    }

    /// True when the matcher string uses CC `Tool(pattern)` rule syntax
    /// (balanced parentheses) — the signal to route through this module
    /// instead of the legacy matcherMatches path.
    public static func isRuleSyntax(_ matcher: String?) -> Bool {
        guard let m = matcher else { return false }
        guard m.contains("("), m.contains(")") else { return false }
        // Balanced: no unmatched ')' before '(' etc. — simple count check.
        var depth = 0
        for ch in m {
            if ch == "(" { depth += 1 }
            else if ch == ")" {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        return depth == 0
    }

    private static func splitTopLevel(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for ch in raw {
            switch ch {
            case "(":
                depth += 1
                current.append(ch)
            case ")":
                if depth > 0 { depth -= 1 }
                current.append(ch)
            case "|", ",":
                if depth == 0 {
                    parts.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            default:
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parsePart(_ part: String) -> HookMatcherRule {
        guard let open = part.firstIndex(of: "(") else {
            return HookMatcherRule(toolName: part, pattern: nil)
        }
        let name = String(part[part.startIndex..<open])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var inner = String(part[part.index(after: open)...])
        if inner.hasSuffix(")") { inner = String(inner.dropLast()) }
        let pattern = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            return HookMatcherRule(toolName: nil,
                                   pattern: pattern.isEmpty ? nil : pattern)
        }
        return HookMatcherRule(toolName: name,
                               pattern: pattern.isEmpty ? nil : pattern)
    }

    // MARK: - Matching

    /// Does this rule match the fired tool and (when a pattern is present)
    /// the payload? Pattern matching runs through
    /// `PermissionRuleMatch.commandMatches`, which handles `:*` markers,
    /// `*` wildcards, and shell-segment splitting (every segment of
    /// `git status && npm install` is a candidate subject — same posture as
    /// authorization allow rules).
    ///
    /// Fail-closed: a rule WITH a pattern never matches when payload is nil
    /// (there is nothing to filter on). A rule naming a tool never matches
    /// when the event has no tool subject.
    public func matches(toolName invokedTool: String?, payload: String?) -> Bool {
        if let toolName {
            guard let invokedTool else { return false }
            guard PermissionRuleMatch.toolNamesMatch(toolName, invokedTool) else {
                return false
            }
        }
        if let pattern {
            guard let payload else { return false }
            return PermissionRuleMatch.commandMatches(
                Self.commandSubject(fromPayload: payload), ruleContent: pattern)
        }
        return true
    }

    /// Evaluate a whole matcher string: any parsed rule matching → true.
    public static func matches(_ matcher: String?,
                               toolName: String?,
                               payload: String?) -> Bool {
        parse(matcher).contains { $0.matches(toolName: toolName, payload: payload) }
    }

    /// Pattern-match subject extraction: tool-input JSON exposes `command`
    /// (shell tools — CC's Bash matcher semantics) or `file_path` (file
    /// tools); anything else matches against the raw payload text.
    private static func commandSubject(fromPayload payload: String) -> String {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any] else {
            return payload
        }
        if let command = fields["command"] as? String { return command }
        if let path = fields["file_path"] as? String { return path }
        if let path = fields["path"] as? String { return path }
        return payload
    }
}