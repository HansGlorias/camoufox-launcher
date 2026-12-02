#Requires -Version 5.1
<#
    Встроенные поставщики ротируемых прокси и всё, что делается с учётками без
    правки JSON руками: добавить, изменить, удалить, проверить учётку, строки
    для копирования, пачка личностей. Подключается точкой в конце
    camoufox-core.ps1 (после proxy-session.ps1), отдельно не запускается.

    Учётка по встроенному поставщику хранит только данные пользователя:

      "dataimpulse": { "provider": "dataimpulse", "login": "...", "password": "...", "protocol": "socks5" }

    Шлюз, порт, синтаксис параметров в логине, способ липкости и срок сеанса —
    в адаптере ниже. Свой поставщик — старый вид: server, username (шаблон), password.
#>

# Адаптеры. Username — хвост шаблона логина после логина пользователя:
# необязательные части [ ... ] выпадают целиком, если значения нет (пустые
# параметры поставщику не уходят). Ports — порт шлюза по протоколу.
$ProxyProviders = [ordered]@{
    dataimpulse = [ordered]@{
        Title = 'DataImpulse'; Verified = $true
        Host = 'gw.dataimpulse.com'; Ports = [ordered]@{ socks5 = 824; http = 823 }
        Suffix = '__[cr.{country};][state.{state};][city.{city};][asn.{asn};]sessid.{session};sessttl.{ttl}'
        Ttl = 120; MaxTtl = 120; TtlUnit = 'мин'
        Note = 'Проверено 03.12: метка sessid держит IP, страна, регион, город и ASN сочетаются. Регион и город — нижний регистр без пробелов (state.jakarta).'
    }
    nodemaven = [ordered]@{
        Title = 'NodeMaven'; Verified = $false
        Host = 'gate.nodemaven.com'; Ports = [ordered]@{ socks5 = 1080; http = 8080 }
        Suffix = '[-country-{country}][-region-{state}][-city-{city}][-isp-{isp}]-sid-{session}-ttl-{ttl}m'
        Ttl = 60; MaxTtl = 1440; TtlUnit = 'мин'
        Note = 'НЕ ПРОВЕРЕН: синтаксис и порты взяты из описания. Сверьте строку с генератором в кабинете NodeMaven; если не сходится — заведите учётку «Свой» со своим шаблоном.'
    }
}

function Get-ProxyProvider([string]$Key) {
    if ($Key -and $ProxyProviders.Contains($Key)) { return $ProxyProviders[$Key] }
    return $null
}

# Учётка по встроенному поставщику: шаблон логина = логин пользователя + хвост адаптера.
function ConvertTo-ProviderProxyAccount($A, $Value) {
    $key = [string]$Value['provider']
    $p = Get-ProxyProvider $key
    if (-not $p) { $A.Errors += "поставщик '$key' неизвестен (есть: $(@($ProxyProviders.Keys) -join ', '), или свой шаблон: server, username, password)"; return $A }
    foreach ($k in $Value.Keys) {
        if ($k -notin 'provider', 'login', 'password', 'protocol', 'ttl', 'stateJoin', 'note' -and -not $k.StartsWith('_')) {
            $A.Errors += "неизвестное поле '$k' (у учётки поставщика: provider, login, password, protocol, ttl, note)"
        }
    }
    $A.Provider = $key; $A.ProviderTitle = $p.Title; $A.Verified = $p.Verified; $A.MaxTtl = $p.MaxTtl
    $A.Note = if ($Value['note']) { $Value['note'] } else { $p.Note }
    $proto = if ($Value['protocol']) { ([string]$Value['protocol']).ToLowerInvariant() } else { 'socks5' }
    if (-not $p.Ports.Contains($proto)) { $A.Errors += "protocol: $(@($p.Ports.Keys) -join ' или ')"; $proto = @($p.Ports.Keys)[0] }
    $A.Protocol = $proto
    $login = $Value['login']
    if ($login -isnot [string] -or -not $login.Trim()) { $A.Errors += 'нет логина (login)'; $login = '' }
    $login = $login.Trim()
    if ($login -match '[\s{}\[\]:@]') { $A.Errors += 'логин: без пробелов и знаков { } [ ] : @' }
    $pass = $Value['password']
    if ($null -eq $pass) { $pass = '' }
    if ($pass -isnot [string]) { $A.Errors += 'password должен быть строкой'; $pass = '' }
    if (-not $pass) { $A.Errors += 'нет пароля (password)' }
    if (($login + $pass) -match 'ВАШ_') { $A.Errors += 'учётка не заполнена: впишите свои логин и пароль из кабинета' }
    $A.Login = $login
    $A.Server = '{0}://{1}:{2}' -f $proto, $p.Host, $p.Ports[$proto]
    $A.Host = ConvertTo-ProxySpec $A.Server
    $A.Username = $login + $p.Suffix
    $A.Password = $pass
    $A.PasswordLiteral = $true
    $A.Ttl = $p.Ttl
    $ttl = $Value['ttl']
    if ($null -ne $ttl) {
        if (-not (Test-Number $ttl) -or $ttl -le 0) { $A.Errors += "ttl: положительное число ($($p.TtlUnit))" }
        elseif ($p.MaxTtl -and $ttl -gt $p.MaxTtl) { $A.Errors += "ttl: у $($p.Title) не больше $($p.MaxTtl) $($p.TtlUnit)" }
        else { $A.Ttl = $ttl }
    }
    $join = $Value['stateJoin']
    if ($null -ne $join) {
        if ($join -isnot [string] -or $join -notin '', '_', '-', '+') { $A.Errors += 'stateJoin: "" (westjava), "_" (west_java), "-" или "+"' } else { $A.StateJoin = $join }
    }
    return $A
}

# ---- файл учёток ----------------------------------------------------------

function Read-ProxyAccountsDocument {
    if (-not (Test-Path -LiteralPath $ProxyAccountsFile)) { return [ordered]@{ accounts = [ordered]@{} } }
    $doc = Read-ProfileDocument $ProxyAccountsFile
    if ($doc -isnot [System.Collections.IDictionary]) { throw 'presets\proxy-accounts.json: нужен JSON-объект — поправьте файл или удалите его' }
    if ($null -eq $doc['accounts']) { $doc['accounts'] = [ordered]@{} }
    if ($doc['accounts'] -isnot [System.Collections.IDictionary]) { throw 'presets\proxy-accounts.json: accounts должен быть объектом' }
    return $doc
}

# Пишется только по явному действию пользователя (сохранить или удалить учётку);
# прежний файл перед записью — в proxy-accounts.json.bak.
function Write-ProxyAccountsDocument($Doc) {
    [void][IO.Directory]::CreateDirectory((Split-Path $ProxyAccountsFile))
    if (Test-Path -LiteralPath $ProxyAccountsFile) { Copy-Item -LiteralPath $ProxyAccountsFile -Destination "$ProxyAccountsFile.bak" -Force }
    $tmp = "$ProxyAccountsFile.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-IdentityText $Doc), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $ProxyAccountsFile -Force
    $script:ProxyAccountsCache = $null
}

# Значение учётки для файла из полей формы: Provider (ключ адаптера или 'custom'),
# Login, Password, Protocol, Ttl; для 'custom' — Server, Username (шаблон), Password.
function New-ProxyAccountValue($Form) {
    $provider = [string]$Form['Provider']
    $o = [ordered]@{}
    if ($provider -and $provider -ne 'custom') {
        $o['provider'] = $provider
        $o['login'] = ([string]$Form['Login']).Trim()
        $o['password'] = [string]$Form['Password']
        $o['protocol'] = $(if ($Form['Protocol']) { [string]$Form['Protocol'] } else { 'socks5' })
    } else {
        $o['server'] = ([string]$Form['Server']).Trim()
        $o['username'] = ([string]$Form['Username']).Trim()
        $o['password'] = [string]$Form['Password']
    }
    if ($Form['Ttl']) { $o['ttl'] = [int]$Form['Ttl'] }
    if ($Form['Ports']) { $o['ports'] = [string]$Form['Ports'] }
    if ($Form['Note']) { $o['note'] = [string]$Form['Note'] }
    return $o
}

# Новое имя учётки: имя поставщика, занято — с номером.
function Get-FreeProxyAccountName([string]$Base) {
    $have = @((Read-ProxyAccounts).Accounts.Keys)
    $base = if ($Base -match '^[\w.-]+$') { $Base } else { 'proxy' }
    if ($have -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { if ($have -notcontains "$base-$i") { return "$base-$i" } }
}

# Записывает учётку (новую или поверх старой с тем же именем). Ошибки учётки —
# исключением, файл тогда не меняется. Личности ссылаются на учётку по имени,
# поэтому новый пароль сразу действует на все.
function Save-ProxyAccount([string]$Name, $Value) {
    $check = ConvertTo-ProxyAccount $Name $Value
    if ($check.Errors.Count) { throw ($check.Errors -join '; ') }
    $doc = Read-ProxyAccountsDocument
    $doc['accounts'][$Name] = $Value
    Write-ProxyAccountsDocument $doc
    return $check
}

# Личности, которые ссылаются на учётку.
function Get-ProxyAccountUsers([string]$Name) {
    $users = @()
    foreach ($n in @(Get-ProfileNames)) {
        try { $doc = Read-ProfileDocument (Get-IdentityPath $n) } catch { continue }
        if ((Test-ProxyRefValue $doc['proxy']) -and $doc['proxy']['account'] -eq $Name) { $users += $n }
    }
    return $users
}

function Remove-ProxyAccount([string]$Name) {
    $users = @(Get-ProxyAccountUsers $Name)
    if ($users.Count) { throw "учётку '$Name' используют личности: $(Format-IdentityNameList $users). Сначала смените им прокси" }
    $doc = Read-ProxyAccountsDocument
    if (-not $doc['accounts'].Contains($Name)) { throw "учётки '$Name' нет" }
    $doc['accounts'].Remove($Name)
    Write-ProxyAccountsDocument $doc
}

# ---- проверка учётки -------------------------------------------------------

# Один заход через учётку с новой меткой: IP, страна, ASN — или понятная
# ошибка (407 — неверный логин или пароль). В журнал IP не пишется.
function Test-ProxyAccountLive([string]$Name, [string]$Country) {
    try {
        $acc = Get-ProxyAccount $Name
        $options = (Read-ProxyAccounts).Options
        $values = [ordered]@{}
        if ($Country) { $values['country'] = $Country.Trim().ToLowerInvariant() }
        $ref = [pscustomobject]@{ Account = $Name; Values = $values; SessionId = (New-ProxySessionId); N = 1; Port = $null; Learned = @() }
        $port = if (Test-ProxyPortMode $acc) { $acc.PortFrom } else { $null }
        $spec = Get-ProxyRefSpec $ref $acc 1 $port
    } catch { return [pscustomobject]@{ Ok = $false; Kind = 'config'; Error = $_.Exception.Message } }
    try { $exit = Get-ProxyExitIp $spec ([int]$options['timeoutSec']) }
    catch {
        $kind = [string]$_.Exception.Data['kind']
        $msg = switch ($kind) {
            'auth' { "поставщик не принял логин или пароль (407). Сверьте их с кабинетом $($acc.ProviderTitle)" }
            'noip' { "у поставщика нет IP под фильтр$(if ($Country) { " (страна $Country)" }) — 503 NO_RAY. Если и без страны так же — проверьте баланс и тариф в кабинете" }
            'down' { "шлюз $($acc.Host.Host):$($acc.Host.Port) не отвечает: $($_.Exception.Message)" }
            'timeout' { "нет ответа за $($options['timeoutSec']) с: $($_.Exception.Message)" }
            default { $_.Exception.Message }
        }
        return [pscustomobject]@{ Ok = $false; Kind = $kind; Error = $msg; Label = $spec.Label }
    }
    $info = Get-ProxyIpInfo $spec $exit.Ip $options
    return [pscustomobject]@{ Ok = $true; Ip = $exit.Ip; Ms = $exit.Ms; Info = $info; Label = $spec.Label; Text = (Format-ProxyIpInfo $info) }
}

# ---- строки для копирования -----------------------------------------------

# Логин и пароль в адресе: экранируются только знаки, которые ломают разбор
# (у DataImpulse ; и . в логине остаются как есть, как в генераторе кабинета).
function ConvertTo-ProxyUrlPart([string]$Text) {
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -match '[%@:/?#\s]') { foreach ($b in [Text.Encoding]::UTF8.GetBytes([string]$ch)) { [void]$sb.AppendFormat('%{0:X2}', $b) } }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

$ProxyLineFormats = [ordered]@{
    url  = 'протокол://логин:пароль@хост:порт'
    hpup = 'хост:порт:логин:пароль'
    uphp = 'логин:пароль@хост:порт'
}

function Format-ProxyLine($Spec, [string]$Format = 'url') {
    $h = if ($Spec.Host -match ':') { "[$($Spec.Host)]" } else { $Spec.Host }
    switch ($Format) {
        'hpup' { return '{0}:{1}:{2}:{3}' -f $h, $Spec.Port, $Spec.Username, $Spec.Password }
        'uphp' { return '{0}:{1}@{2}:{3}' -f (ConvertTo-ProxyUrlPart $Spec.Username), (ConvertTo-ProxyUrlPart $Spec.Password), $h, $Spec.Port }
        default { return '{0}://{1}:{2}@{3}:{4}' -f $Spec.Scheme, (ConvertTo-ProxyUrlPart $Spec.Username), (ConvertTo-ProxyUrlPart $Spec.Password), $h, $Spec.Port }
    }
}

# N липких строк по учётке и фильтру — для программ вне лаунчера. Каждая строка —
# своя метка сеанса (или свой порт у липкости портом), т. е. свой IP. В журнал
# IP не пишутся: лаунчер про эти IP не знает.
function Get-ProxyStickyLines([string]$Name, $Values, [int]$Count, [string]$Format = 'url') {
    if ($Count -lt 1 -or $Count -gt 1000) { throw 'сколько строк: от 1 до 1000' }
    if (-not $ProxyLineFormats.Contains($Format)) { throw "формат: $(@($ProxyLineFormats.Keys) -join ', ')" }
    $acc = Get-ProxyAccount $Name
    $vals = [ordered]@{}
    if ($Values) { foreach ($k in $Values.Keys) { if ([string]$Values[$k] -ne '') { $vals[$k] = ([string]$Values[$k]).Trim() } } }
    $check = ConvertTo-ProxyRef ([ordered]@{ account = $Name; values = $vals })
    $lines = New-Object System.Collections.ArrayList
    if (Test-ProxyPortMode $acc) {
        # Свободные порты (не занятые личностями) первыми, по порядку, как в кабинете.
        $held = Get-HeldProxyPorts @(Read-ProxyJournal 2) $acc '' ''
        $ports = @(for ($p = $acc.PortFrom; $p -le $acc.PortTo; $p++) { $p })
        $ports = @($ports | Where-Object { -not $held.ContainsKey($_) }) + @($ports | Where-Object { $held.ContainsKey($_) })
        if ($Count -gt $ports.Count) { throw "у учётки '$Name' всего $($ports.Count) липких портов ($($acc.PortFrom)-$($acc.PortTo))" }
        foreach ($port in $ports[0..($Count - 1)]) {
            $ref = [pscustomobject]@{ Account = $Name; Values = $check.Values; SessionId = (New-ProxySessionId); N = 1; Port = $port; Learned = @() }
            [void]$lines.Add((Format-ProxyLine (Get-ProxyRefSpec $ref $acc 1 $port) $Format))
        }
    } else {
        for ($i = 0; $i -lt $Count; $i++) {
            $ref = [pscustomobject]@{ Account = $Name; Values = $check.Values; SessionId = (New-ProxySessionId 10); N = 1; Port = $null; Learned = @() }
            [void]$lines.Add((Format-ProxyLine (Get-ProxyRefSpec $ref $acc 1) $Format))
        }
    }
    return $lines.ToArray()
}

# ---- пачка личностей ------------------------------------------------------

# Свободные имена Prefix-1..N: номера продолжаются после уже занятых.
function Get-BatchNames([string]$Prefix, [int]$Count) {
    if (-not (Test-ProfileName "$Prefix-1")) { throw "недопустимый префикс имени: '$Prefix'" }
    $max = 0
    foreach ($n in @(Get-ProfileNames)) {
        if ($n -match ('^' + [regex]::Escape($Prefix) + '-(\d+)$')) { $max = [math]::Max($max, [int]$Matches[1]) }
    }
    return @(for ($i = 1; $i -le $Count; $i++) { "$Prefix-$($max + $i)" })
}

# Пачка личностей по учётке: у каждой своя метка, первый IP, личность от
# camoucore под него и привязка (автопривязка, если фильтр — только страна).
# Неудачные не останавливают пачку — они в отчёте. Папка — сразу всем.
function New-IdentityBatch {
    param([string]$Account, [string]$Country, $Values, [int]$Count, [string]$Prefix, [string]$Folder,
          [string]$Os = 'windows', [scriptblock]$Progress)
    # Замыкания: внутри New-GeneratedIdentity есть свой $Progress, и блок без
    # замыкания нашёл бы его (видимость в PowerShell динамическая) и вызвал сам себя.
    $batchSay = { param($t) if ($Progress) { [void](& $Progress $t) } }.GetNewClosure()
    $inner = { param($t) & $batchSay "  $t" }.GetNewClosure()
    if ($Count -lt 1 -or $Count -gt 100) { throw 'сколько личностей: от 1 до 100' }
    [void](Get-ProxyAccount $Account)
    $vals = [ordered]@{}
    if ($Country) { $vals['country'] = $Country.Trim().ToLowerInvariant() }
    if ($Values) { foreach ($k in $Values.Keys) { if ([string]$Values[$k] -ne '') { $vals[$k] = ([string]$Values[$k]).Trim() } } }
    $refText = (Format-ProxyRefText ([pscustomobject]@{ Account = $Account; Values = $vals }))
    [void](ConvertFrom-ProxyRefText $refText)
    if ($Folder) { $Folder = ConvertTo-FolderName $Folder }
    $names = @(Get-BatchNames $Prefix $Count)
    $created = @(); $failed = @(); $warnings = @()
    $i = 0
    foreach ($name in $names) {
        $i++
        & $batchSay "[$i/$Count] ${name}: $refText"
        try {
            $r = New-GeneratedIdentity -Name $name -Os $Os -Proxy $refText -Progress $inner
            if (-not $r.Saved) { throw ('не записано: ' + ($r.Summary.Errors -join '; ')) }
            if ($Folder) { Set-IdentityFolder @($name) $Folder }
            $pin = $null
            try { $pin = ConvertTo-ProxyPin (Read-ProfileDocument (Get-IdentityPath $name))['proxyPin'] } catch { }
            $owners = @(Get-ProxyPinOwners @(Get-OtherProxyPins $name) $pin)
            $created += [pscustomobject]@{ Name = $name; Ip = $r.Ip; Pin = $(if ($pin) { Format-ProxyPin $pin }); Owners = $owners }
            if ($owners.Count) { $warnings += "${name}: провайдер и регион — как у $(Format-IdentityNameList $owners)" }
            & $batchSay "  готово: $name · $($r.Ip)$(if ($pin) { ' · ' + (Format-ProxyPin $pin) })"
        } catch {
            $failed += [pscustomobject]@{ Name = $name; Error = $_.Exception.Message }
            & $batchSay "  не вышло: $($_.Exception.Message)"
        }
    }
    return [pscustomobject]@{ Created = $created; Failed = $failed; Warnings = $warnings; Folder = $Folder; Filter = $refText }
}
