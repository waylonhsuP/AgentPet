import AppKit
import UniformTypeIdentifiers
import AgentPetCore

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

    private static let knownIDEs: [(name: String, bundleId: String)] = [
        ("VS Code", "com.microsoft.VSCode"), ("Cursor", "com.todesktop.230313mzl4w4u92"),
        ("Zed", "dev.zed.Zed"), ("Windsurf", "com.exafunction.windsurf"),
        ("Antigravity", "com.google.antigravity"), ("Zed Preview", "dev.zed.Zed-Preview"),
        ("VS Code Insiders", "com.microsoft.VSCodeInsiders"), ("Xcode", "com.apple.dt.Xcode"),
        ("IntelliJ IDEA", "com.jetbrains.intellij"), ("IntelliJ IDEA CE", "com.jetbrains.intellij.ce"),
        ("WebStorm", "com.jetbrains.WebStorm"), ("PyCharm", "com.jetbrains.pycharm"),
        ("PyCharm CE", "com.jetbrains.pycharm.ce"), ("GoLand", "com.jetbrains.goland"),
        ("Android Studio", "com.google.android.studio"), ("Sublime Text", "com.sublimetext.4"),
        ("Nova", "com.panic.Nova")
    ]

    static var preferredBundleId: String? {
        get { UserDefaults.standard.string(forKey: preferredIDEKey) }
        set { UserDefaults.standard.set(newValue, forKey: preferredIDEKey) }
    }

    static func installedIDEs() -> [IDEAppInfo] {
        var results: [IDEAppInfo] = []
        var seen = Set<String>()
        for entry in knownIDEs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundleId),
               seen.insert(entry.bundleId).inserted {
                results.append(IDEAppInfo(name: entry.name, bundleId: entry.bundleId, appURL: url))
            }
        }
        if let customPath = UserDefaults.standard.string(forKey: customIDEPathKey),
           FileManager.default.fileExists(atPath: customPath) {
            let info = appInfo(from: URL(fileURLWithPath: customPath))
            if seen.insert(info.bundleId).inserted { results.append(info) }
        }
        return results
    }

    static func runningIDEs() -> [IDEAppInfo] {
        let running = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }.compactMap(\.bundleIdentifier))
        return installedIDEs().filter { running.contains($0.bundleId) }
    }

    static func openOrFocusProjectInIDE(cwd: String?) {
        let running = runningIDEs()
        if let target = (preferredBundleId.flatMap { pref in running.first { $0.bundleId == pref } } ?? running.first) {
            openProject(cwd: cwd, in: target)
        } else {
            promptToChooseIDE(cwd: cwd)
        }
    }

    static func openProject(cwd: String?, in ide: IDEAppInfo) {
        let config = NSWorkspace.OpenConfiguration(); config.activates = true
        if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
            NSWorkspace.shared.open([URL(fileURLWithPath: cwd)], withApplicationAt: ide.appURL, configuration: config, completionHandler: nil)
        } else {
            NSWorkspace.shared.openApplication(at: ide.appURL, configuration: config, completionHandler: nil)
        }
    }

    static func promptToChooseIDE(cwd: String?) {
        let installed = installedIDEs()
        guard !installed.isEmpty else { pickCustomIDEAndOpen(cwd: cwd); return }

        NSApp.activateCompat()
        let alert = NSAlert()
        alert.messageText = "選擇要開啟專案的 IDE"
        let folderName = cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "此專案"
        alert.informativeText = "目前沒有偵測到開啟中的 IDE，請選擇要用哪個編輯器開啟「\(folderName)」："
        alert.alertStyle = .informational
        alert.addButton(withTitle: "開啟"); alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 58))
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 28, width: 280, height: 26), pullsDown: false)
        installed.forEach { popup.addItem(withTitle: $0.name) }
        popup.menu?.addItem(.separator())
        popup.addItem(withTitle: "選擇其他應用程式...")
        if let pref = preferredBundleId, let idx = installed.firstIndex(where: { $0.bundleId == pref }) { popup.selectItem(at: idx) }

        let remember = NSButton(checkboxWithTitle: "記住為預設偏好 IDE", target: nil, action: nil)
        remember.frame = NSRect(x: 0, y: 2, width: 280, height: 20); remember.state = .on
        container.addSubview(popup); container.addSubview(remember)
        alert.accessoryView = container; alert.window.level = .floating

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let idx = popup.indexOfSelectedItem
        if idx >= 0 && idx < installed.count {
            if remember.state == .on { preferredBundleId = installed[idx].bundleId }
            openProject(cwd: cwd, in: installed[idx])
        } else {
            pickCustomIDEAndOpen(cwd: cwd, rememberAsDefault: remember.state == .on)
        }
    }

    static func pickCustomIDEAndOpen(cwd: String?, rememberAsDefault: Bool = true) {
        NSApp.activateCompat()
        let panel = NSOpenPanel()
        panel.title = "選擇 IDE 應用程式"; panel.prompt = "選擇"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]; panel.level = .floating
        guard panel.runModal() == .OK, let appURL = panel.url else { return }

        UserDefaults.standard.set(appURL.path, forKey: customIDEPathKey)
        let info = appInfo(from: appURL)
        if rememberAsDefault { preferredBundleId = info.bundleId }
        openProject(cwd: cwd, in: info)
    }

    private static func appInfo(from appURL: URL) -> IDEAppInfo {
        let bundle = Bundle(url: appURL)
        let bundleId = bundle?.bundleIdentifier ?? appURL.path
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        return IDEAppInfo(name: name, bundleId: bundleId, appURL: appURL)
    }
}
