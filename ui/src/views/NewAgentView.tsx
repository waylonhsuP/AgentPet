import { useEffect, useState, type MouseEvent } from "react";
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
import type { AgentModelOption, AgentPermissionMode, ResumableSessionSummary } from "../types";

const PROVIDERS = [
  { id: "claude", name: "Claude Code", sub: "stream-json" },
  { id: "codex", name: "Codex CLI", sub: "app-server" },
  { id: "agy", name: "Antigravity", sub: "ACP" },
];

export function NewAgentView() {
  const [providerId, setProviderId] = useState("claude");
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

  const effectiveModel = (customModel.trim() || selectedModel.trim()) || null;
  const isClaude = providerId === "claude";
  const effectivePermissionMode: AgentPermissionMode =
    !isClaude && permissionMode === "auto" ? "ask" : permissionMode;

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
    <div className="glass-panel">
      <div className="chat-header" onMouseDown={handleHeaderDrag}>
        <div className="chat-title-wrap">
          <div className="chat-title">新增 Agent</div>
          <div className="chat-subtitle">預設以結構化協定啟動，或開啟外部終端登入 / 設定</div>
        </div>
        <button
          type="button"
          className="btn btn-icon"
          title="關閉"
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
                  onClick={() => setProviderId(p.id)}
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
            <button type="button" className="btn" style={{ flexShrink: 0 }} onClick={handlePickFolder}>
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

        {/* Model */}
        <div className="field-group">
          <label className="field-label">模型（選填）</label>
          <div style={{ display: "flex", gap: 6 }}>
            <select
              className="control-select"
              style={{ flex: 1, height: 32 }}
              value={selectedModel}
              onChange={(e) => {
                setSelectedModel(e.target.value);
                if (e.target.value) setCustomModel("");
              }}
            >
              <option value="">使用 CLI 預設模型</option>
              {models.map((m) => (
                <option key={m.id} value={m.id}>
                  {m.label} — {m.detail}
                </option>
              ))}
            </select>
            <input
              type="text"
              className="text-input"
              style={{ width: 150 }}
              placeholder="或自訂 Model ID"
              value={customModel}
              onChange={(e) => setCustomModel(e.target.value)}
            />
          </div>
        </div>

        {/* Permission Mode */}
        <div className="field-group">
          <label className="field-label">權限模式</label>
          <select
            className="control-select"
            style={{ height: 32 }}
            value={effectivePermissionMode}
            onChange={(e) => setPermissionMode(e.target.value as AgentPermissionMode)}
          >
            <option value="ask">每次確認（ask，預設最安全）</option>
            <option value="acceptEdits">自動同意檔案編輯（acceptEdits）</option>
            {isClaude ? (
              <option value="auto">Auto 模式（Claude 自行判斷風險，擋下危險操作）</option>
            ) : null}
            <option value="bypassAll">全部自動同意（bypassAll）</option>
          </select>
        </div>

        {/* Optional Historical Resume */}
        {sessions.length > 0 ? (
          <div className="field-group">
            <label className="field-label">接續歷史對話（選填）</label>
            <select
              className="control-select"
              style={{ height: 32 }}
              value={resumeSessionId}
              onChange={(e) => setResumeSessionId(e.target.value)}
            >
              <option value="">開啟全新對話</option>
              {sessions.slice(0, 15).map((s) => (
                <option key={s.id} value={s.id} disabled={s.isActiveInOtherAgent}>
                  {s.title} ({s.id.slice(0, 8)}){s.isActiveInOtherAgent ? " [使用中]" : ""}
                </option>
              ))}
            </select>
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
            className="btn"
            style={{ padding: "1px 6px", fontSize: 10.5 }}
            onClick={() => setError(null)}
          >
            ✕
          </button>
        </div>
      ) : null}

      <div className="new-agent-footer">
        <button
          type="button"
          className="btn"
          disabled={launching !== null}
          onClick={handleLaunchTerminal}
          title="開啟外部終端供首次 /login、/mcp 或原生互動使用"
        >
          {launching === "terminal" ? "開啟中..." : `外部終端 (${terminalLabel})`}
        </button>

        <button
          type="button"
          className="btn btn-primary"
          disabled={launching !== null}
          onClick={handleSpawnStructured}
        >
          {launching === "structured" ? "啟動中..." : "啟動 Agent（結構化協定）"}
        </button>
      </div>
    </div>
  );
}
