import Foundation

/// Detects running Claude Code CLI (`claude`) processes and inspects `~/.claude/projects/` JSONL logs.
public struct ClaudeAgentProvider: AgentProvider {
    public let id = "claude"
    public let displayName = "Claude Code"
    public let theme = AgentTheme.claude

    private let projectsRootURL: URL
    private let hookRegistry: HookSessionRegistry
    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno"]

    public init(projectsRootURL: URL? = nil, hookRegistry: HookSessionRegistry = .shared) {
        self.projectsRootURL = projectsRootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects", isDirectory: true)
        self.hookRegistry = hookRegistry
    }

    public func matches(process: ProcessEntry) -> Bool {
        if process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/") { return false }
        let commBase = process.commBasename
        if LogTailReader.ignoredExecutables.contains(commBase) { return false }
        let tokens = process.argTokens
        if tokens.contains("-p") || tokens.contains("--print") { return false }
        if commBase == "claude" { return true }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()
        if firstBase == "claude" { return true }

        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for token in tokens.dropFirst() where !token.hasPrefix("-") {
                let lower = token.lowercased()
                let scriptBase = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                return scriptBase == "claude"
                    || (scriptBase == "cli.js" && lower.contains("claude-code"))
                    || lower.contains("@anthropic-ai/claude-code")
            }
        }
        return false
    }

    public func inspectStatus(process: ProcessEntry, cwd: String?, now: Date = Date()) -> AgentStatusSnapshot {
        LogTailReader.inspectLogStatus(
            latestLog: locateLatestProjectLog(for: cwd, startedAt: process.startedAt, launchArgs: process.args, pid: process.pid),
            process: process,
            isResumed: Self.isResumedLaunch(args: process.args),
            missingDetail: "找不到專案紀錄（~/.claude/projects）",
            unreadableDetail: "無法讀取紀錄檔",
            source: "claude-log",
            evaluate: { Self.evaluateTranscript(lines: $0, mtime: $1, now: now) }
        )
    }

    // MARK: - Project Log Discovery

    public static func encodeProjectPath(_ cwd: String) -> String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        return trimmed.replacingOccurrences(of: "/", with: "-")
    }

    public static func relaxedEncodeProjectPath(_ cwd: String) -> String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : Character("-") })
    }

    public static func isResumedLaunch(args: String) -> Bool {
        let resumeFlags: Set<String> = ["--resume", "-r", "--continue", "-c"]
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        return tokens.contains { token in
            resumeFlags.contains(token) || token.hasPrefix("--resume=")
        }
    }

    public static func explicitBoundSessionId(args: String) -> String? {
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--session-id=") {
                let value = String(token.dropFirst("--session-id=".count))
                return value.isEmpty ? nil : value
            }
            if token == "--session-id", idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") {
                return tokens[idx + 1]
            }
        }
        return nil
    }

    public static func explicitResumeSessionId(args: String) -> String? {
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--resume=") {
                let value = String(token.dropFirst("--resume=".count))
                return value.isEmpty ? nil : value
            }
            if (token == "--resume" || token == "-r"), idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") {
                return tokens[idx + 1]
            }
        }
        return nil
    }

    public static func explicitSessionId(args: String) -> String? {
        explicitBoundSessionId(args: args) ?? explicitResumeSessionId(args: args)
    }

    public func locateLatestProjectLog(
        for cwd: String?,
        startedAt: Date? = nil,
        launchArgs: String = "",
        pid: Int32? = nil
    ) -> URL? {
        let fm = FileManager.default
        let boundSessionId = Self.explicitBoundSessionId(args: launchArgs)
        let explicitResumeId = Self.explicitResumeSessionId(args: launchArgs)

        // 0. Prefer exact transcript_path reported atomically by Claude Code lifecycle hooks.
        //    When `--session-id` is explicitly bound, disallow CWD-level fallback to prevent cross-agent mixups.
        if let hookURL = hookRegistry.resolveTranscriptURL(
            providerId: "claude",
            pid: pid,
            explicitSessionId: boundSessionId ?? explicitResumeId,
            cwd: cwd,
            allowCwdFallback: boundSessionId == nil && explicitResumeId == nil
        ) {
            return hookURL
        }

        guard fm.fileExists(atPath: projectsRootURL.path), let cwd, !cwd.isEmpty else { return nil }

        let projectDirs = candidateProjectDirectories(for: cwd)

        // Strict exact binding when launched with `--session-id`: never fall back to another
        // session's transcript (e.g. a manager agent running concurrently in the same directory).
        if let boundSessionId {
            for dir in projectDirs {
                let exactURL = dir.appendingPathComponent("\(boundSessionId).jsonl")
                if fm.fileExists(atPath: exactURL.path) { return exactURL }
            }
            return nil
        }

        if let explicitResumeId {
            for dir in projectDirs {
                let exactURL = dir.appendingPathComponent("\(explicitResumeId).jsonl")
                if fm.fileExists(atPath: exactURL.path) { return exactURL }
            }
            if UUID(uuidString: explicitResumeId) != nil {
                return nil
            }
        }

        let isResumed = Self.isResumedLaunch(args: launchArgs)
        let minModDate: Date? = isResumed ? nil : startedAt?.addingTimeInterval(-2.0)
        let minCreationDate: Date? = isResumed ? nil : startedAt?.addingTimeInterval(-5.0)

        for dir in projectDirs {
            let files = LogTailReader.collectFiles(in: dir, maxDepth: 0) { $0.pathExtension.lowercased() == "jsonl" }
                .filter { file in
                    if let minModDate, file.mtime < minModDate { return false }
                    if let minCreationDate, let created = file.creationDate, created < minCreationDate { return false }
                    return true
                }
            if let newest = files.max(by: { $0.mtime < $1.mtime }) {
                return newest.url
            }
        }
        return nil
    }

    func candidateProjectDirectories(for cwd: String) -> [URL] {
        let fm = FileManager.default
        let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        var dirs: [URL] = []
        var seen = Set<String>()

        for path in (resolved == cwd ? [cwd] : [cwd, resolved]) {
            for name in [Self.encodeProjectPath(path), Self.relaxedEncodeProjectPath(path)] {
                let dir = projectsRootURL.appendingPathComponent(name, isDirectory: true)
                if seen.insert(dir.path).inserted, fm.fileExists(atPath: dir.path) { dirs.append(dir) }
            }
        }

        if let subdirs = try? fm.contentsOfDirectory(at: projectsRootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            let target = Self.relaxedEncodeProjectPath(cwd).lowercased()
            for dir in subdirs {
                let name = dir.lastPathComponent.lowercased()
                if (name == target || name.hasSuffix(target)), seen.insert(dir.path).inserted { dirs.append(dir) }
            }
        }
        return dirs
    }

    // MARK: - Transcript State Evaluation

    public static func evaluateTranscript(lines: [String], mtime: Date, now: Date = Date()) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let waitTurn = LogTailReader.waitingAfterTurnSeconds
        let waitApproval = LogTailReader.waitingForApprovalSeconds
        func timed(_ w: TimeInterval = 0, _ wText: String = "", _ wt: TimeInterval = 0, _ wtText: String = "", src: String = "claude-log") -> AgentStatusSnapshot {
            LogTailReader.timedSnapshot(age: age, mtime: mtime, source: src, workingWindow: w, workingDetail: wText, waitingWindow: wt, waitingDetail: wtText)
        }

        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let type = (json["type"] as? String)?.lowercased() ?? ""
            if type == "file-history-snapshot" || type == "summary" || type == "queue-operation" { continue }

            if type == "progress" { return timed(8, "執行中", waitTurn, "等待更新") }

            if type == "system" {
                let sub = (json["subtype"] as? String)?.lowercased() ?? ""
                if sub == "turn_duration" || sub == "stop_hook_summary" || sub == "local_command" {
                    return timed(0, "", waitTurn, "回合完成，等待輸入")
                }
                continue
            }

            if type == "user" {
                if isNonWorkingUserEvent(json) {
                    return AgentStatusSnapshot(state: .idle, detail: "已中斷或待機（\(LogTailReader.formatAge(age))）", source: "claude-log", lastActivity: mtime)
                }
                let label = containsContentType("tool_result", in: json) ? "處理工具結果中" : "思考回覆中"
                return timed(30, label)
            }

            if type == "assistant" {
                let message = json["message"] as? [String: Any]
                let stopReason = (message?["stop_reason"] as? String)?.lowercased()
                let toolNames = extractToolUseNames(in: json)

                if toolNames.contains(where: { $0.lowercased().contains("askuser") || $0.lowercased().contains("question") }) {
                    return timed(0, "", waitApproval, "等待使用者回答問題")
                }
                if stopReason == "tool_use" || !toolNames.isEmpty {
                    let tool = toolNames.last ?? "工具"
                    return timed(6, "呼叫 \(tool)", waitApproval, "等待確認或執行 \(tool)")
                }
                if let stopReason, !stopReason.isEmpty, stopReason != "null" {
                    return timed(0, "", waitTurn, "等待下一步指示")
                }
                if containsContentType("text", in: json) { return timed(3, "輸出回應中", waitTurn, "等待下一步指示") }
                if containsContentType("thinking", in: json) { return timed(20, "深度思考中") }
                return timed(3, "生成回應中", waitTurn, "等待輸入")
            }
        }

        return timed(4, "紀錄寫入中", waitTurn, "等待輸入", src: "claude-mtime")
    }

    private static func isNonWorkingUserEvent(_ json: [String: Any]) -> Bool {
        if (json["isMeta"] as? Bool) == true { return true }
        guard let message = json["message"] as? [String: Any] else { return false }
        if let text = message["content"] as? String { return isInterruptOrLocalCommand(text) }
        if let blocks = message["content"] as? [[String: Any]] {
            return blocks.contains {
                ($0["text"] as? String).map(isInterruptOrLocalCommand) == true
                    || ($0["content"] as? String).map(isInterruptOrLocalCommand) == true
            }
        }
        return false
    }

    private static func isInterruptOrLocalCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("interrupted by user")
            || lower.contains("<local-command-")
            || lower.contains("<command-name>")
            || lower.contains("caveat: the messages below were generated by the user while running local commands")
    }

    private static func containsContentType(_ targetType: String, in json: [String: Any]) -> Bool {
        ((json["message"] as? [String: Any])?["content"] as? [[String: Any]])?
            .contains { ($0["type"] as? String)?.lowercased() == targetType } ?? false
    }

    private static func extractToolUseNames(in json: [String: Any]) -> [String] {
        (((json["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []).compactMap {
            ($0["type"] as? String)?.lowercased() == "tool_use" ? (($0["name"] as? String) ?? "Tool") : nil
        }
    }
}
