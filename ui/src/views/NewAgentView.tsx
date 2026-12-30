import { useEffect, useState, type CSSProperties, type MouseEvent } from "react";
import {
  closeCurrentWindow,
  getModelPresets,
  getProviderAvailability,
  getRecentFolders,
  getUiPreferences,
  isTauriRuntime,
  launchExternalTerminal,
  listResumableSessions,
  openChatWindow,
  pickFolder,
  spawnStructuredWorker,
  startDockDrag,
} from "../api";
import { PixelBuddy } from "../pixel/PixelBuddy";
import { AGENT_THEMES, hexAlpha } from "../pixel/palettes";
import type {
  AgentModelOption,
  AgentPermissionMode,
  AgentThemeId,
  PetAvatar,
  ResumableSessionSummary,
} from "../types";

const PROVIDERS: Array<{
  id: AgentThemeId;
  name: string;
  sub: string;
  avatar: PetAvatar;
}> = [
  {
    id: "claude",
    name: "Claude Code",
    sub: "stream-json",
    avatar: { kind: "anime", character: "frieren" },
  },
  {
    id: "codex",
    name: "Codex CLI",
    sub: "app-server",
    avatar: { kind: "anime", character: "gojo" },
  },
  {
    id: "agy",
    name: "Antigravity",
    sub: "ACP",
    avatar: { kind: "anime", character: "pochita" },
  },
];

const PERMISSION_META: Record<
  AgentPermissionMode,
  { shortLabel: string; label: string; detail: string; tint: string; icon: string }
> = {
  ask: {
    shortLabel: "每次確認",
    label: "每次確認（ask）",
    detail: "預設最安全，寫檔與指令皆須同意",
    tint: "#93C5FD",
    icon: "🛡",
  },
  acceptEdits: {
    shortLabel: "自動同意編輯",
    label: "自動同意檔案編輯（acceptEdits）",
    detail: "自動允許編輯檔案，執行指令仍詢問",
    tint: "#FFD066",
    icon: "✎",
  },
  auto: {
    shortLabel: "Auto 模式",
    label: "Auto 模式（auto）",
    detail: "Claude 自行判斷風險並擋下危險操作",
    tint: "#60D3FF",
    icon: "✨",
  },
  bypassAll: {
    shortLabel: "全部自動同意",
    label: "全部自動同意（bypassAll）",
    detail: "跳過所有工具與指令確認",
    tint: "#FF8A65",
    icon: "⚡",
  },
};

type OpenMenu = "model" | "permission" | "session" | null;

export function NewAgentView() {
  const [providerId, setProviderId] = useState<AgentThemeId>("claude");
  const [availability, setAvailability] = useState<Record<string, boolean>>({});
  const [directoryPath, setDirectoryPath] = useState("");
  const [recentFolders, setRecentFolders] = useState<string[]>([]);
  const [models, setModels] = useState<AgentModelOption[]>([]);
  const [selectedModel, setSelectedModel] = useState("");
  const [customModel, setCustomModel] = useState("");
  const [permissionMode, setPermissionMode] = useState<AgentPermissionMode>("ask");
  const [sessions, setSessions] = useState<ResumableSessionSummary[]>([]);
  const [resumeSessionId, setResumeSessionId] = useState("");
  const [initialPrompt, setInitialPrompt] = useState("");
  const [platform, setPlatform] = useState("macos");
  const [openMenu, setOpenMenu] = useState<OpenMenu>(null);
  const [launching, setLaunching] = useState<"structured" | "terminal" | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    getProviderAvailability().then(setAvailability).catch(() => {});
    getUiPreferences()
      .then((p) => setPlatform(p.platform))
      .catch(() => {});
    getRecentFolders()
      .then((folders) => {
        setRecentFolders(folders);
        if (folders.length > 0 && !directoryPath) {
          setDirectoryPath(folders[0]);
        }
      })
      .catch(() => {});
  }, []);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    getModelPresets(providerId)
      .then((presets) => {
        setModels(presets);
        setSelectedModel("");
      })
      .catch(() => setModels([]));
  }, [providerId]);

  useEffect(() => {
    if (!isTauriRuntime() || !directoryPath.trim()) {
      setSessions([]);
      setResumeSessionId("");
      return;
    }
    listResumableSessions(providerId, directoryPath.trim())
      .then((list) => {
        setSessions(list);
        setResumeSessionId("");
      })
      .catch(() => setSessions([]));
  }, [providerId, directoryPath]);

  // Close glass popovers on outside click
  useEffect(() => {
    if (!openMenu) return;
    const onDocClick = () => setOpenMenu(null);
    window.addEventListener("click", onDocClick);
    return () => window.removeEventListener("click", onDocClick);
  }, [openMenu]);

  // Esc key: close open popover first, otherwise close the New Agent window
  useEffect(() => {
    const onKeyDown = (e: globalThis.KeyboardEvent) => {
      if (e.key !== "Escape") return;
      if (openMenu) {
        e.preventDefault();
        setOpenMenu(null);
        return;
      }
      e.preventDefault();
      closeCurrentWindow().catch(() => {});
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [openMenu]);

  const effectiveModel = customModel.trim() || selectedModel.trim() || null;
  const isClaude = providerId === "claude";
  const effectivePermissionMode: AgentPermissionMode =
    !isClaude && permissionMode === "auto" ? "ask" : permissionMode;
  const permOptions: AgentPermissionMode[] = isClaude
    ? ["ask", "acceptEdits", "auto", "bypassAll"]
    : ["ask", "acceptEdits", "bypassAll"];
  const permMeta = PERMISSION_META[effectivePermissionMode];
  const activeProvider = PROVIDERS.find((p) => p.id === providerId) ?? PROVIDERS[0];
  const themeColors = AGENT_THEMES[providerId] ?? AGENT_THEMES.generic;

  const panelStyle = {
    "--chat-accent": themeColors.accentColor,
    "--chat-accent-border": hexAlpha(themeColors.accentColor, 0.44),
    "--chat-accent-strong": hexAlpha(themeColors.accentColor, 0.75),
    "--chat-accent-soft": hexAlpha(themeColors.accentColor, 0.16),
    "--chat-primary": themeColors.bodyPrimary,
    "--chat-primary-soft": hexAlpha(themeColors.bodyPrimary, 0.34),
  } as CSSProperties;

  const selectedModelOption = models.find((m) => m.id === selectedModel);
  const modelButtonText = selectedModel
    ? selectedModelOption
      ? `${selectedModelOption.label}${selectedModelOption.detail ? ` — ${selectedModelOption.detail}` : ""}`
      : selectedModel
    : "使用 CLI 預設模型";

  const selectedSession = sessions.find((s) => s.id === resumeSessionId);
  const sessionButtonText = selectedSession
    ? `${selectedSession.title} (${selectedSession.id.slice(0, 8)})`
    : "開啟全新對話";

  const handlePickFolder = async () => {
    try {
      const picked = await pickFolder();
      if (picked) {
        setDirectoryPath(picked);
        setError(null);
      }
    } catch (err) {
      setError(String(err));
    }
  };

  const handleSpawnStructured = async () => {
    if (!directoryPath.trim()) {
      setError("請先選擇專案資料夾。");
      return;
    }
    setLaunching("structured");
    setError(null);
    try {
      const spawned = await spawnStructuredWorker({
        providerId,
        directoryPath: directoryPath.trim(),
        model: effectiveModel,
        initialPrompt: initialPrompt.trim() || null,
        resumeSessionId: resumeSessionId || null,
        permissionMode: effectivePermissionMode,
      });
      await openChatWindow(spawned.pid);
      await closeCurrentWindow();
    } catch (err) {
      setError(String(err));
    } finally {
      setLaunching(null);
    }
  };

  const handleLaunchTerminal = async () => {
    if (!directoryPath.trim()) {
      setError("請先選擇專案資料夾。");
      return;
    }
    setLaunching("terminal");
    setError(null);
    try {
      await launchExternalTerminal({
        providerId,
        directoryPath: directoryPath.trim(),
        model: effectiveModel,
        resumeSessionId: resumeSessionId || null,
        permissionMode: effectivePermissionMode,
      });
      await closeCurrentWindow();
    } catch (err) {
      setError(String(err));
    } finally {
      setLaunching(null);
    }
  };

  const handleHeaderDrag = (e: MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    if ((e.target as HTMLElement).closest("button")) return;
    startDockDrag().catch(() => {});
  };

  const terminalLabel = platform === "windows" ? "Windows Terminal" : "Terminal.app";

  return (
    <div className="glass-panel new-agent-panel" style={panelStyle}>
      <div className="chat-header" onMouseDown={handleHeaderDrag}>
        <div className="chat-header-left">
          <PixelBuddy
            theme={providerId}
            avatar={activeProvider.avatar}
            state="idle"
            hasUnread={false}
            seed={0}
            size={32}
          />
          <div className="chat-title-wrap">
            <div className="chat-title">新增 Agent</div>
            <div className="chat-subtitle">預設以結構化協定啟動，或開啟外部終端登入 / 設定</div>
          </div>
        </div>
        <button
          type="button"
          className="header-circle-btn"
          title="關閉 (Esc)"
          onClick={() => closeCurrentWindow().catch(() => {})}
        >
          ✕
        </button>
      </div>

      <div className="new-agent-body">
        {/* Provider */}
        <div className="field-group">
          <label className="field-label">Provider</label>
          <div className="provider-grid">
            {PROVIDERS.map((p) => {
              const installed = availability[p.id];
              return (
                <button
                  key={p.id}
                  type="button"
                  className={`provider-card ${providerId === p.id ? "selected" : ""}`}
                  onClick={() => {
                    setProviderId(p.id);
                    setOpenMenu(null);
                  }}
                >
                  <span style={{ fontWeight: 600, fontSize: 12.5 }}>{p.name}</span>
                  <span style={{ fontSize: 10.5, color: "var(--text-secondary)" }}>
                    {p.sub}
                    {installed === false ? " · 未安裝" : ""}
                  </span>
                </button>
              );
            })}
          </div>
        </div>

        {/* Project Folder */}
        <div className="field-group">
          <label className="field-label">專案資料夾</label>
          <div style={{ display: "flex", gap: 6 }}>
            <input
              type="text"
              className="text-input"
              placeholder="輸入或選擇資料夾路徑..."
              value={directoryPath}
              onChange={(e) => setDirectoryPath(e.target.value)}
            />
            <button
              type="button"
              className="glass-pill-btn new-agent-browse-btn"
              onClick={handlePickFolder}
            >
              選擇...
            </button>
          </div>
          {recentFolders.length > 0 ? (
            <div className="chip-row">
              {recentFolders.slice(0, 6).map((folder) => {
                const label = folder.split(/[/\\]/).filter(Boolean).pop() || folder;
                return (
                  <button
                    key={folder}
                    type="button"
                    className={`chip ${directoryPath === folder ? "active" : ""}`}
                    title={folder}
                    onClick={() => setDirectoryPath(folder)}
                  >
                    {label}
                  </button>
                );
              })}
            </div>
          ) : null}
        </div>

        {/* Model (Glass Pill Popover + Custom Input) */}
        <div className="field-group">
          <label className="field-label">模型（選填）</label>
          <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
            <div
              className="glass-dropdown-wrap"
              style={{ flex: 1, minWidth: 0 }}
              onClick={(e) => e.stopPropagation()}
            >
              <button
                type="button"
                className="glass-pill-btn new-agent-dropdown"
                onClick={() => setOpenMenu((m) => (m === "model" ? null : "model"))}
              >
                <span className="pill-accent-icon">◈</span>
                <span className="new-agent-dropdown-label">{modelButtonText}</span>
                <span className="pill-caret">{openMenu === "model" ? "▴" : "▾"}</span>
              </button>

              {openMenu === "model" ? (
                <div className="glass-popover new-agent-popover">
                  <button
                    type="button"
                    className={`glass-popover-item ${selectedModel === "" ? "active" : ""}`}
                    onClick={() => {
                      setSelectedModel("");
                      setOpenMenu(null);
                    }}
                  >
                    <span className="popover-check">{selectedModel === "" ? "✓" : ""}</span>
                    <span className="popover-main">
                      <span>使用 CLI 預設模型</span>
                    </span>
                  </button>
                  {models.map((m) => {
                    const active = selectedModel === m.id;
                    return (
                      <button
                        key={m.id || "__preset_default__"}
                        type="button"
                        className={`glass-popover-item ${active ? "active" : ""}`}
                        onClick={() => {
                          setSelectedModel(m.id);
                          if (m.id) setCustomModel("");
                          setOpenMenu(null);
                        }}
                      >
                        <span className="popover-check">{active ? "✓" : ""}</span>
                        <span className="popover-main">
                          <span>{m.label}</span>
                          {m.detail ? <span className="popover-sub">{m.detail}</span> : null}
                        </span>
                      </button>
                    );
                  })}
                </div>
              ) : null}
            </div>

            <input
              type="text"
              className="text-input"
              style={{ width: 148, flexShrink: 0 }}
              placeholder="或自訂 Model ID"
              value={customModel}
              onChange={(e) => setCustomModel(e.target.value)}
            />
          </div>
        </div>

        {/* Permission Mode (Glass Pill Popover) */}
        <div className="field-group">
          <label className="field-label">權限模式</label>
          <div className="glass-dropdown-wrap" onClick={(e) => e.stopPropagation()}>
            <button
              type="button"
              className="glass-pill-btn perm-pill new-agent-dropdown"
              style={
                {
                  "--perm-tint": permMeta.tint,
                  "--perm-bg": hexAlpha(permMeta.tint, 0.14),
                  "--perm-border": hexAlpha(permMeta.tint, 0.45),
                } as CSSProperties
              }
              onClick={() => setOpenMenu((m) => (m === "permission" ? null : "permission"))}
            >
              <span style={{ color: permMeta.tint }}>{permMeta.icon}</span>
              <span className="new-agent-dropdown-label">{permMeta.label}</span>
              <span className="pill-caret">{openMenu === "permission" ? "▴" : "▾"}</span>
            </button>

            {openMenu === "permission" ? (
              <div className="glass-popover new-agent-popover">
                {permOptions.map((opt) => {
                  const meta = PERMISSION_META[opt];
                  const active = opt === effectivePermissionMode;
                  return (
                    <button
                      key={opt}
                      type="button"
                      className={`glass-popover-item ${active ? "active" : ""}`}
                      onClick={() => {
                        setPermissionMode(opt);
                        setOpenMenu(null);
                      }}
                    >
                      <span className="popover-check">{active ? "✓" : ""}</span>
                      <span className="popover-main">
                        <span style={{ color: active ? meta.tint : undefined }}>
                          {meta.icon} {meta.label}
                        </span>
                        <span className="popover-sub">{meta.detail}</span>
                      </span>
                    </button>
                  );
                })}
              </div>
            ) : null}
          </div>
        </div>

        {/* Optional Historical Resume (Glass Pill Popover) */}
        {sessions.length > 0 ? (
          <div className="field-group">
            <label className="field-label">接續歷史對話（選填）</label>
            <div className="glass-dropdown-wrap" onClick={(e) => e.stopPropagation()}>
              <button
                type="button"
                className="glass-pill-btn new-agent-dropdown"
                onClick={() => setOpenMenu((m) => (m === "session" ? null : "session"))}
              >
                <span className="pill-accent-icon">↺</span>
                <span className="new-agent-dropdown-label">{sessionButtonText}</span>
                <span className="pill-caret">{openMenu === "session" ? "▴" : "▾"}</span>
              </button>

              {openMenu === "session" ? (
                <div className="glass-popover new-agent-popover">
                  <button
                    type="button"
                    className={`glass-popover-item ${resumeSessionId === "" ? "active" : ""}`}
                    onClick={() => {
                      setResumeSessionId("");
                      setOpenMenu(null);
                    }}
                  >
                    <span className="popover-check">{resumeSessionId === "" ? "✓" : ""}</span>
                    <span className="popover-main">
                      <span>開啟全新對話</span>
                    </span>
                  </button>
                  <div className="glass-popover-sep" />
                  {sessions.slice(0, 15).map((s) => {
                    const active = resumeSessionId === s.id;
                    return (
                      <button
                        key={s.id}
                        type="button"
                        disabled={s.isActiveInOtherAgent}
                        className={`glass-popover-item ${active ? "active" : ""}`}
                        onClick={() => {
                          setResumeSessionId(s.id);
                          setOpenMenu(null);
                        }}
                      >
                        <span className="popover-check">{active ? "✓" : ""}</span>
                        <span className="popover-main">
                          <span>{s.title}</span>
                          <span className="popover-sub">
                            {s.id.slice(0, 8)}
                            {s.isActiveInOtherAgent ? " · 其他視窗使用中" : ""}
                          </span>
                        </span>
                      </button>
                    );
                  })}
                </div>
              ) : null}
            </div>
          </div>
        ) : null}

        {/* Optional Initial Prompt */}
        <div className="field-group">
          <label className="field-label">初始任務提示（選填，僅結構化模式）</label>
          <textarea
            className="chat-textarea"
            rows={2}
            placeholder="啟動後自動送出的第一則訊息..."
            value={initialPrompt}
            onChange={(e) => setInitialPrompt(e.target.value)}
          />
        </div>
      </div>

      {error ? (
        <div className="error-banner">
          <span>{error}</span>
          <button
            type="button"
            className="error-dismiss-btn"
            title="關閉提示"
            onClick={() => setError(null)}
          >
            ✕
          </button>
        </div>
      ) : null}

      <div className="new-agent-footer">
        <button
          type="button"
          className="glass-pill-btn new-agent-secondary-btn"
          disabled={launching !== null}
          onClick={handleLaunchTerminal}
          title="開啟外部終端供首次 /login、/mcp 或原生互動使用"
        >
          {launching === "terminal" ? "開啟中..." : `外部終端 (${terminalLabel})`}
        </button>

        <button
          type="button"
          className="btn new-agent-primary-btn"
          disabled={launching !== null}
          onClick={handleSpawnStructured}
        >
          {launching === "structured" ? "啟動中..." : "啟動 Agent（結構化協定）"}
        </button>
      </div>
    </div>
  );
}
