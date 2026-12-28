import AppKit
import SwiftUI
import AgentPetCore

@MainActor
final class TooltipPanelController {
    private let panel = FloatingGlassPanel(size: NSSize(width: 230, height: 100), levelOffset: 1, ignoresMouse: true, movable: false)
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
        if let id, id != currentAgentId { return }
        currentAgentId = nil; currentAnchorRect = nil
        panel.orderOut(nil)
    }

    func refreshIfShowing(from agents: [AgentInstance]) {
        guard let id = currentAgentId, let anchor = currentAnchorRect else { return }
        if let updated = agents.first(where: { $0.id == id }) { render(agent: updated, anchorRect: anchor) } else { hide(forAgentId: nil) }
    }

    private func render(agent: AgentInstance, anchorRect: NSRect) {
        hostingView.rootView = AnyView(AgentTooltipView(agent: agent))
        hostingView.layoutSubtreeIfNeeded()
        let fitted = hostingView.fittingSize
        let size = NSSize(width: max(210, ceil(fitted.width)), height: max(72, ceil(fitted.height)))
        panel.setFrame(FloatingGlassPanel.anchoredFrame(size: size, relativeTo: anchorRect, margin: 10, gap: 8), display: true)
    }
}
