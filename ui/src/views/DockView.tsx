import { useEffect, useMemo, useRef, useState, type MouseEvent } from "react";
import {
  focusAgentWindow,
  getAgents,
  getModelPresets,
  getUiPreferences,
  isTauriRuntime,
  markAgentRead,
  onAgentsUpdated,
  onUiPreferencesChanged,
  openChatWindow,
  openNewAgentWindow,
  openProjectInIde,
  resizeDockWindow,
  startDockDrag,
  switchWorkerModel,
  terminateAgent,
} from "../api";
import { PixelBuddy } from "../pixel/PixelBuddy";
import { pickAvatarForAgent } from "../pixel/palettes";
import type { AgentModelOption, AgentSummary, UiPreferences } from "../types";

const DEFAULT_PREFS: UiPreferences = {
  avatarStyleMode: "mixed",
  dockLayoutMode: "grid3",
  autoHideWhenEmpty: false,
  rerollNonce: 0,
  platform: "macos",
};

interface ContextMenuState {
  x: number;
  y: number;
  agent: AgentSummary;
  models: AgentModelOption[];
  showModels: boolean;
}

function stateLabel(state: AgentSummary["state"]): string {
  switch (state) {
    case "working":
      return "執行中";
    case "waiting":
      return "待確認";
    case "idle":
      return "閒置";
  }
}

export function DockView() {
  const [agents, setAgents] = useState<AgentSummary[]>([]);
  const [prefs, setPrefs] = useState<UiPreferences>(DEFAULT_PREFS);
  const [menu, setMenu] = useState<ContextMenuState | null>(null);
  const [busyPid, setBusyPid] = useState<number | null>(null);
  const containerRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    getAgents().then(setAgents).catch(() => {});
    getUiPreferences().then(setPrefs).catch(() => {});

    let unlistenAgents: (() => void) | undefined;
    let unlistenPrefs: (() => void) | undefined;

    onAgentsUpdated((list) => setAgents(list)).then((fn) => {
      unlistenAgents = fn;
    });
    onUiPreferencesChanged((next) => setPrefs(next)).then((fn) => {
      unlistenPrefs = fn;
    });

    return () => {
      unlistenAgents?.();
      unlistenPrefs?.();
    };
  }, []);

  // Dynamically resize Dock window to hug the current layout cleanly
  useEffect(() => {
    if (!isTauriRuntime()) return;
    const count = agents.length;
    const cardW = 84;
    const cardH = 104;
    const gap = 8;
    const padX = 34;
    const topChrome = 46;

    let cols = 3;
    let rows = 1;
    if (count === 0) {
      resizeDockWindow(220, 126).catch(() => {});
      return;
    }

    if (prefs.dockLayoutMode === "horizontal") {
      cols = Math.min(count, 10);
      rows = 1;
    } else {
      const maxCols = prefs.dockLayoutMode === "grid4" ? 4 : 3;
      cols = Math.min(count, maxCols);
      rows = Math.ceil(count / maxCols);
    }

    const width = Math.max(196, cols * cardW + Math.max(0, cols - 1) * gap + padX);
    const height = Math.max(146, rows * cardH + Math.max(0, rows - 1) * gap + topChrome);
    resizeDockWindow(width, height).catch(() => {});
  }, [agents.length, prefs.dockLayoutMode]);

  useEffect(() => {
    if (!menu) return;
    const close = () => setMenu(null);
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") close();
    };
    window.addEventListener("click", close);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("click", close);
      window.removeEventListener("keydown", onKey);
    };
  }, [menu]);

  const summaryBadge = useMemo(() => {
    const waiting = agents.filter((a) => a.state === "waiting").length;
    const working = agents.filter((a) => a.state === "working").length;
    if (waiting > 0) return `待確認 ${waiting}`;
    if (working > 0) return `執行中 ${working}`;
    return `${agents.length} 隻`;
  }, [agents]);

  const handleDragMouseDown = (e: MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    const target = e.target as HTMLElement;
    if (target.closest("button, .buddy-card, .context-menu")) return;
    if (isTauriRuntime()) {
      startDockDrag().catch(() => {});
    }
  };

  const handleOpenContextMenu = async (e: MouseEvent, agent: AgentSummary) => {
    e.preventDefault();
    e.stopPropagation();
    const x = Math.min(e.clientX, Math.max(8, window.innerWidth - 180));
    const y = Math.min(e.clientY, Math.max(8, window.innerHeight - 210));
    let models: AgentModelOption[] = [];
    if (agent.isStructuredWorker && isTauriRuntime()) {
      try {
        models = await getModelPresets(agent.providerId);
      } catch {
        models = [];
      }
    }
    setMenu({ x, y, agent, models, showModels: false });
  };

  const handleSwitchModel = async (agent: AgentSummary, modelId: string) => {
    setMenu(null);
    setBusyPid(agent.pid);
    try {
      const updated = await switchWorkerModel(agent.pid, modelId);
      await openChatWindow(updated.pid);
    } catch {
      // Errors are surfaced inside chat/logs
    } finally {
      setBusyPid(null);
    }
  };

  return (
    <div className="dock-shell" onMouseDown={handleDragMouseDown}>
      <div className="dock-container" ref={containerRef}>
        <div className="dock-topbar">
          <div className="dock-brand">
            <span>AgentPet</span>
            <span style={{ color: "var(--text-muted)", fontWeight: 500 }}>· {summaryBadge}</span>
          </div>
          <button
            type="button"
            className="dock-add-btn"
            title="新增 Agent"
            onClick={() => openNewAgentWindow().catch(() => {})}
          >
            +
          </button>
        </div>

        {agents.length === 0 ? (
          <div className="dock-empty">
            <div style={{ fontSize: 12 }}>目前沒有執行中的 Agent</div>
            <button
              type="button"
              className="btn btn-primary"
              onClick={() => openNewAgentWindow().catch(() => {})}
            >
              + 新增 Agent
            </button>
          </div>
        ) : (
          <div className={`dock-grid ${prefs.dockLayoutMode}`}>
            {agents.map((agent) => {
              const avatar = pickAvatarForAgent(
                agent.id,
                prefs.avatarStyleMode,
                prefs.rerollNonce
              );
              return (
                <div
                  key={agent.id}
                  className={`buddy-card ${agent.state} ${agent.hasUnread ? "unread" : ""}`}
                  style={{ opacity: busyPid === agent.pid ? 0.6 : 1 }}
                  title={`${agent.projectLabel} (${agent.cliDisplayName} · PID ${agent.pid})\n${agent.statusDetail}`}
                  onClick={() => openChatWindow(agent.pid).catch(() => {})}
                  onContextMenu={(e) => handleOpenContextMenu(e, agent)}
                >
                  <div className="buddy-badges">
                    <span>
                      {agent.ownerPid != null ? (
                        <span className="buddy-tag mcp">MCP</span>
                      ) : agent.isStructuredWorker ? (
                        <span className="buddy-tag">PRO</span>
                      ) : null}
                    </span>
                    {agent.hasUnread ? <span className="buddy-tag unread-dot" /> : null}
                  </div>

                  <PixelBuddy
                    theme={agent.theme}
                    avatar={avatar}
                    state={agent.state}
                    hasUnread={agent.hasUnread}
                    seed={agent.pid}
                    size={56}
                  />

                  <div className="buddy-label">{agent.projectLabel}</div>
                  <div className="buddy-sub">
                    <span className={`state-dot ${agent.state}`} />
                    <span>
                      {agent.pendingApprovalCount > 0
                        ? `核准 (${agent.pendingApprovalCount})`
                        : stateLabel(agent.state)}
                    </span>
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </div>

      {menu ? (
        <div
          className="context-menu"
          style={{ left: menu.x, top: menu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            type="button"
            className="context-menu-item"
            onClick={() => {
              const pid = menu.agent.pid;
              setMenu(null);
              openChatWindow(pid).catch(() => {});
            }}
          >
            <span>開啟對話框</span>
          </button>

          <button
            type="button"
            className="context-menu-item"
            onClick={() => {
              const pid = menu.agent.pid;
              setMenu(null);
              focusAgentWindow(pid).catch(() => {});
            }}
          >
            <span>{menu.agent.isStructuredWorker ? "開啟專案視窗" : "跳轉原終端"}</span>
          </button>

          {menu.agent.cwd ? (
            <button
              type="button"
              className="context-menu-item"
              onClick={() => {
                const cwd = menu.agent.cwd!;
                setMenu(null);
                openProjectInIde(cwd).catch(() => {});
              }}
            >
              <span>用 IDE 開啟</span>
            </button>
          ) : null}

          {menu.agent.isStructuredWorker && menu.models.length > 0 ? (
            <>
              <div className="context-menu-sep" />
              <button
                type="button"
                className="context-menu-item"
                onClick={() => setMenu({ ...menu, showModels: !menu.showModels })}
              >
                <span>切換模型</span>
                <span>{menu.showModels ? "▾" : "▸"}</span>
              </button>
              {menu.showModels ? (
                <div style={{ paddingLeft: 6 }}>
                  {menu.models.map((m) => (
                    <button
                      key={m.id}
                      type="button"
                      className="context-menu-item"
                      onClick={() => handleSwitchModel(menu.agent, m.id)}
                    >
                      <span>{m.label}</span>
                      {menu.agent.model === m.id ? <span>✓</span> : null}
                    </button>
                  ))}
                </div>
              ) : null}
            </>
          ) : null}

          {menu.agent.hasUnread ? (
            <button
              type="button"
              className="context-menu-item"
              onClick={() => {
                const id = menu.agent.id;
                setMenu(null);
                markAgentRead(id).catch(() => {});
              }}
            >
              <span>標記已讀</span>
            </button>
          ) : null}

          <div className="context-menu-sep" />

          <button
            type="button"
            className="context-menu-item danger"
            onClick={() => {
              const pid = menu.agent.pid;
              setMenu(null);
              terminateAgent(pid, false).catch(() => {});
            }}
          >
            <span>關閉 Agent</span>
          </button>

          <button
            type="button"
            className="context-menu-item danger"
            onClick={() => {
              const pid = menu.agent.pid;
              setMenu(null);
              terminateAgent(pid, true).catch(() => {});
            }}
          >
            <span>強制結束</span>
          </button>
        </div>
      ) : null}
    </div>
  );
}
