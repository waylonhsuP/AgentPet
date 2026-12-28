import AppKit
import SwiftUI
import AgentPetCore

/// Floating borderless dark-glass panel for spawning a new Claude / Codex / agy agent on any folder
/// without opening a terminal or typing commands.
final class NewAgentPanel: NSPanel {
    var onEscape: (() -> Void)?

    init(size: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if performStandardEditKeyEquivalent(with: event) {
            return true
        }
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class NewAgentPanelController {
    private let panelSize = NSSize(width: 390, height: 430)
    private let panel: NewAgentPanel
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))

    var onLaunched: (() -> Void)?

    init() {
        self.panel = NewAgentPanel(size: panelSize)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        panel.onEscape = { [weak self] in
            self?.close()
        }
    }

    var isOpen: Bool {
        panel.isVisible
    }

    func toggle(anchorRect: NSRect?, suggestedFolders: [String]) {
        if isOpen {
            close()
            return
        }
        open(anchorRect: anchorRect, suggestedFolders: suggestedFolders)
    }

    func open(anchorRect: NSRect?, suggestedFolders: [String]) {
        let view = NewAgentView(
            suggestedFolders: suggestedFolders,
            onLaunched: { [weak self] in
                self?.close()
                self?.onLaunched?()
            },
            onClose: { [weak self] in
                self?.close()
            }
        )

        hostingView.rootView = AnyView(view)
        positionPanel(relativeTo: anchorRect)

        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel.orderOut(nil)
    }

    private func positionPanel(relativeTo anchorRect: NSRect?) {
        let screen = anchorRect.flatMap { rect in
            NSScreen.screens.first { $0.frame.intersects(rect) }
        } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x: CGFloat
        var y: CGFloat
        if let anchorRect, anchorRect.width > 0 {
            x = anchorRect.midX - panelSize.width / 2.0
            y = anchorRect.maxY + 12
            if y + panelSize.height > visible.maxY - 12 {
                y = max(visible.minY + 12, anchorRect.minY - panelSize.height - 12)
            }
        } else {
            x = visible.midX - panelSize.width / 2.0
            y = visible.midY - panelSize.height / 2.0
        }

        x = min(max(x, visible.minX + 12), visible.maxX - panelSize.width - 12)
        y = min(max(y, visible.minY + 12), visible.maxY - panelSize.height - 12)

        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
    }
}
