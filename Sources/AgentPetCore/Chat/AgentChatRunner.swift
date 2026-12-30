import Foundation
import Combine

/// Observable store powering the floating mini chat drawer for a selected agent.
/// Supports two clean paths:
/// 1. Structured Worker (`StructuredWorkerRegistry`): live streaming, sending prompts,
///    switching permission modes, answering `ApprovalRequest`, switching models, and resuming history.
/// 2. External Terminal Agent (`ChatTranscriptReader` + `HookSessionRegistry` + thin `TerminalInputInjector`):
///    live transcript inspection, optional thin text/quick-key input injection (tmux / iTerm2 / Terminal.app),
///    and jumping back to the original terminal/IDE window.
@MainActor
public final class AgentChatSessionStore: ObservableObject {
    @Published public private(set) var agent: AgentInstance
    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var hasLoadedInitialHistory: Bool = false
    @Published public private(set) var sessionId: String?
    @Published public private(set) var detectedModel: String?
    @Published public var selectedModelOverride: String?
    @Published public private(set) var isAgentReplying: Bool = false
    @Published public private(set) var replyStartedAt: Date?
    @Published public private(set) var streamingReply: String = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var quickActionFeedback: String?
    @Published public private(set) var availableSessions: [ResumableSessionSummary] = []
    @Published public private(set) var isLoadingSessions: Bool = false
    @Published public private(set) var isSwitchingSession: Bool = false
    @Published public var showSessionPicker: Bool = false
    @Published public private(set) var isStructuredWorker: Bool = false
    @Published public private(set) var isOrchestratorWorker: Bool = false
    @Published public private(set) var permissionMode: AgentPermissionMode = .ask
    @Published public private(set) var isUpdatingPermissionMode: Bool = false
    @Published public private(set) var pendingApproval: ApprovalRequest? = nil
    @Published public private(set) var pendingApprovalCount: Int = 0
    @Published public private(set) var isSubmittingApproval: Bool = false
    @Published public private(set) var deliveryChannel: ChatDeliveryChannel = .unavailable
    @Published public private(set) var isSendingExternalInput: Bool = false

    public var canChangePermissionMode: Bool {
        isStructuredWorker && !isOrchestratorWorker
    }
    public var canInjectExternalInput: Bool {
        !isStructuredWorker && deliveryChannel.isAvailable
    }
    public var effectiveModel: String? { selectedModelOverride ?? detectedModel }
    public var effectiveModelDisplay: String { AgentModelCatalog.shortDisplayName(for: effectiveModel) ?? "預設" }

    public var isWaitingApproval: Bool {
        if isStructuredWorker {
            return pendingApproval != nil
        }
        return pendingApproval != nil
            || (agent.state == .waiting && AgentControlService.isApprovalStatusDetail(agent.statusDetail))
    }

    public var replyingStatusText: String {
        if isStructuredWorker {
            return streamingReply.isEmpty ? (agent.statusDetail.isEmpty ? "結構化 Worker 執行中..." : agent.statusDetail) : "串流接收回覆中..."
        }
        if agent.state == .working && !agent.statusDetail.isEmpty { return agent.statusDetail }
        return "Agent 正在思考與回覆中..."
    }

    public var onTurnActivity: (() -> Void)?
    /// Parameters: (cwd, providerId, model, expectedNewPid)
    public var onBackgroundRelaunched: ((String, String, String?, Int32?) -> Void)?

    private let structuredRegistry: StructuredWorkerRegistry
    private var refreshTimer: Timer?
    private var isRefreshingHistory = false
    private var dismissedApprovalIds: Set<String> = []
    private let structuredObserverBox = ObserverTokenBox()
    private let streamingObserverBox = ObserverTokenBox()

    public init(
        agent: AgentInstance,
        structuredRegistry: StructuredWorkerRegistry = .shared,
        enableAutoRefresh: Bool = true
    ) {
        self.agent = agent
        self.structuredRegistry = structuredRegistry
        self.selectedModelOverride = AgentModelOverrideStore.shared.model(for: agent.id)
        if structuredRegistry.isStructuredWorker(pid: agent.pid) {
            self.isStructuredWorker = true
            let watchedPid = agent.pid
            let token = structuredRegistry.addChangeObserver { [weak self] in
                Task { @MainActor [weak self] in
                    self?.syncFromStructuredWorker()
                }
            }
            self.structuredObserverBox.set(token)
            let streamToken = structuredRegistry.addStreamingObserver { [weak self] pid in
                guard pid == watchedPid else { return }
                Task { @MainActor [weak self] in
                    self?.syncStreamingDeltaFromStructuredWorker()
                }
            }
            self.streamingObserverBox.set(streamToken)
            syncFromStructuredWorker()
        } else {
            refreshExternalChannel()
            refreshHistory()
        }
        syncReplyingState()
        if enableAutoRefresh {
            startAutoRefresh()
        }
    }

    deinit {
        if let token = structuredObserverBox.take() {
            structuredRegistry.removeChangeObserver(token)
        }
        if let token = streamingObserverBox.take() {
            structuredRegistry.removeStreamingObserver(token)
        }
    }

    public func updateAgent(_ updated: AgentInstance) {
        if self.agent != updated {
            self.agent = updated
            if isStructuredWorker {
                syncFromStructuredWorker()
            } else {
                syncReplyingState()
            }
        }
    }

    public func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let token = structuredObserverBox.take() {
            structuredRegistry.removeChangeObserver(token)
        }
        if let token = streamingObserverBox.take() {
            structuredRegistry.removeStreamingObserver(token)
        }
    }

    // MARK: - Structured Worker Sync & Controls

    public func syncStreamingDeltaFromStructuredWorker() {
        guard isStructuredWorker else { return }
        let latestText = structuredRegistry.streamingText(for: agent.pid)
        let receivedNewStreaming = !latestText.isEmpty && latestText != self.streamingReply
        if self.streamingReply != latestText {
            self.streamingReply = latestText
        }
        if receivedNewStreaming, let current = pendingApproval {
            let activeIds = Set(structuredRegistry.snapshot(for: agent.pid)?.pendingApprovals.map(\.id) ?? [])
            if !activeIds.contains(current.id) {
                pendingApproval = nil
                pendingApprovalCount = activeIds.count
            } else if !current.isInteractive {
                dismissedApprovalIds.insert(current.id)
                structuredRegistry.dismissPendingApproval(pid: agent.pid, requestId: current.id)
                pendingApproval = nil
                pendingApprovalCount = max(0, activeIds.count - 1)
            }
        }
        if !latestText.isEmpty && !isAgentReplying {
            isAgentReplying = true
            replyStartedAt = Date()
        }
    }

    public func syncFromStructuredWorker() {
        guard isStructuredWorker else { return }
        guard let snap = structuredRegistry.snapshot(for: agent.pid) else {
            pendingApproval = nil
            pendingApprovalCount = 0
            dismissedApprovalIds.removeAll()
            streamingReply = ""
            isAgentReplying = false
            return
        }
        applyStructuredSnapshot(snap)
    }

    internal func applyStructuredSnapshot(_ snap: StructuredWorkerSnapshot) {
        if let sid = snap.cliSessionId ?? Optional(snap.sessionId), self.sessionId != sid {
            self.sessionId = sid
        }
        if let model = snap.model, !model.isEmpty, self.detectedModel != model {
            self.detectedModel = model
        }
        let ownedByOrchestrator = (snap.ownerPid != nil)
        if self.isOrchestratorWorker != ownedByOrchestrator {
            self.isOrchestratorWorker = ownedByOrchestrator
        }
        if self.permissionMode != snap.permissionMode {
            self.permissionMode = snap.permissionMode
        }
        if self.messages != snap.messages {
            self.messages = snap.messages
        }
        let receivedNewStreaming = !snap.streamingText.isEmpty && snap.streamingText != self.streamingReply
        if self.streamingReply != snap.streamingText {
            self.streamingReply = snap.streamingText
        }

        let liveIds = Set(snap.pendingApprovals.map(\.id))
        dismissedApprovalIds = dismissedApprovalIds.intersection(liveIds)
        var activeApprovals = snap.pendingApprovals.filter { !dismissedApprovalIds.contains($0.id) }

        // Auto-clean stale non-interactive approvals once new streaming text arrives,
        // while preserving any genuinely active interactive requestId.
        if receivedNewStreaming || !snap.streamingText.isEmpty {
            let staleNonInteractive = activeApprovals.filter { !$0.isInteractive }
            for stale in staleNonInteractive {
                dismissedApprovalIds.insert(stale.id)
                structuredRegistry.dismissPendingApproval(pid: agent.pid, requestId: stale.id)
            }
            if !staleNonInteractive.isEmpty {
                activeApprovals.removeAll { !$0.isInteractive }
            }
        }

        // If the turn is back to `.idle` with no active requestId, ensure any residual approval card is cleared.
        let resolvedPending: ApprovalRequest?
        let resolvedCount: Int
        if snap.state == .idle && activeApprovals.isEmpty {
            resolvedPending = nil
            resolvedCount = 0
        } else {
            resolvedPending = activeApprovals.first
            resolvedCount = activeApprovals.count
        }

        if self.pendingApproval != resolvedPending {
            self.pendingApproval = resolvedPending
        }
        if self.pendingApprovalCount != resolvedCount {
            self.pendingApprovalCount = resolvedCount
        }
        if !self.hasLoadedInitialHistory {
            self.hasLoadedInitialHistory = true
        }
        let busy = !snap.exited && (snap.state == .working || !snap.streamingText.isEmpty)
        if busy != isAgentReplying {
            isAgentReplying = busy
            replyStartedAt = busy ? Date() : nil
        }
    }

    /// Dismisses the currently displayed pending approval / option card without blocking further chat.
    public func dismissPendingApproval() {
        guard let req = pendingApproval else { return }
        dismissedApprovalIds.insert(req.id)
        pendingApproval = nil
        pendingApprovalCount = max(0, pendingApprovalCount - 1)
        if isStructuredWorker {
            structuredRegistry.dismissPendingApproval(pid: agent.pid, requestId: req.id)
            syncFromStructuredWorker()
        }
        showQuickFeedback("已忽略此提示")
    }

    /// Updates the tool approval policy for a GUI-launched structured worker in real time.
    /// Orchestrator-spawned workers (`ownerPid != nil`) remain strictly Human-in-the-Loop.
    public func setPermissionMode(_ mode: AgentPermissionMode) {
        guard canChangePermissionMode, !isUpdatingPermissionMode, permissionMode != mode else { return }
        errorMessage = nil
        isUpdatingPermissionMode = true
        let targetPid = agent.pid
        let registry = structuredRegistry

        Task { [weak self] in
            do {
                try await registry.setPermissionMode(pid: targetPid, mode: mode)
                guard let self else { return }
                self.isUpdatingPermissionMode = false
                self.permissionMode = mode
                self.showQuickFeedback("權限模式已切換：\(mode.shortLabel)")
                self.syncFromStructuredWorker()
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isUpdatingPermissionMode = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Responds directly to a structured worker's pending `ApprovalRequest` with Allow or Deny.
    public func respondApproval(allow: Bool) {
        guard isStructuredWorker, let req = pendingApproval, !isSubmittingApproval else { return }
        errorMessage = nil
        isSubmittingApproval = true
        let targetPid = agent.pid
        let requestId = req.id
        let isInteractive = req.isInteractive
        let registry = structuredRegistry

        Task { [weak self] in
            do {
                try await registry.respondApproval(
                    pid: targetPid,
                    requestId: requestId,
                    allow: allow
                )
                guard let self else { return }
                self.isSubmittingApproval = false
                if !isInteractive {
                    self.showQuickFeedback("已關閉權限受阻提示")
                } else {
                    self.showQuickFeedback(allow ? "已允許該操作，Worker 繼續執行中" : "已拒絕該操作，等待 Agent 收尾")
                }
                self.syncFromStructuredWorker()
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isSubmittingApproval = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Responds to a structured worker's pending `ApprovalRequest` with a specific protocol `optionId`.
    public func respondApproval(optionId: String) {
        guard isStructuredWorker, let req = pendingApproval, !isSubmittingApproval else { return }
        let trimmed = optionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        isSubmittingApproval = true
        let targetPid = agent.pid
        let requestId = req.id
        let selectedLabel = req.options.first(where: { $0.id == trimmed })?.label
        let registry = structuredRegistry

        Task { [weak self] in
            do {
                try await registry.respondApproval(
                    pid: targetPid,
                    requestId: requestId,
                    optionId: trimmed
                )
                guard let self else { return }
                self.isSubmittingApproval = false
                self.showQuickFeedback(selectedLabel.map { "已選擇「\($0)」" } ?? "已送出選項")
                self.syncFromStructuredWorker()
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isSubmittingApproval = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func sendMessage(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        errorMessage = nil

        switch SlashCommandGuard.evaluate(prompt) {
        case .routeToModelSwitch(let targetModel):
            if let targetModel, !targetModel.isEmpty { switchModel(to: targetModel) }
            else { errorMessage = "請直接點上方「Model」選單切換模型，不要直接送出 /model。" }
            return
        case .routeToSessionResume(let targetSessionId):
            if let targetSessionId, !targetSessionId.isEmpty {
                resumeSession(sessionId: targetSessionId)
            } else {
                openSessionPicker()
            }
            return
        case .blockInteractiveTUI(let cmd):
            errorMessage = "「\(cmd)」屬於終端全螢幕互動面板指令，請透過「+ 新增 Agent → 外部 Terminal.app」或在原終端執行。"
            return
        case .allow:
            break
        }

        if !isStructuredWorker {
            guard deliveryChannel.isAvailable else {
                errorMessage = "此為外部終端監控會話（未偵測到可用輸入通道）；請點「跳轉」回到原終端，或點「歷史」切換為歷史接續。"
                return
            }
            guard !isSendingExternalInput else { return }
            let channel = deliveryChannel
            isSendingExternalInput = true

            Task.detached(priority: .userInitiated) { [weak self] in
                let err = TerminalInputInjector.sendText(prompt, via: channel)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isSendingExternalInput = false
                    if let err {
                        self.errorMessage = err
                        self.refreshExternalChannel()
                    } else {
                        self.showQuickFeedback("已送入 \(channel.shortChannelName)")
                        self.onTurnActivity?()
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            self?.refreshHistory()
                        }
                    }
                }
            }
            return
        }

        if pendingApproval?.kind == .choice || pendingApproval?.isInteractive == false {
            dismissPendingApproval()
        }

        let targetPid = agent.pid
        let registry = structuredRegistry
        Task { [weak self] in
            do {
                try await registry.send(pid: targetPid, prompt: prompt)
                guard let self else { return }
                self.showQuickFeedback("已透過結構化協定送出")
                self.syncFromStructuredWorker()
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.errorMessage = error.localizedDescription
                self.syncFromStructuredWorker()
            }
        }
    }

    // MARK: - Thin External Terminal Input Injection

    public func refreshExternalChannel() {
        guard !isStructuredWorker else { return }
        let targetPid = agent.pid
        Task.detached(priority: .userInitiated) { [weak self] in
            let detected = TerminalInputInjector.detectChannel(for: targetPid)
            await MainActor.run { [weak self] in
                guard let self, self.agent.pid == targetPid else { return }
                if self.deliveryChannel != detected {
                    self.deliveryChannel = detected
                }
            }
        }
    }

    public func sendQuickKey(_ key: QuickTerminalKey) {
        guard !isStructuredWorker, deliveryChannel.isAvailable, !isSendingExternalInput else { return }
        errorMessage = nil
        isSendingExternalInput = true
        let channel = deliveryChannel

        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.sendQuickKey(key, via: channel)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSendingExternalInput = false
                if let err {
                    self.errorMessage = err
                    self.refreshExternalChannel()
                } else {
                    self.showQuickFeedback("已送出 \(key.label) → \(channel.shortChannelName)")
                    self.onTurnActivity?()
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        self?.refreshHistory()
                    }
                }
            }
        }
    }

    // MARK: - External Terminal Read-Only Transcript Polling

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isStructuredWorker {
                    self.syncFromStructuredWorker()
                } else {
                    self.refreshHistory()
                }
            }
        }
    }

    private func syncReplyingState(now: Date = Date()) {
        if isStructuredWorker {
            syncFromStructuredWorker()
            return
        }
        let busy = (agent.state == .working)
        if busy != isAgentReplying {
            isAgentReplying = busy
            replyStartedAt = busy ? now : nil
        }
    }

    public func refreshHistory() {
        if isStructuredWorker {
            syncFromStructuredWorker()
            return
        }

        guard !isRefreshingHistory else { return }
        isRefreshingHistory = true
        let currentAgent = self.agent

        Task.detached(priority: .utility) {
            let history = ChatTranscriptReader.loadHistory(for: currentAgent, maxMessages: 120)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingHistory = false
                if let sid = history.sessionId, !sid.isEmpty, self.sessionId != sid { self.sessionId = sid }
                if let model = history.currentModel, !model.isEmpty, self.detectedModel != model { self.detectedModel = model }
                if self.messages != history.messages { self.messages = history.messages }
                if !self.hasLoadedInitialHistory { self.hasLoadedInitialHistory = true }
                self.syncReplyingState()
            }
        }
    }

    // MARK: - Model Switching & Historical Session Resume (Structured Workers)

    public func switchModel(to rawModel: String) {
        errorMessage = nil
        guard isStructuredWorker, let cwd = agent.cwd, !cwd.isEmpty else {
            errorMessage = "外部終端會話請點右上角「跳轉」回原終端切換模型。"
            return
        }

        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        if let normalized { AgentModelCatalog.recordCustomModel(normalized, for: agent.providerId) }
        AgentModelOverrideStore.shared.setModel(normalized, for: agent.id)
        selectedModelOverride = normalized
        let display = AgentModelCatalog.shortDisplayName(for: normalized) ?? "預設"

        let oldPid = agent.pid
        let providerId = agent.providerId
        let currentSid = StructuredWorkerRegistry.shared.snapshot(for: oldPid)?.cliSessionId ?? sessionId
        let preservedMode = permissionMode
        isSwitchingSession = true
        showQuickFeedback("正以 \(display) 重啟結構化會話...")

        Task { [weak self] in
            do {
                let newSnap = try await StructuredWorkerRegistry.shared.spawn(
                    providerId: providerId,
                    directoryPath: cwd,
                    model: normalized,
                    initialPrompt: nil,
                    ownerPid: nil,
                    resumeSessionId: currentSid,
                    permissionMode: preservedMode
                )
                _ = await StructuredWorkerRegistry.shared.stop(pid: oldPid, force: false)
                guard let self else { return }
                self.isSwitchingSession = false
                self.showQuickFeedback("已切換至 \(display)（接續對話中）")
                self.onBackgroundRelaunched?(cwd, providerId, normalized, newSnap.pid)
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isSwitchingSession = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func openSessionPicker() {
        showSessionPicker = true
        loadResumableSessions()
    }

    public func toggleSessionPicker() {
        showSessionPicker.toggle()
        if showSessionPicker {
            loadResumableSessions()
        }
    }

    public func loadResumableSessions() {
        guard let cwd = agent.cwd, !cwd.isEmpty else {
            availableSessions = []
            isLoadingSessions = false
            return
        }

        isLoadingSessions = true
        let providerId = agent.providerId
        let currentPid = agent.pid
        let currentSid = sessionId

        Task.detached(priority: .userInitiated) { [weak self] in
            let activeIds = SessionHistoryCatalog.activeManagedSessionIds(excludingPid: currentPid)
            let list = SessionHistoryCatalog.listSessions(
                providerId: providerId,
                cwd: cwd,
                limit: 20,
                currentSessionId: currentSid,
                activeSessionIds: activeIds
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.availableSessions = list
                self.isLoadingSessions = false
            }
        }
    }

    public func resumeSession(sessionId rawSessionId: String) {
        let targetId = rawSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetId.isEmpty else {
            openSessionPicker()
            return
        }
        guard !isSwitchingSession else { return }
        errorMessage = nil

        if let currentSid = sessionId, currentSid == targetId, isStructuredWorker {
            showSessionPicker = false
            showQuickFeedback("目前就是這則對話")
            return
        }

        guard let cwd = agent.cwd, !cwd.isEmpty else {
            errorMessage = "無法取得專案資料夾路徑，無法接續歷史對話。"
            return
        }

        let oldPid = agent.pid
        let replaceOldStructured = isStructuredWorker
        let providerId = agent.providerId
        let preservedModel = selectedModelOverride
        let preservedMode = isStructuredWorker ? permissionMode : AgentPermissionMode.loadSavedDefault()

        isSwitchingSession = true
        showSessionPicker = false
        showQuickFeedback(replaceOldStructured ? "正在接續歷史對話 \(String(targetId.prefix(8)))..." : "正以新結構化小人接續 \(String(targetId.prefix(8)))...")

        Task { [weak self] in
            do {
                let newSnap = try await StructuredWorkerRegistry.shared.spawn(
                    providerId: providerId,
                    directoryPath: cwd,
                    model: preservedModel,
                    initialPrompt: nil,
                    ownerPid: nil,
                    resumeSessionId: targetId,
                    permissionMode: preservedMode
                )
                if replaceOldStructured {
                    _ = await StructuredWorkerRegistry.shared.stop(pid: oldPid, force: false)
                }
                guard let self else { return }
                self.isSwitchingSession = false
                self.showQuickFeedback(replaceOldStructured ? "已切換至歷史對話" : "已新開結構化小人接續對話（原外部終端不受影響）")
                self.onBackgroundRelaunched?(cwd, providerId, preservedModel, newSnap.pid)
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isSwitchingSession = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func startFreshSession() {
        guard isStructuredWorker, !isSwitchingSession else { return }
        errorMessage = nil

        guard let cwd = agent.cwd, !cwd.isEmpty else {
            errorMessage = "無法取得專案資料夾路徑，無法開啟新對話。"
            return
        }

        let oldPid = agent.pid
        let providerId = agent.providerId
        let preservedModel = selectedModelOverride
        let preservedMode = permissionMode
        isSwitchingSession = true
        showSessionPicker = false
        showQuickFeedback("正在開啟全新對話...")

        Task { [weak self] in
            do {
                let newSnap = try await StructuredWorkerRegistry.shared.spawn(
                    providerId: providerId,
                    directoryPath: cwd,
                    model: preservedModel,
                    initialPrompt: nil,
                    ownerPid: nil,
                    resumeSessionId: nil,
                    permissionMode: preservedMode
                )
                _ = await StructuredWorkerRegistry.shared.stop(pid: oldPid, force: false)
                guard let self else { return }
                self.isSwitchingSession = false
                self.showQuickFeedback("已開啟全新對話")
                self.onBackgroundRelaunched?(cwd, providerId, preservedModel, newSnap.pid)
                self.onTurnActivity?()
            } catch {
                guard let self else { return }
                self.isSwitchingSession = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func showQuickFeedback(_ message: String) {
        quickActionFeedback = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self?.quickActionFeedback == message { self?.quickActionFeedback = nil }
        }
    }
}
