import AppKit
import ApplicationServices
import AgentPetCore

/// Focuses the owning Terminal emulator or IDE window for an agent, or delegates to `IDEService`.
@MainActor
enum WindowFocusService {
    private static let preferredHostBundleIds: [String] = [
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "dev.zed.Zed-Preview",
        "com.exafunction.windsurf", "com.google.antigravity", "com.mitchellh.ghostty", "com.googlecode.iterm2",
        "com.apple.Terminal", "dev.warp.Warp-Stable", "com.github.wez.wezterm", "org.alacritty",
        "net.kovidgoyal.kitty", "co.zeit.hyper"
    ]

    static func focus(agent: AgentInstance) {
        let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        let appByPid = Dictionary(uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) })

        if !agent.isDemo {
            let table = ProcessTreeResolver.captureTable()
            let channel = TerminalInputInjector.detectChannel(for: agent.pid)
            if channel.isManagedPTY {
                IDEService.openOrFocusProjectInIDE(cwd: agent.cwd); return
            }
            var tmuxSession: String?
            if case .tmux(_, let name) = channel {
                tmuxSession = name
            }
            if let hostPid = ProcessTreeResolver.findHostAppPid(for: agent.pid, guiAppPids: Set(appByPid.keys), in: table, preferredTmuxSession: tmuxSession),
               let hostApp = appByPid[hostPid] {
                focusApplication(hostApp, matching: agent); return
            }
            if tmuxSession != nil { IDEService.openOrFocusProjectInIDE(cwd: agent.cwd); return }
        }

        let knownRunning = preferredHostBundleIds.compactMap { id in regularApps.first { $0.bundleIdentifier == id } }
        if AXIsProcessTrusted(), let hit = knownRunning.first(where: { raiseMatchingWindow(in: $0, projectLabel: agent.projectLabel, cwd: agent.cwd) }) {
            activate(hit); return
        }
        if let fallback = knownRunning.first { focusApplication(fallback, matching: agent) }
        else { IDEService.openOrFocusProjectInIDE(cwd: agent.cwd) }
    }

    static func openOrFocusInIDE(cwd: String?) { IDEService.openOrFocusProjectInIDE(cwd: cwd) }

    static func attachTmuxInTerminal(sessionName: String) {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return }
        let cmd = "\(AgentLauncher.shellSingleQuoted(tmuxURL.path)) attach -t \(AgentLauncher.shellSingleQuoted(sessionName))"
        let script = """
        on run argv
            tell application "Terminal"
                activate
                do script (item 1 of argv)
            end tell
        end run
        """
        Task.detached(priority: .userInitiated) { _ = ShellRunner.runAppleScript(script, arguments: [cmd], appLabel: "Terminal") }
    }

    private static func focusApplication(_ app: NSRunningApplication, matching agent: AgentInstance) {
        let raised = AXIsProcessTrusted() && raiseMatchingWindow(in: app, projectLabel: agent.projectLabel, cwd: agent.cwd)
        let ideIds = Set(IDEService.installedIDEs().map(\.bundleId))
        if !raised, app.bundleIdentifier.map({ ideIds.contains($0) }) == true,
           let cwd = agent.cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd), let appURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration(); config.activates = true
            NSWorkspace.shared.open([URL(fileURLWithPath: cwd)], withApplicationAt: appURL, configuration: config, completionHandler: nil)
            return
        }
        activate(app)
    }

    private static func activate(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) { app.activate() } else { app.activate(options: [.activateIgnoringOtherApps]) }
    }

    @discardableResult
    private static func raiseMatchingWindow(in app: NSRunningApplication, projectLabel: String, cwd: String?) -> Bool {
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return false }

        let needle = projectLabel.lowercased(), cwdLower = cwd?.lowercased()
        for window in windows {
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
                  let title = (titleRef as? String)?.lowercased() else { continue }
            let matchLabel = !needle.isEmpty && title.contains(needle)
            let matchCwd = cwdLower.map { !$0.isEmpty && title.contains($0) } ?? false
            if matchLabel || matchCwd {
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return true
            }
        }
        return false
    }
}
