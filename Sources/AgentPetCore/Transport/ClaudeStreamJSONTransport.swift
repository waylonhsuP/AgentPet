import Foundation
import Darwin

/// Structured NDJSON transport wrapping `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages`.
/// Eliminates PTY screen scraping and `.jsonl` guessing while preserving full multi-turn conversations,
/// streaming deltas, tool activity reporting, and clean process-tree teardown.
public final class ClaudeStreamJSONTransport: AgentWorkerTransport, @unchecked Sendable {
    public let providerId = "claude"

    private let executableURLOverride: URL?
    private let extraArguments: [String]
    private let resumeSessionId: String?
    private let requestedSessionId: String?

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var _pid: Int32?
    private var _sessionId: String?
    private var _stopped = false
    private var _started = false
    private var stdoutBuffer = Data()
    private var stderrTail = ""
    private var pendingControlRequests: [String: [String: Any]] = [:]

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
        executableURL: URL? = nil,
        extraArguments: [String] = [],
        sessionId: String? = nil,
        resumeSessionId: String? = nil
    ) {
        self.executableURLOverride = executableURL
        self.extraArguments = extraArguments
        let trimmedSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requestedSessionId = (trimmedSid?.isEmpty == false) ? trimmedSid : nil
        let trimmedResume = resumeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resumeSessionId = (trimmedResume?.isEmpty == false) ? trimmedResume : nil
        self._sessionId = self.resumeSessionId ?? self.requestedSessionId

        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    deinit {
        if let proc = currentProcessIfRunning() {
            ProcessTreeTerminator.terminate(process: proc, force: true, gracefulTimeout: 0.2, killTimeout: 0.5)
        }
        continuation.finish()
    }

    /// Builds the CLI argument vector for `claude -p stream-json` mode.
    public static func buildArguments(
        model: String?,
        sessionId: String?,
        resumeSessionId: String?,
        extraArguments: [String] = []
    ) -> [String] {
        var args = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages"
        ]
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
        let args = Self.buildArguments(
            model: model,
            sessionId: effectiveSid,
            resumeSessionId: resumeSessionId,
            extraArguments: extraArguments
        )

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ShellRunner.enrichedEnvironment()
        env["NO_COLOR"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        lock.lock()
        if _started {
            lock.unlock()
            return
        }
        _started = true
        _stopped = false
        if let effectiveSid, _sessionId == nil {
            _sessionId = effectiveSid
        }
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        lock.unlock()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self?.flushStdoutRemainder()
                return
            }
            self?.consumeStdoutChunk(chunk)
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeStderrChunk(chunk)
        }

        proc.terminationHandler = { [weak self] finishedProc in
            guard let self else { return }
            self.flushStdoutRemainder()
            let code = finishedProc.terminationStatus
            self.lock.lock()
            let alreadyStopped = self._stopped
            self._stopped = true
            self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
            self.lock.unlock()
            if !alreadyStopped || code != 0 {
                self.continuation.yield(.exited(exitCode: code))
            } else {
                self.continuation.yield(.exited(exitCode: code))
            }
            self.continuation.finish()
        }

        do {
            try proc.run()
        } catch {
            lock.lock()
            _started = false
            _stopped = true
            self.process = nil
            lock.unlock()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw WorkerTransportError.protocolError("無法啟動 claude stream-json：\(error.localizedDescription)")
        }

        lock.lock()
        _pid = proc.processIdentifier
        lock.unlock()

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
        try writeJSONLine(payload)
        continuation.yield(.stateChanged(.working))
    }

    public func respondApproval(requestId: String, allow: Bool) async throws {
        lock.lock()
        let pendingInput = pendingControlRequests.removeValue(forKey: requestId)
        lock.unlock()

        if let pendingInput {
            let decisionBody: [String: Any]
            if allow {
                decisionBody = [
                    "behavior": "allow",
                    "updatedInput": pendingInput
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
            try writeJSONLine(responsePayload)
            continuation.yield(.stateChanged(.working))
            return
        }

        // If approval came from a permission_denials report rather than an active control_request,
        // clear the waiting state cleanly so callers are not blocked.
        throw WorkerTransportError.approvalNotPending(requestId)
    }

    public func stop(force: Bool) async throws {
        lock.lock()
        let proc = process
        let inPipe = stdinPipe
        _stopped = true
        pendingControlRequests.removeAll()
        lock.unlock()

        // Close stdin first to signal clean EOF before sending signals.
        writeLock.lock()
        try? inPipe?.fileHandleForWriting.close()
        writeLock.unlock()

        if let proc {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    ProcessTreeTerminator.terminate(process: proc, force: force)
                    done.resume()
                }
            }
        }
        continuation.finish()
    }

    // MARK: - NDJSON I/O & Parsing

    private func writeJSONLine(_ object: [String: Any]) throws {
        lock.lock()
        let stopped = _stopped
        let inPipe = stdinPipe
        let proc = process
        lock.unlock()

        guard !stopped, let inPipe, let proc, proc.isRunning else {
            throw WorkerTransportError.alreadyStopped
        }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)

        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            throw WorkerTransportError.protocolError("寫入 claude stdin 失敗：\(error.localizedDescription)")
        }
    }

    private func consumeStdoutChunk(_ chunk: Data) {
        lock.lock()
        stdoutBuffer.append(chunk)
        var completeLines: [String] = []
        while let newlineIndex = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<newlineIndex)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newlineIndex)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { completeLines.append(line) }
        }
        lock.unlock()

        for line in completeLines {
            handleNDJSONLine(line)
        }
    }

    private func flushStdoutRemainder() {
        lock.lock()
        let remainder = stdoutBuffer
        stdoutBuffer.removeAll()
        lock.unlock()
        guard !remainder.isEmpty else { return }
        let line = String(decoding: remainder, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !line.isEmpty { handleNDJSONLine(line) }
    }

    private func consumeStderrChunk(_ chunk: Data) {
        let text = String(decoding: chunk, as: UTF8.self)
        lock.lock()
        stderrTail.append(text)
        if stderrTail.count > 4096 {
            stderrTail = String(stderrTail.suffix(4096))
        }
        lock.unlock()
    }

    private func currentProcessIfRunning() -> Process? {
        lock.lock()
        defer { lock.unlock() }
        return (process?.isRunning == true) ? process : nil
    }

    private func handleNDJSONLine(_ line: String) {
        let parsed = Self.parseNDJSONLine(line)
        for event in parsed.events {
            if case .sessionReady(let sid, _) = event {
                lock.lock()
                _sessionId = sid
                lock.unlock()
            }
            if case .approvalRequired(let req) = event, let controlInput = parsed.controlRequestInput {
                lock.lock()
                pendingControlRequests[req.id] = controlInput
                lock.unlock()
            }
            continuation.yield(event)
        }
    }

    /// Pure, fault-tolerant NDJSON parser for Claude Code `stream-json` events.
    /// Unknown event types or fields are safely ignored to remain resilient across CLI upgrades.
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
                let first = denials[0]
                let tool = (first["tool_name"] as? String) ?? (first["toolName"] as? String) ?? "Tool"
                let reqId = (first["tool_use_id"] as? String) ?? "denial-\(UUID().uuidString.prefix(8))"
                let summary = summarizeToolInput(name: tool, input: first["tool_input"] as? [String: Any])
                emitted.append(.approvalRequired(ApprovalRequest(
                    id: reqId,
                    title: "權限受阻（\(tool)）",
                    toolName: tool,
                    detail: summary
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
