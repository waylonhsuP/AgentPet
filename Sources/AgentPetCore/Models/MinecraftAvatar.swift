import Foundation

/// 5 Minecraft-inspired skin tone palettes (5 skin tones × 10 hairstyles = 50 unique faces).
public enum MinecraftSkinTone: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case porcelain, classic, honey, bronze, cocoa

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
        public let base, highlight, shade, nose, mouth, cheek, iris: PetColor
    }

    public var palette: Palette {
        func p(_ b: UInt32, _ h: UInt32, _ s: UInt32, _ n: UInt32, _ m: UInt32, _ c: UInt32, _ i: UInt32) -> Palette {
            Palette(base: PetColor(hex: b), highlight: PetColor(hex: h), shade: PetColor(hex: s),
                    nose: PetColor(hex: n), mouth: PetColor(hex: m), cheek: PetColor(hex: c), iris: PetColor(hex: i))
        }
        switch self {
        case .porcelain: return p(0xFCE1CB, 0xFFF1E4, 0xE5BCA0, 0xD4A181, 0xC47B6A, 0xF7B0B0, 0x3B73E0)
        case .classic:   return p(0xE2AE86, 0xF0C5A2, 0xC48C63, 0xAB724B, 0x8F563B, 0xE28E7D, 0x4E42A8)
        case .honey:     return p(0xC98E5B, 0xDDA472, 0xAA7040, 0x915A2E, 0x764326, 0xCE755E, 0x2B825B)
        case .bronze:    return p(0x9E6642, 0xB57C56, 0x804D2D, 0x6A3C20, 0x572E1A, 0xAA5A46, 0x3C8DAD)
        case .cocoa:     return p(0x6B442E, 0x84573D, 0x52311E, 0x402415, 0x361C11, 0x86473C, 0xD99B38)
        }
    }
}

/// 10 distinct Minecraft-style hairstyles (paired with 5 skin tones for 50 combinations).
public enum MinecraftHairstyle: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case classicSteve, sideSwept, spikyPunk, bobCut, twinTails
    case fluffyCurly, longStraight, headbandSport, curtainMiddle, mintCrest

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
        public let primary, highlight, shadow: PetColor
        public let accent: PetColor?
    }

    public var colors: HairColors {
        func c(_ p: UInt32, _ h: UInt32, _ s: UInt32, _ a: UInt32? = nil) -> HairColors {
            HairColors(primary: PetColor(hex: p), highlight: PetColor(hex: h), shadow: PetColor(hex: s), accent: a.map(PetColor.init(hex:)))
        }
        switch self {
        case .classicSteve:  return c(0x3C2618, 0x563925, 0x26170E)
        case .sideSwept:     return c(0xD4A442, 0xF0C76B, 0xA87C28)
        case .spikyPunk:     return c(0x232630, 0x414759, 0x15171F, 0xFF5A5F)
        case .bobCut:        return c(0x9C442B, 0xC25E40, 0x752F1C)
        case .twinTails:     return c(0xE67BA0, 0xFAABC7, 0xBD587C, 0xFFF2A6)
        case .fluffyCurly:   return c(0x442B24, 0x634137, 0x2C1B16)
        case .longStraight:  return c(0x1F2C4D, 0x354B7D, 0x121B30)
        case .headbandSport: return c(0x8F9AA8, 0xBAC5D4, 0x677280, 0xE64949)
        case .curtainMiddle: return c(0x8D6345, 0xB38462, 0x694730)
        case .mintCrest:     return c(0x204B40, 0x336E5F, 0x143029, 0x52E6BD)
        }
    }
}

public struct MinecraftAvatar: Equatable, Hashable, Sendable, Codable {
    public let skinTone: MinecraftSkinTone
    public let hairstyle: MinecraftHairstyle

    public init(skinTone: MinecraftSkinTone, hairstyle: MinecraftHairstyle) {
        self.skinTone = skinTone; self.hairstyle = hairstyle
    }

    public var summaryLabel: String { "\(hairstyle.displayName) · \(skinTone.displayName)" }

    public static func random(avoiding existing: Set<MinecraftAvatar> = []) -> MinecraftAvatar {
        let all = MinecraftSkinTone.allCases.flatMap { s in MinecraftHairstyle.allCases.map { MinecraftAvatar(skinTone: s, hairstyle: $0) } }
        return all.filter { !existing.contains($0) }.randomElement() ?? all.randomElement() ?? MinecraftAvatar(skinTone: .classic, hairstyle: .classicSteve)
    }
}
