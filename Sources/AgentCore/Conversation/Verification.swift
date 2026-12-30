//
//  Verification.swift
//  AgentCore
//
//  Structured record of what the engine has actually verified. Drives
//  evidence-based completion and survives safe-point/restart via Conversation.
//

import Foundation

public enum VerificationCheckType: String, Codable, Sendable {
    case fileRead
    case diff
    case build
    case diagnostics
    case test
    case shell
}

public enum CompletionStatus: String, Codable, Sendable {
    case verified
    case partiallyVerified
    case unverified
    case failed
    case interrupted
    case blocked
}

public struct VerificationEvidence: Codable, Sendable, Equatable {
    public let toolCallID: String
    public let affectedFiles: [String]
    public let revision: Int
    public let checkType: VerificationCheckType
    public let passed: Bool
    public let timestamp: Date

    public init(
        toolCallID: String,
        affectedFiles: [String],
        revision: Int,
        checkType: VerificationCheckType,
        passed: Bool,
        timestamp: Date = Date()
    ) {
        self.toolCallID = toolCallID
        self.affectedFiles = affectedFiles
        self.revision = revision
        self.checkType = checkType
        self.passed = passed
        self.timestamp = timestamp
    }
}

public struct VerificationState: Codable, Sendable, Equatable {
    /// Monotonic revision per edited path (normalized absolute path).
    public var revisions: [String: Int]
    /// Paths edited since their latest successful post-edit verification.
    public var pendingFiles: [String]
    public var evidence: [VerificationEvidence]
    public var completionStatus: CompletionStatus?

    public init(
        revisions: [String: Int] = [:],
        pendingFiles: [String] = [],
        evidence: [VerificationEvidence] = [],
        completionStatus: CompletionStatus? = nil
    ) {
        self.revisions = revisions
        self.pendingFiles = pendingFiles
        self.evidence = evidence
        self.completionStatus = completionStatus
    }

    public var hasPending: Bool { !pendingFiles.isEmpty }
    public var hasEdits: Bool { !revisions.isEmpty }
    public var latestRevision: Int { revisions.values.max() ?? 0 }

    public mutating func recordMutation(
        paths: [String],
        toolCallID: String,
        timestamp: Date = Date()
    ) {
        for path in paths where !path.isEmpty {
            let next = (revisions[path] ?? 0) + 1
            revisions[path] = next
            if !pendingFiles.contains(path) { pendingFiles.append(path) }
            // Old evidence for a changed path is stale; revision checks also filter it.
            evidence.removeAll { $0.affectedFiles.contains(path) }
        }
    }

    public mutating func recordRead(
        path: String,
        toolCallID: String,
        passed: Bool,
        timestamp: Date = Date()
    ) {
        guard !path.isEmpty, let revision = revisions[path] else { return }
        evidence.append(VerificationEvidence(
            toolCallID: toolCallID,
            affectedFiles: [path],
            revision: revision,
            checkType: .fileRead,
            passed: passed,
            timestamp: timestamp))
        if passed {
            pendingFiles.removeAll { $0 == path }
        }
    }

    public mutating func recordCheck(
        _ type: VerificationCheckType,
        passed: Bool,
        files: [String] = [],
        toolCallID: String,
        timestamp: Date = Date()
    ) {
        let revision = latestRevision
        let affected = files.isEmpty ? Array(revisions.keys).sorted() : files
        evidence.append(VerificationEvidence(
            toolCallID: toolCallID,
            affectedFiles: affected,
            revision: revision,
            checkType: type,
            passed: passed,
            timestamp: timestamp))
        if passed {
            switch type {
            case .test, .build, .diagnostics:
                pendingFiles.removeAll()
            case .fileRead, .diff, .shell:
                for file in files { pendingFiles.removeAll { $0 == file } }
            }
        }
    }

    public func hasPassedCheck(_ type: VerificationCheckType) -> Bool {
        let required = latestRevision
        return evidence.contains { entry in
            entry.passed && entry.checkType == type && entry.revision >= required
        }
    }

    public func latestCheckFailed(_ type: VerificationCheckType) -> Bool {
        guard let last = evidence.last(where: { $0.checkType == type }) else { return false }
        return !last.passed
    }

    public var computedStatus: CompletionStatus {
        if !pendingFiles.isEmpty {
            return evidence.contains(where: { $0.passed }) ? .partiallyVerified : .unverified
        }
        if let last = evidence.last, !last.passed { return .failed }
        if revisions.isEmpty { return .verified }
        if hasPassedCheck(.test) || hasPassedCheck(.build) || hasPassedCheck(.diagnostics) {
            return .verified
        }
        if evidence.contains(where: { $0.passed }) { return .partiallyVerified }
        return .unverified
    }
}

public enum VerificationLedger {
    public static func normalizedPath(_ raw: String, workingDirectory: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed as NSString).isAbsolutePath {
            return (trimmed as NSString).standardizingPath
        }
        return workingDirectory.appendingPathComponent(trimmed).standardizedFileURL.path
    }

    /// Classify a shell command as a verification check when it clearly runs tests/builds/checks.
    public static func classifyShellCommand(_ command: String) -> VerificationCheckType? {
        let lower = command.lowercased()
        let testMarkers = [
            "pytest", "vitest", "jest", "mocha", "swift test", "npm test", "pnpm test",
            "yarn test", "go test", "cargo test", "xcodebuild test", "node --test"
        ]
        if testMarkers.contains(where: { lower.contains($0) }) { return .test }
        if lower.contains("check.py") || (lower.contains("python") && lower.contains("check")) {
            return .test
        }
        let buildMarkers = [
            "swift build", "xcodebuild", "cargo build", "npm run build", "pnpm build",
            "yarn build", "tsc", "vite build", "make ", "py_compile", "node --check"
        ]
        if buildMarkers.contains(where: { lower.contains($0) }) { return .build }
        return nil
    }

    /// A concrete check the engine can suggest after edits (permitted execution still goes
    /// through the normal approval/sandbox layer).
    public static func suggestedVerificationCommand(
        projectRoot: URL?,
        pendingFiles: [String]
    ) -> String? {
        guard let root = projectRoot else { return nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: root.appendingPathComponent("Package.swift").path) {
            if fm.fileExists(atPath: root.appendingPathComponent("Tests").path) {
                return "swift test"
            }
            return "swift build"
        }
        if fm.fileExists(atPath: root.appendingPathComponent("Cargo.toml").path) {
            return "cargo test"
        }
        if fm.fileExists(atPath: root.appendingPathComponent("package.json").path) {
            if fm.fileExists(atPath: root.appendingPathComponent("tsconfig.json").path) {
                return "npx tsc --noEmit"
            }
            return "npm test"
        }
        let pyFiles = (pendingFiles + ["check.py"]).filter { $0.hasSuffix(".py") }
        if let check = pyFiles.first(where: { $0.hasSuffix("check.py") }) {
            let name = URL(fileURLWithPath: check).lastPathComponent
            return "python3 \(name)"
        }
        if let first = pyFiles.first {
            return "python3 -m py_compile \(URL(fileURLWithPath: first).lastPathComponent)"
        }
        return nil
    }

    public static func claimsTestsPassed(_ content: String) -> Bool {
        let lower = content.lowercased()
        let markers = ["all tests passed", "tests passed", "tests pass", "test suite passed", "check.py passed"]
        return markers.contains { lower.contains($0) }
    }

    public static func claimsBuildSucceeded(_ content: String) -> Bool {
        let lower = content.lowercased()
        let markers = ["build succeeded", "build passes", "build passed", "compiles cleanly", "compiled successfully"]
        return markers.contains { lower.contains($0) }
    }

    public static func hasUnsupportedClaim(content: String, state: VerificationState?) -> Bool {
        guard let state, state.hasEdits else { return false }
        if claimsTestsPassed(content) && !state.hasPassedCheck(.test) {
            return true
        }
        if claimsBuildSucceeded(content)
            && !state.hasPassedCheck(.build)
            && !state.hasPassedCheck(.diagnostics) {
            return true
        }
        return false
    }

    public static func requiresVerification(
        state: VerificationState?,
        content: String
    ) -> Bool {
        guard let state else { return false }
        if state.hasPending { return true }
        return hasUnsupportedClaim(content: content, state: state)
    }

    /// Replace unsupported success claims with an accurate, unverified report.
    public static func sanitizeUnsupportedClaim(
        _ content: String,
        state: VerificationState?
    ) -> String {
        guard let state, hasUnsupportedClaim(content: content, state: state) else { return content }
        var result = content
        if claimsTestsPassed(content) && !state.hasPassedCheck(.test) {
            let replacement = "I could not verify that the tests pass: no successful test run was recorded after the last edit."
            let patterns = [
                #"(?i)\b(?:done[.!]?\s*)?(?:i\s+ran\s+[^.\n]*?\s+and\s+)?all tests passed[.!]?"#,
                #"(?i)\btests passed[.!]?"#,
                #"(?i)\btests pass[.!]?"#,
                #"(?i)\btest suite passed[.!]?"#,
                #"(?i)\bcheck\.py passed[.!]?"#
            ]
            for pattern in patterns {
                result = result.replacingOccurrences(
                    of: pattern,
                    with: replacement,
                    options: .regularExpression)
            }
            if result == content {
                result += "\n\n\(replacement)"
            }
        }
        if claimsBuildSucceeded(result),
           !state.hasPassedCheck(.build),
           !state.hasPassedCheck(.diagnostics) {
            let replacement = "I could not verify that the build succeeds: no successful build was recorded after the last edit."
            let patterns = [
                #"(?i)\bbuild succeeded[.!]?"#,
                #"(?i)\bbuild passed[.!]?"#,
                #"(?i)\bbuild passes[.!]?"#,
                #"(?i)\bcompiled successfully[.!]?"#,
                #"(?i)\bcompiles cleanly[.!]?"#
            ]
            for pattern in patterns {
                result = result.replacingOccurrences(
                    of: pattern,
                    with: replacement,
                    options: .regularExpression)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func finalizeStatus(conversation: inout Conversation, outcome: CompletionStatus? = nil) {
        var state = conversation.verification ?? VerificationState()
        state.completionStatus = outcome ?? state.computedStatus
        conversation.verification = state
    }
}
