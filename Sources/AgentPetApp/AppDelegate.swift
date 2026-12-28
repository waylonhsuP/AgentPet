import AppKit
import AgentPetCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = AgentMonitor(pollInterval: 2.0)
    private var panelController: FloatingPanelController?
    private var statusBarController: StatusBarController?
    private var hookServer: LocalHookServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = Set(CommandLine.arguments)
        if args.contains("--demo") {
            monitor.demoModeEnabled = true
        }

        let panelController = FloatingPanelController(monitor: monitor)
        self.panelController = panelController

        let statusBarController = StatusBarController(monitor: monitor, panelController: panelController)
        self.statusBarController = statusBarController

        let hookServer = LocalHookServer { [weak monitor] event in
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
            print("[AgentPet] Hook HTTP API:    http://127.0.0.1:\(hookServer.httpPort)/event")
        }
        print("[AgentPet] 自訂 Sprite 路徑:  \(CustomSpriteLoader.defaultSpritesDirectory.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
        hookServer?.stop()
    }
}
