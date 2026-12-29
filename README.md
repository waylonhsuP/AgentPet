# AgentPet

**macOS 桌面 AI Agent 監控小夥伴與多 Agent 協作控制面（Control Plane）**（Swift + SwiftUI + Swift Package Manager）。

除了無邊框置頂的桌面像素小夥伴與即時迷你對話視窗外，內建 **本機控制 API（`AgentControlService`）** 與 **零依賴純 Swift MCP Server（`AgentPetMCP`）**，讓任一「主管 Agent（Manager）」可以動態啟動、派工、監控與回收多隻背景 Worker Agent（支援 `claude` / `codex` / `agy` 混編），並在遇到權限確認或提問時交由使用者從桌面小人 UI 親自審核。

---

## 架構總覽

```text
Manager Agent (Claude Code / Codex CLI / agy)
        │  MCP stdio (JSON-RPC 2.0)
        ▼
  AgentPetMCP  (純 Swift 零依賴，自動讀取 control.token)
        │  HTTP http://127.0.0.1:17890/agents*
        │  Authorization: Bearer <token>
        │  X-AgentPet-Caller-PID: <mcp-pid>
        ▼
  AgentPet (LocalHookServer + AgentControlService)
    ├── 內建背景 PTY (ManagedPTYManager) ──▶ Worker 1..6 (claude / codex / agy)
    ├── 唯讀狀態監控 (AgentMonitor + 本機 JSONL transcript)
    └── 桌面浮動小人 UI ──▶ Human-in-the-Loop 權限確認 / 即時對話 / 原生歷史接續 / 跳轉 IDE
```

---

## 核心特色

### 多 Agent 協作與安全模型
- **跨 CLI 混編調度**：主管 Agent 可透過 MCP 同時開出與協調 `claude`、`codex`、`agy` 背景 Worker，不需安裝外部 `tmux`。
- **每主管獨立配額（無全域瓶頸）**：透過 `X-AgentPet-Caller-PID` 沿行程祖先鏈解析主管 PID，**每位主管獨立上限 6 隻同時存活的 Worker**；使用者透過 UI 手動開啟的 Agent（`ownerPid == nil`）**無數量上限**且不計入任何主管配額。
- **歸屬隔離防誤殺**：所有由 MCP 啟動的 Worker 皆記錄 `ownerPid`；`stop_agent`（`DELETE /agents/{pid}`）僅允許回收自己派出的 Worker，嘗試關閉其他主管的 Worker、使用者手動開啟的 session 或外部終端機行程一律回傳 `403 Forbidden`。
- **Human-in-the-Loop 安全原則**：Worker 遇到資料夾信任（`folderTrust`）、指令權限確認、互動提問或首次登入畫面時，主管 Agent 不得自動核准；`spawn_agent` / `wait_for_agents` 會立即回報 `waiting_approval`，`send_to_agent` 亦會回傳 `409 Conflict` 阻止繞過，統一由使用者從桌面小人 UI 親自確認。
- **本機權杖保護**：AgentPet 啟動時自動產生隨機 32-byte hex Bearer Token 並以 `0600` 權限寫入 `~/.config/agentpet/control.token`，結束時自動清理。

### 桌面小夥伴與即時互動
- **無邊框置頂浮動視窗**：`nonactivatingPanel` 不搶焦點、跨所有 macOS Desktop Space 與全螢幕顯示；支援九宮格 3 欄 / 網格 4 欄 / 單排橫列排列與拖曳記憶位置。
- **50 種 Minecraft 隨機臉孔 ＋ 15 位動漫角色**：含五條悟、魯夫、炭治郎、禰豆子、鳴人、初音未來、芙莉蓮、安妮亞、孫悟空、皮卡丘、喬巴、波奇塔、吉伊卡哇、小八貓、烏薩奇，並支援自訂 Sprite / GIF。
- **免 `tmux` 內建 PTY ＋ 多通道浮動迷你對話框**：依序自動偵測 **內建 `ManagedPTY`** → **`tmux`** → **iTerm2** → **Apple Terminal** → **`--resume` 續聊**；支援即時對話紀錄、PTY 即時畫面預覽、互動選單／快捷確認鍵、隨時切換 Model（含自訂 Model ID）、未讀提醒與通用 IDE 開啟。
- **原生歷史對話接續（Session Resume）**：支援由迷你對話視窗頂部「歷史」面板、輸入 `/resume`（或 `/resume <id>`）、以及「+ 新增 Agent」面板直接搜尋與接續本機 `claude` / `codex` / `agy` 歷史對話，安全重啟背景會話而不誤觸終端全螢幕 TUI。
- **唯讀本機 Log 狀態推斷**：每 2 秒掃描運作中的 `claude` / `codex` / `agy`（不修改任何 CLI 設定），自動判斷 `working` / `waiting` / `idle`。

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

# 執行單元測試
swift test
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

### 2. 主管調度示範

先啟動桌面版 `AgentPet`（會自動產生 `~/.config/agentpet/control.token`），接著即可在主管 Agent 中直接指派多隻 Worker：

> 「請透過 `agentpet` MCP 開一隻 `codex` Worker 負責補齊單元測試、開一隻 `claude` Worker 負責重構 API，用 `wait_for_agents` 等它們完成後整理重點；若有權限確認停住就通知我，全部完成後用 `stop_agent` 回收。」

### 3. MCP Tools 一覽

| Tool | 參數 | 說明 |
| --- | --- | --- |
| `list_agents` | 無 | 列出所有偵測到的 Agent（含 `pid`、`providerId`、`cwd`、`state`、`isManagedPTY`、`isWaitingApproval`、`ownerPid`、`lastActivity`） |
| `spawn_agent` | `providerId`, `directoryPath`, `model?`, `initialPrompt?` | 在內建 PTY 啟動新 Worker（每主管上限 6 隻，超過回 `429`）；若遇信任／權限畫面則回報 `waiting_approval` 不強制送出 |
| `send_to_agent` | `pid`, `text` | 送出文字指令給目標 Worker（禁止自送，且 `waiting_approval` 時回 `409`） |
| `read_agent_output` | `pid`, `limit?`, `includeScreen?` | 讀取最近結構化對話紀錄，選填附上即時 PTY 畫面與解析後的互動提問 |
| `wait_for_agents` | `pids`, `timeoutSeconds?`, `mode?` | 在 AgentPet 端以 0.5 秒間隔輪詢等待 `any` 或 `all` 目標達成 `completed` / `waiting_approval` / `exited`（5～300 秒） |
| `stop_agent` | `pid`, `force?` | 終止**自己派出的**背景 PTY Worker；跨主管、手動開啟或外部終端 session 回傳 `403` |

---

## 本機 HTTP 控制 API 與 Hook 介面

所有 `/agents*` 端點皆須攜帶 `Authorization: Bearer <token>`（從 `~/.config/agentpet/control.token` 讀取）；既有 `/health`、`/event` 與 Unix Socket `/tmp/agentpet.sock` 維持免權杖向後相容。

| Method & Path | 驗證 | 用途 |
| --- | --- | --- |
| `GET /health` | 無 | 健康檢查 |
| `POST /event` | 無 | 即時覆寫 Agent 狀態（CLI Hook 通知） |
| `GET /agents` | Bearer | 取得所有 Agent 狀態與 `ownerPid` |
| `POST /agents/spawn` | Bearer | 啟動新背景 PTY Worker（受每主管 6 隻配額保護） |
| `POST /agents/{pid}/send` | Bearer | 注入指令至目標 Agent |
| `GET /agents/{pid}/output` | Bearer | 讀取對話紀錄與即時畫面（`?limit=15&includeScreen=true`） |
| `POST /agents/wait` / `POST /agents/{pid}/wait` | Bearer | 等待單一或多隻目標進入終止狀態 |
| `DELETE /agents/{pid}` | Bearer | 停止自己擁有的背景 PTY Worker |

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
