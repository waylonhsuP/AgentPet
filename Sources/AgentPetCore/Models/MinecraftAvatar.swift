import Foundation

/// 5 Minecraft-inspired skin tone palettes (5 skin tones × 10 hairstyles = 50 unique faces).
public enum MinecraftSkinTone: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case porcelain
    case classic
    case honey
    case bronze
    case cocoa

    public var displayName: String {
        switch self {
        case .porcelain: return "白皙膚"
        case .classic: return "經典麥色"
        case .honey: return "陽光蜜糖"
        case .bronze: return "溫潤古銅"
        case .cocoa: return "深邃可可"
        }
    }

    public struct Palette: Equatable, Hashable, Sendable {
        public let base: PetColor
        public let highlight: PetColor
        public let shade: PetColor
        public let nose: PetColor
        public let mouth: PetColor
        public let cheek: PetColor
        public let iris: PetColor
    }

    public var palette: Palette {
        switch self {
        case .porcelain:
            return Palette(
                base: PetColor(hex: 0xFCE1CB),
                highlight: PetColor(hex: 0xFFF1E4),
                shade: PetColor(hex: 0xE5BCA0),
                nose: PetColor(hex: 0xD4A181),
                mouth: PetColor(hex: 0xC47B6A),
                cheek: PetColor(hex: 0xF7B0B0),
                iris: PetColor(hex: 0x3B73E0)
            )
        case .classic:
            return Palette(
                base: PetColor(hex: 0xE2AE86),
                highlight: PetColor(hex: 0xF0C5A2),
                shade: PetColor(hex: 0xC48C63),
                nose: PetColor(hex: 0xAB724B),
                mouth: PetColor(hex: 0x8F563B),
                cheek: PetColor(hex: 0xE28E7D),
                iris: PetColor(hex: 0x4E42A8)
            )
        case .honey:
            return Palette(
                base: PetColor(hex: 0xC98E5B),
                highlight: PetColor(hex: 0xDDA472),
                shade: PetColor(hex: 0xAA7040),
                nose: PetColor(hex: 0x915A2E),
                mouth: PetColor(hex: 0x764326),
                cheek: PetColor(hex: 0xCE755E),
                iris: PetColor(hex: 0x2B825B)
            )
        case .bronze:
            return Palette(
                base: PetColor(hex: 0x9E6642),
                highlight: PetColor(hex: 0xB57C56),
                shade: PetColor(hex: 0x804D2D),
                nose: PetColor(hex: 0x6A3C20),
                mouth: PetColor(hex: 0x572E1A),
                cheek: PetColor(hex: 0xAA5A46),
                iris: PetColor(hex: 0x3C8DAD)
            )
        case .cocoa:
            return Palette(
                base: PetColor(hex: 0x6B442E),
                highlight: PetColor(hex: 0x84573D),
                shade: PetColor(hex: 0x52311E),
                nose: PetColor(hex: 0x402415),
                mouth: PetColor(hex: 0x361C11),
                cheek: PetColor(hex: 0x86473C),
                iris: PetColor(hex: 0xD99B38)
            )
        }
    }
}

/// 10 distinct Minecraft-style hairstyles (paired with 5 skin tones for 50 combinations).
public enum MinecraftHairstyle: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case classicSteve
    case sideSwept
    case spikyPunk
    case bobCut
    case twinTails
    case fluffyCurly
    case longStraight
    case headbandSport
    case curtainMiddle
    case mintCrest

    public var displayName: String {
        switch self {
        case .classicSteve: return "經典平瀏海"
        case .sideSwept: return "金髮斜瀏海"
        case .spikyPunk: return "刺蝟龐克頭"
        case .bobCut: return "焦糖鮑伯頭"
        case .twinTails: return "櫻粉雙馬尾"
        case .fluffyCurly: return "蓬鬆捲捲頭"
        case .longStraight: return "午夜長直髮"
        case .headbandSport: return "銀灰髮帶風"
        case .curtainMiddle: return "奶茶中分頭"
        case .mintCrest: return "薄荷挑染頭"
        }
    }

    public struct HairColors: Equatable, Hashable, Sendable {
        public let primary: PetColor
        public let highlight: PetColor
        public let shadow: PetColor
        public let accent: PetColor?
    }

    public var colors: HairColors {
        switch self {
        case .classicSteve:
            return HairColors(
                primary: PetColor(hex: 0x3C2618),
                highlight: PetColor(hex: 0x563925),
                shadow: PetColor(hex: 0x26170E),
                accent: nil
            )
        case .sideSwept:
            return HairColors(
                primary: PetColor(hex: 0xD4A442),
                highlight: PetColor(hex: 0xF0C76B),
                shadow: PetColor(hex: 0xA87C28),
                accent: nil
            )
        case .spikyPunk:
            return HairColors(
                primary: PetColor(hex: 0x232630),
                highlight: PetColor(hex: 0x414759),
                shadow: PetColor(hex: 0x15171F),
                accent: PetColor(hex: 0xFF5A5F)
            )
        case .bobCut:
            return HairColors(
                primary: PetColor(hex: 0x9C442B),
                highlight: PetColor(hex: 0xC25E40),
                shadow: PetColor(hex: 0x752F1C),
                accent: nil
            )
        case .twinTails:
            return HairColors(
                primary: PetColor(hex: 0xE67BA0),
                highlight: PetColor(hex: 0xFAABC7),
                shadow: PetColor(hex: 0xBD587C),
                accent: PetColor(hex: 0xFFF2A6)
            )
        case .fluffyCurly:
            return HairColors(
                primary: PetColor(hex: 0x442B24),
                highlight: PetColor(hex: 0x634137),
                shadow: PetColor(hex: 0x2C1B16),
                accent: nil
            )
        case .longStraight:
            return HairColors(
                primary: PetColor(hex: 0x1F2C4D),
                highlight: PetColor(hex: 0x354B7D),
                shadow: PetColor(hex: 0x121B30),
                accent: nil
            )
        case .headbandSport:
            return HairColors(
                primary: PetColor(hex: 0x8F9AA8),
                highlight: PetColor(hex: 0xBAC5D4),
                shadow: PetColor(hex: 0x677280),
                accent: PetColor(hex: 0xE64949)
            )
        case .curtainMiddle:
            return HairColors(
                primary: PetColor(hex: 0x8D6345),
                highlight: PetColor(hex: 0xB38462),
                shadow: PetColor(hex: 0x694730),
                accent: nil
            )
        case .mintCrest:
            return HairColors(
                primary: PetColor(hex: 0x204B40),
                highlight: PetColor(hex: 0x336E5F),
                shadow: PetColor(hex: 0x143029),
                accent: PetColor(hex: 0x52E6BD)
            )
        }
    }
}

/// Randomly combined Minecraft avatar pairing 1 of 5 skin tones with 1 of 10 hairstyles.
public struct MinecraftAvatar: Equatable, Hashable, Sendable, Codable {
    public let skinTone: MinecraftSkinTone
    public let hairstyle: MinecraftHairstyle

    public init(skinTone: MinecraftSkinTone, hairstyle: MinecraftHairstyle) {
        self.skinTone = skinTone
        self.hairstyle = hairstyle
    }

    public var summaryLabel: String {
        "\(hairstyle.displayName) · \(skinTone.displayName)"
    }

    /// Generates a random combination, preferring combos not already in `avoiding`.
    public static func random(avoiding existing: Set<MinecraftAvatar> = []) -> MinecraftAvatar {
        let allCombos: [MinecraftAvatar] = MinecraftSkinTone.allCases.flatMap { skin in
            MinecraftHairstyle.allCases.map { hair in
                MinecraftAvatar(skinTone: skin, hairstyle: hair)
            }
        }
        let available = allCombos.filter { !existing.contains($0) }
        if let pick = available.randomElement() {
            return pick
        }
        return allCombos.randomElement() ?? MinecraftAvatar(skinTone: .classic, hairstyle: .classicSteve)
    }
}
