import AppKit
import AgentPetCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = AgentMonitor(pollInterval: 2.0)
    private var panelController: FloatingPanelController?
    private var statusBarController: StatusBarController?
    private var hookServer: LocalHookServer?
    private var signalSources: [DispatchSourceSignal] = []
    private var bypassQuitConfirmation = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        installMainMenu()
        installShutdownSignalHandlers()

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bypassQuitConfirmation = true
            }
        }

        let args = Set(CommandLine.arguments)
        if args.contains("--demo") {
            monitor.demoModeEnabled = true
        }

        let panelController = FloatingPanelController(monitor: monitor)
        self.panelController = panelController

        let statusBarController = StatusBarController(monitor: monitor, panelController: panelController)
        self.statusBarController = statusBarController

        let controlService = AgentControlService(monitor: monitor)
        let hookServer = LocalHookServer(controlService: controlService) { [weak monitor] event in
            Task { @MainActor in
                monitor?.applyHookEvent(event)
            }
        }
        hookServer.start()
        self.hookServer = hookServer

        monitor.start()
        panelController.show()

        print("[AgentPet] 啟動完成（每 2 秒掃描 claude / codex / agy）")
        print("[AgentPet] Hook Unix Socket: \(hookServer.socketPath)")
        if hookServer.httpPort > 0 {
            print("[AgentPet] Hook HTTP API:    http://127.0.0.1:\(hookServer.httpPort)/event (/hooks/claude, /hooks/agy)")
            print("[AgentPet] Control HTTP API: http://127.0.0.1:\(hookServer.httpPort)/agents (backend: \(controlService.configuration.workerBackend.rawValue))")
        }
        if let tokenPath = hookServer.controlTokenPath {
            print("[AgentPet] Control Token:    \(tokenPath)")
        }
        print("[AgentPet] 自訂 Sprite 路徑:  \(CustomSpriteLoader.defaultSpritesDirectory.path)")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !bypassQuitConfirmation else { return .terminateNow }
        let activeCount = ManagedPTYManager.shared.activeSessionCount + StructuredWorkerRegistry.shared.activeWorkerCount
        guard activeCount > 0 else { return .terminateNow }

        NSApp.activateCompat()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "目前有 \(activeCount) 個背景 Agent 執行中"
        alert.informativeText = "結束 AgentPet 會一併關閉它們，確定要結束嗎？"
        alert.addButton(withTitle: "結束並關閉")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
        hookServer?.stop()
        StructuredWorkerRegistry.shared.stopAllSync()
        ManagedPTYManager.shared.terminateAll()
    }

    private func installShutdownSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                StructuredWorkerRegistry.shared.stopAllSync()
                ManagedPTYManager.shared.terminateAll()
                Task { @MainActor [weak self] in
                    self?.bypassQuitConfirmation = true
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Registers a standard hidden macOS mainMenu with an Edit menu so keyboard shortcuts
    /// (`⌘C`, `⌘V`, `⌘X`, `⌘A`, `⌘Z`, `⇧⌘Z`) route properly to TextFields, selectable Text, and NSAlert inputs
    /// even when running as an `.accessory` SwiftPM binary without a storyboard/nib.
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit AgentPet",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

extension NSPanel {
    /// Handles standard macOS text editing shortcuts (`⌘C/⌘V/⌘X/⌘A/⌘Z/⇧⌘Z`) directly on floating
    /// `.nonactivatingPanel` windows — including when Caps Lock or Chinese IME (Zhuyin/Pinyin) is active.
    func performStandardEditKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }

        if flags == .command {
            switch key {
            case "c":
                return dispatchStandardEditAction(#selector(NSText.copy(_:)))
            case "v":
                return dispatchStandardEditAction(#selector(NSText.paste(_:)))
            case "x":
                return dispatchStandardEditAction(#selector(NSText.cut(_:)))
            case "a":
                return dispatchStandardEditAction(#selector(NSText.selectAll(_:)))
            case "z":
                return dispatchStandardEditAction(Selector(("undo:")))
            default:
                return false
            }
        } else if flags == [.command, .shift], key == "z" {
            return dispatchStandardEditAction(Selector(("redo:")))
        }
        return false
    }

    private func dispatchStandardEditAction(_ action: Selector) -> Bool {
        if NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        return firstResponder?.tryToPerform(action, with: self) ?? false
    }
}
