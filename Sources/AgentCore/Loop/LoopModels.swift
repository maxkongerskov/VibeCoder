//
//  LoopModels.swift
//
//  Task list for the in-process coding loop. The orchestrator rewrites
//  this into .loop/handoff.md. The chat card parses that file back.
//

import Foundation

public enum LoopTaskStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case open
    case inProgress = "in_progress"
    case blocked
    case done

    public var label: String {
        switch self {
        case .open: return "open"
        case .inProgress: return "in progress"
        case .blocked: return "blocked"
        case .done: return "done"
        }
    }
}

public struct LoopSubItem: Sendable, Equatable, Identifiable {
    public var id: String
    public var goal: String
    public var status: LoopTaskStatus

    public init(id: String, goal: String, status: LoopTaskStatus) {
        self.id = id
        self.goal = goal
        self.status = status
    }
}

public struct LoopTask: Sendable, Equatable, Identifiable {
    public var id: String
    public var severity: String
    public var path: String
    public var goal: String
    public var status: LoopTaskStatus
    public var failureCount: Int
    public var respawnCount: Int
    public var subitems: [LoopSubItem]

    public init(
        id: String,
        severity: String,
        path: String,
        goal: String,
        status: LoopTaskStatus,
        failureCount: Int = 0,
        respawnCount: Int = 0,
        subitems: [LoopSubItem] = []
    ) {
        self.id = id
        self.severity = severity
        self.path = path
        self.goal = goal
        self.status = status
        self.failureCount = failureCount
        self.respawnCount = respawnCount
        self.subitems = subitems
    }
}

public struct LoopCardLine: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var status: LoopTaskStatus
    public var isSubitem: Bool

    public var linedOut: Bool { status == .done }

    public init(id: String, title: String, status: LoopTaskStatus, isSubitem: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.isSubitem = isSubitem
    }
}

public struct HandoffDocument: Sendable, Equatable {
    public var statusLine: String
    public var findingsPointer: String
    public var tasks: [LoopTask]

    public init(statusLine: String, findingsPointer: String, tasks: [LoopTask]) {
        self.statusLine = statusLine
        self.findingsPointer = findingsPointer
        self.tasks = tasks
    }

    /// Done tasks over every task. Blocked tasks stay in the total.
    public var completedCount: Int {
        tasks.filter { $0.status == .done }.count
    }

    /// Tasks marked blocked. The lower-right card shows this beside the done count.
    public var blockedCount: Int {
        tasks.filter { $0.status == .blocked }.count
    }

    public var totalCount: Int { tasks.count }

    public var cardLines: [LoopCardLine] {
        var lines: [LoopCardLine] = []
        for task in tasks {
            lines.append(LoopCardLine(
                id: task.id,
                title: "\(task.id)  \(task.status.label)  \(task.goal)",
                status: task.status,
                isSubitem: false))
            for sub in task.subitems {
                lines.append(LoopCardLine(
                    id: "\(task.id)/\(sub.id)",
                    title: "\(sub.id)  \(sub.status.label)  \(sub.goal)",
                    status: sub.status,
                    isSubitem: true))
            }
        }
        return lines
    }

    public func render() -> String {
        var lines: [String] = []
        lines.append("# Handoff")
        lines.append("")
        lines.append("Status: \(statusLine)")
        lines.append("")
        lines.append("Findings pointer: \(findingsPointer)")
        lines.append("")
        lines.append("## Tasks")
        lines.append("")
        if tasks.isEmpty {
            lines.append("(none)")
            lines.append("")
            return lines.joined(separator: "\n")
        }
        for (index, task) in tasks.enumerated() {
            lines.append("\(index + 1). id: \(task.id)")
            lines.append("   severity: \(task.severity)")
            lines.append("   path: \(task.path)")
            lines.append("   goal: \(task.goal)")
            lines.append("   status: \(task.status.rawValue)")
            lines.append("   failure_count: \(task.failureCount)")
            lines.append("   respawn_count: \(task.respawnCount)")
            if !task.subitems.isEmpty {
                lines.append("   subitems:")
                for sub in task.subitems {
                    lines.append("   - id: \(sub.id)")
                    lines.append("     goal: \(sub.goal)")
                    lines.append("     status: \(sub.status.rawValue)")
                }
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    public static func parse(_ text: String) -> HandoffDocument {
        var statusLine = ""
        var findingsPointer = ""
        var tasks: [LoopTask] = []
        var current: LoopTask?
        var currentSub: LoopSubItem?
        var inSubitems = false

        func flushSub() {
            guard var task = current, let sub = currentSub else { return }
            task.subitems.append(sub)
            current = task
            currentSub = nil
        }

        func flushTask() {
            flushSub()
            if let task = current { tasks.append(task) }
            current = nil
            inSubitems = false
        }

        for raw in text.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "# Handoff" || trimmed == "## Tasks" || trimmed == "(none)" {
                continue
            }
            if trimmed.hasPrefix("Status:") {
                statusLine = Self.value(after: trimmed, key: "Status:")
                continue
            }
            if trimmed.hasPrefix("Findings pointer:") {
                findingsPointer = Self.value(after: trimmed, key: "Findings pointer:")
                continue
            }
            if let id = Self.numberedTaskID(trimmed) {
                flushTask()
                current = LoopTask(
                    id: id, severity: "medium", path: "", goal: "",
                    status: .open)
                inSubitems = false
                continue
            }
            if trimmed == "subitems:" {
                flushSub()
                inSubitems = true
                continue
            }
            if inSubitems, trimmed.hasPrefix("- id:") {
                flushSub()
                let id = Self.value(after: trimmed, key: "- id:")
                currentSub = LoopSubItem(id: id, goal: "", status: .open)
                continue
            }
            guard let (key, fieldValue) = Self.field(trimmed) else { continue }
            if inSubitems, currentSub != nil {
                switch key {
                case "goal": currentSub?.goal = fieldValue
                case "status": currentSub?.status = LoopTaskStatus(rawValue: fieldValue) ?? .open
                default: break
                }
                continue
            }
            guard current != nil else { continue }
            switch key {
            case "severity": current?.severity = fieldValue
            case "path": current?.path = fieldValue
            case "goal": current?.goal = fieldValue
            case "status": current?.status = LoopTaskStatus(rawValue: fieldValue) ?? .open
            case "failure_count": current?.failureCount = Int(fieldValue) ?? 0
            case "respawn_count": current?.respawnCount = Int(fieldValue) ?? 0
            default: break
            }
        }
        flushTask()
        return HandoffDocument(
            statusLine: statusLine,
            findingsPointer: findingsPointer,
            tasks: tasks)
    }

    /// Planner reply lines: `TASK id | severity | path | goal`
    public static func tasks(fromPlannerOutput output: String, fallbackProblem: String, fallbackPath: String) -> [LoopTask] {
        var tasks: [LoopTask] = []
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("TASK ") else { continue }
            let body = String(line.dropFirst(5))
            let parts = body.components(separatedBy: " | ")
            guard parts.count >= 4 else { continue }
            let id = parts[0].trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty else { continue }
            let goal = parts.dropFirst(3).joined(separator: " | ")
            tasks.append(LoopTask(
                id: id,
                severity: parts[1].trimmingCharacters(in: .whitespaces),
                path: parts[2].trimmingCharacters(in: .whitespaces),
                goal: goal,
                status: .open))
        }
        if tasks.isEmpty {
            let goal = fallbackProblem.trimmingCharacters(in: .whitespacesAndNewlines)
            tasks.append(LoopTask(
                id: "T1",
                severity: "high",
                path: fallbackPath,
                goal: goal,
                status: .open))
        }
        return tasks
    }

    public static func applyWorkerLine(_ line: String, to task: inout LoopTask) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("SUBITEM-UPDATE ") {
            let body = String(trimmed.dropFirst("SUBITEM-UPDATE ".count))
            let parts = body.components(separatedBy: " | ")
            guard parts.count >= 2 else { return false }
            let id = parts[0].trimmingCharacters(in: .whitespaces)
            let status = LoopTaskStatus(rawValue: parts[1].trimmingCharacters(in: .whitespaces)) ?? .open
            if let index = task.subitems.firstIndex(where: { $0.id == id }) {
                task.subitems[index].status = status
            }
            return true
        }
        if trimmed.hasPrefix("SUBITEM ") {
            let body = String(trimmed.dropFirst("SUBITEM ".count))
            let parts = body.components(separatedBy: " | ")
            guard parts.count >= 3 else { return false }
            let id = parts[0].trimmingCharacters(in: .whitespaces)
            let status = LoopTaskStatus(rawValue: parts[parts.count - 1].trimmingCharacters(in: .whitespaces)) ?? .open
            let goal = parts.dropFirst().dropLast().joined(separator: " | ")
            if let index = task.subitems.firstIndex(where: { $0.id == id }) {
                task.subitems[index].goal = goal
                task.subitems[index].status = status
            } else {
                task.subitems.append(LoopSubItem(id: id, goal: goal, status: status))
            }
            return true
        }
        return false
    }

    private static func value(after text: String, key: String) -> String {
        guard text.hasPrefix(key) else { return "" }
        return text.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
    }

    private static func field(_ text: String) -> (String, String)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let key = text[..<colon].trimmingCharacters(in: .whitespaces)
        let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !key.contains(" ") else { return nil }
        return (key, value)
    }

    private static func numberedTaskID(_ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"^\d+\.\s+id:\s+(\S+)\s*$"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let idRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[idRange])
    }
}
