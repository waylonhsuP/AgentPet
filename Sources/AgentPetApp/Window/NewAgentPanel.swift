import AppKit
import SwiftUI
import AgentPetCore

@MainActor
final class NewAgentPanelController {
    private let panelSize = NSSize(width: 424, height: 566)
    private let panel: FloatingGlassPanel
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private var lastAnchorRect: NSRect?

    var onLaunched: ((NewAgentLaunchOutcome, NSRect?) -> Void)?

    init() {
        self.panel = FloatingGlassPanel(size: panelSize, levelOffset: 2, canFocus: true)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
        panel.onEscape = { [weak self] in self?.close() }
    }

    var isOpen: Bool { panel.isVisible }

    func toggle(anchorRect: NSRect?, suggestedFolders: [String]) {
        if isOpen { close(); return }
        open(anchorRect: anchorRect, suggestedFolders: suggestedFolders)
    }

    func open(anchorRect: NSRect?, suggestedFolders: [String]) {
        lastAnchorRect = anchorRect
        hostingView.rootView = AnyView(NewAgentView(
            suggestedFolders: suggestedFolders,
            onLaunched: { [weak self] outcome in
                let anchor = self?.lastAnchorRect
                self?.close()
                self?.onLaunched?(outcome, anchor)
            },
            onClose: { [weak self] in self?.close() }
        ))
        panel.setFrame(FloatingGlassPanel.anchoredFrame(size: panelSize, relativeTo: anchorRect), display: true)
        NSApp.activateCompat()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() { panel.orderOut(nil) }
}
