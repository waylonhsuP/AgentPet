import AppKit
import SwiftUI
import AgentPetCore

/// Result of a successful launch initiated from `NewAgentView`.
enum NewAgentLaunchOutcome: Sendable {
    case structured(StructuredWorkerSnapshot)
    case terminalWindow
}

/// Floating form for spawning a new `claude`, `codex`, or `agy` agent on any folder without terminal commands.
struct NewAgentView: View {
    private enum LaunchTarget: Equatable {
        case structured
        case terminalWindow
    }

    let suggestedFolders: [String]
    let onLaunched: (NewAgentLaunchOutcome) -> Void
    let onClose: () -> Void

    @State private var selectedProviderId = "claude"
    @State private var selectedModelId = ""
    @State private var customModelInput = ""
    @State private var selectedFolderPath = ""
    @State private var claudeAvailable = true
    @State private var codexAvailable = true
    @State private var agyAvailable = true
    @State private var recentFolders: [String] = []
    @State private var resumableSessions: [ResumableSessionSummary] = []
    @State private var isLoadingSessions = false
    @State private var selectedResumeSessionId: String? = nil
    @State private var selectedPermissionMode: AgentPermissionMode = AgentPermissionMode.loadSavedDefault()
    @State private var launchingTarget: LaunchTarget? = nil
    @State private var errorMessage: String?
    @State private var copiedInstallCommand = false

    private var isLaunching: Bool { launchingTarget != nil }

    private var selectedProviderAvailable: Bool {
        switch selectedProviderId {
        case "codex": return codexAvailable
        case "agy":   return agyAvailable
        default:      return claudeAvailable
        }
    }

    private var selectedProviderInstallInfo: (name: String, command: String) {
        switch selectedProviderId {
        case "codex":
            return ("Codex CLI", "npm install -g @openai/codex")
        case "agy":
            return ("Antigravity CLI", "brew install --cask antigravity")
        default:
            return ("Claude Code", "curl -fsSL https://claude.ai/install.sh | bash")
        }
    }

    private var selectedProtocolInfo: (badge: String, summary: String) {
        switch selectedProviderId {
        case "codex":
            return ("Codex app-server", "JSON-RPC 結構化協定 · 即時串流與原生權限確認")
        case "agy":
            return ("Antigravity ACP", "JSON-RPC 結構化協定 · 即時串流與原生權限確認")
        default:
            return ("Claude stream-json", "NDJSON 結構化協定 · 即時串流與原生權限確認")
        }
    }

    private var effectiveLaunchModel: String? {
        let custom = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? (selectedModelId.isEmpty ? nil : selectedModelId) : custom
    }

    private var activeAccent: Color {
        switch selectedProviderId {
        case "codex": return AgentTheme.codex.bodyPrimary.swiftUIColor
        case "agy":   return AgentTheme.agy.bodyPrimary.swiftUIColor
        default:      return AgentTheme.claude.bodyPrimary.swiftUIColor
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "plus.circle.fill").font(.system(size: 14)).foregroundColor(Color(hex: 0x73D9FF))
                Text("新增 AI Agent").font(.system(size: 13.5, weight: .bold, design: .rounded)).foregroundColor(.white)
                Spacer()
                GlassCloseButton(helpText: "關閉 (Esc)", action: onClose)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 5)

            Divider().background(Color.white.opacity(0.12))

            VStack(alignment: .leading, spacing: 9) {
                providerSelector
                if !selectedProviderAvailable {
                    missingCLIHelperBanner
                }
                modelSelector
                folderSelector
                sessionSelector
                permissionModeSelector
                protocolInfoBanner

                if let error = errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFF7A6B))
                        Text(error).font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFFC7BF)).lineLimit(3)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0x731F1F, opacity: 0.55)))
                }

                Spacer(minLength: 0)
                footerButtons
            }
            .padding(.horizontal, 14).padding(.bottom, 14)
        }
        .frame(width: 424, height: 616)
        .glassWindowChrome(opacity: 0.96)
        .onAppear(perform: loadInitialState)
        .onChange(of: selectedFolderPath) { _ in
            selectedResumeSessionId = nil
            reloadResumableSessions()
        }
        .onChange(of: selectedProviderId) { _ in
            selectedResumeSessionId = nil
            reloadResumableSessions()
        }
        .onChange(of: selectedPermissionMode) { mode in
            AgentPermissionMode.saveDefault(mode)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white.opacity(0.62))
    }

    private var missingCLIHelperBanner: some View {
        let info = selectedProviderInstallInfo
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "info.circle.fill").font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFFD066))
                Text("這台電腦尚未安裝 \(info.name)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(hex: 0xFFE39E))
                Spacer()
                Button(action: copyInstallCommand) {
                    HStack(spacing: 3) {
                        Image(systemName: copiedInstallCommand ? "checkmark" : "doc.on.doc").font(.system(size: 9))
                        Text(copiedInstallCommand ? "已複製" : "複製安裝指令").font(.system(size: 9.5, weight: .bold))
                    }
                    .foregroundColor(copiedInstallCommand ? Color(hex: 0x8AF5B8) : .white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
            Text("複製指令貼到「終端機」執行一次即可完成安裝：")
                .font(.system(size: 9.5))
                .foregroundColor(.white.opacity(0.68))
            Text(info.command)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundColor(Color(hex: 0x9EE7FF))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassBox(radius: 8, fill: Color(hex: 0x453210, opacity: 0.65), stroke: Color(hex: 0xFFC738, opacity: 0.45), lineWidth: 0.8)
    }

    private func copyInstallCommand() {
        let cmd = selectedProviderInstallInfo.command
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        copiedInstallCommand = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copiedInstallCommand = false
        }
    }

    private var providerSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("選擇 Agent 類型")
            HStack(spacing: 7) {
                providerCard(id: "claude", title: "Claude", subtitle: claudeAvailable ? "claude" : "尚未安裝", accent: AgentTheme.claude.bodyPrimary.swiftUIColor, available: claudeAvailable)
                providerCard(id: "codex", title: "Codex", subtitle: codexAvailable ? "codex" : "尚未安裝", accent: AgentTheme.codex.bodyPrimary.swiftUIColor, available: codexAvailable)
                providerCard(id: "agy", title: "Antigravity", subtitle: agyAvailable ? "agy" : "尚未安裝", accent: AgentTheme.agy.bodyPrimary.swiftUIColor, available: agyAvailable)
            }
        }
    }

    private func providerCard(id: String, title: String, subtitle: String, accent: Color, available: Bool) -> some View {
        let selected = (selectedProviderId == id)
        return Button(action: {
            if selectedProviderId != id {
                selectedProviderId = id; selectedModelId = ""; customModelInput = ""; copiedInstallCommand = false; errorMessage = nil
            }
        }) {
            HStack(spacing: 6) {
                Circle().fill(available ? accent : Color.gray.opacity(0.45)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11, weight: .bold, design: .rounded)).foregroundColor(.white).lineLimit(1).minimumScaleFactor(0.85)
                    Text(subtitle).font(.system(size: 9.5, design: .monospaced)).foregroundColor(available ? .white.opacity(0.55) : Color(hex: 0xFF9485)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 8)
            .glassBox(radius: 10, fill: selected ? accent.opacity(0.22) : Color.white.opacity(0.05), stroke: selected ? accent.opacity(0.9) : Color.white.opacity(0.12), lineWidth: selected ? 1.3 : 0.8)
        }
        .buttonStyle(.plain)
    }

    private var modelSelector: some View {
        let customEmpty = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionLabel("選擇 Model（可選）")
                Spacer()
                if let active = effectiveLaunchModel {
                    Text(active).font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundColor(activeAccent).lineLimit(1)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(AgentModelCatalog.allOptions(for: selectedProviderId)) { option in
                        let chosen = customEmpty && selectedModelId == option.id
                        Button(action: { customModelInput = ""; selectedModelId = option.id }) {
                            Text(option.label)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(chosen ? .white : .white.opacity(0.76))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .glassPill(fill: chosen ? activeAccent.opacity(0.35) : Color.white.opacity(0.07), stroke: chosen ? activeAccent.opacity(0.95) : Color.white.opacity(0.14), lineWidth: chosen ? 1.1 : 0.8)
                        }
                        .buttonStyle(.plain)
                        .help(option.detail.isEmpty ? option.label : option.detail)
                    }
                }
            }
            TextField("或輸入自訂 Model ID（留空則依上方選項）...", text: $customModelInput)
                .textFieldStyle(.plain).font(.system(size: 10.5, design: .monospaced)).foregroundColor(.white)
                .padding(.horizontal, 9).padding(.vertical, 5.5)
                .glassBox(radius: 7, fill: Color.white.opacity(0.06), stroke: customEmpty ? Color.white.opacity(0.12) : activeAccent.opacity(0.85))
        }
    }

    private var folderSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("指定專案資料夾")
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").font(.system(size: 11)).foregroundColor(Color(hex: 0x7AC7FF))
                    Text(selectedFolderPath.isEmpty ? "尚未選擇資料夾..." : abbreviatedPath(selectedFolderPath))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(selectedFolderPath.isEmpty ? .white.opacity(0.42) : .white)
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).padding(.vertical, 7)
                .glassBox(radius: 8, fill: Color.white.opacity(0.07))

                Button(action: pickFolder) {
                    Text("瀏覽...").font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.14)))
                }.buttonStyle(.plain)
            }

            if !recentFolders.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(recentFolders, id: \.self) { path in
                            let chosen = (selectedFolderPath == path)
                            Button(action: { selectedFolderPath = path }) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(.system(size: 10, weight: .medium, design: .rounded))
                                    .foregroundColor(chosen ? .white : .white.opacity(0.75))
                                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                                    .glassPill(fill: chosen ? Color(hex: 0x529EFF, opacity: 0.45) : Color.white.opacity(0.08), stroke: chosen ? Color(hex: 0x80CCFF) : Color.white.opacity(0.12))
                            }.buttonStyle(.plain).help(path)
                        }
                    }
                }
            }
        }
    }

    private var sessionSelector: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                sectionLabel("對話起點（開新對話或接續歷史對話）")
                Spacer()
                if isLoadingSessions {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                } else if !resumableSessions.isEmpty {
                    Text("\(resumableSessions.count) 筆紀錄")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white.opacity(0.45))
                }
            }

            if selectedFolderPath.isEmpty {
                Text("選擇專案資料夾後將自動列出可接續的歷史對話")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.42))
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassBox(radius: 8, fill: Color.white.opacity(0.04))
            } else if !isLoadingSessions && resumableSessions.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").font(.system(size: 10)).foregroundColor(Color(hex: 0x73E6A6))
                    Text("開新對話（此資料夾尚無歷史紀錄）")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.76))
                }
                .padding(.horizontal, 9).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassBox(radius: 8, fill: Color.white.opacity(0.05), stroke: Color(hex: 0x59E099, opacity: 0.45))
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        Button(action: { selectedResumeSessionId = nil }) {
                            HStack(spacing: 6) {
                                Image(systemName: selectedResumeSessionId == nil ? "checkmark.circle.fill" : "plus.circle")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(selectedResumeSessionId == nil ? Color(hex: 0x73E6A6) : .white.opacity(0.55))
                                Text("開新對話")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(.white)
                                Spacer()
                                Text("全新 context")
                                    .font(.system(size: 9))
                                    .foregroundColor(.white.opacity(0.46))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5.5)
                            .glassBox(
                                radius: 7,
                                fill: selectedResumeSessionId == nil ? Color(hex: 0x38B87A, opacity: 0.22) : Color.white.opacity(0.04),
                                stroke: selectedResumeSessionId == nil ? Color(hex: 0x59E099, opacity: 0.8) : Color.white.opacity(0.10),
                                lineWidth: selectedResumeSessionId == nil ? 1.0 : 0.7
                            )
                        }
                        .buttonStyle(.plain)

                        ForEach(resumableSessions) { item in
                            let isOccupied = item.isActiveInOtherAgent
                            let chosen = (!isOccupied && selectedResumeSessionId == item.id)
                            Button(action: {
                                guard !isOccupied else { return }
                                selectedResumeSessionId = item.id
                            }) {
                                HStack(spacing: 6) {
                                    Image(systemName: isOccupied ? "play.circle.fill" : (chosen ? "checkmark.circle.fill" : "clock.arrow.circlepath"))
                                        .font(.system(size: 10))
                                        .foregroundColor(isOccupied ? Color(hex: 0xFFD066) : (chosen ? activeAccent : .white.opacity(0.50)))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.system(size: 10, weight: chosen ? .bold : .medium))
                                            .foregroundColor(.white.opacity(isOccupied ? 0.55 : (chosen ? 0.98 : 0.82)))
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            Text(item.shortId)
                                                .font(.system(size: 8.5, design: .monospaced))
                                                .foregroundColor(.white.opacity(0.45))
                                            if isOccupied {
                                                Text("執行中")
                                                    .font(.system(size: 8, weight: .bold))
                                                    .foregroundColor(Color(hex: 0xFFD066))
                                                    .padding(.horizontal, 4.5).padding(.vertical, 0.5)
                                                    .background(Capsule().fill(Color(hex: 0xFFC738, opacity: 0.22)))
                                            }
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Text(item.relativeAgeLabel())
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.45))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .glassBox(
                                    radius: 7,
                                    fill: chosen ? activeAccent.opacity(0.22) : Color.white.opacity(isOccupied ? 0.025 : 0.04),
                                    stroke: chosen ? activeAccent.opacity(0.85) : (isOccupied ? Color(hex: 0xFFC738, opacity: 0.28) : Color.white.opacity(0.10)),
                                    lineWidth: chosen ? 1.0 : 0.7
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isOccupied)
                            .opacity(isOccupied ? 0.65 : 1.0)
                            .help(isOccupied ? "此歷史對話正由其他執行中的 Worker 使用，無法重複開啟" : item.title)
                        }
                    }
                }
                .frame(height: 86)
            }
        }
    }

    private var effectivePermissionMode: AgentPermissionMode {
        AgentPermissionMode.options(for: selectedProviderId).contains(selectedPermissionMode) ? selectedPermissionMode : .ask
    }

    private var permissionModeSelector: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                sectionLabel("權限與自動同意模式")
                Spacer()
                Text(effectivePermissionMode.detailLabel)
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                ForEach(AgentPermissionMode.options(for: selectedProviderId), id: \.self) { mode in
                    let chosen = (effectivePermissionMode == mode)
                    let tint = permissionTint(for: mode)
                    Button(action: { selectedPermissionMode = mode }) {
                        HStack(spacing: 4) {
                            Image(systemName: permissionIcon(for: mode))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(chosen ? tint : .white.opacity(0.55))
                            Text(mode.shortLabel)
                                .font(.system(size: 10, weight: chosen ? .bold : .medium, design: .rounded))
                                .foregroundColor(chosen ? .white : .white.opacity(0.75))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6).padding(.vertical, 5.5)
                        .glassBox(
                            radius: 8,
                            fill: chosen ? tint.opacity(0.22) : Color.white.opacity(0.05),
                            stroke: chosen ? tint.opacity(0.85) : Color.white.opacity(0.12),
                            lineWidth: chosen ? 1.1 : 0.8
                        )
                    }
                    .buttonStyle(.plain)
                    .help(mode.detailLabel)
                }
            }
        }
    }

    private func permissionIcon(for mode: AgentPermissionMode) -> String {
        switch mode {
        case .ask: return "hand.raised.fill"
        case .acceptEdits: return "pencil.and.outline"
        case .auto: return "wand.and.stars"
        case .bypassAll: return "bolt.shield.fill"
        }
    }

    private func permissionTint(for mode: AgentPermissionMode) -> Color {
        switch mode {
        case .ask: return Color(hex: 0x73D9FF)
        case .acceptEdits: return Color(hex: 0x59E099)
        case .auto: return Color(hex: 0xB794FF)
        case .bypassAll: return Color(hex: 0xFFB84D)
        }
    }

    private var protocolInfoBanner: some View {
        let info = selectedProtocolInfo
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(hex: 0x5CE1E6))
                Text("預設以結構化協定啟動")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(.white)
                Spacer(minLength: 4)
                Text(info.badge)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(hex: 0x8EF2F7))
                    .padding(.horizontal, 6.5).padding(.vertical, 2)
                    .glassPill(fill: Color(hex: 0x5CE1E6, opacity: 0.16), stroke: Color(hex: 0x5CE1E6, opacity: 0.48), lineWidth: 0.8)
            }
            Text("\(info.summary)；首次 OAuth 登入或需使用 /login、/mcp 原生選單，請改用「外部 Terminal.app」。")
                .font(.system(size: 9.5))
                .foregroundColor(.white.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10).padding(.vertical, 7.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassBox(radius: 8, fill: Color(hex: 0x163945, opacity: 0.36), stroke: Color(hex: 0x5CE1E6, opacity: 0.35), lineWidth: 0.8)
    }

    private var footerButtons: some View {
        let disabled = selectedFolderPath.isEmpty || isLaunching
        return HStack(spacing: 6) {
            Button(action: onClose) {
                Text("取消").font(.system(size: 11, weight: .medium)).foregroundColor(.white.opacity(0.75))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.08)))
            }.buttonStyle(.plain)

            Spacer(minLength: 4)

            Button(action: { launchAgent(via: .terminalWindow) }) {
                HStack(spacing: 4) {
                    if launchingTarget == .terminalWindow {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Image(systemName: "macwindow").font(.system(size: 9.5, weight: .semibold))
                    }
                    Text(launchingTarget == .terminalWindow ? "開啟中..." : "外部 Terminal.app")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundColor(disabled ? .white.opacity(0.4) : .white.opacity(0.88))
                .padding(.horizontal, 9.5).padding(.vertical, 6)
                .glassBox(
                    radius: 8,
                    fill: Color.white.opacity(disabled ? 0.05 : 0.11),
                    stroke: Color.white.opacity(disabled ? 0.08 : 0.24),
                    lineWidth: 0.9
                )
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help("另開外部 Terminal.app 視窗啟動，適合首次 OAuth /login 或 /mcp 互動選單")

            Button(action: { launchAgent(via: .structured) }) {
                HStack(spacing: 5) {
                    if launchingTarget == .structured {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: selectedResumeSessionId == nil ? "sparkles" : "clock.arrow.circlepath")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    Text(launchingTarget == .structured ? "啟動中..." : (selectedResumeSessionId == nil ? "啟動 Agent" : "接續對話"))
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12.5).padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(disabled ? Color.white.opacity(0.18) : Color(hex: 0x409EFF))
                )
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help("預設以結構化協定啟動（即時串流對話與原生 Allow/Deny 權限確認）")
        }
    }

    private func loadInitialState() {
        var seen = Set<String>()
        recentFolders = Array((RecentFoldersStore.load() + suggestedFolders).filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(6))
        if selectedFolderPath.isEmpty, let first = recentFolders.first { selectedFolderPath = first }
        reloadResumableSessions()

        Task.detached(priority: .userInitiated) {
            let hasClaude = AgentLauncher.isCommandAvailable("claude")
            let hasCodex = AgentLauncher.isCommandAvailable("codex")
            let hasAgy = AgentLauncher.isCommandAvailable("agy")
            await MainActor.run {
                claudeAvailable = hasClaude; codexAvailable = hasCodex; agyAvailable = hasAgy
                if !hasClaude { selectedProviderId = hasCodex ? "codex" : (hasAgy ? "agy" : "claude") }
            }
        }
    }

    private func reloadResumableSessions() {
        let folder = selectedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerId = selectedProviderId
        guard !folder.isEmpty else {
            resumableSessions = []
            isLoadingSessions = false
            return
        }
        isLoadingSessions = true
        Task.detached(priority: .userInitiated) {
            let activeIds = SessionHistoryCatalog.activeManagedSessionIds()
            let list = SessionHistoryCatalog.listSessions(
                providerId: providerId,
                cwd: folder,
                limit: 12,
                activeSessionIds: activeIds
            )
            await MainActor.run {
                guard selectedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines) == folder,
                      selectedProviderId == providerId else { return }
                resumableSessions = list
                if let currentSelected = selectedResumeSessionId,
                   list.contains(where: { $0.id == currentSelected && $0.isActiveInOtherAgent }) {
                    selectedResumeSessionId = nil
                }
                isLoadingSessions = false
            }
        }
    }

    @MainActor
    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇要啟動 Agent 的專案資料夾"; panel.prompt = "選擇資料夾"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false; panel.level = .floating
        if !selectedFolderPath.isEmpty { panel.directoryURL = URL(fileURLWithPath: selectedFolderPath, isDirectory: true) }
        if panel.runModal() == .OK, let url = panel.url { selectedFolderPath = url.path; errorMessage = nil }
    }

    private func launchAgent(via target: LaunchTarget) {
        let folder = selectedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty, !isLaunching else { return }
        if let sid = selectedResumeSessionId,
           resumableSessions.contains(where: { $0.id == sid && $0.isActiveInOtherAgent }) {
            selectedResumeSessionId = nil
            errorMessage = "此歷史對話目前正由其他 Worker 執行中，請改選其他紀錄或開新對話。"
            return
        }
        launchingTarget = target
        errorMessage = nil

        let providerId = selectedProviderId
        let model = effectiveLaunchModel
        let resumeSessionId = selectedResumeSessionId
        let permissionMode = effectivePermissionMode

        switch target {
        case .structured:
            Task.detached(priority: .userInitiated) {
                do {
                    let snapshot = try await StructuredWorkerRegistry.shared.spawn(
                        providerId: providerId,
                        directoryPath: folder,
                        model: model,
                        initialPrompt: nil,
                        ownerPid: nil,
                        resumeSessionId: resumeSessionId,
                        permissionMode: permissionMode
                    )
                    await MainActor.run {
                        launchingTarget = nil
                        RecentFoldersStore.record(folder)
                        if let model {
                            AgentModelCatalog.recordCustomModel(model, for: providerId)
                            AgentModelOverrideStore.shared.setModel(model, for: snapshot.id)
                        }
                        onLaunched(.structured(snapshot))
                    }
                } catch {
                    let message = error.localizedDescription
                    await MainActor.run {
                        launchingTarget = nil
                        errorMessage = message.isEmpty ? "結構化協定啟動失敗" : message
                    }
                }
            }

        case .terminalWindow:
            let request = AgentLaunchRequest(
                providerId: providerId,
                directoryPath: folder,
                model: model,
                resumeSessionId: resumeSessionId,
                permissionMode: permissionMode
            )
            Task.detached(priority: .userInitiated) {
                let result = AgentLauncher.launch(request)
                await MainActor.run {
                    launchingTarget = nil
                    if result.success {
                        RecentFoldersStore.record(request.directoryPath)
                        onLaunched(.terminalWindow)
                    } else {
                        errorMessage = result.errorMessage ?? "啟動失敗"
                    }
                }
            }
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
