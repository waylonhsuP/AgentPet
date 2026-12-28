import Foundation
import Combine
import Darwin

/// Coordinates periodic 2-second polling of live AI CLI agents and merges real-time Hook overrides.
@MainActor
public final class AgentMonitor: ObservableObject {
    @Published public private(set) var agents: [AgentInstance] = []
    @Published public var demoModeEnabled: Bool = false {
        didSet {
            refreshDisplayList()
        }
    }
    @Published public var avatarStyleMode: AvatarStyleMode {
        didSet {
            UserDefaults.standard.set(avatarStyleMode.rawValue, forKey: Self.avatarStyleModeKey)
            rerollAllAvatars()
        }
    }
    @Published public var dockLayoutMode: DockLayoutMode {
        didSet {
            UserDefaults.standard.set(dockLayoutMode.rawValue, forKey: Self.dockLayoutModeKey)
        }
    }

    private static let avatarStyleModeKey = "agentpet.avatarStyleMode"
    private static let dockLayoutModeKey = "agentpet.dockLayoutMode"

    private let registry: AgentRegistry
    private let scanner: ProcessScanner
    private let cwdResolver: CwdResolver
    private let pollInterval: TimeInterval

    private struct TrackedProcess: Sendable {
        let process: ProcessEntry
        let provider: any AgentProvider
        let cwd: String?
    }

    private var timer: Timer?
    private var tickCount: Int = 0
    private var isScanning = false
    private var lastMatchedProcesses: [TrackedProcess] = []
    private var liveAgents: [AgentInstance] = []
    private var hookOverrides: [HookOverride] = []
    private var avatarByAgentId: [String: PetAvatar] = [:]

    private struct HookOverride {
        let event: HookEvent
        let receivedAt: Date
        let expiresAt: Date
    }

    public init(
        registry: AgentRegistry = AgentRegistry(),
        scanner: ProcessScanner = ProcessScanner(),
        cwdResolver: CwdResolver = CwdResolver(),
        pollInterval: TimeInterval = 2.0
    ) {
        self.registry = registry
        self.scanner = scanner
        self.cwdResolver = cwdResolver
        self.pollInterval = pollInterval
        let savedRaw = UserDefaults.standard.string(forKey: Self.avatarStyleModeKey)
        self.avatarStyleMode = savedRaw.flatMap(AvatarStyleMode.init(rawValue:)) ?? .mixed
        let savedLayoutRaw = UserDefaults.standard.string(forKey: Self.dockLayoutModeKey)
        self.dockLayoutMode = savedLayoutRaw.flatMap(DockLayoutMode.init(rawValue:)) ?? .grid3
    }

    public func start() {
        stop()
        tickCount = 0
        scanOnce()
        // Tick at half the process poll interval (~1s): full ps+lsof every 2s, lightweight log re-check in between.
        let fastInterval = max(0.5, pollInterval / 2.0)
        timer = Timer.scheduledTimer(withTimeInterval: fastInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tickCount += 1
                if self.tickCount % 2 == 0 || self.lastMatchedProcesses.isEmpty {
                    self.scanOnce()
                } else {
                    self.refreshStatusesOnly()
                }
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Applies an incoming real-time Hook notification immediately (from Unix socket or localhost HTTP).
    public func applyHookEvent(_ event: HookEvent, now: Date = Date()) {
        let ttl = max(5.0, event.ttlSeconds ?? 30.0)
        let override = HookOverride(event: event, receivedAt: now, expiresAt: now.addingTimeInterval(ttl))

        // Replace any previous override targeting the same PID or (providerId + cwd).
        hookOverrides.removeAll { existing in
            if let pid = event.pid, existing.event.pid == pid {
                return true
            }
            if event.pid == nil,
               let provider = event.providerId,
               let cwd = event.cwd,
               existing.event.providerId == provider,
               existing.event.cwd == cwd {
                return true
            }
            return existing.expiresAt <= now
        }
        hookOverrides.append(override)
        refreshDisplayList(now: now)
    }

    /// Re-inspects local read-only logs for already-discovered processes without invoking `ps` or `lsof`.
    private func refreshStatusesOnly() {
        guard !isScanning, !lastMatchedProcesses.isEmpty else { return }
        isScanning = true

        let tracked = lastMatchedProcesses
        Task.detached(priority: .utility) {
            let now = Date()
            let instances = Self.buildInstances(from: tracked, now: now)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.liveAgents = instances
                self.isScanning = false
                self.refreshDisplayList(now: now)
            }
        }
    }

    /// Triggers an asynchronous background scan of `ps`, `lsof`, and local read-only logs.
    public func scanOnce() {
        guard !isScanning else { return }
        isScanning = true

        let registry = self.registry
        let scanner = self.scanner
        let cwdResolver = self.cwdResolver

        Task.detached(priority: .utility) {
            let now = Date()
            let processes = scanner.scan()

            var matched: [(process: ProcessEntry, provider: any AgentProvider)] = []
            for proc in processes {
                if let provider = registry.match(process: proc) {
                    matched.append((proc, provider))
                }
            }

            let cwds = cwdResolver.resolveCwds(for: matched.map { $0.process.pid })
            let tracked: [TrackedProcess] = matched.map { item in
                TrackedProcess(process: item.process, provider: item.provider, cwd: cwds[item.process.pid])
            }
            let finalInstances = Self.buildInstances(from: tracked, now: now)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastMatchedProcesses = tracked
                self.liveAgents = finalInstances
                self.isScanning = false
                self.refreshDisplayList(now: now)
            }
        }
    }

    private nonisolated static func buildInstances(
        from tracked: [TrackedProcess],
        now: Date
    ) -> [AgentInstance] {
        var instances: [AgentInstance] = []
        instances.reserveCapacity(tracked.count)

        for item in tracked {
            let label = CwdResolver.projectLabel(for: item.cwd, fallbackPid: item.process.pid)
            let snapshot = item.provider.inspectStatus(process: item.process, cwd: item.cwd, now: now)

            instances.append(
                AgentInstance(
                    pid: item.process.pid,
                    providerId: item.provider.id,
                    cliDisplayName: item.provider.displayName,
                    theme: item.provider.theme,
                    cwd: item.cwd,
                    projectLabel: label,
                    state: snapshot.state,
                    statusDetail: snapshot.detail,
                    statusSource: snapshot.source,
                    lastActivity: snapshot.lastActivity,
                    startedAt: item.process.startedAt,
                    launchArgs: item.process.args,
                    isDemo: false
                )
            )
        }

        // Stable ordering so characters don't jump around between refreshes.
        instances.sort { lhs, rhs in
            if lhs.providerId != rhs.providerId {
                return lhs.providerId < rhs.providerId
            }
            return lhs.pid < rhs.pid
        }
        return instances
    }

    /// Rerolls a single agent's avatar according to the current `avatarStyleMode`.
    public func rerollAvatar(for agentId: String) {
        let existing = Set(avatarByAgentId.values)
        avatarByAgentId[agentId] = PetAvatar.random(mode: avatarStyleMode, avoiding: existing)
        refreshDisplayList()
    }

    /// Assigns a specific avatar (such as a chosen anime character) to a single agent.
    public func setAvatar(_ avatar: PetAvatar, for agentId: String) {
        avatarByAgentId[agentId] = avatar
        refreshDisplayList()
    }

    /// Tracks which agent's mini chat drawer is currently open so incoming replies stay read.
    public var activeViewingAgentId: String? {
        didSet {
            if let id = activeViewingAgentId {
                markAsRead(agentId: id)
            }
        }
    }

    private var unreadTracker = UnreadStateTracker()

    /// Marks a single agent as read (called when opening its chat, focusing its window, or via right-click).
    public func markAsRead(agentId: String, now: Date = Date()) {
        let latestActivity = agents.first(where: { $0.id == agentId })?.lastActivity
            ?? liveAgents.first(where: { $0.id == agentId })?.lastActivity
        unreadTracker.markAsRead(agentId: agentId, lastActivity: latestActivity, now: now)
        refreshDisplayList(now: now)
    }

    /// Marks all currently active agents as read.
    public func markAllAsRead(now: Date = Date()) {
        unreadTracker.markAllAsRead(agents: agents, now: now)
        refreshDisplayList(now: now)
    }

    /// Rerolls all currently visible agents' avatars.
    public func rerollAllAvatars() {
        avatarByAgentId.removeAll()
        refreshDisplayList()
    }

    /// Sends SIGTERM (or SIGKILL when `force` is true) to terminate a live agent process
    /// and quickly rescans so the character disappears immediately.
    @discardableResult
    public func terminateAgent(_ agent: AgentInstance, force: Bool = false) -> Bool {
        guard !agent.isDemo else { return false }
        let pid = agent.pid
        guard pid > 1, pid != ProcessInfo.processInfo.processIdentifier else {
            return false
        }

        let sig: Int32 = force ? SIGKILL : SIGTERM
        let result = Darwin.kill(pid, sig)
        guard result == 0 else { return false }

        // Trigger quick rescans so the closed agent disappears almost immediately.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.scanOnce()
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.scanOnce()
        }
        return true
    }

    private func refreshDisplayList(now: Date = Date()) {
        hookOverrides.removeAll { $0.expiresAt <= now }

        let baseList = demoModeEnabled ? Self.demoAgents(now: now) : liveAgents

        // Prune exited agents from avatar & unread memory (preserve current active/demo IDs).
        let activeIds = Set(baseList.map(\.id))
        avatarByAgentId = avatarByAgentId.filter { activeIds.contains($0.key) }
        if !demoModeEnabled {
            unreadTracker.prune(keeping: activeIds)
        }

        agents = baseList.map { raw in
            let avatar = avatarForAgent(id: raw.id)
            let overridden = applyOverrides(to: raw, avatar: avatar)
            let hasUnread = unreadTracker.evaluate(
                agentId: overridden.id,
                state: overridden.state,
                lastActivity: overridden.lastActivity,
                isDemo: overridden.isDemo,
                demoDefaultUnread: overridden.hasUnread,
                isCurrentlyViewing: activeViewingAgentId == overridden.id,
                now: now
            )
            return AgentInstance(
                pid: overridden.pid,
                providerId: overridden.providerId,
                cliDisplayName: overridden.cliDisplayName,
                theme: overridden.theme,
                avatar: overridden.avatar,
                cwd: overridden.cwd,
                projectLabel: overridden.projectLabel,
                state: overridden.state,
                statusDetail: overridden.statusDetail,
                statusSource: overridden.statusSource,
                lastActivity: overridden.lastActivity,
                startedAt: overridden.startedAt,
                launchArgs: overridden.launchArgs,
                hasUnread: hasUnread,
                isDemo: overridden.isDemo
            )
        }
    }

    private func avatarForAgent(id: String) -> PetAvatar {
        if let existing = avatarByAgentId[id] {
            return existing
        }
        let used = Set(avatarByAgentId.values)
        let picked = PetAvatar.random(mode: avatarStyleMode, avoiding: used)
        avatarByAgentId[id] = picked
        return picked
    }

    private func applyOverrides(to agent: AgentInstance, avatar: PetAvatar) -> AgentInstance {
        guard let matched = hookOverrides.last(where: { item in
            let ev = item.event
            if let pid = ev.pid {
                return pid == agent.pid
            }
            let providerMatches = ev.providerId == nil || ev.providerId?.lowercased() == agent.providerId.lowercased()
            let cwdMatches = ev.cwd == nil || ev.cwd == agent.cwd
            return providerMatches && cwdMatches
        }) else {
            return AgentInstance(
                pid: agent.pid,
                providerId: agent.providerId,
                cliDisplayName: agent.cliDisplayName,
                theme: agent.theme,
                avatar: avatar,
                cwd: agent.cwd,
                projectLabel: agent.projectLabel,
                state: agent.state,
                statusDetail: agent.statusDetail,
                statusSource: agent.statusSource,
                lastActivity: agent.lastActivity,
                startedAt: agent.startedAt,
                launchArgs: agent.launchArgs,
                hasUnread: agent.hasUnread,
                isDemo: agent.isDemo
            )
        }

        return AgentInstance(
            pid: agent.pid,
            providerId: agent.providerId,
            cliDisplayName: agent.cliDisplayName,
            theme: agent.theme,
            avatar: avatar,
            cwd: agent.cwd,
            projectLabel: agent.projectLabel,
            state: matched.event.state,
            statusDetail: matched.event.detail ?? "即時 Hook 通知",
            statusSource: "hook",
            lastActivity: matched.receivedAt,
            startedAt: agent.startedAt,
            launchArgs: agent.launchArgs,
            hasUnread: agent.hasUnread,
            isDemo: agent.isDemo
        )
    }

    /// Sample agents showing all 4 visual states (working, waiting, idle+unread, idle+read).
    public static func demoAgents(now: Date = Date()) -> [AgentInstance] {
        [
            AgentInstance(
                pid: 10001,
                providerId: "claude",
                cliDisplayName: "Claude Code",
                theme: .claude,
                cwd: "/Users/demo/Workspace/AgentPet",
                projectLabel: "AgentPet",
                state: .working,
                statusDetail: "呼叫 Edit（1s 前）",
                statusSource: "demo",
                lastActivity: now,
                hasUnread: false,
                isDemo: true
            ),
            AgentInstance(
                pid: 10002,
                providerId: "agy",
                cliDisplayName: "Antigravity (agy)",
                theme: .agy,
                cwd: "/Users/demo/Workspace/api-server",
                projectLabel: "api-server",
                state: .waiting,
                statusDetail: "等待確認指令（14s 前）",
                statusSource: "demo",
                lastActivity: now.addingTimeInterval(-14),
                hasUnread: true,
                isDemo: true
            ),
            AgentInstance(
                pid: 10003,
                providerId: "codex",
                cliDisplayName: "Codex CLI",
                theme: .codex,
                cwd: "/Users/demo/Workspace/notify-server",
                projectLabel: "notify-server",
                state: .idle,
                statusDetail: "有未讀回覆（2m 前）",
                statusSource: "demo",
                lastActivity: now.addingTimeInterval(-120),
                hasUnread: true,
                isDemo: true
            ),
            AgentInstance(
                pid: 10004,
                providerId: "claude",
                cliDisplayName: "Claude Code",
                theme: .claude,
                cwd: "/Users/demo/Workspace/docs-site",
                projectLabel: "docs-site",
                state: .idle,
                statusDetail: "已閒置（6m 前）",
                statusSource: "demo",
                lastActivity: now.addingTimeInterval(-360),
                hasUnread: false,
                isDemo: true
            )
        ]
    }
}
