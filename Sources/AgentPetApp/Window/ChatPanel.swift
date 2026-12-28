import AppKit
import SwiftUI
import AgentPetCore

/// Floating borderless dark-glass chat drawer that accepts full keyboard & IME input
/// while floating over all Spaces without forcing you to switch to Terminal or Zed.
final class ChatPanel: NSPanel {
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

/// Manages opening, switching, live-updating, and positioning the floating mini chat drawer.
@MainActor
final class ChatPanelController {
    private let panelSize = NSSize(width: 360, height: 446)
    private let panel: ChatPanel
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))

    private var store: AgentChatSessionStore?
    private(set) var activeAgentId: String?
    private var lastAnchorRect: NSRect = .zero
    private var pendingRelaunchRebind: (cwd: String, providerId: String, oldAgentId: String, model: String?, expiresAt: Date)?

    var onTurnActivity: (() -> Void)?
    var onResumeBusyChanged: ((Int32, Bool) -> Void)?
    var onActiveAgentChanged: ((String?) -> Void)?

    init() {
        self.panel = ChatPanel(size: panelSize)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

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

    private func positionPanel(relativeTo anchorRect: NSRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = anchorRect.midX - panelSize.width / 2.0
        x = min(max(x, visible.minX + 12), visible.maxX - panelSize.width - 12)

        // Prefer opening directly above the clicked character; flip below if near top of screen.
        var y = anchorRect.maxY + 12
        if y + panelSize.height > visible.maxY - 12 {
            y = max(visible.minY + 12, anchorRect.minY - panelSize.height - 12)
        }

        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
    }
}
