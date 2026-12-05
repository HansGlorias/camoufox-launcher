#Requires -Version 5.1
# Эталон: та же проба (fingerprint-probe.js), но в обычном Firefox этой машины, на
# временном профиле и без прокси. Показывает, как настоящий Firefox ведёт себя здесь
# (высота экрана, WebGPU, геолокация, стабильность canvas), чтобы сверять с личностями.
#   powershell -File tests\manual\stock-firefox-probe.ps1 -OutDir %TEMP%\fp\stock [-Firefox путь] [-Runs 2]
param([Parameter(Mandatory)] [string]$OutDir, [string]$Firefox = "$env:ProgramFiles\Mozilla Firefox\firefox.exe", [int]$Runs = 1, [hashtable]$Prefs = @{},
      [string]$Sites = '')   # через запятую: creepjs,browserscan,pixelscan,sannysoft,headers,tls — текст и снимок страницы
$SiteMap = @{
    creepjs = @('https://abrahamjuliot.github.io/creepjs/', 35); browserscan = @('https://www.browserscan.net/', 30)
    pixelscan = @('https://pixelscan.net/fingerprint-check', 35); sannysoft = @('https://bot.sannysoft.com/', 10)
    headers = @('https://httpbin.org/headers', 1); tls = @('https://tls.peet.ws/api/all', 2)
}
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path (Split-Path $PSScriptRoot)) 'launcher\camoufox-core.ps1')
$probe = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'fingerprint-probe.js')
[void][IO.Directory]::CreateDirectory($OutDir)
for ($run = 1; $run -le $Runs; $run++) {
    $tmp = Join-Path $env:TEMP ('stock-ff-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($tmp)
    $port = Get-FreeTcpPort
    $all = @{ 'marionette.port' = $port; 'remote.prefs.recommended' = $false; 'browser.shell.checkDefaultBrowser' = $false
              'browser.aboutwelcome.enabled' = $false; 'datareporting.policy.dataSubmissionEnabled' = $false
              'browser.startup.homepage_override.mstone' = 'ignore'; 'geo.prompt.open_system_prefs' = $false }
    foreach ($k in $Prefs.Keys) { $all[$k] = $Prefs[$k] }
    $lines = foreach ($k in $all.Keys) { 'user_pref({0}, {1});' -f (ConvertTo-Json $k), (ConvertTo-Json $all[$k] -Compress) }
    [IO.File]::WriteAllLines((Join-Path $tmp 'user.js'), $lines)
    $proc = Start-Process -FilePath $Firefox -ArgumentList @('-no-remote', '-profile', "`"$tmp`"", '-marionette') -PassThru
    $conn = $null
    try {
        $conn = Connect-Marionette $port $proc 90
        $s = $conn.Stream; $conn.Client.ReceiveTimeout = 110000
        [void](Invoke-MarionetteCommand $s 1 'WebDriver:NewSession' @{ capabilities = @{ alwaysMatch = @{ pageLoadStrategy = 'eager' } } })
        [void](Invoke-MarionetteCommand $s 2 'WebDriver:SetTimeouts' @{ pageLoad = 90000; script = 15000 })
        [void](Invoke-MarionetteCommand $s 3 'WebDriver:Navigate' @{ url = 'https://example.com/' })
        Start-Sleep 2
        $id = 10; $res = [ordered]@{}
        foreach ($sec in ([regex]::Split($probe, '(?m)^//@@ ') | Where-Object { $_.Trim() })) {
            $nl = $sec.IndexOf("`n"); $sname = $sec.Substring(0, $nl).Trim(); $body = $sec.Substring($nl + 1)
            $js = "const done = arguments[arguments.length - 1];`nconst hash = s => { let h = 2166136261 >>> 0; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619) >>> 0; } return h.toString(16); };`n(async () => {`n$body`n})().then(v => done(JSON.stringify(v)), e => done(JSON.stringify('ERR ' + (e && e.message || e))));"
            try { $id++; $a = Invoke-MarionetteCommand $s $id 'WebDriver:GetAlertText' @{}; $res["dialog-before-$sname"] = [string]$a.value; $id++; [void](Invoke-MarionetteCommand $s $id 'WebDriver:DismissAlert' @{}) } catch { }
            try { $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteAsyncScript' @{ script = $js; args = @() }; $res[$sname] = ConvertFrom-Json ([string]$v.value) } catch { $res[$sname] = 'ERR ' + $_.Exception.Message }
        }
        foreach ($site in @($Sites -split ',' | Where-Object { $_ })) {
            $u = $SiteMap[$site]; if (-not $u) { continue }
            try { $id++; [void](Invoke-MarionetteCommand $s $id 'WebDriver:Navigate' @{ url = $u[0] }) } catch { Write-Host "  ${site}: $($_.Exception.Message)" }
            Start-Sleep -Seconds $u[1]
            try { $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteScript' @{ script = 'return document.body ? document.body.innerText : ""'; args = @() }
                  [string]$v.value | Set-Content -Encoding UTF8 (Join-Path $OutDir "$site$run.txt") } catch { }
            try { $id++; $shot = Invoke-MarionetteCommand $s $id 'WebDriver:TakeScreenshot' @{ full = $true }
                  [IO.File]::WriteAllBytes((Join-Path $OutDir "$site$run.png"), [Convert]::FromBase64String([string]$shot.value)) } catch { }
        }
        try { $id++; [void](Invoke-MarionetteCommand $s $id 'Marionette:Quit' @{ flags = @('eForceQuit') }) } catch { }
        @{ browser = $Firefox; run = $run; pages = @{ probe = @{ result = $res } } } | ConvertTo-Json -Depth 10 | Set-Content -Encoding UTF8 (Join-Path $OutDir "report$run.json")
    } finally {
        if ($conn) { try { $conn.Client.Close() } catch { } }
        try { if (-not $proc.WaitForExit(15000)) { & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null } } catch { }
        Start-Sleep 1; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Write-Host "готово: $OutDir"
