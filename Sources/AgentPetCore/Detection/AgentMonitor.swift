import Foundation
import Combine
import Darwin

/// Coordinates periodic 2-second polling of live AI CLI agents and merges real-time Hook overrides.
@MainActor
public final class AgentMonitor: ObservableObject {
    @Published public private(set) var agents: [AgentInstance] = []
    @Published public var demoModeEnabled: Bool = false { didSet { refreshDisplayList() } }
    @Published public var avatarStyleMode: AvatarStyleMode {
        didSet {
            UserDefaults.standard.set(avatarStyleMode.rawValue, forKey: Self.avatarStyleModeKey)
            rerollAllAvatars()
        }
    }
    @Published public var dockLayoutMode: DockLayoutMode {
        didSet { UserDefaults.standard.set(dockLayoutMode.rawValue, forKey: Self.dockLayoutModeKey) }
    }

    public var activeViewingAgentId: String? {
        didSet { if let id = activeViewingAgentId { markAsRead(agentId: id) } }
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
    private struct HookOverride {
        let event: HookEvent
        let receivedAt: Date
        let expiresAt: Date
    }

    private var timer: Timer?
    private var tickCount = 0
    private var isScanning = false
    private var lastMatchedProcesses: [TrackedProcess] = []
    private var liveAgents: [AgentInstance] = []
    private var hookOverrides: [HookOverride] = []
    private final class AgentsSnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [AgentInstance] = []
        func get() -> [AgentInstance] { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ newValue: [AgentInstance]) { lock.lock(); value = newValue; lock.unlock() }
    }

    private final class ObserverTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UUID?
        func set(_ newToken: UUID?) { lock.lock(); token = newToken; lock.unlock() }
        func take() -> UUID? { lock.lock(); defer { lock.unlock() }; let t = token; token = nil; return t }
    }

    private var avatarByAgentId: [String: PetAvatar] = [:]
    private var unreadTracker = UnreadStateTracker()
    private let snapshotBox = AgentsSnapshotBox()
    private let observerTokenBox = ObserverTokenBox()

    /// Thread-safe snapshot of the most recently published agents list for background control-plane queries.
    public nonisolated func currentAgentsSnapshot() -> [AgentInstance] {
        snapshotBox.get()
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
        self.avatarStyleMode = UserDefaults.standard.string(forKey: Self.avatarStyleModeKey).flatMap(AvatarStyleMode.init(rawValue:)) ?? .mixed
        self.dockLayoutMode = UserDefaults.standard.string(forKey: Self.dockLayoutModeKey).flatMap(DockLayoutMode.init(rawValue:)) ?? .grid3
        let token = StructuredWorkerRegistry.shared.addChangeObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDisplayList()
            }
        }
        observerTokenBox.set(token)
    }

    deinit {
        if let token = observerTokenBox.take() {
            StructuredWorkerRegistry.shared.removeChangeObserver(token)
        }
    }

    public func start() {
        stop()
        tickCount = 0
        scanOnce()
        timer = Timer.scheduledTimer(withTimeInterval: max(0.5, pollInterval / 2.0), repeats: true) { [weak self] _ in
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

    public func applyHookEvent(_ event: HookEvent, now: Date = Date()) {
        let ttl = max(5.0, event.ttlSeconds ?? 30.0)
        hookOverrides.removeAll { existing in
            if let pid = event.pid, existing.event.pid == pid { return true }
            if event.pid == nil, let p = event.providerId, let c = event.cwd,
               existing.event.providerId == p, existing.event.cwd == c { return true }
            return existing.expiresAt <= now
        }
        hookOverrides.append(HookOverride(event: event, receivedAt: now, expiresAt: now.addingTimeInterval(ttl)))
        refreshDisplayList(now: now)
    }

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

    public func scanOnce() {
        guard !isScanning else { return }
        isScanning = true
        let (registry, scanner, cwdResolver) = (self.registry, self.scanner, self.cwdResolver)

        Task.detached(priority: .utility) {
            let now = Date()
            let matched = scanner.scan().compactMap { proc in
                registry.match(process: proc).map { (process: proc, provider: $0) }
            }
            let cwds = cwdResolver.resolveCwds(for: matched.map(\.process.pid))
            let tracked = matched.map { TrackedProcess(process: $0.process, provider: $0.provider, cwd: cwds[$0.process.pid]) }
            let instances = Self.buildInstances(from: tracked, now: now)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastMatchedProcesses = tracked
                self.liveAgents = instances
                self.isScanning = false
                self.refreshDisplayList(now: now)
            }
        }
    }

    private nonisolated static func buildInstances(from tracked: [TrackedProcess], now: Date) -> [AgentInstance] {
        tracked.map { item in
            let snap = item.provider.inspectStatus(process: item.process, cwd: item.cwd, now: now)
            return AgentInstance(
                pid: item.process.pid, providerId: item.provider.id, cliDisplayName: item.provider.displayName,
                theme: item.provider.theme, cwd: item.cwd,
                projectLabel: CwdResolver.projectLabel(for: item.cwd, fallbackPid: item.process.pid),
                state: snap.state, statusDetail: snap.detail, statusSource: snap.source,
                lastActivity: snap.lastActivity, startedAt: item.process.startedAt, launchArgs: item.process.args
            )
        }.sorted { $0.providerId != $1.providerId ? $0.providerId < $1.providerId : $0.pid < $1.pid }
    }

    public func rerollAvatar(for agentId: String) {
        avatarByAgentId[agentId] = PetAvatar.random(mode: avatarStyleMode, avoiding: Set(avatarByAgentId.values))
        refreshDisplayList()
    }

    public func setAvatar(_ avatar: PetAvatar, for agentId: String) {
        avatarByAgentId[agentId] = avatar
        refreshDisplayList()
    }

    public func rerollAllAvatars() {
        avatarByAgentId.removeAll()
        refreshDisplayList()
    }

    public func markAsRead(agentId: String, now: Date = Date()) {
        let activity = (agents.first { $0.id == agentId } ?? liveAgents.first { $0.id == agentId })?.lastActivity
        unreadTracker.markAsRead(agentId: agentId, lastActivity: activity, now: now)
        refreshDisplayList(now: now)
    }

    public func markAllAsRead(now: Date = Date()) {
        unreadTracker.markAllAsRead(agents: agents, now: now)
        refreshDisplayList(now: now)
    }

    public func removeAgent(pid: Int32, now: Date = Date()) {
        liveAgents.removeAll { $0.pid == pid }
        lastMatchedProcesses.removeAll { $0.process.pid == pid }
        refreshDisplayList(now: now)
    }

    @discardableResult
    public func terminateAgent(_ agent: AgentInstance, force: Bool = false) -> Bool {
        guard !agent.isDemo, agent.pid > 1, agent.pid != ProcessInfo.processInfo.processIdentifier else { return false }
        let targetPid = agent.pid
        if StructuredWorkerRegistry.shared.isStructuredWorker(pid: targetPid) {
            removeAgent(pid: targetPid)
            Task.detached(priority: .userInitiated) { [weak self] in
                _ = await StructuredWorkerRegistry.shared.stop(pid: targetPid, force: force)
                await MainActor.run { [weak self] in
                    self?.refreshDisplayList()
                    self?.scanOnce()
                }
            }
            return true
        }
        let terminatedManaged = ManagedPTYManager.shared.terminate(pid: targetPid, force: force)
        if !terminatedManaged {
            guard Darwin.kill(targetPid, force ? SIGKILL : SIGTERM) == 0 else { return false }
        }
        removeAgent(pid: targetPid)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.scanOnce()
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.scanOnce()
        }
        return true
    }

    public func refreshDisplayList(now: Date = Date()) {
        hookOverrides.removeAll { $0.expiresAt <= now }
        let baseList: [AgentInstance]
        if demoModeEnabled {
            baseList = Self.demoAgents(now: now)
        } else {
            let structured = StructuredWorkerRegistry.shared.activeAgentInstances()
            let structuredPids = Set(structured.map(\.pid))
            let combined = structured + liveAgents.filter { !structuredPids.contains($0.pid) }
            baseList = combined.sorted { $0.providerId != $1.providerId ? $0.providerId < $1.providerId : $0.pid < $1.pid }
        }
        let activeIds = Set(baseList.map(\.id))
        avatarByAgentId = avatarByAgentId.filter { activeIds.contains($0.key) }
        if !demoModeEnabled { unreadTracker.prune(keeping: activeIds) }

        agents = baseList.map { raw in
            var copy = raw
            copy.avatar = avatarForAgent(id: raw.id)
            if let matched = hookOverrides.last(where: { item in
                let ev = item.event
                if let pid = ev.pid { return pid == raw.pid }
                let providerOK = ev.providerId == nil || ev.providerId?.lowercased() == raw.providerId.lowercased()
                return providerOK && (ev.cwd == nil || ev.cwd == raw.cwd)
            }) {
                copy.state = matched.event.state
                copy.statusDetail = matched.event.detail ?? "即時 Hook 通知"
                copy.statusSource = "hook"
                copy.lastActivity = matched.receivedAt
            }
            copy.hasUnread = unreadTracker.evaluate(
                agentId: copy.id, state: copy.state, lastActivity: copy.lastActivity,
                isDemo: copy.isDemo, demoDefaultUnread: copy.hasUnread,
                isCurrentlyViewing: activeViewingAgentId == copy.id, now: now
            )
            return copy
        }
        snapshotBox.set(agents)
    }

    private func avatarForAgent(id: String) -> PetAvatar {
        if let existing = avatarByAgentId[id] { return existing }
        let picked = PetAvatar.random(mode: avatarStyleMode, avoiding: Set(avatarByAgentId.values))
        avatarByAgentId[id] = picked
        return picked
    }

    public static func demoAgents(now: Date = Date()) -> [AgentInstance] {
        [
            AgentInstance(pid: 10001, providerId: "claude", cliDisplayName: "Claude Code", theme: .claude,
                          cwd: "/Users/demo/Workspace/AgentPet", projectLabel: "AgentPet",
                          state: .working, statusDetail: "呼叫 Edit（1s 前）", statusSource: "demo", lastActivity: now, isDemo: true),
            AgentInstance(pid: 10002, providerId: "agy", cliDisplayName: "Antigravity (agy)", theme: .agy,
                          cwd: "/Users/demo/Workspace/api-server", projectLabel: "api-server",
                          state: .waiting, statusDetail: "等待確認指令（14s 前）", statusSource: "demo",
                          lastActivity: now.addingTimeInterval(-14), hasUnread: true, isDemo: true),
            AgentInstance(pid: 10003, providerId: "codex", cliDisplayName: "Codex CLI", theme: .codex,
                          cwd: "/Users/demo/Workspace/notify-server", projectLabel: "notify-server",
                          state: .idle, statusDetail: "有未讀回覆（2m 前）", statusSource: "demo",
                          lastActivity: now.addingTimeInterval(-120), hasUnread: true, isDemo: true),
            AgentInstance(pid: 10004, providerId: "claude", cliDisplayName: "Claude Code", theme: .claude,
                          cwd: "/Users/demo/Workspace/docs-site", projectLabel: "docs-site",
                          state: .idle, statusDetail: "已閒置（6m 前）", statusSource: "demo",
                          lastActivity: now.addingTimeInterval(-360), isDemo: true)
        ]
    }
}
