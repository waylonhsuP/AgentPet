# AgentPet

**macOS 桌面 AI Agent 監控小夥伴與多 Agent 協作控制面（Control Plane）**（Swift + SwiftUI + Swift Package Manager）。

除了無邊框置頂的桌面像素小夥伴與即時迷你對話視窗外，內建 **本機控制 API（`AgentControlService`）** 與 **零依賴純 Swift MCP Server（`AgentPetMCP`）**，讓任一「主管 Agent（Manager）」可以動態啟動、派工、監控與回收多隻背景 Worker Agent（支援 `claude` / `codex` / `agy` 混編），並在遇到權限確認或提問時交由使用者從桌面小人 UI 親自審核。

---

## 架構總覽（雙軌協定架構）

```text
軌道 A：使用者手動互動終端 (iTerm2 / Terminal / tmux)
  └── Claude Code / Antigravity HTTP Hooks ──▶ POST /hooks/claude, /hooks/agy
      └── HookSessionRegistry（原子綁定 session_id & transcript_path，無需猜檔）

軌道 B：Orchestrator 管理的 Workers
  Manager Agent (Claude Code / Codex CLI / agy)
        │  MCP stdio (JSON-RPC 2.0)
        ▼
  AgentPetMCP  (純 Swift 零依賴，自動讀取 control.token)
        │  HTTP http://127.0.0.1:17890/agents*
        │  Authorization: Bearer <token>
        │  X-AgentPet-Caller-PID: <mcp-pid>
        ▼
  AgentPet (LocalHookServer + AgentControlService)
    ├── StructuredWorkerRegistry (預設) ──▶ Worker 1..6
    │     ├── ClaudeStreamJSONTransport (claude -p --input-format/output-format stream-json)
    │     ├── CodexAppServerTransport   (codex app-server JSON-RPC 2.0)
    │     └── AgyACPTransport           (agy acp JSON-RPC 2.0)
    ├── LegacyPTYTransport (選用 fallback：AGENTPET_WORKER_BACKEND=pty)
    └── 桌面浮動小人 UI ──▶ 原生 Allow/Deny 核准卡片 / 即時串流對話 / 工具摺疊卡片 / 原生歷史接續
```

---

## 核心特色

### 多 Agent 協作與結構化協定
- **雙軌架構（Hooks + 結構化協定直連）**：
  - **Orchestrator Workers（預設 `structured`）**：透過 `AgentWorkerTransport` 統一抽象直連 `claude -p stream-json`、`codex app-server` 與 `agy acp`，從記憶體內訊息快取即時提供對話紀錄與串流輸出，根治同 repo `.jsonl` 串台與終端畫面誤判；亦可透過 `AGENTPET_WORKER_BACKEND=pty` 或單次 `spawn` 參數切回內建 PTY 模式。
  - **互動式外部終端（Hooks 精確追蹤）**：支援接收 Claude Code（`POST /hooks/claude`）與 Antigravity（`POST /hooks/agy`）HTTP Hook，收到 `SessionStart`（`startup`/`resume`/`clear`/`compact`/`fork`）才原子更新 `session_id` 與 `transcript_path`；未安裝 Hook 時自動降級為既有唯讀 log 掃描。
- **每主管獨立配額（無全域瓶頸）**：透過 `X-AgentPet-Caller-PID` 沿行程祖先鏈解析主管 PID，**每位主管獨立上限 6 隻同時存活的 Worker**；使用者透過 UI 手動開啟的 Agent（`ownerPid == nil`）**無數量上限**且不計入任何主管配額。
- **歸屬隔離與零殘留清理**：所有由 MCP 啟動的 Worker 皆記錄 `ownerPid`；`stop_agent` 僅允許回收自己派出的 Worker（跨主管、手動或外部終端回 `403`），並透過 `ProcessTreeTerminator` 清理整個子孫行程樹與獨立 process group，不留僵屍或孤兒行程。
- **Human-in-the-Loop 原生核准**：Worker 觸發權限請求（Claude `control_request`、Codex `requestApproval`、Agy `session/request_permission`）時，主管 Agent 不得自動核准；AgentPet 桌面迷你對話視窗直接顯示原生 **「允許 (Allow) / 拒絕 (Deny)」** 卡片由使用者確認。
- **本機權杖保護**：AgentPet 啟動時自動產生隨機 32-byte hex Bearer Token 並以 `0600` 權限寫入 `~/.config/agentpet/control.token`，結束時自動清理。

### 桌面小夥伴與即時互動
- **無邊框置頂浮動視窗**：`nonactivatingPanel` 不搶焦點、跨所有 macOS Desktop Space 與全螢幕顯示；支援九宮格 3 欄 / 網格 4 欄 / 單排橫列排列與拖曳記憶位置。
- **50 種 Minecraft 隨機臉孔 ＋ 15 位動漫角色**：含五條悟、魯夫、炭治郎、禰豆子、鳴人、初音未來、芙莉蓮、安妮亞、孫悟空、皮卡丘、喬巴、波奇塔、吉伊卡哇、小八貓、烏薩奇，並支援自訂 Sprite / GIF。
- **即時串流對話、工具摺疊卡片與多通道輸入**：結構化 Worker 直接顯示即時串流回覆與可展開的工具呼叫卡片；傳統終端自動偵測 **內建 `ManagedPTY`** → **`tmux`** → **iTerm2** → **Apple Terminal** → **`--resume` 續聊**。
- **原生歷史對話接續（Session Resume）**：支援由迷你對話視窗頂部「歷史」面板、輸入 `/resume`（或 `/resume <id>`）、以及「+ 新增 Agent」面板直接搜尋與接續本機 `claude` / `codex` / `agy` 歷史對話。

---

## 快速開始

需求：macOS 13 (Ventura) 以上 ＋ Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/waylonhsuP/AgentPet.git
cd AgentPet

# 編譯 AgentPet 與 AgentPetMCP（Debug）
swift build

# 啟動桌面版 AgentPet（因專案含多個執行檔，請指定目標名稱）
swift run AgentPet

# 或直接開啟 Demo 模式預覽 working / waiting / idle 動畫
swift run AgentPet --demo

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
  - `AGENTPET_WORKER_BACKEND`：`structured`（預設，結構化協定直連）或 `pty`（切回內建 PTY fallback）
  - `AGENTPET_HTTP_PORT`：指定本機控制埠（預設 `17890`）
  - `AGENTPET_CONTROL_TOKEN_PATH`：自訂權杖檔案路徑（預設 `~/.config/agentpet/control.token`）

### 2. （選用）設定 Claude Code HTTP Hooks 精確追蹤互動式終端

若希望外部終端開啟的 Claude Code 在 `/resume`、`PreToolUse`、`Notification`、`Stop` 時即時回報精確 `session_id` 與 `transcript_path`，可在 `~/.claude/settings.json` 加入 HTTP Hook：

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
| `spawn_agent` | `providerId`, `directoryPath`, `model?`, `initialPrompt?` | 啟動新 Worker（預設走結構化協定，每主管上限 6 隻，超過回 `429`）；若遇權限確認則回報 `waiting_approval` |
| `send_to_agent` | `pid`, `text` | 送出文字指令給目標 Worker（禁止自送，且 `waiting_approval` 時回 `409`） |
| `read_agent_output` | `pid`, `limit?`, `includeScreen?` | 讀取最近結構化對話紀錄（結構化 Worker 直接從記憶體快取讀取，零 `.jsonl` 串台） |
| `wait_for_agents` | `pids`, `timeoutSeconds?`, `mode?` | 在 AgentPet 端以 0.5 秒間隔輪詢等待 `any` 或 `all` 目標達成 `completed` / `waiting_approval` / `exited`（5～300 秒） |
| `stop_agent` | `pid`, `force?` | 終止**自己派出的** Worker 並清理整棵子行程樹；跨主管、手動開啟或外部終端 session 回傳 `403` |

---

## 本機 HTTP 控制 API 與 Hook 介面

所有 `/agents*` 端點皆須攜帶 `Authorization: Bearer <token>`（從 `~/.config/agentpet/control.token` 讀取）；既有 `/health`、`/event`、`/hooks/claude`、`/hooks/agy` 與 Unix Socket `/tmp/agentpet.sock` 維持免權杖存取。

| Method & Path | 驗證 | 用途 |
| --- | --- | --- |
| `GET /health` | 無 | 健康檢查 |
| `POST /event` | 無 | 即時覆寫 Agent 狀態（通用 Hook 通知） |
| `POST /hooks/claude` | 無 | 接收 Claude Code 官方 HTTP Hook（`SessionStart` / `Notification` / `Stop` 等） |
| `POST /hooks/agy` | 無 | 接收 Antigravity `hooks.json` HTTP Hook |
| `GET /agents` | Bearer | 取得所有 Agent 狀態、`ownerPid` 與 `transportMode` |
| `POST /agents/spawn` | Bearer | 啟動新 Worker（支援選用 `backend: "structured" \| "pty"` 與 `resumeSessionId`） |
| `POST /agents/{pid}/send` | Bearer | 送出指令至目標 Agent |
| `GET /agents/{pid}/output` | Bearer | 讀取對話紀錄與（PTY 模式）即時畫面 |
| `POST /agents/wait` / `POST /agents/{pid}/wait` | Bearer | 等待單一或多隻目標進入終止狀態 |
| `DELETE /agents/{pid}` | Bearer | 停止自己擁有的 Worker 並回收整棵行程樹 |

```bash
# 健康檢查（免 token）
curl http://127.0.0.1:17890/health

# 查詢目前所有 Agent（需 Bearer token）
TOKEN=$(cat ~/.config/agentpet/control.token)
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:17890/agents

# Hook 即時事件測試（HTTP / Unix Socket）
curl -X POST http://127.0.0.1:17890/event \
  -H 'Content-Type: application/json' \
  -d '{"pid":10001,"state":"waiting","detail":"Hook 測試：等待確認","ttlSeconds":20}'
```

---

## 自訂與擴充

- **自訂 Sprite / GIF**：點選 Menu Bar「開啟自訂 Sprite 資料夾」（`~/.config/agentpet/sprites/`），放入對應檔案即可覆蓋預設像素角色：
  - `~/.config/agentpet/sprites/claude/{working,waiting,idle}.gif`
  - `~/.config/agentpet/sprites/codex.gif`
  - `~/.config/agentpet/sprites/agy.gif`
- **新增其他 CLI Agent**：在 `Sources/AgentPetCore/Detection/` 實作 `AgentProvider` 並加入 `AgentRegistry.defaultProviders`。
