import AppKit
import SwiftUI
import AgentPetCore

/// Root floating dock displaying active AI CLI agents in a 3-column grid (or 4-column / horizontal strip)
/// with the `+ 新增 Agent` button cleanly placed outside the grid.
struct AgentDockView: View {
    @ObservedObject var monitor: AgentMonitor
    let onHoverAgent: (AgentInstance?, NSRect?) -> Void
    let onEndHoverAgent: (String) -> Void
    let onOpenChat: (AgentInstance, NSRect) -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onOpenInSpecificIDE: (AgentInstance, IDEAppInfo) -> Void
    let onPickCustomIDE: (AgentInstance) -> Void
    let onSwitchModel: (AgentInstance, String) -> Void
    let onPromptCustomModel: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onRerollAgent: (AgentInstance) -> Void
    let onSelectAvatar: (AgentInstance, PetAvatar) -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onOpenNewAgent: (NSRect) -> Void
    let onNotificationTap: () -> Void
    let onSwitchToMessenger: () -> Void
    let onDragEnd: () -> Void

    private static let gridCellWidth: CGFloat = 100

    var body: some View {
        Group {
            if let columns = monitor.dockLayoutMode.columns {
                VStack(alignment: .center, spacing: 5) {
                    if monitor.agents.isEmpty {
                        EmptyAgentDockView(onDragStart: { onHoverAgent(nil, nil) }, onDragEnd: onDragEnd)
                    } else {
                        let rows = DockGridLayout.chunkRows(monitor.agents, columns: columns)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                HStack(alignment: .bottom, spacing: 6) {
                                    ForEach(row) { agent in
                                        buddyCard(for: agent).frame(width: Self.gridCellWidth)
                                    }
                                }
                            }
                        }
                    }
                    HStack(spacing: 5) {
                        AddAgentButton(compactPill: true, onClick: onOpenNewAgent, onDragStart: { onHoverAgent(nil, nil) }, onDragEnd: onDragEnd)
                        NotificationIconButton(
                            summary: monitor.notificationSummary,
                            style: .floatingPill,
                            onTap: onNotificationTap
                        )
                        SwitchToMessengerPillButton(onTap: onSwitchToMessenger)
                    }
                }
            } else {
                HStack(alignment: .bottom, spacing: 6) {
                    if monitor.agents.isEmpty {
                        EmptyAgentDockView(onDragStart: { onHoverAgent(nil, nil) }, onDragEnd: onDragEnd)
                    } else {
                        ForEach(monitor.agents) { agent in buddyCard(for: agent) }
                    }
                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            NotificationIconButton(
                                summary: monitor.notificationSummary,
                                style: .floatingPill,
                                onTap: onNotificationTap
                            )
                            SwitchToMessengerPillButton(onTap: onSwitchToMessenger)
                        }
                        AddAgentButton(compactPill: false, onClick: onOpenNewAgent, onDragStart: { onHoverAgent(nil, nil) }, onDragEnd: onDragEnd)
                    }
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color.clear).fixedSize()
    }

    private func buddyCard(for agent: AgentInstance) -> some View {
        AgentBuddyCard(
            agent: agent,
            onHoverEnter: { onHoverAgent($0, $1) },
            onHoverExit: onEndHoverAgent,
            onOpenChat: onOpenChat,
            onFocusHost: onFocusHost,
            onOpenInIDE: onOpenInIDE,
            onOpenInSpecificIDE: onOpenInSpecificIDE,
            onPickCustomIDE: onPickCustomIDE,
            onSwitchModel: onSwitchModel,
            onPromptCustomModel: onPromptCustomModel,
            onMarkAsRead: onMarkAsRead,
            onRerollAvatar: onRerollAgent,
            onSelectAvatar: onSelectAvatar,
            onSwitchToMessenger: onSwitchToMessenger,
            onTerminateAgent: onTerminateAgent,
            onDragStart: { onHoverAgent(nil, nil) },
            onDragEnd: onDragEnd
        )
    }
}

private struct SwitchToMessengerPillButton: View {
    let onTap: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            Image(systemName: "bubble.left.and.text.bubble.right.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(isHovered ? 0.96 : 0.68))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .glassPill(
                    fill: Color.black.opacity(isHovered ? 0.78 : 0.46),
                    stroke: isHovered ? Color(hex: 0x58B4FF, opacity: 0.85) : Color.white.opacity(0.20),
                    lineWidth: 1
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("切換為通訊模式 (Messenger)")
    }
}

private struct AddAgentButton: View {
    let compactPill: Bool
    let onClick: (NSRect) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void
    @State private var isHovered = false

    private var stroke: Color { isHovered ? Color(hex: 0x7AD6FF, opacity: 0.95) : Color.white.opacity(0.20) }

    var body: some View {
        Group {
            if compactPill {
                HStack(spacing: 4) {
                    Image(systemName: "plus").font(.system(size: 10, weight: .bold))
                    Text("新增 Agent").font(.system(size: 10, weight: .semibold, design: .rounded))
                }
                .foregroundColor(.white.opacity(isHovered ? 1.0 : 0.78))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .glassPill(fill: Color.black.opacity(isHovered ? 0.78 : 0.46), stroke: stroke, lineWidth: 1)
                .scaleEffect(isHovered ? 1.05 : 1.0)
            } else {
                VStack(spacing: 3) {
                    ZStack {
                        Circle().fill(Color.black.opacity(isHovered ? 0.78 : 0.45))
                            .overlay(Circle().strokeBorder(stroke, lineWidth: 1.1)).frame(width: 28, height: 28)
                        Image(systemName: "plus").font(.system(size: 12, weight: .bold)).foregroundColor(.white.opacity(isHovered ? 1.0 : 0.78))
                    }
                    .scaleEffect(isHovered ? 1.10 : 1.0)
                    Text("新增").font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.white.opacity(isHovered ? 0.95 : 0.65))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(isHovered ? 0.74 : 0.42)))
                }
                .padding(.horizontal, 2).padding(.vertical, 4)
            }
        }
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .overlay(
            AlwaysActiveHoverArea(
                onHoverEnter: { _ in isHovered = true },
                onHoverExit: { isHovered = false },
                onClick: onClick,
                onDragStart: { isHovered = false; onDragStart() },
                onDragEnd: onDragEnd
            )
        )
    }
}

private struct EmptyAgentDockView: View {
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    var body: some View {
        VStack(spacing: 3) {
            PixelBuddyView(theme: .generic, avatar: .anime(.pochita), state: .idle, seed: 0).opacity(0.62)
            Text("待機中").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .glassPill(fill: Color.black.opacity(0.48), stroke: Color.white.opacity(0.14), lineWidth: 1)
        }
        .padding(4)
        .overlay(AlwaysActiveHoverArea(onHoverEnter: { _ in }, onHoverExit: {}, onDragStart: onDragStart, onDragEnd: onDragEnd))
    }
}
