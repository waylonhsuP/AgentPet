import AppKit
import UniformTypeIdentifiers
import AgentPetCore

/// Represents an installed or running macOS IDE / code editor.
struct IDEAppInfo: Identifiable, Equatable, Hashable {
    var id: String { bundleId }
    let name: String
    let bundleId: String
    let appURL: URL
}

/// Discovers installed & running IDEs on macOS, focuses an already-open IDE for a project,
/// or lets the user pick an IDE when none is currently running.
@MainActor
enum IDEService {
    private static let preferredIDEKey = "agentpet.preferredIDE.bundleId"
    private static let customIDEPathKey = "agentpet.customIDE.appPath"

    /// Well-known macOS IDEs & code editors in sensible display order.
    private static let knownIDEs: [(name: String, bundleId: String)] = [
        ("VS Code", "com.microsoft.VSCode"),
        ("Cursor", "com.todesktop.230313mzl4w4u92"),
        ("Zed", "dev.zed.Zed"),
        ("Windsurf", "com.exafunction.windsurf"),
        ("Antigravity", "com.google.antigravity"),
        ("Zed Preview", "dev.zed.Zed-Preview"),
        ("VS Code Insiders", "com.microsoft.VSCodeInsiders"),
        ("Xcode", "com.apple.dt.Xcode"),
        ("IntelliJ IDEA", "com.jetbrains.intellij"),
        ("IntelliJ IDEA CE", "com.jetbrains.intellij.ce"),
        ("WebStorm", "com.jetbrains.WebStorm"),
        ("PyCharm", "com.jetbrains.pycharm"),
        ("PyCharm CE", "com.jetbrains.pycharm.ce"),
        ("GoLand", "com.jetbrains.goland"),
        ("Android Studio", "com.google.android.studio"),
        ("Sublime Text", "com.sublimetext.4"),
        ("Nova", "com.panic.Nova")
    ]

    static var preferredBundleId: String? {
        get { UserDefaults.standard.string(forKey: preferredIDEKey) }
        set { UserDefaults.standard.set(newValue, forKey: preferredIDEKey) }
    }

    /// Returns all known (plus any user-picked custom) IDEs installed on this Mac.
    static func installedIDEs() -> [IDEAppInfo] {
        var results: [IDEAppInfo] = []
        var seen: Set<String> = []

        for entry in knownIDEs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundleId),
               seen.insert(entry.bundleId).inserted {
                results.append(IDEAppInfo(name: entry.name, bundleId: entry.bundleId, appURL: url))
            }
        }

        // Include any custom IDE previously chosen via NSOpenPanel.
        if let customPath = UserDefaults.standard.string(forKey: customIDEPathKey),
           FileManager.default.fileExists(atPath: customPath) {
            let customURL = URL(fileURLWithPath: customPath)
            let bundle = Bundle(url: customURL)
            let bundleId = bundle?.bundleIdentifier ?? customURL.path
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? customURL.deletingPathExtension().lastPathComponent
            if seen.insert(bundleId).inserted {
                results.append(IDEAppInfo(name: name, bundleId: bundleId, appURL: customURL))
            }
        }

        return results
    }

    /// Returns installed IDEs that are currently running on this Mac.
    static func runningIDEs() -> [IDEAppInfo] {
        let runningBundleIds = Set(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && !$0.isTerminated }
                .compactMap(\.bundleIdentifier)
        )
        return installedIDEs().filter { runningBundleIds.contains($0.bundleId) }
    }

    /// Smart entry point:
    /// - If a supported IDE is currently running -> focuses/opens the project in that running IDE
    ///   (preferring the user's saved default IDE if multiple are running).
    /// - If NO IDE is currently running -> pops up an IDE chooser listing installed IDEs so the user can pick.
    static func openOrFocusProjectInIDE(cwd: String?) {
        let running = runningIDEs()

        if !running.isEmpty {
            if let pref = preferredBundleId, let matched = running.first(where: { $0.bundleId == pref }) {
                openProject(cwd: cwd, in: matched)
                return
            }
            openProject(cwd: cwd, in: running[0])
            return
        }

        // No IDE is currently open -> let the user pick which IDE to launch.
        promptToChooseIDE(cwd: cwd)
    }

    /// Opens or focuses `cwd` in a specific IDE application.
    static func openProject(cwd: String?, in ide: IDEAppInfo) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
            let folderURL = URL(fileURLWithPath: cwd)
            NSWorkspace.shared.open([folderURL], withApplicationAt: ide.appURL, configuration: config, completionHandler: nil)
        } else {
            NSWorkspace.shared.openApplication(at: ide.appURL, configuration: config, completionHandler: nil)
        }
    }

    /// Presents a native macOS dialog letting the user pick an installed IDE (or browse `/Applications`).
    static func promptToChooseIDE(cwd: String?) {
        let installed = installedIDEs()
        if installed.isEmpty {
            pickCustomIDEAndOpen(cwd: cwd)
            return
        }

        activateAppForModal()

        let alert = NSAlert()
        alert.messageText = "選擇要開啟專案的 IDE"
        let folderName = cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "此專案"
        alert.informativeText = "目前沒有偵測到開啟中的 IDE，請選擇要用哪個編輯器開啟「\(folderName)」："
        alert.alertStyle = .informational
        alert.addButton(withTitle: "開啟")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 58))

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 28, width: 280, height: 26), pullsDown: false)
        for ide in installed {
            popup.addItem(withTitle: ide.name)
        }
        popup.menu?.addItem(.separator())
        popup.addItem(withTitle: "選擇其他應用程式...")

        if let pref = preferredBundleId, let prefIdx = installed.firstIndex(where: { $0.bundleId == pref }) {
            popup.selectItem(at: prefIdx)
        }

        let rememberCheck = NSButton(
            checkboxWithTitle: "記住為預設偏好 IDE",
            target: nil,
            action: nil
        )
        rememberCheck.frame = NSRect(x: 0, y: 2, width: 280, height: 20)
        rememberCheck.state = .on

        container.addSubview(popup)
        container.addSubview(rememberCheck)
        alert.accessoryView = container

        alert.window.level = .floating
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        let selectedIndex = popup.indexOfSelectedItem
        if selectedIndex >= 0 && selectedIndex < installed.count {
            let chosen = installed[selectedIndex]
            if rememberCheck.state == .on {
                preferredBundleId = chosen.bundleId
            }
            openProject(cwd: cwd, in: chosen)
        } else {
            pickCustomIDEAndOpen(cwd: cwd, rememberAsDefault: rememberCheck.state == .on)
        }
    }

    /// Opens an `NSOpenPanel` at `/Applications` so the user can choose any custom `.app` editor.
    static func pickCustomIDEAndOpen(cwd: String?, rememberAsDefault: Bool = true) {
        activateAppForModal()

        let panel = NSOpenPanel()
        panel.title = "選擇 IDE 應用程式"
        panel.prompt = "選擇"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.level = .floating

        guard panel.runModal() == .OK, let appURL = panel.url else { return }

        UserDefaults.standard.set(appURL.path, forKey: customIDEPathKey)
        let bundle = Bundle(url: appURL)
        let bundleId = bundle?.bundleIdentifier ?? appURL.path
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent

        if rememberAsDefault {
            preferredBundleId = bundleId
        }
        let info = IDEAppInfo(name: name, bundleId: bundleId, appURL: appURL)
        openProject(cwd: cwd, in: info)
    }

    private static func activateAppForModal() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
