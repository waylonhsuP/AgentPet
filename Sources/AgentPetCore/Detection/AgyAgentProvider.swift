import Foundation

/// Detects running Antigravity CLI (`agy`) processes and inspects `~/.gemini/antigravity-cli/brain/` transcripts.
public struct AgyAgentProvider: AgentProvider {
    public let id = "agy"
    public let displayName = "Antigravity (agy)"
    public let theme = AgentTheme.agy

    private let brainRootURL: URL
    private let hookRegistry: HookSessionRegistry
    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno", "python", "python3"]

    public init(brainRootURL: URL? = nil, hookRegistry: HookSessionRegistry = .shared) {
        self.brainRootURL = brainRootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        self.hookRegistry = hookRegistry
    }

    public func matches(process: ProcessEntry) -> Bool {
        let commBase = process.commBasename
        if (process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/"))
            && commBase != "agy" && commBase != "antigravity-cli" { return false }
        if LogTailReader.ignoredExecutables.contains(commBase) { return false }

        let tokens = process.argTokens
        if tokens.contains("-p") || tokens.contains("--print") { return false }

        let ignoredSubcommands: Set<String> = ["acp"]
        if commBase == "agy" || commBase == "antigravity-cli" {
            guard let sub = tokens.dropFirst().first else { return true }
            return !ignoredSubcommands.contains(sub)
        }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()
        if firstBase == "agy" || firstBase == "antigravity-cli" {
            guard let sub = tokens.dropFirst().first else { return true }
            return !ignoredSubcommands.contains(sub)
        }

        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for idx in tokens.indices.dropFirst() where !tokens[idx].hasPrefix("-") {
                let scriptBase = URL(fileURLWithPath: tokens[idx]).lastPathComponent.lowercased()
                if scriptBase == "agy" || scriptBase == "antigravity-cli" {
                    let nextIdx = tokens.index(after: idx)
                    return nextIdx >= tokens.endIndex || !ignoredSubcommands.contains(tokens[nextIdx])
                }
                break
            }
        }
        return false
    }

    public func inspectStatus(process: ProcessEntry, cwd: String?, now: Date = Date()) -> AgentStatusSnapshot {
        LogTailReader.inspectLogStatus(
            latestLog: locateLatestTranscript(for: cwd, startedAt: process.startedAt, launchArgs: process.args, pid: process.pid),
            process: process,
            isResumed: ClaudeAgentProvider.isResumedLaunch(args: process.args),
            missingDetail: "找不到紀錄（~/.gemini/antigravity-cli/brain）",
            unreadableDetail: "無法讀取 transcript",
            source: "agy-log",
            evaluate: { Self.evaluateTranscript(lines: $0, mtime: $1, now: now) }
        )
    }

    // MARK: - Brain Transcript Discovery

    public func locateLatestTranscript(
        for cwd: String?,
        startedAt: Date? = nil,
        launchArgs: String = "",
        pid: Int32? = nil
    ) -> URL? {
        let explicitId = ClaudeAgentProvider.explicitResumeSessionId(args: launchArgs)
        if let hookURL = hookRegistry.resolveTranscriptURL(
            providerId: "agy",
            pid: pid,
            explicitSessionId: explicitId,
            cwd: cwd,
            allowCwdFallback: explicitId == nil
        ) {
            return hookURL
        }

        guard FileManager.default.fileExists(atPath: brainRootURL.path) else { return nil }
        let all = LogTailReader.collectFiles(in: brainRootURL, maxDepth: 4, includeHidden: true) { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".jsonl") || lower.contains("transcript") || lower.hasSuffix(".log")
        }
        let jsonl = all.filter { $0.url.lastPathComponent.lowercased().hasSuffix(".jsonl") }
        var candidates = jsonl.isEmpty ? all : jsonl

        if let explicitId {
            let matching = candidates
                .filter { $0.url.pathComponents.contains(explicitId) || $0.url.lastPathComponent.contains(explicitId) }
                .max(by: { $0.mtime < $1.mtime })
            if let matching { return matching.url }
        }

        if !ClaudeAgentProvider.isResumedLaunch(args: launchArgs), let startedAt {
            let minDate = startedAt.addingTimeInterval(-2.0)
            let minCreationDate = startedAt.addingTimeInterval(-5.0)
            candidates = candidates.filter { file in
                guard file.mtime >= minDate else { return false }
                if let created = file.creationDate, created < minCreationDate { return false }
                return true
            }
        }
        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.mtime > $1.mtime }

        if let cwd, !cwd.isEmpty {
            let folderName = URL(fileURLWithPath: cwd).lastPathComponent
            for item in candidates.prefix(8) {
                if let tail = LogTailReader.readTail(of: item.url, maxBytes: 16_384) {
                    let joined = tail.lines.joined(separator: "\n")
                    if joined.contains(cwd) || (!folderName.isEmpty && joined.contains(folderName)) {
                        return item.url
                    }
                }
            }
        }
        return candidates.first?.url
    }

    // MARK: - Transcript State Evaluation

    /// Explicit Antigravity transcript event types that represent an approval or question prompt.
    public static let explicitWaitingEventTypes: Set<String> = [
        "ask_question",
        "ask_user_question",
        "approval",
        "approval_request",
        "permission_request",
        "request_permission"
    ]

    public static func evaluateTranscript(lines: [String], mtime: Date, now: Date = Date()) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let waitTurn = LogTailReader.waitingAfterTurnSeconds
        let waitApproval = LogTailReader.waitingForApprovalSeconds
        func timed(_ w: TimeInterval = 0, _ wText: String = "", _ wt: TimeInterval = 0, _ wtText: String = "", src: String = "agy-log") -> AgentStatusSnapshot {
            LogTailReader.timedSnapshot(age: age, mtime: mtime, source: src, workingWindow: w, workingDetail: wText, waitingWindow: wt, waitingDetail: wtText)
        }

        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let role = stringValue(in: json, keys: ["role", "author", "sender"]).lowercased()
            let type = stringValue(in: json, keys: ["type", "event", "kind"]).lowercased()
            let stateHint = stringValue(in: json, keys: ["state", "status"]).lowercased()
            let finishReason = stringValue(in: json, keys: ["finish_reason", "stop_reason"]).lowercased()

            if ["idle", "completed", "done"].contains(stateHint) || ["turn_complete", "turn_end", "idle"].contains(type) {
                let allowWaiting = stateHint != "idle" && type != "idle"
                return timed(0, "", allowWaiting ? waitTurn : 0, "回合完成，等待輸入")
            }

            if ["waiting_for_input", "waiting"].contains(stateHint)
                || Self.explicitWaitingEventTypes.contains(type)
                || (json["request_feedback"] as? Bool) == true || (json["requestFeedback"] as? Bool) == true {
                return timed(0, "", waitApproval, "等待確認或回覆")
            }

            if ["running", "working"].contains(stateHint) || type == "progress" || type == "thinking" {
                return timed(12, "思考與執行中")
            }

            if hasStructuredToolCall(in: json) && role != "tool"
                && !["tool_result", "tool_response", "function_response"].contains(type) {
                return timed(6, "執行工具中", waitApproval, "等待工具確認或回傳")
            }

            if ["user", "tool"].contains(role) || ["user", "tool_result", "tool_response", "function_response"].contains(type) {
                let label = (role == "tool" || type.contains("tool") || type.contains("function")) ? "處理工具結果中" : "思考回覆中"
                return timed(30, label)
            }

            if ["model", "assistant"].contains(role) || ["assistant", "model", "response"].contains(type) {
                let ended = ["stop", "end_turn", "max_tokens"].contains(finishReason)
                return timed(ended ? 0 : 2.5, "輸出回應中", waitTurn, "等待下一步指示")
            }
        }

        return timed(4, "紀錄更新中", waitTurn, "等待輸入", src: "agy-mtime")
    }

    private static func stringValue(in json: [String: Any], keys: [String]) -> String {
        keys.lazy.compactMap { json[$0] as? String }.first { !$0.isEmpty } ?? ""
    }

    private static func hasStructuredToolCall(in json: [String: Any]) -> Bool {
        if let calls = json["tool_calls"] as? [Any], !calls.isEmpty { return true }
        if json["function_call"] is [String: Any] || json["tool_use"] is [String: Any] { return true }
        let toolTypes: Set<String> = ["tool_use", "tool_call", "function_call"]
        let blocks = ((json["parts"] as? [[String: Any]]) ?? []) + ((json["content"] as? [[String: Any]]) ?? [])
        return blocks.contains {
            $0["functionCall"] != nil || $0["function_call"] != nil
                || (($0["type"] as? String).map { toolTypes.contains($0.lowercased()) } ?? false)
        }
    }
}
