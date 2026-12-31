import AppKit
import Combine
import SwiftUI
import AgentPetCore

/// Manages lifecycle, auto-sizing, drag position persistence, and hover/chat/new-agent popups for the floating dock.
@MainActor
final class FloatingPanelController: NSObject, NSWindowDelegate {
    let panel: FloatingGlassPanel
    let messengerController: MessengerPanelController
    let tooltipController = TooltipPanelController()
    let chatController = ChatPanelController()
    let newAgentController = NewAgentPanelController()

    private let monitor: AgentMonitor
    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private var cancellables: Set<AnyCancellable> = []

    private(set) var isHiddenByUser = false
    var autoHideWhenEmpty = false { didSet { updateVisibility() } }
    var onVisibilityChanged: ((Bool) -> Void)?

    private static let originXKey = "agentpet.panel.originX"
    private static let originYKey = "agentpet.panel.originY"

    var activeLauncherFrame: NSRect {
        monitor.launcherMode == .messenger ? messengerController.frame : panel.frame
    }

    private var isActiveLauncherVisible: Bool {
        monitor.launcherMode == .messenger ? messengerController.isVisible : panel.isVisible
    }

    init(monitor: AgentMonitor) {
        self.monitor = monitor
        self.panel = FloatingGlassPanel(size: NSSize(width: 140, height: 96), hasShadow: false)
        self.messengerController = MessengerPanelController(monitor: monitor)
        super.init()

        panel.delegate = self

        chatController.onTurnActivity = { [weak monitor] in monitor?.scanOnce() }
        chatController.onActiveAgentChanged = { [weak self, weak monitor] id in
            monitor?.activeViewingAgentId = id
            self?.messengerController.setActiveChatAgentId(id)
        }

        newAgentController.onLaunched = { [weak self] outcome, anchorRect in
            guard let self else { return }
            switch outcome {
            case .structured(let snapshot):
                self.monitor.refreshDisplayList()
                let launchedAgent = self.monitor.agents.first(where: { $0.pid == snapshot.pid })
                    ?? snapshot.toAgentInstance()
                self.chatController.open(for: launchedAgent, anchorRect: anchorRect ?? self.activeLauncherFrame)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self?.monitor.scanOnce()
                }
            case .terminalWindow:
                Task { @MainActor [weak self] in
                    for delay in [400_000_000 as UInt64, 900_000_000, 1_200_000_000] {
                        try? await Task.sleep(nanoseconds: delay)
                        self?.monitor.scanOnce()
                    }
                }
            }
        }

        messengerController.onOpenChat = { [weak self] agent, rect in
            self?.openSharedChat(for: agent, anchorRect: rect, toggleIfSame: false)
        }
        messengerController.onOpenNewAgent = { [weak self] rect in
            self?.toggleNewAgentPanel(anchorRect: rect)
        }
        messengerController.onNotificationTap = { [weak self] in
            self?.handleNotificationTap()
        }
        messengerController.onToggleLayout = { [weak monitor] in
            guard let monitor else { return }
            monitor.messengerLayout = monitor.messengerLayout.toggled
        }
        messengerController.onSwitchToPet = { [weak monitor] in
            monitor?.launcherMode = .pet
        }
        messengerController.onFocusHost = { [weak self] agent in
            self?.monitor.markAsRead(agentId: agent.id)
            WindowFocusService.focus(agent: agent)
        }
        messengerController.onOpenInIDE = { [weak self] agent in
            self?.monitor.markAsRead(agentId: agent.id)
            IDEService.openOrFocusProjectInIDE(cwd: agent.cwd)
        }
        messengerController.onMarkAsRead = { [weak self] agent in
            self?.monitor.markAsRead(agentId: agent.id)
        }
        messengerController.onTerminateAgent = { [weak self] agent, force in
            self?.terminate(agent: agent, force: force)
        }

        let rootView = AgentDockView(
            monitor: monitor,
            onHoverAgent: { [weak self] agent, rect in
                guard let self else { return }
                if let agent, let rect, self.chatController.activeAgentId != agent.id {
                    self.tooltipController.show(agent: agent, anchorRect: rect)
                } else {
                    self.tooltipController.hide(forAgentId: nil)
                }
            },
            onEndHoverAgent: { [weak self] id in self?.tooltipController.hide(forAgentId: id) },
            onOpenChat: { [weak self] agent, rect in
                self?.openSharedChat(for: agent, anchorRect: rect, toggleIfSame: true)
            },
            onFocusHost: { [weak self] agent in
                self?.tooltipController.hide(forAgentId: nil)
                self?.monitor.markAsRead(agentId: agent.id)
                WindowFocusService.focus(agent: agent)
            },
            onOpenInIDE: { [weak self] agent in
                self?.tooltipController.hide(forAgentId: nil)
                self?.monitor.markAsRead(agentId: agent.id)
                IDEService.openOrFocusProjectInIDE(cwd: agent.cwd)
            },
            onOpenInSpecificIDE: { [weak self] agent, ide in
                self?.tooltipController.hide(forAgentId: nil)
                self?.monitor.markAsRead(agentId: agent.id)
                IDEService.preferredBundleId = ide.bundleId
                IDEService.openProject(cwd: agent.cwd, in: ide)
            },
            onPickCustomIDE: { [weak self] agent in
                self?.tooltipController.hide(forAgentId: nil)
                self?.monitor.markAsRead(agentId: agent.id)
                IDEService.pickCustomIDEAndOpen(cwd: agent.cwd)
            },
            onSwitchModel: { [weak self] agent, modelId in
                self?.tooltipController.hide(forAgentId: nil)
                self?.switchModel(for: agent, to: modelId)
            },
            onPromptCustomModel: { [weak self] agent in
                self?.tooltipController.hide(forAgentId: nil)
                self?.promptCustomModel(for: agent)
            },
            onMarkAsRead: { [weak self] agent in self?.monitor.markAsRead(agentId: agent.id) },
            onRerollAgent: { [weak self] agent in self?.monitor.rerollAvatar(for: agent.id) },
            onSelectAvatar: { [weak self] agent, avatar in self?.monitor.setAvatar(avatar, for: agent.id) },
            onTerminateAgent: { [weak self] agent, force in
                self?.terminate(agent: agent, force: force)
            },
            onOpenNewAgent: { [weak self] rect in self?.toggleNewAgentPanel(anchorRect: rect) },
            onNotificationTap: { [weak self] in self?.handleNotificationTap() },
            onSwitchToMessenger: { [weak monitor] in monitor?.launcherMode = .messenger },
            onDragEnd: { [weak self] in guard let self else { return }; self.saveOrigin(self.panel.frame.origin) }
        )

        hostingView.rootView = AnyView(rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        restoreOrDefaultPosition()
        resizeToFit(preserveOrigin: true)

        monitor.$agents.receive(on: RunLoop.main).sink { [weak self] agents in
            guard let self else { return }
            self.tooltipController.refreshIfShowing(from: agents)
            self.chatController.syncAgents(agents)
            DispatchQueue.main.async {
                if self.monitor.launcherMode == .pet {
                    self.resizeToFit(preserveOrigin: true)
                } else if self.monitor.messengerLayout == .compactRail {
                    self.messengerController.resizeCompactRailIfNeeded(animate: false)
                }
                self.updateVisibility()
            }
        }.store(in: &cancellables)

        monitor.$dockLayoutMode.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.tooltipController.hide(forAgentId: nil)
            if self.monitor.launcherMode == .pet {
                DispatchQueue.main.async { self.resizeToFit(preserveOrigin: true) }
            }
        }.store(in: &cancellables)

        monitor.$launcherMode.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.tooltipController.hide(forAgentId: nil)
            if self.monitor.launcherMode == .pet {
                self.resizeToFit(preserveOrigin: true)
            }
            self.updateVisibility()
        }.store(in: &cancellables)

        monitor.$messengerLayout.dropFirst().receive(on: RunLoop.main).sink { [weak self] layout in
            self?.messengerController.applyLayout(layout, animate: true)
        }.store(in: &cancellables)
    }

    private func openSharedChat(for agent: AgentInstance, anchorRect: NSRect, toggleIfSame: Bool) {
        tooltipController.hide(forAgentId: nil)
        newAgentController.close()
        monitor.markAsRead(agentId: agent.id)
        if toggleIfSame {
            chatController.toggle(for: agent, anchorRect: anchorRect)
        } else {
            chatController.open(for: agent, anchorRect: anchorRect)
        }
    }

    private func terminate(agent: AgentInstance, force: Bool) {
        tooltipController.hide(forAgentId: nil)
        if chatController.activeAgentId == agent.id { chatController.close() }
        monitor.terminateAgent(agent, force: force)
    }

    /// Click behavior for the Notification Icon (Messenger / Pet / Menu Bar):
    /// - When pending items exist (waiting permission > error > newest unread), open & focus that agent's shared Chat window.
    /// - Otherwise, show & focus the currently active launcher window (Pet or Messenger).
    func handleNotificationTap() {
        let summary = monitor.notificationSummary
        if let targetId = summary.targetAgentId,
           let target = monitor.agents.first(where: { $0.id == targetId }) {
            openSharedChat(for: target, anchorRect: activeLauncherFrame, toggleIfSame: false)
            return
        }
        show(focus: true)
    }

    func switchModel(for agent: AgentInstance, to rawModel: String) {
        if chatController.switchModel(for: agent.id, to: rawModel) { return }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        if let normalized { AgentModelCatalog.recordCustomModel(normalized, for: agent.providerId) }
        AgentModelOverrideStore.shared.setModel(normalized, for: agent.id)

        guard let snap = StructuredWorkerRegistry.shared.snapshot(for: agent.pid), !snap.exited else {
            return
        }
        let oldPid = snap.pid
        let cwd = snap.cwd
        let providerId = snap.providerId
        let resumeSid = snap.cliSessionId
        let preservedMode = snap.permissionMode

        Task.detached(priority: .userInitiated) { [weak monitor] in
            if let newSnap = try? await StructuredWorkerRegistry.shared.spawn(
                providerId: providerId,
                directoryPath: cwd,
                model: normalized,
                initialPrompt: nil,
                ownerPid: nil,
                resumeSessionId: resumeSid,
                permissionMode: preservedMode
            ) {
                await AgentModelOverrideStore.shared.setModel(normalized, for: newSnap.id)
                _ = await StructuredWorkerRegistry.shared.stop(pid: oldPid, force: false)
                await MainActor.run { [weak monitor] in
                    monitor?.refreshDisplayList()
                    monitor?.scanOnce()
                }
            }
        }
    }

    func promptCustomModel(for agent: AgentInstance) {
        NSApp.activateCompat()
        let alert = NSAlert()
        alert.messageText = "切換 \(agent.cliDisplayName) 模型"
        alert.informativeText = "輸入要切換的 Model 名稱或別名（例如 opus、sonnet、gpt-5.4、pro）："
        alert.addButton(withTitle: "切換")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        input.placeholderString = "例如 opus / gpt-5.4"
        input.stringValue = AgentModelOverrideStore.shared.model(for: agent.id) ?? ""
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        if alert.runModal() == .alertFirstButtonReturn {
            let chosen = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !chosen.isEmpty { switchModel(for: agent, to: chosen) }
        }
    }

    func toggleNewAgentPanel(anchorRect: NSRect? = nil) {
        tooltipController.hide(forAgentId: nil)
        chatController.close()
        newAgentController.toggle(
            anchorRect: anchorRect ?? activeLauncherFrame,
            suggestedFolders: monitor.agents.compactMap(\.cwd)
        )
    }

    func show(focus: Bool = false) {
        isHiddenByUser = false
        updateVisibility(focus: focus)
    }

    func hide() {
        isHiddenByUser = true
        tooltipController.hide(forAgentId: nil)
        chatController.close()
        newAgentController.close()
        panel.orderOut(nil)
        messengerController.hide()
        onVisibilityChanged?(false)
    }

    func toggleVisibility() {
        (isHiddenByUser || !isActiveLauncherVisible) ? show() : hide()
    }

    func resetPosition() {
        tooltipController.hide(forAgentId: nil)
        if monitor.launcherMode == .messenger {
            messengerController.resetPosition()
            return
        }
        let size = currentFittingSize()
        let origin = defaultOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
        saveOrigin(origin)
    }

    private func updateVisibility(focus: Bool = false) {
        let shouldHide = isHiddenByUser || (autoHideWhenEmpty && monitor.agents.isEmpty)
        if shouldHide {
            tooltipController.hide(forAgentId: nil)
            panel.orderOut(nil)
            messengerController.hide()
        } else {
            switch monitor.launcherMode {
            case .pet:
                messengerController.hide()
                if focus { NSApp.activateCompat() }
                panel.orderFrontRegardless()
            case .messenger:
                tooltipController.hide(forAgentId: nil)
                panel.orderOut(nil)
                messengerController.show(focus: focus)
            }
        }
        onVisibilityChanged?(!shouldHide)
    }

    private func currentFittingSize() -> NSSize {
        hostingView.layoutSubtreeIfNeeded()
        let fitted = hostingView.fittingSize
        return NSSize(width: max(88, ceil(fitted.width)), height: max(86, ceil(fitted.height)))
    }

    private func resizeToFit(preserveOrigin: Bool) {
        let size = currentFittingSize()
        var origin = preserveOrigin ? panel.frame.origin : defaultOrigin(for: size)
        if let visible = (screenContaining(point: origin) ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func restoreOrDefaultPosition() {
        let size = currentFittingSize()
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.originXKey) != nil, defaults.object(forKey: Self.originYKey) != nil {
            let saved = NSPoint(x: defaults.double(forKey: Self.originXKey), y: defaults.double(forKey: Self.originYKey))
            if screenContaining(point: saved) != nil {
                panel.setFrame(NSRect(origin: saved, size: size), display: false)
                return
            }
        }
        panel.setFrame(NSRect(origin: defaultOrigin(for: size), size: size), display: false)
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        guard let v = NSScreen.main?.visibleFrame else { return NSPoint(x: 120, y: 80) }
        return NSPoint(x: v.maxX - size.width - 28, y: v.minY + 28)
    }

    private func saveOrigin(_ origin: NSPoint) {
        UserDefaults.standard.set(Double(origin.x), forKey: Self.originXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: Self.originYKey)
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(point) }
    }

    func windowDidMove(_ notification: Notification) {
        tooltipController.hide(forAgentId: nil)
        saveOrigin(panel.frame.origin)
    }
}
