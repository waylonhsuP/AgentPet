import Foundation

/// High-level lifecycle status of a running AI CLI agent.
public enum AgentState: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case working
    case waiting
    case idle

    public var displayName: String {
        switch self {
        case .working: return "運作中 (Working)"
        case .waiting: return "等待中 (Waiting)"
        case .idle: return "閒置中 (Idle)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .working: return "Working"
        case .waiting: return "Waiting"
        case .idle: return "Idle"
        }
    }
}

/// RGB color representation without depending on AppKit/SwiftUI inside AgentPetCore.
public struct PetColor: Equatable, Hashable, Sendable, Codable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(hex: UInt32) {
        self.r = Double((hex >> 16) & 0xFF) / 255.0
        self.g = Double((hex >> 8) & 0xFF) / 255.0
        self.b = Double(hex & 0xFF) / 255.0
    }
}

/// Visual theme and character style for a specific CLI agent type.
public struct AgentTheme: Equatable, Hashable, Sendable {
    public enum AccessoryStyle: String, Equatable, Hashable, Sendable {
        case sprout      // Cute pixel sprout / spark (Claude)
        case halo        // Floating antigravity halo dot (agy)
        case antenna     // Classic robot antenna (extensible default)
    }

    public let bodyPrimary: PetColor
    public let bodyHighlight: PetColor
    public let bodyShadow: PetColor
    public let bellyColor: PetColor
    public let cheekColor: PetColor
    public let accentColor: PetColor
    public let outlineColor: PetColor
    public let accessory: AccessoryStyle

    public init(
        bodyPrimary: PetColor,
        bodyHighlight: PetColor,
        bodyShadow: PetColor,
        bellyColor: PetColor,
        cheekColor: PetColor,
        accentColor: PetColor,
        outlineColor: PetColor = PetColor(hex: 0x26202C),
        accessory: AccessoryStyle
    ) {
        self.bodyPrimary = bodyPrimary
        self.bodyHighlight = bodyHighlight
        self.bodyShadow = bodyShadow
        self.bellyColor = bellyColor
        self.cheekColor = cheekColor
        self.accentColor = accentColor
        self.outlineColor = outlineColor
        self.accessory = accessory
    }

    /// Warm terracotta coral palette for Claude Code.
    public static let claude = AgentTheme(
        bodyPrimary: PetColor(hex: 0xD97757),
        bodyHighlight: PetColor(hex: 0xF0A084),
        bodyShadow: PetColor(hex: 0xA84E32),
        bellyColor: PetColor(hex: 0xFBE5D8),
        cheekColor: PetColor(hex: 0xFF8C94),
        accentColor: PetColor(hex: 0xFFD166),
        accessory: .sprout
    )

    /// Cosmic indigo & cyan palette for Antigravity CLI (agy).
    public static let agy = AgentTheme(
        bodyPrimary: PetColor(hex: 0x5A78F6),
        bodyHighlight: PetColor(hex: 0x8BA8FF),
        bodyShadow: PetColor(hex: 0x3549A8),
        bellyColor: PetColor(hex: 0xDCEBFF),
        cheekColor: PetColor(hex: 0x73F2FF),
        accentColor: PetColor(hex: 0x5CE1E6),
        accessory: .halo
    )

    /// Emerald-teal palette for OpenAI Codex CLI (`codex`).
    public static let codex = AgentTheme(
        bodyPrimary: PetColor(hex: 0x10A37F),
        bodyHighlight: PetColor(hex: 0x3FD6B0),
        bodyShadow: PetColor(hex: 0x0A7057),
        bellyColor: PetColor(hex: 0xDDFBF2),
        cheekColor: PetColor(hex: 0x7CF7D4),
        accentColor: PetColor(hex: 0x6FFFE9),
        accessory: .antenna
    )

    /// Mint green default palette for custom future CLI providers.
    public static let generic = AgentTheme(
        bodyPrimary: PetColor(hex: 0x4ECDC4),
        bodyHighlight: PetColor(hex: 0x82E6DF),
        bodyShadow: PetColor(hex: 0x2F968F),
        bellyColor: PetColor(hex: 0xE2FAF8),
        cheekColor: PetColor(hex: 0xFF9AA2),
        accentColor: PetColor(hex: 0xFFE66D),
        accessory: .antenna
    )
}

/// Raw process entry parsed from `ps -axo pid,etime,comm,args`.
public struct ProcessEntry: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let comm: String
    public let args: String
    public let startedAt: Date?

    public init(pid: Int32, comm: String, args: String, startedAt: Date? = nil) {
        self.pid = pid
        self.comm = comm
        self.args = args
        self.startedAt = startedAt
    }

    /// Lowercased executable basename extracted from `comm`.
    public var commBasename: String {
        URL(fileURLWithPath: comm).lastPathComponent.lowercased()
    }

    /// Whitespace-separated arguments (best-effort; handles typical CLI invocations).
    public var argTokens: [String] {
        args.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}

/// Result returned by a provider's read-only log status inspection.
public struct AgentStatusSnapshot: Equatable, Hashable, Sendable {
    public let state: AgentState
    public let detail: String
    public let source: String
    public let lastActivity: Date?

    public init(
        state: AgentState,
        detail: String,
        source: String = "log",
        lastActivity: Date? = nil
    ) {
        self.state = state
        self.detail = detail
        self.source = source
        self.lastActivity = lastActivity
    }
}

/// Live UI model representing a single detected AI CLI agent process.
public struct AgentInstance: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(providerId)-\(pid)" }

    public let pid: Int32
    public let providerId: String
    public let cliDisplayName: String
    public let theme: AgentTheme
    public let avatar: PetAvatar
    public let cwd: String?
    public let projectLabel: String
    public let state: AgentState
    public let statusDetail: String
    public let statusSource: String
    public let lastActivity: Date?
    public let startedAt: Date?
    public let launchArgs: String
    public let hasUnread: Bool
    public let isDemo: Bool

    public init(
        pid: Int32,
        providerId: String,
        cliDisplayName: String,
        theme: AgentTheme,
        avatar: PetAvatar = .anime(.gojo),
        cwd: String?,
        projectLabel: String,
        state: AgentState,
        statusDetail: String,
        statusSource: String,
        lastActivity: Date?,
        startedAt: Date? = nil,
        launchArgs: String = "",
        hasUnread: Bool = false,
        isDemo: Bool = false
    ) {
        self.pid = pid
        self.providerId = providerId
        self.cliDisplayName = cliDisplayName
        self.theme = theme
        self.avatar = avatar
        self.cwd = cwd
        self.projectLabel = projectLabel
        self.state = state
        self.statusDetail = statusDetail
        self.statusSource = statusSource
        self.lastActivity = lastActivity
        self.startedAt = startedAt
        self.launchArgs = launchArgs
        self.hasUnread = hasUnread
        self.isDemo = isDemo
    }
}

/// Incoming real-time hook notification payload (via Unix socket or localhost HTTP).
public struct HookEvent: Codable, Equatable, Sendable {
    public let pid: Int32?
    public let providerId: String?
    public let cwd: String?
    public let state: AgentState
    public let detail: String?
    public let ttlSeconds: TimeInterval?

    public init(
        pid: Int32? = nil,
        providerId: String? = nil,
        cwd: String? = nil,
        state: AgentState,
        detail: String? = nil,
        ttlSeconds: TimeInterval? = nil
    ) {
        self.pid = pid
        self.providerId = providerId
        self.cwd = cwd
        self.state = state
        self.detail = detail
        self.ttlSeconds = ttlSeconds
    }
}

/// Arrangement style for the floating agent dock (defaults to 3-column 九宮格 grid).
public enum DockLayoutMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case grid3
    case grid4
    case horizontal

    public var displayName: String {
        switch self {
        case .grid3: return "九宮格（每列 3 個）"
        case .grid4: return "網格（每列 4 個）"
        case .horizontal: return "單排橫列"
        }
    }

    /// Number of items per row, or `nil` for an unbounded single horizontal strip.
    public var columns: Int? {
        switch self {
        case .grid3: return 3
        case .grid4: return 4
        case .horizontal: return nil
        }
    }
}

/// Pure helper that slices dock slots into fixed-column rows for eager grid rendering.
public enum DockGridLayout {
    public static func chunkRows<T>(_ items: [T], columns: Int) -> [[T]] {
        let safeCols = max(1, columns)
        guard !items.isEmpty else { return [] }
        var rows: [[T]] = []
        rows.reserveCapacity((items.count + safeCols - 1) / safeCols)
        var start = 0
        while start < items.count {
            let end = min(start + safeCols, items.count)
            rows.append(Array(items[start..<end]))
            start = end
        }
        return rows
    }
}
