#Requires -Version 5.1
<#
    Туннели: локальные прокси поверх ссылок VPN-сервисов (vless, vmess, trojan,
    shadowsocks, hysteria2, tuic). Подключается точкой в конце camoufox-core.ps1.

    Ссылка VPN-сервиса — это сервер, а не прокси: браузер с ней работать не умеет.
    Лаунчер запускает одно ядро sing-box (runtime\sing-box\, install-runtime.cmd
    -SingBox) и даёт каждому туннелю свой локальный порт:

      127.0.0.1:10801 (socks5 и http) -> туннель nl   -> сервер VPN в Нидерландах
      127.0.0.1:10802 (socks5 и http) -> туннель de   -> сервер VPN в Германии

    Порт связан со своим сервером правилом маршрута (inbound -> outbound), так что
    личности на разных туннелях выходят в интернет с разных адресов.

    Личность ссылается на туннель по имени: "proxy": { "tunnel": "nl" }, в окне и
    командной строке — tunnel:nl. Перед проверкой прокси и запуском браузера лаунчер
    сам запускает ядро (или перезапускает, если список туннелей изменился).

    presets\tunnels.json (в git не хранится, входит в резервную копию):
      {
        "tunnels": {
          "nl": { "link": "vless://...#Netherlands", "port": 10801, "title": "Netherlands", "folder": "Европа" },
          "de": { "link": "vless://...", "port": 10802, "subscription": "vpn", "folder": "vpn" }
        },
        "subscriptions": { "vpn": { "url": "https://...", "updated": "2026-12-06 12:00" } },
        "retiredPorts": [10803]
      }

    Порт туннеля задаётся при добавлении и дальше не меняется: удаление другого
    туннеля номера не сдвигает. Порт удалённого туннеля попадает в retiredPorts и
    новым туннелям не выдаётся: личность или программа, которой задали
    socks5://127.0.0.1:10803, не уйдёт незаметно через другой сервер.
    Личность с прокси socks5://127.0.0.1:<порт туннеля> (адрес скопирован из карточки
    туннеля) считается личностью этого туннеля так же, как tunnel:имя.

    Ядро — общее для всех личностей этой машины, работает в фоне и после закрытия окна
    (остановить — «Остановить» в окне туннелей или -TunnelStop). Его файлы — в
    %LOCALAPPDATA%\Camoufox\tunnels\ (у VM и хоста свои): config.json, sing-box.log, state.json.
    Порты слушают только 127.0.0.1, без логина.
#>

# CAMOUFOX_TUNNELS — другой файл туннелей, CAMOUFOX_TUNNEL_STATE — другая папка ядра
# (проверки окна и тесты, чтобы не трогать настоящие).
$TunnelsFile    = if ($env:CAMOUFOX_TUNNELS) { $env:CAMOUFOX_TUNNELS } else { Join-Path $DataDir 'tunnels.json' }
$TunnelStateDir = if ($env:CAMOUFOX_TUNNEL_STATE) { $env:CAMOUFOX_TUNNEL_STATE } else { Join-Path $env:LOCALAPPDATA 'Camoufox\tunnels' }
$SingBoxExe     = Join-Path $Root 'runtime\sing-box\sing-box.exe'
$TunnelPortBase = 10801
$TunnelHost     = '127.0.0.1'
# Подписку панели (Marzban, Remnawave, 3x-ui) отдают в разном виде по User-Agent:
# клиенту v2rayN — список ссылок в base64, его и просим.
$TunnelSubscriptionAgent = 'v2rayN/7.0'

$TunnelProtocols = [ordered]@{
    vless = 'VLESS'; vmess = 'VMess'; trojan = 'Trojan'; ss = 'Shadowsocks'; hysteria2 = 'Hysteria2'; tuic = 'TUIC'
}

# ---- разбор ссылок -------------------------------------------------------

# base64 обычный и URL-safe, с отброшенным выравниванием «=».
function ConvertFrom-Base64Loose([string]$Text) {
    $t = ($Text -replace '\s', '').Replace('-', '+').Replace('_', '/').TrimEnd('=')
    switch ($t.Length % 4) { 1 { throw 'не base64' } 2 { $t += '==' } 3 { $t += '=' } }
    return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($t))
}

function ConvertFrom-UrlPart([string]$Text) {
    if (-not $Text) { return '' }
    return [uri]::UnescapeDataString($Text)
}

# 'a=1&b=2' -> словарь без учёта регистра ключей (allowInsecure и allowinsecure — одно).
function ConvertFrom-LinkQuery([string]$Query) {
    $q = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($pair in @(([string]$Query) -split '&' | Where-Object { $_ })) {
        $i = $pair.IndexOf('=')
        $k = if ($i -ge 0) { $pair.Substring(0, $i) } else { $pair }
        $v = if ($i -ge 0) { $pair.Substring($i + 1) } else { '' }
        $q[(ConvertFrom-UrlPart $k)] = ConvertFrom-UrlPart $v
    }
    return ,$q
}

function Get-LinkValue($Query, [string[]]$Keys) {
    foreach ($k in $Keys) { if ($Query.ContainsKey($k) -and $Query[$k] -ne '') { return $Query[$k] } }
    return ''
}

function Test-LinkFlag($Query, [string[]]$Keys) {
    return (Get-LinkValue $Query $Keys) -in '1', 'true', 'yes'
}

# схема://пользователь@хост:порт?параметры#имя -> части. IPv6 — в [ ].
function Split-TunnelUri([string]$Link) {
    $m = [regex]::Match($Link, '^(?<scheme>[A-Za-z0-9]+)://(?:(?<user>[^@/?#]*)@)?(?<host>\[[0-9A-Fa-f:.]+\]|[^:/?#\[\]]+):(?<port>\d{1,5})/?(?:\?(?<query>[^#]*))?(?:#(?<frag>.*))?$')
    if (-not $m.Success) { throw 'ссылка не разобрана: нужен вид протокол://данные@сервер:порт?параметры#имя' }
    $port = [int]$m.Groups['port'].Value
    if ($port -lt 1 -or $port -gt 65535) { throw "порт $port вне 1..65535" }
    return [pscustomobject]@{
        Scheme = $m.Groups['scheme'].Value.ToLowerInvariant(); User = (ConvertFrom-UrlPart $m.Groups['user'].Value)
        Host = $m.Groups['host'].Value.Trim('[', ']'); Port = $port
        Query = (ConvertFrom-LinkQuery $m.Groups['query'].Value); Title = (ConvertFrom-UrlPart $m.Groups['frag'].Value).Trim()
    }
}

function Test-IpAddressText([string]$Text) {
    $ip = $null
    return [Net.IPAddress]::TryParse($Text, [ref]$ip)
}

# Блок tls исходящего соединения sing-box по параметрам ссылки; $null — без TLS.
function New-TunnelTls($Query, [string]$Server, [string]$Security) {
    $sec = ([string]$Security).ToLowerInvariant()
    if ($sec -in '', 'none') { return $null }
    if ($sec -notin 'tls', 'reality', 'xtls') { throw "security=$Security не поддерживается (есть tls, reality)" }
    $tls = [ordered]@{ enabled = $true }
    $sni = Get-LinkValue $Query @('sni', 'peer', 'servername')
    if (-not $sni -and -not (Test-IpAddressText $Server)) { $sni = $Server }
    if ($sni) { $tls['server_name'] = $sni }
    if (Test-LinkFlag $Query @('allowInsecure', 'insecure', 'allow_insecure', 'skip-cert-verify')) { $tls['insecure'] = $true }
    $alpn = Get-LinkValue $Query @('alpn')
    if ($alpn) { $tls['alpn'] = @($alpn -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $fp = (Get-LinkValue $Query @('fp', 'fingerprint')).ToLowerInvariant()
    # REALITY в sing-box работает только с uTLS: без fp в ссылке — как Chrome.
    if ($sec -eq 'reality' -and $fp -in '', 'none') { $fp = 'chrome' }
    if ($fp -and $fp -ne 'none') { $tls['utls'] = [ordered]@{ enabled = $true; fingerprint = $fp } }
    if ($sec -eq 'reality') {
        $pbk = Get-LinkValue $Query @('pbk', 'publicKey', 'public-key')
        if (-not $pbk) { throw 'security=reality без pbk (открытый ключ сервера)' }
        $tls['reality'] = [ordered]@{ enabled = $true; public_key = $pbk; short_id = (Get-LinkValue $Query @('sid', 'shortId', 'short-id')) }
    }
    return $tls
}

# Транспорт V2Ray (type= в ссылке) -> transport sing-box; $null — обычный TCP.
function New-TunnelTransport($Query, [string]$Type) {
    $t = ([string]$Type).ToLowerInvariant()
    $hostHeader = Get-LinkValue $Query @('host')
    $path = Get-LinkValue $Query @('path')
    switch ($t) {
        { $_ -in '', 'tcp', 'raw' } {
            $header = (Get-LinkValue $Query @('headerType')).ToLowerInvariant()
            if ($header -and $header -ne 'none') { throw "type=tcp с headerType=$header (маскировка под HTTP) sing-box не поддерживает" }
            return $null
        }
        'ws' {
            $o = [ordered]@{ type = 'ws'; path = $(if ($path) { $path } else { '/' }) }
            # ?ed=2048 в пути — ранние данные Xray в заголовке Sec-WebSocket-Protocol.
            $ed = [regex]::Match($o.path, '[?&]ed=(\d+)')
            if ($ed.Success) {
                $o['max_early_data'] = [int]$ed.Groups[1].Value
                $o['early_data_header_name'] = 'Sec-WebSocket-Protocol'
                $o.path = ($o.path -replace '[?&]ed=\d+', '')
                if (-not $o.path) { $o.path = '/' }
            }
            if ($hostHeader) { $o['headers'] = [ordered]@{ Host = $hostHeader } }
            return $o
        }
        'grpc' {
            $o = [ordered]@{ type = 'grpc' }
            $svc = Get-LinkValue $Query @('serviceName', 'service_name')
            if ($svc) { $o['service_name'] = $svc }
            return $o
        }
        { $_ -in 'http', 'h2' } {
            $o = [ordered]@{ type = 'http' }
            if ($hostHeader) { $o['host'] = @($hostHeader -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            if ($path) { $o['path'] = $path }
            return $o
        }
        'httpupgrade' {
            $o = [ordered]@{ type = 'httpupgrade' }
            if ($hostHeader) { $o['host'] = $hostHeader }
            if ($path) { $o['path'] = $path }
            return $o
        }
        'quic' { return [ordered]@{ type = 'quic' } }
        { $_ -in 'xhttp', 'splithttp' } { throw "транспорт $t (XHTTP) есть только в Xray, sing-box его не поддерживает: возьмите у сервиса ссылку с другим транспортом (tcp, ws, grpc)" }
        { $_ -in 'kcp', 'mkcp' } { throw 'транспорт mKCP sing-box не поддерживает' }
        default { throw "транспорт type=$Type не поддерживается (есть tcp, ws, grpc, http, httpupgrade, quic)" }
    }
}

# vmess://base64(JSON v2rayN) -> те же параметры, что у ссылок с ?query.
function ConvertFrom-VmessLink([string]$Link) {
    $body = $Link.Substring(8)
    $hash = $body.IndexOf('#')
    if ($hash -ge 0) { $body = $body.Substring(0, $hash) }
    try { $j = ConvertFrom-Json (ConvertFrom-Base64Loose $body) } catch { return $null }   # не base64 — ссылка вида vmess://uuid@host:port
    $q = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    $net = [string]$j.net
    $q['type'] = $net
    $q['host'] = [string]$j.host
    if ($net -eq 'grpc') { $q['serviceName'] = [string]$j.path } else { $q['path'] = [string]$j.path }
    if ($net -in '', 'tcp') { $q['headerType'] = [string]$j.type }
    $q['security'] = [string]$j.tls
    $q['sni'] = [string]$j.sni; $q['alpn'] = [string]$j.alpn; $q['fp'] = [string]$j.fp
    if ([string]$j.allowInsecure -in '1', 'true') { $q['allowInsecure'] = '1' }
    $port = 0
    if (-not [int]::TryParse([string]$j.port, [ref]$port) -or $port -lt 1 -or $port -gt 65535) { throw "vmess: порт '$($j.port)' не число 1..65535" }
    if (-not [string]$j.add) { throw 'vmess: нет адреса сервера (add)' }
    if (-not [string]$j.id) { throw 'vmess: нет id' }
    return [pscustomobject]@{
        Scheme = 'vmess'; User = [string]$j.id; Host = ([string]$j.add).Trim('[', ']'); Port = $port; Query = $q; Title = ([string]$j.ps).Trim()
        AlterId = $(if ([string]$j.aid -match '^\d+$') { [int]$j.aid } else { 0 }); Cipher = $(if ($j.scy) { [string]$j.scy } else { 'auto' })
    }
}

# ss://base64(метод:пароль)@сервер:порт#имя (SIP002), ss://метод:пароль@сервер:порт
# и старый вид ss://base64(метод:пароль@сервер:порт)#имя.
function ConvertFrom-ShadowsocksLink([string]$Link) {
    $body = $Link.Substring(5)
    $frag = ''
    $hash = $body.IndexOf('#')
    if ($hash -ge 0) { $frag = $body.Substring($hash + 1); $body = $body.Substring(0, $hash) }
    if ($body -notmatch '@') {
        try { $body = ConvertFrom-Base64Loose ($body -replace '[/?].*$', '') } catch { throw 'ss: ссылка не разобрана' }
    }
    $u = Split-TunnelUri ("ss://$body" + $(if ($frag) { "#$frag" } else { '' }))
    $cred = $u.User
    if ($cred -notmatch ':') { try { $cred = ConvertFrom-Base64Loose $cred } catch { throw 'ss: метод и пароль не разобраны' } }
    $i = $cred.IndexOf(':')
    if ($i -lt 1) { throw 'ss: нужен метод:пароль' }
    $u | Add-Member -NotePropertyName Method -NotePropertyValue $cred.Substring(0, $i).ToLowerInvariant()
    $u.User = $cred.Substring($i + 1)
    return $u
}

# Ссылка -> исходящее соединение sing-box (без tag) и сведения для списка.
function ConvertFrom-TunnelLink([string]$Link) {
    $l = ([string]$Link).Trim()
    if (-not $l) { throw 'пустая ссылка' }
    $scheme = if ($l -match '^([A-Za-z0-9]+)://') { $Matches[1].ToLowerInvariant() } else { throw 'ссылка не разобрана: нет протокол://' }
    if ($scheme -eq 'hy2') { $scheme = 'hysteria2' }
    $u = $null
    switch ($scheme) {
        'vmess' {
            $u = ConvertFrom-VmessLink $l
            if (-not $u) {
                $u = Split-TunnelUri $l
                $u | Add-Member -NotePropertyName AlterId -NotePropertyValue 0
                $u | Add-Member -NotePropertyName Cipher -NotePropertyValue $(if (Get-LinkValue $u.Query @('encryption')) { Get-LinkValue $u.Query @('encryption') } else { 'auto' })
            }
        }
        'ss' { $u = ConvertFrom-ShadowsocksLink $l }
        { $_ -in 'vless', 'trojan', 'hysteria2', 'tuic' } { $u = Split-TunnelUri $l }
        { $_ -in 'socks', 'socks5', 'http', 'https' } { throw "$scheme — это уже прокси: задайте его личности напрямую, туннель не нужен" }
        { $_ -in 'hysteria', 'wireguard', 'wg', 'ssr' } { throw "протокол $scheme пока не поддерживается (есть vless, vmess, trojan, ss, hysteria2, tuic)" }
        default { throw "протокол $scheme не поддерживается (есть vless, vmess, trojan, ss, hysteria2, tuic)" }
    }
    $q = $u.Query
    $out = [ordered]@{ type = $scheme; server = $u.Host; server_port = $u.Port }
    switch ($scheme) {
        'vless' {
            if (-not $u.User) { throw 'vless: нет UUID перед @' }
            $enc = Get-LinkValue $q @('encryption')
            if ($enc -and $enc -ne 'none') { throw "vless: encryption=$enc (шифрование VLESS Xray) sing-box не поддерживает" }
            $out['uuid'] = $u.User
            $flow = Get-LinkValue $q @('flow')
            if ($flow -match '^xtls-rprx-vision') { $out['flow'] = 'xtls-rprx-vision' }
            elseif ($flow) { throw "vless: flow=$flow не поддерживается (есть xtls-rprx-vision)" }
            $tls = New-TunnelTls $q $u.Host (Get-LinkValue $q @('security'))
            if ($tls) { $out['tls'] = $tls }
            $tr = New-TunnelTransport $q (Get-LinkValue $q @('type'))
            if ($tr) { $out['transport'] = $tr }
            $pe = Get-LinkValue $q @('packetEncoding')
            if ($pe -in 'xudp', 'packetaddr') { $out['packet_encoding'] = $pe }
        }
        'vmess' {
            if (-not $u.User) { throw 'vmess: нет id' }
            $out['uuid'] = $u.User
            $out['security'] = $u.Cipher
            if ($u.AlterId) { $out['alter_id'] = $u.AlterId }
            $tls = New-TunnelTls $q $u.Host (Get-LinkValue $q @('security', 'tls'))
            if ($tls) { $out['tls'] = $tls }
            $tr = New-TunnelTransport $q (Get-LinkValue $q @('type', 'net'))
            if ($tr) { $out['transport'] = $tr }
        }
        'trojan' {
            if (-not $u.User) { throw 'trojan: нет пароля перед @' }
            $out['password'] = $u.User
            # У trojan TLS по умолчанию: без security= в ссылке — tls.
            $sec = if ($q.ContainsKey('security')) { $q['security'] } else { 'tls' }
            $tls = New-TunnelTls $q $u.Host $sec
            if ($tls) { $out['tls'] = $tls }
            $tr = New-TunnelTransport $q (Get-LinkValue $q @('type'))
            if ($tr) { $out['transport'] = $tr }
        }
        'ss' {
            if (Get-LinkValue $q @('plugin')) { throw "ss: плагин $(Get-LinkValue $q @('plugin')) не поддерживается" }
            $out['type'] = 'shadowsocks'
            $out['method'] = $u.Method
            $out['password'] = $u.User
        }
        'hysteria2' {
            if (-not $u.User) { throw 'hysteria2: нет пароля (auth) перед @' }
            $out['password'] = $u.User
            $tls = New-TunnelTls $q $u.Host 'tls'
            $tls.Remove('utls')   # QUIC — без uTLS
            $out['tls'] = $tls
            $obfs = Get-LinkValue $q @('obfs')
            if ($obfs) {
                if ($obfs -ne 'salamander') { throw "hysteria2: obfs=$obfs не поддерживается (есть salamander)" }
                $out['obfs'] = [ordered]@{ type = 'salamander'; password = (Get-LinkValue $q @('obfs-password', 'obfsPassword', 'obfs_password')) }
            }
        }
        'tuic' {
            $i = $u.User.IndexOf(':')
            if ($i -lt 1) { throw 'tuic: нужен uuid:пароль перед @' }
            $out['uuid'] = $u.User.Substring(0, $i)
            $out['password'] = $u.User.Substring($i + 1)
            $cc = Get-LinkValue $q @('congestion_control', 'congestion-control', 'cc')
            if ($cc) { $out['congestion_control'] = $cc }
            $relay = Get-LinkValue $q @('udp_relay_mode', 'udp-relay-mode')
            if ($relay) { $out['udp_relay_mode'] = $relay }
            if (-not $q.ContainsKey('alpn')) { $q['alpn'] = 'h3' }
            $tls = New-TunnelTls $q $u.Host 'tls'
            $tls.Remove('utls')
            if (Test-LinkFlag $q @('disable_sni', 'disable-sni')) { $tls['disable_sni'] = $true }
            $out['tls'] = $tls
        }
    }
    $sec = if ($out['tls'] -and $out['tls']['reality']) { 'reality' } elseif ($out['tls']) { 'tls' } else { '' }
    $tr = if ($out['transport']) { $out['transport']['type'] } else { '' }
    $parts = @($TunnelProtocols[$scheme]) + @(@($tr, $sec) | Where-Object { $_ })
    return [pscustomobject]@{
        Protocol = $scheme; Server = $u.Host; Port = $u.Port; Title = $u.Title
        Kind = ($parts -join ' + '); Outbound = $out
    }
}

# Имя туннеля из названия в ссылке: флаг страны -> код (🇳🇱 -> nl), иначе латиница
# названия, иначе протокол. Занятое — с номером.
function Get-TunnelNameBase([string]$Title, [string]$Protocol) {
    # Флаг — два символа «региональный индикатор» (U+1F1E6..U+1F1FF) подряд.
    $t = [string]$Title
    $points = @()
    for ($i = 0; $i -lt $t.Length; $i++) {
        if ([char]::IsSurrogatePair($t, $i)) { $points += [char]::ConvertToUtf32($t, $i); $i++ } else { $points += [int]$t[$i] }
    }
    for ($i = 0; $i -lt $points.Count - 1; $i++) {
        $a = $points[$i]; $b = $points[$i + 1]
        if ($a -ge 0x1F1E6 -and $a -le 0x1F1FF -and $b -ge 0x1F1E6 -and $b -le 0x1F1FF) {
            return ([string][char](97 + $a - 0x1F1E6) + [string][char](97 + $b - 0x1F1E6))
        }
    }
    $latin = ([string]$Title).ToLowerInvariant() -replace '[^a-z0-9]+', '-'
    $latin = $latin.Trim('-')
    if ($latin.Length -gt 24) { $latin = $latin.Substring(0, 24).Trim('-') }
    if ($latin) { return $latin }
    if ($Protocol) { return $Protocol }
    return 'tunnel'
}

function Get-FreeTunnelName([string]$Base, $Taken) {
    $base = if ($Base -match '^[\w.-]+$') { $Base } else { 'tunnel' }
    if ($Taken -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { if ($Taken -notcontains "$base-$i") { return "$base-$i" } }
}

# ---- файл туннелей -------------------------------------------------------

$script:TunnelsCache = $null
$script:TunnelsKey = ''

function Test-TunnelName([string]$Name) { return $Name -match '^[\w.-]+$' -and $Name.Length -le 40 }

# Туннели из presets\tunnels.json: ошибки файла — в Errors, ошибки ссылки — в Errors туннеля.
function Read-Tunnels {
    $key = $TunnelsFile + '|' + (Get-FileStamp $TunnelsFile)
    if ($script:TunnelsCache -and $script:TunnelsKey -eq $key) { return $script:TunnelsCache }
    $res = [pscustomobject]@{ Path = $TunnelsFile; Exists = $false; Tunnels = [ordered]@{}; Subscriptions = [ordered]@{}; RetiredPorts = @(); Errors = @() }
    if (Test-Path -LiteralPath $TunnelsFile) {
        $res.Exists = $true
        try {
            $doc = Read-TunnelsDocument
            $res.RetiredPorts = @($doc['retiredPorts'] | Where-Object { Test-Number $_ } | ForEach-Object { [int]$_ })
            foreach ($name in $doc['tunnels'].Keys) { $res.Tunnels[$name] = ConvertTo-Tunnel $name $doc['tunnels'][$name] }
            foreach ($name in $doc['subscriptions'].Keys) {
                $s = $doc['subscriptions'][$name]
                if ($s -isnot [System.Collections.IDictionary] -or $s['url'] -isnot [string]) { $res.Errors += "подписка '$name': нужен объект { url }"; continue }
                $res.Subscriptions[$name] = [pscustomobject]@{ Name = $name; Url = $s['url']; Updated = [string]$s['updated'] }
            }
            $ports = @{}
            foreach ($t in $res.Tunnels.Values) {
                if (-not $t.Port) { continue }
                if ($ports.ContainsKey($t.Port)) { $t.Errors += "порт $($t.Port) уже у туннеля '$($ports[$t.Port])'" } else { $ports[$t.Port] = $t.Name }
            }
        } catch { $res.Errors += "$($_.Exception.Message)" }
    }
    $script:TunnelsCache = $res
    $script:TunnelsKey = $key
    return $res
}

function ConvertTo-Tunnel([string]$Name, $Value) {
    $t = [pscustomobject]@{
        Name = $Name; Link = $null; Port = $null; Title = ''; Subscription = $null; Note = $null; Missing = $false; Folder = ''
        Protocol = $null; Server = $null; ServerPort = $null; Kind = ''; Outbound = $null; Errors = @()
    }
    if (-not (Test-TunnelName $Name)) { $t.Errors += "имя '$Name': латиница, цифры, точка, дефис, _ (до 40 знаков)" }
    if ($Value -isnot [System.Collections.IDictionary]) { $t.Errors += 'нужен объект { link, port }'; return $t }
    foreach ($k in $Value.Keys) {
        if ($k -notin 'link', 'port', 'title', 'subscription', 'note', 'missing', 'folder' -and -not $k.StartsWith('_')) { $t.Errors += "неизвестное поле '$k' (есть link, port, title, subscription, note, folder)" }
    }
    $t.Note = $Value['note']; $t.Subscription = $Value['subscription']; $t.Missing = [bool]$Value['missing']
    $t.Folder = ConvertTo-TunnelFolderName ([string]$Value['folder'])
    $port = $Value['port']
    if (-not (Test-Number $port) -or $port -lt 1024 -or $port -gt 65535 -or [math]::Floor($port) -ne $port) { $t.Errors += 'port: целое число 1024..65535 (локальный порт туннеля)' }
    else { $t.Port = [int]$port }
    $link = $Value['link']
    if ($link -isnot [string] -or -not $link.Trim()) { $t.Errors += 'нет link (ссылка vless://, vmess://, trojan://, ss://, hysteria2://, tuic://)'; return $t }
    $t.Link = $link.Trim()
    try {
        $p = ConvertFrom-TunnelLink $t.Link
        $t.Protocol = $p.Protocol; $t.Server = $p.Server; $t.ServerPort = $p.Port; $t.Kind = $p.Kind; $t.Outbound = $p.Outbound
        $t.Title = if ($Value['title']) { [string]$Value['title'] } else { $p.Title }
    } catch { $t.Errors += "$($_.Exception.Message)"; $t.Title = [string]$Value['title'] }
    return $t
}

function Read-TunnelsDocument {
    if (-not (Test-Path -LiteralPath $TunnelsFile)) { return [ordered]@{ tunnels = [ordered]@{}; subscriptions = [ordered]@{} } }
    $doc = Read-ProfileDocument $TunnelsFile
    if ($doc -isnot [System.Collections.IDictionary]) { throw 'presets\tunnels.json: нужен JSON-объект' }
    foreach ($k in 'tunnels', 'subscriptions') {
        if ($null -eq $doc[$k]) { $doc[$k] = [ordered]@{} }
        if ($doc[$k] -isnot [System.Collections.IDictionary]) { throw "presets\tunnels.json: $k должен быть объектом" }
    }
    if ($null -ne $doc['retiredPorts'] -and $doc['retiredPorts'] -isnot [System.Collections.IList]) { throw 'presets\tunnels.json: retiredPorts должен быть списком портов' }
    return $doc
}

# Порт удалённого туннеля — в retiredPorts: новым туннелям он больше не выдаётся.
function Add-TunnelRetiredPort($Doc, $Port) {
    if (-not (Test-Number $Port)) { return }
    $list = @($Doc['retiredPorts'] | Where-Object { Test-Number $_ } | ForEach-Object { [int]$_ })
    if ($list -notcontains [int]$Port) { $list += [int]$Port }
    $Doc['retiredPorts'] = @($list | Sort-Object)
}

# Занятые порты документа: у туннелей и удалённых туннелей.
function Get-TunnelTakenPorts($Doc) {
    return @(@($Doc['tunnels'].Values | ForEach-Object { $_['port'] }) + @($Doc['retiredPorts']) | Where-Object { Test-Number $_ })
}

# Папка туннеля: строка без крайних пробелов и «/», до 60 знаков; пусто — без папки.
function ConvertTo-TunnelFolderName([string]$Text) {
    $f = ([string]$Text).Trim().Trim('/').Trim()
    if ($f.Length -gt 60) { $f = $f.Substring(0, 60).Trim() }
    return $f
}

# Пишется только по действию пользователя; прежний файл — в tunnels.json.bak.
function Write-TunnelsDocument($Doc) {
    [void][IO.Directory]::CreateDirectory((Split-Path $TunnelsFile))
    if (Test-Path -LiteralPath $TunnelsFile) { Copy-Item -LiteralPath $TunnelsFile -Destination "$TunnelsFile.bak" -Force }
    $out = [ordered]@{ tunnels = $Doc['tunnels'] }
    if ($Doc['subscriptions'].Count) { $out['subscriptions'] = $Doc['subscriptions'] }
    $retired = @($Doc['retiredPorts'] | Where-Object { Test-Number $_ } | ForEach-Object { [int]$_ })
    if ($retired.Count) { $out['retiredPorts'] = $retired }
    $tmp = "$TunnelsFile.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-IdentityText $out), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $TunnelsFile -Force
    $script:TunnelsCache = $null
}

function Get-Tunnel([string]$Name) {
    $all = Read-Tunnels
    if ($all.Errors.Count) { throw ('presets\tunnels.json: ' + ($all.Errors -join '; ')) }
    if (-not $all.Tunnels.Contains($Name)) {
        $have = @($all.Tunnels.Keys)
        throw ("туннеля '$Name' нет" + $(if ($have.Count) { " (есть: $($have -join ', '))" } else { ': добавьте ссылку в разделе «Прокси» → «Туннели»' }))
    }
    $t = $all.Tunnels[$Name]
    if ($t.Errors.Count) { throw "туннель '$Name': $($t.Errors -join '; ')" }
    return $t
}

# Локальный порт: следующий за занятыми туннелями и не занятый другой программой.
function Get-FreeTunnelPort($Taken) {
    $busy = @{}
    foreach ($p in @($Taken)) { if ($p) { $busy[[int]$p] = $true } }
    $listening = @{}
    try { foreach ($e in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) { $listening[$e.Port] = $true } } catch {}
    for ($p = $TunnelPortBase; $p -le 65535; $p++) {
        if (-not $busy.ContainsKey($p) -and -not $listening.ContainsKey($p)) { return $p }
    }
    throw 'нет свободного локального порта'
}

# Ссылки из текста: по одной на строку; строка base64 (подписка) раскрывается.
function Get-TunnelLinksFromText([string]$Text) {
    $t = ([string]$Text).Trim().TrimStart([char]0xFEFF)
    if (-not $t) { return @() }
    if ($t -notmatch '://') {
        try { $t = ConvertFrom-Base64Loose $t } catch { throw 'ни одной ссылки: нужны строки вида vless://… (или подписка в base64)' }
    }
    return @($t -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9]+://' })
}

# Добавляет туннели из ссылок. Имя — из названия в ссылке ($Name — для одной ссылки),
# порт — свободный (порты удалённых туннелей не выдаются), $Folder — папка в списке.
# Та же ссылка второй раз не добавляется. Итог: Added, Skipped, Failed.
function Add-Tunnels([string]$Text, [string]$Name, [string]$Subscription, [string]$Folder) {
    $links = @(Get-TunnelLinksFromText $Text)
    if (-not $links.Count) { throw 'ни одной ссылки: нужны строки вида vless://…' }
    if ($Name -and $links.Count -gt 1) { throw 'имя задаётся только для одной ссылки' }
    if ($Name -and -not (Test-TunnelName $Name)) { throw "имя '$Name': латиница, цифры, точка, дефис, _ (до 40 знаков)" }
    $doc = Read-TunnelsDocument
    $res = [pscustomobject]@{ Added = @(); Skipped = @(); Failed = @() }
    $known = @{}
    foreach ($n in $doc['tunnels'].Keys) { $known[[string]$doc['tunnels'][$n]['link']] = $n }
    foreach ($l in $links) {
        if ($known.ContainsKey($l)) { $res.Skipped += [pscustomobject]@{ Name = $known[$l]; Why = 'уже есть' }; continue }
        try { $p = ConvertFrom-TunnelLink $l } catch {
            $res.Failed += [pscustomobject]@{ Link = (Shorten $l 60); Error = $_.Exception.Message }; continue
        }
        if ($Name) {
            if ($doc['tunnels'].Contains($Name)) { throw "туннель '$Name' уже есть" }
            $n = $Name
        } else { $n = Get-FreeTunnelName (Get-TunnelNameBase $p.Title $p.Protocol) @($doc['tunnels'].Keys) }
        $port = Get-FreeTunnelPort (Get-TunnelTakenPorts $doc)
        $v = [ordered]@{ link = $l; port = $port }
        if ($p.Title) { $v['title'] = $p.Title }
        if ($Subscription) { $v['subscription'] = $Subscription }
        $f = ConvertTo-TunnelFolderName $Folder
        if ($f) { $v['folder'] = $f }
        $doc['tunnels'][$n] = $v
        $known[$l] = $n
        $res.Added += [pscustomobject]@{ Name = $n; Port = $port; Title = $p.Title; Kind = $p.Kind; Server = $p.Server }
    }
    if ($res.Added.Count) { Write-TunnelsDocument $doc }
    return $res
}

function Test-LocalHostName([string]$HostName) {
    return $HostName -in '127.0.0.1', 'localhost', '::1', '0.0.0.0'
}

# Локальный порт туннеля -> имя (только исправные и с портом).
function Get-TunnelPortMap {
    $map = @{}
    try { $all = Read-Tunnels } catch { return $map }
    foreach ($t in $all.Tunnels.Values) { if ($t.Port -and -not $map.ContainsKey([int]$t.Port)) { $map[[int]$t.Port] = $t.Name } }
    return $map
}

# Прокси вида socks5://127.0.0.1:<порт туннеля> (без логина) -> имя туннеля или $null.
# Адрес скопирован из карточки туннеля — это тот же туннель, что tunnel:имя.
function Find-TunnelByLocalProxy($Value, $PortMap) {
    if ($null -eq $Value -or (Test-TunnelRefValue $Value)) { return $null }
    if ($Value -is [string] -and $Value.Trim().StartsWith('@')) { return $null }
    if ($Value -is [System.Collections.IDictionary] -and ($Value.Contains('account') -or $Value.Contains('tunnel'))) { return $null }
    try { $spec = ConvertTo-ProxySpec $Value } catch { return $null }
    if (-not $spec -or $spec.Username -or -not (Test-LocalHostName $spec.Host)) { return $null }
    if (-not $PortMap) { $PortMap = Get-TunnelPortMap }
    if ($PortMap.ContainsKey([int]$spec.Port)) { return $PortMap[[int]$spec.Port] }
    return $null
}

# Порт удалённого туннеля в прокси личности: socks5://127.0.0.1:<порт> -> порт или $null.
function Find-RetiredTunnelPort($Value) {
    if ($null -eq $Value -or (Test-TunnelRefValue $Value)) { return $null }
    if ($Value -is [string] -and $Value.Trim().StartsWith('@')) { return $null }
    if ($Value -is [System.Collections.IDictionary] -and $Value.Contains('account')) { return $null }
    try { $spec = ConvertTo-ProxySpec $Value } catch { return $null }
    if (-not $spec -or -not (Test-LocalHostName $spec.Host)) { return $null }
    try { $all = Read-Tunnels } catch { return $null }
    if (@($all.RetiredPorts) -contains [int]$spec.Port -and -not @($all.Tunnels.Values | Where-Object { $_.Port -eq $spec.Port }).Count) { return [int]$spec.Port }
    return $null
}

# Туннель прокси личности: по имени (tunnel:имя) или по локальному порту.
function Get-DocTunnelName($Doc, $PortMap) {
    $p = $Doc['proxy']
    if (Test-TunnelRefValue $p) { try { return Get-TunnelRefName $p } catch { return $null } }
    return Find-TunnelByLocalProxy $p $PortMap
}

# Личности, которые ссылаются на туннель (по имени или по его локальному порту).
function Get-TunnelUsers([string]$Name) {
    $users = @()
    $ports = Get-TunnelPortMap
    foreach ($n in @(Get-ProfileNames)) {
        try { $doc = Read-ProfileDocument (Get-IdentityPath $n) } catch { continue }
        if ((Get-DocTunnelName $doc $ports) -eq $Name) { $users += $n }
    }
    return $users
}

# Все туннели сразу: имя туннеля -> личности (один проход по файлам личностей).
function Get-TunnelUsersMap {
    $map = @{}
    $ports = Get-TunnelPortMap
    foreach ($n in @(Get-ProfileNames)) {
        try { $doc = Read-ProfileDocument (Get-IdentityPath $n) } catch { continue }
        $t = Get-DocTunnelName $doc $ports
        if (-not $t) { continue }
        if (-not $map.ContainsKey($t)) { $map[$t] = @() }
        $map[$t] += $n
    }
    return $map
}

# Удаление: порт туннеля уходит в retiredPorts (не выдаётся другим), остальные туннели
# сохраняют свои порты.
function Remove-Tunnel([string]$Name) {
    $users = @(Get-TunnelUsers $Name)
    if ($users.Count) { throw "туннель '$Name' используют личности: $(Format-IdentityNameList $users). Сначала смените им прокси" }
    $doc = Read-TunnelsDocument
    if (-not $doc['tunnels'].Contains($Name)) { throw "туннеля '$Name' нет" }
    Add-TunnelRetiredPort $doc $doc['tunnels'][$Name]['port']
    $doc['tunnels'].Remove($Name)
    Write-TunnelsDocument $doc
}

# Папка туннелей: пусто — убрать из папки. Итог — сколько туннелей перенесено.
function Set-TunnelFolder([string[]]$Names, [string]$Folder) {
    $doc = Read-TunnelsDocument
    $f = ConvertTo-TunnelFolderName $Folder
    $n = 0
    foreach ($name in @($Names)) {
        if (-not $doc['tunnels'].Contains($name)) { throw "туннеля '$name' нет" }
        $v = $doc['tunnels'][$name]
        if ($f) { $v['folder'] = $f } elseif ($v.Contains('folder')) { $v.Remove('folder') } else { continue }
        $n++
    }
    if ($n) { Write-TunnelsDocument $doc }
    return $n
}

# Переименование папки туннелей (в том числе слияние с существующей).
function Rename-TunnelFolder([string]$Folder, [string]$NewName) {
    $old = ConvertTo-TunnelFolderName $Folder
    $new = ConvertTo-TunnelFolderName $NewName
    if (-not $new) { throw 'введите имя папки' }
    $doc = Read-TunnelsDocument
    $n = 0
    foreach ($v in $doc['tunnels'].Values) { if ((ConvertTo-TunnelFolderName ([string]$v['folder'])) -ceq $old) { $v['folder'] = $new; $n++ } }
    if ($n) { Write-TunnelsDocument $doc }
    return $n
}

# Папки туннелей по порядку появления: имя -> список туннелей; '' — без папки.
function Get-TunnelFolders($All) {
    if (-not $All) { $All = Read-Tunnels }
    $map = [ordered]@{}
    foreach ($t in $All.Tunnels.Values) {
        $k = [string]$t.Folder
        if (-not $map.Contains($k)) { $map[$k] = New-Object System.Collections.ArrayList }
        [void]$map[$k].Add($t)
    }
    return $map
}

# Переименование: личности, которые ссылаются на туннель, переписываются на новое имя.
function Rename-Tunnel([string]$Name, [string]$NewName) {
    if (-not (Test-TunnelName $NewName)) { throw "имя '$NewName': латиница, цифры, точка, дефис, _ (до 40 знаков)" }
    $doc = Read-TunnelsDocument
    if (-not $doc['tunnels'].Contains($Name)) { throw "туннеля '$Name' нет" }
    if ($Name -ceq $NewName) { return }
    if ($doc['tunnels'].Contains($NewName) -and $Name -ne $NewName) { throw "туннель '$NewName' уже есть" }
    $users = @(Get-TunnelUsers $Name)
    $new = [ordered]@{}
    foreach ($k in $doc['tunnels'].Keys) { if ($k -ceq $Name) { $new[$NewName] = $doc['tunnels'][$k] } else { $new[$k] = $doc['tunnels'][$k] } }
    $doc['tunnels'] = $new
    Write-TunnelsDocument $doc
    foreach ($u in $users) {
        $path = Get-IdentityPath $u
        $idoc = Read-ProfileDocument $path
        # Личность с адресом 127.0.0.1:порт остаётся как есть: порт при переименовании не меняется.
        if (-not (Test-TunnelRefValue $idoc['proxy'])) { continue }
        $idoc['proxy'] = [ordered]@{ tunnel = $NewName }
        [void](Save-IdentityText $u (ConvertTo-IdentityText $idoc))
    }
    return $users
}

# ---- подписка ------------------------------------------------------------

# Загрузка подписки напрямую (не через туннель): текст ответа.
function Get-TunnelSubscriptionText([string]$Url) {
    if ($Url -notmatch '^https?://') { throw 'адрес подписки: нужен http:// или https://' }
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    $tmp = Join-Path $env:LOCALAPPDATA ('Camoufox\tmp\sub-' + [guid]::NewGuid().ToString('N') + '.txt')
    [void][IO.Directory]::CreateDirectory((Split-Path $tmp))
    try {
        $err = & $curl -L --fail -s -S --max-time 30 -A $TunnelSubscriptionAgent -o $tmp $Url 2>&1
        if ($LASTEXITCODE -ne 0) { throw "подписка не загружена (curl $LASTEXITCODE): $(@($err)[-1])" }
        return [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Добавляет подписку или обновляет её туннели. Туннель с тем же названием сохраняет имя и
# порт (личности на нём остаются), новые добавляются, пропавшие удаляются, а если их
# используют личности — остаются с пометкой missing. Итог: Added, Updated, Removed, Kept, Failed.
function Update-TunnelSubscription([string]$Name, [string]$Url, [string]$Text) {
    if (-not (Test-TunnelName $Name)) { throw "имя подписки '$Name': латиница, цифры, точка, дефис, _" }
    $doc = Read-TunnelsDocument
    if (-not $Url) {
        if (-not $doc['subscriptions'].Contains($Name)) { throw "подписки '$Name' нет: укажите её адрес" }
        $Url = [string]$doc['subscriptions'][$Name]['url']
    }
    if ($null -eq $Text -or $Text -eq '') { $Text = Get-TunnelSubscriptionText $Url }
    $links = @(Get-TunnelLinksFromText $Text)
    if (-not $links.Count) { throw 'в ответе подписки нет ссылок (ожидался список vless://… или он же в base64)' }
    $res = [pscustomobject]@{ Added = @(); Updated = @(); Removed = @(); Kept = @(); Failed = @() }
    $mine = [ordered]@{}
    foreach ($n in $doc['tunnels'].Keys) { if ($doc['tunnels'][$n]['subscription'] -eq $Name) { $mine[$n] = $doc['tunnels'][$n] } }
    # Новые туннели подписки — в ту же папку, что и прежние (первая найденная), иначе в папку с именем подписки.
    $folder = @($mine.Values | ForEach-Object { ConvertTo-TunnelFolderName ([string]$_['folder']) } | Where-Object { $_ }) | Select-Object -First 1
    if (-not $folder -and -not $mine.Count) { $folder = $Name }
    $seen = @{}
    foreach ($l in $links) {
        try { $p = ConvertFrom-TunnelLink $l } catch { $res.Failed += [pscustomobject]@{ Link = (Shorten $l 60); Error = $_.Exception.Message }; continue }
        # Свой туннель подписки: та же ссылка, иначе то же название.
        $match = $null
        foreach ($n in $mine.Keys) { if (-not $seen.ContainsKey($n) -and $mine[$n]['link'] -eq $l) { $match = $n; break } }
        if (-not $match -and $p.Title) { foreach ($n in $mine.Keys) { if (-not $seen.ContainsKey($n) -and $mine[$n]['title'] -eq $p.Title) { $match = $n; break } } }
        if ($match) {
            $seen[$match] = $true
            $v = $doc['tunnels'][$match]
            if ($v['link'] -ne $l -or $v['missing']) { $v['link'] = $l; $v.Remove('missing'); $res.Updated += $match }
            continue
        }
        $n = Get-FreeTunnelName (Get-TunnelNameBase $p.Title $p.Protocol) @($doc['tunnels'].Keys)
        $port = Get-FreeTunnelPort (Get-TunnelTakenPorts $doc)
        $v = [ordered]@{ link = $l; port = $port }
        if ($p.Title) { $v['title'] = $p.Title }
        $v['subscription'] = $Name
        if ($folder) { $v['folder'] = $folder }
        $doc['tunnels'][$n] = $v
        $seen[$n] = $true
        $res.Added += [pscustomobject]@{ Name = $n; Port = $port; Title = $p.Title; Kind = $p.Kind; Server = $p.Server }
    }
    foreach ($n in @($mine.Keys)) {
        if ($seen.ContainsKey($n)) { continue }
        if (@(Get-TunnelUsers $n).Count) { $doc['tunnels'][$n]['missing'] = $true; $res.Kept += $n }
        else { Add-TunnelRetiredPort $doc $doc['tunnels'][$n]['port']; $doc['tunnels'].Remove($n); $res.Removed += $n }
    }
    $doc['subscriptions'][$Name] = [ordered]@{ url = $Url; updated = (Get-Date).ToString('yyyy-MM-dd HH:mm') }
    Write-TunnelsDocument $doc
    return $res
}

function Remove-TunnelSubscription([string]$Name) {
    $doc = Read-TunnelsDocument
    if (-not $doc['subscriptions'].Contains($Name)) { throw "подписки '$Name' нет" }
    $used = @()
    foreach ($n in @($doc['tunnels'].Keys)) {
        if ($doc['tunnels'][$n]['subscription'] -ne $Name) { continue }
        if (@(Get-TunnelUsers $n).Count) { $doc['tunnels'][$n].Remove('subscription'); $used += $n }
        else { Add-TunnelRetiredPort $doc $doc['tunnels'][$n]['port']; $doc['tunnels'].Remove($n) }
    }
    $doc['subscriptions'].Remove($Name)
    Write-TunnelsDocument $doc
    return $used
}

# ---- прокси личности через туннель ----------------------------------------

function Test-TunnelRefValue($Value) {
    return ($Value -is [System.Collections.IDictionary] -and $Value.Contains('tunnel')) -or
        ($Value -is [string] -and $Value.Trim() -match '^tunnel:')
}

# 'tunnel:nl' или { "tunnel": "nl" } -> имя туннеля.
function Get-TunnelRefName($Value) {
    if ($Value -is [string]) {
        if ($Value.Trim() -notmatch '^tunnel:\s*(.*)$') { throw 'туннель: tunnel:имя' }
        $n = $Matches[1].Trim()
    } else {
        foreach ($k in $Value.Keys) { if ($k -ne 'tunnel') { throw "proxy: неизвестное поле '$k' рядом с tunnel" } }
        $n = $Value['tunnel']
    }
    if ($n -isnot [string] -or -not (Test-TunnelName $n)) { throw 'proxy.tunnel: имя туннеля из presets\tunnels.json' }
    return $n
}

# Прокси (как ConvertTo-ProxySpec) туннеля: socks5 на 127.0.0.1:порт, в Tunnel — имя.
function Get-TunnelProxySpec([string]$Name) {
    $t = Get-Tunnel $Name
    return [pscustomobject]@{
        Type = 'socks'; Scheme = 'socks5'; Host = $TunnelHost; Port = $t.Port; Username = $null; Password = $null
        Display = "tunnel:$Name"; Tunnel = $Name
    }
}

# ---- ядро sing-box ---------------------------------------------------------

function Test-SingBoxInstalled { return [bool](Test-Path -LiteralPath $SingBoxExe -PathType Leaf) }

# Конфиг sing-box: на каждый туннель вход mixed (socks5 и http) на 127.0.0.1:порт и
# выход к своему серверу, правило маршрута связывает их. Других выходов нет: соединение
# мимо правил не уходит напрямую. DNS нужен только для адреса сервера VPN; имена
# сайтов браузер передаёт через socks5 (remote DNS), и их разрешает сервер VPN.
# $Hosts — адреса серверов, разрешённые Windows (Resolve-TunnelServerHosts): они идут
# в DNS-сервер hosts. Собственный DNS sing-box (local) на части машин не отвечает
# (замечено в VM за AdGuard VPN), поэтому он только запасной.
function New-SingBoxConfig($Tunnels, [string]$LogPath, $Hosts) {
    $inbounds = @(); $outbounds = @(); $rules = @()
    $predefined = [ordered]@{}
    foreach ($t in @($Tunnels)) {
        $inbounds += [ordered]@{ type = 'mixed'; tag = "in-$($t.Name)"; listen = $TunnelHost; listen_port = [int]$t.Port }
        $o = [ordered]@{ type = $t.Outbound['type']; tag = "out-$($t.Name)" }
        foreach ($k in $t.Outbound.Keys) { if ($k -ne 'type') { $o[$k] = $t.Outbound[$k] } }
        $server = [string]$o['server']
        if (-not (Test-IpAddressText $server)) {
            $ips = if ($Hosts -and $Hosts.Contains($server)) { @($Hosts[$server]) } else { @() }
            if ($ips.Count) { $predefined[$server] = $ips; $o['domain_resolver'] = 'hosts' } else { $o['domain_resolver'] = 'local' }
        }
        $outbounds += $o
        $rules += [ordered]@{ inbound = @("in-$($t.Name)"); outbound = "out-$($t.Name)" }
    }
    $log = [ordered]@{ level = 'warn'; timestamp = $true }
    if ($LogPath) { $log['output'] = $LogPath }
    $servers = @([ordered]@{ type = 'local'; tag = 'local' })
    if ($predefined.Count) { $servers += [ordered]@{ type = 'hosts'; tag = 'hosts'; predefined = $predefined } }
    return [ordered]@{
        log = $log
        dns = [ordered]@{ servers = $servers }
        inbounds = $inbounds
        outbounds = $outbounds
        route = [ordered]@{ rules = $rules; default_domain_resolver = 'local' }
    }
}

# Имена серверов туннелей -> IP через DNS Windows (IPv4, без него — IPv6).
# Не разрешилось — имени нет в ответе (sing-box попробует сам).
function Resolve-TunnelServerHosts($Tunnels) {
    $map = [ordered]@{}
    foreach ($t in @($Tunnels)) {
        $h = [string]$t.Outbound['server']
        if (-not $h -or (Test-IpAddressText $h) -or $map.Contains($h)) { continue }
        try {
            $all = @([Net.Dns]::GetHostAddresses($h))
            $v4 = @($all | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString })
            $pick = if ($v4.Count) { $v4 } else { @($all | ForEach-Object { $_.IPAddressToString }) }
            if ($pick.Count) { $map[$h] = @($pick | Sort-Object) }
        } catch {}
    }
    return $map
}

function Get-TunnelCoreStatePath { Join-Path $TunnelStateDir 'state.json' }

# Состояние ядра: Running, Pid, Hash (конфига, с которым запущено), Started.
function Get-TunnelCoreState {
    $st = [pscustomobject]@{ Installed = (Test-SingBoxInstalled); Running = $false; Pid = $null; Hash = $null; Started = $null; Ports = @() }
    $file = Get-TunnelCoreStatePath
    if (-not (Test-Path -LiteralPath $file)) { return $st }
    try { $j = ConvertFrom-Json ([IO.File]::ReadAllText($file)) } catch { return $st }
    $p = $null
    try { $p = Get-Process -Id ([int]$j.pid) -ErrorAction Stop } catch {}
    if ($p) {
        $path = $null
        try { $path = $p.Path } catch {}
        if ($path -and [IO.Path]::GetFullPath($path) -eq [IO.Path]::GetFullPath($SingBoxExe)) {
            $st.Running = $true; $st.Pid = $p.Id; $st.Hash = [string]$j.hash; $st.Started = [string]$j.started; $st.Ports = @($j.ports)
        }
    }
    return $st
}

function Get-TextSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

# Последние строки журнала ядра без цветовых кодов.
function Get-SingBoxLogTail([int]$Lines = 5, [string]$Path) {
    if (-not $Path) { $Path = Join-Path $TunnelStateDir 'sing-box.log' }
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try { $text = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return @() }
    $all = @($text -split "`r?`n" | ForEach-Object { $_ -replace '\x1b\[[0-9;]*m', '' } | Where-Object { $_.Trim() })
    return @($all | Select-Object -Last $Lines)
}

# sing-box check: ошибка конфига понятным текстом до запуска.
function Test-SingBoxConfig([string]$ConfigPath) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $SingBoxExe
    $psi.Arguments = 'check -c "{0}"' -f $ConfigPath
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $out = $p.StandardOutput.ReadToEnd()
    if (-not $p.WaitForExit(30000)) { try { $p.Kill() } catch {}; throw 'sing-box check не ответил за 30 с' }
    $text = (($errTask.Result + "`n" + $out) -replace '\x1b\[[0-9;]*m', '').Trim()
    if ($p.ExitCode -ne 0) {
        $line = @($text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
        throw "конфиг туннелей не принят sing-box: $(if ($line) { $line[0] } else { "код $($p.ExitCode)" })"
    }
}

function Test-LocalPortOpen([int]$Port, [int]$TimeoutMs = 300) {
    $c = New-Object Net.Sockets.TcpClient
    try {
        $task = $c.ConnectAsync($TunnelHost, $Port)
        return ($task.Wait($TimeoutMs) -and $c.Connected)
    } catch { return $false } finally { $c.Close() }
}

# Один запуск ядра за раз на машине: окно и его фоновые задачи могут позвать одновременно.
function Invoke-WithTunnelCoreLock([scriptblock]$Body) {
    $m = New-Object Threading.Mutex($false, 'Local\CamoufoxTunnelCore')
    $own = $false
    try {
        try { $own = $m.WaitOne(60000) } catch [Threading.AbandonedMutexException] { $own = $true }
        if (-not $own) { throw 'ядро туннелей занято другим процессом лаунчера больше минуты' }
        return (& $Body)
    } finally { if ($own) { $m.ReleaseMutex() }; $m.Dispose() }
}

function Stop-TunnelCoreProcess($State) {
    if (-not $State.Running) { return }
    try { Stop-Process -Id $State.Pid -Force -ErrorAction Stop } catch {}
    for ($i = 0; $i -lt 50; $i++) {
        try { $null = Get-Process -Id $State.Pid -ErrorAction Stop; Start-Sleep -Milliseconds 100 } catch { break }
    }
}

# Ядро работает с текущим списком туннелей: запущено — ничего не делает; список
# изменился — перезапуск (соединения открытых браузеров обрываются, браузер
# переподключается сам). Туннели с ошибками в конфиг не входят. Итог: Started, Restarted, State.
function Start-TunnelCore([switch]$Force) {
    if (-not (Test-SingBoxInstalled)) { throw 'ядро туннелей sing-box не установлено: install-runtime.cmd -SingBox или «Установить sing-box» в окне туннелей' }
    $all = Read-Tunnels
    if ($all.Errors.Count) { throw ('presets\tunnels.json: ' + ($all.Errors -join '; ')) }
    $good = @($all.Tunnels.Values | Where-Object { -not $_.Errors.Count })
    if (-not $good.Count) { throw 'нет исправных туннелей: добавьте ссылку в разделе «Прокси» → «Туннели»' }
    return Invoke-WithTunnelCoreLock {
        [void][IO.Directory]::CreateDirectory($TunnelStateDir)
        $logPath = Join-Path $TunnelStateDir 'sing-box.log'
        # Хеш — по конфигу без адресов серверов: у имени с несколькими адресами ответ DNS
        # меняется, а ядро из-за этого перезапускаться не должно.
        $hash = Get-TextSha256 ((ConvertTo-Json (New-SingBoxConfig $good $logPath) -Depth 20) + '|' + $SingBoxExe)
        $state = Get-TunnelCoreState
        $ports = @($good | ForEach-Object { [int]$_.Port })
        if ($state.Running -and $state.Hash -eq $hash -and -not $Force) {
            return [pscustomobject]@{ Started = $false; Restarted = $false; State = $state }
        }
        $json = ConvertTo-Json (New-SingBoxConfig $good $logPath (Resolve-TunnelServerHosts $good)) -Depth 20
        $configPath = Join-Path $TunnelStateDir 'config.json'
        $tmp = "$configPath.new"
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        try { Test-SingBoxConfig $tmp } catch { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw }
        $restarted = $state.Running
        Stop-TunnelCoreProcess $state
        # Порт занят чужой программой — sing-box упал бы с непонятной ошибкой.
        $busy = @()
        try {
            $listening = @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object { $_.Port })
            $busy = @($good | Where-Object { $listening -contains $_.Port } | ForEach-Object { "$($_.Port) ($($_.Name))" })
        } catch {}
        if ($busy.Count) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw "локальные порты заняты другой программой: $($busy -join ', '). Удалите туннель и добавьте заново (получит свободный порт) или закройте программу" }
        Move-Item -LiteralPath $tmp -Destination $configPath -Force
        if (Test-Path -LiteralPath $logPath) { Move-Item -LiteralPath $logPath -Destination "$logPath.old" -Force -ErrorAction SilentlyContinue }
        # Start-Process (ShellExecute): ядро не наследует дескрипторы вывода фоновой задачи
        # окна и работает дальше после её завершения.
        $p = Start-Process -FilePath $SingBoxExe -ArgumentList @('run', '-c', "`"$configPath`"", '-D', "`"$TunnelStateDir`"") -WorkingDirectory $TunnelStateDir -WindowStyle Hidden -PassThru
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ready = $false
        while ($sw.ElapsedMilliseconds -lt 8000) {
            if ($p.HasExited) { break }
            if (@($ports | Where-Object { -not (Test-LocalPortOpen $_) }).Count -eq 0) { $ready = $true; break }
            Start-Sleep -Milliseconds 200
        }
        if (-not $ready) {
            if (-not $p.HasExited) { try { $p.Kill() } catch {} }
            $tail = @(Get-SingBoxLogTail 3 $logPath)
            throw ("ядро туннелей не запустилось" + $(if ($p.HasExited) { " (код $($p.ExitCode))" } else { ': порты не открылись за 8 с' }) + $(if ($tail.Count) { ': ' + ($tail -join ' | ') } else { '' }))
        }
        $st = [ordered]@{ pid = $p.Id; hash = $hash; started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); ports = $ports }
        [IO.File]::WriteAllText((Get-TunnelCoreStatePath), (ConvertTo-Json $st -Compress), (New-Object Text.UTF8Encoding($false)))
        return [pscustomobject]@{ Started = $true; Restarted = $restarted; State = (Get-TunnelCoreState) }
    }
}

function Stop-TunnelCore {
    return Invoke-WithTunnelCoreLock {
        $state = Get-TunnelCoreState
        Stop-TunnelCoreProcess $state
        Remove-Item -LiteralPath (Get-TunnelCoreStatePath) -Force -ErrorAction SilentlyContinue
        return $state.Running
    }
}

# Перед подключением через прокси туннеля: ядро запущено с текущим списком.
# В пределах процесса — не чаще раза в 5 с (проверка IP идёт несколькими curl подряд).
$script:TunnelCoreCheckedAt = [datetime]::MinValue
function Confirm-TunnelReady($Proxy) {
    if (-not $Proxy -or -not $Proxy.PSObject.Properties['Tunnel'] -or -not $Proxy.Tunnel) { return }
    if (((Get-Date) - $script:TunnelCoreCheckedAt).TotalSeconds -lt 5 -and (Test-LocalPortOpen $Proxy.Port)) { return }
    [void](Start-TunnelCore)
    $script:TunnelCoreCheckedAt = Get-Date
}

# Проверка туннеля: ядро, адрес выхода, страна, ASN, дата-центр (ip-api).
function Test-TunnelLive([string]$Name) {
    try {
        $spec = Get-TunnelProxySpec $Name
        Confirm-TunnelReady $spec
    } catch { return [pscustomobject]@{ Name = $Name; Ok = $false; Error = $_.Exception.Message } }
    $options = (Read-ProxyAccounts).Options
    try { $exit = Get-ProxyExitIp $spec ([int]$options['timeoutSec']) }
    catch {
        $tail = @(Get-SingBoxLogTail 2)
        [void](Add-IpLogEntry '' 'tunnel' $Name $null $false $_.Exception.Message 'tunnel')
        return [pscustomobject]@{ Name = $Name; Ok = $false; Error = ($_.Exception.Message + $(if ($tail.Count) { ' · журнал sing-box: ' + ($tail -join ' | ') } else { '' })) }
    }
    $info = Get-ProxyIpInfo $spec $exit.Ip $options
    # База адресов (журнал IP): этот же выход у других туннелей и личностей — до записи своей строки.
    # Личности этого туннеля выходят через него же: их записи — свои.
    $own = @(Get-TunnelUsers $Name)
    $seen = @(Find-IpUses $exit.Ip '' $Name | Where-Object { -not ($_.Kind -eq 'identity' -and $own -contains $_.Subject) })
    # Журнал IP: какой адрес выхода был у туннеля в этот день.
    [void](Add-IpLogEntry '' 'tunnel' $Name $info $true '' 'tunnel')
    return [pscustomobject]@{ Name = $Name; Ok = $true; Ip = $exit.Ip; Ms = $exit.Ms; Info = $info; Text = (Format-ProxyIpInfo $info)
        Seen = $seen; SeenText = (Format-IpUses $exit.Ip $seen) }
}
