import AppKit
import SwiftUI

/// Bridges AppKit's `.activeAlways` tracking area and window drag into SwiftUI so hover
/// and click-drag work reliably even when AgentPet is a non-activating background panel.
struct AlwaysActiveHoverArea: NSViewRepresentable {
    let onHoverEnter: (NSRect) -> Void
    let onHoverExit: () -> Void
    let onDragStart: () -> Void

    func makeNSView(context: Context) -> HoverDragNSView {
        let view = HoverDragNSView()
        view.onHoverEnter = onHoverEnter
        view.onHoverExit = onHoverExit
        view.onDragStart = onDragStart
        return view
    }

    func updateNSView(_ nsView: HoverDragNSView, context: Context) {
        nsView.onHoverEnter = onHoverEnter
        nsView.onHoverExit = onHoverExit
        nsView.onDragStart = onDragStart
    }
}

final class HoverDragNSView: NSView {
    var onHoverEnter: ((NSRect) -> Void)?
    var onHoverExit: (() -> Void)?
    var onDragStart: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard let window else { return }
        let rectInWindow = convert(bounds, to: nil)
        let screenRect = window.convertToScreen(rectInWindow)
        onHoverEnter?(screenRect)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverExit?()
    }

    override func mouseDown(with event: NSEvent) {
        onDragStart?()
        window?.performDrag(with: event)
    }
}
