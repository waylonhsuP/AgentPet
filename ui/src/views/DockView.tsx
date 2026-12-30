import { useEffect, useRef, useState, type CSSProperties, type MouseEvent } from "react";
import {
  getAgents,
  getUiPreferences,
  hideAgentTooltip,
  isTauriRuntime,
  onAgentsUpdated,
  onUiPreferencesChanged,
  openChatWindow,
  openNewAgentWindow,
  resizeDockWindow,
  showAgentContextMenu,
  showAgentTooltip,
  startDockDrag,
} from "../api";
import { PixelBuddy } from "../pixel/PixelBuddy";
import { AGENT_THEMES, hexAlpha, pickAvatarForAgent } from "../pixel/palettes";
import type { AgentSummary, PetAvatar, UiPreferences } from "../types";

const DEFAULT_PREFS: UiPreferences = {
  avatarStyleMode: "mixed",
  dockLayoutMode: "grid3",
  autoHideWhenEmpty: false,
  rerollNonce: 0,
  platform: "macos",
};

const EMPTY_POCHITA: PetAvatar = { kind: "anime", character: "pochita" };

function buildPillStyle(agent: AgentSummary): CSSProperties {
  const isIdleUnread = agent.state === "idle" && agent.hasUnread;
  const themeColors = AGENT_THEMES[agent.theme] ?? AGENT_THEMES.generic;
  const hoverBorder = hexAlpha(themeColors.accentColor, 0.95);

  if (isIdleUnread) {
    return {
      "--pill-bg": "rgba(66, 20, 31, 0.84)",
      "--pill-bg-hover": "rgba(66, 20, 31, 0.94)",
      "--pill-border": "rgba(255, 87, 107, 0.95)",
      "--pill-border-hover": hoverBorder,
      "--pill-border-width": "1.3px",
      "--dot-color": "#FF4D61",
      "--dot-size": "6px",
    } as CSSProperties;
  }

  if (agent.state === "working") {
    return {
      "--pill-bg": "rgba(15, 56, 36, 0.84)",
      "--pill-bg-hover": "rgba(15, 56, 36, 0.94)",
      "--pill-border": "rgba(71, 230, 143, 0.90)",
      "--pill-border-hover": hoverBorder,
      "--pill-border-width": "1.3px",
      "--dot-color": "#4DE68F",
      "--dot-size": "6px",
    } as CSSProperties;
  }

  if (agent.state === "waiting") {
    return {
      "--pill-bg": "rgba(58, 42, 10, 0.86)",
      "--pill-bg-hover": "rgba(72, 52, 12, 0.94)",
      "--pill-border": "rgba(255, 204, 64, 0.92)",
      "--pill-border-hover": hoverBorder,
      "--pill-border-width": "1.3px",
      "--dot-color": "#FFCC40",
      "--dot-size": "6px",
    } as CSSProperties;
  }

  return {
    "--pill-bg": "rgba(0, 0, 0, 0.66)",
    "--pill-bg-hover": "rgba(0, 0, 0, 0.84)",
    "--pill-border": hexAlpha(themeColors.bodyPrimary, 0.45),
    "--pill-border-hover": hoverBorder,
    "--pill-border-width": "1px",
    "--dot-color": "#A6B8D9",
    "--dot-size": "5px",
  } as CSSProperties;
}

export function DockView() {
  const [agents, setAgents] = useState<AgentSummary[]>([]);
  const [prefs, setPrefs] = useState<UiPreferences>(DEFAULT_PREFS);
  const contentRef = useRef<HTMLDivElement | null>(null);
  const lastSizeRef = useRef<{ w: number; h: number } | null>(null);
  const hideTooltipTimerRef = useRef<number | null>(null);

  const cancelHideTooltip = () => {
    if (hideTooltipTimerRef.current !== null) {
      window.clearTimeout(hideTooltipTimerRef.current);
      hideTooltipTimerRef.current = null;
    }
  };

  const dismissTooltipNow = () => {
    cancelHideTooltip();
    if (isTauriRuntime()) {
      hideAgentTooltip().catch(() => {});
    }
  };

  const scheduleHideTooltip = () => {
    cancelHideTooltip();
    hideTooltipTimerRef.current = window.setTimeout(() => {
      hideTooltipTimerRef.current = null;
      if (isTauriRuntime()) {
        hideAgentTooltip().catch(() => {});
      }
    }, 80);
  };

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

    const onWindowBlur = () => dismissTooltipNow();
    window.addEventListener("blur", onWindowBlur);

    return () => {
      window.removeEventListener("blur", onWindowBlur);
      cancelHideTooltip();
      unlistenAgents?.();
      unlistenPrefs?.();
    };
  }, []);

  // Measure actual rendered dock dimensions via ResizeObserver so multi-row cards never clip
  useEffect(() => {
    if (!isTauriRuntime()) return;
    const el = contentRef.current;
    if (!el) return;

    const syncWindowSize = () => {
      const rect = el.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;
      const w = Math.ceil(rect.width) + 16;
      const h = Math.ceil(rect.height) + 16;
      const prev = lastSizeRef.current;
      if (prev && prev.w === w && prev.h === h) return;
      lastSizeRef.current = { w, h };
      resizeDockWindow(w, h).catch(() => {});
    };

    const observer = new ResizeObserver(syncWindowSize);
    observer.observe(el);
    const rafId = requestAnimationFrame(syncWindowSize);

    return () => {
      cancelAnimationFrame(rafId);
      observer.disconnect();
    };
  }, [agents.length, prefs.dockLayoutMode]);

  const handleDragMouseDown = (e: MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    const target = e.target as HTMLElement;
    if (target.closest("button, .buddy-item")) return;
    dismissTooltipNow();
    if (isTauriRuntime()) {
      startDockDrag().catch(() => {});
    }
  };

  const handleBuddyHoverEnter = (e: MouseEvent<HTMLDivElement>, pid: number) => {
    if (!isTauriRuntime()) return;
    cancelHideTooltip();
    const rect = e.currentTarget.getBoundingClientRect();
    showAgentTooltip(pid, rect.left, rect.top, rect.width, rect.height).catch(() => {});
  };

  const handleContextMenu = (e: MouseEvent, pid: number) => {
    e.preventDefault();
    e.stopPropagation();
    dismissTooltipNow();
    if (isTauriRuntime()) {
      showAgentContextMenu(pid).catch(() => {});
    }
  };

  const isHorizontal = prefs.dockLayoutMode === "horizontal";
  const maxCols = prefs.dockLayoutMode === "grid4" ? 4 : 3;
  const gridCols = Math.max(1, Math.min(agents.length, maxCols));

  const renderBuddy = (agent: AgentSummary) => {
    const avatar = pickAvatarForAgent(
      agent.id,
      prefs.avatarStyleMode,
      prefs.rerollNonce,
      prefs.avatarOverrides
    );
    const showCornerBadge = agent.ownerPid != null || agent.pendingApprovalCount > 0;
    return (
      <div
        key={agent.id}
        className="buddy-item"
        style={buildPillStyle(agent)}
        onMouseEnter={(e) => handleBuddyHoverEnter(e, agent.pid)}
        onMouseLeave={scheduleHideTooltip}
        onClick={() => {
          dismissTooltipNow();
          openChatWindow(agent.pid).catch(() => {});
        }}
        onContextMenu={(e) => handleContextMenu(e, agent.pid)}
      >
        <div className="buddy-avatar-wrap">
          {showCornerBadge ? (
            <span className={`buddy-corner ${agent.pendingApprovalCount > 0 ? "approval" : "mcp"}`}>
              {agent.pendingApprovalCount > 0 ? `!${agent.pendingApprovalCount}` : "MCP"}
            </span>
          ) : null}
          <PixelBuddy
            theme={agent.theme}
            avatar={avatar}
            state={agent.state}
            hasUnread={agent.hasUnread}
            seed={agent.pid}
            size={64}
          />
        </div>

        <div className="buddy-pill">
          <span className="buddy-pill-dot" />
          <span className="buddy-pill-label">{agent.projectLabel}</span>
        </div>
      </div>
    );
  };

  const renderEmpty = () => (
    <div className="dock-empty-pet" title="拖曳空白處可移動浮動窗">
      <div style={{ opacity: 0.65 }}>
        <PixelBuddy
          theme="generic"
          avatar={EMPTY_POCHITA}
          state="idle"
          hasUnread={false}
          seed={0}
          size={64}
        />
      </div>
      <div className="dock-idle-pill">待機中</div>
    </div>
  );

  return (
    <div
      className="dock-shell"
      onMouseDown={handleDragMouseDown}
      onMouseLeave={dismissTooltipNow}
      onContextMenu={(e) => e.preventDefault()}
    >
      <div
        ref={contentRef}
        className={`dock-float ${isHorizontal ? "horizontal" : "vertical"}`}
      >
        {agents.length === 0 ? (
          renderEmpty()
        ) : isHorizontal ? (
          <div className="dock-strip">{agents.map(renderBuddy)}</div>
        ) : (
          <div
            className="dock-grid"
            style={{ gridTemplateColumns: `repeat(${gridCols}, 96px)` }}
          >
            {agents.map(renderBuddy)}
          </div>
        )}

        {isHorizontal ? (
          <button
            type="button"
            className="dock-add-circle-wrap"
            title="新增 Agent"
            onClick={() => openNewAgentWindow().catch(() => {})}
          >
            <span className="dock-add-circle">+</span>
            <span className="dock-add-circle-label">新增</span>
          </button>
        ) : (
          <button
            type="button"
            className="dock-add-pill"
            title="新增 Agent"
            onClick={() => openNewAgentWindow().catch(() => {})}
          >
            <span className="dock-add-plus">+</span>
            <span>新增 Agent</span>
          </button>
        )}
      </div>
    </div>
  );
}
