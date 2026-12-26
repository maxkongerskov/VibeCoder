//
//  BlockedActionLog.swift
//
//  G3-T1 — "recently blocked" append-only log (campaign
//  HANDOFF/claude-parity-2026-12-11, specs/G3-rules.md §5). CC's
//  /permissions "Recently blocked" tab: "Commands auto mode blocks will
//  appear here." AgentCore-only store per the campaign adopted default
//  (no Settings UI this phase).
//
//  Mirrors HookDispatcher.appendLog discipline: NSLock + ISO8601 + never
//  throws (a safety log must never break the gate it observes). NSLock is
//  NOT reentrant: internals never call lock-acquiring helpers while held.
//

import Foundation

public enum BlockedActionLog {

    public static let directoryName = "blocked"
    public static let logFileName = "recently-blocked.jsonl"

    nonisolated(unsafe) private static var _directoryOverride: URL?
    private static let lock = NSLock()

    /// Test seam: redirect the log directory.
    public static var directoryOverride: URL? {
        get { lock.withLock { _directoryOverride } }
        set { lock.withLock { _directoryOverride = newValue } }
    }

    /// Default log location (no lock — test/inspection helper).
    public static func defaultDirectoryURL() -> URL {
        AppSupport.directory(directoryName)
    }

    /// Log file path (respects `directoryOverride`).
    public static var logFileURL: URL {
        (directoryOverride ?? defaultDirectoryURL()).appendingPathComponent(logFileName)
    }

    /// Append one blocked action. Never throws.
    ///
    /// - Parameters:
    ///   - tool: invoked tool name
    ///   - subject: command / file path / argument summary (best effort)
    ///   - outcome: `"denied"` (rule / mode / hook / dangerous-shell /
    ///     confinement) or `"ask_denied"` (user rejected the approval prompt)
    ///   - reason: the gate's denial reason (truncated at 500 chars)
    ///   - projectRoot: project path when known
    public static func record(tool: String,
                              subject: String?,
                              outcome: String,
                              reason: String,
                              projectRoot: String? = nil) {
        let entry: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "tool": tool,
            "subject": subject ?? "",
            "outcome": outcome,
            "reason": String(reason.prefix(500)),
            "project": projectRoot ?? "",
        ]
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONSerialization.data(withJSONObject: entry,
                                                     options: [.sortedKeys]) else { return }
        let base = _directoryOverride ?? defaultDirectoryURL()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var line = data
        line.append(0x0A)
        appendLine(line, to: base.appendingPathComponent(logFileName))
    }

    /// Recent entries, oldest first, capped at `limit` (tail read of the file).
    public static func recentEntries(limit: Int = 50) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        let url = (_directoryOverride ?? defaultDirectoryURL()).appendingPathComponent(logFileName)
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(limit)
        return lines.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    /// Wipe the log (tests / future "clear" UI action).
    public static func clear() {
        lock.lock()
        defer { lock.unlock() }
        let url = (_directoryOverride ?? defaultDirectoryURL()).appendingPathComponent(logFileName)
        try? FileManager.default.removeItem(at: url)
    }

    /// Lock-free append (caller holds `lock`).
    private static func appendLine(_ line: Data, to url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                // Silent — the log must never break the gate.
            }
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }
}