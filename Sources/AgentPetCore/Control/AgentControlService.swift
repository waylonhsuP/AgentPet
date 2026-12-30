import Foundation
import Darwin

/// Local multi-agent orchestration control plane mounted onto `LocalHookServer`.
/// Manages structured workers via `StructuredWorkerRegistry` while enforcing per-manager
/// worker quotas, ownership boundaries, and Human-in-the-Loop approval safety.
public final class AgentControlService: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var maxWorkersPerManager: Int
        public var waitPollIntervalSeconds: TimeInterval
        public var minWaitTimeoutSeconds: TimeInterval
        public var maxWaitTimeoutSeconds: TimeInterval
        public var defaultWaitTimeoutSeconds: TimeInterval
        public var allowedProviders: Set<String>

        public init(
            maxWorkersPerManager: Int = 6,
            waitPollIntervalSeconds: TimeInterval = 0.5,
            minWaitTimeoutSeconds: TimeInterval = 5.0,
            maxWaitTimeoutSeconds: TimeInterval = 300.0,
            defaultWaitTimeoutSeconds: TimeInterval = 120.0,
            allowedProviders: Set<String> = ["claude", "codex", "agy"]
        ) {
            self.maxWorkersPerManager = maxWorkersPerManager
            self.waitPollIntervalSeconds = waitPollIntervalSeconds
            self.minWaitTimeoutSeconds = minWaitTimeoutSeconds
            self.maxWaitTimeoutSeconds = maxWaitTimeoutSeconds
            self.defaultWaitTimeoutSeconds = defaultWaitTimeoutSeconds
            self.allowedProviders = allowedProviders
        }
    }

    public struct Dependencies: Sendable {
        public var listMonitorAgents: @Sendable () -> [AgentInstance]
        public var triggerScan: @Sendable () -> Void
        public var onAgentTerminated: @Sendable (Int32) -> Void
        public var loadHistory: @Sendable (AgentInstance, Int) -> ChatSessionHistory
        public var isProcessAlive: @Sendable (Int32) -> Bool
        public var resolveAncestors: @Sendable (Int32) -> [Int32]
        public var currentProcessPid: @Sendable () -> Int32
        public var structuredRegistry: StructuredWorkerRegistry

        public init(
            listMonitorAgents: @escaping @Sendable () -> [AgentInstance],
            triggerScan: @escaping @Sendable () -> Void = {},
            onAgentTerminated: @escaping @Sendable (Int32) -> Void = { _ in },
            loadHistory: @escaping @Sendable (AgentInstance, Int) -> ChatSessionHistory = { _, _ in
                ChatSessionHistory(sessionId: nil, transcriptPath: nil, messages: [])
            },
            isProcessAlive: @escaping @Sendable (Int32) -> Bool = { pid in
                guard pid > 1 else { return false }
                return Darwin.kill(pid, 0) == 0 || errno == EPERM
            },
            resolveAncestors: @escaping @Sendable (Int32) -> [Int32] = { pid in
                let table = ProcessTreeResolver.captureTable()
                return ProcessTreeResolver.ancestors(of: pid, in: table).map(\.pid)
            },
            currentProcessPid: @escaping @Sendable () -> Int32 = {
                ProcessInfo.processInfo.processIdentifier
            },
            structuredRegistry: StructuredWorkerRegistry = .shared
        ) {
            self.listMonitorAgents = listMonitorAgents
            self.triggerScan = triggerScan
            self.onAgentTerminated = onAgentTerminated
            self.loadHistory = loadHistory
            self.isProcessAlive = isProcessAlive
            self.resolveAncestors = resolveAncestors
            self.currentProcessPid = currentProcessPid
            self.structuredRegistry = structuredRegistry
        }

        public static func live(monitor: AgentMonitor) -> Dependencies {
            Dependencies(
                listMonitorAgents: { [weak monitor] in
                    monitor?.currentAgentsSnapshot() ?? []
                },
                triggerScan: { [weak monitor] in
                    Task { @MainActor in
                        monitor?.scanOnce()
                    }
                },
                onAgentTerminated: { [weak monitor] pid in
                    Task { @MainActor in
                        monitor?.removeAgent(pid: pid)
                        monitor?.scanOnce()
                    }
                },
                loadHistory: { agent, limit in
                    ChatTranscriptReader.loadHistory(for: agent, maxMessages: limit)
                },
                structuredRegistry: .shared
            )
        }
    }

    public let configuration: Configuration
    private let deps: Dependencies
    private let terminatedLock = NSLock()
    private var recentlyTerminatedPids: [Int32: Date] = [:]
    private static let terminatedRetentionSeconds: TimeInterval = 5.0

    public init(dependencies: Dependencies, configuration: Configuration = Configuration()) {
        self.deps = dependencies
        self.configuration = configuration
    }

    public convenience init(monitor: AgentMonitor, configuration: Configuration = Configuration()) {
        self.init(dependencies: .live(monitor: monitor), configuration: configuration)
    }

    // MARK: - HTTP Router

    public func handle(
        request: LocalHookServer.ParsedHTTPRequest,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> LocalHTTPResponse {
        let segments = request.path.split(separator: "/").map(String.init)
        guard segments.first == "agents" else {
            return .error(404, "Not Found", code: "not_found", message: "Unknown endpoint")
        }

        switch (request.method, segments.count) {
        case ("GET", 1):
            return handleListAgents()

        case ("POST", 2) where segments[1] == "spawn":
            return handleSpawnAgent(request: request)

        case ("POST", 2) where segments[1] == "wait":
            return handleWaitAgents(request: request, pathPid: nil, shouldCancel: shouldCancel)

        case ("DELETE", 2):
            guard let pid = parseValidPid(segments[1]) else {
                return .error(400, "Bad Request", code: "invalid_pid", message: "Invalid target PID")
            }
            return handleDeleteAgent(pid: pid, request: request)

        case ("POST", 3) where segments[2] == "send":
            guard let pid = parseValidPid(segments[1]) else {
                return .error(400, "Bad Request", code: "invalid_pid", message: "Invalid target PID")
            }
            return handleSendToAgent(pid: pid, request: request)

        case ("GET", 3) where segments[2] == "output":
            guard let pid = parseValidPid(segments[1]) else {
                return .error(400, "Bad Request", code: "invalid_pid", message: "Invalid target PID")
            }
            return handleReadOutput(pid: pid, request: request)

        case ("POST", 3) where segments[2] == "wait":
            guard let pid = parseValidPid(segments[1]) else {
                return .error(400, "Bad Request", code: "invalid_pid", message: "Invalid target PID")
            }
            return handleWaitAgents(request: request, pathPid: pid, shouldCancel: shouldCancel)

        default:
            return .error(404, "Not Found", code: "not_found", message: "Unknown control route: \(request.method) \(request.path)")
        }
    }

    // MARK: - GET /agents

    private func handleListAgents() -> LocalHTTPResponse {
        let agents = resolvedAgents()
        let items = agents.map { agent -> AgentDTO in
            if let structured = deps.structuredRegistry.snapshot(for: agent.pid) {
                let waiting = structured.isWaitingApproval
                let effectiveState = waiting ? "waiting_approval" : structured.state.rawValue
                let detail = structured.pendingApproval.map { "等待確認：\($0.title)" } ?? structured.statusDetail
                return AgentDTO(
                    pid: structured.pid,
                    providerId: structured.providerId,
                    cwd: structured.cwd,
                    projectLabel: CwdResolver.projectLabel(for: structured.cwd, fallbackPid: structured.pid),
                    state: effectiveState,
                    statusDetail: detail,
                    isManagedPTY: true,
                    isWaitingApproval: waiting,
                    ownerPid: structured.ownerPid,
                    lastActivity: Self.formatISO8601(structured.lastActivity),
                    transportMode: "structured",
                    pendingApproval: structured.pendingApproval
                )
            }

            let waitingApproval = (agent.pendingApprovalCount > 0)
                || (agent.state == .waiting && Self.isApprovalStatusDetail(agent.statusDetail))
            return AgentDTO(
                pid: agent.pid,
                providerId: agent.providerId,
                cwd: agent.cwd,
                projectLabel: agent.projectLabel,
                state: waitingApproval ? "waiting_approval" : agent.state.rawValue,
                statusDetail: agent.statusDetail,
                isManagedPTY: false,
                isWaitingApproval: waitingApproval,
                ownerPid: nil,
                lastActivity: agent.lastActivity.map(Self.formatISO8601),
                transportMode: "external",
                pendingApproval: nil
            )
        }

        let payload = ListAgentsResponse(ok: true, count: items.count, agents: items)
        return .encodable(200, "OK", payload)
    }

    // MARK: - POST /agents/spawn

    private func handleSpawnAgent(request: LocalHookServer.ParsedHTTPRequest) -> LocalHTTPResponse {
        guard let body = try? JSONDecoder().decode(SpawnRequest.self, from: request.body) else {
            return .error(400, "Bad Request", code: "invalid_json", message: "Invalid spawn request JSON body")
        }

        let providerId = body.providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard configuration.allowedProviders.contains(providerId) else {
            let allowed = configuration.allowedProviders.sorted().joined(separator: ", ")
            return .error(400, "Bad Request", code: "invalid_provider", message: "providerId must be one of: \(allowed)")
        }

        let expandedDir = NSString(string: body.directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
        var isDir: ObjCBool = false
        guard !expandedDir.isEmpty,
              FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir),
              isDir.boolValue else {
            return .error(400, "Bad Request", code: "invalid_directory", message: "directoryPath does not exist or is not a directory")
        }

        let managerPid = resolveManagerPid(from: request, bodyCallerPid: body.callerPid)
        if let managerPid {
            let managerWorkerCount = deps.structuredRegistry.activeSessionSummaries()
                .filter { $0.ownerPid == managerPid }
                .count
            guard managerWorkerCount < configuration.maxWorkersPerManager else {
                return .error(
                    429,
                    "Too Many Requests",
                    code: "too_many_sessions",
                    message: "Manager PID \(managerPid) has reached the maximum of \(configuration.maxWorkersPerManager) concurrent workers. Stop one of your workers before spawning another."
                )
            }
        }

        let trimmedPrompt = body.initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let spawnRes = deps.structuredRegistry.spawnSync(
            providerId: providerId,
            directoryPath: expandedDir,
            model: body.model,
            initialPrompt: trimmedPrompt.isEmpty ? nil : trimmedPrompt,
            ownerPid: managerPid,
            resumeSessionId: body.resumeSessionId
        )

        switch spawnRes {
        case .failure(let error):
            return .error(
                500,
                "Internal Server Error",
                code: "spawn_failed",
                message: error.localizedDescription
            )
        case .success(let snapshot):
            clearTerminated(pid: snapshot.pid)
            deps.triggerScan()
            let waiting = snapshot.isWaitingApproval
            let stateStr = waiting ? "waiting_approval" : snapshot.state.rawValue
            let response = SpawnResponse(
                ok: true,
                pid: snapshot.pid,
                sessionId: snapshot.sessionId,
                cliSessionId: snapshot.cliSessionId,
                ownerPid: managerPid,
                state: stateStr,
                promptSent: !trimmedPrompt.isEmpty,
                needsHumanApproval: waiting ? true : nil,
                transportMode: "structured",
                pendingApproval: snapshot.pendingApproval
            )
            return .encodable(200, "OK", response)
        }
    }

    // MARK: - POST /agents/{pid}/send

    private func handleSendToAgent(pid: Int32, request: LocalHookServer.ParsedHTTPRequest) -> LocalHTTPResponse {
        guard let body = try? JSONDecoder().decode(SendRequest.self, from: request.body) else {
            return .error(400, "Bad Request", code: "invalid_json", message: "Invalid JSON body; expected {\"text\": \"...\"}")
        }
        let trimmed = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .error(400, "Bad Request", code: "empty_text", message: "text must not be empty")
        }

        switch SlashCommandGuard.evaluate(trimmed) {
        case .blockInteractiveTUI(let cmd):
            return .error(
                400,
                "Bad Request",
                code: "interactive_tui_command_blocked",
                message: "Command '\(cmd)' opens a full-screen interactive TUI modal that cannot be controlled via the API."
            )
        case .routeToSessionResume:
            return .error(
                400,
                "Bad Request",
                code: "interactive_tui_command_blocked",
                message: "Command '/resume' cannot be injected directly into a running worker; use the AgentPet UI session picker or spawn with resumeSessionId instead."
            )
        case .allow, .routeToModelSwitch:
            break
        }

        // Prevent sending messages to AgentPet itself or to the calling manager agent.
        if pid == deps.currentProcessPid() {
            return .error(403, "Forbidden", code: "cannot_send_to_self", message: "Cannot send messages to AgentPet itself")
        }
        if let callerPid = extractCallerPid(from: request, bodyCallerPid: body.callerPid) {
            if callerPid == pid || deps.resolveAncestors(callerPid).contains(pid) {
                return .error(403, "Forbidden", code: "cannot_send_to_self", message: "Manager agent cannot send messages to itself")
            }
        }

        if let snap = deps.structuredRegistry.snapshot(for: pid), !snap.exited {
            if snap.isWaitingApproval {
                return .error(
                    409,
                    "Conflict",
                    code: "waiting_approval",
                    message: "Target agent \(pid) is waiting for human approval. Please ask the user to confirm Allow/Deny in AgentPet's desktop UI."
                )
            }
            if let sendError = deps.structuredRegistry.sendSync(pid: pid, prompt: trimmed) {
                return .error(500, "Internal Server Error", code: "send_failed", message: sendError)
            }
            deps.triggerScan()
            let payload = SendResponse(ok: true, pid: pid, channel: "structured-\(snap.providerId)")
            return .encodable(200, "OK", payload)
        }

        if resolvedAgents().contains(where: { $0.pid == pid }) {
            return .error(
                409,
                "Conflict",
                code: "no_live_channel",
                message: "Target agent \(pid) is an external terminal session and cannot receive programmatic messages."
            )
        }

        return .error(404, "Not Found", code: "agent_not_found", message: "No active agent found with PID \(pid)")
    }

    // MARK: - GET /agents/{pid}/output

    private func handleReadOutput(pid: Int32, request: LocalHookServer.ParsedHTTPRequest) -> LocalHTTPResponse {
        let rawLimit = request.queryItems["limit"].flatMap(Int.init) ?? 15
        let limit = min(max(rawLimit, 1), 200)

        if let snap = deps.structuredRegistry.snapshot(for: pid), !snap.exited {
            var allMessages = snap.messages
            let streaming = snap.streamingText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !streaming.isEmpty {
                allMessages.append(ChatMessage(role: .assistant, text: streaming, timestamp: snap.lastActivity))
            }
            let dtoMessages = allMessages.suffix(limit).map { msg in
                TranscriptMessageDTO(
                    role: msg.role.rawValue,
                    text: msg.text,
                    toolName: msg.toolName,
                    timestamp: msg.timestamp.map(Self.formatISO8601)
                )
            }
            let effectiveState = snap.isWaitingApproval ? "waiting_approval" : snap.state.rawValue
            let response = AgentOutputResponse(
                ok: true,
                pid: snap.pid,
                providerId: snap.providerId,
                state: effectiveState,
                sessionId: snap.cliSessionId ?? snap.sessionId,
                currentModel: snap.model,
                messages: dtoMessages,
                transportMode: "structured",
                pendingApproval: snap.pendingApproval
            )
            return .encodable(200, "OK", response)
        }

        guard let agent = resolvedAgents().first(where: { $0.pid == pid }) else {
            return .error(404, "Not Found", code: "agent_not_found", message: "No active agent found with PID \(pid)")
        }

        let history = deps.loadHistory(agent, limit)
        let messages = history.messages.suffix(limit).map { msg in
            TranscriptMessageDTO(
                role: msg.role.rawValue,
                text: msg.text,
                toolName: msg.toolName,
                timestamp: msg.timestamp.map(Self.formatISO8601)
            )
        }
        let waitingApproval = (agent.pendingApprovalCount > 0)
            || (agent.state == .waiting && Self.isApprovalStatusDetail(agent.statusDetail))
        let response = AgentOutputResponse(
            ok: true,
            pid: agent.pid,
            providerId: agent.providerId,
            state: waitingApproval ? "waiting_approval" : agent.state.rawValue,
            sessionId: history.sessionId,
            currentModel: history.currentModel,
            messages: messages,
            transportMode: "external",
            pendingApproval: nil
        )
        return .encodable(200, "OK", response)
    }

    // MARK: - POST /agents/wait & POST /agents/{pid}/wait

    private func handleWaitAgents(
        request: LocalHookServer.ParsedHTTPRequest,
        pathPid: Int32?,
        shouldCancel: @escaping @Sendable () -> Bool
    ) -> LocalHTTPResponse {
        let decodedBody: WaitRequest?
        if request.body.isEmpty {
            decodedBody = nil
        } else {
            guard let parsed = try? JSONDecoder().decode(WaitRequest.self, from: request.body) else {
                return .error(400, "Bad Request", code: "invalid_json", message: "Invalid wait request JSON body")
            }
            decodedBody = parsed
        }

        var rawPids: [Int32] = []
        if let bodyPids = decodedBody?.pids, !bodyPids.isEmpty {
            rawPids = bodyPids
        } else if let pathPid {
            rawPids = [pathPid]
        }

        var targetPids: [Int32] = []
        var seen = Set<Int32>()
        for p in rawPids where p > 1 {
            if seen.insert(p).inserted { targetPids.append(p) }
        }
        guard !targetPids.isEmpty else {
            return .error(400, "Bad Request", code: "missing_pids", message: "At least one valid target PID is required")
        }

        let mode = (decodedBody?.mode ?? "any").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard mode == "any" || mode == "all" else {
            return .error(400, "Bad Request", code: "invalid_mode", message: "mode must be \"any\" or \"all\"")
        }

        let requestedTimeout = decodedBody?.timeoutSeconds ?? configuration.defaultWaitTimeoutSeconds
        let clampedTimeout = min(max(requestedTimeout, configuration.minWaitTimeoutSeconds), configuration.maxWaitTimeoutSeconds)
        let pollInterval = max(0.05, configuration.waitPollIntervalSeconds)

        let start = Date()
        let deadline = start.addingTimeInterval(clampedTimeout)
        var evaluations: [WaitEvaluation] = []
        var conditionMet = false

        while true {
            let agentsByPid = Dictionary(uniqueKeysWithValues: resolvedAgents().map { ($0.pid, $0) })
            evaluations = targetPids.map { evaluateWaitTarget(pid: $0, agent: agentsByPid[$0]) }

            if mode == "any" {
                conditionMet = evaluations.contains(where: \.isTerminal)
            } else {
                conditionMet = evaluations.allSatisfy(\.isTerminal)
            }

            if conditionMet || shouldCancel() || Date() >= deadline {
                break
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(pollInterval, remaining))
        }

        let timedOut = !conditionMet
        let elapsed = max(0, Date().timeIntervalSince(start))

        let results = evaluations.map { eval -> WaitTargetResultDTO in
            let finalReason: String
            if eval.isTerminal {
                finalReason = eval.reason
            } else {
                finalReason = timedOut ? "timeout" : "in_progress"
            }

            let lastAssistantSummary = eval.agent.flatMap { lastAssistantExcerpt(for: $0) }
            return WaitTargetResultDTO(
                pid: eval.pid,
                providerId: eval.agent?.providerId,
                state: eval.state,
                reason: finalReason,
                statusDetail: eval.statusDetail,
                isWaitingApproval: eval.isWaitingApproval,
                lastAssistantMessage: lastAssistantSummary,
                pendingApproval: eval.pendingApproval
            )
        }

        let response = WaitResponse(
            ok: true,
            mode: mode,
            timedOut: timedOut,
            elapsedSeconds: (elapsed * 100).rounded() / 100,
            results: results
        )
        return .encodable(200, "OK", response)
    }

    // MARK: - DELETE /agents/{pid}

    private func handleDeleteAgent(pid: Int32, request: LocalHookServer.ParsedHTTPRequest) -> LocalHTTPResponse {
        guard deps.structuredRegistry.isStructuredWorker(pid: pid) else {
            return .error(
                403,
                "Forbidden",
                code: "forbidden_unmanaged_pid",
                message: "Refusing to terminate PID \(pid): only AgentPet-managed workers can be stopped via the control API."
            )
        }

        if let managerPid = resolveManagerPid(from: request, bodyCallerPid: nil) {
            let session = deps.structuredRegistry.activeSessionSummaries().first(where: { $0.pid == pid })
            guard let ownerPid = session?.ownerPid else {
                return .error(
                    403,
                    "Forbidden",
                    code: "forbidden_manual_session",
                    message: "Refusing to terminate PID \(pid): manually launched sessions cannot be stopped via MCP."
                )
            }
            guard ownerPid == managerPid else {
                return .error(
                    403,
                    "Forbidden",
                    code: "forbidden_not_owner",
                    message: "Refusing to terminate PID \(pid): worker belongs to manager PID \(ownerPid), not caller manager PID \(managerPid)."
                )
            }
        }

        let force = Self.parseBoolQuery(request.queryItems["force"], defaultValue: false)
        let terminated = deps.structuredRegistry.stopSync(pid: pid, force: force)
        if terminated {
            markTerminated(pid: pid)
            deps.onAgentTerminated(pid)
        }
        deps.triggerScan()

        let response = DeleteAgentResponse(ok: true, pid: pid, terminated: terminated)
        return .encodable(200, "OK", response)
    }

    // MARK: - Internal Helpers

    private func markTerminated(pid: Int32, now: Date = Date()) {
        terminatedLock.lock()
        recentlyTerminatedPids[pid] = now
        terminatedLock.unlock()
    }

    private func clearTerminated(pid: Int32) {
        terminatedLock.lock()
        recentlyTerminatedPids.removeValue(forKey: pid)
        terminatedLock.unlock()
    }

    private func activeTerminatedPids(now: Date = Date()) -> Set<Int32> {
        terminatedLock.lock()
        defer { terminatedLock.unlock() }
        let cutoff = now.addingTimeInterval(-Self.terminatedRetentionSeconds)
        recentlyTerminatedPids = recentlyTerminatedPids.filter { $0.value >= cutoff }
        return Set(recentlyTerminatedPids.keys)
    }

    private struct WaitEvaluation {
        let pid: Int32
        let agent: AgentInstance?
        let state: String
        let reason: String
        let statusDetail: String?
        let isWaitingApproval: Bool
        let isTerminal: Bool
        let pendingApproval: ApprovalRequest?
    }

    private func evaluateWaitTarget(pid: Int32, agent: AgentInstance?) -> WaitEvaluation {
        if let structured = deps.structuredRegistry.snapshot(for: pid) {
            let syntheticAgent = agent ?? structured.toAgentInstance()
            if structured.exited {
                return WaitEvaluation(
                    pid: pid,
                    agent: syntheticAgent,
                    state: "exited",
                    reason: "exited",
                    statusDetail: structured.statusDetail,
                    isWaitingApproval: false,
                    isTerminal: true,
                    pendingApproval: nil
                )
            }
            if structured.isWaitingApproval {
                return WaitEvaluation(
                    pid: pid,
                    agent: syntheticAgent,
                    state: "waiting_approval",
                    reason: "waiting_approval",
                    statusDetail: structured.pendingApproval.map { "等待確認：\($0.title)" } ?? structured.statusDetail,
                    isWaitingApproval: true,
                    isTerminal: true,
                    pendingApproval: structured.pendingApproval
                )
            }
            if structured.state == .idle {
                return WaitEvaluation(
                    pid: pid,
                    agent: syntheticAgent,
                    state: AgentState.idle.rawValue,
                    reason: "completed",
                    statusDetail: structured.statusDetail,
                    isWaitingApproval: false,
                    isTerminal: true,
                    pendingApproval: nil
                )
            }
            return WaitEvaluation(
                pid: pid,
                agent: syntheticAgent,
                state: structured.state.rawValue,
                reason: "in_progress",
                statusDetail: structured.statusDetail,
                isWaitingApproval: false,
                isTerminal: false,
                pendingApproval: nil
            )
        }

        if agent == nil && !deps.isProcessAlive(pid) {
            return WaitEvaluation(
                pid: pid,
                agent: nil,
                state: "exited",
                reason: "exited",
                statusDetail: "進程已結束",
                isWaitingApproval: false,
                isTerminal: true,
                pendingApproval: nil
            )
        }

        let waitingApproval = ((agent?.pendingApprovalCount ?? 0) > 0)
            || (agent?.state == .waiting && Self.isApprovalStatusDetail(agent?.statusDetail ?? ""))
        if waitingApproval {
            return WaitEvaluation(
                pid: pid,
                agent: agent,
                state: "waiting_approval",
                reason: "waiting_approval",
                statusDetail: agent?.statusDetail ?? "等待使用者確認",
                isWaitingApproval: true,
                isTerminal: true,
                pendingApproval: nil
            )
        }

        if agent?.state == .idle {
            return WaitEvaluation(
                pid: pid,
                agent: agent,
                state: AgentState.idle.rawValue,
                reason: "completed",
                statusDetail: agent?.statusDetail ?? "回合完成",
                isWaitingApproval: false,
                isTerminal: true,
                pendingApproval: nil
            )
        }

        return WaitEvaluation(
            pid: pid,
            agent: agent,
            state: agent?.state.rawValue ?? "working",
            reason: "in_progress",
            statusDetail: agent?.statusDetail,
            isWaitingApproval: false,
            isTerminal: false,
            pendingApproval: nil
        )
    }

    private func resolvedAgents() -> [AgentInstance] {
        let terminatedPids = activeTerminatedPids()
        let structuredSnapshots = deps.structuredRegistry.activeSnapshots()
            .filter { !terminatedPids.contains($0.pid) }
        var list: [AgentInstance] = structuredSnapshots.map { $0.toAgentInstance() }
        var seenPids = Set(list.map(\.pid))

        for agent in deps.listMonitorAgents() where !terminatedPids.contains(agent.pid) && !seenPids.contains(agent.pid) {
            seenPids.insert(agent.pid)
            list.append(agent)
        }

        return list.sorted { $0.providerId != $1.providerId ? $0.providerId < $1.providerId : $0.pid < $1.pid }
    }

    /// Canonical status labels explicitly produced by structured hooks (never loose prose matching).
    public static let explicitApprovalStatusDetails: Set<String> = [
        "waiting_approval",
        "等待確認指令",
        "等待使用者回答"
    ]

    public static func isApprovalStatusDetail(_ detail: String, pendingApproval: ApprovalRequest? = nil) -> Bool {
        if pendingApproval != nil { return true }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return explicitApprovalStatusDetails.contains(trimmed.lowercased())
            || trimmed.hasPrefix("等待確認指令（")
    }

    private func lastAssistantExcerpt(for agent: AgentInstance, maxLength: Int = 2000) -> String? {
        if let snap = deps.structuredRegistry.snapshot(for: agent.pid) {
            let candidate = snap.messages.last(where: { $0.role == .assistant })?.text
                ?? (snap.streamingText.isEmpty ? nil : snap.streamingText)
            guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw.count <= maxLength ? raw : String(raw.prefix(maxLength)) + "…"
        }

        let history = deps.loadHistory(agent, 20)
        guard let last = history.messages.last(where: { $0.role == .assistant }) else { return nil }
        let trimmed = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxLength { return trimmed }
        return String(trimmed.prefix(maxLength)) + "…"
    }

    private func extractCallerPid(from request: LocalHookServer.ParsedHTTPRequest, bodyCallerPid: Int32?) -> Int32? {
        if let bodyCallerPid, bodyCallerPid > 1 { return bodyCallerPid }
        if let header = request.headers["x-agentpet-caller-pid"], let pid = Int32(header.trimmingCharacters(in: .whitespaces)), pid > 1 {
            return pid
        }
        return nil
    }

    /// Resolves the owning manager agent PID from an MCP subprocess `callerPid`.
    /// Walks `resolveAncestors(callerPid)` upward to find the first matching live agent,
    /// falling back to `callerPid` itself.
    public func resolveManagerPid(for callerPid: Int32) -> Int32 {
        var knownAgentPids = Set(resolvedAgents().map(\.pid))
        for session in deps.structuredRegistry.activeSessionSummaries() {
            knownAgentPids.insert(session.pid)
        }
        for ancestorPid in deps.resolveAncestors(callerPid) {
            if knownAgentPids.contains(ancestorPid) {
                return ancestorPid
            }
        }
        return callerPid
    }

    private func resolveManagerPid(from request: LocalHookServer.ParsedHTTPRequest, bodyCallerPid: Int32?) -> Int32? {
        guard let callerPid = extractCallerPid(from: request, bodyCallerPid: bodyCallerPid) else {
            return nil
        }
        return resolveManagerPid(for: callerPid)
    }

    private func parseValidPid(_ raw: String) -> Int32? {
        guard let pid = Int32(raw), pid > 1 else { return nil }
        return pid
    }

    private static func parseBoolQuery(_ value: String?, defaultValue: Bool) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return defaultValue
        }
        switch value {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return defaultValue
        }
    }

    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
