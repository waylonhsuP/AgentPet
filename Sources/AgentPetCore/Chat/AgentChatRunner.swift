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
    public static func build(providerId: String, sessionId: String?, prompt: String) -> CommandSpec {
        let trimmedSession = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSession = trimmedSession.map { !$0.isEmpty } ?? false

        switch providerId.lowercased() {
        case "claude":
            if hasSession, let sid = trimmedSession {
                return CommandSpec(executableName: "claude", arguments: ["--resume", sid, "-p", prompt])
            } else {
                return CommandSpec(executableName: "claude", arguments: ["--continue", "-p", prompt])
            }

        case "agy":
            if hasSession, let sid = trimmedSession {
                return CommandSpec(executableName: "agy", arguments: ["--resume", sid, "-p", prompt])
            } else {
                return CommandSpec(executableName: "agy", arguments: ["-p", prompt])
            }

        default:
            if hasSession, let sid = trimmedSession {
                return CommandSpec(executableName: providerId, arguments: ["--resume", sid, "-p", prompt])
            } else {
                return CommandSpec(executableName: providerId, arguments: ["-p", prompt])
            }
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
@MainActor
public final class AgentChatSessionStore: ObservableObject {
    @Published public private(set) var agent: AgentInstance
    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var sessionId: String?
    @Published public private(set) var isSending: Bool = false
    @Published public private(set) var pendingUserPrompt: String?
    @Published public private(set) var streamingReply: String = ""
    @Published public private(set) var errorMessage: String?

    public var onTurnActivity: (() -> Void)?

    private var refreshTimer: Timer?
    private var isRefreshingHistory = false
    private var activeChildPid: Int32?
    private var demoMessages: [ChatMessage] = []

    public init(agent: AgentInstance) {
        self.agent = agent
        if agent.isDemo {
            self.demoMessages = ChatTranscriptReader.loadHistory(for: agent).messages
        }
        refreshHistory()
        startAutoRefresh()
    }

    public func updateAgent(_ updated: AgentInstance) {
        self.agent = updated
    }

    public func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        cancelSending()
    }

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHistory()
            }
        }
    }

    /// Reloads the agent's local read-only transcript in the background.
    public func refreshHistory() {
        if agent.isDemo {
            sessionId = "demo-\(agent.pid)"
            messages = demoMessages
            return
        }

        guard !isRefreshingHistory else { return }
        isRefreshingHistory = true
        let currentAgent = self.agent

        Task.detached(priority: .utility) {
            let history = ChatTranscriptReader.loadHistory(for: currentAgent, maxMessages: 45)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingHistory = false
                if let sid = history.sessionId, !sid.isEmpty {
                    self.sessionId = sid
                }
                self.messages = history.messages
            }
        }
    }

    /// Cancels an in-flight `--resume` CLI invocation.
    public func cancelSending() {
        if let pid = activeChildPid, pid > 1 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        activeChildPid = nil
        isSending = false
        pendingUserPrompt = nil
        streamingReply = ""
    }

    /// Sends a user message using headless CLI `--resume` without switching window focus.
    public func sendMessage(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSending else { return }

        errorMessage = nil
        isSending = true
        pendingUserPrompt = prompt
        streamingReply = ""

        if agent.isDemo {
            runDemoReply(for: prompt)
            return
        }

        let providerId = agent.providerId
        let currentSessionId = sessionId
        let cwd = agent.cwd
        let spec = AgentResumeCommandBuilder.build(
            providerId: providerId,
            sessionId: currentSessionId,
            prompt: prompt
        )

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let executableURL = AgentResumeCommandBuilder.resolveExecutableURL(named: spec.executableName) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isSending = false
                    self.pendingUserPrompt = nil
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

                if exitCode != 0 && finalOut.isEmpty {
                    self.errorMessage = finalErr.isEmpty
                        ? "`\(spec.executableName) --resume` 結束碼 \(exitCode)"
                        : finalErr
                    self.pendingUserPrompt = nil
                    self.streamingReply = ""
                } else {
                    // Append locally right away in case transcript flush lags by a moment, then sync from disk.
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

    private func runDemoReply(for prompt: String) {
        demoMessages.append(ChatMessage(role: .user, text: prompt, timestamp: Date()))
        messages = demoMessages
        pendingUserPrompt = nil

        Task { @MainActor [weak self] in
            let demoText = "（Demo 模擬 `--resume` 回覆）收到：「\(prompt)」！在實際執行 `claude` 或 `agy` 時，這裡會即時串流顯示回應並同步寫回專案紀錄。"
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
