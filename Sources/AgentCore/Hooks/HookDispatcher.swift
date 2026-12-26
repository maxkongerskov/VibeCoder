//
//  HookDispatcher.swift
//  File-based hooks (Grok / Claude Code–style v1 tools + v2 lifecycle).
//
//  Runtime discovery (default — ZCode supply-chain stance):
//    ~/.vibecoder/hooks/  then  ~/.grok/hooks/
//    else lone ~/.vibecoder/hooks.json  /  ~/.grok/hooks.json
//  Project/worktree `.vibecoder/hooks` and `.grok/hooks` are NOT executed
//  unless opted in (no Settings editor required), first match wins:
//    1. `allowProjectFileHooks` / `setAllowProjectFileHooksOverride`
//    2. env `VIBECODER_ALLOW_PROJECT_HOOKS` (1/true/yes/on)
//    3. user marker `~/.vibecoder/allow-project-hooks` or
//       `~/.grok/allow-project-hooks`
//
//  Layers (pre-tool, first deny wins):
//    1. deny-tools.txt — exact tool name or `*` per line (# comments)
//    2. Command runners from hooks.json / config.json
//
//  Events:
//    Tool: PreToolUse / PostToolUse
//    Lifecycle (v2): SessionStart, UserPromptSubmit, Stop, Notification
//    Wired (Wave 4 helpers + ask/registry/MCP call sites):
//      PermissionRequest, PostToolUseFailure
//
//  Nested (Claude/Grok/ZCode-compatible keys):
//    {
//      "hooks": {
//        "PreToolUse":  [{ "matcher": "run_shell", "hooks": [{ "type": "command", "command": "block.sh" }] }],
//        "PostToolUse": [{ "matcher": "edit_file",  "hooks": [{ "type": "command", "command": "lint.sh" }] }],
//        "SessionStart": [{ "hooks": [{ "type": "command", "command": "setup.sh" }] }],
//        "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "guard.sh" }] }],
//        "Stop": [{ "hooks": [{ "type": "command", "command": "notify.sh" }] }],
//        "Notification": [{ "matcher": "idle_prompt", "hooks": [{ "type": "command", "command": "n.sh" }] }],
//        "PermissionRequest": [{ "matcher": "run_shell", "hooks": [{ "type": "command", "command": "ask.sh" }] }],
//        "PostToolUseFailure": [{ "hooks": [{ "type": "command", "command": "fail.sh" }] }]
//      }
//    }
//
//  Flat tool keys still work: { "pre": [...], "post": [...] }
//  Flat lifecycle aliases: session_start / user_prompt_submit / stop / notification
//
//  Command protocol:
//    - stdin: JSON envelope { tool_name?, hook_event_name, phase, payload, cwd, … }
//    - env: VIBECODER_PROJECT_DIR, CLAUDE_PROJECT_DIR, GROK_WORKSPACE_ROOT,
//           VIBECODER_HOOK_EVENT, VIBECODER_HOOK_TOOL, VIBECODER_HOOK_NAME
//    - exit 0 + empty stdout → allow (no decision)
//    - exit 2 → deny (stderr/stdout as reason) — blocks tool or turn when wired
//    - stdout JSON: { "decision": "allow"|"deny"|"block"|"approve", "reason": "..." }
//      or Claude-style hookSpecificOutput.permissionDecision (allow|ask|deny)
//      Stop: { "continue": true, "additionalContext"|"additional_context": "..." }
//      PreToolUse: { "updatedInput"|"updated_input": {…}|"{…}", "permissionDecision": "allow"|"ask"|"deny" }
//    - decision: block / exit 2 → deny (no Stop continuation)
//    - spawn/timeout/parse failures → fail-open (allow) + log
//    - AgentLoop must call stopDetailed / preToolDetailed (see docs/parity-wip/hooks.md)
//

import Foundation

// MARK: - Concurrent pipe capture (Swift 6)

/// Thread-safe Data accumulator for process pipe readability handlers.
/// Handlers run concurrently; locals cannot be mutated from those closures.
private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if storage.count < limit {
            storage.append(chunk.prefix(limit - storage.count))
        }
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - Public types

public struct HookEvent: Sendable, Equatable {
    public var toolName: String
    public var phase: Phase
    public var payload: String
    public enum Phase: String, Sendable { case pre, post }
    public init(toolName: String, phase: Phase, payload: String) {
        self.toolName = toolName
        self.phase = phase
        self.payload = payload
    }
}

public struct HookDecision: Sendable, Equatable {
    public var allow: Bool
    public var message: String?
    public static let allow = HookDecision(allow: true, message: nil)
    public static func deny(_ msg: String) -> HookDecision {
        HookDecision(allow: false, message: msg)
    }
    public static func allowWithMessage(_ msg: String) -> HookDecision {
        HookDecision(allow: true, message: msg)
    }
}

/// Stop-hook structured result. `continue: true` + non-empty additionalContext
/// forces another model step; AgentLoop must honor at most
/// `HookDispatcher.maxStopContinuations` times.
public struct StopHookResult: Sendable, Equatable {
    public var allow: Bool
    public var shouldContinue: Bool
    public var additionalContext: String?
    public var message: String?

    public init(
        allow: Bool,
        shouldContinue: Bool = false,
        additionalContext: String? = nil,
        message: String? = nil
    ) {
        self.allow = allow
        self.shouldContinue = shouldContinue
        self.additionalContext = additionalContext
        self.message = message
    }

    public static let allow = StopHookResult(
        allow: true, shouldContinue: false, additionalContext: nil, message: nil)

    public func asHookDecision() -> HookDecision {
        if allow {
            if let message, !message.isEmpty { return .allowWithMessage(message) }
            return .allow
        }
        return .deny(message ?? "Denied by hook")
    }
}

/// PreToolUse structured result. `updatedInput` rewrites tool args;
/// `permissionDecision` is `allow` | `ask` | `deny`.
public struct PreToolHookResult: Sendable, Equatable {
    public var allow: Bool
    public var permissionDecision: String?
    public var updatedInputJSON: String?
    public var additionalContext: String?
    public var message: String?

    public init(
        allow: Bool,
        permissionDecision: String? = nil,
        updatedInputJSON: String? = nil,
        additionalContext: String? = nil,
        message: String? = nil
    ) {
        self.allow = allow
        self.permissionDecision = permissionDecision
        self.updatedInputJSON = updatedInputJSON
        self.additionalContext = additionalContext
        self.message = message
    }

    public static let allow = PreToolHookResult(
        allow: true,
        permissionDecision: nil,
        updatedInputJSON: nil,
        additionalContext: nil,
        message: nil
    )

    public func asHookDecision() -> HookDecision {
        if allow {
            if let message, !message.isEmpty { return .allowWithMessage(message) }
            return .allow
        }
        return .deny(message ?? "Denied by hook")
    }
}

/// Shared PreToolUse apply result for ToolRegistry and the MCP path.
/// `deny` and `ask` fail closed (no permission-sheet broker on this path).
public struct AppliedPreToolDecision: Sendable, Equatable {
    public var denyMessage: String?
    public var updatedInputJSON: String?

    public init(denyMessage: String? = nil, updatedInputJSON: String? = nil) {
        self.denyMessage = denyMessage
        self.updatedInputJSON = updatedInputJSON
    }

    public var isDenied: Bool { denyMessage != nil }
}

// MARK: - Config models

public struct HookHandlerSpec: Equatable, Sendable {
    public var type: String
    public var command: String
    /// Timeout in seconds (default 5).
    public var timeoutSeconds: TimeInterval
    public var name: String

    public init(
        type: String = "command",
        command: String,
        timeoutSeconds: TimeInterval = 5,
        name: String = "command-0"
    ) {
        self.type = type
        self.command = command
        self.timeoutSeconds = timeoutSeconds
        self.name = name
    }
}

public struct HookMatcherGroup: Equatable, Sendable {
    /// Tool-name matcher: empty/`*` = all; `a|b` exact alternatives; else unanchored regex.
    public var matcher: String?
    public var handlers: [HookHandlerSpec]

    public init(matcher: String? = nil, handlers: [HookHandlerSpec]) {
        self.matcher = matcher
        self.handlers = handlers
    }
}

public struct HookConfigFile: Equatable, Sendable {
    public var pre: [HookMatcherGroup]
    public var post: [HookMatcherGroup]
    /// v2 lifecycle (Claude/Grok nested keys).
    public var sessionStart: [HookMatcherGroup]
    public var userPromptSubmit: [HookMatcherGroup]
    public var stop: [HookMatcherGroup]
    public var notification: [HookMatcherGroup]
    /// ZCode events — parsed so config.json can declare them without crashing.
    public var permissionRequest: [HookMatcherGroup]
    public var postToolUseFailure: [HookMatcherGroup]
    /// G1 additions (CC-compatible). Parsed fail-open like the rest.
    public var postToolBatch: [HookMatcherGroup]
    public var sessionEnd: [HookMatcherGroup]
    public var stopFailure: [HookMatcherGroup]
    public var subagentStart: [HookMatcherGroup]
    public var subagentStop: [HookMatcherGroup]
    /// G4 compaction hooks (matcher subject = trigger "manual"/"auto").
    public var preCompact: [HookMatcherGroup]
    public var postCompact: [HookMatcherGroup]

    public init(
        pre: [HookMatcherGroup] = [],
        post: [HookMatcherGroup] = [],
        sessionStart: [HookMatcherGroup] = [],
        userPromptSubmit: [HookMatcherGroup] = [],
        stop: [HookMatcherGroup] = [],
        notification: [HookMatcherGroup] = [],
        permissionRequest: [HookMatcherGroup] = [],
        postToolUseFailure: [HookMatcherGroup] = [],
        postToolBatch: [HookMatcherGroup] = [],
        sessionEnd: [HookMatcherGroup] = [],
        stopFailure: [HookMatcherGroup] = [],
        subagentStart: [HookMatcherGroup] = [],
        subagentStop: [HookMatcherGroup] = [],
        preCompact: [HookMatcherGroup] = [],
        postCompact: [HookMatcherGroup] = []
    ) {
        self.pre = pre
        self.post = post
        self.sessionStart = sessionStart
        self.userPromptSubmit = userPromptSubmit
        self.stop = stop
        self.notification = notification
        self.permissionRequest = permissionRequest
        self.postToolUseFailure = postToolUseFailure
        self.postToolBatch = postToolBatch
        self.sessionEnd = sessionEnd
        self.stopFailure = stopFailure
        self.subagentStart = subagentStart
        self.subagentStop = subagentStop
        self.preCompact = preCompact
        self.postCompact = postCompact
    }

    public static let empty = HookConfigFile()
}

// MARK: - Dispatcher

public enum HookDispatcher {

    public static let defaultTimeoutSeconds: TimeInterval = 5
    /// Exit code that means explicit deny (Claude/Grok convention).
    public static let denyExitCode = 2
    /// Max stdout/stderr bytes retained for decision parsing.
    public static let maxCaptureBytes = 64 * 1024
    /// ZCode `KNi`: AgentLoop must honor Stop `continue` at most this many times.
    public static let maxStopContinuations = 3

    public static let eventSessionStart = "SessionStart"
    public static let eventUserPromptSubmit = "UserPromptSubmit"
    public static let eventPreToolUse = "PreToolUse"
    public static let eventPermissionRequest = "PermissionRequest"
    public static let eventPostToolUse = "PostToolUse"
    public static let eventPostToolUseFailure = "PostToolUseFailure"
    public static let eventStop = "Stop"
    public static let eventNotification = "Notification"

    // G1 additions — CC 2.1.341-compatible names (S2b/S16 evidence; campaign
    // HANDOFF/claude-parity-2026-12-11, specs/G1-hooks.md).
    public static let eventPostToolBatch = "PostToolBatch"
    public static let eventSessionEnd = "SessionEnd"
    public static let eventStopFailure = "StopFailure"
    public static let eventSubagentStart = "SubagentStart"
    public static let eventSubagentStop = "SubagentStop"
    // G4 additions — landed with the compaction work (Phase 3); matcher
    // subject is the trigger string ("manual" / "auto"), CC-compatible.
    public static let eventPreCompact = "PreCompact"
    public static let eventPostCompact = "PostCompact"

    // MARK: Discovery

    /// Serializes hook log writes (batch tool dispatch can race appendLog).
    private static let logLock = NSLock()
    private static let policyLock = NSLock()
    // policyLock serializes policy state (Swift 6: lock is the safety).
    nonisolated(unsafe) private static var _allowProjectFileHooksOverride: Bool?
    nonisolated(unsafe) private static var _homeOverride: URL?
    nonisolated(unsafe) private static var _environmentOverride: [String: String]?

    /// Env key so users/CI can opt into project hooks without Settings.
    public static let allowProjectFileHooksEnvironmentKey = "VIBECODER_ALLOW_PROJECT_HOOKS"
    /// Marker filename under `~/.vibecoder/` or `~/.grok/`.
    public static let allowProjectFileHooksMarkerName = "allow-project-hooks"

    /// Effective project-hook policy. Default false. Set this (or
    /// `setAllowProjectFileHooksOverride`) to force a value for tests /
    /// process lifetime. `nil` override falls through to env, then marker file.
    public static var allowProjectFileHooks: Bool {
        get { resolvesAllowProjectFileHooks() }
        set { setAllowProjectFileHooksOverride(newValue) }
    }

    /// `nil` restores env / marker / default resolution.
    public static func setAllowProjectFileHooksOverride(_ value: Bool?) {
        policyLock.lock()
        _allowProjectFileHooksOverride = value
        policyLock.unlock()
    }

    /// Test seam. Production reads `ProcessInfo.processInfo.environment`.
    public static func setProcessEnvironmentOverride(_ env: [String: String]?) {
        policyLock.lock()
        _environmentOverride = env
        policyLock.unlock()
    }

    public static func resolvesAllowProjectFileHooks() -> Bool {
        policyLock.lock()
        let explicit = _allowProjectFileHooksOverride
        let envOverride = _environmentOverride
        policyLock.unlock()
        if let explicit { return explicit }

        let env = envOverride ?? ProcessInfo.processInfo.environment
        if let raw = env[allowProjectFileHooksEnvironmentKey], isTruthyEnv(raw) {
            return true
        }

        let home = hooksHomeDirectory()
        let markers = [
            home.appendingPathComponent(".vibecoder/\(allowProjectFileHooksMarkerName)"),
            home.appendingPathComponent(".grok/\(allowProjectFileHooksMarkerName)"),
        ]
        return markers.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func isTruthyEnv(_ raw: String) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }

    /// Test seam. Production uses `FileManager.homeDirectoryForCurrentUser`.
    public static func setHooksHomeDirectoryOverride(_ url: URL?) {
        policyLock.lock()
        _homeOverride = url
        policyLock.unlock()
    }

    public static func hooksHomeDirectory() -> URL {
        policyLock.lock()
        defer { policyLock.unlock() }
        return _homeOverride ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// Runtime hooks directory. Default: user-scope only.
    /// Does **not** create `.vibecoder/hooks`.
    ///
    /// When `allowProjectFileHooks` is true, first existing project/worktree
    /// dir wins (legacy). Otherwise only `userHooksDir()` is used.
    public static func hooksDir(projectRoot: URL?, worktreeRoot: URL? = nil) -> URL? {
        if allowProjectFileHooks,
           let dir = projectHooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) {
            return dir
        }
        return userHooksDir()
    }

    /// Existing project/worktree hook dir for Settings load/save. Not executed
    /// unless `allowProjectFileHooks` is true.
    public static func projectHooksDir(projectRoot: URL?, worktreeRoot: URL? = nil) -> URL? {
        for root in [projectRoot, worktreeRoot].compactMap({ $0 }) {
            if let dir = existingHooksDir(under: root) { return dir }
        }
        return nil
    }

    /// User-scope hook dir: `~/.vibecoder/hooks`, `~/.grok/hooks`, or the
    /// parent of a lone `hooks.json` in those folders.
    public static func userHooksDir() -> URL? {
        existingUserHooksDir(under: hooksHomeDirectory())
    }

    private static func existingHooksDir(under root: URL) -> URL? {
        let a = root.appendingPathComponent(".vibecoder/hooks", isDirectory: true)
        if FileManager.default.fileExists(atPath: a.path) { return a }
        let b = root.appendingPathComponent(".grok/hooks", isDirectory: true)
        if FileManager.default.fileExists(atPath: b.path) { return b }
        return nil
    }

    private static func existingUserHooksDir(under home: URL) -> URL? {
        let dirs = [
            home.appendingPathComponent(".vibecoder/hooks", isDirectory: true),
            home.appendingPathComponent(".grok/hooks", isDirectory: true),
        ]
        for dir in dirs {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
               isDir.boolValue {
                return dir
            }
        }
        let files = [
            (home.appendingPathComponent(".vibecoder/hooks.json", isDirectory: false),
             home.appendingPathComponent(".vibecoder", isDirectory: true)),
            (home.appendingPathComponent(".grok/hooks.json", isDirectory: false),
             home.appendingPathComponent(".grok", isDirectory: true)),
        ]
        for (file, dir) in files {
            if FileManager.default.fileExists(atPath: file.path) { return dir }
        }
        return nil
    }

    /// Resolve config path if present under hooks dir.
    public static func configURL(hooksDir: URL) -> URL? {
        let names = ["hooks.json", "config.json"]
        for name in names {
            let url = hooksDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    // MARK: Pre / Post

    /// Pre-tool: deny-tools.txt then matching command runners. First deny wins.
    /// Wraps `preToolDetailed` — deny still deny, allow still allow.
    public static func preTool(
        toolName: String,
        argumentsSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        preToolDetailed(
            toolName: toolName,
            argumentsSummary: argumentsSummary,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot
        ).asHookDecision()
    }

    /// Pre-tool with ZCode fields: `updatedInput`, `permissionDecision` (allow|ask|deny),
    /// `additionalContext`. First deny / `permissionDecision: deny` / exit 2 wins.
    public static func preToolDetailed(
        toolName: String,
        argumentsSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> PreToolHookResult {
        guard let dir = hooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) else {
            return .allow
        }

        if let deny = denyToolsDecision(toolName: toolName, hooksDir: dir) {
            appendLog(hooksDir: dir, phase: "pre", line: "deny-tools \(toolName)")
            return PreToolHookResult(
                allow: false,
                permissionDecision: "deny",
                message: deny.message
            )
        }

        appendLog(
            hooksDir: dir,
            phase: "pre",
            line: "\(toolName) \(argumentsSummary.prefix(120))"
        )

        let cwd = worktreeRoot ?? projectRoot ?? dir.deletingLastPathComponent()
        let config = loadConfig(hooksDir: dir)
        var merged = PreToolHookResult.allow
        var sawAsk = false
        for group in config.pre where matcherMatches(group.matcher, toolName: toolName, payload: argumentsSummary) {
            for handler in group.handlers {
                let result = runPreToolHandler(
                    handler,
                    toolName: toolName,
                    payload: argumentsSummary,
                    hooksDir: dir,
                    cwd: cwd
                )
                if !result.allow {
                    appendLog(
                        hooksDir: dir,
                        phase: "pre",
                        line: "command-deny \(handler.name) \(toolName): \(result.message ?? "")"
                    )
                    return result
                }
                if result.permissionDecision?.lowercased() == "ask" {
                    sawAsk = true
                }
                if let json = result.updatedInputJSON, !json.isEmpty {
                    merged.updatedInputJSON = json
                }
                merged.additionalContext = mergeContext(
                    merged.additionalContext, result.additionalContext)
                if let msg = result.message, !msg.isEmpty {
                    merged.message = msg
                }
                if let pd = result.permissionDecision, !pd.isEmpty,
                   pd.lowercased() != "ask" {
                    merged.permissionDecision = pd
                }
            }
        }
        if sawAsk {
            merged.permissionDecision = "ask"
        }
        return merged
    }

    /// Post-tool: observability log + command runners. Explicit deny can flag the result.
    @discardableResult
    public static func postTool(
        toolName: String,
        resultSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        guard let dir = hooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) else {
            return .allow
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        appendLog(
            hooksDir: dir,
            phase: "post",
            line: "\(toolName) \(resultSummary.prefix(160))"
        )

        let cwd = worktreeRoot ?? projectRoot ?? dir.deletingLastPathComponent()
        let config = loadConfig(hooksDir: dir)
        var lastMessage: String?
        for group in config.post where matcherMatches(group.matcher, toolName: toolName, payload: resultSummary) {
            for handler in group.handlers {
                let decision = runHandler(
                    handler,
                    eventName: "PostToolUse",
                    toolName: toolName,
                    payload: resultSummary,
                    hooksDir: dir,
                    cwd: cwd
                )
                if let msg = decision.message, !msg.isEmpty {
                    lastMessage = msg
                }
                if !decision.allow {
                    appendLog(
                        hooksDir: dir,
                        phase: "post",
                        line: "command-deny \(handler.name) \(toolName): \(decision.message ?? "")"
                    )
                    return decision
                }
            }
        }
        if let lastMessage {
            return .allowWithMessage(lastMessage)
        }
        return .allow
    }

    // MARK: Lifecycle (v2)

    /// Session start (first turn of a conversation, or explicit caller).
    /// Deny blocks the turn when the call site honors the decision.
    @discardableResult
    public static func sessionStart(
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        payload: String = ""
    ) -> HookDecision {
        runLifecycle(
            eventName: "SessionStart",
            groups: { $0.sessionStart },
            payload: payload,
            subject: "*",
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "session_start"
        )
    }

    /// User submitted a prompt. Deny can block the turn (wire in App / PB2).
    @discardableResult
    public static func userPromptSubmit(
        prompt: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        runLifecycle(
            eventName: "UserPromptSubmit",
            groups: { $0.userPromptSubmit },
            payload: prompt,
            subject: "*",
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "user_prompt_submit",
            extraEnvelope: [
                "prompt": String(prompt.prefix(8_000))
            ]
        )
    }

    /// Agent turn ended (completed, cancelled, cap, error reason string).
    /// Deny is recorded but typically non-blocking after the turn has finished.
    /// Wraps `stopDetailed` — deny still deny, allow still allow (drops `continue`).
    @discardableResult
    public static func stop(
        reason: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        stopDetailed(
            reason: reason,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot
        ).asHookDecision()
    }

    /// Stop with ZCode `continue` + `additionalContext`. AgentLoop must call this
    /// (not `stop`) when deciding whether to force another model step.
    public static func stopDetailed(
        reason: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> StopHookResult {
        guard let dir = hooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) else {
            return .allow
        }
        appendLog(
            hooksDir: dir,
            phase: "stop",
            line: "\(eventStop) \(reason.prefix(160))"
        )
        let cwd = lifecycleCWD(projectRoot: projectRoot, worktreeRoot: worktreeRoot, hooksDir: dir)
        let config = loadConfig(hooksDir: dir)
        var merged = StopHookResult.allow
        for group in config.stop where matcherMatches(group.matcher, toolName: reason) {
            for handler in group.handlers {
                let result = runStopHandler(
                    handler,
                    payload: reason,
                    hooksDir: dir,
                    cwd: cwd,
                    extraEnvelope: [
                        "reason": String(reason.prefix(2_000))
                    ]
                )
                if !result.allow {
                    appendLog(
                        hooksDir: dir,
                        phase: "stop",
                        line: "command-deny \(handler.name) \(eventStop): \(result.message ?? "")"
                    )
                    return result
                }
                if result.shouldContinue {
                    merged.shouldContinue = true
                }
                merged.additionalContext = mergeContext(
                    merged.additionalContext, result.additionalContext)
                if let msg = result.message, !msg.isEmpty {
                    merged.message = msg
                }
            }
        }
        return merged
    }

    /// ZCode `shouldContinueAfterStopHooks`: `continue: true` AND non-empty
    /// additionalContext AND `continuationCount < maxStopContinuations`.
    public static func shouldContinueAfterStop(
        _ result: StopHookResult,
        continuationCount: Int
    ) -> Bool {
        guard result.allow, result.shouldContinue else { return false }
        guard continuationCount < maxStopContinuations else { return false }
        let ctx = result.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !ctx.isEmpty
    }

    /// Format injected hook context (ZCode `hook_context` body).
    public static func formatHookAdditionalContext(_ texts: [String]) -> String {
        let cleaned = texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count == 1 {
            return "[Hook additional context]\n\(cleaned[0])"
        }
        let numbered = cleaned.enumerated().map { "#\($0.offset + 1)\n\($0.element)" }
        return (["[Hook additional context]"] + numbered).joined(separator: "\n")
    }

    /// Optional notification hook (matcher against notification type).
    @discardableResult
    public static func notification(
        type: String,
        message: String = "",
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        runLifecycle(
            eventName: eventNotification,
            groups: { $0.notification },
            payload: message.isEmpty ? type : "\(type): \(message)",
            subject: type,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "notification",
            extraEnvelope: [
                "notification_type": type,
                "message": String(message.prefix(2_000))
            ]
        )
    }

    /// ZCode PermissionRequest — fired from ShellApproval.resolveAsk (and
    /// the App coordinator when AgentCore has not already evaluated it).
    @discardableResult
    public static func permissionRequest(
        toolName: String,
        payload: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        runLifecycle(
            eventName: eventPermissionRequest,
            groups: { $0.permissionRequest },
            payload: payload,
            subject: toolName,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "permission_request",
            payloadForMatch: payload,
            extraEnvelope: [
                "tool_name": toolName
            ]
        )
    }

    /// ZCode PostToolUseFailure — fired from ToolRegistry / MCP on isError or throw.
    @discardableResult
    public static func postToolUseFailure(
        toolName: String,
        errorSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        runLifecycle(
            eventName: eventPostToolUseFailure,
            groups: { $0.postToolUseFailure },
            payload: errorSummary,
            subject: toolName,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "post_tool_use_failure",
            payloadForMatch: errorSummary,
            extraEnvelope: [
                "tool_name": toolName,
                "error": String(errorSummary.prefix(2_000))
            ]
        )
    }

    // MARK: - G1 events (CC 2.1.341-compatible; payloads per S16 schema)

    /// PostToolBatch — CC: "after a batch of tool calls resolves". Fires once
    /// per dispatch batch; the group matcher fires when ANY tool in the batch
    /// matches. Informational (the batch already resolved), but a deny
    /// decision is returned to the caller for logging/telemetry. Payload:
    /// `tool_names`, `tool_use_ids`, `reason` + standard envelope.
    @discardableResult
    public static func postToolBatch(
        toolNames: [String],
        toolUseIDs: [String] = [],
        batchSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        guard !toolNames.isEmpty,
              let dir = hooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) else {
            return .allow
        }
        appendLog(
            hooksDir: dir,
            phase: "post_tool_batch",
            line: "\(eventPostToolBatch) \(toolNames.joined(separator: ","))"
        )
        let cwd = lifecycleCWD(projectRoot: projectRoot, worktreeRoot: worktreeRoot, hooksDir: dir)
        let config = loadConfig(hooksDir: dir)
        var extra: [String: Any] = [
            "tool_names": toolNames,
            "reason": "batch_resolved",
        ]
        if !toolUseIDs.isEmpty { extra["tool_use_ids"] = toolUseIDs }
        if let sessionId { extra["session_id"] = sessionId }
        for group in config.postToolBatch
        where toolNames.contains(where: {
            matcherMatches(group.matcher, toolName: $0, payload: batchSummary)
        }) {
            for handler in group.handlers {
                let decision = runHandler(
                    handler,
                    eventName: eventPostToolBatch,
                    toolName: toolNames[0],
                    payload: batchSummary,
                    hooksDir: dir,
                    cwd: cwd,
                    extraEnvelope: extra
                )
                if !decision.allow {
                    appendLog(
                        hooksDir: dir,
                        phase: "post_tool_batch",
                        line: "command-deny \(handler.name) \(eventPostToolBatch): \(decision.message ?? "")"
                    )
                    return decision
                }
            }
        }
        return .allow
    }

    /// SessionEnd — CC: "when a session is ending". Payload: reason (S16).
    /// Wired from the CLI REPL exit paths; App-lifecycle wiring is a
    /// documented follow-up (no terminate observer exists in App yet).
    @discardableResult
    public static func sessionEnd(
        reason: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = ["reason": String(reason.prefix(2_000))]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventSessionEnd,
            groups: { $0.sessionEnd },
            payload: reason,
            subject: "*",
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "session_end",
            extraEnvelope: extra
        )
    }

    /// StopFailure — CC: "when the turn ends due to an API error". Fires
    /// alongside Stop (VC's existing error-path Stop behavior is unchanged);
    /// payload: error (S16).
    @discardableResult
    public static func stopFailure(
        errorSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = ["error": String(errorSummary.prefix(2_000))]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventStopFailure,
            groups: { $0.stopFailure },
            payload: errorSummary,
            subject: "*",
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "stop_failure",
            extraEnvelope: extra
        )
    }

    /// SubagentStart — CC: "when a subagent (Agent tool call) is started".
    /// DENY-CAPABLE: the caller (TaskTool) must not spawn on deny — CC's
    /// `subagent_spawn_denied_by_hook` path. Payload per S16: agent_id,
    /// agent_type. Matcher subject: agent type.
    @discardableResult
    public static func subagentStart(
        agentId: String,
        agentType: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = [
            "agent_id": agentId,
            "agent_type": agentType,
        ]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventSubagentStart,
            groups: { $0.subagentStart },
            payload: "\(agentType): \(agentId)",
            subject: agentType,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "subagent_start",
            extraEnvelope: extra
        )
    }

    /// SubagentStop — CC: "right before a subagent (Agent tool call)
    /// concludes its response". Payload per S16: agent_id, agent_type,
    /// agent_transcript_path (empty when the host keeps subagent
    /// transcripts in-memory).
    @discardableResult
    public static func subagentStop(
        agentId: String,
        agentType: String,
        agentTranscriptPath: String? = nil,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = [
            "agent_id": agentId,
            "agent_type": agentType,
            "agent_transcript_path": agentTranscriptPath ?? "",
        ]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventSubagentStop,
            groups: { $0.subagentStop },
            payload: "\(agentType): \(agentId)",
            subject: agentType,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "subagent_stop",
            extraEnvelope: extra
        )
    }

    // MARK: - G4 compaction hooks (CC 2.1.341-compatible)

    /// PreCompact — CC: "before compaction". Matcher subject = trigger
    /// (`"manual"` / `"auto"`). DENY-CAPABLE: on deny the caller falls back
    /// to an elision-class path (CC: force-compacts with a verbatim string
    /// only when the context is still too long).
    @discardableResult
    public static func preCompact(
        trigger: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = ["trigger": trigger]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventPreCompact,
            groups: { $0.preCompact },
            payload: trigger,
            subject: trigger,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "pre_compact",
            extraEnvelope: extra
        )
    }

    /// PostCompact — CC: "after conversation compaction (receives summary)".
    /// Fires on successful compaction, including the PreCompact-blocked
    /// fallback paths (a compaction did happen).
    @discardableResult
    public static func postCompact(
        trigger: String,
        summary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil,
        sessionId: String? = nil
    ) -> HookDecision {
        var extra: [String: Any] = [
            "trigger": trigger,
            "summary": String(summary.prefix(8_000)),
        ]
        if let sessionId { extra["session_id"] = sessionId }
        return runLifecycle(
            eventName: eventPostCompact,
            groups: { $0.postCompact },
            payload: summary,
            subject: trigger,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot,
            logPhase: "post_compact",
            extraEnvelope: extra
        )
    }

    // MARK: Wave 4 apply helpers

    /// Map a PreToolUse detailed result: `deny` / `ask` fail closed.
    public static func appliedPreToolDecision(_ pre: PreToolHookResult) -> AppliedPreToolDecision {
        let decision = pre.permissionDecision?.lowercased()
        if !pre.allow || decision == "deny" {
            return AppliedPreToolDecision(
                denyMessage: trimmedNonEmpty(pre.message) ?? "Denied by hook")
        }
        if decision == "ask" {
            return AppliedPreToolDecision(
                denyMessage: trimmedNonEmpty(pre.message)
                    ?? "Hook requested user approval before this tool can run.")
        }
        let json = trimmedNonEmpty(pre.updatedInputJSON)
        return AppliedPreToolDecision(denyMessage: nil, updatedInputJSON: json)
    }

    /// Run PreToolUse (detailed) and apply deny/ask/rewrite.
    public static func applyPreToolDetailed(
        toolName: String,
        argumentsSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> AppliedPreToolDecision {
        appliedPreToolDecision(
            preToolDetailed(
                toolName: toolName,
                argumentsSummary: argumentsSummary,
                projectRoot: projectRoot,
                worktreeRoot: worktreeRoot))
    }

    /// MCP path: same PreToolUse gate, optional JSON-object rewrite.
    public static func applyPreToolDetailedJSONArgs(
        toolName: String,
        arguments: [String: Any],
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> (arguments: [String: Any], denyMessage: String?) {
        let summary: String
        if JSONSerialization.isValidJSONObject(arguments),
           let data = try? JSONSerialization.data(withJSONObject: arguments),
           let text = String(data: data, encoding: .utf8) {
            summary = text
        } else {
            summary = String(describing: arguments)
        }
        let applied = applyPreToolDetailed(
            toolName: toolName,
            argumentsSummary: summary,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot)
        if let deny = applied.denyMessage {
            return (arguments, deny)
        }
        if let json = applied.updatedInputJSON, !json.isEmpty,
           let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (parsed, nil)
        }
        return (arguments, nil)
    }

    /// PermissionRequest gate. `nil` = allow (no hook, or hook allowed).
    public static func permissionRequestDenial(
        toolName: String,
        payload: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> String? {
        let decision = permissionRequest(
            toolName: toolName,
            payload: payload,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot)
        guard !decision.allow else { return nil }
        return trimmedNonEmpty(decision.message) ?? "Denied by PermissionRequest hook"
    }

    /// Fire PostToolUseFailure. No-op when there is no hooks directory.
    @discardableResult
    public static func notifyPostToolUseFailure(
        toolName: String,
        errorSummary: String,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> HookDecision {
        postToolUseFailure(
            toolName: toolName,
            errorSummary: errorSummary,
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot)
    }

    /// After a tool body returns: PostToolUseFailure on `isError`, then PostToolUse.
    public static func decorateWithPostToolHooks(
        toolName: String,
        result: ToolResult,
        projectRoot: URL?,
        worktreeRoot: URL? = nil
    ) -> ToolResult {
        if result.isError {
            _ = notifyPostToolUseFailure(
                toolName: toolName,
                errorSummary: String(result.content.prefix(200)),
                projectRoot: projectRoot,
                worktreeRoot: worktreeRoot)
        }
        let post = postTool(
            toolName: toolName,
            resultSummary: String(result.content.prefix(200)),
            projectRoot: projectRoot,
            worktreeRoot: worktreeRoot)
        if !post.allow {
            let msg = post.message ?? "Denied by post-tool hook"
            return ToolResult(
                content: result.content.isEmpty ? msg : "\(result.content)\n\n[PostTool hook deny] \(msg)",
                isError: true,
                mutatedPaths: result.mutatedPaths,
                extras: result.extras)
        }
        return result
    }

    static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Shared lifecycle runner: first deny wins; fail-open on spawn/timeout.
    static func runLifecycle(
        eventName: String,
        groups: (HookConfigFile) -> [HookMatcherGroup],
        payload: String,
        subject: String,
        projectRoot: URL?,
        worktreeRoot: URL?,
        logPhase: String,
        payloadForMatch: String? = nil,
        extraEnvelope: [String: Any] = [:]
    ) -> HookDecision {
        guard let dir = hooksDir(projectRoot: projectRoot, worktreeRoot: worktreeRoot) else {
            return .allow
        }
        appendLog(
            hooksDir: dir,
            phase: logPhase,
            line: "\(eventName) \(payload.prefix(160))"
        )
        let cwd = lifecycleCWD(projectRoot: projectRoot, worktreeRoot: worktreeRoot, hooksDir: dir)
        let config = loadConfig(hooksDir: dir)
        let matched = groups(config)
        for group in matched where matcherMatches(group.matcher, toolName: subject, payload: payloadForMatch) {
            for handler in group.handlers {
                let decision = runHandler(
                    handler,
                    eventName: eventName,
                    toolName: "",
                    payload: payload,
                    hooksDir: dir,
                    cwd: cwd,
                    extraEnvelope: extraEnvelope
                )
                if !decision.allow {
                    appendLog(
                        hooksDir: dir,
                        phase: logPhase,
                        line: "command-deny \(handler.name) \(eventName): \(decision.message ?? "")"
                    )
                    return decision
                }
            }
        }
        return .allow
    }

    /// Hook cwd: worktree when it exists on disk; else project root; else hooks parent.
    /// A bound-but-missing worktree would make Process chdir fail (ENOENT) and
    /// fail-open — silently skipping deny hooks.
    static func lifecycleCWD(projectRoot: URL?, worktreeRoot: URL?, hooksDir: URL) -> URL {
        if let worktree = worktreeRoot,
           FileManager.default.fileExists(atPath: worktree.path) {
            return worktree
        }
        if let project = projectRoot {
            return project
        }
        return hooksDir.deletingLastPathComponent()
    }

    static func mergeContext(_ existing: String?, _ incoming: String?) -> String? {
        let next = incoming?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !next.isEmpty else { return existing }
        let prev = existing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if prev.isEmpty { return next }
        return prev + "\n" + next
    }

    // MARK: deny-tools.txt

    static func denyToolsDecision(toolName: String, hooksDir: URL) -> HookDecision? {
        let denyFile = hooksDir.appendingPathComponent("deny-tools.txt")
        guard let text = try? String(contentsOf: denyFile, encoding: .utf8) else { return nil }
        // Normalize CRLF/CR so Windows-edited deny lists still match.
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.split(separator: "\n") {
            var name = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name.hasPrefix("#") { continue }
            // Inline comments: `run_shell  # never auto`
            if let hash = name.firstIndex(of: "#") {
                name = String(name[..<hash]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if name.isEmpty { continue }
            if name == toolName || name == "*" {
                return .deny("Denied by project hook deny-tools.txt: \(toolName)")
            }
        }
        return nil
    }

    // MARK: Config load / parse

    public static func loadConfig(hooksDir: URL) -> HookConfigFile {
        guard let url = configURL(hooksDir: hooksDir),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data)
        else {
            return .empty
        }
        return parseConfigJSON(obj)
    }

    /// Parse flat or nested hook config. Invalid structure → empty (fail-open).
    static func parseConfigJSON(_ obj: Any) -> HookConfigFile {
        guard let root = obj as? [String: Any] else {
            return .empty
        }

        // Nested: { "hooks": { "PreToolUse": [...], "SessionStart": [...], ... } }
        if let hooks = root["hooks"] as? [String: Any] {
            return HookConfigFile(
                pre: parseMatcherGroups(hooks["PreToolUse"] ?? hooks["pre_tool_use"] ?? hooks["pre"]),
                post: parseMatcherGroups(hooks["PostToolUse"] ?? hooks["post_tool_use"] ?? hooks["post"]),
                sessionStart: parseMatcherGroups(
                    hooks["SessionStart"] ?? hooks["session_start"] ?? hooks["sessionStart"]),
                userPromptSubmit: parseMatcherGroups(
                    hooks["UserPromptSubmit"]
                        ?? hooks["user_prompt_submit"]
                        ?? hooks["userPromptSubmit"]
                        ?? hooks["beforeSubmitPrompt"]),
                stop: parseMatcherGroups(hooks["Stop"] ?? hooks["stop"]),
                notification: parseMatcherGroups(
                    hooks["Notification"] ?? hooks["notification"]),
                permissionRequest: parseMatcherGroups(
                    hooks["PermissionRequest"]
                        ?? hooks["permission_request"]
                        ?? hooks["permissionRequest"]),
                postToolUseFailure: parseMatcherGroups(
                    hooks["PostToolUseFailure"]
                        ?? hooks["post_tool_use_failure"]
                        ?? hooks["postToolUseFailure"]),
                postToolBatch: parseMatcherGroups(
                    hooks["PostToolBatch"]
                        ?? hooks["post_tool_batch"]
                        ?? hooks["postToolBatch"]),
                sessionEnd: parseMatcherGroups(
                    hooks["SessionEnd"]
                        ?? hooks["session_end"]
                        ?? hooks["sessionEnd"]),
                stopFailure: parseMatcherGroups(
                    hooks["StopFailure"]
                        ?? hooks["stop_failure"]
                        ?? hooks["stopFailure"]),
                subagentStart: parseMatcherGroups(
                    hooks["SubagentStart"]
                        ?? hooks["subagent_start"]
                        ?? hooks["subagentStart"]),
                subagentStop: parseMatcherGroups(
                    hooks["SubagentStop"]
                        ?? hooks["subagent_stop"]
                        ?? hooks["subagentStop"]),
                // NOTE: bare "pre"/"post" stay Pre/PostToolUse aliases.
                preCompact: parseMatcherGroups(
                    hooks["PreCompact"]
                        ?? hooks["pre_compact"]
                        ?? hooks["preCompact"]),
                postCompact: parseMatcherGroups(
                    hooks["PostCompact"]
                        ?? hooks["post_compact"]
                        ?? hooks["postCompact"])
            )
        }

        // Flat: { "pre": [...], "post": [...], "session_start": [...], ... }
        return HookConfigFile(
            pre: parseMatcherGroups(root["pre"] ?? root["PreToolUse"]),
            post: parseMatcherGroups(root["post"] ?? root["PostToolUse"]),
            sessionStart: parseMatcherGroups(
                root["session_start"] ?? root["SessionStart"] ?? root["sessionStart"]),
            userPromptSubmit: parseMatcherGroups(
                root["user_prompt_submit"]
                    ?? root["UserPromptSubmit"]
                    ?? root["userPromptSubmit"]
                    ?? root["beforeSubmitPrompt"]),
            stop: parseMatcherGroups(root["stop"] ?? root["Stop"]),
            notification: parseMatcherGroups(root["notification"] ?? root["Notification"]),
            permissionRequest: parseMatcherGroups(
                root["permission_request"]
                    ?? root["PermissionRequest"]
                    ?? root["permissionRequest"]),
            postToolUseFailure: parseMatcherGroups(
                root["post_tool_use_failure"]
                    ?? root["PostToolUseFailure"]
                    ?? root["postToolUseFailure"]),
            postToolBatch: parseMatcherGroups(
                root["post_tool_batch"]
                    ?? root["PostToolBatch"]
                    ?? root["postToolBatch"]),
            sessionEnd: parseMatcherGroups(
                root["session_end"]
                    ?? root["SessionEnd"]
                    ?? root["sessionEnd"]),
            stopFailure: parseMatcherGroups(
                root["stop_failure"]
                    ?? root["StopFailure"]
                    ?? root["stopFailure"]),
            subagentStart: parseMatcherGroups(
                root["subagent_start"]
                    ?? root["SubagentStart"]
                    ?? root["subagentStart"]),
            subagentStop: parseMatcherGroups(
                root["subagent_stop"]
                    ?? root["SubagentStop"]
                    ?? root["subagentStop"]),
            preCompact: parseMatcherGroups(
                root["pre_compact"]
                    ?? root["PreCompact"]
                    ?? root["preCompact"]),
            postCompact: parseMatcherGroups(
                root["post_compact"]
                    ?? root["PostCompact"]
                    ?? root["postCompact"])
        )
    }

    /// Accepts either matcher groups `[{matcher, hooks:[...]}]` or flat handler list
    /// `[{matcher, type, command, ...}]`.
    static func parseMatcherGroups(_ value: Any?) -> [HookMatcherGroup] {
        guard let arr = value as? [Any] else { return [] }
        var groups: [HookMatcherGroup] = []

        for item in arr {
            guard let dict = item as? [String: Any] else { continue }

            // Nested group with hooks array
            if let hooksArr = dict["hooks"] as? [Any] {
                let matcher = dict["matcher"] as? String
                var handlers: [HookHandlerSpec] = []
                for (idx, h) in hooksArr.enumerated() {
                    if let spec = parseHandler(h, index: idx, fallbackMatcher: matcher) {
                        handlers.append(spec)
                    }
                }
                if !handlers.isEmpty {
                    groups.append(HookMatcherGroup(matcher: matcher, handlers: handlers))
                }
                continue
            }

            // Flat handler with optional matcher on the same object
            if let spec = parseHandler(dict, index: groups.count, fallbackMatcher: nil) {
                let matcher = dict["matcher"] as? String
                groups.append(HookMatcherGroup(matcher: matcher, handlers: [spec]))
            }
        }
        return groups
    }

    static func parseHandler(_ value: Any, index: Int, fallbackMatcher: String?) -> HookHandlerSpec? {
        guard let dict = value as? [String: Any] else { return nil }
        let type = (dict["type"] as? String)?.lowercased() ?? "command"
        // v1: command only (http deferred)
        guard type == "command" else { return nil }
        guard let command = dict["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        let timeout: TimeInterval
        if let t = dict["timeout"] as? Double {
            timeout = t
        } else if let t = dict["timeout"] as? Int {
            timeout = TimeInterval(t)
        } else if let t = dict["timeout"] as? String, let d = Double(t) {
            timeout = d
        } else if let t = dict["timeoutSeconds"] as? Double {
            timeout = t
        } else if let t = dict["timeout_seconds"] as? Int {
            timeout = TimeInterval(t)
        } else if let t = dict["timeoutSeconds"] as? String, let d = Double(t) {
            timeout = d
        } else {
            timeout = defaultTimeoutSeconds
        }

        let name = (dict["name"] as? String)
            ?? "command-\(index)"
        return HookHandlerSpec(
            type: type,
            command: command,
            timeoutSeconds: max(0.5, timeout),
            name: name
        )
    }

    // MARK: Config encode (settings store — additive, unused by dispatch)

    /// Nested `{ "hooks": { "PreToolUse": [...], ... } }` matching `parseConfigJSON`.
    public static func encodeConfigObject(_ config: HookConfigFile) -> [String: Any] {
        var hooks: [String: Any] = [:]
        func put(_ event: String, _ groups: [HookMatcherGroup]) {
            let encoded = encodeMatcherGroups(groups)
            guard !encoded.isEmpty else { return }
            hooks[event] = encoded
        }
        put(eventPreToolUse, config.pre)
        put(eventPostToolUse, config.post)
        put(eventSessionStart, config.sessionStart)
        put(eventUserPromptSubmit, config.userPromptSubmit)
        put(eventStop, config.stop)
        put(eventNotification, config.notification)
        put(eventPermissionRequest, config.permissionRequest)
        put(eventPostToolUseFailure, config.postToolUseFailure)
        put(eventPostToolBatch, config.postToolBatch)
        put(eventSessionEnd, config.sessionEnd)
        put(eventStopFailure, config.stopFailure)
        put(eventSubagentStart, config.subagentStart)
        put(eventSubagentStop, config.subagentStop)
        put(eventPreCompact, config.preCompact)
        put(eventPostCompact, config.postCompact)
        return ["hooks": hooks]
    }

    static func encodeMatcherGroups(_ groups: [HookMatcherGroup]) -> [[String: Any]] {
        groups.compactMap { group in
            let handlers = group.handlers.compactMap { encodeHandler($0) }
            guard !handlers.isEmpty else { return nil }
            var d: [String: Any] = ["hooks": handlers]
            if let matcher = group.matcher?.trimmingCharacters(in: .whitespacesAndNewlines),
               !matcher.isEmpty {
                d["matcher"] = matcher
            }
            return d
        }
    }

    static func encodeHandler(_ handler: HookHandlerSpec) -> [String: Any]? {
        let command = handler.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return nil }
        var h: [String: Any] = [
            "type": handler.type.isEmpty ? "command" : handler.type,
            "command": command,
            "name": handler.name,
        ]
        let t = handler.timeoutSeconds
        if t == t.rounded() {
            h["timeout"] = Int(t)
        } else {
            h["timeout"] = t
        }
        return h
    }

    public static func writeConfig(_ config: HookConfigFile, to url: URL) throws {
        let obj = encodeConfigObject(config)
        let data = try JSONSerialization.data(
            withJSONObject: obj,
            options: [.prettyPrinted, .sortedKeys]
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    // MARK: Matcher

    /// Match tool names. Empty / `*` / absent → all. Pipe list → exact. Else regex unanchored.
    static func matcherMatches(_ matcher: String?, toolName: String) -> Bool {
        matcherMatches(matcher, toolName: toolName, payload: nil)
    }

    /// Payload-aware overload (G1). CC `Tool(pattern)` rule-syntax matchers
    /// route to the shared `HookMatcherRule` (Safety/HookMatcher.swift) —
    /// e.g. `Bash(git *)` filters PreToolUse on the command inside the tool
    /// arguments. Every legacy matcher style (bare name, `a|b` list, raw
    /// regex) keeps its exact prior behavior via the fallthrough.
    static func matcherMatches(_ matcher: String?, toolName: String, payload: String?) -> Bool {
        if HookMatcherRule.isRuleSyntax(matcher) {
            return HookMatcherRule.matches(matcher,
                                           toolName: toolName == "*" ? nil : toolName,
                                           payload: payload)
        }
        guard let raw = matcher?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != "*"
        else { return true }

        // Exact multi: "run_shell|edit_file" (only safe chars → split, not regex)
        let exactSafe = raw.unicodeScalars.allSatisfy { c in
            CharacterSet.alphanumerics.contains(c)
                || c == "_" || c == "-" || c == "|" || c == " " || c == ","
        }
        if exactSafe && (raw.contains("|") || raw.contains(",")) {
            let parts = raw.split { $0 == "|" || $0 == "," }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return parts.contains(toolName)
        }
        if exactSafe && !raw.contains("|") && !raw.contains(",") {
            return raw == toolName
        }

        // Regex path
        guard let re = try? NSRegularExpression(pattern: raw, options: []) else {
            return raw == toolName
        }
        let range = NSRange(toolName.startIndex..<toolName.endIndex, in: toolName)
        return re.firstMatch(in: toolName, options: [], range: range) != nil
    }

    // MARK: Command runner

    static func phaseLabel(for eventName: String) -> String {
        switch eventName {
        case eventPreToolUse: return "pre"
        case eventPostToolUse: return "post"
        default: return eventName
        }
    }

    static func executeHandler(
        _ handler: HookHandlerSpec,
        eventName: String,
        toolName: String,
        payload: String,
        hooksDir: URL,
        cwd: URL,
        extraEnvelope: [String: Any] = [:]
    ) -> CommandRunResult {
        guard handler.type == "command" else { return .failed("unsupported type") }

        let phase = phaseLabel(for: eventName)
        var envelope: [String: Any] = [
            "tool_name": toolName,
            "hook_event_name": eventName,
            "phase": phase,
            "payload": String(payload.prefix(8_000)),
            "arguments_summary": eventName == eventPreToolUse ? String(payload.prefix(8_000)) : "",
            "result_summary": eventName == eventPostToolUse ? String(payload.prefix(8_000)) : "",
            "cwd": cwd.path,
        ]
        for (k, v) in extraEnvelope {
            envelope[k] = v
        }
        guard let stdinData = try? JSONSerialization.data(withJSONObject: envelope) else {
            return .failed("envelope encode failed")
        }

        return runCommand(
            handler.command,
            hooksDir: hooksDir,
            cwd: cwd,
            stdin: stdinData,
            timeoutSeconds: handler.timeoutSeconds,
            eventName: eventName,
            toolName: toolName,
            hookName: handler.name
        )
    }

    static func runHandler(
        _ handler: HookHandlerSpec,
        eventName: String,
        toolName: String,
        payload: String,
        hooksDir: URL,
        cwd: URL,
        extraEnvelope: [String: Any] = [:]
    ) -> HookDecision {
        guard handler.type == "command" else { return .allow }
        let phase = phaseLabel(for: eventName)
        switch executeHandler(
            handler,
            eventName: eventName,
            toolName: toolName,
            payload: payload,
            hooksDir: hooksDir,
            cwd: cwd,
            extraEnvelope: extraEnvelope
        ) {
        case .failed(let err):
            appendLog(hooksDir: hooksDir, phase: phase, line: "command-fail \(handler.name): \(err)")
            return .allow // fail-open
        case .completed(let exitCode, let stdout, let stderr):
            return interpretCommandOutput(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                hookName: handler.name,
                toolName: toolName.isEmpty ? eventName : toolName
            )
        }
    }

    static func runPreToolHandler(
        _ handler: HookHandlerSpec,
        toolName: String,
        payload: String,
        hooksDir: URL,
        cwd: URL
    ) -> PreToolHookResult {
        guard handler.type == "command" else { return .allow }
        switch executeHandler(
            handler,
            eventName: eventPreToolUse,
            toolName: toolName,
            payload: payload,
            hooksDir: hooksDir,
            cwd: cwd
        ) {
        case .failed(let err):
            appendLog(hooksDir: hooksDir, phase: "pre", line: "command-fail \(handler.name): \(err)")
            return .allow
        case .completed(let exitCode, let stdout, let stderr):
            return interpretPreToolOutput(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                hookName: handler.name,
                toolName: toolName
            )
        }
    }

    static func runStopHandler(
        _ handler: HookHandlerSpec,
        payload: String,
        hooksDir: URL,
        cwd: URL,
        extraEnvelope: [String: Any]
    ) -> StopHookResult {
        guard handler.type == "command" else { return .allow }
        switch executeHandler(
            handler,
            eventName: eventStop,
            toolName: "",
            payload: payload,
            hooksDir: hooksDir,
            cwd: cwd,
            extraEnvelope: extraEnvelope
        ) {
        case .failed(let err):
            appendLog(hooksDir: hooksDir, phase: "stop", line: "command-fail \(handler.name): \(err)")
            return .allow
        case .completed(let exitCode, let stdout, let stderr):
            return interpretStopOutput(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                hookName: handler.name
            )
        }
    }

    enum CommandRunResult {
        case completed(exitCode: Int, stdout: String, stderr: String)
        case failed(String)
    }

    /// Split `command args…` into the executable token and the remainder.
    static func hookCommandHead(_ command: String) -> (head: String, rest: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let split = trimmed.firstIndex(where: { $0.isWhitespace }) else {
            return (trimmed, "")
        }
        let head = String(trimmed[..<split])
        let rest = String(trimmed[trimmed.index(after: split)...])
            .trimmingCharacters(in: .whitespaces)
        return (head, rest)
    }

    /// Single-quote a path for `sh -c`.
    static func quoteForShell(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Spawn a command hook. Relative paths resolve against hooksDir; shell metacharacters use `sh -c`.
    static func runCommand(
        _ command: String,
        hooksDir: URL,
        cwd: URL,
        stdin: Data,
        timeoutSeconds: TimeInterval,
        eventName: String,
        toolName: String,
        hookName: String
    ) -> CommandRunResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed("empty command") }

        let process = Process()
        process.currentDirectoryURL = cwd

        var env = ProcessInfo.processInfo.environment
        env["VIBECODER_PROJECT_DIR"] = cwd.path
        env["CLAUDE_PROJECT_DIR"] = cwd.path
        env["GROK_WORKSPACE_ROOT"] = cwd.path
        env["VIBECODER_HOOK_EVENT"] = eventName
        env["GROK_HOOK_EVENT"] = eventName
        env["VIBECODER_HOOK_TOOL"] = toolName
        env["VIBECODER_HOOK_NAME"] = hookName
        env["GROK_HOOK_NAME"] = hookName

        let hasShellMeta = trimmed.contains("|")
            || trimmed.contains("&")
            || trimmed.contains(";")
            || trimmed.contains(">")
            || trimmed.contains("<")
            || trimmed.contains("$")
            || trimmed.hasPrefix("~")
        let needsShell = hasShellMeta || trimmed.contains(" ")

        // Relative first token (e.g. `deny-args.sh --strict`) must still
        // resolve against hooksDir — do not fail-open via PATH-only `sh -c`.
        let (head, rest) = Self.hookCommandHead(trimmed)
        let hooksResolved: String? = {
            guard !head.hasPrefix("/") else { return nil }
            let candidate = hooksDir.appendingPathComponent(head)
            if FileManager.default.isExecutableFile(atPath: candidate.path)
                || FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
            return nil
        }()

        if needsShell {
            let hooksPath = hooksDir.path
            if let existing = env["PATH"], !existing.isEmpty {
                env["PATH"] = hooksPath + ":" + existing
            } else {
                env["PATH"] = hooksPath
            }
            var shellCommand = trimmed
            if let resolved = hooksResolved {
                let quoted = Self.quoteForShell(resolved)
                shellCommand = rest.isEmpty ? quoted : "\(quoted) \(rest)"
            }
            process.environment = env
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", shellCommand]
        } else {
            process.environment = env
            let path: String
            if trimmed.hasPrefix("/") {
                path = trimmed
            } else {
                path = hooksResolved ?? hooksDir.appendingPathComponent(trimmed).path
            }
            guard FileManager.default.isExecutableFile(atPath: path)
                    || FileManager.default.fileExists(atPath: path)
            else {
                return .failed("command not found: \(path)")
            }
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = []
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        // Wait for exit via terminationHandler (Foundation dispatches it
        // outside the global thread pool). Set BEFORE run() so a fast-exiting
        // child can't slip past handler registration. Blocking a
        // global(qos: .userInitiated) thread on waitUntilExit instead would
        // starve the pool when many hooks/processes run concurrently — under
        // load the waiter itself could queue past the timeout and spuriously
        // fail open a deny hook.
        let exitSignal = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSignal.signal() }

        do {
            try process.run()
        } catch {
            return .failed("spawn failed: \(error.localizedDescription)")
        }

        // Drain pipes while the process runs so large stdout/stderr cannot
        // fill the OS pipe buffer and deadlock the child until timeout.
        // Use a Sendable box so readability handlers (concurrent) can mutate
        // capture buffers under Swift 6 strict concurrency.
        let outChunks = LockedDataBuffer(limit: maxCaptureBytes)
        let errChunks = LockedDataBuffer(limit: maxCaptureBytes)
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            outChunks.append(chunk)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            errChunks.append(chunk)
        }

        // Write stdin then close (best-effort if child exits early).
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try inPipe.fileHandleForWriting.close()
        } catch {
            // Child may have exited; still wait for reaping.
            try? inPipe.fileHandleForWriting.close()
        }

        let waitResult = exitSignal.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            // Reap
            _ = exitSignal.wait(timeout: .now() + 1)
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return .failed("timed out after \(Int(timeoutSeconds))s")
        }

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        // Collect any remaining buffered data after handlers stop.
        let tailOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        let tailErr = errPipe.fileHandleForReading.readDataToEndOfFile()
        if !tailOut.isEmpty { outChunks.append(tailOut) }
        if !tailErr.isEmpty { errChunks.append(tailErr) }
        let outData = outChunks.snapshot()
        let errData = errChunks.snapshot()

        let stdout = String(data: outData.prefix(maxCaptureBytes), encoding: .utf8) ?? ""
        let stderr = String(data: errData.prefix(maxCaptureBytes), encoding: .utf8) ?? ""
        let code = Int(process.terminationStatus)
        return .completed(exitCode: code, stdout: stdout, stderr: stderr)
    }

    /// Map process output to allow/deny.
    static func interpretCommandOutput(
        exitCode: Int,
        stdout: String,
        stderr: String,
        hookName: String,
        toolName: String
    ) -> HookDecision {
        // Explicit deny exit code (Claude/Grok).
        if exitCode == denyExitCode {
            let reason = firstNonEmpty(stdout, stderr)
                ?? "Denied by hook \(hookName) (exit \(denyExitCode))"
            return .deny(stripJSONNoise(reason) + " [hook:\(hookName) tool:\(toolName)]")
        }

        // Try JSON decision from stdout (and stderr as fallback).
        if let decision = parseDecisionJSON(stdout) ?? parseDecisionJSON(stderr) {
            return decision
        }

        // Non-zero other than 2 → fail-open (non-blocking error), keep optional message.
        if exitCode != 0 {
            let msg = firstNonEmpty(stderr, stdout)
            if let msg, !msg.isEmpty {
                return .allowWithMessage("hook \(hookName) exit \(exitCode): \(msg.prefix(200))")
            }
            return .allow
        }

        return .allow
    }

    /// Parse allow/deny from stdout JSON (Grok `decision` or Claude `permissionDecision`).
    /// Accepts pure JSON or a blob with leading/trailing log noise (extract first `{…}`).
    static func parseDecisionJSON(_ text: String) -> HookDecision? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func object(from jsonText: String) -> [String: Any]? {
            guard let data = jsonText.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj
        }

        let obj: [String: Any]
        if let direct = object(from: trimmed) {
            obj = direct
        } else if let start = trimmed.firstIndex(of: "{"),
                  let end = trimmed.lastIndex(of: "}"),
                  start < end,
                  let embedded = object(from: String(trimmed[start...end])) {
            obj = embedded
        } else {
            return nil
        }

        // Grok-style: { "decision": "deny"|"allow", "reason": "..." }
        if let decision = obj["decision"] as? String {
            let reason = obj["reason"] as? String
                ?? obj["message"] as? String
                ?? obj["permissionDecisionReason"] as? String
            if decision.lowercased() == "deny" || decision.lowercased() == "block" {
                return .deny(reason ?? "Denied by hook")
            }
            if decision.lowercased() == "allow" {
                return reason.map { .allowWithMessage($0) } ?? .allow
            }
        }

        // Claude-style nested:
        // { "hookSpecificOutput": { "permissionDecision": "deny", "permissionDecisionReason": "..." } }
        if let specific = obj["hookSpecificOutput"] as? [String: Any] {
            if let pd = specific["permissionDecision"] as? String {
                let reason = specific["permissionDecisionReason"] as? String
                    ?? specific["reason"] as? String
                switch pd.lowercased() {
                case "deny", "block":
                    return .deny(reason ?? "Denied by hook")
                case "allow":
                    return reason.map { .allowWithMessage($0) } ?? .allow
                default:
                    break
                }
            }
        }

        // Top-level permissionDecision
        if let pd = obj["permissionDecision"] as? String {
            let reason = obj["permissionDecisionReason"] as? String ?? obj["reason"] as? String
            if pd.lowercased() == "deny" || pd.lowercased() == "block" {
                return .deny(reason ?? "Denied by hook")
            }
        }

        return nil
    }

    // MARK: Structured parse (ZCode Stop / PreToolUse)

    /// Extract a JSON object from pure JSON or a blob with leading/trailing noise.
    static func extractJSONObject(from text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func object(from jsonText: String) -> [String: Any]? {
            guard let data = jsonText.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj
        }

        if let direct = object(from: trimmed) { return direct }
        if let start = trimmed.firstIndex(of: "{"),
           let end = trimmed.lastIndex(of: "}"),
           start < end,
           let embedded = object(from: String(trimmed[start...end])) {
            return embedded
        }
        return nil
    }

    static func hookStringField(_ obj: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let s = obj[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func hookContinueFlag(_ obj: [String: Any]) -> Bool {
        if let b = obj["continue"] as? Bool { return b }
        if let n = obj["continue"] as? NSNumber { return n.boolValue }
        if let s = obj["continue"] as? String {
            switch s.lowercased() {
            case "true", "1", "yes": return true
            default: return false
            }
        }
        return false
    }

    static func hookAdditionalContext(from obj: [String: Any]) -> String? {
        if let top = hookStringField(obj, keys: ["additionalContext", "additional_context"]) {
            return top
        }
        if let specific = obj["hookSpecificOutput"] as? [String: Any] {
            return hookStringField(specific, keys: ["additionalContext", "additional_context"])
        }
        return nil
    }

    static func hookPermissionDecision(from obj: [String: Any]) -> String? {
        let raw: String?
        if let top = hookStringField(obj, keys: ["permissionDecision", "permission_decision"]) {
            raw = top
        } else if let specific = obj["hookSpecificOutput"] as? [String: Any] {
            raw = hookStringField(specific, keys: ["permissionDecision", "permission_decision"])
        } else {
            raw = nil
        }
        guard let raw else { return nil }
        switch raw.lowercased() {
        case "allow", "approve": return "allow"
        case "ask": return "ask"
        case "deny", "block": return "deny"
        default: return raw.lowercased()
        }
    }

    static func hookReason(from obj: [String: Any]) -> String? {
        if let top = hookStringField(
            obj, keys: ["reason", "message", "permissionDecisionReason", "stopReason"]
        ) {
            return top
        }
        if let specific = obj["hookSpecificOutput"] as? [String: Any] {
            return hookStringField(
                specific, keys: ["permissionDecisionReason", "reason", "message"])
        }
        return nil
    }

    /// `updatedInput` / `updated_input`: object or JSON string, top-level or hookSpecificOutput.
    static func hookUpdatedInputJSON(from obj: [String: Any]) -> String? {
        if let top = encodeUpdatedInput(obj["updatedInput"] ?? obj["updated_input"]) {
            return top
        }
        if let specific = obj["hookSpecificOutput"] as? [String: Any] {
            return encodeUpdatedInput(specific["updatedInput"] ?? specific["updated_input"])
        }
        return nil
    }

    static func encodeUpdatedInput(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return nil
    }

    static func hookDecisionIsDeny(_ obj: [String: Any]) -> Bool {
        if let decision = obj["decision"] as? String {
            let d = decision.lowercased()
            if d == "deny" || d == "block" { return true }
        }
        return hookPermissionDecision(from: obj) == "deny"
    }

    /// Parse Stop stdout JSON (`continue` + `additionalContext` / `additional_context`).
    static func parseStopHookJSON(_ text: String) -> StopHookResult? {
        guard let obj = extractJSONObject(from: text) else { return nil }
        let ctx = hookAdditionalContext(from: obj)
        let reason = hookReason(from: obj)
        if hookDecisionIsDeny(obj) {
            return StopHookResult(
                allow: false,
                shouldContinue: false,
                additionalContext: ctx,
                message: reason ?? "Denied by hook"
            )
        }
        return StopHookResult(
            allow: true,
            shouldContinue: hookContinueFlag(obj),
            additionalContext: ctx,
            message: reason
        )
    }

    /// Parse PreToolUse stdout JSON (`updatedInput`, `permissionDecision` allow|ask|deny).
    static func parsePreToolHookJSON(_ text: String) -> PreToolHookResult? {
        guard let obj = extractJSONObject(from: text) else { return nil }
        let pd = hookPermissionDecision(from: obj)
        let ctx = hookAdditionalContext(from: obj)
        let updated = hookUpdatedInputJSON(from: obj)
        let reason = hookReason(from: obj)
        if hookDecisionIsDeny(obj) {
            return PreToolHookResult(
                allow: false,
                permissionDecision: "deny",
                updatedInputJSON: updated,
                additionalContext: ctx,
                message: reason ?? "Denied by hook"
            )
        }
        return PreToolHookResult(
            allow: true,
            permissionDecision: pd,
            updatedInputJSON: updated,
            additionalContext: ctx,
            message: reason
        )
    }

    static func interpretStopOutput(
        exitCode: Int,
        stdout: String,
        stderr: String,
        hookName: String
    ) -> StopHookResult {
        if exitCode == denyExitCode {
            let parsed = parseStopHookJSON(stdout) ?? parseStopHookJSON(stderr)
            let reason = parsed?.message
                ?? firstNonEmpty(stdout, stderr).map { stripJSONNoise($0) }
                ?? "Denied by hook \(hookName) (exit \(denyExitCode))"
            return StopHookResult(
                allow: false,
                shouldContinue: false,
                additionalContext: parsed?.additionalContext,
                message: reason + " [hook:\(hookName) tool:\(eventStop)]"
            )
        }
        if let parsed = parseStopHookJSON(stdout) ?? parseStopHookJSON(stderr) {
            if !parsed.allow {
                return StopHookResult(
                    allow: false,
                    shouldContinue: false,
                    additionalContext: parsed.additionalContext,
                    message: (parsed.message ?? "Denied by hook")
                        + " [hook:\(hookName) tool:\(eventStop)]"
                )
            }
            return parsed
        }
        if exitCode != 0 {
            let msg = firstNonEmpty(stderr, stdout)
            if let msg, !msg.isEmpty {
                return StopHookResult(
                    allow: true,
                    shouldContinue: false,
                    additionalContext: nil,
                    message: "hook \(hookName) exit \(exitCode): \(msg.prefix(200))"
                )
            }
            return .allow
        }
        return .allow
    }

    static func interpretPreToolOutput(
        exitCode: Int,
        stdout: String,
        stderr: String,
        hookName: String,
        toolName: String
    ) -> PreToolHookResult {
        if exitCode == denyExitCode {
            let parsed = parsePreToolHookJSON(stdout) ?? parsePreToolHookJSON(stderr)
            let reason = parsed?.message
                ?? firstNonEmpty(stdout, stderr).map { stripJSONNoise($0) }
                ?? "Denied by hook \(hookName) (exit \(denyExitCode))"
            return PreToolHookResult(
                allow: false,
                permissionDecision: "deny",
                updatedInputJSON: parsed?.updatedInputJSON,
                additionalContext: parsed?.additionalContext,
                message: reason + " [hook:\(hookName) tool:\(toolName)]"
            )
        }
        if let parsed = parsePreToolHookJSON(stdout) ?? parsePreToolHookJSON(stderr) {
            if !parsed.allow {
                return PreToolHookResult(
                    allow: false,
                    permissionDecision: "deny",
                    updatedInputJSON: parsed.updatedInputJSON,
                    additionalContext: parsed.additionalContext,
                    message: (parsed.message ?? "Denied by hook")
                        + " [hook:\(hookName) tool:\(toolName)]"
                )
            }
            return parsed
        }
        if exitCode != 0 {
            let msg = firstNonEmpty(stderr, stdout)
            if let msg, !msg.isEmpty {
                return PreToolHookResult(
                    allow: true,
                    message: "hook \(hookName) exit \(exitCode): \(msg.prefix(200))"
                )
            }
            return .allow
        }
        return .allow
    }

    // MARK: Logging

    static func appendLog(hooksDir: URL, phase: String, line: String) {
        logLock.lock()
        defer { logLock.unlock() }
        try? FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
        let logName: String
        switch phase {
        case "post": logName = "post-tool.log"
        case "pre": logName = "pre-tool.log"
        default: logName = "lifecycle.log"
        }
        let log = hooksDir.appendingPathComponent(logName)
        let entry = "\(ISO8601DateFormatter().string(from: Date())) \(phase) \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: log.path),
           let h = try? FileHandle(forWritingTo: log) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? entry.write(to: log, atomically: true, encoding: .utf8)
        }
    }

    private static func firstNonEmpty(_ a: String, _ b: String) -> String? {
        let at = a.trimmingCharacters(in: .whitespacesAndNewlines)
        if !at.isEmpty { return at }
        let bt = b.trimmingCharacters(in: .whitespacesAndNewlines)
        return bt.isEmpty ? nil : bt
    }

    private static func stripJSONNoise(_ s: String) -> String {
        // If reason was a full JSON blob, try to extract human text.
        if let d = parseDecisionJSON(s), let msg = d.message, !msg.isEmpty {
            return msg
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
