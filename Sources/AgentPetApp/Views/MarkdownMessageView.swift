import AppKit
import SwiftUI
import AgentPetCore

/// Renders Markdown assistant replies with styled fenced code blocks (with 1-click copy),
/// clean bullet/numbered lists, headings, blockquotes, and rich inline bold/italic/code/links.
struct MarkdownMessageView: View {
    let text: String
    var baseColor: Color = .white.opacity(0.93)

    var body: some View {
        let blocks = MarkdownBlockParser.parse(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            let size: CGFloat = level == 1 ? 13.5 : (level == 2 ? 12.5 : 11.8)
            inlineMarkdownText(content, size: size, weight: .bold, color: .white)
                .padding(.top, 2)

        case .codeBlock(let language, let code):
            MarkdownCodeBlockView(language: language, code: code)

        case .bulletItem(let indent, let content):
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(Color(hex: 0x7AC7FF, opacity: 0.85))
                inlineMarkdownText(content, size: 11.5, weight: .regular, color: baseColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indent) * 12)

        case .orderedItem(let number, let indent, let content):
            HStack(alignment: .top, spacing: 5) {
                Text("\(number).")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(hex: 0x7AC7FF, opacity: 0.85))
                inlineMarkdownText(content, size: 11.5, weight: .regular, color: baseColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indent) * 12)

        case .blockquote(let content):
            HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 2.5)
                inlineMarkdownText(content, size: 11.2, weight: .regular, color: .white.opacity(0.75))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 1)

        case .thematicBreak:
            Divider().background(Color.white.opacity(0.16)).padding(.vertical, 2)

        case .paragraph(let content):
            inlineMarkdownText(content, size: 11.5, weight: .regular, color: baseColor)
        }
    }

    private func styledAttributedString(_ raw: String, size: CGFloat) -> AttributedString? {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard var attributed = try? AttributedString(markdown: raw, options: options) else { return nil }
        let runStyles: [(range: Range<AttributedString.Index>, intent: InlinePresentationIntent?, hasLink: Bool)] =
            attributed.runs.map { ($0.range, $0.inlinePresentationIntent, $0.link != nil) }
        for entry in runStyles {
            let intent = entry.intent ?? []
            let isBold = intent.contains(.stronglyEmphasized)
            if intent.contains(.code) {
                attributed[entry.range][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = Font.system(
                    size: max(10.5, size - 0.6),
                    weight: isBold ? .bold : .medium,
                    design: .monospaced
                )
                attributed[entry.range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(hex: 0x9EE7FF)
                attributed[entry.range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color.white.opacity(0.11)
            } else if entry.hasLink {
                attributed[entry.range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(hex: 0x7AC7FF)
            } else if isBold {
                attributed[entry.range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.white
            }
        }
        return attributed
    }

    @ViewBuilder
    private func inlineMarkdownText(_ raw: String, size: CGFloat, weight: Font.Weight, color: Color) -> some View {
        if let styled = styledAttributedString(raw, size: size) {
            Text(styled)
                .font(.system(size: size, weight: weight))
                .foregroundColor(color)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(raw)
                .font(.system(size: size, weight: weight))
                .foregroundColor(color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text((language?.isEmpty == false) ? language! : "code")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
                Button(action: copyCode) {
                    HStack(spacing: 3) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9, weight: .semibold))
                        Text(copied ? "已複製" : "複製")
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    }
                    .foregroundColor(copied ? Color(hex: 0x4DEB94) : .white.opacity(0.68))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(Color.white.opacity(0.05))

            Divider().background(Color.white.opacity(0.08))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: 10.8, design: .monospaced))
                    .foregroundColor(Color(hex: 0xE6F1FF))
                    .textSelection(.enabled)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .glassBox(radius: 8, fill: Color.black.opacity(0.42), stroke: Color.white.opacity(0.14), lineWidth: 0.8)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }
}
