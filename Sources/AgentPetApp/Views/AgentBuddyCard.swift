import AppKit
import SwiftUI
import AgentPetCore

/// Lightweight NSMenuItem subclass executing a closure on `@MainActor`.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, isChecked: Bool = false, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
        self.state = isChecked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}

/// Renders a single Minecraft/Anime-face agent buddy with project folder label, left-click mini chat,
/// drag-to-move, hover details, and right-click quick actions.
struct AgentBuddyCard: View {
    let agent: AgentInstance
    let onHoverEnter: (AgentInstance, NSRect) -> Void
    let onHoverExit: (String) -> Void
    let onOpenChat: (AgentInstance, NSRect) -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onFocusInZed: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onRerollAvatar: (AgentInstance) -> Void
    let onSelectAvatar: (AgentInstance, PetAvatar) -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    @State private var isHovered = false
    @State private var clickPulse = false

    private var isIdleUnread: Bool {
        agent.state == .idle && agent.hasUnread
    }

    private var stateDotColor: Color {
        if isIdleUnread {
            return Color(red: 1.0, green: 0.30, blue: 0.38)
        }
        switch agent.state {
        case .working: return Color(red: 0.30, green: 0.90, blue: 0.56)
        case .waiting: return Color(red: 1.0, green: 0.80, blue: 0.25)
        case .idle: return Color(red: 0.65, green: 0.72, blue: 0.85)
        }
    }

    private var pillBorderColor: Color {
        if isHovered {
            return agent.theme.accentColor.swiftUIColor.opacity(0.95)
        }
        if isIdleUnread {
            return Color(red: 1.0, green: 0.34, blue: 0.42).opacity(0.95)
        }
        return agent.theme.bodyPrimary.swiftUIColor.opacity(0.45)
    }

    var body: some View {
        VStack(spacing: 3) {
            AgentCharacterView(agent: agent)
                .scaleEffect(clickPulse ? 0.92 : (isHovered ? 1.08 : 1.0))
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .animation(.easeOut(duration: 0.10), value: clickPulse)

            HStack(spacing: 4) {
                Circle()
                    .fill(stateDotColor)
                    .frame(width: isIdleUnread ? 6 : 5, height: isIdleUnread ? 6 : 5)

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
                    .fill(
                        isIdleUnread
                            ? Color(red: 0.26, green: 0.08, blue: 0.12).opacity(isHovered ? 0.92 : 0.82)
                            : Color.black.opacity(isHovered ? 0.84 : 0.66)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                pillBorderColor,
                                lineWidth: isIdleUnread ? 1.3 : 1.0
                            )
                    )
            )
            .frame(maxWidth: 92)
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
                onClick: { screenRect in
                    triggerClickPulse()
                    onOpenChat(agent, screenRect)
                },
                onDragStart: {
                    isHovered = false
                    onDragStart()
                },
                onDragEnd: onDragEnd,
                onRightClick: { event, view in
                    showContextMenu(event: event, in: view)
                }
            )
        )
    }

    @MainActor
    private func triggerClickPulse() {
        clickPulse = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            clickPulse = false
        }
    }

    @MainActor
    private func showContextMenu(event: NSEvent, in view: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if agent.hasUnread {
            menu.addItem(ActionMenuItem(title: "標記為已讀") {
                onMarkAsRead(agent)
            })
            menu.addItem(.separator())
        }

        menu.addItem(ActionMenuItem(title: "聚焦所屬視窗 (Terminal / Zed)") {
            onFocusHost(agent)
        })
        menu.addItem(ActionMenuItem(title: "在 Zed 開啟 / 聚焦此專案") {
            onFocusInZed(agent)
        })
        menu.addItem(.separator())

        menu.addItem(ActionMenuItem(title: "隨機換一張臉") {
            onRerollAvatar(agent)
        })

        // Submenu to hand-pick any of the 12 anime characters
        let animeParent = NSMenuItem(title: "指定動漫角色", action: nil, keyEquivalent: "")
        let animeSubmenu = NSMenu()
        animeSubmenu.autoenablesItems = false
        for character in AnimeCharacter.allCases {
            let targetAvatar = PetAvatar.anime(character)
            let isCurrent = (agent.avatar == targetAvatar)
            animeSubmenu.addItem(ActionMenuItem(title: character.menuTitle, isChecked: isCurrent) {
                onSelectAvatar(agent, targetAvatar)
            })
        }
        animeParent.submenu = animeSubmenu
        menu.addItem(animeParent)

        menu.addItem(.separator())

        let closeItem = ActionMenuItem(title: "關閉此進程 (PID \(agent.pid))") {
            onTerminateAgent(agent, false)
        }
        closeItem.isEnabled = !agent.isDemo
        menu.addItem(closeItem)

        let forceKillItem = ActionMenuItem(title: "強制結束進程 (SIGKILL)") {
            onTerminateAgent(agent, true)
        }
        forceKillItem.isEnabled = !agent.isDemo
        menu.addItem(forceKillItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}
