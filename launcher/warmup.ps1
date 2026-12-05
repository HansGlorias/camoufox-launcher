#Requires -Version 5.1
<#
    Прогрев профиля: запуск личности с набором обычных сайтов во вкладках.

    Cookies, которые учитывают антифрод-системы (идентификаторы сеанса и устройства
    вроде MUID у Microsoft или NID у Google), выдаёт и записывает у себя сам сервер.
    Созданные лаунчером значения сервер не выдавал, поэтому они бесполезны или
    подозрительны. Прогрев открывает сайты в профиле личности, сервер выдаёт
    cookies сам, а человек просматривает страницы.

    Полная защита cookies Firefox (cookieBehavior 5) разделяет cookies сторонних
    фреймов по основному сайту: накопленное видит только сам сайт и тот, кто открыт
    как основной сайт (переход на страницу входа Google или Microsoft). Поэтому
    наборы — сайты страны личности и экосистемы Google, Microsoft и Anthropic (Claude).

    Наборы — presets\warmup-sites.json (в git), свои — presets\my-warmup-sites.json
    (вне git; тот же ключ набора или страны заменяет готовый). Там же раздел checks —
    сайты проверки IP (2ip.io, BrowserLeaks): запуск с ними устроен так же, но в
    журнал прогревов не записывается. Журнал прогревов
    хранится в профиле браузера (camoufox-warmup.json): он относится к cookies
    профиля, а не к файлу личности, и удаляется вместе с профилем.
    Подключается точкой в конце camoufox-core.ps1.
#>

$WarmupBuiltinFile = Join-Path $Root 'presets\warmup-sites.json'
# CAMOUFOX_WARMUP_SITES — другой файл своих наборов (проверки).
$WarmupFile = if ($env:CAMOUFOX_WARMUP_SITES) { $env:CAMOUFOX_WARMUP_SITES } else { Join-Path $DataDir 'my-warmup-sites.json' }
$WarmupLogName = 'camoufox-warmup.json'
$WarmupLogMax = 50
$WarmupDefaultCountry = '*'
$WarmupDefaultCheck = 'ip'

function Test-WarmupUrl([string]$Url) {
    return $Url -match '^https?://[A-Za-z0-9.-]+(:\d+)?(/\S*)?$'
}

# Раздел наборов файла (sets или checks) — в $Target; ошибки — в $Res.Errors.
function Add-WarmupSetSection($Section, [string]$SectionName, [string]$Leaf, $Target, $Res) {
    if ($null -eq $Section) { return }
    if ($Section -isnot [System.Collections.IDictionary]) { throw "${SectionName}: нужен объект { ""ключ"": { ""title"", ""urls"" } }" }
    $what = if ($SectionName -eq 'checks') { 'набор проверки' } else { 'набор' }
    foreach ($k in @($Section.Keys)) {
        if ($k.StartsWith('_')) { continue }
        $v = $Section[$k]
        if ($k -notmatch '^[a-z0-9][a-z0-9_-]*$') { $Res.Errors += "${Leaf}: $what '$k' — латиница в нижнем регистре, цифры, дефис"; continue }
        if ($v -isnot [System.Collections.IDictionary]) { $Res.Errors += "${Leaf}: $what '$k' — нужен объект"; continue }
        $urls = @($v['urls'] | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $bad = @($urls | Where-Object { $_ -ne '{country}' -and -not (Test-WarmupUrl ($_ -replace '\{google\}', 'www.google.com')) })
        if (-not $urls.Count) { $Res.Errors += "${Leaf}: $what '$k' без адресов (urls)"; continue }
        if ($bad.Count) { $Res.Errors += "${Leaf}: $what '$k', неверные адреса: $($bad -join ', ')"; continue }
        $pick = 0
        if ($null -ne $v['pick']) {
            if ((Test-Number $v['pick']) -and [int]$v['pick'] -ge 1) { $pick = [int]$v['pick'] }
            else { $Res.Errors += "${Leaf}: $what '$k', pick — целое число от 1" }
        }
        $Target[$k] = [pscustomobject]@{
            Key = $k; Title = $(if ([string]$v['title']) { [string]$v['title'] } else { $k }); Hint = [string]$v['hint']
            Pick = $pick; Urls = $urls
        }
    }
}

# Наборы и страны: готовые, поверх — свои. Итог: Sets (ключ -> набор прогрева),
# Checks (ключ -> набор сайтов проверки), Countries (код -> Google, Sites), Errors
# (ошибки файлов и полей).
function Read-WarmupSites {
    $res = [pscustomobject]@{ Sets = [ordered]@{}; Checks = [ordered]@{}; Countries = [ordered]@{}; Errors = @() }
    foreach ($path in @($WarmupBuiltinFile, $WarmupFile)) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $leaf = Split-Path $path -Leaf
        try {
            $doc = Read-ProfileDocument $path
            if ($doc -isnot [System.Collections.IDictionary]) { throw 'нужен объект { "sets": { ... }, "checks": { ... }, "countries": { ... } }' }
            Add-WarmupSetSection $doc['sets'] 'sets' $leaf $res.Sets $res
            Add-WarmupSetSection $doc['checks'] 'checks' $leaf $res.Checks $res
            $countries = $doc['countries']
            if ($null -ne $countries -and $countries -isnot [System.Collections.IDictionary]) { throw 'countries: нужен объект { "ID": { "google", "sites" } }' }
            foreach ($k in @(if ($countries) { $countries.Keys })) {
                if ($k.StartsWith('_')) { continue }
                $code = $k.ToUpperInvariant()
                if ($code -ne $WarmupDefaultCountry -and $code -notmatch '^[A-Z]{2}$') { $res.Errors += "${leaf}: страна '$k' — код из двух букв или *"; continue }
                $v = $countries[$k]
                if ($v -isnot [System.Collections.IDictionary]) { $res.Errors += "${leaf}: страна '$k' — нужен объект"; continue }
                $sites = @($v['sites'] | Where-Object { $_ } | ForEach-Object { [string]$_ })
                $bad = @($sites | Where-Object { -not (Test-WarmupUrl $_) })
                if ($bad.Count) { $res.Errors += "${leaf}: страна '$k', неверные адреса: $($bad -join ', ')"; continue }
                $google = [string]$v['google']
                if ($google -and $google -notmatch '^[a-z0-9.-]+\.[a-z]{2,}$') { $res.Errors += "${leaf}: страна '$k', google — имя хоста, например www.google.co.id"; $google = '' }
                $res.Countries[$code] = [pscustomobject]@{ Google = $google; Sites = $sites }
            }
        } catch { $res.Errors += "${leaf}: $($_.Exception.Message)" }
    }
    return $res
}

# Страна личности для набора сайтов: привязка прокси, страна генерации, фильтр
# учётной записи, регион языка. Итог — код из двух букв или $null.
function Get-IdentityCountry($Summary) {
    if ($Summary.ProxyPin -and $Summary.ProxyPin.Country) { return [string]$Summary.ProxyPin.Country }
    if ($Summary.Generated -and [string]$Summary.Generated['country'] -match '^[A-Za-z]{2}$') { return ([string]$Summary.Generated['country']).ToUpperInvariant() }
    $ref = $Summary.ProxyRef
    if ($ref -and $ref.PSObject.Properties['Values'] -and $ref.Values -is [System.Collections.IDictionary] -and [string]$ref.Values['country'] -match '^[A-Za-z]{2}$') {
        return ([string]$ref.Values['country']).ToUpperInvariant()
    }
    $c = $Summary.Config
    if ($c) {
        if ([string]$c['locale:region'] -match '^[A-Za-z]{2}$') { return ([string]$c['locale:region']).ToUpperInvariant() }
        foreach ($k in 'locale:all', 'navigator.language') {
            if ([string]$c[$k] -match '^[a-z]{2,3}-([A-Z]{2})\b') { return $Matches[1] }
        }
    }
    return $null
}

# Адреса для прогрева. Sets — ключи наборов по порядку; повторы адресов
# убираются. -Check — наборы сайтов проверки (раздел checks, по умолчанию ip).
# Итог: Check, Country, CountryListed (есть ли сайты этой страны), Sets, Titles, Urls,
# Missing (неизвестные ключи), Errors. Случайный выбор (pick) каждый раз свой:
# прогревы разных личностей и разных дней не совпадают.
function Get-WarmupPlan($Summary, [string[]]$Sets, [switch]$Check) {
    if (-not @($Sets | Where-Object { $_ }).Count) { $Sets = if ($Check) { @($WarmupDefaultCheck) } else { @('common') } }
    $data = Read-WarmupSites
    $source = if ($Check) { $data.Checks } else { $data.Sets }
    $kind = if ($Check) { 'набора проверки' } else { 'набора прогрева' }
    $country = Get-IdentityCountry $Summary
    $entry = if ($country -and $data.Countries.Contains($country)) { $data.Countries[$country] } else { $data.Countries[$WarmupDefaultCountry] }
    $fallback = $data.Countries[$WarmupDefaultCountry]
    $google = if ($entry -and $entry.Google) { $entry.Google } elseif ($fallback -and $fallback.Google) { $fallback.Google } else { 'www.google.com' }
    $countrySites = if ($entry -and $entry.Sites.Count) { $entry.Sites } elseif ($fallback) { $fallback.Sites } else { @() }
    $plan = [pscustomobject]@{
        Check = [bool]$Check; Country = $country; CountryListed = [bool]($country -and $data.Countries.Contains($country))
        Sets = @(); Titles = @(); Urls = @(); Missing = @(); Errors = @($data.Errors)
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($key in @($Sets | Where-Object { $_ } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Select-Object -Unique)) {
        if (-not $source.Contains($key)) {
            $plan.Missing += $key
            $plan.Errors += "$kind '$key' нет (есть: $(if ($source.Count) { @($source.Keys) -join ', ' } else { 'ни одного' }))"
            continue
        }
        $set = $source[$key]
        $urls = @(foreach ($u in $set.Urls) {
            if ($u -eq '{country}') { $countrySites } else { $u -replace '\{google\}', $google }
        })
        $urls = @($urls | Where-Object { $_ } | Select-Object -Unique)
        if ($set.Pick -and $set.Pick -lt $urls.Count) { $urls = @($urls | Get-Random -Count $set.Pick) }
        $plan.Sets += $key
        $plan.Titles += $set.Title
        foreach ($u in $urls) { if ($seen.Add($u)) { $plan.Urls += $u } }
    }
    return $plan
}

function Get-WarmupLogPath($Summary) {
    if (-not $Summary.BrowserDataDir) { return $null }
    return Join-Path $Summary.BrowserDataDir $WarmupLogName
}

# Журнал прогревов профиля, от старых к новым: date, sets, titles, country, urls.
function Read-WarmupLog($Summary) {
    $path = Get-WarmupLogPath $Summary
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $doc = Read-ProfileDocument $path
        return @($doc['entries'] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['date'] })
    } catch { return @() }
}

# Запуск с сайтами проверки (Plan.Check) прогревом не считается и не записывается.
function Add-WarmupLogEntry($Summary, $Plan) {
    if ($Plan.PSObject.Properties['Check'] -and $Plan.Check) { return }
    $path = Get-WarmupLogPath $Summary
    if (-not $path) { return }
    $entries = New-Object System.Collections.ArrayList
    foreach ($e in @(Read-WarmupLog $Summary)) { [void]$entries.Add($e) }
    [void]$entries.Add([ordered]@{
        date = (Get-Date).ToString('yyyy-MM-dd HH:mm'); sets = @($Plan.Sets); titles = @($Plan.Titles)
        country = $Plan.Country; urls = $Plan.Urls.Count
    })
    if ($entries.Count -gt $WarmupLogMax) { $entries = @($entries | Select-Object -Last $WarmupLogMax) }
    [void][IO.Directory]::CreateDirectory((Split-Path $path))
    $json = [ordered]@{ entries = $entries } | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

# Сводка для окна и -Info: Count, Last (запись), Text.
function Get-WarmupState($Summary) {
    $entries = @(Read-WarmupLog $Summary)
    if (-not $entries.Count) {
        return [pscustomobject]@{ Count = 0; Last = $null; Text = 'не выполнялся' }
    }
    $last = $entries[-1]
    $when = [string]$last['date']
    $ago = ''
    try {
        $days = ((Get-Date).Date - ([datetime]::ParseExact($when, 'yyyy-MM-dd HH:mm', $null)).Date).Days
        $ago = switch ($days) { 0 { 'сегодня' } 1 { 'вчера' } default { "$days дн. назад" } }
    } catch { }
    $what = @($last['titles'] | Where-Object { $_ }) -join ', '
    $text = "последний $when$(if ($ago) { " ($ago)" })$(if ($what) { ": $what" }) · всего $($entries.Count)"
    return [pscustomobject]@{ Count = $entries.Count; Last = $last; Text = $text }
}
