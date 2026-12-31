import AppKit
import SwiftUI
import AgentPetCore

/// Floating resizable mini conversation drawer for structured workers (live streaming,
/// model switcher, permission mode & Allow/Deny/Choice approvals) and external
/// terminal agents (live transcript + optional thin input injection + jump to host Terminal/IDE).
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
            Divider().background(Color.white.opacity(0.12))
            composerBar
        }
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 340, maxHeight: .infinity)
        .glassWindowChrome(stroke: accentColor.opacity(0.42))
        .overlay(alignment: .bottomTrailing) {
            ChatResizeGrip(onResizeFinished: onResizeFinished, onResetSize: onResetSize).padding(3)
        }
        .onAppear {
            if store.isStructuredWorker || store.canInjectExternalInput {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    isInputFocused = true
                }
            }
        }
        .onChange(of: store.canInjectExternalInput) { available in
            if available {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    isInputFocused = true
                }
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
                if store.isStructuredWorker {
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
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu").font(.system(size: 9.5, weight: .semibold)).foregroundColor(accentColor.opacity(0.8))
                        Text("Model: \(store.effectiveModelDisplay)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundColor(.white.opacity(0.75)).lineLimit(1)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .glassPill(fill: Color.white.opacity(0.05), stroke: Color.white.opacity(0.16))
                    .help("外部終端會話請跳轉回原終端切換模型")
                }

                Spacer(minLength: 4)

                if store.canChangePermissionMode {
                    permissionModeMenu
                } else if store.isOrchestratorWorker {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.shield.fill").font(.system(size: 8.5)).foregroundColor(Color(hex: 0xFFD066))
                        Text("MCP · 人工確認").font(.system(size: 9, weight: .semibold, design: .rounded)).foregroundColor(Color(hex: 0xFFE39E))
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .glassPill(fill: Color(hex: 0x453210, opacity: 0.45), stroke: Color(hex: 0xFFC738, opacity: 0.45), lineWidth: 0.8)
                    .help("由 MCP 主管派出的 Worker 固定維持人工確認安全原則")
                } else {
                    Text(store.isStructuredWorker ? "結構化協定連線中" : store.deliveryChannel.badgeLabel)
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundColor(store.canInjectExternalInput ? Color(hex: 0x8AF5B8).opacity(0.82) : .white.opacity(0.45))
                        .lineLimit(1)
                }
            }

            if store.isStructuredWorker && isEditingCustomModel {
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

    private var permissionModeMenu: some View {
        let mode = store.permissionMode
        let tint: Color = {
            switch mode {
            case .ask: return Color(hex: 0x73D9FF)
            case .acceptEdits: return Color(hex: 0x59E099)
            case .auto: return Color(hex: 0xB794FF)
            case .bypassAll: return Color(hex: 0xFFB84D)
            }
        }()
        let icon: String = {
            switch mode {
            case .ask: return "hand.raised.fill"
            case .acceptEdits: return "pencil.and.outline"
            case .auto: return "wand.and.stars"
            case .bypassAll: return "bolt.shield.fill"
            }
        }()
        return Menu {
            ForEach(AgentPermissionMode.options(for: store.agent.providerId), id: \.self) { option in
                Button(action: { store.setPermissionMode(option) }) {
                    Text((option == mode ? "✓ " : "") + "\(option.shortLabel) — \(option.detailLabel)")
                }
            }
        } label: {
            HStack(spacing: 4) {
                if store.isUpdatingPermissionMode {
                    ProgressView().controlSize(.mini).scaleEffect(0.55)
                } else {
                    Image(systemName: icon).font(.system(size: 8.5, weight: .semibold)).foregroundColor(tint)
                }
                Text(mode.shortLabel)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundColor(.white.opacity(0.55))
            }
            .padding(.horizontal, 7.5).padding(.vertical, 3)
            .glassPill(fill: tint.opacity(0.16), stroke: tint.opacity(0.48), lineWidth: 0.85)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .disabled(store.isUpdatingPermissionMode)
        .help("即時切換權限模式（僅影響手動啟動的 Agent；MCP Worker 固定維持人工確認）")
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
                    if store.messages.isEmpty && !store.isAgentReplying && store.pendingApproval == nil {
                        VStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 22)).foregroundColor(.white.opacity(0.28))
                            Text("尚無對話紀錄").font(.system(size: 12, weight: .semibold)).foregroundColor(.white.opacity(0.60))
                            Text(store.isStructuredWorker
                                 ? "可直接於下方輸入訊息，透過結構化協定即時串流互動。"
                                 : (store.canInjectExternalInput
                                    ? "已偵測到 \(store.deliveryChannel.shortChannelName)，可直接於下方送字或按快捷鍵。"
                                    : "外部終端對話紀錄將自動同步於此（唯讀檢視；如需接續歷史請由「+ 新增 Agent」啟動）。"))
                                .font(.system(size: 10.5)).foregroundColor(.white.opacity(0.42)).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 44)
                    } else {
                        ForEach(store.messages) { msg in
                            ChatBubbleRow(message: msg, accent: primaryColor).id(msg.id)
                        }
                    }

                    if let approval = store.pendingApproval {
                        StructuredApprovalCard(
                            request: approval,
                            pendingCount: store.pendingApprovalCount,
                            isSubmitting: store.isSubmittingApproval,
                            onAllow: { store.respondApproval(allow: true) },
                            onDeny: { store.respondApproval(allow: false) },
                            onSelectOption: { option in store.respondApproval(optionId: option.id) },
                            onDismiss: { store.dismissPendingApproval() }
                        )
                        .id("agent-structured-approval-bubble")
                    }

                    if store.isAgentReplying {
                        AgentReplyingBubble(statusText: store.replyingStatusText, streamingText: store.streamingReply, startedAt: store.replyStartedAt)
                            .id("agent-replying-bubble")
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
            .onChange(of: store.isAgentReplying) { active in if active { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.pendingApproval?.id) { id in if id != nil { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.streamingReply.count) { count in if count > 0 { scrollToBottom(proxy: proxy, animated: false) } }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("chat-bottom-anchor", anchor: .bottom) } }
        else { proxy.scrollTo("chat-bottom-anchor", anchor: .bottom) }
    }

    // MARK: - Error Banner & Composer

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
            if store.isStructuredWorker {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("輸入訊息（Enter 透過結構化協定送出）...", text: $draftText, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(.white).lineLimit(1...4)
                        .focused($isInputFocused).onSubmit(submitDraft)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .glassBox(radius: 9, fill: Color.white.opacity(0.08), stroke: isInputFocused ? accentColor.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 1)

                    let isEmpty = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button(action: submitDraft) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22))
                            .foregroundColor(isEmpty ? .white.opacity(0.25) : accentColor)
                    }.buttonStyle(.plain).disabled(isEmpty).help("送出訊息")
                }
            } else if store.canInjectExternalInput {
                externalQuickKeysRow

                HStack(alignment: .bottom, spacing: 8) {
                    TextField("輸入訊息（Enter 直接送入 \(store.deliveryChannel.shortChannelName)）...", text: $draftText, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(.white).lineLimit(1...3)
                        .focused($isInputFocused).onSubmit(submitDraft)
                        .padding(.horizontal, 10).padding(.vertical, 6.5)
                        .glassBox(radius: 9, fill: Color.white.opacity(0.08), stroke: isInputFocused ? accentColor.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 1)

                    let isEmpty = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button(action: submitDraft) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22))
                            .foregroundColor((isEmpty || store.isSendingExternalInput) ? .white.opacity(0.25) : accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(isEmpty || store.isSendingExternalInput)
                    .help("送入原終端（\(store.deliveryChannel.shortChannelName)）")
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "eye.fill").font(.system(size: 10)).foregroundColor(.white.opacity(0.55))
                    Text("外部終端會話（唯讀監控）")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.72))
                    Spacer(minLength: 4)
                    Button(action: { onFocusHost(store.agent) }) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.forward.app.fill").font(.system(size: 9.5))
                            Text("跳轉原終端").font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4.5)
                        .glassPill(fill: primaryColor.opacity(0.35), stroke: accentColor.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 2)
            }

            HStack(spacing: 5) {
                if store.isStructuredWorker {
                    Circle().fill(Color(hex: 0x5CE1E6)).frame(width: 5.5, height: 5.5)
                    Text("Structured · \(store.agent.providerId)").foregroundColor(Color(hex: 0x8EF2F7))
                } else if store.canInjectExternalInput {
                    Circle().fill(Color(hex: 0x47E08A)).frame(width: 5.5, height: 5.5)
                    Text("Inject · \(store.deliveryChannel.shortChannelName)").foregroundColor(Color(hex: 0x8AF5B8))
                } else {
                    Circle().fill(Color(hex: 0x9EB3D6)).frame(width: 5.5, height: 5.5)
                    Text("External · \(store.agent.providerId)").foregroundColor(.white.opacity(0.68))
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

    private var externalQuickKeysRow: some View {
        let isAppleTerminal: Bool = {
            if case .appleTerminal = store.deliveryChannel { return true }
            return false
        }()

        return HStack(spacing: 5) {
            ForEach(QuickTerminalKey.allCases, id: \.self) { key in
                let isDanger = (key == .escape || key == .ctrlC)
                let isConfirm = (key == .enter || key == .yes)
                let isUnsupported = isAppleTerminal && (key == .escape || key == .ctrlC)
                Button(action: { store.sendQuickKey(key) }) {
                    Text(key.label)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(
                            isDanger
                                ? Color(hex: 0xFFB4A8)
                                : (isConfirm ? Color(hex: 0x9EF5C4) : .white.opacity(0.85))
                        )
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .glassPill(
                            fill: isDanger
                                ? Color(hex: 0x5C2222, opacity: 0.42)
                                : (isConfirm ? Color(hex: 0x1A4731, opacity: 0.45) : Color.white.opacity(0.08)),
                            stroke: isDanger
                                ? Color(hex: 0xFF7A6B, opacity: 0.45)
                                : (isConfirm ? Color(hex: 0x47E08A, opacity: 0.45) : Color.white.opacity(0.18)),
                            lineWidth: 0.8
                        )
                }
                .buttonStyle(.plain)
                .opacity(isUnsupported ? 0.35 : 1.0)
                .disabled(store.isSendingExternalInput || isUnsupported)
                .help(isUnsupported ? "Terminal.app 不支援背景送出此按鍵" : key.helpText)
            }

            Spacer(minLength: 4)

            Button(action: { onFocusHost(store.agent) }) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.forward.app.fill").font(.system(size: 9))
                    Text("跳轉原終端").font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.90))
                .padding(.horizontal, 7.5).padding(.vertical, 3)
                .glassPill(fill: primaryColor.opacity(0.28), stroke: accentColor.opacity(0.55), lineWidth: 0.8)
            }
            .buttonStyle(.plain)
            .help("跳轉至原終端視窗")
        }
    }

    private func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftText = ""
        store.sendMessage(text)
    }
}
