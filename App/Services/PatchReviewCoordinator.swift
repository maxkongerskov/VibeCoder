//
//  PatchReviewCoordinator.swift
//
//  Bridges AgentCore's `PatchReviewer` (Sendable, off-main) to the
//  in-thread composer row. Debug "Show Patch Review" uses the same
//  pendingBatch path — it does not remount a covering sheet.
//
//  Flow:
//    1. AgentLoop is configured with a `PatchReviewer` value whose
//       closure calls `await coordinator.review(previews)`.
//    2. `review` stores the previews + a `CheckedContinuation` on the
//       coordinator's @Published `pendingBatch` and suspends.
//    3. The composer observes `pendingBatch` and takes over Send.
//    4. Apply / Reject hits `coordinator.resolve(decision:)`, which
//       resumes the continuation, fades a transcript receipt, and
//       clears `pendingBatch`.
//
//  Concurrency:
//    * The coordinator is `@MainActor` because SwiftUI binds to it.
//      The reviewer struct it produces wraps a `@Sendable` closure
//      that hops to main when invoking the coordinator's async method.
//

import Foundation
import SwiftUI
import AgentCore

/// One pending review batch — what the composer row renders, plus the
/// continuation the coordinator resumes when the user decides.
///
/// The continuation is captured inside the coordinator (not exposed
/// to the row) because it can only be resumed once; the row
/// instead calls `coordinator.resolve(decision:)`.
@MainActor
final class PatchReviewBatch: Identifiable, ObservableObject {
    let id = UUID()
    let previews: [PatchPreview]

    init(previews: [PatchPreview]) {
        self.previews = previews
    }
}

struct PatchReviewReceipt: Identifiable, Equatable {
    let id: UUID
    let paths: [String]
    var decision: PatchDecision?
    var alwaysAllowFolder: Bool = false
    var isSettled: Bool { decision != nil }
}

@MainActor
final class PatchReviewCoordinator: ObservableObject {

    /// Non-nil when a tool turn is suspended waiting on user input.
    /// Composer observes this to take over Send.
    @Published var pendingBatch: PatchReviewBatch?
    /// Transcript receipts (pending then faded). Same coordinator — no second path.
    @Published var receipts: [PatchReviewReceipt] = []

    /// The continuation paired with `pendingBatch`. Captured here so
    /// the row's resolve callback doesn't need to thread it through
    /// SwiftUI state.
    private var pendingContinuation: CheckedContinuation<PatchDecision, Never>?
    /// FIFO when a second mutate arrives while a review is already open.
    private var queue: [([PatchPreview], CheckedContinuation<PatchDecision, Never>)] = []

    var queuedCount: Int { queue.count }

    // MARK: - Reviewer entry point

    /// Called by AgentCore (off-main, via the `PatchReviewer` wrapper).
    /// Publishes the batch, suspends until the composer row resolves it.
    /// Concurrent reviews queue (same as shell approval) — never silent-reject.
    func review(_ previews: [PatchPreview]) async -> PatchDecision {
        if pendingBatch != nil {
            return await withCheckedContinuation { (cont: CheckedContinuation<PatchDecision, Never>) in
                self.queue.append((previews, cont))
            }
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<PatchDecision, Never>) in
            self.present(previews, continuation: cont)
        }
    }

    /// Called when the user hits Apply / Reject. Resumes the suspended
    /// tool and clears state. Calling resolve twice is a no-op.
    func resolve(_ decision: PatchDecision, alwaysAllowFolder: Bool = false) {
        guard let cont = pendingContinuation else { return }
        if let batch = pendingBatch {
            settleReceipt(
                id: batch.id,
                paths: batch.previews.map(\.path),
                decision: decision,
                alwaysAllowFolder: alwaysAllowFolder
            )
        }
        self.pendingContinuation = nil
        self.pendingBatch = nil
        cont.resume(returning: decision)
        if !queue.isEmpty {
            let next = queue.removeFirst()
            Task { @MainActor in
                self.present(next.0, continuation: next.1)
            }
        }
    }

    /// DEBUG menu: take over the composer with a sample batch.
    /// No-op when a live review is already pending so we don't queue
    /// a fake file in front of a real apply_patch.
    func presentDebugSample() {
        guard pendingBatch == nil else { return }
        let preview = PatchPreview(
            path: "debug/sample.swift",
            originalContent: "hello\n",
            updatedContent: "hello world\n",
            hunks: []
        )
        Task { _ = await review([preview]) }
    }

    /// Fail-closed on cancel / Stop without an explicit decision.
    func rejectIfStillPending() {
        let rest = queue
        queue.removeAll()
        if let cont = pendingContinuation {
            if let batch = pendingBatch {
                settleReceipt(
                    id: batch.id,
                    paths: batch.previews.map(\.path),
                    decision: .rejectAll,
                    alwaysAllowFolder: false
                )
            }
            pendingContinuation = nil
            pendingBatch = nil
            cont.resume(returning: .rejectAll)
        }
        for item in rest {
            item.1.resume(returning: .rejectAll)
        }
    }

    private func present(
        _ previews: [PatchPreview],
        continuation: CheckedContinuation<PatchDecision, Never>
    ) {
        let batch = PatchReviewBatch(previews: previews)
        pendingContinuation = continuation
        pendingBatch = batch
        upsertPendingReceipt(batch)
    }

    private func upsertPendingReceipt(_ batch: PatchReviewBatch) {
        let receipt = PatchReviewReceipt(id: batch.id, paths: batch.previews.map(\.path))
        if let idx = receipts.firstIndex(where: { $0.id == batch.id }) {
            receipts[idx] = receipt
        } else {
            receipts.append(receipt)
        }
    }

    private func settleReceipt(
        id: UUID,
        paths: [String],
        decision: PatchDecision,
        alwaysAllowFolder: Bool
    ) {
        let settled = PatchReviewReceipt(
            id: id,
            paths: paths,
            decision: decision,
            alwaysAllowFolder: alwaysAllowFolder
        )
        if let idx = receipts.firstIndex(where: { $0.id == id }) {
            receipts[idx] = settled
        } else {
            receipts.append(settled)
        }
    }

    // MARK: - Sendable bridge

    /// Build a Sendable `PatchReviewer` that AgentCore can hold in a
    /// `ToolContext`. Captures the coordinator weakly so an outlived
    /// configuration doesn't keep a stale view-model around; if the
    /// coordinator's gone we auto-reject (failing closed).
    nonisolated func makeReviewer() -> PatchReviewer {
        PatchReviewer { [weak self] previews in
            guard let self else { return .rejectAll }
            return await self.review(previews)
        }
    }
}
