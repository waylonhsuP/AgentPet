import Foundation

/// How a newly spawned external terminal session should be hosted.
public enum AgentLaunchMode: String, CaseIterable, Sendable {
    case terminalWindow

    public var displayName: String {
        switch self {
        case .terminalWindow: return "開啟 Terminal.app 視窗啟動"
        }
    }
}

public struct AgentLaunchRequest: Equatable, Sendable {
    public let providerId: String
    public let directoryPath: String
    public let mode: AgentLaunchMode
    public let model: String?
    public let ownerPid: Int32?
    public let resumeSessionId: String?
    public let permissionMode: AgentPermissionMode

    public init(
        providerId: String,
        directoryPath: String,
        mode: AgentLaunchMode = .terminalWindow,
        model: String? = nil,
        ownerPid: Int32? = nil,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) {
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.mode = mode
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmed?.isEmpty == false) ? trimmed : nil
        self.ownerPid = ownerPid
        let trimmedResume = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resumeSessionId = (trimmedResume?.isEmpty == false) ? trimmedResume : nil
        // Enforce Human-in-the-Loop for MCP orchestrator workers (`ownerPid != nil`).
        self.permissionMode = (ownerPid != nil) ? .ask : permissionMode
    }
}

public struct AgentLaunchResult: Equatable, Sendable {
    public let success: Bool
    public let sessionName: String?
    public let launchedPid: Int32?
    public let cliSessionId: String?
    public let errorMessage: String?

    public init(
        success: Bool,
        sessionName: String? = nil,
        launchedPid: Int32? = nil,
        cliSessionId: String? = nil,
        errorMessage: String? = nil
    ) {
        self.success = success
        self.sessionName = sessionName
        self.launchedPid = launchedPid
        self.cliSessionId = cliSessionId
        self.errorMessage = errorMessage
    }
}

/// Launches external macOS Terminal.app sessions for `claude`, `codex`, or `agy`
/// (useful for first-time OAuth `/login`, `/mcp`, or native interactive menus).
public enum AgentLauncher {
    public static func isCommandAvailable(_ command: String) -> Bool {
        ShellRunner.resolveExecutable(named: command) != nil
    }

    /// Returns CLI flags implementing `permissionMode` for Terminal.app launches.
    public static func permissionModeArguments(for providerId: String, mode: AgentPermissionMode) -> [String] {
        guard mode != .ask else { return [] }
        switch providerId.lowercased() {
        case "claude":
            switch mode {
            case .ask: return []
            case .acceptEdits: return ["--permission-mode", "acceptEdits"]
            case .bypassAll: return ["--permission-mode", "bypassPermissions"]
            }
        case "codex":
            // Codex `--sandbox` and `--ask-for-approval` are global CLI flags valid both on
            // fresh sessions and before the `resume <id>` subcommand.
            switch mode {
            case .ask: return []
            case .acceptEdits: return ["--sandbox", "workspace-write", "--ask-for-approval", "on-request"]
            case .bypassAll: return ["--dangerously-bypass-approvals-and-sandbox"]
            }
        default:
            return []
        }
    }

    /// Builds CLI arguments for launching or resuming a session in external Terminal.app.
    public static func buildTerminalLaunchArguments(
        providerId: String,
        model: String?,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) -> [String] {
        let permArgs = permissionModeArguments(for: providerId, mode: permissionMode)
        if let resumeId = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !resumeId.isEmpty {
            return permArgs + AgentModelCatalog.interactiveResumeLaunchArguments(
                for: providerId,
                sessionId: resumeId,
                model: model
            )
        }
        return permArgs + AgentModelCatalog.launchArguments(for: providerId, model: model)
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
            return AgentLaunchResult(success: false, errorMessage: "這台電腦尚未安裝 `\(commandName)`，請先安裝後再啟動。")
        }

        if let model = request.model { AgentModelCatalog.recordCustomModel(model, for: commandName) }
        let effectivePermissionMode: AgentPermissionMode = (request.ownerPid != nil) ? .ask : request.permissionMode
        let cliArgs = buildTerminalLaunchArguments(
            providerId: commandName,
            model: request.model,
            resumeSessionId: request.resumeSessionId,
            permissionMode: effectivePermissionMode
        )
        return launchInTerminalWindow(cliURL: cliURL, cliArguments: cliArgs, directoryPath: request.directoryPath)
    }

    public static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
