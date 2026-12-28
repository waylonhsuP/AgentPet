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

        if commBase == "agy" || commBase == "antigravity-cli" {
            return true
        }

        let tokens = process.argTokens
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
        guard let latestTranscript = findLatestTranscript(matchingCwd: cwd) else {
            return AgentStatusSnapshot(
                state: .idle,
                detail: "找不到紀錄（~/.gemini/antigravity-cli/brain）",
                source: "agy-log",
                lastActivity: nil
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

    private func findLatestTranscript(matchingCwd cwd: String?) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: brainRootURL.path) else { return nil }

        // Collect candidate transcript files up to 4 directory levels deep.
        var candidates: [(url: URL, mtime: Date)] = []
        collectTranscriptFiles(in: brainRootURL, depth: 0, maxDepth: 4, into: &candidates)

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

        // Default to the most recently modified transcript in brain/.
        return candidates.first?.url
    }

    private func collectTranscriptFiles(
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
            options: [] // Do NOT skip hidden directories because `.system_generated/logs/transcript.jsonl` is hidden.
        ) else {
            return
        }

        for url in items {
            let name = url.lastPathComponent
            if name == "." || name == ".." { continue }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
            if values?.isDirectory == true {
                collectTranscriptFiles(in: url, depth: depth + 1, maxDepth: maxDepth, into: &results)
            } else if values?.isRegularFile == true {
                let lower = name.lowercased()
                let isTranscript = lower.hasSuffix(".jsonl") || lower.contains("transcript") || lower.hasSuffix(".log")
                // Prefer compact `transcript.jsonl` over `transcript_full.jsonl` when both exist, but accept both.
                if isTranscript {
                    let mtime = values?.contentModificationDate ?? Date.distantPast
                    results.append((url: url, mtime: mtime))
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
            let lowerLine = line.lowercased()

            // 1. Explicit waiting / approval / interactive prompt signals.
            if stateHint == "waiting_for_input"
                || stateHint == "waiting"
                || type.contains("ask_question")
                || type.contains("approval")
                || lowerLine.contains("\"ask_question\"")
                || lowerLine.contains("\"waiting_for_input\"")
                || lowerLine.contains("\"request_feedback\":true")
                || lowerLine.contains("\"requestfeedback\":true") {
                let state: AgentState = age < 300 ? .waiting : .idle
                return AgentStatusSnapshot(
                    state: state,
                    detail: state == .waiting ? "等待確認或回覆（\(ageText)）" : "等待逾時已閒置（\(ageText)）",
                    source: "agy-log",
                    lastActivity: mtime
                )
            }

            // 2. Explicit running/working state hint.
            if stateHint == "running" || stateHint == "working" || type == "progress" || type == "thinking" {
                let state: AgentState = age < 45 ? .working : .idle
                return AgentStatusSnapshot(
                    state: state,
                    detail: state == .working ? "思考與執行中（\(ageText)）" : "已閒置（\(ageText)）",
                    source: "agy-log",
                    lastActivity: mtime
                )
            }

            // 3. Tool call emitted by model/assistant.
            if hasToolCall(in: json, lowerLine: lowerLine) && role != "tool" && type != "tool_result" && type != "tool_response" {
                if age < 10 {
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "執行工具中（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else if age < 300 {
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

            // 4. User message or tool response -> model is currently processing it.
            if role == "user" || role == "tool" || type == "user" || type == "tool_result" || type == "tool_response" || type == "function_response" {
                if age < 90 {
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

            // 5. Final assistant/model turn output.
            if role == "model" || role == "assistant" || type == "assistant" || type == "model" || type == "response" {
                if age < 4 {
                    return AgentStatusSnapshot(
                        state: .working,
                        detail: "輸出回應中（\(ageText)）",
                        source: "agy-log",
                        lastActivity: mtime
                    )
                } else if age < 120 {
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
        if age < 6 {
            return AgentStatusSnapshot(state: .working, detail: "紀錄更新中（\(ageText)）", source: "agy-mtime", lastActivity: mtime)
        } else if age < 120 {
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

    private static func hasToolCall(in json: [String: Any], lowerLine: String) -> Bool {
        if json["tool_calls"] != nil || json["function_call"] != nil || json["tool_use"] != nil {
            return true
        }
        return lowerLine.contains("\"tool_call\"")
            || lowerLine.contains("\"tool_use\"")
            || lowerLine.contains("\"function_call\"")
    }
}
