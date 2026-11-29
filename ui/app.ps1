param(
    [string]$Root,
    [switch]$NoElevate,
    [string]$ScreenshotPath,
    [int]$ScreenshotDelayMs = 2200,
    [string]$AutoRun,
    [string]$DebugLog
)

# ============================================================================
#  ZapretAuto - интерфейс (WinForms)
#  Кнопка "Автоподбор" перебирает стратегии, меряет доступность Discord /
#  YouTube / Google / Cloudflare и ставит службу с лучшей.
#  Все подписи берутся из lang\*.json (ru / en / zh).
# ============================================================================

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppRoot   = Split-Path -Parent $PSScriptRoot
$EngineDir = Join-Path $AppRoot 'engine'
. (Join-Path $EngineDir 'core.ps1')
. (Join-Path $EngineDir 'scan.ps1')

# ---- права администратора -------------------------------------------------
if (-not (Test-IsAdmin) -and -not $NoElevate) {
    try {
        $argLine = '-NoProfile -STA -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
        if ($Root) { $argLine += ' -Root "' + $Root + '"' }
        if ($ScreenshotPath) { $argLine += ' -ScreenshotPath "' + $ScreenshotPath + '" -ScreenshotDelayMs ' + $ScreenshotDelayMs }
        if ($AutoRun) { $argLine += ' -AutoRun ' + $AutoRun }
        if ($DebugLog) { $argLine += ' -DebugLog "' + $DebugLog + '"' }
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show((T 'dlg.noadmin.text'), (T 'dlg.stop.title'), 'OK', 'Warning') | Out-Null
    }
    exit
}

# ---- тема -----------------------------------------------------------------
$clrBg     = [System.Drawing.ColorTranslator]::FromHtml('#0e1015')
$clrCard   = [System.Drawing.ColorTranslator]::FromHtml('#171b22')
$clrLine   = [System.Drawing.ColorTranslator]::FromHtml('#252b36')
$clrText   = [System.Drawing.ColorTranslator]::FromHtml('#e8edf5')
$clrMuted  = [System.Drawing.ColorTranslator]::FromHtml('#8b95a7')
$clrGreen  = [System.Drawing.ColorTranslator]::FromHtml('#3fb968')
$clrBlue   = [System.Drawing.ColorTranslator]::FromHtml('#4f8cff')
$clrWarn   = [System.Drawing.ColorTranslator]::FromHtml('#f0a92a')
$clrRed    = [System.Drawing.ColorTranslator]::FromHtml('#e5484d')
$clrSel    = [System.Drawing.ColorTranslator]::FromHtml('#1d2a3f')
$clrBtn    = [System.Drawing.ColorTranslator]::FromHtml('#232936')
$clrBtnHi  = [System.Drawing.ColorTranslator]::FromHtml('#2c3444')

function C([string]$hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }

function Get-RoundPath {
    param([System.Drawing.Rectangle]$Rect, [int]$Radius = 10)
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Max(2, $Radius * 2)
    $p.AddArc($Rect.X, $Rect.Y, $d, $d, 180, 90)
    $p.AddArc($Rect.Right - $d, $Rect.Y, $d, $d, 270, 90)
    $p.AddArc($Rect.Right - $d, $Rect.Bottom - $d, $d, $d, 0, 90)
    $p.AddArc($Rect.X, $Rect.Bottom - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

# Включаем двойную буферизацию: без неё при растягивании окна остаются артефакты
$dbProp = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')

# ---- настройки и папка zapret --------------------------------------------
$script:Settings = Get-Settings
if ($Root) { $script:Settings.zapretRoot = $Root }
$script:ZapretRoot = Find-ZapretRoot -Hint $script:Settings.zapretRoot
if ($script:ZapretRoot) {
    $script:Settings.zapretRoot = $script:ZapretRoot
    Save-Settings $script:Settings
}
if (-not $script:Settings.lang) { $script:Settings.lang = Get-Language }
Set-Language $script:Settings.lang

# ---- шрифты ---------------------------------------------------------------
$fTitle   = New-Object System.Drawing.Font('Segoe UI Semibold', 19, [System.Drawing.FontStyle]::Regular)
$fSub     = New-Object System.Drawing.Font('Segoe UI', 9.5)
$fStatus  = New-Object System.Drawing.Font('Segoe UI Semibold', 15, [System.Drawing.FontStyle]::Regular)
$fSmall   = New-Object System.Drawing.Font('Segoe UI', 9)
$fBtn     = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$fMono    = New-Object System.Drawing.Font('Consolas', 8.75)

$script:FontStatus = $fStatus
$script:FontSmall  = $fSmall

# ---- состояние фонового задания ------------------------------------------
$script:Job = [hashtable]::Synchronized(@{
    Log        = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    Rows       = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    Version    = 0
    Progress   = 0
    StatusText = ''
    Busy       = $false
    Finished   = $false
    Error      = ''
    Result     = $null
    Apply      = $true
    Total      = 0
    Phase      = ''
    Best       = ''
    PowerShell = $null
    Runspace   = $null
})
$script:LogIndex       = 0
$script:UiVersion      = -1
$script:LastStatus     = ''
$script:LastProgress   = -1
$script:JobDoneHandled = $true
$script:EngineDir      = $EngineDir
$script:AppRootPath    = $AppRoot
$script:SuppressLang   = $false
$script:DetailsPick    = $null

# ============================================================================
#  Форма
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Zapret Auto'
$form.Size = New-Object System.Drawing.Size(1100, 880)
$form.MinimumSize = New-Object System.Drawing.Size(1080, 760)
$form.BackColor = $clrBg
$form.ForeColor = $clrText
$form.Font = $fSmall
$form.StartPosition = 'CenterScreen'

if (-not ('ZapretAuto.Dwm' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace ZapretAuto
{
    public static class Dwm
    {
        [DllImport("dwmapi.dll")]
        static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        public static void DarkTitle(IntPtr hwnd)
        {
            int v = 1;
            try { DwmSetWindowAttribute(hwnd, 20, ref v, sizeof(int)); } catch { }
            try { DwmSetWindowAttribute(hwnd, 19, ref v, sizeof(int)); } catch { }
        }
    }
}
'@
}
$form.Add_Load({ try { [ZapretAuto.Dwm]::DarkTitle($form.Handle) } catch { } })

try {
    if ($script:Settings.uiLeft -or $script:Settings.uiTop) {
        $form.StartPosition = 'Manual'
        $form.Location = New-Object System.Drawing.Point([int]$script:Settings.uiLeft, [int]$script:Settings.uiTop)
    }
} catch { }

$tbl = New-Object System.Windows.Forms.TableLayoutPanel
$tbl.Dock = 'Fill'
$tbl.ColumnCount = 1
$tbl.RowCount = 6
$tbl.Padding = New-Object System.Windows.Forms.Padding(16, 12, 16, 12)
$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 70)))  | Out-Null   # шапка
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 106))) | Out-Null   # статус
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 100))) | Out-Null   # кнопки + галочки
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 74)))  | Out-Null   # прогресс
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))  | Out-Null   # таблица
$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 158))) | Out-Null   # журнал
$form.Controls.Add($tbl)

# ---- шапка: заголовок, выбор языка, папка --------------------------------
$header = New-Object System.Windows.Forms.TableLayoutPanel
$header.Dock = 'Fill'
$header.BackColor = $clrBg
$header.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
$header.ColumnCount = 3
$header.RowCount = 2
$header.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$header.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 104))) | Out-Null
$header.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 170))) | Out-Null
$header.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 38))) | Out-Null
$header.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 30))) | Out-Null
$tbl.Controls.Add($header, 0, 0)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = (T 'app.title')
$lblTitle.Font = $fTitle
$lblTitle.ForeColor = $clrText
$lblTitle.AutoSize = $false
$lblTitle.Dock = 'Fill'
$lblTitle.TextAlign = 'MiddleLeft'
$header.Controls.Add($lblTitle, 0, 0)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Font = $fSub
$lblSub.ForeColor = $clrMuted
$lblSub.AutoSize = $false
$lblSub.Dock = 'Fill'
$lblSub.TextAlign = 'MiddleLeft'
$header.Controls.Add($lblSub, 0, 1)

$btnFolder = New-Object System.Windows.Forms.Button
$btnFolder.Text = (T 'btn.folder')
$btnFolder.FlatStyle = 'Flat'
$btnFolder.FlatAppearance.BorderSize = 0
$btnFolder.BackColor = $clrCard
$btnFolder.ForeColor = $clrMuted
$btnFolder.Font = $fSmall
$btnFolder.Cursor = [System.Windows.Forms.Cursors]::Hand
$btnFolder.Dock = 'Top'
$btnFolder.Height = 28
$btnFolder.Margin = New-Object System.Windows.Forms.Padding(0, 6, 10, 0)
$header.Controls.Add($btnFolder, 1, 0)
$header.SetRowSpan($btnFolder, 2)

$cmbLang = New-Object System.Windows.Forms.ComboBox
$cmbLang.DropDownStyle = 'DropDownList'
$cmbLang.FlatStyle = 'Flat'
$cmbLang.BackColor = $clrCard
$cmbLang.ForeColor = $clrText
$cmbLang.Font = $fSmall
$cmbLang.Dock = 'Top'
$cmbLang.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
[void]$cmbLang.Items.Add('Русский')
[void]$cmbLang.Items.Add('English')
[void]$cmbLang.Items.Add('中文')
$header.Controls.Add($cmbLang, 2, 0)
$header.SetRowSpan($cmbLang, 2)

# ---- карточка статуса -----------------------------------------------------
$statusPnl = New-Object System.Windows.Forms.Panel
$statusPnl.Dock = 'Fill'
$statusPnl.BackColor = $clrBg
$statusPnl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 12)
$statusPnl.Tag = @{ Title = ''; Color = $clrMuted; Detail = ''; Detail2 = '' }
$tbl.Controls.Add($statusPnl, 0, 1)

$statusPnl.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $rect = New-Object System.Drawing.Rectangle(0, 0, ($s.Width - 1), ($s.Height - 1))
    $path = Get-RoundPath -Rect $rect -Radius 12
    $brBg = New-Object System.Drawing.SolidBrush($script:clrCard)
    $pen = New-Object System.Drawing.Pen($script:clrLine, 1)
    $g.FillPath($brBg, $path)
    $g.DrawPath($pen, $path)

    $tag = $s.Tag
    $brDot = New-Object System.Drawing.SolidBrush($tag.Color)
    $g.FillEllipse($brDot, 22, 36, 14, 14)

    $brText = New-Object System.Drawing.SolidBrush($script:clrText)
    $g.DrawString([string]$tag.Title, $script:FontStatus, $brText, 46, 26)

    $brMuted = New-Object System.Drawing.SolidBrush($script:clrMuted)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
    $fmt.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
    $rect2 = New-Object System.Drawing.RectangleF(46, 60, ($s.Width - 70), 22)
    $g.DrawString([string]$tag.Detail, $script:FontSmall, $brMuted, $rect2, $fmt)
    if ($tag.Detail2) {
        $rect3 = New-Object System.Drawing.RectangleF(46, 78, ($s.Width - 70), 22)
        $g.DrawString([string]$tag.Detail2, $script:FontSmall, $brMuted, $rect3, $fmt)
    }

    $brBg.Dispose(); $pen.Dispose(); $brDot.Dispose(); $brText.Dispose(); $brMuted.Dispose()
    $path.Dispose(); $fmt.Dispose()
})

# ---- кнопки и галочки -----------------------------------------------------
$actionPnl = New-Object System.Windows.Forms.TableLayoutPanel
$actionPnl.Dock = 'Fill'
$actionPnl.BackColor = $clrBg
$actionPnl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
$actionPnl.ColumnCount = 1
$actionPnl.RowCount = 2
$actionPnl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$actionPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 50))) | Out-Null
$actionPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 46))) | Out-Null
$tbl.Controls.Add($actionPnl, 0, 2)

$btnBar = New-Object System.Windows.Forms.FlowLayoutPanel
$btnBar.Dock = 'Fill'
$btnBar.BackColor = $clrBg
$btnBar.WrapContents = $false
$btnBar.Margin = New-Object System.Windows.Forms.Padding(0)
$actionPnl.Controls.Add($btnBar, 0, 0)

$chkBar = New-Object System.Windows.Forms.FlowLayoutPanel
$chkBar.Dock = 'Fill'
$chkBar.BackColor = $clrBg
$chkBar.WrapContents = $false
$chkBar.Margin = New-Object System.Windows.Forms.Padding(0)
$actionPnl.Controls.Add($chkBar, 0, 1)

function New-ActionButton {
    param([string]$Text, [int]$Width, [int]$Height, [System.Drawing.Color]$Back, [System.Drawing.Color]$Fore, [System.Drawing.Color]$Hover, [bool]$Bold = $true)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Width = $Width
    $b.Height = $Height
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $Back
    $b.ForeColor = $Fore
    $b.Font = $(if ($Bold) { $fBtn } else { $fSmall })
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
    $b.Tag = @{ Normal = $Back; Hover = $Hover }
    $b.Add_MouseEnter({ $this.BackColor = $this.Tag.Hover })
    $b.Add_MouseLeave({ $this.BackColor = $this.Tag.Normal })
    return $b
}

$btnAuto     = New-ActionButton -Text (T 'btn.auto')     -Width 136 -Height 42 -Back $clrGreen -Fore (C '#06220f') -Hover (C '#4ecb78')
$btnRestart  = New-ActionButton -Text (T 'btn.restart')  -Width 144 -Height 42 -Back $clrBlue  -Fore (C '#04121f') -Hover (C '#6ea1ff')
$btnStop     = New-ActionButton -Text (T 'btn.stop')     -Width 82  -Height 42 -Back $clrBtn   -Fore $clrText -Hover $clrBtnHi
$btnCheck    = New-ActionButton -Text (T 'btn.check')    -Width 112 -Height 42 -Back $clrBtn   -Fore $clrText -Hover $clrBtnHi
$btnApply    = New-ActionButton -Text (T 'btn.apply')    -Width 118 -Height 42 -Back $clrBtn   -Fore $clrText -Hover $clrBtnHi
$btnRollback = New-ActionButton -Text (T 'btn.rollback') -Width 96  -Height 42 -Back $clrBtn   -Fore $clrText -Hover $clrBtnHi -Bold $false

$btnBar.Controls.Add($btnAuto)
$btnBar.Controls.Add($btnRestart)
$btnBar.Controls.Add($btnStop)
$btnBar.Controls.Add($btnCheck)
$btnBar.Controls.Add($btnApply)
$btnBar.Controls.Add($btnRollback)

$fChk     = New-Object System.Drawing.Font('Segoe UI Semibold', 12.5, [System.Drawing.FontStyle]::Regular)

function New-BigCheck {
    param([string]$Text, [int]$Width, [bool]$Checked)
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $Text
    $c.AutoSize = $false
    $c.Width = $Width
    $c.Height = 38
    $c.Font = $fChk
    $c.ForeColor = $clrText
    $c.BackColor = $clrBg
    $c.FlatStyle = 'Flat'
    $c.TextAlign = 'MiddleLeft'
    $c.Padding = New-Object System.Windows.Forms.Padding(4, 0, 0, 0)
    $c.Margin = New-Object System.Windows.Forms.Padding(0, 2, 16, 0)
    $c.Cursor = [System.Windows.Forms.Cursors]::Hand
    $c.Checked = $Checked
    return $c
}

$chkAuto = New-BigCheck -Text (T 'chk.apply') -Width 290 -Checked ([bool]$script:Settings.autoApply)
$chkBar.Controls.Add($chkAuto)

$chkDeep = New-BigCheck -Text (T 'chk.deep') -Width 250 -Checked ([bool]$script:Settings.deep)
$chkDeep.Add_CheckedChanged({
    $script:Settings.deep = [bool]$chkDeep.Checked
    Save-Settings $script:Settings
})
$chkBar.Controls.Add($chkDeep)

# ---- прогресс -------------------------------------------------------------
$progPnl = New-Object System.Windows.Forms.TableLayoutPanel
$progPnl.Dock = 'Fill'
$progPnl.BackColor = $clrBg
$progPnl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
$progPnl.ColumnCount = 2
$progPnl.RowCount = 2
$progPnl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$progPnl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 56)))  | Out-Null
$progPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 28))) | Out-Null
$progPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 16))) | Out-Null
$tbl.Controls.Add($progPnl, 0, 3)

$lblStep = New-Object System.Windows.Forms.Label
$lblStep.Text = (T 'hint.ready')
$lblStep.Font = $fSmall
$lblStep.ForeColor = $clrMuted
$lblStep.AutoSize = $false
$lblStep.Dock = 'Fill'
$lblStep.TextAlign = 'MiddleLeft'
$progPnl.Controls.Add($lblStep, 0, 0)

$lblPercent = New-Object System.Windows.Forms.Label
$lblPercent.Text = '0%'
$lblPercent.Font = $fSmall
$lblPercent.ForeColor = $clrMuted
$lblPercent.AutoSize = $false
$lblPercent.Dock = 'Fill'
$lblPercent.TextAlign = 'MiddleRight'
$progPnl.Controls.Add($lblPercent, 1, 0)

$bar = New-Object System.Windows.Forms.Panel
$bar.Dock = 'Fill'
$bar.BackColor = $clrBg
$bar.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
$bar.Tag = [double]0
$bar.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $w = $s.Width; $h = $s.Height
    if ($w -le 2 -or $h -le 2) { return }
    $path = Get-RoundPath -Rect (New-Object System.Drawing.Rectangle(0, 0, ($w - 1), ($h - 1))) -Radius 5
    $brBg = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml('#20252f'))
    $g.FillPath($brBg, $path)
    $pct = [double]$s.Tag
    if ($pct -gt 0) {
        $fw = [int]($w * $pct / 100)
        if ($fw -lt 4) { $fw = 4 }
        if ($fw -gt $w) { $fw = $w }
        $path2 = Get-RoundPath -Rect (New-Object System.Drawing.Rectangle(0, 0, ($fw - 1), ($h - 1))) -Radius 5
        $br = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml('#3fb968'))
        $g.FillPath($br, $path2)
        $br.Dispose(); $path2.Dispose()
    }
    $brBg.Dispose(); $path.Dispose()
})
$progPnl.Controls.Add($bar, 0, 1)
$progPnl.SetColumnSpan($bar, 2)

# ---- таблица стратегий ----------------------------------------------------
$gridPnl = New-Object System.Windows.Forms.TableLayoutPanel
$gridPnl.Dock = 'Fill'
$gridPnl.BackColor = $clrBg
$gridPnl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
$gridPnl.ColumnCount = 1
$gridPnl.RowCount = 2
$gridPnl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$gridPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 24))) | Out-Null
$gridPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100))) | Out-Null
$tbl.Controls.Add($gridPnl, 0, 4)

$lblGrid = New-Object System.Windows.Forms.Label
$lblGrid.Text = (T 'sec.strategies')
$lblGrid.Font = $fSmall
$lblGrid.ForeColor = $clrMuted
$lblGrid.Dock = 'Fill'
$lblGrid.TextAlign = 'MiddleLeft'
$gridPnl.Controls.Add($lblGrid, 0, 0)

$dgv = New-Object System.Windows.Forms.DataGridView
$dgv.Dock = 'Fill'
$dgv.BackgroundColor = $clrCard
$dgv.BorderStyle = 'None'
$dgv.GridColor = $clrLine
$dgv.CellBorderStyle = 'SingleHorizontal'
$dgv.RowHeadersVisible = $false
$dgv.AllowUserToAddRows = $false
$dgv.AllowUserToDeleteRows = $false
$dgv.AllowUserToResizeRows = $false
$dgv.ReadOnly = $true
$dgv.MultiSelect = $false
$dgv.SelectionMode = 'FullRowSelect'
$dgv.EnableHeadersVisualStyles = $false
$dgv.ColumnHeadersHeight = 30
$dgv.ColumnHeadersHeightSizeMode = 'DisableResizing'
$dgv.RowTemplate.Height = 26
$dgv.AutoSizeColumnsMode = 'Fill'
$dgv.ScrollBars = 'Vertical'
$dgv.DefaultCellStyle.BackColor = $clrCard
$dgv.DefaultCellStyle.ForeColor = $clrText
$dgv.DefaultCellStyle.SelectionBackColor = $clrSel
$dgv.DefaultCellStyle.SelectionForeColor = $clrText
$dgv.DefaultCellStyle.Font = $fSmall
$dgv.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding(6, 0, 4, 0)
$dgv.ColumnHeadersDefaultCellStyle.BackColor = $clrCard
$dgv.ColumnHeadersDefaultCellStyle.ForeColor = $clrMuted
$dgv.ColumnHeadersDefaultCellStyle.Font = $fSmall
$dgv.ColumnHeadersDefaultCellStyle.SelectionBackColor = $clrCard

$cols = @(
    @{ Name = 'name'; Key = 'col.name'; Weight = 27; Align = 'Left' },
    @{ Name = 'score'; Key = 'col.score'; Weight = 8; Align = 'Center' },
    @{ Name = 'discord'; Text = 'Discord'; Weight = 8; Align = 'Center' },
    @{ Name = 'youtube'; Text = 'YouTube'; Weight = 8; Align = 'Center' },
    @{ Name = 'google'; Text = 'Google'; Weight = 7; Align = 'Center' },
    @{ Name = 'cloudflare'; Text = 'CF'; Weight = 6; Align = 'Center' },
    @{ Name = 'voice'; Key = 'col.voice'; Weight = 7; Align = 'Center' },
    @{ Name = 'ms'; Key = 'col.ms'; Weight = 8; Align = 'Center' },
    @{ Name = 'status'; Key = 'col.status'; Weight = 21; Align = 'Left' }
)
foreach ($c in $cols) {
    $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $col.Name = $c.Name
    $col.HeaderText = $(if ($c.Key) { T $c.Key } else { $c.Text })
    $col.FillWeight = $c.Weight
    $col.SortMode = 'NotSortable'
    $col.DefaultCellStyle.Alignment = $(if ($c.Align -eq 'Center') { 'MiddleCenter' } else { 'MiddleLeft' })
    [void]$dgv.Columns.Add($col)
}
$gridPnl.Controls.Add($dgv, 0, 1)

$dgv.EnableHeadersVisualStyles = $false
$dgv.ColumnHeadersBorderStyle = 'Single'
$dgv.ColumnHeadersDefaultCellStyle.BackColor = $clrCard
$dgv.ColumnHeadersDefaultCellStyle.ForeColor = $clrMuted
$dgv.ColumnHeadersDefaultCellStyle.SelectionBackColor = $clrCard
$dgv.ColumnHeadersDefaultCellStyle.SelectionForeColor = $clrMuted
$dgv.ColumnHeadersDefaultCellStyle.Font = $fSmall
$dgv.GridColor = $clrLine
$dgv.BackgroundColor = $clrCard

# ---- журнал ---------------------------------------------------------------
$logPnl = New-Object System.Windows.Forms.TableLayoutPanel
$logPnl.Dock = 'Fill'
$logPnl.BackColor = $clrBg
$logPnl.ColumnCount = 1
$logPnl.RowCount = 2
$logPnl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
$logPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 22))) | Out-Null
$logPnl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100))) | Out-Null
$tbl.Controls.Add($logPnl, 0, 5)

$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = (T 'sec.log')
$lblLog.Font = $fSmall
$lblLog.ForeColor = $clrMuted
$lblLog.Dock = 'Fill'
$lblLog.TextAlign = 'MiddleLeft'
$logPnl.Controls.Add($lblLog, 0, 0)

$txtLog = New-Object System.Windows.Forms.RichTextBox
$txtLog.Dock = 'Fill'
$txtLog.BackColor = (C '#0b0d11')
$txtLog.ForeColor = $clrMuted
$txtLog.BorderStyle = 'None'
$txtLog.Font = $fMono
$txtLog.ReadOnly = $true
$txtLog.WordWrap = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.DetectUrls = $false
$logPnl.Controls.Add($txtLog, 0, 1)

# двойная буферизация для всех контейнеров с кастомной отрисовкой
foreach ($c in @($form, $tbl, $header, $statusPnl, $progPnl, $gridPnl, $logPnl, $btnBar, $bar)) {
    try { $dbProp.SetValue($c, $true) } catch { }
}

# ============================================================================
#  Логика интерфейса
# ============================================================================
function Append-LogLine {
    param($Entry)
    if (-not $Entry) { return }
    $color = $script:clrMuted
    switch ($Entry.Level) {
        'ok'    { $color = $script:clrGreen }
        'warn'  { $color = $script:clrWarn }
        'error' { $color = $script:clrRed }
    }
    $line = ('{0}  {1}' -f $Entry.Time.ToString('HH:mm:ss'), $Entry.Text) + "`r`n"
    $txtLog.SelectionStart = $txtLog.TextLength
    $txtLog.SelectionColor = $color
    $txtLog.AppendText($line)
    $txtLog.SelectionStart = $txtLog.TextLength
    $txtLog.ScrollToCaret()
}

function Update-StatusCard {
    # читаем настройки локально: раньше здесь затирался $script:Settings
    # и выбранный язык/галочки терялись при следующем сохранении
    $s = $script:Settings
    try { $s = Get-Settings } catch { }
    $st = Get-ZapretStatus -Root $script:ZapretRoot

    $title = T 'state.stopped'
    $color = $script:clrRed
    if ($st.Running) { $title = T 'state.running'; $color = $script:clrGreen }
    if (-not $st.Admin) { $title = T 'state.noadmin'; $color = $script:clrWarn }

    $parts = @()
    if ($st.Strategy) { $parts += ((T 'state.strategy') + ': ' + $st.Strategy) }
    if ($st.ServiceExists) { $parts += ((T 'state.service') + ': ' + $st.ServiceStatus) }
    else { $parts += (T 'state.notinstalled') }
    if ($st.WinwsPid -gt 0) { $parts += ('PID ' + $st.WinwsPid) }
    if ($st.Uptime) { $parts += ((T 'state.uptime') + ' ' + $st.Uptime) }

    $detail2 = ''
    if ($s.lastScanTime) {
        $detail2 = T 'state.lastscan' @($s.lastScanTime, $s.lastScanScore)
    }
    if (-not $script:ZapretRoot) {
        $parts = @(T 'state.nofolder')
        $detail2 = ''
    }

    $statusPnl.Tag = @{ Title = $title; Color = $color; Detail = ($parts -join '   ·   '); Detail2 = $detail2 }
    $statusPnl.Invalidate()
}

function Set-UiBusy {
    param([bool]$Busy)
    foreach ($b in @($btnAuto, $btnRestart, $btnStop, $btnCheck, $btnApply, $btnRollback, $btnFolder)) { $b.Enabled = -not $Busy }
    $chkAuto.Enabled = -not $Busy
    $chkDeep.Enabled = -not $Busy
    $cmbLang.Enabled = -not $Busy
    if ($Busy) { $form.Cursor = [System.Windows.Forms.Cursors]::AppStarting } else { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
}

function Rebuild-Grid {
    $rows = @($script:Job.Rows)
    $dgv.SuspendLayout()
    $dgv.Rows.Clear()
    foreach ($r in $rows) {
        $voiceCode = [string]$r.Voice
        $voiceText = ''
        if ($voiceCode -eq 'ok') { $voiceText = (T 'voice.ok') }
        elseif ($voiceCode -eq 'no') { $voiceText = (T 'voice.no') }
        $idx = $dgv.Rows.Add([string]$r.Name, [string]$r.Score, [string]$r.Discord, [string]$r.YouTube,
                             [string]$r.Google, [string]$r.Cloudflare, $voiceText, [string]$r.Ms, [string]$r.Status)
        $row = $dgv.Rows[$idx]
        switch ([string]$r.State) {
            'ok'      { $row.DefaultCellStyle.ForeColor = $script:clrGreen }
            'warn'    { $row.DefaultCellStyle.ForeColor = $script:clrWarn }
            'fail'    { $row.DefaultCellStyle.ForeColor = $script:clrRed }
            'running' { $row.DefaultCellStyle.ForeColor = $script:clrBlue; $row.DefaultCellStyle.BackColor = $script:clrSel }
            default   { $row.DefaultCellStyle.ForeColor = $script:clrMuted }
        }
        if ($voiceCode -eq 'ok') { $row.Cells[6].Style.ForeColor = $script:clrGreen }
        elseif ($voiceCode -eq 'no') { $row.Cells[6].Style.ForeColor = $script:clrRed }
    }
    $dgv.ResumeLayout()
}

function Apply-Language {
    $lblTitle.Text = T 'app.title'
    $lblSub.Text = (T 'app.subtitle') + '   ·   ' + (T 'app.version' @($script:AppVersion))

    $btnAuto.Text = T 'btn.auto'
    $btnRestart.Text = T 'btn.restart'
    $btnStop.Text = T 'btn.stop'
    $btnCheck.Text = T 'btn.check'
    $btnApply.Text = T 'btn.apply'
    $btnRollback.Text = T 'btn.rollback'
    $btnFolder.Text = T 'btn.folder'
    $chkAuto.Text = T 'chk.apply'
    $chkDeep.Text = T 'chk.deep'
    $lblGrid.Text = T 'sec.strategies'
    $lblLog.Text = T 'sec.log'

    foreach ($c in $cols) {
        if ($c.Key) { $dgv.Columns[$c.Name].HeaderText = T $c.Key }
    }
    if (-not $script:Job.Busy) {
        $lblStep.Text = $(if (@($script:Job.Rows).Count -gt 0) { T 'hint.select' } else { T 'hint.ready' })
    }
    Update-StatusCard
    Rebuild-Grid
}

function Get-RowByIndex {
    param([int]$Index)
    $rows = @($script:Job.Rows)
    if ($Index -ge 0 -and $Index -lt $rows.Count) { return $rows[$Index] }
    return $null
}

function Show-RowDetails {
    param($Row)

    $d = New-Object System.Windows.Forms.Form
    $d.Text = T 'details.title' @($Row.Name)
    $d.Size = New-Object System.Drawing.Size(680, 470)
    $d.MinimumSize = New-Object System.Drawing.Size(520, 360)
    $d.StartPosition = 'CenterParent'
    $d.BackColor = $clrBg
    $d.ForeColor = $clrText
    $d.Font = $fSmall
    $d.Add_Load({ try { [ZapretAuto.Dwm]::DarkTitle($this.Handle) } catch { } })

    $lay = New-Object System.Windows.Forms.TableLayoutPanel
    $lay.Dock = 'Fill'
    $lay.ColumnCount = 1
    $lay.RowCount = 3
    $lay.Padding = New-Object System.Windows.Forms.Padding(14, 12, 14, 12)
    $lay.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100))) | Out-Null
    $lay.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 34)))  | Out-Null
    $lay.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))  | Out-Null
    $lay.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 52)))  | Out-Null
    $d.Controls.Add($lay)

    $head = New-Object System.Windows.Forms.Label
    $head.Dock = 'Fill'
    $head.ForeColor = $clrMuted
    $head.TextAlign = 'MiddleLeft'
    $head.Text = (('{0}: {1}   ·   {2} {3}   ·   {4} {5}') -f (T 'col.score'), $Row.Score, (T 'col.voice'), $(if ($Row.Voice -eq 'ok') { T 'voice.ok' } elseif ($Row.Voice -eq 'no') { T 'voice.no' } else { '—' }), (T 'col.ms'), $Row.Ms)
    $lay.Controls.Add($head, 0, 0)

    $detailRows = @()
    if ($Row.PSObject.Properties.Name -contains 'Detail') { $detailRows = @($Row.Detail) }

    if ($detailRows.Count -eq 0) {
        $empty = New-Object System.Windows.Forms.Label
        $empty.Dock = 'Fill'
        $empty.ForeColor = $clrMuted
        $empty.TextAlign = 'MiddleCenter'
        $empty.Text = (T 'details.empty')
        $lay.Controls.Add($empty, 0, 1)
    } else {
        $dg = New-Object System.Windows.Forms.DataGridView
        $dg.Dock = 'Fill'
        $dg.BackgroundColor = $clrCard
        $dg.BorderStyle = 'None'
        $dg.GridColor = $clrLine
        $dg.CellBorderStyle = 'SingleHorizontal'
        $dg.RowHeadersVisible = $false
        $dg.AllowUserToAddRows = $false
        $dg.AllowUserToDeleteRows = $false
        $dg.AllowUserToResizeRows = $false
        $dg.ReadOnly = $true
        $dg.EnableHeadersVisualStyles = $false
        $dg.ColumnHeadersHeight = 28
        $dg.ColumnHeadersHeightSizeMode = 'DisableResizing'
        $dg.RowTemplate.Height = 26
        $dg.AutoSizeColumnsMode = 'Fill'
        $dg.ScrollBars = 'Vertical'
        $dg.DefaultCellStyle.BackColor = $clrCard
        $dg.DefaultCellStyle.ForeColor = $clrText
        $dg.DefaultCellStyle.SelectionBackColor = $clrSel
        $dg.DefaultCellStyle.Font = $fSmall
        $dg.ColumnHeadersDefaultCellStyle.BackColor = $clrCard
        $dg.ColumnHeadersDefaultCellStyle.ForeColor = $clrMuted
        $dg.ColumnHeadersDefaultCellStyle.Font = $fSmall

        foreach ($spec in @(
            @{ N = 't'; W = 40; H = 'details.col.target'; A = 'MiddleLeft' },
            @{ N = 's'; W = 14; H = 'details.col.state'; A = 'MiddleCenter' },
            @{ N = 'm'; W = 12; H = 'details.col.ms'; A = 'MiddleCenter' },
            @{ N = 'r'; W = 34; H = 'details.col.reason'; A = 'MiddleLeft' })) {
            $cc = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
            $cc.Name = $spec.N
            $cc.HeaderText = (T $spec.H)
            $cc.FillWeight = $spec.W
            $cc.SortMode = 'NotSortable'
            $cc.DefaultCellStyle.Alignment = $spec.A
            [void]$dg.Columns.Add($cc)
        }
        foreach ($item in $detailRows) {
            $state = $(if ($item.Ok) { T 'report.ok' } else { T 'report.fail' })
            $reason = $(if ($item.Reason) { Get-ReasonText $item.Reason } else { '' })
            $label = $(if ($item.PSObject.Properties.Name -contains 'Label' -and $item.Label) { $item.Label } else { $item.Name })
            $i = $dg.Rows.Add($label, $state, $item.Ms, $reason)
            if (-not $item.Ok) { $dg.Rows[$i].DefaultCellStyle.ForeColor = $clrRed }
        }
        $lay.Controls.Add($dg, 0, 1)
        try { $dbProp.SetValue($dg, $true) } catch { }
    }

    $btnRow = New-Object System.Windows.Forms.FlowLayoutPanel
    $btnRow.Dock = 'Fill'
    $btnRow.FlowDirection = 'RightToLeft'
    $btnRow.WrapContents = $false
    $btnRow.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $lay.Controls.Add($btnRow, 0, 2)

    $bClose = New-ActionButton -Text (T 'btn.close') -Width 110 -Height 34 -Back $clrBtn -Fore $clrText -Hover $clrBtnHi -Bold $false
    $bClose.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 0)
    $bApply = New-ActionButton -Text (T 'details.apply') -Width 150 -Height 34 -Back $clrGreen -Fore (C '#06220f') -Hover (C '#4ecb78')
    $bApply.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
    $btnRow.Controls.Add($bClose)
    $btnRow.Controls.Add($bApply)

    $script:DetailsRow = $Row
    $script:DetailsApplied = $false
    $bClose.Add_Click({ $this.FindForm().Close() | Out-Null })
    $bApply.Add_Click({ $script:DetailsApplied = $true; $this.FindForm().Close() | Out-Null })

    [void]$d.ShowDialog($form)
    $d.Dispose()

    if ($script:DetailsApplied) {
        $script:DetailsApplied = $false
        $pick = $script:DetailsRow
        $script:DetailsRow = $null
        Invoke-ApplyStrategy -File $pick.File -Name $pick.Name
    }
}

function Invoke-ApplyStrategy {
    param([string]$File, [string]$Name)
    if (-not $File) { return }
    $r = [System.Windows.Forms.MessageBox]::Show((T 'dlg.apply.text' @($Name)), (T 'dlg.apply.title'), 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Start-BackgroundJob -Status (T 'scan.install.step' @($Name)) -BodyText $script:BodyApply -Extra @{ File = $File; Strategy = $Name }
}

function Start-BackgroundJob {
    param([string]$Status, [string]$BodyText, [hashtable]$Extra)

    if ($script:Job.Busy) { return }
    if (-not $script:ZapretRoot) {
        [System.Windows.Forms.MessageBox]::Show((T 'dlg.nofolder.text'), (T 'dlg.stop.title'), 'OK', 'Warning') | Out-Null
        return
    }

    $script:Job.Log.Clear()
    $script:Job.Rows.Clear()
    $script:Job.Version++
    $script:Job.Progress = 0
    $script:Job.StatusText = $Status
    $script:Job.Busy = $true
    $script:Job.Finished = $false
    $script:Job.Error = ''
    $script:Job.Result = $null
    $script:Job.Apply = [bool]$chkAuto.Checked
    $script:LogIndex = 0
    $script:UiVersion = -1
    $script:JobDoneHandled = $false
    $script:LastStatus = ''
    $script:LastProgress = -1
    $bar.Tag = [double]0
    $bar.Invalidate()
    $txtLog.Clear()

    Set-UiBusy $true

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs

    $ctx = @{
        EngineDir  = $script:EngineDir
        ZapretRoot = $script:ZapretRoot
        AppRoot    = $script:AppRootPath
        BodyText   = $BodyText
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $ctx[$k] = $Extra[$k] } }

    [void]$ps.AddScript(@'
param($job, $ctx)
$ErrorActionPreference = 'Stop'
try {
    . (Join-Path $ctx.EngineDir 'core.ps1')
    . (Join-Path $ctx.EngineDir 'scan.ps1')
    $body = [scriptblock]::Create($ctx.BodyText)
    & $body $job $ctx
} catch {
    $job.Error = $_.Exception.Message
    $job.Log.Add([pscustomobject]@{ Time = (Get-Date); Text = ('! ' + $_.Exception.Message); Level = 'error' }) | Out-Null
} finally {
    $job.Busy = $false
    $job.Finished = $true
}
'@).AddArgument($script:Job).AddArgument($ctx)

    $script:Job.PowerShell = $ps
    $script:Job.Runspace = $rs
    [void]$ps.BeginInvoke()
}

function On-JobDone {
    $j = $script:Job
    Set-UiBusy $false
    try {
        if ($j.PowerShell) { $j.PowerShell.Dispose() }
        if ($j.Runspace) { $j.Runspace.Close(); $j.Runspace.Dispose() }
    } catch { }
    $j.PowerShell = $null
    $j.Runspace = $null

    Update-StatusCard
    if (@($j.Rows).Count -gt 0 -and -not $j.Error) { $lblStep.Text = T 'hint.select' }

    if ($j.Error) {
        [System.Windows.Forms.MessageBox]::Show($j.Error, (T 'dlg.error.title'), 'OK', 'Error') | Out-Null
        return
    }

    $res = $j.Result
    if ($res -and $res.PSObject.Properties.Name -contains 'Winner' -and $res.Winner) {
        if ($res.Applied) {
            $lblStep.Text = T 'log.done.strategy' @($res.Winner)
        } else {
            $lblStep.Text = T 'log.best.only' @($res.Winner)
        }
    }
}

function Refresh-FromJob {
    $j = $script:Job
    if (-not $j) { return }
    if ($script:DebugLog) {
        try { Add-Content -LiteralPath $script:DebugLog -Value ('tick idx={0} count={1} busy={2} fin={3} ver={4}' -f $script:LogIndex, $j.Log.Count, $j.Busy, $j.Finished, $j.Version) } catch { }
    }

    if ([double]$j.Progress -ne $script:LastProgress) {
        $script:LastProgress = [double]$j.Progress
        $bar.Tag = [double]$j.Progress
        $bar.Invalidate()
        $lblPercent.Text = ('{0}%' -f [int]$j.Progress)
    }

    if ([string]$j.StatusText -ne $script:LastStatus) {
        $script:LastStatus = [string]$j.StatusText
        $lblStep.Text = [string]$j.StatusText
    }

    if ($j.Version -ne $script:UiVersion) {
        $script:UiVersion = $j.Version
        Rebuild-Grid
    }

    while ($script:LogIndex -lt $j.Log.Count) {
        $entry = $j.Log[$script:LogIndex]
        $script:LogIndex++
        Append-LogLine $entry
    }

    if ($j.Finished -and -not $script:JobDoneHandled) {
        $script:JobDoneHandled = $true
        On-JobDone
    }
}

# ---- тексты фоновых заданий ----------------------------------------------
$bodyScan = @'
param($job, $ctx)
Start-AutoScan -Sync $job -Context $ctx
'@

$bodyRestart = @'
param($job, $ctx)
$job.StatusText = T 'log.restarting'
Write-JobLog $job (T 'log.restarting')
$ok = Restart-ZapretService -Root $ctx.ZapretRoot -Sync $job
$job.Result = [pscustomobject]@{ Applied = $ok }
'@

$bodyStop = @'
param($job, $ctx)
$job.StatusText = T 'log.stopping'
Stop-ZapretAll -Sync $job | Out-Null
Write-JobLog $job (T 'log.stopped') 'ok'
$job.Result = [pscustomobject]@{ Applied = $false }
'@

$bodyApply = @'
param($job, $ctx)
$job.StatusText = T 'scan.install.step' @($ctx.Strategy)
Install-ZapretService -Root $ctx.ZapretRoot -StrategyFile $ctx.File -Sync $job | Out-Null
$s = Get-Settings
$s.lastStrategy = $ctx.File
$s.lastScanBest = $ctx.File
Save-Settings $s
Write-JobLog $job (T 'log.applied.manual' @($ctx.Strategy)) 'ok'
$job.Result = [pscustomobject]@{ Applied = $true }
'@

$bodyCheck = @'
param($job, $ctx)
$root = $ctx.ZapretRoot
$s = Get-Settings
$deep = [bool]$s.deep
$timeout = 6
if ($deep) { $timeout = 4 } elseif ($s.timeoutSec) { $timeout = [int]$s.timeoutSec }
$job.StatusText = T 'log.checking'
$targets = Get-TargetList -Root $root
$pool = New-ProbePool -Max 12
$sum = $null
$voice = $null
try {
    $res = Invoke-StrategyProbe -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep
    $sum = Get-ScoreSummary -Results $res
    foreach ($r in $res) {
        $line = '{0,-26} {1,-10} {2}' -f $r.Name, $r.Class, $(if ($r.Ok) { 'ok' } else { (Get-ReasonText $r.Reason) })
        Write-JobLog $job $line $(if ($r.Ok) { 'info' } else { 'warn' })
    }
    Write-JobLog $job (T 'log.check.summary' @($sum.Score, $sum.AvgMs, $(if ($deep) { T 'mode.deep' } else { T 'mode.normal' }))) $(if ($sum.AllOk) { 'ok' } else { 'warn' })

    $job.StatusText = T 'log.checking.voice'
    $voice = Invoke-VoiceProbe -Pool $pool -TimeoutMs 5000
    Write-JobLog $job (T 'log.voice' @((Format-VoiceText $voice))) $(if ($voice.Ok) { 'ok' } else { 'warn' })
} finally {
    Close-ProbePool $pool
}
$job.Result = [pscustomobject]@{ Applied = $false; Summary = $sum; Voice = $voice }
$job.StatusText = T 'log.check.done' @($sum.Score, $(if ($voice) { $(if ($voice.Ok) { T 'voice.ok' } else { T 'voice.no' }) } else { '-' }))
$job.Progress = 100
'@

$bodyRollback = @'
param($job, $ctx)
$s = Get-Settings
if (-not $s.previousStrategy) { throw (T 'log.rollback.nothing') }
$bat = Join-Path $ctx.ZapretRoot $s.previousStrategy
if (-not (Test-Path -LiteralPath $bat)) { throw (T 'log.rollback.missing' @($s.previousStrategy)) }
$job.StatusText = T 'log.rollback.do' @($s.previousStrategy)
Install-ZapretService -Root $ctx.ZapretRoot -StrategyFile $s.previousStrategy -Sync $job | Out-Null
$s.lastStrategy = $s.previousStrategy
$s.previousStrategy = ''
Save-Settings $s
Write-JobLog $job (T 'log.rollback.done' @($s.lastStrategy)) 'ok'
$job.Result = [pscustomobject]@{ Applied = $true }
'@

# ---- обработчики ----------------------------------------------------------
$btnAuto.Add_Click({
    $script:Settings.autoApply = [bool]$chkAuto.Checked
    $script:Settings.deep = [bool]$chkDeep.Checked
    Save-Settings $script:Settings
    Start-BackgroundJob -Status (T 'hint.preparing') -BodyText $script:BodyScan
})

$btnRestart.Add_Click({
    Start-BackgroundJob -Status (T 'log.restarting') -BodyText $script:BodyRestart
})

$btnStop.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show((T 'dlg.stop.text'), (T 'dlg.stop.title'), 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Start-BackgroundJob -Status (T 'log.stopping') -BodyText $script:BodyStop
})

$btnCheck.Add_Click({
    Start-BackgroundJob -Status (T 'log.checking') -BodyText $script:BodyCheck
})

$btnApply.Add_Click({
    if ($dgv.SelectedRows.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show((T 'dlg.select.row'), (T 'dlg.apply.title'), 'OK', 'Information') | Out-Null
        return
    }
    $row = Get-RowByIndex -Index $dgv.SelectedRows[0].Index
    if ($row) { Invoke-ApplyStrategy -File $row.File -Name $row.Name }
})

$btnRollback.Add_Click({
    Start-BackgroundJob -Status (T 'log.rollback.do' @('...')) -BodyText $script:BodyRollback
})

$btnFolder.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = (T 'dlg.folder.desc')
    if ($script:ZapretRoot) { $dlg.SelectedPath = $script:ZapretRoot }
    if ($dlg.ShowDialog() -eq 'OK') {
        if (Test-ZapretRoot $dlg.SelectedPath) {
            $script:ZapretRoot = $dlg.SelectedPath.TrimEnd('\')
            $script:Settings.zapretRoot = $script:ZapretRoot
            Save-Settings $script:Settings
            Update-StatusCard
            Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.folder' @($script:ZapretRoot)); Level = 'ok' })
        } else {
            [System.Windows.Forms.MessageBox]::Show((T 'dlg.badfolder.text'), (T 'dlg.stop.title'), 'OK', 'Warning') | Out-Null
        }
    }
})

$dgv.Add_CellDoubleClick({
    param($s, $e)
    if ($e.RowIndex -lt 0) { return }
    $row = Get-RowByIndex -Index $e.RowIndex
    if ($row) { Show-RowDetails -Row $row }
})

$cmbLang.Add_SelectedIndexChanged({
    if ($script:SuppressLang) { return }
    $code = @('ru', 'en', 'zh')[$cmbLang.SelectedIndex]
    if (-not $code) { return }
    Set-Language $code
    $script:Settings.lang = $code
    Save-Settings $script:Settings
    Apply-Language
    Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'app.title') + ' - ' + $code; Level = 'info' })
})

# ---- таймеры --------------------------------------------------------------
$uiTimer = New-Object System.Windows.Forms.Timer
$uiTimer.Interval = 200
$uiTimer.Add_Tick({ Refresh-FromJob })
$uiTimer.Start()

$statusTimer = New-Object System.Windows.Forms.Timer
$statusTimer.Interval = 2500
$statusTimer.Add_Tick({
    if (-not $script:Job.Busy) { Update-StatusCard }
})
$statusTimer.Start()

# при изменении размера перерисовываем кастомные панели целиком
$form.Add_Resize({
    try {
        $statusPnl.Invalidate()
        $bar.Invalidate()
        $tbl.Invalidate($true)
    } catch { }
})

# ---- закрытие -------------------------------------------------------------
$form.Add_FormClosing({
    param($s, $e)
    if ($script:Job.Busy) {
        $r = [System.Windows.Forms.MessageBox]::Show((T 'dlg.closebusy.text'), (T 'dlg.stop.title'), 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true; return }
        try { if ($script:Job.PowerShell) { $script:Job.PowerShell.Stop() } } catch { }
        Start-Sleep -Milliseconds 600
        try { Stop-ZapretAll -Sync $null | Out-Null } catch { }
        try {
            Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.aborted'); Level = 'warn' })
        } catch { }
    }
    try {
        $s2 = $script:Settings
        $s2.uiLeft = $s.Location.X
        $s2.uiTop = $s.Location.Y
        Save-Settings $s2
    } catch { }
})

# ---- старт ----------------------------------------------------------------
$script:SuppressLang = $true
$langIndex = @('ru', 'en', 'zh').IndexOf($script:Settings.lang)
if ($langIndex -lt 0) { $langIndex = 0 }
$cmbLang.SelectedIndex = $langIndex
$script:SuppressLang = $false

Apply-Language
Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.started'); Level = 'ok' })
if ($script:ZapretRoot) {
    $cnt = @(Get-StrategyFiles -Root $script:ZapretRoot).Count
    Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.folder' @($script:ZapretRoot)); Level = 'info' })
    Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.strategies' @($cnt)); Level = 'info' })
} else {
    Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.nofolder'); Level = 'warn' })
}
if (-not (Test-IsAdmin)) {
    Append-LogLine ([pscustomobject]@{ Time = (Get-Date); Text = (T 'log.noadmin'); Level = 'error' })
}

# ---- автотест интерфейса (служебный режим) --------------------------------
if ($AutoRun) {
    $autoTimer = New-Object System.Windows.Forms.Timer
    $autoTimer.Interval = 800
    $autoTimer.Add_Tick({
        $autoTimer.Stop()
        switch ($AutoRun) {
            'check'   { $btnCheck.PerformClick() }
            'restart' { $btnRestart.PerformClick() }
            'scan'    { $btnAuto.PerformClick() }
            'lang_en' { $cmbLang.SelectedIndex = 1 }
            'lang_zh' { $cmbLang.SelectedIndex = 2 }
            'lang_ru' { $cmbLang.SelectedIndex = 0 }
            'details' {
                $script:Job.Rows.Clear()
                $script:Job.Rows.Add([pscustomobject]@{
                    Name = 'general (ALT).bat'; File = 'general (ALT).bat'; Score = 89; AllOk = $false
                    Discord = '4/4'; YouTube = '3/4'; Google = '2/2'; Cloudflare = '2/2'; Voice = 'ok'; Ms = 705
                    Status = (T 'row.failed.list' @('YouTubeShort')); State = 'warn'
                    Detail = @(
                        [pscustomobject]@{ Name = 'DiscordMain'; Label = 'DiscordMain'; Ok = $true; Ms = 470; Reason = $null },
                        [pscustomobject]@{ Name = 'YouTubeWeb'; Label = 'YouTubeWeb'; Ok = $true; Ms = 810; Reason = $null },
                        [pscustomobject]@{ Name = 'YouTubeShort'; Label = 'YouTubeShort'; Ok = $false; Ms = 0; Reason = 'timeout' },
                        [pscustomobject]@{ Name = 'GoogleGstatic'; Label = 'GoogleGstatic'; Ok = $true; Ms = 520; Reason = $null }
                    )
                }) | Out-Null
                $script:Job.Version++
                Rebuild-Grid
                Show-RowDetails -Row $script:Job.Rows[0]
            }
            'demo' {
                $n = 0
                foreach ($nm in @('general.bat', 'general (ALT).bat', 'general (ALT2).bat', 'general (ALT3).bat', 'general (ALT4).bat', 'general (EXP).bat')) {
                    $n++
                    $state = 'fail'; if ($n -eq 2) { $state = 'ok' } elseif ($n -eq 3) { $state = 'warn' }
                    $script:Job.Rows.Add([pscustomobject]@{
                        Name = $nm; File = $nm; Score = (30 + $n * 12); AllOk = ($n -eq 2)
                        Discord = '4/4'; YouTube = '3/4'; Google = '2/2'; Cloudflare = '2/2'
                        Voice = $(if ($n -eq 2) { 'ok' } else { 'no' })
                        Ms = (500 + $n * 90); Status = (T 'demo.status'); State = $state; Detail = @()
                    }) | Out-Null
                }
                $script:Job.Version++
                $script:Job.Progress = 42
                $script:Job.StatusText = T 'scan.quick.step' @(6, 22, 'general (ALT4).bat')
            }
        }
    })
    $autoTimer.Start()
}

# ---- скриншот для самопроверки -------------------------------------------
if ($ScreenshotPath) {
    $shotTimer = New-Object System.Windows.Forms.Timer
    $shotTimer.Interval = $ScreenshotDelayMs
    $shotTimer.Add_Tick({
        $shotTimer.Stop()
        try {
            try { $form.TopMost = $true; $form.Activate() } catch { }
            Start-Sleep -Milliseconds 350
            $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen($form.Location, [System.Drawing.Point]::Empty, $form.Size)
            $bmp.Save($ScreenshotPath, [System.Drawing.Imaging.ImageFormat]::Png)
            $g.Dispose(); $bmp.Dispose()
        } catch { }
        $form.Close()
    })
    $shotTimer.Start()
}

[void]$form.ShowDialog()
