import Foundation
import Darwin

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
    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    public static func run(
        _ executableURL: URL,
        arguments: [String] = [],
        stdinData: Data? = nil,
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        timeout: TimeInterval? = nil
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

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        let stdinPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            process.standardInput = p
            stdinPipe = p
        } else {
            process.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return ShellResult(exitCode: -1, stdout: "", stderr: "", launchError: error.localizedDescription)
        }

        // Drain stdout and stderr concurrently to avoid 64KB pipe buffer deadlocks.
        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let ioQueue = DispatchQueue.global(qos: .utility)

        readGroup.enter()
        ioQueue.async {
            outBox.set((try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data())
            readGroup.leave()
        }
        readGroup.enter()
        ioQueue.async {
            errBox.set((try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data())
            readGroup.leave()
        }

        if let stdinData, let stdinPipe {
            ioQueue.async {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        if let timeout, timeout > 0 {
            if exitSemaphore.wait(timeout: .now() + timeout) == .timedOut {
                process.terminate()
                if exitSemaphore.wait(timeout: .now() + 0.15) == .timedOut {
                    let pid = process.processIdentifier
                    if pid > 1 {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                    _ = exitSemaphore.wait(timeout: .now() + 0.25)
                }
                _ = readGroup.wait(timeout: .now() + 0.25)
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
                return ShellResult(
                    exitCode: -1,
                    stdout: String(data: outBox.get(), encoding: .utf8) ?? "",
                    stderr: String(data: errBox.get(), encoding: .utf8) ?? "",
                    launchError: "指令執行逾時"
                )
            }
        } else {
            exitSemaphore.wait()
        }

        readGroup.wait()
        return ShellResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outBox.get(), encoding: .utf8) ?? "",
            stderr: String(data: errBox.get(), encoding: .utf8) ?? "",
            launchError: nil
        )
    }

    public static func output(
        _ path: String,
        _ arguments: [String],
        requireZeroExit: Bool = false,
        timeout: TimeInterval? = nil
    ) -> String? {
        let res = run(URL(fileURLWithPath: path), arguments: arguments, timeout: timeout)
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

    private final class LoginEnvCache: @unchecked Sendable {
        static let shared = LoginEnvCache()
        private let lock = NSLock()
        private var cached: [String: String]?

        func getOrLoad(_ loader: () -> [String: String]) -> [String: String] {
            lock.lock()
            if let existing = cached {
                lock.unlock()
                return existing
            }
            lock.unlock()

            let loaded = loader()
            lock.lock()
            if let existing = cached {
                lock.unlock()
                return existing
            }
            cached = loaded
            lock.unlock()
            return loaded
        }
    }

    private static func userShellPath() -> String {
        let fm = FileManager.default
        if let envShell = ProcessInfo.processInfo.environment["SHELL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envShell.isEmpty, fm.isExecutableFile(atPath: envShell) {
            return envShell
        }
        return "/bin/zsh"
    }

    public static func mergePaths(_ components: [String]) -> String {
        var seen = Set<String>()
        var result: [String] = []
        for entry in components {
            for part in entry.split(separator: ":") {
                let s = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty, seen.insert(s).inserted {
                    result.append(s)
                }
            }
        }
        return result.joined(separator: ":")
    }

    public static func enrichedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin"]
        env["PATH"] = mergePaths(extra + [env["PATH"] ?? "/usr/bin:/bin"])
        return env
    }

    /// Loads and caches the user's login-interactive shell environment (`nvm`, `fnm`, `mise`,
    /// `~/.npm-global/bin`, `~/.claude/local`, custom exports), falling back cleanly to
    /// `ProcessInfo.processInfo.environment` merged with `loginShellPath()`.
    public static func loginShellEnvironment() -> [String: String] {
        LoginEnvCache.shared.getOrLoad {
            let baseEnv = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let fallbackPaths = [
                "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
                "\(home)/.claude/local", "\(home)/.npm-global/bin", "\(home)/.bun/bin",
                "/usr/bin", "/bin", "/usr/sbin", "/sbin"
            ]

            let shell = userShellPath()
            let script = "printf '__AP_ENV_BEGIN__\\n'; /usr/bin/env; printf '__AP_ENV_END__\\n'"
            let candidates: [[String]] = [["-lic", script], ["-lc", script]]

            var parsed: [String: String] = [:]
            for args in candidates {
                let res = run(URL(fileURLWithPath: shell), arguments: args, timeout: 3.5)
                guard res.succeeded, !res.stdout.isEmpty else { continue }
                let extracted = parseLineDelimitedEnvironment(res.stdout)
                if !extracted.isEmpty {
                    parsed = extracted
                    break
                }
            }

            var merged = baseEnv
            if !parsed.isEmpty {
                let skipKeys: Set<String> = ["_", "SHLVL", "PWD", "OLDPWD"]
                for (k, v) in parsed where !skipKeys.contains(k) {
                    merged[k] = v
                }
                merged["PATH"] = mergePaths([parsed["PATH"] ?? "", baseEnv["PATH"] ?? ""] + fallbackPaths)
            } else {
                merged["PATH"] = mergePaths([loginShellPath(), baseEnv["PATH"] ?? ""] + fallbackPaths)
            }
            return merged
        }
    }

    public static func parseLineDelimitedEnvironment(_ raw: String) -> [String: String] {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        }
        let beginIdx = lines.firstIndex(of: "__AP_ENV_BEGIN__").map { $0 + 1 } ?? 0
        let endIdx = lines.lastIndex(of: "__AP_ENV_END__") ?? lines.count
        guard beginIdx < endIdx else { return [:] }

        var dict: [String: String] = [:]
        for line in lines[beginIdx..<endIdx] {
            guard !line.isEmpty, let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            guard !key.isEmpty, !key.contains(where: \.isWhitespace) else { continue }
            let value = String(line[line.index(after: eq)...])
            dict[key] = value
        }
        return dict
    }

    public static func loginShellPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallback = [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
            "\(home)/.claude/local", "\(home)/.npm-global/bin", "\(home)/.bun/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        let shellOut = output(userShellPath(), ["-lc", "printf %s \"$PATH\""], requireZeroExit: true, timeout: 3.5)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return mergePaths(fallback + [shellOut])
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
        if let resolved = output(userShellPath(), ["-lc", "command -v -- \"$1\"", "_", command], requireZeroExit: true, timeout: 3.5)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !resolved.isEmpty, fm.isExecutableFile(atPath: resolved) {
            return URL(fileURLWithPath: resolved)
        }
        return nil
    }
}
