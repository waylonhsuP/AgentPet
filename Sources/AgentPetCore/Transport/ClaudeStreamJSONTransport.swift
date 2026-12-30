import Foundation

/// Structured NDJSON transport wrapping `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages`.
/// Composed on top of `NDJSONSubprocess` for safe pipe I/O, tail draining, and process-tree teardown.
public final class ClaudeStreamJSONTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId = "claude"

    private struct PendingControlRequest: @unchecked Sendable {
        let input: [String: Any]
        let toolName: String?
    }

    private let executableURLOverride: URL?
    private let extraArguments: [String]
    private let resumeSessionId: String?
    private let requestedSessionId: String?

    private let lock = NSLock()
    private let subprocess = NDJSONSubprocess()
    private var _sessionId: String?
    private var _permissionMode: AgentPermissionMode
    private var _started = false
    private var _stopped = false
    private var pendingControlRequests: [String: PendingControlRequest] = [:]
    private var pendingResultDenials: [String: String] = [:]

    private let continuation: AsyncStream<WorkerEvent>.Continuation
    public let events: AsyncStream<WorkerEvent>

    public var pid: Int32? { subprocess.pid }

    public var sessionId: String? {
        lock.withLock { _sessionId }
    }

    public init(
        executableURL: URL? = nil,
        extraArguments: [String] = [],
        sessionId: String? = nil,
        resumeSessionId: String? = nil,
        permissionMode: AgentPermissionMode = .ask
    ) {
        self.executableURLOverride = executableURL
        self.extraArguments = extraArguments
        let trimmedSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requestedSessionId = (trimmedSid?.isEmpty == false) ? trimmedSid : nil
        let trimmedResume = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resumeSessionId = (trimmedResume?.isEmpty == false) ? trimmedResume : nil
        self._sessionId = self.resumeSessionId ?? self.requestedSessionId
        self._permissionMode = permissionMode

        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    deinit {
        continuation.finish()
    }

    /// Builds the CLI argument vector for `claude -p stream-json` mode.
    public static func buildArguments(
        model: String?,
        sessionId: String?,
        resumeSessionId: String?,
        permissionMode: AgentPermissionMode = .ask,
        extraArguments: [String] = []
    ) -> [String] {
        var args = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--permission-prompt-tool", "stdio",
            "--verbose",
            "--include-partial-messages"
        ]
        switch permissionMode {
        case .ask:
            break
        case .acceptEdits:
            args.append(contentsOf: ["--permission-mode", "acceptEdits"])
        case .auto:
            args.append(contentsOf: ["--permission-mode", "auto"])
        case .bypassAll:
            args.append(contentsOf: ["--permission-mode", "bypassPermissions"])
        }
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        if let resume = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            args.append(contentsOf: ["--resume", resume])
        } else if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            args.append(contentsOf: ["--session-id", sid])
        }
        args.append(contentsOf: extraArguments)
        return args
    }

    public func start(cwd: String, model: String?, initialPrompt: String?) async throws {
        var isDir: ObjCBool = false
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw WorkerTransportError.invalidDirectory(cwd)
        }
        guard let execURL = executableURLOverride ?? ShellRunner.resolveExecutable(named: "claude") else {
            throw WorkerTransportError.executableNotFound("claude")
        }

        let effectiveSid = resumeSessionId == nil ? (requestedSessionId ?? UUID().uuidString.lowercased()) : nil
        let (alreadyStarted, activePermissionMode): (Bool, AgentPermissionMode) = lock.withLock {
            if _started { return (true, _permissionMode) }
            _started = true
            _stopped = false
            if let effectiveSid, _sessionId == nil {
                _sessionId = effectiveSid
            }
            return (false, _permissionMode)
        }
        if alreadyStarted { return }

        let args = Self.buildArguments(
            model: model,
            sessionId: effectiveSid,
            resumeSessionId: resumeSessionId,
            permissionMode: activePermissionMode,
            extraArguments: extraArguments
        )

        do {
            try subprocess.start(
                executableURL: execURL,
                arguments: args,
                cwd: cwd,
                label: "claude stream-json",
                onLine: { [weak self] line in
                    self?.handleNDJSONLine(line)
                },
                onExit: { [weak self] code in
                    guard let self else { return }
                    self.lock.withLock {
                        self._stopped = true
                        self.pendingControlRequests.removeAll()
                        self.pendingResultDenials.removeAll()
                    }
                    self.continuation.yield(.exited(exitCode: code))
                    self.continuation.finish()
                }
            )
        } catch {
            lock.withLock {
                _started = false
                _stopped = true
            }
            throw error
        }

        if let initialPrompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !initialPrompt.isEmpty {
            try await send(prompt: initialPrompt)
        } else {
            continuation.yield(.stateChanged(.idle))
        }
    }

    public func send(prompt: String) async throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": trimmed
            ] as [String: Any]
        ]
        try subprocess.writeJSONLine(payload, errorLabel: "claude stdin")
        continuation.yield(.stateChanged(.working))
    }

    public func respondApproval(requestId: String, allow: Bool) async throws {
        let lookup: (controlReq: PendingControlRequest?, resultDenial: String?) = lock.withLock {
            if let req = pendingControlRequests.removeValue(forKey: requestId) {
                return (req, nil)
            }
            if let denial = pendingResultDenials.removeValue(forKey: requestId) {
                return (nil, denial)
            }
            return (nil, nil)
        }

        if let pendingReq = lookup.controlReq {
            try writeControlDecision(requestId: requestId, input: pendingReq.input, allow: allow)
            continuation.yield(.stateChanged(.working))
            return
        }

        if lookup.resultDenial != nil {
            continuation.yield(.stateChanged(.idle))
            return
        }

        throw WorkerTransportError.approvalNotPending(requestId)
    }

    public func setPermissionMode(_ mode: AgentPermissionMode) async throws {
        let (isActive, autoApproveBatch): (Bool, [(id: String, req: PendingControlRequest)]) = lock.withLock {
            _permissionMode = mode
            let running = _started && !_stopped && subprocess.isRunning
            var matched: [(String, PendingControlRequest)] = []
            for (reqId, pending) in pendingControlRequests where Self.shouldAutoApprove(toolName: pending.toolName, mode: mode) {
                matched.append((reqId, pending))
            }
            for (reqId, _) in matched {
                pendingControlRequests.removeValue(forKey: reqId)
            }
            return (running, matched)
        }

        guard isActive else { return }

        let modeControlPayload: [String: Any] = [
            "type": "control_request",
            "request_id": "perm-mode-\(UUID().uuidString.prefix(8))",
            "request": [
                "subtype": "set_permission_mode",
                "mode": mode.claudePermissionModeValue
            ] as [String: Any]
        ]
        try? subprocess.writeJSONLine(modeControlPayload, errorLabel: "claude stdin")

        for item in autoApproveBatch {
            try writeControlDecision(requestId: item.id, input: item.req.input, allow: true)
            continuation.yield(.stateChanged(.working))
        }
    }

    private func writeControlDecision(requestId: String, input: [String: Any], allow: Bool) throws {
        let decisionBody: [String: Any]
        if allow {
            decisionBody = [
                "behavior": "allow",
                "updatedInput": input
            ] as [String: Any]
        } else {
            decisionBody = [
                "behavior": "deny",
                "message": "User denied the permission request in AgentPet."
            ] as [String: Any]
        }

        let responsePayload: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestId,
                "response": decisionBody
            ] as [String: Any]
        ]
        try subprocess.writeJSONLine(responsePayload, errorLabel: "claude stdin")
    }

    private static func shouldAutoApprove(toolName: String?, mode: AgentPermissionMode) -> Bool {
        let lower = (toolName ?? "").lowercased()
        if lower == "askuserquestion" || lower.contains("question") {
            return false
        }
        switch mode {
        case .ask, .auto:
            return false
        case .acceptEdits:
            return AgentPermissionMode.isEditOnlyTool(toolName)
        case .bypassAll:
            return true
        }
    }

    public func stop(force: Bool) async throws {
        lock.withLock {
            _stopped = true
            pendingControlRequests.removeAll()
            pendingResultDenials.removeAll()
        }
        await subprocess.stop(force: force)
        continuation.finish()
    }

    // MARK: - NDJSON Event Handling & Parsing

    private func handleNDJSONLine(_ line: String) {
        let parsed = Self.parseNDJSONLine(line)

        if let controlInput = parsed.controlRequestInput,
           let approvalReq = parsed.events.compactMap({ event -> ApprovalRequest? in
               if case .approvalRequired(let req) = event { return req }
               return nil
           }).first {
            let mode = lock.withLock { _permissionMode }
            if Self.shouldAutoApprove(toolName: approvalReq.toolName, mode: mode) {
                try? writeControlDecision(requestId: approvalReq.id, input: controlInput, allow: true)
                continuation.yield(.toolActivity(
                    name: approvalReq.toolName ?? "Tool",
                    summary: "已自動同意 \(approvalReq.detail)"
                ))
                continuation.yield(.stateChanged(.working))
                return
            }
        }

        for event in parsed.events {
            if case .sessionReady(let sid, _) = event {
                lock.withLock { _sessionId = sid }
            }
            if case .approvalRequired(let req) = event {
                lock.withLock {
                    if let controlInput = parsed.controlRequestInput {
                        pendingControlRequests[req.id] = PendingControlRequest(input: controlInput, toolName: req.toolName)
                    } else {
                        pendingResultDenials[req.id] = req.detail
                    }
                }
            }
            continuation.yield(event)
        }
    }

    /// Pure, fault-tolerant NDJSON parser for Claude Code `stream-json` events.
    public static func parseNDJSONLine(_ line: String) -> (events: [WorkerEvent], controlRequestInput: [String: Any]?) {
        guard let data = line.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ([], nil)
        }

        let type = (json["type"] as? String)?.lowercased() ?? ""
        var emitted: [WorkerEvent] = []

        switch type {
        case "system", "init":
            let subtype = (json["subtype"] as? String)?.lowercased() ?? ""
            if type == "init" || subtype == "init" || json["session_id"] != nil {
                if let sid = (json["session_id"] as? String) ?? (json["sessionId"] as? String), !sid.isEmpty {
                    let transcriptPath = (json["transcript_path"] as? String) ?? (json["transcriptPath"] as? String)
                    emitted.append(.sessionReady(sessionId: sid, transcriptPath: transcriptPath))
                }
            }
            return (emitted, nil)

        case "stream_event":
            if let ev = json["event"] as? [String: Any] {
                let evType = (ev["type"] as? String)?.lowercased() ?? ""
                if evType == "content_block_delta",
                   let delta = ev["delta"] as? [String: Any],
                   let deltaType = (delta["type"] as? String)?.lowercased(),
                   deltaType == "text_delta",
                   let text = delta["text"] as? String, !text.isEmpty {
                    emitted.append(.assistantDelta(text))
                }
            }
            return (emitted, nil)

        case "assistant":
            if let sid = (json["session_id"] as? String), !sid.isEmpty {
                let transcriptPath = json["transcript_path"] as? String
                emitted.append(.sessionReady(sessionId: sid, transcriptPath: transcriptPath))
            }
            guard let message = json["message"] as? [String: Any] else { return (emitted, nil) }
            if let contentStr = message["content"] as? String {
                let trimmed = contentStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { emitted.append(.assistantMessage(trimmed)) }
            } else if let blocks = message["content"] as? [[String: Any]] {
                var textParts: [String] = []
                for block in blocks {
                    let bType = (block["type"] as? String)?.lowercased() ?? ""
                    if bType == "text", let text = block["text"] as? String {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { textParts.append(trimmed) }
                    } else if bType == "tool_use" {
                        let toolName = (block["name"] as? String) ?? "Tool"
                        let summary = summarizeToolInput(name: toolName, input: block["input"] as? [String: Any])
                        emitted.append(.toolActivity(name: toolName, summary: summary))
                    }
                }
                if !textParts.isEmpty {
                    emitted.append(.assistantMessage(textParts.joined(separator: "\n")))
                }
            }
            return (emitted, nil)

        case "control_request":
            let reqId = (json["request_id"] as? String) ?? UUID().uuidString
            let request = (json["request"] as? [String: Any]) ?? [:]
            let subtype = ((request["subtype"] as? String) ?? (json["subtype"] as? String) ?? "").lowercased()
            let isPermissionSubtype = subtype == "can_use_tool"
                || subtype.contains("permission")
                || subtype.contains("approval")
                || subtype.contains("elicitation")
                || subtype.contains("question")
            guard isPermissionSubtype else {
                return ([], nil)
            }
            let toolName = (request["tool_name"] as? String) ?? (request["toolName"] as? String)
            let input = (request["input"] as? [String: Any]) ?? [:]
            let detail = toolName.map { summarizeToolInput(name: $0, input: input) }
                ?? ((request["message"] as? String) ?? "Claude 請求權限確認")
            let title = toolName.map { "請求執行 \($0)" } ?? "等待權限確認"
            emitted.append(.stateChanged(.waiting))
            emitted.append(.approvalRequired(ApprovalRequest(id: reqId, title: title, toolName: toolName, detail: detail)))
            return (emitted, input)

        case "result":
            if let sid = json["session_id"] as? String, !sid.isEmpty {
                let transcriptPath = json["transcript_path"] as? String
                emitted.append(.sessionReady(sessionId: sid, transcriptPath: transcriptPath))
            }
            let resultText = (json["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let denials = json["permission_denials"] as? [[String: Any]], !denials.isEmpty {
                var toolNames: [String] = []
                var summaries: [String] = []
                var firstReqId: String?

                for denial in denials {
                    let tool = (denial["tool_name"] as? String) ?? (denial["toolName"] as? String) ?? "Tool"
                    if firstReqId == nil, let rawId = denial["tool_use_id"] as? String, !rawId.isEmpty {
                        firstReqId = rawId
                    }
                    if !toolNames.contains(tool) {
                        toolNames.append(tool)
                    }
                    let summary = summarizeToolInput(name: tool, input: denial["tool_input"] as? [String: Any])
                    summaries.append(summary)
                }

                let firstTool = toolNames.first ?? "Tool"
                let reqId = firstReqId ?? "denial-\(UUID().uuidString.prefix(8))"
                let title: String
                let detail: String
                let toolLabel: String
                if denials.count == 1 {
                    title = "權限受阻（\(firstTool)）"
                    detail = summaries[0]
                    toolLabel = firstTool
                } else {
                    title = "權限受阻（\(firstTool) 等 \(denials.count) 項）"
                    detail = summaries.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
                    toolLabel = toolNames.joined(separator: ", ")
                }

                emitted.append(.approvalRequired(ApprovalRequest(
                    id: reqId,
                    title: title,
                    toolName: toolLabel,
                    detail: detail,
                    isInteractive: false
                )))
                emitted.append(.stateChanged(.waiting))
                if !resultText.isEmpty {
                    emitted.append(.turnCompleted(result: resultText))
                }
                return (emitted, nil)
            }
            emitted.append(.turnCompleted(result: resultText))
            emitted.append(.stateChanged(.idle))
            return (emitted, nil)

        default:
            return ([], nil)
        }
    }

    private static func summarizeToolInput(name: String, input: [String: Any]?) -> String {
        guard let input, !input.isEmpty else { return name }
        if let cmd = (input["command"] as? String) ?? (input["cmd"] as? String), !cmd.isEmpty {
            let clean = cmd.count > 80 ? String(cmd.prefix(80)) + "…" : cmd
            return "\(name): \(clean)"
        }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String), !path.isEmpty {
            return "\(name): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        if let pattern = input["pattern"] as? String, !pattern.isEmpty {
            return "\(name): \(pattern)"
        }
        return name
    }
}
