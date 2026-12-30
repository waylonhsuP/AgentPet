import AppKit
import Combine
import AgentPetCore

/// Controls the macOS Menu Bar icon, notification sync, launcher mode switcher, and menu actions.
@MainActor
final class StatusBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor: AgentMonitor
    private let panelController: FloatingPanelController
    private var cancellables: Set<AnyCancellable> = []

    private let summaryItem = NSMenuItem(title: "掃描中...", action: nil, keyEquivalent: "")
    private let notificationItem = NSMenuItem(title: "無待處理通知", action: #selector(handleNotificationAction), keyEquivalent: "")
    private let toggleVisibilityItem = NSMenuItem(title: "隱藏浮動視窗", action: #selector(toggleVisibility), keyEquivalent: "")
    private let autoHideItem = NSMenuItem(title: "無 Agent 時自動隱藏", action: #selector(toggleAutoHide), keyEquivalent: "")
    private let markAllReadItem = NSMenuItem(title: "全部標記已讀", action: #selector(markAllAsRead), keyEquivalent: "")
    private var launcherModeItems: [(LauncherMode, NSMenuItem)] = []
    private var messengerLayoutItems: [(MessengerLayout, NSMenuItem)] = []
    private var styleItems: [(AvatarStyleMode, NSMenuItem)] = []
    private var layoutItems: [(DockLayoutMode, NSMenuItem)] = []

    init(monitor: AgentMonitor, panelController: FloatingPanelController) {
        self.monitor = monitor
        self.panelController = panelController
        super.init()
        setupButton()
        setupMenu()

        panelController.onVisibilityChanged = { [weak self] visible in
            self?.toggleVisibilityItem.title = visible ? "隱藏入口視窗" : "顯示入口視窗"
        }
        monitor.$agents.receive(on: RunLoop.main).sink { [weak self] in self?.updateStatusDisplay(agents: $0) }.store(in: &cancellables)
        monitor.$launcherMode.receive(on: RunLoop.main).sink { [weak self] cur in
            self?.launcherModeItems.forEach { $0.1.state = $0.0 == cur ? .on : .off }
        }.store(in: &cancellables)
        monitor.$messengerLayout.receive(on: RunLoop.main).sink { [weak self] cur in
            self?.messengerLayoutItems.forEach { $0.1.state = $0.0 == cur ? .on : .off }
        }.store(in: &cancellables)
        monitor.$avatarStyleMode.receive(on: RunLoop.main).sink { [weak self] cur in
            self?.styleItems.forEach { $0.1.state = $0.0 == cur ? .on : .off }
        }.store(in: &cancellables)
        monitor.$dockLayoutMode.receive(on: RunLoop.main).sink { [weak self] cur in
            self?.layoutItems.forEach { $0.1.state = $0.0 == cur ? .on : .off }
        }.store(in: &cancellables)
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        applyMenuBarSymbol(name: "sparkles", tint: nil)
        button.toolTip = "AgentPet — AI Agent 桌面小夥伴"
    }

    private func applyMenuBarSymbol(name: String, tint: NSColor?) {
        guard let button = statusItem.button else { return }
        if let icon = NSImage(systemSymbolName: name, accessibilityDescription: "AgentPet") {
            icon.isTemplate = (tint == nil)
            button.image = icon
            button.contentTintColor = tint
            button.imagePosition = .imageLeading
        } else {
            button.title = "Pet"
        }
    }

    private func setupMenu() {
        let menu = NSMenu(); menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let m = NSMenuItem(title: title, action: action, keyEquivalent: key); m.target = self; return m
        }

        summaryItem.isEnabled = false
        for m in [notificationItem, toggleVisibilityItem, autoHideItem, markAllReadItem] { m.target = self }

        let modeParent = NSMenuItem(title: "啟動模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        launcherModeItems = LauncherMode.allCases.map { mode in
            let m = item(mode.displayName, #selector(selectLauncherMode(_:)))
            m.representedObject = mode.rawValue
            m.state = mode == monitor.launcherMode ? .on : .off
            modeMenu.addItem(m)
            return (mode, m)
        }
        modeParent.submenu = modeMenu

        let messengerLayoutParent = NSMenuItem(title: "通訊列寬度", action: nil, keyEquivalent: "")
        let messengerLayoutMenu = NSMenu()
        messengerLayoutItems = MessengerLayout.allCases.map { layout in
            let m = item(layout.displayName, #selector(selectMessengerLayout(_:)))
            m.representedObject = layout.rawValue
            m.state = layout == monitor.messengerLayout ? .on : .off
            messengerLayoutMenu.addItem(m)
            return (layout, m)
        }
        messengerLayoutParent.submenu = messengerLayoutMenu

        let styleParent = NSMenuItem(title: "角色風格", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        styleItems = AvatarStyleMode.allCases.map { mode in
            let m = item(mode.displayName, #selector(selectStyleMode(_:))); m.representedObject = mode.rawValue
            m.state = mode == monitor.avatarStyleMode ? .on : .off; styleMenu.addItem(m); return (mode, m)
        }
        styleParent.submenu = styleMenu

        let layoutParent = NSMenuItem(title: "桌寵排列方式", action: nil, keyEquivalent: "")
        let layoutMenu = NSMenu()
        layoutItems = DockLayoutMode.allCases.map { mode in
            let m = item(mode.displayName, #selector(selectLayoutMode(_:))); m.representedObject = mode.rawValue
            m.state = mode == monitor.dockLayoutMode ? .on : .off; layoutMenu.addItem(m); return (mode, m)
        }
        layoutParent.submenu = layoutMenu

        let items: [NSMenuItem] = [
            summaryItem, notificationItem, .separator(),
            item("新增 Agent...", #selector(openNewAgent), key: "n"), .separator(),
            modeParent, messengerLayoutParent, .separator(),
            toggleVisibilityItem, autoHideItem, markAllReadItem, .separator(),
            styleParent, layoutParent, item("隨機換臉", #selector(rerollAllFaces)), item("重置視窗位置", #selector(resetPosition)), .separator(),
            item("結束 AgentPet", #selector(quitApp), key: "q")
        ]
        items.forEach(menu.addItem)
        statusItem.menu = menu
    }

    private func updateStatusDisplay(agents: [AgentInstance]) {
        let summary = MessengerAggregator.summarizeNotifications(from: agents)
        let idleUnread = agents.filter { $0.state == .idle && $0.hasUnread }.count
        let anyUnread = agents.filter(\.hasUnread).count

        if let button = statusItem.button {
            switch summary.urgency {
            case .waitingPermission:
                applyMenuBarSymbol(name: "bell.badge.fill", tint: NSColor.systemOrange)
                button.title = " \(summary.totalPendingCount)"
            case .error:
                applyMenuBarSymbol(name: "bell.badge.fill", tint: NSColor.systemRed)
                button.title = " \(summary.totalPendingCount)"
            case .unread:
                applyMenuBarSymbol(name: "bell.badge.fill", tint: nil)
                button.title = " \(summary.totalPendingCount)"
            case .none:
                applyMenuBarSymbol(name: "sparkles", tint: nil)
                button.title = agents.isEmpty ? "" : " \(agents.count)"
            }
        }

        if agents.isEmpty {
            summaryItem.title = "目前無執行中的 AI Agent"
        } else {
            let working = agents.filter { $0.state == .working }.count
            let waiting = agents.filter { $0.state == .waiting }.count
            let idleRead = agents.filter { $0.state == .idle && !$0.hasUnread }.count
            summaryItem.title = "共 \(agents.count) 個（⚡\(working) ❓\(waiting) 📩\(idleUnread) 💤\(idleRead)）"
        }

        switch summary.urgency {
        case .waitingPermission:
            notificationItem.title = "🔔 處理待確認權限（\(summary.waitingPermissionCount)）"
        case .error:
            notificationItem.title = "🔔 查看異常 Agent（\(summary.errorCount)）"
        case .unread:
            notificationItem.title = "🔔 開啟最新未讀對話（\(summary.unreadCount)）"
        case .none:
            notificationItem.title = "🔔 無待處理通知（聚焦入口視窗）"
        }

        markAllReadItem.isEnabled = anyUnread > 0
        markAllReadItem.title = anyUnread > 0 ? "全部標記已讀（\(anyUnread)）" : "全部標記已讀"
        autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off
    }

    @objc private func handleNotificationAction() { panelController.handleNotificationTap() }
    @objc private func openNewAgent() { panelController.show(); panelController.toggleNewAgentPanel(anchorRect: panelController.activeLauncherFrame) }
    @objc private func toggleVisibility() { panelController.toggleVisibility() }
    @objc private func toggleAutoHide() { panelController.autoHideWhenEmpty.toggle(); autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off }
    @objc private func markAllAsRead() { monitor.markAllAsRead() }
    @objc private func selectLauncherMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = LauncherMode(rawValue: raw) {
            monitor.launcherMode = mode
        }
    }
    @objc private func selectMessengerLayout(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let layout = MessengerLayout(rawValue: raw) {
            monitor.messengerLayout = layout
            if monitor.launcherMode != .messenger {
                monitor.launcherMode = .messenger
            }
        }
    }
    @objc private func selectStyleMode(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let m = AvatarStyleMode(rawValue: raw) { monitor.avatarStyleMode = m } }
    @objc private func selectLayoutMode(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let m = DockLayoutMode(rawValue: raw) { monitor.dockLayoutMode = m } }
    @objc private func rerollAllFaces() { monitor.rerollAllAvatars() }
    @objc private func resetPosition() { panelController.show(); panelController.resetPosition() }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
