# AgentPet Feature Map

本文件根據現行 `Sources/` 實際程式碼整理，用於快速確認現有功能範圍與 `/verify-agentpet` 驗收對照。

---

## 1. 角色系統與狀態機

### 角色外觀（`Sources/AgentPetCore/Models/`、`Sources/AgentPetApp/Views/PixelArtRenderer.swift`、`AnimePixelRenderer.swift`）
- **15 位動漫角色（`AnimeCharacter`）**：
  - `gojo`（五條悟 / 咒術迴戰）、`luffy`（魯夫 / 海賊王）、`tanjiro`（炭治郎 / 鬼滅之刃）、`nezuko`（禰豆子 / 鬼滅之刃）、`naruto`（鳴人 / 火影忍者）
  - `miku`（初音未來 / Vocaloid）、`frieren`（芙莉蓮 / 葬送的芙莉蓮）、`anya`（安妮亞 / 間諜家家酒）、`goku`（孫悟空 / 七龍珠）、`pikachu`（皮卡丘 / 寶可夢）
  - `chopper`（喬巴 / 海賊王）、`pochita`（波奇塔 / 鏈鋸人）、`chiikawa`（吉伊卡哇 / 32×32 細點陣）、`hachiware`（小八貓 / 32×32 細點陣）、`usagi`（烏薩奇 / 32×32 細點陣）
- **50 種 Minecraft 像素臉（`MinecraftAvatar`）**：5 種膚色（`porcelain` / `classic` / `honey` / `bronze` / `cocoa`）× 10 種髮型（`classicSteve` / `sideSwept` / `spikyPunk` / `bobCut` / `twinTails` / `fluffyCurly` / `longStraight` / `headbandSport` / `curtainMiddle` / `mintCrest`）。
- **角色風格模式（`AvatarStyleMode`）**：`mixed`（混合 55% 動漫 / 45% Minecraft）、`animeOnly`、`minecraftOnly`。
- **主題配色（`AgentTheme`）**：`claude`、`codex`、`agy`、`generic`。

### 狀態機與事件（`AgentModels.swift`、`AgentWorkerTransport.swift`、`UnreadStateTracker.swift`）
- **Agent 顯示狀態（`AgentState`）**：
  - `working`（運作中）：綠點、彈跳與作業動畫
  - `waiting`（等待中）：黃點、問號／待確認狀態
  - `idle`（閒置中）：藍灰點、睡眠 Zzz；若自 `working` 轉為 `idle` 且未開啟對話框，由 `UnreadStateTracker` 標記 `hasUnread`（紅點提醒）
- **結構化 Worker 事件（`WorkerEvent`）**：`sessionReady`、`stateChanged`、`assistantDelta`、`assistantMessage`、`toolActivity`、`approvalRequired`、`turnCompleted`、`exited`。
- **權限模式（`AgentPermissionMode`）**：
  - `ask`（預設詢問）、`acceptEdits`（僅自動放行非破壞性檔案編輯白名單）、`auto`（**僅 Claude Code**，`--permission-mode auto`）、`bypassAll`（全部自動同意）。
  - MCP 主管派出的 Worker（`ownerPid != nil`）強制鎖定 `.ask`（Human-in-the-Loop）。

---

## 2. Agent 來源、協定、Hooks 與 MCP 事件流

### 支援的 Provider（`Sources/AgentPetCore/Detection/` & `Transport/`）
- **Claude Code (`claude`)**：外部進程偵測（`ClaudeAgentProvider`）＋ 結構化協定 `ClaudeStreamJSONTransport`（`claude -p --input-format stream-json --output-format stream-json --permission-prompt-tool stdio`）。
- **Codex CLI (`codex`)**：外部進程偵測（`CodexAgentProvider`）＋ 結構化協定 `CodexAppServerTransport`（`codex app-server` JSON-RPC 2.0）。
- **Antigravity (`agy`)**：外部進程偵測（`AgyAgentProvider`）＋ 結構化協定 `AgyACPTransport`（`agy acp` JSON-RPC 2.0）。
- 共用底層：`NDJSONSubprocess`（4MB stdout buffer 上限、exit 前 tail drain、`F_SETNOSIGPIPE`、行程樹回收）與 `StdioJSONRPCClient`（支援 Task cancellation 清理）。

### Local IPC / Hooks / HTTP Control Plane（`LocalHookServer` + `AgentControlService`）
- **Unix Domain Socket**：`/tmp/agentpet.sock`（免權杖，接收通用 Hook JSON）。
- **本機 HTTP Server**：`127.0.0.1:17890`（可由 `AGENTPET_HTTP_PORT` 覆寫）。
  - 免權杖端點：`GET /health`、`POST /event`、`POST /hooks/claude`、`POST /hooks/agy`（寫入 `HookSessionRegistry` 原子綁定 `session_id` 與 `transcript_path`，並驅動 `AgentMonitor.applyHookEvent`）。
  - Bearer Token 保護端點（權杖寫於 `~/.config/agentpet/control.token`，權限 `0600`）：
    - `GET /agents`、`POST /agents/spawn`（每主管上限 6 隻 Worker，GUI 手動無上限）、`POST /agents/{pid}/send`、`GET /agents/{pid}/output`、`POST /agents/wait` / `POST /agents/{pid}/wait`、`DELETE /agents/{pid}`（跨主管／手動／外部終端回 `403`）。
- **MCP Server（`Sources/AgentPetMCP/main.swift`）**：純 Swift stdio JSON-RPC 2.0，提供 6 個工具：`list_agents`、`spawn_agent`、`send_to_agent`、`read_agent_output`、`wait_for_agents`、`stop_agent`（透過 `X-AgentPet-Caller-PID` 追蹤主管歸屬）。

### 外部終端薄版輸入注入（`Sources/AgentPetCore/Chat/TerminalInputInjector.swift`）
- 偵測外部終端通道：`tmux` → `iTerm2` → `Terminal.app` → `unavailable`（無 VT100／無畫面抓取）。
- 支援單行送字（`sendText`）與快捷鍵（`enter` / `yes` / `no` / `escape` / `ctrlC`；`Terminal.app` 停用不支援的 `Esc` / `Ctrl+C`）。

---

## 3. 視窗行為與使用者互動入口（`Sources/AgentPetApp/`）

- **浮動 Dock 視窗（`FloatingPanel.swift`、`AgentDockView.swift`、`AgentBuddyCard.swift`）**：
  - 無邊框透明置頂 `FloatingGlassPanel`（`.nonactivatingPanel`，跨所有 Desktop Space 與全螢幕）。
  - 拖曳移動並持久化座標（`UserDefaults`）；支援 3 欄九宮格 / 4 欄寬網格 / 單排橫列排列（`DockLayoutMode`）。
  - 滑鼠移入顯示無焦點玻璃懸浮卡片（`TooltipPanel.swift` / `AgentTooltipView.swift`）；左鍵點擊切換迷你對話框；空白處或 `+` 按鈕開啟新增 Agent 面板。
- **角色卡片右鍵選單（`AgentBuddyCard.swift`）**：
  - 標記為已讀、聚焦所屬視窗（Terminal / IDE）、用 IDE 開啟／選擇指定 IDE／選擇其他應用程式（記憶 `IDEService.preferredBundleId`）、切換 Model（預設清單＋自訂 Model ID）、隨機換一張臉、指定 15 位動漫角色、關閉進程（`SIGTERM`）與強制結束（`SIGKILL`）。
- **迷你對話視窗（`ChatPanel.swift`、`AgentChatView.swift`、`Views/Chat/`）**：
  - 結構化 Worker：即時串流 Markdown、可折疊工具卡片、FIFO 平行核准卡片（`StructuredApprovalCard`：允許 / 拒絕或非互動受阻關閉）、頂部 Model 切換選單、權限模式即時切換（MCP Worker 顯示鎖定徽章）、歷史對話搜尋與接續（`/resume` 或頂部「歷史」面板）、`SlashCommandGuard` 攔截全螢幕 TUI 指令。
  - 外部終端：有注入通道時顯示輕量輸入框＋快捷鍵列＋「跳轉原終端」；無通道時顯示唯讀監控列＋「跳轉原終端」＋「切換為歷史接續」。
  - 支援右下角 `ChatResizeGrip` 拖曳調整大小、雙擊恢復預設尺寸、`Esc` / `⌘W` 關閉，以及 `⌘C/V/X/A/Z` 編輯快捷鍵（`AppDelegate.swift`）。
- **新增 Agent 面板（`NewAgentPanel.swift`、`NewAgentView.swift`）**：
  - 選擇 Provider（自動偵測 CLI 是否安裝，未安裝時提供一鍵複製安裝指令）、Model、專案資料夾（最近資料夾＋系統選擇器）、歷史對話接續、權限模式（記住預設值）；主按鈕以結構化協定啟動並自動開聊天視窗，次按鈕另開外部 `Terminal.app`。
- **選單列圖示（`StatusBarController.swift`）**：
  - 即時顯示總數與狀態統計（⚡/❓/📩/💤）、新增 Agent（`⌘N`）、顯示／隱藏浮動視窗、無 Agent 時自動隱藏、全部標記已讀、角色風格、排列方式、隨機換臉、重置視窗位置、結束 AgentPet（`⌘Q`；若有存活結構化 Worker 彈出確認視窗，結束時清理 Worker 與 token 檔）。

---

## 4. 本機建置、啟動與測試指令

```bash
# Debug 編譯（AgentPet + AgentPetMCP）
swift build

# Release 編譯
swift build -c release

# 啟動桌面版 AgentPet
swift run AgentPet
# 或 Release 執行檔
.build/release/AgentPet

# 執行全部核心與協定單元測試
swift test

# 僅執行 AgentPetCoreTests
swift test --filter AgentPetCoreTests

# 本機端對端 Transport 煙霧測試（需先啟動 AgentPet）
./scripts/smoke-test-transports.sh
```
