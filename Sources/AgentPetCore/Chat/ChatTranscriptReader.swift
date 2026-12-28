import Foundation

/// Represents a single message or tool activity entry rendered in the floating mini chat drawer.
public struct ChatMessage: Identifiable, Equatable, Hashable, Sendable {
    public enum Role: String, Equatable, Hashable, Sendable {
        case user
        case assistant
        case tool
        case system
    }

    public let id: String
    public let role: Role
    public let text: String
    public let toolName: String?
    public let timestamp: Date?

    public init(
        id: String = UUID().uuidString,
        role: Role,
        text: String,
        toolName: String? = nil,
        timestamp: Date? = nil
    ) {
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

    public init(
        sessionId: String?,
        transcriptPath: String?,
        messages: [ChatMessage],
        currentModel: String? = nil
    ) {
        self.sessionId = sessionId
        self.transcriptPath = transcriptPath
        self.messages = messages
        self.currentModel = currentModel
    }
}

/// Read-only parser extracting recent conversation messages, session IDs, and active models
/// for Claude Code (`~/.claude/projects/*.jsonl`), OpenAI Codex CLI (`~/.codex/sessions/`),
/// and Antigravity CLI (`~/.gemini/antigravity-cli/brain/`).
public enum ChatTranscriptReader {
    /// Loads recent messages, session ID, and active model for the given live (or demo) agent.
    public static func loadHistory(for agent: AgentInstance, maxMessages: Int = 120) -> ChatSessionHistory {
        if agent.isDemo {
            return demoHistory(for: agent)
        }

        // Read up to 2 MB so large tool outputs never chop off the first messages of a conversation.
        let maxReadBytes = 2_097_152
        let launchModel = extractModelFromLaunchArgs(agent.launchArgs)

        switch agent.providerId {
        case "claude":
            let provider = ClaudeAgentProvider()
            guard let logURL = provider.locateLatestProjectLog(
                for: agent.cwd,
                startedAt: agent.startedAt,
                launchArgs: agent.launchArgs
            ),
                  let tail = LogTailReader.readTail(of: logURL, maxBytes: maxReadBytes) else {
                return ChatSessionHistory(sessionId: nil, transcriptPath: nil, messages: [], currentModel: launchModel)
            }
            let fallbackSessionId = logURL.deletingPathExtension().lastPathComponent
            let parsed = parseClaudeTranscript(lines: tail.lines, fallbackSessionId: fallbackSessionId, maxMessages: maxMessages)
            return ChatSessionHistory(
                sessionId: parsed.sessionId,
                transcriptPath: logURL.path,
                messages: parsed.messages,
                currentModel: parsed.model ?? launchModel
            )

        case "codex":
            let provider = CodexAgentProvider()
            guard let logURL = provider.locateLatestSessionLog(
                for: agent.cwd,
                startedAt: agent.startedAt,
                launchArgs: agent.launchArgs
            ),
                  let tail = LogTailReader.readTail(of: logURL, maxBytes: maxReadBytes) else {
                return ChatSessionHistory(sessionId: nil, transcriptPath: nil, messages: [], currentModel: launchModel)
            }
            let fallbackSessionId = extractCodexSessionId(from: logURL)
            let parsed = parseCodexTranscript(lines: tail.lines, fallbackSessionId: fallbackSessionId, maxMessages: maxMessages)
            return ChatSessionHistory(
                sessionId: parsed.sessionId,
                transcriptPath: logURL.path,
                messages: parsed.messages,
                currentModel: parsed.model ?? launchModel
            )

        case "agy":
            let provider = AgyAgentProvider()
            guard let logURL = provider.locateLatestTranscript(
                for: agent.cwd,
                startedAt: agent.startedAt,
                launchArgs: agent.launchArgs
            ),
                  let tail = LogTailReader.readTail(of: logURL, maxBytes: maxReadBytes) else {
                return ChatSessionHistory(sessionId: nil, transcriptPath: nil, messages: [], currentModel: launchModel)
            }
            let fallbackSessionId = extractAgySessionId(from: logURL)
            let parsed = parseAgyTranscript(lines: tail.lines, fallbackSessionId: fallbackSessionId, maxMessages: maxMessages)
            return ChatSessionHistory(
                sessionId: parsed.sessionId,
                transcriptPath: logURL.path,
                messages: parsed.messages,
                currentModel: parsed.model ?? launchModel
            )

        default:
            return ChatSessionHistory(sessionId: nil, transcriptPath: nil, messages: [], currentModel: launchModel)
        }
    }

    // MARK: - Claude Code JSONL Parsing

    public static func parseClaudeTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 120
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId: String? = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackISO = ISO8601DateFormatter()

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }

            if let sid = json["sessionId"] as? String, !sid.isEmpty {
                sessionId = sid
            }

            let type = (json["type"] as? String)?.lowercased() ?? ""
            if type == "file-history-snapshot" || type == "summary" || type == "queue-operation" || type == "progress" {
                continue
            }

            // Only reset displayed messages when the USER actually invoked `/clear` (never on tool_result/code content!).
            if type == "user",
               let message = json["message"] as? [String: Any],
               let rawUserStr = message["content"] as? String,
               rawUserStr.contains("<command-name>/clear</command-name>") {
                messages.removeAll()
                continue
            }

            if (json["isMeta"] as? Bool) == true {
                continue
            }

            let timestamp: Date? = (json["timestamp"] as? String).flatMap {
                isoFormatter.date(from: $0) ?? fallbackISO.date(from: $0)
            }
            let entryId = (json["uuid"] as? String) ?? "claude-\(index)"

            if type == "user" {
                let rawText: String
                if let message = json["message"] as? [String: Any] {
                    rawText = extractClaudeUserText(from: message)
                } else if let directContent = json["content"] as? String {
                    rawText = directContent
                } else {
                    rawText = ""
                }
                let userText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !userText.isEmpty && !isNoisyClaudeLocalText(userText) {
                    messages.append(
                        ChatMessage(id: "\(entryId)-\(index)-u", role: .user, text: userText, timestamp: timestamp)
                    )
                }
            } else if type == "assistant" {
                guard let message = json["message"] as? [String: Any] else { continue }
                if let model = message["model"] as? String,
                   !model.isEmpty,
                   !model.hasPrefix("<") {
                    detectedModel = model
                }
                let msgId = (message["id"] as? String) ?? entryId

                if let contentStr = message["content"] as? String {
                    let trimmed = contentStr.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        appendOrMergeAssistant(text: trimmed, id: "\(msgId)-\(index)-t", timestamp: timestamp, into: &messages)
                    }
                } else if let blocks = message["content"] as? [[String: Any]] {
                    for (bIdx, block) in blocks.enumerated() {
                        let blockType = (block["type"] as? String)?.lowercased() ?? ""
                        if blockType == "text", let text = block["text"] as? String {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                appendOrMergeAssistant(text: trimmed, id: "\(msgId)-\(index)-t-\(bIdx)", timestamp: timestamp, into: &messages)
                            }
                        } else if blockType == "tool_use" {
                            let name = (block["name"] as? String) ?? "Tool"
                            let summary = summarizeToolInput(name: name, input: block["input"] as? [String: Any])
                            let toolId = (block["id"] as? String) ?? "\(msgId)-tool-\(bIdx)"
                            messages.append(
                                ChatMessage(id: "\(toolId)-\(index)", role: .tool, text: summary, toolName: name, timestamp: timestamp)
                            )
                        }
                    }
                }
            }
        }

        if messages.count > maxMessages {
            messages = Array(messages.suffix(maxMessages))
        }
        return (sessionId, messages, detectedModel)
    }

    // MARK: - OpenAI Codex CLI Transcript Parsing

    public static func parseCodexTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 120
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId: String? = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackISO = ISO8601DateFormatter()

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }

            let type = (json["type"] as? String)?.lowercased() ?? ""
            let payload = json["payload"] as? [String: Any]
            let payloadType = (payload?["type"] as? String)?.lowercased() ?? ""
            let timestamp: Date? = (json["timestamp"] as? String).flatMap {
                isoFormatter.date(from: $0) ?? fallbackISO.date(from: $0)
            }

            if type == "session_meta" {
                if let sid = payload?["id"] as? String, !sid.isEmpty {
                    sessionId = sid
                }
                if let model = payload?["model"] as? String, !model.isEmpty {
                    detectedModel = model
                }
                continue
            }

            if type == "turn_context" {
                if let model = payload?["model"] as? String, !model.isEmpty {
                    detectedModel = model
                }
                continue
            }

            if type == "event_msg", let payload {
                if payloadType == "user_message", let raw = payload["message"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !isNoisyCodexUserText(trimmed) {
                        appendOrDeduplicateCodexMessage(
                            id: "codex-\(index)-eu",
                            role: .user,
                            text: trimmed,
                            timestamp: timestamp,
                            into: &messages
                        )
                    }
                } else if payloadType == "agent_message", let raw = payload["message"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        appendOrDeduplicateCodexMessage(
                            id: "codex-\(index)-ea",
                            role: .assistant,
                            text: trimmed,
                            timestamp: timestamp,
                            into: &messages
                        )
                    }
                }
                continue
            }

            if type == "response_item", let payload {
                if payloadType == "message" {
                    let role = (payload["role"] as? String)?.lowercased() ?? ""
                    let text = extractCodexContentText(from: payload["content"])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }

                    if role == "user" {
                        if !isNoisyCodexUserText(text) {
                            appendOrDeduplicateCodexMessage(
                                id: "codex-\(index)-ru",
                                role: .user,
                                text: text,
                                timestamp: timestamp,
                                into: &messages
                            )
                        }
                    } else if role == "assistant" {
                        appendOrDeduplicateCodexMessage(
                            id: "codex-\(index)-ra",
                            role: .assistant,
                            text: text,
                            timestamp: timestamp,
                            into: &messages
                        )
                    }
                } else if payloadType == "function_call" || payloadType == "custom_tool_call" || payloadType == "local_shell_call" {
                    let name = (payload["name"] as? String) ?? (payloadType == "local_shell_call" ? "shell" : "Tool")
                    let summary = summarizeCodexToolCall(name: name, payload: payload)
                    let callId = (payload["call_id"] as? String) ?? "codex-tool"
                    messages.append(
                        ChatMessage(
                            id: "\(callId)-\(index)",
                            role: .tool,
                            text: summary,
                            toolName: name,
                            timestamp: timestamp
                        )
                    )
                }
            }
        }

        if messages.count > maxMessages {
            messages = Array(messages.suffix(maxMessages))
        }
        return (sessionId, messages, detectedModel)
    }

    // MARK: - Antigravity (agy) Transcript Parsing

    public static func parseAgyTranscript(
        lines: [String],
        fallbackSessionId: String? = nil,
        maxMessages: Int = 40
    ) -> (sessionId: String?, messages: [ChatMessage], model: String?) {
        var sessionId: String? = fallbackSessionId
        var detectedModel: String?
        var messages: [ChatMessage] = []

        for (index, line) in lines.enumerated() {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }

            if let sid = (json["conversation_id"] as? String) ?? (json["session_id"] as? String), !sid.isEmpty {
                sessionId = sid
            }
            if let model = (json["model"] as? String) ?? (json["modelVersion"] as? String), !model.isEmpty {
                detectedModel = model
            }

            let role = ((json["role"] as? String) ?? (json["author"] as? String) ?? (json["type"] as? String) ?? "").lowercased()
            let text = extractGenericText(from: json).trimmingCharacters(in: .whitespacesAndNewlines)
            let entryId = (json["id"] as? String) ?? "agy-\(index)"

            if role == "user" {
                if !text.isEmpty {
                    messages.append(ChatMessage(id: "\(entryId)-\(index)-u", role: .user, text: text))
                }
            } else if role == "model" || role == "assistant" || role == "response" {
                if !text.isEmpty {
                    messages.append(ChatMessage(id: "\(entryId)-\(index)-a", role: .assistant, text: text))
                }
                if let toolName = extractAgyToolName(from: json) {
                    messages.append(ChatMessage(id: "\(entryId)-\(index)-tool", role: .tool, text: toolName, toolName: toolName))
                }
            }
        }

        if messages.count > maxMessages {
            messages = Array(messages.suffix(maxMessages))
        }
        return (sessionId, messages, detectedModel)
    }

    // MARK: - Helpers

    private static func appendOrDeduplicateCodexMessage(
        id: String,
        role: ChatMessage.Role,
        text: String,
        timestamp: Date?,
        into messages: inout [ChatMessage]
    ) {
        if let last = messages.last, last.role == role, last.text == text {
            return
        }
        messages.append(ChatMessage(id: id, role: role, text: text, timestamp: timestamp))
    }

    private static func extractCodexContentText(from rawContent: Any?) -> String {
        if let str = rawContent as? String {
            return str
        }
        if let blocks = rawContent as? [[String: Any]] {
            let parts = blocks.compactMap { block -> String? in
                let blockType = (block["type"] as? String)?.lowercased() ?? ""
                if blockType == "input_text" || blockType == "output_text" || blockType == "text" {
                    return block["text"] as? String
                }
                return nil
            }
            return parts.joined(separator: "\n")
        }
        return ""
    }

    private static func isNoisyCodexUserText(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [
            "<environment_context>",
            "<user_instructions>",
            "<permissions instructions>",
            "<collaboration_mode>",
            "<instructions>",
            "<agents.md>",
            "<turn_aborted>",
            "# agents.md instructions"
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private static func summarizeCodexToolCall(name: String, payload: [String: Any]) -> String {
        if let action = payload["action"] as? [String: Any],
           let cmdArray = action["command"] as? [String], !cmdArray.isEmpty {
            let joined = cmdArray.joined(separator: " ")
            let short = joined.count > 64 ? String(joined.prefix(64)) + "…" : joined
            return "\(name): \(short)"
        }

        var argsDict: [String: Any]?
        if let dict = payload["arguments"] as? [String: Any] {
            argsDict = dict
        } else if let str = payload["arguments"] as? String,
                  let parsed = LogTailReader.parseJSONObject(str) {
            argsDict = parsed
        }

        if let argsDict {
            if let cmd = (argsDict["cmd"] as? String) ?? (argsDict["command"] as? String), !cmd.isEmpty {
                let short = cmd.count > 64 ? String(cmd.prefix(64)) + "…" : cmd
                return "\(name): \(short)"
            }
            if let cmdArray = argsDict["command"] as? [String], !cmdArray.isEmpty {
                let joined = cmdArray.joined(separator: " ")
                let short = joined.count > 64 ? String(joined.prefix(64)) + "…" : joined
                return "\(name): \(short)"
            }
            return summarizeToolInput(name: name, input: argsDict)
        }

        return name
    }

    private static func extractCodexSessionId(from url: URL) -> String? {
        // Expected filename: rollout-YYYY-MM-DDTHH-MM-SS-<uuid>.jsonl
        let stem = url.deletingPathExtension().lastPathComponent
        if stem.count >= 36 {
            let suffix = String(stem.suffix(36))
            if UUID(uuidString: suffix) != nil {
                return suffix
            }
        }
        return nil
    }

    private static func appendOrMergeAssistant(
        text: String,
        id: String,
        timestamp: Date?,
        into messages: inout [ChatMessage]
    ) {
        if let last = messages.last, last.role == .assistant, last.text == text {
            return
        }
        messages.append(ChatMessage(id: id, role: .assistant, text: text, timestamp: timestamp))
    }

    private static func extractClaudeUserText(from message: [String: Any]) -> String {
        if let str = message["content"] as? String {
            return str
        }
        if let blocks = message["content"] as? [[String: Any]] {
            let textParts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String)?.lowercased() == "text" else { return nil }
                return block["text"] as? String
            }
            return textParts.joined(separator: "\n")
        }
        return ""
    }

    private static func isNoisyClaudeLocalText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<local-command-")
            || lower.contains("<command-name>")
            || lower.contains("caveat: the messages below were generated by the user while running local commands")
    }

    private static func summarizeToolInput(name: String, input: [String: Any]?) -> String {
        guard let input else { return name }
        if let cmd = input["command"] as? String, !cmd.isEmpty {
            let short = cmd.count > 64 ? String(cmd.prefix(64)) + "…" : cmd
            return "\(name): \(short)"
        }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String), !path.isEmpty {
            let base = URL(fileURLWithPath: path).lastPathComponent
            return "\(name): \(base)"
        }
        if let pattern = input["pattern"] as? String, !pattern.isEmpty {
            return "\(name): \(pattern)"
        }
        return name
    }

    private static func extractGenericText(from json: [String: Any]) -> String {
        if let content = json["content"] as? String, !content.isEmpty {
            return content
        }
        if let text = json["text"] as? String, !text.isEmpty {
            return text
        }
        if let message = json["message"] as? [String: Any] {
            if let content = message["content"] as? String { return content }
            if let text = message["text"] as? String { return text }
        }
        if let parts = json["parts"] as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        if let blocks = json["content"] as? [[String: Any]] {
            let texts = blocks.compactMap { $0["text"] as? String }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        return ""
    }

    private static func extractAgyToolName(from json: [String: Any]) -> String? {
        if let fc = json["function_call"] as? [String: Any], let name = fc["name"] as? String {
            return name
        }
        if let calls = json["tool_calls"] as? [[String: Any]], let name = calls.first?["name"] as? String {
            return name
        }
        if let parts = json["parts"] as? [[String: Any]] {
            for part in parts {
                if let fc = (part["functionCall"] as? [String: Any]) ?? (part["function_call"] as? [String: Any]),
                   let name = fc["name"] as? String {
                    return name
                }
            }
        }
        return nil
    }

    private static func extractAgySessionId(from url: URL) -> String? {
        // Expected path: ~/.gemini/antigravity-cli/brain/<conversation-id>/.system_generated/logs/transcript.jsonl
        let components = url.pathComponents
        if let brainIndex = components.firstIndex(of: "brain"), brainIndex + 1 < components.count {
            let candidate = components[brainIndex + 1]
            if !candidate.hasPrefix(".") {
                return candidate
            }
        }
        return nil
    }

    public static func extractModelFromLaunchArgs(_ args: String) -> String? {
        let tokens = args.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--model=") {
                let value = String(token.dropFirst("--model=".count))
                return value.isEmpty ? nil : value
            }
            if (token == "--model" || token == "-m"), idx + 1 < tokens.count {
                let next = tokens[idx + 1]
                if !next.hasPrefix("-") {
                    return next
                }
            }
        }
        return nil
    }

    private static func demoHistory(for agent: AgentInstance) -> ChatSessionHistory {
        let demoModel: String
        switch agent.providerId.lowercased() {
        case "codex": demoModel = "gpt-5.3-codex"
        case "agy": demoModel = "pro"
        default: demoModel = "claude-sonnet-4-6"
        }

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
