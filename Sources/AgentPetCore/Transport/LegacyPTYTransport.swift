import Foundation

/// Compatibility transport wrapping `ManagedPTYManager` behind `AgentWorkerTransport`
/// for callers or debugging flows that explicitly require an interactive PTY backend.
public final class LegacyPTYTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId: String

    private let ownerPid: Int32?
    private let requestedSessionId: String?
    private let resumeSessionId: String?

    private let lock = NSLock()
    private var _pid: Int32?
    private var _sessionId: String?
    private var _stopped = false

    private let continuation: AsyncStream<WorkerEvent>.Continuation
    public let events: AsyncStream<WorkerEvent>

    public var pid: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return _pid
    }

    public var sessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _sessionId
    }

    public init(
        providerId: String,
        ownerPid: Int32? = nil,
        sessionId: String? = nil,
        resumeSessionId: String? = nil
    ) {
        self.providerId = providerId.lowercased()
        self.ownerPid = ownerPid
        self.requestedSessionId = sessionId
        self.resumeSessionId = resumeSessionId

        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    deinit {
        continuation.finish()
    }

    public func start(cwd: String, model: String?, initialPrompt: String?) async throws {
        let req = AgentLaunchRequest(
            providerId: providerId,
            directoryPath: cwd,
            mode: .backgroundBuiltIn,
            model: model,
            ownerPid: ownerPid,
            cliSessionId: requestedSessionId,
            resumeSessionId: resumeSessionId
        )
        let result = AgentLauncher.launch(req)
        guard result.success, let launchedPid = result.launchedPid else {
            throw WorkerTransportError.protocolError(result.errorMessage ?? "內建 PTY 啟動失敗")
        }

        lock.withLock {
            _pid = launchedPid
            _sessionId = result.cliSessionId ?? result.sessionName
            _stopped = false
        }

        if let sid = result.cliSessionId ?? result.sessionName {
            continuation.yield(.sessionReady(sessionId: sid, transcriptPath: nil))
        }
        continuation.yield(.stateChanged(.idle))

        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            try await send(prompt: prompt)
        }
    }

    public func send(prompt: String) async throws {
        guard let targetPid = pid else { throw WorkerTransportError.notStarted }
        let channel = ChatDeliveryChannel.managedPTY(pid: targetPid, sessionId: "ap-pty-\(targetPid)")
        if let err = TerminalInputInjector.sendText(prompt, via: channel) {
            throw WorkerTransportError.protocolError(err)
        }
        continuation.yield(.stateChanged(.working))
    }

    public func respondApproval(requestId: String, allow: Bool) async throws {
        guard let targetPid = pid else { throw WorkerTransportError.notStarted }
        let channel = ChatDeliveryChannel.managedPTY(pid: targetPid, sessionId: "ap-pty-\(targetPid)")
        let key: QuickTerminalKey = allow ? .confirmEnter : .escape
        if let err = TerminalInputInjector.sendQuickKey(key, via: channel) {
            throw WorkerTransportError.protocolError(err)
        }
        continuation.yield(.stateChanged(allow ? .working : .idle))
    }

    public func stop(force: Bool) async throws {
        let targetPid: Int32? = lock.withLock {
            let p = _pid
            _stopped = true
            return p
        }

        if let targetPid {
            _ = ManagedPTYManager.shared.terminate(
                pid: targetPid,
                force: force,
                waitForExitTimeout: force ? 2.0 : 3.0
            )
            continuation.yield(.exited(exitCode: 0))
        }
        continuation.finish()
    }
}
