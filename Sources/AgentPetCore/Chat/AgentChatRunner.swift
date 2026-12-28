import Foundation
import Combine
import Darwin

/// Pure command builder for headless `--resume` invocations (unit-testable).
public enum AgentResumeCommandBuilder {
    public struct CommandSpec: Equatable, Sendable {
        public let executableName: String
        public let arguments: [String]

        public init(executableName: String, arguments: [String]) {
            self.executableName = executableName
            self.arguments = arguments
        }
    }

    /// Builds CLI arguments to continue an existing session via `--resume` without switching focus.
    public static func build(
        providerId: String,
        sessionId: String?,
        prompt: String,
        model: String? = nil
    ) -> CommandSpec {
        let trimmedSession = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSession = trimmedSession.map { !$0.isEmpty } ?? false
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasModel = trimmedModel.map { !$0.isEmpty } ?? false

        switch providerId.lowercased() {
        case "claude":
            var args: [String] = hasSession ? ["--resume", trimmedSession!] : ["--continue"]
            if hasModel, let m = trimmedModel {
                args += ["--model", m]
            }
            args += ["-p", prompt]
            return CommandSpec(executableName: "claude", arguments: args)

        case "codex":
            // Codex CLI requires flags like `-m <model>` between `exec` and `resume`.
            var args: [String] = ["exec"]
            if hasModel, let m = trimmedModel {
                args += ["-m", m]
            }
            if hasSession, let sid = trimmedSession {
                args += ["resume", sid, prompt]
            } else {
                args += [prompt]
            }
            return CommandSpec(executableName: "codex", arguments: args)

        case "agy":
            var args: [String] = hasSession ? ["--resume", trimmedSession!] : []
            if hasModel, let m = trimmedModel {
                args += ["--model", m]
            }
            args += ["-p", prompt]
            return CommandSpec(executableName: "agy", arguments: args)

        default:
            var args: [String] = hasSession ? ["--resume", trimmedSession!] : []
            if hasModel, let m = trimmedModel {
                args += ["--model", m]
            }
            args += ["-p", prompt]
            return CommandSpec(executableName: providerId, arguments: args)
        }
    }

    /// Resolves a CLI binary path across standard macOS install locations and login shell PATH.
    public static func resolveExecutableURL(named command: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        let directCandidates = [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "\(home)/.local/bin/\(command)",
            "\(home)/.claude/local/\(command)",
            "\(home)/.npm-global/bin/\(command)",
            "\(home)/.bun/bin/\(command)",
            "/usr/bin/\(command)"
        ]
        for path in directCandidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }

        // Fallback to login shell `command -v` to support nvm / volta / mise / custom PATHs.
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "command -v \(command)"]
        let stdout = Pipe()
        probe.standardOutput = stdout
        probe.standardError = Pipe()
        probe.standardInput = FileHandle.nullDevice

        do {
            try probe.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            if probe.terminationStatus == 0,
               let resolved = String(data: data, encoding: .utf8)?
                   .trimmingCharacters(in: .whitespacesAndNewlines),
               !resolved.isEmpty,
               fm.isExecutableFile(atPath: resolved) {
                return URL(fileURLWithPath: resolved)
            }
        } catch {
            return nil
        }

        return nil
    }
}

/// Thread-safe byte buffer used to accumulate stdout/stderr across background pipe callbacks.
private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func stringValue() -> String {
        lock.lock()
        let copy = data
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}

/// Represents an outgoing user message tracked in strict FIFO order so rapid messages never overwrite or vanish.
public struct PendingOutgoingMessage: Identifiable, Equatable, Sendable {
    public enum DeliveryState: Equatable, Sendable {
        case queued
        case sending
        case sent(Date)
        case failed(String)

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }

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

    public init(
        id: String = UUID().uuidString,
        text: String,
        enqueuedAt: Date = Date(),
        state: DeliveryState = .queued
    ) {
        self.id = id
        self.text = text
        self.enqueuedAt = enqueuedAt
        self.state = state
    }
}

/// Observable store powering the floating mini chat drawer for a selected agent.
/// Automatically prefers live injection (`tmux` -> `iTerm2` -> `Terminal.app`) with a strict FIFO send queue
/// so rapid inputs never collide or disappear, falling back seamlessly to headless CLI `--resume`.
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

    public var effectiveModel: String? {
        selectedModelOverride ?? detectedModel
    }

    public var effectiveModelDisplay: String {
        AgentModelCatalog.shortDisplayName(for: effectiveModel) ?? "預設"
    }

    public var isBackgroundManagedTmux: Bool {
        if case .tmux(_, let sessionName) = deliveryChannel {
            return sessionName.hasPrefix("ap-gui-")
        }
        return false
    }

    /// True when the running CLI is paused waiting for the user to approve a tool call or trust a folder.
    public var isWaitingApproval: Bool {
        if livePaneActivity.isWaitingApproval {
            return true
        }
        return agent.state == .waiting && agent.statusDetail.contains("確認")
    }

    /// Human-readable status text shown inside the animated "Agent 回覆中" bubble.
    public var replyingStatusText: String {
        if isSending {
            return "正在透過 --resume 生成回覆..."
        }
        if livePaneActivity.isBusy, let detail = livePaneActivity.detailText {
            return detail
        }
        if agent.state == .working, !agent.statusDetail.isEmpty {
            return agent.statusDetail
        }
        return "已送出，等待 Agent 開始思考..."
    }

    /// Human-readable prompt text shown when waiting for permission / folder trust approval.
    public var waitingApprovalText: String {
        if let detail = livePaneActivity.detailText, livePaneActivity.isWaitingApproval {
            return detail
        }
        return agent.statusDetail.isEmpty ? "等待確認中（請點下方「✓ 同意」）" : agent.statusDetail
    }

    public var onTurnActivity: (() -> Void)?
    public var onResumeBusyChanged: ((Int32, Bool) -> Void)?
    /// Fired when a background `ap-gui-*` session is safely relaunched with a new model so ChatPanel can auto-rebind.
    public var onBackgroundRelaunched: ((_ cwd: String, _ providerId: String, _ newModel: String?) -> Void)?

    private var refreshTimer: Timer?
    private var fastRefreshUntil: Date = .distantPast
    private var lastDeliveredAt: Date = .distantPast
    private var assistantCountAtLastDelivery: Int = 0
    private var isRefreshingHistory = false
    private var isDrainingQueue = false
    private var activeChildPid: Int32?
    private var demoMessages: [ChatMessage] = []
    private var baselineUserIdsByPendingId: [String: Set<String>] = [:]

    public init(agent: AgentInstance) {
        self.agent = agent
        self.selectedModelOverride = AgentModelOverrideStore.shared.model(for: agent.id)
        if agent.isDemo {
            let demo = ChatTranscriptReader.loadHistory(for: agent)
            self.demoMessages = demo.messages
            self.messages = demo.messages
            self.sessionId = demo.sessionId
            self.detectedModel = demo.currentModel
            self.deliveryChannel = .tmux(paneId: "%demo", sessionName: "demo")
            self.hasLoadedInitialHistory = true
        } else {
            detectDeliveryChannel()
            refreshHistory()
        }
        syncReplyingState()
        startAutoRefresh()
    }

    public func updateAgent(_ updated: AgentInstance) {
        if self.agent != updated {
            self.agent = updated
            syncReplyingState()
        }
    }

    public func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        cancelSending()
    }

    private func detectDeliveryChannel() {
        let pid = agent.pid
        Task.detached(priority: .userInitiated) { [weak self] in
            let detected = TerminalInputInjector.detectChannel(for: pid)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.deliveryChannel != detected {
                    self.deliveryChannel = detected
                    self.refreshHistory()
                }
            }
        }
    }

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                // Poll every 0.75s while the agent is actively replying or right after sending; 1.5s otherwise.
                if self.isAgentReplying || now < self.fastRefreshUntil || Int(now.timeIntervalSinceReferenceDate * 2) % 2 == 0 {
                    self.refreshHistory()
                } else {
                    self.syncReplyingState(now: now)
                }
            }
        }
    }

    /// Recomputes `isAgentReplying` and `replyStartedAt` from live tmux activity, AgentMonitor state,
    /// headless `--resume` state, and the brief post-send optimistic grace window.
    private func syncReplyingState(now: Date = Date()) {
        let currentAssistantCount = messages.filter { $0.role == .assistant }.count
        let receivedNewAssistantSinceSend = currentAssistantCount > assistantCountAtLastDelivery
        let recentlyDelivered = !receivedNewAssistantSinceSend && now.timeIntervalSince(lastDeliveredAt) < 6.0
        let hasActiveQueueItem = pendingMessages.contains { $0.state == .sending || $0.state == .queued }

        let active: Bool
        if isSending {
            active = true
        } else if isWaitingApproval {
            active = false
        } else if livePaneActivity.isBusy {
            active = true
        } else if livePaneActivity.kind == .idlePrompt {
            // Pane explicitly returned to an empty prompt (`❯` / `›`); only stay optimistic for 2.5s right after send.
            active = hasActiveQueueItem || (!receivedNewAssistantSinceSend && now.timeIntervalSince(lastDeliveredAt) < 2.5)
        } else {
            active = agent.state == .working || hasActiveQueueItem || recentlyDelivered
        }

        if isAgentReplying != active {
            isAgentReplying = active
            replyStartedAt = active ? now : nil
        } else if active && replyStartedAt == nil {
            replyStartedAt = now
        }
    }

    /// Reloads the agent's local read-only transcript and live tmux pane activity in the background.
    public func refreshHistory() {
        if agent.isDemo {
            if sessionId != "demo-\(agent.pid)" {
                sessionId = "demo-\(agent.pid)"
            }
            if messages != demoMessages {
                messages = demoMessages
            }
            hasLoadedInitialHistory = true
            syncReplyingState()
            return
        }

        guard !isRefreshingHistory else { return }
        isRefreshingHistory = true
        let currentAgent = self.agent
        let currentChannel = self.deliveryChannel

        Task.detached(priority: .utility) {
            let history = ChatTranscriptReader.loadHistory(for: currentAgent, maxMessages: 120)
            let paneActivity = TerminalInputInjector.inspectLivePaneActivity(via: currentChannel)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingHistory = false
                if let sid = history.sessionId, !sid.isEmpty, self.sessionId != sid {
                    self.sessionId = sid
                }
                if let model = history.currentModel, !model.isEmpty, self.detectedModel != model {
                    self.detectedModel = model
                }
                if self.messages != history.messages {
                    self.messages = history.messages
                }
                if self.livePaneActivity.kind != paneActivity.kind {
                    self.livePaneActivity = paneActivity
                }
                if !self.hasLoadedInitialHistory {
                    self.hasLoadedInitialHistory = true
                }

                self.reconcileSentPendingMessages(with: history.messages)
                self.syncReplyingState()
            }
        }
    }

    /// Normalizes newlines and repeated whitespace so multiline outgoing messages match
    /// single-line tmux-injected user entries in on-disk CLI transcripts.
    nonisolated public static func normalizedMatchText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Pure reconciliation filter (unit-testable): removes `.sending` and `.sent` pending bubbles
    /// the instant a matching NEW on-disk user message (not present in that item's pre-send baseline)
    /// appears in `diskMessages`, preventing any duplicate-bubble flash even while the CLI is still
    /// finishing its send/settle delay.
    nonisolated public static func filterReconciledPendingMessages(
        pending: [PendingOutgoingMessage],
        diskMessages: [ChatMessage],
        baselineUserIdsByPendingId: [String: Set<String>],
        now: Date = Date()
    ) -> (remaining: [PendingOutgoingMessage], reconciledIds: Set<String>) {
        guard !pending.isEmpty else { return ([], []) }

        let diskUsers = diskMessages.filter { $0.role == .user }
        var consumedDiskIds = Set<String>()
        var reconciledIds = Set<String>()
        var remaining: [PendingOutgoingMessage] = []

        for item in pending {
            switch item.state {
            case .queued, .failed:
                // Never auto-remove queued (not yet sent) or failed (needs Retry/Dismiss) bubbles.
                remaining.append(item)

            case .sending:
                let needle = normalizedMatchText(item.text)
                let baseline = baselineUserIdsByPendingId[item.id] ?? []
                if let matched = diskUsers.first(where: { msg in
                    !baseline.contains(msg.id)
                        && !consumedDiskIds.contains(msg.id)
                        && !needle.isEmpty
                        && normalizedMatchText(msg.text).contains(needle)
                }) {
                    consumedDiskIds.insert(matched.id)
                    reconciledIds.insert(item.id)
                } else {
                    remaining.append(item)
                }

            case .sent(let sentAt):
                let needle = normalizedMatchText(item.text)
                let baseline = baselineUserIdsByPendingId[item.id]
                let candidateUsers: [ChatMessage]
                if let baseline {
                    candidateUsers = diskUsers.filter { !baseline.contains($0.id) }
                } else {
                    candidateUsers = Array(diskUsers.suffix(12))
                }

                if let matched = candidateUsers.first(where: { msg in
                    !consumedDiskIds.contains(msg.id)
                        && !needle.isEmpty
                        && normalizedMatchText(msg.text).contains(needle)
                }) {
                    consumedDiskIds.insert(matched.id)
                    reconciledIds.insert(item.id)
                } else if now.timeIntervalSince(sentAt) > 35.0 {
                    reconciledIds.insert(item.id)
                } else {
                    remaining.append(item)
                }
            }
        }

        return (remaining, reconciledIds)
    }

    /// Removes `.sending` / `.sent` pending bubbles atomically once each message appears in the on-disk transcript.
    private func reconcileSentPendingMessages(with diskMessages: [ChatMessage]) {
        guard !pendingMessages.isEmpty else { return }
        let result = Self.filterReconciledPendingMessages(
            pending: pendingMessages,
            diskMessages: diskMessages,
            baselineUserIdsByPendingId: baselineUserIdsByPendingId
        )
        for id in result.reconciledIds {
            baselineUserIdsByPendingId.removeValue(forKey: id)
        }
        if result.remaining != pendingMessages {
            pendingMessages = result.remaining
        }
    }

    /// Cancels an in-flight `--resume` CLI invocation.
    public func cancelSending() {
        if let pid = activeChildPid, pid > 1 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        if activeChildPid != nil {
            onResumeBusyChanged?(agent.pid, false)
        }
        activeChildPid = nil
        isSending = false
        isDrainingQueue = false
        pendingMessages.removeAll { item in
            if case .queued = item.state {
                baselineUserIdsByPendingId.removeValue(forKey: item.id)
                return true
            }
            if case .sending = item.state {
                baselineUserIdsByPendingId.removeValue(forKey: item.id)
                return true
            }
            return false
        }
        streamingReply = ""
    }

    /// Retries a failed outgoing message by moving it back to `.queued`.
    public func retryPendingMessage(id: String) {
        guard let idx = pendingMessages.firstIndex(where: { $0.id == id }) else { return }
        errorMessage = nil
        pendingMessages[idx].state = .queued
        drainOutgoingQueue()
    }

    /// Dismisses a failed outgoing message bubble from the drawer.
    public func dismissPendingMessage(id: String) {
        pendingMessages.removeAll { $0.id == id }
        baselineUserIdsByPendingId.removeValue(forKey: id)
    }

    /// Switches the agent's model safely WITHOUT injecting crash-prone `/model` commands into background TUIs:
    /// - Background `ap-gui-*` tmux session: cleanly relaunches with `--model`/`-m` (+ `--resume <sid>`).
    /// - Headless `--resume` mode: stores override for the next turn (`--model` / `codex exec -m`).
    /// - User's own external terminal: saves override and prompts user to switch directly in their terminal window.
    public func switchModel(to rawModel: String) {
        errorMessage = nil
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed

        if let normalized {
            AgentModelCatalog.recordCustomModel(normalized, for: agent.providerId)
        }
        AgentModelOverrideStore.shared.setModel(normalized, for: agent.id)
        selectedModelOverride = normalized

        let display = AgentModelCatalog.shortDisplayName(for: normalized) ?? "預設"

        if agent.isDemo {
            if let normalized {
                detectedModel = normalized
            }
            showQuickFeedback("（Demo）已切換 Model：\(display)")
            return
        }

        // Case 1: AgentPet-managed detached background tmux session (`ap-gui-*`) -> safe relaunch with `--resume` + `--model`/`-m`!
        if case .tmux(_, let sessionName) = deliveryChannel,
           sessionName.hasPrefix("ap-gui-"),
           let cwd = agent.cwd, !cwd.isEmpty {
            let providerId = agent.providerId
            let currentSid = sessionId
            showQuickFeedback("正以 \(display) 安全重啟背景會話...")

            Task.detached(priority: .userInitiated) { [weak self] in
                let result = AgentLauncher.relaunchBackgroundTmux(
                    oldSessionName: sessionName,
                    providerId: providerId,
                    directoryPath: cwd,
                    sessionId: currentSid,
                    model: normalized
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if result.success {
                        self.showQuickFeedback("已切換至 \(display)（接續對話中）")
                        self.onBackgroundRelaunched?(cwd, providerId, normalized)
                        self.onTurnActivity?()
                    } else {
                        self.errorMessage = result.errorMessage ?? "無法以新模型重啟背景會話"
                    }
                }
            }
            return
        }

        // Case 2: External terminal (Zed / Ghostty / iTerm2 / Terminal) -> NEVER blindly inject `/model` into PTY!
        if deliveryChannel.isLiveOriginalProcess {
            errorMessage = "為避免背景進程崩潰，不在外部終端直接注入 /model；請點右上角「跳轉」至原視窗切換，或由「+ 新增 Agent」指定 Model 啟動。"
            return
        }

        // Case 3: Headless `--resume` fallback -> applies automatically on the next prompt!
        showQuickFeedback(normalized == nil ? "下次續聊使用 CLI 預設" : "下次續聊使用 \(display)")
    }

    /// Sends a quick confirmation/interrupt key (`Enter`, `y`, `n`, `Esc`) directly to the live terminal.
    public func sendQuickKey(_ key: QuickTerminalKey) {
        errorMessage = nil
        if agent.isDemo {
            showQuickFeedback("已送出「\(key.label)」")
            return
        }

        let channel = deliveryChannel
        guard channel.supportsQuickKeys else {
            errorMessage = "僅支援在 tmux / iTerm2 / Terminal 即時模式使用快捷鍵"
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            let err = TerminalInputInjector.sendQuickKey(key, via: channel)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let err {
                    self.errorMessage = err
                } else {
                    self.fastRefreshUntil = Date().addingTimeInterval(15)
                    self.showQuickFeedback("已送出「\(key.label)」")
                    self.refreshHistory()
                    self.onTurnActivity?()
                }
            }
        }
    }

    /// Enqueues a user message into the strict FIFO send queue so rapid inputs never collide, vanish, or overwrite.
    /// Automatically intercepts interactive TUI slash commands (`/model`, `/config`, `/mcp`, etc.) before they can crash background PTYs.
    public func sendMessage(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        errorMessage = nil

        // Guard against interactive TUI slash commands that crash or lock up detached background PTYs.
        switch SlashCommandGuard.evaluate(prompt) {
        case .routeToModelSwitch(let targetModel):
            if let targetModel, !targetModel.isEmpty {
                switchModel(to: targetModel)
            } else {
                errorMessage = "為避免背景進程崩潰，請直接點上方「Model」選單切換模型，不要直接送出 /model。"
            }
            return

        case .blockInteractiveTUI(let cmd):
            errorMessage = "「\(cmd)」屬於終端互動選單指令，送入背景進程容易導致崩潰或無反應；請點右上角「跳轉」至終端機操作。"
            return

        case .allow:
            break
        }

        if agent.isDemo {
            pendingMessages.append(PendingOutgoingMessage(text: prompt, state: .queued))
            drainOutgoingQueue()
            return
        }

        pendingMessages.append(PendingOutgoingMessage(text: prompt, state: .queued))
        drainOutgoingQueue()
    }

    // MARK: - Strict Serial FIFO Delivery Queue

    private func drainOutgoingQueue() {
        guard !isDrainingQueue else { return }
        guard let nextIdx = pendingMessages.firstIndex(where: { $0.state == .queued }) else { return }

        isDrainingQueue = true
        let item = pendingMessages[nextIdx]
        baselineUserIdsByPendingId[item.id] = Set(messages.filter { $0.role == .user }.map(\.id))
        pendingMessages[nextIdx].state = .sending
        syncReplyingState()

        if agent.isDemo {
            isSending = true
            streamingReply = ""
            syncReplyingState()
            runDemoReply(for: item)
            return
        }

        if deliveryChannel.isLiveOriginalProcess {
            let channel = deliveryChannel
            fastRefreshUntil = Date().addingTimeInterval(30)
            assistantCountAtLastDelivery = messages.filter { $0.role == .assistant }.count
            lastDeliveredAt = Date()
            syncReplyingState()

            Task.detached(priority: .userInitiated) { [weak self] in
                let err = TerminalInputInjector.sendText(item.text, via: channel)
                // Give the TUI a clean inter-message breathing gap before draining the next queued message.
                if err == nil {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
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
                            // Reconcile immediately against already-loaded messages so there is zero duplicate frame.
                            self.reconcileSentPendingMessages(with: self.messages)
                        }
                        self.lastDeliveredAt = now
                        self.showQuickFeedback("已送進原視窗")
                        self.refreshHistory()
                        self.onTurnActivity?()
                    }
                    self.syncReplyingState()
                    self.drainOutgoingQueue()
                }
            }
            return
        }

        // Fallback path: headless `--resume` processed one-by-one from the FIFO queue.
        sendViaHeadlessResume(item: item)
    }

    private func sendViaHeadlessResume(item: PendingOutgoingMessage) {
        let prompt = item.text
        isSending = true
        streamingReply = ""
        syncReplyingState()

        let targetAgentPid = agent.pid
        let providerId = agent.providerId
        let currentSessionId = sessionId
        let modelOverride = selectedModelOverride
        let cwd = agent.cwd
        let spec = AgentResumeCommandBuilder.build(
            providerId: providerId,
            sessionId: currentSessionId,
            prompt: prompt,
            model: modelOverride
        )

        onResumeBusyChanged?(targetAgentPid, true)

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let executableURL = AgentResumeCommandBuilder.resolveExecutableURL(named: spec.executableName) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isSending = false
                    self.isDrainingQueue = false
                    let msg = "找不到 `\(spec.executableName)` 指令，請確認已安裝於 PATH 中。"
                    if let idx = self.pendingMessages.firstIndex(where: { $0.id == item.id }) {
                        self.pendingMessages[idx].state = .failed(msg)
                    }
                    self.onResumeBusyChanged?(targetAgentPid, false)
                    self.errorMessage = msg
                }
                return
            }

            let process = Process()
            process.executableURL = executableURL
            process.arguments = spec.arguments
            if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
                process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            }

            // Ensure Homebrew / local bin paths are visible to child tools invoked by the CLI.
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin"]
            let currentPath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = (extraPaths + [currentPath]).joined(separator: ":")
            process.environment = env

            // Close stdin immediately so headless `-p` mode never waits for EOF.
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutAcc = LockedDataBuffer()
            let stderrAcc = LockedDataBuffer()

            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                stdoutAcc.append(chunk)
                let latestText = stdoutAcc.stringValue()
                Task { @MainActor [weak self] in
                    self?.streamingReply = latestText
                }
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                stderrAcc.append(chunk)
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.activeChildPid = nil
                    self.isSending = false
                    self.isDrainingQueue = false
                    let msg = "無法啟動 `\(spec.executableName)`：\(error.localizedDescription)"
                    if let idx = self.pendingMessages.firstIndex(where: { $0.id == item.id }) {
                        self.pendingMessages[idx].state = .failed(msg)
                    }
                    self.onResumeBusyChanged?(targetAgentPid, false)
                    self.errorMessage = msg
                }
                return
            }

            let childPid = process.processIdentifier
            await MainActor.run { [weak self] in
                self?.activeChildPid = childPid
                self?.onTurnActivity?()
            }

            process.waitUntilExit()
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let exitCode = process.terminationStatus
            let finalOut = stdoutAcc.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)
            let finalErr = stderrAcc.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.activeChildPid = nil
                self.isSending = false
                self.isDrainingQueue = false
                self.onResumeBusyChanged?(targetAgentPid, false)

                if exitCode != 0 && finalOut.isEmpty {
                    let msg = finalErr.isEmpty
                        ? "`\(spec.executableName)` 結束碼 \(exitCode)"
                        : finalErr
                    self.errorMessage = msg
                    if let idx = self.pendingMessages.firstIndex(where: { $0.id == item.id }) {
                        self.pendingMessages[idx].state = .failed(msg)
                    }
                    self.streamingReply = ""
                } else {
                    let baseline = self.baselineUserIdsByPendingId.removeValue(forKey: item.id) ?? []
                    self.pendingMessages.removeAll { $0.id == item.id }
                    if !finalOut.isEmpty {
                        let normalizedPrompt = Self.normalizedMatchText(prompt)
                        let alreadyOnDisk = self.messages.contains { msg in
                            msg.role == .user
                                && !baseline.contains(msg.id)
                                && Self.normalizedMatchText(msg.text).contains(normalizedPrompt)
                        }
                        if !alreadyOnDisk {
                            self.messages.append(ChatMessage(role: .user, text: prompt, timestamp: Date()))
                        }
                        self.messages.append(ChatMessage(role: .assistant, text: finalOut, timestamp: Date()))
                    }
                    self.streamingReply = ""
                }

                self.syncReplyingState()
                self.refreshHistory()
                self.onTurnActivity?()
                self.drainOutgoingQueue()
            }
        }
    }

    private func showQuickFeedback(_ text: String) {
        quickActionFeedback = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if self?.quickActionFeedback == text {
                self?.quickActionFeedback = nil
            }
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
            self.messages = self.demoMessages
            self.streamingReply = ""
            self.isSending = false
            self.isDrainingQueue = false
            self.syncReplyingState()
            self.drainOutgoingQueue()
        }
    }
}
