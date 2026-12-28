import AppKit
import ApplicationServices
import AgentPetCore

/// Focuses the owning Terminal emulator or Zed editor window when the user clicks an agent's face.
@MainActor
enum WindowFocusService {
    /// Known Zed and Terminal bundle identifiers in fallback priority order.
    private static let zedBundleIds: [String] = [
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "dev.zed.Zed-Nightly"
    ]

    private static let preferredHostBundleIds: [String] = [
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "dev.zed.Zed-Nightly",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "dev.warp.Warp-Stable",
        "com.github.wez.wezterm",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode"
    ]

    /// Focuses the Terminal or Zed window hosting `agent`.
    static func focus(agent: AgentInstance) {
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let appByPid = Dictionary(uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) })

        // 1. Real agent: trace `ppid` ancestry to find exact host app (Zed, Ghostty, iTerm2, Terminal, etc.).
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
        }

        // 2. Fallback: look for a running Zed / Terminal app whose window title matches `projectLabel`.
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

        // 3. Final fallback: focus running Zed (opening `cwd` if valid) or the first running Terminal app.
        if let fallbackApp = knownRunning.first {
            focusApplication(fallbackApp, matching: agent)
        }
    }

    /// Explicitly focuses or opens the agent's project folder in Zed editor.
    static func focusInZed(cwd: String?) {
        let zedURL = zedBundleIds.compactMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }.first

        if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd), let zedURL {
            let folderURL = URL(fileURLWithPath: cwd)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([folderURL], withApplicationAt: zedURL, configuration: config, completionHandler: nil)
            return
        }

        if let runningZed = NSWorkspace.shared.runningApplications.first(where: { app in
            guard let id = app.bundleIdentifier else { return false }
            return zedBundleIds.contains(id)
        }) {
            activate(runningZed)
        } else if let zedURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: zedURL, configuration: config, completionHandler: nil)
        }
    }

    // MARK: - Internal Focusing Helpers

    private static func focusApplication(_ app: NSRunningApplication, matching agent: AgentInstance) {
        let isZed = (app.bundleIdentifier.map { zedBundleIds.contains($0) } ?? false)
            || app.localizedName?.lowercased() == "zed"

        // If Accessibility is granted, raise the specific window matching the project name first.
        let raisedSpecificWindow = AXIsProcessTrusted()
            && raiseMatchingWindow(in: app, projectLabel: agent.projectLabel, cwd: agent.cwd)

        // For Zed, passing the project directory via NSWorkspace focuses that exact workspace window
        // even when Accessibility permission has not been granted.
        if isZed, !raisedSpecificWindow, let cwd = agent.cwd, !cwd.isEmpty,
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

    /// Uses macOS Accessibility API (only when already trusted; never triggers a prompt)
    /// to raise the exact window whose title matches `projectLabel` or `cwd`.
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
