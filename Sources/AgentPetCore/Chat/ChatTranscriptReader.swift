import Foundation

/// Represents a single message or tool activity entry rendered in the floating mini chat drawer.
public struct ChatMessage: Identifiable, Equatable, Hashable, Sendable {
    public enum Role: String, Equatable, Hashable, Sendable {
        case user, assistant, tool, system
    }

    public let id: String
    public let role: Role
    public let text: String
    public let toolName: String?
    public let timestamp: Date?

    public init(id: String = UUID().uuidString, role: Role, text: String, toolName: String? = nil, timestamp: Date? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.toolName = toolName
        self.timestamp = timestamp
    }
}

/// Resolved session metadata + recent messages loaded read-only from an agent's local transcript.
public struct ChatSessionHistory: Equatable, Sendable {
    public let sessionId: String?
    public let transcriptPath: String?
    public let messages: [ChatMessage]
    public let currentModel: String?

    public init(sessionId: String?, transcriptPath: String?, messages: [ChatMessage], currentModel: String? = nil) {
        self.sessionId = sessionId
        self.transcriptPath = transcriptPath
        self.messages = messages
        self.currentModel = currentModel
    }
}

/// Read-only parser extracting recent conversation messages, session IDs, and active models
/// for Claude Code, OpenAI Codex CLI, and Antigravity CLI.
public enum ChatTranscriptReader {
    public static func loadHistory(
        for agent: AgentInstance,
        maxMessages: Int = 120,
        overrideSessionId: String? = nil
    ) -> ChatSessionHistory {
        if agent.isDemo { return demoHistory(for: agent) }

        let maxReadBytes = 2_097_152
        let launchModel = extractModelFromLaunchArgs(agent.launchArgs)
        let effectiveLaunchArgs: String
        if let sid = overrideSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            effectiveLaunchArgs = "--resume \(sid)"
        } else {
            effectiveLaunchArgs = agent.launchArgs
        }
        let logURL: URL?
        switch agent.providerId {
        case "claude": logURL = ClaudeAgentProvider().locateLatestProjectLog(for: agent.cwd, startedAt: agent.startedAt, launchArgs: effectiveLaunchArgs, pid: agent.pid)
        case "codex": logURL = CodexAgentProvider().locateLatestSessionLog(for: agent.cwd, startedAt: agent.startedAt, launchArgs: effectiveLaunchArgs)
        case "agy": logURL = AgyAgentProvider().locateLatestTranscript(for: agent.cwd, startedAt: agent.startedAt, launchArgs: effectiveLaunchArgs, pid: agent.pid)
        default: logURL = nil
        }

        guard let logURL, let tail = LogTailReader.readTail(of: logURL, maxBytes: maxReadBytes) else {
            return ChatSessionHistory(sessionId: overrideSessionId, transcriptPath: nil, messages: [], currentModel: launchModel)
        }

        let parsed: (sessionId: String?, messages: [ChatMessage], model: String?)
        switch agent.providerId {
        case "claude":
            parsed = parseClaudeTranscript(lines: tail.lines, fallbackSessionId: logURL.deletingPathExtension().lastPathComponent, maxMessages: maxMessages)
        case "codex":
            parsed = parseCodexTranscript(lines: tail.lines, fallbackSessionId: extractCodexSessionId(from: logURL), maxMessages: maxMessages)
        case "agy":
            parsed = parseAgyTranscript(lines: tail.lines, fallbackSessionId: extractAgySessionId(from: logURL), maxMessages: maxMessages)
        default:
            parsed = (nil, [], nil)
        }

        return ChatSessionHistory(
            sessionId: parsed.sessionId,
            transcriptPath: logURL.path,
            messages: parsed.messages,
            currentModel: parsed.model ?? launchModel
        )
    }

    // MARK: - Claude Code JSONL Parsing

    public static func parseClaudeTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 120
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []
        let parseDate = makeISOParser()

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            if let sid = json["sessionId"] as? String, !sid.isEmpty { sessionId = sid }

            let type = (json["type"] as? String)?.lowercased() ?? ""
            if ["file-history-snapshot", "summary", "queue-operation", "progress"].contains(type) { continue }

            if type == "user",
               let rawUserStr = (json["message"] as? [String: Any])?["content"] as? String,
               rawUserStr.contains("<command-name>/clear</command-name>") {
                messages.removeAll()
                continue
            }
            if (json["isMeta"] as? Bool) == true { continue }

            let timestamp = (json["timestamp"] as? String).flatMap(parseDate)
            let entryId = (json["uuid"] as? String) ?? "claude-\(index)"

            if type == "user" {
                let rawText = (json["message"] as? [String: Any]).map(extractClaudeUserText) ?? (json["content"] as? String) ?? ""
                let userText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !userText.isEmpty && !isNoisyClaudeLocalText(userText) {
                    messages.append(ChatMessage(id: "\(entryId)-\(index)-u", role: .user, text: userText, timestamp: timestamp))
                }
            } else if type == "assistant", let message = json["message"] as? [String: Any] {
                if let model = message["model"] as? String, !model.isEmpty, !model.hasPrefix("<") { detectedModel = model }
                let msgId = (message["id"] as? String) ?? entryId

                if let contentStr = message["content"] as? String {
                    appendDedup(id: "\(msgId)-\(index)-t", role: .assistant, text: contentStr, timestamp: timestamp, into: &messages)
                } else if let blocks = message["content"] as? [[String: Any]] {
                    for (bIdx, block) in blocks.enumerated() {
                        let blockType = (block["type"] as? String)?.lowercased() ?? ""
                        if blockType == "text", let text = block["text"] as? String {
                            appendDedup(id: "\(msgId)-\(index)-t-\(bIdx)", role: .assistant, text: text, timestamp: timestamp, into: &messages)
                        } else if blockType == "tool_use" {
                            let name = (block["name"] as? String) ?? "Tool"
                            let toolId = (block["id"] as? String) ?? "\(msgId)-tool-\(bIdx)"
                            messages.append(ChatMessage(
                                id: "\(toolId)-\(index)",
                                role: .tool,
                                text: summarizeToolInput(name: name, input: block["input"] as? [String: Any]),
                                toolName: name,
                                timestamp: timestamp
                            ))
                        }
                    }
                }
            }
        }

        return (sessionId, Array(messages.suffix(maxMessages)), detectedModel)
    }

    // MARK: - OpenAI Codex CLI Transcript Parsing

    public static func parseCodexTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 120
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []
        let parseDate = makeISOParser()

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let type = (json["type"] as? String)?.lowercased() ?? ""
            let payload = json["payload"] as? [String: Any]
            let payloadType = (payload?["type"] as? String)?.lowercased() ?? ""
            let timestamp = (json["timestamp"] as? String).flatMap(parseDate)

            if type == "session_meta" || type == "turn_context" {
                if type == "session_meta", let sid = payload?["id"] as? String, !sid.isEmpty { sessionId = sid }
                if let model = payload?["model"] as? String, !model.isEmpty { detectedModel = model }
                continue
            }

            if type == "event_msg", let payload {
                if payloadType == "user_message", let raw = payload["message"] as? String, !isNoisyCodexUserText(raw) {
                    appendDedup(id: "codex-\(index)-eu", role: .user, text: raw, timestamp: timestamp, into: &messages)
                } else if payloadType == "agent_message", let raw = payload["message"] as? String {
                    appendDedup(id: "codex-\(index)-ea", role: .assistant, text: raw, timestamp: timestamp, into: &messages)
                }
                continue
            }

            if type == "response_item", let payload {
                if payloadType == "message" {
                    let role = (payload["role"] as? String)?.lowercased() ?? ""
                    let text = extractCodexContentText(from: payload["content"])
                    if role == "user", !isNoisyCodexUserText(text) {
                        appendDedup(id: "codex-\(index)-ru", role: .user, text: text, timestamp: timestamp, into: &messages)
                    } else if role == "assistant" {
                        appendDedup(id: "codex-\(index)-ra", role: .assistant, text: text, timestamp: timestamp, into: &messages)
                    }
                } else if ["function_call", "custom_tool_call", "local_shell_call"].contains(payloadType) {
                    let name = (payload["name"] as? String) ?? (payloadType == "local_shell_call" ? "shell" : "Tool")
                    let callId = (payload["call_id"] as? String) ?? "codex-tool"
                    messages.append(ChatMessage(
                        id: "\(callId)-\(index)",
                        role: .tool,
                        text: summarizeCodexToolCall(name: name, payload: payload),
                        toolName: name,
                        timestamp: timestamp
                    ))
                }
            }
        }

        return (sessionId, Array(messages.suffix(maxMessages)), detectedModel)
    }

    // MARK: - Antigravity (agy) Transcript Parsing

    public static func parseAgyTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 40
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            if let sid = (json["conversation_id"] as? String) ?? (json["session_id"] as? String), !sid.isEmpty { sessionId = sid }
            if let model = (json["model"] as? String) ?? (json["modelVersion"] as? String), !model.isEmpty { detectedModel = model }

            let role = ((json["role"] as? String) ?? (json["author"] as? String) ?? (json["type"] as? String) ?? "").lowercased()
            let text = extractGenericText(from: json).trimmingCharacters(in: .whitespacesAndNewlines)
            let entryId = (json["id"] as? String) ?? "agy-\(index)"

            if role == "user", !text.isEmpty {
                messages.append(ChatMessage(id: "\(entryId)-\(index)-u", role: .user, text: text))
            } else if ["model", "assistant", "response"].contains(role) {
                if !text.isEmpty { messages.append(ChatMessage(id: "\(entryId)-\(index)-a", role: .assistant, text: text)) }
                if let tool = extractAgyToolName(from: json) {
                    messages.append(ChatMessage(id: "\(entryId)-\(index)-tool", role: .tool, text: tool, toolName: tool))
                }
            }
        }

        return (sessionId, Array(messages.suffix(maxMessages)), detectedModel)
    }

    // MARK: - Helpers

    private static func makeISOParser() -> (String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        return { fractional.date(from: $0) ?? standard.date(from: $0) }
    }

    private static func appendDedup(id: String, role: ChatMessage.Role, text: String, timestamp: Date?, into messages: inout [ChatMessage]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let last = messages.last, last.role == role, last.text == trimmed { return }
        messages.append(ChatMessage(id: id, role: role, text: trimmed, timestamp: timestamp))
    }

    private static func extractCodexContentText(from rawContent: Any?) -> String {
        if let str = rawContent as? String { return str }
        guard let blocks = rawContent as? [[String: Any]] else { return "" }
        let allowed: Set<String> = ["input_text", "output_text", "text"]
        return blocks.compactMap { block in
            allowed.contains((block["type"] as? String)?.lowercased() ?? "") ? block["text"] as? String : nil
        }.joined(separator: "\n")
    }

    private static func isNoisyCodexUserText(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["<environment_context>", "<user_instructions>", "<permissions instructions>", "<collaboration_mode>",
                "<instructions>", "<agents.md>", "<turn_aborted>", "# agents.md instructions"].contains { lower.hasPrefix($0) }
    }

    private static func summarizeCodexToolCall(name: String, payload: [String: Any]) -> String {
        if let cmds = (payload["action"] as? [String: Any])?["command"] as? [String], !cmds.isEmpty {
            return "\(name): \(truncate64(cmds.joined(separator: " ")))"
        }
        let argsDict = (payload["arguments"] as? [String: Any])
            ?? (payload["arguments"] as? String).flatMap(LogTailReader.parseJSONObject)
        guard let argsDict else { return name }
        if let cmd = (argsDict["cmd"] as? String) ?? (argsDict["command"] as? String), !cmd.isEmpty {
            return "\(name): \(truncate64(cmd))"
        }
        if let cmds = argsDict["command"] as? [String], !cmds.isEmpty {
            return "\(name): \(truncate64(cmds.joined(separator: " ")))"
        }
        return summarizeToolInput(name: name, input: argsDict)
    }

    private static func summarizeToolInput(name: String, input: [String: Any]?) -> String {
        guard let input else { return name }
        if let questions = input["questions"] as? [[String: Any]], let first = questions.first {
            let qText = ((first["question"] as? String) ?? (first["header"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let optionLabels = (first["options"] as? [[String: Any]])?
                .compactMap { ($0["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            var parts: [String] = []
            if !qText.isEmpty { parts.append(qText) }
            if !optionLabels.isEmpty { parts.append("（\(optionLabels.joined(separator: " / "))）") }
            if questions.count > 1 { parts.append("+\(questions.count - 1) 題") }
            let summary = parts.joined(separator: " ")
            if !summary.isEmpty {
                return "\(name): \(truncate(summary, limit: 110))"
            }
        }
        if let qText = input["question"] as? String, !qText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(name): \(truncate(qText.trimmingCharacters(in: .whitespacesAndNewlines), limit: 96))"
        }
        if let cmd = input["command"] as? String, !cmd.isEmpty { return "\(name): \(truncate64(cmd))" }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String), !path.isEmpty {
            return "\(name): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        if let pattern = input["pattern"] as? String, !pattern.isEmpty { return "\(name): \(pattern)" }
        return name
    }

    private static func truncate64(_ s: String) -> String { truncate(s, limit: 64) }
    private static func truncate(_ s: String, limit: Int) -> String { s.count > limit ? String(s.prefix(limit)) + "…" : s }

    private static func extractClaudeUserText(from message: [String: Any]) -> String {
        if let str = message["content"] as? String { return str }
        guard let blocks = message["content"] as? [[String: Any]] else { return "" }
        return blocks.compactMap { ($0["type"] as? String)?.lowercased() == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
    }

    private static func isNoisyClaudeLocalText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<local-command-") || lower.contains("<command-name>")
            || lower.contains("caveat: the messages below were generated by the user while running local commands")
    }

    private static func extractGenericText(from json: [String: Any]) -> String {
        if let s = (json["content"] as? String) ?? (json["text"] as? String), !s.isEmpty { return s }
        if let m = json["message"] as? [String: Any], let s = (m["content"] as? String) ?? (m["text"] as? String) { return s }
        for key in ["parts", "content"] {
            if let arr = json[key] as? [[String: Any]] {
                let joined = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !joined.isEmpty { return joined }
            }
        }
        return ""
    }

    private static func extractAgyToolName(from json: [String: Any]) -> String? {
        if let name = (json["function_call"] as? [String: Any])?["name"] as? String { return name }
        if let name = (json["tool_calls"] as? [[String: Any]])?.first?["name"] as? String { return name }
        return (json["parts"] as? [[String: Any]])?.lazy.compactMap {
            (($0["functionCall"] as? [String: Any]) ?? ($0["function_call"] as? [String: Any]))?["name"] as? String
        }.first
    }

    private static func extractCodexSessionId(from url: URL) -> String? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.count >= 36 else { return nil }
        let suffix = String(stem.suffix(36))
        return UUID(uuidString: suffix) != nil ? suffix : nil
    }

    private static func extractAgySessionId(from url: URL) -> String? {
        let comps = url.pathComponents
        guard let idx = comps.firstIndex(of: "brain"), idx + 1 < comps.count, !comps[idx + 1].hasPrefix(".") else { return nil }
        return comps[idx + 1]
    }

    public static func extractModelFromLaunchArgs(_ args: String) -> String? {
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--model=") {
                let value = String(token.dropFirst("--model=".count))
                return value.isEmpty ? nil : value
            }
            if (token == "--model" || token == "-m"), idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") {
                return tokens[idx + 1]
            }
        }
        return nil
    }

    private static func demoHistory(for agent: AgentInstance) -> ChatSessionHistory {
        let demoModel = agent.providerId.lowercased() == "codex" ? "gpt-5.3-codex"
            : (agent.providerId.lowercased() == "agy" ? "pro" : "claude-sonnet-4-6")
        return ChatSessionHistory(
            sessionId: "demo-\(agent.pid)",
            transcriptPath: nil,
            messages: [
                ChatMessage(id: "demo-1", role: .user, text: "幫我檢查 \(agent.projectLabel) 的最新狀態"),
                ChatMessage(id: "demo-2", role: .tool, text: "Read: Package.swift", toolName: "Read"),
                ChatMessage(id: "demo-3", role: .assistant, text: "目前在 Demo 模式！你可以在上方切換 Model、下方輸入訊息測試對話框，或點右上角按鈕跳轉視窗。")
            ],
            currentModel: demoModel
        )
    }
}
