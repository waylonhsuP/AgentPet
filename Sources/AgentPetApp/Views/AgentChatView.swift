import AppKit
import SwiftUI
import AgentPetCore

/// Floating mini conversation drawer showing live read-only transcript messages,
/// direct `tmux` / `iTerm2` / `Terminal` injection (with quick approval keys),
/// and automatic headless `--resume` fallback.
struct AgentChatView: View {
    @ObservedObject var store: AgentChatSessionStore
    let onFocusHost: (AgentInstance) -> Void
    let onOpenInIDE: (AgentInstance) -> Void
    let onClose: () -> Void
    var onResizeFinished: (NSSize) -> Void = { _ in }
    var onResetSize: () -> Void = {}

    @State private var draftText: String = ""
    @State private var isEditingCustomModel: Bool = false
    @State private var customModelDraft: String = ""
    @FocusState private var isInputFocused: Bool
    @FocusState private var isCustomModelFocused: Bool

    private var statusColor: Color {
        switch store.agent.state {
        case .working: return Color(red: 0.28, green: 0.88, blue: 0.54)
        case .waiting: return Color(red: 1.0, green: 0.78, blue: 0.22)
        case .idle: return Color(red: 0.62, green: 0.70, blue: 0.84)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(Color.white.opacity(0.08))
            modelSwitcherBar
            Divider().background(Color.white.opacity(0.12))
            messageList
            if let error = store.errorMessage {
                errorBanner(error)
            }
            if store.deliveryChannel.supportsQuickKeys {
                quickKeyBar
            }
            Divider().background(Color.white.opacity(0.12))
            composerBar
        }
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 340, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.09, green: 0.10, blue: 0.14).opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(store.agent.theme.accentColor.swiftUIColor.opacity(0.42), lineWidth: 1)
                )
        )
        .overlay(alignment: .bottomTrailing) {
            ChatResizeGrip(
                onResizeFinished: onResizeFinished,
                onResetSize: onResetSize
            )
            .padding(3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                isInputFocused = true
            }
        }
    }

    // MARK: - Model Switcher Bar

    private var modelSwitcherBar: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Menu {
                    let options = AgentModelCatalog.allOptions(for: store.agent.providerId)
                    ForEach(options) { option in
                        Button(action: {
                            isEditingCustomModel = false
                            store.switchModel(to: option.id)
                        }) {
                            let isCurrent = isCurrentModelOption(option)
                            let suffix = option.detail.isEmpty ? "" : " — \(option.detail)"
                            Text((isCurrent ? "✓ " : "") + option.label + suffix)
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
                        Image(systemName: "cpu")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(store.agent.theme.accentColor.swiftUIColor)

                        Text("Model: \(store.effectiveModelDisplay)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(1)

                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                Capsule()
                                    .strokeBorder(store.agent.theme.accentColor.swiftUIColor.opacity(0.38), lineWidth: 0.8)
                            )
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("切換此 Agent 使用的模型")

                Spacer(minLength: 4)

                Text(
                    store.isBackgroundManagedTmux
                        ? "安全重啟切換"
                        : (store.deliveryChannel.isLiveOriginalProcess ? "外部終端執行中" : "續聊指定模型")
                )
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundColor(.white.opacity(0.45))
            }

            if isEditingCustomModel {
                HStack(spacing: 6) {
                    TextField("輸入 Model ID（如 opus / gpt-5.4）", text: $customModelDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white)
                        .focused($isCustomModelFocused)
                        .onSubmit {
                            applyCustomModel()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.09))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(store.agent.theme.accentColor.swiftUIColor.opacity(0.65), lineWidth: 0.9)
                                )
                        )

                    Button("套用") {
                        applyCustomModel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(store.agent.theme.bodyPrimary.swiftUIColor)
                    )

                    Button(action: { isEditingCustomModel = false }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.white.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.02))
    }

    private func isCurrentModelOption(_ option: AgentModelOption) -> Bool {
        let current = store.effectiveModel?.lowercased() ?? ""
        if option.isDefault {
            return current.isEmpty
        }
        return current == option.id.lowercased() || current.contains(option.id.lowercased())
    }

    private func applyCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingCustomModel = false
        if !trimmed.isEmpty {
            store.switchModel(to: trimmed)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            AgentCharacterView(agent: store.agent)
                .scaleEffect(0.54)
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(store.agent.projectLabel)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    Circle()
                        .fill(store.isAgentReplying ? Color(red: 0.28, green: 0.90, blue: 0.56) : statusColor)
                        .frame(width: 6, height: 6)
                }

                HStack(spacing: 5) {
                    Text(store.agent.cliDisplayName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(store.agent.theme.accentColor.swiftUIColor)

                    Text("· PID \(store.agent.pid)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.55))
                }
            }

            Spacer(minLength: 4)

            // Jump to owning Terminal / IDE window
            Button(action: { onFocusHost(store.agent) }) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.forward.app.fill")
                        .font(.system(size: 10.5))
                    Text("跳轉")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.92))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.12))
                        .overlay(
                            Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                        )
                )
            }
            .buttonStyle(.plain)
            .help("跳轉至所屬 Terminal / IDE 視窗")

            // Generic IDE open/focus button (prompts to choose IDE if none is running)
            Button(action: { onOpenInIDE(store.agent) }) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("用 IDE 開啟 / 聚焦此專案（未開 IDE 時可選擇）")

            // Close drawer button
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.72))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("關閉對話視窗 (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.03))
    }

    // MARK: - Message List

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Use eager VStack (not LazyVStack) so macOS computes exact bubble heights up-front
                // and `scrollTo` never bounces or jumps due to lazy height estimation.
                VStack(alignment: .leading, spacing: 8) {
                    if store.messages.isEmpty && store.pendingMessages.isEmpty && !store.isAgentReplying && !store.isWaitingApproval {
                        VStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 22))
                                .foregroundColor(.white.opacity(0.28))
                            Text("尚無對話紀錄")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white.opacity(0.60))
                            Text(
                                store.deliveryChannel.isLiveOriginalProcess
                                    ? "輸入訊息將排隊依序送進終端機並即時同步。"
                                    : "可直接於下方輸入訊息，透過 `--resume` 開始續聊。"
                            )
                            .font(.system(size: 10.5))
                            .foregroundColor(.white.opacity(0.42))
                            .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                    } else {
                        ForEach(store.messages) { msg in
                            ChatBubbleRow(message: msg, accent: store.agent.theme.bodyPrimary.swiftUIColor)
                                .id(msg.id)
                        }
                    }

                    ForEach(store.pendingMessages) { pending in
                        PendingOutgoingBubble(
                            item: pending,
                            accent: store.agent.theme.bodyPrimary.swiftUIColor,
                            onRetry: { store.retryPendingMessage(id: pending.id) },
                            onDismiss: { store.dismissPendingMessage(id: pending.id) }
                        )
                        .id("pending-\(pending.id)")
                    }

                    if store.isAgentReplying {
                        AgentReplyingBubble(
                            statusText: store.replyingStatusText,
                            streamingText: store.streamingReply,
                            startedAt: store.replyStartedAt,
                            accent: store.agent.theme.accentColor.swiftUIColor
                        )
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

                    Color.clear
                        .frame(height: 1)
                        .id("chat-bottom-anchor")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .onAppear {
                if store.hasLoadedInitialHistory {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.hasLoadedInitialHistory) { loaded in
                if loaded {
                    // Single non-animated jump once initial transcript finishes loading.
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        scrollToBottom(proxy: proxy, animated: false)
                    }
                }
            }
            .onChange(of: store.messages.last?.id) { _ in
                guard store.hasLoadedInitialHistory else { return }
                scrollToBottom(proxy: proxy, animated: false)
            }
            .onChange(of: store.pendingMessages.count) { count in
                if count > 0 {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.isAgentReplying) { replying in
                if replying {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.isWaitingApproval) { waiting in
                if waiting {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.streamingReply) { reply in
                if !reply.isEmpty {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.deliveryChannel) { _ in
                if store.hasLoadedInitialHistory {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        scrollToBottom(proxy: proxy, animated: false)
                    }
                }
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
            }
        }
    }

    // MARK: - Quick Interactive Key Controls (tmux / iTerm2 / Terminal)

    private var quickKeyBar: some View {
        let highlightConfirm = (store.agent.state == .waiting)
        return HStack(spacing: 6) {
            quickKeyButton(.confirmEnter, tint: highlightConfirm ? Color(red: 0.24, green: 0.84, blue: 0.50) : nil)
            quickKeyButton(.yes, tint: nil)
            quickKeyButton(.no, tint: nil)
            Spacer(minLength: 4)
            quickKeyButton(.escape, tint: Color(red: 1.0, green: 0.48, blue: 0.42))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            highlightConfirm
                ? Color(red: 1.0, green: 0.78, blue: 0.22).opacity(0.08)
                : Color.white.opacity(0.025)
        )
    }

    private func quickKeyButton(_ key: QuickTerminalKey, tint: Color?) -> some View {
        Button(action: { store.sendQuickKey(key) }) {
            Text(key.label)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(tint ?? Color.white.opacity(0.84))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill((tint ?? Color.white).opacity(tint == nil ? 0.09 : 0.16))
                        .overlay(
                            Capsule()
                                .strokeBorder((tint ?? Color.white).opacity(tint == nil ? 0.14 : 0.42), lineWidth: 0.8)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundColor(Color(red: 1.0, green: 0.48, blue: 0.42))
            Text(message)
                .font(.system(size: 10.5))
                .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.75))
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(red: 0.45, green: 0.12, blue: 0.12).opacity(0.6))
    }

    // MARK: - Composer Bar

    private var composerBar: some View {
        VStack(spacing: 5) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    store.deliveryChannel.isLiveOriginalProcess
                        ? "輸入訊息（Enter 直接送進原視窗）..."
                        : "輸入訊息（Enter 透過 --resume 送出）...",
                    text: $draftText,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(.white)
                .lineLimit(1...4)
                .focused($isInputFocused)
                .onSubmit {
                    submitDraft()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    isInputFocused
                                        ? store.agent.theme.accentColor.swiftUIColor.opacity(0.75)
                                        : Color.white.opacity(0.14),
                                    lineWidth: 1
                                )
                        )
                )

                if store.isSending {
                    Button(action: { store.cancelSending() }) {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(Color(red: 1.0, green: 0.42, blue: 0.40))
                    }
                    .buttonStyle(.plain)
                    .help("停止目前回覆")
                } else {
                    Button(action: submitDraft) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(
                                draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.white.opacity(0.25)
                                    : store.agent.theme.accentColor.swiftUIColor
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("送出訊息")
                }
            }

            HStack(spacing: 5) {
                if store.deliveryChannel.isLiveOriginalProcess {
                    Circle()
                        .fill(Color(red: 0.28, green: 0.88, blue: 0.54))
                        .frame(width: 5.5, height: 5.5)
                    Text(store.deliveryChannel.badgeLabel)
                        .foregroundColor(Color(red: 0.56, green: 0.94, blue: 0.72))
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 8.5))
                    if let sid = store.sessionId, !sid.isEmpty {
                        let shortSid = sid.count > 10 ? String(sid.prefix(10)) + "…" : sid
                        Text("--resume \(shortSid)")
                    } else {
                        Text("--continue")
                    }
                }

                Spacer(minLength: 4)

                if let feedback = store.quickActionFeedback {
                    Text(feedback)
                        .foregroundColor(store.agent.theme.accentColor.swiftUIColor)
                        .lineLimit(1)
                } else {
                    Text(store.agent.statusDetail)
                        .lineLimit(1)
                }
            }
            .padding(.trailing, 14)
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundColor(.white.opacity(0.48))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.02))
    }

    private func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftText = ""
        store.sendMessage(text)
    }
}

private struct PendingOutgoingBubble: View {
    let item: PendingOutgoingMessage
    let accent: Color
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 4) {
                Text(item.text)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                item.state.isFailed
                                    ? Color(red: 0.55, green: 0.16, blue: 0.16).opacity(0.92)
                                    : accent.opacity(0.70)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(
                                        item.state.isFailed
                                            ? Color(red: 1.0, green: 0.45, blue: 0.42).opacity(0.85)
                                            : Color.white.opacity(0.18),
                                        lineWidth: 0.9
                                    )
                            )
                    )

                HStack(spacing: 6) {
                    if case .sending = item.state {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.6)
                    }
                    Text(item.state.statusLabel)
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundColor(
                            item.state.isFailed
                                ? Color(red: 1.0, green: 0.58, blue: 0.55)
                                : Color.white.opacity(0.50)
                        )

                    if item.state.isFailed {
                        Button("重試", action: onRetry)
                            .buttonStyle(.plain)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(Color(red: 0.52, green: 0.85, blue: 1.0))

                        Button("移除", action: onDismiss)
                            .buttonStyle(.plain)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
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
                Text(message.text)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(accent.opacity(0.78))
                    )
            }

        case .assistant:
            HStack {
                Text(message.text)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.93))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.white.opacity(0.09))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7)
                            )
                    )
                Spacer(minLength: 28)
            }

        case .tool:
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.55))
                Text(message.text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.06))
            )

        case .system:
            Text(message.text)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.50))
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

private struct AgentReplyingBubble: View {
    let statusText: String
    let streamingText: String
    let startedAt: Date?
    let accent: Color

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
                                Circle()
                                    .fill(Color(red: 0.30, green: 0.92, blue: 0.58))
                                    .frame(width: 5, height: 5)
                                    .opacity(active ? 1.0 : 0.32)
                                    .offset(y: active ? -2 : 0)
                            }
                        }

                        Text(elapsed > 0 ? "Agent 回覆中 · \(elapsed)s" : "Agent 回覆中")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundColor(Color(red: 0.54, green: 0.96, blue: 0.72))
                    }
                }

                if !statusText.isEmpty {
                    Text(statusText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.68))
                        .lineLimit(2)
                }

                if !streamingText.isEmpty {
                    Text(streamingText)
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.92))
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(red: 0.08, green: 0.20, blue: 0.14).opacity(0.78))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color(red: 0.30, green: 0.90, blue: 0.58).opacity(0.55), lineWidth: 1.0)
                    )
            )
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
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(red: 1.0, green: 0.80, blue: 0.25))
                    Text("Agent 等待你確認")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundColor(Color(red: 1.0, green: 0.86, blue: 0.45))
                }

                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.84))
                    .lineLimit(3)

                if supportsQuickKeys {
                    HStack(spacing: 6) {
                        Button(action: onApprove) {
                            Text("✓ 同意 (Enter)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.20, green: 0.68, blue: 0.42))
                                )
                        }
                        .buttonStyle(.plain)

                        Button(action: onEscape) {
                            Text("Esc 取消")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundColor(Color(red: 1.0, green: 0.65, blue: 0.60))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(Color.white.opacity(0.10))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(red: 0.28, green: 0.20, blue: 0.06).opacity(0.82))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color(red: 1.0, green: 0.78, blue: 0.22).opacity(0.55), lineWidth: 1.0)
                    )
            )
            Spacer(minLength: 28)
        }
    }
}

/// Subtle bottom-right diagonal resize grip overlaid on the borderless chat panel.
/// Drag to resize freely (top-left anchored); double-click to reset to default size.
private struct ChatResizeGrip: View {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        ZStack {
            Path { path in
                // Three crisp diagonal grip lines in the bottom-right corner.
                path.move(to: CGPoint(x: 13, y: 5))
                path.addLine(to: CGPoint(x: 5, y: 13))
                path.move(to: CGPoint(x: 13, y: 9))
                path.addLine(to: CGPoint(x: 9, y: 13))
                path.move(to: CGPoint(x: 13, y: 12.5))
                path.addLine(to: CGPoint(x: 12.5, y: 13))
            }
            .stroke(
                Color.white.opacity(isHovered ? 0.65 : 0.28),
                style: StrokeStyle(lineWidth: 1.15, lineCap: .round)
            )

            WindowResizeHandleOverlay(
                onResizeFinished: onResizeFinished,
                onResetSize: onResetSize
            )
        }
        .frame(width: 16, height: 16)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("拖曳邊緣或右下角調整大小（雙擊恢復預設大小）")
    }
}

private struct WindowResizeHandleOverlay: NSViewRepresentable {
    let onResizeFinished: (NSSize) -> Void
    let onResetSize: () -> Void

    func makeNSView(context: Context) -> ResizeDragNSView {
        let view = ResizeDragNSView()
        view.onResizeFinished = onResizeFinished
        view.onResetSize = onResetSize
        return view
    }

    func updateNSView(_ nsView: ResizeDragNSView, context: Context) {
        nsView.onResizeFinished = onResizeFinished
        nsView.onResetSize = onResetSize
    }

    final class ResizeDragNSView: NSView {
        var onResizeFinished: ((NSSize) -> Void)?
        var onResetSize: (() -> Void)?

        private var startMouseScreen: NSPoint = .zero
        private var startWindowFrame: NSRect = .zero
        private var isDragging: Bool = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                isDragging = false
                onResetSize?()
                return
            }
            guard let window else { return }
            isDragging = true
            startMouseScreen = NSEvent.mouseLocation
            startWindowFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let window else { return }
            let current = NSEvent.mouseLocation
            let dx = current.x - startMouseScreen.x
            let dy = startMouseScreen.y - current.y

            let minSize = window.minSize
            let maxSize = window.maxSize
            let clampedWidth = min(max(startWindowFrame.width + dx, minSize.width), maxSize.width)
            let clampedHeight = min(max(startWindowFrame.height + dy, minSize.height), maxSize.height)
            let newOriginY = startWindowFrame.maxY - clampedHeight

            window.setFrame(
                NSRect(x: startWindowFrame.minX, y: newOriginY, width: clampedWidth, height: clampedHeight),
                display: true
            )
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            if let window {
                onResizeFinished?(window.frame.size)
            }
        }
    }
}
