import SwiftUI
import AgentPetCore

/// Renders the pure-Swift procedural pixel character for an agent buddy.
struct AgentCharacterView: View {
    let agent: AgentInstance

    var body: some View {
        PixelBuddyView(
            theme: agent.theme,
            avatar: agent.avatar,
            state: agent.state,
            hasUnread: agent.hasUnread,
            seed: Int(agent.pid)
        )
    }
}
