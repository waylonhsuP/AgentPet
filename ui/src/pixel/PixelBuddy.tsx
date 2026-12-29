import { useEffect, useRef } from "react";
import type { AgentState, AgentThemeId, PetAvatar } from "../types";
import { renderPixelBuddyFrame } from "./pixelRenderer";

interface PixelBuddyProps {
  theme: AgentThemeId;
  avatar: PetAvatar;
  state: AgentState;
  hasUnread?: boolean;
  seed: number;
  size?: number;
}

export function PixelBuddy({
  theme,
  avatar,
  state,
  hasUnread = false,
  seed,
  size = 64,
}: PixelBuddyProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    let rafId = 0;
    let lastDraw = 0;
    const intervalMs = 1000 / 12;

    const frame = (now: number) => {
      if (now - lastDraw >= intervalMs) {
        lastDraw = now;
        const t = now / 1000 + (seed % 7) * 0.37;
        const swayX = renderPixelBuddyFrame(ctx, size, size, {
          theme,
          avatar,
          state,
          hasUnread,
          t,
        });
        canvas.style.transform = swayX !== 0 ? `translateX(${swayX.toFixed(1)}px)` : "";
      }
      rafId = requestAnimationFrame(frame);
    };

    rafId = requestAnimationFrame(frame);
    return () => cancelAnimationFrame(rafId);
  }, [theme, avatar, state, hasUnread, seed, size]);

  return (
    <canvas
      ref={canvasRef}
      width={size}
      height={size}
      className="pixel-canvas"
      style={{ width: size, height: size }}
    />
  );
}
