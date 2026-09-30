//
//  ShellApprovalCopy.swift
//
//  Human sentences for in-thread shell / MCP / executes approval.
//  Titles are "VibeCoder wants to run a command" — never raw MCP ids.
//

import Foundation
import AgentCore

enum ShellApprovalCopy {
    static let productName = "VibeCoder"
    static let pendingEyebrow = "Pending"
    static let allow = "Allow"
    static let deny = "Deny"
    static let always = "Always"
    static let session = "Allow for this session"
    static let never = "Never"
    static let waitingStatus = "Waiting for your answer"
    static let waitingActivity = "Waiting for your approval…"
    static let dangerousNote = "Dangerous commands are never remembered — Always acts as Once."

    static func wantsToHeader(toolName: String) -> String {
        "\(productName) wants to \(actionPhrase(toolName: toolName))"
    }

    /// Schedule create/update/delete is the confirm-card family: Allow / Deny
    /// only, human header, faded "Scheduled" receipt. Same coordinator as
    /// shell — not a second path. `cron_list` is not a mutation card.
    static func isConfirmCardFamily(toolName: String) -> Bool {
        switch toolName {
        case "cron_create", "cron_update", "cron_delete":
            return true
        default:
            return false
        }
    }

    /// Verb phrase after "wants to". Never the wire name (`mcp__ogb__computer_batch`).
    static func actionPhrase(toolName: String) -> String {
        switch toolName {
        case "run_shell", "run_shell_command":
            return "run a command"
        case "task":
            return "run a subagent"
        case "read_file", "read_file_range":
            return "read a file"
        case "write_file", "edit_file", "apply_patch", "search_replace":
            return "edit a file"
        case "list_directory":
            return "list a folder"
        case "web_search":
            return "search the web"
        case "fetch_url":
            return "fetch a page"
        case "cron_create":
            return "schedule a task"
        case "cron_update":
            return "update a schedule"
        case "cron_delete":
            return "delete a schedule"
        default:
            if ToolAuthorization.isMCPToolName(toolName) {
                return humanizeMCP(toolName)
            }
            return humanizeSnake(toolName)
        }
    }

    static func settledStatus(
        _ decision: ShellApprovalDecision,
        toolName: String = ""
    ) -> String {
        if isConfirmCardFamily(toolName: toolName) {
            switch decision {
            case .once, .always:
                switch toolName {
                case "cron_create": return "Scheduled"
                case "cron_update": return "Schedule updated"
                case "cron_delete": return "Schedule deleted"
                default: return "Confirmed"
                }
            case .deny, .never:
                return "Denied"
            }
        }
        switch decision {
        case .once: return "Allowed"
        case .always: return "Always allowed"
        case .deny: return "Denied"
        case .never: return "Never allowed"
        }
    }

    static func positionLabel(index: Int, count: Int) -> String? {
        guard count > 1, index >= 0, index < count else { return nil }
        return "\(index + 1) of \(count)"
    }

    static func appliesTo(_ request: ShellApprovalRequest) -> String {
        SessionGrantStore.scopeChipLabel(toolName: request.toolName, command: request.command)
    }

    static func isDangerous(_ request: ShellApprovalRequest) -> Bool {
        (request.toolName == "run_shell" || request.toolName == "run_shell_command")
            && (request.command.map { SafeBash.isDangerous($0) } ?? false)
    }

    static func detailAccessibilityLabel(toolName: String) -> String {
        isConfirmCardFamily(toolName: toolName) ? "Schedule details" : "Command details"
    }

    private static func humanizeMCP(_ toolName: String) -> String {
        let delim = MCPToolNaming.delimiter
        let bare: String
        if let sep = toolName.range(of: delim, options: .backwards) {
            bare = String(toolName[sep.upperBound...])
        } else {
            bare = toolName
        }
        let phrase = humanizeSnake(bare)
        if phrase.isEmpty { return "run a command" }
        return phrase
    }

    private static func humanizeSnake(_ name: String) -> String {
        let words = name
            .replacingOccurrences(of: "-", with: "_")
            .split(separator: "_")
            .map { $0.lowercased() }
            .filter { !$0.isEmpty && $0 != "mcp" }
        if words.isEmpty { return "run a command" }
        return words.joined(separator: " ")
    }
}

/// In-session transcript card for one `approvalRequested` / `approvalSettled` pair.
struct ShellApprovalReceipt: Identifiable, Equatable {
    let id: UUID
    let request: ShellApprovalRequest
    var decision: ShellApprovalDecision?

    var isSettled: Bool { decision != nil }

    init(request: ShellApprovalRequest, decision: ShellApprovalDecision? = nil) {
        self.id = request.id
        self.request = request
        self.decision = decision
    }
}
