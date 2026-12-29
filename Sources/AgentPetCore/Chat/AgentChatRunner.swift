import Foundation
import Combine
import Darwin

/// Pure command builder for headless `--resume` invocations (unit-testable).
public enum AgentResumeCommandBuilder {
    public struct CommandSpec: Equatable, Sendable {
        public let executableName: String
        public let arguments: [String]
        public init(executableName: String, arguments: [String]) {
            self.executableName = executableName; self.arguments = arguments
        }
    }

    public static func build(providerId: String, sessionId: String?, prompt: String, model: String? = nil) -> CommandSpec {
        let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validSid = (sid?.isEmpty == false) ? sid : nil
        let m = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validModel = (m?.isEmpty == false) ? m : nil

        switch providerId.lowercased() {
        case "claude":
            var args = validSid.map { ["--resume", $0] } ?? ["--continue"]
            if let validModel { args += ["--model", validModel] }
            return CommandSpec(executableName: "claude", arguments: args + ["-p", prompt])

        case "codex":
            var args = ["exec"]
            if let validModel { args += ["-m", validModel] }
            if let validSid { args += ["resume", validSid] }
            return CommandSpec(executableName: "codex", arguments: args + [prompt])

        case "agy":
            var args = validSid.map { ["--resume", $0] } ?? []
            if let validModel { args += ["--model", validModel] }
            return CommandSpec(executableName: "agy", arguments: args + ["-p", prompt])

        default:
            var args = validSid.map { ["--resume", $0] } ?? []
            if let validModel { args += ["--model", validModel] }
            return CommandSpec(executableName: providerId, arguments: args + ["-p", prompt])
        }
    }

    public static func resolveExecutableURL(named command: String) -> URL? {
        ShellRunner.resolveExecutable(named: command)
    }
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    func stringValue() -> String {
        lock.lock(); let copy = data; lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}

/// Represents an outgoing user message tracked in strict FIFO order so rapid messages never overwrite or vanish.
public struct PendingOutgoingMessage: Identifiable, Equatable, Sendable {
    public enum DeliveryState: Equatable, Sendable {
        case queued, sending, sent(Date), failed(String)

        public var isFailed: Bool { if case .failed = self { return true }; return false }
        public var statusLabel: String {
            switch self {
            case .queued: return "排隊中..."
            case .sending: return "傳送中..."
            case .sent: return "已送達"
            case .failed: return "傳送失敗"
            }
        }
    }

    public let id: String
    public let text: String
    public let enqueuedAt: Date
    public var state: DeliveryState

    public init(id: String = UUID().uuidString, text: String, enqueuedAt: Date = Date(), state: DeliveryState = .queued) {
        self.id = id; self.text = text; self.enqueuedAt = enqueuedAt; self.state = state
    }
}

/// Observable store powering the floating mini chat drawer for a selected agent.
@MainActor
public final class AgentChatSessionStore: ObservableObject {
    @Published public private(set) var agent: AgentInstance
    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var hasLoadedInitialHistory: Bool = false
    @Published public private(set) var sessionId: String?
    @Published public private(set) var detectedModel: String?
    @Published public var selectedModelOverride: String?
    @Published public private(set) var deliveryChannel: ChatDeliveryChannel = .resumeFallback
    @Published public private(set) var livePaneActivity: LivePaneActivity = LivePaneActivity(kind: .unknown)
    @Published public private(set) var isSending: Bool = false
    @Published public private(set) var isAgentReplying: Bool = false
    @Published public private(set) var replyStartedAt: Date?
    @Published public private(set) var pendingMessages: [PendingOutgoingMessage] = []
    @Published public private(set) var streamingReply: String = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var quickActionFeedback: String?
    @Published public private(set) var isSubmittingPromptAction: Bool = false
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

    public var canChangePermissionMode: Bool {
        isStructuredWorker && !isOrchestratorWorker && !agent.isDemo
    }
    public var effectiveModel: String? { selectedModelOverride ?? detectedModel }
    public var effectiveModelDisplay: String { AgentModelCatalog.shortDisplayName(for: effectiveModel) ?? "預設" }
    public var activeInteractivePrompt: InteractivePromptSnapshot? { livePaneActivity.interactivePrompt }
    public var livePaneExcerpt: String? { livePaneActivity.rawPaneTail }
    public var needsLoginSetup: Bool { livePaneActivity.needsLogin }

    public var isBackgroundManaged: Bool {
        if isStructuredWorker { return true }
        switch deliveryChannel {
        case .managedPTY: return true
        case .tmux(_, let name): return name.hasPrefix("ap-gui-")
        default: return false
        }
    }

    public var isBackgroundManagedTmux: Bool { isBackgroundManaged }

    public var isWaitingApproval: Bool {
        pendingApproval != nil
            || livePaneActivity.isWaitingApproval
            || (agent.state == .waiting && (agent.statusDetail.contains("等待確認") || agent.statusDetail.contains("等待使用者回答")))
    }

    public var replyingStatusText: String {
        if isStructuredWorker {
            return streamingReply.isEmpty ? (agent.statusDetail.isEmpty ? "結構化 Worker 執行中..." : agent.statusDetail) : "串流接收回覆中..."
        }
        if isSending { return streamingReply.isEmpty ? "透過 --resume 思考回覆中..." : "串流接收回覆中..." }
        if let detail = livePaneActivity.detailText, livePaneActivity.isBusy { return detail }
        if agent.state == .working && !agent.statusDetail.isEmpty { return agent.statusDetail }
        return "Agent 正在思考與回覆中..."
    }

    public var waitingApprovalText: String {
        if let pendingApproval { return "\(pendingApproval.title)：\(pendingApproval.detail)" }
        if let detail = livePaneActivity.detailText, livePaneActivity.isWaitingApproval { return detail }
        return agent.statusDetail.isEmpty ? "等待確認指令（可點下方「✓ 同意」或跳轉終端）" : agent.statusDetail
    }

    public var onTurnActivity: (() -> Void)?
    public var onResumeBusyChanged: ((Int32, Bool) -> Void)?
    /// Parameters: (cwd, providerId, model, expectedNewPid)
    public var onBackgroundRelaunched: ((String, String, String?, Int32?) -> Void)?

    private final class ObserverTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UUID?
        func set(_ t: UUID?) { lock.lock(); token = t; lock.unlock() }
        func take() -> UUID? { lock.lock(); defer { lock.unlock() }; let t = token; token = nil; return t }
    }

    private var refreshTimer: Timer?
    private var fastRefreshUntil: Date = .distantPast
    private var lastDeliveredAt: Date = .distantPast
    private var assistantCountAtLastDelivery = 0
    private var isRefreshingHistory = false
    private var isDrainingQueue = false
    private var activeChildPid: Int32?
    private var demoMessages: [ChatMessage] = []
    private var baselineUserIdsByPendingId: [String: Set<String>] = [:]
    private var pinnedResumeSessionId: String?
    private let structuredObserverBox = ObserverTokenBox()
    private let streamingObserverBox = ObserverTokenBox()

    public init(agent: AgentInstance) {
        self.agent = agent
        self.selectedModelOverride = AgentModelOverrideStore.shared.model(for: agent.id)
        if agent.isDemo {
            let demo = ChatTranscriptReader.loadHistory(for: agent)
            self.demoMessages = demo.messages
            self.messages = demo.messages
            self.sessionId = demo.sessionId
            self.detectedModel = demo.currentModel
            self.deliveryChannel = .managedPTY(pid: agent.pid, sessionId: "demo")
            self.hasLoadedInitialHistory = true
        } else if StructuredWorkerRegistry.shared.isStructuredWorker(pid: agent.pid) {
            self.isStructuredWorker = true
            let watchedPid = agent.pid
            let token = StructuredWorkerRegistry.shared.addChangeObserver { [weak self] in
                Task { @MainActor [weak self] in
                    self?.syncFromStructuredWorker()
                }
            }
            self.structuredObserverBox.set(token)
            let streamToken = StructuredWorkerRegistry.shared.addStreamingObserver { [weak self] pid in
                guard pid == watchedPid else { return }
                Task { @MainActor [weak self] in
                    self?.syncStreamingDeltaFromStructuredWorker()
                }
            }
            self.streamingObserverBox.set(streamToken)
            syncFromStructuredWorker()
        } else {
            detectDeliveryChannel()
            refreshHistory()
        }
        syncReplyingState()
        startAutoRefresh()
    }

    deinit {
        if let token = structuredObserverBox.take() {
            StructuredWorkerRegistry.shared.removeChangeObserver(token)
        }
        if let token = streamingObserverBox.take() {
            StructuredWorkerRegistry.shared.removeStreamingObserver(token)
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
        refreshTimer?.invalidate(); refreshTimer = nil
        if let token = structuredObserverBox.take() {
            StructuredWorkerRegistry.shared.removeChangeObserver(token)
        }
        if let token = streamingObserverBox.take() {
            StructuredWorkerRegistry.shared.removeStreamingObserver(token)
        }
        cancelSending()
    }

    private func syncStreamingDeltaFromStructuredWorker() {
        guard isStructuredWorker else { return }
        let latestText = StructuredWorkerRegistry.shared.streamingText(for: agent.pid)
        if self.streamingReply != latestText {
            self.streamingReply = latestText
        }
        if !latestText.isEmpty && pendingApproval == nil && !isAgentReplying {
            isAgentReplying = true
            replyStartedAt = Date()
        }
    }

    private func syncFromStructuredWorker() {
        guard isStructuredWorker else { return }
        guard let snap = StructuredWorkerRegistry.shared.snapshot(for: agent.pid) else {
            pendingApproval = nil
            pendingApprovalCount = 0
            streamingReply = ""
            isAgentReplying = false
            return
        }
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
        if self.streamingReply != snap.streamingText {
            self.streamingReply = snap.streamingText
        }
        if self.pendingApproval != snap.pendingApproval {
            self.pendingApproval = snap.pendingApproval
        }
        if self.pendingApprovalCount != snap.pendingApprovalCount {
            self.pendingApprovalCount = snap.pendingApprovalCount
        }
        if !self.hasLoadedInitialHistory {
            self.hasLoadedInitialHistory = true
        }
        let busy = !snap.exited && !snap.isWaitingApproval && (snap.state == .working || !snap.streamingText.isEmpty)
        if busy != isAgentReplying {
            isAgentReplying = busy
            replyStartedAt = busy ? Date() : nil
        }
    }

    /// Updates the tool approval policy for a GUI-launched structured worker in real time.
    /// Orchestrator-spawned workers (`ownerPid != nil`) remain strictly Human-in-the-Loop.
    public func setPermissionMode(_ mode: AgentPermissionMode) {
        guard canChangePermissionMode, !isUpdatingPermissionMode, permissionMode != mode else { return }
        errorMessage = nil
        isUpdatingPermissionMode = true
        let targetPid = agent.pid

        Task { [weak self] in
            do {
                try await StructuredWorkerRegistry.shared.setPermissionMode(pid: targetPid, mode: mode)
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

        Task { [weak self] in
            do {
                try await StructuredWorkerRegistry.shared.respondApproval(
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

    private func detectDeliveryChannel() {
        let pid = agent.pid
        Task.detached(priority: .userInitiated) { [weak self] in
            let detected = TerminalInputInjector.detectChannel(for: pid)
            await MainActor.run { [weak self] in
                guard let self, self.deliveryChannel != detected else { return }
                self.deliveryChannel = detected
                self.refreshHistory()
            }
        }
    }

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isStructuredWorker {
                    self.syncFromStructuredWorker()
                    return
                }
                let now = Date()
                let needsFastPoll = now < self.fastRefreshUntil || self.isAgentReplying || self.isWaitingApproval
                    || self.agent.state == .working || !self.pendingMessages.isEmpty
                if needsFastPoll || Int(now.timeIntervalSinceReferenceDate) % 2 == 0 {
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
        let hasActiveOutgoing = pendingMessages.contains {
            if case .sending = $0.state { return true }
            if case .queued = $0.state { return true }
            return false
        }
        let assistantCount = messages.filter { $0.role == .assistant }.count
        let recentDeliveryGrace = now.timeIntervalSince(lastDeliveredAt) < 12.0
            && assistantCount <= assistantCountAtLastDelivery
            && livePaneActivity.kind != .idlePrompt
            && !livePaneActivity.isWaitingApproval

        let busy: Bool
        if isSending || hasActiveOutgoing {
            busy = true
        } else if livePaneActivity.isWaitingApproval {
            busy = false
        } else if livePaneActivity.isBusy {
            busy = true
        } else if livePaneActivity.kind == .idlePrompt {
            busy = false
        } else {
            busy = (agent.state == .working) || recentDeliveryGrace
        }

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
        if agent.isDemo {
            if sessionId != "demo-\(agent.pid)" { sessionId = "demo-\(agent.pid)" }
            if messages != demoMessages { messages = demoMessages }
            hasLoadedInitialHistory = true
            syncReplyingState()
            return
        }

        guard !isRefreshingHistory else { return }
        isRefreshingHistory = true
        let (currentAgent, currentChannel, pinnedSid) = (self.agent, self.deliveryChannel, self.pinnedResumeSessionId)

        Task.detached(priority: .utility) {
            let history = ChatTranscriptReader.loadHistory(for: currentAgent, maxMessages: 120, overrideSessionId: pinnedSid)
            let paneActivity = TerminalInputInjector.inspectLivePaneActivity(via: currentChannel)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingHistory = false
                if let sid = history.sessionId, !sid.isEmpty, self.sessionId != sid { self.sessionId = sid }
                if let model = history.currentModel, !model.isEmpty, self.detectedModel != model { self.detectedModel = model }
                if self.messages != history.messages { self.messages = history.messages }
                if self.livePaneActivity.kind != paneActivity.kind
                    || self.livePaneActivity.interactivePrompt != paneActivity.interactivePrompt
                    || self.livePaneActivity.rawPaneTail != paneActivity.rawPaneTail
                    || self.livePaneActivity.needsLogin != paneActivity.needsLogin {
                    self.livePaneActivity = paneActivity
                }
                if !self.hasLoadedInitialHistory { self.hasLoadedInitialHistory = true }
                self.reconcileSentPendingMessages(with: history.messages)
                self.syncReplyingState()
            }
        }
    }

    /// Launches the current CLI in macOS Terminal.app so first-time users can complete browser OAuth / login.
    public func openInTerminalForLogin() {
        let providerId = agent.providerId
        let dir = (agent.cwd?.isEmpty == false) ? agent.cwd! : FileManager.default.homeDirectoryForCurrentUser.path
        Task.detached(priority: .userInitiated) { [weak self] in
            let res = AgentLauncher.launch(AgentLaunchRequest(providerId: providerId, directoryPath: dir, mode: .terminalWindow))
            await MainActor.run { [weak self] in
                guard let self else { return }
                if res.success {
                    self.showQuickFeedback("已開啟終端機，完成登入後即可回來使用")
                } else if let err = res.errorMessage {
                    self.errorMessage = err
                }
            }
        }
    }

    nonisolated public static func normalizedMatchText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    nonisolated public static func filterReconciledPendingMessages(
        pending: [PendingOutgoingMessage],
        diskMessages: [ChatMessage],
        baselineUserIdsByPendingId: [String: Set<String>],
        now: Date = Date()
    ) -> (remaining: [PendingOutgoingMessage], reconciledIds: Set<String>) {
        guard !pending.isEmpty else { return ([], []) }
        let diskUsers = diskMessages.filter { $0.role == .user }
        var consumed = Set<String>(), reconciled = Set<String>(), remaining: [PendingOutgoingMessage] = []

        for item in pending {
            let needle = normalizedMatchText(item.text)
            switch item.state {
            case .queued, .failed:
                remaining.append(item)

            case .sending:
                let baseline = baselineUserIdsByPendingId[item.id] ?? []
                if let match = diskUsers.first(where: { !baseline.contains($0.id) && !consumed.contains($0.id) && !needle.isEmpty && normalizedMatchText($0.text).contains(needle) }) {
                    consumed.insert(match.id); reconciled.insert(item.id)
                } else {
                    remaining.append(item)
                }

            case .sent(let sentAt):
                let candidates = baselineUserIdsByPendingId[item.id].map { base in diskUsers.filter { !base.contains($0.id) } } ?? Array(diskUsers.suffix(12))
                if let match = candidates.first(where: { !consumed.contains($0.id) && !needle.isEmpty && normalizedMatchText($0.text).contains(needle) }) {
                    consumed.insert(match.id); reconciled.insert(item.id)
                } else if now.timeIntervalSince(sentAt) > 35.0 {
                    reconciled.insert(item.id)
                } else {
                    remaining.append(item)
                }
            }
        }
        return (remaining, reconciled)
    }

    private func reconcileSentPendingMessages(with diskMessages: [ChatMessage]) {
        guard !pendingMessages.isEmpty else { return }
        let result = Self.filterReconciledPendingMessages(
            pending: pendingMessages, diskMessages: diskMessages, baselineUserIdsByPendingId: baselineUserIdsByPendingId
        )
        for id in result.reconciledIds { baselineUserIdsByPendingId.removeValue(forKey: id) }
        if result.remaining != pendingMessages { pendingMessages = result.remaining }
    }

    public func cancelSending() {
        if let pid = activeChildPid, pid > 1 { _ = Darwin.kill(pid, SIGTERM) }
        if activeChildPid != nil { onResumeBusyChanged?(agent.pid, false) }
        activeChildPid = nil; isSending = false; isDrainingQueue = false; streamingReply = ""
        pendingMessages.removeAll { item in
            if case .queued = item.state { baselineUserIdsByPendingId.removeValue(forKey: item.id); return true }
            if case .sending = item.state { baselineUserIdsByPendingId.removeValue(forKey: item.id); return true }
            return false
        }
    }

    public func retryPendingMessage(id: String) {
        guard let idx = pendingMessages.firstIndex(where: { $0.id == id }) else { return }
        errorMessage = nil; pendingMessages[idx].state = .queued; drainOutgoingQueue()
    }

    public func dismissPendingMessage(id: String) {
        pendingMessages.removeAll { $0.id == id }
        baselineUserIdsByPendingId.removeValue(forKey: id)
    }

    public func switchModel(to rawModel: String) {
        errorMessage = nil
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        if let normalized { AgentModelCatalog.recordCustomModel(normalized, for: agent.providerId) }
        AgentModelOverrideStore.shared.setModel(normalized, for: agent.id)
        selectedModelOverride = normalized
        let display = AgentModelCatalog.shortDisplayName(for: normalized) ?? "預設"

        if agent.isDemo {
            if let normalized { detectedModel = normalized }
            showQuickFeedback("（Demo）已切換 Model：\(display)")
            return
        }

        if let cwd = agent.cwd, !cwd.isEmpty {
            let channel = deliveryChannel
            let isManagedPTY: Int32?
            let legacyTmuxSession: String?
            switch channel {
            case .managedPTY(let oldPid, _):
                isManagedPTY = oldPid; legacyTmuxSession = nil
            case .tmux(_, let name) where name.hasPrefix("ap-gui-"):
                isManagedPTY = nil; legacyTmuxSession = name
            default:
                isManagedPTY = nil; legacyTmuxSession = nil
            }

            if isManagedPTY != nil || legacyTmuxSession != nil {
                let (providerId, currentSid) = (agent.providerId, sessionId)
                showQuickFeedback("正以 \(display) 安全重啟背景會話...")
                Task.detached(priority: .userInitiated) { [weak self] in
                    let result: AgentLaunchResult
                    if let oldPid = isManagedPTY {
                        result = AgentLauncher.relaunchBackgroundManaged(
                            oldPid: oldPid, providerId: providerId, directoryPath: cwd, sessionId: currentSid, model: normalized
                        )
                    } else {
                        result = AgentLauncher.relaunchBackgroundTmux(
                            oldSessionName: legacyTmuxSession ?? "", providerId: providerId, directoryPath: cwd, sessionId: currentSid, model: normalized
                        )
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if result.success {
                            self.showQuickFeedback("已切換至 \(display)（接續對話中）")
                            self.onBackgroundRelaunched?(cwd, providerId, normalized, result.launchedPid)
                            self.onTurnActivity?()
                        } else {
                            self.errorMessage = result.errorMessage ?? "無法以新模型重啟背景會話"
                        }
                    }
                }
                return
            }
        }

        if deliveryChannel.isLiveOriginalProcess {
            errorMessage = "為避免背景進程崩潰，不在外部終端直接注入 /model；請點右上角「跳轉」至原視窗切換，或由「+ 新增 Agent」指定 Model 啟動。"
            return
        }
        showQuickFeedback(normalized == nil ? "下次續聊使用 CLI 預設" : "下次續聊使用 \(display)")
    }

    // MARK: - Native Historical Session Resume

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
        if agent.isDemo {
            let now = Date()
            availableSessions = [
                ResumableSessionSummary(
                    id: sessionId ?? "demo-\(agent.pid)",
                    providerId: agent.providerId,
                    cwd: agent.cwd ?? "/demo",
                    title: "幫我檢查 \(agent.projectLabel) 的最新狀態",
                    updatedAt: now.addingTimeInterval(-90),
                    transcriptPath: "",
                    isActiveInOtherAgent: false,
                    isCurrentSession: true
                ),
                ResumableSessionSummary(
                    id: "demo-prev-9f2a1c04",
                    providerId: agent.providerId,
                    cwd: agent.cwd ?? "/demo",
                    title: "重構控制面與補齊單元測試",
                    lastMessagePreview: "已完成測試與驗收。",
                    updatedAt: now.addingTimeInterval(-5_400),
                    transcriptPath: "",
                    isActiveInOtherAgent: false,
                    isCurrentSession: false
                )
            ]
            isLoadingSessions = false
            return
        }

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

        if agent.isDemo {
            sessionId = targetId
            showSessionPicker = false
            showQuickFeedback("（Demo）已切換至歷史對話 \(String(targetId.prefix(8)))")
            return
        }

        if let currentSid = sessionId, currentSid == targetId, deliveryChannel.isLiveOriginalProcess {
            showSessionPicker = false
            showQuickFeedback("目前就是這則對話")
            return
        }

        guard let cwd = agent.cwd, !cwd.isEmpty else {
            errorMessage = "無法取得專案資料夾路徑，無法接續歷史對話。"
            return
        }

        let channel = deliveryChannel
        let managedOldPid: Int32?
        let legacyTmuxSession: String?
        switch channel {
        case .managedPTY(let oldPid, _):
            managedOldPid = oldPid; legacyTmuxSession = nil
        case .tmux(_, let name) where name.hasPrefix("ap-gui-"):
            managedOldPid = nil; legacyTmuxSession = name
        default:
            managedOldPid = nil; legacyTmuxSession = nil
        }

        let providerId = agent.providerId
        let preservedModel = selectedModelOverride

        if managedOldPid != nil || legacyTmuxSession != nil {
            isSwitchingSession = true
            showSessionPicker = false
            showQuickFeedback("正在接續歷史對話 \(String(targetId.prefix(8)))...")
            Task.detached(priority: .userInitiated) { [weak self] in
                let result: AgentLaunchResult
                if let oldPid = managedOldPid {
                    result = AgentLauncher.relaunchBackgroundManaged(
                        oldPid: oldPid,
                        providerId: providerId,
                        directoryPath: cwd,
                        sessionId: targetId,
                        model: preservedModel
                    )
                } else {
                    result = AgentLauncher.relaunchBackgroundTmux(
                        oldSessionName: legacyTmuxSession ?? "",
                        providerId: providerId,
                        directoryPath: cwd,
                        sessionId: targetId,
                        model: preservedModel
                    )
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isSwitchingSession = false
                    if result.success {
                        self.showQuickFeedback("已切換至歷史對話（載入中）")
                        self.onBackgroundRelaunched?(cwd, providerId, preservedModel, result.launchedPid)
                        self.onTurnActivity?()
                    } else {
                        self.errorMessage = result.errorMessage ?? "無法接續該歷史對話"
                    }
                }
            }
            return
        }

        if channel.isLiveOriginalProcess {
            // Do not kill the user's external terminal; launch a new built-in managed session for the resumed thread instead.
            isSwitchingSession = true
            showSessionPicker = false
            showQuickFeedback("正以新背景小人接續 \(String(targetId.prefix(8)))...")
            Task.detached(priority: .userInitiated) { [weak self] in
                let req = AgentLaunchRequest(
                    providerId: providerId,
                    directoryPath: cwd,
                    mode: .backgroundBuiltIn,
                    model: preservedModel,
                    resumeSessionId: targetId
                )
                let result = AgentLauncher.launch(req)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isSwitchingSession = false
                    if result.success {
                        self.showQuickFeedback("已新開背景小人接續對話（原外部終端不受影響）")
                        self.onBackgroundRelaunched?(cwd, providerId, preservedModel, result.launchedPid)
                        self.onTurnActivity?()
                    } else {
                        self.errorMessage = result.errorMessage ?? "無法開啟新背景會話接續此對話"
                    }
                }
            }
            return
        }

        // Headless `--resume` fallback mode: pin the target session directly and reload its transcript.
        pinnedResumeSessionId = targetId
        sessionId = targetId
        showSessionPicker = false
        messages = []
        hasLoadedInitialHistory = false
        showQuickFeedback("已切換至歷史對話 \(String(targetId.prefix(8)))")
        refreshHistory()
    }

    public func startFreshSession() {
        guard !isSwitchingSession else { return }
        errorMessage = nil

        if agent.isDemo {
            sessionId = "demo-fresh-\(Int.random(in: 1000...9999))"
            showSessionPicker = false
            showQuickFeedback("（Demo）已開啟全新對話")
            return
        }

        guard let cwd = agent.cwd, !cwd.isEmpty else {
            errorMessage = "無法取得專案資料夾路徑，無法開啟新對話。"
            return
        }

        guard case .managedPTY(let oldPid, _) = deliveryChannel else {
            errorMessage = "僅支援在背景託管會話中直接重置為全新對話；外部終端請由「+ 新增 Agent」啟動。"
            return
        }

        let providerId = agent.providerId
        let preservedModel = selectedModelOverride
        isSwitchingSession = true
        showSessionPicker = false
        showQuickFeedback("正在開啟全新對話...")

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = AgentLauncher.relaunchBackgroundManaged(
                oldPid: oldPid,
                providerId: providerId,
                directoryPath: cwd,
                sessionId: nil,
                model: preservedModel,
                startFresh: true
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSwitchingSession = false
                if result.success {
                    self.showQuickFeedback("已開啟全新對話")
                    self.onBackgroundRelaunched?(cwd, providerId, preservedModel, result.launchedPid)
                    self.onTurnActivity?()
                } else {
                    self.errorMessage = result.errorMessage ?? "無法開啟全新對話"
                }
            }
        }
    }

    public func sendQuickKey(_ key: QuickTerminalKey) {
        errorMessage = nil
        if agent.isDemo { showQuickFeedback("已送出「\(key.label)」"); return }
        let channel = deliveryChannel
        guard channel.supportsQuickKeys else {
            errorMessage = "僅支援在內建終端／外部即時終端模式使用快捷鍵"; return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.sendQuickKey(key, via: channel)
            if err == nil { try? await Task.sleep(nanoseconds: 150_000_000) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let err { self.errorMessage = err } else {
                    self.fastRefreshUntil = Date().addingTimeInterval(15)
                    self.showQuickFeedback("已送出「\(key.label)」")
                    self.refreshHistory()
                    self.onTurnActivity?()
                }
            }
        }
    }

    public func selectPromptOption(index: Int, toggleOnly: Bool = false) {
        guard !isSubmittingPromptAction else { return }
        errorMessage = nil
        if agent.isDemo {
            showQuickFeedback(toggleOnly ? "（Demo）已切換選項 \(index + 1)" : "（Demo）已選擇選項 \(index + 1)")
            return
        }
        let channel = deliveryChannel
        guard channel.supportsQuickKeys else {
            errorMessage = "僅支援在內建終端／外部即時終端模式操作互動選單"; return
        }
        isSubmittingPromptAction = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.selectInteractiveOption(at: index, submit: !toggleOnly, via: channel)
            if err == nil { try? await Task.sleep(nanoseconds: 160_000_000) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSubmittingPromptAction = false
                if let err {
                    self.errorMessage = err
                } else {
                    self.fastRefreshUntil = Date().addingTimeInterval(18)
                    self.showQuickFeedback(toggleOnly ? "已切換第 \(index + 1) 項" : "已選擇第 \(index + 1) 項")
                    self.refreshHistory()
                    self.onTurnActivity?()
                }
            }
        }
    }

    public func submitPromptFreeText(index: Int, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSubmittingPromptAction else { return }
        errorMessage = nil
        if agent.isDemo { showQuickFeedback("（Demo）已送出自訂回答"); return }
        let channel = deliveryChannel
        guard channel.supportsQuickKeys else {
            errorMessage = "僅支援在內建終端／外部即時終端模式送出自訂回答"; return
        }
        isSubmittingPromptAction = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.submitFreeTextOption(at: index, text: trimmed, via: channel)
            if err == nil { try? await Task.sleep(nanoseconds: 180_000_000) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSubmittingPromptAction = false
                if let err {
                    self.errorMessage = err
                } else {
                    self.fastRefreshUntil = Date().addingTimeInterval(18)
                    self.showQuickFeedback("已送出自訂回答")
                    self.refreshHistory()
                    self.onTurnActivity?()
                }
            }
        }
    }

    public func submitMultiSelectPrompt() {
        guard !isSubmittingPromptAction else { return }
        errorMessage = nil
        if agent.isDemo { showQuickFeedback("（Demo）已確認送出選項"); return }
        let channel = deliveryChannel
        guard channel.supportsQuickKeys else {
            errorMessage = "僅支援在內建終端／外部即時終端模式操作互動選單"; return
        }
        isSubmittingPromptAction = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.submitInteractivePrompt(via: channel)
            if err == nil { try? await Task.sleep(nanoseconds: 160_000_000) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSubmittingPromptAction = false
                if let err {
                    self.errorMessage = err
                } else {
                    self.fastRefreshUntil = Date().addingTimeInterval(18)
                    self.showQuickFeedback("已送出選項")
                    self.refreshHistory()
                    self.onTurnActivity?()
                }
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
            else { errorMessage = "為避免背景進程崩潰，請直接點上方「Model」選單切換模型，不要直接送出 /model。" }
            return
        case .routeToSessionResume(let targetSessionId):
            if let targetSessionId, !targetSessionId.isEmpty {
                resumeSession(sessionId: targetSessionId)
            } else {
                openSessionPicker()
            }
            return
        case .blockInteractiveTUI(let cmd):
            errorMessage = isBackgroundManaged
                ? "「\(cmd)」屬於終端全螢幕面板指令，無法在背景迷你視窗操作；如需查看請改於外部終端執行。"
                : "「\(cmd)」屬於終端互動面板指令，送入背景進程容易導致無反應或卡住；請點右上角「跳轉」至終端機操作。"
            return
        case .allow: break
        }

        if isStructuredWorker {
            if let pending = pendingApproval {
                errorMessage = pending.isInteractive
                    ? "Worker 正在等待權限確認，請先點擊上方「允許」或「拒絕」。"
                    : "請先關閉上方的權限受阻提示，再送出新訊息。"
                return
            }
            let targetPid = agent.pid
            Task { [weak self] in
                do {
                    try await StructuredWorkerRegistry.shared.send(pid: targetPid, prompt: prompt)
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
            return
        }

        pendingMessages.append(PendingOutgoingMessage(text: prompt, state: .queued))
        drainOutgoingQueue()
    }

    // MARK: - Strict Serial FIFO Delivery Queue

    private func drainOutgoingQueue() {
        guard !isDrainingQueue, let nextIdx = pendingMessages.firstIndex(where: { $0.state == .queued }) else { return }
        isDrainingQueue = true
        let item = pendingMessages[nextIdx]
        baselineUserIdsByPendingId[item.id] = Set(messages.filter { $0.role == .user }.map(\.id))
        pendingMessages[nextIdx].state = .sending
        syncReplyingState()

        if agent.isDemo {
            isSending = true; streamingReply = ""; syncReplyingState(); runDemoReply(for: item); return
        }

        if deliveryChannel.isLiveOriginalProcess {
            let channel = deliveryChannel
            fastRefreshUntil = Date().addingTimeInterval(30)
            assistantCountAtLastDelivery = messages.filter { $0.role == .assistant }.count
            lastDeliveredAt = Date()
            syncReplyingState()

            Task.detached(priority: .userInitiated) { [weak self] in
                let err = TerminalInputInjector.sendText(item.text, via: channel)
                if err == nil { try? await Task.sleep(nanoseconds: 350_000_000) }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isDrainingQueue = false
                    if let err {
                        if let idx = self.pendingMessages.firstIndex(where: { $0.id == item.id }) {
                            self.pendingMessages[idx].state = .failed(err)
                        }
                        self.errorMessage = err
                    } else {
                        let now = Date()
                        if let idx = self.pendingMessages.firstIndex(where: { $0.id == item.id }) {
                            self.pendingMessages[idx].state = .sent(now)
                            self.reconcileSentPendingMessages(with: self.messages)
                        }
                        self.lastDeliveredAt = now
                        self.showQuickFeedback(channel.isManagedPTY ? "已送出" : "已送進原視窗")
                        self.refreshHistory()
                        self.onTurnActivity?()
                    }
                    self.syncReplyingState()
                    self.drainOutgoingQueue()
                }
            }
            return
        }

        sendViaHeadlessResume(item: item)
    }

    private func markResumeFailed(itemId: String, targetPid: Int32, message: String) {
        activeChildPid = nil; isSending = false; isDrainingQueue = false
        if let idx = pendingMessages.firstIndex(where: { $0.id == itemId }) { pendingMessages[idx].state = .failed(message) }
        onResumeBusyChanged?(targetPid, false); errorMessage = message; streamingReply = ""
    }

    private func sendViaHeadlessResume(item: PendingOutgoingMessage) {
        let prompt = item.text
        isSending = true; streamingReply = ""; syncReplyingState()
        let (targetPid, cwd) = (agent.pid, agent.cwd)
        let spec = AgentResumeCommandBuilder.build(providerId: agent.providerId, sessionId: sessionId, prompt: prompt, model: selectedModelOverride)
        onResumeBusyChanged?(targetPid, true)

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let executableURL = ShellRunner.resolveExecutable(named: spec.executableName) else {
                let msg = "找不到 `\(spec.executableName)` 指令，請確認已安裝於 PATH 中。"
                await MainActor.run { [weak self] in self?.markResumeFailed(itemId: item.id, targetPid: targetPid, message: msg) }
                return
            }

            let process = Process()
            process.executableURL = executableURL
            process.arguments = spec.arguments
            process.environment = ShellRunner.enrichedEnvironment()
            process.standardInput = FileHandle.nullDevice
            if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
                process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            }

            let stdoutPipe = Pipe(), stderrPipe = Pipe()
            process.standardOutput = stdoutPipe; process.standardError = stderrPipe
            let stdoutAcc = LockedDataBuffer(), stderrAcc = LockedDataBuffer()

            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let chunk = h.availableData
                guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
                stdoutAcc.append(chunk)
                let latest = stdoutAcc.stringValue()
                Task { @MainActor [weak self] in self?.streamingReply = latest }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { h in
                let chunk = h.availableData
                guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
                stderrAcc.append(chunk)
            }

            do { try process.run() } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let msg = "無法啟動 `\(spec.executableName)`：\(error.localizedDescription)"
                await MainActor.run { [weak self] in self?.markResumeFailed(itemId: item.id, targetPid: targetPid, message: msg) }
                return
            }

            let childPid = process.processIdentifier
            await MainActor.run { [weak self] in self?.activeChildPid = childPid; self?.onTurnActivity?() }
            process.waitUntilExit()
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let exitCode = process.terminationStatus
            let finalOut = stdoutAcc.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)
            let finalErr = stderrAcc.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run { [weak self] in
                guard let self else { return }
                if exitCode != 0 && finalOut.isEmpty {
                    let msg = finalErr.isEmpty ? "`\(spec.executableName)` 結束碼 \(exitCode)" : finalErr
                    self.markResumeFailed(itemId: item.id, targetPid: targetPid, message: msg)
                } else {
                    self.activeChildPid = nil; self.isSending = false; self.isDrainingQueue = false
                    self.onResumeBusyChanged?(targetPid, false)
                    let baseline = self.baselineUserIdsByPendingId.removeValue(forKey: item.id) ?? []
                    self.pendingMessages.removeAll { $0.id == item.id }
                    if !finalOut.isEmpty {
                        let normPrompt = Self.normalizedMatchText(prompt)
                        let onDisk = self.messages.contains { $0.role == .user && !baseline.contains($0.id) && Self.normalizedMatchText($0.text).contains(normPrompt) }
                        if !onDisk { self.messages.append(ChatMessage(role: .user, text: prompt, timestamp: Date())) }
                        self.messages.append(ChatMessage(role: .assistant, text: finalOut, timestamp: Date()))
                    }
                    self.streamingReply = ""
                }
                self.syncReplyingState(); self.refreshHistory(); self.onTurnActivity?(); self.drainOutgoingQueue()
            }
        }
    }

    private func showQuickFeedback(_ text: String) {
        quickActionFeedback = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if self?.quickActionFeedback == text { self?.quickActionFeedback = nil }
        }
    }

    private func runDemoReply(for item: PendingOutgoingMessage) {
        demoMessages.append(ChatMessage(role: .user, text: item.text, timestamp: Date()))
        messages = demoMessages
        pendingMessages.removeAll { $0.id == item.id }
        Task { @MainActor [weak self] in
            let demoText = "（Demo 模擬）已透過 FIFO 佇列送進原視窗：「\(item.text)」！"
            self?.streamingReply = "思考中..."
            try? await Task.sleep(nanoseconds: 450_000_000)
            self?.streamingReply = demoText
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self else { return }
            self.demoMessages.append(ChatMessage(role: .assistant, text: demoText, timestamp: Date()))
            self.messages = self.demoMessages; self.streamingReply = ""
            self.isSending = false; self.isDrainingQueue = false
            self.syncReplyingState(); self.drainOutgoingQueue()
        }
    }
}
