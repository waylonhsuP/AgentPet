import AppKit
import Combine
import SwiftUI
import AgentPetCore

/// Borderless, transparent, non-activating, always-on-top panel spanning all macOS Spaces.
final class FloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        acceptsMouseMovedEvents = true
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manages lifecycle, auto-sizing, drag position persistence, and hover tooltips for the floating strip.
@MainActor
final class FloatingPanelController: NSObject, NSWindowDelegate {
    let panel: FloatingPanel
    let tooltipController = TooltipPanelController()
    let chatController = ChatPanelController()
    let newAgentController = NewAgentPanelController()

    private let monitor: AgentMonitor
    private let hostingView: NSHostingView<AnyView>
    private var cancellables: Set<AnyCancellable> = []

    private(set) var isHiddenByUser: Bool = false
    var autoHideWhenEmpty: Bool = false {
        didSet { updateVisibility() }
    }

    var onVisibilityChanged: ((Bool) -> Void)?

    private static let originXKey = "agentpet.panel.originX"
    private static let originYKey = "agentpet.panel.originY"

    init(monitor: AgentMonitor) {
        self.monitor = monitor
        self.panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 140, height: 96))
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        super.init()

        panel.delegate = self

        chatController.onTurnActivity = { [weak monitor] in
            monitor?.scanOnce()
        }
        chatController.onResumeBusyChanged = { [weak monitor] pid, isBusy in
            if isBusy {
                monitor?.applyHookEvent(
                    HookEvent(pid: pid, state: .working, detail: "迷你視窗 --resume 回覆中", ttlSeconds: 180)
                )
            } else {
                monitor?.applyHookEvent(
                    HookEvent(pid: pid, state: .waiting, detail: "迷你視窗回覆完成", ttlSeconds: 6)
                )
            }
        }
        chatController.onActiveAgentChanged = { [weak monitor] activeId in
            monitor?.activeViewingAgentId = activeId
        }

        newAgentController.onLaunched = { [weak monitor] in
            Task { @MainActor [weak monitor] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                monitor?.scanOnce()
                try? await Task.sleep(nanoseconds: 900_000_000)
                monitor?.scanOnce()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                monitor?.scanOnce()
            }
        }

        let rootView = AgentDockView(
            monitor: monitor,
            onHoverAgent: { [weak self] agent, screenRect in
                guard let self else { return }
                // Suppress hover tooltip while chat drawer is open for that same agent.
                if let agent, let screenRect, self.chatController.activeAgentId != agent.id {
                    self.tooltipController.show(agent: agent, anchorRect: screenRect)
                } else {
                    self.tooltipController.hide(forAgentId: nil)
                }
            },
            onEndHoverAgent: { [weak self] agentId in
                self?.tooltipController.hide(forAgentId: agentId)
            },
            onOpenChat: { [weak self] agent, screenRect in
                self?.tooltipController.hide(forAgentId: nil)
                self?.newAgentController.close()
                self?.chatController.toggle(for: agent, anchorRect: screenRect)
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
            onMarkAsRead: { [weak self] agent in
                self?.monitor.markAsRead(agentId: agent.id)
            },
            onRerollAgent: { [weak self] agent in
                self?.monitor.rerollAvatar(for: agent.id)
            },
            onSelectAvatar: { [weak self] agent, avatar in
                self?.monitor.setAvatar(avatar, for: agent.id)
            },
            onTerminateAgent: { [weak self] agent, force in
                self?.tooltipController.hide(forAgentId: nil)
                if self?.chatController.activeAgentId == agent.id {
                    self?.chatController.close()
                }
                self?.monitor.terminateAgent(agent, force: force)
            },
            onOpenNewAgent: { [weak self] screenRect in
                self?.toggleNewAgentPanel(anchorRect: screenRect)
            },
            onDragEnd: { [weak self] in
                guard let self else { return }
                self.saveOrigin(self.panel.frame.origin)
            }
        )

        hostingView.rootView = AnyView(rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        restoreOrDefaultPosition()
        resizeToFit(preserveOrigin: true)

        monitor.$agents
            .receive(on: RunLoop.main)
            .sink { [weak self] agents in
                guard let self else { return }
                self.tooltipController.refreshIfShowing(from: agents)
                self.chatController.syncAgents(agents)
                DispatchQueue.main.async {
                    self.resizeToFit(preserveOrigin: true)
                    self.updateVisibility()
                }
            }
            .store(in: &cancellables)

        monitor.$dockLayoutMode
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.tooltipController.hide(forAgentId: nil)
                DispatchQueue.main.async {
                    self.resizeToFit(preserveOrigin: true)
                }
            }
            .store(in: &cancellables)
    }

    func switchModel(for agent: AgentInstance, to rawModel: String) {
        if chatController.switchModel(for: agent.id, to: rawModel) {
            return
        }

        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        if let normalized {
            AgentModelCatalog.recordCustomModel(normalized, for: agent.providerId)
        }
        AgentModelOverrideStore.shared.setModel(normalized, for: agent.id)

        guard !agent.isDemo else { return }

        let targetAgent = agent
        Task.detached(priority: .userInitiated) { [weak monitor] in
            let channel = TerminalInputInjector.detectChannel(for: targetAgent.pid)
            // Safely relaunch AgentPet-managed background tmux sessions (`ap-gui-*`) with `--resume` + `--model`/`-m`
            // rather than injecting `/model` into a detached PTY (which crashes TUI processes).
            if case .tmux(_, let sessionName) = channel,
               sessionName.hasPrefix("ap-gui-"),
               let cwd = targetAgent.cwd, !cwd.isEmpty {
                let history = ChatTranscriptReader.loadHistory(for: targetAgent, maxMessages: 10)
                let result = AgentLauncher.relaunchBackgroundTmux(
                    oldSessionName: sessionName,
                    providerId: targetAgent.providerId,
                    directoryPath: cwd,
                    sessionId: history.sessionId,
                    model: normalized
                )
                if result.success {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await MainActor.run { [weak monitor] in
                        monitor?.scanOnce()
                    }
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    await MainActor.run { [weak monitor] in
                        monitor?.scanOnce()
                    }
                }
            }
        }
    }

    func promptCustomModel(for agent: AgentInstance) {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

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
            if !chosen.isEmpty {
                switchModel(for: agent, to: chosen)
            }
        }
    }

    func toggleNewAgentPanel(anchorRect: NSRect? = nil) {
        tooltipController.hide(forAgentId: nil)
        chatController.close()
        let activeCwds = monitor.agents.compactMap(\.cwd)
        newAgentController.toggle(anchorRect: anchorRect, suggestedFolders: activeCwds)
    }

    func show() {
        isHiddenByUser = false
        updateVisibility()
    }

    func hide() {
        isHiddenByUser = true
        tooltipController.hide(forAgentId: nil)
        chatController.close()
        newAgentController.close()
        panel.orderOut(nil)
        onVisibilityChanged?(false)
    }

    func toggleVisibility() {
        if isHiddenByUser || !panel.isVisible {
            show()
        } else {
            hide()
        }
    }

    func resetPosition() {
        tooltipController.hide(forAgentId: nil)
        let size = currentFittingSize()
        let origin = defaultOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
        saveOrigin(origin)
    }

    // MARK: - Sizing & Placement

    private func updateVisibility() {
        let shouldHide = isHiddenByUser || (autoHideWhenEmpty && monitor.agents.isEmpty)
        if shouldHide {
            tooltipController.hide(forAgentId: nil)
            panel.orderOut(nil)
            onVisibilityChanged?(false)
        } else {
            panel.orderFrontRegardless()
            onVisibilityChanged?(true)
        }
    }

    private func currentFittingSize() -> NSSize {
        hostingView.layoutSubtreeIfNeeded()
        let fitted = hostingView.fittingSize
        return NSSize(
            width: max(88, ceil(fitted.width)),
            height: max(86, ceil(fitted.height))
        )
    }

    private func resizeToFit(preserveOrigin: Bool) {
        let newSize = currentFittingSize()
        var origin = preserveOrigin ? panel.frame.origin : defaultOrigin(for: newSize)

        if let screen = screenContaining(point: origin) ?? NSScreen.main {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - newSize.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - newSize.height - 8)
        }

        panel.setFrame(NSRect(origin: origin, size: newSize), display: true)
    }

    private func restoreOrDefaultPosition() {
        let defaults = UserDefaults.standard
        let size = currentFittingSize()

        if defaults.object(forKey: Self.originXKey) != nil,
           defaults.object(forKey: Self.originYKey) != nil {
            let saved = NSPoint(
                x: defaults.double(forKey: Self.originXKey),
                y: defaults.double(forKey: Self.originYKey)
            )
            if screenContaining(point: saved) != nil {
                panel.setFrame(NSRect(origin: saved, size: size), display: false)
                return
            }
        }

        let origin = defaultOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        guard let visible = NSScreen.main?.visibleFrame else {
            return NSPoint(x: 120, y: 80)
        }
        return NSPoint(
            x: visible.maxX - size.width - 28,
            y: visible.minY + 28
        )
    }

    private func saveOrigin(_ origin: NSPoint) {
        let defaults = UserDefaults.standard
        defaults.set(Double(origin.x), forKey: Self.originXKey)
        defaults.set(Double(origin.y), forKey: Self.originYKey)
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(point) }
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        tooltipController.hide(forAgentId: nil)
        saveOrigin(panel.frame.origin)
    }
}
