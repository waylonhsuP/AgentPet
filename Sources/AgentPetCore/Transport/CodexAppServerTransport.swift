import Foundation

/// Structured Codex App Server transport wrapping `codex app-server` V2 JSON-RPC 2.0 protocol over stdio.
/// Implements `initialize` -> `initialized` -> `thread/start` (or `thread/resume`) -> `turn/start`,
/// streaming item/turn notifications and Human-in-the-Loop approval responses.
public final class CodexAppServerTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId = "codex"

    private let executableURLOverride: URL?
    private let argumentsOverride: [String]?
    private let resumeSessionId: String?
    private let client = StdioJSONRPCClient()

    private let lock = NSLock()
    private var _sessionId: String?
    private var _stopped = false
    private var pendingApprovals: [String: JSONValueBox] = [:]

    private let continuation: AsyncStream<WorkerEvent>.Continuation
    public let events: AsyncStream<WorkerEvent>

    public var pid: Int32? { client.pid }

    public var sessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _sessionId
    }

    public init(
        executableURL: URL? = nil,
        arguments: [String]? = nil,
        resumeSessionId: String? = nil
    ) {
        self.executableURLOverride = executableURL
        self.argumentsOverride = arguments
        let trimmed = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resumeSessionId = (trimmed?.isEmpty == false) ? trimmed : nil

        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured

        wireClientCallbacks()
    }

    deinit {
        continuation.finish()
    }

    private func wireClientCallbacks() {
        client.onNotification = { [weak self] method, params in
            self?.handleNotification(method: method, params: params)
        }
        client.onServerRequest = { [weak self] rpcId, method, params in
            self?.handleServerRequest(rpcId: rpcId, method: method, params: params)
        }
        client.onExit = { [weak self] code in
            guard let self else { return }
            self.lock.lock()
            self._stopped = true
            self.pendingApprovals.removeAll()
            self.lock.unlock()
            self.continuation.yield(.exited(exitCode: code))
            self.continuation.finish()
        }
    }

    public func start(cwd: String, model: String?, initialPrompt: String?) async throws {
        guard let execURL = executableURLOverride ?? ShellRunner.resolveExecutable(named: "codex") else {
            throw WorkerTransportError.executableNotFound("codex")
        }

        try client.start(executableURL: execURL, arguments: argumentsOverride ?? ["app-server"], cwd: cwd)

        // 1. Codex App Server initialize handshake
        _ = try await client.sendRequest(
            method: "initialize",
            params: [
                "clientInfo": [
                    "name": "AgentPet",
                    "title": "AgentPet",
                    "version": "1.0.0"
                ] as [String: Any]
            ] as [String: Any],
            timeout: 20.0
        )
        try client.sendNotification(method: "initialized", params: [:])

        // 2. Start or resume thread bound to `cwd`
        var threadParams: [String: Any] = ["cwd": cwd]
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            threadParams["model"] = model
        }

        let threadId: String
        if let resumeId = resumeSessionId {
            var resumeParams = threadParams
            resumeParams["threadId"] = resumeId
            do {
                let res = try await client.sendRequest(method: "thread/resume", params: resumeParams, timeout: 20.0)
                threadId = Self.extractThreadId(from: res.dictionary) ?? resumeId
            } catch {
                let res = try await client.sendRequest(method: "thread/start", params: threadParams, timeout: 20.0)
                guard let id = Self.extractThreadId(from: res.dictionary) else {
                    throw WorkerTransportError.protocolError("codex thread/start 未回傳 thread.id")
                }
                threadId = id
            }
        } else {
            let res = try await client.sendRequest(method: "thread/start", params: threadParams, timeout: 20.0)
            guard let id = Self.extractThreadId(from: res.dictionary) else {
                throw WorkerTransportError.protocolError("codex thread/start 未回傳 thread.id")
            }
            threadId = id
        }

        lock.withLock {
            _sessionId = threadId
        }

        continuation.yield(.sessionReady(sessionId: threadId, transcriptPath: nil))

        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            try await send(prompt: prompt)
        } else {
            continuation.yield(.stateChanged(.idle))
        }
    }

    public func send(prompt: String) async throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let sid = sessionId else { throw WorkerTransportError.notStarted }
        guard client.isRunning else { throw WorkerTransportError.alreadyStopped }

        continuation.yield(.stateChanged(.working))
        _ = try await client.sendRequest(
            method: "turn/start",
            params: [
                "threadId": sid,
                "input": [
                    [
                        "type": "text",
                        "text": trimmed
                    ] as [String: Any]
                ]
            ] as [String: Any],
            timeout: 30.0
        )
    }

    public func respondApproval(requestId: String, allow: Bool) async throws {
        let rpcId: JSONValueBox = try lock.withLock {
            guard let id = pendingApprovals.removeValue(forKey: requestId) else {
                throw WorkerTransportError.approvalNotPending(requestId)
            }
            return id
        }

        try client.sendResultResponse(
            id: rpcId,
            result: ["decision": allow ? "accept" : "decline"] as [String: Any]
        )
        continuation.yield(.stateChanged(allow ? .working : .idle))
    }

    public func stop(force: Bool) async throws {
        lock.withLock {
            _stopped = true
            pendingApprovals.removeAll()
        }

        await client.stop(force: force)
        continuation.finish()
    }

    // MARK: - Codex App Server Notification & Approval Parsing

    private func handleNotification(method: String, params: JSONValueBox) {
        let dict = params.dictionary ?? [:]
        for event in Self.parseNotification(method: method, params: dict) {
            continuation.yield(event)
        }
    }

    private func handleServerRequest(rpcId: JSONValueBox, method: String, params: JSONValueBox) {
        let lower = method.lowercased()
        guard lower.contains("approval") else {
            try? client.sendErrorResponse(id: rpcId, code: -32601, message: "Unsupported client request: \(method)")
            return
        }

        let dict = params.dictionary ?? [:]
        let request = Self.parseApprovalRequest(rpcId: rpcId, method: method, params: dict)

        lock.lock()
        pendingApprovals[request.id] = rpcId
        lock.unlock()

        continuation.yield(.stateChanged(.waiting))
        continuation.yield(.approvalRequired(request))
    }

    private static func extractThreadId(from dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        if let thread = dict["thread"] as? [String: Any], let id = thread["id"] as? String, !id.isEmpty {
            return id
        }
        if let id = (dict["threadId"] as? String) ?? (dict["id"] as? String), !id.isEmpty {
            return id
        }
        return nil
    }

    /// Pure fault-tolerant parser for Codex App Server V2 notifications.
    public static func parseNotification(method: String, params: [String: Any]) -> [WorkerEvent] {
        let lower = method.lowercased()

        if lower == "item/agentmessage/delta" || lower == "agentmessage/delta" || lower == "codex/event/agent_message_delta" {
            if let delta = (params["delta"] as? String) ?? (params["text"] as? String), !delta.isEmpty {
                return [.assistantDelta(delta)]
            }
            return []
        }

        if lower == "item/started" || lower == "item/completed" {
            guard let item = params["item"] as? [String: Any] else { return [] }
            let itemType = ((item["type"] as? String) ?? "").lowercased()
            if itemType == "agentmessage" || itemType == "agent_message" {
                let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if lower == "item/completed", !text.isEmpty {
                    return [.assistantMessage(text)]
                }
                return []
            }
            if itemType == "commandexecution" || itemType == "command_execution" {
                let cmd = (item["command"] as? String)
                    ?? ((item["command"] as? [String])?.joined(separator: " "))
                    ?? "shell"
                return [.toolActivity(name: "Bash", summary: "Bash: \(cmd)")]
            }
            if itemType == "filechange" || itemType == "file_change" {
                let path = (item["path"] as? String) ?? "檔案變更"
                return [.toolActivity(name: "FileChange", summary: "FileChange: \(path)")]
            }
            if itemType == "mcptoolcall" || itemType == "mcp_tool_call" {
                let tool = (item["tool"] as? String) ?? (item["name"] as? String) ?? "MCP"
                return [.toolActivity(name: tool, summary: tool)]
            }
            return []
        }

        if lower == "turn/started" {
            return [.stateChanged(.working)]
        }

        if lower == "turn/completed" || lower == "turn/failed" || lower == "codex/event/task_complete" {
            let turn = params["turn"] as? [String: Any]
            let errorMsg = (turn?["error"] as? [String: Any])?["message"] as? String
            let directText = (params["result"] as? String) ?? (params["message"] as? String) ?? errorMsg ?? ""
            return [.turnCompleted(result: directText), .stateChanged(.idle)]
        }

        return []
    }

    /// Pure parser building an `ApprovalRequest` from a Codex App Server approval RPC.
    public static func parseApprovalRequest(
        rpcId: JSONValueBox,
        method: String,
        params: [String: Any]
    ) -> ApprovalRequest {
        let reqId = (params["itemId"] as? String)
            ?? (params["callId"] as? String)
            ?? (params["requestId"] as? String)
            ?? "codex-approval-\(rpcId.idKey)"

        let lower = method.lowercased()
        let isFile = lower.contains("file") || lower.contains("patch")
        let toolName = isFile ? "FileChange" : "Command"
        let title = isFile ? "Codex 請求修改檔案" : "Codex 請求執行指令"

        let detail: String
        if let cmd = params["command"] as? String, !cmd.isEmpty {
            detail = cmd
        } else if let cmds = params["command"] as? [String], !cmds.isEmpty {
            detail = cmds.joined(separator: " ")
        } else if let reason = (params["reason"] as? String) ?? (params["message"] as? String), !reason.isEmpty {
            detail = reason
        } else {
            detail = method
        }

        return ApprovalRequest(id: reqId, title: title, toolName: toolName, detail: detail)
    }
}
