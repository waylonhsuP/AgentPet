import AppKit
import SwiftUI
import AgentPetCore

/// Root horizontal strip displaying all active AI CLI agents on a transparent background.
struct AgentDockView: View {
    @ObservedObject var monitor: AgentMonitor
    let onHoverAgent: (AgentInstance?, NSRect?) -> Void
    let onEndHoverAgent: (String) -> Void
    let onOpenChat: (AgentInstance, NSRect) -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onFocusInZed: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onRerollAgent: (AgentInstance) -> Void
    let onSelectAvatar: (AgentInstance, PetAvatar) -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onDragEnd: () -> Void

    var body: some View {
        Group {
            if monitor.agents.isEmpty {
                EmptyAgentDockView(
                    onDragStart: { onHoverAgent(nil, nil) },
                    onDragEnd: onDragEnd
                )
            } else {
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(monitor.agents) { agent in
                        AgentBuddyCard(
                            agent: agent,
                            onHoverEnter: { hovered, rect in
                                onHoverAgent(hovered, rect)
                            },
                            onHoverExit: { id in
                                onEndHoverAgent(id)
                            },
                            onOpenChat: onOpenChat,
                            onFocusHost: onFocusHost,
                            onFocusInZed: onFocusInZed,
                            onMarkAsRead: onMarkAsRead,
                            onRerollAvatar: onRerollAgent,
                            onSelectAvatar: onSelectAvatar,
                            onTerminateAgent: onTerminateAgent,
                            onDragStart: {
                                onHoverAgent(nil, nil)
                            },
                            onDragEnd: onDragEnd
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
        .background(Color.clear)
    }
}

/// Subtle translucent resting pixel buddy when no Claude/agy CLI is currently running.
private struct EmptyAgentDockView: View {
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    var body: some View {
        VStack(spacing: 3) {
            PixelBuddyView(
                theme: .generic,
                avatar: .anime(.pochita),
                state: .idle,
                seed: 0
            )
            .opacity(0.62)

            Text("待機中")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.48))
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        )
                )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .overlay(
            AlwaysActiveHoverArea(
                onHoverEnter: { _ in },
                onHoverExit: {},
                onDragStart: onDragStart,
                onDragEnd: onDragEnd
            )
        )
    }
}
