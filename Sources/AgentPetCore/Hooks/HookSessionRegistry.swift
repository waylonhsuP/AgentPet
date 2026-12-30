import Foundation

/// Atomic session binding pushed directly by CLI lifecycle hooks (Claude Code HTTP hooks / Antigravity hooks.json).
public struct HookSessionBinding: Equatable, Sendable {
    public let providerId: String
    public let sessionId: String
    public let transcriptPath: String?
    public let cwd: String?
    public let pid: Int32?
    public let source: String?
    public let lastEventName: String
    public let updatedAt: Date

    public init(
        providerId: String,
        sessionId: String,
        transcriptPath: String? = nil,
        cwd: String? = nil,
        pid: Int32? = nil,
        source: String? = nil,
        lastEventName: String,
        updatedAt: Date = Date()
    ) {
        self.providerId = providerId
        self.sessionId = sessionId
        self.transcriptPath = transcriptPath
        self.cwd = cwd
        self.pid = pid
        self.source = source
        self.lastEventName = lastEventName
        self.updatedAt = updatedAt
    }
}

/// Thread-safe registry tracking exact `session_id` and `transcript_path` bindings reported by
/// Claude Code and Antigravity CLI lifecycle hooks, replacing fragile mtime-based `.jsonl` guessing
/// whenever hooks are installed.
public final class HookSessionRegistry: @unchecked Sendable {
    public static let shared = HookSessionRegistry()

    private let lock = NSLock()
    private var byPid: [Int32: HookSessionBinding] = [:]
    private var bySessionId: [String: HookSessionBinding] = [:]
    private var latestByProviderAndCwd: [String: HookSessionBinding] = [:]

    public init() {}

    /// Resets all stored hook bindings (useful for isolated unit tests).
    public func clear() {
        lock.lock()
        byPid.removeAll()
        bySessionId.removeAll()
        latestByProviderAndCwd.removeAll()
        lock.unlock()
    }

    // MARK: - Claude Code Hook Ingestion

    /// Parses a Claude Code HTTP/Command Hook JSON payload, atomically updates session bindings
    /// (updating session identity on `SessionStart` regardless of `source`: startup/resume/clear/compact/fork),
    /// and returns a real-time `HookEvent` for `AgentMonitor`.
    public func ingestClaudeHook(
        data: Data,
        callerPid: Int32? = nil,
        now: Date = Date()
    ) -> (binding: HookSessionBinding?, event: HookEvent?) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, nil)
        }

        let eventName = firstNonEmptyString(json, keys: ["hook_event_name", "hookEventName", "event"]) ?? ""
        let sessionId = firstNonEmptyString(json, keys: ["session_id", "sessionId"])
        let transcriptPath = expandTilde(firstNonEmptyString(json, keys: ["transcript_path", "transcriptPath"]))
        let cwd = firstNonEmptyString(json, keys: ["cwd", "working_directory"])
        let source = firstNonEmptyString(json, keys: ["source"])
        let explicitPid = parseInt32(json["pid"]) ?? parseInt32(json["process_id"]) ?? callerPid
        let toolName = firstNonEmptyString(json, keys: ["tool_name", "toolName"])
        let notificationType = firstNonEmptyString(json, keys: ["notification_type", "notificationType"])
        let message = firstNonEmptyString(json, keys: ["message", "title"])

        guard !eventName.isEmpty || sessionId != nil else {
            return (nil, nil)
        }

        let lowerEvent = eventName.lowercased()
        let binding: HookSessionBinding?
        if lowerEvent == "sessionend" || lowerEvent == "session_end" {
            removeBinding(providerId: "claude", sessionId: sessionId, pid: explicitPid, cwd: cwd)
            binding = nil
        } else if let sessionId {
            let newBinding = HookSessionBinding(
                providerId: "claude",
                sessionId: sessionId,
                transcriptPath: transcriptPath,
                cwd: cwd,
                pid: explicitPid,
                source: source,
                lastEventName: eventName.isEmpty ? "unknown" : eventName,
                updatedAt: now
            )
            // Always update atomically on SessionStart (startup/resume/clear/compact/fork) and keep
            // existing metadata fresh on subsequent lifecycle events for the active session.
            record(binding: newBinding, forceReplaceForPidAndCwd: lowerEvent == "sessionstart" || lowerEvent == "session_start")
            binding = newBinding
        } else {
            binding = nil
        }

        let hookEvent = makeClaudeHookEvent(
            lowerEvent: lowerEvent,
            source: source,
            toolName: toolName,
            notificationType: notificationType,
            message: message,
            pid: explicitPid,
            cwd: cwd
        )
        return (binding, hookEvent)
    }

    // MARK: - Antigravity (`agy`) Hook Ingestion

    /// Parses an Antigravity `hooks.json` HTTP/Command Hook JSON payload, updates session bindings,
    /// and produces a real-time `HookEvent`.
    public func ingestAgyHook(
        data: Data,
        callerPid: Int32? = nil,
        now: Date = Date()
    ) -> (binding: HookSessionBinding?, event: HookEvent?) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, nil)
        }

        let eventName = firstNonEmptyString(json, keys: ["hook_event_name", "hookEventName", "event", "type"]) ?? ""
        let sessionId = firstNonEmptyString(json, keys: ["conversation_id", "conversationId", "session_id", "sessionId"])
        let transcriptPath = expandTilde(firstNonEmptyString(json, keys: ["transcript_path", "transcriptPath"]))
        let cwd = firstNonEmptyString(json, keys: ["cwd", "workspace", "working_directory"])
        let source = firstNonEmptyString(json, keys: ["source"])
        let explicitPid = parseInt32(json["pid"]) ?? callerPid
        let toolName = firstNonEmptyString(json, keys: ["tool_name", "toolName", "tool"])
        let message = firstNonEmptyString(json, keys: ["message", "detail"])

        guard !eventName.isEmpty || sessionId != nil else {
            return (nil, nil)
        }

        let lowerEvent = eventName.lowercased()
        let binding: HookSessionBinding?
        if lowerEvent == "sessionend" || lowerEvent == "session_end" {
            removeBinding(providerId: "agy", sessionId: sessionId, pid: explicitPid, cwd: cwd)
            binding = nil
        } else if let sessionId {
            let newBinding = HookSessionBinding(
                providerId: "agy",
                sessionId: sessionId,
                transcriptPath: transcriptPath,
                cwd: cwd,
                pid: explicitPid,
                source: source,
                lastEventName: eventName.isEmpty ? "unknown" : eventName,
                updatedAt: now
            )
            record(binding: newBinding, forceReplaceForPidAndCwd: lowerEvent == "sessionstart" || lowerEvent == "session_start")
            binding = newBinding
        } else {
            binding = nil
        }

        let hookEvent = makeAgyHookEvent(
            lowerEvent: lowerEvent,
            toolName: toolName,
            message: message,
            pid: explicitPid,
            cwd: cwd
        )
        return (binding, hookEvent)
    }

    // MARK: - Resolution Queries

    /// Resolves the best matching hook binding by exact `sessionId`, then `pid`, then `(providerId, cwd)`.
    /// When `allowCwdFallback` is `false` (e.g. a process with an explicit `--session-id`), CWD-level
    /// matching is skipped so concurrent agents in the same repository never cross-bind.
    public func resolveBinding(
        providerId: String,
        pid: Int32? = nil,
        explicitSessionId: String? = nil,
        cwd: String? = nil,
        allowCwdFallback: Bool = true,
        now: Date = Date(),
        maxAge: TimeInterval = 7200
    ) -> HookSessionBinding? {
        let lowerProvider = providerId.lowercased()
        let resolvedCwdKey: String? = (allowCwdFallback && cwd?.isEmpty == false)
            ? cwdKey(providerId: lowerProvider, cwd: cwd!)
            : nil

        lock.lock()
        defer { lock.unlock() }

        func isFresh(_ b: HookSessionBinding) -> Bool {
            b.providerId == lowerProvider && now.timeIntervalSince(b.updatedAt) <= maxAge
        }

        if let sid = explicitSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sid.isEmpty,
           let matched = bySessionId[sid],
           isFresh(matched) {
            return matched
        }

        if let pid, let matched = byPid[pid], isFresh(matched) {
            return matched
        }

        if let key = resolvedCwdKey, let matched = latestByProviderAndCwd[key], isFresh(matched) {
            return matched
        }

        return nil
    }

    /// Resolves an existing transcript file URL reported by hooks, returning `nil` if no fresh
    /// binding exists or if the transcript file has not been flushed to disk yet.
    public func resolveTranscriptURL(
        providerId: String,
        pid: Int32? = nil,
        explicitSessionId: String? = nil,
        cwd: String? = nil,
        allowCwdFallback: Bool = true,
        now: Date = Date(),
        maxAge: TimeInterval = 7200
    ) -> URL? {
        guard let binding = resolveBinding(
            providerId: providerId,
            pid: pid,
            explicitSessionId: explicitSessionId,
            cwd: cwd,
            allowCwdFallback: allowCwdFallback,
            now: now,
            maxAge: maxAge
        ),
        let path = binding.transcriptPath,
        !path.isEmpty,
        FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    /// Returns a snapshot of all currently known bindings (primarily for diagnostics/tests).
    public func allBindings() -> [HookSessionBinding] {
        lock.lock()
        let values = Array(bySessionId.values)
        lock.unlock()
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Internal Mutation Helpers

    private static let defaultMaxAge: TimeInterval = 7200

    private func record(binding: HookSessionBinding, forceReplaceForPidAndCwd: Bool) {
        // Resolve symlinks outside the lock so filesystem I/O never stalls concurrent readers.
        let precomputedCwdKey: String? = (binding.cwd?.isEmpty == false)
            ? cwdKey(providerId: binding.providerId, cwd: binding.cwd!)
            : nil

        let fallbackExistingCwd: String? = lock.withLock {
            (binding.cwd == nil) ? bySessionId[binding.sessionId]?.cwd : nil
        }
        let effectiveCwdKey: String? = precomputedCwdKey ?? fallbackExistingCwd.flatMap {
            $0.isEmpty ? nil : cwdKey(providerId: binding.providerId, cwd: $0)
        }

        lock.lock()
        defer { lock.unlock() }

        pruneExpiredLocked(referenceDate: binding.updatedAt, maxAge: Self.defaultMaxAge)

        let existing = bySessionId[binding.sessionId]
        let merged = HookSessionBinding(
            providerId: binding.providerId,
            sessionId: binding.sessionId,
            transcriptPath: binding.transcriptPath ?? existing?.transcriptPath,
            cwd: binding.cwd ?? existing?.cwd,
            pid: binding.pid ?? existing?.pid,
            source: binding.source ?? existing?.source,
            lastEventName: binding.lastEventName,
            updatedAt: binding.updatedAt
        )
        bySessionId[merged.sessionId] = merged

        if let pid = merged.pid {
            if forceReplaceForPidAndCwd || byPid[pid] == nil || byPid[pid]?.sessionId == merged.sessionId {
                byPid[pid] = merged
            }
        }
        if let key = effectiveCwdKey {
            if forceReplaceForPidAndCwd || latestByProviderAndCwd[key] == nil || latestByProviderAndCwd[key]?.sessionId == merged.sessionId {
                latestByProviderAndCwd[key] = merged
            }
        }
    }

    private func pruneExpiredLocked(referenceDate: Date, maxAge: TimeInterval) {
        let cutoff = referenceDate.addingTimeInterval(-maxAge)
        bySessionId = bySessionId.filter { $0.value.updatedAt >= cutoff }
        byPid = byPid.filter { $0.value.updatedAt >= cutoff }
        latestByProviderAndCwd = latestByProviderAndCwd.filter { $0.value.updatedAt >= cutoff }
    }

    private func removeBinding(providerId: String, sessionId: String?, pid: Int32?, cwd: String?) {
        let lowerProvider = providerId.lowercased()
        let explicitCwdKey: String? = (cwd?.isEmpty == false)
            ? cwdKey(providerId: lowerProvider, cwd: cwd!)
            : nil
        let existingCwd: String? = sessionId.flatMap { sid in
            lock.withLock { bySessionId[sid]?.cwd }
        }
        let existingCwdKey: String? = (existingCwd?.isEmpty == false)
            ? cwdKey(providerId: lowerProvider, cwd: existingCwd!)
            : nil

        lock.lock()
        defer { lock.unlock() }

        if let sessionId {
            if let existing = bySessionId.removeValue(forKey: sessionId) {
                if let existingPid = existing.pid, byPid[existingPid]?.sessionId == sessionId {
                    byPid.removeValue(forKey: existingPid)
                }
                if let key = existingCwdKey, latestByProviderAndCwd[key]?.sessionId == sessionId {
                    latestByProviderAndCwd.removeValue(forKey: key)
                }
            }
        }
        if let pid, let current = byPid[pid], sessionId == nil || current.sessionId == sessionId {
            byPid.removeValue(forKey: pid)
        }
        if let key = explicitCwdKey, let current = latestByProviderAndCwd[key], sessionId == nil || current.sessionId == sessionId {
            latestByProviderAndCwd.removeValue(forKey: key)
        }
    }

    private func cwdKey(providerId: String, cwd: String) -> String {
        let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        let trimmed = resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        return "\(providerId.lowercased())|\(trimmed)"
    }

    /// Explicit Claude Code `Notification` hook `notification_type` values mapped to `.waiting` / `.idle`.
    public static let claudePermissionNotificationTypes: Set<String> = [
        "permission_prompt",
        "permission_request",
        "approval_request"
    ]

    public static let claudeElicitationNotificationTypes: Set<String> = [
        "elicitation_dialog",
        "ask_user_question"
    ]

    public static let claudeIdleNotificationTypes: Set<String> = [
        "idle_prompt",
        "idle"
    ]

    // MARK: - Event Translation

    private func makeClaudeHookEvent(
        lowerEvent: String,
        source: String?,
        toolName: String?,
        notificationType: String?,
        message: String?,
        pid: Int32?,
        cwd: String?
    ) -> HookEvent? {
        switch lowerEvent {
        case "sessionstart", "session_start":
            let detail = source.map { "會話就緒（\($0)）" } ?? "會話就緒"
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .idle, detail: detail, ttlSeconds: 15)

        case "userpromptsubmit", "user_prompt_submit":
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .working, detail: "思考回覆中", ttlSeconds: 45)

        case "pretooluse", "pre_tool_use":
            let tool = toolName ?? "工具"
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .working, detail: "呼叫 \(tool)", ttlSeconds: 45)

        case "posttooluse", "post_tool_use":
            let tool = toolName ?? "工具"
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .working, detail: "處理 \(tool) 結果中", ttlSeconds: 30)

        case "permissionrequest", "permission_request":
            let detail = toolName.map { "等待確認指令（\($0)）" } ?? (message ?? "等待確認指令")
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .waiting, detail: detail, ttlSeconds: 180)

        case "notification":
            let notifLower = (notificationType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.claudePermissionNotificationTypes.contains(notifLower) {
                return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .waiting, detail: message ?? "等待確認指令", ttlSeconds: 180)
            }
            if Self.claudeElicitationNotificationTypes.contains(notifLower) {
                return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .waiting, detail: message ?? "等待使用者回答", ttlSeconds: 180)
            }
            if Self.claudeIdleNotificationTypes.contains(notifLower) {
                return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .idle, detail: message ?? "回合完成，等待輸入", ttlSeconds: 30)
            }
            return nil

        case "stop", "stopfailure", "stop_failure", "interrupt":
            let detail = lowerEvent.contains("interrupt") ? "已中斷" : "回合完成，等待輸入"
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .idle, detail: detail, ttlSeconds: 20)

        case "sessionend", "session_end":
            return HookEvent(pid: pid, providerId: "claude", cwd: cwd, state: .idle, detail: "會話已結束", ttlSeconds: 10)

        default:
            return nil
        }
    }

    private func makeAgyHookEvent(
        lowerEvent: String,
        toolName: String?,
        message: String?,
        pid: Int32?,
        cwd: String?
    ) -> HookEvent? {
        switch lowerEvent {
        case "sessionstart", "session_start":
            return HookEvent(pid: pid, providerId: "agy", cwd: cwd, state: .idle, detail: "會話就緒", ttlSeconds: 15)
        case "beforetool", "before_tool", "pretooluse", "pre_tool_use":
            let tool = toolName ?? "工具"
            return HookEvent(pid: pid, providerId: "agy", cwd: cwd, state: .working, detail: "呼叫 \(tool)", ttlSeconds: 45)
        case "aftertool", "after_tool", "posttooluse", "post_tool_use":
            let tool = toolName ?? "工具"
            return HookEvent(pid: pid, providerId: "agy", cwd: cwd, state: .working, detail: "處理 \(tool) 結果中", ttlSeconds: 30)
        case "notification", "permissionrequest", "permission_request", "approval":
            return HookEvent(pid: pid, providerId: "agy", cwd: cwd, state: .waiting, detail: message ?? "等待確認指令", ttlSeconds: 180)
        case "stop", "afteragent", "after_agent", "turn_complete", "sessionend", "session_end":
            return HookEvent(pid: pid, providerId: "agy", cwd: cwd, state: .idle, detail: message ?? "回合完成，等待輸入", ttlSeconds: 20)
        default:
            return nil
        }
    }

    private func firstNonEmptyString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private func parseInt32(_ raw: Any?) -> Int32? {
        if let n = raw as? Int32, n > 0 { return n }
        if let n = raw as? Int, n > 0 { return Int32(n) }
        if let n = raw as? NSNumber, n.int32Value > 0 { return n.int32Value }
        if let s = raw as? String, let n = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 { return n }
        return nil
    }

    private func expandTilde(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return home + String(path.dropFirst())
        }
        return path
    }
}
