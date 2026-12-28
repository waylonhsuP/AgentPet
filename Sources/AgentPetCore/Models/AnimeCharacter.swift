import Foundation

/// 15 iconic anime characters rendered in crisp Minecraft 8×8 pixel-head style.
public enum AnimeCharacter: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case gojo
    case luffy
    case tanjiro
    case nezuko
    case naruto
    case miku
    case frieren
    case anya
    case goku
    case pikachu
    case chopper
    case pochita
    case chiikawa
    case hachiware
    case usagi

    public var displayName: String {
        switch self {
        case .gojo: return "五條悟"
        case .luffy: return "魯夫"
        case .tanjiro: return "炭治郎"
        case .nezuko: return "禰豆子"
        case .naruto: return "鳴人"
        case .miku: return "初音未來"
        case .frieren: return "芙莉蓮"
        case .anya: return "安妮亞"
        case .goku: return "孫悟空"
        case .pikachu: return "皮卡丘"
        case .chopper: return "喬巴"
        case .pochita: return "波奇塔"
        case .chiikawa: return "吉伊卡哇"
        case .hachiware: return "小八貓"
        case .usagi: return "烏薩奇"
        }
    }

    public var seriesName: String {
        switch self {
        case .gojo: return "咒術迴戰"
        case .luffy: return "海賊王"
        case .tanjiro: return "鬼滅之刃"
        case .nezuko: return "鬼滅之刃"
        case .naruto: return "火影忍者"
        case .miku: return "Vocaloid"
        case .frieren: return "葬送的芙莉蓮"
        case .anya: return "間諜家家酒"
        case .goku: return "七龍珠"
        case .pikachu: return "寶可夢"
        case .chopper: return "海賊王"
        case .pochita: return "鏈鋸人"
        case .chiikawa: return "吉伊卡哇"
        case .hachiware: return "吉伊卡哇"
        case .usagi: return "吉伊卡哇"
        }
    }

    public var menuTitle: String {
        "\(displayName)（\(seriesName)）"
    }
}

/// Controls whether random avatars pull from anime characters, Minecraft 10×5, or both.
public enum AvatarStyleMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case mixed
    case animeOnly
    case minecraftOnly

    public var displayName: String {
        switch self {
        case .mixed: return "全部混合（動漫 + Minecraft）"
        case .animeOnly: return "只顯示動漫角色（15 位）"
        case .minecraftOnly: return "只顯示 Minecraft 隨機（10×5）"
        }
    }
}

/// Unified avatar type supporting both the 50 randomized Minecraft faces and 15 iconic anime characters.
public enum PetAvatar: Equatable, Hashable, Sendable, Codable {
    case minecraft(MinecraftAvatar)
    case anime(AnimeCharacter)

    public var summaryLabel: String {
        switch self {
        case .minecraft(let mc):
            return mc.summaryLabel
        case .anime(let character):
            return "\(character.displayName) · \(character.seriesName)"
        }
    }

    /// Generates a random avatar according to `mode`, preferring faces not already visible in `avoiding`.
    public static func random(
        mode: AvatarStyleMode = .mixed,
        avoiding existing: Set<PetAvatar> = []
    ) -> PetAvatar {
        let animePool = AnimeCharacter.allCases.map { PetAvatar.anime($0) }
        let minecraftPool: [PetAvatar] = MinecraftSkinTone.allCases.flatMap { skin in
            MinecraftHairstyle.allCases.map { hair in
                PetAvatar.minecraft(MinecraftAvatar(skinTone: skin, hairstyle: hair))
            }
        }

        switch mode {
        case .animeOnly:
            let available = animePool.filter { !existing.contains($0) }
            return available.randomElement() ?? animePool.randomElement() ?? .anime(.gojo)

        case .minecraftOnly:
            let available = minecraftPool.filter { !existing.contains($0) }
            return available.randomElement() ?? minecraftPool.randomElement() ?? .minecraft(MinecraftAvatar(skinTone: .classic, hairstyle: .classicSteve))

        case .mixed:
            // Give anime characters ~55% chance so they appear prominently alongside the 50 Minecraft combos.
            let unusedAnime = animePool.filter { !existing.contains($0) }
            let unusedMC = minecraftPool.filter { !existing.contains($0) }

            let preferAnime = Double.random(in: 0..<1) < 0.55
            if preferAnime, let pick = unusedAnime.randomElement() {
                return pick
            }
            if !preferAnime, let pick = unusedMC.randomElement() {
                return pick
            }
            let combinedUnused = unusedAnime + unusedMC
            if let pick = combinedUnused.randomElement() {
                return pick
            }
            return (animePool + minecraftPool).randomElement() ?? .anime(.luffy)
        }
    }
}
