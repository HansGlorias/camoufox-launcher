#Requires -Version 5.1
<#
    Тесты меток личностей, закладок проверки, расширений по переключателям и журнала
    IP постоянных прокси и туннелей (launcher\marks.ps1, camoufox-core.ps1,
    proxy-session.ps1) на Pester 3.4. Браузер не запускается, сеть не используется;
    файлы — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript

function New-MarkIdentity([string]$Dir, [string]$Name, $Extra) {
    [void][IO.Directory]::CreateDirectory($Dir)
    $doc = [ordered]@{}
    if ($Extra) { foreach ($k in $Extra.Keys) { $doc[$k] = $Extra[$k] } }
    $doc['config'] = [ordered]@{ timezone = 'Europe/Amsterdam' }
    [IO.File]::WriteAllText((Join-Path $Dir "$Name.json"), (ConvertTo-IdentityText $doc))
}

Describe 'Цветная метка личности' {
    $ProfilesDir = Join-Path $TestDrive 'ids-m'
    $BrowserProfilesRoot = Join-Path $TestDrive 'profiles-m'

    It 'mark читается в сводку; неизвестный цвет — предупреждение, не ошибка' {
        New-MarkIdentity $ProfilesDir 'm1' ([ordered]@{ mark = 'green' })
        New-MarkIdentity $ProfilesDir 'm2' ([ordered]@{ mark = 'cyan' })
        (Get-ProfileSummary (Join-Path $ProfilesDir 'm1.json')).Mark | Should Be 'green'
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'm2.json')
        $s.Mark | Should BeNullOrEmpty
        @($s.Errors).Count | Should Be 0
        ($s.Warnings -join ' ') | Should Match 'mark: цвет метки'
    }
    It 'Set-IdentityMark: поле mark первым в файле, пусто — снимает метку, чужой цвет — ошибка' {
        New-MarkIdentity $ProfilesDir 'm3' ([ordered]@{ switches = [ordered]@{ ublock = $false } })
        (Set-IdentityMark 'm3' 'purple').Saved | Should Be $true
        $doc = Read-ProfileDocument (Join-Path $ProfilesDir 'm3.json')
        @($doc.Keys)[0] | Should Be 'mark'
        $doc['mark'] | Should Be 'purple'
        $doc['switches']['ublock'] | Should Be $false
        (Set-IdentityMark 'm3' '').Saved | Should Be $true
        (Read-ProfileDocument (Join-Path $ProfilesDir 'm3.json')).Contains('mark') | Should Be $false
        { Set-IdentityMark 'm3' 'cyan' } | Should Throw 'нет цвета метки'
    }
    It 'значок с меткой: ICO всех размеров читается System.Drawing, без метки — значок лаунчера' {
        $WindowMarksDir = Join-Path $TestDrive 'marks'
        $path = Get-MarkIconPath 'teal'
        Test-Path -LiteralPath $path | Should Be $true
        Add-Type -AssemblyName System.Drawing
        foreach ($size in 16, 32, 48) {
            $icon = New-Object System.Drawing.Icon($path, $size, $size)
            $icon.Width | Should Be $size
            $bmp = $icon.ToBitmap()
            # Правый нижний угол — цвет метки (#12A594), а не шум.
            $px = $bmp.GetPixel([int]($size * 0.75), [int]($size * 0.75))
            [math]::Abs($px.R - 0x12) -lt 40 -and [math]::Abs($px.G - 0xA5) -lt 40 -and [math]::Abs($px.B - 0x94) -lt 40 | Should Be $true
            $bmp.Dispose(); $icon.Dispose()
        }
        Get-MarkIconPath '' | Should Be $LauncherIcon
    }
    It 'window-mark.json: ID кнопки, значок, название и команда запуска через лаунчер' {
        New-MarkIdentity $ProfilesDir 'm4' ([ordered]@{ mark = 'red' })
        $WindowMarksDir = Join-Path $TestDrive 'marks'
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'm4.json')
        Write-WindowMarkInfo $s
        $info = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $s.BrowserDataDir 'launcher-addons\window-mark.json')))
        $info.aumid | Should Be 'Camoufox.Identity.m4'
        $info.icon | Should Match 'red\.ico$'
        $info.relaunch | Should Match '-Profile "m4"'
    }
    It 'браузер запускается с -new-instance: второй запуск с тем же профилем передаёт ему адреса' {
        New-MarkIdentity $ProfilesDir 'm5' $null
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'm5.json')
        $s.BrowserProfileArgs[0] | Should Be '-new-instance'
        $s.BrowserProfileArgs -contains '-no-remote' | Should Be $false
    }
    It 'адреса в открытый браузер: профиль не открыт — понятная ошибка' {
        New-MarkIdentity $ProfilesDir 'm6' $null
        $s = Get-ProfileSummary (Join-Path $ProfilesDir 'm6.json')
        { Open-IdentityUrlsInBrowser $s @('https://example.com/') } | Should Throw 'не открыт'
    }
}

Describe 'Переключатели по блокам' {
    It 'у каждого переключателя есть блок из $SwitchGroups, новые выключены по умолчанию' {
        foreach ($k in $IdentitySwitches.Keys) { $SwitchGroups.Contains($IdentitySwitches[$k].Group) | Should Be $true }
        $IdentitySwitches['allowCopy'].Default | Should Be $false
        $IdentitySwitches['checkBookmarks'].Default | Should Be $false
        $IdentitySwitches['ublock'].Group | Should Be 'addons'
        $IdentitySwitches['allowCopy'].Group | Should Be 'addons'
    }
}

Describe 'Расширения по переключателю' {
    $ExtraAddonsDir = Join-Path $TestDrive 'xaddons'
    $src = Join-Path $TestDrive 'fake.xpi'
    [IO.File]::WriteAllBytes($src, [byte[]](1, 2, 3, 4, 5))
    $hash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    $ExtraAddons = [ordered]@{ allowCopy = @{ Id = '{test-id}'; Title = 'Test'; Version = '1'; Url = 'https://example.invalid/x.xpi'; Sha256 = $hash } }

    It 'включено — XPI в extensions\<id>.xpi профиля, выключено — убирается' {
        [void][IO.Directory]::CreateDirectory($ExtraAddonsDir)
        Copy-Item $src (Get-ExtraAddonFile 'allowCopy')
        Test-ExtraAddonFile 'allowCopy' | Should Be $true
        $prof = Join-Path $TestDrive 'prof-x'
        Install-ExtraProfileAddons $prof @{ allowCopy = $true }
        Test-Path (Join-Path $prof 'extensions\{test-id}.xpi') | Should Be $true
        Install-ExtraProfileAddons $prof @{ allowCopy = $false }
        Test-Path (Join-Path $prof 'extensions\{test-id}.xpi') | Should Be $false
    }
    It 'файл с другой суммой не считается загруженным' {
        [IO.File]::WriteAllBytes((Get-ExtraAddonFile 'allowCopy'), [byte[]](9, 9))
        Test-ExtraAddonFile 'allowCopy' | Should Be $false
    }
}

Describe 'Закладки сайтов проверки' {
    $ProfilesDir = Join-Path $TestDrive 'ids-b'
    $BrowserProfilesRoot = Join-Path $TestDrive 'profiles-b'
    $WarmupFile = Join-Path $TestDrive 'my-warmup-sites.json'

    It 'готовый список: папка «Проверка», группы IP и отпечатка с адресами' {
        $b = Get-CheckBookmarks
        $b.title | Should Be 'Проверка'
        @($b.groups).Count | Should Be 2
        @($b.groups[0].items | ForEach-Object { $_.url }) -contains 'https://browserleaks.com/ip' | Should Be $true
        @($b.groups[1].items | ForEach-Object { $_.url }) -contains 'https://www.browserscan.net/' | Should Be $true
    }
    It 'свой файл: группа с тем же названием заменяет готовую, новая — добавляется' {
        [IO.File]::WriteAllText($WarmupFile, '{"bookmarks":{"groups":[{"title":"IP и утечки","items":[{"title":"Мой","url":"https://ip.example.com/"}]},{"title":"Свои","items":[{"url":"https://a.example.com/"}]}]}}')
        $b = Get-CheckBookmarks
        @($b.groups).Count | Should Be 3
        $ip = @($b.groups | Where-Object { $_.title -eq 'IP и утечки' })[0]
        @($ip.items).Count | Should Be 1
        $ip.items[0].url | Should Be 'https://ip.example.com/'
        Remove-Item $WarmupFile
    }
    It 'включено — расширение лаунчера с закладками; выключено после включения — удаление папки' {
        New-MarkIdentity $ProfilesDir 'b1' ([ordered]@{ switches = [ordered]@{ checkBookmarks = $true } })
        $plan = Get-LaunchPlan (Join-Path $ProfilesDir 'b1.json')
        $plan.Bookmarks.title | Should Be 'Проверка'
        $plan.ProxyAddon | Should Not BeNullOrEmpty
        New-MarkIdentity $ProfilesDir 'b2' $null
        (Get-LaunchPlan (Join-Path $ProfilesDir 'b2.json')).Bookmarks | Should BeNullOrEmpty
        $marker = Join-Path $BrowserProfilesRoot "b2\$BookmarksMarker"
        [void][IO.Directory]::CreateDirectory((Split-Path $marker))
        [IO.File]::WriteAllText($marker, 'x')
        $plan2 = Get-LaunchPlan (Join-Path $ProfilesDir 'b2.json')
        $plan2.Bookmarks['remove'] | Should Be $true
        $plan2.ProxyAddon | Should Not BeNullOrEmpty
    }
    It 'config.js расширения: CAMOUFOX_BOOKMARKS с папкой и адресами' {
        $dir = Install-ProxyAddon 'zt-bm-test' $null $false (Get-CheckBookmarks)
        try {
            $js = [IO.File]::ReadAllText((Join-Path $dir 'config.js'))
            $js | Should Match 'const CAMOUFOX_BOOKMARKS = \{"title":"Проверка"'
            $js | Should Match 'const CAMOUFOX_PROXY = null'
            (Get-Content (Join-Path $dir 'manifest.json') -Raw) | Should Match '"bookmarks"'
        } finally { Remove-ProxyAddon 'zt-bm-test' }
    }
}

Describe 'Журнал IP постоянных прокси и туннелей' {
    $ProxyJournalPath = Join-Path $TestDrive 'j\.proxy-journal.log'
    $ProxyJournalLockPath = Join-Path $TestDrive 'j\.proxy-journal.lock'
    $info = [pscustomobject]@{ Ip = '45.1.2.3'; Asn = 9009; AsnOrg = 'M247'; Country = 'NL'; City = 'Amsterdam'; Region = 'North Holland'; Lat = 52.37; Lon = 4.9; CoordSource = 'ip-api' }

    It 'запись туннеля и личности: город, провайдер, источник; фильтр по личности и туннелю' {
        [void](Add-IpLogEntry '' 'tunnel' 'nl' $info $true '' 'tunnel')
        [void](Add-IpLogEntry 'p1' 'tunnel' 'nl' $info $true '' 'launch')
        [void](Add-IpLogEntry 'p2' 'proxy' '' $null $false 'прокси не ответил вовремя' 'check')
        $all = @(Get-IpLog '' '')
        $all.Count | Should Be 3
        $all[0].name | Should Be 'p2'
        $all[0].ok | Should Be $false
        @(Get-IpLog '' 'nl').Count | Should Be 2
        $p1 = @(Get-IpLog 'p1' '')
        $p1.Count | Should Be 1
        $p1[0].city | Should Be 'Amsterdam'
        $p1[0].asn | Should Be 9009
        $p1[0].src | Should Be 'launch'
        Format-IpLogSubject $p1[0] | Should Be 'p1 · туннель nl'
        Format-IpLogSubject $all[-1] | Should Be 'туннель nl'
    }
    It 'проверка туннеля без личности не занимает IP для личностей' {
        $entries = @(Read-ProxyJournal 0)
        $col = Test-ProxyJournalCollision @($entries | Where-Object { -not $_.name }) 'x' '' '45.1.2.3'
        $col.Busy | Should BeNullOrEmpty
        $col2 = Test-ProxyJournalCollision $entries 'x' '' '45.1.2.3'
        $col2.Busy.name | Should Be 'p1'
    }
}
