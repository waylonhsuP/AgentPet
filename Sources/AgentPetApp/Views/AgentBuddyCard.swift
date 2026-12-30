import AppKit
import SwiftUI
import AgentPetCore

/// Renders a single agent buddy with project label, left-click mini chat, drag-to-move, hover details, and right-click menu.
struct AgentBuddyCard: View {
    let agent: AgentInstance
    let onHoverEnter: (AgentInstance, NSRect) -> Void
    let onHoverExit: (String) -> Void
    let onOpenChat: (AgentInstance, NSRect) -> Void
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onOpenInSpecificIDE: (AgentInstance, IDEAppInfo) -> Void
    let onPickCustomIDE: (AgentInstance) -> Void
    let onSwitchModel: (AgentInstance, String) -> Void
    let onPromptCustomModel: (AgentInstance) -> Void
    let onMarkAsRead: (AgentInstance) -> Void
    let onRerollAvatar: (AgentInstance) -> Void
    let onSelectAvatar: (AgentInstance, PetAvatar) -> Void
    let onSwitchToMessenger: () -> Void
    let onTerminateAgent: (AgentInstance, Bool) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    @State private var isHovered = false
    @State private var clickPulse = false

    private var isIdleUnread: Bool { agent.state == .idle && agent.hasUnread }
    private var isHighlighted: Bool { isIdleUnread || agent.state == .working }

    private var stateDotColor: Color {
        if isIdleUnread { return Color(hex: 0xFF4D61) }
        switch agent.state {
        case .working: return Color(hex: 0x4DE68F)
        case .waiting: return Color(hex: 0xFFCC40)
        case .idle:    return Color(hex: 0xA6B8D9)
        }
    }

    private var pillBorderColor: Color {
        if isHovered { return agent.theme.accentColor.swiftUIColor.opacity(0.95) }
        if isIdleUnread { return Color(hex: 0xFF576B, opacity: 0.95) }
        if agent.state == .working { return Color(hex: 0x47E68F, opacity: 0.90) }
        return agent.theme.bodyPrimary.swiftUIColor.opacity(0.45)
    }

    private var pillBackgroundColor: Color {
        if isIdleUnread { return Color(hex: 0x42141F, opacity: isHovered ? 0.92 : 0.82) }
        if agent.state == .working { return Color(hex: 0x0F3824, opacity: isHovered ? 0.92 : 0.82) }
        return Color.black.opacity(isHovered ? 0.84 : 0.66)
    }

    var body: some View {
        VStack(spacing: 3) {
            AgentCharacterView(agent: agent)
                .scaleEffect(clickPulse ? 0.92 : (isHovered ? 1.08 : 1.0))
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .animation(.easeOut(duration: 0.10), value: clickPulse)

            HStack(spacing: 4) {
                Circle().fill(stateDotColor).frame(width: isHighlighted ? 6 : 5, height: isHighlighted ? 6 : 5)
                Text(agent.projectLabel)
                    .font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundColor(.white)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .glassPill(fill: pillBackgroundColor, stroke: pillBorderColor, lineWidth: isHighlighted ? 1.3 : 1.0)
            .frame(maxWidth: 92)
        }
        .padding(4)
        .overlay(
            AlwaysActiveHoverArea(
                onHoverEnter: { isHovered = true; onHoverEnter(agent, $0) },
                onHoverExit: { isHovered = false; onHoverExit(agent.id) },
                onClick: { triggerClickPulse(); onOpenChat(agent, $0) },
                onDragStart: { isHovered = false; onDragStart() },
                onDragEnd: onDragEnd,
                onRightClick: { showContextMenu(event: $0, in: $1) }
            )
        )
    }

    @MainActor
    private func triggerClickPulse() {
        clickPulse = true
        Task { @MainActor in try? await Task.sleep(nanoseconds: 120_000_000); clickPulse = false }
    }

    @MainActor
    private func showContextMenu(event: NSEvent, in view: NSView) {
        let menu = NSMenu(); menu.autoenablesItems = false
        func addSubmenu(_ title: String, build: (NSMenu) -> Void) {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu(); sub.autoenablesItems = false; build(sub); parent.submenu = sub; menu.addItem(parent)
        }

        if agent.hasUnread {
            menu.addItem(ActionMenuItem(title: "標記為已讀") { onMarkAsRead(agent) })
            menu.addItem(.separator())
        }
        menu.addItem(ActionMenuItem(title: "聚焦所屬視窗 (Terminal / IDE)") { onFocusHost(agent) })

        let running = IDEService.runningIDEs()
        let activeIDE = IDEService.preferredBundleId.flatMap { pref in running.first { $0.bundleId == pref } } ?? running.first
        menu.addItem(ActionMenuItem(title: activeIDE.map { "用 \($0.name) 開啟 / 聚焦此專案" } ?? "用 IDE 開啟此專案...") { onOpenInIDE(agent) })

        addSubmenu("選擇指定 IDE 開啟") { sub in
            let installed = IDEService.installedIDEs(), pref = IDEService.preferredBundleId
            for ide in installed {
                sub.addItem(ActionMenuItem(title: ide.name, isChecked: ide.bundleId == pref) { onOpenInSpecificIDE(agent, ide) })
            }
            if !installed.isEmpty { sub.addItem(.separator()) }
            sub.addItem(ActionMenuItem(title: "選擇其他應用程式...") { onPickCustomIDE(agent) })
        }

        menu.addItem(.separator())
        addSubmenu("切換 Model") { sub in
            let current = AgentModelOverrideStore.shared.model(for: agent.id)?.lowercased() ?? ""
            for opt in AgentModelCatalog.allOptions(for: agent.providerId) {
                let title = opt.detail.isEmpty ? opt.label : "\(opt.label)（\(opt.detail)）"
                let checked = opt.isDefault ? current.isEmpty : (current == opt.id.lowercased())
                sub.addItem(ActionMenuItem(title: title, isChecked: checked) { onSwitchModel(agent, opt.id) })
            }
            sub.addItem(.separator())
            sub.addItem(ActionMenuItem(title: "自訂 Model ID...") { onPromptCustomModel(agent) })
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "隨機換一張臉") { onRerollAvatar(agent) })
        addSubmenu("指定動漫角色") { sub in
            for ch in AnimeCharacter.allCases {
                let target = PetAvatar.anime(ch)
                sub.addItem(ActionMenuItem(title: ch.menuTitle, isChecked: agent.avatar == target) { onSelectAvatar(agent, target) })
            }
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "切換為通訊模式 (Messenger)") { onSwitchToMessenger() })

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "關閉此進程 (PID \(agent.pid))") { onTerminateAgent(agent, false) })
        menu.addItem(ActionMenuItem(title: "強制結束進程 (SIGKILL)") { onTerminateAgent(agent, true) })

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}
