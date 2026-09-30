//
//  LoopSessionMode.swift
//
//  Per chat session loop-mode toggle. Off until the session turns it on.
//  Routing follows enabled and stays there until toggle() is called again.
//

import Foundation

public struct LoopSessionMode: Sendable, Equatable {
    public private(set) var enabled: Bool

    public var routesToOrchestrator: Bool { enabled }

    public init() {
        enabled = false
    }

    public mutating func toggle() {
        enabled.toggle()
    }
}
