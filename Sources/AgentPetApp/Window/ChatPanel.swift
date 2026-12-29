import AppKit
import SwiftUI
import AgentPetCore

/// Manages opening, switching, live-updating, resizing, and positioning the floating mini chat drawer.
@MainActor
final class ChatPanelController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 360, height: 446)
    static let minPanelSize = NSSize(width: 320, height: 340)
    static let maxPanelSize = NSSize(width: 960, height: 960)

    private static let savedWidthKey = "agentpet.chatPanel.width"
    private static let savedHeightKey = "agentpet.chatPanel.height"

    private var panelSize: NSSize
    private let panel: FloatingGlassPanel
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))

    private var store: AgentChatSessionStore?
    private(set) var activeAgentId: String?
    private var lastAnchorRect: NSRect = .zero
    private var pendingRelaunchRebind: (cwd: String, providerId: String, oldAgentId: String, model: String?, expectedPid: Int32?, expiresAt: Date)?

    var onTurnActivity: (() -> Void)?
    var onResumeBusyChanged: ((Int32, Bool) -> Void)?
    var onActiveAgentChanged: ((String?) -> Void)?

    override init() {
        let initialSize = Self.loadSavedSize()
        self.panelSize = initialSize
        self.panel = FloatingGlassPanel(size: initialSize, levelOffset: 2, resizable: true, canFocus: true)
        super.init()

        panel.minSize = Self.minPanelSize
        panel.maxSize = Self.maxPanelSize
        panel.delegate = self
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.autoresizingMask = [.width, .height]
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.onEscape = { [weak self] in
            guard let self else { return }
            if self.store?.showSessionPicker == true {
                self.store?.showSessionPicker = false
            } else {
                self.close()
            }
        }
    }

    var isOpen: Bool { panel.isVisible && activeAgentId != nil }

    func toggle(for agent: AgentInstance, anchorRect: NSRect) {
        if isOpen && activeAgentId == agent.id { close(); return }
        open(for: agent, anchorRect: anchorRect)
    }

    func open(for agent: AgentInstance, anchorRect: NSRect) {
        store?.stop()
        lastAnchorRect = anchorRect
        pendingRelaunchRebind = nil

        let newStore = AgentChatSessionStore(agent: agent)
        newStore.onTurnActivity = { [weak self] in self?.onTurnActivity?() }
        newStore.onResumeBusyChanged = { [weak self] pid, busy in self?.onResumeBusyChanged?(pid, busy) }
        newStore.onBackgroundRelaunched = { [weak self] cwd, providerId, newModel, expectedPid in
            guard let self else { return }
            self.pendingRelaunchRebind = (cwd, providerId, agent.id, newModel, expectedPid, Date().addingTimeInterval(6.0))
            Task { @MainActor [weak self] in
                for delay in [450_000_000 as UInt64, 950_000_000, 1_200_000_000] {
                    try? await Task.sleep(nanoseconds: delay)
                    self?.onTurnActivity?()
                }
            }
        }
        self.store = newStore
        self.activeAgentId = agent.id
        onActiveAgentChanged?(agent.id)

        hostingView.rootView = AnyView(AgentChatView(
            store: newStore,
            onFocusHost: { [weak self] a in WindowFocusService.focus(agent: a); self?.close() },
            onOpenInIDE: { [weak self] a in self?.close(); WindowFocusService.openOrFocusInIDE(cwd: a.cwd) },
            onClose: { [weak self] in self?.close() },
            onResizeFinished: { [weak self] size in self?.persistSize(size) },
            onResetSize: { [weak self] in self?.resetToDefaultSize() }
        ))
        panel.setFrame(FloatingGlassPanel.anchoredFrame(size: panelSize, relativeTo: anchorRect), display: true)
        NSApp.activateCompat()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        store?.stop(); store = nil; activeAgentId = nil; pendingRelaunchRebind = nil
        onActiveAgentChanged?(nil)
        panel.orderOut(nil)
    }

    func resetToDefaultSize() {
        let target = Self.defaultSize
        let cur = panel.frame
        panel.setFrame(NSRect(x: cur.minX, y: cur.maxY - target.height, width: target.width, height: target.height), display: true, animate: true)
        persistSize(target)
    }

    @discardableResult
    func switchModel(for agentId: String, to model: String) -> Bool {
        guard isOpen, activeAgentId == agentId, let store else { return false }
        store.switchModel(to: model)
        return true
    }

    func syncAgents(_ agents: [AgentInstance]) {
        guard let activeAgentId, let store else { return }
        if let rebind = pendingRelaunchRebind {
            let replacement: AgentInstance?
            if let expectedPid = rebind.expectedPid {
                replacement = agents.first(where: { $0.pid == expectedPid })
            } else {
                replacement = agents.first(where: { $0.id != rebind.oldAgentId && $0.providerId == rebind.providerId && $0.cwd == rebind.cwd })
            }
            if let replacement {
                AgentModelOverrideStore.shared.setModel(rebind.model, for: replacement.id)
                let rect = lastAnchorRect
                pendingRelaunchRebind = nil
                open(for: replacement, anchorRect: rect)
                return
            }
            if Date() < rebind.expiresAt {
                if let existing = agents.first(where: { $0.id == activeAgentId }) { store.updateAgent(existing) }
                return
            }
            pendingRelaunchRebind = nil
        }
        if let updated = agents.first(where: { $0.id == activeAgentId }) { store.updateAgent(updated) } else { close() }
    }

    func windowDidResize(_ notification: Notification) { panelSize = Self.clampedSize(panel.frame.size) }
    func windowDidEndLiveResize(_ notification: Notification) { persistSize(panel.frame.size) }

    private static func clampedSize(_ raw: NSSize) -> NSSize {
        NSSize(
            width: min(max(raw.width, minPanelSize.width), maxPanelSize.width),
            height: min(max(raw.height, minPanelSize.height), maxPanelSize.height)
        )
    }

    private static func loadSavedSize() -> NSSize {
        let w = UserDefaults.standard.double(forKey: savedWidthKey)
        let h = UserDefaults.standard.double(forKey: savedHeightKey)
        return (w > 0 && h > 0) ? clampedSize(NSSize(width: w, height: h)) : defaultSize
    }

    private func persistSize(_ raw: NSSize) {
        let clamped = Self.clampedSize(raw)
        panelSize = clamped
        UserDefaults.standard.set(Double(clamped.width), forKey: Self.savedWidthKey)
        UserDefaults.standard.set(Double(clamped.height), forKey: Self.savedHeightKey)
    }
}
