export type AgentState = "working" | "waiting" | "idle";
export type AgentThemeId = "claude" | "codex" | "agy" | "generic";
export type AgentPermissionMode = "ask" | "acceptEdits" | "auto" | "bypassAll";
export type AvatarStyleMode = "mixed" | "animeOnly" | "minecraftOnly";
export type DockLayoutMode = "grid3" | "grid4" | "horizontal";

export type MinecraftSkinTone = "porcelain" | "classic" | "honey" | "bronze" | "cocoa";
export type MinecraftHairstyle =
  | "classicSteve"
  | "sideSwept"
  | "spikyPunk"
  | "bobCut"
  | "twinTails"
  | "fluffyCurly"
  | "longStraight"
  | "headbandSport"
  | "curtainMiddle"
  | "mintCrest";

export type AnimeCharacter =
  | "gojo"
  | "luffy"
  | "tanjiro"
  | "nezuko"
  | "naruto"
  | "miku"
  | "frieren"
  | "anya"
  | "goku"
  | "pikachu"
  | "chopper"
  | "pochita"
  | "chiikawa"
  | "hachiware"
  | "usagi";

export type PetAvatar =
  | { kind: "minecraft"; skinTone: MinecraftSkinTone; hairstyle: MinecraftHairstyle }
  | { kind: "anime"; character: AnimeCharacter };

export interface ApprovalRequest {
  id: string;
  title: string;
  toolName?: string | null;
  detail: string;
  isInteractive: boolean;
  createdAt: string;
}

export interface ChatMessage {
  id: string;
  role: "user" | "assistant" | "tool" | "system";
  text: string;
  toolName?: string | null;
  timestamp?: string | null;
}

export interface AgentSummary {
  id: string;
  pid: number;
  providerId: string;
  cliDisplayName: string;
  theme: AgentThemeId;
  cwd?: string | null;
  projectLabel: string;
  state: AgentState;
  statusDetail: string;
  statusSource: string;
  lastActivity?: string | null;
  startedAt?: string | null;
  launchArgs: string;
  hasUnread: boolean;
  isStructuredWorker: boolean;
  ownerPid?: number | null;
  permissionMode: AgentPermissionMode;
  model?: string | null;
  cliSessionId?: string | null;
  pendingApprovalCount: number;
  pendingApproval?: ApprovalRequest | null;
}

export interface AgentDetail {
  agent: AgentSummary;
  messages: ChatMessage[];
  streamingText: string;
  pendingApprovals: ApprovalRequest[];
  currentModel?: string | null;
  sessionId?: string | null;
}

export interface AgentModelOption {
  id: string;
  label: string;
  detail: string;
}

export interface ResumableSessionSummary {
  id: string;
  providerId: string;
  cwd: string;
  title: string;
  lastMessagePreview?: string | null;
  updatedAt: string;
  transcriptPath: string;
  isActiveInOtherAgent: boolean;
  isCurrentSession: boolean;
}

export type AvatarOverride =
  | { kind: "anime"; character: AnimeCharacter }
  | { kind: "reroll"; nonce: number };

export interface UiPreferences {
  avatarStyleMode: AvatarStyleMode;
  dockLayoutMode: DockLayoutMode;
  autoHideWhenEmpty: boolean;
  rerollNonce: number;
  platform: string;
  avatarOverrides?: Record<string, AvatarOverride>;
}

export interface TooltipPayload {
  agent: AgentSummary;
  abbreviatedCwd?: string | null;
  placement: "above" | "below";
}

export interface StreamDeltaPayload {
  pid: number;
  streamingText: string;
}
