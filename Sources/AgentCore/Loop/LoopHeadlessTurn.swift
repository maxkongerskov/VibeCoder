//
//  LoopHeadlessTurn.swift
//
//  Product-loop turns. Both roles keep the caller's execution mode
//  and approval coordinators. A turn is not marked headless, because
//  that skips the composer prompts.
//

import Foundation

public enum LoopHeadlessTurn {

    /// Copy a chat-run configuration for one loop turn.
    /// Plan, Ask, Auto, and Full stay as the caller set them.
    /// Shell, patch, question, and plan coordinators are left in place.
    /// Headless and chat-mode flags are cleared so the turn sees the
    /// agent harness and can show an approval in the composer.
    public static func apply(
        to config: AgentLoop.Configuration,
        role: LoopTurnRole
    ) -> AgentLoop.Configuration {
        var copy = config
        copy.loopTurnRole = role
        copy.headlessMode = false
        copy.rawMode = false
        return copy
    }
}

public enum LoopWorkerReport {

    /// A permission denial or a line that starts with BLOCKED.
    public static func isBlocked(_ text: String) -> Bool {
        if text.range(of: "permission denied", options: .caseInsensitive) != nil {
            return true
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("BLOCKED") { return true }
        }
        return false
    }
}
