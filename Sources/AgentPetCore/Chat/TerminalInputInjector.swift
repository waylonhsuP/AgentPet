import Foundation

/// Parsed metadata for a single tmux pane from `tmux list-panes -a`.
public struct TmuxPaneInfo: Equatable, Hashable, Sendable {
    public let sessionName: String
    public let paneId: String
    public let panePid: Int32
    public let paneTty: String

    public init(sessionName: String, paneId: String, panePid: Int32, paneTty: String) {
        self.sessionName = sessionName
        self.paneId = paneId
        self.panePid = panePid
        self.paneTty = paneTty
    }
}

/// How messages from the floating mini chat drawer are delivered to a running agent.
public enum ChatDeliveryChannel: Equatable, Hashable, Sendable {
    case tmux(paneId: String, sessionName: String)
    case iTerm2(tty: String)
    case appleTerminal(tty: String)
    case resumeFallback

    /// True when input is injected straight into the original interactive CLI process
    /// so the Terminal / Zed UI updates live without spawning a separate process.
    public var isLiveOriginalProcess: Bool {
        switch self {
        case .tmux, .iTerm2, .appleTerminal:
            return true
        case .resumeFallback:
            return false
        }
    }

    /// True when special control keys (Enter, Escape, y/n) can be sent directly.
    public var supportsQuickKeys: Bool {
        switch self {
        case .tmux, .iTerm2, .appleTerminal:
            return true
        case .resumeFallback:
            return false
        }
    }

    public var badgeLabel: String {
        switch self {
        case .tmux(let paneId, _):
            return "tmux \(paneId) · 即時同步原視窗"
        case .iTerm2(let tty):
            let short = URL(fileURLWithPath: tty).lastPathComponent
            return "iTerm2 \(short) · 即時同步原視窗"
        case .appleTerminal(let tty):
            let short = URL(fileURLWithPath: tty).lastPathComponent
            return "Terminal \(short) · 即時同步原視窗"
        case .resumeFallback:
            return "--resume 背景續聊"
        }
    }
}

/// Quick interactive keystrokes for responding to CLI approval prompts from the mini chat drawer.
public enum QuickTerminalKey: String, CaseIterable, Sendable {
    case confirmEnter
    case yes
    case no
    case escape

    public var label: String {
        switch self {
        case .confirmEnter: return "✓ 同意 (Enter)"
        case .yes: return "y"
        case .no: return "n"
        case .escape: return "Esc 中斷"
        }
    }
}

/// Resolves the live terminal channel (`tmux` -> `iTerm2` -> `Terminal.app` -> `--resume` fallback)
/// and injects text or quick keys directly into the original CLI process without stealing focus.
public enum TerminalInputInjector {
    /// Detects the best delivery channel for `agentPid`.
    public static func detectChannel(for agentPid: Int32) -> ChatDeliveryChannel {
        let table = ProcessTreeResolver.captureTable()
        let agentTty = resolveTty(for: agentPid)

        // 1. Highest priority: check if this PID lives inside a `tmux` pane (works inside Zed, Ghostty, etc.).
        if let tmuxURL = resolveTmuxURL(),
           let panes = listTmuxPanes(tmuxURL: tmuxURL),
           let matched = matchTmuxPane(for: agentPid, agentTty: agentTty, panes: panes, table: table) {
            return .tmux(paneId: matched.paneId, sessionName: matched.sessionName)
        }

        // 2. Check if hosted directly by iTerm2 or Apple Terminal with a valid TTY.
        if let tty = agentTty, !tty.isEmpty {
            let ancestors = ProcessTreeResolver.ancestors(of: agentPid, in: table)
            for node in ancestors {
                let lowerComm = node.comm.lowercased()
                let lowerArgs = node.args.lowercased()
                if lowerComm.contains("iterm") || lowerArgs.contains("iterm.app") {
                    return .iTerm2(tty: tty)
                }
                if lowerComm.contains("terminal.app") || lowerArgs.contains("terminal.app") {
                    return .appleTerminal(tty: tty)
                }
            }
        }

        // 3. Fallback: headless CLI `--resume`.
        return .resumeFallback
    }

    /// Sends a chat message directly to a live channel (`tmux`, `iTerm2`, or `Terminal.app`).
    /// Returns `nil` on success, or an error description on failure.
    public static func sendText(_ text: String, via channel: ChatDeliveryChannel) -> String? {
        switch channel {
        case .tmux(let paneId, _):
            return sendTextToTmux(paneId: paneId, text: text)

        case .iTerm2(let tty):
            return sendToITerm2(tty: tty, text: text)

        case .appleTerminal(let tty):
            return sendToAppleTerminal(tty: tty, text: text)

        case .resumeFallback:
            return "目前為 --resume 模式"
        }
    }

    /// Sends a quick control key (Enter, y, n, Escape) directly to a live channel.
    public static func sendQuickKey(_ key: QuickTerminalKey, via channel: ChatDeliveryChannel) -> String? {
        switch channel {
        case .tmux(let paneId, _):
            return sendQuickKeyToTmux(paneId: paneId, key: key)

        case .iTerm2(let tty):
            switch key {
            case .confirmEnter: return sendToITerm2(tty: tty, text: "")
            case .yes: return sendToITerm2(tty: tty, text: "y")
            case .no: return sendToITerm2(tty: tty, text: "n")
            case .escape: return sendRawEscapeToITerm2(tty: tty)
            }

        case .appleTerminal(let tty):
            switch key {
            case .confirmEnter: return sendToAppleTerminal(tty: tty, text: "")
            case .yes: return sendToAppleTerminal(tty: tty, text: "y")
            case .no: return sendToAppleTerminal(tty: tty, text: "n")
            case .escape: return "Terminal.app 不支援背景送出 Esc"
            }

        case .resumeFallback:
            return "僅支援在 tmux / iTerm2 / Terminal 即時模式使用快捷鍵"
        }
    }

    // MARK: - Pure Parsers & Matchers (Unit-Testable)

    /// Parses tab-separated output from `tmux list-panes -a -F "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_tty}"`.
    public static func parseTmuxPanes(output: String) -> [TmuxPaneInfo] {
        var panes: [TmuxPaneInfo] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4, let pid = Int32(parts[2]) else { continue }
            panes.append(
                TmuxPaneInfo(
                    sessionName: parts[0],
                    paneId: parts[1],
                    panePid: pid,
                    paneTty: parts[3]
                )
            )
        }
        return panes
    }

    /// Matches `agentPid` to its owning tmux pane by direct PID, ancestor chain, or TTY.
    public static func matchTmuxPane(
        for agentPid: Int32,
        agentTty: String?,
        panes: [TmuxPaneInfo],
        table: [Int32: ProcessTreeNode]
    ) -> TmuxPaneInfo? {
        // 1. Direct match (`tmux new-session ... "command claude"`).
        if let direct = panes.first(where: { $0.panePid == agentPid }) {
            return direct
        }

        // 2. Ancestor match (`tmux` -> `zsh` (panePid) -> `claude` (agentPid)).
        let ancestorPids = Set(ProcessTreeResolver.ancestors(of: agentPid, in: table).map(\.pid))
        if let viaAncestor = panes.first(where: { ancestorPids.contains($0.panePid) }) {
            return viaAncestor
        }

        // 3. TTY match (`/dev/ttys005`).
        if let agentTty, !agentTty.isEmpty {
            let normalized = normalizeTty(agentTty)
            if let viaTty = panes.first(where: { normalizeTty($0.paneTty) == normalized }) {
                return viaTty
            }
        }

        return nil
    }

    public static func normalizeTty(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "??" || trimmed == "?" {
            return ""
        }
        if trimmed.hasPrefix("/dev/") {
            return trimmed
        }
        return "/dev/\(trimmed)"
    }

    // MARK: - Subprocess Implementations

    private static func resolveTty(for pid: Int32) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "tty=", "-p", String(pid)]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            let normalized = normalizeTty(text)
            return normalized.isEmpty ? nil : normalized
        } catch {
            return nil
        }
    }

    private static func resolveTmuxURL() -> URL? {
        AgentResumeCommandBuilder.resolveExecutableURL(named: "tmux")
    }

    private static func listTmuxPanes(tmuxURL: URL) -> [TmuxPaneInfo]? {
        let process = Process()
        process.executableURL = tmuxURL
        process.arguments = ["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_tty}"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let output = String(data: data, encoding: .utf8) else {
                return nil
            }
            return parseTmuxPanes(output: output)
        } catch {
            return nil
        }
    }

    private static func runTmux(_ tmuxURL: URL, args: [String]) -> String? {
        let process = Process()
        process.executableURL = tmuxURL
        process.arguments = args
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return err?.isEmpty == false ? err : "tmux 指令失敗 (exit \(process.terminationStatus))"
            }
            return nil
        } catch {
            return "無法執行 tmux：\(error.localizedDescription)"
        }
    }

    private static func sendTextToTmux(paneId: String, text: String) -> String? {
        guard let tmuxURL = resolveTmuxURL() else {
            return "找不到 tmux 指令"
        }

        // Send literal text first (safe for UTF-8, quotes, dashes, and key names like "Enter").
        // Replace internal newlines with spaces so interactive CLIs receive a single clean prompt.
        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
            return err
        }

        // Small pause before Enter so Ink-based TUIs (Claude Code) submit instead of inserting a newline.
        Thread.sleep(forTimeInterval: 0.05)
        return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
    }

    private static func sendQuickKeyToTmux(paneId: String, key: QuickTerminalKey) -> String? {
        guard let tmuxURL = resolveTmuxURL() else {
            return "找不到 tmux 指令"
        }

        switch key {
        case .confirmEnter:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .yes:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "y"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.04)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .no:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "n"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.04)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .escape:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Escape"])
        }
    }

    private static func sendToITerm2(tty: String, text: String) -> String? {
        let script = """
        on run argv
            set targetTty to item 1 of argv
            set msgText to item 2 of argv
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is targetTty then
                                tell s to write text msgText
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        return runAppleScript(script, arguments: [tty, text], appLabel: "iTerm2")
    }

    private static func sendRawEscapeToITerm2(tty: String) -> String? {
        let script = """
        on run argv
            set targetTty to item 1 of argv
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is targetTty then
                                tell s to write text (ASCII character 27) newline NO
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        return runAppleScript(script, arguments: [tty], appLabel: "iTerm2")
    }

    private static func sendToAppleTerminal(tty: String, text: String) -> String? {
        let script = """
        on run argv
            set targetTty to item 1 of argv
            set msgText to item 2 of argv
            tell application "Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is targetTty then
                            do script msgText in t
                            return "ok"
                        end if
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        return runAppleScript(script, arguments: [tty, text], appLabel: "Terminal")
    }

    private static func runAppleScript(_ source: String, arguments: [String], appLabel: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, "--"] + arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let out = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if process.terminationStatus != 0 {
                return err.isEmpty ? "\(appLabel) 寫入失敗（請確認已允許自動化權限）" : err
            }
            if out == "not_found" {
                return "在 \(appLabel) 找不到對應的終端分頁"
            }
            return nil
        } catch {
            return "無法執行 osascript：\(error.localizedDescription)"
        }
    }
}
