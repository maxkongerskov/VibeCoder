//
//  ToolCallRepair.swift
//  AgentCore
//
//  Deterministic recovery for common weak/local-model tool-call failures:
//  aliases and case/namespace typos in tool names, and slightly malformed JSON
//  arguments (trailing commas, code fences, double-encoded strings, unquoted
//  keys, prose around an object). Invalid input is returned unchanged — the
//  normal tool error path still applies.
//

import Foundation

public enum ToolCallRepair {
    public struct ArgumentRepair: Sendable, Equatable {
        public let json: String
        public let repaired: Bool

        public init(json: String, repaired: Bool) {
            self.json = json
            self.repaired = repaired
        }
    }

    /// Common names used by other agent harnesses / training sets that map
    /// onto AgentCore's builtins without changing argument shape.
    public static let aliases: [String: String] = [
        "read": "read_file",
        "readfile": "read_file",
        "write": "write_file",
        "writefile": "write_file",
        "bash": "run_shell",
        "shell": "run_shell",
        "execute_command": "run_shell",
        "run_command": "run_shell",
        "ls": "list_directory",
        "list": "list_directory",
        "list_files": "list_directory",
        "grep": "grep_code",
        "glob": "glob_files",
        "delete": "delete_file",
        "rm": "delete_file",
        "move": "move_file",
        "mv": "move_file",
        "mkdir": "create_directory",
        "fetch": "fetch_url",
        "web_fetch": "fetch_url"
    ]

    public static func canonicalToolName(_ raw: String, known: Set<String>) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }
        if known.contains(trimmed) { return trimmed }
        // Namespaced MCP tools (`server__tool`) are not repaired here.
        if trimmed.contains("__") { return trimmed }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if known.contains(normalized) { return normalized }
        if let last = normalized.split(separator: ".").last {
            let tail = String(last)
            if known.contains(tail) { return tail }
            if let alias = aliases[tail], known.contains(alias) { return alias }
        }
        if let exact = known.first(where: { $0.lowercased() == normalized }) { return exact }
        if let alias = aliases[normalized], known.contains(alias) { return alias }
        let collapsed = normalized.replacingOccurrences(of: "_", with: "")
        if let alias = aliases[collapsed], known.contains(alias) { return alias }
        if let close = closestName(normalized, known: known, maxDistance: 2) {
            return close
        }
        return trimmed
    }

    public static func closestName(_ name: String, known: Set<String>, maxDistance: Int = 3) -> String? {
        let target = name.lowercased()
        var best: String?
        var bestDistance = maxDistance + 1
        for candidate in known.sorted() {
            let distance = levenshtein(target, candidate.lowercased())
            if distance < bestDistance {
                bestDistance = distance
                best = candidate
            }
        }
        return bestDistance <= maxDistance ? best : nil
    }

    public static func repairArguments(_ raw: String) -> ArgumentRepair {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ArgumentRepair(json: "{}", repaired: false) }
        if isValidObject(trimmed), !hasTrailingComma(trimmed) {
            return ArgumentRepair(json: trimmed, repaired: false)
        }

        // A string that itself contains a JSON object (double-encoded arguments). Repair the
        // inner document too so escaped malformed JSON (trailing comma, fence) still works.
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
           let data = trimmed.data(using: .utf8),
           let inner = try? JSONSerialization.jsonObject(
                with: data, options: [.fragmentsAllowed]) as? String {
            if isValidObject(inner), !hasTrailingComma(inner) {
                return ArgumentRepair(json: inner.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
            }
            let nested = repairArguments(inner)
            if nested.repaired || nested.json != inner {
                return ArgumentRepair(json: nested.json, repaired: true)
            }
        }

        var candidate = trimmed
        candidate = stripCodeFence(candidate)
        if isValidObject(candidate), !hasTrailingComma(candidate) {
            return ArgumentRepair(json: candidate.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
        }
        candidate = candidate
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "’", with: "'")
        candidate = normalizedObjectText(candidate)
        if isValidObject(candidate), !hasTrailingComma(candidate) {
            return ArgumentRepair(json: candidate.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
        }

        // JSON embedded in prose: keep the outermost balanced-looking object.
        if let start = candidate.firstIndex(of: "{"), let end = candidate.lastIndex(of: "}"), start < end {
            let slice = String(candidate[start...end])
            if isValidObject(slice), !hasTrailingComma(slice) {
                return ArgumentRepair(json: slice.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
            }
            let quoted = normalizedObjectText(slice)
            if isValidObject(quoted), !hasTrailingComma(quoted) {
                return ArgumentRepair(json: quoted.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
            }
        }

        // Single-quoted object when no double quotes exist.
        if !candidate.contains("\""), candidate.contains("'") {
            let swapped = candidate.replacingOccurrences(of: "'", with: "\"")
            if isValidObject(swapped), !hasTrailingComma(swapped) {
                return ArgumentRepair(json: swapped.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
            }
        }

        // Truncated streamed arguments: an object missing one to three closing braces (and
        // maybe a trailing comma) is still unambiguous when adding them yields a valid object.
        // Anything deeper/invalid is left for the normal tool-error + nudge/retry path.
        if trimmed.hasPrefix("{"), trimmed.count > 1, trimmed.contains(":") {
            var closed = candidate
            while closed.hasSuffix(",") { closed.removeLast() }
            for _ in 0..<3 {
                closed.append("}")
                let normalized = normalizedObjectText(closed)
                if isValidObject(normalized) {
                    return ArgumentRepair(json: normalized.trimmingCharacters(in: .whitespacesAndNewlines), repaired: true)
                }
            }
        }
        return ArgumentRepair(json: raw, repaired: false)
    }

    // MARK: - Helpers

    private static func hasTrailingComma(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #",\s*[}\]]"#) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func isValidObject(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              value is [String: Any] else { return false }
        return true
    }

    /// Apply the small deterministic JSON repairs shared by all candidate paths: trailing
    /// commas, unquoted keys, and a missing comma between a complete value and the next key.
    private static func normalizedObjectText(_ text: String) -> String {
        var out = replacingRegex(text, pattern: #",\s*([}\]])"#, template: "$1")
        out = replacingRegex(
            out,
            pattern: #"([{,]\s*)([A-Za-z_][A-Za-z0-9_-]*)(\s*:)"#,
            template: "$1\"$2\"$3")
        out = replacingRegex(
            out,
            pattern: #"((?:\"(?:[^\"\\]|\\.)*\"|-?\d+(?:\.\d+)?|true|false|null))\s+(?=\"[A-Za-z_])"#,
            template: "$1, ")
        return out
    }

    private static func stripCodeFence(_ text: String) -> String {
        var lines = text.components(separatedBy: .newlines)
        if let first = lines.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeFirst()
        }
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacingRegex(_ text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: template)
    }

    public static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}
