import AppKit

// Entry point for `swift run` without needing an Xcode .app bundle.
// Uses `.accessory` activation policy so AgentPet lives in the Menu Bar + floating panel with no Dock icon.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let delegate = AppDelegate()
    app.delegate = delegate

    app.run()
}
