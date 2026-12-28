import AppKit
import SwiftUI
import AgentPetCore

/// Lightweight click-through floating panel used to show hover details above an agent character
/// without ever clipping against the main strip bounds or stealing focus.
final class TooltipPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 230, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class TooltipPanelController {
    private let panel = TooltipPanel()
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))

    private var currentAgentId: String?
    private var currentAnchorRect: NSRect?

    init() {
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
    }

    func show(agent: AgentInstance, anchorRect: NSRect) {
        currentAgentId = agent.id
        currentAnchorRect = anchorRect
        render(agent: agent, anchorRect: anchorRect)
        panel.orderFrontRegardless()
    }

    func hide(forAgentId id: String?) {
        if let id, id != currentAgentId {
            return
        }
        currentAgentId = nil
        currentAnchorRect = nil
        panel.orderOut(nil)
    }

    func refreshIfShowing(from agents: [AgentInstance]) {
        guard let currentAgentId, let anchorRect = currentAnchorRect else { return }
        if let updated = agents.first(where: { $0.id == currentAgentId }) {
            render(agent: updated, anchorRect: anchorRect)
        } else {
            hide(forAgentId: nil)
        }
    }

    private func render(agent: AgentInstance, anchorRect: NSRect) {
        hostingView.rootView = AnyView(AgentTooltipView(agent: agent))
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let width = max(210, ceil(size.width))
        let height = max(72, ceil(size.height))

        let screen = NSScreen.screens.first { $0.frame.intersects(anchorRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = anchorRect.midX - width / 2.0
        x = min(max(x, visible.minX + 10), visible.maxX - width - 10)

        // Prefer above the character; flip below if near the top edge of the screen.
        var y = anchorRect.maxY + 8
        if y + height > visible.maxY - 8 {
            y = max(visible.minY + 8, anchorRect.minY - height - 8)
        }

        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}
