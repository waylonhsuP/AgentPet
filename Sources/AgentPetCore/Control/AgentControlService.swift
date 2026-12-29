import Foundation
import Darwin

/// Manages the local bearer token file (`~/.config/agentpet/control.token`, chmod `0600`)
/// used to authenticate control-plane requests to `LocalHookServer`.
public enum ControlTokenStore {
    public static var defaultTokenPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agentpet/control.token")
            .path
    }

    /// Generates a cryptographically strong random hex token (default: 32 bytes = 64 hex chars).
    public static func generateToken(byteCount: Int = 32) -> String {
        var rng = SystemRandomNumberGenerator()
        let count = max(16, byteCount)
        var hex = String()
        hex.reserveCapacity(count * 2)
        let alphabet: [Character] = Array("0123456789abcdef")
        for _ in 0..<count {
            let byte = UInt8.random(in: 0...255, using: &rng)
            hex.append(alphabet[Int(byte >> 4)])
            hex.append(alphabet[Int(byte & 0x0F)])
        }
        return hex
    }

    /// Atomically writes `token` to `path` with strict `0600` file permissions.
    public static func writeToken(_ token: String, to path: String = defaultTokenPath) throws {
        let targetURL = URL(fileURLWithPath: path)
        let parentURL = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let tmpPath = parentURL
            .appendingPathComponent(".control.token.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)")
            .path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed to create control token file at \(tmpPath)"
            ])
        }

        var writeError: Int32 = 0
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        let bytes = Array((token + "\n").utf8)
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    writeError = err
                    break
                } else {
                    writeError = EIO
                    break
                }
            }
        }
        Darwin.close(fd)

        if writeError != 0 {
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeError), userInfo: [
                NSLocalizedDescriptionKey: "Failed to write control token file"
            ])
        }

        if Darwin.rename(tmpPath, path) != 0 {
            let err = errno
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Failed to install control token file at \(path)"
            ])
        }
        _ = Darwin.chmod(path, S_IRUSR | S_IWUSR)
    }

    /// Reads and trims the bearer token from `path`, returning `nil` if absent or empty.
    public static func readToken(from path: String = defaultTokenPath) -> String? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Removes the token file at `path`. If `expectedToken` is provided, only deletes when contents still match.
    public static func removeToken(at path: String = defaultTokenPath, matching expectedToken: String? = nil) {
        if let expectedToken {
            guard let current = readToken(from: path), current == expectedToken else { return }
        }
        _ = Darwin.unlink(path)
    }
}

/// Lightweight snapshot of a live `ManagedPTYSession` for control-plane orchestration.
public struct ManagedSessionSummary: Equatable, Sendable {
    public let pid: Int32
    public let sessionId: String
    public let providerId: String
    public let directoryPath: String
    public let ownerPid: Int32?
    public let cliSessionId: String?

    public init(
        pid: Int32,
        sessionId: String,
        providerId: String,
        directoryPath: String,
        ownerPid: Int32? = nil,
        cliSessionId: String? = nil
    ) {
        self.pid = pid
        self.sessionId = sessionId
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.ownerPid = ownerPid
        self.cliSessionId = cliSessionId
    }
}

/// Local multi-agent orchestration control plane mounted onto `LocalHookServer`.
/// Enforces per-manager worker quotas, ownership boundaries, and Human-in-the-Loop approval safety.
public final class AgentControlService: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var maxWorkersPerManager: Int
        public var spawnReadyTimeoutSeconds: TimeInterval
        public var spawnPollIntervalSeconds: TimeInterval
        public var waitPollIntervalSeconds: TimeInterval
        public var minWaitTimeoutSeconds: TimeInterval
        public var maxWaitTimeoutSeconds: TimeInterval
        public var defaultWaitTimeoutSeconds: TimeInterval
        public var allowedProviders: Set<String>
        public var workerBackend: WorkerBackendMode

        public var maxManagedSessions: Int {
            get { maxWorkersPerManager }
            set { maxWorkersPerManager = newValue }
        }

        public init(
            maxWorkersPerManager: Int = 6,
            spawnReadyTimeoutSeconds: TimeInterval = 8.0,
            spawnPollIntervalSeconds: TimeInterval = 0.2,
            waitPollIntervalSeconds: TimeInterval = 0.5,
            minWaitTimeoutSeconds: TimeInterval = 5.0,
            maxWaitTimeoutSeconds: TimeInterval = 300.0,
            defaultWaitTimeoutSeconds: TimeInterval = 120.0,
            allowedProviders: Set<String> = ["claude", "codex", "agy"],
            workerBackend: WorkerBackendMode = WorkerBackendMode.fromEnvironment()
        ) {
            self.maxWorkersPerManager = maxWorkersPerManager
            self.spawnReadyTimeoutSeconds = spawnReadyTimeoutSeconds
            self.spawnPollIntervalSeconds = spawnPollIntervalSeconds
            self.waitPollIntervalSeconds = waitPollIntervalSeconds
            self.minWaitTimeoutSeconds = minWaitTimeoutSeconds
            self.maxWaitTimeoutSeconds = maxWaitTimeoutSeconds
            self.defaultWaitTimeoutSeconds = defaultWaitTimeoutSeconds
            self.allowedProviders = allowedProviders
            self.workerBackend = workerBackend
        }
    }

    public struct Dependencies: Sendable {
        public var listMonitorAgents: @Sendable () -> [AgentInstance]
        public var triggerScan: @Sendable () -> Void
        public var onAgentTerminated: @Sendable (Int32) -> Void
        public var activeManagedSessions: @Sendable () -> [ManagedSessionSummary]
        public var isManagedPTY: @Sendable (Int32) -> Bool
        public var captureVisibleScreen: @Sendable (Int32) -> String?
        public var detectChannel: @Sendable (Int32) -> ChatDeliveryChannel
        public var sendText: @Sendable (String, ChatDeliveryChannel) -> String?
        public var launchAgent: @Sendable (AgentLaunchRequest) -> AgentLaunchResult
        public var terminateManagedPTY: @Sendable (Int32, Bool) -> Bool
        public var loadHistory: @Sendable (AgentInstance, Int) -> ChatSessionHistory
        public var isProcessAlive: @Sendable (Int32) -> Bool
        public var resolveAncestors: @Sendable (Int32) -> [Int32]
        public var currentProcessPid: @Sendable () -> Int32
        public var structuredRegistry: StructuredWorkerRegistry?

        public init(
            listMonitorAgents: @escaping @Sendable () -> [AgentInstance],
            triggerScan: @escaping @Sendable () -> Void = {},
            onAgentTerminated: @escaping @Sendable (Int32) -> Void = { _ in },
            activeManagedSessions: @escaping @Sendable () -> [ManagedSessionSummary] = { [] },
            isManagedPTY: @escaping @Sendable (Int32) -> Bool = { _ in false },
            captureVisibleScreen: @escaping @Sendable (Int32) -> String? = { _ in nil },
            detectChannel: @escaping @Sendable (Int32) -> ChatDeliveryChannel = { _ in .resumeFallback },
            sendText: @escaping @Sendable (String, ChatDeliveryChannel) -> String? = { _, _ in nil },
            launchAgent: @escaping @Sendable (AgentLaunchRequest) -> AgentLaunchResult = { _ in
                AgentLaunchResult(success: false, errorMessage: "Launcher unavailable")
            },
            terminateManagedPTY: @escaping @Sendable (Int32, Bool) -> Bool = { _, _ in false },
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
            structuredRegistry: StructuredWorkerRegistry? = nil
        ) {
            self.listMonitorAgents = listMonitorAgents
            self.triggerScan = triggerScan
            self.onAgentTerminated = onAgentTerminated
            self.activeManagedSessions = activeManagedSessions
            self.isManagedPTY = isManagedPTY
            self.captureVisibleScreen = captureVisibleScreen
            self.detectChannel = detectChannel
            self.sendText = sendText
            self.launchAgent = launchAgent
            self.terminateManagedPTY = terminateManagedPTY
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
                activeManagedSessions: {
                    ManagedPTYManager.shared.activeSessions().map {
                        ManagedSessionSummary(
                            pid: $0.pid,
                            sessionId: $0.sessionId,
                            providerId: $0.providerId,
                            directoryPath: $0.directoryPath,
                            ownerPid: $0.ownerPid,
                            cliSessionId: $0.cliSessionId
                        )
                    }
                },
                isManagedPTY: { pid in
                    ManagedPTYManager.shared.isManaged(pid: pid)
                },
                captureVisibleScreen: { pid in
                    ManagedPTYManager.shared.captureVisibleScreen(for: pid)
                },
                detectChannel: { pid in
                    TerminalInputInjector.detectChannel(for: pid)
                },
                sendText: { text, channel in
                    TerminalInputInjector.sendText(text, via: channel)
                },
                launchAgent: { request in
                    AgentLauncher.launch(request)
                },
                terminateManagedPTY: { pid, force in
                    ManagedPTYManager.shared.terminate(
                        pid: pid,
                        force: force,
                        waitForExitTimeout: force ? 2.0 : 3.0
                    )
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
            return handleSpawnAgent(request: request, shouldCancel: shouldCancel)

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
        let managedSessions = allManagedSessions()
        var ownerByPid: [Int32: Int32] = [:]
        for session in managedSessions {
            if let owner = session.ownerPid {
                ownerByPid[session.pid] = owner
            }
        }

        let agents = resolvedAgents()
        let items = agents.map { agent -> AgentDTO in
            if let structured = deps.structuredRegistry?.snapshot(for: agent.pid) {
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

            let isManaged = deps.isManagedPTY(agent.pid)
            let screen = isManaged ? deps.captureVisibleScreen(agent.pid) : nil
            let liveActivity = screen.map { TerminalInputInjector.parsePaneActivity(paneTail: $0) }
            let waitingApproval = isWaitingApproval(agent: agent, liveActivity: liveActivity)

            var effectiveState = agent.state.rawValue
            var effectiveDetail = agent.statusDetail
            if waitingApproval {
                effectiveState = "waiting_approval"
                if let d = liveActivity?.detailText, !d.isEmpty {
                    effectiveDetail = d
                }
            } else if let liveActivity {
                switch liveActivity.kind {
                case .working(let d):
                    effectiveState = AgentState.working.rawValue
                    if !d.isEmpty { effectiveDetail = d }
                case .idlePrompt:
                    effectiveState = AgentState.idle.rawValue
                case .waitingApproval(let d):
                    effectiveState = "waiting_approval"
                    if !d.isEmpty { effectiveDetail = d }
                case .unknown:
                    break
                }
            }

            return AgentDTO(
                pid: agent.pid,
                providerId: agent.providerId,
                cwd: agent.cwd,
                projectLabel: agent.projectLabel,
                state: effectiveState,
                statusDetail: effectiveDetail,
                isManagedPTY: isManaged,
                isWaitingApproval: waitingApproval,
                ownerPid: ownerByPid[agent.pid],
                lastActivity: agent.lastActivity.map(Self.formatISO8601),
                transportMode: isManaged ? "pty" : "external",
                pendingApproval: nil
            )
        }

        let payload = ListAgentsResponse(ok: true, count: items.count, agents: items)
        return .encodable(200, "OK", payload)
    }

    // MARK: - POST /agents/spawn

    private func handleSpawnAgent(
        request: LocalHookServer.ParsedHTTPRequest,
        shouldCancel: @escaping @Sendable () -> Bool
    ) -> LocalHTTPResponse {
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
            let managerWorkerCount = allManagedSessions().filter { $0.ownerPid == managerPid }.count
            guard managerWorkerCount < configuration.maxWorkersPerManager else {
                return .error(
                    429,
                    "Too Many Requests",
                    code: "too_many_sessions",
                    message: "Manager PID \(managerPid) has reached the maximum of \(configuration.maxWorkersPerManager) concurrent workers. Stop one of your workers before spawning another."
                )
            }
        }

        let effectiveBackend: WorkerBackendMode
        if let rawBackend = body.backend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = WorkerBackendMode(rawValue: rawBackend) {
            effectiveBackend = parsed
        } else {
            effectiveBackend = configuration.workerBackend
        }

        let trimmedPrompt = body.initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Structured protocol backend (default in live mode when a StructuredWorkerRegistry is attached).
        if effectiveBackend == .structured, let registry = deps.structuredRegistry {
            let spawnRes = registry.spawnSync(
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
                    interactivePrompt: nil,
                    screenExcerpt: nil,
                    transportMode: "structured",
                    pendingApproval: snapshot.pendingApproval
                )
                return .encodable(200, "OK", response)
            }
        }

        let launchRequest = AgentLaunchRequest(
            providerId: providerId,
            directoryPath: expandedDir,
            mode: .backgroundBuiltIn,
            model: body.model,
            ownerPid: managerPid,
            resumeSessionId: body.resumeSessionId
        )
        let launchResult = deps.launchAgent(launchRequest)
        guard launchResult.success, let pid = launchResult.launchedPid else {
            return .error(
                500,
                "Internal Server Error",
                code: "spawn_failed",
                message: launchResult.errorMessage ?? "Failed to launch worker agent"
            )
        }

        let sessionId = launchResult.sessionName ?? "ap-pty-\(pid)"
        let cliSessionId = launchResult.cliSessionId
        clearTerminated(pid: pid)
        deps.triggerScan()

        if trimmedPrompt.isEmpty {
            let initialScreen = deps.captureVisibleScreen(pid)
            let initialActivity = initialScreen.map { TerminalInputInjector.parsePaneActivity(paneTail: $0) }
            let initialState: String
            let needsApproval: Bool
            if let initialActivity, initialActivity.isWaitingApproval || initialActivity.needsLogin {
                initialState = "waiting_approval"
                needsApproval = true
            } else if initialActivity?.kind == .idlePrompt {
                initialState = "idle"
                needsApproval = false
            } else {
                initialState = "starting"
                needsApproval = false
            }

            let response = SpawnResponse(
                ok: true,
                pid: pid,
                sessionId: sessionId,
                cliSessionId: cliSessionId,
                ownerPid: managerPid,
                state: initialState,
                promptSent: false,
                needsHumanApproval: needsApproval ? true : nil,
                interactivePrompt: initialActivity?.interactivePrompt.map(InteractivePromptDTO.init),
                screenExcerpt: needsApproval ? (initialActivity?.rawPaneTail ?? initialScreen) : nil
            )
            return .encodable(200, "OK", response)
        }

        // Wait up to `spawnReadyTimeoutSeconds` (default 8s) for PTY to become input-ready,
        // aborting immediately if a folderTrust / permission / login screen appears (Human-in-the-Loop).
        let deadline = Date().addingTimeInterval(configuration.spawnReadyTimeoutSeconds)
        let pollInterval = max(0.05, configuration.spawnPollIntervalSeconds)
        var lastScreen = ""

        while Date() < deadline && !shouldCancel() {
            if !deps.isManagedPTY(pid) && !deps.isProcessAlive(pid) {
                let response = SpawnResponse(
                    ok: true,
                    pid: pid,
                    sessionId: sessionId,
                    cliSessionId: cliSessionId,
                    ownerPid: managerPid,
                    state: "exited",
                    promptSent: false,
                    needsHumanApproval: nil,
                    interactivePrompt: nil,
                    screenExcerpt: lastScreen.isEmpty ? nil : lastScreen
                )
                return .encodable(200, "OK", response)
            }

            if let screen = deps.captureVisibleScreen(pid) {
                lastScreen = screen
                if !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let activity = TerminalInputInjector.parsePaneActivity(paneTail: screen)
                    if activity.isWaitingApproval || activity.needsLogin {
                        let response = SpawnResponse(
                            ok: true,
                            pid: pid,
                            sessionId: sessionId,
                            cliSessionId: cliSessionId,
                            ownerPid: managerPid,
                            state: "waiting_approval",
                            promptSent: false,
                            needsHumanApproval: true,
                            interactivePrompt: activity.interactivePrompt.map(InteractivePromptDTO.init),
                            screenExcerpt: activity.rawPaneTail ?? screen
                        )
                        return .encodable(200, "OK", response)
                    }
                    if activity.kind == .idlePrompt {
                        break
                    }
                }
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(pollInterval, remaining))
        }

        // Final safety check before sending `initialPrompt`.
        if !deps.isManagedPTY(pid) && !deps.isProcessAlive(pid) {
            let response = SpawnResponse(
                ok: true,
                pid: pid,
                sessionId: sessionId,
                cliSessionId: cliSessionId,
                ownerPid: managerPid,
                state: "exited",
                promptSent: false,
                needsHumanApproval: nil,
                interactivePrompt: nil,
                screenExcerpt: lastScreen.isEmpty ? nil : lastScreen
            )
            return .encodable(200, "OK", response)
        }

        if let finalScreen = deps.captureVisibleScreen(pid),
           !finalScreen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let activity = TerminalInputInjector.parsePaneActivity(paneTail: finalScreen)
            if activity.isWaitingApproval || activity.needsLogin {
                let response = SpawnResponse(
                    ok: true,
                    pid: pid,
                    sessionId: sessionId,
                    cliSessionId: cliSessionId,
                    ownerPid: managerPid,
                    state: "waiting_approval",
                    promptSent: false,
                    needsHumanApproval: true,
                    interactivePrompt: activity.interactivePrompt.map(InteractivePromptDTO.init),
                    screenExcerpt: activity.rawPaneTail ?? finalScreen
                )
                return .encodable(200, "OK", response)
            }
        }

        let channel = ChatDeliveryChannel.managedPTY(pid: pid, sessionId: sessionId)
        if let sendError = deps.sendText(trimmedPrompt, channel) {
            return .error(
                500,
                "Internal Server Error",
                code: "initial_prompt_send_failed",
                message: sendError
            )
        }

        deps.triggerScan()
        let response = SpawnResponse(
            ok: true,
            pid: pid,
            sessionId: sessionId,
            cliSessionId: cliSessionId,
            ownerPid: managerPid,
            state: "working",
            promptSent: true,
            needsHumanApproval: nil,
            interactivePrompt: nil,
            screenExcerpt: nil
        )
        return .encodable(200, "OK", response)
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
                message: "Command '/resume' cannot be injected directly into a running worker PTY; use the AgentPet UI session picker or spawn a dedicated session instead."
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

        // Structured worker fast-path (in-memory transport, zero PTY scraping).
        if let registry = deps.structuredRegistry, let snap = registry.snapshot(for: pid), !snap.exited {
            if snap.isWaitingApproval {
                return .error(
                    409,
                    "Conflict",
                    code: "waiting_approval",
                    message: "Target agent \(pid) is waiting for human approval. Please ask the user to confirm Allow/Deny in AgentPet's desktop UI."
                )
            }
            if let sendError = registry.sendSync(pid: pid, prompt: trimmed) {
                return .error(500, "Internal Server Error", code: "send_failed", message: sendError)
            }
            deps.triggerScan()
            let payload = SendResponse(ok: true, pid: pid, channel: "structured-\(snap.providerId)")
            return .encodable(200, "OK", payload)
        }

        let channel: ChatDeliveryChannel
        if let managed = deps.activeManagedSessions().first(where: { $0.pid == pid }) {
            channel = .managedPTY(pid: managed.pid, sessionId: managed.sessionId)
        } else if deps.isManagedPTY(pid) {
            channel = .managedPTY(pid: pid, sessionId: "ap-pty-\(pid)")
        } else if resolvedAgents().contains(where: { $0.pid == pid }) {
            let detected = deps.detectChannel(pid)
            guard detected.isLiveOriginalProcess else {
                return .error(
                    409,
                    "Conflict",
                    code: "no_live_channel",
                    message: "Target agent \(pid) does not have a live terminal channel (managedPTY / tmux / iTerm2 / Terminal)."
                )
            }
            channel = detected
        } else {
            return .error(404, "Not Found", code: "agent_not_found", message: "No active agent found with PID \(pid)")
        }

        // Enforce Human-in-the-Loop: refuse to send input while target is showing an approval/question prompt.
        if let screen = deps.captureVisibleScreen(pid) {
            let activity = TerminalInputInjector.parsePaneActivity(paneTail: screen)
            if activity.isWaitingApproval || activity.needsLogin {
                return .error(
                    409,
                    "Conflict",
                    code: "waiting_approval",
                    message: "Target agent \(pid) is waiting for human approval or login confirmation. Please ask the user to confirm in AgentPet's desktop UI."
                )
            }
        }

        if let sendError = deps.sendText(trimmed, channel) {
            return .error(500, "Internal Server Error", code: "send_failed", message: sendError)
        }

        deps.triggerScan()
        let payload = SendResponse(ok: true, pid: pid, channel: Self.channelName(channel))
        return .encodable(200, "OK", payload)
    }

    // MARK: - GET /agents/{pid}/output

    private func handleReadOutput(pid: Int32, request: LocalHookServer.ParsedHTTPRequest) -> LocalHTTPResponse {
        let rawLimit = request.queryItems["limit"].flatMap(Int.init) ?? 15
        let limit = min(max(rawLimit, 1), 200)

        // Structured worker fast-path: serve directly from the worker's in-memory message cache
        // (zero `.jsonl` guessing and zero cross-session bleed).
        if let snap = deps.structuredRegistry?.snapshot(for: pid), !snap.exited {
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
                screen: nil,
                interactivePrompt: nil,
                liveActivity: nil,
                transportMode: "structured",
                pendingApproval: snap.pendingApproval
            )
            return .encodable(200, "OK", response)
        }

        guard let agent = resolvedAgents().first(where: { $0.pid == pid }) else {
            return .error(404, "Not Found", code: "agent_not_found", message: "No active agent found with PID \(pid)")
        }

        let includeScreen = Self.parseBoolQuery(request.queryItems["includeScreen"], defaultValue: true)

        let history = deps.loadHistory(agent, limit)
        let messages = history.messages.suffix(limit).map { msg in
            TranscriptMessageDTO(
                role: msg.role.rawValue,
                text: msg.text,
                toolName: msg.toolName,
                timestamp: msg.timestamp.map(Self.formatISO8601)
            )
        }

        let isManaged = deps.isManagedPTY(pid)
        let liveScreen: String? = isManaged ? deps.captureVisibleScreen(pid) : nil
        let liveActivity = liveScreen.map { TerminalInputInjector.parsePaneActivity(paneTail: $0) }
        let waitingApproval = isWaitingApproval(agent: agent, liveActivity: liveActivity)

        var effectiveState = agent.state.rawValue
        if waitingApproval {
            effectiveState = "waiting_approval"
        } else if let liveActivity {
            switch liveActivity.kind {
            case .working:
                effectiveState = AgentState.working.rawValue
            case .idlePrompt:
                effectiveState = AgentState.idle.rawValue
            case .waitingApproval:
                effectiveState = "waiting_approval"
            case .unknown:
                break
            }
        }

        let returnedScreen: String? = includeScreen ? liveScreen : nil
        let promptDTO: InteractivePromptDTO?
        let liveActivityDTO: LiveActivityDTO?
        if let returnedScreen, let activity = liveActivity {
            promptDTO = (activity.interactivePrompt ?? TerminalInputInjector.parseInteractivePrompt(paneTail: returnedScreen))
                .map(InteractivePromptDTO.init)
            liveActivityDTO = LiveActivityDTO(
                kind: Self.activityKindLabel(activity.kind),
                detail: activity.detailText,
                isBusy: activity.isBusy,
                isWaitingApproval: activity.isWaitingApproval,
                needsLogin: activity.needsLogin
            )
        } else {
            promptDTO = nil
            liveActivityDTO = nil
        }

        let managedSession = deps.activeManagedSessions().first(where: { $0.pid == pid })
        let response = AgentOutputResponse(
            ok: true,
            pid: agent.pid,
            providerId: agent.providerId,
            state: effectiveState,
            sessionId: history.sessionId ?? managedSession?.cliSessionId,
            currentModel: history.currentModel,
            messages: messages,
            screen: returnedScreen,
            interactivePrompt: promptDTO,
            liveActivity: liveActivityDTO,
            transportMode: isManaged ? "pty" : "external",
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
                interactivePrompt: eval.interactivePrompt.map(InteractivePromptDTO.init),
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
        let isStructured = deps.structuredRegistry?.isStructuredWorker(pid: pid) == true
        let isPTY = deps.isManagedPTY(pid)

        guard isStructured || isPTY else {
            return .error(
                403,
                "Forbidden",
                code: "forbidden_unmanaged_pid",
                message: "Refusing to terminate PID \(pid): only AgentPet-managed workers can be stopped via the control API."
            )
        }

        if let managerPid = resolveManagerPid(from: request, bodyCallerPid: nil) {
            let session = allManagedSessions().first(where: { $0.pid == pid })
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
        let terminated: Bool
        if isStructured, let registry = deps.structuredRegistry {
            terminated = registry.stopSync(pid: pid, force: force)
        } else {
            terminated = deps.terminateManagedPTY(pid, force)
        }
        if terminated {
            markTerminated(pid: pid)
            deps.onAgentTerminated(pid)
        }
        deps.triggerScan()

        let response = DeleteAgentResponse(ok: true, pid: pid, terminated: terminated)
        return .encodable(200, "OK", response)
    }

    // MARK: - Internal Helpers

    private func allManagedSessions() -> [ManagedSessionSummary] {
        var combined: [ManagedSessionSummary] = deps.structuredRegistry?.activeSessionSummaries() ?? []
        var seen = Set(combined.map(\.pid))
        for session in deps.activeManagedSessions() where seen.insert(session.pid).inserted {
            combined.append(session)
        }
        return combined
    }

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
        let interactivePrompt: InteractivePromptSnapshot?
        let pendingApproval: ApprovalRequest?
    }

    private func evaluateWaitTarget(pid: Int32, agent: AgentInstance?) -> WaitEvaluation {
        if let structured = deps.structuredRegistry?.snapshot(for: pid) {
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
                    interactivePrompt: nil,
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
                    interactivePrompt: nil,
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
                    interactivePrompt: nil,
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
                interactivePrompt: nil,
                pendingApproval: nil
            )
        }

        let isManaged = deps.isManagedPTY(pid)
        if agent == nil && !isManaged && !deps.isProcessAlive(pid) {
            return WaitEvaluation(
                pid: pid,
                agent: nil,
                state: "exited",
                reason: "exited",
                statusDetail: "進程已結束",
                isWaitingApproval: false,
                isTerminal: true,
                interactivePrompt: nil,
                pendingApproval: nil
            )
        }

        let screen = isManaged ? deps.captureVisibleScreen(pid) : nil
        let liveActivity = screen.map { TerminalInputInjector.parsePaneActivity(paneTail: $0) }
        let waitingApproval = isWaitingApproval(agent: agent, liveActivity: liveActivity)

        if waitingApproval {
            let detail = liveActivity?.detailText ?? agent?.statusDetail ?? "等待使用者確認"
            return WaitEvaluation(
                pid: pid,
                agent: agent,
                state: "waiting_approval",
                reason: "waiting_approval",
                statusDetail: detail,
                isWaitingApproval: true,
                isTerminal: true,
                interactivePrompt: liveActivity?.interactivePrompt,
                pendingApproval: nil
            )
        }

        if agent?.state == .idle || (liveActivity?.kind == .idlePrompt && agent?.state != .working) {
            return WaitEvaluation(
                pid: pid,
                agent: agent,
                state: AgentState.idle.rawValue,
                reason: "completed",
                statusDetail: agent?.statusDetail ?? "回合完成",
                isWaitingApproval: false,
                isTerminal: true,
                interactivePrompt: nil,
                pendingApproval: nil
            )
        }

        let stateStr = agent?.state.rawValue ?? (liveActivity?.isBusy == true ? AgentState.working.rawValue : "working")
        let detail = liveActivity?.detailText ?? agent?.statusDetail
        return WaitEvaluation(
            pid: pid,
            agent: agent,
            state: stateStr,
            reason: "in_progress",
            statusDetail: detail,
            isWaitingApproval: false,
            isTerminal: false,
            interactivePrompt: nil,
            pendingApproval: nil
        )
    }

    private func resolvedAgents() -> [AgentInstance] {
        let terminatedPids = activeTerminatedPids()
        let structuredSnapshots = (deps.structuredRegistry?.activeSnapshots() ?? [])
            .filter { !terminatedPids.contains($0.pid) }
        var list: [AgentInstance] = structuredSnapshots.map { $0.toAgentInstance() }
        var seenPids = Set(list.map(\.pid))

        let managedSessions = deps.activeManagedSessions().filter { !terminatedPids.contains($0.pid) }
        let managedByPid = Dictionary(uniqueKeysWithValues: managedSessions.map { ($0.pid, $0) })

        for agent in deps.listMonitorAgents() where !terminatedPids.contains(agent.pid) && !seenPids.contains(agent.pid) {
            seenPids.insert(agent.pid)
            if let session = managedByPid[agent.pid],
               let cliSid = session.cliSessionId,
               !cliSid.isEmpty,
               agent.providerId.lowercased() == "claude",
               ClaudeAgentProvider.explicitSessionId(args: agent.launchArgs) == nil {
                let enrichedArgs = agent.launchArgs.isEmpty
                    ? "--session-id \(cliSid)"
                    : "\(agent.launchArgs) --session-id \(cliSid)"
                list.append(AgentInstance(
                    pid: agent.pid,
                    providerId: agent.providerId,
                    cliDisplayName: agent.cliDisplayName,
                    theme: agent.theme,
                    avatar: agent.avatar,
                    cwd: agent.cwd,
                    projectLabel: agent.projectLabel,
                    state: agent.state,
                    statusDetail: agent.statusDetail,
                    statusSource: agent.statusSource,
                    lastActivity: agent.lastActivity,
                    startedAt: agent.startedAt,
                    launchArgs: enrichedArgs,
                    hasUnread: agent.hasUnread,
                    isDemo: agent.isDemo
                ))
            } else {
                list.append(agent)
            }
        }

        for session in managedSessions where !seenPids.contains(session.pid) {
            seenPids.insert(session.pid)
            let screen = deps.captureVisibleScreen(session.pid)
            let activity = screen.map { TerminalInputInjector.parsePaneActivity(paneTail: $0) }
            let state: AgentState
            let detail: String
            if let activity {
                if activity.isWaitingApproval || activity.needsLogin {
                    state = .waiting
                    detail = activity.detailText ?? "等待使用者確認"
                } else if activity.isBusy {
                    state = .working
                    detail = activity.detailText ?? "運作中"
                } else if activity.kind == .idlePrompt {
                    state = .idle
                    detail = "待命，可接收指令"
                } else {
                    state = .working
                    detail = "啟動中"
                }
            } else {
                state = .working
                detail = "啟動中"
            }

            let syntheticArgs: String
            if session.providerId.lowercased() == "claude", let cliSid = session.cliSessionId, !cliSid.isEmpty {
                syntheticArgs = "claude --session-id \(cliSid)"
            } else {
                syntheticArgs = ""
            }

            list.append(
                AgentInstance(
                    pid: session.pid,
                    providerId: session.providerId,
                    cliDisplayName: Self.displayName(for: session.providerId),
                    theme: Self.theme(for: session.providerId),
                    cwd: session.directoryPath,
                    projectLabel: CwdResolver.projectLabel(for: session.directoryPath, fallbackPid: session.pid),
                    state: state,
                    statusDetail: detail,
                    statusSource: "managed-pty",
                    lastActivity: Date(),
                    launchArgs: syntheticArgs
                )
            )
        }

        return list.sorted { $0.providerId != $1.providerId ? $0.providerId < $1.providerId : $0.pid < $1.pid }
    }

    private func isWaitingApproval(agent: AgentInstance?, liveActivity: LivePaneActivity?) -> Bool {
        if let liveActivity {
            if liveActivity.isWaitingApproval || liveActivity.needsLogin {
                return true
            }
            if liveActivity.kind == .idlePrompt || liveActivity.isBusy {
                return false
            }
        }
        guard let agent, agent.state == .waiting else { return false }
        return Self.isApprovalStatusDetail(agent.statusDetail)
    }

    public static func isApprovalStatusDetail(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        let cues = [
            "等待確認", "等待權限", "等待信任", "等待使用者回答", "提問",
            "waiting_approval", "approval", "permission", "confirm", "folder trust", "login"
        ]
        return cues.contains { lower.contains($0) }
    }

    private func lastAssistantExcerpt(for agent: AgentInstance, maxLength: Int = 2000) -> String? {
        if let snap = deps.structuredRegistry?.snapshot(for: agent.pid) {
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
    /// Walks `resolveAncestors(callerPid)` upward to find the first matching live agent in
    /// `resolvedAgents()` or `allManagedSessions()`, falling back to `callerPid` itself.
    public func resolveManagerPid(for callerPid: Int32) -> Int32 {
        var knownAgentPids = Set(resolvedAgents().map(\.pid))
        for session in allManagedSessions() {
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

    private static func displayName(for providerId: String) -> String {
        switch providerId.lowercased() {
        case "claude": return "Claude Code"
        case "codex": return "Codex CLI"
        case "agy": return "Antigravity (agy)"
        default: return providerId
        }
    }

    private static func theme(for providerId: String) -> AgentTheme {
        switch providerId.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "agy": return .agy
        default: return .generic
        }
    }

    private static func channelName(_ channel: ChatDeliveryChannel) -> String {
        switch channel {
        case .managedPTY: return "managedPTY"
        case .tmux: return "tmux"
        case .iTerm2: return "iTerm2"
        case .appleTerminal: return "appleTerminal"
        case .resumeFallback: return "resumeFallback"
        }
    }

    private static func activityKindLabel(_ kind: LivePaneActivity.Kind) -> String {
        switch kind {
        case .unknown: return "unknown"
        case .working: return "working"
        case .waitingApproval: return "waiting_approval"
        case .idlePrompt: return "idle_prompt"
        }
    }

    // MARK: - Wire DTOs

    private struct SpawnRequest: Decodable {
        let providerId: String
        let directoryPath: String
        let model: String?
        let initialPrompt: String?
        let callerPid: Int32?
        let backend: String?
        let resumeSessionId: String?
    }

    private struct SendRequest: Decodable {
        let text: String
        let callerPid: Int32?
    }

    private struct WaitRequest: Decodable {
        let pids: [Int32]?
        let timeoutSeconds: Double?
        let mode: String?
    }

    private struct ListAgentsResponse: Encodable {
        let ok: Bool
        let count: Int
        let agents: [AgentDTO]
    }

    private struct AgentDTO: Encodable {
        let pid: Int32
        let providerId: String
        let cwd: String?
        let projectLabel: String
        let state: String
        let statusDetail: String
        let isManagedPTY: Bool
        let isWaitingApproval: Bool
        let ownerPid: Int32?
        let lastActivity: String?
        let transportMode: String?
        let pendingApproval: ApprovalRequest?
    }

    private struct SpawnResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let sessionId: String
        let cliSessionId: String?
        let ownerPid: Int32?
        let state: String
        let promptSent: Bool
        let needsHumanApproval: Bool?
        let interactivePrompt: InteractivePromptDTO?
        let screenExcerpt: String?
        let transportMode: String?
        let pendingApproval: ApprovalRequest?

        init(
            ok: Bool,
            pid: Int32,
            sessionId: String,
            cliSessionId: String?,
            ownerPid: Int32?,
            state: String,
            promptSent: Bool,
            needsHumanApproval: Bool?,
            interactivePrompt: InteractivePromptDTO?,
            screenExcerpt: String?,
            transportMode: String? = "pty",
            pendingApproval: ApprovalRequest? = nil
        ) {
            self.ok = ok
            self.pid = pid
            self.sessionId = sessionId
            self.cliSessionId = cliSessionId
            self.ownerPid = ownerPid
            self.state = state
            self.promptSent = promptSent
            self.needsHumanApproval = needsHumanApproval
            self.interactivePrompt = interactivePrompt
            self.screenExcerpt = screenExcerpt
            self.transportMode = transportMode
            self.pendingApproval = pendingApproval
        }
    }

    private struct SendResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let channel: String
    }

    private struct TranscriptMessageDTO: Encodable {
        let role: String
        let text: String
        let toolName: String?
        let timestamp: String?
    }

    private struct InteractivePromptOptionDTO: Encodable {
        let id: Int
        let number: Int?
        let label: String
        let description: String?
        let isSelected: Bool
        let isChecked: Bool?
        let isFreeText: Bool

        init(_ option: InteractivePromptOption) {
            self.id = option.id
            self.number = option.number
            self.label = option.label
            self.description = option.description
            self.isSelected = option.isSelected
            self.isChecked = option.isChecked
            self.isFreeText = option.isFreeText
        }
    }

    private struct InteractivePromptDTO: Encodable {
        let kind: String
        let header: String?
        let question: String
        let options: [InteractivePromptOptionDTO]
        let isMultiSelect: Bool
        let footerHint: String?
        let summaryDetail: String
        let rawExcerpt: String

        init(_ snapshot: InteractivePromptSnapshot) {
            self.kind = snapshot.kind.rawValue
            self.header = snapshot.header
            self.question = snapshot.question
            self.options = snapshot.options.map(InteractivePromptOptionDTO.init)
            self.isMultiSelect = snapshot.isMultiSelect
            self.footerHint = snapshot.footerHint
            self.summaryDetail = snapshot.summaryDetail
            self.rawExcerpt = snapshot.rawExcerpt
        }
    }

    private struct LiveActivityDTO: Encodable {
        let kind: String
        let detail: String?
        let isBusy: Bool
        let isWaitingApproval: Bool
        let needsLogin: Bool
    }

    private struct AgentOutputResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let providerId: String
        let state: String
        let sessionId: String?
        let currentModel: String?
        let messages: [TranscriptMessageDTO]
        let screen: String?
        let interactivePrompt: InteractivePromptDTO?
        let liveActivity: LiveActivityDTO?
        let transportMode: String?
        let pendingApproval: ApprovalRequest?
    }

    private struct WaitTargetResultDTO: Encodable {
        let pid: Int32
        let providerId: String?
        let state: String
        let reason: String
        let statusDetail: String?
        let isWaitingApproval: Bool
        let lastAssistantMessage: String?
        let interactivePrompt: InteractivePromptDTO?
        let pendingApproval: ApprovalRequest?
    }

    private struct WaitResponse: Encodable {
        let ok: Bool
        let mode: String
        let timedOut: Bool
        let elapsedSeconds: Double
        let results: [WaitTargetResultDTO]
    }

    private struct DeleteAgentResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let terminated: Bool
    }
}
