import { useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent, type MouseEvent } from "react";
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
  respondWorkerApproval,
  resumeWorkerSession,
  sendWorkerMessage,
  setActiveChatPid,
  setWorkerPermissionMode,
  startDockDrag,
  startFreshWorkerSession,
  switchWorkerModel,
  terminateAgent,
} from "../api";
import { MarkdownText } from "../components/MarkdownText";
import { PixelBuddy } from "../pixel/PixelBuddy";
import { pickAvatarForAgent } from "../pixel/palettes";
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

function permissionLabel(mode: AgentPermissionMode): string {
  switch (mode) {
    case "ask":
      return "每次確認 (ask)";
    case "acceptEdits":
      return "自動同意編輯 (acceptEdits)";
    case "auto":
      return "Auto 模式 (auto)";
    case "bypassAll":
      return "全部自動同意 (bypassAll)";
  }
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
    }).then((fn) => {
      unlistenOpen = fn;
    });

    return () => {
      unlistenPrefs?.();
      unlistenOpen?.();
    };
  }, []);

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

  // Auto-scroll to bottom on new messages or streaming text
  useEffect(() => {
    messagesEndRef.current?.scrollIntoView({ behavior: "auto" });
  }, [detail?.messages.length, streamingText]);

  const openHistoryDrawer = async () => {
    if (!detail?.agent.cwd) return;
    const nextOpen = !showHistory;
    setShowHistory(nextOpen);
    if (!nextOpen) return;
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
        await openHistoryDrawer();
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
    setError(null);
    try {
      await setWorkerPermissionMode(pid, mode);
      await loadDetail(pid);
    } catch (err) {
      setError(String(err));
    }
  };

  const handleSwitchModel = async (modelId: string) => {
    if (pid == null || !modelId.trim()) return;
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
    if (pid == null) return;
    setSwitching(true);
    setError(null);
    try {
      const updated = await resumeWorkerSession(pid, sessionId);
      setShowHistory(false);
      setPid(updated.pid);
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
  const avatar = pickAvatarForAgent(agent.id, prefs.avatarStyleMode, prefs.rerollNonce);
  const currentModelDisplay = detail.currentModel || agent.model || "預設模型";

  return (
    <div className="glass-panel">
      {/* Header */}
      <div className="chat-header" onMouseDown={handleHeaderDrag}>
        <div className="chat-header-left">
          <PixelBuddy
            theme={agent.theme}
            avatar={avatar}
            state={agent.state}
            hasUnread={false}
            seed={agent.pid}
            size={36}
          />
          <div className="chat-title-wrap">
            <div className="chat-title-row">
              <span className="chat-title">{agent.projectLabel}</span>
              <span className={`pill ${isStructured ? "pill-structured" : "pill-readonly"}`}>
                {isStructured ? `Structured · ${agent.providerId}` : `外部終端 · ${agent.providerId}`}
              </span>
            </div>
            <div className="chat-subtitle">
              <span className={`state-dot ${agent.state}`} />
              <span>{agent.statusDetail}</span>
              <span>· PID {agent.pid}</span>
            </div>
          </div>
        </div>

        <div className="chat-header-actions">
          <button
            type="button"
            className="btn btn-icon"
            title={isStructured ? "開啟專案視窗" : "跳轉原終端"}
            onClick={() => focusAgentWindow(agent.pid).catch(() => {})}
          >
            ↗
          </button>
          {agent.cwd ? (
            <button
              type="button"
              className="btn btn-icon"
              title="用 IDE 開啟"
              onClick={() => openProjectInIde(agent.cwd!).catch(() => {})}
            >
              ⌘
            </button>
          ) : null}
          <button
            type="button"
            className="btn btn-icon"
            title="關閉 Agent"
            onClick={async () => {
              await terminateAgent(agent.pid, false).catch(() => {});
              await closeCurrentWindow().catch(() => {});
            }}
          >
            ⏹
          </button>
          <button
            type="button"
            className="btn btn-icon"
            title="關閉視窗"
            onClick={() => closeCurrentWindow().catch(() => {})}
          >
            ✕
          </button>
        </div>
      </div>

      {/* Model, Permission & History Bar */}
      <div className="chat-controls-bar">
        {isStructured ? (
          <>
            <select
              className="control-select"
              disabled={switching}
              value={models.some((m) => m.id === currentModelDisplay) ? currentModelDisplay : "__current__"}
              onChange={(e) => {
                if (e.target.value === "__custom__") {
                  setShowCustomModel(true);
                } else if (e.target.value !== "__current__") {
                  handleSwitchModel(e.target.value);
                }
              }}
              title="切換模型（保留原對話續聊）"
            >
              {!models.some((m) => m.id === currentModelDisplay) ? (
                <option value="__current__">Model: {currentModelDisplay}</option>
              ) : null}
              {models.map((m) => (
                <option key={m.id} value={m.id}>
                  Model: {m.label}
                </option>
              ))}
              <option value="__custom__">自訂 Model ID...</option>
            </select>

            {isMcpWorker ? (
              <span
                className="pill pill-locked"
                title="MCP 派出的 Worker 鎖定人工確認模式（Human-in-the-Loop）"
              >
                🔒 MCP · 人工確認
              </span>
            ) : (
              <select
                className="control-select"
                value={
                  agent.providerId.toLowerCase() !== "claude" && agent.permissionMode === "auto"
                    ? "ask"
                    : agent.permissionMode
                }
                onChange={(e) => handlePermissionChange(e.target.value as AgentPermissionMode)}
                title="即時切換權限模式"
              >
                <option value="ask">{permissionLabel("ask")}</option>
                <option value="acceptEdits">{permissionLabel("acceptEdits")}</option>
                {agent.providerId.toLowerCase() === "claude" ? (
                  <option value="auto">{permissionLabel("auto")}</option>
                ) : null}
                <option value="bypassAll">{permissionLabel("bypassAll")}</option>
              </select>
            )}

            <button
              type="button"
              className="btn"
              style={{ padding: "3px 9px", fontSize: 11.5 }}
              disabled={switching || !agent.cwd}
              onClick={openHistoryDrawer}
            >
              {showHistory ? "收起歷史" : "歷史對話"}
            </button>
          </>
        ) : (
          <span
            className="pill pill-readonly"
            title="外部終端會話請跳轉回原終端切換模型"
          >
            Model: {currentModelDisplay}（唯讀）
          </span>
        )}
      </div>

      {/* Custom Model Inline Input */}
      {showCustomModel && isStructured ? (
        <div className="chat-controls-bar" style={{ gap: 6 }}>
          <input
            type="text"
            className="text-input"
            style={{ flex: 1, padding: "4px 8px" }}
            placeholder="輸入自訂 Model ID（例如 claude-sonnet-4-6）"
            value={customModel}
            onChange={(e) => setCustomModel(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") handleSwitchModel(customModel);
            }}
          />
          <button
            type="button"
            className="btn btn-primary"
            disabled={!customModel.trim() || switching}
            onClick={() => handleSwitchModel(customModel)}
          >
            切換
          </button>
          <button type="button" className="btn" onClick={() => setShowCustomModel(false)}>
            取消
          </button>
        </div>
      ) : null}

      {/* History & Resume Sheet */}
      {showHistory && isStructured ? (
        <div className="drawer-sheet">
          <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
            <input
              type="text"
              className="text-input"
              placeholder="搜尋歷史對話..."
              value={sessionFilter}
              onChange={(e) => setSessionFilter(e.target.value)}
            />
            <button
              type="button"
              className="btn btn-primary"
              disabled={switching}
              onClick={handleStartFresh}
              style={{ flexShrink: 0 }}
            >
              開啟新對話
            </button>
          </div>
          <div className="session-list">
            {loadingSessions ? (
              <div style={{ color: "var(--text-muted)", fontSize: 11.5 }}>載入歷史會話中...</div>
            ) : filteredSessions.length === 0 ? (
              <div style={{ color: "var(--text-muted)", fontSize: 11.5 }}>此資料夾尚無可接續的歷史對話</div>
            ) : (
              filteredSessions.map((s) => (
                <button
                  key={s.id}
                  type="button"
                  className="session-item"
                  disabled={switching || s.isCurrentSession || s.isActiveInOtherAgent}
                  onClick={() => handleResumeSession(s.id)}
                >
                  <div style={{ display: "flex", justifyContent: "space-between", gap: 8 }}>
                    <span style={{ fontWeight: 600, fontSize: 12 }}>{s.title}</span>
                    <span style={{ fontSize: 10.5, color: "var(--text-muted)" }}>
                      {s.isCurrentSession
                        ? "目前會話"
                        : s.isActiveInOtherAgent
                        ? "其他視窗使用中"
                        : s.id.slice(0, 8)}
                    </span>
                  </div>
                  {s.lastMessagePreview ? (
                    <div
                      style={{
                        fontSize: 11,
                        color: "var(--text-secondary)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {s.lastMessagePreview}
                    </div>
                  ) : null}
                </button>
              ))
            )}
          </div>
        </div>
      ) : null}

      {/* Messages Stream */}
      <div className="chat-messages">
        {messages.length === 0 && !streamingText ? (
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
        ) : null}

        <div ref={messagesEndRef} />
      </div>

      {/* Inline Error Banner */}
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

      {/* Parallel FIFO Approval Card */}
      {isStructured && activeApproval ? (
        <ApprovalCard
          approval={activeApproval}
          totalCount={pendingApprovals.length}
          busy={approvalBusy}
          onRespond={handleApproval}
        />
      ) : null}

      {/* Footer: Composer (Structured) OR Read-only Jump Bar (External Terminal) */}
      {isStructured ? (
        <div className="chat-composer">
          <div className="chat-input-row">
            <textarea
              ref={textareaRef}
              className="chat-textarea"
              rows={2}
              placeholder={
                activeApproval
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
              className="btn btn-primary"
              style={{ height: 36 }}
              disabled={sending || switching || !input.trim() || Boolean(activeApproval?.isInteractive)}
              onClick={handleSend}
            >
              {sending ? "送出中" : "送出"}
            </button>
          </div>
        </div>
      ) : (
        <div className="chat-readonly-bar">
          <span>外部終端會話目前為唯讀檢視模式</span>
          <button
            type="button"
            className="btn btn-primary"
            onClick={() => focusAgentWindow(agent.pid).catch(() => {})}
          >
            跳轉原終端繼續操作
          </button>
        </div>
      )}
    </div>
  );
}
