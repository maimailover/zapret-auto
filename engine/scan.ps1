# ============================================================================
#  ZapretAuto - автоподбор стратегии
#
#  Два режима замера:
#   * обычный  - один HTTPS-запрос на цель, таймаут 6 с (быстро)
#   * глубокий - как в штатном test zapret.ps1: HTTP/1.1 + принудительный
#                TLS 1.2 + принудительный TLS 1.3, таймаут 4 с
#
#  Порядок работы:
#   1) базовый замер без zapret;
#   2) быстрый старт: первая треть стратегий проверяется по решающим целям
#      (загрузка видео + Discord). Если там есть рабочие - лучшая сразу
#      ставится службой (после полной проверки);
#   3) если в первой трети рабочих нет - перебираются остальные;
#   4) финалисты перепроверяются по несколько раз;
#   5) победитель ставится службой и проверяется ещё раз.
# ============================================================================

function Add-ScanRow {
    param($Sync, [string]$Name, [string]$File)
    $row = [pscustomobject]@{
        Name       = $Name
        File       = $File
        Score      = ''
        AllOk      = $false
        Strict     = $false
        Flaky      = 0
        Discord    = ''
        YouTube    = ''
        Google     = ''
        Cloudflare = ''
        Voice      = ''
        Ms         = ''
        Detail     = @()
        Status     = (T 'row.queued')
        State      = 'pending'
    }
    $Sync.Rows.Add($row) | Out-Null
    $Sync.Version++
    return $row
}

# Заполняет строку таблицы результатом замера.
# $Summary.Flaky - список мигающих целей, $Summary.Strict - все цели прошли все попытки.
function Set-RowResult {
    param($Sync, $Row, $Summary, [string]$Status, $Results)

    $flaky = @()
    if ($Summary.PSObject.Properties.Name -contains 'Flaky') { $flaky = @($Summary.Flaky) }

    $Row.Score      = $Summary.Score
    $Row.AllOk      = $Summary.AllOk
    $Row.Flaky      = $flaky.Count
    $Row.Strict     = [bool]($Summary.PSObject.Properties.Name -contains 'Strict' -and $Summary.Strict)
    $Row.Discord    = Format-ClassCell $Summary 'Discord'
    $Row.YouTube    = Format-ClassCell $Summary 'YouTube'
    $Row.Google     = Format-ClassCell $Summary 'Google'
    $Row.Cloudflare = Format-ClassCell $Summary 'Cloudflare'
    $Row.Ms         = $Summary.AvgMs

    if ($Results) {
        $Row.Detail = @($Results | ForEach-Object {
            [pscustomobject]@{
                Name   = $_.Name
                Label  = $_.Name
                Ok     = [bool]$_.Ok
                Ms     = $_.Ms
                Reason = $_.Reason
            }
        })
    }

    if (-not $Status) {
        $failed = @($Results | Where-Object { $Results -and -not $_.Ok -and $_.Kind -eq 'http' } | ForEach-Object { $_.Name })
        if ($flaky.Count -gt 0) { $Status = T 'row.flaky' @(($flaky -join ', ')) }
        elseif ($Summary.AllOk) { $Status = T 'row.allok' }
        elseif ($failed.Count -gt 0) { $Status = T 'row.failed.list' @(($failed -join ', ')) }
        elseif ($Summary.Score -ge 60) { $Status = T 'row.partial' }
        else { $Status = T 'row.fail' }
    }
    $Row.Status = $Status

    if ($flaky.Count -gt 0) { $Row.State = 'warn' }
    elseif ($Summary.AllOk) { $Row.State = 'ok' }
    elseif ($Summary.Score -ge 60) { $Row.State = 'warn' }
    else { $Row.State = 'fail' }
    $Sync.Version++
}

# Единая точка замера: обычный или глубокий
function Invoke-StrategyProbe {
    param($Targets, $Pool, [int]$TimeoutSec = 6, [switch]$Deep)
    if ($Deep) { return Invoke-DeepProbeBatch -Targets $Targets -Pool $Pool -TimeoutSec $TimeoutSec }
    return Invoke-ProbeBatch -Targets $Targets -Pool $Pool -TimeoutSec $TimeoutSec
}

# Запускает .bat стратегии и ждёт появления winws.exe
function Start-StrategyForTest {
    param([string]$Root, [string]$BatPath, $Sync, [int]$WaitSec = 10)

    $env:NO_UPDATE_CHECK = '1'
    Stop-ZapretAll -Sync $Sync | Out-Null
    Start-Sleep -Milliseconds 200

    try {
        Start-Process -FilePath 'cmd.exe' -ArgumentList "/c `"$BatPath`"" -WorkingDirectory $Root -WindowStyle Hidden | Out-Null
    } catch {
        return [pscustomobject]@{ Ok = $false; Reason = (T 'scan.startfail.launch' @($_.Exception.Message)) }
    }

    $p = Wait-WinwsStarted -TimeoutSec $WaitSec
    if (-not $p) { return [pscustomobject]@{ Ok = $false; Reason = (T 'scan.startfail.nostart') } }

    Start-Sleep -Milliseconds 450
    if (-not (Get-Process -Id $p.Id -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = (T 'scan.startfail.died') }
    }
    return [pscustomobject]@{ Ok = $true; Pid = $p.Id; Reason = $null }
}

# Решающие цели: Discord обязателен, видео - достаточно любой из проверок.
# Провайдер режет эти хосты рывками, поэтому даём две попытки.
function Test-CriticalGate {
    param($Critical, $Pool, [int]$TimeoutSec = 4, [int]$Attempts = 2)

    $result = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        $res = Invoke-ProbeBatch -Targets $Critical -Pool $Pool -TimeoutSec $TimeoutSec
        $discord = @($res | Where-Object { $_.Class -eq 'Discord' })
        $yt = @($res | Where-Object { $_.Class -eq 'YouTube' })
        $discordOk = ($discord.Count -gt 0 -and @($discord | Where-Object { -not $_.Ok }).Count -eq 0)
        $ytOk = (@($yt | Where-Object { $_.Ok }).Count -gt 0)

        $labels = @{}
        foreach ($t in $Critical) { $labels[$t.Name] = $t.Label }
        $parts = @($res | ForEach-Object {
            $lbl = $labels[$_.Name]
            if (-not $lbl) { $lbl = $_.Name }
            $lbl + '=' + $(if ($_.Ok) { T 'yes' } else { T 'no' })
        })

        $result = [pscustomobject]@{
            Ok       = ($discordOk -and $ytOk)
            Text     = ($parts -join ', ')
            Failed   = @($res | Where-Object { -not $_.Ok } | ForEach-Object { $_.Name })
            Results  = @($res | ForEach-Object {
                [pscustomobject]@{
                    Name  = $_.Name
                    Label = $(if ($labels[$_.Name]) { $labels[$_.Name] } else { $_.Name })
                    Ok    = [bool]$_.Ok
                    Ms    = $_.Ms
                    Reason = $_.Reason
                }
            })
            Attempts = $i
            Discord  = $discordOk
            YouTube  = $ytOk
        }
        if ($result.Ok) { break }
        if ($i -lt $Attempts) { Start-Sleep -Milliseconds 250 }
    }
    return $result
}

# Несколько попыток: цель считается рабочей, если прошла большинство попыток.
# Дополнительно возвращаем список "мигающих" целей (прошли не все попытки):
# именно они дают разницу между "всё работает" и "работает через раз".
function Measure-StrategyStability {
    param($Targets, $Pool, [int]$Attempts = 3, [int]$TimeoutSec = 6, [switch]$Deep)

    $acc = @{}
    $last = @{}
    for ($a = 0; $a -lt $Attempts; $a++) {
        $res = Invoke-StrategyProbe -Targets $Targets -Pool $Pool -TimeoutSec $TimeoutSec -Deep:$Deep
        foreach ($r in $res) {
            if (-not $acc.ContainsKey($r.Name)) {
                $acc[$r.Name] = [pscustomobject]@{ Ok = 0; Ms = New-Object System.Collections.Generic.List[int] }
            }
            if ($r.Ok) { $acc[$r.Name].Ok++; $acc[$r.Name].Ms.Add([int]$r.Ms) | Out-Null }
            $last[$r.Name] = $r
        }
    }

    $need = [int][Math]::Ceiling($Attempts / 2)
    if ($need -lt 1) { $need = 1 }

    $flaky = New-Object System.Collections.Generic.List[string]
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Targets) {
        $a = $acc[$t.Name]
        $l = $last[$t.Name]
        $ok = ($a -and $a.Ok -ge $need)
        if ($a -and $t.Kind -eq 'http' -and $a.Ok -gt 0 -and $a.Ok -lt $Attempts) {
            $flaky.Add($t.Name + ' ' + $a.Ok + '/' + $Attempts) | Out-Null
        }
        $ms = 0
        if ($a -and $a.Ms.Count -gt 0) {
            $ms = [int][Math]::Round((($a.Ms | Measure-Object -Average).Average))
        }
        $reason = $null
        if (-not $ok) { $reason = $(if ($l -and $l.Reason) { $l.Reason } else { 'noanswer' }) }
        $out.Add([pscustomobject]@{
            Name     = $t.Name
            Kind     = $t.Kind
            Class    = $t.Class
            Weight   = $t.Weight
            Url      = $t.Url
            Ok       = [bool]$ok
            Hits     = $(if ($a) { $a.Ok } else { 0 })
            Tries    = $Attempts
            Code     = $(if ($l) { $l.Code } else { 0 })
            Size     = $(if ($l) { $l.Size } else { 0 })
            Ms       = $ms
            Reason   = $reason
            Text     = $(if ($ok) { "$($a.Ok)/$Attempts" } else { $reason })
            Variants = $(if ($l) { $l.Variants } else { '' })
        }) | Out-Null
    }
    return [pscustomobject]@{ Results = $out.ToArray(); Flaky = $flaky.ToArray(); Attempts = $Attempts }
}

# Возвращает прежнее состояние zapret (служба с прежней стратегией или ничего)
function Restore-PreviousState {
    param([string]$Root, $Prev, $Sync)

    if ($Prev.ServiceExists -and $Prev.Strategy) {
        $bat = Join-Path $Root ($Prev.Strategy + '.bat')
        if (Test-Path -LiteralPath $bat) {
            try {
                Write-JobLog $Sync (T 'scan.restore.try' @($Prev.Strategy)) 'warn'
                Install-ZapretService -Root $Root -StrategyFile ($Prev.Strategy + '.bat') -Sync $Sync | Out-Null
                return $true
            } catch {
                Write-JobLog $Sync (T 'scan.restore.fail' @($_.Exception.Message)) 'error'
            }
        } else {
            Write-JobLog $Sync (T 'scan.restore.missing' @($Prev.Strategy)) 'warn'
        }
    }
    Stop-ZapretAll -Sync $Sync | Out-Null
    return $false
}

# Ставит стратегию службой и сразу проверяет её несколько раз
function Test-ApplyStrategy {
    param($Sync, [string]$Root, $Row, $Targets, $Pool, [int]$TimeoutSec, [switch]$Deep, [int]$VerifyAttempts = 3)

    try {
        Install-ZapretService -Root $Root -StrategyFile $Row.File -Sync $Sync
    } catch {
        Write-JobLog $Sync (T 'scan.install.fail' @($_.Exception.Message)) 'error'
        return [pscustomobject]@{ Ok = $false; Verify = $null; Voice = $null }
    }

    Start-Sleep -Milliseconds 700
    $m = Measure-StrategyStability -Targets $Targets -Pool $Pool -Attempts $VerifyAttempts -TimeoutSec $TimeoutSec -Deep:$Deep
    $sum = Get-ScoreSummary -Results $m.Results
    $sum | Add-Member -NotePropertyName Flaky -NotePropertyValue $m.Flaky -Force

    # голосовой тракт Discord проверяем уже на поставленной службе
    $voice = Invoke-VoiceProbe -Pool $Pool -TimeoutMs 5000
    Write-JobLog $Sync (T 'log.voice' @((Format-VoiceText $voice))) $(if ($voice.Ok) { 'ok' } else { 'warn' })

    if ($m.Flaky.Count -eq 0 -and $sum.AllOk) {
        Write-JobLog $Sync (T 'scan.verify.ok' @($sum.Score)) 'ok'
        return [pscustomobject]@{ Ok = $true; Verify = $sum; Voice = $voice }
    }
    if ($m.Flaky.Count -gt 0) {
        Write-JobLog $Sync (T 'scan.verify.flaky' @(($m.Flaky -join ', '))) 'warn'
    } else {
        $vfail = @($m.Results | Where-Object { -not $_.Ok -and $_.Kind -eq 'http' } | ForEach-Object { $_.Name })
        Write-JobLog $Sync (T 'scan.verify.fail' @(($vfail -join ', '))) 'warn'
    }
    return [pscustomobject]@{ Ok = ($sum.AllOk -and $m.Flaky.Count -eq 0); Verify = $sum; Voice = $voice }
}

# Итоги: отчёт, настройки, статус
function Complete-AutoScan {
    param($Sync, [string]$Root, $Prev, $Settings, $BestRow, $BestSum, [bool]$Applied, $VerifySum, [int]$BaselineScore, [bool]$BaselineAllOk, $Voice)

    $extra = T 'report.base' @($BaselineScore)
    if ($BaselineAllOk) { $extra += (T 'report.noblock') }
    if ($VerifySum) { $extra += (T 'report.verify' @($VerifySum.Score)) }
    if ($Voice) { $extra += (T 'report.voice' @($(if ($Voice.Ok) { T 'voice.ok' } else { T 'voice.no' }))) }

    $report = Save-ScanReport -Root $Root -Rows $Sync.Rows -Summary $BestSum -BestName $BestRow.Name -Extra $extra
    Write-JobLog $Sync (T 'scan.report.path' @($report))

    # журнал прогона рядом с отчётом - по нему видно, почему выбрана стратегия
    try {
        $logPath = [IO.Path]::ChangeExtension($report, '.log')
        $lines = @($Sync.Log | ForEach-Object { '[{0}] {1}' -f $_.Time.ToString('HH:mm:ss'), $_.Text })
        Set-Content -LiteralPath $logPath -Value $lines -Encoding UTF8
        Write-JobLog $Sync (T 'scan.log.path' @($logPath))
    } catch { }

    $Settings.lastScanTime = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $Settings.lastScanBest = $BestRow.File
    $Settings.lastScanScore = [int]$BestRow.Score
    if ($Applied) {
        if ($Prev.Strategy -and $Prev.Strategy -ne $BestRow.Name) { $Settings.previousStrategy = $Prev.Strategy }
        $Settings.lastStrategy = $BestRow.File
    }
    Save-Settings $Settings

    $Sync.Progress = 100
    if ($Applied) {
        $Sync.StatusText = T 'log.done.strategy' @($BestRow.Name)
    } else {
        $Sync.StatusText = T 'log.best.only' @($BestRow.Name)
    }
    $Sync.Result = [pscustomobject]@{
        Winner  = $BestRow.Name
        File    = $BestRow.File
        Score   = [int]$BestRow.Score
        Applied = $Applied
        Verify  = $(if ($VerifySum) { $VerifySum.Score } else { $null })
        Report  = $report
    }
}

function Start-AutoScan {
    param($Sync, [hashtable]$Context)

    $root = $Context.ZapretRoot
    if (-not (Test-ZapretRoot $root)) { throw (T 'scan.needroot') }
    if (-not (Test-IsAdmin)) { throw (T 'scan.needadmin') }

    $settings = Get-Settings
    $deep = [bool]$settings.deep
    $earlyExit = $true
    if ($null -ne $settings.earlyExit) { $earlyExit = [bool]$settings.earlyExit }

    $attempts = [int]$settings.attempts
    if ($attempts -lt 1) { $attempts = 1 }
    if ($attempts -gt 5) { $attempts = 5 }

    # Глубокий режим = как штатный тест: таймаут 4 с и три варианта запроса.
    $timeout = 6
    if ($deep) {
        $timeout = 4
    } elseif ($settings.timeoutSec) {
        $timeout = [int]$settings.timeoutSec
    }
    if ($timeout -lt 3) { $timeout = 3 }
    if ($timeout -gt 12) { $timeout = 12 }

    $targets = Get-TargetList -Root $root
    $critical = @(Get-CriticalTargets)
    $strategies = @(Get-StrategyFiles -Root $root)
    if ($strategies.Count -eq 0) { throw (T 'scan.nostrategies') }

    $total = $strategies.Count
    $third = [int][Math]::Ceiling($total / 3.0)
    if ($third -lt 1) { $third = 1 }

    $Sync.Total = $total
    $Sync.Third = $third
    $Sync.Phase = 'baseline'

    $prev = Get-ZapretStatus -Root $root
    Write-JobLog $Sync (T 'log.folder' @($root))
    Write-JobLog $Sync (T 'scan.counts' @($total, @($targets | Where-Object { $_.Kind -eq 'http' }).Count, $(if ($deep) { T 'mode.deep' } else { T 'mode.normal' })))
    if ($prev.Strategy) { Write-JobLog $Sync (T 'scan.current' @($prev.Strategy)) }
    Write-JobLog $Sync (T 'scan.breaks') 'warn'
    if (-not $Sync.Apply) { Write-JobLog $Sync (T 'scan.mode.only') 'warn' }

    $pool = New-ProbePool -Max 12
    $summaries = @{}
    $leaveRunning = $false
    $baselineScore = 0
    $baselineAllOk = $false

    try {
        Stop-ZapretAll -Sync $Sync | Out-Null
        Start-Sleep -Milliseconds 400

        # ---------------- Базовый замер: сеть без zapret ----------------
        $Sync.StatusText = T 'scan.baseline.run'
        $baseRes = Invoke-StrategyProbe -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep
        $baseSum = Get-ScoreSummary -Results $baseRes
        $baselineScore = $baseSum.Score
        $baselineAllOk = $baseSum.AllOk
        $Sync.Baseline = $baselineScore
        if ($baselineAllOk) {
            Write-JobLog $Sync (T 'scan.baseline.all' @($baselineScore)) 'warn'
        } else {
            $bfail = @($baseRes | Where-Object { -not $_.Ok -and $_.Kind -eq 'http' } | ForEach-Object { $_.Name })
            Write-JobLog $Sync (T 'scan.baseline.partial' @($baselineScore, ($bfail -join ', ')))
        }

        # ============ Фаза 1: быстрый старт по первой трети ============
        $Sync.Phase = 'quick'
        $quick = @($strategies | Select-Object -First $third)
        $gatePassed = New-Object System.Collections.Generic.List[object]

        $i = 0
        foreach ($f in $quick) {
            $i++
            $Sync.Progress = [int](22 * ($i - 1) / [Math]::Max(1, $third))
            $Sync.StatusText = T 'scan.quick.step' @($i, $third, $f.BaseName)
            $row = Add-ScanRow -Sync $Sync -Name $f.BaseName -File $f.Name
            $row.State = 'running'
            $row.Status = T 'row.starting'
            $Sync.Version++

            $start = Start-StrategyForTest -Root $root -BatPath $f.FullName -Sync $Sync -WaitSec 10
            if (-not $start.Ok) {
                $row.Status = $start.Reason
                $row.State = 'fail'
                $Sync.Version++
                Write-JobLog $Sync (T 'scan.gate.fail' @($f.Name, $start.Reason)) 'warn'
                continue
            }

            $gate = Test-CriticalGate -Critical $critical -Pool $pool -TimeoutSec $timeout
            $row.Detail = @($gate.Results)
            $row.Status = T 'row.gate.short' @($(if ($gate.YouTube) { T 'yes' } else { T 'no' }), $(if ($gate.Discord) { T 'yes' } else { T 'no' }))
            $row.State = $(if ($gate.Ok) { 'ok' } else { 'fail' })
            $Sync.Version++

            if ($gate.Ok) {
                # Голос проверяем только у тех стратегий, которые прошли по HTTP -
                # иначе будем тратить секунды на заведомо мёртвые варианты.
                $voice = Invoke-VoiceProbe -Pool $pool -TimeoutMs 5000
                $row.Voice = $(if ($voice.Ok) { 'ok' } else { 'no' })
                $Sync.Version++
                Write-JobLog $Sync (T 'scan.voice.result' @($f.BaseName, (Format-VoiceText $voice))) $(if ($voice.Ok) { 'ok' } else { 'warn' })

                $gatePassed.Add($row) | Out-Null
                Write-JobLog $Sync (T 'scan.gate.ok' @($f.BaseName)) 'ok'
            } else {
                $badLabels = @($gate.Results | Where-Object { -not $_.Ok } | ForEach-Object { $_.Label })
                Write-JobLog $Sync (T 'scan.gate.fail' @($f.BaseName, ($badLabels -join ', '))) 'warn'
            }
        }

        if ($gatePassed.Count -gt 0) {
            $Sync.Phase = 'early'
            Write-JobLog $Sync (T 'scan.early.found' @($gatePassed.Count)) 'ok'

            $k = 0
            foreach ($row in $gatePassed) {
                $k++
                $Sync.Progress = 22 + [int](12 * ($k - 1) / [Math]::Max(1, $gatePassed.Count))
                $Sync.StatusText = T 'scan.full.step' @($row.Name)
                $row.Status = T 'row.full'
                $row.State = 'running'
                $Sync.Version++

                $start = Start-StrategyForTest -Root $root -BatPath (Join-Path $root $row.File) -Sync $Sync -WaitSec 10
                if (-not $start.Ok) {
                    $row.Status = $start.Reason
                    $row.State = 'fail'
                    $Sync.Version++
                    continue
                }
                $res = Invoke-StrategyProbe -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep
                $sum = Get-ScoreSummary -Results $res
                $summaries[$row.Name] = $sum
                Set-RowResult -Sync $Sync -Row $row -Summary $sum -Results $res
                Write-JobLog $Sync (T 'scan.full.result' @($row.Name, $sum.Score, $sum.AvgMs))
            }

            $bestEarly = @($gatePassed | Where-Object { $_.Score -ne '' } |
                Sort-Object -Property @{Expression = { [int]$_.Score }; Descending = $true },
                                        @{Expression = { [int]$_.Ms }; Descending = $false } |
                Select-Object -First 1)

            if ($bestEarly.Count -gt 0 -and [int]$bestEarly[0].Score -ge 60 -and $earlyExit -and $Sync.Apply) {
                $row = $bestEarly[0]
                $Sync.StatusText = T 'scan.install.step' @($row.Name)
                Write-JobLog $Sync (T 'scan.apply.early' @($row.Name, $row.Score)) 'ok'
                $apply = Test-ApplyStrategy -Sync $Sync -Root $root -Row $row -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep -VerifyAttempts $attempts
                if ($apply.Ok) {
                    Complete-AutoScan -Sync $Sync -Root $root -Prev $prev -Settings $settings -BestRow $row -BestSum $summaries[$row.Name] -Applied $true -VerifySum $apply.Verify -BaselineScore $baselineScore -BaselineAllOk $baselineAllOk -Voice $apply.Voice
                    $leaveRunning = $true
                    return
                }
                Write-JobLog $Sync (T 'scan.apply.failed') 'warn'
            }
        } else {
            Write-JobLog $Sync (T 'scan.early.none') 'warn'
        }

        # ============ Фаза 2: остальные стратегии ============
        $Sync.Phase = 'pass1'
        $rest = @($strategies | Select-Object -Skip $third)
        $j = 0
        $restCount = [Math]::Max(1, $rest.Count)
        foreach ($f in $rest) {
            $j++
            $Sync.Progress = 34 + [int](36 * ($j - 1) / $restCount)
            $Sync.StatusText = T 'scan.step.strategy' @(($third + $j), $total, $f.BaseName)
            $row = Add-ScanRow -Sync $Sync -Name $f.BaseName -File $f.Name
            $row.State = 'running'
            $row.Status = T 'row.starting'
            $Sync.Version++

            $start = Start-StrategyForTest -Root $root -BatPath $f.FullName -Sync $Sync -WaitSec 10
            if (-not $start.Ok) {
                $row.Status = $start.Reason
                $row.State = 'fail'
                $Sync.Version++
                Write-JobLog $Sync (T 'scan.gate.fail' @($f.Name, $start.Reason)) 'warn'
                continue
            }

            $res = Invoke-StrategyProbe -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep
            $sum = Get-ScoreSummary -Results $res
            $summaries[$f.BaseName] = $sum
            Set-RowResult -Sync $Sync -Row $row -Summary $sum -Results $res
            $fails = @($res | Where-Object { -not $_.Ok -and $_.Kind -eq 'http' } | ForEach-Object { $_.Name + ' (' + (Get-ReasonText $_.Reason) + ')' })
            if ($fails.Count -gt 0) {
                Write-JobLog $Sync (T 'scan.score.line' @($f.BaseName, $sum.Score, ($fails -join ', '))) 'warn'
            } else {
                Write-JobLog $Sync (T 'scan.score.ok' @($f.BaseName, $sum.Score)) 'ok'
            }
        }

        # ============ Фаза 3: финалисты с повторами ============
        $Sync.Phase = 'pass2'
        $passed = @($Sync.Rows | Where-Object { $_.Score -ne '' -and [int]$_.Score -ge 40 })
        $candidates = @($passed |
            Sort-Object -Property @{Expression = { [int]$_.Score }; Descending = $true },
                                    @{Expression = { [int]$_.Ms }; Descending = $false } |
            Select-Object -First 4)

        if ($candidates.Count -eq 0) {
            Write-JobLog $Sync (T 'scan.none') 'error'
        } else {
            Write-JobLog $Sync (T 'scan.finalists' @((($candidates | ForEach-Object { $_.Name }) -join ', ')))
        }

        $k = 0
        foreach ($c in $candidates) {
            $k++
            $Sync.Progress = 70 + [int](16 * ($k - 1) / [Math]::Max(1, $candidates.Count))
            $Sync.StatusText = T 'scan.cand.step' @($c.Name, $attempts)
            $c.Status = T 'row.cand'
            $c.State = 'running'
            $Sync.Version++

            $start = Start-StrategyForTest -Root $root -BatPath (Join-Path $root $c.File) -Sync $Sync -WaitSec 10
            if (-not $start.Ok) {
                $c.Status = $start.Reason
                $c.State = 'fail'
                $Sync.Version++
                Write-JobLog $Sync (T 'scan.cand.fail' @($c.Name, $start.Reason)) 'warn'
                continue
            }

            $m = Measure-StrategyStability -Targets $targets -Pool $pool -Attempts $attempts -TimeoutSec $timeout -Deep:$deep
            $sum = Get-ScoreSummary -Results $m.Results
            $sum | Add-Member -NotePropertyName Flaky -NotePropertyValue $m.Flaky -Force
            $sum | Add-Member -NotePropertyName Strict -NotePropertyValue ($sum.AllOk -and $m.Flaky.Count -eq 0) -Force
            $summaries[$c.Name] = $sum
            Set-RowResult -Sync $Sync -Row $c -Summary $sum -Results $m.Results
            if ($m.Flaky.Count -gt 0) {
                Write-JobLog $Sync (T 'scan.cand.flaky' @($c.Name, $attempts, $sum.Score, ($m.Flaky -join ', '))) 'warn'
            } else {
                Write-JobLog $Sync (T 'scan.cand.ok' @($c.Name, $attempts, $sum.Score, $sum.AvgMs)) 'ok'
            }
        }

        # ============ Фаза 4: выбор и установка ============
        $Sync.Phase = 'choose'
        $ranked = @($candidates | Where-Object { $_.Score -ne '' } |
            Sort-Object -Property @{Expression = { [bool]$_.Strict }; Descending = $true },
                                    @{Expression = { [bool]$_.AllOk }; Descending = $true },
                                    @{Expression = { [int]$_.Flaky }; Descending = $false },
                                    @{Expression = { [int]$_.Score }; Descending = $true },
                                    @{Expression = { [int]$_.Ms }; Descending = $false })

        $bestRow = $ranked | Select-Object -First 1
        if (-not $bestRow) {
            $Sync.Result = [pscustomobject]@{ Winner = $null; Score = 0; Applied = $false }
            $Sync.StatusText = T 'scan.noWinner'
            Write-JobLog $Sync (T 'scan.noWinner.log') 'error'
            Restore-PreviousState -Root $root -Prev $prev -Sync $Sync | Out-Null
            $leaveRunning = $true
            return
        }

        if ($baselineAllOk) {
            Write-JobLog $Sync (T 'scan.noBlock1' @($baselineScore)) 'warn'
            Write-JobLog $Sync (T 'scan.noBlock2') 'warn'
        }

        $bestSum = $summaries[$bestRow.Name]
        $stabText = T 'scan.stable'
        if ($bestRow.Flaky -gt 0) { $stabText = T 'scan.flaky.text' @((@($bestSum.Flaky) -join ', ')) }
        Write-JobLog $Sync (T 'scan.winner' @($bestRow.Name, $bestRow.Score, $stabText, $bestRow.Ms)) 'ok'
        $Sync.Best = $bestRow.Name
        $Sync.Progress = 88

        $applied = $false
        $verifySum = $null
        $bestVoice = $null

        if ($Sync.Apply -and [int]$bestRow.Score -ge 50) {
            $Sync.StatusText = T 'scan.install.step' @($bestRow.Name)
            $apply = Test-ApplyStrategy -Sync $Sync -Root $root -Row $bestRow -Targets $targets -Pool $pool -TimeoutSec $timeout -Deep:$deep -VerifyAttempts 3
            $verifySum = $apply.Verify
            $applied = [bool]$apply.Ok
            $bestVoice = $apply.Voice
            if (-not $applied) {
                Restore-PreviousState -Root $root -Prev $prev -Sync $Sync | Out-Null
                $leaveRunning = $true
            }
        } elseif (-not $Sync.Apply) {
            Write-JobLog $Sync (T 'scan.mode.only') 'warn'
        } else {
            Write-JobLog $Sync (T 'scan.lowscore') 'warn'
            Restore-PreviousState -Root $root -Prev $prev -Sync $Sync | Out-Null
            $leaveRunning = $true
        }

        Complete-AutoScan -Sync $Sync -Root $root -Prev $prev -Settings $settings -BestRow $bestRow -BestSum $bestSum -Applied $applied -VerifySum $verifySum -BaselineScore $baselineScore -BaselineAllOk $baselineAllOk -Voice $bestVoice
        $leaveRunning = $applied
    } catch {
        Write-JobLog $Sync (T 'scan.error' @($_.Exception.Message)) 'error'
        try {
            Restore-PreviousState -Root $root -Prev $prev -Sync $Sync | Out-Null
            $leaveRunning = $true
        } catch { }
        throw
    } finally {
        Close-ProbePool $pool
        if (-not $leaveRunning) { Stop-ZapretAll -Sync $null | Out-Null }
    }
}
