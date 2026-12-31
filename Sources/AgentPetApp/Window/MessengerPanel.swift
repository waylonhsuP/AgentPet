import AppKit
import SwiftUI
import AgentPetCore

/// Manages the floating Messenger launcher panel supporting `compactRail` (68pt) and `expandedList` (308pt)
/// width transitions anchored to the closer screen edge, vertical edge resizing, and position/height persistence.
@MainActor
final class MessengerPanelController: NSObject, NSWindowDelegate {
    static let defaultHeight: CGFloat = 440
    static let minHeight: CGFloat = 220
    static let maxHeight: CGFloat = 820

    private static let originXKey = "agentpet.messengerPanel.originX"
    private static let originYKey = "agentpet.messengerPanel.originY"
    private static let heightKey = "agentpet.messengerPanel.height"

    let panel: FloatingGlassPanel
    private let monitor: AgentMonitor
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private var activeChatAgentId: String?
    private var currentLayout: MessengerLayout
    private var compactRailNeedsScroll: Bool = false

    var onOpenChat: ((AgentInstance, NSRect) -> Void)?
    var onOpenNewAgent: ((NSRect) -> Void)?
    var onNotificationTap: (() -> Void)?
    var onToggleLayout: (() -> Void)?
    var onSwitchToPet: (() -> Void)?
    var onFocusHost: ((AgentInstance) -> Void)?
    var onOpenInIDE: ((AgentInstance) -> Void)?
    var onMarkAsRead: ((AgentInstance) -> Void)?
    var onTerminateAgent: ((AgentInstance, Bool) -> Void)?

    init(monitor: AgentMonitor) {
        self.monitor = monitor
        self.currentLayout = monitor.messengerLayout
        let initialWidth = CGFloat(monitor.messengerLayout.panelWidth)
        let isCompact = (monitor.messengerLayout == .compactRail)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialHeight: CGFloat
        if isCompact {
            let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: visible)
            initialHeight = metrics.height
            self.compactRailNeedsScroll = metrics.needsScroll
        } else {
            initialHeight = Self.loadSavedHeight()
        }
        self.panel = FloatingGlassPanel(
            size: NSSize(width: initialWidth, height: initialHeight),
            resizable: false,
            canFocus: true,
            hasShadow: !isCompact,
            movable: !isCompact
        )
        super.init()

        panel.delegate = self
        applyChromeStyle(for: currentLayout)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.autoresizingMask = [.width, .height]
        hostingView.sizingOptions = []
        panel.contentView = hostingView

        rebuildContent()
        restoreOrDefaultPosition()
    }

    var isVisible: Bool { panel.isVisible }
    var frame: NSRect { panel.frame }

    func setActiveChatAgentId(_ id: String?) {
        guard activeChatAgentId != id else { return }
        activeChatAgentId = id
        rebuildContent()
    }

    /// Updates panel chrome, width, and height when toggling between `compactRail` and `expandedList`,
    /// staying anchored to whichever screen edge (left or right) the panel sits closer to.
    func applyLayout(_ layout: MessengerLayout, animate: Bool = true) {
        let oldWidth = panel.frame.width
        let newWidth = CGFloat(layout.panelWidth)
        currentLayout = layout
        applyChromeStyle(for: layout)

        let cur = panel.frame
        let center = NSPoint(x: cur.midX, y: cur.midY)
        let visible = (screenContaining(point: center) ?? panel.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetHeight: CGFloat
        switch layout {
        case .compactRail:
            let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: visible)
            targetHeight = metrics.height
            setCompactRailNeedsScroll(metrics.needsScroll)
        case .expandedList:
            setCompactRailNeedsScroll(false)
            targetHeight = Self.loadSavedHeight()
        }

        let nextX: CGFloat
        if abs(oldWidth - newWidth) > 0.5 {
            nextX = CGFloat(MessengerPanelGeometry.originXAfterWidthChange(
                currentOriginX: Double(cur.origin.x),
                currentWidth: Double(oldWidth),
                newWidth: Double(newWidth),
                visibleMinX: Double(visible.minX),
                visibleMaxX: Double(visible.maxX),
                margin: 8
            ))
        } else {
            nextX = cur.origin.x
        }
        // Keep the top edge anchored so controls do not jump vertically on expand/collapse.
        let nextY = cur.maxY - targetHeight
        let target = clampedFrame(
            NSRect(x: nextX, y: nextY, width: newWidth, height: targetHeight),
            in: visible
        )
        if abs(target.origin.x - cur.origin.x) > 0.5
            || abs(target.origin.y - cur.origin.y) > 0.5
            || abs(target.width - cur.width) > 0.5
            || abs(target.height - cur.height) > 0.5 {
            panel.setFrame(target, display: true, animate: animate && panel.isVisible)
        }
        saveOrigin(target.origin)
        if layout == .expandedList {
            saveHeight(target.height)
        }
    }

    /// Recomputes and applies tight content height for `compactRail` whenever the active agent count changes.
    func resizeCompactRailIfNeeded(animate: Bool = false) {
        guard currentLayout == .compactRail else { return }
        let cur = panel.frame
        let center = NSPoint(x: cur.midX, y: cur.midY)
        let visible = (screenContaining(point: center) ?? panel.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: visible)
        setCompactRailNeedsScroll(metrics.needsScroll)

        let width = CGFloat(MessengerLayout.compactRail.panelWidth)
        let nextY = cur.maxY - metrics.height
        let target = clampedFrame(
            NSRect(x: cur.origin.x, y: nextY, width: width, height: metrics.height),
            in: visible
        )
        guard abs(target.height - cur.height) > 0.5
                || abs(target.width - cur.width) > 0.5
                || abs(target.origin.y - cur.origin.y) > 0.5
                || abs(target.origin.x - cur.origin.x) > 0.5 else {
            return
        }
        panel.setFrame(target, display: true, animate: animate && panel.isVisible)
        saveOrigin(target.origin)
    }

    func show(focus: Bool = false) {
        if currentLayout != monitor.messengerLayout {
            applyLayout(monitor.messengerLayout, animate: false)
        } else {
            applyChromeStyle(for: currentLayout)
            if currentLayout == .compactRail {
                resizeCompactRailIfNeeded(animate: false)
            }
        }
        clampFrameToScreen(animate: false)
        if focus {
            NSApp.activateCompat()
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        panel.orderOut(nil)
    }

    func resetPosition() {
        currentLayout = monitor.messengerLayout
        applyChromeStyle(for: currentLayout)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = CGFloat(currentLayout.panelWidth)
        let height: CGFloat
        if currentLayout == .compactRail {
            let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: visible)
            height = metrics.height
            setCompactRailNeedsScroll(metrics.needsScroll)
        } else {
            setCompactRailNeedsScroll(false)
            height = Self.defaultHeight
        }
        let size = NSSize(width: width, height: height)
        let origin = defaultOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
        saveOrigin(origin)
        if currentLayout == .expandedList {
            saveHeight(size.height)
        }
    }

    private func applyChromeStyle(for layout: MessengerLayout) {
        let isCompact = (layout == .compactRail)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = !isCompact
        // Keep transparent gaps in compactRail click-through; dragging is handled directly by rail items.
        panel.isMovableByWindowBackground = !isCompact
        panel.invalidateShadow()
    }

    private func setCompactRailNeedsScroll(_ needsScroll: Bool) {
        guard compactRailNeedsScroll != needsScroll else { return }
        compactRailNeedsScroll = needsScroll
        rebuildContent()
    }

    /// Computes tight vertical height for frameless `compactRail`, enabling scroll only when
    /// the avatar stack exceeds the screen's visible height.
    private static func compactRailMetrics(forAgentCount count: Int, in visible: NSRect) -> (height: CGFloat, needsScroll: Bool) {
        // Top/bottom shadow-safe padding (8 + 10) + bottom '+' button (32) = 50pt base height.
        let baseHeight: CGFloat = 50
        let agentsHeight: CGFloat
        if count > 0 {
            // Stack spacing to '+' (6) + avatar items (76 each) + inter-item spacing (8) + stack vertical padding (8).
            agentsHeight = 6 + CGFloat(count) * 76 + CGFloat(max(0, count - 1)) * 8 + 8
        } else {
            agentsHeight = 0
        }
        let naturalHeight = baseHeight + agentsHeight
        let maxAllowedHeight = max(160, visible.height - 24)
        return (min(naturalHeight, maxAllowedHeight), naturalHeight > maxAllowedHeight)
    }

    private func rebuildContent() {
        let view = MessengerLauncherView(
            monitor: monitor,
            activeChatAgentId: activeChatAgentId,
            compactRailNeedsScroll: compactRailNeedsScroll,
            minHeight: Self.minHeight,
            maxHeight: Self.maxHeight,
            onOpenChat: { [weak self] agent in
                guard let self else { return }
                self.onOpenChat?(agent, self.panel.frame)
            },
            onOpenNewAgent: { [weak self] in
                guard let self else { return }
                self.onOpenNewAgent?(self.panel.frame)
            },
            onNotificationTap: { [weak self] in
                self?.onNotificationTap?()
            },
            onToggleLayout: { [weak self] in
                self?.onToggleLayout?()
            },
            onSwitchToPet: { [weak self] in
                self?.onSwitchToPet?()
            },
            onFocusHost: { [weak self] agent in
                self?.onFocusHost?(agent)
            },
            onOpenInIDE: { [weak self] agent in
                self?.onOpenInIDE?(agent)
            },
            onMarkAsRead: { [weak self] agent in
                self?.onMarkAsRead?(agent)
            },
            onTerminateAgent: { [weak self] agent, force in
                self?.onTerminateAgent?(agent, force)
            },
            onHeightChanged: { [weak self] newHeight in
                guard let self else { return }
                if self.currentLayout == .expandedList {
                    self.saveHeight(newHeight)
                }
                self.saveOrigin(self.panel.frame.origin)
            },
            onDragEnd: { [weak self] in
                self?.clampFrameToScreen(animate: false)
            }
        )
        hostingView.rootView = AnyView(view)
    }

    private func restoreOrDefaultPosition() {
        let width = CGFloat(currentLayout.panelWidth)
        let defaultVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.originXKey) != nil,
           defaults.object(forKey: Self.originYKey) != nil {
            let saved = NSPoint(
                x: defaults.double(forKey: Self.originXKey),
                y: defaults.double(forKey: Self.originYKey)
            )
            if let screen = screenContaining(point: saved) {
                let height: CGFloat
                if currentLayout == .compactRail {
                    let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: screen.visibleFrame)
                    height = metrics.height
                    setCompactRailNeedsScroll(metrics.needsScroll)
                } else {
                    height = Self.loadSavedHeight()
                }
                let clamped = clampedFrame(NSRect(origin: saved, size: NSSize(width: width, height: height)), in: screen.visibleFrame)
                panel.setFrame(clamped, display: false)
                return
            }
        }
        let height: CGFloat
        if currentLayout == .compactRail {
            let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: defaultVisible)
            height = metrics.height
            setCompactRailNeedsScroll(metrics.needsScroll)
        } else {
            height = Self.loadSavedHeight()
        }
        panel.setFrame(NSRect(origin: defaultOrigin(for: NSSize(width: width, height: height)), size: NSSize(width: width, height: height)), display: false)
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        guard let visible = NSScreen.main?.visibleFrame else {
            return NSPoint(x: 120, y: 120)
        }
        let x = visible.maxX - size.width - 14
        let y = max(visible.minY + 24, visible.midY - size.height / 2)
        return NSPoint(x: x, y: y)
    }

    private func clampFrameToScreen(animate: Bool) {
        let cur = panel.frame
        let center = NSPoint(x: cur.midX, y: cur.midY)
        guard let visible = (screenContaining(point: center) ?? panel.screen ?? NSScreen.main)?.visibleFrame else {
            return
        }
        let clamped = clampedFrame(cur, in: visible)
        if clamped != cur {
            panel.setFrame(clamped, display: true, animate: animate)
        }
        saveOrigin(clamped.origin)
        if currentLayout == .expandedList {
            saveHeight(clamped.height)
        }
    }

    private func clampedFrame(_ raw: NSRect, in visible: NSRect) -> NSRect {
        let margin: CGFloat = 8
        let width = CGFloat(currentLayout.panelWidth)
        let height: CGFloat
        if currentLayout == .compactRail {
            let metrics = Self.compactRailMetrics(forAgentCount: monitor.agents.count, in: visible)
            height = metrics.height
        } else {
            height = min(max(raw.height, Self.minHeight), min(Self.maxHeight, visible.height - margin * 2))
        }
        let maxX = max(visible.minX + margin, visible.maxX - width - margin)
        let maxY = max(visible.minY + margin, visible.maxY - height - margin)
        let x = min(max(raw.origin.x, visible.minX + margin), maxX)
        let y = min(max(raw.origin.y, visible.minY + margin), maxY)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(point) }
    }

    private static func loadSavedHeight() -> CGFloat {
        let raw = UserDefaults.standard.double(forKey: heightKey)
        guard raw > 0 else { return defaultHeight }
        return min(max(CGFloat(raw), minHeight), maxHeight)
    }

    private func saveOrigin(_ origin: NSPoint) {
        UserDefaults.standard.set(Double(origin.x), forKey: Self.originXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: Self.originYKey)
    }

    private func saveHeight(_ height: CGFloat) {
        let clamped = min(max(height, Self.minHeight), Self.maxHeight)
        UserDefaults.standard.set(Double(clamped), forKey: Self.heightKey)
    }

    func windowDidMove(_ notification: Notification) {
        saveOrigin(panel.frame.origin)
    }
}
