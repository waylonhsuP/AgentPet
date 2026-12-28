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

public struct AgentLaunchRequest: Equatable, Sendable {
    public let providerId: String
    public let directoryPath: String
    public let mode: AgentLaunchMode
    public let model: String?

    public init(providerId: String, directoryPath: String, mode: AgentLaunchMode = .backgroundTmux, model: String? = nil) {
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.mode = mode
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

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

/// Launches new `claude`, `codex`, or `agy` sessions directly in a chosen folder.
public enum AgentLauncher {
    public static func isCommandAvailable(_ command: String) -> Bool {
        ShellRunner.resolveExecutable(named: command) != nil
    }

    public static func launch(_ request: AgentLaunchRequest) -> AgentLaunchResult {
        var isDir: ObjCBool = false
        guard !request.directoryPath.isEmpty,
              FileManager.default.fileExists(atPath: request.directoryPath, isDirectory: &isDir),
              isDir.boolValue else {
            return AgentLaunchResult(success: false, errorMessage: "所選資料夾不存在或無法存取。")
        }

        let commandName = request.providerId.lowercased()
        guard let cliURL = ShellRunner.resolveExecutable(named: commandName) else {
            return AgentLaunchResult(success: false, errorMessage: "找不到 `\(commandName)` 指令，請確認已安裝於 PATH 中。")
        }

        let cliArgs = AgentModelCatalog.launchArguments(for: commandName, model: request.model)
        if let model = request.model { AgentModelCatalog.recordCustomModel(model, for: commandName) }

        switch request.mode {
        case .backgroundTmux:
            return launchInDetachedTmux(cliURL: cliURL, cliArguments: cliArgs, directoryPath: request.directoryPath)
        case .terminalWindow:
            return launchInTerminalWindow(cliURL: cliURL, cliArguments: cliArgs, directoryPath: request.directoryPath)
        }
    }

    public static func buildDetachedTmuxArguments(
        sessionName: String,
        directoryPath: String,
        cliPath: String,
        cliArguments: [String] = [],
        pathEnv: String
    ) -> [String] {
        var args = [
            "new-session", "-d", "-x", "140", "-y", "40",
            "-s", sessionName, "-c", directoryPath, "-e", "PATH=\(pathEnv)"
        ]
        if cliArguments.isEmpty {
            args.append(cliPath)
        } else {
            args.append(contentsOf: ["--", cliPath] + cliArguments)
        }
        return args + [";", "set-option", "-t", sessionName, "status", "off", ";", "set-option", "-t", sessionName, "mouse", "on"]
    }

    public static func relaunchBackgroundTmux(
        oldSessionName: String,
        providerId: String,
        directoryPath: String,
        sessionId: String?,
        model: String?
    ) -> AgentLaunchResult {
        let commandName = providerId.lowercased()
        guard let cliURL = ShellRunner.resolveExecutable(named: commandName) else {
            return AgentLaunchResult(success: false, errorMessage: "找不到 `\(commandName)` 指令，無法重啟切換模型。")
        }

        let cliArgs = AgentModelCatalog.interactiveResumeLaunchArguments(for: commandName, sessionId: sessionId, model: model)
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AgentModelCatalog.recordCustomModel(model, for: commandName)
        }

        let result = launchInDetachedTmux(cliURL: cliURL, cliArguments: cliArgs, directoryPath: directoryPath)
        if result.success { _ = TerminalInputInjector.killTmuxSession(named: oldSessionName) }
        return result
    }

    public static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func launchInDetachedTmux(cliURL: URL, cliArguments: [String], directoryPath: String) -> AgentLaunchResult {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else {
            return AgentLaunchResult(success: false, errorMessage: "背景啟動需要 `tmux`（可用 `brew install tmux` 安裝），或改選「開啟 Terminal 視窗啟動」。")
        }

        let sessionName = "ap-gui-\(Int.random(in: 10000...99999))"
        let args = buildDetachedTmuxArguments(
            sessionName: sessionName,
            directoryPath: directoryPath,
            cliPath: cliURL.path,
            cliArguments: cliArguments,
            pathEnv: ShellRunner.loginShellPath()
        )
        let res = ShellRunner.run(tmuxURL, arguments: args)
        guard res.succeeded else {
            return AgentLaunchResult(success: false, errorMessage: res.errorSummary.map { "tmux 啟動失敗：\($0)" } ?? "tmux 啟動失敗")
        }
        return AgentLaunchResult(success: true, sessionName: sessionName)
    }

    private static func launchInTerminalWindow(cliURL: URL, cliArguments: [String], directoryPath: String) -> AgentLaunchResult {
        let fullCommand = ([cliURL.path] + cliArguments).map(shellSingleQuoted).joined(separator: " ")
        let shellCmd = "cd \(shellSingleQuoted(directoryPath)) && \(fullCommand)"
        let script = """
        on run argv
            tell application "Terminal"
                activate
                do script (item 1 of argv)
            end tell
        end run
        """
        if let err = ShellRunner.runAppleScript(script, arguments: [shellCmd], appLabel: "Terminal") {
            return AgentLaunchResult(success: false, errorMessage: err)
        }
        return AgentLaunchResult(success: true)
    }
}

/// Persists recently used project folders for 1-click launching in the New Agent panel.
public enum RecentFoldersStore {
    private static let key = "agentpet.recentLaunchFolders"
    private static let maxCount = 6

    public static func load() -> [String] {
        let fm = FileManager.default
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).filter {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue
        }
    }

    public static func record(_ path: String) {
        let cleaned = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let updated = Array(([cleaned] + load().filter { $0 != cleaned }).prefix(maxCount))
        UserDefaults.standard.set(updated, forKey: key)
    }
}
