import XCTest
import Foundation
@testable import AgentPetCore

final class LauncherAndMessengerTests: XCTestCase {
    private func makeAgent(
        pid: Int32,
        providerId: String = "claude",
        projectLabel: String = "AgentPet",
        state: AgentState = .idle,
        statusDetail: String = "等待輸入",
        lastActivity: Date? = nil,
        startedAt: Date? = nil,
        hasUnread: Bool = false,
        hasError: Bool = false,
        pendingApprovalCount: Int = 0,
        lastMessagePreview: String? = nil
    ) -> AgentInstance {
        AgentInstance(
            pid: pid,
            providerId: providerId,
            cliDisplayName: providerId == "codex" ? "Codex CLI" : "Claude Code",
            theme: providerId == "codex" ? .codex : .claude,
            cwd: "/Users/dev/\(projectLabel)",
            projectLabel: projectLabel,
            state: state,
            statusDetail: statusDetail,
            statusSource: "test",
            lastActivity: lastActivity,
            startedAt: startedAt,
            hasUnread: hasUnread,
            hasError: hasError,
            pendingApprovalCount: pendingApprovalCount,
            lastMessagePreview: lastMessagePreview
        )
    }

    func testLauncherModeAndMessengerLayoutDefaultsAndPersistence() throws {
        let suiteName = "agentpet.tests.launcher.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Defaults when unset
        XCTAssertEqual(LauncherMode.defaultMode, .pet)
        XCTAssertEqual(LauncherMode.load(from: defaults), .pet)
        XCTAssertEqual(MessengerLayout.defaultLayout, .compactRail)
        XCTAssertEqual(MessengerLayout.load(from: defaults), .compactRail)

        // Save and restore LauncherMode
        LauncherMode.messenger.save(to: defaults)
        XCTAssertEqual(LauncherMode.load(from: defaults), .messenger)
        XCTAssertEqual(LauncherMode.messenger.toggled, .pet)
        XCTAssertEqual(LauncherMode.pet.toggled, .messenger)

        // Save and restore MessengerLayout
        MessengerLayout.expandedList.save(to: defaults)
        XCTAssertEqual(MessengerLayout.load(from: defaults), .expandedList)
        XCTAssertEqual(MessengerLayout.compactRail.toggled, .expandedList)
        XCTAssertEqual(MessengerLayout.expandedList.toggled, .compactRail)
        XCTAssertEqual(MessengerLayout.compactRail.panelWidth, 68)
        XCTAssertEqual(MessengerLayout.expandedList.panelWidth, 308)

        // Invalid persisted raw values fall back cleanly to defaults
        defaults.set("invalid_mode", forKey: LauncherMode.storageKey)
        defaults.set("invalid_layout", forKey: MessengerLayout.storageKey)
        XCTAssertEqual(LauncherMode.load(from: defaults), .pet)
        XCTAssertEqual(MessengerLayout.load(from: defaults), .compactRail)

        // Codable JSON roundtrip
        let encodedMode = try JSONEncoder().encode(LauncherMode.messenger)
        XCTAssertEqual(try JSONDecoder().decode(LauncherMode.self, from: encodedMode), .messenger)

        let encodedLayout = try JSONEncoder().encode(MessengerLayout.expandedList)
        XCTAssertEqual(try JSONDecoder().decode(MessengerLayout.self, from: encodedLayout), .expandedList)
    }

    func testMessengerWidthTransitionStaysAnchoredToCloserScreenEdge() {
        // Panel pinned near right edge of 1440px screen: expanding 68 -> 308 keeps right edge fixed
        let expandedRightX = MessengerPanelGeometry.originXAfterWidthChange(
            currentOriginX: 1358,
            currentWidth: 68,
            newWidth: 308,
            visibleMinX: 0,
            visibleMaxX: 1440,
            margin: 8
        )
        XCTAssertEqual(expandedRightX, 1118) // 1358 + 68 - 308 = 1118 (right edge still 1426)

        // Collapsing 308 -> 68 keeps right edge fixed back at 1358
        let collapsedRightX = MessengerPanelGeometry.originXAfterWidthChange(
            currentOriginX: 1118,
            currentWidth: 308,
            newWidth: 68,
            visibleMinX: 0,
            visibleMaxX: 1440,
            margin: 8
        )
        XCTAssertEqual(collapsedRightX, 1358)

        // Panel pinned near left edge: expanding 68 -> 308 keeps left edge fixed
        let expandedLeftX = MessengerPanelGeometry.originXAfterWidthChange(
            currentOriginX: 14,
            currentWidth: 68,
            newWidth: 308,
            visibleMinX: 0,
            visibleMaxX: 1440,
            margin: 8
        )
        XCTAssertEqual(expandedLeftX, 14)

        // Clamping on secondary negative-X monitor when dragged past left margin
        let clampedX = MessengerPanelGeometry.originXAfterWidthChange(
            currentOriginX: -1930,
            currentWidth: 68,
            newWidth: 308,
            visibleMinX: -1920,
            visibleMaxX: 0,
            margin: 8
        )
        XCTAssertEqual(clampedX, -1912)
    }

    func testMessengerContactSortingAndSearchFiltering() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let idleOld = makeAgent(
            pid: 101,
            projectLabel: "LegacyRepo",
            state: .idle,
            lastActivity: base.addingTimeInterval(-300),
            lastMessagePreview: "已完成舊版遷移"
        )
        let workingNew = makeAgent(
            pid: 102,
            projectLabel: "Frontend",
            state: .working,
            statusDetail: "正在編譯 Vite",
            lastActivity: base.addingTimeInterval(-10)
        )
        let errorAgent = makeAgent(
            pid: 103,
            providerId: "codex",
            projectLabel: "Payments",
            state: .idle,
            statusDetail: "協定通訊錯誤：EOF",
            lastActivity: base.addingTimeInterval(-200)
        )
        let waitingOlder = makeAgent(
            pid: 104,
            projectLabel: "Infra",
            state: .waiting,
            statusDetail: "等待確認：Bash",
            lastActivity: base.addingTimeInterval(-120),
            pendingApprovalCount: 2
        )
        let waitingNewer = makeAgent(
            pid: 105,
            projectLabel: "CoreAPI",
            state: .waiting,
            statusDetail: "等待確認：Write",
            lastActivity: base.addingTimeInterval(-40),
            pendingApprovalCount: 1
        )
        let idleUnreadNewest = makeAgent(
            pid: 106,
            projectLabel: "Docs",
            state: .idle,
            lastActivity: base.addingTimeInterval(-5),
            hasUnread: true,
            lastMessagePreview: "README 更新完成"
        )

        let sorted = MessengerAggregator.buildContacts(
            from: [idleOld, workingNew, errorAgent, waitingOlder, waitingNewer, idleUnreadNewest]
        )

        // Expected order:
        // 1. waitingPermission (newest first: 105, then 104)
        // 2. error (103)
        // 3. thinking / idle by latest activity desc (106 at -5s, 102 at -10s, 101 at -300s)
        XCTAssertEqual(sorted.map(\.agent.pid), [105, 104, 103, 106, 102, 101])
        XCTAssertEqual(sorted[0].status, .waitingPermission)
        XCTAssertEqual(sorted[1].badgeCount, 2)
        XCTAssertTrue(sorted[1].isUrgentBadge)
        XCTAssertEqual(sorted[2].status, .error)
        XCTAssertTrue(sorted[2].isUrgentBadge)
        XCTAssertEqual(sorted[3].badgeCount, 1)
        XCTAssertFalse(sorted[3].isUrgentBadge)
        XCTAssertEqual(sorted[3].previewText, "README 更新完成")
        XCTAssertEqual(sorted[4].status, .thinking)
        XCTAssertEqual(sorted[5].badgeCount, 0)

        // Search filtering matches project label, provider, or preview text case-insensitively
        let codexFiltered = MessengerAggregator.buildContacts(
            from: [idleOld, workingNew, errorAgent, waitingNewer],
            searchQuery: "CODEX"
        )
        XCTAssertEqual(codexFiltered.map(\.agent.pid), [103])

        let previewFiltered = MessengerAggregator.buildContacts(
            from: [idleOld, idleUnreadNewest],
            searchQuery: "readme"
        )
        XCTAssertEqual(previewFiltered.map(\.agent.pid), [106])
    }

    func testNotificationPriorityAcrossEdgeStates() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Empty list -> .none
        XCTAssertEqual(MessengerAggregator.summarizeNotifications(from: [AgentInstance]()), .empty)

        // 2. Only read idle + working -> .none
        let calm = [
            makeAgent(pid: 1, state: .idle, lastActivity: base, hasUnread: false),
            makeAgent(pid: 2, state: .working, statusDetail: "運作中", lastActivity: base, hasUnread: false)
        ]
        let calmSummary = MessengerAggregator.summarizeNotifications(from: calm)
        XCTAssertEqual(calmSummary.urgency, .none)
        XCTAssertFalse(calmSummary.hasPending)
        XCTAssertEqual(calmSummary.totalPendingCount, 0)
        XCTAssertNil(calmSummary.targetAgentId)

        // 3. Multiple unread -> picks newest unread
        let unreadOlder = makeAgent(pid: 10, state: .idle, lastActivity: base.addingTimeInterval(-60), hasUnread: true)
        let unreadNewer = makeAgent(pid: 11, state: .idle, lastActivity: base.addingTimeInterval(-10), hasUnread: true)
        let unreadSummary = MessengerAggregator.summarizeNotifications(from: [unreadOlder, unreadNewer])
        XCTAssertEqual(unreadSummary.urgency, .unread)
        XCTAssertEqual(unreadSummary.unreadCount, 2)
        XCTAssertEqual(unreadSummary.totalPendingCount, 2)
        XCTAssertEqual(unreadSummary.targetAgentId, unreadNewer.id)

        // 4. Error beats newer unread
        let errorOlder = makeAgent(
            pid: 20,
            state: .idle,
            statusDetail: "Tool execution failed",
            lastActivity: base.addingTimeInterval(-120),
            hasUnread: false
        )
        let errorSummary = MessengerAggregator.summarizeNotifications(from: [unreadNewer, errorOlder])
        XCTAssertEqual(errorSummary.urgency, .error)
        XCTAssertEqual(errorSummary.errorCount, 1)
        XCTAssertEqual(errorSummary.unreadCount, 1)
        XCTAssertEqual(errorSummary.totalPendingCount, 2)
        XCTAssertEqual(errorSummary.targetAgentId, errorOlder.id)

        // 5. Waiting permission beats both error and newer unread (and picks newest waiting permission)
        let waitingOlder = makeAgent(
            pid: 30,
            state: .waiting,
            statusDetail: "等待確認：Bash",
            lastActivity: base.addingTimeInterval(-300),
            pendingApprovalCount: 1
        )
        let waitingNewerViaCount = makeAgent(
            pid: 31,
            state: .idle, // pendingApprovalCount > 0 still classifies as waitingPermission
            statusDetail: "權限待核准",
            lastActivity: base.addingTimeInterval(-150),
            pendingApprovalCount: 2
        )
        let topSummary = MessengerAggregator.summarizeNotifications(
            from: [unreadNewer, errorOlder, waitingOlder, waitingNewerViaCount]
        )
        XCTAssertEqual(topSummary.urgency, .waitingPermission)
        XCTAssertEqual(topSummary.waitingPermissionCount, 2)
        XCTAssertEqual(topSummary.errorCount, 1)
        XCTAssertEqual(topSummary.unreadCount, 1)
        XCTAssertEqual(topSummary.totalPendingCount, 4)
        XCTAssertEqual(topSummary.targetAgentId, waitingNewerViaCount.id)
    }

    func testMessengerTimestampFormatting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_700_050_000) // 2023-11-15 12:06:40 UTC

        XCTAssertEqual(MessengerAggregator.formatTimestamp(nil, now: now, calendar: calendar), "")
        XCTAssertEqual(
            MessengerAggregator.formatTimestamp(now.addingTimeInterval(-20), now: now, calendar: calendar),
            "剛剛"
        )
        XCTAssertEqual(
            MessengerAggregator.formatTimestamp(now.addingTimeInterval(-300), now: now, calendar: calendar),
            "5m"
        )
        XCTAssertEqual(
            MessengerAggregator.formatTimestamp(now.addingTimeInterval(-7200), now: now, calendar: calendar),
            "10:06"
        )
        XCTAssertEqual(
            MessengerAggregator.formatTimestamp(now.addingTimeInterval(-86_400), now: now, calendar: calendar),
            "昨天"
        )
        XCTAssertEqual(
            MessengerAggregator.formatTimestamp(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar),
            "11/12"
        )
    }

    func testErrorClassificationGuardsAgainstFalsePositives() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Working tasks mentioning error/failure keywords must remain .thinking and never hijack notifications
        let grepErrorWorking = makeAgent(
            pid: 201,
            projectLabel: "Logs",
            state: .working,
            statusDetail: "呼叫 Bash: grep error logs",
            lastActivity: base.addingTimeInterval(-20)
        )
        let fixLoginWorking = makeAgent(
            pid: 202,
            projectLabel: "Auth",
            state: .working,
            statusDetail: "修復登入失敗 bug",
            lastActivity: base.addingTimeInterval(-15)
        )
        let retryWorking = makeAgent(
            pid: 203,
            projectLabel: "Retry",
            state: .working,
            statusDetail: "Error: transient retry in progress",
            lastActivity: base.addingTimeInterval(-10)
        )
        // Idle tasks mentioning error words mid-sentence (not structured error prefixes) must remain .idle
        let idleMentioningFailure = makeAgent(
            pid: 204,
            projectLabel: "DoneAuth",
            state: .idle,
            statusDetail: "已完成修復登入失敗 bug",
            lastActivity: base.addingTimeInterval(-30)
        )
        let idleUnread = makeAgent(
            pid: 205,
            projectLabel: "UnreadRepo",
            state: .idle,
            statusDetail: "回合完成，等待輸入",
            lastActivity: base.addingTimeInterval(-25),
            hasUnread: true
        )

        XCTAssertEqual(MessengerAggregator.classifyStatus(for: grepErrorWorking), .thinking)
        XCTAssertEqual(MessengerAggregator.classifyStatus(for: fixLoginWorking), .thinking)
        XCTAssertEqual(MessengerAggregator.classifyStatus(for: retryWorking), .thinking)
        XCTAssertEqual(MessengerAggregator.classifyStatus(for: idleMentioningFailure), .idle)

        // Notification summary must remain .unread pointing to idleUnread (never falsely promoted to .error)
        let nonErrorSummary = MessengerAggregator.summarizeNotifications(
            from: [grepErrorWorking, fixLoginWorking, retryWorking, idleMentioningFailure, idleUnread]
        )
        XCTAssertEqual(nonErrorSummary.urgency, .unread)
        XCTAssertEqual(nonErrorSummary.errorCount, 0)
        XCTAssertEqual(nonErrorSummary.targetAgentId, idleUnread.id)

        // Contact sorting keeps normal recency order without pinning working tasks to top as errors
        let sorted = MessengerAggregator.buildContacts(
            from: [grepErrorWorking, fixLoginWorking, retryWorking, idleMentioningFailure, idleUnread]
        )
        XCTAssertEqual(sorted.map(\.agent.pid), [203, 202, 201, 205, 204])
        XCTAssertTrue(sorted.allSatisfy { $0.status != .error })

        // Explicit hasError flag and structured error prefixes on idle agents are classified as .error
        let explicitFlagError = makeAgent(
            pid: 206,
            state: .idle,
            statusDetail: "自訂異常狀態",
            lastActivity: base.addingTimeInterval(-60),
            hasError: true
        )
        let structuredPrefixError = makeAgent(
            pid: 207,
            state: .idle,
            statusDetail: "Error: rate limit exceeded",
            lastActivity: base.addingTimeInterval(-50)
        )
        let chinesePrefixError = makeAgent(
            pid: 208,
            state: .idle,
            statusDetail: "執行失敗：exit 1",
            lastActivity: base.addingTimeInterval(-40)
        )

        XCTAssertEqual(MessengerAggregator.classifyStatus(for: explicitFlagError), .error)
        XCTAssertEqual(MessengerAggregator.classifyStatus(for: structuredPrefixError), .error)
        XCTAssertEqual(MessengerAggregator.classifyStatus(for: chinesePrefixError), .error)
    }
}
