import Foundation

/// Extensible contract for supporting additional AI CLI agents.
/// To add a new CLI (e.g., Codex, Aider, Gemini CLI), implement this protocol
/// and register it in `AgentRegistry`.
public protocol AgentProvider: Sendable {
    /// Stable identifier (e.g. "claude", "agy"). Also used for custom sprite directory lookup.
    var id: String { get }

    /// Human-readable CLI name shown in hover tooltips.
    var displayName: String { get }

    /// Default pixel character theme when no custom sprite/GIF is provided.
    var theme: AgentTheme { get }

    /// Returns true if the given `ps` process entry belongs to this CLI agent.
    func matches(process: ProcessEntry) -> Bool

    /// Inspects local read-only logs/files to determine the agent's current state.
    func inspectStatus(process: ProcessEntry, cwd: String?, now: Date) -> AgentStatusSnapshot
}

/// Registry holding all enabled AI CLI agent providers.
public final class AgentRegistry: Sendable {
    public let providers: [any AgentProvider]

    public init(providers: [any AgentProvider] = AgentRegistry.defaultProviders) {
        self.providers = providers
    }

    public static var defaultProviders: [any AgentProvider] {
        [
            ClaudeAgentProvider(),
            CodexAgentProvider(),
            AgyAgentProvider()
        ]
    }

    /// Finds the first provider that matches a scanned process.
    public func match(process: ProcessEntry) -> (any AgentProvider)? {
        providers.first(where: { $0.matches(process: process) })
    }
}
