import SwiftUI
import AgentPetCore

struct ChatBubbleRow: View {
    let message: ChatMessage
    let accent: Color

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 44)
                Text(message.text).font(.system(size: 11.5)).foregroundColor(.white).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(accent.opacity(0.78)))
            }
        case .assistant:
            HStack {
                MarkdownMessageView(text: message.text)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .glassBox(radius: 11, fill: Color.white.opacity(0.09), stroke: Color.white.opacity(0.10), lineWidth: 0.7)
                Spacer(minLength: 28)
            }
        case .tool:
            CollapsibleToolActivityRow(message: message)
        case .system:
            Text(message.text).font(.system(size: 10)).foregroundColor(.white.opacity(0.50)).frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

struct CollapsibleToolActivityRow: View {
    let message: ChatMessage
    @State private var isExpanded = false

    private var isQuestionTool: Bool {
        (message.toolName?.lowercased().contains("question") == true)
            || (message.toolName?.lowercased().contains("user_input") == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: { withAnimation(.easeOut(duration: 0.14)) { isExpanded.toggle() } }) {
                HStack(alignment: .center, spacing: 5) {
                    Image(systemName: isQuestionTool ? "questionmark.bubble.fill" : "wrench.and.screwdriver.fill")
                        .font(.system(size: 9))
                        .foregroundColor(isQuestionTool ? Color(hex: 0x7FE3FF).opacity(0.88) : .white.opacity(0.58))
                    if let toolName = message.toolName, !toolName.isEmpty {
                        Text(toolName)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: 0x9EE7FF))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.09)))
                    }
                    Text(message.text)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.74))
                        .lineLimit(isExpanded ? nil : (isQuestionTool ? 3 : 1))
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white.opacity(0.42))
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(message.text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.86))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.32)))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .glassBox(radius: 9, fill: Color.white.opacity(0.06), stroke: Color.white.opacity(0.10), lineWidth: 0.7)
    }
}

struct AgentReplyingBubble: View {
    let statusText: String
    let streamingText: String
    let startedAt: Date?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                TimelineView(.animation(minimumInterval: 0.28)) { timeline in
                    let tick = Int(floor(timeline.date.timeIntervalSinceReferenceDate * 3.5))
                    let elapsed = startedAt.map { max(0, Int(timeline.date.timeIntervalSince($0))) } ?? 0
                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { idx in
                                let active = (tick % 3) == idx
                                Circle().fill(Color(hex: 0x4DEB94)).frame(width: 5, height: 5)
                                    .opacity(active ? 1.0 : 0.32).offset(y: active ? -2 : 0)
                            }
                        }
                        Text(elapsed > 0 ? "Agent 回覆中 · \(elapsed)s" : "Agent 回覆中")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded)).foregroundColor(Color(hex: 0x8AF5B8))
                    }
                }
                if !statusText.isEmpty {
                    Text(statusText).font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.68)).lineLimit(2)
                }
                if !streamingText.isEmpty {
                    MarkdownMessageView(text: streamingText, baseColor: .white.opacity(0.92))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .glassBox(radius: 11, fill: Color(hex: 0x143324, opacity: 0.78), stroke: Color(hex: 0x4DE694, opacity: 0.55), lineWidth: 1)
            Spacer(minLength: 28)
        }
    }
}
