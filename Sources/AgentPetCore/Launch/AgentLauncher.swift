import Foundation

/// How a newly spawned agent should be hosted.
public enum AgentLaunchMode: String, CaseIterable, Sendable {
    case backgroundTmux
    case terminalWindow

    public var displayName: String {
        switch self {
        case .backgroundTmux: return "背景無終端啟動（推薦，直接從迷你視窗對話）"
        case .terminalWindow: return "開啟 Terminal 視窗啟動"
        }
    }
}

/// Request payload for spawning a brand-new AI CLI agent in a chosen workspace directory.
public struct AgentLaunchRequest: Equatable, Sendable {
    public let providerId: String
    public let directoryPath: String
    public let mode: AgentLaunchMode
    public let model: String?

    public init(
        providerId: String,
        directoryPath: String,
        mode: AgentLaunchMode = .backgroundTmux,
        model: String? = nil
    ) {
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.mode = mode
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

/// Result returned after attempting to launch a new AI CLI agent.
public struct AgentLaunchResult: Equatable, Sendable {
    public let success: Bool
    public let sessionName: String?
    public let errorMessage: String?

    public init(success: Bool, sessionName: String? = nil, errorMessage: String? = nil) {
        self.success = success
        self.sessionName = sessionName
        self.errorMessage = errorMessage
    }
}

/// Launches new `claude`, `codex`, or `agy` agent sessions directly in a chosen folder without requiring
/// the user to open a terminal or type commands.
public enum AgentLauncher {
    /// Checks whether a CLI command (e.g. `claude`, `codex`, `agy`, `tmux`) is available on this Mac.
    public static func isCommandAvailable(_ command: String) -> Bool {
        AgentResumeCommandBuilder.resolveExecutableURL(named: command) != nil
    }

    /// Launches a new agent according to `request`.
    public static func launch(_ request: AgentLaunchRequest) -> AgentLaunchResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !request.directoryPath.isEmpty,
              fm.fileExists(atPath: request.directoryPath, isDirectory: &isDir),
              isDir.boolValue else {
            return AgentLaunchResult(success: false, errorMessage: "所選資料夾不存在或無法存取。")
        }

        let commandName = request.providerId.lowercased()
        guard let cliURL = AgentResumeCommandBuilder.resolveExecutableURL(named: commandName) else {
            return AgentLaunchResult(
                success: false,
                errorMessage: "找不到 `\(commandName)` 指令，請確認已安裝於 PATH 中。"
            )
        }

        let cliArgs = AgentModelCatalog.launchArguments(for: commandName, model: request.model)
        if let model = request.model {
            AgentModelCatalog.recordCustomModel(model, for: commandName)
        }

        switch request.mode {
        case .backgroundTmux:
            return launchInDetachedTmux(cliURL: cliURL, cliArguments: cliArgs, directoryPath: request.directoryPath)
        case .terminalWindow:
            return launchInTerminalWindow(cliURL: cliURL, cliArguments: cliArgs, directoryPath: request.directoryPath)
        }
    }

    /// Builds the tmux CLI argument array for a detached background agent session (unit-testable).
    public static func buildDetachedTmuxArguments(
        sessionName: String,
        directoryPath: String,
        cliPath: String,
        cliArguments: [String] = [],
        pathEnv: String
    ) -> [String] {
        var args: [String] = [
            "new-session", "-d",
            "-x", "140", "-y", "40",
            "-s", sessionName,
            "-c", directoryPath,
            "-e", "PATH=\(pathEnv)"
        ]
        if cliArguments.isEmpty {
            args.append(cliPath)
        } else {
            // `--` prevents tmux from interpreting CLI flags like `-m` or `--model` as tmux options.
            args.append("--")
            args.append(cliPath)
            args.append(contentsOf: cliArguments)
        }
        args.append(contentsOf: [
            ";",
            "set-option", "-t", sessionName, "status", "off",
            ";",
            "set-option", "-t", sessionName, "mouse", "on"
        ])
        return args
    }

    /// Safely switches model for an AgentPet-managed detached background tmux session (`ap-gui-*`)
    /// by starting a new detached tmux session with `--model`/`-m` (+ `--resume <sid>` when available)
    /// and then closing the old session — avoiding TUI `/model` crashes completely.
    public static func relaunchBackgroundTmux(
        oldSessionName: String,
        providerId: String,
        directoryPath: String,
        sessionId: String?,
        model: String?
    ) -> AgentLaunchResult {
        let commandName = providerId.lowercased()
        guard let cliURL = AgentResumeCommandBuilder.resolveExecutableURL(named: commandName) else {
            return AgentLaunchResult(
                success: false,
                errorMessage: "找不到 `\(commandName)` 指令，無法重啟切換模型。"
            )
        }

        let cliArgs = AgentModelCatalog.interactiveResumeLaunchArguments(
            for: commandName,
            sessionId: sessionId,
            model: model
        )
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AgentModelCatalog.recordCustomModel(model, for: commandName)
        }

        let launchResult = launchInDetachedTmux(
            cliURL: cliURL,
            cliArguments: cliArgs,
            directoryPath: directoryPath
        )
        if launchResult.success {
            _ = TerminalInputInjector.killTmuxSession(named: oldSessionName)
        }
        return launchResult
    }

    /// Escapes a path safely for single-quoted POSIX shell usage.
    public static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Launch Implementations

    private static func launchInDetachedTmux(
        cliURL: URL,
        cliArguments: [String],
        directoryPath: String
    ) -> AgentLaunchResult {
        guard let tmuxURL = AgentResumeCommandBuilder.resolveExecutableURL(named: "tmux") else {
            return AgentLaunchResult(
                success: false,
                errorMessage: "背景啟動需要 `tmux`（可用 `brew install tmux` 安裝），或改選「開啟 Terminal 視窗啟動」。"
            )
        }

        let sessionName = "ap-gui-\(Int.random(in: 10000...99999))"
        let fullPath = resolveLoginShellPath()
        let args = buildDetachedTmuxArguments(
            sessionName: sessionName,
            directoryPath: directoryPath,
            cliPath: cliURL.path,
            cliArguments: cliArguments,
            pathEnv: fullPath
        )

        let process = Process()
        process.executableURL = tmuxURL
        process.arguments = args
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return AgentLaunchResult(
                    success: false,
                    errorMessage: err?.isEmpty == false ? err : "tmux 啟動失敗 (exit \(process.terminationStatus))"
                )
            }
            return AgentLaunchResult(success: true, sessionName: sessionName)
        } catch {
            return AgentLaunchResult(
                success: false,
                errorMessage: "無法啟動 tmux：\(error.localizedDescription)"
            )
        }
    }

    private static func launchInTerminalWindow(
        cliURL: URL,
        cliArguments: [String],
        directoryPath: String
    ) -> AgentLaunchResult {
        let fullCommand = ([cliURL.path] + cliArguments).map(shellSingleQuoted).joined(separator: " ")
        let shellCmd = "cd \(shellSingleQuoted(directoryPath)) && \(fullCommand)"
        let script = """
        on run argv
            set cmdText to item 1 of argv
            tell application "Terminal"
                activate
                do script cmdText
            end tell
        end run
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, "--", shellCmd]
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return AgentLaunchResult(
                    success: false,
                    errorMessage: err?.isEmpty == false ? err : "無法開啟 Terminal 視窗"
                )
            }
            return AgentLaunchResult(success: true)
        } catch {
            return AgentLaunchResult(
                success: false,
                errorMessage: "無法執行 osascript：\(error.localizedDescription)"
            )
        }
    }

    private static func resolveLoginShellPath() -> String {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let fallbackParts = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "\(home)/.bun/bin",
            ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        ]

        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "printf %s \"$PATH\""]
        let stdout = Pipe()
        probe.standardOutput = stdout
        probe.standardError = Pipe()
        probe.standardInput = FileHandle.nullDevice

        do {
            try probe.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            if probe.terminationStatus == 0,
               let shellPath = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !shellPath.isEmpty {
                return shellPath
            }
        } catch {
            // Fall through to fallback PATH.
        }
        return fallbackParts.joined(separator: ":")
    }
}

/// Persists recently used project folders for 1-click launching in the New Agent panel.
public enum RecentFoldersStore {
    private static let key = "agentpet.recentLaunchFolders"
    private static let maxCount = 6

    public static func load() -> [String] {
        let stored = UserDefaults.standard.stringArray(forKey: key) ?? []
        let fm = FileManager.default
        return stored.filter { path in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    public static func record(_ path: String) {
        let cleaned = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        var list = load().filter { $0 != cleaned }
        list.insert(cleaned, at: 0)
        if list.count > maxCount {
            list = Array(list.prefix(maxCount))
        }
        UserDefaults.standard.set(list, forKey: key)
    }
}
