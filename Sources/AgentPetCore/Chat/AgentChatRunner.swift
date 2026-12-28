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

/// Observable store powering the floating mini chat drawer for a selected agent.
/// Automatically prefers live injection (`tmux` -> `iTerm2` -> `Terminal.app`) so the original
/// terminal/Zed UI stays in sync, falling back seamlessly to headless CLI `--resume`.
@MainActor
public final class AgentChatSessionStore: ObservableObject {
    @Published public private(set) var agent: AgentInstance
    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var hasLoadedInitialHistory: Bool = false
    @Published public private(set) var sessionId: String?
    @Published public private(set) var detectedModel: String?
    @Published public var selectedModelOverride: String?
    @Published public private(set) var deliveryChannel: ChatDeliveryChannel = .resumeFallback
    @Published public private(set) var isSending: Bool = false
    @Published public private(set) var pendingUserPrompt: String?
    @Published public private(set) var streamingReply: String = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var quickActionFeedback: String?

    public var effectiveModel: String? {
        selectedModelOverride ?? detectedModel
    }

    public var effectiveModelDisplay: String {
        AgentModelCatalog.shortDisplayName(for: effectiveModel) ?? "預設"
    }

    public var onTurnActivity: (() -> Void)?
    public var onResumeBusyChanged: ((Int32, Bool) -> Void)?

    private var refreshTimer: Timer?
    private var fastRefreshUntil: Date = .distantPast
    private var pendingSentAt: Date = .distantPast
    private var isRefreshingHistory = false
    private var activeChildPid: Int32?
    private var demoMessages: [ChatMessage] = []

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
        startAutoRefresh()
    }

    public func updateAgent(_ updated: AgentInstance) {
        if self.agent != updated {
            self.agent = updated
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
                // Poll every 0.75s right after sending a live message, or every ~1.5s otherwise.
                if now < self.fastRefreshUntil || Int(now.timeIntervalSinceReferenceDate * 2) % 2 == 0 {
                    self.refreshHistory()
                }
            }
        }
    }

    /// Reloads the agent's local read-only transcript in the background.
    public func refreshHistory() {
        if agent.isDemo {
            if sessionId != "demo-\(agent.pid)" {
                sessionId = "demo-\(agent.pid)"
            }
            if messages != demoMessages {
                messages = demoMessages
            }
            hasLoadedInitialHistory = true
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
                if let sid = history.sessionId, !sid.isEmpty, self.sessionId != sid {
                    self.sessionId = sid
                }
                if let model = history.currentModel, !model.isEmpty, self.detectedModel != model {
                    self.detectedModel = model
                }
                if self.messages != history.messages {
                    self.messages = history.messages
                }
                if !self.hasLoadedInitialHistory {
                    self.hasLoadedInitialHistory = true
                }

                // Clear optimistic user bubble once the transcript on disk includes it (or after 20s grace).
                if let pending = self.pendingUserPrompt, !self.isSending {
                    let appearedInLog = history.messages.suffix(8).contains {
                        $0.role == .user && $0.text.contains(pending)
                    }
                    if appearedInLog || Date().timeIntervalSince(self.pendingSentAt) > 20.0 {
                        self.pendingUserPrompt = nil
                    }
                }
            }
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
        pendingUserPrompt = nil
        streamingReply = ""
    }

    /// Switches the agent's model: injects `/model <id>` directly when running in a live terminal
    /// (`tmux` / `iTerm2` / `Terminal.app`), or persists the model override for headless `--resume` turns.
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

        if deliveryChannel.isLiveOriginalProcess {
            let channel = deliveryChannel
            let cmd = AgentModelCatalog.interactiveSwitchCommand(for: agent.providerId, model: normalized)
            fastRefreshUntil = Date().addingTimeInterval(15)

            Task.detached(priority: .userInitiated) { [weak self] in
                let err = TerminalInputInjector.sendText(cmd, via: channel)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if let err {
                        self.errorMessage = err
                    } else {
                        self.showQuickFeedback("已送出 \(cmd)")
                        self.refreshHistory()
                        self.onTurnActivity?()
                    }
                }
            }
        } else {
            showQuickFeedback(normalized == nil ? "下次續聊使用 CLI 預設" : "下次續聊使用 \(display)")
        }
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

    /// Sends a user message via live injection (`tmux` / `iTerm2` / `Terminal`) when available,
    /// otherwise falls back to headless CLI `--resume`.
    public func sendMessage(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSending else { return }

        errorMessage = nil

        if agent.isDemo {
            isSending = true
            pendingUserPrompt = prompt
            streamingReply = ""
            runDemoReply(for: prompt)
            return
        }

        // Fast path: live injection directly into the original process (updates Zed / Terminal live!).
        if deliveryChannel.isLiveOriginalProcess {
            let channel = deliveryChannel
            pendingUserPrompt = prompt
            pendingSentAt = Date()
            fastRefreshUntil = Date().addingTimeInterval(25)

            Task.detached(priority: .userInitiated) { [weak self] in
                let err = TerminalInputInjector.sendText(prompt, via: channel)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if let err {
                        self.pendingUserPrompt = nil
                        self.errorMessage = err
                    } else {
                        self.showQuickFeedback("已送進原視窗")
                        self.refreshHistory()
                        self.onTurnActivity?()
                    }
                }
            }
            return
        }

        // Fallback path: headless `--resume` (hidden from dock via `-p` filter, marks original buddy working).
        sendViaHeadlessResume(prompt: prompt)
    }

    private func sendViaHeadlessResume(prompt: String) {
        isSending = true
        pendingUserPrompt = prompt
        streamingReply = ""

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
                    self.pendingUserPrompt = nil
                    self.onResumeBusyChanged?(targetAgentPid, false)
                    self.errorMessage = "找不到 `\(spec.executableName)` 指令，請確認已安裝於 PATH 中。"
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
                    self.pendingUserPrompt = nil
                    self.onResumeBusyChanged?(targetAgentPid, false)
                    self.errorMessage = "無法啟動 `\(spec.executableName)`：\(error.localizedDescription)"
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
                self.onResumeBusyChanged?(targetAgentPid, false)

                if exitCode != 0 && finalOut.isEmpty {
                    self.errorMessage = finalErr.isEmpty
                        ? "`\(spec.executableName) --resume` 結束碼 \(exitCode)"
                        : finalErr
                    self.pendingUserPrompt = nil
                    self.streamingReply = ""
                } else {
                    if !finalOut.isEmpty {
                        self.messages.append(ChatMessage(role: .user, text: prompt, timestamp: Date()))
                        self.messages.append(ChatMessage(role: .assistant, text: finalOut, timestamp: Date()))
                    }
                    self.pendingUserPrompt = nil
                    self.streamingReply = ""
                }

                self.refreshHistory()
                self.onTurnActivity?()
            }
        }
    }

    private func showQuickFeedback(_ text: String) {
        quickActionFeedback = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self?.quickActionFeedback == text {
                self?.quickActionFeedback = nil
            }
        }
    }

    private func runDemoReply(for prompt: String) {
        demoMessages.append(ChatMessage(role: .user, text: prompt, timestamp: Date()))
        messages = demoMessages
        pendingUserPrompt = nil

        Task { @MainActor [weak self] in
            let demoText = "（Demo 模擬）已透過 `tmux` 即時送進原視窗：「\(prompt)」！"
            self?.streamingReply = "思考中..."
            try? await Task.sleep(nanoseconds: 450_000_000)
            self?.streamingReply = demoText
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self else { return }
            self.demoMessages.append(ChatMessage(role: .assistant, text: demoText, timestamp: Date()))
            self.messages = self.demoMessages
            self.streamingReply = ""
            self.isSending = false
        }
    }
}
