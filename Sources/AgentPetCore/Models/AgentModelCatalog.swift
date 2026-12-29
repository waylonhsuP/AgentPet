import Foundation

public struct AgentModelOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let detail: String
    public init(id: String, label: String, detail: String = "") { self.id = id; self.label = label; self.detail = detail }
    public var isDefault: Bool { id.isEmpty }
}

/// Central catalog of model presets, CLI launch/resume flags, and persisted custom models per provider.
public enum AgentModelCatalog {
    private static let customModelsPrefix = "agentpet.customModels."

    public static func presets(for providerId: String) -> [AgentModelOption] {
        switch providerId.lowercased() {
        case "claude":
            return [
                .init(id: "", label: "預設", detail: "CLI 預設模型"),
                .init(id: "opus", label: "Opus", detail: "最強推理 / 複雜架構"),
                .init(id: "sonnet", label: "Sonnet", detail: "日常開發主力（平衡）"),
                .init(id: "haiku", label: "Haiku", detail: "極速輕量任務"),
                .init(id: "opusplan", label: "Opus Plan", detail: "規劃用 Opus、執行用 Sonnet")
            ]
        case "codex":
            return [
                .init(id: "", label: "預設", detail: "CLI 預設模型"),
                .init(id: "gpt-5.4", label: "gpt-5.4", detail: "最新旗艦模型"),
                .init(id: "gpt-5.3-codex", label: "gpt-5.3-codex", detail: "Codex 專用主力"),
                .init(id: "gpt-5.2-codex", label: "gpt-5.2-codex", detail: "穩定程式模型"),
                .init(id: "gpt-5.1-codex-mini", label: "codex-mini", detail: "快速輕量"),
                .init(id: "o3", label: "o3", detail: "高強度推理"),
                .init(id: "o4-mini", label: "o4-mini", detail: "快速推理")
            ]
        case "agy":
            return [
                .init(id: "", label: "預設", detail: "CLI 預設模型"),
                .init(id: "pro", label: "Pro", detail: "深度推理與重構"),
                .init(id: "flash", label: "Flash", detail: "快速均衡"),
                .init(id: "flash-lite", label: "Flash Lite", detail: "極速輕量")
            ]
        default:
            return [.init(id: "", label: "預設", detail: "CLI 預設模型")]
        }
    }

    public static func allOptions(for providerId: String) -> [AgentModelOption] {
        let builtIn = presets(for: providerId)
        let builtInIds = Set(builtIn.map { $0.id.lowercased() })
        return builtIn + savedCustomModels(for: providerId)
            .filter { !builtInIds.contains($0.lowercased()) }
            .map { AgentModelOption(id: $0, label: $0, detail: "自訂模型") }
    }

    public static func savedCustomModels(for providerId: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: customModelsPrefix + providerId.lowercased()) ?? []
    }

    public static func recordCustomModel(_ modelId: String, for providerId: String) {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Set(presets(for: providerId).map { $0.id.lowercased() }).contains(trimmed.lowercased()) else { return }
        let updated = Array(([trimmed] + savedCustomModels(for: providerId).filter { $0.lowercased() != trimmed.lowercased() }).prefix(6))
        UserDefaults.standard.set(updated, forKey: customModelsPrefix + providerId.lowercased())
    }

    public static func launchArguments(for providerId: String, model: String?) -> [String] {
        guard let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return [] }
        return providerId.lowercased() == "codex" ? ["-m", trimmed] : ["--model", trimmed]
    }

    public static func interactiveResumeLaunchArguments(for providerId: String, sessionId: String?, model: String?) -> [String] {
        let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validSid = (sid?.isEmpty == false) ? sid : nil
        let modelArgs = launchArguments(for: providerId, model: model)
        if providerId.lowercased() == "codex" {
            return modelArgs + (validSid.map { ["resume", $0] } ?? [])
        }
        return (validSid.map { ["--resume", $0] } ?? []) + modelArgs
    }

    public static func interactiveSwitchCommand(for providerId: String, model: String?) -> String {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { return providerId.lowercased() == "claude" ? "/model default" : "/model" }
        return "/model \(trimmed)"
    }

    public static func shortDisplayName(for rawModel: String?) -> String? {
        guard let raw = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        var cleaned = raw.hasPrefix("claude-") ? String(raw.dropFirst("claude-".count)) : raw
        if cleaned.count > 9 {
            let suffix = cleaned.suffix(9)
            if suffix.first == "-", suffix.dropFirst().allSatisfy(\.isNumber) { cleaned = String(cleaned.dropLast(9)) }
        }
        return cleaned
    }
}

/// Guards background/detached terminal sessions against interactive TUI slash commands that crash detached PTYs.
public enum SlashCommandGuard {
    public enum Decision: Equatable, Sendable {
        case allow
        case routeToModelSwitch(model: String?)
        case routeToSessionResume(sessionId: String?)
        case blockInteractiveTUI(command: String)
    }

    private static let blocked: Set<String> = [
        "/config", "/mcp", "/permissions", "/login", "/logout", "/vim", "/hooks",
        "/theme", "/help", "/status", "/init", "/exit", "/quit", "/agents", "/memory",
        "/terminal-setup", "/doctor", "/review",
        "/usage", "/stats", "/cost", "/context", "/plugins", "/plugin", "/tasks", "/bashes",
        "/export", "/rename", "/rewind", "/upgrade", "/extra-usage", "/rate-limit-options",
        "/ide", "/add-dir", "/release-notes", "/bug", "/feedback", "/output-style",
        "/statusline", "/privacy-settings", "/keybindings", "/sandbox", "/diff", "/copy",
        "/teleport", "/remote-control", "/desktop", "/chrome", "/mobile", "/voice",
        "/insights", "/color", "/effort"
    ]

    public static func evaluate(_ rawInput: String) -> Decision {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return .allow }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first?.lowercased() else { return .allow }
        if first == "/model" {
            let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return .routeToModelSwitch(model: arg.isEmpty ? nil : arg)
        }
        if first == "/resume" {
            let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return .routeToSessionResume(sessionId: arg.isEmpty ? nil : arg)
        }
        return blocked.contains(first) ? .blockInteractiveTUI(command: first) : .allow
    }
}

@MainActor
public final class AgentModelOverrideStore {
    public static let shared = AgentModelOverrideStore()
    private var overrides: [String: String] = [:]
    private init() {}

    public func model(for agentId: String) -> String? { overrides[agentId] }
    public func setModel(_ model: String?, for agentId: String) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { overrides.removeValue(forKey: agentId) } else { overrides[agentId] = trimmed }
    }
}
