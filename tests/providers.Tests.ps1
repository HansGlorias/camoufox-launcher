#Requires -Version 5.1
<#
    Тесты встроенных поставщиков, учёток без ручного JSON, строк для
    копирования, пачки личностей и папок (Pester 3.4). Всё на диск — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine

function New-DiAccount([string]$Login = 'abc123', [string]$Password = 'p@ss:w/rd', [string]$Protocol = 'socks5') {
    return [ordered]@{ provider = 'dataimpulse'; login = $Login; password = $Password; protocol = $Protocol }
}

Describe 'Адаптер DataImpulse' {
    It 'шлюз и порт по протоколу, хвост логина из кода' {
        $a = ConvertTo-ProxyAccount 'di' (New-DiAccount)
        @($a.Errors).Count | Should Be 0
        $a.Server | Should Be 'socks5://gw.dataimpulse.com:824'
        $a.Ttl | Should Be 120
        $a.Verified | Should Be $true
        (ConvertTo-ProxyAccount 'di' (New-DiAccount -Protocol 'http')).Server | Should Be 'http://gw.dataimpulse.com:823'
    }
    It 'сборка логина: все параметры и метка сеанса' {
        $a = ConvertTo-ProxyAccount 'di' (New-DiAccount)
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'di'; values = [ordered]@{ country = 'id'; state = 'jakarta'; city = 'jakarta'; asn = '9340' }; sessionId = 'abcd1234'; n = 3 })
        $spec = Get-ProxyRefSpec $ref $a 3
        $spec.Username | Should BeExactly 'abc123__cr.id;state.jakarta;city.jakarta;asn.9340;sessid.abcd12343;sessttl.120'
        $spec.Password | Should BeExactly 'p@ss:w/rd'
        $spec.Host | Should Be 'gw.dataimpulse.com'
        $spec.Port | Should Be 824
    }
    It 'пустые параметры выкидываются, даже страна' {
        $a = ConvertTo-ProxyAccount 'di' (New-DiAccount)
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'di'; values = [ordered]@{ country = 'ph'; asn = '4775' }; sessionId = 'abcd1234' })
        (Get-ProxyRefSpec $ref $a 1).Username | Should BeExactly 'abc123__cr.ph;asn.4775;sessid.abcd12341;sessttl.120'
        $none = ConvertTo-ProxyRef ([ordered]@{ account = 'di'; sessionId = 'abcd1234' })
        (Get-ProxyRefSpec $none $a 1).Username | Should BeExactly 'abc123__sessid.abcd12341;sessttl.120'
    }
    It 'пароль не шаблон: фигурные скобки в пароле не ломают учётку' {
        $a = ConvertTo-ProxyAccount 'di' (New-DiAccount -Password 'a{b}[c]')
        @($a.Errors).Count | Should Be 0
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'di'; values = [ordered]@{ country = 'id' }; sessionId = 'abcd1234' })
        (Get-ProxyRefSpec $ref $a 1).Password | Should BeExactly 'a{b}[c]'
    }
    It 'ошибки: нет логина, лишнее поле, ttl больше максимума, неизвестный протокол и поставщик' {
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'dataimpulse'; password = 'p' })).Errors -join ' ' | Should Match 'логин'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'dataimpulse'; login = 'l'; password = 'p'; usename = 1 })).Errors -join ' ' | Should Match 'usename'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'dataimpulse'; login = 'l'; password = 'p'; ttl = 500 })).Errors -join ' ' | Should Match '120'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'dataimpulse'; login = 'l'; password = 'p'; protocol = 'https' })).Errors -join ' ' | Should Match 'protocol'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'oxy'; login = 'l'; password = 'p' })).Errors -join ' ' | Should Match 'неизвестен'
        (ConvertTo-ProxyAccount 'x' ([ordered]@{ provider = 'dataimpulse'; login = 'a b'; password = 'p' })).Errors -join ' ' | Should Match 'пробелов'
    }
    It 'автопривязка видит asn и state в хвосте адаптера; NodeMaven помечен непроверенным' {
        $a = ConvertTo-ProxyAccount 'di' (New-DiAccount)
        $info = [pscustomobject]@{ Asn = 9340; Region = 'West Java' }
        $add = Get-ProxyAutoValues (ConvertFrom-ProxyRefText '@di country=id') $a $info
        @($add.Keys) | Should Be @('asn', 'state')
        $nm = ConvertTo-ProxyAccount 'nm' ([ordered]@{ provider = 'nodemaven'; login = 'u'; password = 'p' })
        @($nm.Errors).Count | Should Be 0
        $nm.Verified | Should Be $false
        $nm.Note | Should Match 'НЕ ПРОВЕРЕН'
    }
}

Describe 'Поставщики данными: поля, сборка, разбор строки из кабинета' {
    $ProxyProvidersFile = Join-Path $TestDrive 'prov\my-proxy-providers.json'
    $ProxyAccountsFile = Join-Path $TestDrive 'prov\proxy-accounts.json'

    It 'готовые пресеты читаются из presets\proxy-providers.json без ошибок' {
        $all = Read-ProxyProviders
        @($all.Errors).Count | Should Be 0
        @($all.Builtin) | Should Be @('dataimpulse', 'nodemaven')
        foreach ($p in $all.Providers.Values) { @($p.Errors).Count | Should Be 0 }
        (Get-ProxyProvider 'dataimpulse').Suffix | Should BeExactly '__[cr.{country};][state.{state};][city.{city};][asn.{asn};]sessid.{session};sessttl.{ttl}'
    }
    It 'NodeMaven из полей даёт тот же логин, что прежний зашитый хвост' {
        $nm = ConvertTo-ProxyAccount 'nm' ([ordered]@{ provider = 'nodemaven'; login = 'u'; password = 'p' })
        @($nm.Errors).Count | Should Be 0
        $old = 'u[-country-{country}][-region-{state}][-city-{city}][-isp-{isp}]-sid-{session}-ttl-{ttl}m'
        foreach ($vals in @([ordered]@{ country = 'id'; state = 'jakarta'; isp = 'telkom' }, [ordered]@{ country = 'ph' }, [ordered]@{})) {
            $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'nm'; values = $vals; sessionId = 'abcd1234'; n = 2 })
            $want = Expand-ProxyTemplate $old (Get-ProxyTemplateValues $ref $nm 'abcd12342')
            (Get-ProxyRefSpec $ref $nm 2).Username | Should BeExactly $want
        }
        $nm.Server | Should Be 'socks5://gate.nodemaven.com:1080'
    }
    It 'разбор строки DataImpulse: шлюз, порт, логин, пароль, разделители и ключи' {
        $r = ConvertFrom-ProxyProviderSample 'abc123__cr.id;state.jakarta;asn.9340;sessid.xyz;sessttl.60:p4ss@gw.dataimpulse.com:824'
        $r.Error | Should BeNullOrEmpty
        $r.Login | Should Be 'abc123'
        $r.Password | Should Be 'p4ss'
        $r.Key | Should Be 'dataimpulse-2'
        $v = $r.Value
        $v['host'] | Should Be 'gw.dataimpulse.com'
        $v['loginSep'] | Should Be '__'; $v['paramSep'] | Should Be ';'; $v['kvSep'] | Should Be '.'
        $v['names']['country'] | Should Be 'cr'; $v['names']['state'] | Should Be 'state'; $v['names']['asn'] | Should Be 'asn'
        $v['names']['session'] | Should Be 'sessid'; $v['names']['ttl'] | Should Be 'sessttl'
        $v['ttl'] | Should Be 60
        $r.Values['country'] | Should Be 'id'
        # Разобранный поставщик собирает тот же логин.
        $d = ConvertTo-ProxyProviderDef 'x' $v
        @($d.Errors).Count | Should Be 0
        $d.Suffix | Should BeExactly '__[cr.{country};][state.{state};][asn.{asn};]sessid.{session};sessttl.{ttl}'
    }
    It 'разбор строки NodeMaven-вида: один разделитель для всего, срок с единицей' {
        $r = ConvertFrom-ProxyProviderSample 'socks5://nm_user-country-id-region-jakarta-sid-a1b2c3-ttl-60m:secret@gate.nodemaven.com:1080'
        $r.Error | Should BeNullOrEmpty
        $r.Login | Should Be 'nm_user'
        $r.Protocol | Should Be 'socks5'
        $v = $r.Value
        $v['loginSep'] | Should Be '-'; $v['paramSep'] | Should Be '-'; $v['kvSep'] | Should Be '-'
        $v['names']['country'] | Should Be 'country'; $v['names']['state'] | Should Be 'region'; $v['names']['session'] | Should Be 'sid'
        $v['ttl'] | Should Be 60; $v['ttlSuffix'] | Should Be 'm'
        $v['ports']['socks5'] | Should Be 1080
        $acc = ConvertTo-ProviderProxyAccount (New-BlankProxyAccount 'n') ([ordered]@{ provider = 'n'; login = $r.Login; password = $r.Password }) (ConvertTo-ProxyProviderDef 'n' $v)
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'n'; values = [ordered]@{ country = 'id'; state = 'jakarta' }; sessionId = 'a1b2c'; n = 3 })
        (Get-ProxyRefSpec $ref $acc 3).Username | Should BeExactly 'nm_user-country-id-region-jakarta-sid-a1b2c3-ttl-60m'
    }
    It 'хост:порт:логин:пароль и строка без метки — липкость портами, хвостовой разделитель срезается' {
        $r = ConvertFrom-ProxyProviderSample 'gw.dataimpulse.com:10000:abc123__cr.id:pw'
        $r.Error | Should BeNullOrEmpty
        $r.Login | Should Be 'abc123'
        $r.Value['sticky'] | Should Be 'ports'
        $r.Value['stickyPorts'] | Should Be '10000-10000'
        ($r.Notes -join ' ') | Should Match 'диапазон'
        $v = $r.Value; $v['stickyPorts'] = '10000-10099'
        $p = ConvertTo-ProxyProviderDef 'dip' $v
        @($p.Errors).Count | Should Be 0
        $acc = ConvertTo-ProviderProxyAccount (New-BlankProxyAccount 'dip') ([ordered]@{ provider = 'dip'; login = 'abc123'; password = 'pw' }) $p
        $acc.PortFrom | Should Be 10000
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'dip'; values = [ordered]@{ country = 'id' }; sessionId = 'ssss'; n = 1 })
        $spec = Get-ProxyRefSpec $ref $acc 1 10005
        $spec.Username | Should BeExactly 'abc123__cr.id'
        $spec.Port | Should Be 10005
        $none = ConvertTo-ProxyRef ([ordered]@{ account = 'dip'; sessionId = 'ssss'; n = 1 })
        (Get-ProxyRefSpec $none $acc 1 10005).Username | Should BeExactly 'abc123'
        (ConvertFrom-ProxyProviderSample 'мусор').Error | Should Match 'не разобрал'
    }
    It 'свой поставщик: сохранить, учётка на него, свой поверх готового, удалить' {
        $v = New-ProxyProviderValue @{ Title = 'Мой'; Host = 'proxy.example.com'; Port_socks5 = '5000'; LoginSep = '-'; ParamSep = '-'; KvSep = '-'
            Key_country = 'cc'; Key_session = 'session'; Key_ttl = 'lifetime'; ttl = '10'; TtlSuffix = ''; Sticky = 'session' }
        [void](Save-ProxyProvider 'mine' $v)
        (Get-ProxyProvider 'mine').Source | Should Be 'local'
        [void](Save-ProxyAccount 'acc1' ([ordered]@{ provider = 'mine'; login = 'me'; password = 'pw' }))
        $a = Get-ProxyAccount 'acc1'
        $ref = ConvertTo-ProxyRef ([ordered]@{ account = 'acc1'; values = [ordered]@{ country = 'id' }; sessionId = 'qqqq'; n = 1 })
        (Get-ProxyRefSpec $ref $a 1).Username | Should BeExactly 'me-cc-id-session-qqqq1-lifetime-10'
        { Remove-ProxyProvider 'mine' } | Should Throw 'acc1'
        { Remove-ProxyProvider 'dataimpulse' } | Should Throw 'готовый'
        # Поправленный NodeMaven поверх готового; удаление возвращает готовый.
        $nm = (Get-ProxyProvider 'nodemaven').Value
        $copy = ConvertTo-DeepHashtable $nm; $copy['ports'] = [ordered]@{ socks5 = 1081; http = 8080 }; $copy['verified'] = $true
        [void](Save-ProxyProvider 'nodemaven' $copy)
        (Get-ProxyProvider 'nodemaven').Source | Should Be 'override'
        (ConvertTo-ProxyAccount 'n' ([ordered]@{ provider = 'nodemaven'; login = 'u'; password = 'p' })).Server | Should Be 'socks5://gate.nodemaven.com:1081'
        Remove-ProxyProvider 'nodemaven'
        (Get-ProxyProvider 'nodemaven').Source | Should Be 'builtin'
        Test-Path "$ProxyProvidersFile.bak" | Should Be $true
    }
    It 'ошибки полей и предпросмотр' {
        $bad = ConvertTo-ProxyProviderDef 'b' ([ordered]@{ host = 'http://x:1'; ports = [ordered]@{ socks5 = 70000 }; loginSep = ' '; names = [ordered]@{ session = '' } })
        ($bad.Errors -join ' ') | Should Match 'шлюз'
        ($bad.Errors -join ' ') | Should Match 'порт socks5'
        ($bad.Errors -join ' ') | Should Match 'loginSep'
        ($bad.Errors -join ' ') | Should Match 'метки сеанса'
        $pv = Get-ProxyProviderPreview (Get-ProxyProvider 'dataimpulse').Value 'abc'
        $pv.Line | Should BeExactly 'socks5://abc__cr.id;state.jakarta;asn.7713;sessid.abc123;sessttl.120:PASS@gw.dataimpulse.com:824'
        @($pv.Unsupported) | Should Be @('провайдер (ISP)')
        # Только http: предпросмотр и учётка берут его, а не socks5.
        $h = (ConvertFrom-ProxyProviderSample 'http://user__cr.id;sessid.abc123;sessttl.30:pw@127.0.0.1:18090').Value
        $pv = Get-ProxyProviderPreview $h 'user'
        @($pv.Errors).Count | Should Be 0
        $pv.Line | Should BeExactly 'http://user__cr.id;sessid.abc123;sessttl.30:PASS@127.0.0.1:18090'
    }
    It 'старые учётки читаются как раньше: provider и server/username' {
        (ConvertTo-ProxyAccount 'di' (New-DiAccount)).Username | Should BeExactly 'abc123__[cr.{country};][state.{state};][city.{city};][asn.{asn};]sessid.{session};sessttl.{ttl}'
        $own = ConvertTo-ProxyAccount 'own' ([ordered]@{ server = 'http://h.example:8000'; username = 'u-{country}-s-{session}'; password = 'pw' })
        @($own.Errors).Count | Should Be 0
        $own.Provider | Should BeNullOrEmpty
    }
}

Describe 'Учётки без ручного JSON' {
    $ProxyAccountsFile = Join-Path $TestDrive 'presets\proxy-accounts.json'
    $ProfilesDir = Join-Path $TestDrive 'ids'
    [void][IO.Directory]::CreateDirectory($ProfilesDir)

    It 'добавить: файл создаётся, учётка читается; ошибочная не пишется' {
        $v = New-ProxyAccountValue @{ Provider = 'dataimpulse'; Login = ' abc '; Password = 'pw'; Protocol = 'http' }
        $v['login'] | Should Be 'abc'
        [void](Save-ProxyAccount 'di' $v)
        (Get-ProxyAccount 'di').Server | Should Be 'http://gw.dataimpulse.com:823'
        { Save-ProxyAccount 'bad' (New-ProxyAccountValue @{ Provider = 'dataimpulse'; Login = ''; Password = 'pw' }) } | Should Throw 'логин'
        (Read-ProxyAccounts).Accounts.Contains('bad') | Should Be $false
        Get-FreeProxyAccountName 'di' | Should Be 'di-2'
    }
    It 'свой шаблон из формы' {
        $v = New-ProxyAccountValue @{ Provider = 'custom'; Server = 'http://h.example:8000'; Username = 'u-{country}-s-{session}'; Password = 'pw'; Ttl = 30 }
        [void](Save-ProxyAccount 'own' $v)
        $a = Get-ProxyAccount 'own'
        $a.ProviderTitle | Should Be 'свой шаблон'
        $a.Ttl | Should Be 30
    }
    It 'новый пароль сразу действует на личности; удалить используемую учётку нельзя' {
        $doc = [ordered]@{ proxy = [ordered]@{ account = 'di'; values = [ordered]@{ country = 'id' }; sessionId = 'abcd1234'; n = 1 }; config = [ordered]@{ timezone = 'Asia/Jakarta' } }
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'u1.json'), (ConvertTo-IdentityText $doc))
        [void](Save-ProxyAccount 'di' (New-ProxyAccountValue @{ Provider = 'dataimpulse'; Login = 'abc'; Password = 'new-pw'; Protocol = 'socks5' }))
        (Get-IdentityProxySession 'u1' 1 '1.2.3.4' $false $null).Spec.Password | Should Be 'new-pw'
        # Перед записью — копия прежнего файла.
        (Read-ProfileDocument "$ProxyAccountsFile.bak")['accounts']['di']['protocol'] | Should Be 'http'
        @(Get-ProxyAccountUsers 'di') | Should Be @('u1')
        { Remove-ProxyAccount 'di' } | Should Throw 'u1'
        Remove-ProxyAccount 'own'
        (Read-ProxyAccounts).Accounts.Contains('own') | Should Be $false
    }
    It 'проверка учётки: 407 — понятная ошибка; удача — IP и сведения' {
        Mock Get-ProxyExitIp { $ex = New-Object Exception 'response 407'; $ex.Data['kind'] = 'auth'; throw $ex }
        $r = Test-ProxyAccountLive 'di' 'id'
        $r.Ok | Should Be $false
        $r.Error | Should Match '407'
        Mock Get-ProxyExitIp { [pscustomobject]@{ Ip = '202.159.20.1'; Ms = 9; Service = 'mock'; IPv6 = $false } }
        Mock Get-ProxyIpInfo { [pscustomobject]@{ Ip = $Ip; Country = 'ID'; Asn = 9340; AsnOrg = 'INDO Internet'; Region = 'Jakarta'; City = 'Jakarta'; Hosting = $false; Mobile = $false } }
        $r = Test-ProxyAccountLive 'di' 'id'
        $r.Ok | Should Be $true
        $r.Text | Should Match 'AS9340'
        Test-Path (Join-Path $ProfilesDir '.proxy-journal.log') | Should Be $false
    }
}

Describe 'Строки для копирования' {
    $ProxyAccountsFile = Join-Path $TestDrive 'lines\proxy-accounts.json'
    [void](Save-ProxyAccount 'di' (New-DiAccount))
    [void](Save-ProxyAccount 'dip' ([ordered]@{ server = 'socks5://gw.example.com:{port}'; ports = '10000-10002'; username = 'u__cr.{country}'; password = 'pw' }))
    $ProxyJournalPath = Join-Path $TestDrive 'lines\journal.log'

    It 'N липких строк: свои метки, логин и пароль экранированы только где нужно' {
        $lines = @(Get-ProxyStickyLines 'di' ([ordered]@{ country = 'id'; state = 'jakarta' }) 5)
        $lines.Count | Should Be 5
        @($lines | Select-Object -Unique).Count | Should Be 5
        $lines[0] | Should Match '^socks5://abc123__cr\.id;state\.jakarta;sessid\.[a-z0-9]{10}1;sessttl\.120:p%40ss%3Aw%2Frd@gw\.dataimpulse\.com:824$'
        $spec = ConvertTo-ProxySpec $lines[0]
        $spec.Password | Should BeExactly 'p@ss:w/rd'
        $spec.Username | Should Match ';sessttl\.120$'
    }
    It 'другие форматы' {
        @(Get-ProxyStickyLines 'di' ([ordered]@{ country = 'ph' }) 1 'hpup')[0] | Should Match '^gw\.dataimpulse\.com:824:abc123__cr\.ph;sessid\.\w+;sessttl\.120:p@ss:w/rd$'
        @(Get-ProxyStickyLines 'di' $null 1 'uphp')[0] | Should Match '^abc123__sessid\.\w+;sessttl\.120:p%40ss%3Aw%2Frd@gw\.dataimpulse\.com:824$'
        { Get-ProxyStickyLines 'di' $null 0 } | Should Throw
        { Get-ProxyStickyLines 'di' ([ordered]@{ city = 'quezon city' }) 1 } | Should Throw
    }
    It 'липкость портом: по порту на строку, портов не больше диапазона' {
        $lines = @(Get-ProxyStickyLines 'dip' ([ordered]@{ country = 'id' }) 3)
        @($lines | ForEach-Object { (ConvertTo-ProxySpec $_).Port }) | Should Be @(10000, 10001, 10002)
        { Get-ProxyStickyLines 'dip' ([ordered]@{ country = 'id' }) 4 } | Should Throw '3'
    }
}

Describe 'Папки личностей' {
    $ProfilesDir = Join-Path $TestDrive 'fold'
    $FoldersPath = Join-Path $ProfilesDir '.folders'
    $FavoritesPath = Join-Path $ProfilesDir '.favorites'
    $LastPath = Join-Path $ProfilesDir '.last'
    $BrowserProfilesRoot = Join-Path $TestDrive 'browser'
    $TrashRoot = Join-Path $TestDrive 'trash'
    [void][IO.Directory]::CreateDirectory($ProfilesDir)
    foreach ($n in 'a1', 'a2', 'b1') { [IO.File]::WriteAllText((Join-Path $ProfilesDir "$n.json"), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } }))) }
    Mock Get-IdentityShortcuts { }

    It 'перенос в папку и из папки; опустевшая папка остаётся, пока её не удалят' {
        Set-IdentityFolder @('a1', 'a2') '  ID   тест '
        Get-IdentityFolder 'a1' | Should Be 'ID тест'
        @(Get-FolderNames) | Should Be @('ID тест')
        Set-IdentityFolder @('a1', 'a2') ''
        @(Get-FolderNames) | Should Be @('ID тест')
        (Get-FolderCounts)['ID тест'] | Should Be 0
        Remove-IdentityFolder 'ID тест' | Should Be 0
        Test-Path $FoldersPath | Should Be $false
        { Set-IdentityFolder @('a1') ('x' * 61) } | Should Throw
    }
    It 'переименование папки и слияние' {
        Set-IdentityFolder @('a1', 'a2') 'ID'
        Set-IdentityFolder @('b1') 'PH'
        Rename-IdentityFolder 'ID' 'Индонезия' | Should Be 2
        Get-IdentityFolder 'a2' | Should Be 'Индонезия'
        Rename-IdentityFolder 'PH' 'Индонезия' | Should Be 1
        @(Get-FolderNames) | Should Be @('Индонезия')
        { Rename-IdentityFolder 'нет' 'x' } | Should Throw
    }
    It 'переименование личности уносит папку, удаление убирает' {
        Set-IdentityFolder @('a1') 'ID'
        [void](Rename-Identity 'a1' 'a1-new')
        Get-IdentityFolder 'a1-new' | Should Be 'ID'
        (Get-IdentityFolders).Contains('a1') | Should Be $false
        [void](Remove-Identity 'a1-new')
        (Get-IdentityFolders).Contains('a1-new') | Should Be $false
    }
    It 'папки входят в бэкап' {
        Set-IdentityFolder @('a2') 'ID'
        $ProxyAccountsFile = Join-Path $TestDrive 'none.json'
        $MyPresetsFile = Join-Path $TestDrive 'none2.json'
        $zip = Backup-Identities (Join-Path $TestDrive 'b.zip')
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($zip.Path)
        try { @($z.Entries | ForEach-Object { $_.FullName }) -contains 'identities/.folders' | Should Be $true } finally { $z.Dispose() }
    }
}

Describe 'Пачка личностей (camoucore — мок)' {
    $ProxyAccountsFile = Join-Path $TestDrive 'batch\proxy-accounts.json'
    $ProfilesDir = Join-Path $TestDrive 'batch-ids'
    $FoldersPath = Join-Path $ProfilesDir '.folders'
    [void][IO.Directory]::CreateDirectory($ProfilesDir)
    [void](Save-ProxyAccount 'di' (New-DiAccount))
    [IO.File]::WriteAllText((Join-Path $ProfilesDir 'id-test-2.json'), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
    $script:BatchCalls = @()
    Mock New-GeneratedIdentity {
        $script:BatchCalls += "$Name|$Proxy"
        if ($Progress) { & $Progress 'ход работы' }
        if ($Name -eq 'id-test-4') { throw 'у поставщика нет IP под фильтр (503 NO_RAY)' }
        $doc = [ordered]@{ proxy = (ConvertFrom-ProxyRef (ConvertFrom-ProxyRefText $Proxy)); proxyPin = [ordered]@{ country = 'ID'; asn = @(9340); region = 'Jakarta' }; config = [ordered]@{ timezone = 'Asia/Jakarta' } }
        [IO.File]::WriteAllText((Join-Path $ProfilesDir "$Name.json"), (ConvertTo-IdentityText $doc))
        $bOk = if ($Name -like 'nobrowser*') { $false } else { $true }
        [pscustomobject]@{ Name = $Name; Saved = $true; Ip = '202.159.20.1'; Summary = $null; BrowserOk = $bOk; BrowserError = $(if (-not $bOk) { 'ipify: прокси не принял соединение (proxyConnectFailure)' }) }
    }

    It 'имена продолжают нумерацию, неудачная — в отчёте, остальные создаются и ложатся в папку' {
        $script:BatchLog = @()
        $r = New-IdentityBatch -Account 'di' -Country 'ID' -Count 3 -Prefix 'id-test' -Folder 'ID пачка' -Progress { param($t) $script:BatchLog += $t }
        # Ход работы генерации доходит до вызывающего (и не зацикливается).
        @($script:BatchLog | Where-Object { $_ -match 'ход работы' }).Count | Should Be 3
        @($script:BatchCalls | ForEach-Object { ($_ -split '\|')[0] }) | Should Be @('id-test-3', 'id-test-4', 'id-test-5')
        ($script:BatchCalls[0] -split '\|')[1] | Should Be '@di country=id'
        @($r.Created | ForEach-Object { $_.Name }) | Should Be @('id-test-3', 'id-test-5')
        @($r.Failed | ForEach-Object { $_.Name }) | Should Be @('id-test-4')
        $r.Failed[0].Error | Should Match 'NO_RAY'
        Get-IdentityFolder 'id-test-5' | Should Be 'ID пачка'
        Get-IdentityFolder 'id-test-4' | Should Be ''
        # Второй в пачке — тот же провайдер и регион, что у первого.
        @($r.Created[1].Owners) | Should Be @('id-test-3')
        @($r.Warnings).Count | Should Be 1
    }
    It 'фильтр вручную и проверка аргументов' {
        $script:BatchCalls = @()
        $r = New-IdentityBatch -Account 'di' -Country 'ph' -Values ([ordered]@{ asn = '4775'; city = '' }) -Count 1 -Prefix 'ph-x'
        ($script:BatchCalls[0] -split '\|')[1] | Should Be '@di country=ph asn=4775'
        { New-IdentityBatch -Account 'di' -Country 'id' -Count 0 -Prefix 'x' } | Should Throw
        { New-IdentityBatch -Account 'nope' -Country 'id' -Count 1 -Prefix 'x' } | Should Throw
        { New-IdentityBatch -Account 'di' -Country 'id' -Count 1 -Prefix 'bad/name' } | Should Throw
    }
    It 'браузер не открыл страницы — личность создана, но помечена в отчёте' {
        $r = New-IdentityBatch -Account 'di' -Country 'id' -Count 1 -Prefix 'nobrowser'
        $r.Created[0].BrowserOk | Should Be $false
        $r.Created[0].BrowserError | Should Match 'proxyConnectFailure'
    }
    It 'файл остановки: текущая личность создаётся до конца, остальные — в Skipped' {
        $script:StopPath = Join-Path $TestDrive 'batch.stop'
        $script:BatchCalls = @()
        # Остановку запрашивают во время создания второй личности.
        Mock New-GeneratedIdentity {
            $script:BatchCalls += $Name
            if ($Name -eq 'stop-2') { [IO.File]::WriteAllText($script:StopPath, '') }
            [IO.File]::WriteAllText((Join-Path $ProfilesDir "$Name.json"), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
            [pscustomobject]@{ Name = $Name; Saved = $true; Ip = '202.159.20.1'; Summary = $null; BrowserOk = $true }
        }
        $r = New-IdentityBatch -Account 'di' -Country 'id' -Count 4 -Prefix 'stop' -StopFile $script:StopPath
        @($script:BatchCalls) | Should Be @('stop-1', 'stop-2')
        @($r.Created | ForEach-Object { $_.Name }) | Should Be @('stop-1', 'stop-2')
        @($r.Skipped) | Should Be @('stop-3', 'stop-4')
        @($r.Failed).Count | Should Be 0
    }
}
