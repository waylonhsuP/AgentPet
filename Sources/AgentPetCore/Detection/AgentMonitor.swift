import Foundation
import Combine

/// Coordinates periodic 2-second polling of live AI CLI agents and merges real-time Hook overrides.
@MainActor
public final class AgentMonitor: ObservableObject {
    @Published public private(set) var agents: [AgentInstance] = []
    @Published public var demoModeEnabled: Bool = false {
        didSet {
            refreshDisplayList()
        }
    }

    private let registry: AgentRegistry
    private let scanner: ProcessScanner
    private let cwdResolver: CwdResolver
    private let pollInterval: TimeInterval

    private var timer: Timer?
    private var isScanning = false
    private var liveAgents: [AgentInstance] = []
    private var hookOverrides: [HookOverride] = []
    private var avatarByAgentId: [String: MinecraftAvatar] = [:]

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
    }

    public func start() {
        stop()
        scanOnce()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scanOnce()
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

            var instances: [AgentInstance] = []
            instances.reserveCapacity(matched.count)

            for (proc, provider) in matched {
                let cwd = cwds[proc.pid]
                let label = CwdResolver.projectLabel(for: cwd, fallbackPid: proc.pid)
                let snapshot = provider.inspectStatus(process: proc, cwd: cwd, now: now)

                instances.append(
                    AgentInstance(
                        pid: proc.pid,
                        providerId: provider.id,
                        cliDisplayName: provider.displayName,
                        theme: provider.theme,
                        cwd: cwd,
                        projectLabel: label,
                        state: snapshot.state,
                        statusDetail: snapshot.detail,
                        statusSource: snapshot.source,
                        lastActivity: snapshot.lastActivity,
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

            let finalInstances = instances

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.liveAgents = finalInstances
                self.isScanning = false
                self.refreshDisplayList(now: now)
            }
        }
    }

    /// Rerolls a single agent's Minecraft face (new random hairstyle × skin tone).
    public func rerollAvatar(for agentId: String) {
        let existing = Set(avatarByAgentId.values)
        avatarByAgentId[agentId] = MinecraftAvatar.random(avoiding: existing)
        refreshDisplayList()
    }

    /// Rerolls all currently visible agents' Minecraft faces.
    public func rerollAllAvatars() {
        avatarByAgentId.removeAll()
        refreshDisplayList()
    }

    private func refreshDisplayList(now: Date = Date()) {
        hookOverrides.removeAll { $0.expiresAt <= now }

        let baseList = demoModeEnabled ? Self.demoAgents(now: now) : liveAgents

        // Prune exited agents from avatar memory (preserve current active/demo IDs).
        let activeIds = Set(baseList.map(\.id))
        avatarByAgentId = avatarByAgentId.filter { activeIds.contains($0.key) }

        agents = baseList.map { raw in
            let avatar = avatarForAgent(id: raw.id)
            return applyOverrides(to: raw, avatar: avatar)
        }
    }

    private func avatarForAgent(id: String) -> MinecraftAvatar {
        if let existing = avatarByAgentId[id] {
            return existing
        }
        let used = Set(avatarByAgentId.values)
        let picked = MinecraftAvatar.random(avoiding: used)
        avatarByAgentId[id] = picked
        return picked
    }

    private func applyOverrides(to agent: AgentInstance, avatar: MinecraftAvatar) -> AgentInstance {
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
            isDemo: agent.isDemo
        )
    }

    /// Sample agents showing all 3 states across Claude Code and Antigravity for quick visual preview.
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
                isDemo: true
            ),
            AgentInstance(
                pid: 10003,
                providerId: "claude",
                cliDisplayName: "Claude Code",
                theme: .claude,
                cwd: "/Users/demo/Workspace/docs-site",
                projectLabel: "docs-site",
                state: .idle,
                statusDetail: "已閒置（6m 前）",
                statusSource: "demo",
                lastActivity: now.addingTimeInterval(-360),
                isDemo: true
            )
        ]
    }
}
