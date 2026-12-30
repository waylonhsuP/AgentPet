import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import type {
  AgentDetail,
  AgentModelOption,
  AgentPermissionMode,
  AgentSummary,
  ResumableSessionSummary,
  StreamDeltaPayload,
  UiPreferences,
} from "./types";

declare global {
  interface Window {
    __TAURI_INTERNALS__?: unknown;
  }
}

export function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && Boolean(window.__TAURI_INTERNALS__);
}

export async function getAgents(): Promise<AgentSummary[]> {
  return invoke<AgentSummary[]>("get_agents");
}

export async function getAgentDetail(pid: number, maxMessages = 120): Promise<AgentDetail> {
  return invoke<AgentDetail>("get_agent_detail", { pid, maxMessages });
}

export async function getUiPreferences(): Promise<UiPreferences> {
  return invoke<UiPreferences>("get_ui_preferences");
}

export async function setActiveChatPid(pid: number | null): Promise<void> {
  await invoke("set_active_chat_pid", { pid });
}

export async function markAgentRead(agentId: string): Promise<void> {
  await invoke("mark_agent_read", { agentId });
}

export async function markAllRead(): Promise<void> {
  await invoke("mark_all_read");
}

export async function getModelPresets(providerId: string): Promise<AgentModelOption[]> {
  return invoke<AgentModelOption[]>("get_model_presets", { providerId });
}

export async function getProviderAvailability(): Promise<Record<string, boolean>> {
  return invoke<Record<string, boolean>>("get_provider_availability");
}

export async function getRecentFolders(): Promise<string[]> {
  return invoke<string[]>("get_recent_folders");
}

export async function pickFolder(): Promise<string | null> {
  return invoke<string | null>("pick_folder");
}

export async function spawnStructuredWorker(params: {
  providerId: string;
  directoryPath: string;
  model?: string | null;
  initialPrompt?: string | null;
  resumeSessionId?: string | null;
  permissionMode: AgentPermissionMode;
}): Promise<AgentSummary> {
  return invoke<AgentSummary>("spawn_structured_worker", {
    providerId: params.providerId,
    directoryPath: params.directoryPath,
    model: params.model || null,
    initialPrompt: params.initialPrompt || null,
    resumeSessionId: params.resumeSessionId || null,
    permissionMode: params.permissionMode,
  });
}

export async function launchExternalTerminal(params: {
  providerId: string;
  directoryPath: string;
  model?: string | null;
  resumeSessionId?: string | null;
  permissionMode: AgentPermissionMode;
}): Promise<void> {
  await invoke("launch_external_terminal", {
    providerId: params.providerId,
    directoryPath: params.directoryPath,
    model: params.model || null,
    resumeSessionId: params.resumeSessionId || null,
    permissionMode: params.permissionMode,
  });
}

export async function sendWorkerMessage(pid: number, text: string): Promise<string> {
  return invoke<string>("send_worker_message", { pid, text });
}

export async function respondWorkerApproval(
  pid: number,
  requestId: string,
  allow: boolean
): Promise<void> {
  await invoke("respond_worker_approval", { pid, requestId, allow });
}

export async function setWorkerPermissionMode(
  pid: number,
  mode: AgentPermissionMode
): Promise<void> {
  await invoke("set_worker_permission_mode", { pid, mode });
}

export async function switchWorkerModel(pid: number, model: string): Promise<AgentSummary> {
  return invoke<AgentSummary>("switch_worker_model", { pid, model });
}

export async function listResumableSessions(
  providerId: string,
  cwd: string,
  currentSessionId?: string | null,
  excludingPid?: number | null
): Promise<ResumableSessionSummary[]> {
  return invoke<ResumableSessionSummary[]>("list_resumable_sessions", {
    providerId,
    cwd,
    currentSessionId: currentSessionId || null,
    excludingPid: excludingPid ?? null,
  });
}

export async function resumeWorkerSession(
  pid: number,
  sessionId: string
): Promise<AgentSummary> {
  return invoke<AgentSummary>("resume_worker_session", { pid, sessionId });
}

export async function startFreshWorkerSession(pid: number): Promise<AgentSummary> {
  return invoke<AgentSummary>("start_fresh_worker_session", { pid });
}

export async function terminateAgent(pid: number, force: boolean): Promise<boolean> {
  return invoke<boolean>("terminate_agent", { pid, force });
}

export async function focusAgentWindow(pid: number): Promise<void> {
  await invoke("focus_agent_window", { pid });
}

export async function openProjectInIde(cwd: string): Promise<void> {
  await invoke("open_project_in_ide", { cwd });
}

export async function openChatWindow(pid: number): Promise<void> {
  await invoke("open_chat_window", { pid });
}

export async function openNewAgentWindow(): Promise<void> {
  await invoke("open_new_agent_window");
}

export async function closeCurrentWindow(): Promise<void> {
  await invoke("close_current_window");
}

export async function startDockDrag(): Promise<void> {
  await invoke("start_dock_drag");
}

export async function resizeDockWindow(width: number, height: number): Promise<void> {
  await invoke("resize_dock_window", { width, height });
}

export async function showAgentContextMenu(pid: number): Promise<void> {
  await invoke("show_agent_context_menu", { pid });
}

export async function showAgentTooltip(
  pid: number,
  cardX: number,
  cardY: number,
  cardW: number,
  cardH: number
): Promise<void> {
  await invoke("show_agent_tooltip", { pid, cardX, cardY, cardW, cardH });
}

export async function hideAgentTooltip(): Promise<void> {
  await invoke("hide_agent_tooltip");
}

export async function getTooltipData(): Promise<import("./types").TooltipPayload | null> {
  return invoke<import("./types").TooltipPayload | null>("get_tooltip_data");
}

export async function startChatResizeDrag(): Promise<void> {
  await getCurrentWindow().startResizeDragging("SouthEast");
}

export async function resetChatWindowSize(): Promise<void> {
  await invoke("reset_chat_window_size");
}

export function onAgentsUpdated(cb: (agents: AgentSummary[]) => void): Promise<UnlistenFn> {
  return listen<AgentSummary[]>("agents-updated", (e) => cb(e.payload));
}

export function onWorkerStreamDelta(
  cb: (payload: StreamDeltaPayload) => void
): Promise<UnlistenFn> {
  return listen<StreamDeltaPayload>("worker-stream-delta", (e) => cb(e.payload));
}

export function onUiPreferencesChanged(
  cb: (prefs: UiPreferences) => void
): Promise<UnlistenFn> {
  return listen<UiPreferences>("ui-preferences-changed", (e) => cb(e.payload));
}

export function onOpenChatRequested(cb: (pid: number) => void): Promise<UnlistenFn> {
  return listen<number>("open-chat-pid", (e) => cb(e.payload));
}

export function onTooltipUpdated(
  cb: (payload: import("./types").TooltipPayload | null) => void
): Promise<UnlistenFn> {
  return listen<import("./types").TooltipPayload | null>("tooltip-updated", (e) => cb(e.payload));
}
