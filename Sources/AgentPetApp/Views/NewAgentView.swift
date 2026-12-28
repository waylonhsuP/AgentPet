import AppKit
import SwiftUI
import AgentPetCore

/// Floating form allowing the user to spawn a new `claude`, `codex`, or `agy` agent directly on any chosen folder
/// without opening a terminal or typing commands.
struct NewAgentView: View {
    let suggestedFolders: [String]
    let onLaunched: () -> Void
    let onClose: () -> Void

    @State private var selectedProviderId: String = "claude"
    @State private var selectedModelId: String = ""
    @State private var customModelInput: String = ""
    @State private var selectedFolderPath: String = ""
    @State private var selectedMode: AgentLaunchMode = .backgroundTmux
    @State private var claudeAvailable: Bool = true
    @State private var codexAvailable: Bool = true
    @State private var agyAvailable: Bool = true
    @State private var tmuxAvailable: Bool = true
    @State private var recentFolders: [String] = []
    @State private var isLaunching: Bool = false
    @State private var errorMessage: String?

    private var effectiveLaunchModel: String? {
        let custom = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return custom
        }
        return selectedModelId.isEmpty ? nil : selectedModelId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerBar
            Divider().background(Color.white.opacity(0.12))

            VStack(alignment: .leading, spacing: 11) {
                providerSelector
                modelSelector
                folderSelector
                modeSelector

                if let error = errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(red: 1.0, green: 0.48, blue: 0.42))
                        Text(error)
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.75))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(red: 0.45, green: 0.12, blue: 0.12).opacity(0.55))
                    )
                }

                Spacer(minLength: 0)

                footerButtons
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .frame(width: 390, height: 430)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.09, green: 0.10, blue: 0.14).opacity(0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            loadInitialState()
        }
    }

    // MARK: - Sections

    private var headerBar: some View {
        HStack {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(Color(red: 0.45, green: 0.85, blue: 1.0))

            Text("新增 AI Agent")
                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                .foregroundColor(.white)

            Spacer()

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.72))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("關閉 (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private var providerSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("選擇 Agent 類型")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.62))

            HStack(spacing: 7) {
                providerCard(
                    id: "claude",
                    title: "Claude",
                    subtitle: claudeAvailable ? "claude" : "未偵測到",
                    accent: AgentTheme.claude.bodyPrimary.swiftUIColor,
                    available: claudeAvailable
                )
                providerCard(
                    id: "codex",
                    title: "Codex",
                    subtitle: codexAvailable ? "codex" : "未偵測到",
                    accent: AgentTheme.codex.bodyPrimary.swiftUIColor,
                    available: codexAvailable
                )
                providerCard(
                    id: "agy",
                    title: "Antigravity",
                    subtitle: agyAvailable ? "agy" : "未偵測到",
                    accent: AgentTheme.agy.bodyPrimary.swiftUIColor,
                    available: agyAvailable
                )
            }
        }
    }

    private func providerCard(
        id: String,
        title: String,
        subtitle: String,
        accent: Color,
        available: Bool
    ) -> some View {
        let isSelected = (selectedProviderId == id)
        return Button(action: {
            if selectedProviderId != id {
                selectedProviderId = id
                selectedModelId = ""
                customModelInput = ""
            }
        }) {
            HStack(spacing: 6) {
                Circle()
                    .fill(available ? accent : Color.gray.opacity(0.45))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(subtitle)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(available ? .white.opacity(0.55) : Color(red: 1.0, green: 0.58, blue: 0.52))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.22) : Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected ? accent.opacity(0.9) : Color.white.opacity(0.12),
                                lineWidth: isSelected ? 1.3 : 0.8
                            )
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var modelSelector: some View {
        let options = AgentModelCatalog.allOptions(for: selectedProviderId)
        let accent: Color = {
            switch selectedProviderId {
            case "codex": return AgentTheme.codex.bodyPrimary.swiftUIColor
            case "agy": return AgentTheme.agy.bodyPrimary.swiftUIColor
            default: return AgentTheme.claude.bodyPrimary.swiftUIColor
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("選擇 Model（可選）")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.62))
                Spacer()
                if let active = effectiveLaunchModel {
                    Text(active)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(accent)
                        .lineLimit(1)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(options) { option in
                        let isChosen = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && selectedModelId == option.id
                        Button(action: {
                            customModelInput = ""
                            selectedModelId = option.id
                        }) {
                            Text(option.label)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(isChosen ? .white : .white.opacity(0.76))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(isChosen ? accent.opacity(0.35) : Color.white.opacity(0.07))
                                        .overlay(
                                            Capsule().strokeBorder(
                                                isChosen ? accent.opacity(0.95) : Color.white.opacity(0.14),
                                                lineWidth: isChosen ? 1.1 : 0.8
                                            )
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .help(option.detail.isEmpty ? option.label : option.detail)
                    }
                }
            }

            TextField("或輸入自訂 Model ID（留空則依上方選項）...", text: $customModelInput)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(
                                    customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? Color.white.opacity(0.12)
                                        : accent.opacity(0.85),
                                    lineWidth: 0.9
                                )
                        )
                )
        }
    }

    private var folderSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("指定專案資料夾")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.62))

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 0.48, green: 0.78, blue: 1.0))

                    Text(selectedFolderPath.isEmpty ? "尚未選擇資料夾..." : abbreviatedPath(selectedFolderPath))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(selectedFolderPath.isEmpty ? .white.opacity(0.42) : .white)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                        )
                )

                Button(action: pickFolder) {
                    Text("瀏覽...")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
            }

            if !recentFolders.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(recentFolders, id: \.self) { path in
                            let folderName = URL(fileURLWithPath: path).lastPathComponent
                            let isChosen = (selectedFolderPath == path)
                            Button(action: { selectedFolderPath = path }) {
                                Text(folderName)
                                    .font(.system(size: 10, weight: .medium, design: .rounded))
                                    .foregroundColor(isChosen ? .white : .white.opacity(0.75))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        Capsule()
                                            .fill(isChosen ? Color(red: 0.32, green: 0.62, blue: 1.0).opacity(0.45) : Color.white.opacity(0.08))
                                            .overlay(
                                                Capsule().strokeBorder(
                                                    isChosen ? Color(red: 0.50, green: 0.80, blue: 1.0) : Color.white.opacity(0.12),
                                                    lineWidth: 0.8
                                                )
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(path)
                        }
                    }
                }
            }
        }
    }

    private var modeSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("啟動方式")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.62))

            HStack(spacing: 8) {
                modeChip(
                    mode: .backgroundTmux,
                    title: "背景免終端",
                    icon: "sparkles",
                    subtitle: tmuxAvailable ? "直接從迷你視窗對話" : "需先安裝 tmux"
                )
                modeChip(
                    mode: .terminalWindow,
                    title: "開終端機視窗",
                    icon: "terminal",
                    subtitle: "另開 Terminal 分頁"
                )
            }
        }
    }

    private func modeChip(mode: AgentLaunchMode, title: String, icon: String, subtitle: String) -> some View {
        let isSelected = (selectedMode == mode)
        return Button(action: { selectedMode = mode }) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                    .foregroundColor(isSelected ? Color(red: 0.45, green: 0.90, blue: 0.65) : .white.opacity(0.55))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.white)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.50))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color(red: 0.22, green: 0.72, blue: 0.48).opacity(0.22) : Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color(red: 0.35, green: 0.88, blue: 0.60).opacity(0.85) : Color.white.opacity(0.12),
                                lineWidth: 0.9
                            )
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var footerButtons: some View {
        HStack {
            Spacer()

            Button(action: onClose) {
                Text("取消")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)

            Button(action: launchAgent) {
                HStack(spacing: 5) {
                    if isLaunching {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9.5))
                    }
                    Text(isLaunching ? "啟動中..." : "啟動 Agent")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            selectedFolderPath.isEmpty || isLaunching
                                ? Color.white.opacity(0.18)
                                : Color(red: 0.25, green: 0.62, blue: 1.0)
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(selectedFolderPath.isEmpty || isLaunching)
        }
    }

    // MARK: - Actions

    private func loadInitialState() {
        var merged: [String] = []
        var seen: Set<String> = []
        for path in RecentFoldersStore.load() + suggestedFolders {
            if !path.isEmpty && seen.insert(path).inserted {
                merged.append(path)
            }
        }
        recentFolders = Array(merged.prefix(6))
        if selectedFolderPath.isEmpty, let first = recentFolders.first {
            selectedFolderPath = first
        }

        Task.detached(priority: .userInitiated) {
            let hasClaude = AgentLauncher.isCommandAvailable("claude")
            let hasCodex = AgentLauncher.isCommandAvailable("codex")
            let hasAgy = AgentLauncher.isCommandAvailable("agy")
            let hasTmux = AgentLauncher.isCommandAvailable("tmux")
            await MainActor.run {
                claudeAvailable = hasClaude
                codexAvailable = hasCodex
                agyAvailable = hasAgy
                tmuxAvailable = hasTmux
                if !hasClaude {
                    if hasCodex {
                        selectedProviderId = "codex"
                    } else if hasAgy {
                        selectedProviderId = "agy"
                    }
                }
                if !hasTmux {
                    selectedMode = .terminalWindow
                }
            }
        }
    }

    @MainActor
    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇要啟動 Agent 的專案資料夾"
        panel.prompt = "選擇資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.level = .floating

        if !selectedFolderPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: selectedFolderPath, isDirectory: true)
        }

        if panel.runModal() == .OK, let url = panel.url {
            selectedFolderPath = url.path
            errorMessage = nil
        }
    }

    private func launchAgent() {
        guard !selectedFolderPath.isEmpty, !isLaunching else { return }
        isLaunching = true
        errorMessage = nil

        let request = AgentLaunchRequest(
            providerId: selectedProviderId,
            directoryPath: selectedFolderPath,
            mode: selectedMode,
            model: effectiveLaunchModel
        )

        Task.detached(priority: .userInitiated) {
            let result = AgentLauncher.launch(request)
            await MainActor.run {
                isLaunching = false
                if result.success {
                    RecentFoldersStore.record(request.directoryPath)
                    onLaunched()
                } else {
                    errorMessage = result.errorMessage ?? "啟動失敗"
                }
            }
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
