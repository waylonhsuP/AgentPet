import AppKit
import SwiftUI
import AgentPetCore

/// Floating borderless dark-glass chat drawer that accepts full keyboard & IME input
/// while floating over all Spaces without forcing you to switch to Terminal or Zed.
final class ChatPanel: NSPanel {
    static let defaultSize = NSSize(width: 360, height: 446)
    static let minPanelSize = NSSize(width: 320, height: 340)
    static let maxPanelSize = NSSize(width: 960, height: 960)

    var onEscape: (() -> Void)?

    init(size: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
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
        minSize = Self.minPanelSize
        maxSize = Self.maxPanelSize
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

/// Manages opening, switching, live-updating, resizing, and positioning the floating mini chat drawer.
@MainActor
final class ChatPanelController: NSObject, NSWindowDelegate {
    private static let savedWidthKey = "agentpet.chatPanel.width"
    private static let savedHeightKey = "agentpet.chatPanel.height"

    private var panelSize: NSSize
    private let panel: ChatPanel
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))

    private var store: AgentChatSessionStore?
    private(set) var activeAgentId: String?
    private var lastAnchorRect: NSRect = .zero
    private var pendingRelaunchRebind: (cwd: String, providerId: String, oldAgentId: String, model: String?, expiresAt: Date)?

    var onTurnActivity: (() -> Void)?
    var onResumeBusyChanged: ((Int32, Bool) -> Void)?
    var onActiveAgentChanged: ((String?) -> Void)?

    override init() {
        let initialSize = Self.loadSavedSize()
        self.panelSize = initialSize
        self.panel = ChatPanel(size: initialSize)
        super.init()

        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.autoresizingMask = [.width, .height]
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.delegate = self

        panel.onEscape = { [weak self] in
            self?.close()
        }
    }

    var isOpen: Bool {
        panel.isVisible && activeAgentId != nil
    }

    /// Toggles the chat drawer for `agent`: clicking the already-open buddy closes it,
    /// while clicking another buddy switches smoothly to that buddy's session.
    func toggle(for agent: AgentInstance, anchorRect: NSRect) {
        if isOpen && activeAgentId == agent.id {
            close()
            return
        }
        open(for: agent, anchorRect: anchorRect)
    }

    func open(for agent: AgentInstance, anchorRect: NSRect) {
        store?.stop()
        lastAnchorRect = anchorRect
        pendingRelaunchRebind = nil

        let newStore = AgentChatSessionStore(agent: agent)
        newStore.onTurnActivity = { [weak self] in
            self?.onTurnActivity?()
        }
        newStore.onResumeBusyChanged = { [weak self] pid, isBusy in
            self?.onResumeBusyChanged?(pid, isBusy)
        }
        newStore.onBackgroundRelaunched = { [weak self] cwd, providerId, newModel in
            guard let self else { return }
            self.pendingRelaunchRebind = (
                cwd: cwd,
                providerId: providerId,
                oldAgentId: agent.id,
                model: newModel,
                expiresAt: Date().addingTimeInterval(6.0)
            )
            // Trigger quick staggered scans so the relaunched PID is picked up smoothly.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                self?.onTurnActivity?()
                try? await Task.sleep(nanoseconds: 950_000_000)
                self?.onTurnActivity?()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self?.onTurnActivity?()
            }
        }
        self.store = newStore
        self.activeAgentId = agent.id
        onActiveAgentChanged?(agent.id)

        let view = AgentChatView(
            store: newStore,
            onFocusHost: { [weak self] currentAgent in
                WindowFocusService.focus(agent: currentAgent)
                self?.close()
            },
            onOpenInIDE: { [weak self] currentAgent in
                self?.close()
                WindowFocusService.openOrFocusInIDE(cwd: currentAgent.cwd)
            },
            onClose: { [weak self] in
                self?.close()
            },
            onResizeFinished: { [weak self] newSize in
                self?.persistSize(newSize)
            },
            onResetSize: { [weak self] in
                self?.resetToDefaultSize()
            }
        )

        hostingView.rootView = AnyView(view)
        positionPanel(relativeTo: anchorRect)

        // Activate briefly so macOS routes keyboard + Chinese IME input straight to the TextField.
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        store?.stop()
        store = nil
        activeAgentId = nil
        pendingRelaunchRebind = nil
        onActiveAgentChanged?(nil)
        panel.orderOut(nil)
    }

    /// Resets the chat drawer back to its default compact size while keeping its top-left corner anchored.
    func resetToDefaultSize() {
        let target = ChatPanel.defaultSize
        let current = panel.frame
        let newOriginY = current.maxY - target.height
        panel.setFrame(NSRect(x: current.minX, y: newOriginY, width: target.width, height: target.height), display: true, animate: true)
        persistSize(target)
    }

    /// Applies a model switch directly to the active chat drawer if it matches `agentId`.
    @discardableResult
    func switchModel(for agentId: String, to model: String) -> Bool {
        guard isOpen, activeAgentId == agentId, let store else { return false }
        store.switchModel(to: model)
        return true
    }

    /// Keeps the header status / avatar in sync when AgentMonitor refreshes live agents,
    /// seamlessly re-binding after a safe background model relaunch, or closing if the process exited.
    func syncAgents(_ agents: [AgentInstance]) {
        guard let activeAgentId, let store else { return }

        if let rebind = pendingRelaunchRebind {
            if let replacement = agents.first(where: {
                $0.id != rebind.oldAgentId && $0.providerId == rebind.providerId && $0.cwd == rebind.cwd
            }) {
                AgentModelOverrideStore.shared.setModel(rebind.model, for: replacement.id)
                let savedRect = lastAnchorRect
                pendingRelaunchRebind = nil
                open(for: replacement, anchorRect: savedRect)
                return
            }
            if Date() < rebind.expiresAt {
                // Keep drawer open briefly while the replacement background tmux process starts up.
                if let existing = agents.first(where: { $0.id == activeAgentId }) {
                    store.updateAgent(existing)
                }
                return
            }
            pendingRelaunchRebind = nil
        }

        if let updated = agents.first(where: { $0.id == activeAgentId }) {
            store.updateAgent(updated)
        } else {
            close()
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        let currentSize = Self.clampedSize(panel.frame.size)
        panelSize = currentSize
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        persistSize(panel.frame.size)
    }

    // MARK: - Sizing & Positioning

    private static func clampedSize(_ raw: NSSize) -> NSSize {
        NSSize(
            width: min(max(raw.width, ChatPanel.minPanelSize.width), ChatPanel.maxPanelSize.width),
            height: min(max(raw.height, ChatPanel.minPanelSize.height), ChatPanel.maxPanelSize.height)
        )
    }

    private static func loadSavedSize() -> NSSize {
        let defaults = UserDefaults.standard
        let w = defaults.double(forKey: savedWidthKey)
        let h = defaults.double(forKey: savedHeightKey)
        guard w > 0, h > 0 else { return ChatPanel.defaultSize }
        return clampedSize(NSSize(width: w, height: h))
    }

    private func persistSize(_ raw: NSSize) {
        let clamped = Self.clampedSize(raw)
        panelSize = clamped
        let defaults = UserDefaults.standard
        defaults.set(Double(clamped.width), forKey: Self.savedWidthKey)
        defaults.set(Double(clamped.height), forKey: Self.savedHeightKey)
    }

    private func positionPanel(relativeTo anchorRect: NSRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let effectiveSize = NSSize(
            width: min(panelSize.width, max(ChatPanel.minPanelSize.width, visible.width - 24)),
            height: min(panelSize.height, max(ChatPanel.minPanelSize.height, visible.height - 24))
        )

        var x = anchorRect.midX - effectiveSize.width / 2.0
        x = min(max(x, visible.minX + 12), visible.maxX - effectiveSize.width - 12)

        // Prefer opening directly above the clicked character; flip below if near top of screen.
        var y = anchorRect.maxY + 12
        if y + effectiveSize.height > visible.maxY - 12 {
            y = max(visible.minY + 12, anchorRect.minY - effectiveSize.height - 12)
        }

        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: effectiveSize), display: true)
    }
}
