#Requires -Version 5.1
<#
    2FA для личностей: коды TOTP (RFC 6238) по секретам, сохранённым в лаунчере.

    Секрет — та же строка, что сайт показывает при включении 2FA (QR-код или ключ
    вида JBSW Y3DP …), или ссылка otpauth://totp/… из приложения-аутентификатора
    (Ente Auth, Aegis, Google Authenticator: «показать QR» или экспорт открытым текстом).
    Коды считаются так же, как в этих приложениях: HMAC от секрета и номера
    30-секундного интервала. Сеть не нужна, но часы компьютера должны быть точными.

    Хранилище — identities\.2fa (JSON), общее для всех личностей, входит в резервную
    копию. Секреты зашифрованы DPAPI (CurrentUser): расшифровать их может только этот
    пользователь Windows на этом компьютере. Для переноса на другой компьютер —
    экспорт ссылок otpauth (-TotpExport, «Экспорт…» в окне паролей).

    Передача кодов без секрета: файл HTML с кодами, вычисленными заранее на заданный
    срок (New-TotpCodesFile). Открывается в любом браузере, после срока бесполезен.

    Переименование, удаление и восстановление личности переносят её записи, как у
    журнала результатов (results.ps1).
    Подключается точкой в конце camoufox-core.ps1.
#>

Add-Type -AssemblyName System.Security

$TotpPath = Join-Path $ProfilesDir '.2fa'
$TotpVersion = 1
$TotpEntropy = [Text.Encoding]::UTF8.GetBytes('Camoufox.TOTP.v1')
$TotpAlgorithms = @('SHA1', 'SHA256', 'SHA512')
$TotpCodesMaxHours = 168
$TotpSiteMax = 80

# ---- base32 и коды -------------------------------------------------------

$Base32Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'

# Ключ из base32: регистр, пробелы, дефисы и «=» в конце не важны.
function ConvertFrom-Base32([string]$Text) {
    $clean = ($Text -replace '[\s\-]', '').TrimEnd('=').ToUpperInvariant()
    if (-not $clean) { throw 'секрет пуст' }
    $bytes = New-Object System.Collections.Generic.List[byte]
    $buffer = 0; $bits = 0
    foreach ($ch in $clean.ToCharArray()) {
        $v = $Base32Alphabet.IndexOf($ch)
        if ($v -lt 0) { throw "секрет содержит недопустимый знак «$ch»: нужен ключ base32 (буквы A–Z и цифры 2–7)" }
        $buffer = (($buffer -shl 5) -bor $v) -band 0xFFFF
        $bits += 5
        if ($bits -ge 8) { $bits -= 8; $bytes.Add([byte](($buffer -shr $bits) -band 0xFF)) }
    }
    return ,$bytes.ToArray()
}

function ConvertTo-Base32([byte[]]$Bytes) {
    $sb = New-Object System.Text.StringBuilder
    $buffer = 0; $bits = 0
    foreach ($b in $Bytes) {
        $buffer = (($buffer -shl 8) -bor $b) -band 0xFFFF
        $bits += 8
        while ($bits -ge 5) { $bits -= 5; [void]$sb.Append($Base32Alphabet[($buffer -shr $bits) -band 31]) }
    }
    if ($bits -gt 0) { [void]$sb.Append($Base32Alphabet[($buffer -shl (5 - $bits)) -band 31]) }
    return $sb.ToString()
}

# Секунды Unix. Время без указания пояса (Kind = Unspecified) считается UTC.
function Get-UnixSeconds([datetime]$Time) {
    $utc = if ($Time.Kind -eq [DateTimeKind]::Local) { $Time.ToUniversalTime() } else { $Time }
    return [long][Math]::Floor(($utc - [datetime]'1970-01-01').TotalSeconds)
}

# Код TOTP для момента $Time (UTC) или для номера интервала $Step.
function Get-TotpCode([byte[]]$Key, [datetime]$Time = [datetime]::UtcNow, [int]$Digits = 6, [int]$Period = 30, [string]$Algorithm = 'SHA1', [long]$Step = -1) {
    if ($Step -lt 0) { $Step = [long][Math]::Floor((Get-UnixSeconds $Time) / $Period) }
    $counter = [BitConverter]::GetBytes([long]$Step)
    if ([BitConverter]::IsLittleEndian) { [array]::Reverse($counter) }
    $hmac = switch ($Algorithm.ToUpperInvariant()) {
        'SHA256' { New-Object System.Security.Cryptography.HMACSHA256 (, $Key) }
        'SHA512' { New-Object System.Security.Cryptography.HMACSHA512 (, $Key) }
        default  { New-Object System.Security.Cryptography.HMACSHA1 (, $Key) }
    }
    try { $hash = $hmac.ComputeHash($counter) } finally { $hmac.Dispose() }
    $offset = $hash[$hash.Length - 1] -band 0x0F
    $binary = (([int]$hash[$offset] -band 0x7F) -shl 24) -bor ([int]$hash[$offset + 1] -shl 16) -bor ([int]$hash[$offset + 2] -shl 8) -bor [int]$hash[$offset + 3]
    $code = [long]$binary % [long][Math]::Pow(10, $Digits)
    return $code.ToString().PadLeft($Digits, '0')
}

# ---- ссылки otpauth ------------------------------------------------------

# Ссылка otpauth://totp/… или ключ base32 -> Secret (base32 без пробелов), Issuer,
# Account, Digits, Period, Algorithm.
function ConvertFrom-OtpAuthText([string]$Text) {
    $t = ([string]$Text).Trim()
    $r = [ordered]@{ Secret = $null; Issuer = ''; Account = ''; Digits = 6; Period = 30; Algorithm = 'SHA1' }
    if (-not $t) { throw 'вставьте ключ из настроек 2FA сайта или ссылку otpauth://' }
    if ($t -match '^otpauth-migration://') { throw 'ссылка экспорта Google Authenticator (otpauth-migration) не поддерживается: в приложении откройте запись и экспортируйте её как otpauth:// или введите ключ' }
    if ($t -match '^otpauth://') {
        if ($t -notmatch '^otpauth://([^/?]+)/([^?]*)(?:\?(.*))?$') { throw 'ссылка otpauth не разобрана: ожидается otpauth://totp/Сайт:логин?secret=…' }
        $type = $Matches[1].ToLowerInvariant(); $label = [Uri]::UnescapeDataString($Matches[2]); $query = $Matches[3]
        if ($type -eq 'hotp') { throw 'коды HOTP (по счётчику) не поддерживаются: только TOTP (по времени)' }
        if ($type -ne 'totp') { throw "тип «$type» не поддерживается: только otpauth://totp/" }
        $params = @{}
        foreach ($pair in @(([string]$query) -split '&' | Where-Object { $_ })) {
            $i = $pair.IndexOf('=')
            $k = if ($i -ge 0) { $pair.Substring(0, $i) } else { $pair }
            $v = if ($i -ge 0) { $pair.Substring($i + 1) } else { '' }
            $params[[Uri]::UnescapeDataString($k).ToLowerInvariant()] = [Uri]::UnescapeDataString($v.Replace('+', ' '))
        }
        if (-not $params['secret']) { throw 'в ссылке otpauth нет secret=' }
        $r.Secret = $params['secret']
        $colon = $label.IndexOf(':')
        if ($colon -ge 0) { $r.Issuer = $label.Substring(0, $colon).Trim(); $r.Account = $label.Substring($colon + 1).Trim() }
        else { $r.Account = $label.Trim() }
        if ($params['issuer']) { $r.Issuer = $params['issuer'].Trim() }
        if ($params['digits']) {
            $d = 0
            if (-not [int]::TryParse($params['digits'], [ref]$d) -or $d -lt 6 -or $d -gt 8) { throw "digits=$($params['digits']): поддерживается 6–8 цифр" }
            $r.Digits = $d
        }
        if ($params['period']) {
            $p = 0
            if (-not [int]::TryParse($params['period'], [ref]$p) -or $p -lt 10 -or $p -gt 300) { throw "period=$($params['period']): поддерживается 10–300 с" }
            $r.Period = $p
        }
        if ($params['algorithm']) {
            $a = $params['algorithm'].ToUpperInvariant()
            if ($TotpAlgorithms -notcontains $a) { throw "algorithm=$($params['algorithm']): поддерживаются SHA1, SHA256, SHA512" }
            $r.Algorithm = $a
        }
    } else {
        $r.Secret = $t
    }
    $key = ConvertFrom-Base32 $r.Secret
    if ($key.Length -lt 8) { throw 'секрет слишком короткий: нужен ключ из настроек 2FA сайта (обычно 16–32 знака)' }
    $r.Secret = ConvertTo-Base32 $key
    return [pscustomobject]$r
}

function ConvertTo-OtpAuthUri([string]$Secret, [string]$Issuer, [string]$Account, [int]$Digits = 6, [int]$Period = 30, [string]$Algorithm = 'SHA1') {
    $label = if ($Issuer -and $Account) { [Uri]::EscapeDataString($Issuer) + ':' + [Uri]::EscapeDataString($Account) }
             elseif ($Account) { [Uri]::EscapeDataString($Account) } else { [Uri]::EscapeDataString($Issuer) }
    $q = "secret=$Secret"
    if ($Issuer) { $q += '&issuer=' + [Uri]::EscapeDataString($Issuer) }
    if ($Algorithm -and $Algorithm -ne 'SHA1') { $q += "&algorithm=$Algorithm" }
    if ($Digits -ne 6) { $q += "&digits=$Digits" }
    if ($Period -ne 30) { $q += "&period=$Period" }
    return "otpauth://totp/$label`?$q"
}

# ---- хранилище -----------------------------------------------------------

function Protect-TotpSecret([string]$Base32) {
    $bytes = [Text.Encoding]::ASCII.GetBytes($Base32)
    return [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($bytes, $TotpEntropy, 'CurrentUser'))
}

function Unprotect-TotpSecret([string]$Protected) {
    try { $bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Protected), $TotpEntropy, 'CurrentUser') }
    catch { throw 'секрет зашифрован на другом компьютере или другим пользователем Windows: добавьте 2FA заново из экспорта otpauth или из приложения-аутентификатора' }
    return [Text.Encoding]::ASCII.GetString($bytes)
}

# Все записи. Битый файл — исключение: дописывать в него нельзя, иначе секреты будут потеряны.
function Read-TotpStore([string]$Path = $TotpPath) {
    $list = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $Path)) { return ,$list }
    try { $doc = Read-ProfileDocument $Path }
    catch { throw "хранилище 2FA $Path не читается: $($_.Exception.Message)" }
    if ($doc -isnot [System.Collections.IDictionary]) { throw "хранилище 2FA ${Path}: нужен объект { `"entries`": [ ... ] }" }
    foreach ($e in @($doc['entries'])) {
        if ($e -is [System.Collections.IDictionary] -and $e['id'] -and $e['identity'] -and $e['secret']) { [void]$list.Add($e) }
    }
    return ,$list
}

function Save-TotpStore($Entries, [string]$Path = $TotpPath) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    $doc = [ordered]@{ version = $TotpVersion; entries = @($Entries) }
    $text = ConvertTo-Json -InputObject $doc -Depth 6
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Сайт для записи: из поля, иначе из issuer ссылки. Возвращает текст ошибки или $null.
function Test-TotpSite([string]$Site) {
    $t = ([string]$Site).Trim()
    if (-not $t) { return 'укажите сайт или сервис' }
    if ($t.Length -gt $TotpSiteMax) { return "название сайта — не длиннее $TotpSiteMax знаков" }
    return $null
}

# Добавляет 2FA личности. $Text — ключ base32 или ссылка otpauth; $Site и $Account
# необязательны, если они есть в ссылке. Та же личность + сайт + учётная запись — ошибка.
function Add-IdentityTotp([string]$Name, [string]$Text, [string]$Site, [string]$Account, [string]$Path = $TotpPath) {
    $parsed = ConvertFrom-OtpAuthText $Text
    $site = if (([string]$Site).Trim()) { $Site.Trim() } else { $parsed.Issuer }
    $bad = Test-TotpSite $site
    if ($bad) { throw $bad }
    $account = if (([string]$Account).Trim()) { $Account.Trim() } else { $parsed.Account }
    $entries = Read-TotpStore $Path
    $same = @($entries | Where-Object { [string]$_['identity'] -ceq $Name -and -not $_['deleted'] -and [string]$_['site'] -ieq $site -and [string]$_['account'] -ieq $account })
    if ($same.Count) { throw "у личности «$Name» уже есть 2FA для $site$(if ($account) { " ($account)" }): удалите прежнюю запись, чтобы заменить её" }
    $entry = [ordered]@{
        id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        identity = $Name; site = $site; account = $account
        secret = Protect-TotpSecret $parsed.Secret
        digits = $parsed.Digits; period = $parsed.Period; algorithm = $parsed.Algorithm
        added = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    }
    [void]$entries.Add($entry)
    Save-TotpStore $entries $Path
    return $entry
}

function Remove-IdentityTotp([string]$Id, [string]$Path = $TotpPath) {
    $entries = Read-TotpStore $Path
    $keep = @($entries | Where-Object { [string]$_['id'] -cne $Id })
    if ($keep.Count -eq $entries.Count) { throw "запись 2FA «$Id» не найдена: возможно, она уже удалена" }
    Save-TotpStore $keep $Path
}

function Get-TotpEntry([string]$Id, $Entries) {
    if ($null -eq $Entries) { $Entries = Read-TotpStore }
    $e = @($Entries | Where-Object { [string]$_['id'] -ceq $Id -and -not $_['deleted'] }) | Select-Object -First 1
    if (-not $e) { throw "запись 2FA «$Id» не найдена (список: -Totp)" }
    return $e
}

# Записи личности (без помеченных удалёнными), по сайту.
function Get-IdentityTotp([string]$Name, $Entries) {
    if ($null -eq $Entries) { $Entries = Read-TotpStore }
    return @($Entries | Where-Object { [string]$_['identity'] -ceq $Name -and -not $_['deleted'] } | Sort-Object { [string]$_['site'] }, { [string]$_['account'] })
}

# Открытый секрет записи (base32).
function Get-TotpSecret($Entry) { return Unprotect-TotpSecret ([string]$Entry['secret']) }

# Текущий код: Code, Next (код следующего интервала), Remaining (секунд до смены), Error.
function Get-TotpNow($Entry, [datetime]$Now = [datetime]::UtcNow) {
    $res = [pscustomobject]@{ Code = $null; Next = $null; Remaining = 0; Error = $null }
    try { $key = ConvertFrom-Base32 (Get-TotpSecret $Entry) } catch { $res.Error = $_.Exception.Message; return $res }
    $period = [int]$Entry['period']; if ($period -le 0) { $period = 30 }
    $digits = [int]$Entry['digits']; if ($digits -le 0) { $digits = 6 }
    $unix = Get-UnixSeconds $Now
    $step = [long][Math]::Floor($unix / $period)
    $res.Code = Get-TotpCode $key -Digits $digits -Period $period -Algorithm ([string]$Entry['algorithm']) -Step $step
    $res.Next = Get-TotpCode $key -Digits $digits -Period $period -Algorithm ([string]$Entry['algorithm']) -Step ($step + 1)
    $res.Remaining = [int]($period - ($unix % $period))
    return $res
}

function Get-TotpUri($Entry) {
    return ConvertTo-OtpAuthUri (Get-TotpSecret $Entry) ([string]$Entry['site']) ([string]$Entry['account']) ([int]$Entry['digits']) ([int]$Entry['period']) ([string]$Entry['algorithm'])
}

# «123 456» для 6 цифр, «1234 5678» для 8.
function Format-TotpCode([string]$Code) {
    if (-not $Code) { return '' }
    $half = [int][Math]::Ceiling($Code.Length / 2)
    return $Code.Substring(0, $half) + ' ' + $Code.Substring($half)
}

function Format-TotpTitle($Entry) {
    return [string]$Entry['site'] + $(if ($Entry['account']) { ' · ' + [string]$Entry['account'] } else { '' })
}

# Строки для экспорта (с открытыми секретами): Identity, Folder, Site, Account, Secret, Uri, Added.
# Запись, которую не удалось расшифровать, пропускается и попадает в Errors.
function Get-TotpExportRows([string[]]$Names, $Entries) {
    if ($null -eq $Entries) { $Entries = Read-TotpStore }
    $folders = Get-IdentityFolders
    $rows = @(); $errors = @()
    foreach ($e in @($Entries | Where-Object { -not $_['deleted'] -and ($null -eq $Names -or $Names -ccontains [string]$_['identity']) } | Sort-Object { [string]$_['identity'] }, { [string]$_['site'] })) {
        $n = [string]$e['identity']
        try { $secret = Get-TotpSecret $e } catch { $errors += "$n, $($e['site']): $($_.Exception.Message)"; continue }
        $rows += [pscustomobject]@{
            Identity = $n; Folder = $(if ($folders.Contains($n)) { $folders[$n] } else { '' })
            Site = [string]$e['site']; Account = [string]$e['account']; Secret = $secret
            Uri = ConvertTo-OtpAuthUri $secret ([string]$e['site']) ([string]$e['account']) ([int]$e['digits']) ([int]$e['period']) ([string]$e['algorithm'])
            Added = [string]$e['added']
        }
    }
    return [pscustomobject]@{ Rows = $rows; Errors = $errors }
}

# Текстовый файл: ссылка otpauth на строку. Импорт: Ente Auth («Импорт кодов» → «Простой
# текст»), Aegis, 2FAS и др. Возвращает число записанных ссылок.
function Export-TotpUris($Rows, [string]$Path) {
    $lines = @($Rows | ForEach-Object { $_.Uri })
    [IO.File]::WriteAllText($Path, ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    return $lines.Count
}

# ---- файл кодов на срок ---------------------------------------------------

# HTML с кодами, вычисленными заранее на $Hours часов от текущего интервала. Секрета в
# файле нет; после срока коды кончаются. Возвращает время окончания.
function New-TotpCodesFile($Entry, [int]$Hours, [string]$Path) {
    if ($Hours -lt 1 -or $Hours -gt $TotpCodesMaxHours) { throw "срок файла кодов — от 1 до $TotpCodesMaxHours ч" }
    $key = ConvertFrom-Base32 (Get-TotpSecret $Entry)
    $period = [int]$Entry['period']; if ($period -le 0) { $period = 30 }
    $digits = [int]$Entry['digits']; if ($digits -le 0) { $digits = 6 }
    $unix = Get-UnixSeconds ([datetime]::UtcNow)
    $start = [long][Math]::Floor($unix / $period)
    $count = [int][Math]::Ceiling($Hours * 3600 / $period)
    $sb = New-Object System.Text.StringBuilder ($count * $digits)
    for ($i = 0; $i -lt $count; $i++) { [void]$sb.Append((Get-TotpCode $key -Digits $digits -Period $period -Algorithm ([string]$Entry['algorithm']) -Step ($start + $i))) }
    $title = [Security.SecurityElement]::Escape((Format-TotpTitle $Entry))
    $site = [Security.SecurityElement]::Escape([string]$Entry['site'])
    $html = $TotpCodesTemplate.Replace('{{TITLE}}', $title).Replace('{{SITE}}', $site).
        Replace('{{START}}', [string]$start).Replace('{{PERIOD}}', [string]$period).Replace('{{DIGITS}}', [string]$digits).Replace('{{CODES}}', $sb.ToString())
    $dir = Split-Path $Path
    if ($dir) { [void][IO.Directory]::CreateDirectory($dir) }
    [IO.File]::WriteAllText($Path, $html, (New-Object System.Text.UTF8Encoding($false)))
    return [DateTimeOffset]::FromUnixTimeSeconds(($start + $count) * $period).LocalDateTime
}

$TotpCodesTemplate = @'
<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Код 2FA — {{SITE}}</title>
<style>
  :root { color-scheme: light dark; --bg: #f4f5f7; --card: #fff; --text: #1d2126; --dim: #6b7380; --accent: #2f7de1; --warn: #c47a00; }
  @media (prefers-color-scheme: dark) { :root { --bg: #16181c; --card: #1f2329; --text: #e7e9ec; --dim: #9aa3af; --accent: #5aa0ff; --warn: #e0a33a; } }
  body { margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center; background: var(--bg); color: var(--text); font: 15px/1.45 "Segoe UI", system-ui, sans-serif; }
  .card { background: var(--card); border-radius: 14px; padding: 26px 28px; width: min(380px, calc(100vw - 32px)); box-sizing: border-box; box-shadow: 0 4px 24px rgba(0,0,0,.12); text-align: center; }
  .title { font-weight: 600; font-size: 17px; word-break: break-word; }
  .code { font: 600 44px/1.1 Consolas, "Cascadia Mono", monospace; letter-spacing: 3px; margin: 18px 0 6px; cursor: pointer; user-select: all; }
  .bar { height: 4px; border-radius: 2px; background: rgba(127,127,127,.25); overflow: hidden; margin: 10px 0 8px; }
  .bar div { height: 100%; background: var(--accent); transition: width .9s linear; }
  .dim { color: var(--dim); font-size: 13px; }
  .next { margin-top: 6px; }
  .warn { color: var(--warn); }
</style>
</head>
<body>
<div class="card">
  <div class="title">{{TITLE}}</div>
  <div class="code" id="code" title="Нажмите, чтобы скопировать">——</div>
  <div class="bar"><div id="bar"></div></div>
  <div class="dim" id="left"></div>
  <div class="dim next" id="next"></div>
  <div class="dim" id="until" style="margin-top:14px"></div>
  <div class="dim" id="copied"></div>
</div>
<script>
  var START = {{START}}, PERIOD = {{PERIOD}}, DIGITS = {{DIGITS}}, CODES = "{{CODES}}";
  var COUNT = CODES.length / DIGITS;
  function fmt(c) { var h = Math.ceil(c.length / 2); return c.slice(0, h) + " " + c.slice(h); }
  function at(i) { return CODES.substr(i * DIGITS, DIGITS); }
  var endDate = new Date((START + COUNT) * PERIOD * 1000);
  document.getElementById("until").textContent = "Коды в этом файле действуют до " + endDate.toLocaleString("ru-RU", { day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" });
  function tick() {
    var now = Date.now() / 1000, step = Math.floor(now / PERIOD), i = step - START;
    var code = document.getElementById("code"), left = document.getElementById("left"), next = document.getElementById("next");
    if (i < 0) { code.textContent = "——"; left.innerHTML = '<span class="warn">Срок кодов ещё не начался: проверьте дату и время на устройстве</span>'; next.textContent = ""; return; }
    if (i >= COUNT) { code.textContent = "——"; left.innerHTML = '<span class="warn">Срок действия файла истёк: запросите новый файл кодов</span>'; next.textContent = ""; document.getElementById("bar").style.width = "0"; return; }
    var rest = Math.ceil(PERIOD - (now % PERIOD));
    code.textContent = fmt(at(i));
    left.textContent = "Код сменится через " + rest + " с";
    document.getElementById("bar").style.width = (100 * rest / PERIOD) + "%";
    next.textContent = (rest <= 7 && i + 1 < COUNT) ? "Следующий код: " + fmt(at(i + 1)) : "";
  }
  document.getElementById("code").addEventListener("click", function () {
    var t = this.textContent.replace(/\s/g, "");
    if (!/^\d+$/.test(t) || !navigator.clipboard) return;
    navigator.clipboard.writeText(t).then(function () { var c = document.getElementById("copied"); c.textContent = "Код скопирован"; setTimeout(function () { c.textContent = ""; }, 1500); });
  });
  tick(); setInterval(tick, 1000);
</script>
</body>
</html>
'@

# ---- перенос с личностью ---------------------------------------------------

function Rename-IdentityTotp([string]$Old, [string]$New, [string]$Path = $TotpPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-TotpStore $Path
    $n = 0
    foreach ($e in $entries) { if ([string]$e['identity'] -ceq $Old -and -not $e['deleted']) { $e['identity'] = $New; $n++ } }
    if ($n) { Save-TotpStore $entries $Path }
    return $n
}

function Set-IdentityTotpDeleted([string]$Name, [string]$TrashName, [string]$Path = $TotpPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-TotpStore $Path
    $n = 0
    foreach ($e in $entries) { if ([string]$e['identity'] -ceq $Name -and -not $e['deleted']) { $e['deleted'] = $TrashName; $n++ } }
    if ($n) { Save-TotpStore $entries $Path }
    return $n
}

function Restore-IdentityTotp([string]$TrashName, [string]$Name, [string]$Path = $TotpPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-TotpStore $Path
    $n = 0
    foreach ($e in $entries) { if ([string]$e['deleted'] -ceq $TrashName) { $e.Remove('deleted'); $e['identity'] = $Name; $n++ } }
    if ($n) { Save-TotpStore $entries $Path }
    return $n
}

# ---- QR-код --------------------------------------------------------------

# Кодировщик QR (ISO/IEC 18004): байтовый режим, уровень коррекции M, версия 1–40
# подбирается по длине, маска — по штрафным правилам 1, 2 и 4. Возвращает bool[,]
# [строка, столбец] без поля вокруг.
if (-not ('CamoufoxQr' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Text;

public static class CamoufoxQr {
    static readonly int[] EccPerBlock = { -1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28 };
    static readonly int[] NumBlocks   = { -1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49 };
    const int FormatBitsM = 0;

    static int RawModules(int ver) {
        int r = (16 * ver + 128) * ver + 64;
        if (ver >= 2) { int na = ver / 7 + 2; r -= (25 * na - 10) * na - 55; if (ver >= 7) r -= 36; }
        return r;
    }
    static int DataCodewords(int ver) { return RawModules(ver) / 8 - EccPerBlock[ver] * NumBlocks[ver]; }

    static int Mul(int x, int y) {
        int z = 0;
        for (int i = 7; i >= 0; i--) { z = (z << 1) ^ ((z >> 7) * 0x11D); z ^= ((y >> i) & 1) * x; }
        return z & 0xFF;
    }
    static byte[] Divisor(int degree) {
        byte[] r = new byte[degree]; r[degree - 1] = 1; int root = 1;
        for (int i = 0; i < degree; i++) {
            for (int j = 0; j < degree; j++) { r[j] = (byte)Mul(r[j], root); if (j + 1 < degree) r[j] ^= r[j + 1]; }
            root = Mul(root, 0x02);
        }
        return r;
    }
    static byte[] Remainder(byte[] data, int off, int len, byte[] div) {
        byte[] r = new byte[div.Length];
        for (int k = 0; k < len; k++) {
            int factor = data[off + k] ^ r[0];
            Array.Copy(r, 1, r, 0, r.Length - 1); r[r.Length - 1] = 0;
            for (int i = 0; i < r.Length; i++) r[i] ^= (byte)Mul(div[i], factor);
        }
        return r;
    }

    public static bool[,] Encode(string text) {
        byte[] data = Encoding.UTF8.GetBytes(text);
        int ver = 1;
        for (; ver <= 40; ver++) {
            int ccBits = ver <= 9 ? 8 : 16;
            if (4 + ccBits + data.Length * 8 <= DataCodewords(ver) * 8) break;
        }
        if (ver > 40) throw new ArgumentException("text too long for QR");
        int cap = DataCodewords(ver) * 8;
        List<bool> bits = new List<bool>();
        Action<int, int> put = (val, n) => { for (int i = n - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0); };
        put(4, 4); put(data.Length, ver <= 9 ? 8 : 16);
        foreach (byte b in data) put(b, 8);
        put(0, Math.Min(4, cap - bits.Count));
        put(0, (8 - bits.Count % 8) % 8);
        for (int pad = 0xEC; bits.Count < cap; pad ^= 0xEC ^ 0x11) put(pad, 8);
        byte[] cw = new byte[bits.Count / 8];
        for (int i = 0; i < bits.Count; i++) if (bits[i]) cw[i >> 3] |= (byte)(1 << (7 - (i & 7)));

        int nb = NumBlocks[ver], ecl = EccPerBlock[ver], raw = RawModules(ver) / 8;
        int numShort = nb - raw % nb, shortLen = raw / nb;
        byte[] div = Divisor(ecl);
        List<byte[]> blocks = new List<byte[]>();
        for (int i = 0, k = 0; i < nb; i++) {
            int datLen = shortLen - ecl + (i < numShort ? 0 : 1);
            byte[] ecc = Remainder(cw, k, datLen, div);
            byte[] block = new byte[shortLen + 1];
            Array.Copy(cw, k, block, 0, datLen);
            Array.Copy(ecc, 0, block, shortLen + 1 - ecl, ecl);
            k += datLen;
            blocks.Add(block);
        }
        List<byte> all = new List<byte>();
        for (int i = 0; i < shortLen + 1; i++)
            for (int j = 0; j < nb; j++)
                if (i != shortLen - ecl || j >= numShort) all.Add(blocks[j][i]);

        Qr q = new Qr(ver);
        q.DrawFunction();
        q.DrawCodewords(all.ToArray());
        int best = 0; long minPenalty = long.MaxValue;
        for (int m = 0; m < 8; m++) {
            q.ApplyMask(m); q.DrawFormat(m);
            long p = q.Penalty();
            if (p < minPenalty) { minPenalty = p; best = m; }
            q.ApplyMask(m);
        }
        q.ApplyMask(best); q.DrawFormat(best);
        return q.M;
    }

    class Qr {
        public int Size; public bool[,] M; bool[,] F; int Ver;
        public Qr(int ver) { Ver = ver; Size = ver * 4 + 17; M = new bool[Size, Size]; F = new bool[Size, Size]; }
        void Set(int x, int y, bool dark) { M[y, x] = dark; F[y, x] = true; }

        public void DrawFunction() {
            for (int i = 0; i < Size; i++) { Set(6, i, i % 2 == 0); Set(i, 6, i % 2 == 0); }
            Finder(3, 3); Finder(Size - 4, 3); Finder(3, Size - 4);
            int[] pos = AlignPositions();
            int n = pos.Length;
            for (int i = 0; i < n; i++)
                for (int j = 0; j < n; j++)
                    if (!((i == 0 && j == 0) || (i == 0 && j == n - 1) || (i == n - 1 && j == 0))) Align(pos[i], pos[j]);
            DrawFormat(0);
            if (Ver >= 7) {
                int rem = Ver;
                for (int i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
                int b = Ver << 12 | rem;
                for (int i = 0; i < 18; i++) {
                    bool bit = ((b >> i) & 1) != 0;
                    int a = Size - 11 + i % 3, c = i / 3;
                    Set(a, c, bit); Set(c, a, bit);
                }
            }
        }
        int[] AlignPositions() {
            if (Ver == 1) return new int[0];
            int n = Ver / 7 + 2;
            int step = (Ver == 32) ? 26 : (Ver * 4 + n * 2 + 1) / (n * 2 - 2) * 2;
            int[] r = new int[n]; r[0] = 6;
            for (int i = n - 1, p = Size - 7; i >= 1; i--, p -= step) r[i] = p;
            return r;
        }
        void Finder(int x, int y) {
            for (int dy = -4; dy <= 4; dy++)
                for (int dx = -4; dx <= 4; dx++) {
                    int d = Math.Max(Math.Abs(dx), Math.Abs(dy)), xx = x + dx, yy = y + dy;
                    if (xx >= 0 && xx < Size && yy >= 0 && yy < Size) Set(xx, yy, d != 2 && d != 4);
                }
        }
        void Align(int x, int y) {
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++) Set(x + dx, y + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
        }
        public void DrawFormat(int mask) {
            int data = FormatBitsM << 3 | mask, rem = data;
            for (int i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            int b = (data << 10 | rem) ^ 0x5412;
            Func<int, bool> bit = i => ((b >> i) & 1) != 0;
            for (int i = 0; i <= 5; i++) Set(8, i, bit(i));
            Set(8, 7, bit(6)); Set(8, 8, bit(7)); Set(7, 8, bit(8));
            for (int i = 9; i < 15; i++) Set(14 - i, 8, bit(i));
            for (int i = 0; i < 8; i++) Set(Size - 1 - i, 8, bit(i));
            for (int i = 8; i < 15; i++) Set(8, Size - 15 + i, bit(i));
            Set(8, Size - 8, true);
        }
        public void DrawCodewords(byte[] data) {
            int i = 0;
            for (int right = Size - 1; right >= 1; right -= 2) {
                if (right == 6) right = 5;
                for (int vert = 0; vert < Size; vert++)
                    for (int j = 0; j < 2; j++) {
                        int x = right - j;
                        bool up = ((right + 1) & 2) == 0;
                        int y = up ? Size - 1 - vert : vert;
                        if (!F[y, x] && i < data.Length * 8) { M[y, x] = ((data[i >> 3] >> (7 - (i & 7))) & 1) != 0; i++; }
                    }
            }
        }
        public void ApplyMask(int mask) {
            for (int y = 0; y < Size; y++)
                for (int x = 0; x < Size; x++) {
                    bool inv;
                    switch (mask) {
                        case 0: inv = (x + y) % 2 == 0; break;
                        case 1: inv = y % 2 == 0; break;
                        case 2: inv = x % 3 == 0; break;
                        case 3: inv = (x + y) % 3 == 0; break;
                        case 4: inv = (x / 3 + y / 2) % 2 == 0; break;
                        case 5: inv = x * y % 2 + x * y % 3 == 0; break;
                        case 6: inv = (x * y % 2 + x * y % 3) % 2 == 0; break;
                        default: inv = ((x + y) % 2 + x * y % 3) % 2 == 0; break;
                    }
                    if (inv && !F[y, x]) M[y, x] = !M[y, x];
                }
        }
        public long Penalty() {
            long p = 0;
            for (int pass = 0; pass < 2; pass++)
                for (int a = 0; a < Size; a++) {
                    int run = 1;
                    for (int b = 1; b < Size; b++) {
                        bool cur = pass == 0 ? M[a, b] : M[b, a], prev = pass == 0 ? M[a, b - 1] : M[b - 1, a];
                        if (cur == prev) { run++; if (run == 5) p += 3; else if (run > 5) p++; }
                        else run = 1;
                    }
                }
            for (int y = 0; y < Size - 1; y++)
                for (int x = 0; x < Size - 1; x++) {
                    bool c = M[y, x];
                    if (c == M[y, x + 1] && c == M[y + 1, x] && c == M[y + 1, x + 1]) p += 3;
                }
            int dark = 0;
            for (int y = 0; y < Size; y++) for (int x = 0; x < Size; x++) if (M[y, x]) dark++;
            int total = Size * Size;
            int k = (Math.Abs(dark * 20 - total * 10) + total - 1) / total - 1;
            if (k > 0) p += k * 10;
            return p;
        }
    }
}
'@
}

function New-QrMatrix([string]$Text) { return ,[CamoufoxQr]::Encode($Text) }

# QR в консоли: по две строки модулей на строку текста (▀ ▄ █), с полем в 2 модуля.
function Format-QrText([bool[,]]$Matrix) {
    $n = $Matrix.GetLength(0)
    $q = 2
    $dark = { param($y, $x) if ($y -lt 0 -or $x -lt 0 -or $y -ge $n -or $x -ge $n) { $false } else { $Matrix[$y, $x] } }
    $lines = @()
    for ($y = -$q; $y -lt $n + $q; $y += 2) {
        $sb = New-Object System.Text.StringBuilder
        for ($x = -$q; $x -lt $n + $q; $x++) {
            # Светлый модуль — символ, тёмный — пробел: на тёмном фоне консоли так читается камера телефона.
            $top = -not (& $dark $y $x); $bottom = -not (& $dark ($y + 1) $x)
            [void]$sb.Append($(if ($top -and $bottom) { [char]0x2588 } elseif ($top) { [char]0x2580 } elseif ($bottom) { [char]0x2584 } else { ' ' }))
        }
        $lines += $sb.ToString()
    }
    return $lines
}

# PNG с QR: $Scale пикселей на модуль, поле 4 модуля.
function Save-QrPng([bool[,]]$Matrix, [string]$Path, [int]$Scale = 8) {
    Add-Type -AssemblyName System.Drawing
    $n = $Matrix.GetLength(0)
    $q = 4
    $size = ($n + 2 * $q) * $Scale
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    try {
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear([System.Drawing.Color]::White)
        for ($y = 0; $y -lt $n; $y++) {
            for ($x = 0; $x -lt $n; $x++) {
                if ($Matrix[$y, $x]) { $g.FillRectangle([System.Drawing.Brushes]::Black, ($x + $q) * $Scale, ($y + $q) * $Scale, $Scale, $Scale) }
            }
        }
        $g.Dispose()
        $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $bmp.Dispose() }
}
