#Requires -Version 5.1
<#
    Тесты туннелей (launcher\tunnels.ps1) на Pester 3.4: разбор ссылок vless, vmess,
    trojan, ss, hysteria2, tuic в исходящие соединения sing-box, имена и порты, файл
    туннелей и подписка, личность на туннеле, конфиг ядра. Сеть и запуск ядра не
    нужны; если sing-box установлен (runtime\sing-box), конфиг проверяет sing-box check.
    Файлы — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine
$HasEngine = [bool]($ExePath -and (Test-Path -LiteralPath $ExePath -PathType Leaf))
$HasSingBox = Test-SingBoxInstalled

$Uuid = 'b831381d-6324-4d53-ad4f-8cda48b30811'
$Pbk = 'SbVKOEMjK0sIlbwg4akyBg5mL5KZwwB-ed4eEE7YnRc'

function ConvertTo-TestBase64([string]$Text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }

function New-TestIdentity([string]$Dir, [string]$Name, $Proxy) {
    [void][IO.Directory]::CreateDirectory($Dir)
    $doc = [ordered]@{}
    if ($null -ne $Proxy) { $doc['proxy'] = $Proxy }
    $doc['config'] = [ordered]@{ timezone = 'Europe/Amsterdam'; 'webrtc:ipv4' = '5.6.7.8' }
    [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
}

Describe 'Разбор ссылок туннелей' {
    It 'vless + REALITY + vision: uTLS, ключ, short id, SNI' {
        $p = ConvertFrom-TunnelLink "vless://$Uuid@nl.example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=firefox&pbk=$Pbk&sid=6ba85179&type=tcp#%F0%9F%87%B3%F0%9F%87%B1%20Netherlands"
        $o = $p.Outbound
        $o['type'] | Should Be 'vless'
        $o['server'] | Should Be 'nl.example.com'
        $o['server_port'] | Should Be 443
        $o['uuid'] | Should Be $Uuid
        $o['flow'] | Should Be 'xtls-rprx-vision'
        $o['tls']['server_name'] | Should Be 'www.microsoft.com'
        $o['tls']['utls']['fingerprint'] | Should Be 'firefox'
        $o['tls']['reality']['public_key'] | Should Be $Pbk
        $o['tls']['reality']['short_id'] | Should Be '6ba85179'
        $o.Contains('transport') | Should Be $false
        $p.Kind | Should Be 'VLESS + reality'
        $p.Title | Should Match 'Netherlands$'
    }
    It 'REALITY без fp — uTLS как Chrome; без pbk — ошибка' {
        (ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?security=reality&pbk=$Pbk&sni=a.com").Outbound['tls']['utls']['fingerprint'] | Should Be 'chrome'
        { ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?security=reality&sni=a.com" } | Should Throw 'без pbk'
    }
    It 'vless + ws: ранние данные из ?ed=2048 в заголовке, Host; SNI по умолчанию — сервер' {
        $o = (ConvertFrom-TunnelLink "vless://$Uuid@cdn.example.com:443?security=tls&type=ws&path=%2Fws%3Fed%3D2048&host=front.example.com#WS").Outbound
        $o['transport']['type'] | Should Be 'ws'
        $o['transport']['path'] | Should Be '/ws'
        $o['transport']['max_early_data'] | Should Be 2048
        $o['transport']['early_data_header_name'] | Should Be 'Sec-WebSocket-Protocol'
        $o['transport']['headers']['Host'] | Should Be 'front.example.com'
        $o['tls']['server_name'] | Should Be 'cdn.example.com'
    }
    It 'vless + grpc и h2 (несколько host), alpn и allowInsecure' {
        $g = (ConvertFrom-TunnelLink "vless://$Uuid@1.2.3.4:443?security=tls&type=grpc&serviceName=svc&alpn=h2,http/1.1&allowInsecure=1").Outbound
        $g['transport']['service_name'] | Should Be 'svc'
        @($g['tls']['alpn']).Count | Should Be 2
        $g['tls']['insecure'] | Should Be $true
        $g['tls'].Contains('server_name') | Should Be $false   # сервер — IP, SNI не задан
        $h = (ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?security=tls&type=h2&host=a.com,b.com&path=%2Fh").Outbound
        $h['transport']['type'] | Should Be 'http'
        @($h['transport']['host']) -join ',' | Should Be 'a.com,b.com'
    }
    It 'vmess в base64 (формат v2rayN): шифр, alterId, транспорт, название' {
        $j = ConvertTo-Json ([ordered]@{ v = '2'; ps = 'VM test'; add = 'vm.example.com'; port = '8443'; id = $Uuid; aid = '0'; scy = 'aes-128-gcm'; net = 'grpc'; type = 'none'; host = ''; path = 'gsvc'; tls = 'tls'; sni = 'sni.example.com' }) -Compress
        $p = ConvertFrom-TunnelLink ('vmess://' + (ConvertTo-TestBase64 $j))
        $p.Outbound['type'] | Should Be 'vmess'
        $p.Outbound['server_port'] | Should Be 8443
        $p.Outbound['security'] | Should Be 'aes-128-gcm'
        $p.Outbound['transport']['service_name'] | Should Be 'gsvc'
        $p.Outbound['tls']['server_name'] | Should Be 'sni.example.com'
        $p.Title | Should Be 'VM test'
    }
    It 'trojan: без security= — TLS; security=none — без TLS' {
        $t = (ConvertFrom-TunnelLink 'trojan://p%40ss@tr.example.com:443#T').Outbound
        $t['password'] | Should Be 'p@ss'
        $t['tls']['enabled'] | Should Be $true
        $t['tls']['server_name'] | Should Be 'tr.example.com'
        (ConvertFrom-TunnelLink 'trojan://pass@tr.example.com:443?security=none').Outbound.Contains('tls') | Should Be $false
    }
    It 'shadowsocks: SIP002 в base64, открытый вид и старый вид целиком в base64' {
        $a = (ConvertFrom-TunnelLink ('ss://' + (ConvertTo-TestBase64 'aes-128-gcm:secret') + '@ss.example.com:8388#A')).Outbound
        $a['type'] | Should Be 'shadowsocks'
        $a['method'] | Should Be 'aes-128-gcm'
        $a['password'] | Should Be 'secret'
        $b = (ConvertFrom-TunnelLink 'ss://chacha20-ietf-poly1305:pw@1.2.3.4:443').Outbound
        $b['method'] | Should Be 'chacha20-ietf-poly1305'
        $c = ConvertFrom-TunnelLink ('ss://' + (ConvertTo-TestBase64 'aes-256-gcm:pw2@old.example.com:1234') + '#Old')
        $c.Outbound['server'] | Should Be 'old.example.com'
        $c.Outbound['server_port'] | Should Be 1234
        $c.Outbound['password'] | Should Be 'pw2'
        $c.Title | Should Be 'Old'
    }
    It 'hysteria2 (и hy2) с obfs salamander; tuic с uuid:паролем и alpn h3' {
        $h = (ConvertFrom-TunnelLink 'hy2://auth@hy.example.com:8443?sni=s.example.com&insecure=1&obfs=salamander&obfs-password=ob').Outbound
        $h['type'] | Should Be 'hysteria2'
        $h['password'] | Should Be 'auth'
        $h['obfs']['password'] | Should Be 'ob'
        $h['tls']['insecure'] | Should Be $true
        $h['tls'].Contains('utls') | Should Be $false
        $t = (ConvertFrom-TunnelLink "tuic://${Uuid}:tp@tu.example.com:443?congestion_control=bbr").Outbound
        $t['uuid'] | Should Be $Uuid
        $t['password'] | Should Be 'tp'
        $t['congestion_control'] | Should Be 'bbr'
        @($t['tls']['alpn']) -join ',' | Should Be 'h3'
    }
    It 'то, чего sing-box не умеет, — понятная ошибка' {
        { ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?type=xhttp&security=tls" } | Should Throw 'XHTTP'
        { ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?encryption=mlkem768x25519plus" } | Should Throw 'encryption'
        { ConvertFrom-TunnelLink "vless://$Uuid@h.example.com:443?type=tcp&headerType=http" } | Should Throw 'headerType'
        { ConvertFrom-TunnelLink ('ss://' + (ConvertTo-TestBase64 'aes-128-gcm:x') + '@h.example.com:1?plugin=obfs-local') } | Should Throw 'плагин'
        { ConvertFrom-TunnelLink 'socks5://h.example.com:1080' } | Should Throw 'уже прокси'
        { ConvertFrom-TunnelLink 'wireguard://k@h.example.com:51820' } | Should Throw 'не поддерживается'
        { ConvertFrom-TunnelLink 'vless://broken' } | Should Throw 'не разобрана'
    }
}

Describe 'Имя туннеля' {
    It 'флаг страны -> код, иначе латиница названия, иначе протокол; занятое — с номером' {
        Get-TunnelNameBase ([char]::ConvertFromUtf32(0x1F1E9) + [char]::ConvertFromUtf32(0x1F1EA) + ' Германия') 'vless' | Should Be 'de'
        Get-TunnelNameBase 'Amsterdam #2 (fast)' 'vless' | Should Be 'amsterdam-2-fast'
        Get-TunnelNameBase 'Нидерланды' 'trojan' | Should Be 'trojan'
        Get-FreeTunnelName 'nl' @('nl', 'nl-2') | Should Be 'nl-3'
    }
}

Describe 'Файл туннелей и подписка' {
    It 'Add-Tunnels: имя из названия, порты по порядку, повтор пропускается, ошибочная ссылка не мешает остальным' {
        $TunnelsFile = Join-Path $TestDrive 't1\tunnels.json'
        $text = @(
            "vless://$Uuid@nl.example.com:443?security=tls#%F0%9F%87%B3%F0%9F%87%B1%20NL"
            "vless://$Uuid@nl2.example.com:443?security=tls#%F0%9F%87%B3%F0%9F%87%B1%20NL%202"
            "vless://$Uuid@x.example.com:443?type=xhttp#bad"
            'не ссылка'
        ) -join "`n"
        $r = Add-Tunnels $text
        @($r.Added | ForEach-Object { $_.Name }) -join ',' | Should Be 'nl,nl-2'
        $r.Added[1].Port | Should Be ($r.Added[0].Port + 1)
        $r.Failed.Count | Should Be 1
        $again = Add-Tunnels "vless://$Uuid@nl.example.com:443?security=tls#%F0%9F%87%B3%F0%9F%87%B1%20NL"
        $again.Added.Count | Should Be 0
        $again.Skipped[0].Name | Should Be 'nl'
        $all = Read-Tunnels
        $all.Tunnels['nl'].Kind | Should Be 'VLESS + tls'
        { Add-Tunnels "vless://$Uuid@z.example.com:443" 'nl' } | Should Throw 'уже есть'
        (Add-Tunnels "vless://$Uuid@z.example.com:443" 'my.name').Added[0].Name | Should Be 'my.name'
    }
    It 'подписка в base64: то же название — тот же туннель и порт, пропавший удаляется, с личностью — остаётся с пометкой' {
        $TunnelsFile = Join-Path $TestDrive 't2\tunnels.json'
        $ProfilesDir = Join-Path $TestDrive 'ids-sub'
        $v1 = ConvertTo-TestBase64 ((@("vless://$Uuid@a1.example.com:443#A", "vless://$Uuid@b1.example.com:443#B", "vless://$Uuid@c1.example.com:443#C")) -join "`n")
        $r1 = Update-TunnelSubscription 'vpn' 'https://example.invalid/sub' $v1
        @($r1.Added).Count | Should Be 3
        $portA = (Read-Tunnels).Tunnels['a'].Port
        New-TestIdentity $ProfilesDir 'uses-c' ([ordered]@{ tunnel = 'c' })
        $v2 = ConvertTo-TestBase64 ((@("vless://$Uuid@a2.example.com:443#A", "vless://$Uuid@d1.example.com:443#D")) -join "`n")
        $r2 = Update-TunnelSubscription 'vpn' $null $v2
        @($r2.Updated) -join ',' | Should Be 'a'
        @($r2.Added | ForEach-Object { $_.Name }) -join ',' | Should Be 'd'
        @($r2.Removed) -join ',' | Should Be 'b'
        @($r2.Kept) -join ',' | Should Be 'c'
        $all = Read-Tunnels
        $all.Tunnels['a'].Port | Should Be $portA
        $all.Tunnels['a'].Server | Should Be 'a2.example.com'
        $all.Tunnels['c'].Missing | Should Be $true
        $all.Subscriptions['vpn'].Url | Should Be 'https://example.invalid/sub'
        $kept = @(Remove-TunnelSubscription 'vpn')
        $kept -join ',' | Should Be 'c'
        @((Read-Tunnels).Tunnels.Keys) -join ',' | Should Be 'c'
    }
    It 'ошибки файла: два туннеля на одном порту, порт вне диапазона' {
        $TunnelsFile = Join-Path $TestDrive 't3\tunnels.json'
        [void][IO.Directory]::CreateDirectory((Split-Path $TunnelsFile))
        $doc = [ordered]@{ tunnels = [ordered]@{
            a = [ordered]@{ link = "vless://$Uuid@a.example.com:443"; port = 10801 }
            b = [ordered]@{ link = "vless://$Uuid@b.example.com:443"; port = 10801 }
            c = [ordered]@{ link = "vless://$Uuid@c.example.com:443"; port = 80 } } }
        [IO.File]::WriteAllText($TunnelsFile, (ConvertTo-IdentityText $doc))
        $all = Read-Tunnels
        ($all.Tunnels['b'].Errors -join ' ') | Should Match "порт 10801 уже у туннеля 'a'"
        ($all.Tunnels['c'].Errors -join ' ') | Should Match '1024..65535'
        { Get-Tunnel 'b' } | Should Throw 'уже у туннеля'
    }
}

Describe 'Личность на туннеле' {
    $TunnelsFile = Join-Path $TestDrive 'ti\tunnels.json'
    [void](Add-Tunnels "vless://$Uuid@nl.example.com:443?security=tls#NL" 'nl')
    $nlPort = (Read-Tunnels).Tunnels['nl'].Port

    It 'tunnel:имя в личности: объект {tunnel}, сводка, socks5 127.0.0.1:порт с удалённым DNS, без расширения логина' {
        $ProfilesDir = Join-Path $TestDrive 'ids-t1'
        New-TestIdentity $ProfilesDir 'p1' 'socks5://u:p@1.2.3.4:1080'
        Test-ProxyInputText 'tunnel:nl' | Should BeNullOrEmpty
        Test-ProxyInputText 'tunnel:nope' | Should Match "туннеля 'nope' нет"
        $saved = Set-IdentityProxy 'p1' 'tunnel:nl'
        $saved.Saved | Should Be $true
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'p1.json')
        $doc['proxy']['tunnel'] | Should Be 'nl'
        @($doc['proxy'].Keys).Count | Should Be 1
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'p1.json')
        $s.Tunnel | Should Be 'nl'
        $s.ProxyText | Should Be 'tunnel:nl'
        $s.Proxy.Port | Should Be $nlPort
        $plan = Get-LaunchPlan (Join-Path $ProfilesDir 'p1.json')
        $plan.UserPrefs['network.proxy.socks'] | Should Be '127.0.0.1'
        $plan.UserPrefs['network.proxy.socks_port'] | Should Be $nlPort
        $plan.UserPrefs['network.proxy.socks_remote_dns'] | Should Be $true
        $plan.UserPrefs['network.proxy.failover_direct'] | Should Be $false
        $plan.ProxyAddon | Should BeNullOrEmpty
        @(Get-TunnelUsers 'nl') -join ',' | Should Be 'p1'
        (Get-TunnelUsersMap)['nl'] -join ',' | Should Be 'p1'
    }
    It 'туннель удалён из файла — предупреждение, а не ошибка; без туннеля браузер не запускается' {
        $ProfilesDir = Join-Path $TestDrive 'ids-t2'
        New-TestIdentity $ProfilesDir 'p2' ([ordered]@{ tunnel = 'gone' })
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'p2.json')
        @($s.Errors).Count | Should Be 0
        $s.Proxy | Should BeNullOrEmpty
        ($s.Warnings -join ' ') | Should Match "туннеля 'gone' нет"
        { Test-IdentityProxy 'p2' } | Should Throw 'туннель личности'
        $plan = Get-LaunchPlan (Join-Path $ProfilesDir 'p2.json')
        if (-not $HasEngine) { $ExePath = $CoreScript }
        { Start-IdentityBrowser $plan @() } | Should Throw "туннель личности 'p2'"
    }
    It 'Rename-Tunnel переписывает личности; Remove-Tunnel запрещён, пока туннель используют' {
        $ProfilesDir = Join-Path $TestDrive 'ids-t3'
        New-TestIdentity $ProfilesDir 'p3' ([ordered]@{ tunnel = 'nl' })
        { Remove-Tunnel 'nl' } | Should Throw 'используют личности'
        $users = @(Rename-Tunnel 'nl' 'amsterdam')
        $users -join ',' | Should Be 'p3'
        (Read-ProfileDocument (Join-Path $ProfilesDir 'p3.json'))['proxy']['tunnel'] | Should Be 'amsterdam'
        (Read-Tunnels).Tunnels['amsterdam'].Port | Should Be $nlPort
        Set-IdentityProxy 'p3' '' | Out-Null
        Remove-Tunnel 'amsterdam'
        (Read-Tunnels).Tunnels.Contains('amsterdam') | Should Be $false
    }
}

Describe 'Туннель по локальному порту, неизменные порты, папки' {
    It 'личность с socks5://127.0.0.1:<порт туннеля> — личность туннеля: сводка, список личностей, запрет удаления' {
        $TunnelsFile = Join-Path $TestDrive 'tp1\tunnels.json'
        $ProfilesDir = Join-Path $TestDrive 'ids-tp1'
        [void](Add-Tunnels (@("vless://$Uuid@a.example.com:443#A", "vless://$Uuid@b.example.com:443#B") -join "`n"))
        $portB = (Read-Tunnels).Tunnels['b'].Port
        New-TestIdentity $ProfilesDir 'by-port' "socks5://127.0.0.1:$portB"
        New-TestIdentity $ProfilesDir 'by-dict' ([ordered]@{ server = "socks5://localhost:$portB" })
        New-TestIdentity $ProfilesDir 'with-login' "socks5://u:p@127.0.0.1:$portB"
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'by-port.json')
        $s.Tunnel | Should Be 'b'
        $s.Proxy.Tunnel | Should Be 'b'
        $s.ProxyText | Should Be "socks5://127.0.0.1:$portB"
        (@(Get-TunnelUsers 'b') | Sort-Object) -join ',' | Should Be 'by-dict,by-port'
        ((Get-TunnelUsersMap)['b'] | Sort-Object) -join ',' | Should Be 'by-dict,by-port'
        { Remove-Tunnel 'b' } | Should Throw 'используют личности'
        Find-TunnelByLocalProxy "http://127.0.0.1:$portB" | Should Be 'b'
        Find-TunnelByLocalProxy 'socks5://127.0.0.1:1' | Should BeNullOrEmpty
        Find-TunnelByLocalProxy 'tunnel:b' | Should BeNullOrEmpty
        # Переименование не трогает личность с адресом: порт тот же.
        @(Rename-Tunnel 'b' 'bee') -join ',' | Should Match 'by-port'
        (Read-ProfileDocument (Join-Path $ProfilesDir 'by-port.json'))['proxy'] | Should Be "socks5://127.0.0.1:$portB"
        (Get-ProfileSummary (Join-Path $ProfilesDir 'by-port.json')).Tunnel | Should Be 'bee'
    }
    It 'Set-IdentityProxy и генератор записывают адрес порта туннеля как tunnel:имя' {
        $TunnelsFile = Join-Path $TestDrive 'tp2\tunnels.json'
        $ProfilesDir = Join-Path $TestDrive 'ids-tp2'
        [void](Add-Tunnels "vless://$Uuid@a.example.com:443#A" 'nl')
        $port = (Read-Tunnels).Tunnels['nl'].Port
        New-TestIdentity $ProfilesDir 'p' $null
        (Set-IdentityProxy 'p' "socks5://127.0.0.1:$port").Saved | Should Be $true
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'p.json')
        $doc['proxy']['tunnel'] | Should Be 'nl'
    }
    It 'удаление не сдвигает порты; порт удалённого туннеля не выдаётся снова и отмечается у личности' {
        $TunnelsFile = Join-Path $TestDrive 'tp3\tunnels.json'
        $ProfilesDir = Join-Path $TestDrive 'ids-tp3'
        [void](Add-Tunnels (@("vless://$Uuid@a.example.com:443#A", "vless://$Uuid@b.example.com:443#B", "vless://$Uuid@c.example.com:443#C") -join "`n"))
        $before = @{}; foreach ($t in (Read-Tunnels).Tunnels.Values) { $before[$t.Name] = $t.Port }
        Remove-Tunnel 'b'
        $all = Read-Tunnels
        $all.Tunnels['a'].Port | Should Be $before['a']
        $all.Tunnels['c'].Port | Should Be $before['c']
        @($all.RetiredPorts) -contains $before['b'] | Should Be $true
        $d = (Add-Tunnels "vless://$Uuid@d.example.com:443#D").Added[0]
        $d.Port | Should Not Be $before['b']
        $d.Port | Should Not Be $before['a']
        $d.Port | Should Not Be $before['c']
        (Get-Content -Raw $TunnelsFile) | Should Match 'retiredPorts'
        New-TestIdentity $ProfilesDir 'old' "socks5://127.0.0.1:$($before['b'])"
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'old.json')
        $s.Tunnel | Should BeNullOrEmpty
        ($s.Warnings -join ' ') | Should Match 'порт удалённого туннеля'
    }
    It 'папки туннелей: задать, переименовать, убрать; подписка кладёт туннели в папку со своим именем' {
        $TunnelsFile = Join-Path $TestDrive 'tp4\tunnels.json'
        $ProfilesDir = Join-Path $TestDrive 'ids-tp4'
        [void](Add-Tunnels (@("vless://$Uuid@a.example.com:443#A", "vless://$Uuid@b.example.com:443#B") -join "`n") '' '' ' Европа ')
        (Read-Tunnels).Tunnels['a'].Folder | Should Be 'Европа'
        Set-TunnelFolder @('b') 'Азия' | Should Be 1
        $f = Get-TunnelFolders
        @($f.Keys | Sort-Object) -join ',' | Should Be 'Азия,Европа'
        Rename-TunnelFolder 'Европа' 'EU' | Should Be 1
        (Read-Tunnels).Tunnels['a'].Folder | Should Be 'EU'
        Set-TunnelFolder @('a') '' | Should Be 1
        (Read-Tunnels).Tunnels['a'].Folder | Should Be ''
        $sub = ConvertTo-TestBase64 "vless://$Uuid@s.example.com:443#S"
        [void](Update-TunnelSubscription 'vpn' 'https://example.invalid/sub' $sub)
        (Read-Tunnels).Tunnels['s'].Folder | Should Be 'vpn'
        { Set-TunnelFolder @('nope') 'x' } | Should Throw "туннеля 'nope' нет"
    }
}

Describe 'Конфиг ядра sing-box' {
    $TunnelsFile = Join-Path $TestDrive 'tc\tunnels.json'
    $links = @(
        "vless://$Uuid@nl.example.com:443?security=reality&sni=www.microsoft.com&pbk=$Pbk&sid=ab&flow=xtls-rprx-vision#NL"
        "vless://$Uuid@1.2.3.4:443?security=tls&sni=cdn.example.com&type=ws&path=%2Fws%3Fed%3D2048#WS"
        "vless://$Uuid@g.example.com:443?security=tls&type=grpc&serviceName=s#G"
        "vless://$Uuid@u.example.com:443?security=tls&type=httpupgrade&path=%2Fu#U"
        ('vmess://' + (ConvertTo-TestBase64 (ConvertTo-Json ([ordered]@{ add = 'vm.example.com'; port = 443; id = $Uuid; net = 'ws'; path = '/v'; tls = 'tls' }) -Compress)))
        'trojan://pw@tr.example.com:443?type=ws&path=%2Ft#T'
        ('ss://' + (ConvertTo-TestBase64 'aes-128-gcm:pw') + '@ss.example.com:8388#S')
        'hysteria2://a@hy.example.com:8443?obfs=salamander&obfs-password=o#H'
        "tuic://${Uuid}:p@tu.example.com:443#TU"
    ) -join "`n"
    [void](Add-Tunnels $links)
    $good = @((Read-Tunnels).Tunnels.Values)

    It 'на каждый туннель — вход mixed на 127.0.0.1:порт, выход и правило; имя сервера — через DNS hosts' {
        $cfg = New-SingBoxConfig $good 'x.log' ([ordered]@{ 'nl.example.com' = @('9.9.9.9') })
        @($cfg.inbounds).Count | Should Be $good.Count
        @($cfg.outbounds).Count | Should Be $good.Count
        $cfg.inbounds[0]['listen'] | Should Be '127.0.0.1'
        $cfg.inbounds[0]['type'] | Should Be 'mixed'
        $cfg.route['rules'][0]['inbound'][0] | Should Be "in-$($good[0].Name)"
        $cfg.route['rules'][0]['outbound'] | Should Be "out-$($good[0].Name)"
        $nl = @($cfg.outbounds | Where-Object { $_['server'] -eq 'nl.example.com' })[0]
        $nl['domain_resolver'] | Should Be 'hosts'
        $ws = @($cfg.outbounds | Where-Object { $_['server'] -eq '1.2.3.4' })[0]
        $ws.Contains('domain_resolver') | Should Be $false
        $g = @($cfg.outbounds | Where-Object { $_['server'] -eq 'g.example.com' })[0]
        $g['domain_resolver'] | Should Be 'local'
        $hosts = @($cfg.dns['servers'] | Where-Object { $_['type'] -eq 'hosts' })[0]
        @($hosts['predefined']['nl.example.com']) -join ',' | Should Be '9.9.9.9'
        # Выхода direct нет: мимо правил соединение напрямую не уходит.
        @($cfg.outbounds | Where-Object { $_['type'] -eq 'direct' }).Count | Should Be 0
    }
    It 'sing-box check принимает конфиг всех видов ссылок' -Skip:(-not $HasSingBox) {
        $path = Join-Path $TestDrive 'tc\config.json'
        $cfg = New-SingBoxConfig $good (Join-Path $TestDrive 'tc\x.log') ([ordered]@{ 'nl.example.com' = @('9.9.9.9') })
        [IO.File]::WriteAllText($path, (ConvertTo-Json $cfg -Depth 20), (New-Object Text.UTF8Encoding($false)))
        { Test-SingBoxConfig $path } | Should Not Throw
    }
    It 'Start-TunnelCore без установленного sing-box — понятная ошибка' {
        $SingBoxExe = Join-Path $TestDrive 'no\sing-box.exe'
        { Start-TunnelCore } | Should Throw 'install-runtime.cmd -SingBox'
    }
}
