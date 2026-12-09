#Requires -Version 5.1
<#
    Перенос личности (launcher\transfer.ps1) и распознавание VM (Get-MachineVideoInfo) на
    Pester 3.4: видеоадаптеры VirtualBox, VMware, Hyper-V с GPU-P и без, сверка
    оборудования, версии движка, экспорт и импорт между двумя «машинами» (два набора
    каталогов в TestDrive:): профиль браузера без кэша, 2FA через пароль, учётная запись
    прокси, туннель, папка, журналы, пароль, занятые имена, движок новее, удалённые.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
$TransferKdfIterations = 1000

function New-Vc([string]$Name, [string]$Pnp) { [pscustomobject]@{ Name = $Name; PNPDeviceID = $Pnp } }

# Каталоги «машины» $Tag: личности, профили браузера, удалённые, учётные записи, туннели.
# Вызывать точкой: переменные задаются в текущей области.
$UseMachine = {
    param([string]$Tag)
    $root = Join-Path $TestDrive $Tag
    $ProfilesDir = Join-Path $root 'ids'
    $FoldersPath = Join-Path $ProfilesDir '.folders'
    $FavoritesPath = Join-Path $ProfilesDir '.favorites'
    $LastPath = Join-Path $ProfilesDir '.last'
    $TotpPath = Join-Path $ProfilesDir '.2fa'
    $ResultsPath = Join-Path $ProfilesDir '.results'
    $CodeLinksPath = Join-Path $ProfilesDir '.2fa-links'
    $ProxyJournalPath = Join-Path $ProfilesDir '.proxy-journal.log'
    $ProxyJournalLockPath = Join-Path $ProfilesDir '.proxy-journal.lock'
    $BrowserProfilesRoot = Join-Path $root 'profiles'
    $TrashRoot = Join-Path $root 'trash'
    $ProxyAccountsFile = Join-Path $root 'proxy-accounts.json'
    $ProxyProvidersFile = Join-Path $root 'my-proxy-providers.json'
    $TunnelsFile = Join-Path $root 'tunnels.json'
    [void][IO.Directory]::CreateDirectory($ProfilesDir)
}

function Write-TestIdentity([string]$Name, $Doc) {
    [IO.File]::WriteAllText((Get-IdentityPath $Name), (ConvertTo-IdentityText $Doc), (New-Object Text.UTF8Encoding($false)))
}

function Write-TestFile([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [IO.File]::WriteAllText($Path, $Text)
}

$MachineA = [ordered]@{ computer = 'HOST'; windows = 'Windows 10'; build = 19045; vm = ''; gpuPartition = $false; software = $false
    gpu = 'NVIDIA GeForce RTX 3060'; cpu = 'AMD Ryzen 7 5800X'; cores = 16; screen = '2560x1440' }

Describe 'Видеоадаптеры: вид VM и видеокарта отрисовки' {
    It 'обычный компьютер: карта и экран удалённого доступа (SWD) не в счёт' {
        $v = Get-MachineVideoInfo @((New-Vc 'NVIDIA GeForce RTX 3060' 'PCI\VEN_10DE&DEV_2503\4&1'), (New-Vc 'Microsoft Remote Display Adapter' 'SWD\REMOTEDISPLAYENUM\RDPIDD'))
        $v.VmKind | Should Be ''
        $v.Software | Should Be $false
        $v.D3dPrefs | Should Be $false
        $v.MachineGpu | Should Be 'NVIDIA GeForce RTX 3060'
    }
    It 'VirtualBox и VMware: программная отрисовка, настройки D3D11' {
        $vb = Get-MachineVideoInfo @(New-Vc 'VirtualBox Graphics Adapter (WDDM)' 'PCI\VEN_80EE&DEV_BEEF\3&1')
        $vb.VmKind | Should Be 'VirtualBox'
        $vb.Software | Should Be $true
        $vb.D3dPrefs | Should Be $true
        $vb.MachineGpu | Should Be 'VirtualBox Graphics Adapter (WDDM)'
        (Get-MachineVideoInfo @(New-Vc 'VMware SVGA 3D' 'PCI\VEN_15AD&DEV_0405\3&1')).VmKind | Should Be 'VMware'
    }
    It 'Hyper-V без видеокарты: программная отрисовка, без настроек D3D11' {
        $v = Get-MachineVideoInfo @(New-Vc 'Microsoft Hyper-V Video' 'VMBUS\{DA0A7802-E377-4AAC-8E77-0558EB1073F8}\{5620E0C7-8062-4DCE-AEB7-520C7EF76171}')
        $v.VmKind | Should Be 'Hyper-V'
        $v.Software | Should Be $true
        $v.D3dPrefs | Should Be $false
        $v.GpuPartition | Should Be $false
        $v.MachineGpu | Should Be 'Microsoft Hyper-V Video'
    }
    It 'Hyper-V с GPU-P: отрисовка на настоящей карте, адаптер Hyper-V Video не в счёт' {
        $v = Get-MachineVideoInfo @((New-Vc 'Microsoft Hyper-V Video' 'VMBUS\{DA0A7802-E377-4AAC-8E77-0558EB1073F8}\{1}'), (New-Vc 'NVIDIA GeForce RTX 3060' 'PCI\VEN_10DE&DEV_2503&SUBSYS_1\5&1'))
        $v.VmKind | Should Be 'Hyper-V'
        $v.Software | Should Be $false
        $v.GpuPartition | Should Be $true
        $v.MachineGpu | Should Be 'NVIDIA GeForce RTX 3060'
    }
    It 'Hyper-V с картой GPU-P без драйвера (Basic Display Adapter): программная отрисовка' {
        $v = Get-MachineVideoInfo @((New-Vc 'Microsoft Hyper-V Video' 'VMBUS\{1}\{2}'), (New-Vc 'Microsoft Basic Display Adapter' 'PCI\VEN_10DE&DEV_2503\5&1'))
        $v.Software | Should Be $true
        $v.GpuPartition | Should Be $false
    }
    It 'замечание о расхождении: личность из Hyper-V без карты считается созданной в VM' {
        $n = Get-RenderMismatchNote 'ANGLE (NVIDIA, NVIDIA GeForce GTX 980 Direct3D11 vs_5_0 ps_5_0)' ([ordered]@{ gpu = 'Microsoft Hyper-V Video' }) $null 'NVIDIA GeForce RTX 3060' $false
        $n | Should Match 'создана в VM'
    }
    It 'подсказка об экране: своя для Hyper-V' {
        Get-VmScreenHint 'Hyper-V' | Should Match 'Set-VMVideo'
        Get-VmScreenHint 'VirtualBox' | Should Match 'VirtualBox'
    }
}

Describe 'Перенос: версии движка и сверка оборудования' {
    It 'версии движка: бета, выпуск, мажорная' {
        Compare-EngineVersion '159.0-beta.44' '159.0-beta.43' | Should Be 1
        Compare-EngineVersion '159.0-beta.43' '159.0-beta.44' | Should Be -1
        Compare-EngineVersion '159.0-beta.44' '159.0-beta.44' | Should Be 0
        Compare-EngineVersion '159.0' '159.0-beta.44' | Should Be 1
        Compare-EngineVersion '158.0.1-beta.41' '159.0-beta.1' | Should Be -1
        Compare-EngineVersion 'x' '159.0' | Should Be $null
    }
    It 'та же машина — замечаний нет' {
        @(Compare-TransferMachine $MachineA $MachineA).Count | Should Be 0
    }
    It 'Hyper-V без карты, другие ядра, экран и Windows' {
        $vm = [ordered]@{ computer = 'VM'; windows = 'Windows 11'; build = 26100; vm = 'Hyper-V'; gpuPartition = $false; software = $true
            gpu = 'Microsoft Hyper-V Video'; cpu = 'AMD Ryzen 7 5800X'; cores = 4; screen = '1920x1080' }
        $n = @(Compare-TransferMachine $MachineA $vm)
        ($n -join "`n") | Should Match 'VM без видеокарты'
        ($n -join "`n") | Should Match 'GPU-P'
        ($n -join "`n") | Should Match 'было 16, здесь 4: задайте VM 16'
        ($n -join "`n") | Should Match 'монитор другой'
        ($n -join "`n") | Should Match 'Windows другая'
        ($n -join "`n") | Should Not Match 'процессор другой'
    }
    It 'Hyper-V с GPU-P той же картой и теми же ядрами — замечаний о карте нет' {
        $vm = [ordered]@{}; foreach ($k in $MachineA.Keys) { $vm[$k] = $MachineA[$k] }
        $vm['computer'] = 'VM'; $vm['vm'] = 'Hyper-V'; $vm['gpuPartition'] = $true
        @(Compare-TransferMachine $MachineA $vm).Count | Should Be 0
    }
    It 'другая видеокарта на обычном компьютере' {
        $b = [ordered]@{}; foreach ($k in $MachineA.Keys) { $b[$k] = $MachineA[$k] }
        $b['gpu'] = 'AMD Radeon RX 6600'
        (@(Compare-TransferMachine $MachineA $b) -join ' ') | Should Match 'видеокарта другая'
    }
}

Describe 'Перенос: экспорт и импорт между машинами' {
    Mock Get-IdentityShortcuts { }
    Mock Get-EngineVersion { '159.0-beta.44' }
    Mock Get-TransferMachineInfo { $MachineA }
    Mock Get-LauncherVersion { 'v0.1.5' }
    $link = 'vless://b831381d-6324-4d53-ad4f-8cda48b30811@nl.example.com:443?security=tls&type=tcp#NL'
    $pkg = Join-Path $TestDrive 'out\w1.camoufox-identity'

    It 'экспорт: профиль без кэша и замков, секреты под паролем, журналы, папка' {
        . $UseMachine 'a'
        $acc = [ordered]@{ server = 'http://gw.example.com:8000'; username = 'user-{session}'; password = 'pw' }
        Write-TestFile $ProxyAccountsFile (ConvertTo-IdentityText ([ordered]@{ accounts = [ordered]@{ gw = $acc } }))
        Write-TestIdentity 'w1' ([ordered]@{ proxy = [ordered]@{ account = 'gw'; sessionId = 'abc123'; n = 2 }; config = [ordered]@{ timezone = 'Asia/Jakarta' } })
        Write-TestIdentity 'other' ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })
        $p = Join-Path $BrowserProfilesRoot 'w1'
        Write-TestFile (Join-Path $p 'cookies.sqlite') 'cookies'
        Write-TestFile (Join-Path $p 'storage\default\https+++example.com\ls\data.sqlite') 'ls'
        Write-TestFile (Join-Path $p 'cache2\entries\x') 'cache'
        Write-TestFile (Join-Path $p 'storage\temporary\y') 'tmp'
        Write-TestFile (Join-Path $p 'lock') 'l'
        [void](Add-IdentityTotp 'w1' 'JBSWY3DPEHPK3PXP' 'example.com' 'me')
        Set-IdentityFolder @('w1') 'Работа/ID'
        Set-FolderMeta 'Работа' 'основные' 'outlook'
        Set-Favorite 'w1' $true
        Save-Results @(
            [ordered]@{ id = 'r1'; date = '2026-12-01 10:00'; identity = 'w1'; service = 'Outlook'; outcome = 'registered' },
            [ordered]@{ id = 'r2'; date = '2026-12-01 11:00'; identity = 'other'; service = 'Outlook'; outcome = 'blocked' })
        Write-TestFile $ProxyJournalPath ((@(
            '{"t":"2026-12-01 10:00:00","name":"w1","sid":"abc123","label":"abc1231","account":"gw","ip":"1.2.3.4","ok":true}',
            '{"t":"2026-12-01 11:00:00","name":"other","kind":"proxy","ip":"5.6.7.8","ok":true}',
            '{"t":"2026-12-02 10:00:00","name":"w1-old","sid":"abc123","label":"abc1232","account":"gw","ip":"1.2.3.5","ok":true}') -join "`n") + "`n")
        $r = Export-IdentityPackage 'w1' $pkg 'secret-pass'
        $r.Files | Should Be 2
        $r.Totp | Should Be 1
        $r.Results | Should Be 1
        $r.Journal | Should Be 2
        $r.Account | Should Be 'gw'
        $r.Secrets | Should Be $true
        $zip = [IO.Compression.ZipFile]::OpenRead($pkg)
        try {
            $names = @($zip.Entries | ForEach-Object { $_.FullName })
            $names -contains 'profile/cookies.sqlite' | Should Be $true
            $names -contains 'profile/storage/default/https+++example.com/ls/data.sqlite' | Should Be $true
            @($names | Where-Object { $_ -match 'cache2|temporary|/lock$' }).Count | Should Be 0
            # Секреты не лежат открытым текстом.
            (Read-ZipText $zip 'secrets.bin') | Should Not Match 'JBSWY3DP'
            (Read-ZipText $zip 'identity.json') | Should Match 'abc123'
        } finally { $zip.Dispose() }
        # Исходная личность на месте.
        Test-Path -LiteralPath (Get-IdentityPath 'w1') | Should Be $true
    }

    It 'чтение файла: имя, папка, шифрование, сверка с этой машиной' {
        $i = Read-IdentityPackage $pkg
        $i.Name | Should Be 'w1'
        $i.Folder | Should Be 'Работа/ID'
        $i.Encrypted | Should Be $true
        $i.EngineNote | Should Be $null
        @($i.Notes).Count | Should Be 0
    }

    It 'неверный пароль — ошибка, на машине ничего не появилось' {
        . $UseMachine 'b'
        { Import-IdentityPackage $pkg '' 'wrong-pass' } | Should Throw 'неверный пароль'
        Test-Path -LiteralPath (Get-IdentityPath 'w1') | Should Be $false
        Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot 'w1') | Should Be $false
        Test-IdentityPackagePassword $pkg 'wrong-pass' (Read-IdentityPackage $pkg).Manifest | Should Match 'неверный пароль'
        Test-IdentityPackagePassword $pkg 'secret-pass' (Read-IdentityPackage $pkg).Manifest | Should Be $null
    }

    It 'импорт на другой машине: профиль, 2FA DPAPI этой машины, учётная запись, папка, журналы' {
        . $UseMachine 'b'
        $r = Import-IdentityPackage $pkg '' 'secret-pass'
        $r.Name | Should Be 'w1'
        $r.ProfileRestored | Should Be $true
        $r.Files | Should Be 2
        $r.Totp | Should Be 1
        $r.Results | Should Be 1
        $r.Journal | Should Be 2
        $r.Account | Should Be 'gw'
        $r.Folder | Should Be 'Работа/ID'
        ($r.Notes -join ' ') | Should Match 'добавлена учётная запись прокси «gw»'
        [IO.File]::ReadAllText((Join-Path $BrowserProfilesRoot 'w1\cookies.sqlite')) | Should Be 'cookies'
        Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot 'w1\storage\default\https+++example.com\ls\data.sqlite') | Should Be $true
        @(Get-ChildItem -LiteralPath $BrowserProfilesRoot -Directory -Force | Where-Object { $_.Name -like '.import-*' }).Count | Should Be 0
        $t = @(Get-IdentityTotp 'w1')
        $t.Count | Should Be 1
        Get-TotpSecret $t[0] | Should Be 'JBSWY3DPEHPK3PXP'
        (Read-ProxyAccountsDocument)['accounts']['gw']['username'] | Should Be 'user-{session}'
        $doc = Read-ProfileDocument (Get-IdentityPath 'w1')
        $doc['proxy']['sessionId'] | Should Be 'abc123'
        $doc['transfer']['from'] | Should Be 'HOST'
        (Get-ProfileSummary (Get-IdentityPath 'w1')).Transfer['exported'] | Should Not BeNullOrEmpty
        Format-IdentityTransfer $doc['transfer'] | Should Match 'с HOST'
        (Get-FolderMeta 'Работа').Note | Should Be 'основные'
        @(Get-Favorites) -ccontains 'w1' | Should Be $true
        @(Get-IdentityResults 'w1').Count | Should Be 1
        $j = @(Read-ProxyJournal)
        $j.Count | Should Be 2
        @($j | Where-Object { $_.name -eq 'other' }).Count | Should Be 0
    }

    It 'имя занято — ошибка; под другим именем — журнал по новому имени, повторы не дописываются' {
        . $UseMachine 'b'
        { Import-IdentityPackage $pkg '' 'secret-pass' } | Should Throw 'уже есть'
        $r = Import-IdentityPackage $pkg 'w1-copy' -SkipSecrets -Folder '-'
        $r.Name | Should Be 'w1-copy'
        $r.Totp | Should Be 0
        $r.Folder | Should Be ''
        (Read-ProfileDocument (Get-IdentityPath 'w1-copy'))['transfer']['name'] | Should Be 'w1'
        Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot 'w1-copy\cookies.sqlite') | Should Be $true
        # Записи с меткой сеанса той же личности уже есть (имя w1-old) — повторно не дописываются;
        # запись с именем w1 записывается под новым именем.
        @(Read-ProxyJournal | Where-Object { $_.name -eq 'w1-copy' }).Count | Should Be 1
        Import-TransferJournal "{`"t`":`"2026-12-01 10:00:00`",`"name`":`"w1`",`"sid`":`"abc123`",`"label`":`"abc1231`",`"account`":`"gw`",`"ip`":`"1.2.3.4`",`"ok`":true}`n" 'w1' 'w1-copy' | Should Be 0
        $times = @(Read-ProxyJournal | ForEach-Object { [string]$_.t })
        ($times -join ',') | Should Be (@($times | Sort-Object) -join ',')
    }

    It 'учётная запись с тем же именем, но другая — остаётся здешняя' {
        . $UseMachine 'c'
        Write-TestFile $ProxyAccountsFile (ConvertTo-IdentityText ([ordered]@{ accounts = [ordered]@{ gw = [ordered]@{ server = 'http://other.example.com:9000'; username = 'x-{session}'; password = 'q' } } }))
        $r = Import-IdentityPackage $pkg '' 'secret-pass'
        ($r.Notes -join ' ') | Should Match 'оставлена здешняя'
        (Read-ProxyAccountsDocument)['accounts']['gw']['server'] | Should Be 'http://other.example.com:9000'
    }

    It 'без пароля при экспорте: секреты не входят, замечания' {
        . $UseMachine 'a'
        $p2 = Join-Path $TestDrive 'out\w1-open.camoufox-identity'
        $r = Export-IdentityPackage 'w1' $p2 '' -NoProfile
        $r.Secrets | Should Be $false
        $r.Files | Should Be 0
        ($r.Notes -join ' ') | Should Match '2FA \(1\) не перенесены'
        ($r.Notes -join ' ') | Should Match 'учётная запись прокси «gw» не перенесена'
        (Read-IdentityPackage $p2).Encrypted | Should Be $false
        . $UseMachine 'd'
        $i = Import-IdentityPackage $p2
        $i.ProfileRestored | Should Be $false
        ($i.Notes -join ' ') | Should Match 'учётной записи прокси «gw» здесь нет'
    }

    It 'туннель: добавляется со свободным портом; адрес 127.0.0.1 исходной машины — tunnel:имя; та же ссылка — переход на неё' {
        . $UseMachine 'a'
        $t = Add-Tunnels $link 'nl' '' ''
        $port = $t.Added[0].Port
        Write-TestIdentity 't1' ([ordered]@{ proxy = "socks5://127.0.0.1:$port"; config = [ordered]@{ timezone = 'Europe/Amsterdam' } })
        Write-TestIdentity 't2' ([ordered]@{ proxy = [ordered]@{ tunnel = 'nl' }; config = [ordered]@{ timezone = 'Europe/Amsterdam' } })
        $p1 = Join-Path $TestDrive 'out\t1.camoufox-identity'
        $p2 = Join-Path $TestDrive 'out\t2.camoufox-identity'
        (Export-IdentityPackage 't1' $p1 'secret-pass').Tunnel | Should Be 'nl'
        (Export-IdentityPackage 't2' $p2 'secret-pass').Tunnel | Should Be 'nl'
        . $UseMachine 'e'
        # Здесь уже есть другой туннель с именем nl: импортированный получает nl-2.
        [void](Add-Tunnels 'vless://11111111-2222-3333-4444-555555555555@de.example.com:443?security=tls&type=tcp#DE' 'nl' '' '')
        $r1 = Import-IdentityPackage $p1 '' 'secret-pass'
        $r1.Tunnel | Should Be 'nl-2'
        ($r1.Notes -join ' ') | Should Match 'добавлен туннель «nl-2»'
        (Read-ProfileDocument (Get-IdentityPath 't1'))['proxy']['tunnel'] | Should Be 'nl-2'
        $r2 = Import-IdentityPackage $p2 '' 'secret-pass'
        $r2.Tunnel | Should Be 'nl-2'
        ($r2.Notes -join ' ') | Should Match 'здесь называется «nl-2»'
        @((Read-TunnelsDocument)['tunnels'].Keys).Count | Should Be 2
    }

    # Context: в Pester 3.4 мок из It действует до конца Describe.
    Context 'движок здесь старше' {
        Mock Get-EngineVersion { '159.0-beta.40' }
        It 'движок здесь старше исходного — импорт с профилем запрещён' {
            . $UseMachine 'f'
            (Read-IdentityPackage $pkg).EngineNote | Should Match 'Установите движок 159.0-beta.44'
            { Import-IdentityPackage $pkg '' 'secret-pass' } | Should Throw 'более новой версии'
            Test-Path -LiteralPath (Get-IdentityPath 'w1') | Should Be $false
        }
    }

    It 'каталог профиля уже есть — импорт отменяется без следов' {
        . $UseMachine 'g'
        [void][IO.Directory]::CreateDirectory((Join-Path $BrowserProfilesRoot 'w1'))
        { Import-IdentityPackage $pkg '' 'secret-pass' } | Should Throw 'уже существует'
        Test-Path -LiteralPath (Get-IdentityPath 'w1') | Should Be $false
    }

    It 'открытый браузер — экспорт с профилем запрещён' {
        . $UseMachine 'a'
        $lock = Join-Path $BrowserProfilesRoot 'w1\parent.lock'
        [IO.File]::WriteAllText($lock, '')
        $fs = [IO.File]::Open($lock, 'Open', 'ReadWrite', 'None')
        try { { Export-IdentityPackage 'w1' (Join-Path $TestDrive 'out\busy') '' } | Should Throw 'открыт' }
        finally { $fs.Dispose(); Remove-Item -LiteralPath $lock -Force }
    }

    It '-RemoveAfter: личность — в удалённые вместе с профилем' {
        . $UseMachine 'a'
        $r = Export-IdentityPackage 'w1' (Join-Path $TestDrive 'out\w1-moved') 'secret-pass' -RemoveAfter
        $r.Path | Should Match '\.camoufox-identity$'
        $r.Removed | Should Not BeNullOrEmpty
        Test-Path -LiteralPath (Get-IdentityPath 'w1') | Should Be $false
        Test-Path -LiteralPath (Join-Path $r.Removed 'profile\cookies.sqlite') | Should Be $true
    }

    It 'путь вне каталога профиля в файле — отказ' {
        . $UseMachine 'h'
        $bad = Join-Path $TestDrive 'out\bad.camoufox-identity'
        $fs = [IO.File]::Open($bad, 'Create')
        try {
            $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
            try {
                Add-ZipText $zip 'manifest.json' (ConvertTo-IdentityText ([ordered]@{ format = 1; kind = 'camoufox-identity'; name = 'bad'; engine = '159.0-beta.44'; machine = $MachineA; contents = [ordered]@{ profile = $true } }))
                Add-ZipText $zip 'identity.json' '{ "config": { "timezone": "Asia/Jakarta" } }'
                Add-ZipText $zip 'profile/../../evil.txt' 'x'
            } finally { $zip.Dispose() }
        } finally { $fs.Dispose() }
        { Import-IdentityPackage $bad } | Should Throw 'недопустимый путь'
        Test-Path -LiteralPath (Get-IdentityPath 'bad') | Should Be $false
        Test-Path -LiteralPath (Join-Path $TestDrive 'h\evil.txt') | Should Be $false
    }

    It 'не файл переноса — понятная ошибка' {
        $z = Join-Path $TestDrive 'out\plain.zip'
        $fs = [IO.File]::Open($z, 'Create')
        try { $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create); try { Add-ZipText $zip 'a.txt' 'x' } finally { $zip.Dispose() } } finally { $fs.Dispose() }
        { Read-IdentityPackage $z } | Should Throw 'не файл переноса'
    }
}

Describe 'Перенос: пароль задачи окна' {
    It 'пароль в запросе фоновой задачи шифруется DPAPI и возвращается' {
        $p = Protect-TransferTaskPassword 'пароль-123'
        $p | Should Not Match 'пароль'
        Unprotect-TransferTaskPassword $p | Should Be 'пароль-123'
        Protect-TransferTaskPassword '' | Should Be ''
        Unprotect-TransferTaskPassword '' | Should Be ''
    }
    It 'проверка пароля экспорта' {
        Test-TransferPassword '' | Should Match 'не задан'
        Test-TransferPassword 'short' | Should Match 'не короче'
        Test-TransferPassword 'long-enough' | Should Be $null
    }
}
