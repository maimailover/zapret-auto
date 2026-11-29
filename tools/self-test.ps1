param()

$ErrorActionPreference = 'Stop'
$appRoot = Split-Path -Parent $PSScriptRoot
$engine  = Join-Path $appRoot 'engine'
$out     = Join-Path $appRoot 'logs\verify-e2e.txt'

. (Join-Path $engine 'core.ps1')
. (Join-Path $engine 'scan.ps1')

$root = Find-ZapretRoot
if (-not $root) { throw 'zapret folder not found' }

function W([string]$text) {
    Add-Content -LiteralPath $out -Value ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $text) -Encoding UTF8
}

'=== E2E START ' + (Get-Date -Format 'o') | Set-Content -LiteralPath $out -Encoding UTF8

$job = [hashtable]::Synchronized(@{
    Log        = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    Rows       = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    Version    = 0
    Progress   = 0
    StatusText = ''
    Busy       = $true
    Finished   = $false
    Error      = ''
    Result     = $null
    Apply      = $true
    Total      = 0
    Phase      = ''
    Best       = ''
})

$ctx = @{ ZapretRoot = $root; EngineDir = $engine; AppRoot = $appRoot }

W ('admin=' + (Test-IsAdmin))
$st0 = Get-ZapretStatus -Root $root
W ('before: service=' + $st0.ServiceStatus + ' strategy=' + $st0.Strategy + ' pid=' + $st0.WinwsPid)

$sw = [Diagnostics.Stopwatch]::StartNew()
try {
    Start-AutoScan -Sync $job -Context $ctx
    W ('SCAN OK за ' + [int]$sw.Elapsed.TotalSeconds + ' c; winner=' + $job.Result.Winner + ' score=' + $job.Result.Score + ' applied=' + $job.Result.Applied + ' verify=' + $job.Result.Verify)
} catch {
    W ('SCAN ERROR: ' + $_.Exception.Message)
}

try {
    W '--- restart ---'
    $sw2 = [Diagnostics.Stopwatch]::StartNew()
    $ok = Restart-ZapretService -Root $root -Sync $job
    W ('restart ok=' + $ok + ' за ' + [int]$sw2.Elapsed.TotalSeconds + ' c')
    Start-Sleep -Milliseconds 900
    $targets = Get-TargetList -Root $root
    $pool = New-ProbePool -Max 8
    try { $res = Invoke-ProbeBatch -Targets $targets -Pool $pool -TimeoutSec 6 } finally { Close-ProbePool $pool }
    $sum = Get-ScoreSummary -Results $res
    W ('after restart: score=' + $sum.Score + ' allOk=' + $sum.AllOk + ' avg=' + $sum.AvgMs + ' мс')
    $st = Get-ZapretStatus -Root $root
    W ('service=' + $st.ServiceStatus + ' strategy=' + $st.Strategy + ' pid=' + $st.WinwsPid + ' uptime=' + $st.Uptime)
} catch {
    W ('RESTART ERROR: ' + $_.Exception.Message)
}

W '--- журнал задания ---'
foreach ($e in $job.Log) { W ('  ' + $e.Text) }
W ('=== E2E END ' + (Get-Date -Format 'o') + ' ===')
