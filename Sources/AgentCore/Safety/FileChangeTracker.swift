//
//  FileChangeTracker.swift
//
//  G5 — session-scoped file observation for changed-on-disk reminders
//  (campaign HANDOFF/claude-parity-2026-12-11, specs/G5-changed-on-disk.md;
//  CC wire truth: QA log S15/T6c).
//
//  CC keeps "up to the last 100 [files] since you launched Claude Code" and
//  surfaces a NON-BLOCKING reminder when a file changed externally since the
//  conversation last read it. This tracker stores (mtime, size) baselines per
//  conversation; `detectExternalChange` compares, returns a line-numbered
//  preview of the current content, and re-observes.
//
//  Feed convention (AgentLoop.recordToolResult): successful mutator results
//  re-observe silently (own edits must never fire); successful read results
//  detect-then-observe.
//

import Foundation

public actor FileChangeTracker {
    public static let shared = FileChangeTracker()

    /// External change info + line-numbered head of the current content.
    public struct Change: Sendable, Equatable {
        public let path: String
        public let previousMtime: Date?
        public let currentSize: Int
        public let preview: String
    }

    private struct State: Equatable {
        let mtime: Date
        let size: Int
    }

    private var observedByConversation: [UUID: [String: State]] = [:]
    private var order: [UUID: [String]] = [:]

    /// CC precedent: "up to the last 100 since you launched".
    public static let cap = 100
    public static let defaultPreviewLines = 40

    public init() {}

    /// Record the current on-disk state as the baseline. Never fires.
    public func noteObserved(path: String, conversationID: UUID) {
        let norm = SafeModeConfig.normalizePath(path)
        guard !norm.isEmpty, let state = Self.stat(of: norm) else { return }
        var map = observedByConversation[conversationID] ?? [:]
        var orderList = order[conversationID] ?? []
        if map[norm] == nil {
            orderList.removeAll { $0 == norm }
            orderList.append(norm)
            if orderList.count > Self.cap {
                let excess = orderList.count - Self.cap
                for old in Array(orderList.prefix(excess)) {
                    map.removeValue(forKey: old)
                }
                orderList.removeSubrange(0..<excess)
            }
            order[conversationID] = orderList
        }
        map[norm] = state
        observedByConversation[conversationID] = map
    }

    /// Detect an external change since the last observation. On change:
    /// re-observe and return the change with a line-numbered preview.
    /// nil = unchanged, never observed (starts tracking silently), or the
    /// file vanished.
    public func detectExternalChange(path: String,
                                     conversationID: UUID,
                                     maxPreviewLines: Int = defaultPreviewLines) -> Change? {
        let norm = SafeModeConfig.normalizePath(path)
        guard !norm.isEmpty else { return nil }
        guard let previous = observedByConversation[conversationID]?[norm] else {
            noteObserved(path: path, conversationID: conversationID)
            return nil
        }
        guard let current = Self.stat(of: norm) else { return nil }
        guard previous != current else { return nil }
        let preview = Self.preview(of: norm, maxLines: maxPreviewLines)
        noteObserved(path: path, conversationID: conversationID)
        return Change(path: norm,
                      previousMtime: previous.mtime,
                      currentSize: current.size,
                      preview: preview)
    }

    public func clear(conversationID: UUID) {
        observedByConversation.removeValue(forKey: conversationID)
        order.removeValue(forKey: conversationID)
    }

    // MARK: - Internals

    private static func stat(of path: String) -> State? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int else { return nil }
        return State(mtime: mtime, size: size)
    }

    /// Line-numbered head, matching the Read tool's `N\tline` convention.
    private static func preview(of path: String, maxLines: Int) -> String {
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else {
            return "(non-UTF8 or unreadable)"
        }
        let lines = text.components(separatedBy: "\n")
        let head = lines.prefix(maxLines).enumerated()
            .map { "\($0.offset + 1)\t\($0.element)" }
        var out = head.joined(separator: "\n")
        if lines.count > maxLines {
            out += "\n(+\(lines.count - maxLines) more lines)"
        }
        return out
    }
}