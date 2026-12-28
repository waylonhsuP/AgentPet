import AppKit
import SwiftUI
import AgentPetCore

/// Floating form for spawning a new `claude`, `codex`, or `agy` agent on any folder without terminal commands.
struct NewAgentView: View {
    let suggestedFolders: [String]
    let onLaunched: () -> Void
    let onClose: () -> Void

    @State private var selectedProviderId = "claude"
    @State private var selectedModelId = ""
    @State private var customModelInput = ""
    @State private var selectedFolderPath = ""
    @State private var selectedMode: AgentLaunchMode = .backgroundTmux
    @State private var claudeAvailable = true
    @State private var codexAvailable = true
    @State private var agyAvailable = true
    @State private var tmuxAvailable = true
    @State private var recentFolders: [String] = []
    @State private var isLaunching = false
    @State private var errorMessage: String?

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
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(systemName: "plus.circle.fill").font(.system(size: 14)).foregroundColor(Color(hex: 0x73D9FF))
                Text("新增 AI Agent").font(.system(size: 13.5, weight: .bold, design: .rounded)).foregroundColor(.white)
                Spacer()
                GlassCloseButton(helpText: "關閉 (Esc)", action: onClose)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 6)

            Divider().background(Color.white.opacity(0.12))

            VStack(alignment: .leading, spacing: 11) {
                providerSelector
                modelSelector
                folderSelector
                modeSelector

                if let error = errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFF7A6B))
                        Text(error).font(.system(size: 10.5)).foregroundColor(Color(hex: 0xFFC7BF)).lineLimit(2)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0x731F1F, opacity: 0.55)))
                }

                Spacer(minLength: 0)
                footerButtons
            }
            .padding(.horizontal, 14).padding(.bottom, 14)
        }
        .frame(width: 390, height: 430)
        .glassWindowChrome(opacity: 0.96)
        .onAppear(perform: loadInitialState)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white.opacity(0.62))
    }

    private var providerSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("選擇 Agent 類型")
            HStack(spacing: 7) {
                providerCard(id: "claude", title: "Claude", subtitle: claudeAvailable ? "claude" : "未偵測到", accent: AgentTheme.claude.bodyPrimary.swiftUIColor, available: claudeAvailable)
                providerCard(id: "codex", title: "Codex", subtitle: codexAvailable ? "codex" : "未偵測到", accent: AgentTheme.codex.bodyPrimary.swiftUIColor, available: codexAvailable)
                providerCard(id: "agy", title: "Antigravity", subtitle: agyAvailable ? "agy" : "未偵測到", accent: AgentTheme.agy.bodyPrimary.swiftUIColor, available: agyAvailable)
            }
        }
    }

    private func providerCard(id: String, title: String, subtitle: String, accent: Color, available: Bool) -> some View {
        let selected = (selectedProviderId == id)
        return Button(action: {
            if selectedProviderId != id { selectedProviderId = id; selectedModelId = ""; customModelInput = "" }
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

    private var modeSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("啟動方式")
            HStack(spacing: 8) {
                modeChip(.backgroundTmux, title: "背景免終端", icon: "sparkles", subtitle: tmuxAvailable ? "直接從迷你視窗對話" : "需先安裝 tmux")
                modeChip(.terminalWindow, title: "開終端機視窗", icon: "terminal", subtitle: "另開 Terminal 分頁")
            }
        }
    }

    private func modeChip(_ mode: AgentLaunchMode, title: String, icon: String, subtitle: String) -> some View {
        let selected = (selectedMode == mode)
        return Button(action: { selectedMode = mode }) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 10.5)).foregroundColor(selected ? Color(hex: 0x73E6A6) : .white.opacity(0.55))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white)
                    Text(subtitle).font(.system(size: 9)).foregroundColor(.white.opacity(0.50)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .glassBox(radius: 8, fill: selected ? Color(hex: 0x38B87A, opacity: 0.22) : Color.white.opacity(0.05), stroke: selected ? Color(hex: 0x59E099, opacity: 0.85) : Color.white.opacity(0.12))
        }.buttonStyle(.plain)
    }

    private var footerButtons: some View {
        HStack {
            Spacer()
            Button(action: onClose) {
                Text("取消").font(.system(size: 11.5, weight: .medium)).foregroundColor(.white.opacity(0.75))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.08)))
            }.buttonStyle(.plain)

            Button(action: launchAgent) {
                HStack(spacing: 5) {
                    if isLaunching { ProgressView().controlSize(.mini).scaleEffect(0.75) }
                    else { Image(systemName: "play.fill").font(.system(size: 9.5)) }
                    Text(isLaunching ? "啟動中..." : "啟動 Agent").font(.system(size: 11.5, weight: .bold))
                }
                .foregroundColor(.white).padding(.horizontal, 14).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selectedFolderPath.isEmpty || isLaunching ? Color.white.opacity(0.18) : Color(hex: 0x409EFF)))
            }.buttonStyle(.plain).disabled(selectedFolderPath.isEmpty || isLaunching)
        }
    }

    private func loadInitialState() {
        var seen = Set<String>()
        recentFolders = Array((RecentFoldersStore.load() + suggestedFolders).filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(6))
        if selectedFolderPath.isEmpty, let first = recentFolders.first { selectedFolderPath = first }

        Task.detached(priority: .userInitiated) {
            let hasClaude = AgentLauncher.isCommandAvailable("claude")
            let hasCodex = AgentLauncher.isCommandAvailable("codex")
            let hasAgy = AgentLauncher.isCommandAvailable("agy")
            let hasTmux = AgentLauncher.isCommandAvailable("tmux")
            await MainActor.run {
                claudeAvailable = hasClaude; codexAvailable = hasCodex; agyAvailable = hasAgy; tmuxAvailable = hasTmux
                if !hasClaude { selectedProviderId = hasCodex ? "codex" : (hasAgy ? "agy" : "claude") }
                if !hasTmux { selectedMode = .terminalWindow }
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

    private func launchAgent() {
        guard !selectedFolderPath.isEmpty, !isLaunching else { return }
        isLaunching = true; errorMessage = nil
        let request = AgentLaunchRequest(providerId: selectedProviderId, directoryPath: selectedFolderPath, mode: selectedMode, model: effectiveLaunchModel)
        Task.detached(priority: .userInitiated) {
            let result = AgentLauncher.launch(request)
            await MainActor.run {
                isLaunching = false
                if result.success { RecentFoldersStore.record(request.directoryPath); onLaunched() }
                else { errorMessage = result.errorMessage ?? "啟動失敗" }
            }
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
