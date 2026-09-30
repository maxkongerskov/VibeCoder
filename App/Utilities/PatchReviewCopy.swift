//
//  PatchReviewCopy.swift
//
//  Human sentences for in-thread apply_patch review.
//  Title is "VibeCoder wants to apply a patch" — never a covering sheet.
//

import Foundation
import AgentCore

enum PatchReviewCopy {
    static let productName = "VibeCoder"
    static let pendingEyebrow = "Pending"
    static let wantsToHeader = "VibeCoder wants to apply a patch"
    static let apply = "Apply"
    static let reject = "Reject"
    static let accept = "Accept"
    static let rejectAll = "Reject all"
    static let acceptAll = "Accept all"
    static let alwaysFolder = "Always allow folder"
    static let waitingActivity = "Waiting for patch review…"
    static let hunksReadOnly = "Hunks are read-only — accept or reject each file"

    static func fileCountLabel(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }

    static func hunkCountLabel(_ count: Int) -> String {
        count == 1 ? "1 hunk" : "\(count) hunks"
    }

    static func positionLabel(index: Int, count: Int) -> String? {
        guard count > 1, index >= 0, index < count else { return nil }
        return "\(index + 1) of \(count)"
    }

    static func settledStatus(_ decision: PatchDecision, alwaysAllowFolder: Bool) -> String {
        if alwaysAllowFolder { return "Always allowed folder" }
        switch decision {
        case .acceptAll:
            return "Applied"
        case .rejectAll:
            return "Rejected"
        case .partial(let ids):
            if ids.isEmpty { return "Rejected" }
            return ids.count == 1 ? "Applied 1 file" : "Applied \(ids.count) files"
        }
    }

    static func appliesTo(_ paths: [String]) -> String {
        if paths.isEmpty { return "this project" }
        if paths.count == 1 { return paths[0] }
        return fileCountLabel(paths.count)
    }
}
