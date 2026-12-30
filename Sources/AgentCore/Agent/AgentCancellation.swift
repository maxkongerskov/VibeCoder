//
//  AgentCancellation.swift
//
//  Explicit cancellation attribution shared by hosts and the loop. A Swift
//  `Task.cancel()` is a mechanism, not a cause: user Stop, session close,
//  reconnect and app shutdown all cancel the same task. The host records the
//  cause for the conversation before cancelling so tool results and shell
//  notes never blame the user for lifecycle teardown.
//

import Foundation

/// Why the active turn was cancelled.
public enum AgentCancellationCause: String, Sendable, Equatable {
    /// The user explicitly pressed Stop / cancelled the turn.
    case user
    /// The host closed the session (chat switch, delete, reconnect).
    case sessionClosed = "session_closed"
    /// The host is shutting down (app quit / sidecar shutdown).
    case shutdown
    /// Cooperative interruption without a more specific host cause.
    case interrupted
}

/// Process-local cancellation attribution keyed by conversation id. Foundation
/// only: synchronous so shell/loop poll paths can read it without actor hops.
public final class AgentCancellationRegistry: @unchecked Sendable {
    public static let shared = AgentCancellationRegistry()

    private let lock = NSLock()
    private var causes: [UUID: AgentCancellationCause] = [:]

    private init() {}

    public func set(_ cause: AgentCancellationCause, conversationID: UUID) {
        lock.lock()
        causes[conversationID] = cause
        lock.unlock()
    }

    public func clear(conversationID: UUID) {
        lock.lock()
        causes.removeValue(forKey: conversationID)
        lock.unlock()
    }

    public func cause(for conversationID: UUID?) -> AgentCancellationCause {
        guard let conversationID else { return .interrupted }
        lock.lock()
        defer { lock.unlock() }
        return causes[conversationID] ?? .interrupted
    }

    /// Human-readable shell termination note. Explicit user Stop keeps the
    /// familiar wording; every other cause names the lifecycle event.
    public func shellNote(for conversationID: UUID?) -> String {
        switch cause(for: conversationID) {
        case .user:
            return "[cancelled by user — process terminated]"
        case .sessionClosed:
            return "[cancelled because the session closed — process terminated]"
        case .shutdown:
            return "[cancelled because VibeCode2 is shutting down — process terminated]"
        case .interrupted:
            return "[cancelled because the turn was interrupted — process terminated]"
        }
    }

    /// Tool-result text for calls cancelled before execution.
    public func beforeExecutionMessage(for conversationID: UUID?) -> String {
        switch cause(for: conversationID) {
        case .user:
            return "Cancelled by user before execution."
        case .sessionClosed:
            return "Cancelled because the session closed before execution."
        case .shutdown:
            return "Cancelled because VibeCode2 is shutting down before execution."
        case .interrupted:
            return "Cancelled because the turn was interrupted before execution."
        }
    }
}

public enum AgentCancellation {
    public static func shellNote(for conversationID: UUID?) -> String {
        AgentCancellationRegistry.shared.shellNote(for: conversationID)
    }

    public static func beforeExecutionMessage(for conversationID: UUID?) -> String {
        AgentCancellationRegistry.shared.beforeExecutionMessage(for: conversationID)
    }

    public static func shellNoteContainsCancelled(_ text: String) -> Bool {
        text.contains("[cancelled")
    }
}
