import Foundation

/// Tracks per-agent unread state so idle agents with unseen new replies stand out
/// without falsely flagging pre-existing idle sessions on app startup.
public struct UnreadStateTracker: Sendable {
    private var seenIds: Set<String> = []
    private var previousStateById: [String: AgentState] = [:]
    private var lastReadActivityById: [String: Date] = [:]
    private var unreadIds: Set<String> = []
    private var dismissedDemoUnreadIds: Set<String> = []

    public init() {}

    /// Evaluates and updates whether `agentId` currently has an unread reply.
    public mutating func evaluate(
        agentId: String,
        state: AgentState,
        lastActivity: Date?,
        isDemo: Bool,
        demoDefaultUnread: Bool,
        isCurrentlyViewing: Bool,
        now: Date = Date()
    ) -> Bool {
        if isDemo {
            if isCurrentlyViewing {
                dismissedDemoUnreadIds.insert(agentId)
                return false
            }
            if demoDefaultUnread && !dismissedDemoUnreadIds.contains(agentId) {
                return true
            }
            return false
        }

        // First observation of a live process: record baseline without firing false unread alerts
        // for sessions that were already sitting idle before AgentPet launched.
        if !seenIds.contains(agentId) {
            seenIds.insert(agentId)
            previousStateById[agentId] = state
            lastReadActivityById[agentId] = lastActivity ?? now
            return false
        }

        let previousState = previousStateById[agentId]
        previousStateById[agentId] = state

        // Actively viewing this agent's mini chat drawer keeps it read.
        if isCurrentlyViewing {
            unreadIds.remove(agentId)
            if let lastActivity {
                lastReadActivityById[agentId] = max(lastReadActivityById[agentId] ?? .distantPast, lastActivity)
            } else {
                lastReadActivityById[agentId] = max(lastReadActivityById[agentId] ?? .distantPast, now)
            }
            return false
        }

        // While actively working on a new turn, clear any stale unread flag until the reply completes.
        if state == .working {
            unreadIds.remove(agentId)
            return false
        }

        // State is `.waiting` or `.idle`: mark unread if the agent just finished working
        // OR if a newer transcript write occurred after the user's last read timestamp.
        let transitionedFromWorking = (previousState == .working)
        let hasNewerActivity: Bool
        if let lastActivity, let lastRead = lastReadActivityById[agentId] {
            hasNewerActivity = lastActivity.timeIntervalSince(lastRead) > 1.0
        } else {
            hasNewerActivity = false
        }

        if transitionedFromWorking || hasNewerActivity {
            unreadIds.insert(agentId)
        }

        return unreadIds.contains(agentId)
    }

    /// Marks a single agent as read up through its latest activity.
    public mutating func markAsRead(agentId: String, lastActivity: Date?, now: Date = Date()) {
        unreadIds.remove(agentId)
        dismissedDemoUnreadIds.insert(agentId)
        let baseline = max(lastActivity ?? now, now)
        lastReadActivityById[agentId] = max(lastReadActivityById[agentId] ?? .distantPast, baseline)
    }

    /// Marks every currently active agent as read.
    public mutating func markAllAsRead(agents: [AgentInstance], now: Date = Date()) {
        unreadIds.removeAll()
        for agent in agents {
            if agent.isDemo {
                dismissedDemoUnreadIds.insert(agent.id)
            }
            let baseline = max(agent.lastActivity ?? now, now)
            lastReadActivityById[agent.id] = max(lastReadActivityById[agent.id] ?? .distantPast, baseline)
        }
    }

    /// Drops state for agents that have exited.
    public mutating func prune(keeping activeIds: Set<String>) {
        seenIds = seenIds.intersection(activeIds)
        previousStateById = previousStateById.filter { activeIds.contains($0.key) }
        lastReadActivityById = lastReadActivityById.filter { activeIds.contains($0.key) }
        unreadIds = unreadIds.intersection(activeIds)
    }
}
