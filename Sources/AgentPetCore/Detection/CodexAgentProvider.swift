import Foundation

/// Detects running OpenAI Codex CLI (`codex`) processes and inspects `~/.codex/sessions/` JSONL logs.
public struct CodexAgentProvider: AgentProvider {
    public let id = "codex"
    public let displayName = "Codex CLI"
    public let theme = AgentTheme.codex

    private let sessionsRootURL: URL
    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno"]

    public init(sessionsRootURL: URL? = nil) {
        self.sessionsRootURL = sessionsRootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
    }

    public func matches(process: ProcessEntry) -> Bool {
        if process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/") { return false }
        let commBase = process.commBasename
        if LogTailReader.ignoredExecutables.contains(commBase) { return false }
        let tokens = process.argTokens
        let ignoredFlags: Set<String> = ["-p", "--print", "--version", "--help"]
        if tokens.contains(where: ignoredFlags.contains) { return false }

        let ignoredSubcommands: Set<String> = ["exec", "app-server"]
        if commBase == "codex" || commBase.hasPrefix("codex-") {
            guard let sub = tokens.dropFirst().first else { return true }
            return !ignoredSubcommands.contains(sub)
        }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()
        if firstBase == "codex" || firstBase.hasPrefix("codex-") {
            guard let sub = tokens.dropFirst().first else { return true }
            return !ignoredSubcommands.contains(sub)
        }

        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for idx in tokens.indices.dropFirst() where !tokens[idx].hasPrefix("-") {
                let token = tokens[idx]
                let scriptBase = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if scriptBase == "codex" || token.lowercased().contains("@openai/codex") {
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
            latestLog: locateLatestSessionLog(for: cwd, startedAt: process.startedAt, launchArgs: process.args),
            process: process,
            isResumed: Self.isResumedLaunch(args: process.args),
            missingDetail: "找不到紀錄（~/.codex/sessions）",
            unreadableDetail: "無法讀取紀錄檔",
            source: "codex-log",
            evaluate: { Self.evaluateTranscript(lines: $0, mtime: $1, now: now) }
        )
    }

    // MARK: - Session Discovery

    public static func isResumedLaunch(args: String) -> Bool {
        let resumeFlags: Set<String> = ["resume", "--resume", "-r", "--continue", "-c"]
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        return tokens.contains { token in
            resumeFlags.contains(token) || token.hasPrefix("--resume=")
        }
    }

    public static func explicitResumeSessionId(args: String) -> String? {
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--resume=") {
                let val = String(token.dropFirst("--resume=".count))
                return val.isEmpty ? nil : val
            }
            if (token == "resume" || token == "--resume" || token == "-r"), idx + 1 < tokens.count {
                let next = tokens[idx + 1]
                if !next.hasPrefix("-") && next != "--last" { return next }
            }
        }
        return nil
    }

    public func locateLatestSessionLog(for cwd: String?, startedAt: Date? = nil, launchArgs: String = "") -> URL? {
        guard FileManager.default.fileExists(atPath: sessionsRootURL.path) else { return nil }
        var candidates = LogTailReader.collectFiles(in: sessionsRootURL, maxDepth: 4) { $0.pathExtension.lowercased() == "jsonl" }
        guard !candidates.isEmpty else { return nil }

        if let explicitId = Self.explicitResumeSessionId(args: launchArgs),
           let exact = candidates.first(where: { $0.url.lastPathComponent.contains(explicitId) }) {
            return exact.url
        }

        if !Self.isResumedLaunch(args: launchArgs), let startedAt {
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
            let resolvedCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            for item in candidates.prefix(16) {
                if let headerCwd = readSessionHeaderCwd(of: item.url),
                   headerCwd == cwd || URL(fileURLWithPath: headerCwd).resolvingSymlinksInPath().path == resolvedCwd {
                    return item.url
                }
            }
        }
        return candidates.first?.url
    }

    private func readSessionHeaderCwd(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8_192), !data.isEmpty else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).prefix(6) {
            guard let json = LogTailReader.parseJSONObject(String(line)) else { continue }
            if let cwd = (json["payload"] as? [String: Any])?["cwd"] as? String, !cwd.isEmpty { return cwd }
            if let cwd = json["cwd"] as? String, !cwd.isEmpty { return cwd }
        }
        return nil
    }

    // MARK: - Transcript State Evaluation

    public static func evaluateTranscript(lines: [String], mtime: Date, now: Date = Date()) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let waitTurn = LogTailReader.waitingAfterTurnSeconds
        let waitApproval = LogTailReader.waitingForApprovalSeconds
        func timed(_ w: TimeInterval = 0, _ wText: String = "", _ wt: TimeInterval = 0, _ wtText: String = "", src: String = "codex-log") -> AgentStatusSnapshot {
            LogTailReader.timedSnapshot(age: age, mtime: mtime, source: src, workingWindow: w, workingDetail: wText, waitingWindow: wt, waitingDetail: wtText)
        }

        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let type = (json["type"] as? String)?.lowercased() ?? ""
            let payload = json["payload"] as? [String: Any]
            let payloadType = (payload?["type"] as? String)?.lowercased() ?? ""
            if type == "session_meta" || type == "turn_context" { continue }

            if type == "event_msg" {
                switch payloadType {
                case "turn_aborted", "interrupted":
                    return AgentStatusSnapshot(state: .idle, detail: "已中斷或待機（\(LogTailReader.formatAge(age))）", source: "codex-log", lastActivity: mtime)
                case "task_complete", "turn_complete":
                    return timed(0, "", waitTurn, "回合完成，等待輸入")
                case _ where payloadType.contains("approval"):
                    return timed(0, "", waitApproval, "等待確認指令")
                case "task_started", "user_message":
                    return timed(30, "思考回覆中")
                case "agent_reasoning":
                    return timed(20, "深度思考中")
                case "agent_message":
                    return timed(3, "輸出回應中", waitTurn, "等待下一步指示")
                default:
                    continue
                }
            }

            if type == "response_item", let payload {
                switch payloadType {
                case "function_call", "custom_tool_call", "local_shell_call":
                    let tool = (payload["name"] as? String) ?? "shell"
                    return timed(6, "呼叫 \(tool)", waitApproval, "等待確認或執行 \(tool)")
                case "function_call_output", "custom_tool_call_output":
                    return timed(30, "處理工具結果中")
                case "reasoning":
                    return timed(20, "思考中")
                case "message":
                    let role = (payload["role"] as? String)?.lowercased() ?? ""
                    if role == "user" { return timed(30, "思考回覆中") }
                    if role == "assistant" { return timed(3, "輸出回應中", waitTurn, "等待下一步指示") }
                default:
                    break
                }
            }
        }

        return timed(4, "紀錄更新中", waitTurn, "等待輸入", src: "codex-mtime")
    }
}
