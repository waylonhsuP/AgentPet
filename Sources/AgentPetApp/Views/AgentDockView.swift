import AppKit
import SwiftUI
import AgentPetCore

/// Internal slot union allowing agents, resting placeholder, and `+ 新增` button to share grid cells cleanly.
private enum DockSlot: Identifiable {
    case agent(AgentInstance)
    case empty
    case addButton

    var id: String {
        switch self {
        case .agent(let agent): return "agent-\(agent.id)"
        case .empty: return "empty-slot"
        case .addButton: return "add-button-slot"
        }
    }
}

/// Root floating dock displaying all active AI CLI agents plus a `+ 新增` launcher button,
/// arranged by default in a 3-column 九宮格 grid (switchable to 4-column grid or horizontal strip).
struct AgentDockView: View {
    @ObservedObject var monitor: AgentMonitor
    let onHoverAgent: (AgentInstance?, NSRect?) -> Void
    let onEndHoverAgent: (String) -> Void
    let onOpenChat: (AgentInstance, NSRect) -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onOpenInSpecificIDE: (AgentInstance, IDEAppInfo) -> Void
    let onPickCustomIDE: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onRerollAgent: (AgentInstance) -> Void
    let onSelectAvatar: (AgentInstance, PetAvatar) -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onOpenNewAgent: (NSRect) -> Void
    let onDragEnd: () -> Void

    private static let gridCellWidth: CGFloat = 100

    private var dockSlots: [DockSlot] {
        if monitor.agents.isEmpty {
            return [.empty, .addButton]
        }
        return monitor.agents.map(DockSlot.agent) + [.addButton]
    }

    var body: some View {
        Group {
            if let columns = monitor.dockLayoutMode.columns {
                let rows = DockGridLayout.chunkRows(dockSlots, columns: columns)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .bottom, spacing: 6) {
                            ForEach(row) { slot in
                                slotView(slot, inGridCell: true)
                                    .frame(width: Self.gridCellWidth)
                            }
                        }
                    }
                }
            } else {
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(dockSlots) { slot in
                        slotView(slot, inGridCell: false)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.clear)
        .fixedSize()
    }

    @ViewBuilder
    private func slotView(_ slot: DockSlot, inGridCell: Bool) -> some View {
        switch slot {
        case .agent(let agent):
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
                onOpenInIDE: onOpenInIDE,
                onOpenInSpecificIDE: onOpenInSpecificIDE,
                onPickCustomIDE: onPickCustomIDE,
                onMarkAsRead: onMarkAsRead,
                onRerollAvatar: onRerollAgent,
                onSelectAvatar: onSelectAvatar,
                onTerminateAgent: onTerminateAgent,
                onDragStart: {
                    onHoverAgent(nil, nil)
                },
                onDragEnd: onDragEnd
            )

        case .empty:
            EmptyAgentDockView(
                onDragStart: { onHoverAgent(nil, nil) },
                onDragEnd: onDragEnd
            )

        case .addButton:
            AddAgentDockButton(
                inGridCell: inGridCell,
                onClick: onOpenNewAgent,
                onDragStart: { onHoverAgent(nil, nil) },
                onDragEnd: onDragEnd
            )
        }
    }
}

/// Compact floating `+` button on the dock to launch a new agent without opening a terminal.
private struct AddAgentDockButton: View {
    let inGridCell: Bool
    let onClick: (NSRect) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(isHovered ? 0.78 : 0.45))
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isHovered
                                    ? Color(red: 0.48, green: 0.84, blue: 1.0).opacity(0.95)
                                    : Color.white.opacity(0.22),
                                lineWidth: 1.1
                            )
                    )
                    .frame(width: inGridCell ? 34 : 28, height: inGridCell ? 34 : 28)

                Image(systemName: "plus")
                    .font(.system(size: inGridCell ? 14 : 12, weight: .bold))
                    .foregroundColor(.white.opacity(isHovered ? 1.0 : 0.78))
            }
            .frame(height: inGridCell ? 64 : nil, alignment: .center)
            .scaleEffect(isHovered ? 1.10 : 1.0)
            .animation(.easeOut(duration: 0.14), value: isHovered)

            Text("新增")
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(isHovered ? 0.95 : 0.65))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(isHovered ? 0.74 : 0.42))
                )
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .overlay(
            AlwaysActiveHoverArea(
                onHoverEnter: { _ in isHovered = true },
                onHoverExit: { isHovered = false },
                onClick: onClick,
                onDragStart: {
                    isHovered = false
                    onDragStart()
                },
                onDragEnd: onDragEnd
            )
        )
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
        .padding(.horizontal, 4)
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
