//
//  TestStoreIsolation.swift
//
//  Shared setUp/tearDown for App tests that construct a ChatViewModel.
//
//  ChatViewModel persists through ConversationStore.shared — the user's REAL
//  `~/Library/Application Support/VibeCoder/conversations/` directory.
//  Without this, every test run litters the store with synthetic
//  conversations (observed 2026-12-26: 10+ junk files after two runs).
//
//  Tests call `isolateConversationStore()` in setUp and
//  `restoreConversationStore()` in tearDown; the store (including the
//  `shared` singleton, which resolves its directory per operation) writes
//  into a per-test temp sandbox instead.
//

import Foundation
import XCTest
import AgentCore
@testable import VibeCoderApp

enum TestStoreIsolation {
    // Serialized by XCTest's default one-test-at-a-time execution.
    nonisolated(unsafe) private static var sandboxURL: URL?

    /// Parking directory for straggler writes. A ChatViewModel background
    /// persist (e.g. the Task spawned by /compact) can outlive the test's
    /// assertions and fire after tearDown — those writes must land here,
    /// never in the user's real store. The override is therefore never
    /// reset to nil for the lifetime of the test process.
    private static let lateWriteParking: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("vibecoder-test-late-writes", isDirectory: true)

    static func isolate() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibecoder-test-store-\(UUID().uuidString)")
        sandboxURL = url
        ConversationStore.directoryOverride = url
    }

    static func restore() {
        if let url = sandboxURL {
            try? FileManager.default.removeItem(at: url)
        }
        sandboxURL = nil
        try? FileManager.default.createDirectory(
            at: lateWriteParking, withIntermediateDirectories: true)
        ConversationStore.directoryOverride = lateWriteParking
    }
}

extension XCTestCase {
    /// Sandbox ConversationStore for the duration of a test.
    /// Nonisolated on purpose: callable from any test class's setUp/tearDown,
    /// serialized by XCTest's default one-test-at-a-time execution.
    func isolateConversationStore() {
        TestStoreIsolation.isolate()
    }

    /// Remove the sandbox; the store writes to the real directory again.
    func restoreConversationStore() {
        TestStoreIsolation.restore()
    }
}
