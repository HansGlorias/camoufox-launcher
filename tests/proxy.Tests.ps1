#Requires -Version 5.1
<#
    Тесты ротируемых прокси через учётки (launcher\proxy-session.ps1) на Pester 3.4:
    шаблон логина, учётки, ссылка личности на учётку, привязка, журнал IP и
    подбор метки сеанса (сеть заменена моками). Всё на диск — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine
$HasEngine = [bool]($ExePath -and (Test-Path -LiteralPath $ExePath -PathType Leaf))

$DiTemplate = 'user__cr.{country}[;city.{city}][;asn.{asn}];sessid.{session};sessttl.{ttl}'

function New-TestAccountsFile([string]$Dir, $Accounts, $Options) {
    [void][IO.Directory]::CreateDirectory($Dir)
    $doc = [ordered]@{ accounts = $Accounts }
    if ($Options) { $doc['options'] = $Options }
    $path = Join-Path $Dir 'proxy-accounts.json'
    [IO.File]::WriteAllText($path, (ConvertTo-Json $doc -Depth 10), (New-Object Text.UTF8Encoding($false)))
    return $path
}

function New-TestInfo([string]$Ip, [string]$Country = 'ID', $Asn = 7713, [double]$Lat = -6.2087, [double]$Lon = 106.8455, [string]$Tz = 'Asia/Jakarta', [string]$Region = $null) {
    return [pscustomobject]@{
        Ip = $Ip; Country = $Country; TimeZone = $Tz; Lat = $Lat; Lon = $Lon; Asn = $Asn; AsnOrg = 'Telkom'
        AsnSource = 'DB-IP'; Region = $Region; City = 'Jakarta'; Hosting = $false; Mobile = $false; ProxyFlag = $false; OnlineIp = $Ip
        GeoError = $null; AsnError = $null; OnlineError = $null
    }
}

Describe 'Шаблон логина' {
    $values = [ordered]@{ country = 'id'; city = 'jakarta'; asn = '7713'; session = 'ab12cd341'; ttl = '60' }
    It 'подставляет все значения' {
        Expand-ProxyTemplate $DiTemplate $values | Should BeExactly 'user__cr.id;city.jakarta;asn.7713;sessid.ab12cd341;sessttl.60'
    }
    It 'необязательная часть без значения выпадает целиком' {
        $v = [ordered]@{ country = 'ph'; session = 'x1'; ttl = '30' }
        Expand-ProxyTemplate $DiTemplate $v | Should BeExactly 'user__cr.ph;sessid.x1;sessttl.30'
    }
    It 'нет обязательного значения — ошибка с подсказкой' {
        { Expand-ProxyTemplate $DiTemplate ([ordered]@{ session = 'x1'; ttl = '30' }) } | Should Throw '{country}'
    }
    It 'кривые скобки и подстановки' {
        { Split-ProxyTemplate 'a[b' } | Should Throw
        { Split-ProxyTemplate 'a]b' } | Should Throw
        { Split-ProxyTemplate 'a[b[c]]' } | Should Throw
        { Split-ProxyTemplate 'a{Country}' } | Should Throw
        { Split-ProxyTemplate 'a{b' } | Should Throw
    }
    It 'имена подстановок' {
        @(Get-ProxyTemplateNames $DiTemplate) | Should Be @('country', 'city', 'asn', 'session', 'ttl')
    }
    It 'метка сеанса: id + номер, только a-z0-9' {
        $id = New-ProxySessionId
        $id | Should Match '^[a-z0-9]{8}$'
        Get-ProxySessionLabel $id 12 | Should BeExactly "${id}12"
    }
}

Describe 'Учётки поставщиков' {
    It 'годная учётка без ошибок, ttl по умолчанию из неё' {
        $a = ConvertTo-ProxyAccount 'di' ([ordered]@{ server = 'http://gw.example.com:823'; username = $DiTemplate; password = 'pw'; ttl = 60 })
        @($a.Errors).Count | Should Be 0
        $a.Ttl | Should Be 60
    }
    It 'без {session}, с логином в server, незаполненная, лишнее поле — ошибки' {
        (ConvertTo-ProxyAccount 'a' ([ordered]@{ server = 'http://h:1'; username = 'u-{country}' })).Errors -join ' ' | Should Match 'session'
        (ConvertTo-ProxyAccount 'a' ([ordered]@{ server = 'http://u:p@h:1'; username = 'u{session}' })).Errors -join ' ' | Should Match 'username'
        (ConvertTo-ProxyAccount 'a' ([ordered]@{ server = 'http://h:1'; username = 'ВАШ_ЛОГИН{session}' })).Errors -join ' ' | Should Match 'не заполнена'
        (ConvertTo-ProxyAccount 'a' ([ordered]@{ server = 'http://h:1'; username = 'u{session}'; usename = 'x' })).Errors -join ' ' | Should Match 'usename'
    }
    It 'Read-ProxyAccounts: настройки поверх умолчаний, неизвестная настройка — ошибка файла' {
        $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc1') ([ordered]@{ di = [ordered]@{ server = 'http://h:1'; username = 'u{session}' } }) ([ordered]@{ maxTries = 3 })
        $r = Read-ProxyAccounts
        $r.Options['maxTries'] | Should Be 3
        $r.Options['radiusKm'] | Should Be 75
        $r.Options['autoPin'] | Should Be $true
        @($r.Errors).Count | Should Be 0
        $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc2') ([ordered]@{}) ([ordered]@{ maxTry = 3 })
        (Read-ProxyAccounts).Errors -join ' ' | Should Match 'maxTry'
    }
}

Describe 'Прокси личности: учётка и старый формат' {
    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc') ([ordered]@{
        di = [ordered]@{ server = 'http://gw.example.com:823'; username = $DiTemplate; password = 'pw'; ttl = 60 }
    })
    It 'текст @учётка разбирается в ссылку' {
        $r = ConvertFrom-ProxyRefText '@di Country=id city=jakarta asn=7713'
        $r.Account | Should Be 'di'
        $r.Values['country'] | Should Be 'id'
        $r.N | Should Be 1
        Format-ProxyRefText $r | Should BeExactly '@di country=id city=jakarta asn=7713'
    }
    It 'session задаёт лаунчер, пробелы и мусор — ошибка' {
        { ConvertFrom-ProxyRefText '@di session=x' } | Should Throw
        { ConvertFrom-ProxyRefText '@di city' } | Should Throw
        { ConvertTo-ProxyRef ([ordered]@{ account = 'di'; values = [ordered]@{ city = 'quezon city' } }) } | Should Throw
        { ConvertTo-ProxyRef ([ordered]@{ account = 'di'; n = 0 }) } | Should Throw
        { ConvertTo-ProxyRef ([ordered]@{ account = 'di'; server = 'x' }) } | Should Throw
    }
    It 'логин собирается с меткой сеанса и ttl учётки' {
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'di'; values = [ordered]@{ country = 'id'; asn = 7713 }; sessionId = 'k3x9q2ab'; n = 4 })
        $spec = Get-ProxyRefSpec $ref (Get-ProxyAccount 'di') $ref.N
        $spec.Username | Should BeExactly 'user__cr.id;asn.7713;sessid.k3x9q2ab4;sessttl.60'
        $spec.Password | Should Be 'pw'
        $spec.Host | Should Be 'gw.example.com'
        $spec.Label | Should Be 'k3x9q2ab4'
    }
    It 'нет учётки — предупреждение, а не ошибка личности; запуск без сеанса не идёт' {
        $ProfilesDir = Join-Path $TestDrive 'ids-ref'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        $doc = [ordered]@{ proxy = [ordered]@{ account = 'nope'; values = [ordered]@{ country = 'id' } }; config = [ordered]@{ timezone = 'Asia/Jakarta' } }
        $path = Join-Path $ProfilesDir 'r1.json'
        [IO.File]::WriteAllText($path, (ConvertTo-IdentityText $doc))
        $s = Get-ProfileSummary $path
        @($s.Errors).Count | Should Be 0
        ($s.Warnings -join ' ') | Should Match "учётной записи прокси 'nope' нет"
        $plan = Get-LaunchPlan $path
        if (-not $HasEngine) { $ExePath = $CoreScript }
        { Start-IdentityBrowser $plan @() } | Should Throw 'после проверки IP'
    }
    It 'старый формат строкой и объектом работает как раньше' {
        $ProfilesDir = Join-Path $TestDrive 'ids-old'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        $doc = [ordered]@{ proxy = 'socks5://u:p@1.2.3.4:1080'; config = [ordered]@{ 'webrtc:ipv4' = '1.2.3.4' } }
        $path = Join-Path $ProfilesDir 'old1.json'
        [IO.File]::WriteAllText($path, (ConvertTo-IdentityText $doc))
        $s = Get-ProfileSummary $path
        $s.ProxyRef | Should BeNullOrEmpty
        $s.Proxy.Username | Should Be 'u'
        $plan = Get-LaunchPlan $path
        $plan.UserPrefs['network.proxy.socks'] | Should Be '1.2.3.4'
        $plan.Config['webrtc:ipv4'] | Should Be '1.2.3.4'
        @($plan.Config['addons']) -contains $plan.ProxyAddon | Should Be $true
    }
}

Describe 'Привязка' {
    $pin = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(7713); lat = -6.2087; lon = 106.8455; radiusKm = 50; timezone = 'Asia/Jakarta' })
    It 'сходится: та же страна, ASN, пояс, в радиусе' {
        @(Test-ProxyPin $pin (New-TestInfo '36.68.1.1' -Lat -6.30 -Lon 106.90)).Count | Should Be 0
    }
    It 'не сходится: страна, ASN, пояс, расстояние' {
        @(Test-ProxyPin $pin (New-TestInfo '1.1.1.1' -Country 'PH')) -join ' ' | Should Match 'страна PH'
        @(Test-ProxyPin $pin (New-TestInfo '1.1.1.1' -Asn 23693)) -join ' ' | Should Match 'AS23693'
        @(Test-ProxyPin $pin (New-TestInfo '1.1.1.1' -Tz 'Asia/Makassar')) -join ' ' | Should Match 'пояс'
        # Сурабая — около 660 км от Джакарты.
        @(Test-ProxyPin $pin (New-TestInfo '1.1.1.1' -Lat -7.2575 -Lon 112.7521)) -join ' ' | Should Match 'км от привязки'
    }
    It 'ASN не определился — не сходится, с подсказкой про базу' {
        @(Test-ProxyPin $pin (New-TestInfo '1.1.1.1' -Asn $null)) -join ' ' | Should Match 'UpdateAsn'
    }
    It 'список ASN: Globe держит два' {
        $globe = ConvertTo-ProxyPin ([ordered]@{ country = 'PH'; asn = @(4775, 132199) })
        @(Test-ProxyPin $globe (New-TestInfo '1.1.1.1' -Country 'PH' -Asn 132199)).Count | Should Be 0
    }
    It 'Метро Манила: Кесон-Сити и Макати — в радиусе, Себу — нет' {
        $mm = ConvertTo-ProxyPin ([ordered]@{ country = 'PH'; lat = 14.6760; lon = 121.0437; radiusKm = 30 })
        @(Test-ProxyPin $mm (New-TestInfo '1.1.1.1' -Country 'PH' -Lat 14.5547 -Lon 121.0244)).Count | Should Be 0
        @(Test-ProxyPin $mm (New-TestInfo '1.1.1.1' -Country 'PH' -Lat 10.3157 -Lon 123.8854)).Count | Should Be 1
    }
    It 'текст привязки туда и обратно' {
        $p = ConvertFrom-ProxyPinText 'country=ph asn=AS4775,132199 near=14.676,121.0437 radius=30 tz=Asia/Manila city=Quezon_City'
        $p.Country | Should Be 'PH'
        @($p.Asn) | Should Be @(4775, 132199)
        $p.City | Should Be 'Quezon City'
        $again = ConvertFrom-ProxyPinText (Format-ProxyPinText $p)
        Format-ProxyPinText $again | Should BeExactly (Format-ProxyPinText $p)
        { ConvertFrom-ProxyPinText 'country=PHL' } | Should Throw
        { ConvertFrom-ProxyPinText 'near=1' } | Should Throw
    }
    It 'привязка по первому адресу: ASN из фильтра личности важнее базы' {
        $p = New-ProxyPinFromInfo (New-TestInfo '36.68.1.1' -Asn 17974) ([ordered]@{ asn = '7713' }) 40
        @($p.Asn) | Should Be @(7713)
        $p.RadiusKm | Should Be 40
        $p.TimeZone | Should Be 'Asia/Jakarta'
        (New-ProxyPinFromValues ([ordered]@{ country = 'jakarta' })) | Should BeNullOrEmpty
        (New-ProxyPinFromValues ([ordered]@{ country = 'id'; asn = '7713' })).Country | Should Be 'ID'
    }
}

Describe 'Журнал IP' {
    $entries = @(
        [pscustomobject]@{ t = '2026-12-01 10:00:00'; name = 'a'; sid = 'aaaa1111'; ip = '36.68.1.10'; ok = $true }
        [pscustomobject]@{ t = '2026-12-01 11:00:00'; name = 'b'; sid = 'bbbb2222'; ip = '36.68.1.20'; ok = $true }
        [pscustomobject]@{ t = '2026-12-01 12:00:00'; name = 'c'; sid = 'cccc3333'; ip = '36.70.5.5'; ok = $false }
    )
    It 'тот же IP у другой личности — занят' {
        (Test-ProxyJournalCollision $entries 'x' 'xxxx0000' '36.68.1.10').Busy.name | Should Be 'a'
    }
    It 'свой IP (по имени или по sessionId после переименования) — не занят' {
        (Test-ProxyJournalCollision $entries 'a' 'zzzz' '36.68.1.10').Busy | Should BeNullOrEmpty
        (Test-ProxyJournalCollision $entries 'a-renamed' 'aaaa1111' '36.68.1.10').Busy | Should BeNullOrEmpty
    }
    It 'та же /24 — рядом, неудачная попытка не считается' {
        $r = Test-ProxyJournalCollision $entries 'x' 'xxxx0000' '36.68.1.99'
        $r.Busy | Should BeNullOrEmpty
        @($r.Near | ForEach-Object { $_.name }) | Should Be @('a', 'b')
        (Test-ProxyJournalCollision $entries 'x' 'xxxx0000' '36.70.5.5').Busy | Should BeNullOrEmpty
    }
    It 'запись и чтение, отсечка по дням' {
        $path = Join-Path $TestDrive 'journal.log'
        Add-ProxyJournalEntry ([ordered]@{ t = '2020-01-01 00:00:00'; name = 'old'; ip = '1.1.1.1'; ok = $true }) $path
        Add-ProxyJournalEntry (New-ProxyJournalEntry 'n' 'sid00001' 'sid000011' 'di' (New-TestInfo '36.68.1.1') $true '') $path
        [IO.File]::AppendAllText($path, '{"t": "2026-12-03 10:00:00", "name": "half')   # недописанная строка
        @(Read-ProxyJournal 0 $path).Count | Should Be 2
        $recent = @(Read-ProxyJournal 30 $path)
        $recent.Count | Should Be 1
        $recent[0].asn | Should Be 7713
        $recent[0].city | Should Be 'Jakarta'
    }
    It 'подсеть IPv4 и IPv6' {
        Get-IpPrefix '36.68.1.10' | Should Be '36.68.1.0/24'
        Get-IpPrefix '2001:db8:1:2::5' | Should Be '2001:0db8:0001:0002::/64'
        Get-IpPrefix 'nope' | Should BeNullOrEmpty
    }
}

Describe 'Вид отказа прокси' {
    It 'распознаёт 407, 503 NO_RAY, таймаут, недоступный шлюз' {
        Get-ProxyFailureKind 56 'curl: (56) CONNECT tunnel failed, response 407' | Should Be 'auth'
        Get-ProxyFailureKind 97 'curl: (97) User was rejected by the SOCKS5 server (1 1).' | Should Be 'auth'
        Get-ProxyFailureKind 56 'curl: (56) CONNECT tunnel failed, response 503' | Should Be 'noip'
        Get-ProxyFailureKind 22 'NO_RAY' | Should Be 'noip'
        Get-ProxyFailureKind 28 'curl: (28) Operation timed out after 15001 milliseconds' | Should Be 'timeout'
        Get-ProxyFailureKind 7 'curl: (7) Failed to connect to gw port 823' | Should Be 'down'
        Get-ProxyFailureKind 35 'curl: (35) schannel: failed' | Should Be 'other'
        Get-ProxyFailureKind 97 'curl: (97) connection to proxy closed' | Should Be 'closed'
    }
}

Describe 'Подбор метки сеанса (сеть — моки)' {
    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc-s') ([ordered]@{
        di = [ordered]@{ server = 'http://gw.example.com:823'; username = $DiTemplate; password = 'pw'; ttl = 60 }
    }) ([ordered]@{ maxTries = 4; onlineCheck = $false; noIpPauseSec = 0 })
    # Метка -> адрес выхода и что о нём «знают» базы.
    $script:FakeExits = @{}
    Mock Get-ProxyExitIp {
        $label = $Proxy.Label
        $x = $script:FakeExits[$label]
        if ($x -is [string]) { $ex = New-Object Exception $x; $ex.Data['kind'] = $(if ($x -match '407') { 'auth' } elseif ($x -match '503') { 'noip' } else { 'timeout' }); throw $ex }
        if (-not $x) { $x = New-TestInfo ('10.0.0.' + $label.Length) }
        [pscustomobject]@{ Ip = $x.Ip; Ms = 5; Service = 'mock'; IPv6 = $false }
    }
    Mock Get-ProxyIpInfo {
        foreach ($v in $script:FakeExits.Values) { if ($v -isnot [string] -and $v.Ip -eq $Ip) { return $v } }
        return New-TestInfo $Ip
    }

    function New-RefIdentity([string]$Dir, [string]$Name, $Extra) {
        [void][IO.Directory]::CreateDirectory($Dir)
        $doc = [ordered]@{ proxy = [ordered]@{ account = 'di'; values = [ordered]@{ country = 'id'; asn = '7713' }; sessionId = 'sess0001'; n = 1 } }
        if ($Extra) { foreach ($k in $Extra.Keys) { $doc[$k] = $Extra[$k] } }
        $doc['config'] = [ordered]@{ timezone = 'Asia/Jakarta'; 'geolocation:latitude' = -6.2; 'geolocation:longitude' = 106.8 }
        [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
    }

    It 'не тот провайдер и занятый IP — следующая метка; удача пишется в личность и журнал' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s1'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-RefIdentity $ProfilesDir 'p1'
        Add-ProxyJournalEntry (New-ProxyJournalEntry 'other' 'oooo0000' 'oooo00001' 'di' (New-TestInfo '36.68.9.9') $true '') $ProxyJournalPath
        $script:FakeExits = @{
            'sess00011' = (New-TestInfo '36.80.1.1' -Asn 17974)    # Telkomsel вместо IndiHome
            'sess00012' = (New-TestInfo '36.68.9.9')                # IP другой личности
            'sess00013' = (New-TestInfo '36.68.3.3' -Lat -6.25 -Lon 106.9)
        }
        $s = Resolve-IdentityProxySession 'p1'
        $s.Ip | Should Be '36.68.3.3'
        $s.N | Should Be 3
        $s.Label | Should Be 'sess00013'
        $s.Spec.Username | Should BeExactly 'user__cr.id;asn.7713;sessid.sess00013;sessttl.60'
        $s.PinCreated | Should Be $true
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'p1.json')
        $doc['proxy']['n'] | Should Be 3
        $doc['proxyPin']['country'] | Should Be 'ID'
        @($doc['proxyPin']['asn']) | Should Be @(7713)
        @($doc.Keys)[1] | Should Be 'proxyPin'
        $j = @(Read-ProxyJournal 0 $ProxyJournalPath | Where-Object { $_.name -eq 'p1' })
        @($j | ForEach-Object { $_.ok }) | Should Be @($false, $false, $true)
        $j[1].why | Should Match 'уже был у личности «other»'

        # Запуск: логин этого захода в расширение, IP — в WebRTC.
        $plan = Get-LaunchPlan (Join-Path $ProfilesDir 'p1.json') $s
        $plan.Config['webrtc:ipv4'] | Should Be '36.68.3.3'
        $plan.UserPrefs['network.proxy.http'] | Should Be 'gw.example.com'
        @($plan.Config['addons']) -contains $plan.ProxyAddon | Should Be $true
        $plan.Summary.Proxy.Username | Should Match 'sessid\.sess00013;'
    }
    It 'повторный запуск на той же метке ничего не пишет в личность; -NewIp берёт следующую' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s2'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-RefIdentity $ProfilesDir 'p2' ([ordered]@{ proxyPin = [ordered]@{ country = 'ID'; asn = @(7713) } })
        $script:FakeExits = @{ 'sess00011' = (New-TestInfo '36.68.4.4'); 'sess00012' = (New-TestInfo '36.68.4.5') }
        $before = (Get-Item (Join-Path $ProfilesDir 'p2.json')).LastWriteTimeUtc
        (Resolve-IdentityProxySession 'p2').Ip | Should Be '36.68.4.4'
        (Get-Item (Join-Path $ProfilesDir 'p2.json')).LastWriteTimeUtc | Should Be $before
        $s = Resolve-IdentityProxySession 'p2' -NewIp
        $s.Ip | Should Be '36.68.4.5'
        (Read-ProfileDocument (Join-Path $ProfilesDir 'p2.json'))['proxy']['n'] | Should Be 2
        $s.PinCreated | Should Be $false
    }
    It '407 — сразу ошибка без перебора; 503 дважды — нет IP под фильтр' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s3'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-RefIdentity $ProfilesDir 'p3'
        $script:FakeExits = @{ 'sess00011' = 'прокси не принял логин или пароль (407)' }
        { Resolve-IdentityProxySession 'p3' } | Should Throw '407'
        Assert-MockCalled Get-ProxyExitIp -Times 1 -Exactly -Scope It
        $script:FakeExits = @{ 'sess00011' = 'response 503'; 'sess00012' = 'response 503' }
        { Resolve-IdentityProxySession 'p3' } | Should Throw 'NO_RAY'
    }
    It 'за все попытки не нашлось — понятная ошибка, номер метки сдвинут' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s4'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-RefIdentity $ProfilesDir 'p4'
        $script:FakeExits = @{}
        foreach ($i in 1..4) { $script:FakeExits["sess0001$i"] = New-TestInfo "36.80.0.$i" -Asn 17974 }
        { Resolve-IdentityProxySession 'p4' } | Should Throw 'за 4 попытки'
        (Read-ProfileDocument (Join-Path $ProfilesDir 'p4.json'))['proxy']['n'] | Should Be 5
    }
    It 'адрес дата-центра отбраковывается' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s5'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-RefIdentity $ProfilesDir 'p5'
        $dc = New-TestInfo '36.68.6.6'; $dc.Hosting = $true
        $script:FakeExits = @{ 'sess00011' = $dc; 'sess00012' = (New-TestInfo '36.68.6.7') }
        (Resolve-IdentityProxySession 'p5').Ip | Should Be '36.68.6.7'
    }
    It 'Set-IdentityProxy: port из текста не берётся, его выдаёт лаунчер' {
        { ConvertFrom-ProxyRefText '@di country=id port=10001' } | Should Throw 'сам'
    }
    It 'Set-IdentityProxy: @учётка сохраняет метку, другой фильтр сбрасывает привязку' {
        $ProfilesDir = Join-Path $TestDrive 'ids-s6'
        New-RefIdentity $ProfilesDir 'p6' ([ordered]@{ proxyPin = [ordered]@{ country = 'ID' } })
        $r = Set-IdentityProxy 'p6' '@di country=id asn=7713'
        $r.Saved | Should Be $true
        $d = Read-ProfileDocument (Join-Path $ProfilesDir 'p6.json')
        $d['proxy']['sessionId'] | Should Be 'sess0001'
        $d.Contains('proxyPin') | Should Be $true
        [void](Set-IdentityProxy 'p6' '@di country=id city=jakarta asn=7713')
        $d = Read-ProfileDocument (Join-Path $ProfilesDir 'p6.json')
        $d.Contains('proxyPin') | Should Be $false
        $d['proxy']['n'] | Should Be 1
        [void](Set-IdentityProxy 'p6' 'socks5://1.2.3.4:1080')
        $d = Read-ProfileDocument (Join-Path $ProfilesDir 'p6.json')
        $d['proxy']['server'] | Should Be 'socks5://1.2.3.4:1080'
        $d.Contains('proxyPin') | Should Be $false
    }
}

Describe 'Липкость портом (DataImpulse sticky: порт на липкий IP)' {
    $PortTemplate = 'user__cr.{country}[;state.{state}][;city.{city}][;asn.{asn}]'
    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc-p') ([ordered]@{
        dip = [ordered]@{ server = 'socks5://gw.example.com:{port}'; ports = '10000-10003'; holdMinutes = 120; username = $PortTemplate; password = 'pw' }
    }) ([ordered]@{ maxTries = 4; onlineCheck = $false })
    $script:PortExits = @{}
    Mock Get-ProxyExitIp {
        $x = $script:PortExits[[int]$Proxy.Port]
        if (-not $x) { $x = New-TestInfo ('36.68.50.' + ($Proxy.Port - 10000)) }
        [pscustomobject]@{ Ip = $x.Ip; Ms = 5; Service = 'mock'; IPv6 = $false }
    }
    Mock Get-ProxyIpInfo {
        foreach ($v in $script:PortExits.Values) { if ($v.Ip -eq $Ip) { return $v } }
        return New-TestInfo $Ip
    }
    function New-PortIdentity([string]$Dir, [string]$Name, $Port) {
        [void][IO.Directory]::CreateDirectory($Dir)
        $p = [ordered]@{ account = 'dip'; values = [ordered]@{ country = 'id'; state = 'jakarta'; city = 'jakarta'; asn = '7713' }; sessionId = 'port0001'; n = 1 }
        if ($Port) { $p['port'] = $Port }
        $doc = [ordered]@{ proxy = $p; config = [ordered]@{ timezone = 'Asia/Jakarta' } }
        [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
    }

    It 'учётка: {port} в server требует ports, {session} тогда не нужен' {
        $a = ConvertTo-ProxyAccount 'dip' ([ordered]@{ server = 'socks5://gw.example.com:{port}'; ports = '10000-10099'; username = $PortTemplate })
        @($a.Errors).Count | Should Be 0
        $a.PortFrom | Should Be 10000
        $a.PortTo | Should Be 10099
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ server = 'socks5://h:{port}'; username = 'u' })).Errors -join ' ' | Should Match 'ports'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ server = 'socks5://h:{port}'; ports = '20-10'; username = 'u' })).Errors -join ' ' | Should Match 'ports'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ server = 'socks5://h:824'; username = 'u' })).Errors -join ' ' | Should Match 'липкост'
    }
    It 'логин и адрес: порт личности в адресе, штат и город в логине' {
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'dip'; values = [ordered]@{ country = 'id'; state = 'jakarta'; asn = '9340' }; sessionId = 'abcd1234'; port = 10002 })
        $spec = Get-ProxyRefSpec $ref (Get-ProxyAccount 'dip') 1
        $spec.Host | Should Be 'gw.example.com'
        $spec.Port | Should Be 10002
        $spec.Type | Should Be 'socks'
        $spec.Username | Should BeExactly 'user__cr.id;state.jakarta;asn.9340'
        $spec.Label | Should Be ':10002'
        (ConvertFrom-ProxyRef $ref)['port'] | Should Be 10002
    }
    It 'занятые порты: недавний удачный заход другой личности; свой и старый — нет' {
        $acc = Get-ProxyAccount 'dip'
        $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $old = (Get-Date).AddHours(-5).ToString('yyyy-MM-dd HH:mm:ss')
        $entries = @(
            [pscustomobject]@{ t = $now; name = 'other'; sid = 'o1'; account = 'dip'; port = 10001; ok = $true }
            [pscustomobject]@{ t = $old; name = 'other2'; sid = 'o2'; account = 'dip'; port = 10002; ok = $true }
            [pscustomobject]@{ t = $now; name = 'me'; sid = 'm1'; account = 'dip'; port = 10003; ok = $true }
            [pscustomobject]@{ t = $now; name = 'other3'; sid = 'o3'; account = 'dip'; port = 10000; ok = $false }
        )
        $held = Get-HeldProxyPorts $entries $acc 'me' 'm1'
        @($held.Keys) | Should Be @(10001)
        foreach ($i in 1..20) { Select-ProxyPort $acc $held @(10000, 10002) | Should Be 10003 }
        Select-ProxyPort $acc $held @(10000, 10002, 10003) | Should BeNullOrEmpty
    }
    It 'свой порт держится; занят другой личностью или не подошёл — другой порт, он пишется в личность' {
        $ProfilesDir = Join-Path $TestDrive 'ids-p1'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-PortIdentity $ProfilesDir 'q1' 10001
        $script:PortExits = @{}
        $s = Resolve-IdentityProxySession 'q1'
        $s.Port | Should Be 10001
        $s.Spec.Port | Should Be 10001
        (Read-ProfileDocument (Join-Path $ProfilesDir 'q1.json'))['proxy']['port'] | Should Be 10001
        @(Read-ProxyJournal 0 $ProxyJournalPath)[-1].port | Should Be 10001

        # Другая личность заняла 10002 и 10003, у 10000 чужой провайдер: q2 со своим 10001 не пустят (держит q1).
        New-PortIdentity $ProfilesDir 'q2' 10001
        $script:PortExits = @{ 10000 = (New-TestInfo '36.80.0.1' -Asn 17974) }
        Add-ProxyJournalEntry (New-ProxyJournalEntry 'q3' 'q3sid' ':10002' 'dip' (New-TestInfo '36.68.60.2') $true '' 10002) $ProxyJournalPath
        Add-ProxyJournalEntry (New-ProxyJournalEntry 'q3' 'q3sid' ':10003' 'dip' (New-TestInfo '36.68.60.3') $true '' 10003) $ProxyJournalPath
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'q2.json'); $doc['proxy']['sessionId'] = 'port0002'
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'q2.json'), (ConvertTo-IdentityText $doc))
        { Resolve-IdentityProxySession 'q2' } | Should Throw 'за 1 попытку'
        (Read-ProfileDocument (Join-Path $ProfilesDir 'q2.json'))['proxy']['port'] | Should Be 10000
        # Все порты заняты другими — понятная ошибка до запросов.
        Add-ProxyJournalEntry (New-ProxyJournalEntry 'q3' 'q3sid' ':10000' 'dip' (New-TestInfo '36.68.60.0') $true '' 10000) $ProxyJournalPath
        { Resolve-IdentityProxySession 'q2' } | Should Throw 'заняты другими личностями'
    }
    It '«Сменить IP» берёт другой порт' {
        $ProfilesDir = Join-Path $TestDrive 'ids-p2'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-PortIdentity $ProfilesDir 'r1' 10002
        $script:PortExits = @{}
        $s = Resolve-IdentityProxySession 'r1' -NewIp
        $s.Port | Should Not Be 10002
        (Read-ProfileDocument (Join-Path $ProfilesDir 'r1.json'))['proxy']['port'] | Should Be $s.Port
    }
}

Describe 'Автопривязка: провайдер и регион с первого IP' {
    $AutoTemplate = 'user__cr.{country}[;state.{state}][;city.{city}][;asn.{asn}];sessid.{session};sessttl.{ttl}'
    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc-a') ([ordered]@{
        di = [ordered]@{ server = 'socks5://gw.example.com:824'; username = $AutoTemplate; password = 'pw'; ttl = 120 }
    }) ([ordered]@{ maxTries = 4; onlineCheck = $false; pinProbes = 0; noIpPauseSec = 0 })
    $script:AutoExits = @{}
    Mock Get-ProxyExitIp {
        $x = $script:AutoExits[$Proxy.Label]
        if ($x -is [string]) { $ex = New-Object Exception $x; $ex.Data['kind'] = 'noip'; throw $ex }
        if (-not $x) { throw "в тесте нет выхода для метки $($Proxy.Label)" }
        $script:AutoLogins += $Proxy.Username
        [pscustomobject]@{ Ip = $x.Ip; Ms = 5; Service = 'mock'; IPv6 = $false }
    }
    Mock Get-ProxyIpInfo {
        foreach ($v in $script:AutoExits.Values) { if ($v -isnot [string] -and $v.Ip -eq $Ip) { return $v } }
        throw "в тесте нет адреса $Ip"
    }
    function New-AutoIdentity([string]$Dir, [string]$Name, $Values, $Learned, $Pin) {
        [void][IO.Directory]::CreateDirectory($Dir)
        $p = [ordered]@{ account = 'di'; values = $Values }
        if ($Learned) { $p['learned'] = @($Learned) }
        $p['sessionId'] = 'auto0001'; $p['n'] = 1
        $doc = [ordered]@{ proxy = $p }
        if ($Pin) { $doc['proxyPin'] = $Pin }
        $doc['config'] = [ordered]@{ timezone = 'Asia/Jakarta' }
        [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
    }
    function Use-AutoDir([string]$Dir) {
        $script:AutoLogins = @()
        return $Dir
    }

    It 'токен региона: нижний регистр, без пробелов и диакритики' {
        ConvertTo-ProxyRegionToken 'West Java' | Should BeExactly 'westjava'
        ConvertTo-ProxyRegionToken 'West Java' '_' | Should BeExactly 'west_java'
        ConvertTo-ProxyRegionToken 'Jakarta' | Should BeExactly 'jakarta'
        ConvertTo-ProxyRegionToken ('{0}{1} N{2}ng' -f [char]0x0110, [char]0x00E0, [char]0x1EB5) | Should BeExactly 'danang'
        ConvertTo-ProxyRegionToken 'Metro Manila' | Should BeExactly 'metromanila'
        ConvertTo-ProxyRegionToken '' | Should BeNullOrEmpty
    }
    It 'что дописать: asn и state из шаблона; свой city — без state; state только из [ ]' {
        $acc = Get-ProxyAccount 'di'
        $info = New-TestInfo '202.159.20.1' -Asn 9340 -Region 'West Java'
        $add = Get-ProxyAutoValues (ConvertFrom-ProxyRefText '@di country=id') $acc $info
        @($add.Keys) | Should Be @('asn', 'state')
        $add['state'] | Should Be 'westjava'
        $add = Get-ProxyAutoValues (ConvertFrom-ProxyRefText '@di country=id city=jakarta asn=7713') $acc $info
        $add.Count | Should Be 0
        $hard = ConvertTo-ProxyAccount 'h' ([ordered]@{ server = 'socks5://h:824'; username = 'u__cr.{country};state.{state};asn.{asn};sessid.{session}' })
        @((Get-ProxyAutoValues (ConvertFrom-ProxyRefText '@di country=id') $hard $info).Keys) | Should Be @('asn')
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ server = 'socks5://h:824'; username = 'u{session}'; stateJoin = '.' })).Errors -join ' ' | Should Match 'stateJoin'
    }
    It 'привязка с регионом; разнесение: тот же ASN и регион — совпадение, другой регион — нет' {
        $a = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta'; lat = -6.2; lon = 106.8; radiusKm = 75 })
        $b = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta'; lat = -6.6; lon = 106.8 })
        $c = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(9340); region = 'West Java'; lat = -6.9; lon = 107.6 })
        $d = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(7713); region = 'Jakarta' })
        Test-ProxyPinOverlap $a $b | Should Be $true
        Test-ProxyPinOverlap $a $c | Should Be $false
        Test-ProxyPinOverlap $a $d | Should Be $false
        # Без региона у одной — по радиусу.
        $e = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(9340); lat = -6.3; lon = 106.9 })
        Test-ProxyPinOverlap $a $e | Should Be $true
        @(Get-ProxyPinOwners @([pscustomobject]@{ Name = 'b'; Pin = $b }, [pscustomobject]@{ Name = 'c'; Pin = $c }) $a) | Should Be @('b')
        $t = ConvertFrom-ProxyPinText (Format-ProxyPinText $c)
        $t.Region | Should Be 'West Java'
        Format-ProxyPin $c | Should Match 'West Java'
    }
    It 'первый заход только по стране; провайдер и регион дописываются в фильтр, следующий заход — с ними' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a1')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'a1' ([ordered]@{ country = 'id' })
        $script:AutoExits = @{ 'auto00011' = (New-TestInfo '202.159.20.11' -Asn 9340 -Region 'Jakarta') }
        $s = Resolve-IdentityProxySession 'a1'
        $s.Spec.Username | Should BeExactly 'user__cr.id;sessid.auto00011;sessttl.120'
        @($s.Values.Keys) | Should Be @('country')
        $s.Learned['asn'] | Should Be '9340'
        $s.Learned['state'] | Should Be 'jakarta'
        $s.Filter | Should Be '@di country=id asn=9340 state=jakarta'
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a1.json')
        $doc['proxy']['values']['asn'] | Should Be '9340'
        @($doc['proxy']['learned']) | Should Be @('asn', 'state')
        $doc['proxyPin']['region'] | Should Be 'Jakarta'
        @($doc['proxyPin']['asn']) | Should Be @(9340)
        # Окно запускает с тем фильтром, с которым проверка получила IP.
        (Get-IdentityProxySession 'a1' 1 '202.159.20.11' $false $null $s.Values).Spec.Username | Should BeExactly $s.Spec.Username
        # Следующий заход: логин уже с регионом и провайдером.
        $s2 = Resolve-IdentityProxySession 'a1'
        $s2.Spec.Username | Should BeExactly 'user__cr.id;state.jakarta;asn.9340;sessid.auto00011;sessttl.120'
        $s2.PinCreated | Should Be $false
        $s2.Learned.Count | Should Be 0
    }
    It 'провайдер и регион как у другой личности — предупреждение с предложением перепривязать' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a2')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'other' ([ordered]@{ country = 'id' }) $null ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        New-AutoIdentity $ProfilesDir 'a2' ([ordered]@{ country = 'id' })
        $script:AutoExits = @{ 'auto00011' = (New-TestInfo '202.159.20.12' -Asn 9340 -Region 'Jakarta') }
        $s = Resolve-IdentityProxySession 'a2'
        @($s.Owners) | Should Be @('other')
        ($s.Warnings -join ' ') | Should Match 'как у «other».*Перепривязать'
    }
    It 'регион, которого поставщик не знает (503), выпадает; дальше провайдер и радиус' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a3')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'a3' ([ordered]@{ country = 'id'; asn = '9340'; state = 'westjava' }) @('asn', 'state') `
            ([ordered]@{ country = 'ID'; asn = @(9340); region = 'West Java'; lat = -6.9; lon = 107.6; radiusKm = 75 })
        $script:AutoExits = @{ 'auto00011' = 'response 503 NO_RAY'; 'auto00012' = 'response 503 NO_RAY'; 'auto00013' = (New-TestInfo '202.159.43.1' -Asn 9340 -Lat -6.92 -Lon 107.62 -Region 'West Java') }
        $s = Resolve-IdentityProxySession 'a3'
        $s.Ip | Should Be '202.159.43.1'
        $s.Spec.Username | Should BeExactly 'user__cr.id;asn.9340;sessid.auto00013;sessttl.120'
        $s.DroppedState | Should Be 'westjava'
        ($s.Warnings -join ' ') | Should Match 'state.westjava'
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a3.json')
        $doc['proxy']['values'].Contains('state') | Should Be $false
        @($doc['proxy']['learned']) | Should Be @('asn')
    }
    It 'провайдер привязки не попадается — понятная ошибка с «Перепривязать», а не тихая смена' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a4')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'a4' ([ordered]@{ country = 'id'; asn = '9340' }) @('asn') ([ordered]@{ country = 'ID'; asn = @(9340) })
        $script:AutoExits = @{}
        foreach ($i in 1..4) { $script:AutoExits["auto0001$i"] = New-TestInfo "36.80.0.$i" -Asn 17974 }
        { Resolve-IdentityProxySession 'a4' } | Should Throw 'Перепривязать'
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a4.json')
        @($doc['proxyPin']['asn']) | Should Be @(9340)
        $doc['proxy']['values']['asn'] | Should Be '9340'
    }
    It 'перепривязать: занятые провайдер и регион откладываются, берётся свободный' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a5')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'other' ([ordered]@{ country = 'id' }) $null ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        New-AutoIdentity $ProfilesDir 'a5' ([ordered]@{ country = 'id'; asn = '9340'; state = 'jakarta' }) @('asn', 'state') `
            ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        $script:AutoExits = @{
            'auto00012' = (New-TestInfo '202.159.20.21' -Asn 9340 -Region 'Jakarta')
            'auto00013' = (New-TestInfo '36.68.7.7' -Asn 7713 -Lat -6.9 -Lon 107.6 -Region 'West Java')
        }
        $s = Resolve-IdentityProxySession 'a5' -Repin
        $s.Ip | Should Be '36.68.7.7'
        $s.Repinned | Should Be $true
        # Первый заход после перепривязки — только страна.
        $script:AutoLogins[0] | Should BeExactly 'user__cr.id;sessid.auto00012;sessttl.120'
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a5.json')
        $doc['proxy']['values']['asn'] | Should Be '7713'
        $doc['proxy']['values']['state'] | Should Be 'westjava'
        $doc['proxyPin']['region'] | Should Be 'West Java'
        $doc['proxy']['n'] | Should Be 3
        $j = @(Read-ProxyJournal 0 $ProxyJournalPath | Where-Object { $_.name -eq 'a5' })
        $j[0].ok | Should Be $false
        $j[0].why | Should Match 'уже у «other»'
    }
    It 'перепривязать: свободных нет — берётся отложенный адрес с предупреждением' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a6')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'other' ([ordered]@{ country = 'id' }) $null ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        New-AutoIdentity $ProfilesDir 'a6' ([ordered]@{ country = 'id' }) $null ([ordered]@{ country = 'ID'; asn = @(7713) })
        $script:AutoExits = @{
            'auto00012' = (New-TestInfo '202.159.20.31' -Asn 9340 -Region 'Jakarta')
            'auto00013' = (New-TestInfo '202.159.20.32' -Asn 9340 -Region 'Jakarta')
            'auto00014' = (New-TestInfo '202.159.20.33' -Asn 9340 -Region 'Jakarta')
            'auto00015' = 'response 503'
        }
        $s = Resolve-IdentityProxySession 'a6' -Repin
        $s.Ip | Should Be '202.159.20.31'
        $s.N | Should Be 2
        @($s.Owners) | Should Be @('other')
        ($s.Warnings -join ' ') | Should Match 'не нашлось.*«other»'
        $j = @(Read-ProxyJournal 0 $ProxyJournalPath | Where-Object { $_.name -eq 'a6' })
        $j[-1].ok | Should Be $true
        $j[-1].ip | Should Be '202.159.20.31'
        @((Read-ProfileDocument (Join-Path $ProfilesDir 'a6.json'))['proxyPin']['asn']) | Should Be @(9340)
    }
    It 'перепривязать не вышло — старые привязка и фильтр остаются' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a7')
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-AutoIdentity $ProfilesDir 'a7' ([ordered]@{ country = 'id'; asn = '9340'; state = 'jakarta' }) @('asn', 'state') `
            ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        $script:AutoExits = @{}
        foreach ($i in 2..5) { $script:AutoExits["auto0001$i"] = New-TestInfo "202.159.20.4$i" -Country 'PH' -Asn 4775 }
        { Resolve-IdentityProxySession 'a7' -Repin } | Should Throw 'за 4 попытки'
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a7.json')
        $doc['proxy']['values']['state'] | Should Be 'jakarta'
        @($doc['proxy']['learned']) | Should Be @('asn', 'state')
        $doc['proxyPin']['region'] | Should Be 'Jakarta'
        $doc['proxy']['n'] | Should Be 6
    }
    It 'сброс привязки в окне снимает и дописанное автопривязкой; тот же фильтр в «Изменить» его сохраняет' {
        $ProfilesDir = Use-AutoDir (Join-Path $TestDrive 'ids-a8')
        New-AutoIdentity $ProfilesDir 'a8' ([ordered]@{ country = 'id'; asn = '9340'; state = 'jakarta' }) @('asn', 'state') `
            ([ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' })
        [void](Set-IdentityProxy 'a8' '@di country=id asn=9340 state=jakarta')
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a8.json')
        @($doc['proxy']['learned']) | Should Be @('asn', 'state')
        $doc.Contains('proxyPin') | Should Be $true
        [void](Set-IdentityProxyPin 'a8' '')
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'a8.json')
        $doc.Contains('proxyPin') | Should Be $false
        @($doc['proxy']['values'].Keys) | Should Be @('country')
        $doc['proxy'].Contains('learned') | Should Be $false
    }
}

Describe 'Автопривязка держится: проверочные заходы, обрыв SOCKS, неподходящие сети' {
    $AutoTemplate = 'user__cr.{country}[;state.{state}][;city.{city}][;asn.{asn}];sessid.{session};sessttl.{ttl}'
    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc-h') ([ordered]@{
        di = [ordered]@{ server = 'socks5://gw.example.com:824'; username = $AutoTemplate; password = 'pw'; ttl = 120 }
    }) ([ordered]@{ maxTries = 5; onlineCheck = $false; pinProbes = 2; noIpPauseSec = 0 })
    # Заходы подбора — по метке (HoldExits); проверочные заходы (своя случайная
    # метка) — по фильтру в логине: HoldFilters[«asn.X;state.Y»] = сколько раз дать IP.
    $script:HoldExits = @{}; $script:HoldFilters = @{}; $script:HoldLogins = @()
    Mock Get-ProxyExitIp {
        $script:HoldLogins += $Proxy.Username
        $x = $script:HoldExits[$Proxy.Label]
        if (-not $x) {
            $key = (([regex]::Matches($Proxy.Username, '(state|asn)\.[^;]+') | ForEach-Object { $_.Value }) -join ';')
            $left = [int]$script:HoldFilters[$key]
            if ($left -gt 0) { $script:HoldFilters[$key] = $left - 1; return [pscustomobject]@{ Ip = '100.64.0.1'; Ms = 5; Service = 'mock'; IPv6 = $false } }
            $ex = New-Object Exception 'curl: (97) connection to proxy closed'; $ex.Data['kind'] = 'closed'; throw $ex
        }
        if ($x -is [string]) { $ex = New-Object Exception $x; $ex.Data['kind'] = 'closed'; throw $ex }
        [pscustomobject]@{ Ip = $x.Ip; Ms = 5; Service = 'mock'; IPv6 = $false }
    }
    Mock Get-ProxyIpInfo {
        foreach ($v in $script:HoldExits.Values) { if ($v -isnot [string] -and $v.Ip -eq $Ip) { return $v } }
        throw "в тесте нет адреса $Ip"
    }
    function New-HoldIdentity([string]$Dir, [string]$Name, $Values, $Learned, $Pin) {
        [void][IO.Directory]::CreateDirectory($Dir)
        $p = [ordered]@{ account = 'di'; values = $Values }
        if ($Learned) { $p['learned'] = @($Learned) }
        $p['sessionId'] = 'hold0001'; $p['n'] = 1
        $doc = [ordered]@{ proxy = $p }
        if ($Pin) { $doc['proxyPin'] = $Pin }
        $doc['config'] = [ordered]@{ timezone = 'Asia/Jakarta' }
        [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
    }

    It 'мелкий провайдер под фильтром не держится — привязка не на него, а на следующий IP' {
        $ProfilesDir = Join-Path $TestDrive 'ids-h1'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-HoldIdentity $ProfilesDir 'h1' ([ordered]@{ country = 'id' })
        $script:HoldExits = @{
            'hold00011' = (New-TestInfo '103.10.1.1' -Asn 152396 -Region 'Banten')
            'hold00012' = (New-TestInfo '180.241.1.1' -Asn 7713 -Region 'Jakarta')
        }
        # AS152396 дал IP один раз из двух, AS7713 — оба.
        $script:HoldFilters = @{ 'state.banten;asn.152396' = 1; 'asn.152396' = 0; 'state.jakarta;asn.7713' = 2 }
        $s = Resolve-IdentityProxySession 'h1'
        $s.Ip | Should Be '180.241.1.1'
        $s.Learned['asn'] | Should Be '7713'
        $s.Learned['state'] | Should Be 'jakarta'
        ($s.Attempts[0].Problems -join ' ') | Should Match 'AS152396 под фильтром нестабилен: IP выданы в 1 из 2'
    }
    It 'под регион IP не держатся, под провайдера — держатся: закрепляется только провайдер' {
        $ProfilesDir = Join-Path $TestDrive 'ids-h2'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-HoldIdentity $ProfilesDir 'h2' ([ordered]@{ country = 'id' })
        $script:HoldExits = @{ 'hold00011' = (New-TestInfo '180.241.2.2' -Asn 7713 -Region 'Bali') }
        $script:HoldFilters = @{ 'state.bali;asn.7713' = 0; 'asn.7713' = 2 }
        $s = Resolve-IdentityProxySession 'h2'
        $s.Ip | Should Be '180.241.2.2'
        @($s.Learned.Keys) | Should Be @('asn')
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'h2.json')
        @($doc['proxy']['learned']) | Should Be @('asn')
        $doc['proxyPin']['region'] | Should Be 'Bali'
    }
    It 'сеть университета или госучреждения новую привязку не получает' {
        $ProfilesDir = Join-Path $TestDrive 'ids-h3'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-HoldIdentity $ProfilesDir 'h3' ([ordered]@{ country = 'id' })
        $uni = New-TestInfo '203.6.149.231' -Asn 55684 -Region 'Central Java'
        $uni.AsnOrg = 'Universitas Sebelas Maret'
        $gov = New-TestInfo '103.20.1.1' -Asn 64000 -Region 'Jakarta'
        $gov.AsnOrg = 'Dinas Komunikasi dan Informatika Pemerintah Provinsi'
        $script:HoldExits = @{ 'hold00011' = $uni; 'hold00012' = $gov; 'hold00013' = (New-TestInfo '180.241.3.3' -Asn 7713 -Region 'Jakarta') }
        $script:HoldFilters = @{ 'state.jakarta;asn.7713' = 2 }
        $s = Resolve-IdentityProxySession 'h3'
        $s.Ip | Should Be '180.241.3.3'
        ($s.Attempts[0].Problems -join ' ') | Should Match 'учебная сеть \(Universitas Sebelas Maret\)'
        ($s.Attempts[1].Problems -join ' ') | Should Match 'госсеть'
        Get-ProxyNetworkProblem (New-TestInfo '1.1.1.1') | Should BeNullOrEmpty
        $h = New-TestInfo '1.1.1.2'; $h.AsnOrg = 'IDCloudHost Hosting'
        Get-ProxyNetworkProblem $h | Should Match 'хостинг'
    }
    It 'SOCKS закрыл соединение под суженным фильтром — как 503: повтор, потом регион выпадает' {
        $ProfilesDir = Join-Path $TestDrive 'ids-h4'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-HoldIdentity $ProfilesDir 'h4' ([ordered]@{ country = 'id'; asn = '152396'; state = 'banten' }) @('asn', 'state') `
            ([ordered]@{ country = 'ID'; asn = @(152396); region = 'Banten'; lat = -6.1; lon = 106.1; radiusKm = 75 })
        $script:HoldExits = @{ 'hold00011' = 'curl: (97) connection to proxy closed'; 'hold00012' = 'curl: (97) connection to proxy closed'
                               'hold00013' = (New-TestInfo '103.10.4.4' -Asn 152396 -Lat -6.12 -Lon 106.15 -Region 'Banten') }
        $s = Resolve-IdentityProxySession 'h4'
        $s.Ip | Should Be '103.10.4.4'
        $s.DroppedState | Should Be 'banten'
        $s.Spec.Username | Should BeExactly 'user__cr.id;asn.152396;sessid.hold00013;sessttl.120'
    }
    It 'обрыв SOCKS только по стране — не «нет IP», а следующая метка' {
        $ProfilesDir = Join-Path $TestDrive 'ids-h5'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        New-HoldIdentity $ProfilesDir 'h5' ([ordered]@{ country = 'id' })
        $script:HoldExits = @{ 'hold00011' = 'curl: (97) connection to proxy closed'; 'hold00012' = 'curl: (97) connection to proxy closed'
                               'hold00013' = (New-TestInfo '180.241.5.5' -Asn 7713 -Region 'Jakarta') }
        $script:HoldFilters = @{ 'state.jakarta;asn.7713' = 2 }
        (Resolve-IdentityProxySession 'h5').Ip | Should Be '180.241.5.5'
    }
}

Describe 'Привязка: базы координат расходятся (Telkom: ip-api — Медан, GeoIP — Джакарта)' {
    # Сведения как у Get-ProxyIpInfo с ответом ip-api: Lat/Lon — ip-api, GeoLat/GeoLon — GeoIP.
    function New-SplitInfo([string]$Ip, [double]$Lat, [double]$Lon, [double]$GeoLat, [double]$GeoLon, [string]$Region = 'North Sumatra', [string]$Source = 'ip-api') {
        $i = New-TestInfo $Ip -Lat $Lat -Lon $Lon -Region $Region
        $i | Add-Member -NotePropertyName GeoLat -NotePropertyValue $GeoLat
        $i | Add-Member -NotePropertyName GeoLon -NotePropertyValue $GeoLon
        $i | Add-Member -NotePropertyName CoordSource -NotePropertyValue $Source
        return $i
    }
    $medanByApi = New-SplitInfo '110.137.9.59' 3.595 98.672 -6.21 106.85
    $oldPin = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(7713); lat = 2.9595; lon = 99.0687; radiusKm = 75 })

    It 'новая привязка запоминает источник точки; текст туда и обратно' {
        $pin = New-ProxyPinFromInfo $medanByApi $null 75
        $pin.CoordSource | Should Be 'ip-api'
        $pin.Lat | Should Be 3.595
        (ConvertFrom-ProxyPinText (Format-ProxyPinText $pin)).CoordSource | Should Be 'ip-api'
        (ConvertFrom-ProxyPin $pin)['coordSource'] | Should Be 'ip-api'
        { ConvertTo-ProxyPin ([ordered]@{ lat = 1; lon = 1; coordSource = 'maxmind' }) } | Should Throw
    }
    It 'точка привязки по ip-api сверяется с ip-api, а не с GeoIP (раньше было «1336 км»)' {
        $pin = New-ProxyPinFromInfo (New-SplitInfo '180.241.90.249' 3.5952 98.6722 2.9595 99.0687) $null 75
        @(Test-ProxyPin $pin $medanByApi).Count | Should Be 0
    }
    It 'старая привязка без источника — по GeoIP; регион ip-api совпал с закреплённым state — не отбраковывать' {
        # 36.82.47.245: GeoIP Медан, точка привязки — Пематангсиантар, 84 км.
        $i = New-SplitInfo '36.82.47.245' 3.595 98.672 3.60 98.67
        $problems = @(Test-ProxyPin $oldPin $i 75)
        ($problems -join ' ') | Should Match 'точка по GeoIP'
        @(Test-ProxyPin $oldPin $i 75 'northsumatra').Count | Should Be 0
        $withRegion = ConvertTo-ProxyPin ([ordered]@{ country = 'ID'; asn = @(7713); region = 'North Sumatra'; lat = 2.9595; lon = 99.0687; radiusKm = 75 })
        @(Test-ProxyPin $withRegion $i 75).Count | Should Be 0
    }
    It 'другой регион и далеко — отбраковка с указанием источника' {
        $pin = New-ProxyPinFromInfo $medanByApi $null 75
        $jakarta = New-SplitInfo '36.68.1.1' -6.2 106.8 -6.2 106.8 'Jakarta'
        (@(Test-ProxyPin $pin $jakarta 75 'northsumatra') -join ' ') | Should Match 'км от привязки.*точка по ip-api'
    }
    It 'ip-api не ответил — сверка по тому, что есть (GeoIP), с пометкой' {
        $pin = New-ProxyPinFromInfo $medanByApi $null 75
        $geoOnly = New-SplitInfo '110.137.9.59' -6.21 106.85 -6.21 106.85 '' 'GeoIP'
        $geoOnly.Region = $null
        (@(Test-ProxyPin $pin $geoOnly 75) -join ' ') | Should Match 'точка по GeoIP'
    }

    $ProxyAccountsFile = New-TestAccountsFile (Join-Path $TestDrive 'acc-geo') ([ordered]@{
        di = [ordered]@{ server = 'socks5://gw.example.com:824'; username = 'user__cr.{country}[;state.{state}][;asn.{asn}];sessid.{session}'; password = 'pw' }
    }) ([ordered]@{ maxTries = 3; onlineCheck = $false })
    $script:GeoExits = @{}
    Mock Get-ProxyExitIp { [pscustomobject]@{ Ip = $script:GeoExits[$Proxy.Label].Ip; Ms = 5; Service = 'mock'; IPv6 = $false } }
    Mock Get-ProxyIpInfo { foreach ($v in $script:GeoExits.Values) { if ($v.Ip -eq $Ip) { return $v } } }

    It 'старая привязка: точка пересчитывается по ip-api при удачной проверке, журнал пишет источник' {
        $ProfilesDir = Join-Path $TestDrive 'ids-geo'
        $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
        $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        $doc = [ordered]@{
            proxy = [ordered]@{ account = 'di'; values = [ordered]@{ country = 'id'; asn = '7713'; state = 'northsumatra' }; learned = @('asn', 'state'); sessionId = 'geo00001'; n = 1 }
            proxyPin = [ordered]@{ country = 'ID'; asn = @(7713); lat = 2.9595; lon = 99.0687; radiusKm = 75; timezone = 'Asia/Jakarta' }
            config = [ordered]@{ timezone = 'Asia/Jakarta' }
        }
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'g1.json'), (ConvertTo-IdentityText $doc))
        $script:GeoExits = @{ 'geo000011' = (New-SplitInfo '36.82.47.245' 3.595 98.672 3.60 98.67) }
        $s = Resolve-IdentityProxySession 'g1'
        $s.Ip | Should Be '36.82.47.245'
        $s.PointMoved | Should Match '2\.9595'
        ($s.Warnings -join ' ') | Should Match 'пересчитана по ip-api'
        $pin = (Read-ProfileDocument (Join-Path $ProfilesDir 'g1.json'))['proxyPin']
        $pin['coordSource'] | Should Be 'ip-api'
        $pin['lat'] | Should Be 3.595
        $pin['region'] | Should Be 'North Sumatra'
        $e = @(Read-ProxyJournal 0 $ProxyJournalPath)[-1]
        $e.geo | Should Be 'ip-api'
        $e.region | Should Be 'North Sumatra'
        # Дальше IP, у которого GeoIP — Джакарта, а ip-api — Медан, подходит.
        $script:GeoExits = @{ 'geo000012' = $medanByApi }
        (Resolve-IdentityProxySession 'g1' -NewIp).Ip | Should Be '110.137.9.59'
    }
}

Describe 'База адресов (журнал IP): повторы IP' {
    It 'Find-IpUses: другие личности и туннели с тем же IP, свои записи и неудачные — не в счёт' {
        $e = @(
            [pscustomobject]@{ t = '2026-12-01 10:00:00'; name = 'a'; ip = '1.2.3.4'; ok = $true }
            [pscustomobject]@{ t = '2026-12-02 10:00:00'; name = 'a'; ip = '1.2.3.4'; ok = $true }
            [pscustomobject]@{ t = '2026-12-03 10:00:00'; name = ''; tunnel = 'nl'; ip = '1.2.3.4'; ok = $true }
            [pscustomobject]@{ t = '2026-12-03 11:00:00'; name = 'b'; tunnel = 'nl'; ip = '1.2.3.4'; ok = $true }
            [pscustomobject]@{ t = '2026-12-04 10:00:00'; name = 'c'; ip = '1.2.3.4'; ok = $false }
            [pscustomobject]@{ t = '2026-12-04 10:00:00'; name = 'd'; ip = '9.9.9.9'; ok = $true }
        )
        $u = @(Find-IpUses '1.2.3.4' 'b' '' $e)
        @($u | ForEach-Object { "$($_.Kind):$($_.Subject):$($_.Count)" }) -join ',' | Should Be 'identity:a:2,tunnel:nl:1'
        $u[0].First | Should Be '2026-12-01 10:00:00'
        $u[0].Last | Should Be '2026-12-02 10:00:00'
        @(Find-IpUses '1.2.3.4' '' 'nl' $e | ForEach-Object { $_.Subject }) -join ',' | Should Be 'a'
        @(Find-IpUses '5.5.5.5' 'x' '' $e).Count | Should Be 0
        Format-IpUses '1.2.3.4' $u | Should Be 'IP 1.2.3.4 уже встречался: у личности «a» (2026-12-02), у туннеля nl (2026-12-03)'
        Format-IpUses '1.2.3.4' @() | Should BeNullOrEmpty
    }
}