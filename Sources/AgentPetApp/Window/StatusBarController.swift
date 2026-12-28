import AppKit
import Combine
import AgentPetCore

/// Controls the macOS Menu Bar icon and menu actions.
@MainActor
final class StatusBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor: AgentMonitor
    private let panelController: FloatingPanelController
    private var cancellables: Set<AnyCancellable> = []

    private let summaryItem = NSMenuItem(title: "掃描中...", action: nil, keyEquivalent: "")
    private let toggleVisibilityItem = NSMenuItem(title: "隱藏浮動視窗", action: #selector(toggleVisibility), keyEquivalent: "")
    private let autoHideItem = NSMenuItem(title: "無 Agent 時自動隱藏", action: #selector(toggleAutoHide), keyEquivalent: "")
    private let demoModeItem = NSMenuItem(title: "模擬預覽模式 (Demo)", action: #selector(toggleDemoMode), keyEquivalent: "")
    private let markAllReadItem = NSMenuItem(title: "全部標記已讀", action: #selector(markAllAsRead), keyEquivalent: "")
    private var styleItems: [(AvatarStyleMode, NSMenuItem)] = []
    private var layoutItems: [(DockLayoutMode, NSMenuItem)] = []

    init(monitor: AgentMonitor, panelController: FloatingPanelController) {
        self.monitor = monitor
        self.panelController = panelController
        super.init()
        setupButton()
        setupMenu()

        panelController.onVisibilityChanged = { [weak self] visible in
            self?.toggleVisibilityItem.title = visible ? "隱藏浮動視窗" : "顯示浮動視窗"
        }
        monitor.$agents.receive(on: RunLoop.main).sink { [weak self] in self?.updateStatusDisplay(agents: $0) }.store(in: &cancellables)
        monitor.$avatarStyleMode.receive(on: RunLoop.main).sink { [weak self] cur in self?.styleItems.forEach { $0.1.state = $0.0 == cur ? .on : .off } }.store(in: &cancellables)
        monitor.$dockLayoutMode.receive(on: RunLoop.main).sink { [weak self] cur in self?.layoutItems.forEach { $0.1.state = $0.0 == cur ? .on : .off } }.store(in: &cancellables)
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        if let icon = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "AgentPet") {
            icon.isTemplate = true; button.image = icon; button.imagePosition = .imageLeading
        } else {
            button.title = "Pet"
        }
        button.toolTip = "AgentPet — AI Agent 桌面小夥伴"
    }

    private func setupMenu() {
        let menu = NSMenu(); menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let m = NSMenuItem(title: title, action: action, keyEquivalent: key); m.target = self; return m
        }

        summaryItem.isEnabled = false
        for m in [toggleVisibilityItem, autoHideItem, demoModeItem, markAllReadItem] { m.target = self }

        let styleParent = NSMenuItem(title: "角色風格", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        styleItems = AvatarStyleMode.allCases.map { mode in
            let m = item(mode.displayName, #selector(selectStyleMode(_:))); m.representedObject = mode.rawValue
            m.state = mode == monitor.avatarStyleMode ? .on : .off; styleMenu.addItem(m); return (mode, m)
        }
        styleParent.submenu = styleMenu

        let layoutParent = NSMenuItem(title: "排列方式", action: nil, keyEquivalent: "")
        let layoutMenu = NSMenu()
        layoutItems = DockLayoutMode.allCases.map { mode in
            let m = item(mode.displayName, #selector(selectLayoutMode(_:))); m.representedObject = mode.rawValue
            m.state = mode == monitor.dockLayoutMode ? .on : .off; layoutMenu.addItem(m); return (mode, m)
        }
        layoutParent.submenu = layoutMenu

        let items: [NSMenuItem] = [
            summaryItem, .separator(),
            item("新增 Agent...", #selector(openNewAgent), key: "n"), .separator(),
            toggleVisibilityItem, autoHideItem, demoModeItem, markAllReadItem, .separator(),
            styleParent, layoutParent, item("隨機換臉", #selector(rerollAllFaces)), item("重置視窗位置", #selector(resetPosition)), .separator(),
            item("開啟自訂 Sprite 資料夾", #selector(openSpritesFolder)), .separator(),
            item("結束 AgentPet", #selector(quitApp), key: "q")
        ]
        items.forEach(menu.addItem)
        statusItem.menu = menu
    }

    private func updateStatusDisplay(agents: [AgentInstance]) {
        let idleUnread = agents.filter { $0.state == .idle && $0.hasUnread }.count
        let anyUnread = agents.filter(\.hasUnread).count

        if let button = statusItem.button {
            button.title = agents.isEmpty ? "" : (idleUnread > 0 ? " \(agents.count) (•\(idleUnread))" : " \(agents.count)")
        }
        if agents.isEmpty {
            summaryItem.title = "目前無執行中的 AI Agent"
        } else {
            let working = agents.filter { $0.state == .working }.count
            let waiting = agents.filter { $0.state == .waiting }.count
            let idleRead = agents.filter { $0.state == .idle && !$0.hasUnread }.count
            summaryItem.title = "\(monitor.demoModeEnabled ? "[Demo] " : "")共 \(agents.count) 個（⚡\(working) ❓\(waiting) 📩\(idleUnread) 💤\(idleRead)）"
        }
        markAllReadItem.isEnabled = anyUnread > 0
        markAllReadItem.title = anyUnread > 0 ? "全部標記已讀（\(anyUnread)）" : "全部標記已讀"
        demoModeItem.state = monitor.demoModeEnabled ? .on : .off
        autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off
    }

    @objc private func openNewAgent() { panelController.show(); panelController.toggleNewAgentPanel(anchorRect: panelController.panel.frame) }
    @objc private func toggleVisibility() { panelController.toggleVisibility() }
    @objc private func toggleAutoHide() { panelController.autoHideWhenEmpty.toggle(); autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off }
    @objc private func toggleDemoMode() {
        monitor.demoModeEnabled.toggle(); demoModeItem.state = monitor.demoModeEnabled ? .on : .off
        if monitor.demoModeEnabled { panelController.show() }
    }
    @objc private func markAllAsRead() { monitor.markAllAsRead() }
    @objc private func selectStyleMode(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let m = AvatarStyleMode(rawValue: raw) { monitor.avatarStyleMode = m } }
    @objc private func selectLayoutMode(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let m = DockLayoutMode(rawValue: raw) { monitor.dockLayoutMode = m } }
    @objc private func rerollAllFaces() { monitor.rerollAllAvatars() }
    @objc private func resetPosition() { panelController.show(); panelController.resetPosition() }
    @objc private func openSpritesFolder() {
        let folder = CustomSpriteLoader.defaultSpritesDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
