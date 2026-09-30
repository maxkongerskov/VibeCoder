//
//  ProjectVerifyCommand.swift
//
//  Picks the project's own test command. No invented runner.
//

import Foundation

public struct LoopVerifyOutcome: Sendable, Equatable {
    public var exitCode: Int32
    public var output: String
    public var command: String?
    public var missingCommand: Bool

    public init(exitCode: Int32, output: String, command: String?, missingCommand: Bool) {
        self.exitCode = exitCode
        self.output = output
        self.command = command
        self.missingCommand = missingCommand
    }
}

public protocol LoopVerifying: Sendable {
    func verify(projectRoot: URL) async -> LoopVerifyOutcome
}

public enum ProjectVerifyCommand {
    /// First match wins: npm test, make test, just test, cargo test,
    /// swift test, pytest. Nil when none of those project files exist.
    public static func discover(projectRoot: URL) -> String? {
        let fm = FileManager.default
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: projectRoot.appendingPathComponent(name).path)
        }
        if exists("package.json"),
           let data = try? Data(contentsOf: projectRoot.appendingPathComponent("package.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = json["scripts"] as? [String: Any],
           scripts["test"] != nil {
            return "npm test"
        }
        if exists("Makefile"), makefileHasTest(projectRoot.appendingPathComponent("Makefile")) {
            return "make test"
        }
        if exists("justfile"), fileContains(projectRoot.appendingPathComponent("justfile"), needle: "test") {
            return "just test"
        }
        if exists("Cargo.toml") {
            return "cargo test"
        }
        if exists("Package.swift") {
            return "swift test"
        }
        if exists("pytest.ini") || exists("conftest.py") {
            return "pytest"
        }
        if exists("pyproject.toml"),
           fileContains(projectRoot.appendingPathComponent("pyproject.toml"), needle: "pytest") {
            return "pytest"
        }
        return nil
    }

    private static func makefileHasTest(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("\ntest:") || text.hasPrefix("test:") || text.contains("\n.PHONY: test")
    }

    private static func fileContains(_ url: URL, needle: String) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains(needle)
    }
}

public struct ShellLoopVerifier: LoopVerifying {
    /// When set, this string is the command. Tests use it. Production passes nil
    /// and the command comes from `ProjectVerifyCommand.discover`.
    public var commandOverride: String?

    public init(commandOverride: String? = nil) {
        self.commandOverride = commandOverride
    }

    public func verify(projectRoot: URL) async -> LoopVerifyOutcome {
        let command = commandOverride ?? ProjectVerifyCommand.discover(projectRoot: projectRoot)
        guard let command else {
            return LoopVerifyOutcome(
                exitCode: 127,
                output: "No project test, build, or lint command found.",
                command: nil,
                missingCommand: true)
        }
        let result = await Task.detached(priority: .userInitiated) {
            ShellCommandRunner.run(command, cwd: projectRoot)
        }.value
        return LoopVerifyOutcome(
            exitCode: result.0,
            output: result.1,
            command: command,
            missingCommand: false)
    }
}

enum ShellCommandRunner {
    static func run(_ command: String, cwd: URL) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (127, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, text)
    }
}
