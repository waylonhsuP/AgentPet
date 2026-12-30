import { useEffect, useState } from "react";
import {
  getTooltipData,
  getUiPreferences,
  isTauriRuntime,
  onAgentsUpdated,
  onTooltipUpdated,
  onUiPreferencesChanged,
} from "../api";
import {
  AGENT_THEMES,
  formatAvatarSummary,
  hexAlpha,
  pickAvatarForAgent,
} from "../pixel/palettes";
import type { AgentState, TooltipPayload, UiPreferences } from "../types";

const DEFAULT_PREFS: UiPreferences = {
  avatarStyleMode: "mixed",
  dockLayoutMode: "grid3",
  autoHideWhenEmpty: false,
  rerollNonce: 0,
  platform: "macos",
};

function stateDisplayName(state: AgentState): string {
  switch (state) {
    case "working":
      return "運作中 (Working)";
    case "waiting":
      return "等待中 (Waiting)";
    case "idle":
      return "閒置中 (Idle)";
  }
}

function statusBadgeColor(state: AgentState, isIdleUnread: boolean): string {
  if (isIdleUnread) return "#FF576B";
  switch (state) {
    case "working":
      return "#38D980";
    case "waiting":
      return "#FFC738";
    case "idle":
      return "#9EB3D6";
  }
}

export function TooltipView() {
  const [payload, setPayload] = useState<TooltipPayload | null>(null);
  const [prefs, setPrefs] = useState<UiPreferences>(DEFAULT_PREFS);

  useEffect(() => {
    if (!isTauriRuntime()) return;

    getTooltipData().then(setPayload).catch(() => {});
    getUiPreferences().then(setPrefs).catch(() => {});

    let unlistenTooltip: (() => void) | undefined;
    let unlistenPrefs: (() => void) | undefined;
    let unlistenAgents: (() => void) | undefined;

    onTooltipUpdated((next) => setPayload(next)).then((fn) => {
      unlistenTooltip = fn;
    });
    onUiPreferencesChanged((next) => setPrefs(next)).then((fn) => {
      unlistenPrefs = fn;
    });
    onAgentsUpdated((list) => {
      setPayload((prev) => {
        if (!prev) return null;
        const fresh = list.find((a) => a.pid === prev.agent.pid);
        return fresh ? { ...prev, agent: fresh } : prev;
      });
    }).then((fn) => {
      unlistenAgents = fn;
    });

    return () => {
      unlistenTooltip?.();
      unlistenPrefs?.();
      unlistenAgents?.();
    };
  }, []);

  if (!payload) {
    return <div className="tooltip-shell" />;
  }

  const { agent, abbreviatedCwd, placement } = payload;
  const isIdleUnread = agent.state === "idle" && agent.hasUnread;
  const badgeColor = statusBadgeColor(agent.state, isIdleUnread);
  const statusTitle = isIdleUnread ? "有未讀訊息（閒置中）" : stateDisplayName(agent.state);
  const themeColors = AGENT_THEMES[agent.theme] ?? AGENT_THEMES.generic;
  const avatar = pickAvatarForAgent(
    agent.id,
    prefs.avatarStyleMode,
    prefs.rerollNonce,
    prefs.avatarOverrides
  );
  const avatarSummary = formatAvatarSummary(avatar);
  const hintText = isIdleUnread ? "點擊閱讀回覆 · 右鍵已讀" : "點擊對話 · 右鍵選單";
  const hintColor = isIdleUnread ? badgeColor : hexAlpha(themeColors.accentColor, 0.88);

  return (
    <div className={`tooltip-shell ${placement === "below" ? "place-below" : "place-above"}`}>
      <div
        className="tooltip-card"
        style={{ borderColor: hexAlpha(themeColors.accentColor, 0.45) }}
      >
        {/* Header: CLI display name + PID */}
        <div className="tooltip-header">
          <span
            className="tooltip-cli-dot"
            style={{ backgroundColor: themeColors.bodyPrimary }}
          />
          <span className="tooltip-cli-name">{agent.cliDisplayName}</span>
          <span className="tooltip-pid">PID {agent.pid}</span>
        </div>

        <div className="tooltip-divider" />

        {/* Project */}
        <div className="tooltip-row">
          <span className="tooltip-key">專案</span>
          <span className="tooltip-project">{agent.projectLabel}</span>
        </div>

        {/* Abbreviated cwd */}
        {abbreviatedCwd ? (
          <div className="tooltip-cwd">{abbreviatedCwd}</div>
        ) : null}

        {/* Status */}
        <div className="tooltip-row">
          <span className="tooltip-key">狀態</span>
          <span className="tooltip-status-val" style={{ color: badgeColor }}>
            <span className="tooltip-status-dot" style={{ backgroundColor: badgeColor }} />
            <span>{statusTitle}</span>
          </span>
        </div>

        {/* Detail · source */}
        <div className="tooltip-detail">
          {agent.statusDetail} · {agent.statusSource}
        </div>

        {/* Footer: Avatar summary + interaction hint */}
        <div className="tooltip-footer">
          <span className="tooltip-avatar-label">{avatarSummary}</span>
          <span className="tooltip-hint" style={{ color: hintColor }}>
            {hintText}
          </span>
        </div>
      </div>
    </div>
  );
}
