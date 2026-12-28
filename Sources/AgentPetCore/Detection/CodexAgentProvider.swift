import Foundation

/// Detects running OpenAI Codex CLI (`codex`) processes and inspects `~/.codex/sessions/` JSONL logs.
public struct CodexAgentProvider: AgentProvider {
    public let id = "codex"
    public let displayName = "Codex CLI"
    public let theme = AgentTheme.codex

    private let sessionsRootURL: URL

    private static let ignoredExecutables: Set<String> = [
        "ps", "lsof", "grep", "egrep", "fgrep", "rg", "ag",
        "tail", "head", "cat", "less", "more", "awk", "sed",
        "vi", "vim", "nvim", "nano", "emacs", "code", "open",
        "sh", "zsh", "bash", "fish"
    ]

    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno"]

    private static let waitingAfterTurnSeconds: TimeInterval = 30
    private static let waitingForApprovalSeconds: TimeInterval = 180

    public init(sessionsRootURL: URL? = nil) {
        if let sessionsRootURL {
            self.sessionsRootURL = sessionsRootURL
        } else {
            self.sessionsRootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
                .appendingPathComponent("sessions", isDirectory: true)
        }
    }

    public func matches(process: ProcessEntry) -> Bool {
        if process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/") {
            return false
        }

        let commBase = process.commBasename
        if Self.ignoredExecutables.contains(commBase) {
            return false
        }

        let tokens = process.argTokens
        // Ignore headless one-shot invocations (`codex exec ...`, `-p`, `--print`, `--version`, `--help`).
        if tokens.contains("-p") || tokens.contains("--print")
            || tokens.contains("--version") || tokens.contains("--help") {
            return false
        }

        // Native binary (`codex` or vendor binary `codex-aarch64-apple-darwin` / `codex-x86_64-apple-darwin`)
        if commBase == "codex" || commBase.hasPrefix("codex-") {
            if tokens.dropFirst().first == "exec" {
                return false
            }
            return true
        }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()
        if firstBase == "codex" || firstBase.hasPrefix("codex-") {
            if tokens.dropFirst().first == "exec" {
                return false
            }
            return true
        }

        // Node/Bun/Deno wrapper: `node .../bin/codex` or `@openai/codex`
        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for idx in tokens.indices.dropFirst() {
                let token = tokens[idx]
                if token.hasPrefix("-") { continue }
                let lower = token.lowercased()
                let scriptBase = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if scriptBase == "codex" || lower.contains("@openai/codex") {
                    let nextIdx = tokens.index(after: idx)
                    if nextIdx < tokens.endIndex && tokens[nextIdx] == "exec" {
                        return false
                    }
                    return true
                }
                break
            }
        }

        return false
    }

    public func inspectStatus(process: ProcessEntry, cwd: String?, now: Date = Date()) -> AgentStatusSnapshot {
        guard let latestLog = locateLatestSessionLog(
            for: cwd,
            startedAt: process.startedAt,
            launchArgs: process.args
        ) else {
            let isFresh = process.startedAt != nil && !Self.isResumedLaunch(args: process.args)
            return AgentStatusSnapshot(
                state: .idle,
                detail: isFresh ? "新對話待機中" : "找不到紀錄（~/.codex/sessions）",
                source: "codex-log",
                lastActivity: process.startedAt
            )
        }

        guard let tail = LogTailReader.readTail(of: latestLog) else {
            return AgentStatusSnapshot(
                state: .idle,
                detail: "無法讀取紀錄檔",
                source: "codex-log",
                lastActivity: nil
            )
        }

        return Self.evaluateTranscript(lines: tail.lines, mtime: tail.modificationDate, now: now)
    }

    // MARK: - Session Discovery

    public static func isResumedLaunch(args: String) -> Bool {
        let tokens = args.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return tokens.contains { token in
            token == "resume" || token == "--resume" || token == "-r" || token == "--continue" || token == "-c"
                || token.hasPrefix("--resume=")
        }
    }

    public static func explicitResumeSessionId(args: String) -> String? {
        let tokens = args.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for (idx, token) in tokens.enumerated() {
            if token.hasPrefix("--resume=") {
                let val = String(token.dropFirst("--resume=".count))
                return val.isEmpty ? nil : val
            }
            if (token == "resume" || token == "--resume" || token == "-r"), idx + 1 < tokens.count {
                let next = tokens[idx + 1]
                if !next.hasPrefix("-") && next != "--last" {
                    return next
                }
            }
        }
        return nil
    }

    public func locateLatestSessionLog(
        for cwd: String?,
        startedAt: Date? = nil,
        launchArgs: String = ""
    ) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsRootURL.path) else { return nil }

        var candidates: [(url: URL, mtime: Date)] = []
        collectSessionJSONL(in: sessionsRootURL, depth: 0, maxDepth: 4, into: &candidates)
        guard !candidates.isEmpty else { return nil }

        let resumed = Self.isResumedLaunch(args: launchArgs)
        let explicitId = Self.explicitResumeSessionId(args: launchArgs)

        if let explicitId {
            if let exact = candidates.first(where: { $0.url.lastPathComponent.contains(explicitId) }) {
                return exact.url
            }
        }

        if !resumed, let startedAt {
            let minDate = startedAt.addingTimeInterval(-2.0)
            candidates = candidates.filter { $0.mtime >= minDate }
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.mtime > $1.mtime }

        // Match the process's cwd against the session header (`session_meta.payload.cwd` or `turn_context`).
        if let cwd, !cwd.isEmpty {
            let resolvedCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            for item in candidates.prefix(16) {
                if let headerCwd = readSessionHeaderCwd(of: item.url) {
                    let resolvedHeader = URL(fileURLWithPath: headerCwd).resolvingSymlinksInPath().path
                    if headerCwd == cwd || resolvedHeader == resolvedCwd {
                        return item.url
                    }
                }
            }
        }

        return candidates.first?.url
    }

    private func collectSessionJSONL(
        in directory: URL,
        depth: Int,
        maxDepth: Int,
        into results: inout [(url: URL, mtime: Date)]
    ) {
        guard depth <= maxDepth else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for url in items {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
            if values?.isDirectory == true {
                collectSessionJSONL(in: url, depth: depth + 1, maxDepth: maxDepth, into: &results)
            } else if values?.isRegularFile == true && url.pathExtension.lowercased() == "jsonl" {
                let mtime = values?.contentModificationDate ?? Date.distantPast
                results.append((url: url, mtime: mtime))
            }
        }
    }

    private func readSessionHeaderCwd(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8_192), !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)

        for line in text.split(whereSeparator: \.isNewline).prefix(6) {
            guard let json = LogTailReader.parseJSONObject(String(line)) else { continue }
            if let payload = json["payload"] as? [String: Any],
               let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                return cwd
            }
            if let cwd = json["cwd"] as? String, !cwd.isEmpty {
                return cwd
            }
        }
        return nil
    }

    // MARK: - Transcript State Evaluation

    /// Pure heuristic evaluator for Codex CLI `rollout-*.jsonl` tail lines + file mtime.
    public static func evaluateTranscript(
        lines: [String],
        mtime: Date,
        now: Date = Date()
    ) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let ageText = LogTailReader.formatAge(age)

        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let type = (json["type"] as? String)?.lowercased() ?? ""
            let payload = json["payload"] as? [String: Any]
            let payloadType = (payload?["type"] as? String)?.lowercased() ?? ""

            if type == "session_meta" || type == "turn_context" {
                continue
            }

            // 1. Codex `event_msg` lifecycle events.
            if type == "event_msg" {
                if payloadType == "turn_aborted" || payloadType == "interrupted" {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已中斷或待機（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "task_complete" || payloadType == "turn_complete" {
                    let state: AgentState = age < Self.waitingAfterTurnSeconds ? .waiting : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .waiting ? "回合完成，等待輸入（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType.contains("approval") {
                    let state: AgentState = age < Self.waitingForApprovalSeconds ? .waiting : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .waiting ? "等待確認指令（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "task_started" || payloadType == "user_message" {
                    let state: AgentState = age < 30 ? .working : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .working ? "思考回覆中（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "agent_reasoning" {
                    let state: AgentState = age < 20 ? .working : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .working ? "深度思考中（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "agent_message" {
                    if age < 3 {
                        return AgentStatusSnapshot(state: .working, detail: "輸出回應中（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    } else if age < Self.waitingAfterTurnSeconds {
                        return AgentStatusSnapshot(state: .waiting, detail: "等待下一步指示（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    } else {
                        return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    }
                }
                continue
            }

            // 2. Codex `response_item` events.
            if type == "response_item", let payload {
                if payloadType == "function_call" || payloadType == "custom_tool_call" || payloadType == "local_shell_call" {
                    let toolName = (payload["name"] as? String) ?? "shell"
                    if age < 6 {
                        return AgentStatusSnapshot(state: .working, detail: "呼叫 \(toolName)（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    } else if age < Self.waitingForApprovalSeconds {
                        return AgentStatusSnapshot(state: .waiting, detail: "等待確認或執行 \(toolName)（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    } else {
                        return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "codex-log", lastActivity: mtime)
                    }
                }

                if payloadType == "function_call_output" || payloadType == "custom_tool_call_output" {
                    let state: AgentState = age < 30 ? .working : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .working ? "處理工具結果中（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "reasoning" {
                    let state: AgentState = age < 20 ? .working : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .working ? "思考中（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "codex-log",
                        lastActivity: mtime
                    )
                }

                if payloadType == "message" {
                    let role = (payload["role"] as? String)?.lowercased() ?? ""
                    if role == "user" {
                        let state: AgentState = age < 30 ? .working : .idle
                        return AgentStatusSnapshot(
                            state: state,
                            detail: state == .working ? "思考回覆中（\(ageText)）" : "已閒置（\(ageText)）",
                            source: "codex-log",
                            lastActivity: mtime
                        )
                    } else if role == "assistant" {
                        if age < 3 {
                            return AgentStatusSnapshot(state: .working, detail: "輸出回應中（\(ageText)）", source: "codex-log", lastActivity: mtime)
                        } else if age < Self.waitingAfterTurnSeconds {
                            return AgentStatusSnapshot(state: .waiting, detail: "等待下一步指示（\(ageText)）", source: "codex-log", lastActivity: mtime)
                        } else {
                            return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "codex-log", lastActivity: mtime)
                        }
                    }
                }
            }
        }

        // Fallback purely based on mtime.
        if age < 4 {
            return AgentStatusSnapshot(state: .working, detail: "紀錄更新中（\(ageText)）", source: "codex-mtime", lastActivity: mtime)
        } else if age < Self.waitingAfterTurnSeconds {
            return AgentStatusSnapshot(state: .waiting, detail: "等待輸入（\(ageText)）", source: "codex-mtime", lastActivity: mtime)
        } else {
            return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "codex-mtime", lastActivity: mtime)
        }
    }
}
