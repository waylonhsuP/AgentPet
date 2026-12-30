import { useEffect, useState } from "react";
import { DockView } from "./views/DockView";
import { ChatView } from "./views/ChatView";
import { NewAgentView } from "./views/NewAgentView";
import { TooltipView } from "./views/TooltipView";

function parseRoute(
  hash: string
): { view: "dock" | "chat" | "new-agent" | "tooltip"; pid?: number } {
  const cleaned = hash.replace(/^#/, "");
  if (cleaned.startsWith("/chat")) {
    const query = cleaned.includes("?") ? cleaned.split("?")[1] : "";
    const params = new URLSearchParams(query);
    const pidRaw = params.get("pid");
    const pid = pidRaw ? Number(pidRaw) : undefined;
    return { view: "chat", pid: Number.isFinite(pid) ? pid : undefined };
  }
  if (cleaned.startsWith("/new-agent")) {
    return { view: "new-agent" };
  }
  if (cleaned.startsWith("/tooltip")) {
    return { view: "tooltip" };
  }
  return { view: "dock" };
}

export function App() {
  const [route, setRoute] = useState(() => parseRoute(window.location.hash));

  useEffect(() => {
    const onHash = () => setRoute(parseRoute(window.location.hash));
    window.addEventListener("hashchange", onHash);
    return () => window.removeEventListener("hashchange", onHash);
  }, []);

  if (route.view === "chat") {
    return <ChatView initialPid={route.pid ?? null} />;
  }
  if (route.view === "new-agent") {
    return <NewAgentView />;
  }
  if (route.view === "tooltip") {
    return <TooltipView />;
  }
  return <DockView />;
}
