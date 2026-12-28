import AppKit
import Combine
import AgentPetCore

/// Controls the macOS Menu Bar icon and menu actions (show/hide, avatar style, demo mode, reset position, quit).
@MainActor
final class StatusBarController: NSObject {
    private let statusItem: NSStatusItem
    private let monitor: AgentMonitor
    private let panelController: FloatingPanelController
    private var cancellables: Set<AnyCancellable> = []

    private let summaryItem = NSMenuItem(title: "掃描中...", action: nil, keyEquivalent: "")
    private let newAgentItem = NSMenuItem(title: "新增 Agent...", action: #selector(openNewAgent), keyEquivalent: "n")
    private let toggleVisibilityItem = NSMenuItem(title: "隱藏浮動視窗", action: #selector(toggleVisibility), keyEquivalent: "")
    private let autoHideItem = NSMenuItem(title: "無 Agent 時自動隱藏", action: #selector(toggleAutoHide), keyEquivalent: "")
    private let demoModeItem = NSMenuItem(title: "模擬預覽模式 (Demo)", action: #selector(toggleDemoMode), keyEquivalent: "")
    private let markAllReadItem = NSMenuItem(title: "全部標記已讀", action: #selector(markAllAsRead), keyEquivalent: "")
    private let styleMenuItem = NSMenuItem(title: "角色風格", action: nil, keyEquivalent: "")
    private var styleOptionItems: [(mode: AvatarStyleMode, item: NSMenuItem)] = []
    private let layoutMenuItem = NSMenuItem(title: "排列方式", action: nil, keyEquivalent: "")
    private var layoutOptionItems: [(mode: DockLayoutMode, item: NSMenuItem)] = []
    private let rerollFacesItem = NSMenuItem(title: "隨機換臉", action: #selector(rerollAllFaces), keyEquivalent: "")
    private let resetPosItem = NSMenuItem(title: "重置視窗位置", action: #selector(resetPosition), keyEquivalent: "")
    private let openSpritesItem = NSMenuItem(title: "開啟自訂 Sprite 資料夾", action: #selector(openSpritesFolder), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "結束 AgentPet", action: #selector(quitApp), keyEquivalent: "q")

    init(monitor: AgentMonitor, panelController: FloatingPanelController) {
        self.monitor = monitor
        self.panelController = panelController
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        setupButton()
        setupMenu()

        panelController.onVisibilityChanged = { [weak self] isVisible in
            self?.toggleVisibilityItem.title = isVisible ? "隱藏浮動視窗" : "顯示浮動視窗"
        }

        monitor.$agents
            .receive(on: RunLoop.main)
            .sink { [weak self] agents in
                self?.updateStatusDisplay(agents: agents)
            }
            .store(in: &cancellables)

        monitor.$avatarStyleMode
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                self?.updateStyleCheckmarks(current: mode)
            }
            .store(in: &cancellables)

        monitor.$dockLayoutMode
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                self?.updateLayoutCheckmarks(current: mode)
            }
            .store(in: &cancellables)
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        if let icon = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "AgentPet") {
            icon.isTemplate = true
            button.image = icon
            button.imagePosition = .imageLeading
        } else {
            button.title = "Pet"
        }
        button.toolTip = "AgentPet — AI Agent 桌面小夥伴"
    }

    private func setupMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        summaryItem.isEnabled = false
        menu.addItem(summaryItem)
        menu.addItem(.separator())

        for item in [newAgentItem, toggleVisibilityItem, autoHideItem, demoModeItem, markAllReadItem, rerollFacesItem, resetPosItem, openSpritesItem, quitItem] {
            item.target = self
        }

        // Avatar style mode submenu (Mixed / Anime Only / Minecraft 10×5 Only)
        let styleSubmenu = NSMenu()
        styleOptionItems = AvatarStyleMode.allCases.map { mode in
            let item = NSMenuItem(title: mode.displayName, action: #selector(selectStyleMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            styleSubmenu.addItem(item)
            return (mode: mode, item: item)
        }
        styleMenuItem.submenu = styleSubmenu
        updateStyleCheckmarks(current: monitor.avatarStyleMode)

        // Dock layout mode submenu (3-column 九宮格 / 4-column grid / horizontal strip)
        let layoutSubmenu = NSMenu()
        layoutOptionItems = DockLayoutMode.allCases.map { mode in
            let item = NSMenuItem(title: mode.displayName, action: #selector(selectLayoutMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            layoutSubmenu.addItem(item)
            return (mode: mode, item: item)
        }
        layoutMenuItem.submenu = layoutSubmenu
        updateLayoutCheckmarks(current: monitor.dockLayoutMode)

        menu.addItem(newAgentItem)
        menu.addItem(.separator())
        menu.addItem(toggleVisibilityItem)
        menu.addItem(autoHideItem)
        menu.addItem(demoModeItem)
        menu.addItem(markAllReadItem)
        menu.addItem(.separator())
        menu.addItem(styleMenuItem)
        menu.addItem(layoutMenuItem)
        menu.addItem(rerollFacesItem)
        menu.addItem(resetPosItem)
        menu.addItem(.separator())
        menu.addItem(openSpritesItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStyleCheckmarks(current: AvatarStyleMode) {
        for entry in styleOptionItems {
            entry.item.state = (entry.mode == current) ? .on : .off
        }
    }

    private func updateLayoutCheckmarks(current: DockLayoutMode) {
        for entry in layoutOptionItems {
            entry.item.state = (entry.mode == current) ? .on : .off
        }
    }

    private func updateStatusDisplay(agents: [AgentInstance]) {
        let idleUnread = agents.filter { $0.state == .idle && $0.hasUnread }.count
        let anyUnread = agents.filter { $0.hasUnread }.count

        if let button = statusItem.button {
            if agents.isEmpty {
                button.title = ""
            } else if idleUnread > 0 {
                button.title = " \(agents.count) (•\(idleUnread))"
            } else {
                button.title = " \(agents.count)"
            }
        }

        if agents.isEmpty {
            summaryItem.title = "目前無執行中的 AI Agent"
        } else {
            let working = agents.filter { $0.state == .working }.count
            let waiting = agents.filter { $0.state == .waiting }.count
            let idleRead = agents.filter { $0.state == .idle && !$0.hasUnread }.count
            let prefix = monitor.demoModeEnabled ? "[Demo] " : ""
            summaryItem.title = "\(prefix)共 \(agents.count) 個（⚡\(working) ❓\(waiting) 📩\(idleUnread) 💤\(idleRead)）"
        }

        markAllReadItem.isEnabled = anyUnread > 0
        markAllReadItem.title = anyUnread > 0 ? "全部標記已讀（\(anyUnread)）" : "全部標記已讀"
        demoModeItem.state = monitor.demoModeEnabled ? .on : .off
        autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off
    }

    @objc private func openNewAgent() {
        panelController.show()
        panelController.toggleNewAgentPanel(anchorRect: panelController.panel.frame)
    }

    @objc private func toggleVisibility() {
        panelController.toggleVisibility()
    }

    @objc private func toggleAutoHide() {
        panelController.autoHideWhenEmpty.toggle()
        autoHideItem.state = panelController.autoHideWhenEmpty ? .on : .off
    }

    @objc private func toggleDemoMode() {
        monitor.demoModeEnabled.toggle()
        demoModeItem.state = monitor.demoModeEnabled ? .on : .off
        if monitor.demoModeEnabled {
            panelController.show()
        }
    }

    @objc private func markAllAsRead() {
        monitor.markAllAsRead()
    }

    @objc private func selectStyleMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AvatarStyleMode(rawValue: raw) else { return }
        monitor.avatarStyleMode = mode
    }

    @objc private func selectLayoutMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DockLayoutMode(rawValue: raw) else { return }
        monitor.dockLayoutMode = mode
    }

    @objc private func rerollAllFaces() {
        monitor.rerollAllAvatars()
    }

    @objc private func resetPosition() {
        panelController.show()
        panelController.resetPosition()
    }

    @objc private func openSpritesFolder() {
        let folder = CustomSpriteLoader.defaultSpritesDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
