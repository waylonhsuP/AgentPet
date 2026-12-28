import Foundation

/// Lightweight VT100/ANSI terminal screen emulator converting streamed PTY bytes from
/// Claude Code (Ink), Codex CLI (ratatui), and Antigravity CLI into a clean 2D text grid.
public final class VirtualTerminalScreen {
    private enum ParserState {
        case ground
        case escape
        case escapeIntermediate
        case csi
        case osc
        case oscEscape
        case stringSkip
        case stringSkipEscape
    }

    private struct BufferSnapshot {
        var grid: [[Character]]
        var cursorRow: Int
        var cursorCol: Int
        var savedRow: Int
        var savedCol: Int
        var scrollTop: Int
        var scrollBottom: Int
    }

    private static let wideContinuation: Character = "\u{0}"

    public let cols: Int
    public let rows: Int
    public private(set) var bracketedPasteEnabled: Bool = false

    private var grid: [[Character]]
    private var cursorRow: Int = 0
    private var cursorCol: Int = 0
    private var savedRow: Int = 0
    private var savedCol: Int = 0
    private var scrollTop: Int = 0
    private var scrollBottom: Int
    private var pendingWrap: Bool = false

    private var mainBufferBackup: BufferSnapshot?
    private var state: ParserState = .ground
    private var csiParams: String = ""
    private var oscBuffer: String = ""
    private var pendingUTF8: [UInt8] = []

    public init(cols: Int = 140, rows: Int = 40) {
        self.cols = max(20, cols)
        self.rows = max(10, rows)
        self.scrollBottom = self.rows - 1
        self.grid = Array(repeating: Array(repeating: " ", count: self.cols), count: self.rows)
    }

    /// Feeds raw PTY output bytes into the screen buffer and returns any terminal query responses
    /// (such as DSR cursor position reports or OSC background color replies) to write back to the PTY.
    @discardableResult
    public func feed(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        var bytes = pendingUTF8
        bytes.append(contentsOf: data)
        pendingUTF8.removeAll(keepingCapacity: true)

        // Hold back an incomplete trailing UTF-8 multi-byte sequence for the next chunk.
        let splitCount = trailingIncompleteUTF8ByteCount(in: bytes)
        if splitCount > 0 {
            pendingUTF8 = Array(bytes.suffix(splitCount))
            bytes.removeLast(splitCount)
        }

        let decoded = String(decoding: bytes, as: UTF8.self)
        var responses: [Data] = []
        for scalar in decoded.unicodeScalars {
            processScalar(scalar, responses: &responses)
        }
        return responses
    }

    /// Convenience helper for feeding UTF-8 text (primarily for unit tests).
    @discardableResult
    public func feed(_ text: String) -> [Data] {
        feed(Data(text.utf8))
    }

    /// Returns visible screen lines formatted identically to `tmux capture-pane -p`.
    public func visibleText() -> String {
        var lines: [String] = []
        lines.reserveCapacity(rows)
        for row in grid {
            var line = ""
            line.reserveCapacity(cols)
            for ch in row where ch != Self.wideContinuation {
                line.append(ch)
            }
            while line.last == " " { line.removeLast() }
            lines.append(line)
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - VT100 State Machine

    private func processScalar(_ scalar: UnicodeScalar, responses: inout [Data]) {
        let v = scalar.value

        switch state {
        case .ground:
            switch v {
            case 0x1B:
                state = .escape
            case 0x0D: // CR
                cursorCol = 0
                pendingWrap = false
            case 0x0A, 0x0B, 0x0C: // LF / VT / FF
                lineFeed()
            case 0x08: // BS
                if cursorCol > 0 { cursorCol -= 1 }
                pendingWrap = false
            case 0x09: // TAB
                let nextTab = ((cursorCol / 8) + 1) * 8
                cursorCol = min(cols - 1, nextTab)
                pendingWrap = false
            case 0x07, 0x00, 0x0E, 0x0F: // BEL / NUL / SO / SI
                break
            default:
                if v >= 0x20 {
                    let width = displayWidth(of: scalar)
                    if width > 0 {
                        putCharacter(Character(scalar), width: width)
                    }
                }
            }

        case .escape:
            switch v {
            case 0x5B: // '[' CSI
                csiParams = ""
                state = .csi
            case 0x5D: // ']' OSC
                oscBuffer = ""
                state = .osc
            case 0x50, 0x5F, 0x5E: // DCS / APC / PM
                state = .stringSkip
            case 0x28, 0x29, 0x2A, 0x2B, 0x23: // Charset / DEC line attrs
                state = .escapeIntermediate
            case 0x37: // '7' DECSC
                savedRow = cursorRow; savedCol = cursorCol
                state = .ground
            case 0x38: // '8' DECRC
                cursorRow = clampRow(savedRow); cursorCol = clampCol(savedCol); pendingWrap = false
                state = .ground
            case 0x44: // 'D' IND
                lineFeed()
                state = .ground
            case 0x45: // 'E' NEL
                cursorCol = 0
                lineFeed()
                state = .ground
            case 0x4D: // 'M' RI
                reverseIndex()
                state = .ground
            case 0x63: // 'c' RIS
                resetAll()
                state = .ground
            default:
                state = .ground
            }

        case .escapeIntermediate:
            state = .ground

        case .csi:
            if v >= 0x40 && v <= 0x7E {
                dispatchCSI(finalByte: scalar, paramsRaw: csiParams, responses: &responses)
                csiParams = ""
                state = .ground
            } else if v == 0x1B {
                csiParams = ""
                state = .escape
            } else if csiParams.count < 64 {
                csiParams.append(Character(scalar))
            }

        case .osc:
            if v == 0x07 {
                handleOSC(oscBuffer, responses: &responses)
                oscBuffer = ""
                state = .ground
            } else if v == 0x1B {
                state = .oscEscape
            } else if oscBuffer.count < 256 {
                oscBuffer.append(Character(scalar))
            }

        case .oscEscape:
            if v == 0x5C { // '\' ST
                handleOSC(oscBuffer, responses: &responses)
                oscBuffer = ""
                state = .ground
            } else {
                oscBuffer = ""
                state = .ground
            }

        case .stringSkip:
            if v == 0x1B { state = .stringSkipEscape }
            else if v == 0x07 { state = .ground }

        case .stringSkipEscape:
            state = (v == 0x5C) ? .ground : .stringSkip
        }
    }

    private func handleOSC(_ payload: String, responses: inout [Data]) {
        // Respond to terminal foreground/background color queries (e.g. Codex/crossterm startup).
        if payload == "11;?" {
            responses.append(Data("\u{1B}]11;rgb:1414/1818/2222\u{07}".utf8))
        } else if payload == "10;?" {
            responses.append(Data("\u{1B}]10;rgb:eded/f0f0/f5f5\u{07}".utf8))
        }
    }

    private func dispatchCSI(finalByte: UnicodeScalar, paramsRaw: String, responses: inout [Data]) {
        let isPrivate = paramsRaw.hasPrefix("?")
        let cleanParams = paramsRaw.drop(while: { $0 == "?" || $0 == ">" || $0 == "<" || $0 == "=" })
        let parts = cleanParams.isEmpty ? [] : cleanParams.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }

        func param(_ index: Int, default defaultVal: Int) -> Int {
            guard index < parts.count, parts[index] > 0 else { return defaultVal }
            return parts[index]
        }
        func rawParam(_ index: Int, default defaultVal: Int) -> Int {
            guard index < parts.count else { return defaultVal }
            return parts[index]
        }

        switch finalByte {
        case "A": // CUU
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1)); pendingWrap = false
        case "B": // CUD
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1)); pendingWrap = false
        case "C": // CUF
            cursorCol = min(cols - 1, cursorCol + param(0, default: 1)); pendingWrap = false
        case "D": // CUB
            cursorCol = max(0, cursorCol - param(0, default: 1)); pendingWrap = false
        case "E": // CNL
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1)); cursorCol = 0; pendingWrap = false
        case "F": // CPL
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1)); cursorCol = 0; pendingWrap = false
        case "G", "`": // CHA
            cursorCol = clampCol(param(0, default: 1) - 1); pendingWrap = false
        case "H", "f": // CUP
            cursorRow = clampRow(param(0, default: 1) - 1)
            cursorCol = clampCol(param(1, default: 1) - 1)
            pendingWrap = false
        case "d": // VPA
            cursorRow = clampRow(param(0, default: 1) - 1); pendingWrap = false

        case "J": // ED
            let mode = rawParam(0, default: 0)
            if mode == 0 {
                clearLineRange(row: cursorRow, startCol: cursorCol, endCol: cols)
                if cursorRow + 1 < rows {
                    for r in (cursorRow + 1)..<rows { clearRow(r) }
                }
            } else if mode == 1 {
                for r in 0..<cursorRow { clearRow(r) }
                clearLineRange(row: cursorRow, startCol: 0, endCol: min(cols, cursorCol + 1))
            } else if mode == 2 || mode == 3 {
                clearAllRows()
            }

        case "K": // EL
            let mode = rawParam(0, default: 0)
            if mode == 0 {
                clearLineRange(row: cursorRow, startCol: cursorCol, endCol: cols)
            } else if mode == 1 {
                clearLineRange(row: cursorRow, startCol: 0, endCol: min(cols, cursorCol + 1))
            } else if mode == 2 {
                clearRow(cursorRow)
            }

        case "L": // IL
            insertLines(count: param(0, default: 1))
        case "M": // DL
            deleteLines(count: param(0, default: 1))
        case "P": // DCH
            let count = min(cols - cursorCol, param(0, default: 1))
            if count > 0 {
                grid[cursorRow].removeSubrange(cursorCol..<(cursorCol + count))
                grid[cursorRow].append(contentsOf: repeatElement(" ", count: count))
            }
        case "@": // ICH
            let count = min(cols - cursorCol, param(0, default: 1))
            if count > 0 {
                grid[cursorRow].insert(contentsOf: repeatElement(" ", count: count), at: cursorCol)
                grid[cursorRow].removeLast(count)
            }
        case "X": // ECH
            let count = param(0, default: 1)
            clearLineRange(row: cursorRow, startCol: cursorCol, endCol: min(cols, cursorCol + count))

        case "S": // SU
            scrollUp(lines: param(0, default: 1))
        case "T": // SD
            scrollDown(lines: param(0, default: 1))

        case "r": // DECSTBM
            let top = clampRow(param(0, default: 1) - 1)
            let bottom = clampRow(param(1, default: rows) - 1)
            if top < bottom {
                scrollTop = top
                scrollBottom = bottom
                cursorRow = 0; cursorCol = 0; pendingWrap = false
            }

        case "s":
            if paramsRaw.isEmpty {
                savedRow = cursorRow; savedCol = cursorCol
            }
        case "u":
            if paramsRaw.isEmpty {
                cursorRow = clampRow(savedRow); cursorCol = clampCol(savedCol); pendingWrap = false
            }

        case "n": // DSR
            if !isPrivate && rawParam(0, default: 0) == 6 {
                responses.append(Data("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R".utf8))
            } else if !isPrivate && rawParam(0, default: 0) == 5 {
                responses.append(Data("\u{1B}[0n".utf8))
            }

        case "c": // Primary DA
            if !isPrivate && !paramsRaw.hasPrefix(">") && rawParam(0, default: 0) == 0 {
                responses.append(Data("\u{1B}[?1;2c".utf8))
            }

        case "h", "l":
            let enabled = (finalByte == "h")
            if isPrivate {
                for code in parts {
                    switch code {
                    case 1049, 1047, 47:
                        if enabled { enterAltScreen() } else { leaveAltScreen() }
                    case 2004:
                        bracketedPasteEnabled = enabled
                    default:
                        break
                    }
                }
            }

        default:
            break
        }
    }

    // MARK: - Grid Operations

    private func putCharacter(_ ch: Character, width: Int) {
        let w = (width == 2 && cols >= 2) ? 2 : 1
        if pendingWrap || (w == 2 && cursorCol == cols - 1) {
            cursorCol = 0
            lineFeed()
            pendingWrap = false
        }

        // Clean any overwritten wide-character half to prevent stray fragments.
        if grid[cursorRow][cursorCol] == Self.wideContinuation && cursorCol > 0 {
            grid[cursorRow][cursorCol - 1] = " "
        }
        grid[cursorRow][cursorCol] = ch

        if w == 2 {
            if cursorCol + 1 < cols {
                if cursorCol + 2 < cols && grid[cursorRow][cursorCol + 2] == Self.wideContinuation {
                    grid[cursorRow][cursorCol + 2] = " "
                }
                grid[cursorRow][cursorCol + 1] = Self.wideContinuation
            }
            if cursorCol + 2 >= cols {
                cursorCol = cols - 1
                pendingWrap = true
            } else {
                cursorCol += 2
            }
        } else {
            if cursorCol + 1 < cols && grid[cursorRow][cursorCol + 1] == Self.wideContinuation {
                grid[cursorRow][cursorCol + 1] = " "
            }
            if cursorCol + 1 >= cols {
                pendingWrap = true
            } else {
                cursorCol += 1
            }
        }
    }

    private func lineFeed() {
        pendingWrap = false
        if cursorRow == scrollBottom {
            scrollUp(lines: 1)
        } else if cursorRow + 1 < rows {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDown(lines: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUp(lines: Int) {
        let regionHeight = scrollBottom - scrollTop + 1
        let n = min(max(1, lines), regionHeight)
        if n >= regionHeight {
            for r in scrollTop...scrollBottom { clearRow(r) }
            return
        }
        for r in scrollTop...(scrollBottom - n) {
            grid[r] = grid[r + n]
        }
        for r in (scrollBottom - n + 1)...scrollBottom {
            clearRow(r)
        }
    }

    private func scrollDown(lines: Int) {
        let regionHeight = scrollBottom - scrollTop + 1
        let n = min(max(1, lines), regionHeight)
        if n >= regionHeight {
            for r in scrollTop...scrollBottom { clearRow(r) }
            return
        }
        for r in stride(from: scrollBottom, through: scrollTop + n, by: -1) {
            grid[r] = grid[r - n]
        }
        for r in scrollTop..<(scrollTop + n) {
            clearRow(r)
        }
    }

    private func insertLines(count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        let n = min(max(1, count), scrollBottom - cursorRow + 1)
        if cursorRow + n <= scrollBottom {
            for r in stride(from: scrollBottom, through: cursorRow + n, by: -1) {
                grid[r] = grid[r - n]
            }
        }
        for r in cursorRow..<(cursorRow + n) { clearRow(r) }
    }

    private func deleteLines(count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        let n = min(max(1, count), scrollBottom - cursorRow + 1)
        if cursorRow + n <= scrollBottom {
            for r in cursorRow...(scrollBottom - n) {
                grid[r] = grid[r + n]
            }
        }
        for r in (scrollBottom - n + 1)...scrollBottom { clearRow(r) }
    }

    private func enterAltScreen() {
        if mainBufferBackup == nil {
            mainBufferBackup = BufferSnapshot(
                grid: grid, cursorRow: cursorRow, cursorCol: cursorCol,
                savedRow: savedRow, savedCol: savedCol,
                scrollTop: scrollTop, scrollBottom: scrollBottom
            )
        }
        clearAllRows()
        cursorRow = 0; cursorCol = 0; pendingWrap = false
        scrollTop = 0; scrollBottom = rows - 1
    }

    private func leaveAltScreen() {
        guard let backup = mainBufferBackup else { return }
        grid = backup.grid
        cursorRow = backup.cursorRow
        cursorCol = backup.cursorCol
        savedRow = backup.savedRow
        savedCol = backup.savedCol
        scrollTop = backup.scrollTop
        scrollBottom = backup.scrollBottom
        pendingWrap = false
        mainBufferBackup = nil
    }

    private func resetAll() {
        mainBufferBackup = nil
        clearAllRows()
        cursorRow = 0; cursorCol = 0; savedRow = 0; savedCol = 0
        scrollTop = 0; scrollBottom = rows - 1
        pendingWrap = false
        bracketedPasteEnabled = false
    }

    private func clearRow(_ r: Int) {
        guard r >= 0 && r < rows else { return }
        grid[r] = Array(repeating: " ", count: cols)
    }

    private func clearAllRows() {
        for r in 0..<rows { clearRow(r) }
    }

    private func clearLineRange(row: Int, startCol: Int, endCol: Int) {
        guard row >= 0 && row < rows else { return }
        let s = max(0, min(cols, startCol))
        let e = max(s, min(cols, endCol))
        guard s < e else { return }
        if s > 0 && grid[row][s] == Self.wideContinuation {
            grid[row][s - 1] = " "
        }
        if e < cols && grid[row][e] == Self.wideContinuation {
            grid[row][e] = " "
        }
        for c in s..<e { grid[row][c] = " " }
    }

    private func clampRow(_ r: Int) -> Int { max(0, min(rows - 1, r)) }
    private func clampCol(_ c: Int) -> Int { max(0, min(cols - 1, c)) }

    private func trailingIncompleteUTF8ByteCount(in bytes: [UInt8]) -> Int {
        let count = bytes.count
        guard count > 0 else { return 0 }
        let checkMax = min(3, count)
        for back in 1...checkMax {
            let b = bytes[count - back]
            if (b & 0x80) == 0 { return 0 } // ASCII
            if (b & 0xC0) == 0xC0 {
                let expected: Int
                if (b & 0xE0) == 0xC0 { expected = 2 }
                else if (b & 0xF0) == 0xE0 { expected = 3 }
                else if (b & 0xF8) == 0xF0 { expected = 4 }
                else { return 0 }
                return back < expected ? back : 0
            }
        }
        return 0
    }

    private static let zeroWidthScalarRanges: [ClosedRange<UInt32>] = [
        0x007F...0x009F, 0x0300...0x036F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF,
        0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x20D0...0x20FF,
        0xFE00...0xFE0F, 0xFE20...0xFE2F, 0xFEFF...0xFEFF, 0xE0100...0xE01EF
    ]

    private static let wideScalarRanges: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x231A...0x231B, 0x23E9...0x23F3, 0x23F8...0x23FA,
        0x25FD...0x25FE, 0x2614...0x2615, 0x2648...0x2653, 0x267F...0x267F,
        0x2693...0x2693, 0x26A0...0x26A1, 0x26AA...0x26AB, 0x26BD...0x26BE,
        0x26C4...0x26C5, 0x26CE...0x26CE, 0x26D4...0x26D4, 0x26EA...0x26EA,
        0x26F2...0x26F3, 0x26F5...0x26F5, 0x26FA...0x26FA, 0x26FD...0x26FD,
        0x2705...0x2705, 0x270A...0x270B, 0x2728...0x2728, 0x274C...0x274C,
        0x274E...0x274E, 0x2753...0x2755, 0x2757...0x2757, 0x2795...0x2797,
        0x27B0...0x27B0, 0x27BF...0x27BF, 0x2B50...0x2B50, 0x2B55...0x2B55,
        0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0xA4CF,
        0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE10...0xFE6F, 0xFF01...0xFF60,
        0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x2FFFD
    ]

    private func displayWidth(of scalar: UnicodeScalar) -> Int {
        let v = scalar.value
        if Self.zeroWidthScalarRanges.contains(where: { $0.contains(v) }) { return 0 }
        return Self.wideScalarRanges.contains(where: { $0.contains(v) }) ? 2 : 1
    }
}
