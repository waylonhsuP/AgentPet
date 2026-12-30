import Foundation

/// Structured NDJSON transport wrapping `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages`.
/// Composed on top of `NDJSONSubprocess` for safe pipe I/O, tail draining, and process-tree teardown.
public final class ClaudeStreamJSONTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId = "claude"

    private struct PendingControlRequest: @unchecked Sendable {
        let input: [String: Any]
        let toolName: String?
        let kind: ApprovalKind
        let questionText: String?
        let options: [ApprovalOption]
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

    public func respondApproval(requestId: String, optionId: String) async throws {
        let trimmedOption = optionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOption.isEmpty else {
            throw WorkerTransportError.protocolError("選項 ID 不可為空")
        }

        let lookup: (controlReq: PendingControlRequest?, resultDenial: String?) = try lock.withLock {
            if let req = pendingControlRequests[requestId] {
                if !req.options.isEmpty && !req.options.contains(where: { $0.id == trimmedOption }) {
                    throw WorkerTransportError.protocolError("無效的選項 ID：\(trimmedOption)")
                }
                pendingControlRequests.removeValue(forKey: requestId)
                return (req, nil)
            }
            if let denial = pendingResultDenials.removeValue(forKey: requestId) {
                return (nil, denial)
            }
            return (nil, nil)
        }

        if let pendingReq = lookup.controlReq {
            if let selected = pendingReq.options.first(where: { $0.id == trimmedOption }) {
                var updatedInput = pendingReq.input
                if pendingReq.kind == .choice {
                    if let question = pendingReq.questionText, !question.isEmpty {
                        var answers = (updatedInput["answers"] as? [String: String]) ?? [:]
                        answers[question] = selected.label
                        updatedInput["answers"] = answers
                    }
                    updatedInput["selectedOptionId"] = selected.id
                    updatedInput["answer"] = selected.label
                }
                let allowDecision = pendingReq.kind == .choice ? true : !selected.isDestructive
                try writeControlDecision(requestId: requestId, input: updatedInput, allow: allowDecision)
            } else {
                let normalized = trimmedOption.lowercased()
                let isDeny = normalized == "deny" || normalized == "reject" || normalized == "cancel"
                try writeControlDecision(requestId: requestId, input: pendingReq.input, allow: !isDeny)
            }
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
            for (reqId, pending) in pendingControlRequests
            where pending.kind != .choice && Self.shouldAutoApprove(toolName: pending.toolName, mode: mode) {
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
        if lower == "askuserquestion" || lower == "ask_user_question" {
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

    /// Explicit Claude `control_request` subtypes that map to user-facing approval or choice requests.
    public static let explicitControlRequestSubtypes: Set<String> = [
        "can_use_tool",
        "permission_request",
        "approval_request",
        "elicitation",
        "elicitation_request",
        "ask_user_question"
    ]

    private func handleNDJSONLine(_ line: String) {
        let parsed = Self.parseNDJSONLine(line)

        if let controlInput = parsed.controlRequestInput,
           let approvalReq = parsed.events.compactMap({ event -> ApprovalRequest? in
               if case .approvalRequired(let req) = event { return req }
               return nil
           }).first {
            let mode = lock.withLock { _permissionMode }
            if approvalReq.kind != .choice && Self.shouldAutoApprove(toolName: approvalReq.toolName, mode: mode) {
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
                        let questionText = Self.extractPrimaryQuestionText(from: controlInput)
                        pendingControlRequests[req.id] = PendingControlRequest(
                            input: controlInput,
                            toolName: req.toolName,
                            kind: req.kind,
                            questionText: questionText,
                            options: req.options
                        )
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
            guard let rawReqId = (json["request_id"] as? String) ?? (json["requestId"] as? String) else {
                return ([], nil)
            }
            let reqId = rawReqId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reqId.isEmpty else {
                return ([], nil)
            }
            let request = (json["request"] as? [String: Any]) ?? [:]
            let subtype = ((request["subtype"] as? String) ?? (json["subtype"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard Self.explicitControlRequestSubtypes.contains(subtype) else {
                return ([], nil)
            }

            let toolName = (request["tool_name"] as? String) ?? (request["toolName"] as? String)
            let input = (request["input"] as? [String: Any]) ?? [:]

            if let choice = parseStructuredChoice(toolName: toolName, subtype: subtype, request: request, input: input) {
                emitted.append(.stateChanged(.waiting))
                emitted.append(.approvalRequired(ApprovalRequest(
                    id: reqId,
                    title: choice.title,
                    toolName: toolName,
                    detail: choice.detail,
                    kind: .choice,
                    options: choice.options
                )))
                return (emitted, input)
            }

            let detail = toolName.map { summarizeToolInput(name: $0, input: input) }
                ?? ((request["message"] as? String) ?? "Claude 請求權限確認")
            let title = toolName.map { "請求執行 \($0)" } ?? "等待權限確認"
            emitted.append(.stateChanged(.waiting))
            emitted.append(.approvalRequired(ApprovalRequest(
                id: reqId,
                title: title,
                toolName: toolName,
                detail: detail,
                kind: .permission,
                options: []
            )))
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

    private static func parseStructuredChoice(
        toolName: String?,
        subtype: String,
        request: [String: Any],
        input: [String: Any]
    ) -> (title: String, detail: String, options: [ApprovalOption])? {
        let lowerTool = (toolName ?? "").lowercased()
        let isChoiceContext = lowerTool == "askuserquestion"
            || lowerTool == "ask_user_question"
            || subtype == "ask_user_question"
            || subtype == "elicitation"
            || subtype == "elicitation_request"

        guard isChoiceContext || request["options"] != nil else {
            return nil
        }

        var header: String?
        var questionText: String?
        var rawOptions: [[String: Any]]?

        if let questions = input["questions"] as? [[String: Any]],
           let firstQ = questions.first(where: { (($0["options"] as? [[String: Any]])?.isEmpty == false) }) ?? questions.first {
            header = (firstQ["header"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            questionText = (firstQ["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            rawOptions = firstQ["options"] as? [[String: Any]]
        }

        if rawOptions == nil {
            rawOptions = (isChoiceContext ? (input["options"] as? [[String: Any]]) : nil)
                ?? (request["options"] as? [[String: Any]])
        }
        if questionText == nil || questionText?.isEmpty == true {
            questionText = ((input["question"] as? String) ?? (request["question"] as? String) ?? (request["message"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if header == nil || header?.isEmpty == true {
            header = ((input["header"] as? String) ?? (request["title"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let optionDicts = rawOptions, !optionDicts.isEmpty else {
            return nil
        }

        var mapped: [ApprovalOption] = []
        var seenIds = Set<String>()
        for opt in optionDicts {
            let rawLabel = (opt["label"] as? String)
                ?? (opt["name"] as? String)
                ?? (opt["title"] as? String)
                ?? (opt["id"] as? String)
                ?? ""
            let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawId = (opt["id"] as? String)
                ?? (opt["optionId"] as? String)
                ?? (opt["value"] as? String)
                ?? label
            let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !label.isEmpty, seenIds.insert(id).inserted else { continue }

            let rawDesc = (opt["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = (rawDesc?.isEmpty == false) ? rawDesc : nil
            let isDestructive = (opt["isDestructive"] as? Bool) ?? (opt["destructive"] as? Bool) ?? false
            mapped.append(ApprovalOption(
                id: id,
                label: label,
                description: description,
                isDestructive: isDestructive
            ))
        }
        guard !mapped.isEmpty else { return nil }

        let title: String
        if let header, !header.isEmpty {
            title = "Claude 詢問：\(header)"
        } else {
            title = "Claude 詢問選項"
        }
        let detail = (questionText?.isEmpty == false) ? questionText! : "請選擇一個選項"
        return (title, detail, mapped)
    }

    private static func extractPrimaryQuestionText(from input: [String: Any]) -> String? {
        if let questions = input["questions"] as? [[String: Any]],
           let firstQ = questions.first(where: { (($0["options"] as? [[String: Any]])?.isEmpty == false) }) ?? questions.first,
           let q = (firstQ["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !q.isEmpty {
            return q
        }
        if let q = (input["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            return q
        }
        return nil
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
