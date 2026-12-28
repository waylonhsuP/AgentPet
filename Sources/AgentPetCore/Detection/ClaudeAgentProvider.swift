import Foundation

/// Detects running Claude Code CLI (`claude`) processes and inspects `~/.claude/projects/` JSONL logs.
public struct ClaudeAgentProvider: AgentProvider {
    public let id = "claude"
    public let displayName = "Claude Code"
    public let theme = AgentTheme.claude

    private let projectsRootURL: URL

    /// Ignored utilities that may contain "claude" in their arguments (e.g. `grep claude`).
    private static let ignoredExecutables: Set<String> = [
        "ps", "lsof", "grep", "egrep", "fgrep", "rg", "ag",
        "tail", "head", "cat", "less", "more", "awk", "sed",
        "vi", "vim", "nvim", "nano", "emacs", "code", "open",
        "sh", "zsh", "bash", "fish"
    ]

    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno"]

    public init(projectsRootURL: URL? = nil) {
        if let projectsRootURL {
            self.projectsRootURL = projectsRootURL
        } else {
            self.projectsRootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("projects", isDirectory: true)
        }
    }

    public func matches(process: ProcessEntry) -> Bool {
        // Ignore macOS GUI apps such as Claude.app (/Applications/Claude.app/Contents/MacOS/Claude).
        if process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/") {
            return false
        }

        let commBase = process.commBasename
        if Self.ignoredExecutables.contains(commBase) {
            return false
        }

        let tokens = process.argTokens
        // Ignore headless one-shot `-p` / `--print` runs (including AgentPet's own `--resume -p` calls).
        if tokens.contains("-p") || tokens.contains("--print") {
            return false
        }

        // Direct native binary invocation: `claude` or `/opt/homebrew/bin/claude`
        if commBase == "claude" {
            return true
        }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()

        if firstBase == "claude" {
            return true
        }

        // Node/Bun/Deno wrapper: `node /opt/homebrew/bin/claude ...` or `@anthropic-ai/claude-code`
        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for token in tokens.dropFirst() {
                if token.hasPrefix("-") { continue }
                let lower = token.lowercased()
                let scriptBase = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if scriptBase == "claude" || (scriptBase == "cli.js" && lower.contains("claude-code")) {
                    return true
                }
                if lower.contains("@anthropic-ai/claude-code") {
                    return true
                }
                // Stop at the first non-flag script argument so we don't match unrelated scripts
                // that merely pass a path mentioning "claude".
                break
            }
        }

        return false
    }

    public func inspectStatus(process: ProcessEntry, cwd: String?, now: Date = Date()) -> AgentStatusSnapshot {
        guard let latestLog = locateLatestProjectLog(for: cwd) else {
            return AgentStatusSnapshot(
                state: .idle,
                detail: "找不到專案紀錄（~/.claude/projects）",
                source: "claude-log",
                lastActivity: nil
            )
        }

        guard let tail = LogTailReader.readTail(of: latestLog) else {
            return AgentStatusSnapshot(
                state: .idle,
                detail: "無法讀取紀錄檔",
                source: "claude-log",
                lastActivity: nil
            )
        }

        return Self.evaluateTranscript(lines: tail.lines, mtime: tail.modificationDate, now: now)
    }

    // MARK: - Project Log Discovery

    /// Encodes a workspace path into Claude Code's project folder name format.
    public static func encodeProjectPath(_ cwd: String) -> String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        return trimmed.replacingOccurrences(of: "/", with: "-")
    }

    /// Alternative normalization where dots, underscores, and spaces are also converted to `-`.
    public static func relaxedEncodeProjectPath(_ cwd: String) -> String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : Character("-") })
    }

    public func locateLatestProjectLog(for cwd: String?) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: projectsRootURL.path) else { return nil }

        if let cwd, !cwd.isEmpty {
            let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            let paths = resolved == cwd ? [cwd] : [cwd, resolved]

            var candidates: [String] = []
            for path in paths {
                candidates.append(Self.encodeProjectPath(path))
                candidates.append(Self.relaxedEncodeProjectPath(path))
            }

            for name in candidates {
                let dir = projectsRootURL.appendingPathComponent(name, isDirectory: true)
                if let latest = newestJSONL(in: dir) {
                    return latest
                }
            }

            // Fallback: scan project directories for a case-insensitive or relaxed match.
            if let subdirs = try? fm.contentsOfDirectory(
                at: projectsRootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                let targetRelaxed = Self.relaxedEncodeProjectPath(cwd).lowercased()
                for dir in subdirs {
                    let dirName = dir.lastPathComponent.lowercased()
                    if dirName == targetRelaxed || dirName.hasSuffix(targetRelaxed) {
                        if let latest = newestJSONL(in: dir) {
                            return latest
                        }
                    }
                }
            }
        }

        return nil
    }

    private func newestJSONL(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newestURL: URL?
        var newestDate = Date.distantPast

        for url in items where url.pathExtension.lowercased() == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let mtime = values?.contentModificationDate ?? Date.distantPast
            if mtime > newestDate {
                newestDate = mtime
                newestURL = url
            }
        }

        return newestURL
    }

    // MARK: - Transcript State Evaluation

    /// Thresholds tuned for snappy real-time feel without getting stuck in `.working`.
    private static let waitingAfterTurnSeconds: TimeInterval = 30
    private static let waitingForApprovalSeconds: TimeInterval = 180

    /// Pure heuristic evaluator for Claude Code JSONL tail lines + file mtime.
    public static func evaluateTranscript(
        lines: [String],
        mtime: Date,
        now: Date = Date()
    ) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let ageText = LogTailReader.formatAge(age)

        // Inspect recent events from tail backwards, skipping pure metadata entries.
        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }
            let type = (json["type"] as? String)?.lowercased() ?? ""

            // Skip file history / non-conversational bookkeeping entries.
            if type == "file-history-snapshot" || type == "summary" || type == "queue-operation" {
                continue
            }

            // Explicit streaming progress event from Claude Code.
            if type == "progress" {
                if age < 8 {
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "執行中（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                } else if age < Self.waitingAfterTurnSeconds {
                    return AgentStatusSnapshot(
                        state: .waiting,
                        detail: "等待更新（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                } else {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已閒置（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                }
            }

            // System turn completion summary -> immediately NOT working.
            if type == "system" {
                let subtype = (json["subtype"] as? String)?.lowercased() ?? ""
                if subtype == "turn_duration" || subtype == "stop_hook_summary" || subtype == "local_command" {
                    if age < Self.waitingAfterTurnSeconds {
                        return AgentStatusSnapshot(
                            state: .waiting,
                            detail: "回合完成，等待輸入（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else {
                        return AgentStatusSnapshot(
                            state: .idle,
                            detail: "已閒置（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    }
                }
                continue
            }

            // User prompt or tool_result sent back to the model.
            if type == "user" {
                // Local slash-commands, meta entries, or Ctrl+C / Esc interrupts are NOT active work!
                if isNonWorkingUserEvent(json) {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已中斷或待機（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                }

                if age < 30 {
                    let isToolResult = containsContentType("tool_result", in: json)
                    let label = isToolResult ? "處理工具結果中" : "思考回覆中"
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "\(label)（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                } else {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已閒置（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                }
            }

            // Assistant message: inspect stop_reason and content blocks carefully.
            if type == "assistant" {
                let message = json["message"] as? [String: Any]
                let stopReason = (message?["stop_reason"] as? String)?.lowercased()
                let toolNames = extractToolUseNames(in: json)
                let hasText = containsContentType("text", in: json)
                let hasThinking = containsContentType("thinking", in: json)

                // 1. Interactive question tool -> immediately waiting for user answer.
                if toolNames.contains(where: { $0.lowercased().contains("askuser") || $0.lowercased().contains("question") }) {
                    let state: AgentState = age < Self.waitingForApprovalSeconds ? .waiting : .idle
                    return AgentStatusSnapshot(
                        state: state,
                        detail: state == .waiting ? "等待使用者回答問題（\(ageText)）" : "已閒置（\(ageText)）",
                        source: "claude-log",
                        lastActivity: mtime
                    )
                }

                // 2. Assistant requested tool_use (executing or awaiting permission approval).
                if stopReason == "tool_use" || !toolNames.isEmpty {
                    let toolLabel = toolNames.last ?? "工具"
                    if age < 6 {
                        return AgentStatusSnapshot(
                            state: .working,
                            detail: "呼叫 \(toolLabel)（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else if age < Self.waitingForApprovalSeconds {
                        return AgentStatusSnapshot(
                            state: .waiting,
                            detail: "等待確認或執行 \(toolLabel)（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else {
                        return AgentStatusSnapshot(
                            state: .idle,
                            detail: "已閒置（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    }
                }

                // 3. Completed assistant turn (`end_turn`, `max_tokens`, `stop_sequence`) -> IMMEDIATELY done working.
                if let stopReason, !stopReason.isEmpty, stopReason != "null" {
                    if age < Self.waitingAfterTurnSeconds {
                        return AgentStatusSnapshot(
                            state: .waiting,
                            detail: "等待下一步指示（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else {
                        return AgentStatusSnapshot(
                            state: .idle,
                            detail: "已閒置（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    }
                }

                // 4. Claude Code often logs the final text block with `stop_reason: null`.
                // Treat text output as working ONLY while the file is actively being written (< 3s).
                if hasText {
                    if age < 3 {
                        return AgentStatusSnapshot(
                            state: .working,
                            detail: "輸出回應中（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else if age < Self.waitingAfterTurnSeconds {
                        return AgentStatusSnapshot(
                            state: .waiting,
                            detail: "等待下一步指示（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else {
                        return AgentStatusSnapshot(
                            state: .idle,
                            detail: "已閒置（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    }
                }

                // 5. Pure thinking block without text/tool_use yet.
                if hasThinking {
                    if age < 20 {
                        return AgentStatusSnapshot(
                            state: .working,
                            detail: "深度思考中（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    } else {
                        return AgentStatusSnapshot(
                            state: .idle,
                            detail: "已閒置（\(ageText)）",
                            source: "claude-log",
                            lastActivity: mtime
                        )
                    }
                }

                // 6. Unknown assistant entry with null stop_reason.
                if age < 3 {
                    return AgentStatusSnapshot(state: .working, detail: "生成回應中（\(ageText)）", source: "claude-log", lastActivity: mtime)
                } else if age < Self.waitingAfterTurnSeconds {
                    return AgentStatusSnapshot(state: .waiting, detail: "等待輸入（\(ageText)）", source: "claude-log", lastActivity: mtime)
                } else {
                    return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "claude-log", lastActivity: mtime)
                }
            }
        }

        // Fallback purely based on file modification time.
        if age < 4 {
            return AgentStatusSnapshot(state: .working, detail: "紀錄寫入中（\(ageText)）", source: "claude-mtime", lastActivity: mtime)
        } else if age < Self.waitingAfterTurnSeconds {
            return AgentStatusSnapshot(state: .waiting, detail: "等待輸入（\(ageText)）", source: "claude-mtime", lastActivity: mtime)
        } else {
            return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "claude-mtime", lastActivity: mtime)
        }
    }

    private static func isNonWorkingUserEvent(_ json: [String: Any]) -> Bool {
        if (json["isMeta"] as? Bool) == true {
            return true
        }
        if let message = json["message"] as? [String: Any] {
            if let text = message["content"] as? String {
                return isInterruptOrLocalCommand(text)
            }
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    if let text = block["text"] as? String, isInterruptOrLocalCommand(text) {
                        return true
                    }
                    if let content = block["content"] as? String, isInterruptOrLocalCommand(content) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isInterruptOrLocalCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("request interrupted by user")
            || lower.contains("interrupted by user")
            || lower.contains("<local-command-")
            || lower.contains("<command-name>")
            || lower.contains("caveat: the messages below were generated by the user while running local commands")
    }

    private static func containsContentType(_ targetType: String, in json: [String: Any]) -> Bool {
        guard let message = json["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else {
            return false
        }
        return content.contains { ($0["type"] as? String)?.lowercased() == targetType }
    }

    private static func extractToolUseNames(in json: [String: Any]) -> [String] {
        guard let message = json["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else {
            return []
        }
        return content.compactMap { block in
            guard (block["type"] as? String)?.lowercased() == "tool_use" else { return nil }
            return (block["name"] as? String) ?? "Tool"
        }
    }
}
