//
//  ConversationStore.swift
//
//  Atomic JSON-per-conversation persistence under Application Support:
//  ~/Library/Application Support/VibeCoder/conversations/
//

import Foundation

/// A conversation JSON file that `list()` could not decode.
public struct ConversationLoadFailure: Sendable, Equatable, Identifiable {
    public let url: URL
    public let filename: String
    public let reason: String
    public var id: String { url.path }

    public init(url: URL, reason: String) {
        self.url = url
        self.filename = url.lastPathComponent
        self.reason = reason
    }
}

/// One pass over the conversations directory: healthy rows plus files that
/// failed to decode. `list()` stays `[Conversation]` for existing callers.
public struct ConversationDirectoryListing: Sendable {
    public var conversations: [Conversation]
    public var unloadable: [ConversationLoadFailure]

    public init(conversations: [Conversation], unloadable: [ConversationLoadFailure]) {
        self.conversations = conversations
        self.unloadable = unloadable
    }
}

public protocol ConversationStoring: Sendable {
    func load(id: UUID) async throws -> Conversation?
    func save(_ conversation: Conversation) async throws
    func list() async throws -> [Conversation]
    func listDirectory() async throws -> ConversationDirectoryListing
    func delete(id: UUID) async throws
}

extension ConversationStoring {
    /// Stores that only implement `list()` report no unloadable files.
    public func listDirectory() async throws -> ConversationDirectoryListing {
        ConversationDirectoryListing(conversations: try await list(), unloadable: [])
    }
}

/// `Set<String>` Codable on `Conversation.sessionReadPaths` SIGSEGVs in
/// JSONEncoder/JSONDecoder (unkeyed Set). Persist the field as a JSON
/// string array and rebuild the in-memory Set ourselves.
public enum ConversationSessionReadCodec: Sendable {
    public static let jsonKey = "sessionReadPaths"

    public static func normalized<S: Sequence<String>>(_ paths: S) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in paths {
            let norm = SafeModeConfig.normalizePath(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
            out.append(norm)
        }
        return out.sorted()
    }

    public static func decode(_ data: Data) throws -> Conversation {
        let extracted = extract(from: data)
        let payload: Data
        if extracted.hadKey {
            payload = try stripKey(from: data)
        } else {
            payload = data
        }
        var convo = try JSONDecoder.iso8601.decode(Conversation.self, from: payload)
        convo.sessionReadPaths = Set(extracted.paths)
        return convo
    }

    public static func encode(_ conversation: Conversation) throws -> Data {
        let paths = normalized(conversation.sessionReadPaths)
        var copy = conversation
        // Empty Set encode is the safe path; inject the array after.
        copy.sessionReadPaths = []
        let encoded = try JSONEncoder.iso8601Pretty.encode(copy)
        return try inject(paths, into: encoded)
    }

    private struct Extracted {
        var paths: [String]
        var hadKey: Bool
    }

    private static func extract(from data: Data) -> Extracted {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Extracted(paths: [], hadKey: false)
        }
        guard obj[jsonKey] != nil else {
            return Extracted(paths: [], hadKey: false)
        }
        let raw: [String]
        if let arr = obj[jsonKey] as? [String] {
            raw = arr
        } else if let arr = obj[jsonKey] as? [Any] {
            raw = arr.compactMap { $0 as? String }
        } else {
            raw = []
        }
        return Extracted(paths: normalized(raw), hadKey: true)
    }

    private static func stripKey(from data: Data) throws -> Data {
        guard var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        obj.removeValue(forKey: jsonKey)
        return try JSONSerialization.data(withJSONObject: obj)
    }

    private static func inject(_ paths: [String], into data: Data) throws -> Data {
        guard var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        obj[jsonKey] = paths
        return try JSONSerialization.data(
            withJSONObject: obj,
            options: [.prettyPrinted, .sortedKeys])
    }
}

public actor ConversationStore: ConversationStoring {

    public static let shared = ConversationStore()

    /// Test seam (WireTranscript.directoryOverride pattern): redirect the
    /// store — including the `shared` singleton — to a sandbox directory so
    /// tests that persist via `ChatViewModel` never write into the user's
    /// real `~/Library/Application Support/VibeCoder/conversations/`.
    /// Resolved per operation, so it applies even after `shared` exists.
    nonisolated(unsafe) private static var _directoryOverride: URL?

    public static var directoryOverride: URL? {
        get { _directoryOverride }
        set { _directoryOverride = newValue }
    }

    /// Explicit directory from `init`, if given; nil = default location.
    private let explicitDirectory: URL?

    /// Resolved per operation: init directory → test override → default.
    /// An explicit `init(directory:)` is deliberate per-store configuration
    /// (tests point stores at unwritable/quarantined dirs on purpose) and
    /// always wins; the override is a fallback default for stores created
    /// without one (the `shared` singleton).
    /// Nonisolated: only touches nonisolated inputs (static override,
    /// `let` directory, static AppSupport helper), so init and actor
    /// methods can share one resolution rule.
    nonisolated private var resolvedDirectory: URL {
        explicitDirectory ?? Self.directoryOverride ?? AppSupport.directory("conversations")
    }

    public init(directory: URL? = nil) {
        self.explicitDirectory = directory
        try? FileManager.default.createDirectory(
            at: resolvedDirectory, withIntermediateDirectories: true)
    }

    public func load(id: UUID) async throws -> Conversation? {
        let url = resolvedDirectory.appendingPathComponent(id.uuidString + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let convo = try ConversationSessionReadCodec.decode(data)
        return await hydrateSessionReads(convo)
    }

    public func save(_ conversation: Conversation) async throws {
        var updated = conversation
        updated.updatedAt = Date()
        let live = await SessionReadTracker.shared.paths(for: updated.id)
        // Copy to Array first — do not formUnion a Codable-decoded Set.
        let merged = ConversationSessionReadCodec.normalized(
            ConversationSessionReadCodec.normalized(updated.sessionReadPaths) + live.sorted())
        updated.sessionReadPaths = Set(merged)
        await SessionReadTracker.shared.seed(
            paths: merged, conversationID: updated.id)
        let data = try ConversationSessionReadCodec.encode(updated)
        try FileManager.default.createDirectory(at: resolvedDirectory, withIntermediateDirectories: true)
        let url = resolvedDirectory.appendingPathComponent(updated.id.uuidString + ".json")
        try data.write(to: url, options: .atomic)
    }

    public func list() async throws -> [Conversation] {
        try await listDirectory().conversations
    }

    public func listDirectory() async throws -> ConversationDirectoryListing {
        let files = try FileManager.default.contentsOfDirectory(
            at: resolvedDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey])
        var out: [Conversation] = []
        var unloadable: [ConversationLoadFailure] = []
        for file in files where file.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: file)
                let convo = try ConversationSessionReadCodec.decode(data)
                out.append(await hydrateSessionReads(convo))
            } catch {
                unloadable.append(ConversationLoadFailure(url: file, reason: error.localizedDescription))
                Diagnostics.warn(
                    "ConversationStore.list: skipped unloadable \(file.lastPathComponent)",
                    detail: error.localizedDescription)
            }
        }
        return ConversationDirectoryListing(
            conversations: out.sorted { $0.updatedAt > $1.updatedAt },
            unloadable: unloadable.sorted { $0.filename < $1.filename })
    }

    public func delete(id: UUID) async throws {
        let url = resolvedDirectory.appendingPathComponent(id.uuidString + ".json")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        await SessionReadTracker.shared.clear(conversationID: id)
        await SkillToolGate.shared.clear(conversationID: id)
    }

    /// Rehydrate the in-memory read-before-edit set after a process restart.
    /// Union-only: an empty persisted set must not wipe live tracker paths.
    private func hydrateSessionReads(_ convo: Conversation) async -> Conversation {
        var updated = convo
        let paths = ConversationSessionReadCodec.normalized(convo.sessionReadPaths)
        updated.sessionReadPaths = Set(paths)
        await SessionReadTracker.shared.seed(paths: paths, conversationID: updated.id)
        return updated
    }
}

/// macOS 14's `.iso8601` JSON strategy rejects fractional seconds
/// (`2024-06-01T12:00:00.250Z`). Accept both whole and fractional forms.
private enum ISO8601JSONDates {
    private static let lock = NSLock()
    // `nonisolated(unsafe)`: ISO8601DateFormatter is not Sendable, but both
    // statics are only touched under `lock` below (all accessors hold it).
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let whole: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func date(from string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return fractional.date(from: string) ?? whole.date(from: string)
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = ISO8601JSONDates.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected date string to be ISO8601-formatted."
            )
        }
        return d
    }
}

extension JSONEncoder {
    static var iso8601Pretty: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}
