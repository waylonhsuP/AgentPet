import Foundation

/// Result of a synchronous subprocess invocation.
public struct ShellResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let launchError: String?

    public var succeeded: Bool { launchError == nil && exitCode == 0 }

    public var errorSummary: String? {
        if let launchError { return launchError }
        guard exitCode != 0 else { return nil }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "exit \(exitCode)" : trimmed
    }
}

/// Shared synchronous subprocess, AppleScript, and executable/PATH resolution helper.
public enum ShellRunner {
    public static func run(
        _ executableURL: URL,
        arguments: [String] = [],
        stdinData: Data? = nil,
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil
    ) -> ShellResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if let stdinData {
            let stdinPipe = Pipe()
            process.standardInput = stdinPipe
            do {
                try process.run()
                stdinPipe.fileHandleForWriting.write(stdinData)
                try? stdinPipe.fileHandleForWriting.close()
            } catch {
                return ShellResult(exitCode: -1, stdout: "", stderr: "", launchError: error.localizedDescription)
            }
        } else {
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return ShellResult(exitCode: -1, stdout: "", stderr: "", launchError: error.localizedDescription)
            }
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ShellResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            launchError: nil
        )
    }

    public static func output(_ path: String, _ arguments: [String], requireZeroExit: Bool = false) -> String? {
        let res = run(URL(fileURLWithPath: path), arguments: arguments)
        guard res.launchError == nil, (!requireZeroExit || res.exitCode == 0) else { return nil }
        return res.stdout
    }

    public static func runAppleScript(_ source: String, arguments: [String] = [], appLabel: String) -> String? {
        let res = run(URL(fileURLWithPath: "/usr/bin/osascript"), arguments: ["-e", source, "--"] + arguments)
        if let err = res.launchError { return "無法呼叫 \(appLabel)：\(err)" }
        guard res.exitCode == 0 else {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return err.isEmpty ? "\(appLabel) 拒絕自動化控制，請在系統設定開啟「自動化」權限。" : err
        }
        if res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "not_found" {
            return "找不到對應 TTY 的 \(appLabel) 分頁"
        }
        return nil
    }

    public static func enrichedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin"]
        let current = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extra + [current]).joined(separator: ":")
        return env
    }

    public static func loginShellPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallback = [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
            "\(home)/.claude/local", "\(home)/.npm-global/bin", "\(home)/.bun/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        let shellOut = output("/bin/zsh", ["-lc", "printf %s \"$PATH\""], requireZeroExit: true)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var seen = Set<String>()
        return (fallback + shellOut.split(separator: ":").map(String.init))
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ":")
    }

    public static func resolveExecutable(named command: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/\(command)", "/usr/local/bin/\(command)",
            "\(home)/.local/bin/\(command)", "\(home)/.claude/local/\(command)",
            "\(home)/.npm-global/bin/\(command)", "\(home)/.bun/bin/\(command)",
            "/usr/bin/\(command)"
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: found)
        }
        if let resolved = output("/bin/zsh", ["-lc", "command -v \(command)"], requireZeroExit: true)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !resolved.isEmpty, fm.isExecutableFile(atPath: resolved) {
            return URL(fileURLWithPath: resolved)
        }
        return nil
    }
}
