<#
.SYNOPSIS
  Render LaTeX math and show it inline in WezTerm (latex + dvipng + iTerm2 image escape).
.EXAMPLE
  texcat '\int_0^1 x^2\,dx = \frac{1}{3}'
  texcat 'Euler: $e^{i\pi}+1=0$'                 # text with inline math
  texcat 'A=\begin{pmatrix}1&2\\3&4\end{pmatrix}'
  Get-Content eq.tex | texcat
  texcat -Dpi 250 -Out eq.png 'E=mc^2'
  texcat -Pane -Path eq.tex      # show in a new WezTerm split below the current pane
                                 # (how Claude Code displays math: its own output can't show images)
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromPipeline = $true, ValueFromRemainingArguments = $true)]
    [string[]] $Expr,
    [int]    $Dpi = 170,
    [string] $Fg  = 'rgb 0.753 0.792 0.961',   # Tokyo Night foreground #c0caf5
    [string] $Out,                              # also save the PNG here
    [string] $Path,                             # read LaTeX from this file (avoids shell quoting)
    [switch] $Pane,                             # render in a new WezTerm split pane
    [switch] $Hold                              # wait for a key before exiting (used by -Pane)
)
begin   { $parts = [System.Collections.Generic.List[string]]::new() }
process { if ($Expr) { $parts.AddRange($Expr) } }
end {
    $ErrorActionPreference = 'Stop'

    # Inside the split pane (-Hold): pause before every exit so the image or error stays visible.
    function Done([int]$code) {
        if ($Hold) {
            if ($Path -like '*texcat-pane-*') { Remove-Item -LiteralPath $Path -ErrorAction SilentlyContinue }
            Write-Host "`n(press any key to close)" -ForegroundColor DarkGray
            [void][Console]::ReadKey($true)
        }
        exit $code
    }
    trap { Write-Host $_ -ForegroundColor Red; Done 1 }

    $src = $parts -join "`n"
    if ($Path) { $src = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path) }
    # pwsh -File invoked from bash with stdin piped: read it directly.
    if (-not $src.Trim() -and [Console]::IsInputRedirected) { $src = [Console]::In.ReadToEnd() }
    $src = $src.Trim()
    if (-not $src) { Write-Host 'usage: texcat <latex>  (or pipe it in, or -Path file)' -ForegroundColor Red; Done 2 }

    if ($Pane) {
        if (-not $env:WEZTERM_PANE) { Write-Error '-Pane needs to run inside WezTerm'; exit 2 }
        # Hand the formula over in a file so no quoting survives two shells.
        $file = Join-Path ([IO.Path]::GetTempPath()) ("texcat-pane-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tex')
        [IO.File]::WriteAllText($file, $src, [Text.UTF8Encoding]::new($false))
        $shell = (Get-Process -Id $PID).Path    # same pwsh/powershell that runs us
        $id = & wezterm cli split-pane --pane-id $env:WEZTERM_PANE --bottom --percent 35 -- `
            $shell -NoProfile -File $PSCommandPath -Path $file -Dpi $Dpi -Fg $Fg -Hold
        if ($LASTEXITCODE -ne 0) { Write-Error 'wezterm cli split-pane failed'; exit 1 }
        "opened pane $id"
        exit 0
    }

    # Bare formula -> display math. Input that already sets math mode ($, \[, \(,
    # or a display env like align) is used as-is; pmatrix/cases still get wrapped.
    if ($src -notmatch '\$|\\\[|\\\(|\\begin\{(equation|align|gather|multline|flalign)\*?\}') { $src = "\[ $src \]" }

    $dir = Join-Path ([IO.Path]::GetTempPath()) ("texcat-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory $dir | Out-Null
    try {
        $tex = "\documentclass[varwidth,border=1pt]{standalone}`n" +
               "\usepackage{amsmath,amssymb,amsfonts,mathtools,bm}`n" +
               "\begin{document}`n$src`n\end{document}`n"
        [IO.File]::WriteAllText("$dir\e.tex", $tex, [Text.UTF8Encoding]::new($false))

        # $null | : give latex an empty stdin so it can never wait on input.
        $log = $null | & latex -interaction=nonstopmode -halt-on-error -output-directory="$dir" "$dir\e.tex" 2>&1
        if ($LASTEXITCODE -ne 0) {
            # Show only the TeX error ("! ..." plus two context lines)
            $log | Select-String -Pattern '^!' -Context 0, 2 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
            Done 1
        }
        $null | & dvipng -q -D $Dpi -T tight -bg Transparent -fg $Fg -o "$dir\e.png" "$dir\e.dvi" | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Host 'dvipng failed' -ForegroundColor Red; Done 1 }

        if ($Out) { Copy-Item "$dir\e.png" $Out -Force }
        # iTerm2 inline-image escape (what `wezterm imgcat` sends); written directly
        # because imgcat panics when it cannot query the terminal size.
        $bytes = [IO.File]::ReadAllBytes("$dir\e.png")
        $b64   = [Convert]::ToBase64String($bytes)
        # Drawing into Claude Code's own pane via CONOUT$ was tried (2026-11) and does not
        # show the image; use -Pane from there instead.
        [Console]::Out.Write("$([char]27)]1337;File=inline=1;size=$($bytes.Length);preserveAspectRatio=1:$b64$([char]7)`n")
    }
    finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Done 0
}
