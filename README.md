# dotfiles

> Windows 個人化配置 · WezTerm + Starship + PowerShell + Yazi + Neovim + Claude Code + Sublime Text

用 **symlink** 部署。磁碟上每份 config 的位元組只存在一份，就在這個 repo 裡；`$HOME` 底下的對應位置只是指標。

所以「改 config」和「改 repo」是同一件事——**沒有同步指令，也不可能漂移**。

---

## 架構

```
D:\Project\dotfiles\home\.config\wezterm\wezterm.lua   ← 真實檔案（唯一一份）
          ▲
          │  symlink
          │
C:\Users\shawn\.config\wezterm\                        ← 不是資料夾，是指標
```

`home/` 底下的路徑就是 `$HOME` 底下的路徑。**對應關係即目錄結構本身**，沒有另外一張要維護的對照表。

```
dotfiles/
├─ home/                          ← 結構 == $HOME 結構
│  │                                 ★ 只放「會被 symlink 出去的東西」，本 repo 的文件不放這裡
│  ├─ .config/
│  │  ├─ wezterm/                 wezterm.lua · KEYMAP.md
│  │  ├─ nvim/                    init.lua · lua/ · TUTORIAL.md
│  │  ├─ yazi/                    yazi/keymap/theme.toml · flavors/ · plugins/ · TUTORIAL.md
│  │  ├─ powershell/              profile.ps1（5.1 與 7 共用）
│  │  ├─ git/                     ignore
│  │  ├─ ccstatusline/            settings.json
│  │  ├─ claude/                  CLAUDE.md · RTK.md · settings.json · skills/
│  │  └─ starship-tokyo-night-{user,jetbrains}.toml
│  └─ AppData/Roaming/Sublime Text/Packages/User/
├─ docs/                          ← repo 自己的模組說明（不會被部署出去）
├─ skills/dotfiles/               ← 本 repo 的維護規則。專案專用，不進全域 skills
├─ bootstrap/
│  └─ winget-core.json            重灌時要裝的 25 個套件
├─ install.ps1                    部署 / 健檢（連結、PATH、工具）
├─ check.ps1                      設定的行為檢查（設定有沒有被退回預設、外掛、預覽）
├─ clean.ps1                      清理磁碟：只刪確定能重建的暫存、快取與建置產物
└─ README.md
```

`KEYMAP.md` 與 `TUTORIAL.md` 是例外——它們是隨身文件，刻意跟著 config 一起被 symlink 到 live 端，這樣在終端機裡隨手就查得到。repo 自身的說明（架構、為什麼這樣設）放 `docs/`。

---

## 快速開始（重灌後）

```powershell
# 0. 先開 Developer Mode：設定 → 系統 → 開發人員專用
#    （否則非管理員無法建立 symlink）

git clone https://github.com/aionyx02/dotfiles D:\Project\dotfiles
cd D:\Project\dotfiles

.\install.ps1 -WhatIf     # 先看它打算做什麼
.\install.ps1             # 真的執行
.\install.ps1 -Verify     # 開新視窗後確認全綠
```

`install.ps1` 分三階段，後兩階段**寬容失敗**（單項失敗只警告，不中斷）：

| 階段 | 做什麼 | 失敗的後果 |
|---|---|---|
| 1 | 建立 13 條 symlink，以及讓 nvim、yazi 的預設設定位置指向 `.config` 的 2 條 junction；既有內容先 **Move**（不是複製、不是刪）到 `~/.dotfiles-backup/<timestamp>/`。另外設定 User 環境變數 `YAZI_CONFIG_HOME` | 中斷——這是核心，有任何一條失敗就不會執行階段 2、3 |
| 2 | `winget` 裝 `bootstrap/winget-core.json` 的 25 個套件；裝完後把 7-Zip、Sublime Text 補進 User PATH（兩者的安裝程式都不會自己加） | 該工具不可用，其餘照常 |
| 3 | `npm i -g ccstatusline`、`cargo install --git .../rtk`、Claude Code、uv，以及用 `uv tool install` 裝 nvim 的 Python LSP（basedpyright、ruff） | 對應功能失效，終端機本身不受影響 |

`winget-core.json` 的判準是「**這份配置跑不跑得起來**」，不是「這台機器裝了什麼」（機器上共 102 個 winget 套件）。容易被漏掉的是 yazi 內建預覽呼叫的那幾支——它們不出現在 `yazi.toml` 裡，因為是預設行為：

| 套件 | 提供 | 少了會怎樣 |
|---|---|---|
| `Gyan.FFmpeg` | `ffmpeg` / `ffprobe` | 影片沒有縮圖 |
| `jqlang.jq` | `jq` | JSON 預覽變純文字 |
| `oschwartz10612.Poppler` | `pdftoppm` | PDF 無法預覽 |
| `ImageMagick.ImageMagick` | `magick` | SVG / HEIC / 字型無法預覽 |
| `hpjansson.Chafa` | `chafa` | 在 nvim 裡開 yazi（`\y`）時圖片預覽一片空白（nvim 的終端機不支援圖形協定） |
| `voidtools.Everything` + `.Cli` | 服務 + `es.exe` | `everything.yazi`（`` <F4> / `e ``）整個失效 |
| `7zip.7zip` | `7z` | 壓縮檔無法預覽或解壓 |
| `tree-sitter.tree-sitter-cli` | `tree-sitter` | nvim 無法編譯 treesitter parser，C++ / Python 等只剩基本上色（啟動時會提示一次） |

編譯 parser 還需要 C 編譯器，但**刻意不列入**：只有首次或新增語言時才用得到，不值得為此在每台機器裝 Visual Studio。tree-sitter CLI 會自動找到已安裝的 Visual Studio（MSVC，不必在 PATH 上）；沒有 VS 的機器設定 `CC=gcc` 改用 mingw 即可。

腳本**冪等**：重跑時已正確的 link、環境變數與 PATH 直接跳過。`-Verify` 除了連結與工具，也會檢查環境變數、PATH，以及含中文的 `.ps1` 有沒有 UTF-8 BOM。它刻意維持 PowerShell 5.1 相容，因為重灌後的乾淨 Windows 只有 5.1（pwsh 7 正是它要裝的東西之一）。

---

## ★ 日常維護

### 改 config 請在 **repo 目錄裡**改

```
D:\Project\dotfiles\home\.config\...     ← 改這裡
```

不是因為需要同步（不需要），而是因為有些編輯器會**打斷 symlink**：

Sublime Text 這類編輯器的「原子存檔」是寫暫存檔再 rename 蓋過去，而 rename 蓋掉的是 **symlink 本身**、不是它指向的目標。只要用它存過一次 `~/.config/...` 底下的檔，那條 link 就會被默默換成實體檔案——之後在 repo 裡改再也不會生效，`git status` 也毫無反應。這是唯一會**靜默失效**的失敗模式。

- 本 repo 的 Sublime 設定已加上 `"atomic_save": false` 當第二道防線
- Neovim 沒有這個問題（`backupcopy=auto` 會偵測 symlink 並改用複製模式）
- `install.ps1 -Verify` 會抓出「本該是 symlink 卻變成實體檔」的目標

### 改完之後

```powershell
cd D:\Project\dotfiles
.\check.ps1               # 約 10 秒，全部在背景執行，不開任何視窗
git add -A && git commit -m "..." && git push
```

**不需要任何 install / sync / copy 指令。** `check.ps1` 檢查的是那些「壞了也不會報錯」的地方：

| 檢查 | 為什麼需要 |
|---|---|
| yazi 設定是否被退回預設 | `yazi.toml` / `keymap.toml` 任一值不合法，整組設定退回預設，症狀只是自訂鍵位全部失效 |
| `wezterm.lua` 語法 | 有錯時 WezTerm 同樣改用預設設定 |
| nvim 啟動錯誤、LSP 執行檔、treesitter parser、checkhealth | 外掛錯誤被 `plugins.lua` 的 pcall 攔下，只閃過一行通知 |
| nvim 開目錄 → yazi、圖片預覽、環境變數還原 | 依賴包裝 `require('yazi').yazi`，yazi.nvim 更新後可能悄悄失效 |
| `.ps1` 的 BOM 與 5.1 / 7 語法 | 少了 BOM 只有 5.1 會壞 |

`vim.pack.update()` 或升級 yazi / WezTerm 之後也跑一次。結束碼為失敗項目數，全部通過為 0；`-Quick` 跳過最慢的 nvim + yazi 實測。

### 清理磁碟：`clean.ps1`

```powershell
.\clean.ps1               # 只列出，約 30 秒（掃描所有內接磁碟）
.\clean.ps1 -Apply        # 實際刪除
```

只刪「刪掉後能重建成一模一樣」的東西：超過 7 天沒動的暫存、工具快取（透過各工具自己的清理指令）、著色器快取，以及超過 30 天沒動的專案裡的 `target` / `node_modules` / `.venv` / CMake build。`.venv` 會先用 `uv sync --dry-run` 確認與 `uv.lock` 完全一致，手動 `uv pip install` 過的環境只報告不刪。資料夾先改名再刪，有檔案正在使用就整個略過。模型、Docker、JetBrains、當機傾印等只報告。

### `install.ps1` 只在三種時候跑

1. 新機器 / 重灌後第一次部署
2. 新增了一個模組，需要多一條 link
3. 某條 link 斷了要修

---

## 新增一個模組

多數情況下**只要放檔案**：

```powershell
# 例：加入 bat 的設定
mkdir D:\Project\dotfiles\home\.config\bat
# ... 把 config 放進去 ...
cd D:\Project\dotfiles; .\install.ps1
```

`.config` 已經是「透明目錄」，所以 `bat` 會自動成為一個新的 link 點，不必改任何清單。

只有當**新模組的父目錄還住著不屬於這個 repo 的東西**時，才需要在 `install.ps1` 的 `$Transparent` 加一行——例如 `~/.config/claude/` 底下有 `.credentials.json` 與 sessions，所以它是透明的，只有指名的 4 個項目會被 link。

---

## 模組

| 模組 | 說明 | 文件 |
|---|---|---|
| **WezTerm** | 恆定通透玻璃、圓角膠囊分頁、Tmux 式分屏、UTF-8 中文鎮壓 | [設定說明](docs/wezterm.md) · [完整鍵表](home/.config/wezterm/KEYMAP.md) |
| **Starship** | Tokyo Night 提示列，依終端機自動切換兩套配置 | [見 PowerShell](docs/powershell.md#starship兩套配置自動切換) |
| **PowerShell** | 5.1 與 7 共用的 profile，快取式啟動（不 spawn 外部程序） | [說明](docs/powershell.md) |
| **Yazi** | 檔案管理器，含 tokyo-night flavor 與 9 個 plugin | [設定說明](docs/yazi.md) · [實戰手冊](home/.config/yazi/TUTORIAL.md) |
| **Neovim** | `vim.pack` 管理，fzf-lua / gitsigns / yazi 整合，treesitter 語法上色 | [設定說明](docs/nvim.md) · [入門手冊](home/.config/nvim/TUTORIAL.md) |
| **Claude Code** | 全域指示、權限規則、狀態列、40+ skills | [說明](docs/claude.md) |
| **ccstatusline** | Claude Code 的狀態列外觀 | [見 Claude Code](docs/claude.md) |
| **Sublime Text** | 自製 Tokyo Night 配色（與 wezterm 同步）、C++17 build | [說明](docs/sublime.md) |
| **Git** | 全域 ignore | — |

### 這裡**不**收什麼

| 不收 | 原因 |
|---|---|
| `~/.gitconfig` | 含 GPG signingkey 與 `Program Files` 絕對路徑，是「這台機器的真相」而非「你的偏好」 |
| `~/.codex/config.toml` | 7 KB 裡真正的設定只有 2 行，其餘是自動累積的 60+ 筆專案 trust 紀錄，會把所有專案路徑推上公開 repo |
| `~/.gemini`、`~/.copilot` | 內容只有 auth type 與 first-launch 旗標，純狀態、零個人化 |
| VS Code、Windows Terminal | 幾乎沒設定過；VS Code 另有內建 Settings Sync |
| `Everything.ini` | 20 KB 全是視窗位置與索引狀態 |
| 憑證、session、快取 | 見 `.gitignore` 的「安全網」段 |
| 字型檔本體 | 128 個 ttf、上百 MB；改由 winget 的 `DEVCOM.JetBrainsMonoNerdFont` 安裝 |
| miniforge3 與 conda 環境 | Python 刻意分兩套：一般與大型專案用 uv（`uv venv` + `uv sync`），機器學習與資料科學用 miniforge 的 conda 環境（`data-science`、`deep-learning`）。環境內容屬於各專案，不是設定 |

`$PROFILE` 的兩支 bootstrap 不在 `home/` 裡，但**由 `install.ps1` 負責寫入**，見下方附錄。

---

## 疑難排解

| 症狀 | 原因與處置 |
|---|---|
| `install.ps1` 說無法建立 symlink | Developer Mode 沒開，或不是管理員。設定 → 系統 → 開發人員專用 |
| 某個項目「失敗」 | 多半是檔案正被程式開著（wezterm / Claude Code）。關掉後重跑即可，腳本冪等 |
| 改了 repo 但沒生效 | 跑 `-Verify`。多半是那條 link 被原子存檔打斷了，重跑 `install.ps1` 修復 |
| 想找回舊版本 | 全在 git history。Catppuccin 版：`git show a76c5b2:wezterm/wezterm.lua` |
| 想找回 install 覆蓋掉的東西 | `~/.dotfiles-backup/<timestamp>/`，原目錄結構完整保留 |

---

## 附錄：`$PROFILE` bootstrap

pwsh 只會從「文件」資料夾讀 `$PROFILE`，這個位置改不了，而「文件」可能被搬走或刪掉（2026-11 曾被拖進桌面後刪除，starship 與 ls 配色因此全部消失）。所以這兩支不用 symlink，而是由 `install.ps1` 的階段 1 直接寫入內容（內容定義在 `$ProfileBootstraps`）：

| 檔案 | 內容 |
|---|---|
| `文件\PowerShell\Microsoft.PowerShell_profile.ps1`（pwsh 7） | dot-source `~/.config/powershell/profile.ps1`，並設定 `CLAUDE_CONFIG_DIR` |
| `文件\WindowsPowerShell\Microsoft.PowerShell_profile.ps1`（PS 5.1） | 只 dot-source 共用 profile |

- 路徑由 `MyDocuments` 取得，「文件」被重新導向時會跟著新位置走
- 寫成 UTF-8 with BOM；內容與 repo 不同時先備份到 `~/.dotfiles-backup/` 再覆寫
- `-Verify` 會檢查兩支是否存在、內容是否一致；`文件\PowerShell\profile.ps1`（AllHosts）存在時發出警告
- 要改內容請改 `install.ps1`，不要直接改這兩支

**症狀：開新終端機沒有 starship、資料夾顏色變回預設** → 跑 `.\install.ps1 -Verify`，多半是 bootstrap 不見了，重跑 `.\install.ps1` 補回。

---

aionyxhuang@gmail.com
