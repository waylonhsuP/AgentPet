# AgentPet

**macOS 桌面 AI Agent 監控小夥伴與多 Agent 協作控制面（Control Plane）**（Swift 5.9 + SwiftUI + Swift Package Manager，零第三方依賴）。

AgentPet 會在 macOS 桌面上以無邊框置頂的像素小夥伴呈現目前執行中的所有 CLI Agent（`claude` / `codex` / `agy`），支援迷你對話視窗即時串流互動、外部終端快速送字與快捷鍵、權限模式切換與原生審核卡片；同時內建 **本機控制 API（`AgentControlService`）** 與 **純 Swift MCP Server（`AgentPetMCP`）**，讓任一「主管 Agent（Manager）」動態啟動、派工、監控與回收多隻結構化 Worker Agent，並在需要授權或提問時交由使用者從桌面 UI 親自確認。

---

## 架構總覽（雙軌協定架構）

```text
軌道 A：外部終端監控＋薄版輸入注入（tmux / iTerm2 / Terminal.app / IDE 終端）
  ├── Claude Code / Antigravity HTTP Hooks ──▶ POST /hooks/claude, /hooks/agy
  │     └── HookSessionRegistry（原子綁定 session_id & transcript_path）
  ├── 對話紀錄即時同步（ChatTranscriptReader）＋一鍵跳轉回原終端或 IDE 視窗
  ├── 薄版輸入注入（TerminalInputInjector，無 VT100／無畫面抓取）
  │     ├── 偵測到 tmux / iTerm2 / Terminal.app ──▶ 輕量輸入框＋快捷鍵（Enter / y / n / Esc / Ctrl+C）
  │     └── 其他終端（唯讀）──▶ 一鍵「跳轉原終端」或「切換為歷史接續」
  └── 「+ 新增 Agent」保留另開外部 Terminal.app 入口（供首次 /login、/mcp 設定）

軌道 B：AgentPet 結構化協定 Workers（GUI 啟動 & MCP 調度）
  Manager Agent (Claude Code / Codex CLI / agy)
        │  MCP stdio (JSON-RPC 2.0)
        ▼
  AgentPetMCP  (純 Swift 零依賴，自動讀取 control.token)
        │  HTTP http://127.0.0.1:17890/agents*
        │  Authorization: Bearer <token>
        │  X-AgentPet-Caller-PID: <mcp-pid>
        ▼
  AgentPet (LocalHookServer + AgentControlService)
    ├── StructuredWorkerRegistry ──▶ Worker 1..6（每主管獨立配額，GUI 手動無上限）
    │     ├── ClaudeStreamJSONTransport (claude -p --input-format/output-format stream-json)
    │     ├── CodexAppServerTransport   (codex app-server JSON-RPC 2.0)
    │     └── AgyACPTransport           (agy acp JSON-RPC 2.0)
    └── 桌面浮動小人 UI ──▶ 原生 Allow/Deny 核准卡片（FIFO 平行佇列）/ 權限模式切換 / 即時串流對話 / 可折疊工具卡片 / 歷史接續
```

---

## 核心特色

### 1. 雙軌整合：結構化協定 Workers ＋ 外部終端薄版注入
- **受管 Workers（結構化協定直連）**：透過 `AgentWorkerTransport` 統一抽象直連 `claude -p stream-json`、`codex app-server` 與 `agy acp`，對話紀錄與串流輸出直接來自記憶體內狀態，避免同 repo `.jsonl` 串台與終端畫面誤判。
- **外部終端（Hooks + 進程掃描 + 薄版注入）**：
  - 接收 Claude Code（`POST /hooks/claude`）與 Antigravity（`POST /hooks/agy`）HTTP Hook，`SessionStart`（`startup`/`resume`/`clear`/`compact`/`fork`）時原子更新 `session_id` 與 `transcript_path`；未安裝 Hook 時自動降級為 log 掃描。
  - 透過精簡版 `TerminalInputInjector` 偵測 `tmux` → `iTerm2` → `Terminal.app` 通道（刻意不含 VT100 模擬或畫面抓取）：
    - 有可用通道時，聊天視窗底部提供輕量輸入框（`Enter` 送進原終端）與快捷鍵列（`Enter`、`y`、`n`、`Esc`、`Ctrl+C`；Terminal.app 會自動停用不支援的 `Esc`／`Ctrl+C`）。
    - 偵測不到通道時維持唯讀檢視，並提供「跳轉原終端」與「切換為歷史接續」（不中斷原終端，另開結構化小人接續對話）。

### 2. 權限模式與 Human-in-the-Loop 安全護欄
- **GUI 手動啟動的結構化 Worker** 可在新增面板與對話框頂部即時切換權限模式：

  | 模式 | 支援 Provider | 說明 |
  | --- | --- | --- |
  | `ask`（預設詢問） | Claude / Codex / Agy | 每次執行工具或改檔前皆需人工確認（預設最安全） |
  | `acceptEdits`（自動編輯） | Claude / Codex / Agy | 自動同意非破壞性檔案編輯工具白名單，執行指令或刪除類工具仍需確認 |
  | `auto`（Auto 模式） | **僅 Claude Code** | 對應 `--permission-mode auto`，由 Claude 自行評估風險並攔截危險操作 |
  | `bypassAll`（全部自動同意） | Claude / Codex / Agy | 自動同意所有工具與指令（仍保留人工問答） |

- **MCP 主管派出的 Worker 一律鎖定 `.ask`**：主管不得自動核准或提權；Worker 觸發權限請求（Claude `control_request`、Codex `requestApproval`、Agy `session/request_permission`）時，由 `wait_for_agents` 回報 `waiting_approval`，交由使用者在桌面迷你對話框的 **FIFO 平行核准卡片** 親自點選「允許 / 拒絕」。
- **每主管獨立配額與歸屬隔離**：依 `X-AgentPet-Caller-PID` 沿行程祖先鏈解析主管 PID，**每位主管上限 6 隻同時存活的 Worker**；GUI 手動開啟的 Agent（`ownerPid == nil`）**無上限**且不計入配額。`stop_agent` 僅允許停止自己派出的 Worker（跨主管／手動／外部終端回 `403`），並透過 `ProcessTreeTerminator` 回收整棵子孫行程樹。
- **本機權杖保護**：AgentPet 啟動時自動產生隨機 32-byte hex Bearer Token 並以 `0600` 權限寫入 `~/.config/agentpet/control.token`，結束時自動清理。

### 3. 桌面小夥伴與迷你對話體驗
- **無邊框置頂浮動 Dock**：`nonactivatingPanel` 不搶焦點、跨所有 macOS Desktop Space 與全螢幕顯示；支援九宮格 3 欄 / 寬網格 4 欄 / 單排橫列、拖曳記憶位置、無 Agent 時自動隱藏、完成回合自動紅點未讀提醒，以及懸浮玻璃 Tooltip 卡片。
- **純 Swift 像素角色**：50 種 Minecraft 隨機臉孔（5 膚色 × 10 髮型）＋ 15 位動漫角色（五條悟、魯夫、炭治郎、禰豆子、鳴人、初音未來、芙莉蓮、安妮亞、孫悟空、皮卡丘、喬巴、波奇塔、吉伊卡哇、小八貓、烏薩奇），支援全域與單隻換臉或指定角色。
- **迷你對話視窗**：支援即時 Markdown 串流、可折疊工具卡片、右下角拖曳縮放（雙擊恢復預設大小）、模型切換、原生歷史對話搜尋與接續（`/resume`、`/resume <id>` 或頂部「歷史」面板），並內建 `SlashCommandGuard`（`/model`、`/resume` 自動導向原生 UI，`/usage`、`/config`、`/mcp` 等全螢幕 TUI 指令自動安全攔截）。
- **右鍵選單與 IDE 整合**：快速標記已讀、聚焦原終端／IDE 視窗、自動偵測並記憶偏好 IDE 開啟專案、切換模型、換臉／指定動漫角色、優雅關閉或 `SIGKILL` 強制結束。

---

## 快速開始

系統需求：**macOS 13 (Ventura) 以上** ＋ Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/waylonhsuP/AgentPet.git
cd AgentPet

# 編譯 AgentPet 與 AgentPetMCP（Debug）
swift build

# 啟動桌面版 AgentPet（因專案含多個執行檔，請指定目標名稱）
swift run AgentPet

# 執行單元測試（含模擬子行程的 stream-json / app-server / acp 整合測試）
swift test

# 對本機已安裝的 claude / codex / agy 執行端對端煙霧測試（需先啟動 AgentPet）
./Scripts/smoke-test-transports.sh
```

> 建議日常使用 Release 版本（較省電，並同時產出 `AgentPet` 與 `AgentPetMCP`）：
> ```bash
> swift build -c release
> .build/release/AgentPet
> ```

---

## 設定與使用 `AgentPetMCP`

### 1. 註冊到 Claude Code 或 Codex CLI

先以 `swift build -c release` 編譯完成後，將 `.build/release/AgentPetMCP` 加入你的主管 Agent：

- **Claude Code**：
  ```bash
  claude mcp add agentpet -- /path/to/AgentPet/.build/release/AgentPetMCP
  ```

- **Codex CLI**（`~/.codex/config.toml`）：
  ```toml
  [mcp_servers.agentpet]
  command = "/path/to/AgentPet/.build/release/AgentPetMCP"
  ```

- **選用環境變數**：
  - `AGENTPET_HTTP_PORT`：指定本機控制埠（預設 `17890`）
  - `AGENTPET_CONTROL_TOKEN_PATH`：自訂權杖檔案路徑（預設 `~/.config/agentpet/control.token`）

### 2. （選用）設定 Claude Code HTTP Hooks 精確追蹤外部終端

若希望外部終端開啟的 Claude Code 在 `/resume`、`Notification`、`Stop` 時即時回報精確 `session_id` 與 `transcript_path`，可在 `~/.claude/settings.json` 加入 HTTP Hook：

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "http", "url": "http://127.0.0.1:17890/hooks/claude" }] }],
    "Notification": [{ "hooks": [{ "type": "http", "url": "http://127.0.0.1:17890/hooks/claude" }] }],
    "Stop": [{ "hooks": [{ "type": "http", "url": "http://127.0.0.1:17890/hooks/claude" }] }]
  }
}
```

### 3. 主管調度示範

先啟動桌面版 `AgentPet`（會自動產生 `~/.config/agentpet/control.token`），接著即可在主管 Agent 中直接指派多隻 Worker：

> 「請透過 `agentpet` MCP 開一隻 `codex` Worker 負責補齊單元測試、開一隻 `claude` Worker 負責重構 API，用 `wait_for_agents` 等它們完成後整理重點；若有權限確認停住就通知我，全部完成後用 `stop_agent` 回收。」

### 4. MCP Tools 一覽

| Tool | 參數 | 說明 |
| --- | --- | --- |
| `list_agents` | 無 | 列出所有偵測到的 Agent（含 `pid`、`providerId`、`cwd`、`state`、`transportMode`、`isWaitingApproval`、`ownerPid`、`lastActivity`） |
| `spawn_agent` | `providerId`, `directoryPath`, `model?`, `initialPrompt?` | 以結構化協定啟動新 Worker（每主管上限 6 隻，超過回 `429`）；若遇權限確認則回報 `waiting_approval` |
| `send_to_agent` | `pid`, `text` | 送出文字指令給目標受管 Worker（禁止自送，外部終端或 `waiting_approval` 時回 `409`） |
| `read_agent_output` | `pid`, `limit?`, `includeScreen?` | 讀取最近結構化對話紀錄與待核准資訊（受管 Worker 直接從記憶體快取讀取，零 `.jsonl` 串台） |
| `wait_for_agents` | `pids`, `timeoutSeconds?`, `mode?` | 在 AgentPet 端以 0.5 秒間隔輪詢等待 `any` 或 `all` 目標達成 `completed` / `waiting_approval` / `exited`（5～300 秒） |
| `stop_agent` | `pid`, `force?` | 終止**自己派出的**結構化 Worker 並清理整棵子行程樹；跨主管、手動開啟或外部終端 session 回傳 `403` |

---

## 本機 HTTP 控制 API 與 Hook 介面

所有 `/agents*` 端點皆須攜帶 `Authorization: Bearer <token>`（從 `~/.config/agentpet/control.token` 讀取）；`/health`、`/event`、`/hooks/claude`、`/hooks/agy` 與 Unix Socket `/tmp/agentpet.sock` 維持免權杖存取。

| Method & Path | 驗證 | 用途 |
| --- | --- | --- |
| `GET /health` | 無 | 健康檢查 |
| `POST /event` | 無 | 即時覆寫 Agent 狀態（通用 Hook 通知） |
| `POST /hooks/claude` | 無 | 接收 Claude Code 官方 HTTP Hook（`SessionStart` / `Notification` / `Stop` 等） |
| `POST /hooks/agy` | 無 | 接收 Antigravity `hooks.json` HTTP Hook |
| `GET /agents` | Bearer | 取得所有 Agent 狀態、`ownerPid` 與 `transportMode` |
| `POST /agents/spawn` | Bearer | 啟動新結構化 Worker（支援選用 `model`、`initialPrompt`、`resumeSessionId`） |
| `POST /agents/{pid}/send` | Bearer | 送出指令至受管 Worker |
| `GET /agents/{pid}/output` | Bearer | 讀取對話紀錄與待核准狀態 |
| `POST /agents/wait` / `POST /agents/{pid}/wait` | Bearer | 等待單一或多隻目標進入終止狀態 |
| `DELETE /agents/{pid}` | Bearer | 停止自己擁有的 Worker 並回收整棵行程樹 |

```bash
# 健康檢查（免 token）
curl http://127.0.0.1:17890/health

# 查詢目前所有 Agent（需 Bearer token）
TOKEN=$(cat ~/.config/agentpet/control.token)
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:17890/agents

# Hook 即時事件測試
curl -X POST http://127.0.0.1:17890/event \
  -H 'Content-Type: application/json' \
  -d '{"pid":10001,"state":"waiting","detail":"Hook 測試：等待確認","ttlSeconds":20}'
```

---

## 專案結構

```text
Sources/
├── AgentPetCore/
│   ├── Transport/   # NDJSONSubprocess, StdioJSONRPCClient, Claude/Codex/Agy Transports, StructuredWorkerRegistry
│   ├── Control/     # AgentControlService, AgentControlDTOs, ControlTokenStore
│   ├── Hooks/       # LocalHookServer (HTTP + Unix Socket), HookSessionRegistry
│   ├── Chat/        # AgentChatRunner, ChatTranscriptReader, SessionHistoryCatalog, TerminalInputInjector (薄版注入)
│   ├── Detection/   # AgentMonitor, ProcessScanner, ProcessTreeResolver, Claude/Codex/Agy Providers, UnreadStateTracker
│   ├── Launch/      # AgentLauncher (另開外部 Terminal.app 與各 Provider 權限旗標)
│   └── Models/      # AgentModels, AgentModelCatalog, AnimeCharacter, MinecraftAvatar
├── AgentPetApp/     # macOS SwiftUI / AppKit 桌面浮動窗、選單列、對話視窗、像素渲染器與 IDE 聚焦
└── AgentPetMCP/     # 零依賴純 Swift MCP stdio Server
Tests/
└── AgentPetCoreTests/
    ├── TransportTests.swift
    ├── ControlServiceTests.swift
    ├── HookSessionRegistryTests.swift
    ├── DetectionTests.swift
    └── ChatTests.swift
```

---

## 擴充其他 CLI Agent

在 `Sources/AgentPetCore/Detection/` 實作 `AgentProvider` 並加入 `AgentRegistry.defaultProviders`，以及在 `Sources/AgentPetCore/Transport/` 實作 `AgentWorkerTransport` 並註冊於 `StructuredWorkerRegistry.defaultTransportFactory`。
