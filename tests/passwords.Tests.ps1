#Requires -Version 5.1
<#
    Тесты паролей браузера (launcher\passwords.ps1, launcher\read-logins.ps1) на Pester 3.4:
    адрес сайта, xlsx без Office, экспорт csv/json/xlsx, выбор файла паролей профиля,
    расшифровка logins.db (образец Firefox 159 в tests\fixtures\rust-logins.zip) и
    logins.json через nss3.dll движка. Без установленного движка расшифровка пропускается.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Add-Type -AssemblyName System.IO.Compression.FileSystem

$EngineDirForTests = Split-Path (Resolve-EngineExe)
$HasEngine = [bool]($EngineDirForTests -and (Test-Path (Join-Path $EngineDirForTests 'nss3.dll')))
$FixtureZip = Join-Path $PSScriptRoot 'fixtures\rust-logins.zip'

function Read-ZipText([string]$Zip, [string]$Entry) {
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try { $r = New-Object IO.StreamReader($z.GetEntry($Entry).Open()); try { return $r.ReadToEnd() } finally { $r.Dispose() } }
    finally { $z.Dispose() }
}

function New-LoginRow([string]$Identity, [string]$Url, [string]$User, [string]$Pass) {
    $d = [datetime]'2026-12-01 10:00'
    return [pscustomobject]@{
        Identity = $Identity; Folder = 'Папка'; Url = $Url; Host = Get-LoginHost $Url; Username = $User; Password = $Pass
        HttpRealm = ''; FormAction = $Url; Guid = '{g-1}'; Created = $d; LastUsed = $d; Changed = $d; TimesUsed = 1
    }
}

Describe 'Пароли: адреса и xlsx' {
    It 'адрес сайта: без схемы и www, нестандартный порт сохраняется' {
        Get-LoginHost 'https://www.claude.ai' | Should Be 'claude.ai'
        Get-LoginHost 'https://example.org:8443/x' | Should Be 'example.org:8443'
        Get-LoginHost 'http://localhost' | Should Be 'localhost'
        Get-LoginHost 'chrome://FirefoxAccounts' | Should Be 'firefoxaccounts'
        Get-LoginHost '' | Should Be ''
    }

    It 'буквы столбцов Excel' {
        Get-XlsxColumn 0 | Should Be 'A'
        Get-XlsxColumn 25 | Should Be 'Z'
        Get-XlsxColumn 26 | Should Be 'AA'
        Get-XlsxColumn 701 | Should Be 'ZZ'
        Get-XlsxColumn 702 | Should Be 'AAA'
    }

    It 'текст для XML: экранирование и без управляющих символов' {
        ConvertTo-XmlText ('a<b>&"' + [char]1 + 'c' + "`t") | Should Be ('a&lt;b&gt;&amp;&quot;c' + "`t")
    }

    It 'экспорт xlsx: два листа, текст без формул, заголовок полужирный, фильтр' {
        $rows = @((New-LoginRow 'p-1' 'https://claude.ai' 'a@example.com' '=1+1'), (New-LoginRow 'p-2' 'https://x.org' 'b' 'пароль "x"'))
        $totp = @([pscustomobject]@{ Identity = 'p-1'; Folder = ''; Site = 'Claude'; Account = 'a'; Secret = 'JBSWY3DPEHPK3PXP'; Uri = 'otpauth://totp/Claude:a?secret=JBSWY3DPEHPK3PXP&issuer=Claude'; Added = '2026-12-06 10:00' })
        $path = Join-Path $TestDrive 'p.xlsx'
        Export-IdentityLogins $rows $path $totp | Should Be 2
        $wb = Read-ZipText $path 'xl/workbook.xml'
        $wb | Should Match 'name="Пароли"'
        $wb | Should Match 'name="2FA"'
        $s1 = [xml](Read-ZipText $path 'xl/worksheets/sheet1.xml')
        $ns = New-Object Xml.XmlNamespaceManager($s1.NameTable); $ns.AddNamespace('m', 'http://schemas.openxmlformats.org/spreadsheetml/2006/main')
        @($s1.SelectNodes('//m:row', $ns)).Count | Should Be 3
        $s1.SelectSingleNode("//m:c[@r='A1']", $ns).GetAttribute('s') | Should Be '1'
        $s1.SelectSingleNode("//m:c[@r='E2']/m:is/m:t", $ns).InnerText | Should Be '=1+1'
        $s1.SelectSingleNode("//m:c[@r='E2']", $ns).GetAttribute('t') | Should Be 'inlineStr'
        @($s1.SelectNodes('//m:f', $ns)).Count | Should Be 0
        $s1.SelectSingleNode('//m:autoFilter', $ns).GetAttribute('ref') | Should Be 'A1:I3'
        (Read-ZipText $path 'xl/worksheets/sheet2.xml') | Should Match 'JBSWY3DPEHPK3PXP'
        [xml](Read-ZipText $path 'xl/styles.xml') | Should Not BeNullOrEmpty
    }

    It 'экспорт csv: столбцы Firefox, кавычки, время в мс; json — все поля и 2FA' {
        $rows = @(New-LoginRow 'p-1' 'https://claude.ai' 'a@example.com' 'x,"y"')
        $csv = Join-Path $TestDrive 'p.csv'
        Export-IdentityLogins $rows $csv $null | Should Be 1
        $lines = [IO.File]::ReadAllLines($csv)
        $lines[0] | Should Be '"url","username","password","httpRealm","formActionOrigin","guid","timeCreated","timeLastUsed","timePasswordChanged","identity","folder"'
        $ms = [string]([DateTimeOffset]::new([datetime]'2026-12-01 10:00').ToUnixTimeMilliseconds())
        $lines[1] | Should Be ('"https://claude.ai","a@example.com","x,""y""","","https://claude.ai","{g-1}","' + $ms + '","' + $ms + '","' + $ms + '","p-1","Папка"')
        [IO.File]::ReadAllBytes($csv)[0] | Should Be ([byte][char]'"')
        $json = Join-Path $TestDrive 'p.json'
        [void](Export-IdentityLogins $rows $json @([pscustomobject]@{ Identity = 'p-1'; Folder = ''; Site = 'S'; Account = ''; Secret = 'X'; Uri = 'otpauth://totp/S?secret=X'; Added = '' }))
        $doc = ConvertFrom-Json ([IO.File]::ReadAllText($json))
        $doc.logins[0].password | Should Be 'x,"y"'
        $doc.logins[0].identity | Should Be 'p-1'
        $doc.totp[0].otpauth | Should Be 'otpauth://totp/S?secret=X'
        { Export-IdentityLogins $rows (Join-Path $TestDrive 'p.txt') $null } | Should Throw 'не поддерживается'
    }

    It 'файл паролей профиля: logins.db или logins.json, при обоих — более новый' {
        $d = Join-Path $TestDrive 'store'
        [void](New-Item -ItemType Directory -Force $d)
        Get-LoginsStoreFile $d | Should BeNullOrEmpty
        [IO.File]::WriteAllText((Join-Path $d 'logins.json'), '{"logins":[{"hostname":"https://a.org"},{"hostname":"https://www.a.org"},{"hostname":"https://b.org"}]}')
        (Get-LoginsStoreFile $d).Name | Should Be 'logins.json'
        $info = Get-LoginsFileInfo $d
        $info.Count | Should Be 3
        $info.Hosts.Count | Should Be 2
        [IO.File]::WriteAllText((Join-Path $d 'logins.db'), 'x')
        (Get-Item (Join-Path $d 'logins.json')).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-5)
        (Get-LoginsStoreFile $d).Name | Should Be 'logins.db'
        (Get-Item (Join-Path $d 'logins.json')).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(5)
        (Get-LoginsStoreFile $d).Name | Should Be 'logins.json'
    }

    It 'logins.db без расшифровки: сайты образца Firefox 159; не база — ошибка' {
        $d = Join-Path $TestDrive 'fx-info'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $d)
        $info = Get-LoginsFileInfo $d
        $info.Error | Should BeNullOrEmpty
        $info.Count | Should Be 2
        ($info.Hosts -join ',') | Should Be 'accounts.example.com,intranet.example.com'
        $bad = Join-Path $TestDrive 'bad-db'
        [void](New-Item -ItemType Directory -Force $bad)
        [IO.File]::WriteAllText((Join-Path $bad 'logins.db'), 'not a database')
        (Get-LoginsFileInfo $bad).Error | Should Not BeNullOrEmpty
    }

    It 'адрес сайта для записи: домен или страница входа -> схема, домен, порт' {
        ConvertTo-LoginOrigin 'outlook.com' | Should Be 'https://outlook.com'
        ConvertTo-LoginOrigin ' https://Login.Live.com/login.srf?x=1 ' | Should Be 'https://login.live.com'
        ConvertTo-LoginOrigin 'http://127.0.0.1:8080/a' | Should Be 'http://127.0.0.1:8080'
        ConvertTo-LoginOrigin 'https://пример.рф/' | Should Be 'https://xn--e1afmkfd.xn--p1ai'
        { ConvertTo-LoginOrigin '' } | Should Throw 'укажите сайт'
        { ConvertTo-LoginOrigin 'intranet' } | Should Throw 'нет точки'
        { ConvertTo-LoginOrigin 'ftp://x.com' } | Should Throw 'не адрес сайта'
    }

    It 'случайный пароль: длина, все группы знаков, без похожих знаков' {
        foreach ($i in 1..20) {
            $p = New-RandomPassword 16
            $p.Length | Should Be 16
            $p | Should MatchExactly '[A-Z]'
            $p | Should MatchExactly '[a-z]'
            $p | Should Match '[0-9]'
            $p | Should Match '[^A-Za-z0-9]'
            $p | Should Not MatchExactly '[0O1lI]'
        }
        (New-RandomPassword 4).Length | Should Be 8
    }

    It 'короткий номер записи — первые 8 знаков guid' {
        Format-LoginId '{3d0b726b-7b70-42d6-a5d7-147211da2840}' | Should Be '3d0b726b'
    }

    It 'личности по охвату: одна, папка, без папки, все' {
        $ids = Join-Path $TestDrive 'ids'
        [void](New-Item -ItemType Directory -Force $ids)
        $ProfilesDir = $ids
        $FoldersPath = Join-Path $ids '.folders'
        foreach ($n in 'a-1', 'a-2', 'b-1') { [IO.File]::WriteAllText((Join-Path $ids "$n.json"), '{}') }
        [IO.File]::WriteAllText($FoldersPath, '{"items":{"a-1":"A","a-2":"A"},"folders":["A"]}')
        (Get-ScopeIdentityNames 'a-2' $null) -join ',' | Should Be 'a-2'
        (Get-ScopeIdentityNames '' 'A') -join ',' | Should Be 'a-1,a-2'
        (Get-ScopeIdentityNames '' '') -join ',' | Should Be 'b-1'
        (Get-ScopeIdentityNames '' $null) -join ',' | Should Be 'a-1,a-2,b-1'
        { Get-ScopeIdentityNames 'zzz' $null } | Should Throw 'нет'
    }
}

Describe 'Пароли: расшифровка через nss3.dll' {
    It 'logins.db Firefox 159: логины, пароли, realm, время' -Skip:(-not $HasEngine) {
        $d = Join-Path $TestDrive 'fx'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $d)
        $r = (Read-BrowserLogins @($d))[$d]
        $r.Error | Should BeNullOrEmpty
        $l = @($r.Logins | Sort-Object hostname)
        $l.Count | Should Be 2
        $l[0].username | Should Be 'bob@example.com'
        $l[0].password | Should Be ('Пароль-' + [char]0xE9 + '-123')
        $l[1].username | Should Be 'admin'
        $l[1].password | Should Be 'x:y"z'
        $l[1].httpRealm | Should Be 'Intranet'
        [long]$l[0].timeCreated | Should BeGreaterThan 1700000000000
    }

    It 'logins.json: запись PK11SDR и чтение; строки по личностям с папкой' -Skip:(-not $HasEngine) {
        $d = Join-Path $TestDrive 'json-prof'
        [void](New-Item -ItemType Directory -Force $d)
        $p = 'п"а,р=ль' + [char]::ConvertFromUtf32(0x1F600)
        $enc = @(Protect-BrowserStrings $d @('user@example.com', $p))
        $enc.Count | Should Be 2
        $doc = [ordered]@{ nextId = 2; logins = @([ordered]@{ id = 1; hostname = 'https://www.example.com'; httpRealm = $null; formSubmitURL = 'https://example.com'; encryptedUsername = $enc[0]; encryptedPassword = $enc[1]; guid = '{1}'; encType = 1; timeCreated = 1796000000000; timeLastUsed = 1796000000000; timePasswordChanged = 1796000000000; timesUsed = 3 }); version = 3 }
        [IO.File]::WriteAllText((Join-Path $d 'logins.json'), (ConvertTo-Json $doc -Depth 5))
        $FoldersPath = Join-Path $TestDrive 'folders-json'
        [IO.File]::WriteAllText($FoldersPath, '{"items":{"pj":"Тест"},"folders":["Тест"]}')
        $res = Get-IdentityLogins @([pscustomobject]@{ Name = 'pj'; BrowserDataDir = $d }, [pscustomobject]@{ Name = 'empty'; BrowserDataDir = (Join-Path $TestDrive 'none') })
        $res.Errors.Count | Should Be 0
        $res.Checked | Should Be 2
        $res.Rows.Count | Should Be 1
        $res.Rows[0].Password | Should Be $p
        $res.Rows[0].Host | Should Be 'example.com'
        $res.Rows[0].Folder | Should Be 'Тест'
        $res.Rows[0].TimesUsed | Should Be 3
    }

    It 'чужой key4.db: ошибка «не расшифровано», без исключения' -Skip:(-not $HasEngine) {
        $a = Join-Path $TestDrive 'fx-a'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $a)
        $b = Join-Path $TestDrive 'other-key'
        [void](New-Item -ItemType Directory -Force $b)
        [void](Protect-BrowserStrings $b @('x'))
        Copy-Item (Join-Path $b 'key4.db') (Join-Path $a 'key4.db') -Force
        $r = (Read-BrowserLogins @($a))[$a]
        $r.Error | Should Match 'ключ|key4'
    }

    It 'запись в logins.db: добавление, правка, удаление; повтор и пустой пароль — отказ' -Skip:(-not $HasEngine) {
        $d = Join-Path $TestDrive 'fx-w'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $d)
        # Образец — профиль после переноса в logins.db (как настоящие профили 159).
        [IO.File]::WriteAllText((Join-Path $d 'prefs.js'), "user_pref(`"signon.storage.rust.active`", true);`n")
        $p = 'Па"роль\' + [char]::ConvertFromUtf32(0x1F600)
        $r = Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://login.live.com'; username = 'тест@outlook.com'; password = $p })
        $r.keyCreated | Should Be $false
        $guid = [string]@($r.results)[0].guid
        $guid | Should Match '^\{[0-9a-f-]{36}\}$'
        Test-Path (Join-Path $d 'logins.db.launcher-backup') | Should Be $true
        { Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://login.live.com'; username = 'тест@outlook.com'; password = 'x' }) } | Should Throw 'уже сохранён'
        { Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://login.live.com'; username = 'u2'; password = '' }) } | Should Throw 'пароль пуст'
        $l = @((Read-BrowserLogins @($d))[$d].Logins | Where-Object { $_.guid -eq $guid })
        $l[0].password | Should Be $p
        $l[0].formSubmitURL | Should Be 'https://login.live.com'
        [void](Invoke-LoginsWriter $d @(@{ op = 'update'; guid = $guid; origin = 'https://account.live.com'; username = 'new' }))
        [void](Invoke-LoginsWriter $d @(@{ op = 'remove'; guid = '{0a4c1ccf-1a51-4788-9e4c-e63d295a961b}' }))
        { Invoke-LoginsWriter $d @(@{ op = 'remove'; guid = '{00000000-0000-0000-0000-000000000000}' }) } | Should Throw 'не найдена'
        $all = @((Read-BrowserLogins @($d))[$d].Logins | Sort-Object hostname)
        $all.Count | Should Be 2
        $all[0].hostname | Should Be 'https://account.live.com'
        $all[0].formSubmitURL | Should Be 'https://account.live.com'
        $all[0].username | Should Be 'new'
        $all[0].password | Should Be $p
        $all[1].username | Should Be 'bob@example.com'
    }

    It 'запись: перенос не выполнен — без logins.json лаунчер завершает его, с записями в logins.json — отказ' -Skip:(-not $HasEngine) {
        $d = Join-Path $TestDrive 'fx-m'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $d)
        $r = Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://a.example.com'; username = 'a'; password = 'b' })
        $r.migrated | Should Be $true
        [IO.File]::ReadAllText((Join-Path $d 'prefs.js')) | Should Match 'user_pref\("signon\.storage\.rust\.active", true\)'
        $j = Join-Path $TestDrive 'fx-j'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $j)
        [IO.File]::WriteAllText((Join-Path $j 'logins.json'), '{"nextId":2,"logins":[{"id":1,"hostname":"https://x.example.com"}]}')
        # Старше logins.db: у logins.db из фикстуры — дата создания фикстуры, а не сегодняшняя.
        (Get-Item (Join-Path $j 'logins.json')).LastWriteTimeUtc = (Get-Item (Join-Path $j 'logins.db')).LastWriteTimeUtc.AddDays(-1)
        { Invoke-LoginsWriter $j @(@{ op = 'add'; origin = 'https://y.example.com'; username = 'y'; password = 'y' }) } | Should Throw 'about:logins'
    }

    It 'запись: новый профиль без ключа — ключ создаётся; браузер открыт — отказ' -Skip:(-not $HasEngine) {
        $d = Join-Path $TestDrive 'fx-k'
        [IO.Compression.ZipFile]::ExtractToDirectory($FixtureZip, $d)
        [IO.File]::WriteAllText((Join-Path $d 'prefs.js'), "user_pref(`"signon.storage.rust.active`", true);`n")
        # Пустой logins.db и чужой key4.db без ключа паролей.
        [void](Invoke-LoginsWriter $d @(@{ op = 'remove'; guid = '{3d0b726b-7b70-42d6-a5d7-147211da2840}' }, @{ op = 'remove'; guid = '{0a4c1ccf-1a51-4788-9e4c-e63d295a961b}' }))
        $b = Join-Path $TestDrive 'fx-k-other'
        [void](New-Item -ItemType Directory -Force $b)
        [void](Protect-BrowserStrings $b @('x'))
        Copy-Item (Join-Path $b 'key4.db') (Join-Path $d 'key4.db') -Force
        $r = Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://k.example.com'; username = 'k'; password = 'пароль' })
        $r.keyCreated | Should Be $true
        Test-Path (Join-Path $d 'key4.db.launcher-backup') | Should Be $true
        $l = @((Read-BrowserLogins @($d))[$d].Logins)
        $l.Count | Should Be 1
        $l[0].password | Should Be 'пароль'
        $lock = [IO.File]::Open((Join-Path $d 'parent.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { { Invoke-LoginsWriter $d @(@{ op = 'add'; origin = 'https://z.example.com'; username = 'z'; password = 'z' }) } | Should Throw 'браузер личности открыт' }
        finally { $lock.Dispose() }
    }

    It 'движка нет — понятная ошибка для каждого профиля' {
        $d = Join-Path $TestDrive 'noeng'
        [void](New-Item -ItemType Directory -Force $d)
        [IO.File]::WriteAllText((Join-Path $d 'logins.json'), '{"logins":[]}')
        $script:ExePath = Join-Path $TestDrive 'no-engine\camoufox.exe'
        try { $r = (Read-BrowserLogins @($d))[$d] } finally { $script:ExePath = $null }
        $r.Error | Should Match 'движок не установлен'
    }
}
