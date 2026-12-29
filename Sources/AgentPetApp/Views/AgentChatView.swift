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
    @State private var sessionSearchQuery = ""
    @State private var showLiveTerminalPeek = false
    @State private var copiedTerminalPeek = false
    @FocusState private var isInputFocused: Bool
    @FocusState private var isCustomModelFocused: Bool

    private var accentColor: Color { store.agent.theme.accentColor.swiftUIColor }
    private var primaryColor: Color { store.agent.theme.bodyPrimary.swiftUIColor }

    private var filteredSessions: [ResumableSessionSummary] {
        let query = sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.availableSessions }
        return store.availableSessions.filter {
            $0.title.lowercased().contains(query)
                || $0.id.lowercased().contains(query)
                || ($0.lastMessagePreview?.lowercased().contains(query) == true)
        }
    }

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
            if store.showSessionPicker {
                Divider().background(Color.white.opacity(0.10))
                sessionPickerPanel
            }
            if store.needsLoginSetup && store.deliveryChannel.isLiveOriginalProcess {
                Divider().background(Color.white.opacity(0.10))
                loginSetupBanner
            }
            if showLiveTerminalPeek && store.deliveryChannel.isLiveOriginalProcess {
                Divider().background(Color.white.opacity(0.10))
                liveTerminalPeekPanel
            }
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
            if store.needsLoginSetup { showLiveTerminalPeek = true }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                isInputFocused = true
            }
        }
        .onChange(of: store.needsLoginSetup) { needsLogin in
            if needsLogin {
                withAnimation(.easeOut(duration: 0.16)) { showLiveTerminalPeek = true }
            }
        }
        .onChange(of: store.showSessionPicker) { isOpen in
            if !isOpen { sessionSearchQuery = "" }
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

            if store.deliveryChannel.isLiveOriginalProcess {
                Button(action: { withAnimation(.easeOut(duration: 0.16)) { showLiveTerminalPeek.toggle() } }) {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(showLiveTerminalPeek ? Color(hex: 0x7FE3FF) : .white.opacity(0.75))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(showLiveTerminalPeek ? Color(hex: 0x5CC8FF, opacity: 0.22) : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(showLiveTerminalPeek ? "隱藏即時終端畫面" : "即時偷看終端機畫面（查看選單／輸出）")
            }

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

    private var loginSetupBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "person.badge.key.fill")
                .font(.system(size: 11))
                .foregroundColor(Color(hex: 0xFFD066))
            Text("偵測到首次登入／認證畫面，請先點「開終端機」或直接在終端機執行一次 `\(store.agent.providerId)` 完成登入")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Color(hex: 0xFFE6A8))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: { store.openInTerminalForLogin() }) {
                HStack(spacing: 3) {
                    Image(systemName: "terminal").font(.system(size: 9))
                    Text("開終端機").font(.system(size: 9.5, weight: .bold, design: .rounded))
                }
                .foregroundColor(.black.opacity(0.88))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(Color(hex: 0xFFD066)))
            }
            .buttonStyle(.plain)
            .help("在終端機視窗開啟此 CLI 以完成初次登入")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color(hex: 0x4A3510, opacity: 0.78))
    }

    private var liveTerminalPeekPanel: some View {
        let excerpt = store.livePaneExcerpt
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "terminal.fill").font(.system(size: 9)).foregroundColor(Color(hex: 0x7FE3FF))
                Text("即時終端畫面（唯讀預覽）")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.72))
                Spacer()
                Button(action: {
                    guard let excerpt, !excerpt.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(excerpt, forType: .string)
                    copiedTerminalPeek = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copiedTerminalPeek = false
                    }
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: copiedTerminalPeek ? "checkmark" : "doc.on.doc").font(.system(size: 8.5))
                        Text(copiedTerminalPeek ? "已複製" : "複製畫面").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundColor(copiedTerminalPeek ? Color(hex: 0x8AF5B8) : .white.opacity(0.72))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .disabled(excerpt == nil || excerpt?.isEmpty == true)
                .help("複製目前終端預覽畫面到剪貼簿")

                Button(action: { store.refreshHistory() }) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9.5, weight: .semibold)).foregroundColor(.white.opacity(0.58))
                }
                .buttonStyle(.plain)
                .help("立即重新擷取終端畫面")
            }

            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                Text(excerpt ?? "（目前無可讀取的終端畫面）")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.86))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(maxHeight: 132)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.black.opacity(0.24))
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

                Button(action: {
                    withAnimation(.easeOut(duration: 0.16)) { store.toggleSessionPicker() }
                }) {
                    HStack(spacing: 4) {
                        if store.isSwitchingSession {
                            ProgressView().controlSize(.mini).scaleEffect(0.6)
                        } else {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(store.showSessionPicker ? Color(hex: 0x7FE3FF) : accentColor)
                        }
                        Text("歷史")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.92))
                        Image(systemName: store.showSessionPicker ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .glassPill(
                        fill: store.showSessionPicker ? Color(hex: 0x5CC8FF, opacity: 0.22) : Color.white.opacity(0.08),
                        stroke: store.showSessionPicker ? Color(hex: 0x7FE3FF, opacity: 0.65) : Color.white.opacity(0.18)
                    )
                }
                .buttonStyle(.plain)
                .disabled(store.isSwitchingSession)
                .help("瀏覽與接續此專案的歷史對話（同輸入 /resume）")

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
                    Text(store.isStructuredWorker
                         ? "結構化協定連線中"
                         : (store.isBackgroundManaged ? "安全重啟切換" : (store.deliveryChannel.isLiveOriginalProcess ? "外部終端執行中" : "續聊指定模型")))
                        .font(.system(size: 9.5, design: .rounded)).foregroundColor(.white.opacity(0.45))
                        .lineLimit(1)
                }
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

    private var permissionModeMenu: some View {
        let mode = store.permissionMode
        let tint: Color = {
            switch mode {
            case .ask: return Color(hex: 0x73D9FF)
            case .acceptEdits: return Color(hex: 0x59E099)
            case .bypassAll: return Color(hex: 0xFFB84D)
            }
        }()
        let icon: String = {
            switch mode {
            case .ask: return "hand.raised.fill"
            case .acceptEdits: return "pencil.and.outline"
            case .bypassAll: return "bolt.shield.fill"
            }
        }()
        return Menu {
            ForEach(AgentPermissionMode.allCases, id: \.self) { option in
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

    private var sessionPickerPanel: some View {
        let trimmedQuery = sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 9.5)).foregroundColor(Color(hex: 0x7FE3FF))
                Text("歷史對話（\(store.agent.projectLabel)）")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer()

                if case .managedPTY = store.deliveryChannel {
                    Button(action: { store.startFreshSession() }) {
                        HStack(spacing: 3) {
                            Image(systemName: "plus").font(.system(size: 8.5, weight: .bold))
                            Text("新對話").font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundColor(Color(hex: 0x8AF5B8))
                        .padding(.horizontal, 6).padding(.vertical, 2.5)
                        .background(Capsule().fill(Color(hex: 0x38B87A, opacity: 0.22)))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSwitchingSession)
                    .help("以全新空對話安全重啟此背景 Agent")
                }

                Button(action: { store.loadResumableSessions() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.62))
                }
                .buttonStyle(.plain)
                .help("重新掃描此資料夾的歷史對話")

                Button(action: { withAnimation(.easeOut(duration: 0.14)) { store.showSessionPicker = false } }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.62))
                }
                .buttonStyle(.plain)
                .help("關閉歷史對話清單 (Esc)")
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundColor(.white.opacity(0.45))
                TextField("搜尋對話內容或貼上 Session ID...", text: $sessionSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundColor(.white)
                    .onSubmit {
                        if filteredSessions.isEmpty && !trimmedQuery.isEmpty {
                            store.resumeSession(sessionId: trimmedQuery)
                        } else if filteredSessions.count == 1, let only = filteredSessions.first {
                            store.resumeSession(sessionId: only.id)
                        }
                    }
                if !sessionSearchQuery.isEmpty {
                    Button(action: { sessionSearchQuery = "" }) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundColor(.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4.5)
            .glassBox(radius: 7, fill: Color.white.opacity(0.06), stroke: Color.white.opacity(0.12), lineWidth: 0.7)

            if store.isLoadingSessions {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                    Text("正在掃描此專案的歷史對話...")
                        .font(.system(size: 10)).foregroundColor(.white.opacity(0.60))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 14)
            } else if filteredSessions.isEmpty {
                VStack(spacing: 6) {
                    Text(store.availableSessions.isEmpty ? "此資料夾尚無可接續的歷史對話" : "找不到符合「\(trimmedQuery)」的歷史對話")
                        .font(.system(size: 10)).foregroundColor(.white.opacity(0.56))
                    if !trimmedQuery.isEmpty {
                        Button(action: { store.resumeSession(sessionId: trimmedQuery) }) {
                            Text("直接以 Session ID「\(String(trimmedQuery.prefix(16)))」接續")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color(hex: 0x9EE7FF))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .glassPill(fill: Color(hex: 0x5CC8FF, opacity: 0.16), stroke: Color(hex: 0x7FE3FF, opacity: 0.45))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(filteredSessions) { item in
                            sessionPickerRow(item)
                        }
                    }
                }
                .frame(maxHeight: 196)
            }

            if store.deliveryChannel.isLiveOriginalProcess && !store.isBackgroundManaged {
                Text("提示：目前連線至外部終端；點選歷史對話會新開一隻背景小人接續，不中斷原終端視窗。")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.50))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.black.opacity(0.28))
    }

    private func sessionPickerRow(_ item: ResumableSessionSummary) -> some View {
        Button(action: { store.resumeSession(sessionId: item.id) }) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    if item.isCurrentSession {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(hex: 0x47E68F))
                    }
                    Text(item.title)
                        .font(.system(size: 10.5, weight: item.isCurrentSession ? .bold : .semibold))
                        .foregroundColor(.white.opacity(item.isCurrentSession ? 0.98 : 0.88))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(item.relativeAgeLabel())
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white.opacity(0.48))
                }

                HStack(spacing: 5) {
                    Text(item.shortId)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white.opacity(0.45))
                    if item.isCurrentSession {
                        Text("目前對話")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(Color(hex: 0x8AF5B8))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color(hex: 0x38B87A, opacity: 0.24)))
                    } else if item.isActiveInOtherAgent {
                        Text("另一視窗使用中")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(Color(hex: 0xFFD066))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color(hex: 0xFFC738, opacity: 0.20)))
                    }
                    if let preview = item.lastMessagePreview, !preview.isEmpty {
                        Text("· \(preview)")
                            .font(.system(size: 9))
                            .foregroundColor(.white.opacity(0.46))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassBox(
                radius: 7,
                fill: item.isCurrentSession ? accentColor.opacity(0.18) : Color.white.opacity(0.05),
                stroke: item.isCurrentSession ? accentColor.opacity(0.65) : Color.white.opacity(0.10),
                lineWidth: item.isCurrentSession ? 1.0 : 0.7
            )
        }
        .buttonStyle(.plain)
        .disabled(store.isSwitchingSession)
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

                    if let approval = store.pendingApproval {
                        StructuredApprovalCard(
                            request: approval,
                            pendingCount: store.pendingApprovalCount,
                            isSubmitting: store.isSubmittingApproval,
                            onAllow: { store.respondApproval(allow: true) },
                            onDeny: { store.respondApproval(allow: false) }
                        )
                        .id("agent-structured-approval-bubble")
                    } else if store.isAgentReplying {
                        AgentReplyingBubble(statusText: store.replyingStatusText, streamingText: store.streamingReply, startedAt: store.replyStartedAt)
                            .id("agent-replying-bubble")
                    } else if store.isWaitingApproval {
                        InteractivePromptCard(
                            prompt: store.activeInteractivePrompt,
                            fallbackDetail: store.waitingApprovalText,
                            supportsQuickKeys: store.deliveryChannel.supportsQuickKeys,
                            isSubmitting: store.isSubmittingPromptAction,
                            onSelectOption: { idx, toggleOnly in
                                store.selectPromptOption(index: idx, toggleOnly: toggleOnly)
                            },
                            onSubmitFreeText: { idx, text in
                                store.submitPromptFreeText(index: idx, text: text)
                            },
                            onSubmitMultiSelect: { store.submitMultiSelectPrompt() },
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
            .onChange(of: store.pendingApproval?.id) { id in if id != nil { scrollToBottom(proxy: proxy, animated: true) } }
            .onChange(of: store.activeInteractivePrompt) { prompt in if prompt != nil { scrollToBottom(proxy: proxy, animated: true) } }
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
                    store.isStructuredWorker
                        ? "輸入訊息（Enter 透過結構化協定送出）..."
                        : (store.deliveryChannel.isManagedPTY
                            ? "輸入訊息（Enter 直接送出）..."
                            : (store.deliveryChannel.isLiveOriginalProcess ? "輸入訊息（Enter 直接送進原視窗）..." : "輸入訊息（Enter 透過 --resume 送出）...")),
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
                if store.isStructuredWorker {
                    Circle().fill(Color(hex: 0x5CE1E6)).frame(width: 5.5, height: 5.5)
                    Text("Structured · \(store.agent.providerId)").foregroundColor(Color(hex: 0x8EF2F7))
                } else if store.deliveryChannel.isLiveOriginalProcess {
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

private struct CollapsibleToolActivityRow: View {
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

private struct StructuredApprovalCard: View {
    let request: ApprovalRequest
    let pendingCount: Int
    let isSubmitting: Bool
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: request.isInteractive ? "hand.raised.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 11))
                    .foregroundColor(request.isInteractive ? Color(hex: 0xFFD066) : Color(hex: 0xFF9F66))
                Text(request.title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(request.isInteractive ? Color(hex: 0xFFE6A8) : Color(hex: 0xFFD6B8))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pendingCount > 1 {
                    Text("還有 \(pendingCount - 1) 項")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundColor(Color(hex: 0xFFE6A8))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(hex: 0xFFC738, opacity: 0.24)))
                }
                if let tool = request.toolName, !tool.isEmpty {
                    Text(tool)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.86))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
            }

            Text(request.detail)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.90))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.35)))

            if request.isInteractive {
                HStack(spacing: 8) {
                    Button(action: onAllow) {
                        HStack(spacing: 4) {
                            if isSubmitting {
                                ProgressView().controlSize(.mini).scaleEffect(0.65)
                            } else {
                                Image(systemName: "checkmark.circle.fill").font(.system(size: 10.5))
                            }
                            Text("允許 (Allow)").font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundColor(.black.opacity(0.90))
                        .padding(.horizontal, 12).padding(.vertical, 5.5)
                        .background(Capsule().fill(Color(hex: 0x59E099)))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)

                    Button(action: onDeny) {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 10.5))
                            Text("拒絕 (Deny)").font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 5.5)
                        .background(Capsule().fill(Color(hex: 0xB83B3B, opacity: 0.85)))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)

                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("此回合已因權限不足結束，無法透過對話補同意；請關閉提示並調整上方權限模式後重試。")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundColor(.white.opacity(0.76))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button(action: onDeny) {
                            HStack(spacing: 4) {
                                if isSubmitting {
                                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                                } else {
                                    Image(systemName: "checkmark.circle").font(.system(size: 10.5))
                                }
                                Text("我知道了（關閉提示）").font(.system(size: 10.5, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 5.5)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSubmitting)

                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(10)
        .glassBox(
            radius: 11,
            fill: request.isInteractive ? Color(hex: 0x453210, opacity: 0.55) : Color(hex: 0x472315, opacity: 0.58),
            stroke: request.isInteractive ? Color(hex: 0xFFC738, opacity: 0.65) : Color(hex: 0xFF8C52, opacity: 0.68),
            lineWidth: 1.0
        )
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
                    MarkdownMessageView(text: streamingText, baseColor: .white.opacity(0.92))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .glassBox(radius: 11, fill: Color(hex: 0x143324, opacity: 0.78), stroke: Color(hex: 0x4DE694, opacity: 0.55), lineWidth: 1)
            Spacer(minLength: 28)
        }
    }
}

private struct InteractivePromptCard: View {
    let prompt: InteractivePromptSnapshot?
    let fallbackDetail: String
    let supportsQuickKeys: Bool
    let isSubmitting: Bool
    let onSelectOption: (Int, Bool) -> Void
    let onSubmitFreeText: (Int, String) -> Void
    let onSubmitMultiSelect: () -> Void
    let onApprove: () -> Void
    let onEscape: () -> Void

    @State private var showRawExcerpt = false
    @State private var freeTextDraft = ""

    private var kind: InteractivePromptSnapshot.Kind { prompt?.kind ?? .permission }

    private var themeAccent: Color {
        switch kind {
        case .question: return Color(hex: 0x66D1FF)
        case .permission: return Color(hex: 0xFFC738)
        case .folderTrust: return Color(hex: 0xFFA94D)
        case .genericMenu: return Color(hex: 0xFFC738)
        }
    }

    private var cardFill: Color {
        switch kind {
        case .question: return Color(hex: 0x10283C, opacity: 0.88)
        case .permission: return Color(hex: 0x42300E, opacity: 0.85)
        case .folderTrust: return Color(hex: 0x452A11, opacity: 0.86)
        case .genericMenu: return Color(hex: 0x3D2E12, opacity: 0.85)
        }
    }

    private var headerIcon: String {
        switch kind {
        case .question: return "questionmark.bubble.fill"
        case .permission: return "hand.raised.fill"
        case .folderTrust: return "folder.badge.questionmark"
        case .genericMenu: return "list.bullet.rectangle.portrait"
        }
    }

    private var headerTitle: String {
        switch kind {
        case .question: return (prompt?.isMultiSelect == true) ? "Agent 詢問（可複選）" : "Agent 詢問選項"
        case .permission: return "需要權限確認"
        case .folderTrust: return "信任資料夾確認"
        case .genericMenu: return "終端互動選單"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            cardHeader
            questionBody
            if let prompt, !prompt.options.isEmpty {
                optionsList(prompt: prompt)
            }
            footerRow
            if showRawExcerpt, let excerpt = prompt?.rawExcerpt, !excerpt.isEmpty {
                rawExcerptBox(excerpt)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .glassBox(radius: 11, fill: cardFill, stroke: themeAccent.opacity(0.62), lineWidth: 1)
        .onChange(of: prompt?.question) { _ in
            freeTextDraft = ""
        }
    }

    private var cardHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: headerIcon).font(.system(size: 11)).foregroundColor(themeAccent)
            Text(headerTitle)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundColor(themeAccent)

            if let badge = prompt?.header, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.80))
                    .lineLimit(1)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
            }

            Spacer(minLength: 4)

            if isSubmitting {
                ProgressView().controlSize(.mini).scaleEffect(0.65)
            }

            if let excerpt = prompt?.rawExcerpt, !excerpt.isEmpty {
                Button(action: { withAnimation(.easeOut(duration: 0.14)) { showRawExcerpt.toggle() } }) {
                    HStack(spacing: 3) {
                        Image(systemName: "terminal").font(.system(size: 8.5))
                        Text(showRawExcerpt ? "隱藏" : "原文").font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundColor(showRawExcerpt ? Color(hex: 0x8CE6FF) : .white.opacity(0.65))
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.white.opacity(showRawExcerpt ? 0.16 : 0.08)))
                }
                .buttonStyle(.plain)
                .help("展開或收合原始終端畫面")
            }
        }
    }

    @ViewBuilder
    private var questionBody: some View {
        let displayQuestion = (prompt?.question.isEmpty == false) ? (prompt?.question ?? fallbackDetail) : fallbackDetail
        let isModalPanel = (kind == .genericMenu && (prompt?.options.isEmpty == true))
        let isCodePreview = isModalPanel || ((kind == .permission) && (displayQuestion.contains("\n") || displayQuestion.count > 48))
        if isCodePreview {
            ScrollView(.vertical, showsIndicators: true) {
                Text(displayQuestion)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
            }
            .frame(maxHeight: 112)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.36)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
        } else {
            Text(displayQuestion)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.white.opacity(0.95))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func optionsList(prompt: InteractivePromptSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(prompt.options) { option in
                if option.isFreeText {
                    freeTextOptionRow(option: option)
                } else {
                    clickableOptionRow(option: option, isMultiSelect: prompt.isMultiSelect)
                }
            }
        }
        .opacity(isSubmitting ? 0.65 : 1.0)
    }

    private func clickableOptionRow(option: InteractivePromptOption, isMultiSelect: Bool) -> some View {
        let shouldToggleOnly = isMultiSelect && option.isChecked != nil
        return Button(action: { onSelectOption(option.id, shouldToggleOnly) }) {
            HStack(alignment: .top, spacing: 7) {
                optionLeadingBadge(option: option, isMultiSelect: isMultiSelect)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.system(size: 11, weight: option.isSelected ? .semibold : .medium))
                        .foregroundColor(.white.opacity(0.95))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let desc = option.description, !desc.isEmpty {
                        Text(desc)
                            .font(.system(size: 9.5))
                            .foregroundColor(.white.opacity(0.64))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                if option.isSelected {
                    Text("目前")
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .foregroundColor(themeAccent)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(themeAccent.opacity(0.18)))
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassBox(
                radius: 8,
                fill: option.isSelected ? themeAccent.opacity(0.18) : Color.white.opacity(0.07),
                stroke: option.isSelected ? themeAccent.opacity(0.68) : Color.white.opacity(0.14),
                lineWidth: option.isSelected ? 1.0 : 0.7
            )
        }
        .buttonStyle(.plain)
        .disabled(!supportsQuickKeys || isSubmitting)
    }

    @ViewBuilder
    private func optionLeadingBadge(option: InteractivePromptOption, isMultiSelect: Bool) -> some View {
        if isMultiSelect, let checked = option.isChecked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(checked ? Color(hex: 0x47E68F) : .white.opacity(0.55))
                .padding(.top, 1)
        } else if let num = option.number {
            Text("\(num)")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(option.isSelected ? Color.black.opacity(0.85) : .white.opacity(0.88))
                .frame(width: 17, height: 17)
                .background(Circle().fill(option.isSelected ? themeAccent : Color.white.opacity(0.16)))
        } else {
            Image(systemName: option.isSelected ? "chevron.right.circle.fill" : "circle")
                .font(.system(size: 11))
                .foregroundColor(option.isSelected ? themeAccent : .white.opacity(0.45))
                .padding(.top, 1)
        }
    }

    private func freeTextOptionRow(option: InteractivePromptOption) -> some View {
        let canSend = supportsQuickKeys && !isSubmitting && !freeTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                if let num = option.number {
                    Text("\(num)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 15, height: 15)
                        .background(Circle().fill(Color.white.opacity(0.14)))
                }
                Text(option.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
            }
            HStack(spacing: 6) {
                TextField("輸入自訂回答（Enter 送出）...", text: $freeTextDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .onSubmit {
                        guard canSend else { return }
                        let value = freeTextDraft
                        freeTextDraft = ""
                        onSubmitFreeText(option.id, value)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .glassBox(radius: 7, fill: Color.black.opacity(0.28), stroke: themeAccent.opacity(0.45), lineWidth: 0.8)

                Button(action: {
                    let value = freeTextDraft
                    freeTextDraft = ""
                    onSubmitFreeText(option.id, value)
                }) {
                    Text("送出")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundColor(canSend ? .black.opacity(0.88) : .white.opacity(0.42))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(canSend ? themeAccent : Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .glassBox(radius: 8, fill: Color.white.opacity(0.05), stroke: Color.white.opacity(0.12), lineWidth: 0.7)
    }

    @ViewBuilder
    private var footerRow: some View {
        if supportsQuickKeys {
            HStack(spacing: 6) {
                if prompt?.isMultiSelect == true {
                    Button(action: onSubmitMultiSelect) {
                        Text("✓ 確認送出 (Enter)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Color(hex: 0x33AD6B)))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                } else if kind == .genericMenu && (prompt?.options.isEmpty == true) {
                    Text(prompt?.footerHint ?? "目前為終端面板，按 Esc 關閉")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundColor(.white.opacity(0.60))
                        .lineLimit(1)
                } else if prompt == nil || prompt?.options.isEmpty == true {
                    Button(action: onApprove) {
                        Text("✓ 同意 (Enter)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Color(hex: 0x33AD6B)))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                } else {
                    Text(prompt?.footerHint ?? "點選上方選項直接送出")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundColor(.white.opacity(0.54))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button(action: onEscape) {
                    Text((kind == .genericMenu && (prompt?.options.isEmpty == true)) ? "Esc 關閉" : "Esc 取消")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundColor(Color(hex: 0xFFA699))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)
            }
        }
    }

    private func rawExcerptBox(_ excerpt: String) -> some View {
        ScrollView([.vertical, .horizontal], showsIndicators: true) {
            Text(excerpt)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.82))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
        }
        .frame(maxHeight: 120)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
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
