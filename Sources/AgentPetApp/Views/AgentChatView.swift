import AppKit
import SwiftUI
import AgentPetCore

/// Floating resizable mini conversation drawer with live transcript sync, model switcher,
/// FIFO send queue, live replying / approval indicators, and quick terminal keys.
struct AgentChatView: View {
    @ObservedObject var store: AgentChatSessionStore
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onClose: () -> Void
    var onResizeFinished: (NSSize) -> Void = { _ in }
    var onResetSize: () -> Void = {}

    @State private var draftText = ""
    @State private var isEditingCustomModel = false
    @State private var customModelDraft = ""
    @FocusState private var isInputFocused: Bool
    @FocusState private var isCustomModelFocused: Bool

    private var accentColor: Color { store.agent.theme.accentColor.swiftUIColor }
    private var primaryColor: Color { store.agent.theme.bodyPrimary.swiftUIColor }

    private var statusColor: Color {
        switch store.agent.state {
        case .working: return Color(hex: 0x47E08A)
        case .waiting: return Color(hex: 0xFFC738)
        case .idle:    return Color(hex: 0x9EB3D6)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(Color.white.opacity(0.08))
            modelSwitcherBar
            Divider().background(Color.white.opacity(0.12))
            messageList
            if let error = store.errorMessage { errorBanner(error) }
            if store.deliveryChannel.supportsQuickKeys { quickKeyBar }
            Divider().background(Color.white.opacity(0.12))
            composerBar
        }
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 340, maxHeight: .infinity)
        .glassWindowChrome(stroke: accentColor.opacity(0.42))
        .overlay(alignment: .bottomTrailing) {
            ChatResizeGrip(onResizeFinished: onResizeFinished, onResetSize: onResetSize).padding(3)
        }
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                isInputFocused = true
            }
        }
    }

    // MARK: - Header & Model Switcher

    private var headerBar: some View {
        HStack(spacing: 8) {
            AgentCharacterView(agent: store.agent).scaleEffect(0.54).frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(store.agent.projectLabel)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundColor(.white).lineLimit(1)
                    Circle().fill(store.isAgentReplying ? Color(hex: 0x47E68F) : statusColor).frame(width: 6, height: 6)
                }
                HStack(spacing: 5) {
                    Text(store.agent.cliDisplayName).font(.system(size: 10, weight: .medium)).foregroundColor(accentColor)
                    Text("· PID \(store.agent.pid)").font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.55))
                }
            }

            Spacer(minLength: 4)

            Button(action: { onFocusHost(store.agent) }) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.forward.app.fill").font(.system(size: 10.5))
                    Text("跳轉").font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.92))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .glassPill(fill: Color.white.opacity(0.12), stroke: Color.white.opacity(0.18))
            }
            .buttonStyle(.plain)
            .help("跳轉至所屬 Terminal / IDE 視窗")

            Button(action: { onOpenInIDE(store.agent) }) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white.opacity(0.75))
                    .frame(width: 24, height: 24).background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("用 IDE 開啟 / 聚焦此專案（未開 IDE 時可選擇）")

            GlassCloseButton(helpText: "關閉對話視窗 (Esc)", action: onClose)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.white.opacity(0.03))
    }

    private var modelSwitcherBar: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Menu {
                    ForEach(AgentModelCatalog.allOptions(for: store.agent.providerId)) { option in
                        Button(action: { isEditingCustomModel = false; store.switchModel(to: option.id) }) {
                            let suffix = option.detail.isEmpty ? "" : " — \(option.detail)"
                            Text((isCurrentModelOption(option) ? "✓ " : "") + option.label + suffix)
                        }
                    }
                    Divider()
                    Button("自訂 Model ID...") {
                        customModelDraft = store.effectiveModel ?? ""
                        isEditingCustomModel = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            isCustomModelFocused = true
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu").font(.system(size: 9.5, weight: .semibold)).foregroundColor(accentColor)
                        Text("Model: \(store.effectiveModelDisplay)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundColor(.white.opacity(0.92)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundColor(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .glassPill(stroke: accentColor.opacity(0.38))
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("切換此 Agent 使用的模型")

                Spacer(minLength: 4)

                Text(store.isBackgroundManagedTmux ? "安全重啟切換" : (store.deliveryChannel.isLiveOriginalProcess ? "外部終端執行中" : "續聊指定模型"))
                    .font(.system(size: 9.5, design: .rounded)).foregroundColor(.white.opacity(0.45))
            }

            if isEditingCustomModel {
                HStack(spacing: 6) {
                    TextField("輸入 Model ID（如 opus / gpt-5.4）", text: $customModelDraft)
                        .textFieldStyle(.plain).font(.system(size: 11, design: .monospaced)).foregroundColor(.white)
                        .focused($isCustomModelFocused).onSubmit(applyCustomModel)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .glassBox(radius: 6, fill: Color.white.opacity(0.09), stroke: accentColor.opacity(0.65))

                    Button("套用", action: applyCustomModel)
                        .buttonStyle(.plain).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(primaryColor))

                    Button(action: { isEditingCustomModel = false }) {
                        Image(systemName: "xmark").font(.system(size: 9.5, weight: .bold)).foregroundColor(.white.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Color.white.opacity(0.02))
    }

    private func isCurrentModelOption(_ option: AgentModelOption) -> Bool {
        let current = store.effectiveModel?.lowercased() ?? ""
        return option.isDefault ? current.isEmpty : (current == option.id.lowercased() || current.contains(option.id.lowercased()))
    }

    private func applyCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingCustomModel = false
        if !trimmed.isEmpty { store.switchModel(to: trimmed) }
    }

    // MARK: - Message List

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if store.messages.isEmpty && store.pendingMessages.isEmpty && !store.isAgentReplying && !store.isWaitingApproval {
                        VStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 22)).foregroundColor(.white.opacity(0.28))
                            Text("尚無對話紀錄").font(.system(size: 12, weight: .semibold)).foregroundColor(.white.opacity(0.60))
                            Text(store.deliveryChannel.isLiveOriginalProcess
                                 ? "輸入訊息將排隊依序送進終端機並即時同步。"
                                 : "可直接於下方輸入訊息，透過 `--resume` 開始續聊。")
                                .font(.system(size: 10.5)).foregroundColor(.white.opacity(0.42)).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 44)
                    } else {
                        ForEach(store.messages) { msg in
                            ChatBubbleRow(message: msg, accent: primaryColor).id(msg.id)
                        }
                    }

                    ForEach(store.pendingMessages) { pending in
                        PendingOutgoingBubble(
                            item: pending, accent: primaryColor,
                            onRetry: { store.retryPendingMessage(id: pending.id) },
                            onDismiss: { store.dismissPendingMessage(id: pending.id) }
                        )
                        .id("pending-\(pending.id)")
                    }

                    if store.isAgentReplying {
                        AgentReplyingBubble(statusText: store.replyingStatusText, streamingText: store.streamingReply, startedAt: store.replyStartedAt)
                            .id("agent-replying-bubble")
                    } else if store.isWaitingApproval {
                        AgentApprovalBubble(
                            detail: store.waitingApprovalText,
                            supportsQuickKeys: store.deliveryChannel.supportsQuickKeys,
                            onApprove: { store.sendQuickKey(.confirmEnter) },
                            onEscape: { store.sendQuickKey(.escape) }
                        )
                        .id("agent-approval-bubble")
                    }

                    Color.clear.frame(height: 1).id("chat-bottom-anchor")
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .onAppear { if store.hasLoadedInitialHistory { scrollToBottom(proxy: proxy, animated: false) } }
            .onChange(of: store.hasLoadedInitialHistory) { loaded in
                if loaded {
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 20_000_000); scrollToBottom(proxy: proxy, animated: false) }
                }
            }
            .onChange(of: store.messages.last?.id) { _ in if store.hasLoadedInitialHistory { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.pendingMessages.count) { _ in scrollToBottom(proxy: proxy, animated: true) }
            .onChange(of: store.isAgentReplying) { active in if active { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.isWaitingApproval) { active in if active { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.streamingReply.count) { count in if count > 0 { scrollToBottom(proxy: proxy, animated: false) } }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("chat-bottom-anchor", anchor: .bottom) } }
        else { proxy.scrollTo("chat-bottom-anchor", anchor: .bottom) }
    }

    // MARK: - Quick Keys, Error Banner & Composer

    private var quickKeyBar: some View {
        let highlight = (store.agent.state == .waiting)
        return HStack(spacing: 6) {
            quickKeyButton(.confirmEnter, tint: highlight ? Color(hex: 0x3DD680) : nil)
            quickKeyButton(.yes, tint: nil)
            quickKeyButton(.no, tint: nil)
            Spacer(minLength: 4)
            quickKeyButton(.escape, tint: Color(hex: 0xFF7A6B))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(highlight ? Color(hex: 0xFFC738, opacity: 0.08) : Color.white.opacity(0.025))
    }

    private func quickKeyButton(_ key: QuickTerminalKey, tint: Color?) -> some View {
        Button(action: { store.sendQuickKey(key) }) {
            Text(key.label)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(tint ?? .white.opacity(0.84))
                .padding(.horizontal, 8).padding(.vertical, 3.5)
                .glassPill(fill: (tint ?? .white).opacity(tint == nil ? 0.09 : 0.16), stroke: (tint ?? .white).opacity(tint == nil ? 0.14 : 0.42))
        }
        .buttonStyle(.plain)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFF7A6B))
            Text(message).font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFFC7BF)).lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color(hex: 0x731F1F, opacity: 0.6))
    }

    private var composerBar: some View {
        VStack(spacing: 5) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    store.deliveryChannel.isLiveOriginalProcess ? "輸入訊息（Enter 直接送進原視窗）..." : "輸入訊息（Enter 透過 --resume 送出）...",
                    text: $draftText, axis: .vertical
                )
                .textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(.white).lineLimit(1...4)
                .focused($isInputFocused).onSubmit(submitDraft)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .glassBox(radius: 9, fill: Color.white.opacity(0.08), stroke: isInputFocused ? accentColor.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 1)

                if store.isSending {
                    Button(action: { store.cancelSending() }) {
                        Image(systemName: "stop.circle.fill").font(.system(size: 22)).foregroundColor(Color(hex: 0xFF6B66))
                    }.buttonStyle(.plain).help("停止目前回覆")
                } else {
                    let isEmpty = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button(action: submitDraft) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22))
                            .foregroundColor(isEmpty ? .white.opacity(0.25) : accentColor)
                    }.buttonStyle(.plain).disabled(isEmpty).help("送出訊息")
                }
            }

            HStack(spacing: 5) {
                if store.deliveryChannel.isLiveOriginalProcess {
                    Circle().fill(Color(hex: 0x47E08A)).frame(width: 5.5, height: 5.5)
                    Text(store.deliveryChannel.badgeLabel).foregroundColor(Color(hex: 0x8FF0B8))
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 8.5))
                    if let sid = store.sessionId, !sid.isEmpty {
                        Text("--resume \(sid.count > 10 ? String(sid.prefix(10)) + "…" : sid)")
                    } else {
                        Text("--continue")
                    }
                }
                Spacer(minLength: 4)
                if let feedback = store.quickActionFeedback {
                    Text(feedback).foregroundColor(accentColor).lineLimit(1)
                } else {
                    Text(store.agent.statusDetail).lineLimit(1)
                }
            }
            .padding(.trailing, 14)
            .font(.system(size: 9.5, design: .monospaced)).foregroundColor(.white.opacity(0.48))
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.white.opacity(0.02))
    }

    private func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftText = ""
        store.sendMessage(text)
    }
}

// MARK: - Chat Bubbles

private struct PendingOutgoingBubble: View {
    let item: PendingOutgoingMessage
    let accent: Color
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 4) {
                Text(item.text).font(.system(size: 11.5)).foregroundColor(.white).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .glassBox(
                        radius: 11,
                        fill: item.state.isFailed ? Color(hex: 0x8C2929, opacity: 0.92) : accent.opacity(0.70),
                        stroke: item.state.isFailed ? Color(hex: 0xFF736B, opacity: 0.85) : Color.white.opacity(0.18)
                    )
                HStack(spacing: 6) {
                    if case .sending = item.state { ProgressView().controlSize(.mini).scaleEffect(0.6) }
                    Text(item.state.statusLabel).font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundColor(item.state.isFailed ? Color(hex: 0xFF948C) : .white.opacity(0.50))
                    if item.state.isFailed {
                        Button("重試", action: onRetry).buttonStyle(.plain).font(.system(size: 9.5, weight: .bold)).foregroundColor(Color(hex: 0x85D9FF))
                        Button("移除", action: onDismiss).buttonStyle(.plain).font(.system(size: 9.5, weight: .medium)).foregroundColor(.white.opacity(0.55))
                    }
                }
            }
        }
    }
}

private struct ChatBubbleRow: View {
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
                Text(message.text).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.93)).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .glassBox(radius: 11, fill: Color.white.opacity(0.09), stroke: Color.white.opacity(0.10), lineWidth: 0.7)
                Spacer(minLength: 28)
            }
        case .tool:
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver.fill").font(.system(size: 9)).foregroundColor(.white.opacity(0.55))
                Text(message.text).font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.68)).lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, 8).padding(.vertical, 3.5)
            .background(Capsule().fill(Color.white.opacity(0.06)))
        case .system:
            Text(message.text).font(.system(size: 10)).foregroundColor(.white.opacity(0.50)).frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

private struct AgentReplyingBubble: View {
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
                    Text(streamingText).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.92)).textSelection(.enabled)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .glassBox(radius: 11, fill: Color(hex: 0x143324, opacity: 0.78), stroke: Color(hex: 0x4DE694, opacity: 0.55), lineWidth: 1)
            Spacer(minLength: 28)
        }
    }
}

private struct AgentApprovalBubble: View {
    let detail: String
    let supportsQuickKeys: Bool
    let onApprove: () -> Void
    let onEscape: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "hand.raised.fill").font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFFCC40))
                    Text("Agent 等待你確認").font(.system(size: 10.5, weight: .bold, design: .rounded)).foregroundColor(Color(hex: 0xFFDB73))
                }
                Text(detail).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.84)).lineLimit(3)
                if supportsQuickKeys {
                    HStack(spacing: 6) {
                        Button(action: onApprove) {
                            Text("✓ 同意 (Enter)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(.white)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(Capsule().fill(Color(hex: 0x33AD6B)))
                        }.buttonStyle(.plain)
                        Button(action: onEscape) {
                            Text("Esc 取消").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundColor(Color(hex: 0xFFA699))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Capsule().fill(Color.white.opacity(0.10)))
                        }.buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .glassBox(radius: 11, fill: Color(hex: 0x47330F, opacity: 0.82), stroke: Color(hex: 0xFFC738, opacity: 0.55), lineWidth: 1)
            Spacer(minLength: 28)
        }
    }
}

// MARK: - Bottom-Right Corner Resize Grip

private struct ChatResizeGrip: View {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 13, y: 5)); p.addLine(to: CGPoint(x: 5, y: 13))
                p.move(to: CGPoint(x: 13, y: 9)); p.addLine(to: CGPoint(x: 9, y: 13))
                p.move(to: CGPoint(x: 13, y: 12.5)); p.addLine(to: CGPoint(x: 12.5, y: 13))
            }
            .stroke(Color.white.opacity(isHovered ? 0.65 : 0.28), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            WindowResizeHandleOverlay(onResizeFinished: onResizeFinished, onResetSize: onResetSize)
        }
        .frame(width: 16, height: 16)
        .onHover { isHovered = $0 }
        .help("拖曳邊緣或右下角調整大小（雙擊恢復預設大小）")
    }
}

private struct WindowResizeHandleOverlay: NSViewRepresentable {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void

    func makeNSView(context: Context) -> ResizeDragNSView {
        let v = ResizeDragNSView()
        v.onResizeFinished = onResizeFinished; v.onResetSize = onResetSize
        return v
    }

    func updateNSView(_ nsView: ResizeDragNSView, context: Context) {
        nsView.onResizeFinished = onResizeFinished; nsView.onResetSize = onResetSize
    }

    final class ResizeDragNSView: NSView {
        var onResizeFinished: ((NSSize) -> Void)?
        var onResetSize: (() -> Void)?
        private var startMouse: NSPoint = .zero
        private var startFrame: NSRect = .zero
        private var isDragging = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { isDragging = false; onResetSize?(); return }
            guard let window else { return }
            isDragging = true; startMouse = NSEvent.mouseLocation; startFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let window else { return }
            let cur = NSEvent.mouseLocation
            let w = min(max(startFrame.width + (cur.x - startMouse.x), window.minSize.width), window.maxSize.width)
            let h = min(max(startFrame.height + (startMouse.y - cur.y), window.minSize.height), window.maxSize.height)
            window.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - h, width: w, height: h), display: true)
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            if let window { onResizeFinished?(window.frame.size) }
        }
    }
}
