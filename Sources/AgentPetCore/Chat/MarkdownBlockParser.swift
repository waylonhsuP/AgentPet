import Foundation

/// Lightweight block-level Markdown AST tailored for AI CLI chat transcripts.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case codeBlock(language: String?, code: String)
    case bulletItem(indent: Int, text: String)
    case orderedItem(number: String, indent: Int, text: String)
    case blockquote(text: String)
    case thematicBreak
    case paragraph(text: String)
}

/// Parses Markdown chat replies into structured blocks (fenced code blocks, lists, headings,
/// blockquotes, dividers, and paragraphs) while leaving inline syntax for rich text rendering.
public enum MarkdownBlockParser {
    public static func parse(_ raw: String) -> [MarkdownBlock] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll(keepingCapacity: true)
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Blank line separates paragraphs
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = openingFence(trimmed) {
                flushParagraph()
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let candidate = lines[i].trimmingCharacters(in: .whitespaces)
                    if isClosingFence(candidate, marker: fence.marker, minLength: fence.length) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                flushParagraph()
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 3. ATX Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qTrim.hasPrefix(">") else { break }
                    var content = String(qTrim.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 5. Unordered bullet list (- / * / •)
            if let bullet = parseBullet(line) {
                flushParagraph()
                blocks.append(.bulletItem(indent: bullet.indent, text: bullet.text))
                i += 1
                continue
            }

            // 6. Ordered list (1. / 2) )
            if let ordered = parseOrdered(line) {
                flushParagraph()
                blocks.append(.orderedItem(number: ordered.number, indent: ordered.indent, text: ordered.text))
                i += 1
                continue
            }

            paragraphLines.append(line)
            i += 1
        }

        flushParagraph()
        return blocks
    }

    // MARK: - Line Matchers

    private static func openingFence(_ trimmed: String) -> (marker: Character, length: Int, language: String?)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
        // Inline triple-backtick code on a single line (e.g. ```foo```) is NOT a fenced block.
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (first, count, lang?.isEmpty == false ? lang : nil)
    }

    private static func isClosingFence(_ trimmed: String, marker: Character, minLength: Int) -> Bool {
        guard trimmed.first == marker else { return false }
        let count = trimmed.prefix(while: { $0 == marker }).count
        return count >= minLength && trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func leadingIndentLevel(_ line: String) -> (spaces: Int, rest: Substring) {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            if line[idx] == " " { spaces += 1 }
            else if line[idx] == "\t" { spaces += 2 }
            else { break }
            idx = line.index(after: idx)
        }
        return (spaces / 2, line[idx...])
    }

    private static func parseBullet(_ line: String) -> (indent: Int, text: String)? {
        let (indent, rest) = leadingIndentLevel(line)
        guard let first = rest.first, first == "-" || first == "*" || first == "•" else { return nil }
        let after = rest.dropFirst()
        guard after.first == " " else { return nil }
        return (min(indent, 3), after.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    private static func parseOrdered(_ line: String) -> (number: String, indent: Int, text: String)? {
        let (indent, rest) = leadingIndentLevel(line)
        let digits = rest.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 4 else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard let sep = afterDigits.first, sep == "." || sep == ")" else { return nil }
        let afterSep = afterDigits.dropFirst()
        guard afterSep.first == " " else { return nil }
        return (String(digits), min(indent, 3), afterSep.dropFirst().trimmingCharacters(in: .whitespaces))
    }
}
