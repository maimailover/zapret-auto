# Сверка словарей и ключей: tools\check-lang.ps1
# 1) во всех lang\*.json одинаковый набор ключей;
# 2) каждый ключ, который используется в коде (T '...'), существует в словаре;
# 3) нет ключей, которые лежат в словаре, но нигде не используются.
param([switch]$Verbose)

$ErrorActionPreference = 'Stop'
$appRoot = Split-Path -Parent $PSScriptRoot
$langDir = Join-Path $appRoot 'lang'
$supported = @('ru', 'en', 'zh')

$sets = @{}
foreach ($code in $supported) {
    $path = Join-Path $langDir "$code.json"
    if (-not (Test-Path -LiteralPath $path)) { throw "нет файла $path" }
    $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $sets[$code] = @($obj.PSObject.Properties.Name)
}

$problems = 0
$base = $sets['ru']
foreach ($code in $supported) {
    $missing = @($base | Where-Object { $sets[$code] -notcontains $_ })
    $extra = @($sets[$code] | Where-Object { $base -notcontains $_ })
    if ($missing.Count -gt 0) { "В $code не хватает ключей: $($missing.Count)"; $missing | ForEach-Object { "   - $_" }; $problems++ }
    if ($extra.Count -gt 0) { "В $code лишние ключи: $($extra.Count)"; $extra | ForEach-Object { "   + $_" }; $problems++ }
}
"Ключей в словаре: $($base.Count)"

# какие ключи реально используются в коде
$files = Get-ChildItem -LiteralPath $appRoot -Recurse -File -Include '*.ps1' |
    Where-Object { $_.FullName -notlike '*\tools\*' }
$used = New-Object System.Collections.Generic.HashSet[string]
foreach ($f in $files) {
    $txt = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
    foreach ($m in [regex]::Matches($txt, "\bT\s+'([a-z0-9]+\.[a-z0-9.]+)'")) { [void]$used.Add($m.Groups[1].Value) }
    # динамические ветки: 'probe.' + код, 'voice.sig.' + код
}
foreach ($p in @('probe.', 'voice.')) {
    foreach ($k in $base) { if ($k -like ($p + '*')) { [void]$used.Add($k) } }
}

$unknown = @($used | Where-Object { $base -notcontains $_ } | Sort-Object)
if ($unknown.Count -gt 0) {
    "Ключи, которых нет в словаре: $($unknown.Count)"
    $unknown | ForEach-Object { "   ! $_" }
    $problems++
} else {
    'Все используемые ключи есть в словаре.'
}

$unused = @($base | Where-Object { -not $used.Contains($_) } | Sort-Object)
if ($Verbose -and $unused.Count -gt 0) {
    "Не используются ($($unused.Count)):"
    $unused | ForEach-Object { "   . $_" }
}

if ($problems -eq 0) { 'OK' } else { "ПРОБЛЕМ: $problems" }
