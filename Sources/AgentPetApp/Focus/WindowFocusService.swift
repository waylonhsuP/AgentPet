import AppKit
import ApplicationServices
import AgentPetCore

/// Focuses the owning Terminal emulator or IDE window for an agent,
/// and delegates generic IDE opening/choosing to `IDEService`.
@MainActor
enum WindowFocusService {
    private static let preferredHostBundleIds: [String] = [
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.exafunction.windsurf",
        "com.google.antigravity",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "dev.warp.Warp-Stable",
        "com.github.wez.wezterm",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper"
    ]

    /// Focuses the Terminal or IDE window hosting `agent`.
    /// If the agent is running in a detached background `tmux` session (spawned by AgentPet with no terminal),
    /// opens/focuses its project folder in the user's running or selected IDE.
    static func focus(agent: AgentInstance) {
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let appByPid = Dictionary(uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) })

        if !agent.isDemo {
            let table = ProcessTreeResolver.captureTable()
            let guiPids = Set(appByPid.keys)
            let channel = TerminalInputInjector.detectChannel(for: agent.pid)
            let tmuxSession: String?
            if case .tmux(_, let sessionName) = channel {
                tmuxSession = sessionName
            } else {
                tmuxSession = nil
            }

            if let hostPid = ProcessTreeResolver.findHostAppPid(
                for: agent.pid,
                guiAppPids: guiPids,
                in: table,
                preferredTmuxSession: tmuxSession
            ),
               let hostApp = appByPid[hostPid] {
                focusApplication(hostApp, matching: agent)
                return
            }

            // Detached AgentPet-launched tmux session (no attached terminal window) -> open in IDE!
            if tmuxSession != nil {
                IDEService.openOrFocusProjectInIDE(cwd: agent.cwd)
                return
            }
        }

        // Fallback: look for a running IDE / Terminal app whose window title matches `projectLabel`.
        let knownRunning = preferredHostBundleIds.compactMap { bundleId in
            regularApps.first { $0.bundleIdentifier == bundleId }
        }

        if AXIsProcessTrusted() {
            for app in knownRunning {
                if raiseMatchingWindow(in: app, projectLabel: agent.projectLabel, cwd: agent.cwd) {
                    activate(app)
                    return
                }
            }
        }

        if let fallbackApp = knownRunning.first {
            focusApplication(fallbackApp, matching: agent)
        } else {
            IDEService.openOrFocusProjectInIDE(cwd: agent.cwd)
        }
    }

    /// Focuses an already-running IDE for `cwd`, or prompts the user to select an IDE if none is open.
    static func openOrFocusInIDE(cwd: String?) {
        IDEService.openOrFocusProjectInIDE(cwd: cwd)
    }

    /// Opens a Terminal.app window attached directly to an existing `tmux` session (useful for detached agents).
    static func attachTmuxInTerminal(sessionName: String) {
        guard let tmuxURL = AgentResumeCommandBuilder.resolveExecutableURL(named: "tmux") else { return }
        let cmd = "\(AgentLauncher.shellSingleQuoted(tmuxURL.path)) attach -t \(AgentLauncher.shellSingleQuoted(sessionName))"
        let script = """
        on run argv
            set cmdText to item 1 of argv
            tell application "Terminal"
                activate
                do script cmdText
            end tell
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, "--", cmd]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
    }

    // MARK: - Internal Focusing Helpers

    private static func focusApplication(_ app: NSRunningApplication, matching agent: AgentInstance) {
        let raisedSpecificWindow = AXIsProcessTrusted()
            && raiseMatchingWindow(in: app, projectLabel: agent.projectLabel, cwd: agent.cwd)

        // If the host is a known IDE and Accessibility didn't raise a specific window,
        // opening the folder URL focuses that exact workspace window cleanly.
        let installedIDEBundleIds = Set(IDEService.installedIDEs().map(\.bundleId))
        let isIDE = app.bundleIdentifier.map { installedIDEBundleIds.contains($0) } ?? false

        if isIDE, !raisedSpecificWindow, let cwd = agent.cwd, !cwd.isEmpty,
           FileManager.default.fileExists(atPath: cwd),
           let appURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([URL(fileURLWithPath: cwd)], withApplicationAt: appURL, configuration: config, completionHandler: nil)
            return
        }

        activate(app)
    }

    private static func activate(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            app.activate()
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    @discardableResult
    private static func raiseMatchingWindow(
        in app: NSRunningApplication,
        projectLabel: String,
        cwd: String?
    ) -> Bool {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windowsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard status == .success, let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return false
        }

        let needle = projectLabel.lowercased()
        let cwdLower = cwd?.lowercased()

        for window in windows {
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
                  let title = titleRef as? String else {
                continue
            }

            let titleLower = title.lowercased()
            let matchesLabel = !needle.isEmpty && titleLower.contains(needle)
            let matchesCwd = cwdLower.map { !$0.isEmpty && titleLower.contains($0) } ?? false

            if matchesLabel || matchesCwd {
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return true
            }
        }

        return false
    }
}
