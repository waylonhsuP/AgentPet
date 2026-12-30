import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type KeyboardEvent,
  type MouseEvent,
} from "react";
import {
  closeCurrentWindow,
  focusAgentWindow,
  getAgentDetail,
  getModelPresets,
  getUiPreferences,
  isTauriRuntime,
  listResumableSessions,
  markAgentRead,
  onAgentsUpdated,
  onOpenChatRequested,
  onUiPreferencesChanged,
  onWorkerStreamDelta,
  openProjectInIde,
  resetChatWindowSize,
  respondWorkerApproval,
  resumeWorkerSession,
  sendWorkerMessage,
  setActiveChatPid,
  setWorkerPermissionMode,
  spawnStructuredWorker,
  startChatResizeDrag,
  startDockDrag,
  startFreshWorkerSession,
  switchWorkerModel,
} from "../api";
import { MarkdownText } from "../components/MarkdownText";
import { PixelBuddy } from "../pixel/PixelBuddy";
import { AGENT_THEMES, hexAlpha, pickAvatarForAgent } from "../pixel/palettes";
import type {
  AgentDetail,
  AgentModelOption,
  AgentPermissionMode,
  ApprovalRequest,
  ChatMessage,
  ResumableSessionSummary,
  UiPreferences,
} from "../types";

const DEFAULT_PREFS: UiPreferences = {
  avatarStyleMode: "mixed",
  dockLayoutMode: "grid3",
  autoHideWhenEmpty: false,
  rerollNonce: 0,
  platform: "macos",
};

interface PermissionMeta {
  shortLabel: string;
  detailLabel: string;
  tint: string;
  icon: string;
}

const PERMISSION_META: Record<AgentPermissionMode, PermissionMeta> = {
  ask: {
    shortLabel: "預設詢問",
    detailLabel: "每次執行指令或改檔前詢問",
    tint: "#73D9FF",
    icon: "✋",
  },
  acceptEdits: {
    shortLabel: "自動編輯",
    detailLabel: "自動同意改檔，執行指令仍詢問",
    tint: "#59E099",
    icon: "✎",
  },
  auto: {
    shortLabel: "Auto 模式",
    detailLabel: "Claude 自行判斷風險，擋下危險操作",
    tint: "#B794FF",
    icon: "✦",
  },
  bypassAll: {
    shortLabel: "全部自動同意",
    detailLabel: "自動同意工具與指令（仍保留問答）",
    tint: "#FFB84D",
    icon: "⚡",
  },
};

function permissionOptionsForProvider(providerId: string): AgentPermissionMode[] {
  return providerId.toLowerCase() === "claude"
    ? ["ask", "acceptEdits", "auto", "bypassAll"]
    : ["ask", "acceptEdits", "bypassAll"];
}

function relativeAgeLabel(isoDate: string): string {
  const ts = Date.parse(isoDate);
  if (Number.isNaN(ts)) return "";
  const diffSec = Math.max(0, Math.floor((Date.now() - ts) / 1000));
  if (diffSec < 60) return "剛剛";
  const mins = Math.floor(diffSec / 60);
  if (mins < 60) return `${mins}m 前`;
  const hours = Math.floor(mins / 60);
  if (hours < 24) return `${hours}h 前`;
  const days = Math.floor(hours / 24);
  return `${days}d 前`;
}

function ToolActivityRow({ message }: { message: ChatMessage }) {
  const [expanded, setExpanded] = useState(false);
  const title = message.toolName ? `🔧 ${message.toolName}` : "🔧 工具活動";
  const firstLine = message.text.split("\n")[0]?.slice(0, 72) || "";

  return (
    <div className="msg-row tool" style={{ width: "92%" }}>
      <div className="tool-card">
        <button
          type="button"
          className="tool-card-header"
          onClick={() => setExpanded((v) => !v)}
        >
          <span style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
            {title} {firstLine ? `— ${firstLine}` : ""}
          </span>
          <span>{expanded ? "▾" : "▸"}</span>
        </button>
        {expanded ? <div className="tool-card-body">{message.text}</div> : null}
      </div>
    </div>
  );
}

function ApprovalCard({
  approval,
  totalCount,
  busy,
  onRespond,
}: {
  approval: ApprovalRequest;
  totalCount: number;
  busy: boolean;
  onRespond: (requestId: string, allow: boolean) => void;
}) {
  return (
    <div className={`approval-card ${approval.isInteractive ? "" : "non-interactive"}`}>
      <div className="approval-header">
        <span>
          {approval.isInteractive ? "⚠️ 需要權限核准" : "🚫 權限受阻（已結束回合）"}
          {approval.toolName ? ` · ${approval.toolName}` : ""}
        </span>
        {totalCount > 1 ? <span className="pill pill-locked">佇列 1 / {totalCount}</span> : null}
      </div>
      <div style={{ fontSize: 12, color: "var(--text-primary)" }}>{approval.title}</div>
      {approval.detail ? <div className="approval-detail">{approval.detail}</div> : null}
      <div className="approval-actions">
        {approval.isInteractive ? (
          <>
            <button
              type="button"
              className="btn btn-deny"
              disabled={busy}
              onClick={() => onRespond(approval.id, false)}
            >
              拒絕 (Deny)
            </button>
            <button
              type="button"
              className="btn btn-allow"
              disabled={busy}
              onClick={() => onRespond(approval.id, true)}
            >
              允許 (Allow)
            </button>
          </>
        ) : (
          <button
            type="button"
            className="btn"
            disabled={busy}
            onClick={() => onRespond(approval.id, false)}
          >
            知道了（可切換權限模式後重試）
          </button>
        )}
      </div>
    </div>
  );
}

export function ChatView({ initialPid }: { initialPid: number | null }) {
  const [pid, setPid] = useState<number | null>(initialPid);
  const [detail, setDetail] = useState<AgentDetail | null>(null);
  const [streamingText, setStreamingText] = useState("");
  const [prefs, setPrefs] = useState<UiPreferences>(DEFAULT_PREFS);
  const [models, setModels] = useState<AgentModelOption[]>([]);
  const [input, setInput] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const [approvalBusy, setApprovalBusy] = useState(false);
  const [switching, setSwitching] = useState(false);

  // Custom glass dropdown state
  const [openMenu, setOpenMenu] = useState<"model" | "permission" | null>(null);

  // History / Resume drawer state
  const [showHistory, setShowHistory] = useState(false);
  const [sessions, setSessions] = useState<ResumableSessionSummary[]>([]);
  const [sessionFilter, setSessionFilter] = useState("");
  const [loadingSessions, setLoadingSessions] = useState(false);

  // Custom model input
  const [showCustomModel, setShowCustomModel] = useState(false);
  const [customModel, setCustomModel] = useState("");

  const messagesEndRef = useRef<HTMLDivElement | null>(null);
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const customModelInputRef = useRef<HTMLInputElement | null>(null);
  const lastAgentSigRef = useRef<string | null>(null);

  const buildAgentSignature = (a: {
    state: string;
    statusDetail: string;
    lastActivity?: string | null;
    pendingApprovalCount: number;
    model?: string | null;
    hasUnread: boolean;
    cliSessionId?: string | null;
  }) =>
    [
      a.state,
      a.statusDetail,
      a.lastActivity ?? "",
      String(a.pendingApprovalCount),
      a.model ?? "",
      a.hasUnread ? "1" : "0",
      a.cliSessionId ?? "",
    ].join("|");

  const loadDetail = useCallback(async (targetPid: number) => {
    if (!isTauriRuntime()) return;
    try {
      const next = await getAgentDetail(targetPid, 120);
      setDetail(next);
      setStreamingText(next.streamingText || "");
      lastAgentSigRef.current = buildAgentSignature(next.agent);
      if (next.agent.hasUnread) {
        markAgentRead(next.agent.id).catch(() => {});
      }
    } catch (err) {
      setError(String(err));
    }
  }, []);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    const providerId = detail?.agent.providerId;
    const isStructured = detail?.agent.isStructuredWorker;
    if (!providerId || !isStructured) {
      setModels([]);
      return;
    }
    let cancelled = false;
    getModelPresets(providerId)
      .then((list) => {
        if (!cancelled) setModels(list);
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [detail?.agent.providerId, detail?.agent.isStructuredWorker]);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    getUiPreferences().then(setPrefs).catch(() => {});
    let unlistenPrefs: (() => void) | undefined;
    let unlistenOpen: (() => void) | undefined;

    onUiPreferencesChanged(setPrefs).then((fn) => {
      unlistenPrefs = fn;
    });
    onOpenChatRequested((nextPid) => {
      setPid(nextPid);
      setError(null);
      setShowHistory(false);
      setSessionFilter("");
      setShowCustomModel(false);
      setOpenMenu(null);
    }).then((fn) => {
      unlistenOpen = fn;
    });

    return () => {
      unlistenPrefs?.();
      unlistenOpen?.();
    };
  }, []);

  // Close glass popover menus on outside click
  useEffect(() => {
    if (!openMenu) return;
    const close = () => setOpenMenu(null);
    window.addEventListener("click", close);
    return () => window.removeEventListener("click", close);
  }, [openMenu]);

  // Esc key handler: close popover -> custom model -> history drawer -> chat window
  useEffect(() => {
    const onKeyDown = (e: globalThis.KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      if (openMenu) {
        setOpenMenu(null);
      } else if (showCustomModel) {
        setShowCustomModel(false);
      } else if (showHistory) {
        setShowHistory(false);
        setSessionFilter("");
      } else {
        closeCurrentWindow().catch(() => {});
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [openMenu, showCustomModel, showHistory]);

  useEffect(() => {
    lastAgentSigRef.current = null;
    if (pid == null || !isTauriRuntime()) return;
    setActiveChatPid(pid).catch(() => {});
    loadDetail(pid);

    let unlistenAgents: (() => void) | undefined;
    let unlistenDelta: (() => void) | undefined;

    onAgentsUpdated((agents) => {
      const found = agents.find((a) => a.pid === pid);
      if (!found) return;
      const sig = buildAgentSignature(found);
      if (sig === lastAgentSigRef.current) return;
      lastAgentSigRef.current = sig;
      loadDetail(pid);
    }).then((fn) => {
      unlistenAgents = fn;
    });

    onWorkerStreamDelta((payload) => {
      if (payload.pid === pid) {
        setStreamingText(payload.streamingText);
      }
    }).then((fn) => {
      unlistenDelta = fn;
    });

    // Focus input when opening a structured worker chat
    setTimeout(() => textareaRef.current?.focus(), 60);

    return () => {
      unlistenAgents?.();
      unlistenDelta?.();
      setActiveChatPid(null).catch(() => {});
    };
  }, [pid, loadDetail]);

  // Auto-scroll to bottom on new messages, streaming text, or thinking indicator
  useEffect(() => {
    messagesEndRef.current?.scrollIntoView({ behavior: "auto" });
  }, [detail?.messages.length, streamingText, detail?.agent.state]);

  const fetchSessions = useCallback(async () => {
    if (!detail?.agent.cwd) return;
    setLoadingSessions(true);
    try {
      const list = await listResumableSessions(
        detail.agent.providerId,
        detail.agent.cwd,
        detail.sessionId,
        detail.agent.pid
      );
      setSessions(list);
    } catch (err) {
      setError(String(err));
    } finally {
      setLoadingSessions(false);
    }
  }, [detail?.agent.cwd, detail?.agent.providerId, detail?.agent.pid, detail?.sessionId]);

  const toggleHistoryDrawer = async () => {
    if (!detail?.agent.cwd) return;
    setOpenMenu(null);
    const nextOpen = !showHistory;
    setShowHistory(nextOpen);
    if (!nextOpen) {
      setSessionFilter("");
      return;
    }
    await fetchSessions();
  };

  const filteredSessions = useMemo(() => {
    const q = sessionFilter.trim().toLowerCase();
    if (!q) return sessions;
    return sessions.filter(
      (s) =>
        s.title.toLowerCase().includes(q) ||
        (s.lastMessagePreview || "").toLowerCase().includes(q) ||
        s.id.toLowerCase().includes(q)
    );
  }, [sessions, sessionFilter]);

  const handleSend = async () => {
    if (!detail || pid == null || sending) return;
    const text = input.trim();
    if (!text) return;
    setSending(true);
    setError(null);
    try {
      const outcome = await sendWorkerMessage(pid, text);
      setInput("");
      if (outcome === "__OPEN_HISTORY__") {
        if (!showHistory) {
          setShowHistory(true);
          await fetchSessions();
        }
      } else if (outcome.startsWith("__SWITCH_MODEL__:")) {
        const modelId = outcome.slice("__SWITCH_MODEL__:".length).trim();
        if (modelId) {
          await handleSwitchModel(modelId);
        }
      } else if (outcome.startsWith("__RESUME_SESSION__:")) {
        const sessionId = outcome.slice("__RESUME_SESSION__:".length).trim();
        if (sessionId) {
          await handleResumeSession(sessionId);
        }
      } else if (outcome === "__START_FRESH__") {
        await handleStartFresh();
      } else {
        await loadDetail(pid);
      }
    } catch (err) {
      setError(String(err));
    } finally {
      setSending(false);
    }
  };

  const handleKeyDown = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
      e.preventDefault();
      handleSend();
    }
  };

  const handleApproval = async (requestId: string, allow: boolean) => {
    if (pid == null) return;
    setApprovalBusy(true);
    setError(null);
    try {
      await respondWorkerApproval(pid, requestId, allow);
      await loadDetail(pid);
    } catch (err) {
      setError(String(err));
    } finally {
      setApprovalBusy(false);
    }
  };

  const handlePermissionChange = async (mode: AgentPermissionMode) => {
    if (pid == null) return;
    setOpenMenu(null);
    setError(null);
    try {
      await setWorkerPermissionMode(pid, mode);
      await loadDetail(pid);
    } catch (err) {
      setError(String(err));
    }
  };

  const handleSwitchModel = async (modelId: string) => {
    if (pid == null) return;
    setOpenMenu(null);
    setSwitching(true);
    setError(null);
    try {
      const updated = await switchWorkerModel(pid, modelId.trim());
      setShowCustomModel(false);
      setCustomModel("");
      setPid(updated.pid);
    } catch (err) {
      setError(String(err));
    } finally {
      setSwitching(false);
    }
  };

  const handleResumeSession = async (sessionId: string) => {
    const trimmedSid = sessionId.trim();
    if (!detail || pid == null || !trimmedSid) return;
    setSwitching(true);
    setError(null);
    try {
      if (detail.agent.isStructuredWorker) {
        const updated = await resumeWorkerSession(pid, trimmedSid);
        setShowHistory(false);
        setSessionFilter("");
        setPid(updated.pid);
      } else {
        // External terminal: spawn a brand-new structured worker resuming the chosen session
        // without interrupting the original terminal window.
        const cwd = detail.agent.cwd?.trim();
        if (!cwd) {
          throw new Error("找不到專案工作目錄，無法接續歷史對話。");
        }
        const spawned = await spawnStructuredWorker({
          providerId: detail.agent.providerId,
          directoryPath: cwd,
          model: null,
          initialPrompt: null,
          resumeSessionId: trimmedSid,
          permissionMode: "ask",
        });
        setShowHistory(false);
        setSessionFilter("");
        setPid(spawned.pid);
      }
    } catch (err) {
      setError(String(err));
    } finally {
      setSwitching(false);
    }
  };

  const handleStartFresh = async () => {
    if (pid == null) return;
    setSwitching(true);
    setError(null);
    try {
      const updated = await startFreshWorkerSession(pid);
      setShowHistory(false);
      setSessionFilter("");
      setPid(updated.pid);
    } catch (err) {
      setError(String(err));
    } finally {
      setSwitching(false);
    }
  };

  const handleHeaderDrag = (e: MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    const target = e.target as HTMLElement;
    if (target.closest("button, select, input")) return;
    startDockDrag().catch(() => {});
  };

  if (!detail) {
    return (
      <div className="glass-panel" style={{ alignItems: "center", justifyContent: "center", gap: 10 }}>
        <div style={{ color: "var(--text-secondary)" }}>
          {error ? `載入失敗：${error}` : "正在載入 Agent 狀態..."}
        </div>
        <button type="button" className="btn" onClick={() => closeCurrentWindow().catch(() => {})}>
          關閉視窗
        </button>
      </div>
    );
  }

  const { agent, messages, pendingApprovals } = detail;
  const isStructured = agent.isStructuredWorker;
  const isMcpWorker = agent.ownerPid != null;
  const activeApproval = pendingApprovals[0] ?? null;
  const avatar = pickAvatarForAgent(
    agent.id,
    prefs.avatarStyleMode,
    prefs.rerollNonce,
    prefs.avatarOverrides
  );
  const rawCurrentModel = (detail.currentModel || agent.model || "").trim();
  const currentModelDisplay = rawCurrentModel || "預設";
  const themeColors = AGENT_THEMES[agent.theme] ?? AGENT_THEMES.generic;
  const isThinkingOnly =
    agent.state === "working" && !streamingText && !activeApproval?.isInteractive;

  const effectivePermission: AgentPermissionMode =
    agent.providerId.toLowerCase() !== "claude" && agent.permissionMode === "auto"
      ? "ask"
      : agent.permissionMode;
  const permMeta = PERMISSION_META[effectivePermission];
  const permOptions = permissionOptionsForProvider(agent.providerId);
  const trimmedSearch = sessionFilter.trim();

  const panelStyle = {
    "--chat-accent": themeColors.accentColor,
    "--chat-accent-border": hexAlpha(themeColors.accentColor, 0.42),
    "--chat-accent-strong": hexAlpha(themeColors.accentColor, 0.72),
    "--chat-accent-soft": hexAlpha(themeColors.accentColor, 0.16),
    "--chat-primary": themeColors.bodyPrimary,
    "--chat-primary-soft": hexAlpha(themeColors.bodyPrimary, 0.34),
  } as CSSProperties;

  const canSend =
    !sending && !switching && Boolean(input.trim()) && !Boolean(activeApproval?.isInteractive);

  return (
    <div className="glass-panel chat-panel" style={panelStyle}>
      {/* Streamlined Swift-parity Header */}
      <div className="chat-header" onMouseDown={handleHeaderDrag}>
        <div className="chat-header-left">
          <PixelBuddy
            theme={agent.theme}
            avatar={avatar}
            state={agent.state}
            hasUnread={false}
            seed={agent.pid}
            size={34}
          />
          <div className="chat-title-wrap">
            <div className="chat-title-row">
              <span className="chat-title">{agent.projectLabel}</span>
              <span className={`state-dot ${agent.state}`} title={agent.statusDetail} />
            </div>
            <div className="chat-subtitle">
              <span className="chat-provider-name">{agent.cliDisplayName}</span>
              <span className="chat-pid-label">· PID {agent.pid}</span>
            </div>
          </div>
        </div>

        <div className="chat-header-actions">
          <button
            type="button"
            className="header-jump-pill"
            title={isStructured ? "開啟專案視窗" : "跳轉至所屬 Terminal / IDE 視窗"}
            onClick={() => focusAgentWindow(agent.pid).catch(() => {})}
          >
            <span>↗</span>
            <span>跳轉</span>
          </button>
          {agent.cwd ? (
            <button
              type="button"
              className="header-circle-btn"
              title="用 IDE 開啟 / 聚焦此專案"
              onClick={() => openProjectInIde(agent.cwd!).catch(() => {})}
            >
              &lt;/&gt;
            </button>
          ) : null}
          <button
            type="button"
            className="header-circle-btn"
            title="關閉對話視窗 (Esc)"
            onClick={() => closeCurrentWindow().catch(() => {})}
          >
            ✕
          </button>
        </div>
      </div>

      {/* Glass Controls Bar (Model Pill + History Pill + Permission Pill) */}
      <div className="chat-controls-bar">
        {isStructured ? (
          <div className="glass-dropdown-wrap" onClick={(e) => e.stopPropagation()}>
            <button
              type="button"
              className="glass-pill-btn model-pill"
              disabled={switching}
              title="切換此 Agent 使用的模型"
              onClick={() => setOpenMenu((m) => (m === "model" ? null : "model"))}
            >
              <span className="pill-accent-icon">◈</span>
              <span className="pill-mono-text">Model: {currentModelDisplay}</span>
              <span className="pill-caret">{openMenu === "model" ? "▴" : "▾"}</span>
            </button>

            {openMenu === "model" ? (
              <div className="glass-popover">
                {models.map((m) => {
                  const isCurrent =
                    m.id === ""
                      ? rawCurrentModel === ""
                      : rawCurrentModel.toLowerCase() === m.id.toLowerCase();
                  return (
                    <button
                      key={m.id || "__default__"}
                      type="button"
                      className={`glass-popover-item ${isCurrent ? "active" : ""}`}
                      onClick={() => handleSwitchModel(m.id)}
                    >
                      <span className="popover-check">{isCurrent ? "✓" : ""}</span>
                      <span className="popover-main">
                        <span>{m.label}</span>
                        {m.detail ? <span className="popover-sub">{m.detail}</span> : null}
                      </span>
                    </button>
                  );
                })}
                <div className="glass-popover-sep" />
                <button
                  type="button"
                  className="glass-popover-item"
                  onClick={() => {
                    setOpenMenu(null);
                    setCustomModel(rawCurrentModel);
                    setShowCustomModel(true);
                    setTimeout(() => customModelInputRef.current?.focus(), 40);
                  }}
                >
                  <span className="popover-check" />
                  <span>自訂 Model ID...</span>
                </button>
              </div>
            ) : null}
          </div>
        ) : (
          <span
            className="glass-pill-btn readonly-pill"
            title="外部終端會話請跳轉回原終端切換模型"
          >
            <span className="pill-accent-icon" style={{ opacity: 0.78 }}>
              ◈
            </span>
            <span className="pill-mono-text">Model: {currentModelDisplay}</span>
          </span>
        )}

        {/* History button available for BOTH structured workers and external terminals */}
        {agent.cwd ? (
          <button
            type="button"
            className={`glass-pill-btn history-pill ${showHistory ? "active" : ""}`}
            disabled={switching}
            title="瀏覽與接續此專案的歷史對話（同輸入 /resume）"
            onClick={toggleHistoryDrawer}
          >
            <span className="pill-accent-icon" style={{ color: showHistory ? "#7FE3FF" : undefined }}>
              ↺
            </span>
            <span>歷史</span>
            <span className="pill-caret">{showHistory ? "▴" : "▾"}</span>
          </button>
        ) : null}

        <div className="controls-spacer" />

        {isStructured ? (
          isMcpWorker ? (
            <span
              className="glass-pill-btn mcp-lock-pill"
              title="由 MCP 主管派出的 Worker 固定維持人工確認安全原則"
            >
              <span>🔒</span>
              <span>MCP · 人工確認</span>
            </span>
          ) : (
            <div className="glass-dropdown-wrap" onClick={(e) => e.stopPropagation()}>
              <button
                type="button"
                className="glass-pill-btn perm-pill"
                style={
                  {
                    "--perm-tint": permMeta.tint,
                    "--perm-bg": hexAlpha(permMeta.tint, 0.16),
                    "--perm-border": hexAlpha(permMeta.tint, 0.48),
                  } as CSSProperties
                }
                title="即時切換權限模式（僅影響手動啟動的 Agent；MCP Worker 固定維持人工確認）"
                onClick={() => setOpenMenu((m) => (m === "permission" ? null : "permission"))}
              >
                <span style={{ color: permMeta.tint }}>{permMeta.icon}</span>
                <span>{permMeta.shortLabel}</span>
                <span className="pill-caret">{openMenu === "permission" ? "▴" : "▾"}</span>
              </button>

              {openMenu === "permission" ? (
                <div className="glass-popover align-right">
                  {permOptions.map((opt) => {
                    const meta = PERMISSION_META[opt];
                    const isCurrent = opt === effectivePermission;
                    return (
                      <button
                        key={opt}
                        type="button"
                        className={`glass-popover-item ${isCurrent ? "active" : ""}`}
                        onClick={() => handlePermissionChange(opt)}
                      >
                        <span className="popover-check">{isCurrent ? "✓" : ""}</span>
                        <span className="popover-main">
                          <span style={{ display: "flex", alignItems: "center", gap: 5 }}>
                            <span style={{ color: meta.tint }}>{meta.icon}</span>
                            <span>{meta.shortLabel}</span>
                          </span>
                          <span className="popover-sub">{meta.detailLabel}</span>
                        </span>
                      </button>
                    );
                  })}
                </div>
              ) : null}
            </div>
          )
        ) : (
          <span className="controls-muted-label">外部終端 · 唯讀監控</span>
        )}
      </div>

      {/* Custom Model Inline Input */}
      {showCustomModel && isStructured ? (
        <div className="chat-controls-bar" style={{ gap: 6 }}>
          <input
            ref={customModelInputRef}
            type="text"
            className="text-input chat-accent-input"
            style={{ flex: 1, padding: "4px 8px" }}
            placeholder="輸入 Model ID（如 opus / gpt-5.4）"
            value={customModel}
            onChange={(e) => setCustomModel(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && customModel.trim()) handleSwitchModel(customModel);
            }}
          />
          <button
            type="button"
            className="btn chat-accent-btn"
            disabled={!customModel.trim() || switching}
            onClick={() => handleSwitchModel(customModel)}
          >
            套用
          </button>
          <button type="button" className="btn btn-icon" onClick={() => setShowCustomModel(false)}>
            ✕
          </button>
        </div>
      ) : null}

      {/* History & Resume Drawer (Structured + External Terminal) */}
      {showHistory ? (
        <div className="drawer-sheet">
          <div className="drawer-header">
            <div className="drawer-title">
              <span style={{ color: "#7FE3FF" }}>↺</span>
              <span>歷史對話（{agent.projectLabel}）</span>
            </div>
            <div className="drawer-actions">
              {isStructured ? (
                <button
                  type="button"
                  className="drawer-new-pill"
                  disabled={switching}
                  title="以全新空對話重啟此結構化 Agent"
                  onClick={handleStartFresh}
                >
                  + 新對話
                </button>
              ) : null}
              <button
                type="button"
                className="drawer-icon-btn"
                disabled={loadingSessions}
                title="重新掃描此資料夾的歷史對話"
                onClick={fetchSessions}
              >
                ↻
              </button>
              <button
                type="button"
                className="drawer-icon-btn"
                title="關閉歷史對話清單 (Esc)"
                onClick={() => {
                  setShowHistory(false);
                  setSessionFilter("");
                }}
              >
                ✕
              </button>
            </div>
          </div>

          <div className="drawer-search-box">
            <span className="drawer-search-icon">⌕</span>
            <input
              type="text"
              className="drawer-search-input"
              placeholder="搜尋對話內容或貼上 Session ID..."
              value={sessionFilter}
              onChange={(e) => setSessionFilter(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  if (filteredSessions.length === 0 && trimmedSearch) {
                    handleResumeSession(trimmedSearch);
                  } else if (filteredSessions.length === 1) {
                    handleResumeSession(filteredSessions[0].id);
                  }
                }
              }}
            />
            {sessionFilter ? (
              <button
                type="button"
                className="drawer-icon-btn"
                title="清除搜尋"
                onClick={() => setSessionFilter("")}
              >
                ✕
              </button>
            ) : null}
          </div>

          <div className="session-list">
            {loadingSessions ? (
              <div className="drawer-empty">正在掃描此專案的歷史對話...</div>
            ) : filteredSessions.length === 0 ? (
              <div className="drawer-empty">
                <div>
                  {sessions.length === 0
                    ? "此資料夾尚無可接續的歷史對話"
                    : `找不到符合「${trimmedSearch}」的歷史對話`}
                </div>
                {trimmedSearch ? (
                  <button
                    type="button"
                    className="drawer-direct-resume"
                    disabled={switching}
                    onClick={() => handleResumeSession(trimmedSearch)}
                  >
                    直接以 Session ID「{trimmedSearch.slice(0, 16)}」接續
                  </button>
                ) : null}
              </div>
            ) : (
              filteredSessions.map((s) => (
                <button
                  key={s.id}
                  type="button"
                  className={`session-item ${s.isCurrentSession ? "current" : ""}`}
                  disabled={switching}
                  onClick={() => handleResumeSession(s.id)}
                >
                  <div className="session-row-top">
                    <span className="session-row-title">
                      {s.isCurrentSession ? <span style={{ color: "#47E68F" }}>✓ </span> : null}
                      {s.title}
                    </span>
                    <span className="session-row-age">{relativeAgeLabel(s.updatedAt)}</span>
                  </div>
                  <div className="session-row-meta">
                    <span className="session-short-id">{s.id.slice(0, 8)}</span>
                    {s.isCurrentSession ? (
                      <span className="session-badge current">目前對話</span>
                    ) : s.isActiveInOtherAgent ? (
                      <span className="session-badge other">其他視窗使用中</span>
                    ) : null}
                    {s.lastMessagePreview ? (
                      <span className="session-preview">· {s.lastMessagePreview}</span>
                    ) : null}
                  </div>
                </button>
              ))
            )}
          </div>

          {!isStructured ? (
            <div className="drawer-external-hint">
              提示：目前檢視外部終端紀錄；點選歷史對話會新開一隻結構化小人接續，不中斷原終端視窗。
            </div>
          ) : null}
        </div>
      ) : null}

      {/* Messages Stream */}
      <div className="chat-messages">
        {messages.length === 0 && !streamingText && !isThinkingOnly ? (
          <div style={{ margin: "auto", textAlign: "center", color: "var(--text-muted)", fontSize: 12 }}>
            {isStructured ? "輸入訊息開始與 Worker 對話" : "尚無可顯示的對話紀錄"}
          </div>
        ) : (
          messages.map((msg) =>
            msg.role === "tool" ? (
              <ToolActivityRow key={msg.id} message={msg} />
            ) : (
              <div key={msg.id} className={`msg-row ${msg.role}`}>
                <div className="msg-bubble">
                  {msg.role === "assistant" ? <MarkdownText text={msg.text} /> : msg.text}
                </div>
              </div>
            )
          )
        )}

        {streamingText ? (
          <div className="msg-row assistant">
            <div className="msg-bubble">
              <MarkdownText text={streamingText} />
              <span className="streaming-indicator" />
            </div>
          </div>
        ) : isThinkingOnly ? (
          <div className="msg-row assistant">
            <div className="msg-bubble thinking-bubble">
              <span className="thinking-dots" aria-hidden="true">
                <span />
                <span />
                <span />
              </span>
              <span>思考回覆中...</span>
            </div>
          </div>
        ) : null}

        <div ref={messagesEndRef} />
      </div>

      {/* Inline Error Banner */}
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

      {/* Parallel FIFO Approval Card */}
      {isStructured && activeApproval ? (
        <ApprovalCard
          approval={activeApproval}
          totalCount={pendingApprovals.length}
          busy={approvalBusy}
          onRespond={handleApproval}
        />
      ) : null}

      {/* Footer: Composer with circular ↑ button (Structured) OR Read-only Jump Bar (External Terminal) */}
      {isStructured ? (
        <div className="chat-composer">
          <div className="chat-input-row">
            <textarea
              ref={textareaRef}
              className="chat-textarea"
              rows={2}
              placeholder={
                activeApproval?.isInteractive
                  ? "請先回應上方的權限核准卡片..."
                  : "輸入指令（Enter 送出，Shift+Enter 換行，支援 /model、/resume、/clear）"
              }
              disabled={sending || switching || Boolean(activeApproval?.isInteractive)}
              value={input}
              onChange={(e) => setInput(e.target.value)}
              onKeyDown={handleKeyDown}
            />
            <button
              type="button"
              className="chat-send-circle"
              title="送出訊息 (Enter)"
              disabled={!canSend}
              onClick={handleSend}
            >
              ↑
            </button>
          </div>
        </div>
      ) : (
        <div className="chat-readonly-bar">
          <span>外部終端會話目前為唯讀檢視模式</span>
          <button
            type="button"
            className="btn chat-accent-btn"
            onClick={() => focusAgentWindow(agent.pid).catch(() => {})}
          >
            跳轉原終端繼續操作
          </button>
        </div>
      )}

      {/* Subtle bottom-right resize grip (drag to resize, double-click resets to 500x620) */}
      <ChatResizeGrip />
    </div>
  );
}

function ChatResizeGrip() {
  const handleMouseDown = (e: MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0 || !isTauriRuntime()) return;
    e.preventDefault();
    e.stopPropagation();

    if (e.detail >= 2) {
      resetChatWindowSize().catch(() => {});
      return;
    }

    const startX = e.screenX;
    const startY = e.screenY;

    const cleanup = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", cleanup);
    };

    const onMove = (moveEvent: globalThis.MouseEvent) => {
      if (
        Math.abs(moveEvent.screenX - startX) >= 2 ||
        Math.abs(moveEvent.screenY - startY) >= 2
      ) {
        cleanup();
        startChatResizeDrag().catch(() => {});
      }
    };

    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", cleanup);
  };

  return (
    <div
      className="chat-resize-grip"
      title="拖曳右下角調整大小（雙擊恢復預設大小）"
      onMouseDown={handleMouseDown}
    >
      <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
        <path
          d="M13 5L5 13M13 9L9 13M13 12.5L12.5 13"
          stroke="currentColor"
          strokeWidth="1.15"
          strokeLinecap="round"
        />
      </svg>
    </div>
  );
}
