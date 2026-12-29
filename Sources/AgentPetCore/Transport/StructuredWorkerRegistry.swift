import Foundation

/// Immutable point-in-time snapshot of a managed structured worker for UI, AgentMonitor, and Control API consumers.
public struct StructuredWorkerSnapshot: Identifiable, Equatable, Sendable {
    public var id: String { "\(providerId)-\(pid)" }

    public let pid: Int32
    public let sessionId: String
    public let cliSessionId: String?
    public let transcriptPath: String?
    public let providerId: String
    public let cwd: String
    public let model: String?
    public let ownerPid: Int32?
    public let permissionMode: AgentPermissionMode
    public let startedAt: Date
    public let state: AgentState
    public let statusDetail: String
    public let lastActivity: Date
    public let messages: [ChatMessage]
    public let streamingText: String
    public let pendingApproval: ApprovalRequest?
    public let exited: Bool
    public let exitCode: Int32?

    public var isWaitingApproval: Bool {
        pendingApproval != nil || state == .waiting
    }

    public var cliDisplayName: String {
        switch providerId.lowercased() {
        case "claude": return "Claude Code"
        case "codex": return "Codex CLI"
        case "agy": return "Antigravity (agy)"
        default: return providerId
        }
    }

    public var theme: AgentTheme {
        switch providerId.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "agy": return .agy
        default: return .generic
        }
    }

    public func toAgentInstance() -> AgentInstance {
        AgentInstance(
            pid: pid,
            providerId: providerId,
            cliDisplayName: cliDisplayName,
            theme: theme,
            cwd: cwd,
            projectLabel: CwdResolver.projectLabel(for: cwd, fallbackPid: pid),
            state: pendingApproval != nil ? .waiting : state,
            statusDetail: pendingApproval.map { "等待確認：\($0.title)" } ?? statusDetail,
            statusSource: "transport-\(providerId)",
            lastActivity: lastActivity,
            startedAt: startedAt,
            launchArgs: "\(providerId) --structured-transport" + (cliSessionId.map { " --session-id \($0)" } ?? "")
        )
    }

    public func toManagedSessionSummary() -> ManagedSessionSummary {
        ManagedSessionSummary(
            pid: pid,
            sessionId: sessionId,
            providerId: providerId,
            directoryPath: cwd,
            ownerPid: ownerPid,
            cliSessionId: cliSessionId
        )
    }
}

/// Manages active structured `AgentWorkerTransport` instances, keeping an in-memory conversation
/// transcript cache, real-time streaming buffer, pending Human-in-the-Loop approval state,
/// and per-manager `ownerPid` ownership tracking.
public final class StructuredWorkerRegistry: @unchecked Sendable {
    public static let shared = StructuredWorkerRegistry()

    public typealias TransportFactory = @Sendable (_ providerId: String, _ resumeSessionId: String?) throws -> any AgentWorkerTransport

    private final class Entry: @unchecked Sendable {
        let transport: any AgentWorkerTransport
        let pid: Int32
        let sessionId: String
        let providerId: String
        let cwd: String
        let model: String?
        let ownerPid: Int32?
        let startedAt: Date

        var permissionMode: AgentPermissionMode
        var cliSessionId: String?
        var transcriptPath: String?
        var state: AgentState = .idle
        var statusDetail: String = "結構化會話就緒"
        var lastActivity: Date
        var messages: [ChatMessage] = []
        var streamingText: String = ""
        var pendingApproval: ApprovalRequest?
        var exited: Bool = false
        var exitCode: Int32?
        var eventTask: Task<Void, Never>?

        init(
            transport: any AgentWorkerTransport,
            pid: Int32,
            providerId: String,
            cwd: String,
            model: String?,
            ownerPid: Int32?,
            permissionMode: AgentPermissionMode,
            startedAt: Date
        ) {
            self.transport = transport
            self.pid = pid
            self.sessionId = "ap-worker-\(pid)"
            self.providerId = providerId.lowercased()
            self.cwd = cwd
            self.model = model
            self.ownerPid = ownerPid
            self.permissionMode = permissionMode
            self.startedAt = startedAt
            self.lastActivity = startedAt
            self.cliSessionId = transport.sessionId
        }

        func snapshot() -> StructuredWorkerSnapshot {
            StructuredWorkerSnapshot(
                pid: pid,
                sessionId: sessionId,
                cliSessionId: cliSessionId ?? transport.sessionId,
                transcriptPath: transcriptPath,
                providerId: providerId,
                cwd: cwd,
                model: model,
                ownerPid: ownerPid,
                permissionMode: permissionMode,
                startedAt: startedAt,
                state: state,
                statusDetail: statusDetail,
                lastActivity: lastActivity,
                messages: messages,
                streamingText: streamingText,
                pendingApproval: pendingApproval,
                exited: exited,
                exitCode: exitCode
            )
        }
    }

    private let lock = NSLock()
    private var entriesByPid: [Int32: Entry] = [:]
    private var onChangeObservers: [UUID: @Sendable () -> Void] = [:]
    private let transportFactory: TransportFactory

    public init(transportFactory: TransportFactory? = nil) {
        self.transportFactory = transportFactory ?? { providerId, resumeId in
            try Self.defaultTransportFactory(providerId: providerId, resumeSessionId: resumeId)
        }
    }

    /// Default factory creating the provider-appropriate structured transport.
    public static func defaultTransportFactory(
        providerId: String,
        resumeSessionId: String?,
        permissionMode: AgentPermissionMode = .ask
    ) throws -> any AgentWorkerTransport {
        switch providerId.lowercased() {
        case "claude":
            return ClaudeStreamJSONTransport(resumeSessionId: resumeSessionId, permissionMode: permissionMode)
        case "codex":
            return CodexAppServerTransport(resumeSessionId: resumeSessionId, permissionMode: permissionMode)
        case "agy":
            return AgyACPTransport(resumeSessionId: resumeSessionId, permissionMode: permissionMode)
        default:
            throw WorkerTransportError.unsupportedOperation("Provider '\(providerId)' 尚無對應的結構化 Transport")
        }
    }

    /// Registers a change observer invoked whenever worker state, messages, streaming deltas, or approvals change.
    @discardableResult
    public func addChangeObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            onChangeObservers[token] = observer
        }
        return token
    }

    public func removeChangeObserver(_ token: UUID) {
        lock.withLock {
            _ = onChangeObservers.removeValue(forKey: token)
        }
    }

    private func notifyObservers() {
        let observers = lock.withLock { Array(onChangeObservers.values) }
        for observer in observers {
            observer()
        }
    }

    // MARK: - Async Lifecycle Operations

    public func spawn(
        providerId: String,
        directoryPath: String,
        model: String? = nil,
        initialPrompt: String? = nil,
        ownerPid: Int32? = nil,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) async throws -> StructuredWorkerSnapshot {
        let normalizedProvider = providerId.lowercased()
        // Enforce Human-in-the-Loop for MCP orchestrator workers (`ownerPid != nil`): never auto-approve.
        let effectivePermissionMode: AgentPermissionMode = (ownerPid != nil) ? .ask : permissionMode
        let transport = try transportFactory(normalizedProvider, resumeSessionId)
        if effectivePermissionMode != .ask {
            try await transport.setPermissionMode(effectivePermissionMode)
        }
        do {
            try await transport.start(cwd: directoryPath, model: model, initialPrompt: initialPrompt)
        } catch {
            try? await transport.stop(force: true)
            throw error
        }

        guard let pid = transport.pid, pid > 1 else {
            try? await transport.stop(force: true)
            throw WorkerTransportError.protocolError("無法取得啟動後的 Worker PID")
        }

        let now = Date()
        let entry = Entry(
            transport: transport,
            pid: pid,
            providerId: normalizedProvider,
            cwd: directoryPath,
            model: model,
            ownerPid: ownerPid,
            permissionMode: effectivePermissionMode,
            startedAt: now
        )
        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            entry.state = .working
            entry.statusDetail = "思考回覆中"
            entry.messages.append(ChatMessage(role: .user, text: prompt, timestamp: now))
        }

        let initialSnapshot: StructuredWorkerSnapshot = lock.withLock {
            entriesByPid[pid] = entry
            return entry.snapshot()
        }

        entry.eventTask = Task.detached(priority: .utility) { [weak self, weak entry] in
            for await event in transport.events {
                guard let self, let entry else { break }
                self.apply(event: event, to: entry)
            }
            if let self, let entry {
                self.markStreamClosed(for: entry)
            }
        }

        notifyObservers()
        return initialSnapshot
    }

    public func send(pid: Int32, prompt: String) async throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let transport: any AgentWorkerTransport = try lock.withLock {
            guard let entry = entriesByPid[pid], !entry.exited else {
                throw WorkerTransportError.alreadyStopped
            }
            entry.messages.append(ChatMessage(role: .user, text: trimmed, timestamp: Date()))
            entry.streamingText = ""
            entry.state = .working
            entry.statusDetail = "思考回覆中"
            entry.lastActivity = Date()
            return entry.transport
        }

        notifyObservers()
        try await transport.send(prompt: trimmed)
    }

    public func respondApproval(pid: Int32, requestId: String, allow: Bool) async throws {
        let (entry, transport, currentPending): (Entry, any AgentWorkerTransport, ApprovalRequest?) = try lock.withLock {
            guard let entry = entriesByPid[pid], !entry.exited else {
                throw WorkerTransportError.alreadyStopped
            }
            return (entry, entry.transport, entry.pendingApproval)
        }

        if let currentPending, currentPending.id != requestId {
            throw WorkerTransportError.approvalNotPending(requestId)
        }

        try await transport.respondApproval(requestId: requestId, allow: allow)

        lock.withLock {
            if entry.pendingApproval?.id == requestId {
                entry.pendingApproval = nil
            }
            if entry.state == .waiting {
                entry.state = allow ? .working : .idle
                entry.statusDetail = allow ? "使用者已核准，繼續執行中" : "使用者已拒絕此操作"
            }
            entry.lastActivity = Date()
        }

        notifyObservers()
    }

    public func setPermissionMode(pid: Int32, mode: AgentPermissionMode) async throws {
        let (entry, transport): (Entry, any AgentWorkerTransport) = try lock.withLock {
            guard let entry = entriesByPid[pid], !entry.exited else {
                throw WorkerTransportError.alreadyStopped
            }
            if entry.ownerPid != nil {
                throw WorkerTransportError.unsupportedOperation("MCP 主管派出的 Worker 維持人工確認，不允許切換自動同意")
            }
            return (entry, entry.transport)
        }

        try await transport.setPermissionMode(mode)

        lock.withLock {
            entry.permissionMode = mode
            if let pending = entry.pendingApproval {
                let toolLower = (pending.toolName ?? "").lowercased()
                let isQuestion = toolLower == "askuserquestion" || toolLower.contains("question")
                let editTools: Set<String> = ["edit", "write", "multiedit", "notebookedit", "edit_file", "write_file", "filechange", "file_change"]
                let clearedByBypass = (mode == .bypassAll && !isQuestion)
                let clearedByAcceptEdits = (mode == .acceptEdits && (editTools.contains(toolLower) || toolLower.contains("edit") || toolLower.contains("write") || toolLower.contains("file")))
                if clearedByBypass || clearedByAcceptEdits {
                    entry.pendingApproval = nil
                    if entry.state == .waiting {
                        entry.state = .working
                        entry.statusDetail = "已切換為\(mode.shortLabel)，繼續執行中"
                    }
                }
            }
            entry.lastActivity = Date()
        }

        notifyObservers()
    }

    @discardableResult
    public func stop(pid: Int32, force: Bool = false) async -> Bool {
        let removed: (transport: any AgentWorkerTransport, task: Task<Void, Never>?)? = lock.withLock {
            guard let entry = entriesByPid.removeValue(forKey: pid) else {
                return nil
            }
            entry.exited = true
            entry.pendingApproval = nil
            let task = entry.eventTask
            entry.eventTask = nil
            return (entry.transport, task)
        }
        guard let removed else { return false }

        try? await removed.transport.stop(force: force)
        removed.task?.cancel()
        notifyObservers()
        return true
    }

    /// Synchronously stops all active structured workers during app termination.
    public func stopAllSync() {
        lock.lock()
        let all = Array(entriesByPid.values)
        entriesByPid.removeAll()
        lock.unlock()

        guard !all.isEmpty else { return }
        let group = DispatchGroup()
        for entry in all {
            entry.eventTask?.cancel()
            group.enter()
            Task.detached(priority: .userInitiated) {
                try? await entry.transport.stop(force: true)
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 2.5)
        notifyObservers()
    }

    // MARK: - Synchronous Bridge Helpers (for LocalHookServer / AgentControlService)

    public func spawnSync(
        providerId: String,
        directoryPath: String,
        model: String? = nil,
        initialPrompt: String? = nil,
        ownerPid: Int32? = nil,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) -> Result<StructuredWorkerSnapshot, Error> {
        runBlocking {
            try await self.spawn(
                providerId: providerId,
                directoryPath: directoryPath,
                model: model,
                initialPrompt: initialPrompt,
                ownerPid: ownerPid,
                resumeSessionId: resumeSessionId,
                permissionMode: permissionMode
            )
        }
    }

    public func sendSync(pid: Int32, prompt: String) -> String? {
        let res: Result<Void, Error> = runBlocking {
            try await self.send(pid: pid, prompt: prompt)
        }
        if case .failure(let error) = res { return error.localizedDescription }
        return nil
    }

    public func respondApprovalSync(pid: Int32, requestId: String, allow: Bool) -> String? {
        let res: Result<Void, Error> = runBlocking {
            try await self.respondApproval(pid: pid, requestId: requestId, allow: allow)
        }
        if case .failure(let error) = res { return error.localizedDescription }
        return nil
    }

    public func setPermissionModeSync(pid: Int32, mode: AgentPermissionMode) -> String? {
        let res: Result<Void, Error> = runBlocking {
            try await self.setPermissionMode(pid: pid, mode: mode)
        }
        if case .failure(let error) = res { return error.localizedDescription }
        return nil
    }

    @discardableResult
    public func stopSync(pid: Int32, force: Bool = false) -> Bool {
        let res: Result<Bool, Error> = runBlocking {
            await self.stop(pid: pid, force: force)
        }
        if case .success(let stopped) = res { return stopped }
        return false
    }

    // MARK: - Queries

    public var activeWorkerCount: Int {
        activeSnapshots().count
    }

    public func isStructuredWorker(pid: Int32) -> Bool {
        lock.lock()
        let exists = entriesByPid[pid].map { !$0.exited } ?? false
        lock.unlock()
        return exists
    }

    public func snapshot(for pid: Int32) -> StructuredWorkerSnapshot? {
        lock.lock()
        let snap = entriesByPid[pid]?.snapshot()
        lock.unlock()
        return snap
    }

    public func activeSnapshots() -> [StructuredWorkerSnapshot] {
        lock.lock()
        let snaps = entriesByPid.values.filter { !$0.exited }.map { $0.snapshot() }
        lock.unlock()
        return snaps.sorted { $0.startedAt < $1.startedAt }
    }

    public func activeSessionSummaries() -> [ManagedSessionSummary] {
        activeSnapshots().map { $0.toManagedSessionSummary() }
    }

    public func activeAgentInstances() -> [AgentInstance] {
        activeSnapshots().map { $0.toAgentInstance() }
    }

    // MARK: - Event Consumer

    private func apply(event: WorkerEvent, to entry: Entry) {
        let now = Date()
        lock.lock()
        entry.lastActivity = now

        switch event {
        case .sessionReady(let sid, let transcriptPath):
            entry.cliSessionId = sid
            if let transcriptPath, !transcriptPath.isEmpty {
                entry.transcriptPath = transcriptPath
            }

        case .stateChanged(let newState):
            entry.state = newState
            switch newState {
            case .working:
                if entry.pendingApproval == nil {
                    entry.statusDetail = "運作中"
                }
            case .waiting:
                if entry.pendingApproval == nil {
                    entry.statusDetail = "等待確認指令"
                }
            case .idle:
                entry.statusDetail = "回合完成，等待輸入"
            }

        case .assistantDelta(let delta):
            entry.streamingText.append(delta)
            if entry.state != .waiting {
                entry.state = .working
                entry.statusDetail = "串流輸出回覆中"
            }

        case .assistantMessage(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.streamingText = ""
            if !trimmed.isEmpty {
                if entry.messages.last?.role != .assistant || entry.messages.last?.text != trimmed {
                    entry.messages.append(ChatMessage(role: .assistant, text: trimmed, timestamp: now))
                    if entry.messages.count > 200 {
                        entry.messages.removeFirst(entry.messages.count - 200)
                    }
                }
            }

        case .toolActivity(let name, let summary):
            entry.state = .working
            entry.statusDetail = "呼叫 \(name)"
            entry.messages.append(ChatMessage(role: .tool, text: summary, toolName: name, timestamp: now))
            if entry.messages.count > 200 {
                entry.messages.removeFirst(entry.messages.count - 200)
            }

        case .approvalRequired(let request):
            entry.pendingApproval = request
            entry.state = .waiting
            entry.statusDetail = "等待確認：\(request.title)"

        case .turnCompleted(let result):
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = trimmed.isEmpty ? entry.streamingText.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
            entry.streamingText = ""
            if !fallbackText.isEmpty {
                if entry.messages.last?.role != .assistant || entry.messages.last?.text != fallbackText {
                    entry.messages.append(ChatMessage(role: .assistant, text: fallbackText, timestamp: now))
                    if entry.messages.count > 200 {
                        entry.messages.removeFirst(entry.messages.count - 200)
                    }
                }
            }
            if entry.pendingApproval == nil {
                entry.state = .idle
                entry.statusDetail = "回合完成，等待輸入"
            }

        case .exited(let code):
            entry.exited = true
            entry.exitCode = code
            entry.pendingApproval = nil
            entry.streamingText = ""
            entry.state = .idle
            entry.statusDetail = "已結束（exit \(code)）"
            entriesByPid.removeValue(forKey: entry.pid)
        }
        lock.unlock()

        notifyObservers()
    }

    private func markStreamClosed(for entry: Entry) {
        lock.lock()
        let wasActive = !entry.exited
        if wasActive {
            entry.exited = true
            entry.pendingApproval = nil
            entry.streamingText = ""
            entriesByPid.removeValue(forKey: entry.pid)
        }
        lock.unlock()
        if wasActive {
            notifyObservers()
        }
    }

    private final class BlockingResultBox<T>: @unchecked Sendable {
        var value: Result<T, Error>?
        init() {}
    }

    private func runBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
        let box = BlockingResultBox<T>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do {
                box.value = .success(try await operation())
            } catch {
                box.value = .failure(error)
            }
            sem.signal()
        }
        sem.wait()
        return box.value ?? .failure(WorkerTransportError.protocolError("內部排程異常"))
    }
}
