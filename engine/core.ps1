# ============================================================================
#  ZapretAuto - ядро (общая библиотека)
#  Отвечает за: поиск папки zapret, разбор стратегий (.bat -> аргументы winws),
#  установку/удаление/запуск службы "zapret", проверку доступности сервисов.
#  Не содержит интерфейса: используется и из UI, и из фоновых заданий.
# ============================================================================

$script:EngineDir    = $PSScriptRoot
$script:AppRoot      = Split-Path -Parent $PSScriptRoot
$script:StateDir     = Join-Path $script:AppRoot 'state'
$script:LogsDir      = Join-Path $script:AppRoot 'logs'
$script:SettingsPath = Join-Path $script:StateDir 'settings.json'
$script:HistoryPath  = Join-Path $script:StateDir 'history.log'

. (Join-Path $PSScriptRoot 'i18n.ps1')

function Ensure-Directory {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return $true }
    try { New-Item -ItemType Directory -Path $Path -Force | Out-Null; return $true } catch { return $false }
}

# Если папка приложения только для чтения (например, Program Files) -
# складываем настройки и отчёты в LOCALAPPDATA.
if (-not (Ensure-Directory $script:StateDir) -or -not (Ensure-Directory $script:LogsDir)) {
    $base = Join-Path $env:LOCALAPPDATA 'ZapretAuto'
    $script:StateDir     = Join-Path $base 'state'
    $script:LogsDir      = Join-Path $base 'logs'
    $script:SettingsPath = Join-Path $script:StateDir 'settings.json'
    $script:HistoryPath  = Join-Path $script:StateDir 'history.log'
    Ensure-Directory $script:StateDir | Out-Null
    Ensure-Directory $script:LogsDir | Out-Null
}

$script:ServiceName = 'zapret'
$script:AppVersion  = '1.0.0'

# ----------------------------------------------------------------------------
#  Журнал задания (пишет в поток $Sync.Log, который читает интерфейс)
# ----------------------------------------------------------------------------
function Write-JobLog {
    param($Sync, [string]$Text, [string]$Level = 'info')
    # Внимание: проверять именно на $null - пустой ArrayList в PowerShell это $false,
    # из-за чего обычная проверка "if ($Sync.Log)" молча теряет первые записи.
    if ($null -ne $Sync -and $null -ne $Sync.Log) {
        [void]$Sync.Log.Add([pscustomobject]@{ Time = (Get-Date); Text = $Text; Level = $Level })
    }
}

function Write-AppHistory {
    param([string]$Text)
    try {
        $line = ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text)
        Add-Content -LiteralPath $script:HistoryPath -Value $line -Encoding UTF8
    } catch { }
}

# ----------------------------------------------------------------------------
#  Настройки
# ----------------------------------------------------------------------------
function Get-Settings {
    $defaults = [ordered]@{
        zapretRoot        = ''
        lang              = ''
        autoApply         = $true
        deep              = $true
        earlyExit         = $true
        timeoutSec        = 6
        attempts          = 3
        lastStrategy      = ''
        lastScanTime      = ''
        lastScanBest      = ''
        lastScanScore     = 0
        previousStrategy  = ''
        uiLeft            = 0
        uiTop             = 0
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $raw = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @($defaults.Keys)) {
                if ($raw.PSObject.Properties.Name -contains $k -and $null -ne $raw.$k) { $defaults[$k] = $raw.$k }
            }
        } catch { }
    }
    return $defaults
}

function Save-Settings {
    param($Settings)
    try {
        # язык не должен теряться: без него интерфейс откатится на русский
        if ($Settings -and -not $Settings.lang) { $Settings.lang = Get-Language }
        ($Settings | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
    } catch { }
}

# Язык берём из настроек, а если он ещё не выбран - по языку системы.
$script:InitialSettings = Get-Settings
Set-Language ($(if ($script:InitialSettings.lang) { $script:InitialSettings.lang } else { Get-SystemLanguage }))

# ----------------------------------------------------------------------------
#  Права / окружение
# ----------------------------------------------------------------------------
function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-CurlPath {
    $c = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in @("$env:SystemRoot\System32\curl.exe", "$env:SystemRoot\Sysnative\curl.exe")) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return 'curl.exe'
}
$script:CurlPath = Get-CurlPath

# ----------------------------------------------------------------------------
#  Поиск папки zapret
# ----------------------------------------------------------------------------
function Test-ZapretRoot {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $p = $Path.TrimEnd('\')
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    return ((Test-Path -LiteralPath (Join-Path $p 'bin\winws.exe')) -and
            (Test-Path -LiteralPath (Join-Path $p 'service.bat')))
}

function Find-ZapretRoot {
    param([string]$Hint)

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($Hint) { $candidates.Add($Hint) }
    if ($env:ZAPRET_ROOT) { $candidates.Add($env:ZAPRET_ROOT) }

    # 1) рядом с самим приложением - вариант "всё в одной папке"
    $candidates.Add((Join-Path $script:AppRoot 'zapret-discord-youtube-main'))
    $candidates.Add((Join-Path $script:AppRoot 'zapret'))
    try {
        $inner = Get-ChildItem -LiteralPath $script:AppRoot -Directory -Filter 'zapret*' -ErrorAction SilentlyContinue
        foreach ($d in $inner) { $candidates.Add($d.FullName) }
    } catch { }

    # 2) рабочий стол и профиль пользователя
    $desktop = [Environment]::GetFolderPath('Desktop')
    foreach ($base in @($desktop, $env:USERPROFILE)) {
        if ($base) {
            $candidates.Add((Join-Path $base 'zapret-discord-youtube-main'))
            $candidates.Add((Join-Path $base 'zapret'))
        }
    }

    foreach ($c in $candidates) {
        if (Test-ZapretRoot $c) { return (Resolve-Path -LiteralPath $c).Path.TrimEnd('\') }
    }

    # 3) поиск рядом: папка приложения / Desktop / профиль / корни дисков
    $searchRoots = @($script:AppRoot, $desktop, $env:USERPROFILE, 'C:\', 'D:\')
    foreach ($base in $searchRoots) {
        if (-not $base -or -not (Test-Path -LiteralPath $base)) { continue }
        try {
            $dirs = Get-ChildItem -LiteralPath $base -Directory -Filter 'zapret*' -ErrorAction SilentlyContinue
            foreach ($d in $dirs) {
                if (Test-ZapretRoot $d.FullName) { return $d.FullName.TrimEnd('\') }
            }
        } catch { }
    }
    return $null
}

# ----------------------------------------------------------------------------
#  Стратегии
# ----------------------------------------------------------------------------
function Get-StrategyFiles {
    param([string]$Root)
    if (-not (Test-ZapretRoot $Root)) { return @() }
    $files = Get-ChildItem -LiteralPath $Root -Filter '*.bat' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike 'service*' }
    return @($files | Sort-Object { [regex]::Replace($_.Name, '(\d+)', { param($m) $m.Value.PadLeft(8, '0') }) })
}

function Get-GameFilterPorts {
    param([string]$Root)
    $tcp = '12'; $udp = '12'
    $flag = Join-Path $Root 'utils\game_filter.enabled'
    if (Test-Path -LiteralPath $flag) {
        $mode = $null; $ct = $null; $cu = $null
        foreach ($line in (Get-Content -LiteralPath $flag -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*mode\s*=\s*(\S+)') { $mode = $matches[1].ToLower() }
            elseif ($line -match '^\s*tcp\s*=\s*(\S+)') { $ct = $matches[1].Trim() }
            elseif ($line -match '^\s*udp\s*=\s*(\S+)') { $cu = $matches[1].Trim() }
        }
        if ($ct -and $ct -notmatch '^\d+(-\d+)?$') { $ct = $null }
        if ($cu -and $cu -notmatch '^\d+(-\d+)?$') { $cu = $null }
        switch ($mode) {
            'all' { if ($ct) { $tcp = $ct }; if ($cu) { $udp = $cu } }
            'tcp' { if ($ct) { $tcp = $ct }; $udp = '12' }
            'udp' { $tcp = '12'; if ($cu) { $udp = $cu } }
        }
    }
    return [pscustomobject]@{ TCP = $tcp; UDP = $udp }
}

function ConvertTo-ArgList {
    param([string]$CommandText)
    $list = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    $inQuotes = $false
    foreach ($ch in $CommandText.ToCharArray()) {
        if ($ch -eq [char]'"') { $inQuotes = -not $inQuotes; continue }
        if (-not $inQuotes -and [char]::IsWhiteSpace($ch)) {
            if ($sb.Length -gt 0) { $list.Add($sb.ToString()) | Out-Null; [void]$sb.Clear() }
            continue
        }
        [void]$sb.Append($ch)
    }
    if ($sb.Length -gt 0) { $list.Add($sb.ToString()) | Out-Null }
    return , $list.ToArray()
}

# Схлопывает повторные пробелы вне кавычек (в .bat их бывает по два)
function Compress-CommandWhitespace {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    $inQuotes = $false
    $lastWasSpace = $false
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq [char]'"') { $inQuotes = -not $inQuotes; [void]$sb.Append($ch); $lastWasSpace = $false; continue }
        if (-not $inQuotes -and [char]::IsWhiteSpace($ch)) {
            if (-not $lastWasSpace) { [void]$sb.Append(' '); $lastWasSpace = $true }
            continue
        }
        [void]$sb.Append($ch)
        $lastWasSpace = $false
    }
    return $sb.ToString().Trim()
}

function Format-WinwsCommandLine {
    param([string]$Exe, [string[]]$Arguments)
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('"' + $Exe + '"')
    foreach ($a in $Arguments) {
        if ($a -eq '' -or $a -match '[\s"]') { $parts.Add('"' + $a + '"') } else { $parts.Add($a) }
    }
    return ($parts -join ' ')
}

# Разбирает .bat стратегии и собирает готовую командную строку winws.exe
function Expand-BatStrategy {
    param([string]$BatPath)

    $root = Split-Path -Parent $BatPath
    $result = [ordered]@{
        File        = [IO.Path]::GetFileName($BatPath)
        Name        = [IO.Path]::GetFileNameWithoutExtension($BatPath)
        Exe         = Join-Path $root 'bin\winws.exe'
        Args        = @()
        CommandLine = ''
        Error       = $null
    }

    try {
        $bytes = [IO.File]::ReadAllBytes($BatPath)
        # Latin-1: ASCII-часть (командная строка winws) читается без искажений,
        # комментарии на кириллице нам не нужны.
        $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
        $text = $text -replace "`r`n", "`n"
        $text = [regex]::Replace($text, '\^\s*\n', ' ')   # склейка переносов вида " ... ^"

        $line = $null
        foreach ($l in ($text -split "`n")) {
            if ($l -match '(?i)winws\.exe') { $line = $l; break }
        }
        if (-not $line) { throw (T 'err.nowinws') }

        # Берём командную строку начиная с кавычки перед "%BIN%winws.exe".
        # Дальше только текстовая подстановка переменных - ровно так же, как это
        # делает cmd.exe при запуске .bat. Ничего не пересобираем, поэтому
        # кавычки остаются в точности как у авторов zapret.
        $idx = $line.ToLowerInvariant().IndexOf('winws.exe')
        $start = $line.LastIndexOf('"', $idx)
        if ($start -lt 0) { $start = $idx }
        $cmd = $line.Substring($start).Trim()

        $gf = Get-GameFilterPorts -Root $root
        $cmd = $cmd.Replace('%~dp0', $root.TrimEnd('\') + '\')
        $cmd = $cmd.Replace('%BIN%', (Join-Path $root 'bin').TrimEnd('\') + '\')
        $cmd = $cmd.Replace('%LISTS%', (Join-Path $root 'lists').TrimEnd('\') + '\')
        $cmd = $cmd.Replace('%GameFilterTCP%', $gf.TCP)
        $cmd = $cmd.Replace('%GameFilterUDP%', $gf.UDP)

        $unknown = @([regex]::Matches($cmd, '%[A-Za-z_][A-Za-z0-9_]*%') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        if ($unknown.Count -gt 0) {
            throw (T 'err.unknownvars' @(($unknown -join ', ')))
        }

        $cmd = Compress-CommandWhitespace $cmd
        $exeTokenEnd = $cmd.ToLowerInvariant().IndexOf('winws.exe') + 9
        $args = ConvertTo-ArgList $cmd.Substring($exeTokenEnd)
        if (-not $args -or $args.Count -eq 0) { throw (T 'err.noargs') }

        $result.Args = $args
        $result.CommandLine = $cmd
    } catch {
        $result.Error = $_.Exception.Message
    }

    return [pscustomobject]$result
}

# ----------------------------------------------------------------------------
#  Служба Windows "zapret"  (создание через Win32 API - без проблем с кавычками)
# ----------------------------------------------------------------------------
if (-not ('ZapretAuto.Svc' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;

namespace ZapretAuto
{
    public static class Svc
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct SERVICE_STATUS
        {
            public uint dwServiceType;
            public uint dwCurrentState;
            public uint dwControlsAccepted;
            public uint dwWin32ExitCode;
            public uint dwServiceSpecificExitCode;
            public uint dwCheckPoint;
            public uint dwWaitHint;
        }

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr OpenSCManager(string machineName, string databaseName, uint access);

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr CreateService(IntPtr hScm, string name, string displayName,
            uint access, uint serviceType, uint startType, uint errorControl,
            string binaryPath, string loadOrderGroup, IntPtr tagId, string dependencies,
            string accountName, string password);

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr OpenService(IntPtr hScm, string name, uint access);

        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool DeleteService(IntPtr hService);

        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool CloseServiceHandle(IntPtr handle);

        const uint SC_MANAGER_CONNECT = 0x0001;
        const uint SC_MANAGER_CREATE_SERVICE = 0x0002;
        const uint SERVICE_ALL_ACCESS = 0xF01FF;
        const uint DELETE = 0x10000;
        const uint SERVICE_WIN32_OWN_PROCESS = 0x00000010;
        const uint SERVICE_AUTO_START = 0x00000002;
        const uint SERVICE_ERROR_NORMAL = 0x00000001;

        public static void Create(string name, string binaryPath, string displayName)
        {
            IntPtr scm = OpenSCManager(null, null, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE);
            if (scm == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenSCManager");
            IntPtr h = IntPtr.Zero;
            try
            {
                h = CreateService(scm, name, displayName, SERVICE_ALL_ACCESS,
                    SERVICE_WIN32_OWN_PROCESS, SERVICE_AUTO_START, SERVICE_ERROR_NORMAL,
                    binaryPath, null, IntPtr.Zero, null, null, null);
                if (h == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateService");
            }
            finally
            {
                if (h != IntPtr.Zero) CloseServiceHandle(h);
                CloseServiceHandle(scm);
            }
        }

        public static void Delete(string name)
        {
            IntPtr scm = OpenSCManager(null, null, SC_MANAGER_CONNECT);
            if (scm == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenSCManager");
            IntPtr h = IntPtr.Zero;
            try
            {
                h = OpenService(scm, name, DELETE | SERVICE_ALL_ACCESS);
                if (h == IntPtr.Zero)
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err == 1060) return; // служба не установлена - это нормально
                    throw new Win32Exception(err, "OpenService");
                }
                if (!DeleteService(h)) throw new Win32Exception(Marshal.GetLastWin32Error(), "DeleteService");
            }
            finally
            {
                if (h != IntPtr.Zero) CloseServiceHandle(h);
                CloseServiceHandle(scm);
            }
        }
    }
}
'@
}

function Get-ServiceInfo {
    $svc = $null
    try { $svc = Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue } catch { }
    $strategy = $null
    try {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($script:ServiceName)"
        if (Test-Path -LiteralPath $key) {
            $prop = Get-ItemProperty -LiteralPath $key -Name 'zapret-discord-youtube' -ErrorAction SilentlyContinue
            if ($prop) { $strategy = $prop.'zapret-discord-youtube' }
        }
    } catch { }
    $status = 'NotInstalled'
    if ($svc) { $status = $svc.Status.ToString() }
    return [pscustomobject]@{
        Exists   = [bool]$svc
        Status   = $status
        Running  = ($status -eq 'Running')
        Strategy = $strategy
    }
}

function Wait-WinwsGone {
    param([int]$TimeoutSec = 12)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $p = Get-Process -Name 'winws' -ErrorAction SilentlyContinue
        if (-not $p) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return $false
}

function Wait-WinwsStarted {
    param([int]$TimeoutSec = 10)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $p = Get-Process -Name 'winws' -ErrorAction SilentlyContinue
        if ($p) { return $p }
        Start-Sleep -Milliseconds 150
    }
    return $null
}

# Полностью останавливает zapret: службу и любые процессы winws
function Stop-ZapretAll {
    param($Sync, [int]$TimeoutSec = 12)
    $info = Get-ServiceInfo
    if ($info.Exists -and $info.Status -ne 'Stopped') {
        Write-JobLog $Sync (T 'svc.stopping')
        try { Stop-Service -Name $script:ServiceName -Force -ErrorAction Stop } catch {
            Write-JobLog $Sync (T 'svc.stopfail' @($_.Exception.Message)) 'warn'
        }
    }
    Get-Process -Name 'winws' -ErrorAction SilentlyContinue | ForEach-Object {
        try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch { }
    }
    $gone = Wait-WinwsGone -TimeoutSec $TimeoutSec
    if (-not $gone) {
        Get-Process -Name 'winws' -ErrorAction SilentlyContinue | ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch { }
        }
        $gone = Wait-WinwsGone -TimeoutSec 5
    }
    if (-not $gone) { Write-JobLog $Sync (T 'svc.winws.stuck') 'warn' }
    return $gone
}

function Remove-ZapretService {
    param($Sync)
    $info = Get-ServiceInfo
    if (-not $info.Exists) { return }
    Write-JobLog $Sync (T 'svc.delete')
    if ($info.Status -ne 'Stopped') {
        try { Stop-Service -Name $script:ServiceName -Force -ErrorAction Stop } catch { }
    }
    try { [ZapretAuto.Svc]::Delete($script:ServiceName) } catch {
        Write-JobLog $Sync (T 'svc.delete.fail' @($_.Exception.Message)) 'warn'
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 8) {
        if (-not (Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 200
    }
}

# Устанавливает службу со стратегией и запускает её
function Install-ZapretService {
    param([string]$Root, [string]$StrategyFile, $Sync)

    if (-not (Test-IsAdmin)) { throw (T 'svc.install.admin') }

    $bat = Join-Path $Root $StrategyFile
    if (-not (Test-Path -LiteralPath $bat)) { throw (T 'svc.nofile' @($StrategyFile)) }

    $expanded = Expand-BatStrategy -BatPath $bat
    if ($expanded.Error) { throw ($StrategyFile + ': ' + $expanded.Error) }

    Write-JobLog $Sync (T 'svc.install' @($expanded.Name))
    Stop-ZapretAll -Sync $Sync | Out-Null
    Remove-ZapretService -Sync $Sync

    [ZapretAuto.Svc]::Create($script:ServiceName, $expanded.CommandLine, 'zapret')

    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($script:ServiceName)"
    try {
        New-ItemProperty -LiteralPath $key -Name 'zapret-discord-youtube' -Value $expanded.Name -PropertyType String -Force | Out-Null
        New-ItemProperty -LiteralPath $key -Name 'Description' -Value 'Zapret DPI bypass software' -PropertyType String -Force | Out-Null
    } catch {
        Write-JobLog $Sync (T 'svc.regfail' @($_.Exception.Message)) 'warn'
    }

    Write-JobLog $Sync (T 'svc.starting')
    try { Start-Service -Name $script:ServiceName -ErrorAction Stop } catch {
        throw (T 'svc.startfail' @($_.Exception.Message))
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 15) {
        $info = Get-ServiceInfo
        if ($info.Running -and (Get-Process -Name 'winws' -ErrorAction SilentlyContinue)) {
            Write-JobLog $Sync (T 'svc.started' @($expanded.Name)) 'ok'
            Write-AppHistory ('applied strategy: ' + $expanded.Name)
            return $true
        }
        Start-Sleep -Milliseconds 250
    }
    throw (T 'svc.notrunning')
}

function Restart-ZapretService {
    param([string]$Root, $Sync)

    if (-not (Test-IsAdmin)) { throw (T 'svc.restart.admin') }

    $info = Get-ServiceInfo
    if ($info.Exists) {
        Write-JobLog $Sync (T 'svc.restarting')
        try {
            Restart-Service -Name $script:ServiceName -Force -ErrorAction Stop
        } catch {
            # Иногда Restart-Service капризничает, если процесс висит - делаем вручную
            try { Stop-Service -Name $script:ServiceName -Force -ErrorAction Stop } catch { }
            Start-Sleep -Milliseconds 500
            Start-Service -Name $script:ServiceName -ErrorAction Stop
        }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt 15) {
            $i2 = Get-ServiceInfo
            if ($i2.Running -and (Get-Process -Name 'winws' -ErrorAction SilentlyContinue)) {
                Write-JobLog $Sync (T 'svc.restart.ok' @($i2.Strategy)) 'ok'
                Write-AppHistory ('service restarted (strategy: ' + $i2.Strategy + ')')
                return $true
            }
            Start-Sleep -Milliseconds 250
        }
        throw (T 'svc.restart.fail')
    }

    # Службы нет - запускаем выбранную стратегию как обычный процесс
    $settings = Get-Settings
    $name = $settings.lastStrategy
    if (-not $name) { $name = $settings.lastScanBest }
    if (-not $name) { throw (T 'svc.nostrategy') }

    $bat = Join-Path $Root $name
    if (-not (Test-Path -LiteralPath $bat)) { throw (T 'svc.nofile' @($name)) }

    Write-JobLog $Sync (T 'svc.standalone.start' @($name))
    Stop-ZapretAll -Sync $Sync | Out-Null
    $env:NO_UPDATE_CHECK = '1'
    Start-Process -FilePath 'cmd.exe' -ArgumentList "/c `"$bat`"" -WorkingDirectory $Root -WindowStyle Hidden | Out-Null
    $proc = Wait-WinwsStarted -TimeoutSec 12
    if (-not $proc) { throw (T 'svc.standalone.fail') }
    Write-JobLog $Sync (T 'svc.standalone.ok') 'ok'
    Write-AppHistory ('manual start: ' + $name)
    return $true
}

function Get-ZapretStatus {
    param([string]$Root)
    $info = Get-ServiceInfo
    $p = @(Get-Process -Name 'winws' -ErrorAction SilentlyContinue)
    $uptime = ''
    if ($p.Count -gt 0) {
        try {
            $start = $p[0].StartTime
            $span = (Get-Date) - $start
            if ($span.TotalHours -ge 1) { $uptime = (T 'time.hm' @([int]$span.TotalHours, $span.Minutes)) }
            else { $uptime = (T 'time.m' @([int]$span.TotalMinutes)) }
        } catch { }
    }
    return [pscustomobject]@{
        Admin         = (Test-IsAdmin)
        ServiceExists = $info.Exists
        ServiceStatus = $info.Status
        ServiceRunning = $info.Running
        Strategy      = $info.Strategy
        WinwsCount    = $p.Count
        WinwsPid      = $(if ($p.Count -gt 0) { $p[0].Id } else { 0 })
        Uptime        = $uptime
        Running       = ($p.Count -gt 0)
    }
}

# ----------------------------------------------------------------------------
#  Цели проверки (utils\targets.txt)
# ----------------------------------------------------------------------------
# ----------------------------------------------------------------------------
#  Голосовой тракт Discord.
#  Без аккаунта нельзя зайти в голосовой канал, но можно проверить два звена,
#  на которых чаще всего и рвётся:
#    1) сигнализация - WebSocket-хендшейк с голосовым шлюзом (ждём HELLO, op 10);
#    2) UDP-канал - реальный STUN Binding Request и ответ с magic cookie
#       (именно STUN-пакеты zapret и подделывает в правилах --filter-l7=stun).
#  Если сигнализация не поднимается или UDP не проходит - голос работать не будет.
# ----------------------------------------------------------------------------
$script:VoiceSource = @'
param([string]$WsUrl, [string[]]$StunHosts, [int]$TimeoutMs)

$wsOk = $false
$wsText = 'noanswer'
$sw = [Diagnostics.Stopwatch]::StartNew()
$ws = $null
$cts = $null
try {
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.CancelAfter($TimeoutMs)
    $ws.ConnectAsync([Uri]$WsUrl, $cts.Token).GetAwaiter().GetResult() | Out-Null
    $buf = New-Object byte[] 2048
    $seg = New-Object System.ArraySegment[byte] -ArgumentList @(,$buf)
    $res = $ws.ReceiveAsync($seg, $cts.Token).GetAwaiter().GetResult()
    $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $res.Count)
    if ($txt -match '"op"\s*:\s*10' -or $txt -match 'heartbeat_interval') {
        $wsOk = $true
        $wsText = 'hello'
    } elseif ($txt) {
        $wsText = 'other'
    }
} catch {
    $wsText = 'nolink'
} finally {
    try { if ($ws) { $ws.Dispose() } } catch { }
    try { if ($cts) { $cts.Dispose() } } catch { }
}
$wsMs = [int]$sw.ElapsedMilliseconds

$stunOk = $false
$stunText = 'noanswer'
$sw2 = [Diagnostics.Stopwatch]::StartNew()
foreach ($h in $StunHosts) {
    $udp = $null
    try {
        $parts = $h.Split(':')
        $hostName = $parts[0]
        $port = [int]$parts[1]
        $req = New-Object byte[] 20
        $req[1] = 1
        $req[4] = 0x21; $req[5] = 0x12; $req[6] = 0xA4; $req[7] = 0x42
        for ($i = 8; $i -lt 20; $i++) { $req[$i] = [byte](Get-Random -Minimum 0 -Maximum 256) }
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = [Math]::Min(1500, $TimeoutMs)
        [void]$udp.Send($req, 20, $hostName, $port)
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$ep)
        if ($resp -and $resp.Length -ge 20 -and $resp[0] -eq 1 -and $resp[1] -eq 1 -and $resp[4] -eq 0x21 -and $resp[5] -eq 0x12) {
            $stunOk = $true
            $stunText = $h
            break
        }
    } catch {
        $stunText = 'noanswer'
    } finally {
        try { if ($udp) { $udp.Dispose() } } catch { }
    }
}
$stunMs = [int]$sw2.ElapsedMilliseconds

[pscustomobject]@{
    Ok        = ($wsOk -and $stunOk)
    WebSocket = $wsOk
    WsText    = $wsText
    WsMs      = $wsMs
    Stun      = $stunOk
    StunText  = $stunText
    StunMs    = $stunMs
}
'@

# Проверка голосового тракта Discord (WS-шлюз + UDP STUN)
function Invoke-VoiceProbe {
    param($Pool, [int]$TimeoutMs = 5000)

    if (-not $Pool) { $Pool = New-ProbePool -Max 2 }
    $spec = @{
        Script  = $script:VoiceSource
        Target  = $null
        Variant = 'voice'
        Args    = @('wss://gateway.discord.gg/?v=9&encoding=json', @('stun.l.google.com:19302', 'stun.cloudflare.com:3478'), $TimeoutMs)
    }
    # @(...) обязателен: функция с одним результатом возвращает сам объект,
    # а у него нет свойства Count - без обёртки проверка ниже всегда ложна.
    $raw = @(Invoke-ProbeJobs -Specs @($spec) -Pool $Pool -TimeoutSec ([int]($TimeoutMs / 1000) + 3))
    if ($raw.Count -gt 0 -and $raw[0].Result) { return $raw[0].Result }

    return [pscustomobject]@{
        Ok = $false; WebSocket = $false; WsText = 'nolink'; WsMs = 0
        Stun = $false; StunText = ''; StunMs = 0
    }
}

function Get-TargetClass {
    param([string]$Name, [string]$Url)
    $s = ("$Name $Url").ToLowerInvariant()
    if ($s -match 'discord') { return 'Discord' }
    if ($s -match 'youtu|googlevideo|ytimg') { return 'YouTube' }
    if ($s -match 'google|gstatic|gmail|gvt') { return 'Google' }
    if ($s -match 'cloudflare|cdnjs|jetbrains') { return 'Cloudflare' }
    return 'Other'
}

function Get-TargetWeight {
    param([string]$Class)
    switch ($Class) {
        'Discord' { return 3 }
        'YouTube' { return 3 }
        'Google' { return 1 }
        'Cloudflare' { return 1 }
        default { return 1 }
    }
}

function Get-TargetList {
    param([string]$Root)

    $file = Join-Path $Root 'utils\targets.txt'
    $list = New-Object System.Collections.Generic.List[object]

    if (Test-Path -LiteralPath $file) {
        foreach ($line in (Get-Content -LiteralPath $file -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*"(.+)"\s*$') {
                $name = $matches[1]
                $val = $matches[2]
                if ($val -like 'PING:*') {
                    $list.Add([pscustomobject]@{
                        Name = $name; Kind = 'ping'; Class = 'DNS'; Weight = 0
                        Url = $null; Ping = ($val -replace '^PING:\s*', '')
                    }) | Out-Null
                } else {
                    $cls = Get-TargetClass -Name $name -Url $val
                    $list.Add([pscustomobject]@{
                        Name = $name; Kind = 'http'; Class = $cls; Weight = (Get-TargetWeight $cls)
                        Url = $val; Ping = ($val -replace '^https?://', '' -replace '/.*$', '')
                    }) | Out-Null
                }
            }
        }
    }

    if ($list.Count -eq 0) {
        $defaults = @(
            @('DiscordMain', 'https://discord.com'),
            @('DiscordGateway', 'https://discord.com/api/v9/gateway'),
            @('DiscordCDN', 'https://cdn.discordapp.com/embed/avatars/0.png'),
            @('YouTubeWeb', 'https://www.youtube.com'),
            @('YouTubeImage', 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg'),
            @('GoogleMain', 'https://www.google.com/generate_204'),
            @('CloudflareWeb', 'https://www.cloudflare.com')
        )
        foreach ($d in $defaults) {
            $cls = Get-TargetClass -Name $d[0] -Url $d[1]
            $list.Add([pscustomobject]@{
                Name = $d[0]; Kind = 'http'; Class = $cls; Weight = (Get-TargetWeight $cls)
                Url = $d[1]; Ping = ($d[1] -replace '^https?://', '' -replace '/.*$', '')
            }) | Out-Null
        }
    }
    return $list.ToArray()
}

# ----------------------------------------------------------------------------
#  Проверка доступности. Скрипт ниже выполняется и в отдельном runspace,
#  поэтому он самодостаточен (только параметры, без внешних функций).
# ----------------------------------------------------------------------------
$script:ProbeSource = @'
param([string]$Url, [int]$TimeoutSec, [string]$Marker, [string[]]$Extra, [int]$RangeBytes, [bool]$Head)

$sw = [Diagnostics.Stopwatch]::StartNew()
$outFile = $null
if ($Marker) { $outFile = [IO.Path]::GetTempFileName() }
$sink = 'NUL'
if ($outFile) { $sink = $outFile }
$rangeVal = '0-' + $RangeBytes
$common = @('-s','--max-time',"$TimeoutSec",'--connect-timeout','3','-L',
            '-w','%{http_code}|%{size_download}|%{time_total}|%{content_type}')
if ($Head) {
    # HEAD как в штатном test zapret.ps1: тело не качаем, ответ приходит быстро
    $a = @('-I','-o',$sink) + $common
} else {
    $a = @('-o',$sink,'--range',$rangeVal) + $common
}
if ($Extra) { $a += $Extra }
$a += $Url
$raw = & curl.exe @a 2>&1
$exit = $LASTEXITCODE
$sw.Stop()
$txt = (@($raw) | ForEach-Object { $_.ToString() }) -join ' '
$code = 0; $size = 0; $ctype = ''
$parts = $txt.Trim() -split '\|'
if ($parts.Count -ge 3) {
    [void][int]::TryParse(($parts[0] -replace '\D', ''), [ref]$code)
    [void][int]::TryParse(($parts[1] -replace '\D', ''), [ref]$size)
    if ($parts.Count -ge 4) { $ctype = $parts[3].Trim() }
}
$ok = $false
$reason = $null
$note = $null
if ($exit -eq 0) {
    # Ответ получен: сервер ответил по HTTP (даже 404 - это нормально, главное,
    # что TLS-соединение установилось и DPI его не сломал).
    if ($code -ge 100) { $ok = $true } else { $reason = 'nohttp' }
    if ($ok -and $code -ge 200 -and $code -lt 300 -and $size -lt 400 -and $ctype -match 'text/html') {
        $note = 'short'
    }
} else {
    switch ($exit) {
        6  { $reason = 'dns' }
        7  { $reason = 'connect' }
        28 { $reason = 'timeout' }
        35 { $reason = 'tls' }
        52 { $reason = 'empty' }
        55 { $reason = 'interrupted' }
        56 { $reason = 'reset' }
        60 { $reason = 'cert' }
        default { $reason = 'other:' + $exit }
    }
}
# Для "решающих" целей дополнительно проверяем, что в теле есть ожидаемый признак
# (например, id видео у страницы видео или JSON {"url":...} у шлюза Discord).
if ($ok -and $Marker) {
    try {
        $body = [IO.File]::ReadAllText($outFile, [Text.Encoding]::UTF8)
        if ($body.IndexOf($Marker, [StringComparison]::Ordinal) -lt 0) {
            $ok = $false
            $reason = 'nocontent'
        }
    } catch {
        $ok = $false
        $reason = 'noload'
    }
}
if ($outFile) { try { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue } catch { } }
[pscustomobject]@{
    Ok = $ok; Code = $code; Size = $size; Ms = [int]$sw.ElapsedMilliseconds
    Reason = $reason; ContentType = $ctype; Note = $note
    Text = $(if ($ok) { "$code" } else { $reason })
}
'@

$script:PingSource = @'
param([string]$Address, [int]$TimeoutMs)
try {
    $p = New-Object System.Net.NetworkInformation.Ping
    $r = $p.Send($Address, $TimeoutMs)
    if ($r.Status -eq 'Success') {
        [pscustomobject]@{ Ok = $true; Ms = [int]$r.RoundtripTime; Reason = $null; Text = "$([int]$r.RoundtripTime) ms" }
    } else {
        [pscustomobject]@{ Ok = $false; Ms = 0; Reason = 'noanswer'; Text = '' }
    }
} catch {
    [pscustomobject]@{ Ok = $false; Ms = 0; Reason = 'noanswer'; Text = '' }
}
'@

function New-ProbePool {
    param([int]$Max = 8)
    $pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $Max))
    $pool.Open()
    return $pool
}

function Close-ProbePool {
    param($Pool)
    if ($Pool) { try { $Pool.Close(); $Pool.Dispose() } catch { } }
}

function Invoke-ProbeSingle {
    param([string]$Url, [int]$TimeoutSec = 6, [string]$Marker = '', [string[]]$Extra = @(), [int]$RangeBytes = 65535, [bool]$Head = $false)
    $sb = [scriptblock]::Create($script:ProbeSource)
    return (& $sb -Url $Url -TimeoutSec $TimeoutSec -Marker $Marker -Extra $Extra -RangeBytes $RangeBytes -Head $Head)
}

# Общий исполнитель: список заданий -> параллельный запуск в пуле runspace.
function Invoke-ProbeJobs {
    param($Specs, $Pool, [int]$TimeoutSec = 6)

    if (-not $Pool) { $Pool = New-ProbePool -Max 12 }

    $jobs = New-Object System.Collections.Generic.List[object]
    foreach ($s in $Specs) {
        $ps = [powershell]::Create().AddScript($s.Script)
        foreach ($arg in $s.Args) { [void]$ps.AddArgument($arg) }
        $ps.RunspacePool = $Pool
        $jobs.Add([pscustomobject]@{ Spec = $s; PS = $ps; Handle = $ps.BeginInvoke() }) | Out-Null
    }

    $out = New-Object System.Collections.Generic.List[object]
    $waitMs = ([Math]::Max(3, $TimeoutSec) + 6) * 1000

    foreach ($j in $jobs) {
        $obj = $null
        try {
            if ($j.Handle -and $j.Handle.AsyncWaitHandle) {
                $done = $j.Handle.AsyncWaitHandle.WaitOne($waitMs)
                if (-not $done) { try { $j.PS.Stop() } catch { } }
            }
            $res = $j.PS.EndInvoke($j.Handle)
            if ($res -and $res.Count -gt 0) { $obj = $res[$res.Count - 1] }
        } catch {
            $obj = $null
        }
        try { $j.PS.Dispose() } catch { }

        if (-not $obj) {
            $obj = [pscustomobject]@{ Ok = $false; Code = 0; Size = 0; Ms = 0; Reason = 'noanswer'; Note = $null; Text = 'noanswer' }
        }
        $out.Add([pscustomobject]@{ Spec = $j.Spec; Result = $obj }) | Out-Null
    }
    return $out.ToArray()
}

function Get-TargetProbeSpec {
    param($Target, [int]$TimeoutSec, [string[]]$Extra = @(), [bool]$Head = $false)
    $marker = ''
    if ($Target.PSObject.Properties.Name -contains 'Marker') { $marker = [string]$Target.Marker }
    if ($Target.PSObject.Properties.Name -contains 'Head' -and $Target.Head) { $Head = $true }
    if ($Head) { $marker = '' }
    $range = 65535
    if ($marker) { $range = 262143 }
    return @{ Script = $script:ProbeSource; Target = $Target; Variant = ''
              Args = @($Target.Url, $TimeoutSec, $marker, $Extra, $range, $Head) }
}

# Проверяет набор целей параллельно. Возвращает массив результатов.
function Invoke-ProbeBatch {
    param($Targets, $Pool, [int]$TimeoutSec = 6)

    $specs = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Targets) {
        if ($t.Kind -eq 'ping') {
            $specs.Add(@{ Script = $script:PingSource; Target = $t; Variant = ''; Args = @($t.Ping, 1000) }) | Out-Null
        } else {
            $specs.Add((Get-TargetProbeSpec -Target $t -TimeoutSec $TimeoutSec)) | Out-Null
        }
    }

    $raw = Invoke-ProbeJobs -Specs $specs.ToArray() -Pool $Pool -TimeoutSec $TimeoutSec
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($r in $raw) {
        $t = $r.Spec.Target
        $o = $r.Result
        $results.Add([pscustomobject]@{
            Name     = $t.Name; Kind = $t.Kind; Class = $t.Class; Weight = $t.Weight; Url = $t.Url
            Ok       = [bool]$o.Ok; Code = $o.Code; Size = $o.Size; Ms = $o.Ms
            Reason   = $o.Reason; Note = $o.Note; Text = $o.Text; Variants = ''
        }) | Out-Null
    }
    return $results.ToArray()
}

# Глубокий замер "как у штатного теста": HTTP/1.1 + принудительный TLS 1.2 и TLS 1.3,
# плюс ping. Цель считается рабочей, если прошёл обычный запрос ИЛИ TLS 1.3
# (именно так ходят современные браузеры и клиент Discord).
function Invoke-DeepProbeBatch {
    param($Targets, $Pool, [int]$TimeoutSec = 4)

    $variants = [ordered]@{
        'HTTP'   = @('--http1.1')
        'TLS1.2' = @('--tlsv1.2', '--tls-max', '1.2')
        'TLS1.3' = @('--tlsv1.3', '--tls-max', '1.3')
    }

    $specs = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Targets) {
        if ($t.Kind -eq 'ping') {
            $specs.Add(@{ Script = $script:PingSource; Target = $t; Variant = ''; Args = @($t.Ping, 1000) }) | Out-Null
            continue
        }
        foreach ($name in $variants.Keys) {
            $spec = Get-TargetProbeSpec -Target $t -TimeoutSec $TimeoutSec -Extra $variants[$name] -Head $true
            $spec.Variant = $name
            $specs.Add($spec) | Out-Null
        }
    }

    $raw = Invoke-ProbeJobs -Specs $specs.ToArray() -Pool $Pool -TimeoutSec $TimeoutSec

    $acc = @{}
    foreach ($r in $raw) {
        $t = $r.Spec.Target
        if (-not $acc.ContainsKey($t.Name)) {
            $acc[$t.Name] = @{ Target = $t; V = @{}; Ms = New-Object System.Collections.Generic.List[int] }
        }
        $acc[$t.Name].V[$r.Spec.Variant] = $r.Result
        if ($r.Result.Ok -and $r.Spec.Variant -ne '') { $acc[$t.Name].Ms.Add([int]$r.Result.Ms) | Out-Null }
    }

    $results = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Targets) {
        $a = $acc[$t.Name]
        if ($t.Kind -eq 'ping') {
            $o = $a.V['']
            $results.Add([pscustomobject]@{
                Name = $t.Name; Kind = 'ping'; Class = $t.Class; Weight = 0; Url = $null
                Ok = [bool]$o.Ok; Code = 0; Size = 0; Ms = $o.Ms; Reason = $o.Reason
                Note = $null; Text = $o.Text; Variants = 'ping'
            }) | Out-Null
            continue
        }
        $http = $a.V['HTTP']; $tls13 = $a.V['TLS1.3']
        $ok = [bool]($http.Ok -or $tls13.Ok)
        $reason = $null
        if (-not $ok) {
            $reason = $(if ($http -and $http.Reason) { $http.Reason } elseif ($tls13 -and $tls13.Reason) { $tls13.Reason } else { 'noanswer' })
        }
        $vtxt = @()
        foreach ($n in @('HTTP', 'TLS1.2', 'TLS1.3')) {
            $v = $a.V[$n]
            $vtxt += $(if ($v -and $v.Ok) { "$n=ok" } else { "$n=fail" })
        }
        $ms = 0
        if ($a.Ms.Count -gt 0) { $ms = [int][Math]::Round(($a.Ms | Measure-Object -Average).Average) }
        $results.Add([pscustomobject]@{
            Name = $t.Name; Kind = 'http'; Class = $t.Class; Weight = $t.Weight; Url = $t.Url
            Ok = $ok; Code = $http.Code; Size = $http.Size; Ms = $ms; Reason = $reason
            Note = $null; Text = ($vtxt -join ' '); Variants = ($vtxt -join ' ')
        }) | Out-Null
    }
    return $results.ToArray()
}

# Решающие цели: страница видео (загрузка видео), её метаданные и шлюз Discord.
# Именно они решают, "работает ли YouTube и Discord", а не абстрактный ping.
function Get-CriticalTargets {
    return @(
        [pscustomobject]@{
            Name = 'VideoPage'; Label = (T 'target.videoPage'); Kind = 'http'; Class = 'YouTube'; Weight = 3
            Url = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ'; Ping = 'www.youtube.com'
            Head = $true
        },
        [pscustomobject]@{
            Name = 'VideoMeta'; Label = (T 'target.videoMeta'); Kind = 'http'; Class = 'YouTube'; Weight = 3
            Url = 'https://www.youtube.com/oembed?url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3DdQw4w9WgXcQ&format=json'
            Ping = 'www.youtube.com'
            Marker = '"title"'
        },
        [pscustomobject]@{
            Name = 'DiscordGateway'; Label = (T 'target.discordGateway'); Kind = 'http'; Class = 'Discord'; Weight = 3
            Url = 'https://discord.com/api/v9/gateway'; Ping = 'discord.com'
            Marker = '"url"'
        }
    )
}

# Сводка: балл (0-100), доля по классам, средняя задержка
function Get-ScoreSummary {
    param($Results)

    $classes = [ordered]@{}
    $passWeight = 0
    $totalWeight = 0
    $allOk = $true
    $msSum = 0
    $msCount = 0

    foreach ($r in $Results) {
        if ($r.Kind -eq 'ping') { continue }
        if (-not $classes.Contains($r.Class)) {
            $classes[$r.Class] = [pscustomobject]@{ Pass = 0; Total = 0 }
        }
        $classes[$r.Class].Total++
        if ($r.Ok) {
            $classes[$r.Class].Pass++
            $msSum += $r.Ms; $msCount++
        } else {
            $allOk = $false
        }
        $totalWeight += $r.Weight
        if ($r.Ok) { $passWeight += $r.Weight }
    }

    $score = 0
    if ($totalWeight -gt 0) { $score = [int][Math]::Round(100 * $passWeight / $totalWeight) }
    $avgMs = 0
    if ($msCount -gt 0) { $avgMs = [int][Math]::Round($msSum / $msCount) }

    return [pscustomobject]@{
        Score      = $score
        AllOk      = $allOk
        PassWeight = $passWeight
        TotalWeight = $totalWeight
        AvgMs      = $avgMs
        Classes    = $classes
        Results    = $Results
    }
}

function Format-ClassCell {
    param($Summary, [string]$Class)
    if (-not $Summary -or -not $Summary.Classes.Contains($Class)) { return '-' }
    $c = $Summary.Classes[$Class]
    return ('{0}/{1}' -f $c.Pass, $c.Total)
}

# ----------------------------------------------------------------------------
#  Отчёты
# ----------------------------------------------------------------------------
function Save-ScanReport {
    param([string]$Root, $Rows, $Summary, [string]$BestName, [string]$Extra)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $base = Join-Path $script:LogsDir ("scan-" + $stamp)
    $lines = New-Object System.Collections.Generic.List[string]

    $lines.Add((T 'report.title'))
    $lines.Add((T 'report.date' @((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))))
    $lines.Add((T 'report.root' @($Root)))
    $lines.Add('')
    $lines.Add((T 'report.header'))
    foreach ($r in $Rows) {
        $voice = T 'dash'
        if ($r.PSObject.Properties.Name -contains 'Voice' -and $r.Voice) {
            if ($r.Voice -eq 'ok') { $voice = T 'voice.ok' }
            elseif ($r.Voice -eq 'no') { $voice = T 'voice.no' }
            else { $voice = [string]$r.Voice }
        }
        $lines.Add((T 'report.line' @($r.Name, $r.Score, $r.Discord, $r.YouTube, $r.Google, $r.Cloudflare, $voice, $r.Ms, $r.Status)))
    }
    $lines.Add('')
    if ($Summary) {
        $lines.Add((T 'report.winner' @($BestName)))
        $lines.Add((T 'report.score' @($Summary.Score, $Summary.AvgMs)))
    }
    if ($Extra) { $lines.Add(''); $lines.Add($Extra) }
    $lines.Add('')
    $lines.Add((T 'report.details'))
    if ($Summary) {
        foreach ($r in $Summary.Results) {
            $state = $(if ($r.Ok) { T 'report.ok' } else { T 'report.fail' })
            $reason = $(if ($r.Reason) { Get-ReasonText $r.Reason } else { [string]$r.Code })
            $lines.Add((T 'report.detail.line' @($r.Name, $r.Class, $state, $r.Ms, $reason)))
        }
    }

    $txt = ($lines -join [Environment]::NewLine)
    Set-Content -LiteralPath ($base + '.txt') -Value $txt -Encoding UTF8

    $json = [pscustomobject]@{
        time = (Get-Date).ToString('o')
        root = $Root
        best = $BestName
        score = $(if ($Summary) { $Summary.Score } else { 0 })
        rows = @($Rows)
        results = $(if ($Summary) { @($Summary.Results) } else { @() })
    }
    try { ($json | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath ($base + '.json') -Encoding UTF8 } catch { }

    return ($base + '.txt')
}
