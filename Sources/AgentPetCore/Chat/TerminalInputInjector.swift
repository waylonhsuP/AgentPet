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

/// Snapshot of live TUI activity parsed from a running `tmux` pane (`capture-pane`).
/// Enables instant "replying / thinking / waiting approval" feedback in the mini chat drawer
/// even before the CLI flushes new events to its on-disk JSONL log.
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
        self.kind = kind
        self.capturedAt = capturedAt
    }

    public var isBusy: Bool {
        if case .working = kind { return true }
        return false
    }

    public var isWaitingApproval: Bool {
        if case .waitingApproval = kind { return true }
        return false
    }

    public var detailText: String? {
        switch kind {
        case .working(let detail), .waitingApproval(let detail):
            return detail.isEmpty ? nil : detail
        case .unknown, .idlePrompt:
            return nil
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

    /// Serializes all TTY writes so rapid bursts of messages or quick keys never interleave bytes.
    private static let injectionLock = NSLock()

    /// Sends a chat message directly to a live channel (`tmux`, `iTerm2`, or `Terminal.app`).
    /// Returns `nil` on success, or an error description on failure.
    public static func sendText(_ text: String, via channel: ChatDeliveryChannel) -> String? {
        injectionLock.lock()
        defer { injectionLock.unlock() }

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
        injectionLock.lock()
        defer { injectionLock.unlock() }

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

    /// Terminates a detached tmux session cleanly (used when relaunching a background agent with a new model).
    public static func killTmuxSession(named sessionName: String) -> String? {
        guard let tmuxURL = resolveTmuxURL() else { return "找不到 tmux 指令" }
        return runTmux(tmuxURL, args: ["kill-session", "-t", sessionName])
    }

    /// Read-only inspection of the live `tmux` pane tail to determine whether the CLI is actively
    /// thinking/replying, waiting for an interactive approval prompt, or sitting at an idle prompt.
    public static func inspectLivePaneActivity(via channel: ChatDeliveryChannel, now: Date = Date()) -> LivePaneActivity {
        guard case .tmux(let paneId, _) = channel,
              let tmuxURL = resolveTmuxURL(),
              let tail = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) else {
            return LivePaneActivity(kind: .unknown, capturedAt: now)
        }
        return parsePaneActivity(paneTail: tail, now: now)
    }

    /// Pure heuristic parser converting the bottom lines of a `tmux` pane into `LivePaneActivity` (unit-testable).
    public static func parsePaneActivity(paneTail: String, now: Date = Date()) -> LivePaneActivity {
        let nonEmptyLines = paneTail
            .split(whereSeparator: \.isNewline)
            .map { normalizePaneLine(String($0)) }
            .filter { !$0.isEmpty }

        guard !nonEmptyLines.isEmpty else {
            return LivePaneActivity(kind: .unknown, capturedAt: now)
        }

        let approvalLines = Array(nonEmptyLines.suffix(16))
        let approvalJoinedLower = approvalLines.joined(separator: "\n").lowercased()
        let recentLines = Array(nonEmptyLines.suffix(10))
        let recentJoinedLower = recentLines.joined(separator: "\n").lowercased()

        // 1. Detect explicit blocking confirmation / trust prompts first (both legacy & v2.1.330+ Claude/Codex wordings).
        if approvalJoinedLower.contains("do you trust")
            || approvalJoinedLower.contains("trust this folder")
            || approvalJoinedLower.contains("trust this directory")
            || approvalJoinedLower.contains("trust and continue")
            || approvalJoinedLower.contains("quick safety check")
            || approvalJoinedLower.contains("is this a project you created or one you trust")
            || approvalJoinedLower.contains("yes, i trust this folder")
            || approvalJoinedLower.contains("trust the contents of this directory")
            || (approvalJoinedLower.contains("no, exit") && approvalJoinedLower.contains("enter to confirm")) {
            return LivePaneActivity(kind: .waitingApproval(detail: "等待信任資料夾確認（點下方「✓ 同意」將自動選擇信任）"), capturedAt: now)
        }
        if approvalJoinedLower.contains("do you want to proceed")
            || approvalJoinedLower.contains("yes, allow once")
            || approvalJoinedLower.contains("allow for this session")
            || approvalJoinedLower.contains("approve this command")
            || approvalJoinedLower.contains("would you like to run the following command")
            || approvalJoinedLower.contains("press enter to confirm") {
            return LivePaneActivity(kind: .waitingApproval(detail: "等待權限確認（點下方「✓ 同意」或 y / n）"), capturedAt: now)
        }

        // 2. Detect active generation / tool execution:
        //    - Claude Code & Codex CLI reliably display `esc to interrupt` / `ctrl+c to interrupt`
        //      ONLY while actively working. Completed turns leave static `✻ Baked for 12s` lines in
        //      scrollback WITHOUT `esc to interrupt`, so NEVER treat `✻`/`✽`/`✶` alone as busy!
        let hasInterruptHint = recentJoinedLower.contains("esc to interrupt")
            || recentJoinedLower.contains("ctrl+c to interrupt")
            || recentJoinedLower.contains("esc to cancel")

        let activeGlyphs: [Character] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏", "✶", "✻", "✽", "✢", "✳", "✹", "◐", "◓", "◑", "◒", "•", "·"]
        let brailleSpinners: [Character] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        let busyKeywords = [
            "thinking", "working", "pondering", "running", "reading", "searching",
            "editing", "writing", "planning", "analyzing", "compacting", "reasoning",
            "synthesizing", "fetching", "executing", "generating", "brewing", "crunching"
        ]

        if hasInterruptHint {
            for line in recentLines.reversed() {
                let lower = line.lowercased()
                let startsWithGlyph = line.first.map { activeGlyphs.contains($0) } ?? false
                let hasBusyKeyword = busyKeywords.contains { lower.contains($0) }
                let isInterruptLine = lower.contains("esc to interrupt") || lower.contains("ctrl+c to interrupt")

                if startsWithGlyph || hasBusyKeyword || (isInterruptLine && line.count > 18) {
                    let cleaned = cleanActivityLine(line)
                    return LivePaneActivity(
                        kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned),
                        capturedAt: now
                    )
                }
            }
            return LivePaneActivity(kind: .working(detail: "正在思考與回覆中..."), capturedAt: now)
        }

        // 3. Without `esc to interrupt`, check if an idle input prompt (`❯` / `›` / `>`) is present near the bottom.
        for line in recentLines.suffix(4) {
            if line == "❯" || line == "›" || line == ">"
                || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                return LivePaneActivity(kind: .idlePrompt, capturedAt: now)
            }
        }

        // 4. Fallback for CLIs using a live Braille spinner on the very bottom lines without an interrupt hint.
        for line in recentLines.suffix(3).reversed() {
            if let first = line.first, brailleSpinners.contains(first) {
                let cleaned = cleanActivityLine(line)
                return LivePaneActivity(
                    kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned),
                    capturedAt: now
                )
            }
        }

        return LivePaneActivity(kind: .unknown, capturedAt: now)
    }

    private static func cleanActivityLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏✶✻✽✢✳✹◐◓◑◒•· ")
        while let first = text.unicodeScalars.first, trimChars.contains(first) {
            text.unicodeScalars.removeFirst()
        }
        if text.count > 52 {
            text = String(text.prefix(52)) + "…"
        }
        return text
    }

    /// Pure helper checking if a captured pane tail still shows our text sitting unsubmitted at a prompt line.
    public static func isTextStillUnsubmitted(sentText: String, paneTail: String) -> Bool {
        let trimmed = sentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let probe = String(trimmed.suffix(min(24, trimmed.count)))
        let nonEmptyLines = paneTail
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in nonEmptyLines.suffix(4) {
            let isPromptLine = line.hasPrefix("❯") || line.hasPrefix("›") || line.hasPrefix(">")
            if isPromptLine && line.contains(probe) {
                return true
            }
        }
        return false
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

    private static func runTmux(_ tmuxURL: URL, args: [String], stdinData: Data? = nil) -> String? {
        let process = Process()
        process.executableURL = tmuxURL
        process.arguments = args
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr

        if let stdinData {
            let stdinPipe = Pipe()
            process.standardInput = stdinPipe
            do {
                try process.run()
                stdinPipe.fileHandleForWriting.write(stdinData)
                try? stdinPipe.fileHandleForWriting.close()
            } catch {
                return "無法執行 tmux：\(error.localizedDescription)"
            }
        } else {
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return "無法執行 tmux：\(error.localizedDescription)"
            }
        }

        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return err?.isEmpty == false ? err : "tmux 指令失敗 (exit \(process.terminationStatus))"
        }
        return nil
    }

    private static func runTmuxOutput(_ tmuxURL: URL, args: [String]) -> String? {
        let process = Process()
        process.executableURL = tmuxURL
        process.arguments = args
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private static func isTmuxPaneAlive(tmuxURL: URL, paneId: String) -> Bool {
        guard let output = runTmuxOutput(tmuxURL, args: ["display-message", "-p", "-t", paneId, "#{pane_dead}"]) else {
            return false
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
    }

    /// Captures the currently visible `tmux` pane screen (`-p`, excluding stale scrollback history).
    private static func captureTmuxPaneVisible(tmuxURL: URL, paneId: String) -> String? {
        runTmuxOutput(tmuxURL, args: ["capture-pane", "-t", paneId, "-p"])
    }

    /// Strips outer whitespace and TUI box-drawing side borders (`│`, `┃`, `║`, `|`) from a captured pane line.
    private static func normalizePaneLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let boxBorders: Set<Character> = ["│", "┃", "║", "┆", "┇", "┊", "┋", "|"]
        while let first = text.first, boxBorders.contains(first) {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespaces)
        }
        while let last = text.last, boxBorders.contains(last) {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    /// Parsed state of an interactive TUI selection menu (e.g., Claude Code workspace trust or tool approval).
    public struct ApprovalMenuAnalysis: Equatable, Sendable {
        public let hasMenu: Bool
        public let selectedIsPositive: Bool
        public let selectedIsNegative: Bool
        public let moveKeys: [String]
    }

    /// Analyzes the bottom visible lines of a TUI pane to identify selection menu options (both numbered
    /// `1. Yes` and unnumbered Claude Code v2.1.330+ `❯ No, exit / Yes, I trust this folder`, with or
    /// without box borders) and calculate the navigation keys needed to land on the positive option.
    public static func analyzeApprovalMenu(paneTail: String) -> ApprovalMenuAnalysis {
        struct MenuOption {
            let isSelected: Bool
            let isPositive: Bool
            let isNegative: Bool
        }

        let lines = paneTail
            .split(whereSeparator: \.isNewline)
            .map { normalizePaneLine(String($0)) }
            .filter { !$0.isEmpty }

        let cursorGlyphs: Set<Character> = ["❯", "›", "▸", "▶", "→", "➜", ">", "●", "◉"]
        let frameChars = CharacterSet(charactersIn: "─━═╭╮╰╯├┤┬┴┼┌┐└┘-_=")
        var options: [MenuOption] = []

        for line in lines.suffix(16) {
            // Skip purely decorative horizontal rule / box border lines.
            if !line.unicodeScalars.contains(where: { !frameChars.contains($0) && !CharacterSet.whitespaces.contains($0) }) {
                continue
            }

            let rawLower = line.lowercased()
            // Skip TUI footer/hint lines so phrases like `esc to cancel` never masquerade as options.
            if rawLower.contains("enter to confirm")
                || rawLower.contains("esc to cancel")
                || rawLower.contains("to navigate")
                || rawLower.contains("arrow keys")
                || rawLower.contains("for shortcuts")
                || rawLower.contains("esc to interrupt")
                || rawLower.contains("ctrl+c to") {
                continue
            }

            var working = line
            var isSelected = false
            if let first = working.first, cursorGlyphs.contains(first) {
                isSelected = true
                working = String(working.dropFirst()).trimmingCharacters(in: .whitespaces)
            }

            var hasNumberPrefix = false
            if let first = working.first, first.isNumber {
                let rest = working.dropFirst()
                if rest.first == "." || rest.first == ")" {
                    hasNumberPrefix = true
                    working = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
            }

            guard !working.isEmpty else { continue }

            let lower = working.lowercased()
            let looksLikeNegative = lower == "no"
                || lower.hasPrefix("no,")
                || lower.hasPrefix("no ")
                || lower.hasPrefix("no.")
                || lower == "exit"
                || lower.hasPrefix("exit ")
                || lower.hasPrefix("exit,")
                || lower == "quit"
                || lower.hasPrefix("quit ")
                || lower.hasPrefix("quit,")
                || lower.contains("no, exit")
                || lower.contains("no, quit")
                || lower.contains("don't trust")
                || lower.contains("do not trust")
                || lower.hasPrefix("deny")
                || lower.hasPrefix("cancel")
                || lower.hasPrefix("reject")
                || lower.hasPrefix("decline")

            let looksLikePositive = !looksLikeNegative && !lower.contains("?") && (
                lower == "yes"
                    || lower.hasPrefix("yes,")
                    || lower.hasPrefix("yes ")
                    || lower.hasPrefix("yes.")
                    || lower.hasPrefix("trust")
                    || lower.contains("i trust")
                    || lower.hasPrefix("proceed")
                    || lower.hasPrefix("allow")
                    || lower.hasPrefix("continue")
                    || lower.hasPrefix("approve")
            )

            let isStandaloneUnnumberedOption = !lower.contains("?")
                && !lower.hasSuffix(":")
                && working.count <= 64
                && (looksLikePositive || looksLikeNegative)

            if hasNumberPrefix || (isSelected && (looksLikePositive || looksLikeNegative)) || isStandaloneUnnumberedOption {
                options.append(MenuOption(isSelected: isSelected, isPositive: looksLikePositive, isNegative: looksLikeNegative))
            }
        }

        if let selectedIdx = options.firstIndex(where: \.isSelected) {
            let selected = options[selectedIdx]
            if selected.isPositive {
                return ApprovalMenuAnalysis(hasMenu: true, selectedIsPositive: true, selectedIsNegative: false, moveKeys: [])
            }
            if let positiveIdx = options.firstIndex(where: \.isPositive) {
                let delta = positiveIdx - selectedIdx
                let moves = delta > 0
                    ? Array(repeating: "Down", count: delta)
                    : Array(repeating: "Up", count: -delta)
                return ApprovalMenuAnalysis(
                    hasMenu: true,
                    selectedIsPositive: false,
                    selectedIsNegative: selected.isNegative,
                    moveKeys: moves
                )
            }
            if selected.isNegative {
                // Even if the alternate option wasn't parsed, NEVER press Enter on `No, exit`!
                let moves = (selectedIdx == 0) ? ["Down"] : ["Up"]
                return ApprovalMenuAnalysis(
                    hasMenu: true,
                    selectedIsPositive: false,
                    selectedIsNegative: true,
                    moveKeys: moves
                )
            }
        }

        return ApprovalMenuAnalysis(
            hasMenu: !options.isEmpty,
            selectedIsPositive: false,
            selectedIsNegative: false,
            moveKeys: []
        )
    }

    /// Pure keystroke planner for interactive approval / folder-trust prompts (unit-testable).
    /// Inspects the captured tmux pane to ensure we NEVER press Enter while the cursor sits on
    /// `No, exit` (Claude Code v2.1.330+ default on untrusted folders!). Moves Up/Down onto
    /// the `Yes` / `trust` / `proceed` / `allow` option before pressing `C-m`.
    public static func planApprovalKeystrokes(paneTail: String) -> [String] {
        let analysis = analyzeApprovalMenu(paneTail: paneTail)
        return analysis.moveKeys + ["C-m"]
    }

    private static func sendTextToTmux(paneId: String, text: String) -> String? {
        guard let tmuxURL = resolveTmuxURL() else {
            return "找不到 tmux 指令"
        }

        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else {
            return "目標終端機進程已結束，訊息未送出"
        }

        // Prevent blasting chat text into an untrusted folder safety check (where Enter would pick `No, exit`).
        if let preTail = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId),
           parsePaneActivity(paneTail: preTail).isWaitingApproval {
            return "終端正等待「信任資料夾／權限確認」，請先點「✓ 同意」再送出訊息"
        }

        // Collapse CRLF/LF into spaces so single-turn submissions never split prematurely.
        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        let isSlashCommand = singleLine.trimmingCharacters(in: .whitespaces).hasPrefix("/")

        if isSlashCommand {
            // Slash commands must arrive as literal keystrokes so the CLI parses them as commands.
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
                return err
            }
        } else {
            // Use bracketed paste (`load-buffer` + `paste-buffer -d -p`) so CJK UTF-8, long prompts,
            // and post-Esc Claude Code sessions never drop bytes (unlike raw `send-keys -l`).
            let bufferName = "ap-\(UUID().uuidString.prefix(8))"
            let payload = Data(singleLine.utf8)
            let loaded = runTmux(tmuxURL, args: ["load-buffer", "-b", bufferName, "-"], stdinData: payload)
            let pasted = loaded ?? runTmux(tmuxURL, args: ["paste-buffer", "-d", "-p", "-b", bufferName, "-t", paneId])
            if pasted != nil {
                // Fallback to literal send-keys if paste-buffer is unavailable.
                if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine]) {
                    return err
                }
            }
        }

        // Ink (Claude Code) and Ratatui (Codex) need ~250–350ms to exit paste-burst mode before accepting Enter.
        let settleSeconds: TimeInterval = (singleLine.count > 180 || isSlashCommand) ? 0.34 : 0.25
        Thread.sleep(forTimeInterval: settleSeconds)

        if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"]) {
            return err
        }

        // Verify via capture-pane that Enter wasn't swallowed by Ink's input buffer; retry once if needed.
        Thread.sleep(forTimeInterval: 0.22)
        if let tail = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId),
           isTextStillUnsubmitted(sentText: singleLine, paneTail: tail) {
            _ = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
            Thread.sleep(forTimeInterval: 0.20)
        }

        return nil
    }

    /// Safely approves an interactive TUI menu (folder trust / permission prompt) by moving the cursor
    /// onto the positive option and re-capturing the live pane to VERIFY the cursor is no longer on
    /// `No, exit` before ever sending `C-m`.
    private static func confirmApprovalInTmux(tmuxURL: URL, paneId: String) -> String? {
        let initialTail = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? ""
        let initial = analyzeApprovalMenu(paneTail: initialTail)

        if !initial.moveKeys.isEmpty {
            for (idx, navKey) in initial.moveKeys.enumerated() {
                if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, navKey]) {
                    return err
                }
                if idx + 1 < initial.moveKeys.count {
                    Thread.sleep(forTimeInterval: 0.14)
                }
            }
            Thread.sleep(forTimeInterval: 0.22)

            // Live verification: re-capture pane and confirm the cursor actually moved off `No, exit`!
            var current = analyzeApprovalMenu(paneTail: captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? "")

            if current.selectedIsNegative {
                let triedDown = (initial.moveKeys.first == "Down")
                let fallbacks: [[String]] = triedDown
                    ? [
                        ["send-keys", "-t", paneId, "Down"],
                        ["send-keys", "-t", paneId, "Up"],
                        ["send-keys", "-t", paneId, "-l", "j"],
                        ["send-keys", "-t", paneId, "Tab"]
                    ]
                    : [
                        ["send-keys", "-t", paneId, "Up"],
                        ["send-keys", "-t", paneId, "Down"],
                        ["send-keys", "-t", paneId, "-l", "k"],
                        ["send-keys", "-t", paneId, "Tab"]
                    ]

                for fallbackArgs in fallbacks {
                    _ = runTmux(tmuxURL, args: fallbackArgs)
                    Thread.sleep(forTimeInterval: 0.20)
                    current = analyzeApprovalMenu(paneTail: captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? "")
                    if current.selectedIsPositive || !current.selectedIsNegative {
                        break
                    }
                }
            }

            // Hard safety guard: NEVER press Enter while the cursor is visibly sitting on `No, exit`!
            if current.selectedIsNegative {
                return "安全攔截：游標仍停留在「No, exit」，未送出 Enter 以免關閉進程；請點右上角「跳轉」手動確認。"
            }
        } else if initial.selectedIsNegative {
            return "安全攔截：游標目前在取消／退出選項上，未送出 Enter；請點右上角「跳轉」手動確認。"
        }

        return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
    }

    private static func sendQuickKeyToTmux(paneId: String, key: QuickTerminalKey) -> String? {
        guard let tmuxURL = resolveTmuxURL() else {
            return "找不到 tmux 指令"
        }

        guard isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) else {
            return "目標終端機進程已結束"
        }

        switch key {
        case .confirmEnter:
            return confirmApprovalInTmux(tmuxURL: tmuxURL, paneId: paneId)
        case .yes:
            // If an interactive selection menu (like Claude's folder trust dialog) is active,
            // route `y` through safe cursor-verified approval instead of blindly hitting Enter on `No, exit`.
            let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) ?? ""
            if analyzeApprovalMenu(paneTail: visible).hasMenu {
                return confirmApprovalInTmux(tmuxURL: tmuxURL, paneId: paneId)
            }
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "y"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.08)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
        case .no:
            if let err = runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "n"]) {
                return err
            }
            Thread.sleep(forTimeInterval: 0.08)
            return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "C-m"])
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
