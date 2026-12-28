import Foundation

/// 15 iconic anime characters rendered in crisp Minecraft 8×8 pixel-head style.
public enum AnimeCharacter: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case gojo, luffy, tanjiro, nezuko, naruto, miku, frieren, anya
    case goku, pikachu, chopper, pochita, chiikawa, hachiware, usagi

    private var metadata: (name: String, series: String) {
        switch self {
        case .gojo:      return ("五條悟", "咒術迴戰")
        case .luffy:     return ("魯夫", "海賊王")
        case .tanjiro:   return ("炭治郎", "鬼滅之刃")
        case .nezuko:    return ("禰豆子", "鬼滅之刃")
        case .naruto:    return ("鳴人", "火影忍者")
        case .miku:      return ("初音未來", "Vocaloid")
        case .frieren:   return ("芙莉蓮", "葬送的芙莉蓮")
        case .anya:      return ("安妮亞", "間諜家家酒")
        case .goku:      return ("孫悟空", "七龍珠")
        case .pikachu:   return ("皮卡丘", "寶可夢")
        case .chopper:   return ("喬巴", "海賊王")
        case .pochita:   return ("波奇塔", "鏈鋸人")
        case .chiikawa:  return ("吉伊卡哇", "吉伊卡哇")
        case .hachiware: return ("小八貓", "吉伊卡哇")
        case .usagi:     return ("烏薩奇", "吉伊卡哇")
        }
    }

    public var displayName: String { metadata.name }
    public var seriesName: String { metadata.series }
    public var menuTitle: String { "\(displayName)（\(seriesName)）" }
}

public enum AvatarStyleMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case mixed, animeOnly, minecraftOnly

    public var displayName: String {
        switch self {
        case .mixed: return "全部混合（動漫 + Minecraft）"
        case .animeOnly: return "只顯示動漫角色（15 位）"
        case .minecraftOnly: return "只顯示 Minecraft 隨機（10×5）"
        }
    }
}

public enum PetAvatar: Equatable, Hashable, Sendable, Codable {
    case minecraft(MinecraftAvatar)
    case anime(AnimeCharacter)

    public var summaryLabel: String {
        switch self {
        case .minecraft(let mc): return mc.summaryLabel
        case .anime(let ch): return "\(ch.displayName) · \(ch.seriesName)"
        }
    }

    public static func random(mode: AvatarStyleMode = .mixed, avoiding existing: Set<PetAvatar> = []) -> PetAvatar {
        let animePool = AnimeCharacter.allCases.map(PetAvatar.anime)
        let mcPool = MinecraftSkinTone.allCases.flatMap { s in MinecraftHairstyle.allCases.map { PetAvatar.minecraft(MinecraftAvatar(skinTone: s, hairstyle: $0)) } }

        switch mode {
        case .animeOnly:
            return animePool.filter { !existing.contains($0) }.randomElement() ?? animePool.randomElement() ?? .anime(.gojo)
        case .minecraftOnly:
            return mcPool.filter { !existing.contains($0) }.randomElement() ?? mcPool.randomElement() ?? .minecraft(MinecraftAvatar(skinTone: .classic, hairstyle: .classicSteve))
        case .mixed:
            let unusedA = animePool.filter { !existing.contains($0) }
            let unusedM = mcPool.filter { !existing.contains($0) }
            if Double.random(in: 0..<1) < 0.55, let pick = unusedA.randomElement() { return pick }
            if let pick = unusedM.randomElement() { return pick }
            return (unusedA + unusedM).randomElement() ?? (animePool + mcPool).randomElement() ?? .anime(.luffy)
        }
    }
}
