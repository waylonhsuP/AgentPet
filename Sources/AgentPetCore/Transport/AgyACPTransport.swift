import Foundation

/// Structured Agent Client Protocol (ACP) transport wrapping `agy acp` over JSON-RPC 2.0 stdio.
/// Supports `initialize` -> `session/new` / `session/load` -> `session/prompt`, real-time
/// `session/update` streaming, and native Allow/Deny responses for `session/request_permission`.
public final class AgyACPTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId = "agy"

    private struct PendingPermission: @unchecked Sendable {
        let rpcId: JSONValueBox
        let allowOptionId: String?
        let rejectOptionId: String?
        let validOptionIds: Set<String>
        let kind: ApprovalKind
        let toolKind: String?
        let toolTitle: String?
    }

    private let executableURLOverride: URL?
    private let argumentsOverride: [String]?
    private let resumeSessionId: String?
    private let client = StdioJSONRPCClient()

    private let lock = NSLock()
    private var _sessionId: String?
    private var _permissionMode: AgentPermissionMode
    private var _stopped = false
    private var pendingPermissions: [String: PendingPermission] = [:]
    private var activePromptTask: Task<Void, Never>?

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
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) {
        self.executableURLOverride = executableURL
        self.argumentsOverride = arguments
        let trimmed = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resumeSessionId = (trimmed?.isEmpty == false) ? trimmed : nil
        self._permissionMode = permissionMode

        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured

        wireClientCallbacks()
    }

    deinit {
        activePromptTask?.cancel()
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
            self.pendingPermissions.removeAll()
            self.lock.unlock()
            self.continuation.yield(.exited(exitCode: code))
            self.continuation.finish()
        }
    }

    public func start(cwd: String, model: String?, initialPrompt: String?) async throws {
        guard let execURL = executableURLOverride ?? ShellRunner.resolveExecutable(named: "agy") else {
            throw WorkerTransportError.executableNotFound("agy")
        }

        try client.start(executableURL: execURL, arguments: argumentsOverride ?? ["acp"], cwd: cwd)

        do {
            // 1. ACP initialize handshake
            _ = try await client.sendRequest(
                method: "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientInfo": [
                        "name": "AgentPet",
                        "version": "1.0.0"
                    ] as [String: Any],
                    "clientCapabilities": [String: Any]()
                ] as [String: Any],
                timeout: 20.0
            )

            // 2. Open or resume an ACP session bound to `cwd`
            let resolvedSessionId: String
            if let resumeId = resumeSessionId {
                do {
                    let loadBox = try await client.sendRequest(
                        method: "session/load",
                        params: [
                            "sessionId": resumeId,
                            "cwd": cwd,
                            "mcpServers": [Any]()
                        ] as [String: Any],
                        timeout: 20.0
                    )
                    resolvedSessionId = (loadBox.dictionary?["sessionId"] as? String) ?? resumeId
                } catch {
                    let newBox = try await client.sendRequest(
                        method: "session/new",
                        params: [
                            "cwd": cwd,
                            "mcpServers": [Any]()
                        ] as [String: Any],
                        timeout: 20.0
                    )
                    resolvedSessionId = (newBox.dictionary?["sessionId"] as? String) ?? UUID().uuidString.lowercased()
                }
            } else {
                let newBox = try await client.sendRequest(
                    method: "session/new",
                    params: [
                        "cwd": cwd,
                        "mcpServers": [Any]()
                    ] as [String: Any],
                    timeout: 20.0
                )
                guard let sid = newBox.dictionary?["sessionId"] as? String, !sid.isEmpty else {
                    throw WorkerTransportError.protocolError("ACP session/new 未回傳 sessionId")
                }
                resolvedSessionId = sid
            }

            lock.withLock {
                _sessionId = resolvedSessionId
            }

            if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                _ = try? await client.sendRequest(
                    method: "session/set_model",
                    params: ["sessionId": resolvedSessionId, "modelId": model] as [String: Any],
                    timeout: 8.0
                )
            }

            continuation.yield(.sessionReady(sessionId: resolvedSessionId, transcriptPath: nil))

            if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                try await send(prompt: prompt)
            } else {
                continuation.yield(.stateChanged(.idle))
            }
        } catch {
            await client.stop(force: true)
            throw error
        }
    }

    public func send(prompt: String) async throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let sid = sessionId else { throw WorkerTransportError.notStarted }
        guard client.isRunning else { throw WorkerTransportError.alreadyStopped }

        let priorTask: Task<Void, Never>? = lock.withLock {
            let previous = activePromptTask
            activePromptTask = nil
            return previous
        }
        if let priorTask {
            // Inform the ACP server to cancel any in-flight prompt turn before cancelling the local RPC waiter.
            try? client.sendNotification(method: "session/cancel", params: ["sessionId": sid] as [String: Any])
            priorTask.cancel()
        }

        continuation.yield(.stateChanged(.working))

        // ACP `session/prompt` stays open until the turn finishes; dispatch asynchronously so
        // `spawn_agent` / `send_to_agent` return immediately while updates stream via `session/update`.
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let resultBox = try await self.client.sendRequest(
                    method: "session/prompt",
                    params: [
                        "sessionId": sid,
                        "prompt": [
                            [
                                "type": "text",
                                "text": trimmed
                            ] as [String: Any]
                        ]
                    ] as [String: Any],
                    timeout: 0 // Turn duration is unbounded (can wait for human approval)
                )
                guard !Task.isCancelled else { return }
                let directText = (resultBox.dictionary?["result"] as? String) ?? ""
                self.continuation.yield(.turnCompleted(result: directText))
                self.continuation.yield(.stateChanged(.idle))
            } catch {
                let stopped = self.lock.withLock { self._stopped }
                if !stopped && !Task.isCancelled {
                    self.continuation.yield(.turnCompleted(result: "（ACP 錯誤：\(error.localizedDescription)）"))
                    self.continuation.yield(.stateChanged(.idle))
                }
            }
        }

        let superseded: Task<Void, Never>? = lock.withLock {
            let previous = activePromptTask
            activePromptTask = task
            return previous
        }
        superseded?.cancel()
    }

    public func respondApproval(requestId: String, allow: Bool) async throws {
        let pending: PendingPermission = try lock.withLock {
            guard let item = pendingPermissions[requestId] else {
                throw WorkerTransportError.approvalNotPending(requestId)
            }
            if allow && item.allowOptionId == nil {
                throw WorkerTransportError.protocolError("ACP 權限請求缺少可允許的選項（allow optionId）")
            }
            pendingPermissions.removeValue(forKey: requestId)
            return item
        }

        let outcome: [String: Any]
        if allow, let allowId = pending.allowOptionId {
            outcome = [
                "outcome": "selected",
                "optionId": allowId
            ] as [String: Any]
        } else if !allow, let rejectId = pending.rejectOptionId {
            outcome = [
                "outcome": "selected",
                "optionId": rejectId
            ] as [String: Any]
        } else {
            outcome = [
                "outcome": "cancelled"
            ] as [String: Any]
        }

        try client.sendResultResponse(id: pending.rpcId, result: ["outcome": outcome] as [String: Any])
        // Keep `.working` even on deny so callers wait for the in-flight `session/prompt` turn to finish.
        continuation.yield(.stateChanged(.working))
    }

    public func respondApproval(requestId: String, optionId: String) async throws {
        let trimmedOption = optionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOption.isEmpty else {
            throw WorkerTransportError.protocolError("ACP 選項 ID 不可為空")
        }

        let pending: PendingPermission = try lock.withLock {
            guard let item = pendingPermissions[requestId] else {
                throw WorkerTransportError.approvalNotPending(requestId)
            }
            if !item.validOptionIds.isEmpty && !item.validOptionIds.contains(trimmedOption) {
                throw WorkerTransportError.protocolError("無效的 ACP 選項 ID：\(trimmedOption)")
            }
            pendingPermissions.removeValue(forKey: requestId)
            return item
        }

        let outcome: [String: Any] = [
            "outcome": "selected",
            "optionId": trimmedOption
        ]
        try client.sendResultResponse(id: pending.rpcId, result: ["outcome": outcome] as [String: Any])
        continuation.yield(.stateChanged(.working))
    }

    public func setPermissionMode(_ mode: AgentPermissionMode) async throws {
        let autoApproved: [(rpcId: JSONValueBox, allowId: String)] = lock.withLock {
            _permissionMode = mode
            var matched: [(JSONValueBox, String)] = []
            var keysToRemove: [String] = []
            for (key, item) in pendingPermissions {
                guard item.kind != .choice,
                      Self.shouldAutoApprove(toolKind: item.toolKind, toolTitle: item.toolTitle, mode: mode),
                      let allowId = item.allowOptionId else { continue }
                matched.append((item.rpcId, allowId))
                keysToRemove.append(key)
            }
            for key in keysToRemove {
                pendingPermissions.removeValue(forKey: key)
            }
            return matched
        }

        for item in autoApproved {
            let outcome: [String: Any] = ["outcome": "selected", "optionId": item.allowId]
            try client.sendResultResponse(id: item.rpcId, result: ["outcome": outcome] as [String: Any])
            continuation.yield(.stateChanged(.working))
        }
    }

    public func stop(force: Bool) async throws {
        let task: Task<Void, Never>? = lock.withLock {
            _stopped = true
            let current = activePromptTask
            activePromptTask = nil
            pendingPermissions.removeAll()
            return current
        }

        task?.cancel()
        await client.stop(force: force)
        continuation.finish()
    }

    // MARK: - ACP Notification & Permission Parsing

    public static func shouldAutoApprove(toolKind: String?, toolTitle: String? = nil, mode: AgentPermissionMode) -> Bool {
        switch mode {
        case .ask, .auto:
            return false
        case .acceptEdits:
            let kindLower = (toolKind ?? "").lowercased()
            let titleLower = (toolTitle ?? "").lowercased()
            let destructiveMarkers = ["delete", "remove", "unlink", "rm "]
            if destructiveMarkers.contains(where: { kindLower.contains($0) || titleLower.contains($0) }) {
                return false
            }
            return AgentPermissionMode.isEditOnlyTool(toolTitle) || AgentPermissionMode.isEditOnlyTool(toolKind)
        case .bypassAll:
            return true
        }
    }

    private func handleNotification(method: String, params: JSONValueBox) {
        guard method == "session/update", let dict = params.dictionary else { return }
        for event in Self.parseSessionUpdate(dict) {
            continuation.yield(event)
        }
    }

    private func handleServerRequest(rpcId: JSONValueBox, method: String, params: JSONValueBox) {
        guard method == "session/request_permission", let dict = params.dictionary else {
            try? client.sendErrorResponse(id: rpcId, code: -32601, message: "Unsupported client method: \(method)")
            return
        }

        let parsed = Self.parsePermissionRequest(params: dict, fallbackRequestId: "rpc-\(rpcId.idKey)")
        let reqId = parsed.request.id
        let rawToolCall = (dict["toolCall"] as? [String: Any]) ?? [:]
        let rawTitle = (rawToolCall["title"] as? String) ?? (rawToolCall["name"] as? String)
        let rawKind = rawToolCall["kind"] as? String

        lock.lock()
        let mode = _permissionMode
        if parsed.request.kind != .choice,
           Self.shouldAutoApprove(toolKind: rawKind ?? parsed.request.toolName, toolTitle: rawTitle, mode: mode),
           let allowId = parsed.allowOptionId {
            lock.unlock()
            let outcome: [String: Any] = ["outcome": "selected", "optionId": allowId]
            try? client.sendResultResponse(id: rpcId, result: ["outcome": outcome] as [String: Any])
            continuation.yield(.toolActivity(name: parsed.request.toolName ?? "Tool", summary: "已自動同意 \(parsed.request.detail)"))
            continuation.yield(.stateChanged(.working))
            return
        }
        pendingPermissions[reqId] = PendingPermission(
            rpcId: rpcId,
            allowOptionId: parsed.allowOptionId,
            rejectOptionId: parsed.rejectOptionId,
            validOptionIds: Set(parsed.request.options.map(\.id)),
            kind: parsed.request.kind,
            toolKind: rawKind ?? parsed.request.toolName,
            toolTitle: rawTitle
        )
        lock.unlock()

        continuation.yield(.stateChanged(.waiting))
        continuation.yield(.approvalRequired(parsed.request))
    }

    /// Pure fault-tolerant parser for ACP `session/update` notification payloads.
    public static func parseSessionUpdate(_ params: [String: Any]) -> [WorkerEvent] {
        let update = (params["update"] as? [String: Any]) ?? params
        let kind = ((update["sessionUpdate"] as? String) ?? (update["type"] as? String) ?? "").lowercased()

        switch kind {
        case "agent_message_chunk":
            if let content = update["content"] as? [String: Any],
               let text = content["text"] as? String, !text.isEmpty {
                return [.assistantDelta(text)]
            }
            if let text = update["text"] as? String, !text.isEmpty {
                return [.assistantDelta(text)]
            }
            return []

        case "tool_call", "tool_call_update":
            let name = (update["title"] as? String) ?? (update["name"] as? String) ?? (update["kind"] as? String) ?? "Tool"
            let status = (update["status"] as? String) ?? ""
            let summary = status.isEmpty ? name : "\(name) (\(status))"
            return [.toolActivity(name: name, summary: summary)]

        default:
            return []
        }
    }

    /// Pure parser extracting an `ApprovalRequest` (with native `ApprovalOption`s) and Allow/Reject option IDs
    /// from ACP `session/request_permission`.
    public static func parsePermissionRequest(
        params: [String: Any],
        fallbackRequestId: String? = nil
    ) -> (request: ApprovalRequest, allowOptionId: String?, rejectOptionId: String?) {
        let toolCall = (params["toolCall"] as? [String: Any]) ?? [:]
        let rawToolId = (toolCall["toolCallId"] as? String)
            ?? (params["requestId"] as? String)
            ?? (params["request_id"] as? String)
            ?? fallbackRequestId
        let trimmedToolId = rawToolId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolId = (trimmedToolId?.isEmpty == false) ? trimmedToolId! : UUID().uuidString
        let toolTitle = (toolCall["title"] as? String) ?? (toolCall["name"] as? String) ?? "工具操作"
        let kind = toolCall["kind"] as? String

        var detail = (params["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if detail.isEmpty {
            detail = toolTitle
        }
        if let rawInput = toolCall["rawInput"] as? [String: Any] {
            if let question = rawInput["question"] as? String, !question.isEmpty {
                detail = question
            } else if let cmd = (rawInput["command"] as? String) ?? (rawInput["cmd"] as? String), !cmd.isEmpty {
                detail = "\(toolTitle): \(cmd)"
            } else if let path = (rawInput["path"] as? String) ?? (rawInput["file_path"] as? String), !path.isEmpty {
                detail = "\(toolTitle): \(path)"
            }
        }

        var allowOnce: String?
        var allowAny: String?
        var rejectOnce: String?
        var rejectAny: String?
        var mappedOptions: [ApprovalOption] = []
        var seenOptionIds = Set<String>()
        var hasPermissionKind = false

        if let options = params["options"] as? [[String: Any]] {
            for opt in options {
                guard let rawOptId = (opt["optionId"] as? String) ?? (opt["id"] as? String) else { continue }
                let optId = rawOptId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !optId.isEmpty, seenOptionIds.insert(optId).inserted else { continue }

                let optKind = ((opt["kind"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let rawLabel = (opt["name"] as? String) ?? (opt["label"] as? String) ?? (opt["title"] as? String) ?? optId
                let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                let optNameLower = label.lowercased()
                let rawDesc = (opt["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let description = (rawDesc?.isEmpty == false) ? rawDesc : nil

                let isReject = optKind == "reject_once"
                    || optKind.hasPrefix("reject")
                    || optKind.hasPrefix("deny")
                    || optKind == "cancel"
                let isAllow = optKind == "allow_once" || optKind.hasPrefix("allow")
                if isAllow || isReject {
                    hasPermissionKind = true
                }

                if optKind == "allow_once" { allowOnce = optId }
                else if isAllow || optNameLower.contains("allow") { allowAny = allowAny ?? optId }
                else if optKind == "reject_once" { rejectOnce = optId }
                else if isReject || optNameLower.contains("reject") || optNameLower.contains("deny") {
                    rejectAny = rejectAny ?? optId
                }

                let explicitDestructive = (opt["isDestructive"] as? Bool) ?? (opt["destructive"] as? Bool)
                mappedOptions.append(ApprovalOption(
                    id: optId,
                    label: label.isEmpty ? optId : label,
                    description: description,
                    isDestructive: explicitDestructive ?? isReject
                ))
            }
        }

        let approvalKind: ApprovalKind = (!mappedOptions.isEmpty && !hasPermissionKind) ? .choice : .permission
        let title = approvalKind == .choice
            ? "Antigravity 詢問：\(toolTitle)"
            : "Antigravity 請求權限：\(toolTitle)"
        let request = ApprovalRequest(
            id: toolId,
            title: title,
            toolName: kind ?? toolTitle,
            detail: detail,
            kind: approvalKind,
            options: mappedOptions
        )
        return (request, allowOnce ?? allowAny, rejectOnce ?? rejectAny)
    }
}
