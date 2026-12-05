#Requires -Version 5.1
<#
    Поставщики ротируемых прокси (данными, не кодом) и всё, что делается с
    учётными записями без ручной правки JSON: добавить, изменить, удалить, проверить
    учётную запись, строки для копирования, пакет личностей. Подключается точкой в конце
    camoufox-core.ps1 (после proxy-session.ps1), отдельно не запускается.

    Поставщик — набор полей: шлюз, порты по протоколу, как к логину
    добавляются параметры (разделители, имена ключей), срок сеанса,
    склейка значений, способ липкости. Из них собирается хвост шаблона логина.
    Готовые — presets\proxy-providers.json (в git), свои и поправленные —
    presets\my-proxy-providers.json (вне git; тот же ключ заменяет готовый).

    Учётная запись по поставщику хранит только данные пользователя:

      "dataimpulse": { "provider": "dataimpulse", "login": "...", "password": "...", "protocol": "socks5" }

    Совсем свой синтаксис — старый вид учётной записи: server, username (шаблон), password,
    или у поставщика поле template (свой хвост логина целиком).
#>

$ProxyProvidersBuiltinFile = Join-Path $Root 'presets\proxy-providers.json'
# CAMOUFOX_PROXY_PROVIDERS — другой файл своих поставщиков (проверки, чтобы не трогать настоящий).
$ProxyProvidersFile = if ($env:CAMOUFOX_PROXY_PROVIDERS) { $env:CAMOUFOX_PROXY_PROVIDERS } else { Join-Path $DataDir 'my-proxy-providers.json' }

# Параметры фильтра личности в порядке, в каком идут в логине; потом метка и срок.
$ProxyProviderParamKeys = @('country', 'state', 'city', 'asn', 'isp')
$ProxyProviderKeyTitles = [ordered]@{ country = 'страна'; state = 'регион'; city = 'город'; asn = 'ASN'; isp = 'провайдер (ISP)'; session = 'метка сеанса'; ttl = 'срок сеанса' }
# Известные имена ключей у поставщиков — для разбора строки из кабинета.
$ProxyProviderKeyAliases = [ordered]@{
    country = @('country', 'cr', 'cc', 'geo', 'region_country')
    state   = @('state', 'region', 'st')
    city    = @('city')
    asn     = @('asn')
    isp     = @('isp', 'carrier')
    session = @('sessid', 'session', 'sid', 'sess', 'sessionid')
    ttl     = @('sessttl', 'ttl', 'lifetime', 'sesstime', 'sessiontime')
}
$ProxyProviderFieldNames = @('title', 'host', 'ports', 'loginSep', 'paramSep', 'kvSep', 'names', 'ttl', 'maxTtl', 'ttlSuffix',
                             'valueJoin', 'valueCase', 'sticky', 'stickyPorts', 'holdMinutes', 'template', 'verified', 'note')

# Значение поставщика с умолчаниями — основа для новой формы.
function New-ProxyProviderDefaults {
    return [ordered]@{
        title = ''; host = ''; ports = [ordered]@{ socks5 = 1080; http = 8080 }
        loginSep = '-'; paramSep = '-'; kvSep = '-'
        names = [ordered]@{ country = 'country'; state = 'region'; city = 'city'; asn = ''; isp = ''; session = 'session'; ttl = '' }
        ttl = 30; maxTtl = $null; ttlSuffix = ''; valueJoin = ''; valueCase = 'lower'; sticky = 'session'; verified = $false; note = ''
    }
}

function Test-ProxyProviderSep([string]$Sep, [int]$Max) {
    return $Sep.Length -le $Max -and $Sep -notmatch '[\s{}\[\]:@/\\"]'
}

# Поставщик из JSON: поля проверены, хвост логина (Suffix) собран. Ошибки — в Errors.
function ConvertTo-ProxyProviderDef([string]$Key, $Value, [string]$Source = 'local') {
    $p = [pscustomobject]@{
        Key = $Key; Source = $Source; Title = $Key; Verified = $false; Note = ''
        Host = ''; Ports = [ordered]@{}; LoginSep = ''; ParamSep = ''; KvSep = ''; Keys = [ordered]@{}
        Ttl = $null; MaxTtl = $null; TtlSuffix = ''; TtlUnit = 'мин'; ValueJoin = ''; ValueCase = 'lower'
        Sticky = 'session'; PortFrom = $null; PortTo = $null; HoldMinutes = 120
        Template = ''; Suffix = ''; TrimSeps = $false; Errors = @(); Value = $Value
    }
    if ($Key -notmatch '^[a-z0-9][a-z0-9_.-]*$') { $p.Errors += "ключ поставщика '$Key': латиница в нижнем регистре, цифры, точка, дефис" }
    if ($Value -isnot [System.Collections.IDictionary]) { $p.Errors += 'нужен объект с полями поставщика'; return $p }
    foreach ($k in $Value.get_Keys()) { if ($k -notin $ProxyProviderFieldNames -and -not $k.StartsWith('_')) { $p.Errors += "неизвестное поле '$k'" } }
    $p.Title = if ([string]$Value['title']) { ([string]$Value['title']).Trim() } else { $Key }
    $p.Verified = [bool]$Value['verified']
    $p.Note = [string]$Value['note']
    $h = ([string]$Value['host']).Trim()
    if (-not $h) { $p.Errors += 'нет шлюза (host)' }
    elseif ($h -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$') { $p.Errors += "шлюз '$h': только имя хоста или IP, без протокола и порта" }
    $p.Host = $h
    $ports = $Value['ports']
    if ($ports -is [System.Collections.IDictionary]) {
        foreach ($proto in 'socks5', 'http') {
            $v = $ports[$proto]
            if ($null -eq $v -or [string]$v -eq '') { continue }
            if ((Test-Number $v) -and [int]$v -ge 1 -and [int]$v -le 65535) { $p.Ports[$proto] = [int]$v } else { $p.Errors += "порт ${proto}: число 1–65535" }
        }
        foreach ($k in $ports.Keys) { if ($k -notin 'socks5', 'http') { $p.Errors += "ports.${k}: протокол socks5 или http" } }
    }
    $p.Sticky = if ($Value['sticky']) { [string]$Value['sticky'] } else { 'session' }
    if ($p.Sticky -notin 'session', 'ports') { $p.Errors += 'sticky: session (метка в логине) или ports (диапазон портов)'; $p.Sticky = 'session' }
    if ($p.Sticky -eq 'ports') {
        $sp = [string]$Value['stickyPorts']
        if ($sp -match '^\s*(\d{1,5})\s*-\s*(\d{1,5})\s*$' -and [int]$Matches[1] -ge 1 -and [int]$Matches[2] -le 65535 -and [int]$Matches[1] -le [int]$Matches[2]) {
            $p.PortFrom = [int]$Matches[1]; $p.PortTo = [int]$Matches[2]
        } else { $p.Errors += 'липкость портами: нужен диапазон stickyPorts, например 10000-10099' }
        $hold = $Value['holdMinutes']
        if ($null -ne $hold) { if ((Test-Number $hold) -and $hold -gt 0) { $p.HoldMinutes = $hold } else { $p.Errors += 'holdMinutes: положительное число минут' } }
    } elseif (-not $p.Ports.Count) { $p.Errors += 'нужен порт хотя бы для одного протокола (socks5 или http)' }
    foreach ($f in @(@('loginSep', 3), @('paramSep', 2), @('kvSep', 2))) {
        $v = [string]$Value[$f[0]]
        if (-not (Test-ProxyProviderSep $v $f[1])) { $p.Errors += "$($f[0]): до $($f[1]) знаков, без пробелов и : @ / { } [ ]" }
    }
    $p.LoginSep = [string]$Value['loginSep']; $p.ParamSep = [string]$Value['paramSep']; $p.KvSep = [string]$Value['kvSep']
    $keys = $Value['names']
    foreach ($k in @($ProxyProviderParamKeys) + 'session', 'ttl') {
        $n = if ($keys -is [System.Collections.IDictionary] -and $null -ne $keys[$k]) { ([string]$keys[$k]).Trim() } else { '' }
        if ($n -and $n -notmatch '^[A-Za-z0-9_]+$') { $p.Errors += "имя ключа «$($ProxyProviderKeyTitles[$k])»: латиница, цифры, подчёркивание"; $n = '' }
        $p.Keys[$k] = $n
    }
    if ($keys -is [System.Collections.IDictionary]) { foreach ($k in $keys.Keys) { if (-not $p.Keys.Contains($k)) { $p.Errors += "names.${k}: такого параметра нет (есть: $(@($p.Keys.Keys) -join ', '))" } } }
    foreach ($f in 'ttl', 'maxTtl') {
        $v = $Value[$f]
        if ($null -eq $v -or [string]$v -eq '') { continue }
        if ((Test-Number $v) -and $v -gt 0) { if ($f -eq 'ttl') { $p.Ttl = $v } else { $p.MaxTtl = $v } } else { $p.Errors += "${f}: положительное число минут" }
    }
    if ($p.Ttl -and $p.MaxTtl -and $p.Ttl -gt $p.MaxTtl) { $p.Errors += "срок сеанса $($p.Ttl) больше максимума $($p.MaxTtl)" }
    $p.TtlSuffix = [string]$Value['ttlSuffix']
    if ($p.TtlSuffix -notmatch '^[A-Za-z]{0,3}$') { $p.Errors += 'ttlSuffix: до трёх латинских букв (m, min, h) или пусто' }
    $p.ValueJoin = [string]$Value['valueJoin']
    if ($p.ValueJoin -notin '', '_', '-', '+') { $p.Errors += 'valueJoin: "" (westjava), "_" (west_java), "-" или "+"'; $p.ValueJoin = '' }
    $p.ValueCase = if ($Value['valueCase']) { [string]$Value['valueCase'] } else { 'lower' }
    if ($p.ValueCase -notin 'lower', 'asis') { $p.Errors += 'valueCase: lower (нижний регистр) или asis (как есть)'; $p.ValueCase = 'lower' }
    $p.Template = [string]$Value['template']
    if ($p.Template) {
        try { [void](Split-ProxyTemplate $p.Template) } catch { $p.Errors += "template: $($_.Exception.Message)" }
        $p.Suffix = $p.Template
        if ($p.Sticky -eq 'session' -and @(Get-ProxyTemplateNames $p.Template) -notcontains 'session') { $p.Errors += 'template: нужна метка {session} (или липкость портами)' }
    } else {
        $b = Build-ProxyProviderSuffix $p
        $p.Suffix = $b.Suffix; $p.TrimSeps = $b.TrimSeps
        if ($p.Sticky -eq 'session' -and -not $p.Keys['session']) { $p.Errors += 'липкость меткой: задайте имя ключа метки сеанса (sessid, sid, session…) или выберите липкость портами' }
        if ($p.Keys['ttl'] -and -not $p.Ttl) { $p.Errors += 'задан ключ срока сеанса — нужен и срок по умолчанию (ttl)' }
    }
    return $p
}

# Хвост шаблона логина из полей: loginSep, затем необязательные [ключ kv {знач} sep]
# по порядку, затем метка сеанса и срок через paramSep. Без метки и срока в конце
# остаётся лишний разделитель — его срезает Get-ProxyRefSpec (TrimSeps).
function Build-ProxyProviderSuffix($P) {
    $kv = $P.KvSep; $ps = $P.ParamSep
    $opt = ''
    foreach ($k in $ProxyProviderParamKeys) { $n = $P.Keys[$k]; if ($n) { $opt += "[$n$kv{$k}$ps]" } }
    $req = @()
    if ($P.Sticky -eq 'session' -and $P.Keys['session']) {
        $req += "$($P.Keys['session'])$kv{session}"
        if ($P.Keys['ttl']) { $req += "$($P.Keys['ttl'])$kv{ttl}$($P.TtlSuffix)" }
    }
    if ($req.Count) { return [pscustomobject]@{ Suffix = $P.LoginSep + $opt + ($req -join $ps); TrimSeps = $false } }
    return [pscustomobject]@{ Suffix = $P.LoginSep + $opt; TrimSeps = $true }
}

function Get-ProxyProvidersStamp {
    return (Get-FileStamp $ProxyProvidersBuiltinFile) + '|' + (Get-FileStamp $ProxyProvidersFile)
}

$script:ProxyProvidersCache = $null
$script:ProxyProvidersKey = ''

# Все поставщики: готовые, поверх — свои (тот же ключ заменяет готовый).
# Итог: Providers (ключ -> поставщик), Errors (ошибки файлов), Local (ключи своих).
function Read-ProxyProviders {
    $key = Get-ProxyProvidersStamp
    if ($script:ProxyProvidersCache -and $script:ProxyProvidersKey -eq $key) { return $script:ProxyProvidersCache }
    $res = [pscustomobject]@{ Providers = [ordered]@{}; Errors = @(); Local = @(); Builtin = @() }
    foreach ($src in @(@('builtin', $ProxyProvidersBuiltinFile), @('local', $ProxyProvidersFile))) {
        $path = $src[1]
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            $doc = Read-ProfileDocument $path
            $list = if ($doc -is [System.Collections.IDictionary]) { $doc['providers'] } else { $null }
            if ($list -isnot [System.Collections.IDictionary]) { throw 'нужен объект { "providers": { "ключ": { ... } } }' }
            foreach ($k in $list.Keys) {
                if ($k.StartsWith('_')) { continue }
                $source = if ($src[0] -eq 'local' -and $res.Builtin -contains $k) { 'override' } else { $src[0] }
                $res.Providers[$k] = ConvertTo-ProxyProviderDef $k $list[$k] $source
                if ($src[0] -eq 'builtin') { $res.Builtin += $k } else { $res.Local += $k }
            }
        } catch { $res.Errors += "$(Split-Path $path -Leaf): $($_.Exception.Message)" }
    }
    $script:ProxyProvidersCache = $res
    $script:ProxyProvidersKey = $key
    return $res
}

function Get-ProxyProviders { return (Read-ProxyProviders).Providers }

function Get-ProxyProvider([string]$Key) {
    $all = Get-ProxyProviders
    if ($Key -and $all.Contains($Key)) { return $all[$Key] }
    return $null
}

# Пустая учётная запись (как у ConvertTo-ProxyAccount) — для поставщика не из файла.
function New-BlankProxyAccount([string]$Name) {
    $a = ConvertTo-ProxyAccount $Name ([ordered]@{})
    $a.Errors = @()
    return $a
}

# Учётная запись по поставщику: шаблон логина = логин пользователя + хвост поставщика.
# $Provider — поставщик напрямую (проверка поставщика из формы до сохранения).
function ConvertTo-ProviderProxyAccount($A, $Value, $Provider) {
    $key = [string]$Value['provider']
    $p = if ($Provider) { $Provider } else { Get-ProxyProvider $key }
    if (-not $p) { $A.Errors += "поставщик '$key' неизвестен (есть: $(@((Get-ProxyProviders).Keys) -join ', '); свой — раздел «Прокси» → «Поставщики»)"; return $A }
    if ($p.Errors.Count) { $A.Errors += "поставщик '$($p.Key)': $($p.Errors -join '; ')" }
    foreach ($k in $Value.Keys) {
        if ($k -notin 'provider', 'login', 'password', 'protocol', 'ttl', 'stateJoin', 'note', 'ports', 'holdMinutes' -and -not $k.StartsWith('_')) {
            $A.Errors += "неизвестное поле '$k' (у учётной записи поставщика: provider, login, password, protocol, ttl, ports, note)"
        }
    }
    $A.Provider = $p.Key; $A.ProviderTitle = $p.Title; $A.Verified = $p.Verified; $A.MaxTtl = $p.MaxTtl
    $A.Note = if ($Value['note']) { $Value['note'] } else { $p.Note }
    $A.StateJoin = $p.ValueJoin; $A.ValueCase = $p.ValueCase
    $proto = if ($Value['protocol']) { ([string]$Value['protocol']).ToLowerInvariant() } else { 'socks5' }
    $protos = @(if ($p.Sticky -eq 'ports') { 'socks5', 'http' } else { $p.Ports.Keys })
    if ($protos -notcontains $proto) { $A.Errors += "protocol: $($protos -join ' или ')"; $proto = if ($protos.Count) { $protos[0] } else { 'socks5' } }
    $A.Protocol = $proto
    $login = $Value['login']
    if ($login -isnot [string] -or -not $login.Trim()) { $A.Errors += 'нет логина (login)'; $login = '' }
    $login = $login.Trim()
    if ($login -match '[\s{}\[\]:@]') { $A.Errors += 'логин: без пробелов и знаков { } [ ] : @' }
    $pass = $Value['password']
    if ($null -eq $pass) { $pass = '' }
    if ($pass -isnot [string]) { $A.Errors += 'password должен быть строкой'; $pass = '' }
    if (-not $pass) { $A.Errors += 'нет пароля (password)' }
    if (($login + $pass) -match 'ВАШ_') { $A.Errors += 'учётная запись не заполнена: введите свои логин и пароль из личного кабинета' }
    $A.Login = $login
    if ($p.Sticky -eq 'ports') {
        # Липкость портами: свой диапазон у учётной записи (купленные порты) или у поставщика.
        $A.PortFrom = $p.PortFrom; $A.PortTo = $p.PortTo; $A.HoldMinutes = $p.HoldMinutes
        $own = [string]$Value['ports']
        if ($own) {
            if ($own -match '^\s*(\d{1,5})\s*-\s*(\d{1,5})\s*$' -and [int]$Matches[1] -le [int]$Matches[2] -and [int]$Matches[2] -le 65535) { $A.PortFrom = [int]$Matches[1]; $A.PortTo = [int]$Matches[2] }
            else { $A.Errors += 'ports: диапазон вида 10000-10099' }
        }
        $A.Server = '{0}://{1}:{{port}}' -f $proto, $p.Host
        if ($p.Host -and $A.PortFrom) { try { $A.Host = ConvertTo-ProxySpec ($A.Server.Replace('{port}', [string]$A.PortFrom)) } catch { $A.Errors += $_.Exception.Message } }
    } else {
        if ($Value['ports']) { $A.Errors += "ports: у $($p.Title) липкость меткой, порты не нужны" }
        $A.Server = '{0}://{1}:{2}' -f $proto, $p.Host, $p.Ports[$proto]
        if ($p.Host -and $p.Ports[$proto]) { try { $A.Host = ConvertTo-ProxySpec $A.Server } catch { $A.Errors += $_.Exception.Message } }
    }
    $A.Username = $login + $p.Suffix
    if ($p.TrimSeps) { $A.UserTrim = @($p.ParamSep, $p.LoginSep) }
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

# ---- свои поставщики: файл ------------------------------------------------

function Read-ProxyProvidersDocument {
    if (-not (Test-Path -LiteralPath $ProxyProvidersFile)) { return [ordered]@{ providers = [ordered]@{} } }
    $doc = Read-ProfileDocument $ProxyProvidersFile
    if ($doc -isnot [System.Collections.IDictionary]) { throw "$(Split-Path $ProxyProvidersFile -Leaf): нужен JSON-объект" }
    if ($null -eq $doc['providers']) { $doc['providers'] = [ordered]@{} }
    return $doc
}

# Пишется только по «Сохранить» или «Удалить» в окне; прежний файл — в .bak.
function Save-ProxyProvider([string]$Key, $Value) {
    $check = ConvertTo-ProxyProviderDef $Key $Value 'local'
    if ($check.Errors.Count) { throw ($check.Errors -join '; ') }
    $doc = Read-ProxyProvidersDocument
    $doc['providers'][$Key] = $Value
    Write-ProxyProvidersDocument $doc
    return $check
}

function Write-ProxyProvidersDocument($Doc) {
    [void][IO.Directory]::CreateDirectory((Split-Path $ProxyProvidersFile))
    if (Test-Path -LiteralPath $ProxyProvidersFile) { Copy-Item -LiteralPath $ProxyProvidersFile -Destination "$ProxyProvidersFile.bak" -Force }
    $tmp = "$ProxyProvidersFile.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-IdentityText $Doc), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $ProxyProvidersFile -Force
    $script:ProxyProvidersCache = $null
    $script:ProxyAccountsCache = $null
}

# Учётные записи, которые ссылаются на поставщика.
function Get-ProxyProviderUsers([string]$Key) {
    $out = @()
    try { $doc = Read-ProxyAccountsDocument } catch { return $out }
    foreach ($n in $doc['accounts'].Keys) {
        $v = $doc['accounts'][$n]
        if ($v -is [System.Collections.IDictionary] -and [string]$v['provider'] -eq $Key -and -not $v.Contains('server')) { $out += $n }
    }
    return $out
}

# Удалить своего поставщика. Свой поверх готового — вернуть готовый (учётные записи сохраняются).
function Remove-ProxyProvider([string]$Key) {
    $doc = Read-ProxyProvidersDocument
    if (-not $doc['providers'].Contains($Key)) { throw "поставщик '$Key' — готовый, его нельзя удалить (можно скопировать и изменить копию)" }
    $isOverride = (Read-ProxyProviders).Builtin -contains $Key
    if (-not $isOverride) {
        $users = @(Get-ProxyProviderUsers $Key)
        if ($users.Count) { throw "поставщика '$Key' используют учётные записи: $($users -join ', '). Сначала смените им поставщика" }
    }
    $doc['providers'].Remove($Key)
    Write-ProxyProvidersDocument $doc
}

# Свободный ключ для своего поставщика.
function Get-FreeProxyProviderKey([string]$Base) {
    $have = @((Get-ProxyProviders).Keys)
    $base = ($Base.ToLowerInvariant() -replace '[^a-z0-9_.-]+', '-').Trim('-')
    if (-not $base -or $base -notmatch '^[a-z0-9]') { $base = 'provider' }
    if ($have -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { if ($have -notcontains "$base-$i") { return "$base-$i" } }
}

# Значение поставщика для файла из полей формы.
function New-ProxyProviderValue($Form) {
    $o = [ordered]@{ title = ([string]$Form['Title']).Trim(); host = ([string]$Form['Host']).Trim() }
    $ports = [ordered]@{}
    foreach ($proto in 'socks5', 'http') { $v = ([string]$Form["Port_$proto"]).Trim(); if ($v) { $ports[$proto] = $(if ($v -match '^\d+$') { [int]$v } else { $v }) } }
    $o['ports'] = $ports
    if ($Form['Template']) {
        $o['template'] = [string]$Form['Template']
    } else {
        $o['loginSep'] = [string]$Form['LoginSep']; $o['paramSep'] = [string]$Form['ParamSep']; $o['kvSep'] = [string]$Form['KvSep']
        $keys = [ordered]@{}
        foreach ($k in @($ProxyProviderParamKeys) + 'session', 'ttl') { $keys[$k] = ([string]$Form["Key_$k"]).Trim() }
        $o['names'] = $keys
    }
    foreach ($f in 'ttl', 'maxTtl') { $v = ([string]$Form[$f]).Trim(); if ($v) { $o[$f] = $(if ($v -match '^\d+$') { [int]$v } else { $v }) } }
    $o['ttlSuffix'] = ([string]$Form['TtlSuffix']).Trim()
    $o['valueJoin'] = [string]$Form['ValueJoin']
    $o['valueCase'] = $(if ($Form['ValueCase']) { [string]$Form['ValueCase'] } else { 'lower' })
    $o['sticky'] = $(if ($Form['Sticky']) { [string]$Form['Sticky'] } else { 'session' })
    if ($o['sticky'] -eq 'ports') { $o['stickyPorts'] = ([string]$Form['StickyPorts']).Trim() }
    $o['verified'] = [bool]$Form['Verified']
    if ($Form['Note']) { $o['note'] = [string]$Form['Note'] }
    return $o
}

# Пример логина по полям поставщика (предпросмотр в форме): страна id, регион
# jakarta, ASN 7713, метка abc123 — что поставщик знает из этого.
function Get-ProxyProviderPreview($Value, [string]$Login = 'LOGIN') {
    $p = ConvertTo-ProxyProviderDef 'preview' $Value 'local'
    $proto = if ($p.Sticky -ne 'ports' -and $p.Ports.Count -and -not $p.Ports.Contains('socks5')) { @($p.Ports.Keys)[0] } else { 'socks5' }
    $acc = ConvertTo-ProviderProxyAccount (New-BlankProxyAccount 'preview') ([ordered]@{ provider = 'preview'; login = $(if ($Login) { $Login } else { 'LOGIN' }); password = 'PASS'; protocol = $proto }) $p
    $line = $null
    $errors = @($p.Errors) + @($acc.Errors | Where-Object { $_ -notlike "поставщик 'preview'*" })
    if (-not $errors.Count) {
        try {
            $vals = [ordered]@{ country = 'id'; state = (ConvertTo-ProxyRegionToken 'Jakarta' $p.ValueJoin $p.ValueCase); asn = '7713'; isp = 'telkom' }
            $ref = [pscustomobject]@{ Account = 'preview'; Values = $vals; SessionId = 'abc12'; N = 3; Port = $null; Learned = @() }
            $spec = Get-ProxyRefSpec $ref $acc 3 $acc.PortFrom
            $line = Format-ProxyLine $spec 'url'
        } catch { $errors += $_.Exception.Message }
    }
    $unused = @(foreach ($k in $ProxyProviderParamKeys) { if (-not $p.Keys[$k] -and -not $p.Template) { $ProxyProviderKeyTitles[$k] } })
    return [pscustomobject]@{ Line = $line; Suffix = $p.Suffix; Errors = $errors; Unsupported = $unused; Provider = $p }
}

# ---- разбор строки из кабинета -------------------------------------------

# Пример строки из генератора поставщика -> поля поставщика, логин, пароль и
# фильтр. Понимает протокол://логин:пароль@хост:порт, логин:пароль@хост:порт и
# хост:порт:логин:пароль. Разделители и ключи угадываются по известным именам
# (cr/country, state/region, city, asn/isp, sessid/sid/session, sessttl/ttl).
# Итог: Value (поле для Save-ProxyProvider), Key, Login, Password, Protocol, Port,
# Values (что было в примере), Notes (что проверить глазами), Error.
function ConvertFrom-ProxyProviderSample([string]$Text) {
    $res = [pscustomobject]@{ Value = $null; Key = $null; Login = $null; Password = $null; Protocol = $null; Port = $null; Values = [ordered]@{}; Notes = @(); Error = $null }
    $t = $Text.Trim()
    if (-not $t) { $res.Error = 'вставьте строку из генератора поставщика'; return $res }
    $proto = $null
    if ($t -match '^(socks5h?|socks|https?)://(.+)$') { $proto = $(if ($Matches[1] -like 'http*') { 'http' } else { 'socks5' }); $t = $Matches[2] }
    $user = $null; $pass = $null; $hostName = $null; $port = $null
    if ($t.Contains('@')) {
        $at = $t.LastIndexOf('@')
        $cred = $t.Substring(0, $at); $hp = $t.Substring($at + 1)
        $c = $cred.IndexOf(':')
        if ($c -gt 0) { $user = $cred.Substring(0, $c); $pass = $cred.Substring($c + 1) } else { $user = $cred }
        if ($hp -match '^([^:/]+):(\d+)/?$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
    } else {
        $parts = $t.Split(':')
        if ($parts.Count -ge 4 -and $parts[1] -match '^\d+$') { $hostName = $parts[0]; $port = [int]$parts[1]; $user = $parts[2]; $pass = ($parts[3..($parts.Count - 1)] -join ':') }
        elseif ($parts.Count -ge 4 -and $parts[3] -match '^\d+$') { $user = $parts[0]; $pass = $parts[1]; $hostName = $parts[2]; $port = [int]$parts[3] }
    }
    if (-not $hostName -or -not $port -or -not $user) { $res.Error = 'не разобрал: нужна строка вида логин:пароль@хост:порт, протокол://логин:пароль@хост:порт или хост:порт:логин:пароль'; return $res }
    try { $user = [Uri]::UnescapeDataString($user); if ($pass) { $pass = [Uri]::UnescapeDataString($pass) } } catch { }

    # Параметры в логине: ищем разбор с наибольшим числом известных ключей.
    $aliasOf = @{}
    foreach ($k in $ProxyProviderKeyAliases.Keys) { foreach ($a in $ProxyProviderKeyAliases[$k]) { $aliasOf[$a] = $k } }
    $best = $null
    foreach ($ps in ';', '-', '_', '+', ',', '.', '|') {
        foreach ($kv in '.', '-', '=', '_', ':') {
            foreach ($alias in $aliasOf.Keys) {
                # Первый параметр: известный ключ + kv сразу после разделителя логина.
                $m = [regex]::Match($user, '(?i)(__|[-_;+.,|])(' + [regex]::Escape($alias) + ')' + [regex]::Escape($kv) + '[^' + [regex]::Escape($kv) + ']')
                if (-not $m.Success -or $m.Index -lt 1) { continue }
                $login = $user.Substring(0, $m.Index); $loginSep = $m.Groups[1].Value
                $rest = $user.Substring($m.Index + $loginSep.Length)
                $pairs = @()
                if ($ps -eq $kv) {
                    $tok = $rest.Split([char]$ps)
                    if ($tok.Count % 2) { continue }
                    for ($i = 0; $i -lt $tok.Count; $i += 2) { $pairs += , @($tok[$i], $tok[$i + 1]) }
                } else {
                    foreach ($piece in $rest.Split([string[]]@($ps), [StringSplitOptions]::RemoveEmptyEntries)) {
                        $j = $piece.IndexOf($kv)
                        if ($j -lt 1) { $pairs = $null; break }
                        $pairs += , @($piece.Substring(0, $j), $piece.Substring($j + $kv.Length))
                    }
                    if ($null -eq $pairs) { continue }
                }
                $known = @($pairs | Where-Object { $aliasOf.ContainsKey($_[0].ToLowerInvariant()) }).Count
                $score = $known * 10 - (@($pairs).Count - $known) * 3
                if (-not $best -or $score -gt $best.Score -or ($score -eq $best.Score -and $m.Index -lt $best.Index)) {
                    $best = @{ Score = $score; Index = $m.Index; Login = $login; LoginSep = $loginSep; ParamSep = $ps; KvSep = $kv; Pairs = $pairs }
                }
            }
        }
    }
    $v = New-ProxyProviderDefaults
    $v['names'] = [ordered]@{ country = ''; state = ''; city = ''; asn = ''; isp = ''; session = ''; ttl = '' }
    $v['host'] = $hostName
    $domain = @($hostName.Split('.'))
    $brand = if ($domain.Count -ge 2) { $domain[$domain.Count - 2] } else { $hostName }
    $v['title'] = if ($brand) { $brand.Substring(0, 1).ToUpperInvariant() + $brand.Substring(1) } else { 'Поставщик' }
    $res.Key = Get-FreeProxyProviderKey $brand
    $res.Protocol = if ($proto) { $proto } else { 'socks5' }
    $res.Port = $port
    $res.Password = $pass
    if (-not $best) {
        $res.Login = $user
        $res.Notes += 'параметры в логине не найдены: лаунчер не сможет задавать страну и метку сеанса — заполните ключи вручную или выберите липкость портами'
        $v['sticky'] = 'ports'; $v['stickyPorts'] = "$port-$port"; $v['ports'] = [ordered]@{}
        $res.Notes += "порт $port взят как диапазон липких портов $port-${port}: введите весь диапазон из кабинета"
        $res.Value = $v
        return $res
    }
    $res.Login = $best.Login
    $v['loginSep'] = $best.LoginSep; $v['paramSep'] = $best.ParamSep; $v['kvSep'] = $best.KvSep
    $unknown = @()
    foreach ($pair in $best.Pairs) {
        $name = $pair[0]; $val = $pair[1]
        $k = $aliasOf[$name.ToLowerInvariant()]
        if (-not $k) { $unknown += "$name$($best.KvSep)$val"; continue }
        $v['names'][$k] = $name
        if ($k -eq 'ttl') {
            if ($val -match '^(\d+)([A-Za-z]{0,3})$') { $v['ttl'] = [int]$Matches[1]; $v['ttlSuffix'] = $Matches[2] } else { $res.Notes += "срок сеанса «$val» не число — введите срок вручную" }
        } elseif ($k -ne 'session') {
            $res.Values[$k] = $val
            if ($k -in 'state', 'city') {
                if ($val -cmatch '[A-Z]') { $v['valueCase'] = 'asis' }
                foreach ($j in '_', '+', '-') { if ($val.Contains($j) -and $j -ne $best.ParamSep -and $j -ne $best.KvSep) { $v['valueJoin'] = $j } }
            }
        }
    }
    if ($unknown.Count) { $res.Notes += "не узнал параметры: $($unknown -join ', ') — в шаблон не попадут; если без них нельзя, используйте свой шаблон целиком" }
    if ($v['names']['session']) {
        $v['sticky'] = 'session'
        $v['ports'] = [ordered]@{ $res.Protocol = $port }
        $res.Notes += "порт $port записан для $($res.Protocol); порт другого протокола введите из кабинета, если нужен"
        if (-not $v['names']['ttl']) { $v['ttl'] = $null; $res.Notes += 'срока сеанса в строке нет — поставщик удерживает IP в течение своего срока по умолчанию' }
    } else {
        $v['sticky'] = 'ports'; $v['stickyPorts'] = "$port-$port"; $v['ports'] = [ordered]@{}; $v['ttl'] = $null
        $res.Notes += "метки сеанса в логине нет — липкость портами: введите весь диапазон липких портов из кабинета (сейчас $port-$port)"
    }
    foreach ($k in $ProxyProviderParamKeys) {
        if (-not $v['names'][$k]) {
            $res.Notes += "ключа для «$($ProxyProviderKeyTitles[$k])» в строке не было — если поставщик его знает, введите имя"
        }
    }
    $res.Value = $v
    return $res
}

# ---- файл учёток ----------------------------------------------------------

function Read-ProxyAccountsDocument {
    if (-not (Test-Path -LiteralPath $ProxyAccountsFile)) { return [ordered]@{ accounts = [ordered]@{} } }
    $doc = Read-ProfileDocument $ProxyAccountsFile
    if ($doc -isnot [System.Collections.IDictionary]) { throw 'presets\proxy-accounts.json: нужен JSON-объект — исправьте файл или удалите его' }
    if ($null -eq $doc['accounts']) { $doc['accounts'] = [ordered]@{} }
    if ($doc['accounts'] -isnot [System.Collections.IDictionary]) { throw 'presets\proxy-accounts.json: accounts должен быть объектом' }
    return $doc
}

# Пишется только по явному действию пользователя (сохранить или удалить учётную запись);
# прежний файл перед записью — в proxy-accounts.json.bak.
function Write-ProxyAccountsDocument($Doc) {
    [void][IO.Directory]::CreateDirectory((Split-Path $ProxyAccountsFile))
    if (Test-Path -LiteralPath $ProxyAccountsFile) { Copy-Item -LiteralPath $ProxyAccountsFile -Destination "$ProxyAccountsFile.bak" -Force }
    $tmp = "$ProxyAccountsFile.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-IdentityText $Doc), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $ProxyAccountsFile -Force
    $script:ProxyAccountsCache = $null
}

# Значение учётной записи для файла из полей формы: Provider (ключ адаптера или 'custom'),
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

# Новое имя учётной записи: имя поставщика, занято — с номером.
function Get-FreeProxyAccountName([string]$Base) {
    $have = @((Read-ProxyAccounts).Accounts.Keys)
    $base = if ($Base -match '^[\w.-]+$') { $Base } else { 'proxy' }
    if ($have -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { if ($have -notcontains "$base-$i") { return "$base-$i" } }
}

# Записывает учётную запись (новую или поверх старой с тем же именем). Ошибки записи —
# исключением, файл тогда не меняется. Личности ссылаются на учётную запись по имени,
# поэтому новый пароль сразу действует на все.
function Save-ProxyAccount([string]$Name, $Value) {
    $check = ConvertTo-ProxyAccount $Name $Value
    if ($check.Errors.Count) { throw ($check.Errors -join '; ') }
    $doc = Read-ProxyAccountsDocument
    $doc['accounts'][$Name] = $Value
    Write-ProxyAccountsDocument $doc
    return $check
}

# Личности, которые ссылаются на учётную запись.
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
    if ($users.Count) { throw "учётную запись '$Name' используют личности: $(Format-IdentityNameList $users). Сначала смените им прокси" }
    $doc = Read-ProxyAccountsDocument
    if (-not $doc['accounts'].Contains($Name)) { throw "учётной записи '$Name' нет" }
    $doc['accounts'].Remove($Name)
    Write-ProxyAccountsDocument $doc
}

# ---- проверка учётной записи -------------------------------------------------------

# Одно подключение через учётную запись с новой меткой: IP, страна, ASN — или понятная
# ошибка (407 — неверный логин или пароль). В журнал IP не пишется.
function Test-ProxyAccountLive([string]$Name, [string]$Country, $Account) {
    try {
        $acc = if ($Account) { $Account } else { Get-ProxyAccount $Name }
        $options = (Read-ProxyAccounts).Options
        $values = [ordered]@{}
        if ($Country) { $values['country'] = $Country.Trim().ToLowerInvariant() }
        $ref = [pscustomobject]@{ Account = $acc.Name; Values = $values; SessionId = (New-ProxySessionId); N = 1; Port = $null; Learned = @() }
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

# «Проверить поставщика» из формы, до сохранения: одно подключение по полям поставщика
# с логином и паролем (из вставленной строки или учётной записи этого поставщика).
function Test-ProxyProviderLive($Value, [string]$Login, [string]$Password, [string]$Protocol, [string]$Country) {
    $p = ConvertTo-ProxyProviderDef 'check' $Value 'local'
    if ($p.Errors.Count) { return [pscustomobject]@{ Ok = $false; Kind = 'config'; Error = ($p.Errors -join '; ') } }
    # Поставщик ещё не сохранён — он подставляется в учётную запись напрямую.
    $acc = ConvertTo-ProviderProxyAccount (New-BlankProxyAccount 'check') `
        ([ordered]@{ provider = 'check'; login = $Login; password = $Password; protocol = $(if ($Protocol) { $Protocol } else { 'socks5' }) }) $p
    if ($acc.Errors.Count) { return [pscustomobject]@{ Ok = $false; Kind = 'config'; Error = ($acc.Errors -join '; ') } }
    return Test-ProxyAccountLive 'check' $Country $acc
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

# N липких строк по учётной записи и фильтру — для программ вне лаунчера. Каждая строка —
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
        if ($Count -gt $ports.Count) { throw "у учётной записи '$Name' всего $($ports.Count) липких портов ($($acc.PortFrom)-$($acc.PortTo))" }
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

# ---- пакет личностей ------------------------------------------------------

# Свободные имена Prefix-1..N: номера продолжаются после уже занятых.
function Get-BatchNames([string]$Prefix, [int]$Count) {
    if (-not (Test-ProfileName "$Prefix-1")) { throw "недопустимый префикс имени: '$Prefix'" }
    $max = 0
    foreach ($n in @(Get-ProfileNames)) {
        if ($n -match ('^' + [regex]::Escape($Prefix) + '-(\d+)$')) { $max = [math]::Max($max, [int]$Matches[1]) }
    }
    return @(for ($i = 1; $i -le $Count; $i++) { "$Prefix-$($max + $i)" })
}

# Пакет личностей по учётной записи: у каждой своя метка, первый IP, личность от
# camoucore под него и привязка (автопривязка, если фильтр — только страна).
# Неудачные не останавливают пакет — они в отчёте. Папка — сразу всем.
# $StopFile: если файл появился, пакет завершается после текущей личности,
# оставшиеся имена — в Skipped.
function New-IdentityBatch {
    param([string]$Account, [string]$Country, $Values, [int]$Count, [string]$Prefix, [string]$Folder,
          [string]$Os = 'windows', [switch]$EnglishFirst, [switch]$SkipBrowserCheck, [scriptblock]$Progress, [string]$StopFile)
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
    $created = @(); $failed = @(); $warnings = @(); $skipped = @()
    $i = 0
    foreach ($name in $names) {
        if ($StopFile -and (Test-Path -LiteralPath $StopFile)) {
            $skipped = @($names[$i..($names.Count - 1)])
            & $batchSay "остановлено: создание $($skipped.Count) личностей отменено"
            break
        }
        $i++
        & $batchSay "[$i/$Count] ${name}: $refText"
        try {
            $r = New-GeneratedIdentity -Name $name -Os $Os -Proxy $refText -EnglishFirst:$EnglishFirst -SkipBrowserCheck:$SkipBrowserCheck -Progress $inner
            if (-not $r.Saved) { throw ('не записано: ' + ($r.Summary.Errors -join '; ')) }
            if ($Folder) { Set-IdentityFolder @($name) $Folder }
            $pin = $null
            try { $pin = ConvertTo-ProxyPin (Read-ProfileDocument (Get-IdentityPath $name))['proxyPin'] } catch { }
            $owners = @(Get-ProxyPinOwners @(Get-OtherProxyPins $name) $pin)
            $browserOk = $r.BrowserOk -ne $false
            $created += [pscustomobject]@{ Name = $name; Ip = $r.Ip; Pin = $(if ($pin) { Format-ProxyPin $pin }); Owners = $owners
                                           BrowserOk = $browserOk; BrowserError = $(if (-not $browserOk) { [string]$r.BrowserError }) }
            if ($owners.Count) { $warnings += "${name}: провайдер и регион — как у $(Format-IdentityNameList $owners)" }
            if ($browserOk) { & $batchSay "  готово: $name · $($r.Ip)$(if ($pin) { ' · ' + (Format-ProxyPin $pin) })" }
            else { & $batchSay "  создана, но браузер не открыл страницы: $name · $($r.BrowserError)" }
        } catch {
            $failed += [pscustomobject]@{ Name = $name; Error = $_.Exception.Message }
            & $batchSay "  не создана: $($_.Exception.Message)"
        }
    }
    return [pscustomobject]@{ Created = $created; Failed = $failed; Warnings = $warnings; Skipped = $skipped; Folder = $Folder; Filter = $refText }
}
