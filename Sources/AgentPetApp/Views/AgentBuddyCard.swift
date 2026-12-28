import AppKit
import SwiftUI
import AgentPetCore

/// Renders a single agent character with its project folder tag below and hover/drag detection.
struct AgentBuddyCard: View {
    let agent: AgentInstance
    let onHoverEnter: (AgentInstance, NSRect) -> Void
    let onHoverExit: (String) -> Void
    let onDragStart: () -> Void

    @State private var isHovered = false

    private var stateDotColor: Color {
        switch agent.state {
        case .working: return Color(red: 0.30, green: 0.90, blue: 0.56)
        case .waiting: return Color(red: 1.0, green: 0.80, blue: 0.25)
        case .idle: return Color(red: 0.65, green: 0.72, blue: 0.85)
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            AgentCharacterView(agent: agent)
                .scaleEffect(isHovered ? 1.08 : 1.0)
                .animation(.easeOut(duration: 0.14), value: isHovered)

            HStack(spacing: 4) {
                Circle()
                    .fill(stateDotColor)
                    .frame(width: 5, height: 5)

                Text(agent.projectLabel)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill(Color.black.opacity(isHovered ? 0.82 : 0.64))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isHovered
                                    ? agent.theme.accentColor.swiftUIColor.opacity(0.9)
                                    : Color.white.opacity(0.18),
                                lineWidth: 1
                            )
                    )
            )
            .frame(maxWidth: 88)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .overlay(
            AlwaysActiveHoverArea(
                onHoverEnter: { screenRect in
                    isHovered = true
                    onHoverEnter(agent, screenRect)
                },
                onHoverExit: {
                    isHovered = false
                    onHoverExit(agent.id)
                },
                onDragStart: {
                    isHovered = false
                    onDragStart()
                }
            )
        )
    }
}
