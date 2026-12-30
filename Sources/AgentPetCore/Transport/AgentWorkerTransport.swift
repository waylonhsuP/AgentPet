import Foundation
import Darwin

/// Distinguishes tool permission prompts from structured multi-choice questions.
public enum ApprovalKind: String, Equatable, Hashable, Codable, Sendable {
    case permission
    case choice
}

/// A concrete selectable option provided by a structured protocol request (e.g. ACP `options` or Claude `AskUserQuestion`).
public struct ApprovalOption: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let id: String
    public let label: String
    public let description: String?
    public let isDestructive: Bool

    public init(
        id: String,
        label: String,
        description: String? = nil,
        isDestructive: Bool = false
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.isDestructive = isDestructive
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, description, isDestructive
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.label = try container.decode(String.self, forKey: .label)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.isDestructive = try container.decodeIfPresent(Bool.self, forKey: .isDestructive) ?? false
    }
}

/// Represents a structured tool/permission approval or choice request emitted by a worker transport
/// and surfaced to the human user in AgentPet's desktop UI.
public struct ApprovalRequest: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let toolName: String?
    public let detail: String
    public let isInteractive: Bool
    public let createdAt: Date
    public let kind: ApprovalKind
    public let options: [ApprovalOption]

    public init(
        id: String,
        title: String,
        toolName: String? = nil,
        detail: String,
        isInteractive: Bool = true,
        createdAt: Date = Date(),
        kind: ApprovalKind = .permission,
        options: [ApprovalOption] = []
    ) {
        self.id = id
        self.title = title
        self.toolName = toolName
        self.detail = detail
        self.isInteractive = isInteractive
        self.createdAt = createdAt
        self.kind = kind
        self.options = options
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, toolName, detail, isInteractive, createdAt, kind, options
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.toolName = try container.decodeIfPresent(String.self, forKey: .toolName)
        self.detail = try container.decode(String.self, forKey: .detail)
        self.isInteractive = try container.decodeIfPresent(Bool.self, forKey: .isInteractive) ?? true
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.kind = try container.decodeIfPresent(ApprovalKind.self, forKey: .kind) ?? .permission
        self.options = try container.decodeIfPresent([ApprovalOption].self, forKey: .options) ?? []
    }
}

/// Structured lifecycle and conversation events emitted by an `AgentWorkerTransport`.
public enum WorkerEvent: Equatable, Sendable {
    case sessionReady(sessionId: String, transcriptPath: String?)
    case stateChanged(AgentState)
    case assistantDelta(String)
    case assistantMessage(String)
    case toolActivity(name: String, summary: String)
    case approvalRequired(ApprovalRequest)
    case turnCompleted(result: String)
    case exited(exitCode: Int32)
}

/// Errors raised by `AgentWorkerTransport` implementations.
public enum WorkerTransportError: Error, LocalizedError, Equatable, Sendable {
    case executableNotFound(String)
    case invalidDirectory(String)
    case notStarted
    case alreadyStopped
    case protocolError(String)
    case timeout(String)
    case approvalNotPending(String)
    case unsupportedOperation(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let cmd):
            return "找不到 `\(cmd)` 指令，請確認已安裝於 PATH 中。"
        case .invalidDirectory(let path):
            return "工作目錄不存在或無法存取：\(path)"
        case .notStarted:
            return "Worker 尚未啟動。"
        case .alreadyStopped:
            return "Worker 已經結束。"
        case .protocolError(let detail):
            return "協定通訊錯誤：\(detail)"
        case .timeout(let detail):
            return "等待 Worker 回應逾時：\(detail)"
        case .approvalNotPending(let id):
            return "找不到待處理的核准請求：\(id)"
        case .unsupportedOperation(let detail):
            return "不支援的操作：\(detail)"
        }
    }
}

/// Tool approval policy for GUI-launched agents (MCP orchestrator workers always stay `.ask`).
public enum AgentPermissionMode: String, CaseIterable, Codable, Equatable, Sendable {
    /// Default safe mode: prompt the user for tool approvals (Human-in-the-Loop).
    case ask
    /// Auto-approve file edits (`acceptEdits`), while still prompting for shell/other risky tools.
    case acceptEdits
    /// Claude Code auto mode (`--permission-mode auto`): a classifier vets each action. Claude only.
    case auto
    /// Auto-approve all tool calls (`bypassPermissions` / automatic allow on structured transports).
    case bypassAll

    public var shortLabel: String {
        switch self {
        case .ask: return "預設詢問"
        case .acceptEdits: return "自動編輯"
        case .auto: return "Auto 模式"
        case .bypassAll: return "全部自動同意"
        }
    }

    public var detailLabel: String {
        switch self {
        case .ask: return "每次執行指令或改檔前詢問"
        case .acceptEdits: return "自動同意改檔，執行指令仍詢問"
        case .auto: return "Claude 自行判斷風險，擋下危險操作"
        case .bypassAll: return "自動同意工具與指令（仍保留問答）"
        }
    }

    /// Modes offered for `providerId`; `.auto` has no Codex / agy equivalent.
    public static func options(for providerId: String) -> [AgentPermissionMode] {
        providerId.lowercased() == "claude" ? allCases : allCases.filter { $0 != .auto }
    }

    public var claudePermissionModeValue: String {
        switch self {
        case .ask: return "default"
        case .acceptEdits: return "acceptEdits"
        case .auto: return "auto"
        case .bypassAll: return "bypassPermissions"
        }
    }

    /// Strict whitelist of non-destructive file-editing tools auto-approved in `.acceptEdits` mode.
    /// Explicitly rejects destructive tools such as `delete_file`, `remove_file`, or shell commands.
    public static func isEditOnlyTool(_ rawName: String?) -> Bool {
        guard let rawName else { return false }
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if lower.contains("delete") || lower.contains("remove") || lower.contains("unlink") || lower.contains("rm ") {
            return false
        }
        let whitelist: Set<String> = [
            "edit", "write", "multiedit", "notebookedit",
            "edit_file", "write_file", "create_file", "patch_file",
            "apply_patch", "filechange", "file_change",
            "replace_file_content", "multi_replace_file_content", "write_to_file"
        ]
        return whitelist.contains(lower)
    }

    private static let defaultsKey = "agentpet.gui.defaultPermissionMode"

    public static func loadSavedDefault() -> AgentPermissionMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = AgentPermissionMode(rawValue: raw) else {
            return .ask
        }
        return mode
    }

    public static func saveDefault(_ mode: AgentPermissionMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: defaultsKey)
    }
}

/// Unified abstraction over structured CLI worker transports (`claude -p stream-json`,
/// `codex app-server`, `agy acp`).
public protocol AgentWorkerTransport: Sendable {
    var providerId: String { get }
    var pid: Int32? { get }
    var sessionId: String? { get }
    var events: AsyncStream<WorkerEvent> { get }

    func start(cwd: String, model: String?, initialPrompt: String?) async throws
    func send(prompt: String) async throws
    func respondApproval(requestId: String, allow: Bool) async throws
    func respondApproval(requestId: String, optionId: String) async throws
    func setPermissionMode(_ mode: AgentPermissionMode) async throws
    func stop(force: Bool) async throws
}

public extension AgentWorkerTransport {
    func setPermissionMode(_ mode: AgentPermissionMode) async throws {}

    func respondApproval(requestId: String, optionId: String) async throws {
        let normalized = optionId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isDeny = normalized == "deny" || normalized == "reject" || normalized == "cancel"
            || normalized.hasPrefix("deny_") || normalized.hasPrefix("reject_")
        try await respondApproval(requestId: requestId, allow: !isDeny)
    }
}

/// Guaranteed process-tree termination helper shared by structured transports so neither
/// `<defunct>` zombies nor separate-process-group orphaned subshells survive `stop(force:)`.
public enum ProcessTreeTerminator {
    public static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Terminates `process` and all descendant processes (including children that started their own
    /// process group, such as Bash tool subshells), waiting until the leader is reaped.
    public static func terminate(
        process: Process,
        force: Bool,
        gracefulTimeout: TimeInterval = 1.5,
        killTimeout: TimeInterval = 2.0
    ) {
        let leaderPid = process.processIdentifier
        guard leaderPid > 1 else { return }

        let initialTable = ProcessTreeResolver.captureTable()
        let initialDescendants = ProcessTreeResolver.descendants(of: leaderPid, in: initialTable)

        if !force {
            signalDescendants(initialDescendants, signal: SIGTERM)
            _ = Darwin.kill(leaderPid, SIGTERM)
            if waitForProcessExit(process, timeout: gracefulTimeout) {
                sweepStragglers(initialDescendants, signal: SIGKILL)
                return
            }
        }

        // Escalate (or immediately force-kill) across the entire descendant tree and leader.
        let latestTable = ProcessTreeResolver.captureTable()
        let latestDescendants = ProcessTreeResolver.descendants(of: leaderPid, in: latestTable)
        var mergedByPid: [Int32: ProcessTreeNode] = [:]
        for node in initialDescendants { mergedByPid[node.pid] = node }
        for node in latestDescendants { mergedByPid[node.pid] = node }
        let allDescendants = Array(mergedByPid.values)

        signalDescendants(allDescendants, signal: SIGKILL)
        _ = Darwin.kill(leaderPid, SIGKILL)
        _ = waitForProcessExit(process, timeout: killTimeout)
        sweepStragglers(allDescendants, signal: SIGKILL)
    }

    private static func signalDescendants(_ descendants: [ProcessTreeNode], signal: Int32) {
        guard !descendants.isEmpty else { return }
        var signaledGroups = Set<Int32>()
        for node in descendants {
            let dpid = node.pid
            guard dpid > 1 else { continue }
            let pgid = Darwin.getpgid(dpid)
            if pgid > 1 && pgid == dpid && signaledGroups.insert(pgid).inserted {
                _ = Darwin.kill(-pgid, signal)
            }
            _ = Darwin.kill(dpid, signal)
        }
    }

    private static func sweepStragglers(_ snapshots: [ProcessTreeNode], signal: Int32) {
        guard !snapshots.isEmpty else { return }
        let currentTable = ProcessTreeResolver.captureTable()
        var signaledGroups = Set<Int32>()
        for snap in snapshots {
            guard let live = currentTable[snap.pid], live.comm == snap.comm else { continue }
            let pgid = Darwin.getpgid(snap.pid)
            if pgid > 1 && pgid == snap.pid && signaledGroups.insert(pgid).inserted {
                _ = Darwin.kill(-pgid, signal)
            }
            _ = Darwin.kill(snap.pid, signal)
        }
    }

    @discardableResult
    private static func waitForProcessExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        if !process.isRunning {
            process.waitUntilExit()
            return true
        }
        return false
    }
}
