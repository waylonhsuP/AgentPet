import Foundation

/// Lightweight metadata for a resumable historical CLI session discovered read-only on disk.
public struct ResumableSessionSummary: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let providerId: String
    public let cwd: String
    public let title: String
    public let lastMessagePreview: String?
    public let updatedAt: Date
    public let transcriptPath: String
    public let isActiveInOtherAgent: Bool
    public let isCurrentSession: Bool

    public init(
        id: String,
        providerId: String,
        cwd: String,
        title: String,
        lastMessagePreview: String? = nil,
        updatedAt: Date,
        transcriptPath: String,
        isActiveInOtherAgent: Bool = false,
        isCurrentSession: Bool = false
    ) {
        self.id = id
        self.providerId = providerId
        self.cwd = cwd
        self.title = title
        self.lastMessagePreview = lastMessagePreview
        self.updatedAt = updatedAt
        self.transcriptPath = transcriptPath
        self.isActiveInOtherAgent = isActiveInOtherAgent
        self.isCurrentSession = isCurrentSession
    }

    /// Short 8-character identifier prefix for compact display in UI rows.
    public var shortId: String {
        id.count <= 8 ? id : String(id.prefix(8))
    }

    /// Human-readable relative timestamp (e.g. "5m 前", "3h 前", "2d 前").
    public func relativeAgeLabel(now: Date = Date()) -> String {
        let clamped = max(0, Int(now.timeIntervalSince(updatedAt)))
        if clamped < 60 { return "\(clamped)s 前" }
        if clamped < 3600 { return "\(clamped / 60)m 前" }
        if clamped < 86_400 { return "\(clamped / 3600)h 前" }
        return "\(clamped / 86_400)d 前"
    }
}

/// Read-only discovery catalog for resumable historical sessions across Claude Code, Codex CLI, and Antigravity CLI.
public enum SessionHistoryCatalog {
    public struct Roots: Sendable {
        public let claudeProjectsRoot: URL
        public let codexSessionsRoot: URL
        public let agyBrainRoot: URL

        public init(
            claudeProjectsRoot: URL? = nil,
            codexSessionsRoot: URL? = nil,
            agyBrainRoot: URL? = nil
        ) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            self.claudeProjectsRoot = claudeProjectsRoot ?? home.appendingPathComponent(".claude/projects", isDirectory: true)
            self.codexSessionsRoot = codexSessionsRoot ?? home.appendingPathComponent(".codex/sessions", isDirectory: true)
            self.agyBrainRoot = agyBrainRoot ?? home.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        }

        public static let `default` = Roots()
    }

    /// Collects the set of CLI session IDs currently bound to running managed PTY or structured worker sessions (optionally excluding `excludingPid`).
    public static func activeManagedSessionIds(excludingPid: Int32? = nil) -> Set<String> {
        var ids = Set<String>()
        for session in ManagedPTYManager.shared.activeSessions() {
            if let excludingPid, session.pid == excludingPid { continue }
            if let sid = session.cliSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                ids.insert(sid)
            }
        }
        for snap in StructuredWorkerRegistry.shared.activeSnapshots() {
            if let excludingPid, snap.pid == excludingPid { continue }
            if let sid = snap.cliSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                ids.insert(sid)
            }
        }
        return ids
    }

    /// Lists resumable sessions for `providerId` in `cwd`, sorted newest-first.
    public static func listSessions(
        providerId: String,
        cwd: String,
        limit: Int = 18,
        currentSessionId: String? = nil,
        activeSessionIds: Set<String> = [],
        roots: Roots = .default
    ) -> [ResumableSessionSummary] {
        let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCwd.isEmpty, limit > 0 else { return [] }

        let normalizedCurrent = currentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentId = (normalizedCurrent?.isEmpty == false) ? normalizedCurrent : nil

        switch providerId.lowercased() {
        case "claude":
            return listClaudeSessions(
                cwd: trimmedCwd,
                limit: limit,
                currentSessionId: currentId,
                activeSessionIds: activeSessionIds,
                projectsRoot: roots.claudeProjectsRoot
            )
        case "codex":
            return listCodexSessions(
                cwd: trimmedCwd,
                limit: limit,
                currentSessionId: currentId,
                activeSessionIds: activeSessionIds,
                sessionsRoot: roots.codexSessionsRoot
            )
        case "agy":
            return listAgySessions(
                cwd: trimmedCwd,
                limit: limit,
                currentSessionId: currentId,
                activeSessionIds: activeSessionIds,
                brainRoot: roots.agyBrainRoot
            )
        default:
            return []
        }
    }

    // MARK: - Claude Code (`~/.claude/projects/<encoded-cwd>/*.jsonl`)

    private static func listClaudeSessions(
        cwd: String,
        limit: Int,
        currentSessionId: String?,
        activeSessionIds: Set<String>,
        projectsRoot: URL
    ) -> [ResumableSessionSummary] {
        guard FileManager.default.fileExists(atPath: projectsRoot.path) else { return [] }
        let provider = ClaudeAgentProvider(projectsRootURL: projectsRoot)
        let projectDirs = provider.candidateProjectDirectories(for: cwd)
        guard !projectDirs.isEmpty else { return [] }

        var allFiles: [(url: URL, mtime: Date, creationDate: Date?)] = []
        var seenPaths = Set<String>()
        for dir in projectDirs {
            let files = LogTailReader.collectFiles(in: dir, maxDepth: 0) { url in
                guard url.pathExtension.lowercased() == "jsonl" else { return false }
                let stem = url.deletingPathExtension().lastPathComponent
                // Skip Claude internal subagent sidecar logs (e.g. agent-abc123.jsonl).
                return !stem.hasPrefix("agent-")
            }
            for file in files where seenPaths.insert(file.url.path).inserted {
                allFiles.append(file)
            }
        }
        guard !allFiles.isEmpty else { return [] }
        allFiles.sort { $0.mtime > $1.mtime }

        var summaries: [ResumableSessionSummary] = []
        var seenIds = Set<String>()
        let maxInspect = max(limit * 3, 30)

        for file in allFiles.prefix(maxInspect) {
            if summaries.count >= limit { break }
            let stem = file.url.deletingPathExtension().lastPathComponent
            guard let meta = inspectClaudeSessionFile(url: file.url, fallbackSessionId: stem) else { continue }
            guard seenIds.insert(meta.sessionId).inserted else { continue }

            let isCurrent = (currentSessionId == meta.sessionId)
            let isActiveOther = !isCurrent && activeSessionIds.contains(meta.sessionId)
            summaries.append(ResumableSessionSummary(
                id: meta.sessionId,
                providerId: "claude",
                cwd: cwd,
                title: meta.title,
                lastMessagePreview: meta.lastPreview,
                updatedAt: file.mtime,
                transcriptPath: file.url.path,
                isActiveInOtherAgent: isActiveOther,
                isCurrentSession: isCurrent
            ))
        }

        return summaries
    }

    private struct InspectedSessionMeta {
        let sessionId: String
        let title: String
        let lastPreview: String?
    }

    private static func inspectClaudeSessionFile(url: URL, fallbackSessionId: String) -> InspectedSessionMeta? {
        let headLines = readHeadLines(of: url, maxBytes: 48_000)
        let tailLines = LogTailReader.readTail(of: url, maxBytes: 32_768)?.lines ?? []
        if headLines.isEmpty && tailLines.isEmpty { return nil }

        var sessionId = fallbackSessionId
        var customTitle: String?
        var summaryTitle: String?
        var firstUserText: String?
        var lastMessageText: String?
        var hasConversationEntry = false

        func scan(_ lines: [String], collectFirst: Bool) {
            for line in lines {
                guard let json = LogTailReader.parseJSONObject(line) else { continue }
                if let sid = json["sessionId"] as? String, !sid.isEmpty {
                    sessionId = sid
                }
                let type = (json["type"] as? String)?.lowercased() ?? ""
                if type == "custom-title",
                   let raw = (json["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    customTitle = raw
                    continue
                }
                if type == "summary",
                   let raw = (json["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    summaryTitle = raw
                    continue
                }
                if (json["isMeta"] as? Bool) == true { continue }

                if type == "user" {
                    let text = extractClaudeUserMessageText(from: json)
                    if !text.isEmpty && !isNoisyClaudePreview(text) {
                        hasConversationEntry = true
                        if collectFirst && firstUserText == nil { firstUserText = text }
                        lastMessageText = text
                    }
                } else if type == "assistant" {
                    let text = extractClaudeAssistantMessageText(from: json)
                    if !text.isEmpty {
                        hasConversationEntry = true
                        lastMessageText = text
                    }
                }
            }
        }

        scan(headLines, collectFirst: true)
        scan(tailLines, collectFirst: firstUserText == nil)

        guard hasConversationEntry || customTitle != nil || summaryTitle != nil else { return nil }

        let rawTitle = customTitle ?? firstUserText ?? summaryTitle ?? lastMessageText ?? "(無標題對話)"
        let title = compactSingleLine(rawTitle, maxLength: 68)
        let preview: String?
        if let last = lastMessageText {
            let compactLast = compactSingleLine(last, maxLength: 84)
            preview = (compactLast == title) ? nil : compactLast
        } else {
            preview = nil
        }
        return InspectedSessionMeta(sessionId: sessionId, title: title, lastPreview: preview)
    }

    // MARK: - OpenAI Codex CLI (`~/.codex/sessions/**/rollout-*.jsonl`)

    private static func listCodexSessions(
        cwd: String,
        limit: Int,
        currentSessionId: String?,
        activeSessionIds: Set<String>,
        sessionsRoot: URL
    ) -> [ResumableSessionSummary] {
        guard FileManager.default.fileExists(atPath: sessionsRoot.path) else { return [] }
        var candidates = LogTailReader.collectFiles(in: sessionsRoot, maxDepth: 4) {
            $0.pathExtension.lowercased() == "jsonl"
        }
        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.mtime > $1.mtime }

        let resolvedTarget = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        var summaries: [ResumableSessionSummary] = []
        var seenIds = Set<String>()

        for file in candidates.prefix(120) {
            if summaries.count >= limit { break }
            guard let meta = inspectCodexSessionFile(url: file.url, targetCwd: cwd, resolvedTargetCwd: resolvedTarget) else {
                continue
            }
            guard seenIds.insert(meta.sessionId).inserted else { continue }

            let isCurrent = (currentSessionId == meta.sessionId)
            let isActiveOther = !isCurrent && activeSessionIds.contains(meta.sessionId)
            summaries.append(ResumableSessionSummary(
                id: meta.sessionId,
                providerId: "codex",
                cwd: cwd,
                title: meta.title,
                lastMessagePreview: meta.lastPreview,
                updatedAt: file.mtime,
                transcriptPath: file.url.path,
                isActiveInOtherAgent: isActiveOther,
                isCurrentSession: isCurrent
            ))
        }

        return summaries
    }

    private static func inspectCodexSessionFile(
        url: URL,
        targetCwd: String,
        resolvedTargetCwd: String
    ) -> InspectedSessionMeta? {
        let headLines = readHeadLines(of: url, maxBytes: 48_000)
        guard !headLines.isEmpty else { return nil }

        var sessionId: String? = extractUUIDSuffix(from: url)
        var headerCwd: String?
        var firstUserText: String?
        var lastMessageText: String?

        func scanLines(_ lines: [String], collectFirst: Bool) {
            for line in lines {
                guard let json = LogTailReader.parseJSONObject(line) else { continue }
                let type = (json["type"] as? String)?.lowercased() ?? ""
                let payload = json["payload"] as? [String: Any]
                let payloadType = (payload?["type"] as? String)?.lowercased() ?? ""

                if type == "session_meta" || type == "turn_context" {
                    if let sid = payload?["id"] as? String, !sid.isEmpty { sessionId = sid }
                    if headerCwd == nil {
                        if let c = (payload?["cwd"] as? String) ?? (json["cwd"] as? String), !c.isEmpty {
                            headerCwd = c
                        }
                    }
                    continue
                }
                if headerCwd == nil, let c = (payload?["cwd"] as? String) ?? (json["cwd"] as? String), !c.isEmpty {
                    headerCwd = c
                }

                if type == "event_msg", let payload {
                    if payloadType == "user_message", let raw = payload["message"] as? String {
                        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty && !isNoisyCodexPreview(cleaned) {
                            if collectFirst && firstUserText == nil { firstUserText = cleaned }
                            lastMessageText = cleaned
                        }
                    } else if payloadType == "agent_message", let raw = payload["message"] as? String {
                        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { lastMessageText = cleaned }
                    }
                } else if type == "response_item", payloadType == "message", let payload {
                    let role = (payload["role"] as? String)?.lowercased() ?? ""
                    let text = extractCodexText(from: payload["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if role == "user", !text.isEmpty, !isNoisyCodexPreview(text) {
                        if collectFirst && firstUserText == nil { firstUserText = text }
                        lastMessageText = text
                    } else if role == "assistant", !text.isEmpty {
                        lastMessageText = text
                    }
                }
            }
        }

        scanLines(headLines, collectFirst: true)

        guard let headerCwd, pathsMatch(headerCwd, target: targetCwd, resolvedTarget: resolvedTargetCwd) else {
            return nil
        }

        let tailLines = LogTailReader.readTail(of: url, maxBytes: 24_576)?.lines ?? []
        if !tailLines.isEmpty {
            scanLines(tailLines, collectFirst: firstUserText == nil)
        }

        guard let sid = sessionId, !sid.isEmpty, (firstUserText != nil || lastMessageText != nil) else {
            return nil
        }

        let title = compactSingleLine(firstUserText ?? lastMessageText ?? "(無標題對話)", maxLength: 68)
        let preview: String?
        if let last = lastMessageText {
            let compactLast = compactSingleLine(last, maxLength: 84)
            preview = (compactLast == title) ? nil : compactLast
        } else {
            preview = nil
        }
        return InspectedSessionMeta(sessionId: sid, title: title, lastPreview: preview)
    }

    // MARK: - Antigravity CLI (`~/.gemini/antigravity-cli/brain/<id>/...`)

    private static func listAgySessions(
        cwd: String,
        limit: Int,
        currentSessionId: String?,
        activeSessionIds: Set<String>,
        brainRoot: URL
    ) -> [ResumableSessionSummary] {
        guard FileManager.default.fileExists(atPath: brainRoot.path) else { return [] }
        let all = LogTailReader.collectFiles(in: brainRoot, maxDepth: 4, includeHidden: true) { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".jsonl") || lower.contains("transcript")
        }
        let jsonl = all.filter { $0.url.lastPathComponent.lowercased().hasSuffix(".jsonl") }
        var candidates = jsonl.isEmpty ? all : jsonl
        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.mtime > $1.mtime }

        let folderName = URL(fileURLWithPath: cwd).lastPathComponent
        var summaries: [ResumableSessionSummary] = []
        var seenIds = Set<String>()

        for file in candidates.prefix(80) {
            if summaries.count >= limit { break }
            guard let sid = extractAgyConversationId(from: file.url, brainRoot: brainRoot),
                  !seenIds.contains(sid) else { continue }

            let headLines = readHeadLines(of: file.url, maxBytes: 32_768)
            let tailLines = LogTailReader.readTail(of: file.url, maxBytes: 24_576)?.lines ?? []
            let combined = headLines + tailLines
            guard !combined.isEmpty else { continue }

            let joined = combined.joined(separator: "\n")
            guard joined.contains(cwd) || (!folderName.isEmpty && joined.contains(folderName)) else {
                continue
            }

            let parsed = ChatTranscriptReader.parseAgyTranscript(lines: combined, fallbackSessionId: sid, maxMessages: 30)
            guard !parsed.messages.isEmpty else { continue }

            let resolvedSid = parsed.sessionId ?? sid
            guard seenIds.insert(resolvedSid).inserted else { continue }

            let firstUser = parsed.messages.first(where: { $0.role == .user })?.text
            let lastMsg = parsed.messages.last(where: { $0.role == .user || $0.role == .assistant })?.text
            let title = compactSingleLine(firstUser ?? lastMsg ?? "(無標題對話)", maxLength: 68)
            let preview: String? = lastMsg.flatMap {
                let c = compactSingleLine($0, maxLength: 84)
                return c == title ? nil : c
            }

            let isCurrent = (currentSessionId == resolvedSid)
            let isActiveOther = !isCurrent && activeSessionIds.contains(resolvedSid)
            summaries.append(ResumableSessionSummary(
                id: resolvedSid,
                providerId: "agy",
                cwd: cwd,
                title: title,
                lastMessagePreview: preview,
                updatedAt: file.mtime,
                transcriptPath: file.url.path,
                isActiveInOtherAgent: isActiveOther,
                isCurrentSession: isCurrent
            ))
        }

        return summaries
    }

    // MARK: - Lightweight Parsing Helpers

    private static func readHeadLines(of url: URL, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return [] }
        var lines = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // Drop potentially truncated trailing line when we hit the byte cap.
        if data.count >= maxBytes, lines.count > 1 {
            lines.removeLast()
        }
        return lines
    }

    private static func extractClaudeUserMessageText(from json: [String: Any]) -> String {
        if let message = json["message"] as? [String: Any] {
            if let str = message["content"] as? String {
                return str.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let blocks = message["content"] as? [[String: Any]] {
                let text = blocks.compactMap {
                    ($0["type"] as? String)?.lowercased() == "text" ? ($0["text"] as? String) : nil
                }.joined(separator: " ")
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let str = json["content"] as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private static func extractClaudeAssistantMessageText(from json: [String: Any]) -> String {
        guard let message = json["message"] as? [String: Any] else { return "" }
        if let str = message["content"] as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let blocks = message["content"] as? [[String: Any]] {
            let text = blocks.compactMap {
                ($0["type"] as? String)?.lowercased() == "text" ? ($0["text"] as? String) : nil
            }.joined(separator: " ")
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private static func isNoisyClaudePreview(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<local-command-")
            || lower.contains("<command-name>")
            || lower.contains("caveat: the messages below were generated by the user while running local commands")
    }

    private static func extractCodexText(from rawContent: Any?) -> String {
        if let str = rawContent as? String { return str }
        guard let blocks = rawContent as? [[String: Any]] else { return "" }
        let allowed: Set<String> = ["input_text", "output_text", "text"]
        return blocks.compactMap { block in
            allowed.contains((block["type"] as? String)?.lowercased() ?? "") ? (block["text"] as? String) : nil
        }.joined(separator: " ")
    }

    private static func isNoisyCodexPreview(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return [
            "<environment_context>", "<user_instructions>", "<permissions instructions>",
            "<collaboration_mode>", "<instructions>", "<agents.md>", "<turn_aborted>",
            "# agents.md instructions"
        ].contains { lower.hasPrefix($0) }
    }

    private static func extractUUIDSuffix(from url: URL) -> String? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.count >= 36 else { return nil }
        let suffix = String(stem.suffix(36))
        return UUID(uuidString: suffix) != nil ? suffix : nil
    }

    private static func extractAgyConversationId(from url: URL, brainRoot: URL) -> String? {
        let rootComps = brainRoot.standardizedFileURL.pathComponents
        let fileComps = url.standardizedFileURL.pathComponents
        if fileComps.count > rootComps.count, Array(fileComps.prefix(rootComps.count)) == rootComps {
            let candidate = fileComps[rootComps.count]
            if !candidate.hasPrefix(".") && !candidate.isEmpty { return candidate }
        }
        if let idx = fileComps.firstIndex(of: "brain"), idx + 1 < fileComps.count {
            let candidate = fileComps[idx + 1]
            if !candidate.hasPrefix(".") && !candidate.isEmpty { return candidate }
        }
        return nil
    }

    private static func pathsMatch(_ candidate: String, target: String, resolvedTarget: String) -> Bool {
        let normalizedCandidate = stripTrailingSlash(candidate)
        let normalizedTarget = stripTrailingSlash(target)
        if normalizedCandidate == normalizedTarget { return true }
        let resolvedCandidate = stripTrailingSlash(URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path)
        return resolvedCandidate == stripTrailingSlash(resolvedTarget)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func compactSingleLine(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}
