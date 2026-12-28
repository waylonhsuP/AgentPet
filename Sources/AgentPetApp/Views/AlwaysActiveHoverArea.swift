import AppKit
import SwiftUI

/// Bridges AppKit's `.activeAlways` tracking area, click-to-chat (with screen anchor rect),
/// right-click context menu, and drag-to-move into SwiftUI without activating the dock panel.
struct AlwaysActiveHoverArea: NSViewRepresentable {
    let onHoverEnter: @MainActor (NSRect) -> Void
    let onHoverExit: @MainActor () -> Void
    let onClick: @MainActor (NSRect) -> Void
    let onDragStart: @MainActor () -> Void
    let onDragEnd: @MainActor () -> Void
    let onRightClick: (@MainActor (NSEvent, NSView) -> Void)?

    init(
        onHoverEnter: @escaping @MainActor (NSRect) -> Void,
        onHoverExit: @escaping @MainActor () -> Void,
        onClick: @escaping @MainActor (NSRect) -> Void = { _ in },
        onDragStart: @escaping @MainActor () -> Void = {},
        onDragEnd: @escaping @MainActor () -> Void = {},
        onRightClick: (@MainActor (NSEvent, NSView) -> Void)? = nil
    ) {
        self.onHoverEnter = onHoverEnter
        self.onHoverExit = onHoverExit
        self.onClick = onClick
        self.onDragStart = onDragStart
        self.onDragEnd = onDragEnd
        self.onRightClick = onRightClick
    }

    func makeNSView(context: Context) -> HoverDragNSView {
        let view = HoverDragNSView()
        applyCallbacks(to: view)
        return view
    }

    func updateNSView(_ nsView: HoverDragNSView, context: Context) {
        applyCallbacks(to: nsView)
    }

    private func applyCallbacks(to view: HoverDragNSView) {
        view.onHoverEnter = onHoverEnter
        view.onHoverExit = onHoverExit
        view.onClick = onClick
        view.onDragStart = onDragStart
        view.onDragEnd = onDragEnd
        view.onRightClick = onRightClick
    }
}

final class HoverDragNSView: NSView {
    var onHoverEnter: (@MainActor (NSRect) -> Void)?
    var onHoverExit: (@MainActor () -> Void)?
    var onClick: (@MainActor (NSRect) -> Void)?
    var onDragStart: (@MainActor () -> Void)?
    var onDragEnd: (@MainActor () -> Void)?
    var onRightClick: (@MainActor (NSEvent, NSView) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var dragStartMouse: NSPoint = .zero
    private var dragStartWindowOrigin: NSPoint = .zero
    private var didDrag: Bool = false

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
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

    private func currentScreenRect() -> NSRect {
        guard let window else { return .zero }
        let rectInWindow = convert(bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard window != nil else { return }
        onHoverEnter?(currentScreenRect())
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverExit?()
    }

    override func mouseDown(with event: NSEvent) {
        dragStartMouse = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin ?? .zero
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let currentMouse = NSEvent.mouseLocation
        let dx = currentMouse.x - dragStartMouse.x
        let dy = currentMouse.y - dragStartMouse.y

        if !didDrag && hypot(dx, dy) >= 4.0 {
            didDrag = true
            onDragStart?()
        }

        if didDrag {
            window.setFrameOrigin(
                NSPoint(
                    x: dragStartWindowOrigin.x + dx,
                    y: dragStartWindowOrigin.y + dy
                )
            )
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag {
            didDrag = false
            onDragEnd?()
        } else {
            onClick?(currentScreenRect())
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onDragStart?() // Hide tooltip before showing context menu
        onRightClick?(event, self)
    }
}
