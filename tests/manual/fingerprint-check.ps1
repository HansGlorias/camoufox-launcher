#Requires -Version 5.1
# Снимок отпечатка личности: своя проба (fingerprint-probe.js) и публичные проверки
# (CreepJS, BrowserScan, Pixelscan, sannysoft, заголовки httpbin). Не входит в run-tests:
# ходит в сеть через прокси личности (трафик поставщика, запись в журнал IP).
# Запуск как обычный (Get-LaunchPlan + Start-IdentityBrowser), но временный профиль
# и Marionette. Настоящий профиль личности не трогается.
#   powershell -File tests\manual\fingerprint-check.ps1 -Name ph-t-1 -OutDir %TEMP%\fp\ph-t-1 [-Only "probe,headers"]
#   -ExtraConfigJson '{"ключ":значение}' / -ExtraPrefs / -DropPrefs — варианты «что если».
# Итог: report.json (проба), <страница>.txt и .png.
param(
    [Parameter(Mandatory)] [string]$Name,
    [Parameter(Mandatory)] [string]$OutDir,
    [switch]$Headless,
    [hashtable]$ExtraPrefs = @{},       # prefs поверх плана (для вариантов)
    [string[]]$DropPrefs = @(),         # prefs личности, которые убрать
    [string[]]$Only = @(),              # только эти страницы (What)
    [string]$ExtraConfigJson = '',      # ключи config поверх личности, JSON-объект или @файл
    [string]$ExtraPrefsJson = '',       # prefs поверх плана, JSON-объект или @файл
    [string[]]$DropConfig = @(),        # ключи config личности, которые убрать
    [string]$ChromeScript = ''          # JS-файл: выполнить в chrome-контексте после страниц (отладка), итог в chrome.json
)
$DropPrefs = @($DropPrefs | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$DropConfig = @($DropConfig | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
if ($ExtraPrefsJson.StartsWith('@')) { $ExtraPrefsJson = Get-Content -Raw -Encoding UTF8 $ExtraPrefsJson.Substring(1) }
if ($ExtraPrefsJson) { foreach ($pr in (ConvertFrom-Json $ExtraPrefsJson).PSObject.Properties) { $ExtraPrefs[$pr.Name] = $pr.Value } }
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path (Split-Path $PSScriptRoot)) 'launcher\camoufox-core.ps1')
Initialize-CamoufoxEngine ''
$probe = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'fingerprint-probe.js')
[void][IO.Directory]::CreateDirectory($OutDir)

$pages = @(
    @{ What = 'probe';     Url = 'https://example.com/';                         Wait = 2 }
    @{ What = 'creepjs';   Url = 'https://abrahamjuliot.github.io/creepjs/';     Wait = 35 }
    @{ What = 'browserscan'; Url = 'https://www.browserscan.net/';               Wait = 30 }
    @{ What = 'pixelscan'; Url = 'https://pixelscan.net/fingerprint-check';      Wait = 55 }
    @{ What = 'sannysoft'; Url = 'https://bot.sannysoft.com/';                   Wait = 10 }
    @{ What = 'headers';   Url = 'https://httpbin.org/headers';                  Wait = 1 }
    @{ What = 'tls';       Url = 'https://tls.peet.ws/api/all';                  Wait = 2 }
)
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
if ($Only) { $pages = @($pages | Where-Object { $Only -contains $_.What }) }

$summary = Get-ProfileSummary (Get-IdentityPath $Name)
$session = $null
if ($summary.ProxyRef) { $session = Resolve-IdentityProxySession -Name $Name -Progress { param($t) Write-Host $t } }
$plan = Get-LaunchPlan (Get-IdentityPath $Name) $session
if ($plan.Summary.Errors.Count) { throw ($plan.Summary.Errors -join '; ') }
$tmp = Join-Path $env:LOCALAPPDATA ('Camoufox\tmp\baseline-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
[void][IO.Directory]::CreateDirectory($tmp)
$port = Get-FreeTcpPort
$plan.Summary.BrowserDataDir = $tmp
$plan.Summary.BrowserProfileArgs = @('-no-remote', '-profile', $tmp)
if (-not $plan.UserPrefs) { $plan.UserPrefs = [ordered]@{} }
$extra = [ordered]@{ 'marionette.port' = $port; 'browser.shell.checkDefaultBrowser' = $false; 'browser.aboutwelcome.enabled' = $false;
    'datareporting.policy.dataSubmissionEnabled' = $false; 'browser.startup.homepage_override.mstone' = 'ignore'; 'browser.startup.page' = 0
    # Без «рекомендованных» prefs Marionette: они меняют поведение страницы
    # (например, геолокация отвечала без разрешения), замер должен быть как у человека.
    'remote.prefs.recommended' = $false }
foreach ($k in $ExtraPrefs.Keys) { $extra[$k] = $ExtraPrefs[$k] }
foreach ($k in $extra.Keys) { $plan.UserPrefs[$k] = $extra[$k]; $plan.Summary.Prefs[$k] = $extra[$k] }
foreach ($k in $DropPrefs) { $plan.Summary.Prefs.Remove($k); if ($plan.UserPrefs.Contains($k)) { $plan.UserPrefs.Remove($k) } }
if ($ExtraConfigJson.StartsWith('@')) { $ExtraConfigJson = Get-Content -Raw -Encoding UTF8 $ExtraConfigJson.Substring(1) }   # @файл: кавычки в -File теряются
if ($ExtraConfigJson -or $DropConfig) {
    if ($ExtraConfigJson) { foreach ($pr in (ConvertFrom-Json $ExtraConfigJson).PSObject.Properties) { $plan.Summary.Config[$pr.Name] = $pr.Value } }
    foreach ($k in $DropConfig) { $plan.Summary.Config.Remove($k) }
    $plan.ConfigJson = $plan.Summary.Config | ConvertTo-Json -Depth 100 -Compress
}
$plan.PrefsJson = ConvertTo-AsciiJson ($plan.Summary.Prefs | ConvertTo-Json -Depth 100 -Compress)
($plan.Summary.Prefs | ConvertTo-Json -Depth 5) | Set-Content -Encoding UTF8 (Join-Path $OutDir 'prefs.json')

$launch = $null; $conn = $null
$report = [ordered]@{ identity = $Name; date = (Get-Date).ToString('yyyy-MM-dd HH:mm'); ip = $(if ($session) { $session.Ip }); headless = [bool]$Headless; pages = [ordered]@{} }
try {
    $bargs = @('-marionette'); if ($Headless) { $bargs = @('-headless') + $bargs }
    if ($ChromeScript) { $env:MOZ_REMOTE_ALLOW_SYSTEM_ACCESS = '1' }   # иначе Marionette не пускает в chrome-контекст
    $launch = Start-IdentityBrowser $plan $bargs -NoLast
    $conn = Connect-Marionette $port $launch.Process 90
    $s = $conn.Stream
    [void](Invoke-MarionetteCommand $s 1 'WebDriver:NewSession' @{ capabilities = @{ alwaysMatch = @{ pageLoadStrategy = 'eager' } } })
    [void](Invoke-MarionetteCommand $s 2 'WebDriver:SetTimeouts' @{ pageLoad = 90000; script = 15000 })
    $conn.Client.ReceiveTimeout = 110000
    $id = 10
    foreach ($p in $pages) {
        Write-Host "== $($p.What): $($p.Url)"
        $t = [Diagnostics.Stopwatch]::StartNew()
        try { $id++; [void](Invoke-MarionetteCommand $s $id 'WebDriver:Navigate' @{ url = $p.Url }) } catch { Write-Host "  навигация: $($_.Exception.Message)" }
        Write-Host ("  загрузилась за {0:0.0} с" -f $t.Elapsed.TotalSeconds)
        Start-Sleep -Seconds $p.Wait
        $entry = [ordered]@{ url = $p.Url; ms = 0 }
        if ($p.What -eq 'probe') {
            $res = [ordered]@{}
            $sections = [regex]::Split($probe, '(?m)^//@@ ') | Where-Object { $_.Trim() }
            foreach ($sec in $sections) {
                $nl = $sec.IndexOf("`n"); $sname = $sec.Substring(0, $nl).Trim(); $body = $sec.Substring($nl + 1)
                $js = "const done = arguments[arguments.length - 1];`nconst hash = s => { let h = 2166136261 >>> 0; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619) >>> 0; } return h.toString(16); };`n(async () => {`n$body`n})().then(v => done(JSON.stringify(v)), e => done(JSON.stringify('ERR ' + (e && e.message || e))));"
                $st = [Diagnostics.Stopwatch]::StartNew()
                # Открытый модальный диалог: запомнить текст и закрыть (иначе скрипт его «съест»).
                try { $id++; $alert = Invoke-MarionetteCommand $s $id 'WebDriver:GetAlertText' @{}
                      $res["dialog-before-$sname"] = [string]$alert.value; Write-Host "  диалог перед ${sname}: $($alert.value)"
                      $id++; [void](Invoke-MarionetteCommand $s $id 'WebDriver:DismissAlert' @{}) } catch { }
                try { $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteAsyncScript' @{ script = $js; args = @() }
                      $res[$sname] = ConvertFrom-Json ([string]$v.value) } catch { $res[$sname] = 'ERR ' + $_.Exception.Message }
                Write-Host ("  {0}: {1:0.0} с" -f $sname, $st.Elapsed.TotalSeconds)
            }
            $entry['result'] = $res
        } else {
            try { $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteScript' @{ script = 'return document.body ? document.body.innerText : ""'; args = @() }
                  [string]$v.value | Set-Content -Encoding UTF8 (Join-Path $OutDir "$($p.What).txt") } catch { $entry['error'] = $_.Exception.Message }
            try { $id++; $shot = Invoke-MarionetteCommand $s $id 'WebDriver:TakeScreenshot' @{ full = $true }
                  [IO.File]::WriteAllBytes((Join-Path $OutDir "$($p.What).png"), [Convert]::FromBase64String([string]$shot.value)) } catch { $entry['shotError'] = $_.Exception.Message }
        }
        $entry.ms = [int]$t.ElapsedMilliseconds
        $report.pages[$p.What] = $entry
    }
    if ($ChromeScript) {
        # Привилегированный код браузера: prefs, консоль, внутренние службы. Страницам не виден.
        $body = Get-Content -Raw -Encoding UTF8 $ChromeScript
        $js = "const done = arguments[arguments.length - 1];`n(async () => {`n$body`n})().then(v => done(JSON.stringify(v)), e => done(JSON.stringify('ERR ' + (e && e.message || e))));"
        try { $id++; [void](Invoke-MarionetteCommand $s $id 'Marionette:SetContext' @{ value = 'chrome' })
              $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteAsyncScript' @{ script = $js; args = @() }
              [string]$v.value | Set-Content -Encoding UTF8 (Join-Path $OutDir 'chrome.json')
              $id++; [void](Invoke-MarionetteCommand $s $id 'Marionette:SetContext' @{ value = 'content' }) } catch { "ERR $($_.Exception.Message)" | Set-Content -Encoding UTF8 (Join-Path $OutDir 'chrome.json') }
    }
    try { $id++; [void](Invoke-MarionetteCommand $s $id 'Marionette:Quit' @{ flags = @('eForceQuit') }) } catch { }
} finally {
    if ($conn) { try { $conn.Client.Close() } catch { } }
    if ($launch -and $launch.Process) { try { if (-not $launch.Process.WaitForExit(15000)) { & taskkill.exe /T /F /PID $launch.Process.Id 2>$null | Out-Null } } catch { } }
    for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $tmp); $i++) { try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 500 } }
}
$report | ConvertTo-Json -Depth 10 | Set-Content -Encoding UTF8 (Join-Path $OutDir 'report.json')
Write-Host "готово: $OutDir"
