#Requires -Version 5.1
<#
    Ротируемые резидентские прокси с липкими сеансами. Подключается точкой в
    конце camoufox-core.ps1, отдельно не запускается.

    Учётные записи поставщиков (presets\proxy-accounts.json, в git не хранится): шлюз,
    пароль и шаблон логина. Гео и сеанс у таких поставщиков задаются
    параметрами в логине, поэтому личность ссылается на учётную запись и хранит только
    свои значения:

      "proxy": { "account": "dataimpulse", "values": { "country": "id", "asn": "7713" },
                 "sessionId": "k3x9q2ab", "n": 4 }
      "proxyPin": { "country": "ID", "asn": [7713], "lat": -6.2, "lon": 106.8,
                    "radiusKm": 50, "timezone": "Asia/Jakarta", "city": "Jakarta" }

    Шаблон логина: {country} {city} {asn} {ttl} {session} и любые свои {ключ}
    из values личности. [ ... ] — необязательная часть: опускается целиком, если
    в ней пустое значение. {session} = sessionId личности + номер подключения n
    (только a-z0-9); «Сменить IP» = n + 1.

    Перед каждым запуском (Resolve-IdentityProxySession): логин с меткой ->
    адрес выхода -> страна, пояс, координаты (GeoIP camoucore) и ASN (DB-IP ASN
    Lite), по желанию онлайн ip-api через тот же прокси (город, признак
    дата-центра) -> сверка с привязкой и журналом IP. Не подошло — n + 1 и
    заново, до maxTries попыток.

    Автопривязка (options.autoPin): личности не важно, какие провайдер и
    регион, важно, чтобы в следующий раз были те же. Первое подключение — только с
    фильтром личности (обычно страна); по удачному IP лаунчер запоминает
    привязку и дописывает в фильтр asn и state (если они есть в шаблоне
    учётной записи, а личность их не задала сама) — список дописанного в proxy.learned.
    Дальше логин уже с ними, сверка — ASN и радиус. Регион, которого
    поставщик не знает (503 или обрыв SOCKS), исключается, остаются ASN и радиус.
    Перед закреплением — pinProbes быстрых подключений с asn+state: не все дали IP —
    этот адрес не берётся; сети университетов, госучреждений, хостингов — тоже.
    «Перепривязать»
    (-Repin) снимает дописанное и привязку и берёт заново, по возможности
    провайдера и регион, которых нет у других личностей.

    Журнал IP — identities\.proxy-journal.log (JSON-строки): хранится рядом с
    личностями, в git не попадает, общий для VM и хоста на общей папке.
#>

# CAMOUFOX_PROXY_ACCOUNTS — другой файл учёток (проверки окна и командной строки,
# чтобы не трогать настоящий).
$ProxyAccountsFile    = if ($env:CAMOUFOX_PROXY_ACCOUNTS) { $env:CAMOUFOX_PROXY_ACCOUNTS } else { Join-Path $DataDir 'proxy-accounts.json' }
$ProxyAccountsExample = Join-Path $Root 'examples\proxy-accounts.example.json'
$ProxyJournalPath     = Join-Path $ProfilesDir '.proxy-journal.log'
$ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
$AsnDbPath            = Join-Path $Root 'runtime\data\asn\dbip-asn-lite.mmdb'
# Только http: https у ip-api платный. Запрос идёт через прокси личности, так
# что ip-api видит адрес выхода, а не машину.
# Регион (regionName) — тоже отсюда: в GeoIP camoucore регионов нет.
$ProxyOnlineUrl = 'http://ip-api.com/json/?fields=status,message,query,countryCode,regionName,city,lat,lon,timezone,as,isp,mobile,proxy,hosting'

# Умолчания блока "options" файла учёток.
$ProxyOptionDefaults = [ordered]@{
    maxTries      = 5      # сколько меток перебрать, прежде чем сдаться
    radiusKm      = 75     # допуск по координатам, если в привязке не задан свой (у DataImpulse IP «города» — в 30–50 км от него)
    autoPin       = $true  # дописывать в фильтр личности asn и state по первому удачному IP
    journalDays   = 30     # сколько дней IP считается занятым другой личностью
    onlineCheck   = $true  # ip-api через прокси: город, дата-центр, мобильный
    rejectHosting = $true  # адрес дата-центра (ip-api hosting) — отбраковать
    rejectNetworks = $true # новую привязку не брать на сеть университета, госучреждения, хостинга (по org/isp)
    pinProbes     = 2      # автопривязка: столько быстрых подключений с asn+state, все должны дать IP
    noIpPauseSec  = 2      # пауза перед повтором, когда под фильтр нет IP (503, SOCKS закрыл соединение)
    timeoutSec    = 15     # таймаут одного запроса через прокси
}

# Сети, на которые новая привязка не берётся (не домашний провайдер): по
# названию сети и провайдера из DB-IP и ip-api. Ключ — что сказать.
$ProxyBadNetworks = [ordered]@{
    'учебная сеть'  = 'universit|universitas|institut|college|school|sekolah|madrasah|education|pendidikan|academ|akademi|politekni|polytechn|\bedu\b|\bstikom\b|\bstmik\b'
    'госсеть'       = 'government|pemerintah|kementerian|ministry|kabupaten|\bpemkab\b|\bpemprov\b|\bpemkot\b|provinsi|\bdinas\b|\bgov\b|military|\bpolri\b|kepolisian|\btni\b'
    'хостинг'       = 'hosting|data ?cent(er|re)|datacent|colocation|\bvps\b|dedicated server'
}

# Претензия к сети адреса для новой привязки или $null.
function Get-ProxyNetworkProblem($Info) {
    $names = @($Info.AsnOrg, $Info.Isp) | Where-Object { $_ } | Select-Object -Unique
    $text = $names -join ' / '
    if (-not $text) { return $null }
    foreach ($k in $ProxyBadNetworks.Keys) {
        if ($text -match "(?i)$($ProxyBadNetworks[$k])") { return "$k ($text): не домашний провайдер, привязка к этой сети не создаётся" }
    }
    return $null
}

# ---- шаблон логина ------------------------------------------------------

# Части шаблона: @{ Text; Optional }. Ошибки разметки — исключением.
function Split-ProxyTemplate([string]$Template) {
    $parts = New-Object System.Collections.ArrayList
    $buf = New-Object Text.StringBuilder
    $inOpt = $false
    foreach ($ch in $Template.ToCharArray()) {
        if ($ch -eq [char]'[') {
            if ($inOpt) { throw 'вложенные [ ] не поддерживаются' }
            if ($buf.Length) { [void]$parts.Add(@{ Text = $buf.ToString(); Optional = $false }) }
            [void]$buf.Clear(); $inOpt = $true; continue
        }
        if ($ch -eq [char]']') {
            if (-not $inOpt) { throw 'лишняя ]' }
            [void]$parts.Add(@{ Text = $buf.ToString(); Optional = $true })
            [void]$buf.Clear(); $inOpt = $false; continue
        }
        [void]$buf.Append($ch)
    }
    if ($inOpt) { throw 'нет закрывающей ]' }
    if ($buf.Length) { [void]$parts.Add(@{ Text = $buf.ToString(); Optional = $false }) }
    foreach ($p in $parts) {
        $rest = [regex]::Replace($p.Text, '\{[a-z][a-z0-9_]*\}', '')
        if ($rest -match '[{}]') { throw "непонятная подстановка в '$($p.Text)': нужно {имя} латиницей в нижнем регистре" }
    }
    return $parts.ToArray()
}

function Get-ProxyTemplateNames([string]$Template) {
    return @([regex]::Matches($Template, '\{([a-z][a-z0-9_]*)\}') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
}

# Подстановки из необязательных частей [ ... ]: их значение можно выкинуть.
function Get-ProxyTemplateOptionalNames([string]$Template) {
    $names = @()
    foreach ($p in @(Split-ProxyTemplate $Template)) { if ($p.Optional) { $names += @(Get-ProxyTemplateNames $p.Text) } }
    return @($names | Select-Object -Unique)
}

# Подставляет значения в шаблон. Пустое значение в [ ... ] убирает всю часть,
# вне скобок — ошибка.
function Expand-ProxyTemplate([string]$Template, $Values) {
    $out = New-Object Text.StringBuilder
    foreach ($p in @(Split-ProxyTemplate $Template)) {
        $text = New-Object Text.StringBuilder
        $pos = 0
        $missing = @()
        foreach ($m in [regex]::Matches($p.Text, '\{([a-z][a-z0-9_]*)\}')) {
            [void]$text.Append($p.Text.Substring($pos, $m.Index - $pos))
            $key = $m.Groups[1].Value
            $v = if ($Values -and $Values.Contains($key) -and $null -ne $Values[$key]) { [string]$Values[$key] } else { '' }
            if ($v -eq '') { $missing += $key }
            [void]$text.Append($v)
            $pos = $m.Index + $m.Length
        }
        [void]$text.Append($p.Text.Substring($pos))
        if ($missing.Count) {
            if ($p.Optional) { continue }
            throw ('в шаблоне {0}, а значения нет (задайте его в личности: @имя_записи {1}=...)' -f (($missing | ForEach-Object { "{$_}" }) -join ', '), $missing[0])
        }
        [void]$out.Append($text.ToString())
    }
    return $out.ToString()
}

# Случайный id сеанса личности: поставщик видит его вместо имени личности.
function New-ProxySessionId([int]$Length = 8) {
    $chars = 'abcdefghijklmnopqrstuvwxyz0123456789'
    $bytes = New-Object byte[] $Length
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

function Get-ProxySessionLabel([string]$SessionId, [int]$N) { return "$SessionId$N" }

# ---- учётные записи --------------------------------------------------------------

$script:ProxyAccountsCache = $null
$script:ProxyAccountsKey = ''

# Учётные записи и настройки из presets\proxy-accounts.json. Ошибки файла — в Errors,
# ошибки отдельной учётной записи — в её Errors (остальные записи работают).
function Read-ProxyAccounts {
    # Учётные записи зависят и от файлов поставщиков (proxy-providers.ps1).
    $key = $ProxyAccountsFile + '|' + (Get-FileStamp $ProxyAccountsFile) + '|' + $(if (Get-Command Get-ProxyProvidersStamp -ErrorAction SilentlyContinue) { Get-ProxyProvidersStamp })
    if ($script:ProxyAccountsCache -and $script:ProxyAccountsKey -eq $key) { return $script:ProxyAccountsCache }
    $res = [pscustomobject]@{
        Path = $ProxyAccountsFile; Exists = $false; Accounts = [ordered]@{}
        Options = (ConvertTo-DeepHashtable $ProxyOptionDefaults); Errors = @()
    }
    if (Test-Path -LiteralPath $ProxyAccountsFile) {
        $res.Exists = $true
        try {
            $doc = Read-ProfileDocument $ProxyAccountsFile
            if ($doc -isnot [System.Collections.IDictionary]) { throw 'нужен JSON-объект' }
            $opt = $doc['options']
            if ($null -ne $opt) {
                if ($opt -isnot [System.Collections.IDictionary]) { throw 'options должен быть объектом' }
                foreach ($k in $opt.Keys) {
                    if (-not $ProxyOptionDefaults.Contains($k)) { $res.Errors += "options.${k}: такой настройки нет (есть: $(@($ProxyOptionDefaults.Keys) -join ', '))"; continue }
                    $def = $ProxyOptionDefaults[$k]
                    if ($def -is [bool]) { if ($opt[$k] -isnot [bool]) { $res.Errors += "options.${k}: true или false"; continue } }
                    elseif ($k -in 'pinProbes', 'noIpPauseSec') { if (-not (Test-Number $opt[$k]) -or $opt[$k] -lt 0) { $res.Errors += "options.${k}: число, 0 или больше"; continue } }
                    elseif (-not (Test-Number $opt[$k]) -or $opt[$k] -le 0) { $res.Errors += "options.${k}: положительное число"; continue }
                    $res.Options[$k] = $opt[$k]
                }
            }
            $accounts = $doc['accounts']
            if ($null -eq $accounts) { $accounts = [ordered]@{} }
            if ($accounts -isnot [System.Collections.IDictionary]) { throw 'accounts должен быть объектом { "имя": { ... } }' }
            foreach ($name in $accounts.Keys) { $res.Accounts[$name] = ConvertTo-ProxyAccount $name $accounts[$name] }
        } catch { $res.Errors += "$($_.Exception.Message)" }
    }
    $script:ProxyAccountsCache = $res
    $script:ProxyAccountsKey = $key
    return $res
}

function ConvertTo-ProxyAccount([string]$Name, $Value) {
    $a = [pscustomobject]@{
        Name = $Name; Server = $null; Username = ''; Password = ''; Ttl = $null; Note = $null; Errors = @(); Host = $null
        PortFrom = $null; PortTo = $null; HoldMinutes = 120   # липкость портом: socks5://шлюз:{port}, ports "10000-10099"
        StateJoin = ''   # чем склеивать слова региона в токен state: '' — westjava, '_' — west_java
        ValueCase = 'lower'   # регистр токена региона: lower или asis
        UserTrim = $null      # поставщик без метки сеанса: срезать хвостовые разделители логина (paramSep, loginSep)
        # Учётная запись по встроенному поставщику (proxy-providers.ps1): шаблон из кода, пароль как есть.
        Provider = $null; ProviderTitle = 'свой шаблон'; Verified = $null; Protocol = $null; Login = $null
        PasswordLiteral = $false; MaxTtl = $null
    }
    if ($Name -notmatch '^[\w.-]+$') { $a.Errors += "имя '$Name': латиница, цифры, точка, дефис" }
    if ($Value -isnot [System.Collections.IDictionary]) { $a.Errors += 'нужен объект { server, username, password }'; return $a }
    if ($Value['provider'] -is [string] -and $Value['provider'] -ne 'custom' -and -not $Value.Contains('server')) {
        return (ConvertTo-ProviderProxyAccount $a $Value)
    }
    foreach ($k in $Value.Keys) {
        if ($k -notin 'server', 'username', 'password', 'ttl', 'ports', 'holdMinutes', 'stateJoin', 'note', 'provider' -and -not $k.StartsWith('_')) {
            $a.Errors += "неизвестное поле '$k' (есть server, username, password, ttl, ports, holdMinutes, stateJoin, note)"
        }
    }
    $a.Note = $Value['note']
    $join = $Value['stateJoin']
    if ($null -ne $join) {
        if ($join -isnot [string] -or $join -notin '', '_', '-', '+') { $a.Errors += 'stateJoin: "" (westjava), "_" (west_java), "-" или "+"' } else { $a.StateJoin = $join }
    }
    $server = $Value['server']
    $portMode = $server -is [string] -and $server.Contains('{port}')
    if ($portMode) {
        $ports = [string]$Value['ports']
        if ($ports -match '^\s*(\d{1,5})\s*-\s*(\d{1,5})\s*$' -and [int]$Matches[1] -ge 1 -and [int]$Matches[2] -le 65535 -and [int]$Matches[1] -le [int]$Matches[2]) {
            $a.PortFrom = [int]$Matches[1]; $a.PortTo = [int]$Matches[2]
        } else { $a.Errors += 'в server есть {port}: нужен диапазон портов ports, например "10000-10099" (порты липких IP из кабинета)' }
    } elseif ($null -ne $Value['ports']) { $a.Errors += 'ports задан, а в server нет {port}' }
    $hold = $Value['holdMinutes']
    if ($null -ne $hold) {
        if (-not (Test-Number $hold) -or $hold -le 0) { $a.Errors += 'holdMinutes: положительное число минут' } else { $a.HoldMinutes = $hold }
    }
    if ($server -isnot [string] -or -not $server.Trim()) { $a.Errors += 'нет server (вида http://хост:порт)' }
    else {
        try {
            $probe = if ($portMode) { $server.Trim().Replace('{port}', [string]$(if ($a.PortFrom) { $a.PortFrom } else { 1 })) } else { $server.Trim() }
            $spec = ConvertTo-ProxySpec $probe
            if ($spec.Username) { $a.Errors += 'логин — в username, не в server' }
            $a.Server = $server.Trim(); $a.Host = $spec
        } catch { $a.Errors += "$($_.Exception.Message)" }
    }
    foreach ($f in 'username', 'password') {
        $t = $Value[$f]
        if ($null -eq $t) { $t = '' }
        if ($t -isnot [string]) { $a.Errors += "$f должен быть строкой"; continue }
        try { [void](Split-ProxyTemplate $t) } catch { $a.Errors += "${f}: $($_.Exception.Message)" }
        if ($f -eq 'username') { $a.Username = $t } else { $a.Password = $t }
    }
    if (-not $a.Username) { $a.Errors += 'нет username (шаблон логина)' }
    if (($a.Username + $a.Password) -match 'ВАШ_') { $a.Errors += 'учётная запись не заполнена: замените ВАШ_ЛОГИН и ВАШ_ПАРОЛЬ своими из личного кабинета' }
    $names = @(Get-ProxyTemplateNames (Get-ProxyAccountTemplateText $a))
    if ($names -notcontains 'session' -and -not $portMode) {
        $a.Errors += 'нет липкости: нужна метка {session} в логине или {port} в server (порт на липкий IP), иначе IP менялся бы на каждом запросе'
    }
    $ttl = $Value['ttl']
    if ($null -ne $ttl) {
        if (-not (Test-Number $ttl) -or $ttl -le 0) { $a.Errors += 'ttl: положительное число (единицы — как у поставщика)' } else { $a.Ttl = $ttl }
    }
    return $a
}

# Текст шаблонов учётной записи (логин и, если он шаблон, пароль) — для поиска подстановок.
function Get-ProxyAccountTemplateText($Account) {
    if ($Account.PasswordLiteral) { return [string]$Account.Username }
    return ([string]$Account.Username + ' ' + [string]$Account.Password)
}

function Get-ProxyAccount([string]$Name) {
    $all = Read-ProxyAccounts
    if (-not $all.Exists) { throw "нет файла учётных записей прокси presets\proxy-accounts.json (образец: examples\proxy-accounts.example.json)" }
    if ($all.Errors.Count) { throw ('presets\proxy-accounts.json: ' + ($all.Errors -join '; ')) }
    if (-not $all.Accounts.Contains($Name)) {
        $have = @($all.Accounts.Keys)
        throw ("учётной записи прокси '$Name' нет в presets\proxy-accounts.json" + $(if ($have.Count) { " (есть: $($have -join ', '))" } else { '' }))
    }
    $a = $all.Accounts[$Name]
    if ($a.Errors.Count) { throw "учётная запись прокси '$Name': $($a.Errors -join '; ')" }
    return $a
}

# ---- прокси личности через учётную запись ----------------------------------------

function Test-ProxyRefValue($Value) { return $Value -is [System.Collections.IDictionary] -and $Value.Contains('account') }

# Ссылка на учётную запись из файла личности: Account, Values (строки), SessionId, N.
function ConvertTo-ProxyRef($Value) {
    if (-not (Test-ProxyRefValue $Value)) { throw 'proxy: нужен объект с полем account' }
    foreach ($k in $Value.Keys) {
        if ($k -notin 'account', 'values', 'sessionId', 'n', 'port', 'learned') { throw "proxy: неизвестное поле '$k' (есть account, values, sessionId, n, port, learned)" }
    }
    $acc = $Value['account']
    if ($acc -isnot [string] -or $acc -notmatch '^[\w.-]+$') { throw 'proxy.account: имя учётной записи из presets\proxy-accounts.json' }
    $values = [ordered]@{}
    $raw = $Value['values']
    if ($null -ne $raw) {
        if ($raw -isnot [System.Collections.IDictionary]) { throw 'proxy.values должен быть объектом { "country": "id", ... }' }
        foreach ($k in $raw.Keys) {
            if ($k -cnotmatch '^[a-z][a-z0-9_]*$') { throw "proxy.values: ключ '$k' — латиница в нижнем регистре, цифры, _" }
            if ($k -eq 'session') { throw 'proxy.values.session лаунчер задаёт сам (sessionId + n)' }
            $v = $raw[$k]
            if ($null -eq $v) { continue }
            if ($v -is [System.Collections.IDictionary] -or $v -is [bool] -or ($v -is [System.Collections.IEnumerable] -and $v -isnot [string])) {
                throw "proxy.values.${k}: нужна строка или число"
            }
            $s = [string]$v
            if ($s -match '[\s:@/\[\]{}]') { throw "proxy.values.${k}: '$s' — без пробелов и знаков : @ / [ ] { }" }
            if ($s -ne '') { $values[$k] = $s }
        }
    }
    $sid = $Value['sessionId']
    if ($null -ne $sid -and ($sid -isnot [string] -or $sid -cnotmatch '^[a-z0-9]{4,32}$')) { throw 'proxy.sessionId: 4–32 знака a-z0-9' }
    $n = $Value['n']
    if ($null -eq $n) { $n = 1 }
    elseif (-not (Test-Number $n) -or $n -lt 1 -or [math]::Floor($n) -ne $n) { throw 'proxy.n: целое число от 1' }
    # Учётная запись с липкостью портом: порт этой личности (свой липкий IP).
    $port = $Value['port']
    if ($null -ne $port -and (-not (Test-Number $port) -or $port -lt 1 -or $port -gt 65535 -or [math]::Floor($port) -ne $port)) { throw 'proxy.port: порт 1..65535' }
    # Автопривязка: какие ключи values дописал лаунчер (их снимает «Перепривязать»).
    $learned = @()
    foreach ($x in @($Value['learned'])) {
        if ($null -eq $x) { continue }
        if ($x -isnot [string] -or $x -cnotmatch '^[a-z][a-z0-9_]*$') { throw 'proxy.learned: список ключей values (["asn", "state"])' }
        if ($learned -notcontains $x) { $learned += $x }
    }
    return [pscustomobject]@{ Account = $acc; Values = $values; SessionId = $sid; N = [int]$n; Port = $(if ($null -ne $port) { [int]$port } else { $null }); Learned = $learned }
}

# Обратно в объект для файла личности.
function ConvertFrom-ProxyRef($Ref) {
    $o = [ordered]@{ account = $Ref.Account }
    if ($Ref.Values.Count) { $o['values'] = $Ref.Values }
    $learned = @(@($Ref.Learned) | Where-Object { $Ref.Values.Contains($_) })
    if ($learned.Count) { $o['learned'] = $learned }
    if ($Ref.SessionId) { $o['sessionId'] = $Ref.SessionId }
    $o['n'] = [int]$Ref.N
    if ($Ref.Port) { $o['port'] = [int]$Ref.Port }
    return $o
}

# 'ключ=значение ключ=значение' -> [ordered]; ключи в нижнем регистре.
function ConvertFrom-KeyValueText([string]$Text) {
    $map = [ordered]@{}
    foreach ($tok in @(($Text -split '\s+') | Where-Object { $_ })) {
        if ($tok -notmatch '^([A-Za-z][A-Za-z0-9_]*)=(.*)$') { throw "'$tok': нужно ключ=значение" }
        $map[$Matches[1].ToLowerInvariant()] = $Matches[2]
    }
    return $map
}

# '@dataimpulse country=id city=jakarta asn=7713' -> ссылка на учётную запись.
function ConvertFrom-ProxyRefText([string]$Text) {
    $t = $Text.Trim()
    if ($t -notmatch '^@([\w.-]+)(?:\s+(.*))?$') { throw 'учётная запись: @имя ключ=значение ..., например @dataimpulse country=id city=jakarta asn=7713' }
    if ($Matches[2] -match '(^|\s)port=') { throw 'port лаунчер выдаёт сам (свободный порт из диапазона учётной записи)' }
    $acc = $Matches[1]
    $values = ConvertFrom-KeyValueText $Matches[2]
    return ConvertTo-ProxyRef ([ordered]@{ account = $acc; values = $values })
}

function Format-ProxyRefText($Ref) {
    $parts = @('@' + $Ref.Account)
    foreach ($k in $Ref.Values.Keys) { $parts += "$k=$($Ref.Values[$k])" }
    return $parts -join ' '
}

# Значения для шаблона: свои из личности, ttl по умолчанию из учётной записи, метка сеанса.
function Get-ProxyTemplateValues($Ref, $Account, [string]$Label) {
    $v = [ordered]@{}
    foreach ($k in $Ref.Values.Keys) { $v[$k] = $Ref.Values[$k] }
    if (-not $v.Contains('ttl') -and $Account.Ttl) { $v['ttl'] = [string]$Account.Ttl }
    $v['session'] = $Label
    return $v
}

function Test-ProxyPortMode($Account) { return [bool]$Account.PortFrom }

# Прокси (как ConvertTo-ProxySpec) для подключения номер $N; Label — метка сеанса
# (у липкости портом — порт: «:10023»). $Port — порт подключения (иначе порт личности
# или первый из диапазона).
function Get-ProxyRefSpec($Ref, $Account, [int]$N, $Port) {
    $sid = if ($Ref.SessionId) { $Ref.SessionId } else { 'new' }
    $session = Get-ProxySessionLabel $sid $N
    $values = Get-ProxyTemplateValues $Ref $Account $session
    $user = Expand-ProxyTemplate $Account.Username $values
    if ($Account.PSObject.Properties['UserTrim'] -and $Account.UserTrim) {
        $sep = [string]$Account.UserTrim[0]; $lsep = [string]$Account.UserTrim[1]
        if ($sep -and $user.EndsWith($sep)) { $user = $user.Substring(0, $user.Length - $sep.Length) }
        if ($lsep -and $user.EndsWith($lsep) -and $Account.Login -and $user.Length -eq ($Account.Login.Length + $lsep.Length)) { $user = $Account.Login }
    }
    $pass = if ($Account.PasswordLiteral) { [string]$Account.Password } elseif ($Account.Password) { Expand-ProxyTemplate $Account.Password $values } else { '' }
    $server = $Account.Server
    $label = $session
    $usedPort = $null
    if (Test-ProxyPortMode $Account) {
        $usedPort = if ($Port) { [int]$Port } elseif ($Ref.Port) { [int]$Ref.Port } else { $Account.PortFrom }
        $server = $server.Replace('{port}', [string]$usedPort)
        $usesSession = @(Get-ProxyTemplateNames (Get-ProxyAccountTemplateText $Account)) -contains 'session'
        $label = if ($usesSession) { "${session}:$usedPort" } else { ":$usedPort" }
    }
    $spec = ConvertTo-ProxySpec ([ordered]@{ server = $server; username = $user; password = $pass })
    $spec | Add-Member -NotePropertyName Label -NotePropertyValue $label
    $spec | Add-Member -NotePropertyName Account -NotePropertyValue $Account.Name
    $spec | Add-Member -NotePropertyName StickyPort -NotePropertyValue $usedPort
    return $spec
}

# Порты учётной записи, занятые другими личностями: их удачное подключение на этом порту
# за последние HoldMinutes (липкий IP порта ещё не сменился). Своя личность — по имени или sessionId.
function Get-HeldProxyPorts($Entries, $Account, [string]$Name, [string]$SessionId) {
    $cutoff = (Get-Date).AddMinutes(-[double]$Account.HoldMinutes).ToString('yyyy-MM-dd HH:mm:ss')
    $held = @{}
    foreach ($e in @($Entries)) {
        if (-not $e -or -not $e.ok -or $null -eq $e.port -or $e.account -ne $Account.Name) { continue }
        if ($e.name -eq $Name -or ($SessionId -and $e.sid -ceq $SessionId)) { continue }
        if ([string]$e.t -lt $cutoff) { continue }
        $held[[int]$e.port] = [string]$e.name
    }
    return $held
}

# Порт для следующей попытки: свободный от других личностей и ещё не пробованный
# в этом подборе; случайный, чтобы личности расходились по диапазону. $null — нет свободных.
function Select-ProxyPort($Account, $Held, [int[]]$Tried) {
    $free = @(for ($p = $Account.PortFrom; $p -le $Account.PortTo; $p++) { if (-not $Held.ContainsKey($p) -and $Tried -notcontains $p) { $p } })
    if (-not $free.Count) { return $null }
    return $free[(Get-Random -Maximum $free.Count)]
}

# Текст из окна или командной строки: адрес прокси или @имя_записи. $null — значение допустимо.
function Test-ProxyInputText([string]$Text) {
    $t = $Text.Trim()
    if (-not $t) { return $null }
    try {
        if ($t.StartsWith('@')) { $ref = ConvertFrom-ProxyRefText $t; $acc = Get-ProxyAccount $ref.Account; [void](Get-ProxyRefSpec $ref $acc 1) }
        else { [void](ConvertTo-ProxySpec $t) }
        return $null
    } catch { return $_.Exception.Message }
}

# ---- привязка ------------------------------------------------------------

function ConvertTo-ProxyPin($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -isnot [System.Collections.IDictionary]) { throw 'proxyPin должен быть объектом' }
    $pin = [pscustomobject]@{ Country = $null; Asn = @(); Region = $null; City = $null; Lat = $null; Lon = $null; RadiusKm = $null; TimeZone = $null; CoordSource = $null }
    foreach ($k in $Value.Keys) {
        $v = $Value[$k]
        switch -CaseSensitive ($k) {
            'country' {
                if ($v -isnot [string] -or $v -notmatch '^[A-Za-z]{2}$') { throw 'proxyPin.country: код страны из двух букв (ID, PH, VN)' }
                $pin.Country = $v.ToUpperInvariant()
            }
            'asn' {
                $list = @()
                foreach ($x in @($v)) {
                    if (Test-Number $x) { $list += [int64]$x }
                    elseif ($x -is [string] -and $x -match '^(?:AS)?(\d+)$') { $list += [int64]$Matches[1] }
                    else { throw "proxyPin.asn: номер или список номеров (7713 или [4775, 132199]), а не '$x'" }
                }
                $pin.Asn = $list
            }
            'region' { if ($v -isnot [string]) { throw 'proxyPin.region должен быть строкой' }; $pin.Region = $v }
            'coordSource' { if ($v -notin 'ip-api', 'GeoIP') { throw 'proxyPin.coordSource: ip-api или GeoIP (откуда точка)' }; $pin.CoordSource = $v }
            'city' { if ($v -isnot [string]) { throw 'proxyPin.city должен быть строкой' }; $pin.City = $v }
            'lat' { if (-not (Test-Number $v) -or $v -lt -90 -or $v -gt 90) { throw 'proxyPin.lat: широта -90..90' }; $pin.Lat = [double]$v }
            'lon' { if (-not (Test-Number $v) -or $v -lt -180 -or $v -gt 180) { throw 'proxyPin.lon: долгота -180..180' }; $pin.Lon = [double]$v }
            'radiusKm' { if (-not (Test-Number $v) -or $v -le 0) { throw 'proxyPin.radiusKm: положительное число' }; $pin.RadiusKm = [double]$v }
            'timezone' { if ($v -isnot [string] -or -not $v) { throw 'proxyPin.timezone: пояс вида Asia/Jakarta' }; $pin.TimeZone = $v }
            default { throw "proxyPin: неизвестное поле '$k' (есть country, asn, region, city, lat, lon, radiusKm, timezone, coordSource)" }
        }
    }
    if (($null -eq $pin.Lat) -ne ($null -eq $pin.Lon)) { throw 'proxyPin: lat и lon задаются вместе' }
    return $pin
}

function ConvertFrom-ProxyPin($Pin) {
    $o = [ordered]@{}
    if ($Pin.Country) { $o['country'] = $Pin.Country }
    if (@($Pin.Asn).Count) { $o['asn'] = @($Pin.Asn | ForEach-Object { [int64]$_ }) }
    if ($Pin.Region) { $o['region'] = $Pin.Region }
    if ($Pin.City) { $o['city'] = $Pin.City }
    if ($null -ne $Pin.Lat) { $o['lat'] = [math]::Round($Pin.Lat, 4); $o['lon'] = [math]::Round($Pin.Lon, 4) }
    if ($null -ne $Pin.Lat -and $Pin.CoordSource) { $o['coordSource'] = $Pin.CoordSource }
    if ($null -ne $Pin.RadiusKm) { $o['radiusKm'] = $Pin.RadiusKm }
    if ($Pin.TimeZone) { $o['timezone'] = $Pin.TimeZone }
    return $o
}

# Для окна: 'ID · AS7713 · West Java · Jakarta ±75 км (-6.2087, 106.8455) · Asia/Jakarta'.
function Format-ProxyPin($Pin, $DefaultRadiusKm = 75) {
    if (-not $Pin) { return '' }
    $parts = @()
    if ($Pin.Country) { $parts += $Pin.Country }
    if (@($Pin.Asn).Count) { $parts += (@($Pin.Asn) | ForEach-Object { "AS$_" }) -join ', ' }
    if ($Pin.Region) { $parts += $Pin.Region }
    if ($null -ne $Pin.Lat) {
        $r = if ($null -ne $Pin.RadiusKm) { $Pin.RadiusKm } else { $DefaultRadiusKm }
        $parts += ('{0}±{1} км ({2}, {3})' -f $(if ($Pin.City) { "$($Pin.City) " } else { '' }), $r,
            ([math]::Round($Pin.Lat, 4)).ToString([Globalization.CultureInfo]::InvariantCulture),
            ([math]::Round($Pin.Lon, 4)).ToString([Globalization.CultureInfo]::InvariantCulture))
    } elseif ($Pin.City) { $parts += $Pin.City }
    if ($Pin.TimeZone) { $parts += $Pin.TimeZone }
    return $parts -join ' · '
}

# Текст для правки: 'country=ID asn=7713 near=-6.2087,106.8455 radius=50 tz=Asia/Jakarta city=Jakarta'.
function Format-ProxyPinText($Pin) {
    if (-not $Pin) { return '' }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $parts = @()
    if ($Pin.Country) { $parts += "country=$($Pin.Country)" }
    if (@($Pin.Asn).Count) { $parts += 'asn=' + (@($Pin.Asn) -join ',') }
    if ($null -ne $Pin.Lat) { $parts += 'near={0},{1}' -f ([math]::Round($Pin.Lat, 4)).ToString($inv), ([math]::Round($Pin.Lon, 4)).ToString($inv) }
    if ($null -ne $Pin.Lat -and $Pin.CoordSource) { $parts += "src=$($Pin.CoordSource)" }
    if ($null -ne $Pin.RadiusKm) { $parts += 'radius=' + $Pin.RadiusKm.ToString($inv) }
    if ($Pin.TimeZone) { $parts += "tz=$($Pin.TimeZone)" }
    if ($Pin.Region) { $parts += 'region=' + $Pin.Region.Replace(' ', '_') }
    if ($Pin.City) { $parts += 'city=' + $Pin.City.Replace(' ', '_') }
    return $parts -join ' '
}

function ConvertFrom-ProxyPinText([string]$Text) {
    $map = ConvertFrom-KeyValueText $Text
    $o = [ordered]@{}
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $num = { param($s, $what) $d = 0.0; if (-not [double]::TryParse($s, [Globalization.NumberStyles]::Float, $inv, [ref]$d)) { throw "${what}: '$s' — не число" }; $d }
    foreach ($k in $map.Keys) {
        $v = $map[$k]
        switch ($k) {
            'country' { $o['country'] = $v }
            'asn' { $o['asn'] = @($v -split ',' | Where-Object { $_ } | ForEach-Object { $_.Trim() }) }
            { $_ -in 'near', 'll' } {
                $xy = @($v -split ',')
                if ($xy.Count -ne 2) { throw "near: широта,долгота, а не '$v'" }
                $o['lat'] = & $num $xy[0] 'широта'; $o['lon'] = & $num $xy[1] 'долгота'
            }
            'lat' { $o['lat'] = & $num $v 'lat' }
            'lon' { $o['lon'] = & $num $v 'lon' }
            { $_ -in 'radius', 'radiuskm' } { $o['radiusKm'] = & $num $v 'radius' }
            { $_ -in 'tz', 'timezone' } { $o['timezone'] = $v }
            'region' { $o['region'] = $v.Replace('_', ' ') }
            'city' { $o['city'] = $v.Replace('_', ' ') }
            { $_ -in 'src', 'source' } { $o['coordSource'] = $(if ($v -ieq 'geoip') { 'GeoIP' } else { $v.ToLowerInvariant() }) }
            default { throw "привязка: неизвестный ключ '$k' (есть country, asn, near, radius, src, tz, region, city)" }
        }
    }
    return ConvertTo-ProxyPin $o
}

# Мягкая привязка до первой удачной проверки: страна и ASN из фильтра личности.
function New-ProxyPinFromValues($Values) {
    if (-not $Values) { return $null }
    $o = [ordered]@{}
    if ($Values['country'] -match '^[A-Za-z]{2}$') { $o['country'] = $Values['country'] }
    if ($Values['asn'] -match '^\d+$') { $o['asn'] = @([int64]$Values['asn']) }
    if (-not $o.Count) { return $null }
    return ConvertTo-ProxyPin $o
}

# Привязка по первому удачному адресу: страна, ASN, точка и пояс.
function New-ProxyPinFromInfo($Info, $Values, [double]$RadiusKm) {
    $o = [ordered]@{}
    if ($Info.Country) { $o['country'] = $Info.Country }
    if ($Values -and $Values['asn'] -match '^\d+$') { $o['asn'] = @([int64]$Values['asn']) }
    elseif ($null -ne $Info.Asn) { $o['asn'] = @([int64]$Info.Asn) }
    # Город — подпись из фильтра личности (city=jakarta), а не от ip-api: его
    # город часто не сходится с точкой GeoIP, по которой считается радиус.
    # Регион — от ip-api (в GeoIP camoucore его нет): для разнесения личностей и подписи.
    if ($Info.Region) { $o['region'] = [string]$Info.Region }
    if ($Values -and $Values['city']) { $o['city'] = [string]$Values['city'] }
    if ((Test-Number $Info.Lat) -and (Test-Number $Info.Lon)) {
        $o['lat'] = [double]$Info.Lat; $o['lon'] = [double]$Info.Lon; $o['radiusKm'] = $RadiusKm
        $o['coordSource'] = $(if ($Info.CoordSource) { $Info.CoordSource } else { 'GeoIP' })
    }
    if ($Info.TimeZone) { $o['timezone'] = $Info.TimeZone }
    return ConvertTo-ProxyPin $o
}

# Координаты адреса из того же источника, что точка привязки: базы сильно
# расходятся (Telkom: ip-api — Медан, GeoIP — Джакарта, 1300+ км). Привязка без
# источника — старая, по GeoIP. Нет такого источника — что есть (с пометкой).
function Get-ProxyInfoPoint($Info, $Pin) {
    $want = if ($Pin -and $Pin.CoordSource) { $Pin.CoordSource } else { 'GeoIP' }
    if ($want -eq 'GeoIP' -and (Test-Number $Info.GeoLat) -and (Test-Number $Info.GeoLon)) { return [pscustomobject]@{ Lat = [double]$Info.GeoLat; Lon = [double]$Info.GeoLon; Source = 'GeoIP' } }
    if (-not (Test-Number $Info.Lat) -or -not (Test-Number $Info.Lon)) { return $null }
    $src = if ($Info.CoordSource) { $Info.CoordSource } else { 'GeoIP' }
    return [pscustomobject]@{ Lat = [double]$Info.Lat; Lon = [double]$Info.Lon; Source = $src }
}

# Регион ip-api -> токен для логина: 'West Java' -> 'westjava' (нижний регистр,
# латиница без знаков; слова склеиваются через $Join — stateJoin учётной записи).
function ConvertTo-ProxyRegionToken([string]$Region, [string]$Join = '', [string]$Case = 'lower') {
    if (-not $Region) { return $null }
    $norm = $Region.Replace([string][char]0x0111, 'd').Replace([string][char]0x0110, 'D').Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $norm.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [Globalization.UnicodeCategory]::NonSpacingMark) { [void]$sb.Append($ch) }
    }
    $text = if ($Case -eq 'asis') { $sb.ToString() } else { $sb.ToString().ToLowerInvariant() }
    $words = @([regex]::Split($text, '[^A-Za-z0-9]+') | Where-Object { $_ })
    if (-not $words.Count) { return $null }
    return $words -join $Join
}

# Автопривязка: что дописать в фильтр личности по первому удачному IP — провайдер
# (asn) и регион (state), если они есть в шаблоне учётной записи, а личность их не задала.
# Регион — только из необязательной части шаблона ([;state.{state}]): если
# поставщик такого токена не знает (503), лаунчер выкинет его и останется на ASN
# и радиусе. Город не закрепляется: у поставщиков свои названия городов, а мелкий
# город быстро пустеет. Задан свой city — свой state не дописывается.
function Get-ProxyAutoValues($Ref, $Account, $Info) {
    $add = [ordered]@{}
    $names = @(Get-ProxyTemplateNames (Get-ProxyAccountTemplateText $Account))
    if ($names -contains 'asn' -and -not $Ref.Values.Contains('asn') -and $null -ne $Info.Asn) { $add['asn'] = [string]$Info.Asn }
    $optional = @(Get-ProxyTemplateOptionalNames $Account.Username)
    # StateRejected: проверка привязки (Test-ProxyPinHolds) показала, что под этот регион IP нестабильны.
    $stateRejected = $Info.PSObject.Properties['StateRejected'] -and $Info.StateRejected
    if ($optional -contains 'state' -and -not $stateRejected -and -not $Ref.Values.Contains('state') -and -not $Ref.Values.Contains('city') -and $Info.Region) {
        $tok = ConvertTo-ProxyRegionToken $Info.Region $Account.StateJoin $(if ($Account.PSObject.Properties['ValueCase']) { $Account.ValueCase } else { 'lower' })
        if ($tok) { $add['state'] = $tok }
    }
    return $add
}

# Стабильна ли автопривязка: $Count быстрых подключений (свои метки) с фильтром
# личности и тем, что автопривязка допишет ($Learn: asn, state). У мелких
# провайдеров поставщик то даёт IP, то закрывает соединение — такая привязка не создаётся.
# Итог: Ok, Got (сколько дали IP), Count, Errors.
function Test-ProxyPinHolds($Ref, $Account, $Learn, [int]$Count, $Options) {
    $vals = [ordered]@{}
    foreach ($k in $Ref.Values.Keys) { $vals[$k] = $Ref.Values[$k] }
    foreach ($k in $Learn.Keys) { $vals[$k] = $Learn[$k] }
    $tmp = [pscustomobject]@{ Account = $Ref.Account; Values = $vals; Learned = @(); SessionId = (New-ProxySessionId); N = 0; Port = $null }
    $got = 0; $errors = @(); $kinds = @()
    for ($i = 1; $i -le $Count; $i++) {
        $spec = Get-ProxyRefSpec $tmp $Account $i $null
        try { [void](Get-ProxyExitIp $spec ([int]$Options['timeoutSec'])); $got++ }
        catch {
            $kinds += [string]$_.Exception.Data['kind']
            $errors += $_.Exception.Message
        }
    }
    return [pscustomobject]@{ Ok = ($got -eq $Count); Got = $got; Count = $Count; Errors = $errors; Kinds = $kinds }
}

# Фильтр личности уже сужен (asn, state, city…), а не только страна.
function Test-ProxyRefNarrow($Ref) {
    foreach ($k in $Ref.Values.Keys) { if ($k -notin 'country', 'ttl' -and [string]$Ref.Values[$k] -ne '') { return $true } }
    return $false
}

# Привязки других личностей (имя и привязка) — для разнесения по провайдерам и регионам.
function Get-OtherProxyPins([string]$Name) {
    $out = @()
    foreach ($other in @(Get-ProfileNames)) {
        if ($other -eq $Name) { continue }
        try { $p = ConvertTo-ProxyPin (Read-ProfileDocument (Get-IdentityPath $other))['proxyPin'] } catch { continue }
        if ($p -and @($p.Asn).Count) { $out += [pscustomobject]@{ Name = $other; Pin = $p } }
    }
    return $out
}

# Те же провайдер и регион: общий ASN, а регион — по названию или, если его
# нет у одной из привязок, точка в радиусе.
function Test-ProxyPinOverlap($A, $B, $DefaultRadiusKm = 75) {
    if (-not $A -or -not $B -or -not @($A.Asn).Count -or -not @($B.Asn).Count) { return $false }
    if ($A.Country -and $B.Country -and $A.Country -ne $B.Country) { return $false }
    $bAsn = @($B.Asn | ForEach-Object { [int64]$_ })
    if (-not @($A.Asn | Where-Object { $bAsn -contains [int64]$_ }).Count) { return $false }
    if ($A.Region -and $B.Region) { return $A.Region -eq $B.Region }
    if ($null -ne $A.Lat -and $null -ne $B.Lat) {
        $r = if ($null -ne $A.RadiusKm) { $A.RadiusKm } else { $DefaultRadiusKm }
        return (Get-GeoDistanceKm $A.Lat $A.Lon $B.Lat $B.Lon) -le $r
    }
    return $true
}

# Имена личностей, у которых те же провайдер и регион, что в $Pin.
function Get-ProxyPinOwners($Others, $Pin, $DefaultRadiusKm = 75) {
    return @(@($Others) | Where-Object { $_ -and (Test-ProxyPinOverlap $Pin $_.Pin $DefaultRadiusKm) } | ForEach-Object { $_.Name })
}

function Get-GeoDistanceKm([double]$Lat1, [double]$Lon1, [double]$Lat2, [double]$Lon2) {
    $rad = [math]::PI / 180
    $dLat = ($Lat2 - $Lat1) * $rad
    $dLon = ($Lon2 - $Lon1) * $rad
    $a = [math]::Pow([math]::Sin($dLat / 2), 2) + [math]::Cos($Lat1 * $rad) * [math]::Cos($Lat2 * $rad) * [math]::Pow([math]::Sin($dLon / 2), 2)
    return 2 * 6371.0 * [math]::Asin([math]::Min(1.0, [math]::Sqrt($a)))
}

# Что в адресе не сходится с привязкой (строки); ничего — сходится. Звать как @(Test-ProxyPin ...).
function Test-ProxyPin($Pin, $Info, $DefaultRadiusKm = 75, [string]$State) {
    $problems = @()
    if (-not $Pin) { return }
    if ($Pin.Country) {
        if (-not $Info.Country) { $problems += 'страна не определилась' }
        elseif ($Info.Country -ne $Pin.Country) { $problems += "страна $($Info.Country), а привязка $($Pin.Country)" }
    }
    if ($Pin.TimeZone) {
        if (-not $Info.TimeZone) { $problems += 'пояс не определился' }
        elseif ($Info.TimeZone -ne $Pin.TimeZone) { $problems += "пояс $($Info.TimeZone), а привязка $($Pin.TimeZone)" }
    }
    if (@($Pin.Asn).Count) {
        $want = (@($Pin.Asn) | ForEach-Object { "AS$_" }) -join ', '
        if ($null -eq $Info.Asn) { $problems += "провайдер (ASN) не определился, а привязка ${want}: нужна база ASN (install-runtime.cmd -UpdateAsn) или онлайн-проверка" }
        elseif (@($Pin.Asn | ForEach-Object { [int64]$_ }) -notcontains [int64]$Info.Asn) {
            $problems += "провайдер AS$($Info.Asn)$(if ($Info.AsnOrg) { " $($Info.AsnOrg)" }), а привязка $want"
        }
    }
    if ($null -ne $Pin.Lat) {
        $pt = Get-ProxyInfoPoint $Info $Pin
        if (-not $pt) { $problems += 'координаты не определились' }
        else {
            $radius = if ($null -ne $Pin.RadiusKm) { $Pin.RadiusKm } else { $DefaultRadiusKm }
            $d = Get-GeoDistanceKm $Pin.Lat $Pin.Lon $pt.Lat $pt.Lon
            # Регион ip-api совпал с закреплённым (в привязке или state фильтра) —
            # расхождение баз по точке не повод отбраковать.
            $sameRegion = $Info.Region -and (($Pin.Region -and $Info.Region -eq $Pin.Region) -or ($State -and (ConvertTo-ProxyRegionToken $Info.Region) -eq $State))
            if ($d -gt $radius -and -not $sameRegion) {
                $problems += ('в {0:N0} км от привязки{1} (допуск {2} км, точка по {3})' -f $d, $(if ($Pin.City) { " ($($Pin.City))" } elseif ($Pin.Region) { " ($($Pin.Region))" } else { '' }), $radius, $pt.Source)
            }
        }
    }
    return $problems
}

# ---- журнал IP -----------------------------------------------------------

function Get-IpPrefix([string]$Ip) {
    $addr = $null
    if (-not [Net.IPAddress]::TryParse($Ip, [ref]$addr)) { return $null }
    $b = $addr.GetAddressBytes()
    if ($addr.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) { return '{0}.{1}.{2}.0/24' -f $b[0], $b[1], $b[2] }
    return ('{0:x2}{1:x2}:{2:x2}{3:x2}:{4:x2}{5:x2}:{6:x2}{7:x2}::/64' -f $b[0], $b[1], $b[2], $b[3], $b[4], $b[5], $b[6], $b[7])
}

# Записи журнала (старые сверху). $Days > 0 — только за последние дни.
function Read-ProxyJournal([int]$Days = 0, [string]$Path = $ProxyJournalPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $cutoff = if ($Days -gt 0) { (Get-Date).AddDays(-$Days).ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
    $out = New-Object System.Collections.ArrayList
    foreach ($line in [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $e = ConvertFrom-Json $line } catch { continue }   # недописанная строка параллельного запуска
        if ($cutoff -and [string]$e.t -lt $cutoff) { continue }
        [void]$out.Add($e)
    }
    return $out.ToArray()
}

# Тот же IP у другой личности за окно журнала — занят; та же /24 — рядом.
# Своя личность узнаётся по имени или по sessionId (он переживает переименование).
function Test-ProxyJournalCollision($Entries, [string]$Name, [string]$SessionId, [string]$Ip) {
    $busy = $null
    $near = [ordered]@{}
    $prefix = Get-IpPrefix $Ip
    foreach ($e in @($Entries)) {
        if (-not $e.ok -or -not $e.ip) { continue }
        # Проверка туннеля без личности адрес ни за кем не закрепляет.
        if (-not $e.name) { continue }
        if ($e.name -eq $Name -or ($SessionId -and $e.sid -ceq $SessionId)) { continue }
        if ($e.ip -eq $Ip) { $busy = $e; continue }
        if ($prefix -and (Get-IpPrefix $e.ip) -eq $prefix) { $near[[string]$e.name] = $e }
    }
    return [pscustomobject]@{ Busy = $busy; Near = @($near.Values) }
}

# Критическая секция журнала: файл-замок, чтобы два одновременных запуска не
# взяли один IP. На общей папке VirtualBox замок между VM и хостом не гарантирован.
function Invoke-WithProxyJournalLock([scriptblock]$Body) {
    [void][IO.Directory]::CreateDirectory((Split-Path $ProxyJournalLockPath))
    $lockDeadline = (Get-Date).AddSeconds(15)
    $lockStream = $null
    while (-not $lockStream) {
        try { $lockStream = [IO.File]::Open($ProxyJournalLockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch {
            if ((Get-Date) -gt $lockDeadline) { throw 'журнал IP занят другим запуском дольше 15 с' }
            Start-Sleep -Milliseconds 100
        }
    }
    try { return (& $Body) } finally { $lockStream.Dispose() }
}

function New-ProxyJournalEntry([string]$Name, [string]$SessionId, [string]$Label, [string]$Account, $Info, [bool]$Ok, [string]$Why, $Port) {
    $e = [ordered]@{ t = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); name = $Name; sid = $SessionId; label = $Label; account = $Account }
    if ($Port) { $e['port'] = [int]$Port }
    Add-ProxyJournalInfo $e $Info
    $e['ok'] = $Ok
    if ($Why) { $e['why'] = $Why }
    return $e
}

# Поля адреса в записи журнала: IP, провайдер, страна, город, регион, точка.
function Add-ProxyJournalInfo($e, $Info) {
    if ($Info) {
        $e['ip'] = $Info.Ip
        if ($null -ne $Info.Asn) { $e['asn'] = $Info.Asn }
        if ($Info.AsnOrg) { $e['org'] = $Info.AsnOrg }
        if ($Info.Country) { $e['cc'] = $Info.Country }
        if ($Info.City) { $e['city'] = $Info.City }
        if ($Info.Region) { $e['region'] = $Info.Region }
        if ((Test-Number $Info.Lat) -and (Test-Number $Info.Lon)) { $e['ll'] = '{0:0.####},{1:0.####}' -f [double]$Info.Lat, [double]$Info.Lon; $e['geo'] = $(if ($Info.CoordSource) { $Info.CoordSource } else { 'GeoIP' }) }
    }
}

# Запись журнала IP для постоянного прокси и туннеля (учётная запись пишет свою при
# подборе сеанса). Kind: proxy или tunnel; Source: check (проверка прокси личности),
# launch (запуск браузера из окна), tunnel (проверка туннеля в разделе «Прокси»).
# $Name пусто — туннель без личности: такая запись не занимает IP для личностей.
function Add-IpLogEntry([string]$Name, [string]$Kind, [string]$Tunnel, $Info, [bool]$Ok, [string]$Why, [string]$Source) {
    $e = [ordered]@{ t = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); name = $Name; kind = $Kind }
    if ($Tunnel) { $e['tunnel'] = $Tunnel }
    if ($Source) { $e['src'] = $Source }
    Add-ProxyJournalInfo $e $Info
    $e['ok'] = $Ok
    if ($Why) { $e['why'] = $Why }
    try { Invoke-WithProxyJournalLock { Add-ProxyJournalEntry $e } } catch { }
    return $e
}

# Кто занимал адрес: личность, туннель или учётная запись — для журнала в окне и CLI.
function Format-IpLogSubject($Entry) {
    $parts = @()
    if ($Entry.name) { $parts += [string]$Entry.name }
    if ($Entry.tunnel) { $parts += "туннель $($Entry.tunnel)" }
    elseif ($Entry.account) { $parts += "@$($Entry.account)" }
    elseif ($Entry.kind -eq 'proxy') { $parts += 'прокси' }
    return $parts -join ' · '
}

# База адресов — тот же журнал IP: где ещё встречался адрес $Ip, кроме своих записей
# (личность $Name, туннель $Tunnel). Итог — по одному элементу на личность или туннель:
# Kind (identity | tunnel), Subject, First, Last (время), Count. $Entries — уже прочитанный
# журнал (иначе читается весь).
function Find-IpUses([string]$Ip, [string]$Name, [string]$Tunnel, $Entries) {
    if (-not $Ip) { return @() }
    if ($null -eq $Entries) { $Entries = Read-ProxyJournal }
    $map = [ordered]@{}
    foreach ($e in @($Entries)) {
        if (-not $e.ok -or [string]$e.ip -ne $Ip) { continue }
        if ($Name -and [string]$e.name -eq $Name) { continue }
        if ($Tunnel -and [string]$e.tunnel -eq $Tunnel) { continue }
        if (-not $e.name -and -not $e.tunnel) { continue }
        $key = if ($e.name) { "identity|$($e.name)" } else { "tunnel|$($e.tunnel)" }
        $t = [string]$e.t
        if (-not $map.Contains($key)) {
            $k, $s = $key -split '\|', 2
            $map[$key] = [pscustomobject]@{ Kind = $k; Subject = $s; First = $t; Last = $t; Count = 0 }
        }
        $u = $map[$key]
        $u.Count++
        if ($t -lt $u.First) { $u.First = $t }
        if ($t -gt $u.Last) { $u.Last = $t }
    }
    return @($map.Values)
}

# «IP 1.2.3.4 уже встречался: у личности «a» (2026-12-06), у туннеля de (…)» или $null.
function Format-IpUses([string]$Ip, $Uses) {
    $list = @($Uses)
    if (-not $list.Count) { return $null }
    $parts = @($list | Select-Object -First 4 | ForEach-Object {
        $when = ([string]$_.Last).Substring(0, [math]::Min(10, ([string]$_.Last).Length))
        if ($_.Kind -eq 'identity') { "у личности «$($_.Subject)» ($when)" } else { "у туннеля $($_.Subject) ($when)" }
    })
    if ($list.Count -gt 4) { $parts += "и ещё $($list.Count - 4)" }
    return "IP $Ip уже встречался: $($parts -join ', ')"
}

# Журнал IP с фильтром (новые сверху): Name — личность, Tunnel — туннель, Days — за сколько дней.
function Get-IpLog([string]$Name, [string]$Tunnel, [int]$Days = 0, [int]$Count = 500) {
    $all = @(Read-ProxyJournal $Days | Where-Object {
        (-not $Name -or $_.name -eq $Name) -and (-not $Tunnel -or $_.tunnel -eq $Tunnel)
    })
    [array]::Reverse($all)
    return @($all | Select-Object -First $Count)
}

# Дописывает строку; журнал больше 1 МБ ужимается до последних 180 дней.
function Add-ProxyJournalEntry($Entry, [string]$Path = $ProxyJournalPath) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::AppendAllText($Path, (ConvertTo-Json -InputObject $Entry -Compress) + "`n", $utf8)
    $info = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($info -and $info.Length -gt 1MB) {
        $keep = @(Read-ProxyJournal 180 $Path | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress })
        [IO.File]::WriteAllText("$Path.tmp", (($keep -join "`n") + "`n"), $utf8)
        Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
    }
}

# Сверка с журналом и запись итога одной попытки — под замком.
function Register-ProxyAttempt {
    param([string]$Name, [string]$SessionId, [string]$Label, [string]$Account, $Info, [string[]]$Problems, [int]$Days, $Port)
    return Invoke-WithProxyJournalLock {
        $col = Test-ProxyJournalCollision (Read-ProxyJournal $Days) $Name $SessionId $Info.Ip
        $all = @($Problems | Where-Object { $_ })
        if ($col.Busy) { $all += ('IP {0} уже был у личности «{1}» ({2})' -f $Info.Ip, $col.Busy.name, $col.Busy.t) }
        $ok = $all.Count -eq 0
        Add-ProxyJournalEntry (New-ProxyJournalEntry $Name $SessionId $Label $Account $Info $ok ($all -join '; ') $Port)
        [pscustomobject]@{ Ok = $ok; Problems = $all; Near = $col.Near }
    }
}

# Последние записи журнала по личности (новые сверху).
function Get-IdentityProxyJournal([string]$Name, [string]$SessionId, [int]$Count = 5) {
    $mine = @(Read-ProxyJournal 0 | Where-Object { $_.name -eq $Name -or ($SessionId -and $_.sid -ceq $SessionId) })
    if (-not $mine.Count) { return @() }
    [array]::Reverse($mine)
    return @($mine | Select-Object -First $Count)
}

# ---- что за адрес --------------------------------------------------------

# curl через прокси. Логин — во временном конфиге, не в командной строке.
function Invoke-ProxyCurl($Proxy, [string]$Url, [int]$TimeoutSec = 20) {
    # Прокси туннеля: сначала ядро sing-box (tunnels.ps1).
    Confirm-TunnelReady $Proxy
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    # write-out: код ответа прокси на CONNECT и код ответа — с --fail curl
    # пишет про 407 лишь «HTTP response code said error» без номера.
    $cfg = @("proxy = $(ConvertTo-CurlConfigValue (Get-ProxyCurlUrl $Proxy))", "url = $(ConvertTo-CurlConfigValue $Url)",
             'silent', 'show-error', 'fail', "max-time = $TimeoutSec", 'write-out = "\n@@codes %{http_connect} %{http_code}"')
    if ($Proxy.Username) { $cfg += "proxy-user = $(ConvertTo-CurlConfigValue ($Proxy.Username + ':' + $Proxy.Password))" }
    # Конфиг curl — во временном файле: stdin .NET открывает с BOM, и curl
    # не узнаёт первую строку. Файл удаляется сразу после вызова.
    $tmpDir = Join-Path $env:LOCALAPPDATA 'Camoufox\tmp'
    [void][IO.Directory]::CreateDirectory($tmpDir)
    $cfgFile = Join-Path $tmpDir ('curl-' + [guid]::NewGuid().ToString('N') + '.cfg')
    try {
        [IO.File]::WriteAllText($cfgFile, ($cfg -join "`n") + "`n", (New-Object Text.UTF8Encoding($false)))
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $curl; $psi.Arguments = '-K "{0}"' -f $cfgFile
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $p = [Diagnostics.Process]::Start($psi)
        $errTask = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        $sw.Stop()
    } finally { Remove-Item -LiteralPath $cfgFile -Force -ErrorAction SilentlyContinue }
    $connect = 0; $http = 0
    $m = [regex]::Match($out, '\r?\n?@@codes (\d+) (\d+)\s*$')
    if ($m.Success) { $connect = [int]$m.Groups[1].Value; $http = [int]$m.Groups[2].Value; $out = $out.Substring(0, $m.Index) }
    $err = $errTask.Result.Trim()
    # Код ответа прокси — в текст ошибки: по нему Get-ProxyFailureKind узнаёт 407 и 503.
    if ($p.ExitCode -ne 0 -and ($connect -ge 400 -or $http -ge 400)) { $err = ($err + " (прокси ответил $(if ($connect -ge 400) { $connect } else { $http }))").Trim() }
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $out.Trim(); Err = $err; Ms = [int]$sw.ElapsedMilliseconds; ConnectCode = $connect; HttpCode = $http }
}

# Вид отказа прокси по коду и тексту curl: auth (407, SOCKS отверг логин),
# noip (503 / NO_RAY: нет IP под фильтр), timeout, down (до шлюза не достучаться), other.
function Get-ProxyFailureKind([int]$Code, [string]$Text) {
    if ($Text -match 'response 407|ответил 407|\b407\b.*[Aa]uthentication|rejected by the SOCKS5|SOCKS5.*(auth|password)|authentication method') { return 'auth' }
    if ($Text -match 'NO_RAY|response 503|returned error: 503|ответил 503') { return 'noip' }
    if ($Code -eq 28 -or $Text -match 'timed out') { return 'timeout' }
    # SOCKS-шлюз закрыл соединение (curl 97) — у DataImpulse так бывает, когда
    # под фильтр (asn, state) нет доступных IP. С фильтром подбор считает это noip.
    if ($Code -eq 97 -or $Text -match 'connection to proxy closed') { return 'closed' }
    if ($Code -in 5, 7) { return 'down' }
    return 'other'
}

# ip-api через тот же прокси: город, ASN, дата-центр, мобильный, адрес выхода.
function Get-ProxyOnlineInfo($Proxy, [int]$TimeoutSec = 15) {
    $r = Invoke-ProxyCurl $Proxy $ProxyOnlineUrl $TimeoutSec
    if ($r.Code -ne 0) { throw "ip-api: $(($r.Err -split "`r?`n")[-1])" }
    try { $j = ConvertFrom-Json $r.Out } catch { throw 'ip-api: ответ не JSON' }
    if ($j.status -ne 'success') { throw "ip-api: $($j.message)" }
    $asn = if ([string]$j.as -match '^AS(\d+)') { [int64]$Matches[1] } else { $null }
    return [pscustomobject]@{
        Ip = [string]$j.query; Country = [string]$j.countryCode; Region = [string]$j.regionName; City = [string]$j.city
        Lat = $j.lat; Lon = $j.lon; TimeZone = [string]$j.timezone
        Asn = $asn; AsnOrg = ([string]$j.as -replace '^AS\d+\s*', ''); Isp = [string]$j.isp
        Mobile = [bool]$j.mobile; ProxyFlag = [bool]$j.proxy; Hosting = [bool]$j.hosting
    }
}

# Всё, что известно об адресе выхода. Локально (camoucore_bridge lookup):
# страна, пояс, координаты по GeoIP camoucore и ASN по DB-IP ASN Lite;
# онлайн (по желанию): город, признаки ip-api. Ошибки источников — в *Error.
function Get-ProxyIpInfo($Proxy, [string]$Ip, $Options) {
    $info = [pscustomobject]@{
        Ip = $Ip; Country = $null; TimeZone = $null; Lat = $null; Lon = $null
        Asn = $null; AsnOrg = $null; AsnSource = $null; Isp = $null; Region = $null; City = $null
        GeoLat = $null; GeoLon = $null; CoordSource = $null   # Lat/Lon — по ip-api, если он ответил; GeoLat/GeoLon — всегда GeoIP
        Hosting = $null; Mobile = $null; ProxyFlag = $null; OnlineIp = $null
        GeoError = $null; AsnError = $null; OnlineError = $null; GeoAgeDays = $null; AsnAgeDays = $null
    }
    if (Test-RuntimeReady) {
        try {
            $l = Invoke-CamoucoreBridge 'lookup' @{ ip = $Ip; asnDb = $AsnDbPath } 120
            if ($l['geoError']) { $info.GeoError = $l['geoError'] }
            else {
                $info.Country = $l['country']; $info.TimeZone = $l['timezone']; $info.Lat = $l['latitude']; $info.Lon = $l['longitude']
                $info.GeoLat = $l['latitude']; $info.GeoLon = $l['longitude']; $info.CoordSource = 'GeoIP'
            }
            if ($null -ne $l['asn']) { $info.Asn = [int64]$l['asn']; $info.AsnOrg = $l['asnOrg']; $info.AsnSource = 'DB-IP' }
            if ($l['asnError']) { $info.AsnError = $l['asnError'] }
            $info.GeoAgeDays = $l['dbAgeDays']; $info.AsnAgeDays = $l['asnDbAgeDays']
        } catch { $info.GeoError = $_.Exception.Message }
    } else { $info.GeoError = 'генератор не установлен (install-runtime.cmd): страна и пояс по локальной базе не проверены' }
    if ($Options -and $Options['onlineCheck']) {
        try {
            $o = Get-ProxyOnlineInfo $Proxy ([int]$Options['timeoutSec'])
            $info.Region = $o.Region; $info.City = $o.City; $info.Isp = $o.Isp; $info.Hosting = $o.Hosting; $info.Mobile = $o.Mobile; $info.ProxyFlag = $o.ProxyFlag; $info.OnlineIp = $o.Ip
            if (-not $info.Country) { $info.Country = $o.Country; $info.TimeZone = $o.TimeZone }
            # Точка — по ip-api: тот же источник, что регион (и фильтр поставщика по региону).
            if ((Test-Number $o.Lat) -and (Test-Number $o.Lon)) { $info.Lat = $o.Lat; $info.Lon = $o.Lon; $info.CoordSource = 'ip-api' }
            if ($null -eq $info.Asn -and $null -ne $o.Asn) { $info.Asn = $o.Asn; $info.AsnOrg = $o.AsnOrg; $info.AsnSource = 'ip-api' }
        } catch { $info.OnlineError = $_.Exception.Message }
    }
    return $info
}

function Format-ProxyIpInfo($Info) {
    $parts = @($Info.Ip)
    if ($null -ne $Info.Asn) { $parts += "AS$($Info.Asn)$(if ($Info.AsnOrg) { " $($Info.AsnOrg)" })" }
    if ($Info.Country) { $parts += $Info.Country }
    if ($Info.City -or $Info.Region) { $parts += 'ip-api: ' + ((@($Info.City, $Info.Region) | Where-Object { $_ } | Select-Object -Unique) -join ', ') }
    if ($Info.Mobile) { $parts += 'мобильный' }
    if ($Info.Hosting) { $parts += 'дата-центр' }
    return $parts -join ' · '
}

# ---- подбор сеанса -------------------------------------------------------

# Перебирает метки сеанса с $StartN, пока адрес не сойдётся с привязкой и
# журналом. 407 и недоступный шлюз — сразу ошибка; 503 NO_RAY дважды — тоже.
# Учётная запись с липкостью портом: каждая попытка — свой порт (первая — $StartPort,
# если он не занят другой личностью), «следующая метка» = другой свободный порт.
# Итог: Ok, N (метка удачи или следующая неиспробованная), Port, Spec, Exit, Info, Near, Attempts.
function Find-ProxySession {
    param([string]$Name, $Ref, $Account, $Pin, $Options, [int]$StartN, $StartPort, [int[]]$SkipPorts = @(), $Avoid, [scriptblock]$Progress)
    $say = { param($t) if ($Progress) { [void](& $Progress $t) } }
    $n = $StartN
    $max = [int]$Options['maxTries']
    $attempts = @()
    $noIp = 0
    $droppedState = $null
    # Разнесение ($Avoid — привязки других личностей): адрес с их провайдером и
    # регионом откладывается про запас, ищется другой; не нашлось — берётся запасной.
    $spare = $null
    $portMode = Test-ProxyPortMode $Account
    $held = @{}
    $tried = @($SkipPorts | Where-Object { $_ })
    if ($portMode) { $held = Get-HeldProxyPorts @(Read-ProxyJournal 2) $Account $Name $Ref.SessionId }
    for ($try = 1; $try -le $max; $try++) {
        $port = $null
        if ($portMode) {
            $port = if ($try -eq 1 -and $StartPort -and -not $held.ContainsKey([int]$StartPort) -and $tried -notcontains [int]$StartPort) { [int]$StartPort }
                    else { Select-ProxyPort $Account $held $tried }
            if (-not $port) {
                if ($try -eq 1) { throw "учётная запись '$($Account.Name)': все порты $($Account.PortFrom)-$($Account.PortTo) заняты другими личностями (последние $($Account.HoldMinutes) мин). Расширьте ports в учётной записи или подождите" }
                break
            }
            $tried += $port
        }
        $spec = Get-ProxyRefSpec $Ref $Account $n $port
        & $say ('попытка {0}/{1}, сеанс {2}...' -f $try, $max, $spec.Label)
        try { $exit = Get-ProxyExitIp $spec ([int]$Options['timeoutSec']) }
        catch {
            $kind = [string]$_.Exception.Data['kind']
            $msg = $_.Exception.Message
            # SOCKS закрыл соединение при суженном фильтре — под фильтр нет доступных IP (как 503).
            if ($kind -eq 'closed') { $kind = if (Test-ProxyRefNarrow $Ref) { 'noip' } else { 'other' } }
            $attempts += [pscustomobject]@{ N = $n; Port = $port; Label = $spec.Label; Ip = $null; Problems = @($msg) }
            Invoke-WithProxyJournalLock { Add-ProxyJournalEntry (New-ProxyJournalEntry $Name $Ref.SessionId $spec.Label $Account.Name $null $false $msg $port) }
            & $say "  $msg"
            if ($kind -eq 'noip') {
                $noIp++
                # Первый раз — короткая пауза и повтор: доступные IP под фильтр бывают не каждую секунду.
                if ($noIp -eq 1 -and $try -lt $max) {
                    $pause = [double]$Options['noIpPauseSec']
                    & $say "  под фильтр «$(Format-ProxyRefText $Ref)» сейчас нет IP: повтор$(if ($pause -gt 0) { " через $pause с" })"
                    if ($pause -gt 0) { Start-Sleep -Milliseconds ([int]($pause * 1000)) }
                    $n++
                    continue
                }
                # Регион из автопривязки поставщик не знает (или под него нет IP) —
                # он исключается из логина: дальше сверка по провайдеру и радиусу.
                if ($Ref.Values.Contains('state') -and @($Ref.Learned) -contains 'state') {
                    $droppedState = $Ref.Values['state']
                    $Ref.Values.Remove('state')
                    $noIp = 0
                    & $say "  регион state.$droppedState поставщик не принял (503 или закрыл соединение): дальше без него, сверка по провайдеру и радиусу"
                    $n++
                    continue
                }
            }
            $stop = switch ($kind) {
                'auth' { "учётная запись '$($Account.Name)': прокси не принял логин или пароль (407). Сверьте логин, пароль и шаблон с личным кабинетом поставщика" }
                'down' { "учётная запись '$($Account.Name)': шлюз $($Account.Host.Host):$($Account.Host.Port) не отвечает ($msg)" }
                'noip' {
                    if ($noIp -ge 2) {
                        if (@($Ref.Learned) -contains 'asn') { "провайдер AS$($Ref.Values['asn']) из автопривязки у поставщика сейчас не выдаётся (503 NO_RAY или шлюз закрыл соединение, фильтр «$(Format-ProxyRefText $Ref)»). Подождите или «Перепривязать» — возьмётся другой провайдер" }
                        else { "у поставщика нет IP под фильтр «$(Format-ProxyRefText $Ref)» (503 NO_RAY или шлюз закрыл соединение). Ослабьте фильтр: уберите город или ASN" }
                    }
                }
            }
            if ($stop) { $ex = New-Object Exception $stop; $ex.Data['kind'] = $kind; throw $ex }
            $n++
            continue
        }
        $info = Get-ProxyIpInfo $spec $exit.Ip $Options
        $problems = @(Test-ProxyPin $Pin $info $Options['radiusKm'] ([string]$Ref.Values['state']))
        if ($Options['rejectHosting'] -and $info.Hosting) { $problems += 'адрес дата-центра (ip-api: hosting)' }
        if ($info.OnlineIp -and $info.OnlineIp -ne $exit.Ip) {
            $problems += "второй запрос отправлен с другого IP ($($info.OnlineIp)): сеанс не липкий, проверьте {session} в шаблоне учётной записи"
        }
        # Новая привязка (в ней ещё нет провайдера): сеть должна быть домашней, а с
        # автопривязкой — провайдер и регион должны быть стабильны под фильтром.
        $fresh = -not ($Pin -and @(@($Pin.Asn) | Where-Object { $null -ne $_ }).Count)
        if ($fresh -and -not $problems.Count -and $Options['rejectNetworks']) {
            $np = Get-ProxyNetworkProblem $info
            if ($np) { $problems += $np }
        }
        if ($fresh -and -not $problems.Count -and $Options['autoPin'] -and [int]$Options['pinProbes'] -gt 0 -and -not $portMode) {
            $learn = Get-ProxyAutoValues $Ref $Account $info
            if ($learn.Contains('asn')) {
                $cnt = [int]$Options['pinProbes']
                $probe = Test-ProxyPinHolds $Ref $Account $learn $cnt $Options
                if (-not $probe.Ok -and $learn.Contains('state')) {
                    # Под регион IP нестабильны — возможно, стабилен один провайдер.
                    $asnOnly = [ordered]@{ asn = $learn['asn'] }
                    $probe2 = Test-ProxyPinHolds $Ref $Account $asnOnly $cnt $Options
                    if ($probe2.Ok) {
                        $info | Add-Member -NotePropertyName StateRejected -NotePropertyValue $true -Force
                        & $say "  под регион state.$($learn['state']) IP нестабильны ($($probe.Got) из $cnt), закрепляется только провайдер AS$($learn['asn'])"
                        $probe = $probe2
                    }
                }
                if (-not $probe.Ok) {
                    $problems += "провайдер AS$($learn['asn']) под фильтром нестабилен: IP выданы в $($probe.Got) из $cnt подключений, привязка к нему не создаётся"
                } elseif (-not $info.PSObject.Properties['StateRejected']) {
                    & $say "  провайдер AS$($learn['asn']) стабилен: все $cnt подключений с фильтром получили IP"
                }
            }
        }
        $owners = @()
        $deferred = $false
        if ($Avoid -and -not $problems.Count) {
            $owners = @(Get-ProxyPinOwners $Avoid (New-ProxyPinFromInfo $info $Ref.Values ([double]$Options['radiusKm'])) $Options['radiusKm'])
            if ($owners.Count -and $try -lt $max) {
                $problems += ('провайдер и регион уже у {0}: поиск других' -f (Format-IdentityNameList $owners))
                $deferred = $true
            }
        }
        $reg = Register-ProxyAttempt -Name $Name -SessionId $Ref.SessionId -Label $spec.Label -Account $Account.Name -Info $info -Problems $problems -Days ([int]$Options['journalDays']) -Port $port
        $attempts += [pscustomobject]@{ N = $n; Port = $port; Label = $spec.Label; Ip = $exit.Ip; Info = $info; Problems = @($reg.Problems) }
        if ($reg.Ok) {
            & $say ('  {0} — подходит' -f (Format-ProxyIpInfo $info))
            return [pscustomobject]@{ Ok = $true; N = $n; Port = $port; Spec = $spec; Exit = $exit; Info = $info; Near = $reg.Near; Attempts = $attempts; DroppedState = $droppedState; Owners = $owners }
        }
        # Отложенный адрес годится, если кроме разнесения к нему претензий нет.
        if ($deferred -and -not $spare -and @($reg.Problems).Count -eq $problems.Count) {
            $spare = [pscustomobject]@{ N = $n; Port = $port; Spec = $spec; Exit = $exit; Info = $info; Owners = $owners }
        }
        & $say ('  {0} — {1}' -f (Format-ProxyIpInfo $info), ($reg.Problems -join '; '))
        $n++
    }
    if ($spare) {
        # Свободных провайдера и региона не нашлось: берётся первый отложенный адрес.
        $reg = Register-ProxyAttempt -Name $Name -SessionId $Ref.SessionId -Label $spare.Spec.Label -Account $Account.Name -Info $spare.Info -Problems @() -Days ([int]$Options['journalDays']) -Port $spare.Port
        if ($reg.Ok) {
            & $say ('  других провайдера и региона не найдено, выбран {0}' -f (Format-ProxyIpInfo $spare.Info))
            return [pscustomobject]@{ Ok = $true; N = $spare.N; Port = $spare.Port; Spec = $spare.Spec; Exit = $spare.Exit; Info = $spare.Info; Near = $reg.Near; Attempts = $attempts; DroppedState = $droppedState; Owners = $spare.Owners }
        }
    }
    # Неудача: порт личности — последний испробованный (следующий подбор начнёт с другого).
    $lastPort = if ($portMode -and $tried.Count) { $tried[-1] } else { $StartPort }
    return [pscustomobject]@{ Ok = $false; N = $n; Port = $lastPort; Spec = $null; Exit = $null; Info = $null; Near = @(); Attempts = $attempts; DroppedState = $droppedState; Owners = @() }
}

# '«a», «b»' (до трёх имён, дальше — «и ещё N»).
function Format-IdentityNameList($Names) {
    $list = @($Names)
    $text = (@($list | Select-Object -First 3) | ForEach-Object { "«$_»" }) -join ', '
    if ($list.Count -gt 3) { $text += " и ещё $($list.Count - 3)" }
    return $text
}

# '1 попытку', '3 попытки', '5 попыток' (для «за ...»).
function Format-AttemptCount([int]$C) {
    $word = if ($C % 10 -eq 1 -and $C % 100 -ne 11) { 'попытку' } elseif ($C % 10 -ge 2 -and $C % 10 -le 4 -and ($C % 100 -lt 12 -or $C % 100 -gt 14)) { 'попытки' } else { 'попыток' }
    return "$C $word"
}

function Format-ProxySessionFailure($Found, $Ref) {
    $lines = @("за $(Format-AttemptCount @($Found.Attempts).Count) подходящий IP не найден:")
    foreach ($a in $Found.Attempts) { $lines += ('  {0}: {1}{2}' -f $a.Label, $(if ($a.Ip) { "$($a.Ip) — " } else { '' }), ($a.Problems -join '; ')) }
    $asnMiss = @($Found.Attempts | Where-Object { ($_.Problems -join ' ') -match 'провайдер AS' }).Count
    $ips = @($Found.Attempts | Where-Object { $_.Ip } | ForEach-Object { $_.Ip })
    if ($ips.Count -ge 3 -and @($ips | Select-Object -Unique).Count -eq 1) {
        $lines += 'IP не меняется при смене метки или порта: {session} в шаблоне учётной записи находится не там, где поставщик ожидает сеанс, порты указаны неверно или шлюз не ротируемый.'
    } elseif (@($Ref.Learned) -contains 'asn') {
        $lines += "Привязка закрепляет провайдера AS$($Ref.Values['asn']) (автопривязка): IP этого провайдера не выдаются или находятся за пределами радиуса. Подождите или «Перепривязать» (-Repin) — возьмутся новые провайдер и регион."
    } elseif ($asnMiss -and -not $Ref.Values.Contains('asn')) { $lines += "Провайдер каждый раз другой: добавьте asn=… в фильтр личности (@$($Ref.Account) … asn=7713)." }
    else { $lines += 'Если это повторяется — сузьте фильтр личности (asn=, city=) или исправьте привязку.' }
    return $lines -join "`n"
}

# Записывает в личность прокси (метка, порт, фильтр с дописанным автопривязкой)
# и, если задана, новую привязку. Остальное не трогает.
function Save-IdentityProxyState([string]$Name, $Ref, $Pin) {
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    if (-not (Test-ProxyRefValue $doc['proxy'])) { return $null }
    $new = [ordered]@{ proxy = (ConvertFrom-ProxyRef $Ref) }
    if ($Pin) { $new['proxyPin'] = ConvertFrom-ProxyPin $Pin }
    foreach ($k in $doc.Keys) { if ($k -ne 'proxy' -and -not ($Pin -and $k -eq 'proxyPin')) { $new[$k] = $doc[$k] } }
    $saved = Save-IdentityText $Name (ConvertTo-IdentityText $new)
    if (-not $saved.Saved) { Warn ("личность '$Name': метка сеанса не записана: " + ($saved.Summary.Errors -join '; ')) }
    return $saved
}

# Проверка перед запуском личности с учётной записью: подбирает метку, сверяет адрес
# с привязкой и журналом, записывает в личность новую метку и (первый раз)
# привязку, а с автопривязкой — дописывает в фильтр asn и state.
# $NewIp — начать со следующей метки («Сменить IP»). $Repin — «Перепривязать»:
# снять привязку и дописанное автопривязкой и взять заново, по возможности
# с провайдером и регионом, которых нет у других личностей. Не вышло — старая
# привязка остаётся.
function Resolve-IdentityProxySession {
    param([string]$Name, [switch]$NewIp, [switch]$Repin, [scriptblock]$Progress)
    $path = Get-IdentityPath $Name
    if (-not (Test-Path -LiteralPath $path)) { throw "личность не найдена: $path" }
    $doc = Read-ProfileDocument $path
    if (-not (Test-ProxyRefValue $doc['proxy'])) { throw "у личности '$Name' нет прокси через учётную запись (@имя_записи)" }
    $ref = ConvertTo-ProxyRef $doc['proxy']
    $account = Get-ProxyAccount $ref.Account
    $options = (Read-ProxyAccounts).Options
    $pinSaved = ConvertTo-ProxyPin $doc['proxyPin']
    $keepValues = [ordered]@{}; foreach ($k in $ref.Values.Keys) { $keepValues[$k] = $ref.Values[$k] }
    $keepLearned = @($ref.Learned)
    $avoid = $null
    if ($Repin) {
        foreach ($k in $keepLearned) { [void]$ref.Values.Remove($k) }
        $ref.Learned = @()
        $pinSaved = $null
        $avoid = @(Get-OtherProxyPins $Name)
    }
    $pin = if ($pinSaved) { $pinSaved } else { New-ProxyPinFromValues $ref.Values }
    $sidNew = -not $ref.SessionId
    if ($sidNew) { $ref.SessionId = New-ProxySessionId }
    $next = $NewIp -or $Repin
    $startN = $ref.N + $(if ($next) { 1 } else { 0 })
    # Липкость портом: свой порт личности, «Сменить IP» — любой другой свободный.
    $skip = if ($next -and $ref.Port) { @([int]$ref.Port) } else { @() }
    $found = Find-ProxySession -Name $Name -Ref $ref -Account $account -Pin $pin -Options $options -StartN $startN `
        -StartPort $(if ($next) { $null } else { $ref.Port }) -SkipPorts $skip -Avoid $avoid -Progress $Progress
    $newPin = $null
    $learnedNow = [ordered]@{}
    $owners = @()
    # Фильтр, с которым получен этот IP: запуск идёт с ним, а дописанное
    # автопривязкой войдёт в логин со следующего подключения.
    $usedValues = [ordered]@{}; foreach ($k in $ref.Values.Keys) { $usedValues[$k] = $ref.Values[$k] }
    if ($found.Ok -and -not $pinSaved) {
        $newPin = New-ProxyPinFromInfo $found.Info $ref.Values ([double]$options['radiusKm'])
        if ($options['autoPin']) {
            $learnedNow = Get-ProxyAutoValues $ref $account $found.Info
            foreach ($k in $learnedNow.Keys) { $ref.Values[$k] = $learnedNow[$k]; $ref.Learned = @($ref.Learned) + $k }
        }
        $owners = if ($Repin) { @($found.Owners) } else { @(Get-ProxyPinOwners @(Get-OtherProxyPins $Name) $newPin $options['radiusKm']) }
    }
    if ($Repin -and -not $found.Ok) { $ref.Values = $keepValues; $ref.Learned = $keepLearned }
    # Старая привязка с точкой по GeoIP, а ip-api ответил — точка пересчитывается
    # по ip-api (тому же источнику, что регион), дальше сверка по нему.
    $pointMoved = $null
    if ($found.Ok -and $pinSaved -and $null -ne $pinSaved.Lat -and $pinSaved.CoordSource -ne 'ip-api' -and $found.Info.CoordSource -eq 'ip-api') {
        $pointMoved = '{0:0.####}, {1:0.####} → {2:0.####}, {3:0.####}' -f $pinSaved.Lat, $pinSaved.Lon, [double]$found.Info.Lat, [double]$found.Info.Lon
        $pinSaved.Lat = [double]$found.Info.Lat; $pinSaved.Lon = [double]$found.Info.Lon; $pinSaved.CoordSource = 'ip-api'
        if (-not $pinSaved.Region -and $found.Info.Region) { $pinSaved.Region = $found.Info.Region }
        $newPin = $pinSaved
    }
    $changed = $sidNew -or $found.N -ne $ref.N -or $newPin -or ($found.Port -and $found.Port -ne $ref.Port) -or $found.DroppedState
    $ref.N = $found.N
    if ($found.Port) { $ref.Port = [int]$found.Port }
    if ($changed) { [void](Save-IdentityProxyState $Name $ref $newPin) }
    if (-not $found.Ok) { throw (Format-ProxySessionFailure $found $ref) }

    $warnings = @()
    foreach ($e in $found.Near) { $warnings += ('та же подсеть {0}, что у личности «{1}» ({2}, {3})' -f (Get-IpPrefix $found.Exit.Ip), $e.name, $e.ip, $e.t) }
    if ($owners.Count) {
        $what = (@(@($newPin.Asn) | ForEach-Object { "AS$_" }) + @($newPin.Region) | Where-Object { $_ }) -join ', '
        $warnings += $(if ($Repin) { "других провайдера и региона за $(Format-AttemptCount @($found.Attempts).Count) не нашлось: $what — как у $(Format-IdentityNameList $owners)" }
                       else { "провайдер и регион ($what) — как у $(Format-IdentityNameList $owners): чтобы развести, «Перепривязать» (-Repin)" })
    }
    if ($found.DroppedState) { $warnings += "регион state.$($found.DroppedState) поставщик не принял (503): он убран из фильтра, сверка по провайдеру и радиусу" }
    if ($pointMoved) { $warnings += "точка привязки пересчитана по ip-api (была по GeoIP): $pointMoved" }
    $info = $found.Info
    if ($info.AsnError) { $warnings += $info.AsnError }
    if ($info.GeoError) { $warnings += "GeoIP: $($info.GeoError)" }
    if ($info.OnlineError) { $warnings += "онлайн-проверка: $($info.OnlineError)" }
    $tz = if ($doc['config'] -is [System.Collections.IDictionary]) { $doc['config']['timezone'] } else { $null }
    if ($newPin -and $newPin.TimeZone -and $tz -and $tz -ne $newPin.TimeZone) {
        $warnings += "пояс личности $tz, а у прокси $($newPin.TimeZone): «Применить к личности» или -CheckProxy -ApplyProxy"
    }
    return [pscustomobject]@{
        Name = $Name; Spec = $found.Spec; Ip = $found.Exit.Ip; IPv6 = $found.Exit.IPv6; Ms = $found.Exit.Ms
        Label = $found.Spec.Label; N = $found.N; Port = $found.Port; Info = $info
        Pin = $(if ($pinSaved) { $pinSaved } else { $newPin }); PinCreated = [bool]$newPin -and -not $pointMoved; PointMoved = $pointMoved
        Warnings = $warnings; Attempts = $found.Attempts
        Values = $usedValues; Learned = $learnedNow; Owners = $owners; DroppedState = $found.DroppedState; Repinned = [bool]$Repin
        Filter = (Format-ProxyRefText $ref)
    }
}

# Сеанс для плана запуска по уже проверенной метке (окно: проверка шла в фоне).
# $Values — фильтр, с которым проверка получила IP (автопривязка могла уже
# дописать в личность новый).
function Get-IdentityProxySession([string]$Name, [int]$N, [string]$Ip, [bool]$IPv6, $Port, $Values) {
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $ref = ConvertTo-ProxyRef $doc['proxy']
    if (-not $ref.SessionId) { throw "у личности '$Name' ещё нет метки сеанса: сначала проверка прокси" }
    if ($Values -is [System.Collections.IDictionary]) {
        $ref.Values = [ordered]@{}
        foreach ($k in $Values.Keys) { if ($null -ne $Values[$k] -and [string]$Values[$k] -ne '') { $ref.Values[$k] = [string]$Values[$k] } }
    }
    $spec = Get-ProxyRefSpec $ref (Get-ProxyAccount $ref.Account) $N $Port
    return [pscustomobject]@{ Name = $Name; Spec = $spec; Ip = $Ip; IPv6 = $IPv6; Label = $spec.Label; N = $N; Port = $spec.StickyPort }
}

# Привязка из окна или командной строки: текст вида Format-ProxyPinText; пусто — убрать
# (запомнится заново при следующей удачной проверке, вместе с тем, что
# автопривязка дописала в фильтр).
function Set-IdentityProxyPin([string]$Name, [string]$Text) {
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $new = [ordered]@{}
    $pin = if ($Text.Trim()) { ConvertFrom-ProxyPinText $Text.Trim() } else { $null }
    if (-not $pin -and (Test-ProxyRefValue $doc['proxy'])) {
        $ref = ConvertTo-ProxyRef $doc['proxy']
        foreach ($k in @($ref.Learned)) { [void]$ref.Values.Remove($k) }
        $ref.Learned = @()
        $doc['proxy'] = ConvertFrom-ProxyRef $ref
    }
    foreach ($k in $doc.Keys) {
        if ($k -eq 'proxyPin') { continue }
        $new[$k] = $doc[$k]
        if ($k -eq 'proxy' -and $pin) { $new['proxyPin'] = ConvertFrom-ProxyPin $pin }
    }
    if ($pin -and -not $new.Contains('proxyPin')) { $new['proxyPin'] = ConvertFrom-ProxyPin $pin }
    return Save-IdentityText $Name (ConvertTo-IdentityText $new)
}

# Дата базы ASN (DB-IP ASN Lite) или $null.
function Get-AsnDbDate {
    $f = Get-Item -LiteralPath $AsnDbPath -ErrorAction SilentlyContinue
    if ($f) { return $f.LastWriteTime }
    return $null
}
