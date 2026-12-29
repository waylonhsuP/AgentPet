import Foundation

/// How a newly spawned agent should be hosted.
public enum AgentLaunchMode: String, CaseIterable, Sendable {
    case backgroundBuiltIn
    case terminalWindow

    /// Backwards-compatible alias for older callers.
    public static let backgroundTmux: AgentLaunchMode = .backgroundBuiltIn

    public var displayName: String {
        switch self {
        case .backgroundBuiltIn: return "背景直接啟動（免裝 tmux，直接從迷你視窗對話）"
        case .terminalWindow: return "開啟 Terminal 視窗啟動"
        }
    }
}

public struct AgentLaunchRequest: Equatable, Sendable {
    public let providerId: String
    public let directoryPath: String
    public let mode: AgentLaunchMode
    public let model: String?
    public let ownerPid: Int32?
    public let cliSessionId: String?
    public let resumeSessionId: String?
    public let permissionMode: AgentPermissionMode

    public init(
        providerId: String,
        directoryPath: String,
        mode: AgentLaunchMode = .backgroundBuiltIn,
        model: String? = nil,
        ownerPid: Int32? = nil,
        cliSessionId: String? = nil,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) {
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.mode = mode
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmed?.isEmpty == false) ? trimmed : nil
        self.ownerPid = ownerPid
        let trimmedSid = cliSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cliSessionId = (trimmedSid?.isEmpty == false) ? trimmedSid : nil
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

/// Launches new `claude`, `codex`, or `agy` sessions directly in a chosen folder.
public enum AgentLauncher {
    public static func isCommandAvailable(_ command: String) -> Bool {
        ShellRunner.resolveExecutable(named: command) != nil
    }

    /// Returns CLI flags implementing `permissionMode` for interactive PTY/Terminal launches.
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

    /// Builds CLI arguments for a newly spawned built-in PTY session, binding Claude sessions to a
    /// deterministic `--session-id <uuid>` (or `--resume <id>` / `resume <id>` when resuming an existing session)
    /// so concurrent agents in the same repo never collide on transcripts.
    public static func buildManagedLaunchArguments(
        providerId: String,
        model: String?,
        cliSessionId: String?,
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
        var args = permArgs + AgentModelCatalog.launchArguments(for: providerId, model: model)
        if providerId.lowercased() == "claude",
           let sid = cliSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sid.isEmpty {
            args.append(contentsOf: ["--session-id", sid])
        }
        return args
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

        switch request.mode {
        case .backgroundBuiltIn:
            if let resumeId = request.resumeSessionId {
                let cliArgs = buildManagedLaunchArguments(
                    providerId: commandName,
                    model: request.model,
                    cliSessionId: nil,
                    resumeSessionId: resumeId,
                    permissionMode: effectivePermissionMode
                )
                return launchInManagedPTY(
                    providerId: commandName,
                    cliURL: cliURL,
                    cliArguments: cliArgs,
                    directoryPath: request.directoryPath,
                    ownerPid: request.ownerPid,
                    cliSessionId: resumeId
                )
            }
            let boundSessionId: String? = commandName == "claude"
                ? (request.cliSessionId ?? UUID().uuidString.lowercased())
                : request.cliSessionId
            let cliArgs = buildManagedLaunchArguments(
                providerId: commandName,
                model: request.model,
                cliSessionId: boundSessionId,
                permissionMode: effectivePermissionMode
            )
            return launchInManagedPTY(
                providerId: commandName,
                cliURL: cliURL,
                cliArguments: cliArgs,
                directoryPath: request.directoryPath,
                ownerPid: request.ownerPid,
                cliSessionId: boundSessionId
            )
        case .terminalWindow:
            let permArgs = permissionModeArguments(for: commandName, mode: effectivePermissionMode)
            let cliArgs: [String]
            if let resumeId = request.resumeSessionId {
                cliArgs = permArgs + AgentModelCatalog.interactiveResumeLaunchArguments(
                    for: commandName,
                    sessionId: resumeId,
                    model: request.model
                )
            } else {
                cliArgs = permArgs + AgentModelCatalog.launchArguments(for: commandName, model: request.model)
            }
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

    /// Relaunches an AgentPet-owned built-in PTY session with the newly chosen model or target session ID
    /// (or a clean fresh session when `startFresh` is true), then cleanly terminates the old PTY process group.
    public static func relaunchBackgroundManaged(
        oldPid: Int32,
        providerId: String,
        directoryPath: String,
        sessionId: String?,
        model: String?,
        startFresh: Bool = false
    ) -> AgentLaunchResult {
        let commandName = providerId.lowercased()
        guard let cliURL = ShellRunner.resolveExecutable(named: commandName) else {
            return AgentLaunchResult(success: false, errorMessage: "找不到 `\(commandName)` 指令，無法重啟會話。")
        }

        let oldSession = ManagedPTYManager.shared.session(for: oldPid)
        let cliArgs: [String]
        let boundSessionId: String?
        if startFresh {
            boundSessionId = commandName == "claude" ? UUID().uuidString.lowercased() : nil
            cliArgs = buildManagedLaunchArguments(
                providerId: commandName,
                model: model,
                cliSessionId: boundSessionId
            )
        } else {
            let trimmedTarget = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveSessionId = (trimmedTarget?.isEmpty == false) ? trimmedTarget : oldSession?.cliSessionId
            boundSessionId = effectiveSessionId
            cliArgs = AgentModelCatalog.interactiveResumeLaunchArguments(
                for: commandName,
                sessionId: effectiveSessionId,
                model: model
            )
        }

        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AgentModelCatalog.recordCustomModel(model, for: commandName)
        }

        let preservedOwnerPid = oldSession?.ownerPid
        let result = launchInManagedPTY(
            providerId: commandName,
            cliURL: cliURL,
            cliArguments: cliArgs,
            directoryPath: directoryPath,
            ownerPid: preservedOwnerPid,
            cliSessionId: boundSessionId
        )
        if result.success {
            ManagedPTYManager.shared.terminate(pid: oldPid)
        }
        return result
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

    private static func launchInManagedPTY(
        providerId: String,
        cliURL: URL,
        cliArguments: [String],
        directoryPath: String,
        ownerPid: Int32? = nil,
        cliSessionId: String? = nil
    ) -> AgentLaunchResult {
        let spawned = ManagedPTYManager.shared.spawn(
            providerId: providerId,
            executableURL: cliURL,
            arguments: cliArguments,
            directoryPath: directoryPath,
            ownerPid: ownerPid,
            cliSessionId: cliSessionId
        )
        guard let session = spawned.session else {
            return AgentLaunchResult(success: false, errorMessage: spawned.errorMessage ?? "內建終端啟動失敗")
        }
        return AgentLaunchResult(
            success: true,
            sessionName: session.sessionId,
            launchedPid: session.pid,
            cliSessionId: session.cliSessionId
        )
    }

    private static func launchInDetachedTmux(cliURL: URL, cliArguments: [String], directoryPath: String) -> AgentLaunchResult {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else {
            return AgentLaunchResult(success: false, errorMessage: "找不到 `tmux` 指令。")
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
