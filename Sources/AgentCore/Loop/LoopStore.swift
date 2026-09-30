//
//  LoopStore.swift
//
//  .loop/ at the project root. findings.md is append-only and is written
//  only when session files are rotated in. handoff.md is rewritten whole.
//

import Foundation

public struct LoopPaths: Sendable, Equatable {
    public var directory: URL
    public var findings: URL
    public var handoff: URL

    public func sessionFile(id: String) -> URL {
        directory.appendingPathComponent("findings.md.\(id)")
    }
}

public enum LoopStore {
    public static func ensure(projectRoot: URL) throws -> LoopPaths {
        let directory = projectRoot.appendingPathComponent(".loop", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let paths = LoopPaths(
            directory: directory,
            findings: directory.appendingPathComponent("findings.md"),
            handoff: directory.appendingPathComponent("handoff.md"))
        if !FileManager.default.fileExists(atPath: paths.findings.path) {
            try Data().write(to: paths.findings)
        }
        if !FileManager.default.fileExists(atPath: paths.handoff.path) {
            try Data().write(to: paths.handoff)
        }
        return paths
    }

    public static func read(_ url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Appends to findings.md.<session-id>. Does not touch findings.md.
    public static func appendSession(paths: LoopPaths, id: String, text: String) throws {
        let url = paths.sessionFile(id: id)
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            if let data = text.data(using: .utf8) {
                try handle.write(contentsOf: data)
            }
        } else {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    public static func writeHandoff(paths: LoopPaths, text: String) throws {
        try text.write(to: paths.handoff, atomically: true, encoding: .utf8)
    }

    /// Appends every findings.md.<id> into findings.md in filename order,
    /// then deletes those session files. One writer into the master.
    @discardableResult
    public static func rotateSessionFiles(paths: LoopPaths) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: paths.directory.path)
        let sessionNames = names
            .filter { $0.hasPrefix("findings.md.") }
            .sorted()
        guard !sessionNames.isEmpty else { return [] }
        var master = try read(paths.findings)
        if !master.isEmpty && !master.hasSuffix("\n") {
            master += "\n"
        }
        var merged: [String] = []
        for name in sessionNames {
            let url = paths.directory.appendingPathComponent(name)
            var chunk = try read(url)
            if !chunk.isEmpty && !chunk.hasSuffix("\n") {
                chunk += "\n"
            }
            master += chunk
            try FileManager.default.removeItem(at: url)
            merged.append(name)
        }
        try master.write(to: paths.findings, atomically: true, encoding: .utf8)
        return merged
    }

    public static func nextSessionID(paths: LoopPaths) throws -> String {
        let findings = try read(paths.findings)
        var blob = findings
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.directory.path)) ?? []
        blob += "\n" + names.joined(separator: "\n")
        let regex = try NSRegularExpression(pattern: #"sc-(\d+)"#)
        let range = NSRange(blob.startIndex..., in: blob)
        var maxN = 0
        regex.enumerateMatches(in: blob, range: range) { match, _, _ in
            guard let match, let r = Range(match.range(at: 1), in: blob),
                  let n = Int(blob[r]) else { return }
            maxN = max(maxN, n)
        }
        return String(format: "sc-%03d", maxN + 1)
    }

    public static func sessionHeader(id: String, model: String, date: Date, task: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: date)
        return """
        ## Session \(id) — \(model) — \(stamp)
        Task: \(task)

        """
    }
}
