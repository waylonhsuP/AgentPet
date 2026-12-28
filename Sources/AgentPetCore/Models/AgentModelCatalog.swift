import Foundation

/// Represents a selectable model preset for a given AI CLI provider.
public struct AgentModelOption: Identifiable, Equatable, Hashable, Sendable {
    /// Empty string represents the CLI's built-in default model.
    public let id: String
    public let label: String
    public let detail: String

    public init(id: String, label: String, detail: String = "") {
        self.id = id
        self.label = label
        self.detail = detail
    }

    public var isDefault: Bool {
        id.isEmpty
    }
}

/// Central catalog of model presets, CLI launch/resume flags, live `/model` commands,
/// and persisted custom models per provider (`claude`, `codex`, `agy`).
public enum AgentModelCatalog {
    private static let customModelsPrefix = "agentpet.customModels."

    /// Built-in presets for each provider (empty `id` means CLI default).
    public static func presets(for providerId: String) -> [AgentModelOption] {
        switch providerId.lowercased() {
        case "claude":
            return [
                AgentModelOption(id: "", label: "預設", detail: "CLI 預設模型"),
                AgentModelOption(id: "opus", label: "Opus", detail: "最強推理 / 複雜架構"),
                AgentModelOption(id: "sonnet", label: "Sonnet", detail: "日常開發主力（平衡）"),
                AgentModelOption(id: "haiku", label: "Haiku", detail: "極速輕量任務"),
                AgentModelOption(id: "fable", label: "Fable", detail: "旗艦深度思考")
            ]

        case "codex":
            return [
                AgentModelOption(id: "", label: "預設", detail: "CLI 預設模型"),
                AgentModelOption(id: "gpt-5.4", label: "gpt-5.4", detail: "最新旗艦模型"),
                AgentModelOption(id: "gpt-5.3-codex", label: "gpt-5.3-codex", detail: "Codex 專用主力"),
                AgentModelOption(id: "gpt-5.2-codex", label: "gpt-5.2-codex", detail: "穩定程式模型"),
                AgentModelOption(id: "gpt-5.1-codex-mini", label: "codex-mini", detail: "快速輕量"),
                AgentModelOption(id: "o3", label: "o3", detail: "高強度推理"),
                AgentModelOption(id: "o4-mini", label: "o4-mini", detail: "快速推理")
            ]

        case "agy":
            return [
                AgentModelOption(id: "", label: "預設", detail: "CLI 預設模型"),
                AgentModelOption(id: "pro", label: "Pro", detail: "深度推理與重構"),
                AgentModelOption(id: "flash", label: "Flash", detail: "快速均衡"),
                AgentModelOption(id: "flash-lite", label: "Flash Lite", detail: "極速輕量")
            ]

        default:
            return [
                AgentModelOption(id: "", label: "預設", detail: "CLI 預設模型")
            ]
        }
    }

    /// Combines built-in presets with any user-saved custom model IDs for this provider.
    public static func allOptions(for providerId: String) -> [AgentModelOption] {
        let builtIn = presets(for: providerId)
        let builtInIds = Set(builtIn.map { $0.id.lowercased() })
        let custom = savedCustomModels(for: providerId)
            .filter { !builtInIds.contains($0.lowercased()) }
            .map { AgentModelOption(id: $0, label: $0, detail: "自訂模型") }
        return builtIn + custom
    }

    /// Loads recently used custom model IDs for a provider from UserDefaults.
    public static func savedCustomModels(for providerId: String) -> [String] {
        let key = customModelsPrefix + providerId.lowercased()
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    /// Persists a custom model ID (if non-empty and not already in built-in presets) for quick reuse.
    public static func recordCustomModel(_ modelId: String, for providerId: String) {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let builtInIds = Set(presets(for: providerId).map { $0.id.lowercased() })
        if builtInIds.contains(trimmed.lowercased()) {
            return
        }

        let key = customModelsPrefix + providerId.lowercased()
        var existing = savedCustomModels(for: providerId).filter { $0.lowercased() != trimmed.lowercased() }
        existing.insert(trimmed, at: 0)
        if existing.count > 6 {
            existing = Array(existing.prefix(6))
        }
        UserDefaults.standard.set(existing, forKey: key)
    }

    /// Returns CLI launch arguments to pin a model when spawning a brand-new interactive session.
    public static func launchArguments(for providerId: String, model: String?) -> [String] {
        guard let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return []
        }

        switch providerId.lowercased() {
        case "codex":
            return ["-m", trimmed]
        default:
            return ["--model", trimmed]
        }
    }

    /// Builds the interactive slash command to switch models inside a live terminal session.
    /// Returns `"/model <model>"`, or `"/model default"` / `"/model"` when resetting to default.
    public static func interactiveSwitchCommand(for providerId: String, model: String?) -> String {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return providerId.lowercased() == "claude" ? "/model default" : "/model"
        }
        return "/model \(trimmed)"
    }

    /// Compact human-friendly badge text for a raw model string (e.g. `claude-sonnet-4-6-20260101` -> `sonnet-4-6`).
    public static func shortDisplayName(for rawModel: String?) -> String? {
        guard let raw = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }

        var cleaned = raw
        if cleaned.hasPrefix("claude-") {
            cleaned = String(cleaned.dropFirst("claude-".count))
        }
        // Strip trailing 8-digit date snapshot suffix like `-20250929` for compact badges.
        if cleaned.count > 9 {
            let suffix = cleaned.suffix(9)
            if suffix.first == "-", suffix.dropFirst().allSatisfy(\.isNumber) {
                cleaned = String(cleaned.dropLast(9))
            }
        }
        return cleaned
    }
}

/// In-memory per-agent model override store shared between right-click context menu and mini chat drawer.
@MainActor
public final class AgentModelOverrideStore {
    public static let shared = AgentModelOverrideStore()
    private var overrides: [String: String] = [:]

    private init() {}

    public func model(for agentId: String) -> String? {
        overrides[agentId]
    }

    public func setModel(_ model: String?, for agentId: String) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            overrides.removeValue(forKey: agentId)
        } else {
            overrides[agentId] = trimmed
        }
    }
}
