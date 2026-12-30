import type {
  AgentThemeId,
  AnimeCharacter,
  AvatarOverride,
  AvatarStyleMode,
  MinecraftHairstyle,
  MinecraftSkinTone,
  PetAvatar,
} from "../types";

export interface ThemeColors {
  bodyPrimary: string;
  bodyHighlight: string;
  bodyShadow: string;
  bellyColor: string;
  cheekColor: string;
  accentColor: string;
}

export const AGENT_THEMES: Record<AgentThemeId, ThemeColors> = {
  claude: {
    bodyPrimary: "#D97757",
    bodyHighlight: "#F0A084",
    bodyShadow: "#A84E32",
    bellyColor: "#FBE5D8",
    cheekColor: "#FF8C94",
    accentColor: "#FFD166",
  },
  agy: {
    bodyPrimary: "#5A78F6",
    bodyHighlight: "#8BA8FF",
    bodyShadow: "#3549A8",
    bellyColor: "#DCEBFF",
    cheekColor: "#73F2FF",
    accentColor: "#5CE1E6",
  },
  codex: {
    bodyPrimary: "#10A37F",
    bodyHighlight: "#3FD6B0",
    bodyShadow: "#0A7057",
    bellyColor: "#DDFBF2",
    cheekColor: "#7CF7D4",
    accentColor: "#6FFFE9",
  },
  generic: {
    bodyPrimary: "#4ECDC4",
    bodyHighlight: "#82E6DF",
    bodyShadow: "#2F968F",
    bellyColor: "#E2FAF8",
    cheekColor: "#FF9AA2",
    accentColor: "#FFE66D",
  },
};

export interface SkinPalette {
  base: string;
  highlight: string;
  shade: string;
  nose: string;
  mouth: string;
  cheek: string;
  iris: string;
}

export const MINECRAFT_SKIN_TONES: MinecraftSkinTone[] = [
  "porcelain",
  "classic",
  "honey",
  "bronze",
  "cocoa",
];

export const SKIN_PALETTES: Record<MinecraftSkinTone, SkinPalette> = {
  porcelain: {
    base: "#FCE1CB",
    highlight: "#FFF1E4",
    shade: "#E5BCA0",
    nose: "#D4A181",
    mouth: "#C47B6A",
    cheek: "#F7B0B0",
    iris: "#3B73E0",
  },
  classic: {
    base: "#E2AE86",
    highlight: "#F0C5A2",
    shade: "#C48C63",
    nose: "#AB724B",
    mouth: "#8F563B",
    cheek: "#E28E7D",
    iris: "#4E42A8",
  },
  honey: {
    base: "#C98E5B",
    highlight: "#DDA472",
    shade: "#AA7040",
    nose: "#915A2E",
    mouth: "#764326",
    cheek: "#CE755E",
    iris: "#2B825B",
  },
  bronze: {
    base: "#9E6642",
    highlight: "#B57C56",
    shade: "#804D2D",
    nose: "#6A3C20",
    mouth: "#572E1A",
    cheek: "#AA5A46",
    iris: "#3C8DAD",
  },
  cocoa: {
    base: "#6B442E",
    highlight: "#84573D",
    shade: "#52311E",
    nose: "#402415",
    mouth: "#361C11",
    cheek: "#86473C",
    iris: "#D99B38",
  },
};

export interface HairColors {
  primary: string;
  highlight: string;
  shadow: string;
  accent?: string;
}

export const MINECRAFT_HAIRSTYLES: MinecraftHairstyle[] = [
  "classicSteve",
  "sideSwept",
  "spikyPunk",
  "bobCut",
  "twinTails",
  "fluffyCurly",
  "longStraight",
  "headbandSport",
  "curtainMiddle",
  "mintCrest",
];

export const HAIR_COLORS: Record<MinecraftHairstyle, HairColors> = {
  classicSteve: { primary: "#3C2618", highlight: "#563925", shadow: "#26170E" },
  sideSwept: { primary: "#D4A442", highlight: "#F0C76B", shadow: "#A87C28" },
  spikyPunk: { primary: "#232630", highlight: "#414759", shadow: "#15171F", accent: "#FF5A5F" },
  bobCut: { primary: "#9C442B", highlight: "#C25E40", shadow: "#752F1C" },
  twinTails: { primary: "#E67BA0", highlight: "#FAABC7", shadow: "#BD587C", accent: "#FFF2A6" },
  fluffyCurly: { primary: "#442B24", highlight: "#634137", shadow: "#2C1B16" },
  longStraight: { primary: "#1F2C4D", highlight: "#354B7D", shadow: "#121B30" },
  headbandSport: { primary: "#8F9AA8", highlight: "#BAC5D4", shadow: "#677280", accent: "#E64949" },
  curtainMiddle: { primary: "#8D6345", highlight: "#B38462", shadow: "#694730" },
  mintCrest: { primary: "#204B40", highlight: "#336E5F", shadow: "#143029", accent: "#52E6BD" },
};

export const ANIME_CHARACTERS: AnimeCharacter[] = [
  "gojo",
  "luffy",
  "tanjiro",
  "nezuko",
  "naruto",
  "miku",
  "frieren",
  "anya",
  "goku",
  "pikachu",
  "chopper",
  "pochita",
  "chiikawa",
  "hachiware",
  "usagi",
];

export const ANIME_LABELS: Record<AnimeCharacter, { name: string; series: string }> = {
  gojo: { name: "五條悟", series: "咒術迴戰" },
  luffy: { name: "魯夫", series: "海賊王" },
  tanjiro: { name: "炭治郎", series: "鬼滅之刃" },
  nezuko: { name: "禰豆子", series: "鬼滅之刃" },
  naruto: { name: "鳴人", series: "火影忍者" },
  miku: { name: "初音未來", series: "Vocaloid" },
  frieren: { name: "芙莉蓮", series: "葬送的芙莉蓮" },
  anya: { name: "安妮亞", series: "間諜家家酒" },
  goku: { name: "孫悟空", series: "七龍珠" },
  pikachu: { name: "皮卡丘", series: "寶可夢" },
  chopper: { name: "喬巴", series: "海賊王" },
  pochita: { name: "波奇塔", series: "鏈鋸人" },
  chiikawa: { name: "吉伊卡哇", series: "吉伊卡哇" },
  hachiware: { name: "小八貓", series: "吉伊卡哇" },
  usagi: { name: "烏薩奇", series: "吉伊卡哇" },
};

export const MINECRAFT_SKIN_LABELS: Record<MinecraftSkinTone, string> = {
  porcelain: "白皙膚",
  classic: "經典麥色",
  honey: "陽光蜜糖",
  bronze: "溫潤古銅",
  cocoa: "深邃可可",
};

export const MINECRAFT_HAIRSTYLE_LABELS: Record<MinecraftHairstyle, string> = {
  classicSteve: "經典平瀏海",
  sideSwept: "金髮斜瀏海",
  spikyPunk: "刺蝟龐克頭",
  bobCut: "焦糖鮑伯頭",
  twinTails: "櫻粉雙馬尾",
  fluffyCurly: "蓬鬆捲捲頭",
  longStraight: "午夜長直髮",
  headbandSport: "銀灰髮帶風",
  curtainMiddle: "奶茶中分頭",
  mintCrest: "薄荷挑染頭",
};

export function formatAvatarSummary(avatar: PetAvatar): string {
  if (avatar.kind === "anime") {
    const info = ANIME_LABELS[avatar.character];
    return info ? `${info.name} · ${info.series}` : avatar.character;
  }
  const hair = MINECRAFT_HAIRSTYLE_LABELS[avatar.hairstyle] ?? avatar.hairstyle;
  const skin = MINECRAFT_SKIN_LABELS[avatar.skinTone] ?? avatar.skinTone;
  return `${hair} · ${skin}`;
}

function hashSeed(input: string): number {
  let h = 2166136261;
  for (let i = 0; i < input.length; i++) {
    h ^= input.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

export function pickAvatarForAgent(
  agentId: string,
  styleMode: AvatarStyleMode,
  rerollNonce: number,
  overrides?: Record<string, AvatarOverride>
): PetAvatar {
  const override = overrides?.[agentId];
  if (override?.kind === "anime" && ANIME_CHARACTERS.includes(override.character)) {
    return { kind: "anime", character: override.character };
  }
  const seed =
    override?.kind === "reroll"
      ? `${agentId}#${rerollNonce}#r${override.nonce}`
      : `${agentId}#${rerollNonce}`;

  const h = hashSeed(seed);
  if (styleMode === "animeOnly") {
    return { kind: "anime", character: ANIME_CHARACTERS[h % ANIME_CHARACTERS.length] };
  }
  if (styleMode === "minecraftOnly") {
    const skinTone = MINECRAFT_SKIN_TONES[h % MINECRAFT_SKIN_TONES.length];
    const hairstyle = MINECRAFT_HAIRSTYLES[(h >>> 4) % MINECRAFT_HAIRSTYLES.length];
    return { kind: "minecraft", skinTone, hairstyle };
  }
  // mixed: ~55% anime, ~45% minecraft (matches Swift PetAvatar.random)
  if (h % 100 < 55) {
    return { kind: "anime", character: ANIME_CHARACTERS[(h >>> 3) % ANIME_CHARACTERS.length] };
  }
  const skinTone = MINECRAFT_SKIN_TONES[(h >>> 3) % MINECRAFT_SKIN_TONES.length];
  const hairstyle = MINECRAFT_HAIRSTYLES[(h >>> 7) % MINECRAFT_HAIRSTYLES.length];
  return { kind: "minecraft", skinTone, hairstyle };
}

export function hexAlpha(hex: string, alpha: number): string {
  const clean = hex.replace("#", "");
  const r = parseInt(clean.slice(0, 2), 16);
  const g = parseInt(clean.slice(2, 4), 16);
  const b = parseInt(clean.slice(4, 6), 16);
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}
