import Foundation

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

public enum ChatDeliveryChannel: Equatable, Hashable, Sendable {
    case tmux(paneId: String, sessionName: String)
    case iTerm2(tty: String)
    case appleTerminal(tty: String)
    case unavailable

    public var isAvailable: Bool { self != .unavailable }

    public var shortChannelName: String {
        switch self {
        case .tmux(let paneId, _):
            return "tmux \(paneId)"
        case .iTerm2(let tty):
            return "iTerm2 \(URL(fileURLWithPath: tty).lastPathComponent)"
        case .appleTerminal(let tty):
            return "Terminal \(URL(fileURLWithPath: tty).lastPathComponent)"
        case .unavailable:
            return "唯讀"
        }
    }

    public var badgeLabel: String {
        switch self {
        case .tmux(let paneId, _):
            return "tmux \(paneId) · 可直接輸入"
        case .iTerm2(let tty):
            return "iTerm2 \(URL(fileURLWithPath: tty).lastPathComponent) · 可直接輸入"
        case .appleTerminal(let tty):
            return "Terminal \(URL(fileURLWithPath: tty).lastPathComponent) · 可直接輸入"
        case .unavailable:
            return "外部終端 · 唯讀監控"
        }
    }
}

public enum QuickTerminalKey: String, CaseIterable, Sendable {
    case enter
    case yes
    case no
    case escape
    case ctrlC

    public var label: String {
        switch self {
        case .enter: return "Enter"
        case .yes: return "y"
        case .no: return "n"
        case .escape: return "Esc"
        case .ctrlC: return "Ctrl+C"
        }
    }

    public var helpText: String {
        switch self {
        case .enter: return "送出 Enter 鍵"
        case .yes: return "送出 y 並按 Enter"
        case .no: return "送出 n 並按 Enter"
        case .escape: return "送出 Esc 鍵"
        case .ctrlC: return "送出 Ctrl+C 中斷目前操作"
        }
    }
}

/// Thin input-injection helper for external terminal agents (`tmux` -> `iTerm2` -> `Terminal.app`).
/// Intentionally performs input delivery only (no screen scraping, VT100 emulation, or TUI parsing).
public enum TerminalInputInjector {
    private final class ChannelLockTable: @unchecked Sendable {
        static let shared = ChannelLockTable()
        private let tableLock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(for channel: ChatDeliveryChannel) -> NSLock {
            let key: String
            switch channel {
            case .tmux(let paneId, _): key = "tmux:\(paneId)"
            case .iTerm2(let tty): key = "iterm:\(tty)"
            case .appleTerminal(let tty): key = "terminal:\(tty)"
            case .unavailable: key = "unavailable"
            }
            tableLock.lock()
            defer { tableLock.unlock() }
            if let existing = locks[key] { return existing }
            let created = NSLock()
            locks[key] = created
            return created
        }
    }

    public static func detectChannel(for agentPid: Int32) -> ChatDeliveryChannel {
        let table = ProcessTreeResolver.captureTable()
        let agentTty = resolveTty(for: agentPid)

        if let tmuxURL = ShellRunner.resolveExecutable(named: "tmux"),
           let out = runTmuxOutput(
               tmuxURL,
               args: ["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_tty}"]
           ),
           let matched = matchTmuxPane(
               for: agentPid,
               agentTty: agentTty,
               panes: parseTmuxPanes(output: out),
               table: table
           ) {
            return .tmux(paneId: matched.paneId, sessionName: matched.sessionName)
        }

        if let tty = agentTty, !tty.isEmpty {
            for node in ProcessTreeResolver.ancestors(of: agentPid, in: table) {
                let c = node.comm.lowercased()
                let a = node.args.lowercased()
                if c.contains("iterm") || a.contains("iterm.app") {
                    return .iTerm2(tty: tty)
                }
                if c.contains("terminal.app") || a.contains("terminal.app") {
                    return .appleTerminal(tty: tty)
                }
            }
        }
        return .unavailable
    }

    public static func sendText(_ text: String, via channel: ChatDeliveryChannel) -> String? {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "輸入內容不可為空" }

        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock()
        defer { channelLock.unlock() }

        switch channel {
        case .tmux(let paneId, _):
            return sendTextToTmux(paneId: paneId, singleLine: singleLine)
        case .iTerm2(let tty):
            return sendToITerm2(tty: tty, text: singleLine)
        case .appleTerminal(let tty):
            return sendToAppleTerminal(tty: tty, text: singleLine)
        case .unavailable:
            return "目前外部終端不支援直接輸入，請點「跳轉」回原終端或切換為歷史接續。"
        }
    }

    public static func sendQuickKey(_ key: QuickTerminalKey, via channel: ChatDeliveryChannel) -> String? {
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock()
        defer { channelLock.unlock() }

        switch channel {
        case .tmux(let paneId, _):
            return sendQuickKeyToTmux(paneId: paneId, key: key)
        case .iTerm2(let tty):
            switch key {
            case .enter: return sendToITerm2(tty: tty, text: "")
            case .yes: return sendToITerm2(tty: tty, text: "y")
            case .no: return sendToITerm2(tty: tty, text: "n")
            case .escape: return sendToITerm2RawByte(tty: tty, asciiCode: 27)
            case .ctrlC: return sendToITerm2RawByte(tty: tty, asciiCode: 3)
            }
        case .appleTerminal(let tty):
            switch key {
            case .enter: return sendToAppleTerminal(tty: tty, text: "")
            case .yes: return sendToAppleTerminal(tty: tty, text: "y")
            case .no: return sendToAppleTerminal(tty: tty, text: "n")
            case .escape: return "Terminal.app 不支援背景送出 Esc，請跳轉回原終端操作。"
            case .ctrlC: return "Terminal.app 不支援背景送出 Ctrl+C，請跳轉回原終端操作。"
            }
        case .unavailable:
            return "目前外部終端不支援快捷鍵，請點「跳轉」回原終端操作。"
        }
    }

    // MARK: - Tmux Matching Helpers (Unit-Testable)

    public static func parseTmuxPanes(output: String) -> [TmuxPaneInfo] {
        output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let parts = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4, let pid = Int32(parts[2]) else { return nil }
            return TmuxPaneInfo(sessionName: parts[0], paneId: parts[1], panePid: pid, paneTty: parts[3])
        }
    }

    public static func matchTmuxPane(
        for agentPid: Int32,
        agentTty: String?,
        panes: [TmuxPaneInfo],
        table: [Int32: ProcessTreeNode]
    ) -> TmuxPaneInfo? {
        if let direct = panes.first(where: { $0.panePid == agentPid }) {
            return direct
        }
        let ancestorPids = Set(ProcessTreeResolver.ancestors(of: agentPid, in: table).map(\.pid))
        if let viaAncestor = panes.first(where: { ancestorPids.contains($0.panePid) }) {
            return viaAncestor
        }
        if let agentTty, !agentTty.isEmpty {
            let norm = normalizeTty(agentTty)
            if !norm.isEmpty {
                return panes.first { normalizeTty($0.paneTty) == norm }
            }
        }
        return nil
    }

    public static func normalizeTty(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "??", trimmed != "?" else { return "" }
        return trimmed.hasPrefix("/dev/") ? trimmed : "/dev/\(trimmed)"
    }

    // MARK: - Private Tmux & AppleScript Backends

    private static func resolveTty(for pid: Int32) -> String? {
        guard let out = ShellRunner.output("/bin/ps", ["-o", "tty=", "-p", "\(pid)"]) else { return nil }
        let norm = normalizeTty(out)
        return norm.isEmpty ? nil : norm
    }

    private static func runTmux(_ tmuxURL: URL, args: [String], stdinData: Data? = nil) -> String? {
        let res = ShellRunner.run(tmuxURL, arguments: args, stdinData: stdinData)
        return res.succeeded ? nil : (res.errorSummary.map { "tmux 失敗：\($0)" } ?? "tmux 指令失敗")
    }

    private static func runTmuxOutput(_ tmuxURL: URL, args: [String]) -> String? {
        let res = ShellRunner.run(tmuxURL, arguments: args)
        return res.succeeded ? res.stdout : nil
    }

    private static func isTmuxPaneAlive(tmuxURL: URL, paneId: String) -> Bool {
        runTmuxOutput(tmuxURL, args: ["display-message", "-p", "-t", paneId, "#{pane_dead}"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "0"
    }

    private static func sendTextToTmux(paneId: String, singleLine: String) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else {
            return "找不到 tmux 指令"
        }
        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else {
            return "目標 tmux pane (\(paneId)) 已結束，訊息未送出"
        }

        let isLongOrBracketed = singleLine.count > 300
        if !isLongOrBracketed {
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
                return err
            }
        } else {
            let buf = "ap-\(UUID().uuidString.prefix(8))"
            let pasted = runTmux(tmuxURL, args: ["load-buffer", "-b", buf, "-"], stdinData: Data(singleLine.utf8))
                ?? runTmux(tmuxURL, args: ["paste-buffer", "-d", "-p", "-b", buf, "-t", paneId])
            if pasted != nil {
                if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
                    return err
                }
            }
        }

        Thread.sleep(forTimeInterval: isLongOrBracketed ? 0.32 : 0.18)
        return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
    }

    private static func sendQuickKeyToTmux(paneId: String, key: QuickTerminalKey) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else {
            return "找不到 tmux 指令"
        }
        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else {
            return "目標 tmux pane (\(paneId)) 已結束"
        }

        switch key {
        case .enter:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .yes:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", "y"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.10)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .no:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", "n"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.10)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Enter"])
        case .escape:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Escape"])
        case .ctrlC:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-c"])
        }
    }

    private static func sendToITerm2(tty: String, text: String) -> String? {
        guard !text.isEmpty else {
            return sendToITerm2RawByte(tty: tty, asciiCode: 13)
        }

        let script = """
        on run argv
            set targetTty to item 1 of argv
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is targetTty then
                                tell s to write text (item 2 of argv) newline NO
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        if let err = ShellRunner.runAppleScript(script, arguments: [tty, text], appLabel: "iTerm2") {
            return err
        }
        Thread.sleep(forTimeInterval: 0.18)
        return sendToITerm2RawByte(tty: tty, asciiCode: 13)
    }

    private static func sendToITerm2RawByte(tty: String, asciiCode: Int) -> String? {
        let script = """
        on run argv
            set targetTty to item 1 of argv
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is targetTty then
                                tell s to write text (ASCII character \(asciiCode)) newline NO
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        return ShellRunner.runAppleScript(script, arguments: [tty], appLabel: "iTerm2")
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
        return ShellRunner.runAppleScript(script, arguments: [tty, text], appLabel: "Terminal")
    }
}
