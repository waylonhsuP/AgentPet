import Foundation

/// Detects running Antigravity CLI (`agy`) processes and inspects `~/.gemini/antigravity-cli/brain/` transcripts.
public struct AgyAgentProvider: AgentProvider {
    public let id = "agy"
    public let displayName = "Antigravity (agy)"
    public let theme = AgentTheme.agy

    private let brainRootURL: URL

    private static let ignoredExecutables: Set<String> = [
        "ps", "lsof", "grep", "egrep", "fgrep", "rg", "ag",
        "tail", "head", "cat", "less", "more", "awk", "sed",
        "vi", "vim", "nvim", "nano", "emacs", "code", "open",
        "sh", "zsh", "bash", "fish"
    ]

    private static let scriptRuntimes: Set<String> = ["node", "bun", "deno", "python", "python3"]

    private static let waitingAfterTurnSeconds: TimeInterval = 30
    private static let waitingForApprovalSeconds: TimeInterval = 180

    public init(brainRootURL: URL? = nil) {
        if let brainRootURL {
            self.brainRootURL = brainRootURL
        } else {
            self.brainRootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("antigravity-cli", isDirectory: true)
                .appendingPathComponent("brain", isDirectory: true)
        }
    }

    public func matches(process: ProcessEntry) -> Bool {
        if process.comm.contains(".app/Contents/") || process.args.contains(".app/Contents/") {
            // Allow an embedded `agy` CLI binary if explicitly invoked, but exclude GUI Electron helpers.
            let base = process.commBasename
            if base != "agy" && base != "antigravity-cli" {
                return false
            }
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

        if commBase == "agy" || commBase == "antigravity-cli" {
            return true
        }

        guard let firstToken = tokens.first else { return false }
        let firstBase = URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()

        if firstBase == "agy" || firstBase == "antigravity-cli" {
            return true
        }

        // Script runtime invoking agy (e.g. `node .../bin/agy`)
        if Self.scriptRuntimes.contains(commBase) || Self.scriptRuntimes.contains(firstBase) {
            for token in tokens.dropFirst() {
                if token.hasPrefix("-") { continue }
                let scriptBase = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if scriptBase == "agy" || scriptBase == "antigravity-cli" {
                    return true
                }
                break
            }
        }

        return false
    }

    public func inspectStatus(process: ProcessEntry, cwd: String?, now: Date = Date()) -> AgentStatusSnapshot {
        guard let latestTranscript = locateLatestTranscript(
            for: cwd,
            startedAt: process.startedAt,
            launchArgs: process.args
        ) else {
            let isFresh = process.startedAt != nil && !ClaudeAgentProvider.isResumedLaunch(args: process.args)
            return AgentStatusSnapshot(
                state: .idle,
                detail: isFresh ? "新對話待機中" : "找不到紀錄（~/.gemini/antigravity-cli/brain）",
                source: "agy-log",
                lastActivity: process.startedAt
            )
        }

        guard let tail = LogTailReader.readTail(of: latestTranscript) else {
            return AgentStatusSnapshot(
                state: .idle,
                detail: "無法讀取 transcript",
                source: "agy-log",
                lastActivity: nil
            )
        }

        return Self.evaluateTranscript(lines: tail.lines, mtime: tail.modificationDate, now: now)
    }

    // MARK: - Brain Transcript Discovery

    public func locateLatestTranscript(
        for cwd: String?,
        startedAt: Date? = nil,
        launchArgs: String = ""
    ) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: brainRootURL.path) else { return nil }

        // Collect candidate transcript files up to 4 directory levels deep.
        var jsonlCandidates: [(url: URL, mtime: Date)] = []
        var fallbackLogCandidates: [(url: URL, mtime: Date)] = []
        collectTranscriptFiles(
            in: brainRootURL,
            depth: 0,
            maxDepth: 4,
            jsonlResults: &jsonlCandidates,
            logResults: &fallbackLogCandidates
        )

        // Prefer structured `.jsonl` transcripts over generic `.log` files so background
        // heartbeat/debug logs do not keep the agent stuck in `.working`.
        var candidates = jsonlCandidates.isEmpty ? fallbackLogCandidates : jsonlCandidates
        if !ClaudeAgentProvider.isResumedLaunch(args: launchArgs), let startedAt {
            let minDate = startedAt.addingTimeInterval(-2.0)
            candidates = candidates.filter { $0.mtime >= minDate }
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.mtime > $1.mtime }

        // If a cwd is available, prefer the most recent transcript that references this cwd/folder
        // among the top 8 recently updated transcripts.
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

    private func collectTranscriptFiles(
        in directory: URL,
        depth: Int,
        maxDepth: Int,
        jsonlResults: inout [(url: URL, mtime: Date)],
        logResults: inout [(url: URL, mtime: Date)]
    ) {
        guard depth <= maxDepth else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
            options: [] // Do NOT skip hidden directories because `.system_generated/logs/transcript.jsonl` is hidden.
        ) else {
            return
        }

        for url in items {
            let name = url.lastPathComponent
            if name == "." || name == ".." { continue }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
            if values?.isDirectory == true {
                collectTranscriptFiles(
                    in: url,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    jsonlResults: &jsonlResults,
                    logResults: &logResults
                )
            } else if values?.isRegularFile == true {
                let lower = name.lowercased()
                let mtime = values?.contentModificationDate ?? Date.distantPast
                if lower.hasSuffix(".jsonl") {
                    jsonlResults.append((url: url, mtime: mtime))
                } else if lower.contains("transcript") || lower.hasSuffix(".log") {
                    logResults.append((url: url, mtime: mtime))
                }
            }
        }
    }

    // MARK: - Transcript State Evaluation

    /// Pure heuristic evaluator for Antigravity CLI transcript tail lines + file mtime.
    public static func evaluateTranscript(
        lines: [String],
        mtime: Date,
        now: Date = Date()
    ) -> AgentStatusSnapshot {
        let age = max(0, now.timeIntervalSince(mtime))
        let ageText = LogTailReader.formatAge(age)

        for line in lines.reversed().prefix(25) {
            guard let json = LogTailReader.parseJSONObject(line) else { continue }

            let role = stringValue(in: json, keys: ["role", "author", "sender"]).lowercased()
            let type = stringValue(in: json, keys: ["type", "event", "kind"]).lowercased()
            let stateHint = stringValue(in: json, keys: ["state", "status"]).lowercased()
            let finishReason = stringValue(in: json, keys: ["finish_reason", "stop_reason"]).lowercased()

            // 1. Explicit idle / done / turn-complete signals -> immediately NOT working.
            if stateHint == "idle"
                || stateHint == "completed"
                || stateHint == "done"
                || type == "turn_complete"
                || type == "turn_end"
                || type == "idle" {
                let state: AgentState = age < Self.waitingAfterTurnSeconds && stateHint != "idle" && type != "idle"
                    ? .waiting
                    : .idle
                return AgentStatusSnapshot(
                    state: state,
                    detail: state == .waiting ? "回合完成，等待輸入（\(ageText)）" : "已閒置（\(ageText)）",
                    source: "agy-log",
                    lastActivity: mtime
                )
            }

            // 2. Explicit waiting / approval / interactive prompt signals.
            if stateHint == "waiting_for_input"
                || stateHint == "waiting"
                || type.contains("ask_question")
                || type.contains("approval")
                || (json["request_feedback"] as? Bool) == true
                || (json["requestFeedback"] as? Bool) == true {
                let state: AgentState = age < Self.waitingForApprovalSeconds ? .waiting : .idle
                return AgentStatusSnapshot(
                    state: state,
                    detail: state == .waiting ? "等待確認或回覆（\(ageText)）" : "已閒置（\(ageText)）",
                    source: "agy-log",
                    lastActivity: mtime
                )
            }

            // 3. Explicit running/working state hint (only while recently updated).
            if stateHint == "running" || stateHint == "working" || type == "progress" || type == "thinking" {
                let state: AgentState = age < 12 ? .working : .idle
                return AgentStatusSnapshot(
                    state: state,
                    detail: state == .working ? "思考與執行中（\(ageText)）" : "已閒置（\(ageText)）",
                    source: "agy-log",
                    lastActivity: mtime
                )
            }

            // 4. Structured tool call emitted by model/assistant (never substring-match prose text).
            if hasStructuredToolCall(in: json)
                && role != "tool"
                && type != "tool_result"
                && type != "tool_response"
                && type != "function_response" {
                if age < 6 {
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "執行工具中（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else if age < Self.waitingForApprovalSeconds {
                    return AgentStatusSnapshot(
                        state: .waiting,
                        detail: "等待工具確認或回傳（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已閒置（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                }
            }

            // 5. User message or tool response -> model is currently processing it.
            if role == "user" || role == "tool" || type == "user" || type == "tool_result" || type == "tool_response" || type == "function_response" {
                if age < 30 {
                    let label = (role == "tool" || type.contains("tool") || type.contains("function"))
                        ? "處理工具結果中"
                        : "思考回覆中"
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "\(label)（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已閒置（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                }
            }

            // 6. Final assistant/model turn output.
            if role == "model" || role == "assistant" || type == "assistant" || type == "model" || type == "response" {
                let explicitlyEnded = finishReason == "stop" || finishReason == "end_turn" || finishReason == "max_tokens"
                if !explicitlyEnded && age < 2.5 {
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "輸出回應中（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else if age < Self.waitingAfterTurnSeconds {
                    return AgentStatusSnapshot(
                        state: .waiting,
                        detail: "等待下一步指示（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else {
                    return AgentStatusSnapshot(
                        state: .idle,
                        detail: "已閒置（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                }
            }
        }

        // Fallback based on file mtime (also handles plain-text log formats).
        if age < 4 {
            return AgentStatusSnapshot(state: .working, detail: "紀錄更新中（\(ageText)）", source: "agy-mtime", lastActivity: mtime)
        } else if age < Self.waitingAfterTurnSeconds {
            return AgentStatusSnapshot(state: .waiting, detail: "等待輸入（\(ageText)）", source: "agy-mtime", lastActivity: mtime)
        } else {
            return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: "agy-mtime", lastActivity: mtime)
        }
    }

    private static func stringValue(in json: [String: Any], keys: [String]) -> String {
        for key in keys {
            if let value = json[key] as? String, !value.isEmpty {
                return value
            }
        }
        return ""
    }

    private static func hasStructuredToolCall(in json: [String: Any]) -> Bool {
        if let calls = json["tool_calls"] as? [Any], !calls.isEmpty {
            return true
        }
        if json["function_call"] is [String: Any] || json["tool_use"] is [String: Any] {
            return true
        }
        if let parts = json["parts"] as? [[String: Any]] {
            for part in parts {
                if part["functionCall"] != nil || part["function_call"] != nil {
                    return true
                }
                if let partType = (part["type"] as? String)?.lowercased(),
                   partType == "tool_use" || partType == "tool_call" || partType == "function_call" {
                    return true
                }
            }
        }
        if let content = json["content"] as? [[String: Any]] {
            for block in content {
                if let blockType = (block["type"] as? String)?.lowercased(),
                   blockType == "tool_use" || blockType == "tool_call" || blockType == "function_call" {
                    return true
                }
            }
        }
        return false
    }
}
