import Foundation

public struct TmuxPaneInfo: Equatable, Hashable, Sendable {
    public let sessionName: String
    public let paneId: String
    public let panePid: Int32
    public let paneTty: String

    public init(sessionName: String, paneId: String, panePid: Int32, paneTty: String) {
        self.sessionName = sessionName; self.paneId = paneId; self.panePid = panePid; self.paneTty = paneTty
    }
}

public enum ChatDeliveryChannel: Equatable, Hashable, Sendable {
    case tmux(paneId: String, sessionName: String)
    case iTerm2(tty: String)
    case appleTerminal(tty: String)
    case resumeFallback

    public var isLiveOriginalProcess: Bool { self != .resumeFallback }
    public var supportsQuickKeys: Bool { self != .resumeFallback }

    public var badgeLabel: String {
        switch self {
        case .tmux(let paneId, _): return "tmux \(paneId) · 即時同步原視窗"
        case .iTerm2(let tty): return "iTerm2 \(URL(fileURLWithPath: tty).lastPathComponent) · 即時同步原視窗"
        case .appleTerminal(let tty): return "Terminal \(URL(fileURLWithPath: tty).lastPathComponent) · 即時同步原視窗"
        case .resumeFallback: return "--resume 背景續聊"
        }
    }
}

public enum QuickTerminalKey: String, CaseIterable, Sendable {
    case confirmEnter, yes, no, escape

    public var label: String {
        switch self {
        case .confirmEnter: return "✓ 同意 (Enter)"
        case .yes: return "y"
        case .no: return "n"
        case .escape: return "Esc 中斷"
        }
    }
}

public struct LivePaneActivity: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case unknown
        case working(detail: String)
        case waitingApproval(detail: String)
        case idlePrompt
    }

    public let kind: Kind
    public let capturedAt: Date

    public init(kind: Kind, capturedAt: Date = Date()) {
        self.kind = kind; self.capturedAt = capturedAt
    }

    public var isBusy: Bool { if case .working = kind { return true }; return false }
    public var isWaitingApproval: Bool { if case .waitingApproval = kind { return true }; return false }
    public var detailText: String? {
        switch kind {
        case .working(let d), .waitingApproval(let d): return d.isEmpty ? nil : d
        case .unknown, .idlePrompt: return nil
        }
    }
}

/// Resolves the live terminal channel (`tmux` -> `iTerm2` -> `Terminal.app` -> `--resume`)
/// and injects text or quick keys safely into the running CLI process.
public enum TerminalInputInjector {
    private static let injectionLock = NSLock()

    public static func detectChannel(for agentPid: Int32) -> ChatDeliveryChannel {
        let table = ProcessTreeResolver.captureTable()
        let agentTty = resolveTty(for: agentPid)

        if let tmuxURL = ShellRunner.resolveExecutable(named: "tmux"),
           let out = runTmuxOutput(tmuxURL, args: ["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_tty}"]),
           let matched = matchTmuxPane(for: agentPid, agentTty: agentTty, panes: parseTmuxPanes(output: out), table: table) {
            return .tmux(paneId: matched.paneId, sessionName: matched.sessionName)
        }

        if let tty = agentTty, !tty.isEmpty {
            for node in ProcessTreeResolver.ancestors(of: agentPid, in: table) {
                let c = node.comm.lowercased(), a = node.args.lowercased()
                if c.contains("iterm") || a.contains("iterm.app") { return .iTerm2(tty: tty) }
                if c.contains("terminal.app") || a.contains("terminal.app") { return .appleTerminal(tty: tty) }
            }
        }
        return .resumeFallback
    }

    public static func sendText(_ text: String, via channel: ChatDeliveryChannel) -> String? {
        injectionLock.lock(); defer { injectionLock.unlock() }
        switch channel {
        case .tmux(let paneId, _): return sendTextToTmux(paneId: paneId, text: text)
        case .iTerm2(let tty): return sendToITerm2(tty: tty, text: text)
        case .appleTerminal(let tty): return sendToAppleTerminal(tty: tty, text: text)
        case .resumeFallback: return "目前為 --resume 模式"
        }
    }

    public static func sendQuickKey(_ key: QuickTerminalKey, via channel: ChatDeliveryChannel) -> String? {
        injectionLock.lock(); defer { injectionLock.unlock() }
        switch channel {
        case .tmux(let paneId, _): return sendQuickKeyToTmux(paneId: paneId, key: key)
        case .iTerm2(let tty):
            switch key {
            case .confirmEnter: return sendToITerm2(tty: tty, text: "")
            case .yes: return sendToITerm2(tty: tty, text: "y")
            case .no: return sendToITerm2(tty: tty, text: "n")
            case .escape: return sendToITerm2(tty: tty, text: nil, rawEscape: true)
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

    public static func killTmuxSession(named sessionName: String) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return "找不到 tmux 指令" }
        return runTmux(tmuxURL, args: ["kill-session", "-t", sessionName])
    }

    public static func inspectLivePaneActivity(via channel: ChatDeliveryChannel, now: Date = Date()) -> LivePaneActivity {
        guard case .tmux(let paneId, _) = channel,
              let tmuxURL = ShellRunner.resolveExecutable(named: "tmux"),
              let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) else {
            return LivePaneActivity(kind: .unknown, capturedAt: now)
        }
        return parsePaneActivity(paneTail: visible, now: now)
    }

    // MARK: - Pane Activity & Approval Menu Analysis (Unit-Testable)

    public static func parsePaneActivity(paneTail: String, now: Date = Date()) -> LivePaneActivity {
        let nonEmpty = paneTail.split(whereSeparator: \.isNewline).map { normalizePaneLine(String($0)) }.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return LivePaneActivity(kind: .unknown, capturedAt: now) }

        let approvalLower = nonEmpty.suffix(16).joined(separator: "\n").lowercased()
        let recentLines = Array(nonEmpty.suffix(10))
        let recentLower = recentLines.joined(separator: "\n").lowercased()

        let trustPhrases = [
            "do you trust", "trust this folder", "trust this directory", "trust and continue",
            "quick safety check", "is this a project you created or one you trust",
            "yes, i trust this folder", "trust the contents of this directory"
        ]
        if trustPhrases.contains(where: { approvalLower.contains($0) })
            || (approvalLower.contains("no, exit") && approvalLower.contains("enter to confirm")) {
            return LivePaneActivity(kind: .waitingApproval(detail: "等待信任資料夾確認（點下方「✓ 同意」將自動選擇信任）"), capturedAt: now)
        }

        let permissionPhrases = [
            "do you want to proceed", "yes, allow once", "allow for this session",
            "approve this command", "would you like to run the following command", "press enter to confirm"
        ]
        if permissionPhrases.contains(where: { approvalLower.contains($0) }) {
            return LivePaneActivity(kind: .waitingApproval(detail: "等待權限確認（點下方「✓ 同意」或 y / n）"), capturedAt: now)
        }

        let hasInterruptHint = ["esc to interrupt", "ctrl+c to interrupt", "esc to cancel"].contains { recentLower.contains($0) }
        let brailleSpinners: Set<Character> = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        let activeGlyphs = brailleSpinners.union(["✶", "✻", "✽", "✢", "✳", "✹", "◐", "◓", "◑", "◒", "•", "·"])
        let busyKeywords = [
            "thinking", "working", "pondering", "running", "reading", "searching",
            "editing", "writing", "planning", "analyzing", "compacting", "reasoning",
            "synthesizing", "fetching", "executing", "generating", "brewing", "crunching"
        ]

        if hasInterruptHint {
            for line in recentLines.reversed() {
                let lower = line.lowercased()
                let isBusyLine = line.first.map { activeGlyphs.contains($0) } == true
                    || busyKeywords.contains { lower.contains($0) }
                    || ((lower.contains("esc to interrupt") || lower.contains("ctrl+c to interrupt")) && line.count > 18)
                if isBusyLine {
                    let cleaned = cleanActivityLine(line)
                    return LivePaneActivity(kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned), capturedAt: now)
                }
            }
            return LivePaneActivity(kind: .working(detail: "正在思考與回覆中..."), capturedAt: now)
        }

        for line in recentLines.suffix(4) {
            if line == "❯" || line == "›" || line == ">" || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                return LivePaneActivity(kind: .idlePrompt, capturedAt: now)
            }
        }

        for line in recentLines.suffix(3).reversed() {
            if let first = line.first, brailleSpinners.contains(first) {
                let cleaned = cleanActivityLine(line)
                return LivePaneActivity(kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned), capturedAt: now)
            }
        }
        return LivePaneActivity(kind: .unknown, capturedAt: now)
    }

    public static func isTextStillUnsubmitted(sentText: String, paneTail: String) -> Bool {
        let trimmed = sentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let probe = String(trimmed.suffix(min(24, trimmed.count)))
        let nonEmpty = paneTail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return nonEmpty.suffix(4).contains { line in
            (line.hasPrefix("❯") || line.hasPrefix("›") || line.hasPrefix(">")) && line.contains(probe)
        }
    }

    public struct ApprovalMenuAnalysis: Equatable, Sendable {
        public let hasMenu: Bool
        public let selectedIsPositive: Bool
        public let selectedIsNegative: Bool
        public let moveKeys: [String]
    }

    public static func analyzeApprovalMenu(paneTail: String) -> ApprovalMenuAnalysis {
        struct MenuOption { let isSelected, isPositive, isNegative: Bool }

        let lines = paneTail.split(whereSeparator: \.isNewline).map { normalizePaneLine(String($0)) }.filter { !$0.isEmpty }
        let cursorGlyphs: Set<Character> = ["❯", "›", "▸", "▶", "→", "➜", ">", "●", "◉"]
        let frameChars = CharacterSet(charactersIn: "─━═╭╮╰╯├┤┬┴┼┌┐└┘-_=")
        let footerHints = ["enter to confirm", "esc to cancel", "to navigate", "arrow keys", "for shortcuts", "esc to interrupt", "ctrl+c to"]
        var options: [MenuOption] = []

        for line in lines.suffix(16) {
            if !line.unicodeScalars.contains(where: { !frameChars.contains($0) && !CharacterSet.whitespaces.contains($0) }) { continue }
            let rawLower = line.lowercased()
            if footerHints.contains(where: { rawLower.contains($0) }) { continue }

            var working = line
            var isSelected = false
            if let first = working.first, cursorGlyphs.contains(first) {
                isSelected = true
                working = String(working.dropFirst()).trimmingCharacters(in: .whitespaces)
            }

            var hasNumberPrefix = false
            if let first = working.first, first.isNumber, let sep = working.dropFirst().first, sep == "." || sep == ")" {
                hasNumberPrefix = true
                working = String(working.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !working.isEmpty else { continue }

            let lower = working.lowercased()
            let negPrefixes = ["no,", "no ", "no.", "exit ", "exit,", "quit ", "quit,", "deny", "cancel", "reject", "decline"]
            let looksNegative = ["no", "exit", "quit"].contains(lower)
                || negPrefixes.contains { lower.hasPrefix($0) }
                || ["no, exit", "no, quit", "don't trust", "do not trust"].contains { lower.contains($0) }

            let posPrefixes = ["yes,", "yes ", "yes.", "trust", "proceed", "allow", "continue", "approve"]
            let looksPositive = !looksNegative && !lower.contains("?") && (
                lower == "yes" || posPrefixes.contains { lower.hasPrefix($0) } || lower.contains("i trust")
            )

            let standaloneOption = !lower.contains("?") && !lower.hasSuffix(":") && working.count <= 64 && (looksPositive || looksNegative)
            if hasNumberPrefix || (isSelected && (looksPositive || looksNegative)) || standaloneOption {
                options.append(MenuOption(isSelected: isSelected, isPositive: looksPositive, isNegative: looksNegative))
            }
        }

        if let selectedIdx = options.firstIndex(where: \.isSelected) {
            let selected = options[selectedIdx]
            if selected.isPositive {
                return ApprovalMenuAnalysis(hasMenu: true, selectedIsPositive: true, selectedIsNegative: false, moveKeys: [])
            }
            if let positiveIdx = options.firstIndex(where: \.isPositive) {
                let delta = positiveIdx - selectedIdx
                let moves = Array(repeating: delta > 0 ? "Down" : "Up", count: abs(delta))
                return ApprovalMenuAnalysis(hasMenu: true, selectedIsPositive: false, selectedIsNegative: selected.isNegative, moveKeys: moves)
            }
            if selected.isNegative {
                return ApprovalMenuAnalysis(hasMenu: true, selectedIsPositive: false, selectedIsNegative: true, moveKeys: [selectedIdx == 0 ? "Down" : "Up"])
            }
        }
        return ApprovalMenuAnalysis(hasMenu: !options.isEmpty, selectedIsPositive: false, selectedIsNegative: false, moveKeys: [])
    }

    public static func planApprovalKeystrokes(paneTail: String) -> [String] {
        analyzeApprovalMenu(paneTail: paneTail).moveKeys + ["C-m"]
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
        if let direct = panes.first(where: { $0.panePid == agentPid }) { return direct }
        let ancestorPids = Set(ProcessTreeResolver.ancestors(of: agentPid, in: table).map(\.pid))
        if let viaAncestor = panes.first(where: { ancestorPids.contains($0.panePid) }) { return viaAncestor }
        if let agentTty, !agentTty.isEmpty {
            let norm = normalizeTty(agentTty)
            return panes.first { normalizeTty($0.paneTty) == norm }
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

    private static func captureTmuxPaneVisible(tmuxURL: URL, paneId: String) -> String? {
        runTmuxOutput(tmuxURL, args: ["capture-pane", "-t", paneId, "-p"])
    }

    private static func normalizePaneLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let borders: Set<Character> = ["│", "┃", "║", "┆", "┇", "┊", "┋", "|"]
        while let first = text.first, borders.contains(first) { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
        while let last = text.last, borders.contains(last) { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        return text
    }

    private static func cleanActivityLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏✶✻✽✢✳✹◐◓◑◒•· ")
        while let first = text.unicodeScalars.first, trimChars.contains(first) { text.unicodeScalars.removeFirst() }
        return text.count > 52 ? String(text.prefix(52)) + "…" : text
    }

    private static func sendTextToTmux(paneId: String, text: String) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return "找不到 tmux 指令" }
        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else { return "目標終端機進程已結束，訊息未送出" }

        if let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId),
           parsePaneActivity(paneTail: visible).isWaitingApproval {
            return "終端正等待「信任資料夾／權限確認」，請先點「✓ 同意」再送出訊息"
        }

        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        let isSlash = singleLine.trimmingCharacters(in: .whitespaces).hasPrefix("/")

        if isSlash {
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) { return err }
        } else {
            let buf = "ap-\(UUID().uuidString.prefix(8))"
            let pasted = runTmux(tmuxURL, args: ["load-buffer", "-b", buf, "-"], stdinData: Data(singleLine.utf8))
                ?? runTmux(tmuxURL, args: ["paste-buffer", "-d", "-p", "-b", buf, "-t", paneId])
            if pasted != nil, let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
                return err
            }
        }

        Thread.sleep(forTimeInterval: (singleLine.count > 180 || isSlash) ? 0.34 : 0.25)
        if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"]) { return err }

        Thread.sleep(forTimeInterval: 0.22)
        if let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId),
           isTextStillUnsubmitted(sentText: singleLine, paneTail: visible) {
            _ = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
            Thread.sleep(forTimeInterval: 0.20)
        }
        return nil
    }

    private static func confirmApprovalInTmux(tmuxURL: URL, paneId: String) -> String? {
        let initial = analyzeApprovalMenu(paneTail: captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? "")

        if !initial.moveKeys.isEmpty {
            for (idx, navKey) in initial.moveKeys.enumerated() {
                if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, navKey]) { return err }
                if idx + 1 < initial.moveKeys.count { Thread.sleep(forTimeInterval: 0.14) }
            }
            Thread.sleep(forTimeInterval: 0.22)

            var current = analyzeApprovalMenu(paneTail: captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? "")
            if current.selectedIsNegative {
                let triedDown = initial.moveKeys.first == "Down"
                let fallbacks: [[String]] = triedDown
                    ? [["send-keys", "-t", paneId, "Down"], ["send-keys", "-t", paneId, "Up"], ["send-keys", "-t", paneId, "-l", "j"], ["send-keys", "-t", paneId, "Tab"]]
                    : [["send-keys", "-t", paneId, "Up"], ["send-keys", "-t", paneId, "Down"], ["send-keys", "-t", paneId, "-l", "k"], ["send-keys", "-t", paneId, "Tab"]]
                for args in fallbacks {
                    _ = runTmux(tmuxURL, args: args)
                    Thread.sleep(forTimeInterval: 0.20)
                    current = analyzeApprovalMenu(paneTail: captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? "")
                    if current.selectedIsPositive || !current.selectedIsNegative { break }
                }
            }
            if current.selectedIsNegative {
                return "安全攔截：游標仍停留在「No, exit」，未送出 Enter 以免關閉進程；請點右上角「跳轉」手動確認。"
            }
        } else if initial.selectedIsNegative {
            return "安全攔截：游標目前在取消／退出選項上，未送出 Enter；請點右上角「跳轉」手動確認。"
        }
        return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
    }

    private static func sendQuickKeyToTmux(paneId: String, key: QuickTerminalKey) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return "找不到 tmux 指令" }
        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else { return "目標終端機進程已結束" }

        switch key {
        case .confirmEnter:
            return confirmApprovalInTmux(tmuxURL: tmuxURL, paneId: paneId)
        case .yes:
            let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? ""
            if analyzeApprovalMenu(paneTail: visible).hasMenu { return confirmApprovalInTmux(tmuxURL: tmuxURL, paneId: paneId) }
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "y"]) { return err }
            Thread.sleep(forTimeInterval: 0.08)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
        case .no:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "n"]) { return err }
            Thread.sleep(forTimeInterval: 0.08)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
        case .escape:
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "Escape"])
        }
    }

    private static func sendToITerm2(tty: String, text: String?, rawEscape: Bool = false) -> String? {
        let actionLine = rawEscape ? "tell s to write text (ASCII character 27) newline NO" : "tell s to write text (item 2 of argv)"
        let script = """
        on run argv
            set targetTty to item 1 of argv
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is targetTty then
                                \(actionLine)
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "not_found"
        end run
        """
        return ShellRunner.runAppleScript(script, arguments: rawEscape ? [tty] : [tty, text ?? ""], appLabel: "iTerm2")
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
