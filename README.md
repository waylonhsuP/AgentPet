# AgentPet

輕量級 macOS 浮動桌面小工具（Swift + SwiftUI + Swift Package Manager），即時顯示本機執行中的 AI CLI Agent（`claude`、`agy` 等）與目前狀態（`working` / `waiting` / `idle`）。

## 功能特色

- **無邊框透明浮動視窗**：`nonactivatingPanel` 不搶焦點、永遠置頂、跨所有 Desktop Space 與全螢幕空間顯示，滑鼠直接拖曳即可移動並自動記憶位置。
- **Menu Bar 控制**：顯示活躍 Agent 數量，可切換顯示/隱藏、無 Agent 自動隱藏、模擬預覽模式（Demo）、重置位置與結束。
- **自動偵測進程與專案名稱**：每 2 秒透過 `ps -axo pid,comm,args` 與 `lsof -a -d cwd -Fn` 取得運作中的 `claude` / `agy` 及其工作目錄最後一層資料夾名稱。
- **唯讀本機 Log 狀態推斷**（不修改任何 CLI 設定）：
  - **Claude Code**：讀取 `~/.claude/projects/<encoded-cwd>/*.jsonl` 尾端事件與檔案 `mtime`。
  - **Antigravity CLI (`agy`)**：讀取 `~/.gemini/antigravity-cli/brain/` 下最新的 transcript log 與檔案 `mtime`。
- **預留即時 Hook 介面**：內建本機 Unix Domain Socket（`/tmp/agentpet.sock`）與 `127.0.0.1:17890` HTTP API。
- **Minecraft 風格隨機人臉（10×5 = 50 種造型）**：以經典 8×8 pixel 頭像繪製 10 種髮型 × 5 種膚色，每個啟動的 Agent 會隨機分配不重複造型（Menu Bar 與右鍵皆可隨時「隨機換臉」），領口配色仍區分 Claude / agy，並支援自訂 GIF/PNG 放入 `~/.config/agentpet/sprites/` 自動載入。
- **點擊臉孔快速聚焦視窗**：左鍵點擊任一角色，會透過進程樹（`ppid`，含 `tmux` 支援）自動聚焦到該 Agent 所在的 **Terminal**（Ghostty / iTerm2 / Terminal / Warp / WezTerm / Alacritty / Kitty）或 **Zed 編輯器** 對應專案視窗；右鍵選單亦可直接指定在 Zed 開啟此專案或單獨換臉。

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

### 2. 驗證真實 `claude` / `agy` 進程與唯讀 Log 偵測
1. 關閉 Demo 模式後，在任一專案資料夾開啟終端機執行 `claude` 或 `agy`。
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

## 擴充其他 CLI 或自訂角色

### 新增其他 CLI Agent
在 `Sources/AgentPetCore/Detection/` 新增一個實作 `AgentProvider` 協定的型別，並加入 `AgentRegistry.defaultProviders` 即可。

### 自訂 Sprite / GIF
點選 Menu Bar 的「開啟自訂 Sprite 資料夾」（`~/.config/agentpet/sprites/`），放入對應檔案即可自動取代預設 pixel 角色：
- `~/.config/agentpet/sprites/claude/working.gif`
- `~/.config/agentpet/sprites/claude/waiting.gif`
- `~/.config/agentpet/sprites/claude/idle.gif`
- `~/.config/agentpet/sprites/agy.gif`（通用於所有狀態）
