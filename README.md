# AgentPet

輕量級 macOS 浮動桌面小工具（Swift + SwiftUI + Swift Package Manager），即時顯示本機執行中的 AI CLI Agent（`claude`、`codex`、`agy` 等）與目前狀態（`working` / `waiting` / `idle`）。

## 功能特色

- **無邊框透明浮動視窗（預設九宮格排列）**：`nonactivatingPanel` 不搶焦點、永遠置頂、跨所有 Desktop Space 與全螢幕空間顯示；角色預設以 **九宮格（每列 3 個自動換列）** 緊湊排列，滑鼠直接拖曳即可移動並自動記憶位置。
- **Menu Bar 控制**：顯示活躍 Agent 數量與未讀數，可切換 **排列方式**（九宮格 3 欄 / 網格 4 欄 / 單排橫列）、顯示/隱藏、無 Agent 自動隱藏、模擬預覽模式（Demo）、重置位置與結束。
- **自動偵測進程與專案名稱**：每 2 秒透過 `ps -axo pid,etime,comm,args` 與 `lsof -a -d cwd -Fn` 取得運作中的 `claude` / `codex` / `agy` 及其工作目錄最後一層資料夾名稱。
- **唯讀本機 Log 狀態推斷**（不修改任何 CLI 設定）：
  - **Claude Code**：讀取 `~/.claude/projects/<encoded-cwd>/*.jsonl` 尾端事件與檔案 `mtime`。
  - **OpenAI Codex CLI (`codex`)**：讀取 `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` 尾端事件與檔案 `mtime`。
  - **Antigravity CLI (`agy`)**：讀取 `~/.gemini/antigravity-cli/brain/` 下最新的 transcript log 與檔案 `mtime`。
- **預留即時 Hook 介面**：內建本機 Unix Domain Socket（`/tmp/agentpet.sock`）與 `127.0.0.1:17890` HTTP API。
- **Minecraft 風格隨機人臉（10×5 = 50 種）＋ 15 位經典動漫角色**：以經典 8×8 pixel 頭像繪製 50 種 Minecraft 隨機臉孔與 **15 位動漫角色**（五條悟、魯夫、炭治郎、禰豆子、鳴人、初音未來、芙莉蓮、安妮亞、孫悟空、皮卡丘、喬巴、波奇塔、**吉伊卡哇、小八貓、烏薩奇** — 悟空在 `working` 時還會變身超級賽亞人、五條悟會閃耀六眼！）。可從 Menu Bar「角色風格」切換混合 / 純動漫 / 純 Minecraft，也可對角色按右鍵直接「指定動漫角色」或關閉該進程。
- **浮動迷你對話視窗（即時同步原視窗＋快捷確認鍵＋即時切換 Model＋`--resume` 備援）**：左鍵點擊任一角色臉孔即可開啟浮動迷你對話框，即時顯示該 Agent 最近對話、工具呼叫紀錄與目前偵測到的 Model：
  - 自動優先偵測 **`tmux`**（含背景無終端啟動與各終端機內嵌 `tmux`）→ **iTerm2** → **Apple Terminal**，直接將輸入、`/model` 模型切換與快捷確認鍵（`✓ 同意 (Enter)` / `y` / `n` / `Esc 中斷`）送進原本進程，原本畫面**即時同步更新**、零閃切。
  - 若未跑在支援的終端通道內，則自動退回背景 CLI 續聊（`claude --resume --model ...` / `codex exec -m ... resume ...` / `agy --resume --model ...`，並隱藏背景分身小人，讓原本角色直接顯示打字動畫）；視窗右上角附「跳轉」與通用 IDE 按鈕，按 `Esc` 收合。
- **隨時切換 Model（含自訂 Model ID）**：可從**迷你對話框頂部 Model 膠囊**、角色**右鍵選單「切換 Model」**或**「`+ 新增 Agent`」面板**選擇 `Claude`（Opus / Sonnet / Haiku / Fable）、`Codex`（gpt-5.4 / gpt-5.3-codex / o3 / o4-mini 等）或 `Antigravity`（Pro / Flash / Flash Lite）模型，並支援輸入與記憶任意自訂 Model ID。
- **通用 IDE 開啟 / 選擇與未讀提醒**：右鍵選單與對話框按鈕皆支援所有主流 macOS IDE（VS Code、Cursor、Zed、Windsurf、Antigravity、Xcode、JetBrains 系列、Sublime 等）——已有開啟中的 IDE 時直接聚焦開啟專案，若尚未開啟任何 IDE 則彈出選擇視窗（亦可從「選擇指定 IDE 開啟」子選單或自選 `/Applications` 內任意 App）。完成回覆但尚未閱讀時，閒置角色會睜眼並冒出珊瑚紅 `!` 通知氣泡。
- **免終端機直接新增 Agent**：點九宮格下方的 **`+ 新增 Agent`** 膠囊或 Menu Bar 的 **「新增 Agent...」**，選好 `Claude` / `Codex` / `Antigravity`、指定 Model 與專案資料夾（支援瀏覽器選資料夾與最近資料夾快捷鍵），即可直接於背景啟動新 Agent 並從迷你對話框互動。

---

## 快速執行（不需開 Xcode）

需求：macOS 13 (Ventura) 以上 + Xcode Command Line Tools（`xcode-select --install`）。

```bash
cd AgentPet

# 直接編譯並啟動
swift run

# 啟動並直接開啟 Demo 模式（同時預覽 working / waiting / idle 三種動畫）
swift run AgentPet --demo

# 執行核心邏輯單元測試
swift test
```

> 提示：若想編譯較省電的 Release 版本：
> ```bash
> swift build -c release && .build/release/AgentPet
> ```

---

## 驗證狀態偵測

### 1. 驗證 Demo 動畫與視窗行為
執行 `swift run AgentPet --demo`（或從右上角 Menu Bar ✨ 圖示勾選「模擬預覽模式 (Demo)」）：
- 觀察三隻小夥伴動畫：
  - **working**：打字跳動＋小電腦發光
  - **waiting**：頭上冒 `?` 氣泡＋輕微晃動
  - **idle**：閉眼呼吸＋冒 `zzz`
- 滑鼠移到角色上方（不需點擊切換焦點）確認顯示 hover 卡片（CLI 類型、PID、專案名稱、狀態）。
- 直接拖曳角色列移動位置，切換不同 macOS Desktop Space 確認視窗跟隨置頂。

### 2. 驗證真實 `claude` / `codex` / `agy` 進程與唯讀 Log 偵測
1. 關閉 Demo 模式後，在任一專案資料夾開啟終端機執行 `claude`、`codex` 或 `agy`（或直接點浮動列右側 `+ 新增`）。
2. 約 2 秒內小人就會出現在浮動列，下方標籤顯示目前資料夾名稱。
3. 送出一個 prompt：
   - 回覆生成 / 執行工具時會切換為 **working**。
   - 需要確認權限或回合剛結束等待輸入時會切換為 **waiting**。
   - 超過 2 分鐘無新紀錄更新時會自動進入 **idle**。

### 3. 驗證 Hook 即時通知介面（HTTP / Unix Socket）
將下方 `PID` 換成 hover 卡片上顯示的實際 PID（Demo 模式可直接用 `10001`）：

```bash
# 健康檢查
curl http://127.0.0.1:17890/health

# 透過本機 HTTP 立即切換狀態
curl -X POST http://127.0.0.1:17890/event \
  -H 'Content-Type: application/json' \
  -d '{"pid":10001,"state":"waiting","detail":"Hook 測試：等待確認","ttlSeconds":20}'

# 或透過 Unix Domain Socket 送出 JSON
echo '{"pid":10001,"state":"working","detail":"Socket 即時事件"}' | nc -U /tmp/agentpet.sock
```

---

## 多 Agent 協作控制面（MCP Server：`AgentPetMCP`）

AgentPet 內建本機控制面 API（受 `~/.config/agentpet/control.token` 權限 `0600` 的隨機 Bearer Token 保護）與純 Swift 零依賴 MCP Server `AgentPetMCP`，讓一隻「主管 Agent（Manager）」動態啟動、派工、監控與回收多隻 Worker Agent（支援 `claude` / `codex` / `agy` 混編）。

### 1. 編譯 `AgentPet` 與 `AgentPetMCP`

```bash
swift build -c release
# 編譯完成後可執行檔位於：
#   .build/release/AgentPet
#   .build/release/AgentPetMCP
```

### 2. 加入 Claude Code 或 Codex CLI 設定

- **Claude Code**：
  ```bash
  claude mcp add agentpet -- /path/to/AgentPet-Orchestrator/.build/release/AgentPetMCP
  ```

- **Codex CLI**（`~/.codex/config.toml` 或 `codex mcp add`）：
  ```toml
  [mcp_servers.agentpet]
  command = "/path/to/AgentPet-Orchestrator/.build/release/AgentPetMCP"
  ```
  > 若更改了預設監聽埠，可透過環境變數 `AGENTPET_HTTP_PORT` 指定（預設 `17890`）。

### 3. 可用 MCP Tools 與調度示範

先啟動桌面版 `AgentPet`（會自動於 `~/.config/agentpet/control.token` 產生本機權杖），接著就可以在主管 Agent 對話中直接下達多工指令，例如：

> 「請透過 `agentpet` MCP 開一隻 `codex` Worker 負責寫單元測試、開一隻 `claude` Worker 負責重構 API，用 `wait_for_agents` 等它們完成後整理結果，完成後用 `stop_agent` 回收。」

提供 6 個工具：
- `list_agents`：列出目前偵測到的所有 Agent 與狀態（含 `isManagedPTY`、`isWaitingApproval`、`ownerPid`）。
- `spawn_agent`：在內建背景 PTY 啟動新 Worker（`claude` / `codex` / `agy`，**每位主管獨立上限 6 隻 Worker**；使用者手動開啟的 Agent 無上限且不計入配額），可選填 `model` 與 `initialPrompt`。
- `send_to_agent`：送出後續指示給指定 Worker（禁止對自己送訊息，且不可繞過權限確認）。
- `read_agent_output`：讀取結構化對話紀錄與選填的即時 PTY 畫面／互動提問解析。
- `wait_for_agents`：在 AgentPet 端以 0.5 秒輪詢等待目標進入 `completed` / `waiting_approval` / `exited`（不空轉消耗主管 token）。
- `stop_agent`：僅允許回收「自己派出的」背景 PTY Worker；其他主管的 Worker、使用者手動開啟的 session 與外部終端 session 皆受保護並回傳 `403 Forbidden`。

> **Human-in-the-Loop 安全原則**：當 Worker 遇到資料夾信任、指令權限確認或提問時，主管 Agent 不得自動核准；`spawn_agent` / `wait_for_agents` 會回報 `waiting_approval` 狀態，由使用者直接點選桌面小人 UI 親自確認。

---

## 擴充其他 CLI 或自訂角色

### 新增其他 CLI Agent
在 `Sources/AgentPetCore/Detection/` 新增一個實作 `AgentProvider` 協定的型別，並加入 `AgentRegistry.defaultProviders` 即可。

### 自訂 Sprite / GIF
點選 Menu Bar 的「開啟自訂 Sprite 資料夾」（`~/.config/agentpet/sprites/`），放入對應檔案即可自動取代預設 pixel 角色：
- `~/.config/agentpet/sprites/claude/working.gif`
- `~/.config/agentpet/sprites/claude/waiting.gif`
- `~/.config/agentpet/sprites/claude/idle.gif`
- `~/.config/agentpet/sprites/codex.gif`（通用於 Codex 所有狀態）
- `~/.config/agentpet/sprites/agy.gif`（通用於 agy 所有狀態）
