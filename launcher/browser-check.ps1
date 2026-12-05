#Requires -Version 5.1
<#
    Проверка браузером: открывает ли личность страницы через свой прокси.

    curl-проверка (Get-ProxyExitIp) и браузер подключаются к прокси по-разному: у
    шлюза бывает несколько адресов, SOCKS с логином в Firefox идёт через
    расширение лаунчера, и «проверка прошла» ещё не значит, что сайт откроется.
    Test-IdentityBrowser запускает личность так же, как обычный запуск
    (Get-LaunchPlan + Start-IdentityBrowser), но без окна (-headless), на
    временном профиле (настоящий профиль личности не трогается: ни куки, ни
    история) и с Marionette на свободном порту. Через Marionette открываются
    ipify (адрес выхода, должен совпасть с IP проверки) и Google. Браузер
    закрывается, временный профиль удаляется. Итог пишется в личность
    (browserCheck: ok, date, ip, error); не прошло — у личности замечание.

    Протокол Marionette: сообщения «длина:JSON», команда [0, id, имя, параметры],
    ответ [1, id, ошибка, значение]. Dot-source из camoufox-core.ps1.
#>

$BrowserCheckUrls = @(
    @{ Url = 'https://api.ipify.org/?format=json'; What = 'ipify'; Ip = $true }
    @{ Url = 'https://www.google.com/'; What = 'Google' }
)

function Get-FreeTcpPort {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $l.Start()
    try { return ([Net.IPEndPoint]$l.LocalEndpoint).Port } finally { $l.Stop() }
}

function Read-MarionetteMessage($Stream) {
    $head = New-Object Text.StringBuilder
    while ($true) {
        $b = $Stream.ReadByte()
        if ($b -lt 0) { throw 'Marionette закрыл соединение' }
        if ($b -eq 58) { break }   # ':'
        [void]$head.Append([char]$b)
        if ($head.Length -gt 12) { throw 'Marionette: неверный заголовок сообщения' }
    }
    $len = [int]$head.ToString()
    $buf = New-Object byte[] $len
    $got = 0
    while ($got -lt $len) {
        $n = $Stream.Read($buf, $got, $len - $got)
        if ($n -le 0) { throw 'Marionette закрыл соединение' }
        $got += $n
    }
    return ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($buf))
}

# Команда Marionette. Ошибка браузера — исключением с его текстом.
function Invoke-MarionetteCommand($Stream, [int]$Id, [string]$Command, $Params) {
    $json = ConvertTo-Json -InputObject @(0, $Id, $Command, $Params) -Depth 10 -Compress
    $body = [Text.Encoding]::UTF8.GetBytes($json)
    $head = [Text.Encoding]::ASCII.GetBytes("$($body.Length):")
    $Stream.Write($head, 0, $head.Length)
    $Stream.Write($body, 0, $body.Length)
    $Stream.Flush()
    $r = Read-MarionetteMessage $Stream
    if ($null -ne $r[2]) {
        $msg = [string]$r[2].message
        if (-not $msg) { $msg = [string]$r[2].error }
        throw $msg
    }
    return $r[3]
}

# Подключение к Marionette, пока браузер жив и не вышло время.
function Connect-Marionette([int]$Port, $Process, [int]$TimeoutSec = 60) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ($Process -and $Process.HasExited) { throw "браузер закрылся при запуске (код $($Process.ExitCode))" }
        $client = New-Object Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Port)
            $client.ReceiveTimeout = 90000; $client.SendTimeout = 15000
            $stream = $client.GetStream()
            [void](Read-MarionetteMessage $stream)   # приветствие: applicationType, marionetteProtocol
            return [pscustomobject]@{ Client = $client; Stream = $stream }
        } catch { $client.Close() }
        Start-Sleep -Milliseconds 500
    }
    throw "Marionette не ответил за $TimeoutSec с (порт $Port)"
}

# Ошибка из страницы about:neterror?e=proxyConnectFailure&... — коротко по-русски.
function Format-BrowserNetError([string]$Text) {
    $code = if ($Text -match 'about:neterror\?e=(\w+)') { $Matches[1] } elseif ($Text -match 'e=(\w+)') { $Matches[1] } else { '' }
    $what = switch ($code) {
        'proxyConnectFailure' { 'прокси не принял соединение' }
        'proxyResolveFailure' { 'адрес прокси не нашёлся' }
        'netTimeout'          { 'страница не ответила вовремя' }
        'connectionFailure'   { 'соединение не установилось' }
        'netReset'            { 'соединение сброшено' }
        'nssFailure2'         { 'ошибка TLS' }
        'unknownSocketType'   { 'прокси ответил не тем протоколом' }
        default               { '' }
    }
    if ($what) { return "$what ($code)" }
    if ($Text -match 'Navigation timed out after (\d+) ms') { return "страница не загрузилась за $([int]$Matches[1] / 1000) с" }
    return $Text
}

# Дольше этого страница открывается — не провал, а замечание «медленный IP».
$BrowserCheckSlowMs = 20000

# Итог одной страницы по тому, что в ней оказалось. Успех — по заголовку или
# тексту (pageLoadStrategy eager: хватает DOMContentLoaded), а не по полной
# загрузке: тайм-аут навигации при уже показанной странице — тоже успех, только медленный.
# $Values — [documentURI, title, innerText]; $NavError — ошибка WebDriver:Navigate или $null.
# Итог: Ok, Text, Ip, Slow, Error.
function Get-BrowserPageResult($Check, $Values, [string]$NavError, [int]$Ms, [string]$ExpectedIp) {
    $r = [pscustomobject]@{ Ok = $false; Text = ''; Ip = $null; Slow = $Ms -gt $BrowserCheckSlowMs; Error = $null }
    $vals = @($Values)
    $uri = [string]$vals[0]; $title = ([string]$vals[1]).Trim(); $body = ([string]$vals[2]).Trim()
    if ($uri -like 'about:neterror*') { $r.Error = Format-BrowserNetError $uri; return $r }
    if ($NavError -and $NavError -match 'about:neterror|Reached error page') { $r.Error = Format-BrowserNetError $NavError; return $r }
    if ($Check.Ip) {
        $ip = $null
        try { $ip = [string](ConvertFrom-Json $body).ip } catch { }
        if (-not $ip) {
            $r.Error = if ($NavError) { Format-BrowserNetError $NavError } elseif ($body) { "вместо адреса: $(Shorten $body 80)" } else { 'пустая страница' }
            return $r
        }
        $r.Ip = $ip; $r.Text = $ip
        if ($ExpectedIp -and $ip -ne $ExpectedIp) { $r.Error = "браузер вышел с $ip, а проверка прокси — с ${ExpectedIp}: сеанс не тот или не липкий"; return $r }
    } else {
        if (-not $title -and -not $body) {
            $r.Error = if ($NavError) { Format-BrowserNetError $NavError } else { 'пустая страница' }
            return $r
        }
        $r.Text = if ($title) { $title } else { Shorten $body 60 }
    }
    # Навигация не дождалась конца, но страница уже показана — медленно, а не провал.
    if ($NavError) { $r.Slow = $true }
    $r.Ok = $true
    return $r
}

function Format-BrowserMs([int]$Ms) { return '{0:0.#} с' -f ($Ms / 1000) }

# Проверка браузером. $Session — проверенный сеанс прокси (как для запуска);
# у личности с учётной записью без него проверка не выполняется. Итог: Ok, Ip, ExpectedIp,
# Pages (What, Ok, Ms, Text, Slow), Slow, Warning, Times («ipify 11 с · Google 34 с»),
# Error, Ms. Ничего не пишет — это Save-IdentityBrowserCheck.
function Test-IdentityBrowser {
    param([string]$Name, $Session, [int]$TimeoutSec = 60, [scriptblock]$Progress)
    $say = { param($t) if ($Progress) { [void](& $Progress $t) } }.GetNewClosure()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = [pscustomobject]@{ Ok = $false; Ip = $null; ExpectedIp = $(if ($Session) { $Session.Ip }); Pages = @(); Slow = $false; Warning = $null; Times = ''; Error = $null; Ms = 0 }
    $path = Get-IdentityPath $Name
    $plan = Get-LaunchPlan $path $Session
    if ($plan.Summary.Errors.Count) { $res.Error = 'личность с ошибками: ' + ($plan.Summary.Errors -join '; '); return $res }
    # Настоящий профиль открыт — не мешаю (и расширение прокси под ним не переписываю).
    if ($plan.Summary.BrowserDataDir -and (Test-BrowserProfileInUse $plan.Summary.BrowserDataDir)) {
        $res.Error = 'браузер с этой личностью сейчас открыт: закройте его и проверьте снова'; return $res
    }
    $tmp = Join-Path $env:LOCALAPPDATA ('Camoufox\tmp\browser-check-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    [void][IO.Directory]::CreateDirectory($tmp)
    $port = Get-FreeTcpPort
    $plan.Summary.BrowserDataDir = $tmp
    $plan.Summary.BrowserProfileArgs = @('-no-remote', '-profile', $tmp)
    if (-not $plan.UserPrefs) { $plan.UserPrefs = [ordered]@{} }
    $extra = [ordered]@{
        'marionette.port' = $port
        'browser.shell.checkDefaultBrowser' = $false
        'browser.aboutwelcome.enabled' = $false
        'datareporting.policy.dataSubmissionEnabled' = $false
        'browser.startup.homepage_override.mstone' = 'ignore'
    }
    foreach ($k in $extra.Keys) { $plan.UserPrefs[$k] = $extra[$k]; $plan.Summary.Prefs[$k] = $extra[$k] }
    $plan.PrefsJson = ConvertTo-AsciiJson ($plan.Summary.Prefs | ConvertTo-Json -Depth 100 -Compress)
    $launch = $null; $conn = $null
    try {
        & $say "проверка браузером: запуск личности без окна (Marionette, порт $port)..."
        $launch = Start-IdentityBrowser $plan @('-headless', '-marionette') -NoLast
        $conn = Connect-Marionette $port $launch.Process 60
        $s = $conn.Stream
        # eager: навигация заканчивается на DOMContentLoaded, не ждёт картинок и счётчиков.
        [void](Invoke-MarionetteCommand $s 1 'WebDriver:NewSession' @{ capabilities = @{ alwaysMatch = @{ acceptInsecureCerts = $false; pageLoadStrategy = 'eager' } } })
        [void](Invoke-MarionetteCommand $s 2 'WebDriver:SetTimeouts' @{ pageLoad = $TimeoutSec * 1000; script = 15000 })
        $id = 10
        $fails = @(); $slow = @()
        foreach ($u in $BrowserCheckUrls) {
            $page = [pscustomobject]@{ What = $u.What; Url = $u.Url; Ok = $false; Ms = 0; Text = ''; Slow = $false }
            $t = [Diagnostics.Stopwatch]::StartNew()
            $navError = $null
            try { $id++; [void](Invoke-MarionetteCommand $s $id 'WebDriver:Navigate' @{ url = $u.Url }) } catch { $navError = [string]$_.Exception.Message }
            $vals = @('', '', '')
            try {
                $id++; $v = Invoke-MarionetteCommand $s $id 'WebDriver:ExecuteScript' @{ script = 'return [document.documentURI, document.title, document.body ? document.body.innerText.slice(0, 300) : ""]'; args = @() }
                $vals = @($v.value)
            } catch { if (-not $navError) { $navError = [string]$_.Exception.Message } }
            $t.Stop(); $page.Ms = [int]$t.ElapsedMilliseconds
            $pr = Get-BrowserPageResult $u $vals $navError $page.Ms $res.ExpectedIp
            $page.Ok = $pr.Ok; $page.Slow = $pr.Slow
            $page.Text = if ($pr.Ok) { $pr.Text } else { $pr.Error }
            if ($pr.Ip) { $res.Ip = $pr.Ip }
            if (-not $pr.Ok) { $fails += "$($u.What): $($pr.Error)" }
            elseif ($pr.Slow) { $slow += "$($u.What) $(Format-BrowserMs $page.Ms)" }
            $res.Pages += $page
            & $say ("  {0}: {1} ({2})" -f $u.What, $(if ($page.Ok) { 'открылся' + $(if ($page.Text) { ' — ' + (Shorten $page.Text 60) }) + $(if ($page.Slow) { ', медленно' }) } else { 'не открылся — ' + $page.Text }), (Format-BrowserMs $page.Ms))
        }
        $res.Times = (@($res.Pages | ForEach-Object { "$($_.What) $(Format-BrowserMs $_.Ms)" }) -join ' · ')
        if ($slow.Count) { $res.Slow = $true; $res.Warning = "медленный IP: $($slow -join ', ') (дольше $($BrowserCheckSlowMs / 1000) с)" }
        if ($fails.Count) { $res.Error = $fails -join '; ' } else { $res.Ok = $true }
        if ($res.Warning) { & $say "  замечание: $($res.Warning)" }
        try { $id++; [void](Invoke-MarionetteCommand $s $id 'Marionette:Quit' @{ flags = @('eForceQuit') }) } catch { }
    } catch {
        $res.Error = [string]$_.Exception.Message
    } finally {
        if ($conn) { try { $conn.Client.Close() } catch { } }
        # Только свой процесс (и его дочерние): чужие окна Camoufox не трогаю.
        if ($launch -and $launch.Process) {
            try { if (-not $launch.Process.WaitForExit(15000)) { & taskkill.exe /T /F /PID $launch.Process.Id 2>$null | Out-Null } } catch { }
        }
        for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $tmp); $i++) {
            try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 500 }
        }
    }
    $sw.Stop(); $res.Ms = [int]$sw.ElapsedMilliseconds
    return $res
}

# Итог проверки браузером — в личность (browserCheck), перед prefs и config.
function Save-IdentityBrowserCheck([string]$Name, $Result) {
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $check = [ordered]@{ ok = [bool]$Result.Ok; date = (Get-Date).ToString('yyyy-MM-dd HH:mm') }
    if ($Result.Ip) { $check['ip'] = $Result.Ip }
    if ($Result.PSObject.Properties['Times'] -and $Result.Times) { $check['times'] = [string]$Result.Times }
    if ($Result.PSObject.Properties['Warning'] -and $Result.Warning) { $check['warning'] = [string]$Result.Warning }
    if (-not $Result.Ok) { $check['error'] = [string]$Result.Error }
    $new = [ordered]@{}
    foreach ($k in $doc.Keys) {
        if ($k -eq 'browserCheck') { continue }
        if ($k -in 'prefs', 'config' -and -not $new.Contains('browserCheck')) { $new['browserCheck'] = $check }
        $new[$k] = $doc[$k]
    }
    if (-not $new.Contains('browserCheck')) { $new['browserCheck'] = $check }
    return Save-IdentityText $Name (ConvertTo-IdentityText $new)
}

# Проверка браузером по имени: сеанс прокси — как перед запуском (у учётной записи —
# Resolve-IdentityProxySession, та же метка, если IP годится), итог — в личность.
function Invoke-IdentityBrowserCheck {
    param([string]$Name, $Session, [scriptblock]$Progress)
    $summary = Get-ProfileSummary (Get-IdentityPath $Name)
    if (-not $summary.Proxy -and -not $summary.ProxyRef) { throw "у личности '$Name' нет прокси: проверять нечего" }
    if ($summary.ProxyRef -and -not $Session) { $Session = Resolve-IdentityProxySession -Name $Name -Progress $Progress }
    $r = Test-IdentityBrowser -Name $Name -Session $Session -Progress $Progress
    [void](Save-IdentityBrowserCheck $Name $r)
    return $r
}
