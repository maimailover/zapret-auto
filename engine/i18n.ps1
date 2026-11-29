# ============================================================================
#  i18n.ps1 - тексты интерфейса и журналов на трёх языках.
#  Все строки лежат в папке lang\*.json и правятся обычным блокнотом.
# ============================================================================

$script:LangDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'lang'
$script:Lang    = 'ru'
$script:LangTable = @{}

function Get-SupportedLanguages { return @('ru', 'en', 'zh') }

# Язык по системе: сначала язык интерфейса, потом системная локаль, иначе английский.
function Get-SystemLanguage {
    $cands = @()
    try { $cands += [System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName } catch { }
    try { $cands += (Get-WinSystemLocale).TwoLetterISOLanguageName } catch { }

    foreach ($c in $cands) {
        $c = ([string]$c).ToLowerInvariant()
        if ($c -eq 'ru' -or $c -eq 'uk' -or $c -eq 'be' -or $c -eq 'kk') { return 'ru' }
        if ($c -eq 'zh') { return 'zh' }
        if ($c -eq 'en') { return 'en' }
    }
    return 'en'
}

function Import-LangStrings {
    param([string]$Code)

    $table = @{}
    foreach ($c in @('ru', $Code)) {
        if (-not $c) { continue }
        $path = Join-Path $script:LangDir ($c + '.json')
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($n in $obj.PSObject.Properties.Name) { $table[$n] = [string]$obj.$n }
        } catch { }
    }
    return $table
}

function Set-Language {
    param([string]$Code)
    if (-not $Code -or (Get-SupportedLanguages) -notcontains $Code) { $Code = 'ru' }
    $script:Lang = $Code
    $script:LangTable = Import-LangStrings -Code $Code
}

function Get-Language { return $script:Lang }

# Основная функция: T 'ключ' @(значение1, значение2)
# Внимание: параметр назван $FormatArgs, а не $Args - $Args в PowerShell
# автоматический и перекрывает обычный параметр с таким именем.
function T {
    param([string]$Key, [object[]]$FormatArgs)

    $s = $script:LangTable[$Key]
    if ($null -eq $s) { $s = $Key }
    if ($FormatArgs -and $FormatArgs.Count -gt 0) {
        try { return ($s -f $FormatArgs) } catch { return $s }
    }
    return $s
}

# Коды причин из замеров -> человеческий текст на текущем языке
function Get-ReasonText {
    param([string]$Code)

    if (-not $Code) { return '' }
    if ($Code -like 'other:*') {
        return (T 'probe.other' @($Code.Substring(6)))
    }
    $key = 'probe.' + $Code
    $text = T $key
    if ($text -eq $key) { return $Code }
    return $text
}

# Ответ голосовой проверки -> текст
function Format-VoiceText {
    param($Voice)

    if (-not $Voice) { return '' }
    $sigKey = 'voice.sig.' + $(if ($Voice.WebSocket) { 'hello' } else { [string]$Voice.WsText })
    if ((T $sigKey) -eq $sigKey) { $sigKey = 'voice.sig.other' }
    $sig = T $sigKey
    $udp = $(if ($Voice.Stun) { T 'voice.udp.ok' } else { T 'voice.udp.no' })
    return (T 'voice.summary' @($sig, $udp))
}
