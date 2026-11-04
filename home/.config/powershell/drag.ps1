# =====================================================================
#  drag.ps1：把檔案從終端機拖到其他程式（例如 Chrome 的上傳區）
#
#  用法：
#    yazi 中按 F6            → 列出目前目錄的全部檔案（等同 drag.ps1 -Dir .）
#    pwsh 中：drag *.png     → 只列出指定的檔案
#
#  視窗操作：
#    拖上方標題列 → 拖清單中的全部檔案
#    點選／Ctrl、Shift 多選後拖清單 → 只拖選取的檔案
#    放下成功後自動關閉；Esc 或右上角 ✕ 關閉
#
#  為何自己寫：ripdrag、dragon 只支援 Linux；yazi 內建的拖放依賴 kitty 的
#    OSC 72 協定，WezTerm 不支援。Windows 的拖曳只能由視窗發起，
#    因此以 WinForms 的 DoDragDrop 送出 CF_HDROP（與檔案總管拖曳相同格式）。
# =====================================================================
# PositionalBinding = $false：否則 drag a b 會把 a 綁到 -Dir
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Dir,
    [Parameter(ValueFromRemainingArguments)][string[]]$Paths
)

Add-Type -AssemblyName System.Windows.Forms, System.Drawing

if ($Dir) {
    $root = (Resolve-Path -LiteralPath $Dir).ProviderPath
    # 與檔案總管預設相同：不列隱藏檔與系統檔
    $files = @(Get-ChildItem -LiteralPath $root -File -Force |
        Where-Object { -not ($_.Attributes -band ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)) } |
        Sort-Object Name | ForEach-Object FullName)
    $title = Split-Path $root -Leaf
    if (-not $title) { $title = $root }
} else {
    $files = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        ForEach-Object { (Resolve-Path -LiteralPath $_).ProviderPath } | Select-Object -Unique)
    $title = '拖曳檔案'
}
if ($files.Count -eq 0) {
    [void][Windows.Forms.MessageBox]::Show('這裡沒有可拖曳的檔案。', 'drag')
    return
}

# 150% 縮放下若不宣告 DPI 感知，系統會點陣放大視窗，字變模糊。5.1 沒有此 API。
try { [Windows.Forms.Application]::SetHighDpiMode('PerMonitorV2') | Out-Null } catch {}
[Windows.Forms.Application]::EnableVisualStyles()

# Windows 11 圓角與邊框色（DWM）；舊版 Windows 呼叫失敗也不影響使用
Add-Type -Namespace Drag -Name Dwm -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
'@

# Tokyo Night，與 wezterm.lua 相同色票
function C([string]$hex) { [Drawing.ColorTranslator]::FromHtml($hex) }
$cBase = C '#1a1b26'; $cBar = C '#16161e'; $cSel = C '#33467c'; $cHover = C '#24283b'
$cText = C '#c0caf5'; $cSub = C '#565f89'; $cBlue = C '#7aa2f7'; $cRim = C '#414868'

$form = [Windows.Forms.Form]@{
    Text            = 'drag'
    FormBorderStyle = 'None'
    TopMost         = $true
    ShowInTaskbar   = $false
    StartPosition   = 'Manual'
    BackColor       = $cBase
    KeyPreview      = $true
}
# 所有尺寸以 96 DPI 的邏輯像素撰寫，再乘上縮放倍率
$s = $form.DeviceDpi / 96.0
function P([double]$v) { [int][Math]::Round($v * $s) }

$fontTitle = [Drawing.Font]::new('Segoe UI Semibold', 10.5)
$fontItem  = [Drawing.Font]::new('Segoe UI', 10)
$fontHint  = [Drawing.Font]::new('Segoe UI', 8.5)

$rowH = P 30; $iconSz = P 16; $pad = P 12
$visibleRows = [Math]::Min($files.Count, 12)
$W = P 420
$headerH = P 48; $footerH = P 30
# 列高總和之外，ListView 本身還有幾像素的內距；留不夠會在列數剛好時多出捲軸
$listH = $rowH * $visibleRows + (P 16)
$form.ClientSize = [Drawing.Size]::new($W, $headerH + $listH + $footerH)

# 出現在滑鼠旁邊，拖曳距離最短
$cur = [Windows.Forms.Cursor]::Position
$wa  = [Windows.Forms.Screen]::FromPoint($cur).WorkingArea
$form.Location = [Drawing.Point]::new(
    [Math]::Max($wa.Left, [Math]::Min($cur.X - (P 60), $wa.Right  - $form.Width)),
    [Math]::Max($wa.Top,  [Math]::Min($cur.Y - (P 24), $wa.Bottom - $form.Height)))

# --- 標題列：拖這裡＝全部 -------------------------------------------
$header = [Windows.Forms.Panel]@{ Dock = 'Top'; Height = $headerH; BackColor = $cBar; Cursor = [Windows.Forms.Cursors]::SizeAll }
$header.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $count = "全部 $($files.Count) 個檔案"
    $flags = [Windows.Forms.TextFormatFlags]'Left, VerticalCenter, EndEllipsis, NoPrefix'
    $countW = [Windows.Forms.TextRenderer]::MeasureText($count, $fontHint).Width
    $titleRect = [Drawing.Rectangle]::new($pad, 0, $W - $pad * 2 - $countW - (P 40), $headerH)
    [Windows.Forms.TextRenderer]::DrawText($g, $title, $fontTitle, $titleRect, $cText, $flags)
    $countRect = [Drawing.Rectangle]::new($W - $countW - (P 44), 0, $countW, $headerH)
    [Windows.Forms.TextRenderer]::DrawText($g, $count, $fontHint, $countRect, $cBlue, $flags)
})

$close = [Windows.Forms.Label]@{
    Text      = '✕'
    Dock      = 'Right'
    Width     = P 40
    TextAlign = 'MiddleCenter'
    ForeColor = $cSub
    Font      = $fontItem
    Cursor    = [Windows.Forms.Cursors]::Hand
}
$close.Add_MouseEnter({ $close.ForeColor = C '#f7768e' })
$close.Add_MouseLeave({ $close.ForeColor = $cSub })
$close.Add_Click({ $form.Close() })
$header.Controls.Add($close)

# --- 清單 -----------------------------------------------------------
# Details 檢視的列高由 SmallImageList 的高度決定；用 1 像素寬的空白圖撐出列高，圖示自行繪製。
$rowSizer = [Windows.Forms.ImageList]@{ ImageSize = [Drawing.Size]::new(1, $rowH) }
$list = [Windows.Forms.ListView]@{
    View           = 'Details'
    HeaderStyle    = 'None'
    FullRowSelect  = $true
    MultiSelect    = $true
    HideSelection  = $false
    BorderStyle    = 'None'
    BackColor      = $cBase
    ForeColor      = $cText
    Font           = $fontItem
    OwnerDraw      = $true
    SmallImageList = $rowSizer
    ShowItemToolTips = $true
}
$listHost = [Windows.Forms.Panel]@{ Dock = 'Fill'; Padding = [Windows.Forms.Padding]::new((P 6), (P 4), (P 6), (P 4)); BackColor = $cBase }
$list.Dock = 'Fill'
[void]$list.Columns.Add('', $W - (P 12) - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth)

$iconCache = @{}
foreach ($f in $files) {
    $ext = [IO.Path]::GetExtension($f).ToLower()
    if (-not $iconCache.ContainsKey($ext)) {
        try { $iconCache[$ext] = [Drawing.Icon]::ExtractAssociatedIcon($f) } catch { $iconCache[$ext] = $null }
    }
    $item = [Windows.Forms.ListViewItem]::new([IO.Path]::GetFileName($f))
    $item.Tag = $f
    $item.ToolTipText = $f
    [void]$list.Items.Add($item)
}

$script:hot = -1
$list.Add_DrawItem({
    param($sender, $e)
    $g = $e.Graphics
    $r = $e.Bounds
    $g.SmoothingMode = 'AntiAlias'
    $fill = if ($e.Item.Selected) { $cSel } elseif ($e.ItemIndex -eq $script:hot) { $cHover } else { $cBase }
    $g.FillRectangle([Drawing.SolidBrush]::new($cBase), $r)
    if ($fill -ne $cBase) {
        $rr = [Drawing.Rectangle]::new($r.X + (P 2), $r.Y + (P 2), $r.Width - (P 4), $r.Height - (P 4))
        $rad = P 6
        $path = [Drawing.Drawing2D.GraphicsPath]::new()
        $path.AddArc($rr.X, $rr.Y, $rad, $rad, 180, 90)
        $path.AddArc($rr.Right - $rad, $rr.Y, $rad, $rad, 270, 90)
        $path.AddArc($rr.Right - $rad, $rr.Bottom - $rad, $rad, $rad, 0, 90)
        $path.AddArc($rr.X, $rr.Bottom - $rad, $rad, $rad, 90, 90)
        $path.CloseFigure()
        $g.FillPath([Drawing.SolidBrush]::new($fill), $path)
    }
    $icon = $iconCache[[IO.Path]::GetExtension($e.Item.Tag).ToLower()]
    $ix = $r.X + (P 10); $iy = $r.Y + [int](($r.Height - $iconSz) / 2)
    if ($icon) { $g.DrawIcon($icon, [Drawing.Rectangle]::new($ix, $iy, $iconSz, $iconSz)) }
    $tx = $ix + $iconSz + (P 10)
    $textRect = [Drawing.Rectangle]::new($tx, $r.Y, $r.Right - $tx - (P 8), $r.Height)
    $fg = if ($e.Item.Selected) { [Drawing.Color]::White } else { $cText }
    [Windows.Forms.TextRenderer]::DrawText($g, $e.Item.Text, $fontItem, $textRect, $fg,
        [Windows.Forms.TextFormatFlags]'Left, VerticalCenter, EndEllipsis, NoPrefix')
})
$list.Add_MouseMove({
    param($sender, $e)
    $hit = $list.GetItemAt($e.X, $e.Y)
    $i = if ($hit) { $hit.Index } else { -1 }
    if ($i -ne $script:hot) {
        $old = $script:hot; $script:hot = $i
        if ($old -ge 0 -and $old -lt $list.Items.Count) { $list.RedrawItems($old, $old, $true) }
        if ($i -ge 0) { $list.RedrawItems($i, $i, $true) }
    }
})
$list.Add_MouseLeave({
    $old = $script:hot; $script:hot = -1
    if ($old -ge 0 -and $old -lt $list.Items.Count) { $list.RedrawItems($old, $old, $true) }
})
# 超過 12 個檔案時出現的捲軸是系統亮色：DarkMode_Explorer 主題（含 uxtheme #135 AllowDark）
#   對 owner-draw 的 ListView 實測無效，因此不處理。
$listHost.Controls.Add($list)

# --- 底部提示 -------------------------------------------------------
$footer = [Windows.Forms.Label]@{
    Text      = '拖標題列＝全部　·　選取後拖清單＝部分　·　Esc 關閉'
    Dock      = 'Bottom'
    Height    = $footerH
    TextAlign = 'MiddleCenter'
    ForeColor = $cSub
    BackColor = $cBar
    Font      = $fontHint
}

# --- 拖曳 -----------------------------------------------------------
function Start-FileDrag([string[]]$paths) {
    $sc = [Collections.Specialized.StringCollection]::new()
    $sc.AddRange($paths)
    $data = [Windows.Forms.DataObject]::new()
    $data.SetFileDropList($sc)
    # Copy|Link：Chrome 上傳區接受 Copy；不給 Move，避免拖到檔案總管時把原檔搬走
    $effect = $form.DoDragDrop($data, [Windows.Forms.DragDropEffects]'Copy, Link')
    if ($effect -ne 'None') { $form.Close() }
}

# 標題列：按下後移動超過系統拖曳門檻才開始拖，單純點一下不觸發
$script:downAt = $null
$header.Add_MouseDown({ param($sender, $e) if ($e.Button -eq 'Left') { $script:downAt = $e.Location } })
$header.Add_MouseUp({ $script:downAt = $null })
$header.Add_MouseMove({
    param($sender, $e)
    if ($null -eq $script:downAt -or $e.Button -ne 'Left') { return }
    $d = [Windows.Forms.SystemInformation]::DragSize
    if ([Math]::Abs($e.X - $script:downAt.X) -ge $d.Width -or [Math]::Abs($e.Y - $script:downAt.Y) -ge $d.Height) {
        $script:downAt = $null
        Start-FileDrag $files
    }
})

# 清單項目：拖選取的項目（ListView 的 ItemDrag 已內建拖曳門檻）
$list.Add_ItemDrag({
    $sel = @($list.SelectedItems | ForEach-Object { $_.Tag })
    if ($sel.Count -eq 0) { $sel = $files }
    Start-FileDrag $sel
})

$form.Add_KeyDown({ param($sender, $e) if ($e.KeyCode -eq 'Escape') { $form.Close() } })
$form.Controls.Add($listHost)
$form.Controls.Add($footer)
$form.Controls.Add($header)
$form.Add_HandleCreated({
    try {
        $round = 2   # DWMWCP_ROUND
        [void][Drag.Dwm]::DwmSetWindowAttribute($form.Handle, 33, [ref]$round, 4)
        $rim = [Drawing.ColorTranslator]::ToWin32($cRim)   # DWMWA_BORDER_COLOR（COLORREF）
        [void][Drag.Dwm]::DwmSetWindowAttribute($form.Handle, 34, [ref]$rim, 4)
    } catch {}
})
$form.Add_Shown({ $form.Activate() })
[void]$form.ShowDialog()
$form.Dispose()
