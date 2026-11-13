<#
.SYNOPSIS
    掃描整台電腦裡「確定可以重建」的暫存與快取，預設只列出，加 -Apply 才刪除。

.DESCRIPTION
    只處理刪掉後能由程式自動重建、或用一行指令重建成「一模一樣」的東西；
    其餘一律只報告，不碰。判斷規則：

      · 暫存資料夾（%TEMP%）：整個項目內最新的時間（建立與修改取較新者）超過
        -TempDays 天才刪；有任何子資料夾讀不到就整個略過
      · Claude Code 的 scratchpad：同上，以 session 為單位；目前的 session，
        以及最近還有對話紀錄的 session 一律保留
      · 工具快取：一律透過工具自己的指令清理（uv cache prune、npm cache clean、
        pnpm store prune、pip cache purge、conda clean）
      · 系統快取：顯示卡著色器快取、Windows 錯誤報告
      · 專案建置產物：必須同時滿足「可重建」與「專案超過 -ProjectDays 天沒動」，
        可重建的條件見 $ArtifactRules。.venv 會實際用 uv sync --dry-run 確認
        已安裝的套件與 uv.lock 完全一致，手動 uv pip install 過的環境不會被刪

    資料夾一律先改名再刪：改名失敗代表裡面有檔案正在使用，整個略過，
    不會留下刪一半的東西；刪除中斷留下的 *.clean-xxxxxxxx 會在下次執行時清掉。
    執行檔或命令列引用到該路徑的程式還在跑時，也一律略過。
    已知限制：沒開著任何檔案、命令列也沒提到該路徑的程式（例如從別處啟動、
    之後才按需載入模組的 node）偵測不到；受影響的都是可重建的東西。

    工具快取排在專案之後執行：pnpm 的 node_modules 以硬連結指向 store，
    刪掉後空間要等 pnpm store prune 才真正釋放，列出模式中它們會顯示接近 0 MB。

    專案掃描涵蓋所有內接固定磁碟（USB 外接碟除外），不進入系統目錄、AppData、
    點開頭的資料夾、雲端同步資料夾，也不跟隨連結（junction／symlink）。
    顯示的大小已扣除硬連結（uv、pnpm 與快取共用的檔案），是實際能釋放的空間。

    ── 相容性 ────────────────────────────────────────────────────────────
    與 install.ps1 相同：須相容 Windows PowerShell 5.1，並存為 UTF-8 with BOM。

.PARAMETER Apply
    實際刪除。未指定時只列出會刪什麼。

.PARAMETER TempDays
    暫存項目多少天沒變動才刪，預設 7。

.PARAMETER ProjectDays
    專案多少天沒變動才刪它的建置產物，預設 30。

.PARAMETER Roots
    只掃描這些資料夾的專案，取代預設的「所有內接固定磁碟」。

.EXAMPLE
    .\clean.ps1
    列出可以刪的項目與大小，不刪任何東西。

.EXAMPLE
    .\clean.ps1 -Apply
    實際刪除。
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [int]$TempDays = 7,
    [int]$ProjectDays = 30,
    [string[]]$Roots
)

$ErrorActionPreference = 'Stop'

# 相對路徑以 PowerShell 的目前位置為準（.NET 的目前目錄不一定相同）
if ($Roots) { $Roots = @($Roots | ForEach-Object { (Resolve-Path -LiteralPath $_).ProviderPath }) }

$LocalAppData = $env:LOCALAPPDATA
$UserHome = $env:USERPROFILE
$Now = Get-Date
$TempCutoff = $Now.AddDays(-$TempDays)
$ProjectCutoff = $Now.AddDays(-$ProjectDays)

# 要清理的項目：Section（Temp／Tool／System／Project）、Path、Bytes、Note、
#   Action（Remove＝刪檔案／Rename＝先改名再刪資料夾／Command＝執行工具的清理指令）
$script:Plan = New-Object System.Collections.Generic.List[object]
# 建置產物中「不能保證重建」而保留的項目，只報告
$script:Kept = New-Object System.Collections.Generic.List[object]
$script:Freed = 0L
$script:Skipped = 0

# 暫存資料夾裡刻意保留的項目：刪了雖不會壞，但要重新下載
$TempKeep = @('clip-mcp-test-models')

# 掃描專案時不進入的資料夾（任何層級）
$ExcludeDirPattern = '^(Windows|Windows\.old|Program Files|Program Files \(x86\)|ProgramData|\$Recycle\.Bin|' +
    'System Volume Information|Recovery|PerfLogs|AppData|miniforge3|VirtualBox VMs|' +
    'altera|intelFPGA(_lite)?|mingw64|msys64|texlive|MSI|SysJust|XboxGames|' +
    'OneDrive.*|Dropbox.*|Google Drive.*|My Drive|iCloud.*)$'

# 雲端占位檔的屬性：OFFLINE、RECALL_ON_OPEN、PINNED、UNPINNED、RECALL_ON_DATA_ACCESS；外加 REPARSE_POINT
$SkipAttributes = 0x1000 -bor 0x40000 -bor 0x80000 -bor 0x100000 -bor 0x400000 -bor 0x400

# 改名後等待刪除的資料夾
$PendingPattern = '\.clean-[0-9a-f]{8}$'

$LockFiles = 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock', 'bun.lock', 'bun.lockb'

# 建置產物的唯一定義。Check 回傳 $null 表示「不是建置產物」，掃描會照常往下走；
#   回傳 @{ Safe; Note } 則依 Safe 決定刪除或只報告。
$ArtifactRules = @(
    @{ Pattern = '^target$'; Check = {
        param($Artifact, $Project)
        if (Test-Path -LiteralPath (Join-Path $Project 'Cargo.toml')) { @{ Safe = $true; Note = 'cargo build 可重建' } }
    } }
    @{ Pattern = '^node_modules$'; Check = {
        param($Artifact, $Project)
        if (-not (Test-Path -LiteralPath (Join-Path $Project 'package.json'))) { return }
        $lock = $LockFiles | Where-Object { Test-Path -LiteralPath (Join-Path $Project $_) } | Select-Object -First 1
        if ($lock) { @{ Safe = $true; Note = "$lock 可重建（需重新下載）" } }
        else { @{ Safe = $false; Note = '沒有 lockfile，重裝後版本可能不同' } }
    } }
    @{ Pattern = '^\.?venv$'; Check = {
        param($Artifact, $Project)
        if (Test-Path -LiteralPath (Join-Path $Artifact 'pyvenv.cfg')) { Test-UvEnvironment $Artifact $Project }
    } }
    @{ Pattern = '^(build|cmake-build-.+)$'; Check = {
        param($Artifact, $Project)
        if ((Test-Path -LiteralPath (Join-Path $Artifact 'CMakeCache.txt')) -and
            (Test-Path -LiteralPath (Join-Path $Project 'CMakeLists.txt'))) {
            @{ Safe = $true; Note = 'CMake 重新設定即可' }
        }
    } }
)
$ArtifactNamePattern = '^(' + (($ArtifactRules | ForEach-Object { $_.Pattern -replace '^\^|\$$', '' }) -join '|') + ')$'
# 判斷專案最近有沒有變動時不看的資料夾
$ActivityPrune = "$ArtifactNamePattern|^\.git$|$PendingPattern"

# 工具快取：Query 取得快取位置（Sub 為其下的子資料夾），Clean 為工具自己的清理指令
$ToolCaches = @(
    @{ Exe = 'uv';    Query = @('cache', 'dir');           Clean = @('cache', 'prune');          Note = 'uv cache prune：只移除不再被使用的項目' }
    @{ Exe = 'npm';   Query = @('config', 'get', 'cache'); Clean = @('cache', 'clean', '--force'); Note = 'npm cache clean：下次安裝時重新下載' }
    @{ Exe = 'pnpm';  Query = @('store', 'path');          Clean = @('store', 'prune');          Note = 'pnpm store prune：只移除沒有專案參照的套件' }
    @{ Exe = 'pip';   Query = @('cache', 'dir');           Clean = @('cache', 'purge');          Note = 'pip cache purge：下載快取' }
    @{ Exe = 'conda'; Query = @('info', '--base'); Sub = 'pkgs'; Clean = @('clean', '--all', '--yes'); Note = 'conda clean --all：不動任何環境' }
)

# 系統快取：刪這些資料夾的內容，保留資料夾本身
$SystemCaches = @(
    @{ Path = "$LocalAppData\D3DSCache";                           Note = 'DirectX 著色器快取，遊戲首次啟動會稍慢' }
    @{ Path = "$LocalAppData\NVIDIA\DXCache";                      Note = 'NVIDIA 著色器快取' }
    @{ Path = "$LocalAppData\NVIDIA\GLCache";                      Note = 'NVIDIA 著色器快取' }
    @{ Path = "$LocalAppData\Microsoft\Windows\WER\ReportArchive"; Note = 'Windows 錯誤報告' }
    @{ Path = "$LocalAppData\Microsoft\Windows\WER\ReportQueue";   Note = 'Windows 錯誤報告' }
)

# 只報告：佔空間但刪了有代價，交給使用者判斷
$ReportOnly = @(
    @{ Path = "$UserHome\.cache\huggingface";          Note = '模型，刪了要重新下載。用 hf cache scan 挑' }
    @{ Path = "$UserHome\.cache\whisper";              Note = 'whisper 模型，刪了要重新下載' }
    @{ Path = "$UserHome\.cache\codex-runtimes";       Note = 'Codex 的執行環境，交給 Codex 自己管理' }
    @{ Path = "$LocalAppData\CrashDumps";              Note = '當機傾印，除錯用且無法重建，確定不需要再手動刪' }
    @{ Path = "$LocalAppData\Docker";                  Note = 'docker system prune，WSL 磁碟另外壓縮' }
    @{ Path = "$UserHome\.cargo\registry";             Note = 'cargo install cargo-cache 後用 cargo cache -a' }
    @{ Path = "$UserHome\.rustup\toolchains";          Note = 'rustup toolchain list，移除不用的版本' }
    @{ Path = "$LocalAppData\JetBrains";               Note = 'IDE 內 Help > Delete Leftover IDE Directories' }
    @{ Path = "$LocalAppData\Package Cache";           Note = '不要刪：解除安裝與修復程式時要用' }
    @{ Path = "$env:ProgramData\Package Cache";        Note = '不要刪：解除安裝與修復程式時要用' }
    @{ Path = "$LocalAppData\Microsoft\WinGet\Packages"; Note = '不要刪：winget 安裝的工具本體' }
)

# 計算「刪掉之後實際釋放的空間」：還有其他硬連結的檔案不算。
#   uv 與 pnpm 預設把套件以硬連結放進 .venv／node_modules，只看檔案大小會高估很多。
if (-not ('CleanFs' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class CleanFs
{
    [StructLayout(LayoutKind.Sequential)]
    struct FileInfoByHandle
    {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Creation, LastAccess, LastWrite;
        public uint VolumeSerial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInfoByHandle info);

    public static long UniqueBytes(string root)
    {
        long total = 0;
        if (File.Exists(root)) return LinkCount(root) <= 1 ? new FileInfo(root).Length : 0;
        if (!Directory.Exists(root)) return 0;
        var stack = new Stack<DirectoryInfo>();
        stack.Push(new DirectoryInfo(root));
        while (stack.Count > 0)
        {
            var dir = stack.Pop();
            try
            {
                foreach (var e in dir.EnumerateFileSystemInfos())
                {
                    if ((e.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    var sub = e as DirectoryInfo;
                    if (sub != null) { stack.Push(sub); continue; }
                    if (LinkCount(e.FullName) <= 1) total += ((FileInfo)e).Length;
                }
            }
            catch (Exception) { }
        }
        return total;
    }

    static uint LinkCount(string path)
    {
        if (path.Length >= 260 && !path.StartsWith(@"\\?\")) path = @"\\?\" + path;
        // access 0：只讀屬性，不會被其他程式的鎖擋住；FILE_FLAG_BACKUP_SEMANTICS
        using (var h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero))
        {
            FileInfoByHandle info;
            if (h.IsInvalid || !GetFileInformationByHandle(h, out info)) return 1;
            return info.Links;
        }
    }
}
'@
}

# =====================================================================
#  輔助函式
# =====================================================================

# 標題樣式與 install.ps1 相同；項目列多了大小欄，狀態也依清理的需要另訂
function Write-Head($Text) {
    Write-Host ''
    Write-Host "── $Text " -NoNewline -ForegroundColor Cyan
    Write-Host ('─' * [Math]::Max(0, 68 - $Text.Length)) -ForegroundColor DarkCyan
}

function Write-Item($Status, $Bytes, $Text, $Detail) {
    $map = @{
        Del  = @{ Mark = ' -> '; Color = 'Yellow'     }
        OK   = @{ Mark = ' ok '; Color = 'Green'      }
        Keep = @{ Mark = ' -- '; Color = 'DarkGray'   }
        Warn = @{ Mark = ' !! '; Color = 'DarkYellow' }
        Info = @{ Mark = ' ?? '; Color = 'Cyan'       }
    }
    $m = $map[$Status]
    Write-Host $m.Mark -NoNewline -ForegroundColor $m.Color
    Write-Host (Format-Size $Bytes).PadLeft(9) -NoNewline
    Write-Host "  $Text" -NoNewline
    if ($Detail) { Write-Host "  $Detail" -ForegroundColor DarkGray } else { Write-Host '' }
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    '{0:N0} MB' -f ($Bytes / 1MB)
}

function Format-Path([string]$Path) {
    $prefix = $UserHome.TrimEnd('\') + '\'
    if ($Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return '~\' + $Path.Substring($prefix.Length) }
    $Path
}

# 呼叫外部程式並合併 stdout／stderr 成字串。
#   5.1 在 Stop 之下會把外部程式的 stderr 當成終止錯誤，所以這裡局部改成 Continue。
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    try {
        $out = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
        [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Output = $out }
    } catch {
        [pscustomobject]@{ Ok = $false; Output = @() }
    }
}

# 外部程式輸出中最後一個存在的資料夾路徑（略過警告訊息等雜訊）
function Get-NativePath([string]$Exe, [string[]]$Arguments) {
    $r = Invoke-Native $Exe $Arguments
    if (-not $r.Ok) { return $null }
    $r.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -and [IO.Directory]::Exists($_) } | Select-Object -Last 1
}

function Get-Entries([string]$Dir) {
    try { @((New-Object IO.DirectoryInfo $Dir).GetFileSystemInfos()) } catch { @() }
}

# 走訪整棵樹：總大小、最新時間（建立與修改取較新者），以及是否每一層都讀得到。
#   不跟隨連結。-Prune 為略過的資料夾名稱（regex），連同它本身的時間都不算；
#   一旦遇到比 -StopAfter 新的時間就提早結束（只需要知道「最近有沒有動過」時用）；
#   -FilesOnly 只看檔案的時間：資料夾的時間在裡面有東西被新增或刪除時就會變，
#   例如建置產物重建、.git 被背景 fetch，都不代表使用者動過專案。
function Get-TreeStat([string]$Path, [string]$Prune = '', [datetime]$StopAfter = [datetime]::MaxValue, [switch]$FilesOnly) {
    try { $root = Get-Item -LiteralPath $Path -Force } catch { return $null }
    $newest = [datetime]::MinValue
    if (-not $FilesOnly -or -not $root.PSIsContainer) {
        $newest = $root.LastWriteTime
        if ($root.CreationTime -gt $newest) { $newest = $root.CreationTime }
    }
    if (-not $root.PSIsContainer) {
        return [pscustomobject]@{ Bytes = $root.Length; Newest = $newest; Complete = $true }
    }
    $bytes = 0L
    $complete = $true
    $stack = New-Object System.Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($e in $dir.EnumerateFileSystemInfos()) {
                $isDir = $e -is [IO.DirectoryInfo]
                if ($isDir -and $Prune -and $e.Name -match $Prune) { continue }
                if (-not ($isDir -and $FilesOnly)) {
                    $t = $e.LastWriteTime
                    if ($e.CreationTime -gt $t) { $t = $e.CreationTime }
                    if ($t -gt $newest) {
                        $newest = $t
                        if ($newest -gt $StopAfter) { return [pscustomobject]@{ Bytes = $bytes; Newest = $newest; Complete = $false } }
                    }
                }
                if ($isDir) {
                    if (-not ($e.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($e) }
                } else {
                    $bytes += $e.Length
                }
            }
        } catch {
            $complete = $false
        }
    }
    [pscustomobject]@{ Bytes = $bytes; Newest = $newest; Complete = $complete }
}

function Measure-Bytes([string]$Path, [switch]$Unique) {
    if ($Unique) { return [CleanFs]::UniqueBytes($Path) }
    $st = Get-TreeStat $Path
    if ($st) { $st.Bytes } else { 0L }
}

# -Unique：Bytes 以 UniqueBytes 計算（重新量剩餘大小時用同一種算法）
# -Tool：Action 為 Command 時要執行的 $ToolCaches 項目
function Add-Plan {
    param($Section, $Path, [long]$Bytes, $Note, $Action = 'Remove', [switch]$Unique, $Tool = $null)
    $script:Plan.Add([pscustomobject]@{
        Section = $Section; Path = $Path; Bytes = $Bytes; Note = $Note; Action = $Action
        Unique = [bool]$Unique; Tool = $Tool
    })
}

# 快取已經幾乎是空的工具，不必執行清理指令也不必列出
function Test-Negligible($Item) { $Item.Action -eq 'Command' -and $Item.Bytes -lt 1MB }

# 不到 1 MB 的零碎項目，合併成一行顯示
function Test-Small($Item) { $Item.Action -ne 'Command' -and $Item.Bytes -lt 1MB }

function Get-DirAction($Info) { if ($Info -is [IO.DirectoryInfo]) { 'Rename' } else { 'Remove' } }

# 執行中程式的執行檔路徑與命令列，啟動時取一次。
#   本腳本自己的命令列會帶著 -Roots 的路徑，要排除，否則指定的資料夾永遠被當成使用中。
function Get-ProcessRefs {
    try {
        @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.ProcessId -ne $PID -and "$($_.CommandLine)" -notmatch 'clean\.ps1' } |
            ForEach-Object { "$($_.ExecutablePath)`n$($_.CommandLine)" })
    } catch { @() }
}
$script:ProcessRefs = Get-ProcessRefs

# 有執行中的程式從這個路徑啟動、或命令列提到它
function Test-ProcessUses([string]$Path) {
    $needle = $Path.TrimEnd('\')
    foreach ($r in $script:ProcessRefs) { if ($r.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
    $false
}

# =====================================================================
#  1. 暫存資料夾
# =====================================================================

# 不能刪的 Claude Code session：目前這個，以及最近 -TempDays 天內還有對話紀錄的
function Get-ProtectedSessions {
    $ids = @()
    if ($env:CLAUDE_CODE_SESSION_ID) { $ids += $env:CLAUDE_CODE_SESSION_ID }
    $configDirs = @($env:CLAUDE_CONFIG_DIR, "$UserHome\.config\claude", "$UserHome\.claude") | Where-Object { $_ } | Select-Object -Unique
    foreach ($c in $configDirs) {
        foreach ($proj in (Get-Entries (Join-Path $c 'projects') | Where-Object { $_ -is [IO.DirectoryInfo] })) {
            foreach ($f in (Get-Entries $proj.FullName)) {
                if ($f.Extension -eq '.jsonl' -and $f.LastWriteTime -gt $TempCutoff) { $ids += $f.BaseName }
            }
        }
    }
    $ids
}

function Find-TempItems {
    $temp = (Get-Item -LiteralPath $env:TEMP).FullName
    $protected = Get-ProtectedSessions
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-Entries $temp)) {
        if ($TempKeep -contains $item.Name) { continue }
        if ($item.Name -eq 'claude' -and $item -is [IO.DirectoryInfo]) {
            # claude\<專案>\<session>：以 session 為單位判斷
            foreach ($proj in (Get-Entries $item.FullName | Where-Object { $_ -is [IO.DirectoryInfo] })) {
                foreach ($s in (Get-Entries $proj.FullName)) {
                    if ($s -is [IO.DirectoryInfo] -and $s.Name -match '^[0-9a-f]{8}-[0-9a-f]{4}-' -and $protected -notcontains $s.Name) {
                        $candidates.Add($s)
                    }
                }
            }
            continue
        }
        $candidates.Add($item)
    }
    foreach ($c in $candidates) {
        $st = Get-TreeStat $c.FullName
        if (-not $st -or -not $st.Complete -or $st.Newest -ge $TempCutoff) { continue }
        if (Test-ProcessUses $c.FullName) { continue }
        if ($c.Name -match $PendingPattern) {
            # 上次改名後沒刪完的殘留：剩下的是當時被鎖住的檔案，直接再刪一次，鎖還在就再略過
            Add-Plan 'Temp' $c.FullName $st.Bytes '上次刪除未完成的殘留'
        } else {
            Add-Plan 'Temp' $c.FullName $st.Bytes "超過 $TempDays 天沒變動" (Get-DirAction $c)
        }
    }
}

# =====================================================================
#  2. 工具快取（透過工具自己的指令）
# =====================================================================

function Find-ToolCaches {
    foreach ($t in $ToolCaches) {
        if (-not (Get-Command $t.Exe -ErrorAction SilentlyContinue)) { continue }
        $dir = Get-NativePath $t.Exe $t.Query
        if (-not $dir) { continue }
        if ($t.Sub) { $dir = Join-Path $dir $t.Sub }
        if (-not [IO.Directory]::Exists($dir)) { continue }
        Add-Plan 'Tool' $dir (Measure-Bytes $dir) $t.Note 'Command' -Tool $t
    }
}

# =====================================================================
#  3. 系統快取
# =====================================================================

function Find-SystemCaches {
    foreach ($d in $SystemCaches) {
        foreach ($c in (Get-Entries $d.Path)) {
            $st = Get-TreeStat $c.FullName
            if (-not $st -or -not $st.Complete) { continue }
            if ($c.Name -match $PendingPattern) {
                # 上次沒刪完的殘留：即使已經是空資料夾也要清掉
                Add-Plan 'System' $c.FullName $st.Bytes '上次刪除未完成的殘留'
            } elseif ($st.Bytes -gt 0) {
                Add-Plan 'System' $c.FullName $st.Bytes $d.Note (Get-DirAction $c)
            }
        }
    }
}

# =====================================================================
#  4. 專案建置產物
# =====================================================================

function Test-UvEnvironment([string]$Venv, [string]$Project) {
    if (-not (Test-Path -LiteralPath (Join-Path $Project 'uv.lock'))) {
        return @{ Safe = $false; Note = '沒有 uv.lock，無法保證重建出相同環境' }
    }
    if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
        return @{ Safe = $false; Note = '找不到 uv，無法確認環境與 uv.lock 一致' }
    }
    # 讓 uv 檢查的是這個資料夾（名稱可能是 venv 而不是 .venv）；--dry-run 不會改動任何東西
    $saved = $env:UV_PROJECT_ENVIRONMENT
    $env:UV_PROJECT_ENVIRONMENT = $Venv
    try {
        $r = Invoke-Native uv @('sync', '--project', $Project, '--locked', '--offline', '--no-python-downloads', '--dry-run')
    } finally {
        $env:UV_PROJECT_ENVIRONMENT = $saved
    }
    if ($r.Ok -and @($r.Output | Where-Object { $_ -match '^Would make no changes' }).Count -gt 0) {
        return @{ Safe = $true; Note = '與 uv.lock 完全一致，uv sync 可重建（需重新下載）' }
    }
    @{ Safe = $false; Note = '已安裝的套件與 uv.lock 不一致，uv sync 無法還原' }
}

function Get-ArtifactRule([string]$Name) {
    foreach ($r in $ArtifactRules) { if ($Name -match $r.Pattern) { return $r } }
    $null
}

function Test-UsbDrive([string]$Letter) {
    try { (Get-Partition -DriveLetter $Letter -ErrorAction Stop | Get-Disk -ErrorAction Stop).BusType -eq 'USB' } catch { $false }
}

function Get-ScanRoots {
    if ($Roots) { return $Roots }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady) { continue }
        if (Test-UsbDrive $d.Name.Substring(0, 1)) {
            Write-Host "      略過外接磁碟 $($d.Name)" -ForegroundColor DarkGray
            continue
        }
        $d.RootDirectory.FullName
    }
}

function Add-Artifact([IO.DirectoryInfo]$Artifact, [IO.DirectoryInfo]$Project, $Verdict) {
    # 專案最近還有變動、或有程式正在用它，就代表還在用：不刪也不報告
    $activity = Get-TreeStat $Project.FullName $ActivityPrune $ProjectCutoff -FilesOnly
    if (-not $activity -or $activity.Newest -gt $ProjectCutoff) { return }
    if (Test-ProcessUses $Project.FullName) { return }
    $age = [int]($Now - $activity.Newest).TotalDays
    $bytes = [CleanFs]::UniqueBytes($Artifact.FullName)
    if ($Verdict.Safe) {
        Add-Plan 'Project' $Artifact.FullName $bytes "$($Verdict.Note)，專案 $age 天沒動" 'Rename' -Unique
    } elseif ($bytes -ge 100MB) {
        $script:Kept.Add([pscustomobject]@{ Path = $Artifact.FullName; Bytes = $bytes; Note = $Verdict.Note })
    }
}

function Find-ProjectArtifacts {
    $stack = New-Object System.Collections.Generic.Stack[object]
    foreach ($r in (Get-ScanRoots)) { $stack.Push(@((New-Object IO.DirectoryInfo $r), 0)) }

    while ($stack.Count -gt 0) {
        $dir, $depth = $stack.Pop()
        try { $subs = @($dir.GetDirectories()) } catch { continue }
        foreach ($s in $subs) {
            if ([int]$s.Attributes -band $SkipAttributes) { continue }
            if ($s.Name -match $PendingPattern) {
                # 建置產物改名後沒刪完的殘留；同樣要求超過 -ProjectDays 沒變動
                if (($s.Name -replace $PendingPattern, '') -match $ArtifactNamePattern) {
                    $st = Get-TreeStat $s.FullName '' $ProjectCutoff
                    if ($st -and $st.Newest -le $ProjectCutoff) {
                        Add-Plan 'Project' $s.FullName ([CleanFs]::UniqueBytes($s.FullName)) '上次刪除未完成的殘留' -Unique
                    }
                }
                continue
            }
            $rule = Get-ArtifactRule $s.Name
            if ($rule) {
                $verdict = & $rule.Check $s.FullName $dir.FullName
                if ($verdict) { Add-Artifact $s $dir $verdict; continue }
                # 名稱相同但不是建置產物（例如一般的 build 資料夾）：當成普通資料夾繼續往下找
            }
            if ($s.Name.StartsWith('.') -or $s.Name -match $ExcludeDirPattern -or $depth -ge 10) { continue }
            $stack.Push(@($s, ($depth + 1)))
        }
    }
}

# =====================================================================
#  5. 只報告
# =====================================================================

function Show-ReportOnly {
    foreach ($i in $ReportOnly) {
        if (-not [IO.Directory]::Exists($i.Path)) { continue }
        $bytes = Measure-Bytes $i.Path
        if ($bytes -ge 100MB) { Write-Item Info $bytes (Format-Path $i.Path) $i.Note }
    }
}

# =====================================================================
#  執行
# =====================================================================

# 刪除一個路徑；5.1 遇到超過 260 字元的路徑會失敗，改用 \\?\ 前綴再試一次
function Remove-Tree([string]$Path) {
    try { Remove-Item -LiteralPath $Path -Recurse -Force } catch { }
    if ((Test-Path -LiteralPath $Path) -and -not $Path.StartsWith('\\')) {
        try { Remove-Item -LiteralPath "\\?\$Path" -Recurse -Force } catch { }
    }
}

# 執行一筆清理並印出結果；-Quiet 只在失敗時印出
function Invoke-PlanItem($Item, [switch]$Quiet) {
    $label = Format-Path $Item.Path

    if ($Item.Action -eq 'Command') {
        $r = Invoke-Native $Item.Tool.Exe $Item.Tool.Clean
        $freed = [Math]::Max(0L, $Item.Bytes - (Measure-Bytes $Item.Path))
        $script:Freed += $freed
        if ($r.Ok) { Write-Item OK $freed $label '已清理' }
        else { $script:Skipped++; Write-Item Warn $freed $label '清理指令失敗' }
        return
    }

    $target = $Item.Path
    if ($Item.Action -eq 'Rename') {
        # 先改名：裡面有檔案正在使用時會失敗，整個保留，不會刪到一半
        $target = "$($Item.Path).clean-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            [IO.Directory]::Move($Item.Path, $target)
        } catch {
            $script:Skipped++
            Write-Item Warn $Item.Bytes $label '使用中，略過'
            return
        }
    }

    Remove-Tree $target
    if (Test-Path -LiteralPath $target) {
        $left = Measure-Bytes $target -Unique:$Item.Unique
        $script:Freed += [Math]::Max(0L, $Item.Bytes - $left)
        $script:Skipped++
        Write-Item Warn $left (Format-Path $target) '未刪完，下次執行時會再清'
    } else {
        $script:Freed += $Item.Bytes
        if (-not $Quiet) { Write-Item OK $Item.Bytes $label }
    }
}

$sections = @(
    @{ Key = 'Temp';    Title = "暫存資料夾（超過 $TempDays 天）";        Find = { Find-TempItems } }
    @{ Key = 'System';  Title = '系統快取';                               Find = { Find-SystemCaches } }
    @{ Key = 'Project'; Title = "專案建置產物（超過 $ProjectDays 天沒動）"; Find = { Find-ProjectArtifacts } }
    # 排在專案之後：刪掉 node_modules 後，pnpm store prune 才釋放得到它佔的空間
    @{ Key = 'Tool';    Title = '工具快取';                               Find = { Find-ToolCaches } }
)

Write-Host ''
if ($Apply) { Write-Host '模式：實際刪除' -ForegroundColor Yellow }
else { Write-Host '模式：只列出（加 -Apply 才會刪除）' -ForegroundColor Cyan }

foreach ($sec in $sections) {
    Write-Head $sec.Title
    & $sec.Find
    $items = @($script:Plan | Where-Object { $_.Section -eq $sec.Key -and -not (Test-Negligible $_) } | Sort-Object Bytes -Descending)
    if ($items.Count -eq 0) { Write-Host '      沒有可清理的項目' -ForegroundColor DarkGray }

    # 零碎項目的刪除流程與其他項目相同，只是合併成一行顯示
    $small = @($items | Where-Object { Test-Small $_ })
    foreach ($p in $items) {
        if (Test-Small $p) { continue }
        if ($Apply) { Invoke-PlanItem $p } else { Write-Item Del $p.Bytes (Format-Path $p.Path) $p.Note }
    }
    if ($small.Count -gt 0) {
        $smallBytes = [long]($small | Measure-Object Bytes -Sum).Sum
        if ($Apply) {
            $before = $script:Freed
            foreach ($p in $small) { Invoke-PlanItem $p -Quiet }
            Write-Item OK ($script:Freed - $before) "其他 $($small.Count) 個小項目" '失敗的另列於上'
        } else {
            Write-Item Del $smallBytes "其他 $($small.Count) 個小項目" '各不到 1 MB'
        }
    }

    if ($sec.Key -eq 'Project') {
        foreach ($k in ($script:Kept | Sort-Object Bytes -Descending)) { Write-Item Keep $k.Bytes (Format-Path $k.Path) $k.Note }
    }
}

Write-Head '只報告，不會刪'
Show-ReportOnly

Write-Head '總計'
if ($Apply) {
    Write-Host "  已釋放 $(Format-Size $script:Freed)，略過 $script:Skipped 項"
} else {
    $total = [long]($script:Plan | Where-Object { -not (Test-Negligible $_) } | Measure-Object Bytes -Sum).Sum
    Write-Host "  可釋放約 $(Format-Size $total)（工具快取以目前大小計，實際清理量通常較少）"
    Write-Host '  確認無誤後執行：.\clean.ps1 -Apply' -ForegroundColor Cyan
}
