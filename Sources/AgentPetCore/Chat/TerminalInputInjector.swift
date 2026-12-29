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
    case managedPTY(pid: Int32, sessionId: String)
    case tmux(paneId: String, sessionName: String)
    case iTerm2(tty: String)
    case appleTerminal(tty: String)
    case resumeFallback

    public var isLiveOriginalProcess: Bool { self != .resumeFallback }
    public var supportsQuickKeys: Bool { self != .resumeFallback }
    public var isManagedPTY: Bool { if case .managedPTY = self { return true }; return false }

    public var badgeLabel: String {
        switch self {
        case .managedPTY: return "內建終端 · 免 tmux 即時互動"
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

public struct InteractivePromptOption: Identifiable, Equatable, Sendable {
    public let id: Int
    public let number: Int?
    public let label: String
    public let description: String?
    public let isSelected: Bool
    public let isChecked: Bool?
    public let isFreeText: Bool

    public init(
        id: Int,
        number: Int? = nil,
        label: String,
        description: String? = nil,
        isSelected: Bool = false,
        isChecked: Bool? = nil,
        isFreeText: Bool = false
    ) {
        self.id = id
        self.number = number
        self.label = label
        self.description = description
        self.isSelected = isSelected
        self.isChecked = isChecked
        self.isFreeText = isFreeText
    }
}

public struct InteractivePromptSnapshot: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case question
        case permission
        case folderTrust
        case genericMenu
    }

    public let kind: Kind
    public let header: String?
    public let question: String
    public let options: [InteractivePromptOption]
    public let isMultiSelect: Bool
    public let footerHint: String?
    public let rawExcerpt: String

    public init(
        kind: Kind,
        header: String? = nil,
        question: String,
        options: [InteractivePromptOption],
        isMultiSelect: Bool = false,
        footerHint: String? = nil,
        rawExcerpt: String = ""
    ) {
        self.kind = kind
        self.header = header
        self.question = question
        self.options = options
        self.isMultiSelect = isMultiSelect
        self.footerHint = footerHint
        self.rawExcerpt = rawExcerpt
    }

    public var selectedIndex: Int? {
        options.firstIndex(where: \.isSelected)
    }

    public var summaryDetail: String {
        let firstLine = question.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clipped = firstLine.count > 44 ? String(firstLine.prefix(44)) + "…" : firstLine
        switch kind {
        case .folderTrust:
            return "等待信任資料夾確認（點下方選項或「✓ 同意」）"
        case .permission:
            return clipped.isEmpty ? "等待權限確認（點下方選項或「✓ 同意」）" : "等待權限確認：\(clipped)"
        case .question:
            return clipped.isEmpty ? "Agent 等待你選擇回答" : "Agent 提問中：\(clipped)"
        case .genericMenu:
            return clipped.isEmpty ? "等待互動選單操作" : "等待互動選擇：\(clipped)"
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
    public let interactivePrompt: InteractivePromptSnapshot?
    public let rawPaneTail: String?
    public let needsLogin: Bool

    public init(
        kind: Kind,
        capturedAt: Date = Date(),
        interactivePrompt: InteractivePromptSnapshot? = nil,
        rawPaneTail: String? = nil,
        needsLogin: Bool = false
    ) {
        self.kind = kind
        self.capturedAt = capturedAt
        self.interactivePrompt = interactivePrompt
        self.rawPaneTail = rawPaneTail
        self.needsLogin = needsLogin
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

/// Resolves the live terminal channel (`managedPTY` -> `tmux` -> `iTerm2` -> `Terminal.app` -> `--resume`)
/// and injects text or quick keys safely into the running CLI process.
public enum TerminalInputInjector {
    private final class ChannelLockTable: @unchecked Sendable {
        static let shared = ChannelLockTable()
        private let tableLock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(for channel: ChatDeliveryChannel) -> NSLock {
            let key: String
            switch channel {
            case .managedPTY(let pid, _): key = "pty:\(pid)"
            case .tmux(let paneId, _): key = "tmux:\(paneId)"
            case .iTerm2(let tty): key = "iterm:\(tty)"
            case .appleTerminal(let tty): key = "terminal:\(tty)"
            case .resumeFallback: key = "resume"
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

        if let ptySession = ManagedPTYManager.shared.sessionMatching(pid: agentPid, processTable: table) {
            return .managedPTY(pid: ptySession.pid, sessionId: ptySession.sessionId)
        }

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
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock(); defer { channelLock.unlock() }
        switch channel {
        case .managedPTY(let pid, _):
            guard let backend = makePTYBackend(pid: pid) else { return "目標內建終端進程已結束，訊息未送出" }
            return sendTextToBackend(backend, text: text)
        case .tmux(let paneId, _):
            guard let backend = makeTmuxBackend(paneId: paneId) else { return "找不到 tmux 指令" }
            return sendTextToBackend(backend, text: text)
        case .iTerm2(let tty): return sendToITerm2(tty: tty, text: text)
        case .appleTerminal(let tty): return sendToAppleTerminal(tty: tty, text: text)
        case .resumeFallback: return "目前為 --resume 模式"
        }
    }

    public static func sendQuickKey(_ key: QuickTerminalKey, via channel: ChatDeliveryChannel) -> String? {
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock(); defer { channelLock.unlock() }
        switch channel {
        case .managedPTY(let pid, _):
            guard let backend = makePTYBackend(pid: pid) else { return "目標內建終端進程已結束" }
            return sendQuickKeyToBackend(backend, key: key)
        case .tmux(let paneId, _):
            guard let backend = makeTmuxBackend(paneId: paneId) else { return "找不到 tmux 指令" }
            return sendQuickKeyToBackend(backend, key: key)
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
            return "僅支援在內建終端／外部即時終端模式使用快捷鍵"
        }
    }

    /// Selects a specific interactive prompt option by 0-based index, verifying cursor placement before pressing Enter or Space.
    public static func selectInteractiveOption(
        at targetIndex: Int,
        submit: Bool = true,
        via channel: ChatDeliveryChannel
    ) -> String? {
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock(); defer { channelLock.unlock() }
        switch channel {
        case .managedPTY(let pid, _):
            guard let backend = makePTYBackend(pid: pid) else { return "目標內建終端進程已結束" }
            return selectOptionInBackend(backend, targetIndex: targetIndex, submit: submit)
        case .tmux(let paneId, _):
            guard let backend = makeTmuxBackend(paneId: paneId) else { return "找不到 tmux 指令" }
            return selectOptionInBackend(backend, targetIndex: targetIndex, submit: submit)
        case .iTerm2(let tty):
            return sendToITerm2(tty: tty, text: "\(targetIndex + 1)")
        case .appleTerminal(let tty):
            return sendToAppleTerminal(tty: tty, text: "\(targetIndex + 1)")
        case .resumeFallback:
            return "僅支援在內建終端／外部即時終端模式操作互動選單"
        }
    }

    /// Navigates to a free-text option (e.g. "Type something." / "Other"), injects the custom reply, and submits it.
    public static func submitFreeTextOption(
        at targetIndex: Int,
        text: String,
        via channel: ChatDeliveryChannel
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "請先輸入回覆內容" }
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock(); defer { channelLock.unlock() }
        switch channel {
        case .managedPTY(let pid, _):
            guard let backend = makePTYBackend(pid: pid) else { return "目標內建終端進程已結束" }
            return submitFreeTextInBackend(backend, targetIndex: targetIndex, text: trimmed)
        case .tmux(let paneId, _):
            guard let backend = makeTmuxBackend(paneId: paneId) else { return "找不到 tmux 指令" }
            return submitFreeTextInBackend(backend, targetIndex: targetIndex, text: trimmed)
        case .iTerm2(let tty):
            return sendToITerm2(tty: tty, text: trimmed)
        case .appleTerminal(let tty):
            return sendToAppleTerminal(tty: tty, text: trimmed)
        case .resumeFallback:
            return "僅支援在內建終端／外部即時終端模式送出自訂回答"
        }
    }

    /// Submits a multi-select prompt (navigating to a Submit/Next row if present, otherwise pressing Enter).
    public static func submitInteractivePrompt(via channel: ChatDeliveryChannel) -> String? {
        let channelLock = ChannelLockTable.shared.lock(for: channel)
        channelLock.lock(); defer { channelLock.unlock() }
        switch channel {
        case .managedPTY(let pid, _):
            guard let backend = makePTYBackend(pid: pid) else { return "目標內建終端進程已結束" }
            return submitInteractivePromptInBackend(backend)
        case .tmux(let paneId, _):
            guard let backend = makeTmuxBackend(paneId: paneId) else { return "找不到 tmux 指令" }
            return submitInteractivePromptInBackend(backend)
        case .iTerm2(let tty):
            return sendToITerm2(tty: tty, text: "")
        case .appleTerminal(let tty):
            return sendToAppleTerminal(tty: tty, text: "")
        case .resumeFallback:
            return "僅支援在內建終端／外部即時終端模式操作互動選單"
        }
    }

    public static func killTmuxSession(named sessionName: String) -> String? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return "找不到 tmux 指令" }
        return runTmux(tmuxURL, args: ["kill-session", "-t", sessionName])
    }

    public static func inspectLivePaneActivity(via channel: ChatDeliveryChannel, now: Date = Date()) -> LivePaneActivity {
        switch channel {
        case .managedPTY(let pid, _):
            guard let visible = ManagedPTYManager.shared.captureVisibleScreen(for: pid) else {
                return LivePaneActivity(kind: .unknown, capturedAt: now)
            }
            return parsePaneActivity(paneTail: visible, now: now)
        case .tmux(let paneId, _):
            guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux"),
                  let visible = captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) else {
                return LivePaneActivity(kind: .unknown, capturedAt: now)
            }
            return parsePaneActivity(paneTail: visible, now: now)
        case .iTerm2, .appleTerminal, .resumeFallback:
            return LivePaneActivity(kind: .unknown, capturedAt: now)
        }
    }

    // MARK: - Pane Activity & Interactive Prompt Parsing (Unit-Testable)

    private static let trustPhrases = [
        "do you trust", "trust this folder", "trust this directory", "trust and continue",
        "quick safety check", "is this a project you created or one you trust",
        "yes, i trust this folder", "trust the contents of this directory"
    ]

    private static let permissionPhrases = [
        "do you want to proceed", "yes, allow once", "allow for this session",
        "approve this command", "would you like to run the following command",
        "press enter to confirm", "allow this action", "do you want to make this edit",
        "do you want to create", "do you want to run"
    ]

    public static func parseInteractivePrompt(paneTail: String) -> InteractivePromptSnapshot? {
        let rawLines = paneTail.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        }
        var endIdx = rawLines.count
        while endIdx > 0 && rawLines[endIdx - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            endIdx -= 1
        }
        guard endIdx > 0 else { return nil }

        let windowStart = max(0, endIdx - 38)
        let windowLines = Array(rawLines[windowStart..<endIdx])
        let strippedLines = windowLines.map(stripBoxBordersPreservingIndent)
        let trimmedLines = strippedLines.map { $0.trimmingCharacters(in: .whitespaces) }

        let nonEmptyPairs = trimmedLines.enumerated().filter { !$0.element.isEmpty }
        guard !nonEmptyPairs.isEmpty else { return nil }

        let bottomLower = nonEmptyPairs.suffix(18).map(\.element).joined(separator: "\n").lowercased()
        let veryBottomLower = nonEmptyPairs.suffix(6).map(\.element).joined(separator: "\n").lowercased()

        let hasTrustPhrase = trustPhrases.contains(where: { bottomLower.contains($0) })
            || (bottomLower.contains("no, exit") && bottomLower.contains("enter to confirm"))
        let hasPermissionPhrase = permissionPhrases.contains(where: { bottomLower.contains($0) })

        let permanentStatusBarMarkers = [
            "shift+tab", "accept edits on", "bypass permissions on",
            "plan mode on", "auto-accept", "for shortcuts"
        ]
        let modalOverlayFooterKeywords = [
            "esc to close", "esc to exit", "press esc", "tab to cycle", "tab to switch", "←/→ to switch"
        ]
        let footerKeywords = [
            "enter to select", "enter to confirm", "enter to submit", "space to toggle",
            "to navigate", "arrow keys", "esc to cancel", "tab to amend",
            "press enter to confirm", "ctrl+e to explain"
        ] + modalOverlayFooterKeywords
        let hasInterruptHint = veryBottomLower.contains("esc to interrupt") || veryBottomLower.contains("ctrl+c to interrupt")

        // Identify horizontal frame/divider lines and footer hint line near bottom.
        var dividerIndices = Set<Int>()
        for (i, trimmed) in trimmedLines.enumerated() where !trimmed.isEmpty && isFrameOnlyLine(trimmed) {
            dividerIndices.insert(i)
        }

        var footerIdx: Int?
        var footerHint: String?
        for pair in nonEmptyPairs.suffix(6).reversed() {
            if dividerIndices.contains(pair.offset) { continue }
            let lower = pair.element.lowercased()
            // Never treat Claude Code's permanent idle status bar (e.g. `⏵⏵ accept edits on (shift+tab to cycle)`)
            // as a modal overlay footer.
            if permanentStatusBarMarkers.contains(where: { lower.contains($0) }) { continue }
            if footerKeywords.contains(where: { lower.contains($0) }) {
                footerIdx = pair.offset
                footerHint = pair.element
                break
            }
        }

        let nonFrameTailPairs = Array(nonEmptyPairs.filter { !dividerIndices.contains($0.offset) }.suffix(4))
        let nonFrameTail = nonFrameTailPairs.map(\.element)
        let hasIdleStatusBar = nonFrameTail.contains { line in
            let lower = line.lowercased()
            return permanentStatusBarMarkers.contains(where: { lower.contains($0) })
        }
        let hasIdleComposer = nonFrameTailPairs.contains { pair in
            let line = pair.element
            if line == "❯" || line == "›" || line == ">" { return true }
            guard line.hasPrefix("❯ ") || line.hasPrefix("› ") else { return false }
            let afterPrompt = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard !afterPrompt.isEmpty else { return true }
            // Do not confuse an active menu cursor row (`❯ 1. Yes`, `❯ [x] ...`, `❯ No, exit`) with an idle composer.
            if parseNumberPrefix(afterPrompt) != nil || parseCheckboxPrefix(afterPrompt) != nil { return false }
            let lowerAfter = afterPrompt.lowercased()
            let approvalStarters = [
                "yes", "no", "trust", "exit", "quit", "allow", "deny", "proceed", "cancel",
                "submit", "next", "back", "skip", "other", "type something", "chat about this",
                "confirm", "decline", "reject", "approve", "continue", "keep", "discard"
            ]
            if approvalStarters.contains(where: { kw in
                lowerAfter == kw || lowerAfter.hasPrefix(kw + " ") || lowerAfter.hasPrefix(kw + ",") || lowerAfter.hasPrefix(kw + ".")
            }) {
                return false
            }
            let borderedByDivider = dividerIndices.contains(pair.offset - 1) || dividerIndices.contains(pair.offset + 1)
            return borderedByDivider || hasIdleStatusBar
        }

        // If the bottom of the screen is actively working (`esc to interrupt`) or back at the idle composer / status bar
        // without a genuine live modal footer, any older prompt or numbered assistant reply above is NOT an active menu.
        if (hasInterruptHint || hasIdleComposer || hasIdleStatusBar) && footerHint == nil {
            return nil
        }

        // Parse candidate option lines above the footer (or in the bottom region).
        let optionScanEnd = footerIdx ?? strippedLines.count
        let optionScanStart = max(0, optionScanEnd - 24)
        let parsedOptions = extractOptions(
            strippedLines: strippedLines,
            trimmedLines: trimmedLines,
            dividerIndices: dividerIndices,
            range: optionScanStart..<optionScanEnd,
            allowUnnumberedApproval: hasTrustPhrase || hasPermissionPhrase || footerHint != nil
        )

        let hasStructuredMenu: Bool
        if parsedOptions.options.count >= 2 {
            let hasCursor = parsedOptions.options.contains(where: \.isSelected)
            let hasSequentialNumbers = parsedOptions.options.first?.number == 1
                && parsedOptions.options.allSatisfy { $0.number != nil }
            let hasCheckboxes = parsedOptions.options.contains { $0.isChecked != nil }

            if hasTrustPhrase || hasPermissionPhrase {
                hasStructuredMenu = true
            } else if footerHint != nil && (hasCursor || hasCheckboxes) {
                hasStructuredMenu = true
            } else if hasCursor && (hasSequentialNumbers || hasCheckboxes) && !hasIdleStatusBar && !hasInterruptHint {
                hasStructuredMenu = true
            } else {
                hasStructuredMenu = false
            }
        } else {
            hasStructuredMenu = false
        }

        let hasModalOverlayFooter = footerHint.map { hint in
            let lower = hint.lowercased()
            return modalOverlayFooterKeywords.contains { lower.contains($0) }
        } ?? false
        let hasModalOverlay = hasModalOverlayFooter && !hasInterruptHint && !hasIdleComposer && !hasIdleStatusBar

        guard hasStructuredMenu || hasTrustPhrase || hasPermissionPhrase || hasModalOverlay else { return nil }

        // Extract header & question / command preview lines above the first option (or bottom block when unparsed).
        let contentEnd = parsedOptions.firstOptionLine ?? optionScanEnd
        var contentStart = max(0, contentEnd - 16)
        if let divAbove = dividerIndices.filter({ $0 < contentEnd && $0 >= contentStart }).max() {
            contentStart = divAbove + 1
        }

        var contextLines: [String] = []
        for idx in contentStart..<contentEnd {
            if dividerIndices.contains(idx) { continue }
            let line = strippedLines[idx]
            let trimmed = trimmedLines[idx]
            if trimmed.isEmpty {
                if !contextLines.isEmpty, contextLines.last != "" { contextLines.append("") }
                continue
            }
            if idx == footerIdx { continue }
            contextLines.append(line.trimmingCharacters(in: CharacterSet(charactersIn: "\t ")).count == trimmed.count ? trimmed : line)
        }
        while contextLines.last == "" { contextLines.removeLast() }
        while contextLines.first == "" { contextLines.removeFirst() }

        var header: String?
        if let first = contextLines.first {
            let firstTrimmed = first.trimmingCharacters(in: .whitespaces)
            let firstLower = firstTrimmed.lowercased()
            let permissionHeaders: Set<String> = [
                "bash command", "edit file", "write file", "create file", "read file",
                "delete file", "mcp tool", "webfetch", "websearch", "tool use"
            ]
            let tabGlyphs: Set<Character> = ["☐", "☑", "←", "→"]
            let hasTabGlyph = firstTrimmed.contains(where: { tabGlyphs.contains($0) })
            let multiTabCount = firstTrimmed.filter { $0 == "☐" || $0 == "☑" }.count
            let isQuestionTabBar = hasTabGlyph && (firstLower.contains("submit") || multiTabCount >= 2 || contextLines.count >= 2)
            let isQuestionCounter = firstLower.hasPrefix("question ") && firstLower.contains("/")

            if isQuestionTabBar || isQuestionCounter || permissionHeaders.contains(firstLower) {
                header = firstTrimmed
                contextLines.removeFirst()
                while contextLines.first == "" { contextLines.removeFirst() }
            }
        }

        let questionText = contextLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if hasModalOverlay && !hasStructuredMenu && !hasTrustPhrase && !hasPermissionPhrase && questionText.isEmpty {
            return nil
        }

        let footerLower = (footerHint ?? "").lowercased()
        let isMultiSelect = footerLower.contains("space to toggle")
            || parsedOptions.options.contains { $0.isChecked != nil }

        let isQuestionByFooter = footerLower.contains("enter to select")
            || footerLower.contains("space to toggle")
            || footerLower.contains("enter to submit")
        let isQuestionByContent = questionText.contains("?")
            || questionText.contains("？")
            || parsedOptions.options.contains(where: \.isFreeText)
        let headerLower = header?.lowercased() ?? ""
        let isPermissionHeader = headerLower.contains("command") || headerLower.contains("file")
        let hasTrustOption = parsedOptions.options.contains { $0.label.lowercased().contains("trust this folder") }

        let kind: InteractivePromptSnapshot.Kind
        if hasTrustPhrase || hasTrustOption {
            kind = .folderTrust
        } else if hasPermissionPhrase || footerLower.contains("tab to amend") || isPermissionHeader {
            kind = .permission
        } else if hasModalOverlay && parsedOptions.options.isEmpty {
            kind = .genericMenu
        } else if isQuestionByFooter || isQuestionByContent {
            kind = .question
        } else {
            kind = .genericMenu
        }

        let excerptStart = max(0, min(contentStart, parsedOptions.firstOptionLine ?? contentStart))
        let excerptLines = Array(strippedLines[excerptStart..<strippedLines.count]).map {
            $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        let rawExcerpt = trimBlankEdgeLines(excerptLines).joined(separator: "\n")

        return InteractivePromptSnapshot(
            kind: kind,
            header: header,
            question: questionText,
            options: parsedOptions.options,
            isMultiSelect: isMultiSelect,
            footerHint: footerHint,
            rawExcerpt: rawExcerpt
        )
    }

    public static func detectLoginPrompt(paneTail: String) -> Bool {
        let nonEmpty = paneTail.split(whereSeparator: \.isNewline)
            .map { normalizePaneLine(String($0)) }
            .filter { !$0.isEmpty && !isFrameOnlyLine($0) }
        return detectLoginPrompt(nonEmptyLines: nonEmpty)
    }

    private static func detectLoginPrompt(nonEmptyLines: [String]) -> Bool {
        guard !nonEmptyLines.isEmpty else { return false }
        let tail4 = nonEmptyLines.suffix(4)
        let tail4Lower = tail4.joined(separator: "\n").lowercased()
        let isWorking = tail4Lower.contains("esc to interrupt") || tail4Lower.contains("ctrl+c to interrupt")
        let isIdleComposer = tail4.contains { $0 == "❯" || $0 == "›" || $0 == ">" }
            || tail4Lower.contains("for shortcuts")
        if isWorking || isIdleComposer { return false }

        let windowLower = nonEmptyLines.suffix(22).joined(separator: "\n").lowercased()
        let strongLoginPhrases = [
            "select login method", "choose login method", "paste code here",
            "paste the code", "open this url", "open the following url",
            "browser didn't open", "claude account with subscription",
            "anthropic console account", "sign in with chatgpt",
            "sign in with openai", "sign in with google",
            "log in with your", "press enter to login",
            "waiting for authentication", "complete authentication"
        ]
        if strongLoginPhrases.contains(where: { windowLower.contains($0) }) {
            return true
        }

        let authTerms = ["sign in", "log in", "authenticate", "login"]
        let contextCues = ["https://", "browser", "account", "api key", "paste code", "verification code", "enter to", "oauth"]
        return authTerms.contains(where: { windowLower.contains($0) })
            && contextCues.contains(where: { windowLower.contains($0) })
    }

    public static func parsePaneActivity(paneTail: String, now: Date = Date()) -> LivePaneActivity {
        let cleanedTail = formatRawPaneExcerpt(paneTail, maxLines: 28)
        let nonEmpty = paneTail.split(whereSeparator: \.isNewline).map { normalizePaneLine(String($0)) }.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return LivePaneActivity(kind: .unknown, capturedAt: now, rawPaneTail: cleanedTail) }

        let nonFrame = nonEmpty.filter { !isFrameOnlyLine($0) }
        let isLoginScreen = detectLoginPrompt(nonEmptyLines: nonFrame)

        if let prompt = parseInteractivePrompt(paneTail: paneTail) {
            return LivePaneActivity(
                kind: .waitingApproval(detail: isLoginScreen ? "偵測到首次登入／認證畫面，請先完成登入" : prompt.summaryDetail),
                capturedAt: now,
                interactivePrompt: prompt,
                rawPaneTail: cleanedTail,
                needsLogin: isLoginScreen
            )
        }

        let recentLines = Array(nonEmpty.suffix(10))
        let recentLower = recentLines.joined(separator: "\n").lowercased()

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
                    return LivePaneActivity(
                        kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned),
                        capturedAt: now,
                        rawPaneTail: cleanedTail
                    )
                }
            }
            return LivePaneActivity(kind: .working(detail: "正在思考與回覆中..."), capturedAt: now, rawPaneTail: cleanedTail)
        }

        if isLoginScreen {
            return LivePaneActivity(
                kind: .unknown,
                capturedAt: now,
                rawPaneTail: cleanedTail,
                needsLogin: true
            )
        }

        for line in recentLines.suffix(4) {
            if line == "❯" || line == "›" || line == ">" || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                return LivePaneActivity(kind: .idlePrompt, capturedAt: now, rawPaneTail: cleanedTail)
            }
        }

        for line in recentLines.suffix(3).reversed() {
            if let first = line.first, brailleSpinners.contains(first) {
                let cleaned = cleanActivityLine(line)
                return LivePaneActivity(
                    kind: .working(detail: cleaned.isEmpty ? "正在思考與回覆中..." : cleaned),
                    capturedAt: now,
                    rawPaneTail: cleanedTail
                )
            }
        }
        return LivePaneActivity(kind: .unknown, capturedAt: now, rawPaneTail: cleanedTail)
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

    private static func stripBoxBordersPreservingIndent(_ raw: String) -> String {
        var text = raw
        while let last = text.last, last == " " || last == "\t" || last == "\r" { text.removeLast() }
        let borders: Set<Character> = ["│", "┃", "║", "┆", "┇", "┊", "┋", "|"]
        let leadingTrimmed = text.drop(while: { $0 == " " || $0 == "\t" })
        if let first = leadingTrimmed.first, borders.contains(first) {
            var inner = String(leadingTrimmed.dropFirst())
            if inner.first == " " { inner.removeFirst() }
            text = inner
        }
        while let last = text.last, borders.contains(last) {
            text.removeLast()
            while let sp = text.last, sp == " " || sp == "\t" { text.removeLast() }
        }
        return text
    }

    private static func isFrameOnlyLine(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        let frameChars = CharacterSet(charactersIn: "─━═╭╮╰╯├┤┬┴┼┌┐└┘-_·• ")
        return !trimmed.unicodeScalars.contains(where: { !frameChars.contains($0) })
    }

    private static func trimBlankEdgeLines(_ lines: [String]) -> [String] {
        var out = lines
        while let first = out.first, first.trimmingCharacters(in: .whitespaces).isEmpty { out.removeFirst() }
        while let last = out.last, last.trimmingCharacters(in: .whitespaces).isEmpty { out.removeLast() }
        return out
    }

    private static func formatRawPaneExcerpt(_ paneTail: String, maxLines: Int) -> String? {
        let raw = paneTail.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(line)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        let trimmed = trimBlankEdgeLines(raw)
        guard !trimmed.isEmpty else { return nil }
        return Array(trimmed.suffix(maxLines)).joined(separator: "\n")
    }

    private struct ExtractedOptionsResult {
        let options: [InteractivePromptOption]
        let firstOptionLine: Int?
    }

    private static func extractOptions(
        strippedLines: [String],
        trimmedLines: [String],
        dividerIndices: Set<Int>,
        range: Range<Int>,
        allowUnnumberedApproval: Bool
    ) -> ExtractedOptionsResult {
        struct DraftOption {
            var number: Int?
            var label: String
            var description: String?
            var isSelected: Bool
            var isChecked: Bool?
            var indent: Int
            var lineIndex: Int
        }

        let cursorGlyphs: Set<Character> = ["❯", "›", "▸", "▶", "→", "➜", ">", "●", "◉"]
        let cursorFollowers: Set<Character> = [" ", "[", "☐", "☑", "◯", "◉"]
        let unnumberedKeywords = [
            "yes", "no", "trust", "exit", "quit", "allow", "deny", "proceed", "cancel",
            "submit", "next", "back", "skip", "other", "type something", "chat about this",
            "confirm", "decline", "reject", "approve", "continue", "keep", "discard"
        ]

        var drafts: [DraftOption] = []
        var sawBlankAfterOption = false
        var crossedDivider = false

        for idx in range {
            if dividerIndices.contains(idx) {
                if !drafts.isEmpty { crossedDivider = true }
                continue
            }
            let rawLine = strippedLines[idx]
            let trimmed = trimmedLines[idx]
            if trimmed.isEmpty {
                if !drafts.isEmpty { sawBlankAfterOption = true }
                continue
            }

            let indent = rawLine.prefix(while: { $0 == " " || $0 == "\t" }).count
            var working = trimmed
            var isSelected = false
            if let first = working.first, cursorGlyphs.contains(first) {
                let afterCursor = working.dropFirst()
                if let second = afterCursor.first, (second.isNumber || cursorFollowers.contains(second)) {
                    isSelected = true
                    working = String(afterCursor).trimmingCharacters(in: .whitespaces)
                }
            }

            // Skip question tab bars like "☐ 測試項目  Submit" or "← ☐ Q1  ☐ Q2  Submit →".
            let boxGlyphCount = trimmed.filter { $0 == "☐" || $0 == "☑" }.count
            if !isSelected && (boxGlyphCount >= 2 || (boxGlyphCount == 1 && trimmed.lowercased().contains("submit"))) {
                continue
            }

            var number: Int?
            var isChecked: Bool?
            if let numParsed = parseNumberPrefix(working) {
                number = numParsed.number
                working = numParsed.rest
                if let cb = parseCheckboxPrefix(working) {
                    isChecked = cb.checked
                    working = cb.rest
                }
            } else if let cb = parseCheckboxPrefix(working) {
                isChecked = cb.checked
                working = cb.rest
                if let numParsed = parseNumberPrefix(working) {
                    number = numParsed.number
                    working = numParsed.rest
                }
            }

            let label = working.trimmingCharacters(in: .whitespaces)
            let lowerLabel = label.lowercased()

            let isUnnumberedOption: Bool
            if number == nil && isChecked == nil && allowUnnumberedApproval && !label.isEmpty
                && !label.contains("?") && !label.hasSuffix(":") && label.count <= 72 {
                if isSelected {
                    isUnnumberedOption = true
                } else {
                    let matchesKeyword = unnumberedKeywords.contains { kw in
                        lowerLabel == kw
                            || lowerLabel.hasPrefix(kw + " ")
                            || lowerLabel.hasPrefix(kw + ",")
                            || lowerLabel.hasPrefix(kw + ".")
                    }
                    isUnnumberedOption = matchesKeyword
                        || lowerLabel.contains("trust this folder")
                        || lowerLabel.contains("no, exit")
                }
            } else {
                isUnnumberedOption = false
            }

            let isOptionLine = !label.isEmpty && (number != nil || isChecked != nil || isUnnumberedOption)
            if isOptionLine {
                if crossedDivider {
                    let continuesSequence = (number != nil && drafts.last?.number != nil && number == (drafts.last?.number ?? -1) + 1)
                    if !continuesSequence {
                        drafts.removeAll()
                    }
                    crossedDivider = false
                }
                drafts.append(DraftOption(
                    number: number,
                    label: label,
                    description: nil,
                    isSelected: isSelected,
                    isChecked: isChecked,
                    indent: indent,
                    lineIndex: idx
                ))
                sawBlankAfterOption = false
            } else if !drafts.isEmpty && !crossedDivider && !sawBlankAfterOption {
                let lastIndent = drafts[drafts.count - 1].indent
                if indent >= lastIndent + 2 && !trimmed.hasSuffix("?") && !trimmed.hasSuffix("？") {
                    if let existing = drafts[drafts.count - 1].description {
                        drafts[drafts.count - 1].description = existing + " " + trimmed
                    } else {
                        drafts[drafts.count - 1].description = trimmed
                    }
                }
            }
        }

        let options = drafts.enumerated().map { idx, item in
            InteractivePromptOption(
                id: idx,
                number: item.number,
                label: item.label,
                description: item.description,
                isSelected: item.isSelected,
                isChecked: item.isChecked,
                isFreeText: isFreeTextOptionLabel(item.label)
            )
        }
        return ExtractedOptionsResult(options: options, firstOptionLine: drafts.first?.lineIndex)
    }

    private static func parseNumberPrefix(_ text: String) -> (number: Int, rest: String)? {
        var digits = ""
        var idx = text.startIndex
        while idx < text.endIndex && text[idx].isNumber && digits.count < 2 {
            digits.append(text[idx])
            idx = text.index(after: idx)
        }
        guard !digits.isEmpty, idx < text.endIndex else { return nil }
        let sep = text[idx]
        guard sep == "." || sep == ")" else { return nil }
        let afterSep = text.index(after: idx)
        guard afterSep < text.endIndex, text[afterSep] == " " || text[afterSep] == "\t" else { return nil }
        guard let num = Int(digits) else { return nil }
        let rest = String(text[afterSep...]).trimmingCharacters(in: .whitespaces)
        return (num, rest)
    }

    private static func parseCheckboxPrefix(_ text: String) -> (checked: Bool, rest: String)? {
        if text.hasPrefix("[ ] ") || text == "[ ]" {
            return (false, String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces))
        }
        let checkedBrackets = ["[x] ", "[X] ", "[✓] ", "[✔] "]
        for prefix in checkedBrackets where text.hasPrefix(prefix) {
            return (true, String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
        }
        if let first = text.first {
            let uncheckedGlyphs: Set<Character> = ["☐", "◯", "○"]
            let checkedGlyphs: Set<Character> = ["☑", "✓", "✔"]
            let after = text.dropFirst()
            if after.first == " " {
                if uncheckedGlyphs.contains(first) {
                    return (false, String(after).trimmingCharacters(in: .whitespaces))
                }
                if checkedGlyphs.contains(first) {
                    return (true, String(after).trimmingCharacters(in: .whitespaces))
                }
            }
        }
        return nil
    }

    private static func isFreeTextOptionLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        let prefixes = ["type something", "other (", "other:", "tell claude what to do", "tell codex what to do"]
        if lower == "other" || prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        let needles = ["tell codex what to do differently", "none of the above", "自訂", "輸入其他"]
        return needles.contains(where: { lower.contains($0) })
    }

    private static func cleanActivityLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏✶✻✽✢✳✹◐◓◑◒•· ")
        while let first = text.unicodeScalars.first, trimChars.contains(first) { text.unicodeScalars.removeFirst() }
        return text.count > 52 ? String(text.prefix(52)) + "…" : text
    }

    // MARK: - Unified Live Terminal Backend (Built-in PTY + Tmux)

    private struct LiveTerminalBackend {
        let isAlive: () -> Bool
        let captureVisible: () -> String?
        let sendKey: (String) -> String?
        let sendLiteral: (String) -> String?
        let pasteText: (String) -> String?
    }

    private static func makePTYBackend(pid: Int32) -> LiveTerminalBackend? {
        guard let session = ManagedPTYManager.shared.session(for: pid) else { return nil }
        return LiveTerminalBackend(
            isAlive: { session.isAlive },
            captureVisible: { session.captureVisibleScreen() },
            sendKey: { session.sendNamedKey($0) },
            sendLiteral: { session.writeLiteralText($0) },
            pasteText: { session.pasteText($0) }
        )
    }

    private static func makeTmuxBackend(paneId: String) -> LiveTerminalBackend? {
        guard let tmuxURL = ShellRunner.resolveExecutable(named: "tmux") else { return nil }
        return LiveTerminalBackend(
            isAlive: { isTmuxPaneAlive(tmuxURL: tmuxURL, paneId: paneId) },
            captureVisible: { captureTmuxPaneVisible(tmuxURL: tmuxURL, paneId: paneId) },
            sendKey: { runTmux(tmuxURL, args: ["send-keys", "-t", paneId, $0]) },
            sendLiteral: { runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", $0]) },
            pasteText: { singleLine in
                let buf = "ap-\(UUID().uuidString.prefix(8))"
                let pasted = runTmux(tmuxURL, args: ["load-buffer", "-b", buf, "-"], stdinData: Data(singleLine.utf8))
                    ?? runTmux(tmuxURL, args: ["paste-buffer", "-d", "-p", "-b", buf, "-t", paneId])
                if pasted != nil {
                    return runTmux(tmuxURL, args: ["send-keys", "-t", paneId, "-l", "--", singleLine])
                }
                return nil
            }
        )
    }

    private static func moveCursorInBackend(_ backend: LiveTerminalBackend, to targetIndex: Int) -> (prompt: InteractivePromptSnapshot?, error: String?) {
        guard let visible = backend.captureVisible(),
              let initial = parseInteractivePrompt(paneTail: visible),
              targetIndex >= 0, targetIndex < initial.options.count else {
            return (nil, "互動選單已變更或關閉，請稍候再試")
        }

        let currentIdx = initial.selectedIndex ?? 0
        let delta = targetIndex - currentIdx
        if delta != 0 {
            let navKey = delta > 0 ? "Down" : "Up"
            for step in 0..<abs(delta) {
                if let err = backend.sendKey(navKey) { return (nil, err) }
                if step + 1 < abs(delta) { Thread.sleep(forTimeInterval: 0.09) }
            }
            Thread.sleep(forTimeInterval: 0.16)
        }

        // Verify live cursor landed on targetIndex; nudge once if off by 1-2 rows.
        guard let afterVisible = backend.captureVisible(),
              var current = parseInteractivePrompt(paneTail: afterVisible) else {
            return (initial, nil)
        }

        if let actual = current.selectedIndex, actual != targetIndex {
            let fixDelta = targetIndex - actual
            if abs(fixDelta) <= 2 {
                let navKey = fixDelta > 0 ? "Down" : "Up"
                for step in 0..<abs(fixDelta) {
                    _ = backend.sendKey(navKey)
                    if step + 1 < abs(fixDelta) { Thread.sleep(forTimeInterval: 0.09) }
                }
                Thread.sleep(forTimeInterval: 0.16)
                if let retryVisible = backend.captureVisible(),
                   let retryPrompt = parseInteractivePrompt(paneTail: retryVisible) {
                    current = retryPrompt
                }
            }
        }

        if let finalIdx = current.selectedIndex, finalIdx != targetIndex {
            return (current, "游標未能移至第 \(targetIndex + 1) 項（目前在第 \(finalIdx + 1) 項），未送出確認；請重試。")
        }
        return (current, nil)
    }

    private static func selectOptionInBackend(_ backend: LiveTerminalBackend, targetIndex: Int, submit: Bool) -> String? {
        guard backend.isAlive() else { return "目標終端進程已結束" }
        let moved = moveCursorInBackend(backend, to: targetIndex)
        if let err = moved.error { return err }
        return backend.sendKey(submit ? "C-m" : "Space")
    }

    private static func submitFreeTextInBackend(_ backend: LiveTerminalBackend, targetIndex: Int, text: String) -> String? {
        guard backend.isAlive() else { return "目標終端進程已結束" }
        let moved = moveCursorInBackend(backend, to: targetIndex)
        if let err = moved.error { return err }

        let targetLabel = (moved.prompt?.options.indices.contains(targetIndex) == true)
            ? moved.prompt?.options[targetIndex].label.lowercased() ?? ""
            : ""
        let needsEnterToActivate = targetLabel.contains("none of the above")
            || targetLabel.contains("tell codex")
            || targetLabel.contains("tell claude")

        if needsEnterToActivate {
            if let err = backend.sendKey("C-m") { return err }
            Thread.sleep(forTimeInterval: 0.20)
        }

        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        if let err = backend.pasteText(singleLine) { return err }

        Thread.sleep(forTimeInterval: 0.24)
        if let err = backend.sendKey("C-m") { return err }

        Thread.sleep(forTimeInterval: 0.22)
        if let visible = backend.captureVisible(),
           let stillPrompt = parseInteractivePrompt(paneTail: visible),
           stillPrompt.selectedIndex == targetIndex {
            let probe = String(singleLine.suffix(min(18, singleLine.count)))
            if visible.contains(probe) {
                _ = backend.sendKey("C-m")
            }
        }
        return nil
    }

    private static func submitInteractivePromptInBackend(_ backend: LiveTerminalBackend) -> String? {
        guard backend.isAlive() else { return "目標終端進程已結束" }
        if let visible = backend.captureVisible(),
           let prompt = parseInteractivePrompt(paneTail: visible),
           let submitOpt = prompt.options.firstIndex(where: { opt in
               guard opt.isChecked == nil else { return false }
               let lower = opt.label.lowercased()
               return lower == "submit" || lower == "submit answers" || lower == "next" || lower == "confirm"
           }) {
            return selectOptionInBackend(backend, targetIndex: submitOpt, submit: true)
        }
        return backend.sendKey("C-m")
    }

    private static func sendTextToBackend(_ backend: LiveTerminalBackend, text: String) -> String? {
        guard backend.isAlive() else { return "目標終端進程已結束，訊息未送出" }

        if let visible = backend.captureVisible() {
            let activity = parsePaneActivity(paneTail: visible)
            if activity.isWaitingApproval {
                if activity.interactivePrompt?.kind == .question {
                    return "終端正等待你選擇回答，請先點上方選項（或在自訂欄輸入）再送出一般訊息"
                }
                if activity.interactivePrompt?.kind == .genericMenu && activity.interactivePrompt?.options.isEmpty == true {
                    return "終端目前停留在互動面板中，請先點「Esc 關閉」再送出一般訊息"
                }
                return "終端正等待「信任資料夾／權限確認」，請先點上方選項或「✓ 同意」再送出訊息"
            }
        }

        let singleLine = text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        let isSlash = singleLine.trimmingCharacters(in: .whitespaces).hasPrefix("/")

        if isSlash {
            if let err = backend.sendLiteral(singleLine) { return err }
        } else {
            if let err = backend.pasteText(singleLine) { return err }
        }

        Thread.sleep(forTimeInterval: (singleLine.count > 180 || isSlash) ? 0.34 : 0.25)
        if let err = backend.sendKey("C-m") { return err }

        Thread.sleep(forTimeInterval: 0.22)
        if let visible = backend.captureVisible(),
           isTextStillUnsubmitted(sentText: singleLine, paneTail: visible) {
            _ = backend.sendKey("C-m")
            Thread.sleep(forTimeInterval: 0.20)
        }
        return nil
    }

    private static func confirmApprovalInBackend(_ backend: LiveTerminalBackend) -> String? {
        let initial = analyzeApprovalMenu(paneTail: backend.captureVisible() ?? "")

        if !initial.moveKeys.isEmpty {
            for (idx, navKey) in initial.moveKeys.enumerated() {
                if let err = backend.sendKey(navKey) { return err }
                if idx + 1 < initial.moveKeys.count { Thread.sleep(forTimeInterval: 0.14) }
            }
            Thread.sleep(forTimeInterval: 0.22)

            var current = analyzeApprovalMenu(paneTail: backend.captureVisible() ?? "")
            if current.selectedIsNegative {
                let triedDown = initial.moveKeys.first == "Down"
                let fallbacks: [(isLiteral: Bool, value: String)] = triedDown
                    ? [(false, "Down"), (false, "Up"), (true, "j"), (false, "Tab")]
                    : [(false, "Up"), (false, "Down"), (true, "k"), (false, "Tab")]
                for step in fallbacks {
                    _ = step.isLiteral ? backend.sendLiteral(step.value) : backend.sendKey(step.value)
                    Thread.sleep(forTimeInterval: 0.20)
                    current = analyzeApprovalMenu(paneTail: backend.captureVisible() ?? "")
                    if current.selectedIsPositive || !current.selectedIsNegative { break }
                }
            }
            if current.selectedIsNegative {
                return "安全攔截：游標仍停留在「No, exit」，未送出 Enter 以免關閉進程；請直接點選目標選項。"
            }
        } else if initial.selectedIsNegative {
            return "安全攔截：游標目前在取消／退出選項上，未送出 Enter；請直接點選目標選項。"
        }
        return backend.sendKey("C-m")
    }

    private static func sendQuickKeyToBackend(_ backend: LiveTerminalBackend, key: QuickTerminalKey) -> String? {
        guard backend.isAlive() else { return "目標終端進程已結束" }

        switch key {
        case .confirmEnter:
            return confirmApprovalInBackend(backend)
        case .yes:
            let visible = backend.captureVisible() ?? ""
            if analyzeApprovalMenu(paneTail: visible).hasMenu { return confirmApprovalInBackend(backend) }
            if let err = backend.sendLiteral("y") { return err }
            Thread.sleep(forTimeInterval: 0.08)
            return backend.sendKey("C-m")
        case .no:
            if let err = backend.sendLiteral("n") { return err }
            Thread.sleep(forTimeInterval: 0.08)
            return backend.sendKey("C-m")
        case .escape:
            return backend.sendKey("Escape")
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
