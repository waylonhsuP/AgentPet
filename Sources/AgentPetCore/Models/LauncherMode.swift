import Foundation

/// Two mutually exclusive desktop entry experiences sharing the exact same Chat panel and Agent state.
public enum LauncherMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case pet
    case messenger

    public static let defaultMode: LauncherMode = .pet
    public static let storageKey = "agentpet.launcherMode"

    public var displayName: String {
        switch self {
        case .pet: return "桌寵模式（Pet）"
        case .messenger: return "通訊模式（Messenger）"
        }
    }

    public var shortLabel: String {
        switch self {
        case .pet: return "桌寵"
        case .messenger: return "通訊"
        }
    }

    public var toggled: LauncherMode {
        self == .pet ? .messenger : .pet
    }

    public static func load(
        from defaults: UserDefaults = .standard,
        key: String = storageKey
    ) -> LauncherMode {
        guard let raw = defaults.string(forKey: key),
              let parsed = LauncherMode(rawValue: raw) else {
            return defaultMode
        }
        return parsed
    }

    public func save(
        to defaults: UserDefaults = .standard,
        key: String = storageKey
    ) {
        defaults.set(rawValue, forKey: key)
    }
}

/// Width state for the Telegram-style Messenger launcher (`compactRail` default vs `expandedList`).
public enum MessengerLayout: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case compactRail
    case expandedList

    public static let defaultLayout: MessengerLayout = .compactRail
    public static let storageKey = "agentpet.messengerLayout"

    public var displayName: String {
        switch self {
        case .compactRail:  return "圓形頭像列（精簡）"
        case .expandedList: return "展開聯絡人清單"
        }
    }

    public var panelWidth: Double {
        switch self {
        case .compactRail:  return 68
        case .expandedList: return 308
        }
    }

    public var toggled: MessengerLayout {
        self == .compactRail ? .expandedList : .compactRail
    }

    public static func load(
        from defaults: UserDefaults = .standard,
        key: String = storageKey
    ) -> MessengerLayout {
        guard let raw = defaults.string(forKey: key),
              let parsed = MessengerLayout(rawValue: raw) else {
            return defaultLayout
        }
        return parsed
    }

    public func save(
        to defaults: UserDefaults = .standard,
        key: String = storageKey
    ) {
        defaults.set(rawValue, forKey: key)
    }
}

/// Pure geometry helper keeping the Messenger panel anchored to its closer horizontal screen edge
/// when toggling between `compactRail` and `expandedList`, clamped within the screen's visible frame.
public enum MessengerPanelGeometry {
    public static func originXAfterWidthChange(
        currentOriginX: Double,
        currentWidth: Double,
        newWidth: Double,
        visibleMinX: Double,
        visibleMaxX: Double,
        margin: Double = 8
    ) -> Double {
        let minAllowedX = visibleMinX + margin
        let maxAllowedX = max(minAllowedX, visibleMaxX - newWidth - margin)
        let distToLeft = abs(currentOriginX - visibleMinX)
        let distToRight = abs(visibleMaxX - (currentOriginX + currentWidth))
        let desiredX = distToRight <= distToLeft
            ? (currentOriginX + currentWidth - newWidth)
            : currentOriginX
        return min(max(desiredX, minAllowedX), maxAllowedX)
    }
}

/// Visual status classification for a Telegram-style Messenger contact row.
public enum MessengerRowStatus: String, Equatable, Hashable, Sendable {
    case waitingPermission
    case error
    case thinking
    case idle

    /// Sort tier where lower numbers are pinned closer to the top.
    public var sortTier: Int {
        switch self {
        case .waitingPermission: return 0
        case .error: return 1
        case .thinking, .idle: return 2
        }
    }

    public var isUrgent: Bool {
        self == .waitingPermission || self == .error
    }
}

/// Pure value-type row model for the Messenger contact list.
public struct MessengerContactSummary: Identifiable, Equatable, Sendable {
    public var id: String { agent.id }

    public let agent: AgentInstance
    public let status: MessengerRowStatus
    public let previewText: String
    public let pendingPermissionCount: Int
    public let badgeCount: Int
    public let isUrgentBadge: Bool
    public let sortTimestamp: Date

    public init(
        agent: AgentInstance,
        status: MessengerRowStatus,
        previewText: String,
        pendingPermissionCount: Int,
        badgeCount: Int,
        isUrgentBadge: Bool,
        sortTimestamp: Date
    ) {
        self.agent = agent
        self.status = status
        self.previewText = previewText
        self.pendingPermissionCount = pendingPermissionCount
        self.badgeCount = badgeCount
        self.isUrgentBadge = isUrgentBadge
        self.sortTimestamp = sortTimestamp
    }
}

/// Notification urgency level ordered from lowest to highest priority.
public enum NotificationUrgency: Int, Comparable, Equatable, Hashable, Sendable {
    case none = 0
    case unread = 1
    case error = 2
    case waitingPermission = 3

    public static func < (lhs: NotificationUrgency, rhs: NotificationUrgency) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var isHighPriority: Bool {
        self == .waitingPermission || self == .error
    }
}

/// Aggregated notification state driving both the Launcher Notification Icon and Menu Bar indicator.
public struct NotificationSummary: Equatable, Sendable {
    public let urgency: NotificationUrgency
    public let waitingPermissionCount: Int
    public let errorCount: Int
    public let unreadCount: Int
    public let totalPendingCount: Int
    public let targetAgentId: String?

    public var hasPending: Bool { urgency != .none }
    public var attentionCount: Int { waitingPermissionCount + errorCount }

    public init(
        urgency: NotificationUrgency,
        waitingPermissionCount: Int,
        errorCount: Int,
        unreadCount: Int,
        totalPendingCount: Int,
        targetAgentId: String?
    ) {
        self.urgency = urgency
        self.waitingPermissionCount = waitingPermissionCount
        self.errorCount = errorCount
        self.unreadCount = unreadCount
        self.totalPendingCount = totalPendingCount
        self.targetAgentId = targetAgentId
    }

    public static let empty = NotificationSummary(
        urgency: .none,
        waitingPermissionCount: 0,
        errorCount: 0,
        unreadCount: 0,
        totalPendingCount: 0,
        targetAgentId: nil
    )
}

/// Pure, platform-agnostic contact sorting, preview extraction, timestamp formatting,
/// and notification prioritization logic shared across Messenger and Pet UI shells.
public enum MessengerAggregator {
    private static let errorPrefixes: [String] = [
        "error:", "error：",
        "fatal:", "fatal：",
        "exception:", "exception：",
        "failed:", "failed：",
        "tool execution failed",
        "execution failed",
        "command failed",
        "錯誤:", "錯誤：",
        "失敗:", "失敗：",
        "異常:", "異常：",
        "協定通訊錯誤",
        "執行失敗",
        "啟動失敗",
        "權限被拒"
    ]

    public static func isErrorStatusDetail(_ detail: String) -> Bool {
        let lower = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return errorPrefixes.contains { lower.hasPrefix($0) }
    }

    public static func classifyStatus(for agent: AgentInstance) -> MessengerRowStatus {
        if agent.pendingApprovalCount > 0 || agent.state == .waiting {
            return .waitingPermission
        }
        if agent.state == .working {
            return .thinking
        }
        if agent.hasError || isErrorStatusDetail(agent.statusDetail) {
            return .error
        }
        return .idle
    }

    public static func previewText(for agent: AgentInstance, status: MessengerRowStatus) -> String {
        let cleanedDetail = collapseSingleLine(agent.statusDetail)
        let cleanedMessage = agent.lastMessagePreview.map(collapseSingleLine) ?? ""

        switch status {
        case .waitingPermission:
            if !cleanedDetail.isEmpty { return cleanedDetail }
            return "等待權限確認..."
        case .error:
            if !cleanedDetail.isEmpty { return cleanedDetail }
            return !cleanedMessage.isEmpty ? cleanedMessage : "發生錯誤，點擊查看"
        case .thinking:
            if !cleanedMessage.isEmpty { return cleanedMessage }
            if !cleanedDetail.isEmpty && cleanedDetail != "運作中" { return cleanedDetail }
            return "正在執行..."
        case .idle:
            if !cleanedMessage.isEmpty { return cleanedMessage }
            if !cleanedDetail.isEmpty { return cleanedDetail }
            return "等待輸入"
        }
    }

    /// Builds sorted Telegram-style contact rows:
    /// 1. Waiting permission / error rows pinned to top (`waitingPermission` before `error`).
    /// 2. Remaining rows sorted by latest activity timestamp descending.
    /// 3. Deterministic tie-breaker by `agent.id` ascending.
    public static func buildContacts(
        from agents: [AgentInstance],
        searchQuery: String = ""
    ) -> [MessengerContactSummary] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let rows: [MessengerContactSummary] = agents.compactMap { agent in
            let status = classifyStatus(for: agent)
            let preview = previewText(for: agent, status: status)

            if !trimmedQuery.isEmpty {
                let matches = agent.projectLabel.lowercased().contains(trimmedQuery)
                    || agent.cliDisplayName.lowercased().contains(trimmedQuery)
                    || agent.providerId.lowercased().contains(trimmedQuery)
                    || (agent.cwd?.lowercased().contains(trimmedQuery) ?? false)
                    || preview.lowercased().contains(trimmedQuery)
                guard matches else { return nil }
            }

            let pendingPerms = agent.pendingApprovalCount > 0
                ? agent.pendingApprovalCount
                : (status == .waitingPermission ? 1 : 0)

            let badgeCount: Int
            let isUrgent: Bool
            switch status {
            case .waitingPermission:
                badgeCount = max(1, pendingPerms)
                isUrgent = true
            case .error:
                badgeCount = 1
                isUrgent = true
            case .thinking, .idle:
                badgeCount = agent.hasUnread ? 1 : 0
                isUrgent = false
            }

            let timestamp = agent.lastActivity ?? agent.startedAt ?? .distantPast
            return MessengerContactSummary(
                agent: agent,
                status: status,
                previewText: preview,
                pendingPermissionCount: pendingPerms,
                badgeCount: badgeCount,
                isUrgentBadge: isUrgent,
                sortTimestamp: timestamp
            )
        }

        return rows.sorted { lhs, rhs in
            if lhs.status.sortTier != rhs.status.sortTier {
                return lhs.status.sortTier < rhs.status.sortTier
            }
            if lhs.sortTimestamp != rhs.sortTimestamp {
                return lhs.sortTimestamp > rhs.sortTimestamp
            }
            return lhs.id < rhs.id
        }
    }

    /// Aggregates notification counts and computes the click-jump target with strict priority:
    /// `waitingPermission` > `error` > newest unread (each tier newest-first).
    public static func summarizeNotifications(from agents: [AgentInstance]) -> NotificationSummary {
        summarizeNotifications(from: buildContacts(from: agents))
    }

    public static func summarizeNotifications(from contacts: [MessengerContactSummary]) -> NotificationSummary {
        guard !contacts.isEmpty else { return .empty }

        let waitingRows = contacts.filter { $0.status == .waitingPermission }
            .sorted(by: compareRecency)
        let errorRows = contacts.filter { $0.status == .error }
            .sorted(by: compareRecency)
        let unreadRows = contacts.filter { $0.agent.hasUnread }
            .sorted(by: compareRecency)

        let totalPendingIds = Set(
            waitingRows.map(\.id) + errorRows.map(\.id) + unreadRows.map(\.id)
        )

        let urgency: NotificationUrgency
        let targetId: String?
        if let firstWaiting = waitingRows.first {
            urgency = .waitingPermission
            targetId = firstWaiting.id
        } else if let firstError = errorRows.first {
            urgency = .error
            targetId = firstError.id
        } else if let firstUnread = unreadRows.first {
            urgency = .unread
            targetId = firstUnread.id
        } else {
            urgency = .none
            targetId = nil
        }

        return NotificationSummary(
            urgency: urgency,
            waitingPermissionCount: waitingRows.count,
            errorCount: errorRows.count,
            unreadCount: unreadRows.count,
            totalPendingCount: totalPendingIds.count,
            targetAgentId: targetId
        )
    }

    /// Formats a Telegram-style compact timestamp (`剛剛`, `5m`, `20:52`, `昨天`, `12/28`).
    public static func formatTimestamp(
        _ date: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard let date, date != .distantPast else { return "" }
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            return "剛剛"
        }
        if elapsed < 3600 {
            let minutes = max(1, Int(elapsed / 60))
            return "\(minutes)m"
        }
        if calendar.isDate(date, inSameDayAs: now) {
            let comps = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天"
        }
        let comps = calendar.dateComponents([.month, .day], from: date)
        return String(format: "%02d/%02d", comps.month ?? 1, comps.day ?? 1)
    }

    private static func compareRecency(_ lhs: MessengerContactSummary, _ rhs: MessengerContactSummary) -> Bool {
        if lhs.sortTimestamp != rhs.sortTimestamp {
            return lhs.sortTimestamp > rhs.sortTimestamp
        }
        return lhs.id < rhs.id
    }

    private static func collapseSingleLine(_ raw: String) -> String {
        let single = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > 120 else { return single }
        return String(single.prefix(119)) + "…"
    }
}
