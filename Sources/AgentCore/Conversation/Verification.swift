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
    /// Nil for older serialized rows. A selective check cannot certify the project.
    public let scoped: Bool?

    public init(
        toolCallID: String,
        affectedFiles: [String],
        revision: Int,
        checkType: VerificationCheckType,
        passed: Bool,
        timestamp: Date = Date(),
        scoped: Bool? = nil
    ) {
        self.toolCallID = toolCallID
        self.affectedFiles = affectedFiles
        self.revision = revision
        self.checkType = checkType
        self.passed = passed
        self.timestamp = timestamp
        self.scoped = scoped
    }
}

public struct VerificationState: Codable, Sendable, Equatable {
    /// Last project revision that touched each normalized path.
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

    /// A project check can depend on a file that did not exist at check time.
    /// Keep outstanding edits and per-file inspections across the boundary.
    mutating func invalidateProjectChecks() {
        evidence.removeAll { $0.checkType != .fileRead }
        completionStatus = nil
    }

    public mutating func recordMutation(
        paths: [String],
        toolCallID: String,
        timestamp: Date = Date()
    ) {
        let changed = Set(paths.filter { !$0.isEmpty })
        guard !changed.isEmpty else { return }
        invalidateProjectChecks()
        evidence.removeAll { !changed.isDisjoint(with: $0.affectedFiles) }
        let current = latestRevision
        let next = current == Int.max ? current : current + 1
        for path in paths where !path.isEmpty {
            revisions[path] = next
            if !pendingFiles.contains(path) { pendingFiles.append(path) }
        }
    }

    public mutating func recordRead(
        path: String,
        toolCallID: String,
        passed: Bool,
        timestamp: Date = Date()
    ) {
        guard !path.isEmpty, let revision = revisions[path] else { return }
        completionStatus = nil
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
        timestamp: Date = Date(),
        scoped: Bool = false
    ) {
        let revision = latestRevision
        let limited = scoped || !files.isEmpty
        let affected = limited ? files : Array(revisions.keys).sorted()
        completionStatus = nil
        evidence.append(VerificationEvidence(
            toolCallID: toolCallID,
            affectedFiles: affected,
            revision: revision,
            checkType: type,
            passed: passed,
            timestamp: timestamp,
            scoped: limited ? true : nil))
        if passed {
            switch type {
            case .test, .build, .diagnostics:
                let checked = Set(affected)
                pendingFiles.removeAll { checked.contains($0) }
            case .fileRead, .diff, .shell:
                for file in files { pendingFiles.removeAll { $0 == file } }
            }
        }
    }

    public func hasPassedCheck(_ type: VerificationCheckType) -> Bool {
        guard let last = evidence.last(where: { $0.checkType == type }),
              last.passed, last.scoped != true, last.revision == latestRevision else { return false }
        return Set(last.affectedFiles).isSuperset(of: revisions.keys)
    }

    public func latestCheckFailed(_ type: VerificationCheckType) -> Bool {
        guard let last = evidence.last(where: { $0.checkType == type }) else { return false }
        return !last.passed
    }

    public var computedStatus: CompletionStatus {
        let checks: [VerificationCheckType] = [.test, .build, .diagnostics]
        if checks.contains(where: latestCheckFailed) { return .failed }
        if !pendingFiles.isEmpty {
            return evidence.contains(where: { $0.passed }) ? .partiallyVerified : .unverified
        }
        if let last = evidence.last, !last.passed { return .failed }
        if checks.contains(where: hasPassedCheck) { return .verified }
        if evidence.contains(where: { $0.passed }) { return .partiallyVerified }
        return .unverified
    }

    mutating func recordShell(command: String?, background: Bool, result: ToolResult, id: String) {
        guard !background, let command, let kind = VerificationLedger.classifyShellCommand(command) else {
            // A job may still be running. Other commands can edit the workspace
            // without reporting mutatedPaths, so require new project checks.
            invalidateProjectChecks()
            return
        }
        // Hooks can rewrite tool inputs. Bind the exit code to the actual command.
        let sameCommand = result.extras["shell_command"] == command
        if !sameCommand { invalidateProjectChecks() }
        let emptySuite = kind == .test && result.content.range(
            of: #"(?im)^\s*(?:no tests? (?:found|ran|collected)|ran 0 tests?\b|executed 0 tests?\b|tests[ :]+0\b|# tests 0\b)"#,
            options: .regularExpression) != nil
        let passed = !result.isError && sameCommand && result.extras["shell_exit_code"] == "0" && !emptySuite
        recordCheck(kind, passed: passed, toolCallID: id)
    }

    mutating func recordDiagnostics(_ result: ToolResult, id: String, root: URL) {
        if let raw = result.extras["diagnostics_files"],
           let selected = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
            let files = selected.map { VerificationLedger.normalizedPath($0, workingDirectory: root) }
            recordCheck(.diagnostics, passed: !result.isError && !files.isEmpty, files: files, toolCallID: id, scoped: true)
            return
        }
        let extensions: Set<String>
        switch result.extras["diagnostics_project"] {
        case "swift": extensions = ["swift"]
        case "typescript": extensions = ["ts", "tsx", "mts", "cts"]
        default:
            recordCheck(.diagnostics, passed: false, toolCallID: id, scoped: true)
            return
        }
        let checked = revisions.keys.filter { extensions.contains(($0 as NSString).pathExtension) }
        let partial = checked.count != revisions.count
        recordCheck(.diagnostics, passed: !result.isError, files: partial ? checked : [], toolCallID: id, scoped: partial)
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

    /// Only grant project-wide credit for simple foreground invocations. A command
    /// that prints, filters, lists or masks a check is not evidence for the suite.
    public static func classifyShellCommand(_ command: String) -> VerificationCheckType? {
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let invocation = words.joined(separator: " ")
        switch invocation {
        case "swift test", "swift test -q", "cargo test", "cargo test --quiet", "go test ./...",
             "xcodebuild test", "node --test", "npm test", "npm run test", "npm test -- --runInBand",
             "pnpm test", "pnpm run test", "yarn test", "yarn run test", "make test",
             "python check.py", "python3 check.py", "python -m unittest", "python3 -m unittest":
            return .test
        case "swift build", "swift build -q", "swift build --disable-automatic-resolution", "cargo build", "cargo build --release", "xcodebuild build",
             "npm run build", "pnpm build", "pnpm run build", "yarn build", "yarn run build", "make build":
            return .build
        case "tsc --noEmit", "npx tsc --noEmit", "./node_modules/.bin/tsc --noEmit", "cargo check", "cargo check --offline":
            return .diagnostics
        default:
            if invocation.range(of: #"\A(?:python3? -m )?pytest(?: -q|-v)?\z"#, options: .regularExpression) != nil ||
               invocation.range(of: #"\A(?:npx |pnpm exec |\./node_modules/\.bin/)?(?:vitest (?:run|--run)|jest(?: --runInBand)?|mocha)\z"#, options: .regularExpression) != nil {
                return .test
            }
            return nil
        }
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
            if fm.fileExists(atPath: root.appendingPathComponent("tsconfig.json").path),
               fm.isExecutableFile(atPath: root.appendingPathComponent("node_modules/.bin/tsc").path) {
                return "./node_modules/.bin/tsc --noEmit"
            }
            return "npm test"
        }
        if fm.fileExists(atPath: root.appendingPathComponent("check.py").path) {
            return "python3 check.py"
        }
        for file in pendingFiles where file.hasSuffix(".py") {
            let path = normalizedPath(file, workingDirectory: root)
            let prefix = root.standardizedFileURL.path + "/"
            guard path.hasPrefix(prefix), fm.fileExists(atPath: path) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard relative.range(of: #"\A[A-Za-z0-9_./-]+\z"#, options: .regularExpression) != nil else { continue }
            return "python3 -m py_compile ./\(relative)"
        }
        return nil
    }

    // Match one assertion at a time. Never run a second replacement over the
    // explanation we just generated. Group 1 identifies test (vs build) claims.
    private static let assertion = try! NSRegularExpression(pattern:
        #"(?i)\b(?:done[.!]?[ \t]+)?(?:i[ \t]+ran[ \t]+(?:check\.py|the tests)[ \t]+and[ \t]+)?(?:((?:all[ \t]+)?(?:[1-9]\d*[ \t]+)?(?:tests?|test[ \t]+suite|check\.py|pytest|vitest)[`*:]*(?:[ \t]+(?:are|have|has|is))?(?:[ \t]+all)?[ \t]+[`*]*(?:pass(?:ed|es|ing)?|green|succeeded)|passed[ \t]+(?:all[ \t]+)?(?:the[ \t]+)?tests)|build[`*:]*(?:[ \t]+(?:has|is))?[ \t]+[`*]*(?:succeeded|successful|green|pass(?:ed|es|ing)?)|compiled[ \t]+successfully|compiles[ \t]+cleanly)\b(?![?])[.!]?"#)
    private static let qualification = try! NSRegularExpression(pattern:
        #"(?i)\b(?:no|zero|0|if|unless|whether|until|when|not|never|can['’]t|cannot|couldn['’]t|didn['’]t|don['’]t|shouldn['’]t|unable to|too early to|failed to|ensure|make sure|example|literal|print|quote)(?:[ \t]+(?:say|claim|confirm|verify|tell|report|know|that|the|all)){0,4}[ \t\"'`*“‘:(]*\z"#)
    private static let code = try! NSRegularExpression(pattern:
        #"(?ms)^[ \t]*(```|~~~).*?(?:^[ \t]*\1[^\r\n]*|\z)|`[^`\r\n]+`|\b(?:print|console\.log)\([\"'][^\r\n]*?[\"']\)"#)

    private static func claims(_ content: String) -> [(NSRange, VerificationCheckType)] {
        let text = content as NSString
        let range = NSRange(location: 0, length: text.length)
        let matches = assertion.matches(in: content, range: range)
        guard !matches.isEmpty else { return [] }
        let literals = code.matches(in: content, range: range)
        return matches.compactMap { match in
            if literals.contains(where: { NSLocationInRange(match.range.location, $0.range) && NSMaxRange(match.range) <= NSMaxRange($0.range) }) { return nil }
            let prefix = NSRange(location: max(0, match.range.location - 100), length: min(100, match.range.location))
            if qualification.firstMatch(in: content, range: prefix) != nil { return nil }
            return (match.range, match.range(at: 1).location == NSNotFound ? .build : .test)
        }
    }

    public static func claimsTestsPassed(_ content: String) -> Bool { claims(content).contains { $0.1 == .test } }

    public static func claimsBuildSucceeded(_ content: String) -> Bool { claims(content).contains { $0.1 == .build } }

    public static func hasUnsupportedClaim(content: String, state: VerificationState?) -> Bool {
        claims(content).contains { state?.hasPassedCheck($0.1) != true }
    }

    public static func requiresVerification(
        state: VerificationState?,
        content: String
    ) -> Bool {
        if state?.hasPending == true { return true }
        return hasUnsupportedClaim(content: content, state: state)
    }

    /// Replace unsupported success claims with an accurate, unverified report.
    public static func sanitizeUnsupportedClaim(
        _ content: String,
        state: VerificationState?
    ) -> String {
        let unsupported = claims(content).filter { state?.hasPassedCheck($0.1) != true }
        guard !unsupported.isEmpty else { return content }
        let result = NSMutableString(string: content)
        for (range, type) in unsupported.reversed() {
            let subject = type == .test ? "a passing test run" : "a successful build"
            let failure = state?.latestCheckFailed(type) == true ? " The latest check failed or was blocked." : ""
            result.replaceCharacters(in: range, with: "I could not verify \(subject).\(failure)")
        }
        return result as String
    }

    /// Stream ordinary text immediately. Hold a potential assertion until the
    /// line ends so a success split across provider chunks cannot flash in the UI.
    struct TextStream {
        let state: VerificationState?
        private var pending = ""
        private var prefix = ""
        private var holding = false
        private var fence: String?
        private static let leads = ["all", "done", "test", "tests", "build", "compiled", "compiles", "check", "pytest", "vitest", "passed"]
        private static let start = try! NSRegularExpression(pattern:
            #"(?i)\b(?:all|done|tests?|build|compiled|compiles|check|pytest|vitest|passed|[1-9]\d*|i[ \t]+ran)\b|[`~]"#)
        private static let partialRun = try! NSRegularExpression(pattern: #"(?i)\bi(?:[ \t]+r?a?)?\z"#)

        init(state: VerificationState?) { self.state = state }

        mutating func append(_ delta: String) -> String {
            var output = ""
            var rest = delta[...]
            while let end = rest.firstIndex(where: { $0.isNewline }) {
                pending += rest[...end]
                output += flush()
                rest = rest[rest.index(after: end)...]
            }
            pending += rest
            guard !holding, !pending.isEmpty else { return output }
            let range = NSRange(pending.startIndex..., in: pending)
            holding = Self.start.firstMatch(in: pending, range: range) != nil
            let last = String(pending.reversed().prefix(while: \.isLetter).reversed()).lowercased()
            if holding || Self.partialRun.firstMatch(in: pending, range: range) != nil ||
                (!last.isEmpty && Self.leads.contains(where: { $0.hasPrefix(last) })) {
                return output
            }
            output += pending
            prefix = String((prefix + pending).suffix(100))
            pending = ""
            return output
        }

        mutating func flush() -> String {
            defer { prefix = ""; pending = ""; holding = false }
            guard !pending.isEmpty else { return "" }
            let line = prefix + pending
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let fence {
                if trimmed.hasPrefix(fence) { self.fence = nil }
                return pending
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                return pending
            }
            let clean = sanitizeUnsupportedClaim(line, state: state)
            return clean.hasPrefix(prefix) ? String(clean.dropFirst(prefix.count)) : clean
        }
    }

    public static func finalizeStatus(conversation: inout Conversation, outcome: CompletionStatus? = nil) {
        var state = conversation.verification ?? VerificationState()
        state.completionStatus = outcome ?? state.computedStatus
        conversation.verification = state
    }
}
