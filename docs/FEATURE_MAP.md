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

- **雙入口模式（`LauncherMode`：`.pet` 預設 / `.messenger`，即時切換且共用同一個聊天室視窗）**：
  - 狀態持久化於 `UserDefaults`（`agentpet.launcherMode`）；切換時僅顯示／隱藏對應入口視窗，不中斷進行中的 Agent session 或已開啟的聊天室。
  - 支援從 Menu Bar「啟動模式」、角色卡片右鍵選單、桌寵底部快速按鈕與 Messenger 頂部列即時互切。
- **浮動桌寵 Dock 視窗（`.pet`：`FloatingPanel.swift`、`AgentDockView.swift`、`AgentBuddyCard.swift`）**：
  - 無邊框透明置頂 `FloatingGlassPanel`（`.nonactivatingPanel`，跨所有 Desktop Space 與全螢幕）。
  - 拖曳移動並持久化座標（`UserDefaults`）；支援 3 欄九宮格 / 4 欄寬網格 / 單排橫列排列（`DockLayoutMode`）。
  - 滑鼠移入顯示無焦點玻璃懸浮卡片（`TooltipPanel.swift` / `AgentTooltipView.swift`）；左鍵點擊切換共用迷你對話框；底部附 `+ 新增 Agent`、通知 Icon 與切換 Messenger 按鈕。
- **通訊軟體入口視窗（`.messenger`：`MessengerPanel.swift`、`MessengerLauncherView.swift`、`LauncherMode.swift`）**：
  - 兩種持久化寬度（`MessengerLayout`，預設 `compactRail`）：
    - **`compactRail`（預設，約 `68pt`）**：上下一直線單欄圓形頭像列，含右下角迷你狀態圓點、右上角未讀／權限膠囊徽章、hover Tooltip、頂部拖曳把手＋通知 Icon＋一鍵展開清單＋切回桌寵。
    - **`expandedList`（約 `308pt`）**：Telegram Desktop 側欄聯絡人清單，含搜尋列、粗體專案名＋CLI 標籤＋活動時間、單行訊息預覽＋Telegram 膠囊徽章與收合按鈕。
  - 排序與視窗行為（`MessengerAggregator`、`MessengerPanelGeometry`）：待權限確認／錯誤置頂，其餘依最新活動時間由新到舊；支援拖曳移動（限制在螢幕可視範圍內並記憶位置）與上／下邊緣拖拉調整高度（`220–820pt`，記憶高度；展開／收合寬度時貼齊原螢幕側邊不亂飄）。
- **通知 Icon（`NotificationIconButton.swift` + `StatusBarController.swift` + `MessengerAggregator.summarizeNotifications`）**：
  - 使用原生 SF Symbols（`bell` / `bell.badge.fill`），同步顯示於 Messenger 頂部列、桌寵 Dock 與 Menu Bar。
  - 狀態分級：無待辦（靜態無紅點）／一般未讀（主題色數字膠囊）／權限確認或錯誤（醒目紅／橘色高優先徽章）。
  - 點擊行為：有待辦時依「等待權限確認 > 錯誤 > 最新未讀」優先序直接開啟並聚焦該 Agent 的共用聊天室視窗；無待辦時聚焦目前入口視窗。
- **角色卡片右鍵選單（`AgentBuddyCard.swift`）**：
  - 標記為已讀、聚焦所屬視窗（Terminal / IDE）、用 IDE 開啟／選擇指定 IDE／選擇其他應用程式（記憶 `IDEService.preferredBundleId`）、切換 Model（預設清單＋自訂 Model ID）、隨機換一張臉、指定 15 位動漫角色、切換為通訊模式（Messenger）、關閉進程（`SIGTERM`）與強制結束（`SIGKILL`）。
- **共用迷你對話視窗（`ChatPanel.swift`、`AgentChatView.swift`、`Views/Chat/`）**：
  - 結構化 Worker：即時串流 Markdown、可折疊工具卡片、FIFO 平行核准／結構化選項卡片（`StructuredApprovalCard`：允許／拒絕、原生多選按鈕、非互動提示與一鍵忽略）、非阻塞輸入框、頂部 Model 切換選單、權限模式即時切換（MCP Worker 顯示鎖定徽章）、`SlashCommandGuard` 攔截全螢幕 TUI 指令（`/resume` 引導至 `+ 新增 Agent` 面板）。
  - 外部終端：有注入通道時顯示輕量輸入框＋快捷鍵列＋「跳轉原終端」；無通道時顯示唯讀監控列＋「跳轉原終端」。
  - 支援右下角 `ChatResizeGrip` 拖曳調整大小、雙擊恢復預設尺寸、`Esc` / `⌘W` 關閉，以及 `⌘C/V/X/A/Z` 編輯快捷鍵（`AppDelegate.swift`）。
- **新增 Agent 面板（`NewAgentPanel.swift`、`NewAgentView.swift`）**：
  - 選擇 Provider（自動偵測 CLI 是否安裝，未安裝時提供一鍵複製安裝指令）、Model、專案資料夾（最近資料夾＋系統選擇器）、**統一的歷史對話接續清單**（已被其他執行中 Worker 佔用的 session 標示「執行中」並禁止重複選取啟動）、權限模式（記住預設值）；主按鈕以結構化協定啟動並自動開聊天視窗，次按鈕另開外部 `Terminal.app`。
- **選單列圖示（`StatusBarController.swift`）**：
  - 同步通知 Icon 狀態與待辦計數、快速處理待辦通知項目、啟動模式切換（Pet / Messenger）、通訊列寬度切換（圓形頭像列 / 展開聯絡人清單）、新增 Agent（`⌘N`）、顯示／隱藏入口視窗、無 Agent 時自動隱藏、全部標記已讀、角色風格、桌寵排列方式、隨機換臉、重置視窗位置、結束 AgentPet（`⌘Q`；若有存活結構化 Worker 彈出確認視窗，結束時清理 Worker 與 token 檔）。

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
