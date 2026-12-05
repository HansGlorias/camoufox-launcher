#Requires -Version 5.1
<#
    Тесты ядра лаунчера (launcher\camoufox-core.ps1) на Pester 3.4 — он есть в
    каждой Windows 10/11. Запуск: tests\run-tests.cmd (или run-tests.ps1).

    Личности, профили браузера и движок не трогаются: всё, что пишет на диск,
    пишет в TestDrive:. Тесты, которым нужен движок (схема properties.json),
    пропускаются, если его нет (например, в GitHub Actions).
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine
$HasEngine = [bool]($ExePath -and (Test-Path -LiteralPath $ExePath -PathType Leaf))

# Личность во временной папке: Get-ProfileSummary берёт имя из имени файла.
function New-TestIdentity([string]$Name, $Document) {
    $dir = Join-Path $TestDrive 'identities'
    [void][IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir "$Name.json"
    [IO.File]::WriteAllText($path, (ConvertTo-IdentityText $Document), (New-Object Text.UTF8Encoding($false)))
    return $path
}

function New-BaseDocument {
    return [ordered]@{
        prefs = [ordered]@{ 'intl.accept_languages' = 'en-US,en' }
        config = [ordered]@{
            timezone = 'America/New_York'; 'locale:all' = 'en-US, en'
            'screen.width' = 1920; 'screen.height' = 1080; 'screen.availWidth' = 1920; 'screen.availHeight' = 1040
        }
    }
}

Describe 'Test-ProfileName' {
    It 'пускает обычные имена' {
        foreach ($n in 'work', 'us-1', 'home pc', 'a.b+c', 'Личность') { Test-ProfileName $n | Should Be $true }
    }
    It 'не пускает зарезервированные и кривые' {
        foreach ($n in 'con', 'NUL', 'com1.txt', '', ' lead', 'trail ', 'a/b', 'a\b', '..', 'x.') { Test-ProfileName $n | Should Be $false }
    }
}

Describe 'ConvertTo-ProxySpec' {
    It 'строка socks5 с логином' {
        $p = ConvertTo-ProxySpec 'socks5://user:p%40ss@1.2.3.4:1080'
        $p.Type | Should Be 'socks'
        $p.Host | Should Be '1.2.3.4'
        $p.Port | Should Be 1080
        $p.Username | Should Be 'user'
        $p.Password | Should Be 'p@ss'
    }
    It 'объект с http и отдельным логином' {
        $p = ConvertTo-ProxySpec ([ordered]@{ server = 'http://proxy.local:8080'; username = 'u'; password = 'p' })
        $p.Type | Should Be 'http'
        $p.Username | Should Be 'u'
    }
    It 'IPv6 в скобках' {
        $p = ConvertTo-ProxySpec 'socks5://[2001:db8::1]:1080'
        $p.Host | Should Be '2001:db8::1'
        Get-ProxyCurlUrl $p | Should Be 'socks5h://[2001:db8::1]:1080'
    }
    It 'шлюз: IP как есть, https и не найденное имя — тоже как есть' {
        Get-ProxyGatewayHost (ConvertTo-ProxySpec 'socks5://1.2.3.4:1080') | Should Be '1.2.3.4'
        Get-ProxyGatewayHost (ConvertTo-ProxySpec 'https://gw.example.invalid:443') | Should Be 'gw.example.invalid'
        Get-ProxyGatewayHost (ConvertTo-ProxySpec 'socks5://gw.example.invalid:1080') | Should Be 'gw.example.invalid'
    }
    It 'адреса шлюза: живой — тот, что ответил приветствием SOCKS5' {
        # Сервер — в отдельном runspace: тест сам блокируется в Test-ProxyGatewayAddresses.
        $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Parse('127.0.0.1'), 0)
        $listener.Start()
        $ps = [powershell]::Create().AddScript({
            param($l)
            $c = $l.AcceptTcpClient(); $s = $c.GetStream(); $b = New-Object byte[] 4
            [void]$s.Read($b, 0, 4); $s.Write([byte[]](5, 2), 0, 2); Start-Sleep -Milliseconds 300; $c.Close()
        }).AddArgument($listener)
        $h = $ps.BeginInvoke()
        try {
            $p = ConvertTo-ProxySpec "socks5://gw.test:$($listener.LocalEndpoint.Port)"
            $live = @(Test-ProxyGatewayAddresses @([Net.IPAddress]::Parse('127.0.0.2'), [Net.IPAddress]::Parse('127.0.0.1')) $p 3000)
            @($live | ForEach-Object { $_.IPAddressToString }) | Should Be @('127.0.0.1')
        } finally {
            $listener.Stop()
            [void]$h.AsyncWaitHandle.WaitOne(3000); $ps.Dispose()
        }
    }
    It 'без логина пароль не появляется' {
        $p = ConvertTo-ProxySpec 'socks5://1.2.3.4:1080'
        $p.Username | Should BeNullOrEmpty
        $p.Password | Should BeNullOrEmpty
    }
    It 'отбивает плохое' {
        { ConvertTo-ProxySpec 'ftp://1.2.3.4:21' } | Should Throw
        { ConvertTo-ProxySpec 'socks5://1.2.3.4' } | Should Throw
        { ConvertTo-ProxySpec 'socks5://1.2.3.4:70000' } | Should Throw
        { ConvertTo-ProxySpec ([ordered]@{ server = 'socks5://a:1'; user = 'x' }) } | Should Throw
        { ConvertTo-ProxySpec ([ordered]@{ server = 'socks5://u:p@a:1'; username = 'x' }) } | Should Throw
    }
}

Describe 'Get-ProxyPrefs' {
    It 'без прокси только выключает WebRTC' {
        $p = Get-ProxyPrefs $null
        @($p.Keys) | Should Be @('media.peerconnection.enabled')
        $p['media.peerconnection.enabled'] | Should Be $false
    }
    It 'socks: не ходит напрямую, DNS через прокси' {
        $p = Get-ProxyPrefs (ConvertTo-ProxySpec 'socks5://1.2.3.4:1080')
        $p['network.proxy.type'] | Should Be 1
        $p['network.proxy.failover_direct'] | Should Be $false
        $p['network.proxy.socks_remote_dns'] | Should Be $true
        $p['network.proxy.socks'] | Should Be '1.2.3.4'
        $p['media.peerconnection.enabled'] | Should Be $true
    }
}

Describe 'Set-ManagedUserPrefs' {
    It 'пишет блок, убирает те же ключи вне блока и устаревшие из prefs.js' {
        $dir = Join-Path $TestDrive 'profile1'
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText("$dir\user.js", "user_pref(`"intl.accept_languages`", `"ru-RU`");`r`nuser_pref(`"my.own`", 1);`r`n")
        Set-ManagedUserPrefs $dir ([ordered]@{ 'intl.accept_languages' = 'en-US, en'; 'network.proxy.type' = 1 })
        [IO.File]::WriteAllText("$dir\prefs.js", "user_pref(`"network.proxy.type`", 1);`r`nuser_pref(`"keep.me`", 2);`r`n")
        $text = [IO.File]::ReadAllText("$dir\user.js")
        $text | Should Match 'my\.own'
        $text | Should Not Match 'ru-RU'
        ([regex]::Matches($text, 'intl\.accept_languages')).Count | Should Be 1

        # Прокси убрали: ключ уходит и из блока, и из prefs.js.
        Set-ManagedUserPrefs $dir ([ordered]@{ 'intl.accept_languages' = 'en-US, en' })
        [IO.File]::ReadAllText("$dir\user.js") | Should Not Match 'network\.proxy\.type'
        $prefs = [IO.File]::ReadAllText("$dir\prefs.js")
        $prefs | Should Not Match 'network\.proxy\.type'
        $prefs | Should Match 'keep\.me'
    }
    It 'повторный запуск ничего не меняет' {
        $dir = Join-Path $TestDrive 'profile2'
        [void][IO.Directory]::CreateDirectory($dir)
        $p = [ordered]@{ 'a.b' = 'x "q"'; 'c.d' = $true; 'e.f' = 5 }
        Set-ManagedUserPrefs $dir $p
        $first = [IO.File]::ReadAllText("$dir\user.js")
        Set-ManagedUserPrefs $dir $p
        [IO.File]::ReadAllText("$dir\user.js") | Should BeExactly $first
        $first | Should Match 'user_pref\("a\.b", "x \\"q\\""\);'
        $first | Should Match 'user_pref\("c\.d", true\);'
    }
}

Describe 'Accept-Language как у Firefox' {
    It 'веса как у Firefox 161 (замерено): 0.9, 0.8, ... не ниже 0.1' {
        ConvertTo-FirefoxAcceptLanguage 'en-US' | Should BeExactly 'en-US'
        ConvertTo-FirefoxAcceptLanguage 'en-US, en' | Should BeExactly 'en-US,en;q=0.9'
        ConvertTo-FirefoxAcceptLanguage @('id', 'en-US', 'en') | Should BeExactly 'id,en-US;q=0.9,en;q=0.8'
        ConvertTo-FirefoxAcceptLanguage 'ru-RU,ru,en-US,en' | Should BeExactly 'ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7'
        # веса из чужого заголовка отбрасываются, считаются заново
        ConvertTo-FirefoxAcceptLanguage 'en-US,en;q=0.5' | Should BeExactly 'en-US,en;q=0.9'
        ConvertTo-FirefoxAcceptLanguage '' | Should BeExactly ''
        $tags = 'a,b,c,d,e,f,g,h,i,j,k,l'
        ConvertTo-FirefoxAcceptLanguage $tags | Should BeExactly 'a,b;q=0.9,c;q=0.8,d;q=0.7,e;q=0.6,f;q=0.5,g;q=0.4,h;q=0.3,i;q=0.2,j;q=0.1,k;q=0.1,l;q=0.1'
    }
    It 'Get-LaunchPlan заголовок не подменяет: движок строит его как Firefox' {
        $doc = New-BaseDocument
        $plan = Get-LaunchPlan (New-TestIdentity 'al-auto' $doc)
        $plan.Config.Contains('headers.Accept-Language') | Should Be $false
    }
    It 'проверка замечает веса не как у Firefox' {
        $cfg = [ordered]@{ 'locale:all' = 'en-US, en'; 'headers.Accept-Language' = 'en-US,en;q=0.5' }
        $prefs = [ordered]@{ 'intl.accept_languages' = 'en-US,en' }
        @(Get-QualityFindings $cfg $prefs $null | Where-Object { $_.Key -eq 'headers.Accept-Language' -and $_.Reason -match 'Firefox' }).Count | Should Be 1
        $cfg['headers.Accept-Language'] = 'en-US,en;q=0.9'
        @(Get-QualityFindings $cfg $prefs $null | Where-Object { $_.Key -eq 'headers.Accept-Language' }).Count | Should Be 0
    }
}

Describe 'Переключатели личности' {
    It 'умолчания: restoreSession и ublock включены' {
        $r = Read-IdentitySwitches ([ordered]@{})
        $r.Values['restoreSession'] | Should Be $true
        $r.Values['ublock'] | Should Be $true
        $r.Values['realMedia'] | Should Be $false
    }
    It 'неверное значение — ошибка, неизвестный ключ — предупреждение' {
        $r = Read-IdentitySwitches ([ordered]@{ switches = [ordered]@{ ublock = 'no'; nope = $true } })
        $r.Errors.Count | Should Be 1
        $r.Warnings.Count | Should Be 1
    }
    It 'Get-LaunchPlan: сеанс, WebRTC и языки уходят в user.js' {
        $doc = New-BaseDocument
        $path = New-TestIdentity 'sw-default' $doc
        $plan = Get-LaunchPlan $path
        $plan.UserPrefs['browser.startup.page'] | Should Be 3
        $plan.UserPrefs['media.peerconnection.enabled'] | Should Be $false
        $plan.UserPrefs['intl.accept_languages'] | Should Be 'en-US, en'

        $doc['switches'] = [ordered]@{ restoreSession = $false; noWebRtc = $true; realMedia = $true }
        $doc['proxy'] = 'socks5://1.2.3.4:1080'
        $doc['config']['webrtc:ipv4'] = '1.2.3.4'
        $doc['config']['mediaDevices:enabled'] = $true
        $plan = Get-LaunchPlan (New-TestIdentity 'sw-changed' $doc)
        $plan.UserPrefs['browser.startup.page'] | Should Be 0
        $plan.UserPrefs['media.peerconnection.enabled'] | Should Be $false
        $plan.Config.Contains('mediaDevices:enabled') | Should Be $false
    }
    It 'геолокация: по умолчанию запрет без координат, geoAllow — granted с координатами' {
        $doc = New-BaseDocument
        $doc['prefs']['permissions.default.geo'] = 1   # так пишет camoucore
        $doc['config']['geolocation:latitude'] = 13.6; $doc['config']['geolocation:longitude'] = 123.5
        $plan = Get-LaunchPlan (New-TestIdentity 'geo-off' $doc)
        $plan.UserPrefs['permissions.default.geo'] | Should Be 2
        $plan.Prefs['permissions.default.geo'] | Should Be 2
        $plan.UserPrefs['geo.prompt.open_system_prefs'] | Should Be $false
        @($plan.Config.Keys | Where-Object { $_ -like 'geolocation:*' }).Count | Should Be 0
        $plan.ConfigJson | Should Not Match 'geolocation'
        # файл личности не меняется
        (Get-Content (Join-Path $TestDrive 'identities\geo-off.json') -Raw) | Should Match 'geolocation:latitude'

        $doc['switches'] = [ordered]@{ geoAllow = $true }
        $plan = Get-LaunchPlan (New-TestIdentity 'geo-on' $doc)
        $plan.UserPrefs['permissions.default.geo'] | Should Be 1
        $plan.Config['geolocation:latitude'] | Should Be 13.6
    }
    It 'заглушка canvas camoucore снимается при запуске, canvasNoise её оставляет' {
        $doc = New-BaseDocument
        $doc['prefs']['privacy.baselineFingerprintingProtection.overrides'] = '+CanvasImageExtractionPrompt,+CanvasExtractionBeforeUserInputIsBlocked,+CanvasExtractionFromThirdPartiesIsBlocked'
        $plan = Get-LaunchPlan (New-TestIdentity 'cn-off' $doc)
        $plan.UserPrefs['privacy.baselineFingerprintingProtection.overrides'] | Should BeExactly ''
        $plan.PrefsJson | Should Not Match 'CanvasImageExtractionPrompt'
        # чужие цели overrides не трогаются
        $doc['prefs']['privacy.baselineFingerprintingProtection.overrides'] = '-JSDateTimeUTC,+CanvasImageExtractionPrompt'
        (Get-LaunchPlan (New-TestIdentity 'cn-mixed' $doc)).UserPrefs['privacy.baselineFingerprintingProtection.overrides'] | Should BeExactly '-JSDateTimeUTC'

        $doc['switches'] = [ordered]@{ canvasNoise = $true }
        $plan = Get-LaunchPlan (New-TestIdentity 'cn-on' $doc)
        $plan.UserPrefs.Contains('privacy.baselineFingerprintingProtection.overrides') | Should Be $false
        $plan.Prefs['privacy.baselineFingerprintingProtection.overrides'] | Should Match 'CanvasImageExtractionPrompt'

        # у личности без заглушки ключ не появляется
        (Get-LaunchPlan (New-TestIdentity 'cn-none' (New-BaseDocument))).UserPrefs.Contains('privacy.baselineFingerprintingProtection.overrides') | Should Be $false
    }
    It 'настоящая видеокарта: умолчание по машине, включённый убирает подмену GPU и CPU' {
        (Read-IdentitySwitches ([ordered]@{})).Values['realGpu'] | Should Be (-not $vmGpu)
        $doc = New-BaseDocument
        $doc['config']['webGl:renderer'] = 'ANGLE (NVIDIA, NVIDIA GeForce GTX 980 Direct3D11 vs_5_0 ps_5_0), or similar'
        $doc['config']['webGl2:parameters'] = [ordered]@{ '7938' = 'WebGL 2.0' }
        $doc['config']['cpu:manufacturer'] = 'amd'
        $doc['prefs']['gfx.blacklist.webgpu'] = 4
        $doc['prefs']['general.cpu_identity'] = 2
        $doc['switches'] = [ordered]@{ realGpu = $false }
        $plan = Get-LaunchPlan (New-TestIdentity 'gpu-spoof' $doc)
        $plan.Config['webGl:renderer'] | Should Match 'GTX 980'
        $plan.Prefs['gfx.blacklist.webgpu'] | Should Be 4
        $doc['switches'] = [ordered]@{ realGpu = $true }
        $plan = Get-LaunchPlan (New-TestIdentity 'gpu-real' $doc)
        @($plan.Config.Keys | Where-Object { $_ -match '^(webGl|cpu:)' }).Count | Should Be 0
        $plan.PrefsJson | Should Not Match 'gfx\.blacklist\.webgpu|general\.cpu_identity'
        # файл личности не меняется
        (Get-Content (Join-Path $TestDrive 'identities\gpu-real.json') -Raw) | Should Match 'GTX 980'
        Get-RenderMismatchNote 'x' $null @{} 'NVIDIA GeForce RTX 3060' $false $true | Should BeNullOrEmpty
        Get-RenderMismatchNote 'x' $null @{} 'VirtualBox Graphics Adapter (WDDM)' $true $true | Should Match 'Basic Render Driver'
    }
    It 'экономия трафика: prefs в user.js и расширение без прокси; выключил — prefs уходят' {
        $doc = New-BaseDocument
        $doc['switches'] = [ordered]@{ saveTraffic = $true }
        $plan = Get-LaunchPlan (New-TestIdentity 'saver' $doc)
        $plan.UserPrefs['media.autoplay.default'] | Should Be 5
        $plan.UserPrefs['network.prefetch-next'] | Should Be $false
        $plan.UserPrefs.Contains('permissions.default.image') | Should Be $false
        $plan.ProxyAddon | Should Match 'ProxyAddons\\saver$'
        $LOCALAPPDATA_saved = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = Join-Path $TestDrive 'lad'
            $dir = Install-ProxyAddon 'saver' $null $true
            $cfg = [IO.File]::ReadAllText((Join-Path $dir 'config.js'))
            $cfg | Should Match 'CAMOUFOX_PROXY = null;'
            $cfg | Should Match 'CAMOUFOX_SAVER = \{"largeMediaKB":50\};'
        } finally { $env:LOCALAPPDATA = $LOCALAPPDATA_saved }
        $doc['switches'] = [ordered]@{}
        $plan = Get-LaunchPlan (New-TestIdentity 'saver2' $doc)
        $plan.UserPrefs.Contains('media.autoplay.default') | Should Be $false
        $plan.ProxyAddon | Should BeNullOrEmpty
    }
    It 'прокси с логином добавляет своё расширение в config.addons' {
        $doc = New-BaseDocument
        $doc['proxy'] = [ordered]@{ server = 'socks5://1.2.3.4:1080'; username = 'u'; password = 'p' }
        $doc['config']['webrtc:ipv4'] = '1.2.3.4'
        $plan = Get-LaunchPlan (New-TestIdentity 'with-login' $doc)
        $plan.ProxyAddon | Should Match 'ProxyAddons\\with-login$'
        @($plan.Config['addons']) -contains $plan.ProxyAddon | Should Be $true
    }
}

Describe 'Start-IdentityBrowser' {
    It 'не запускает личность, чей профиль уже открыт' {
        $dir = Join-Path $TestDrive 'busy-profile'
        [void][IO.Directory]::CreateDirectory($dir)
        $plan = [pscustomobject]@{ Name = 'busy'; Summary = [pscustomobject]@{ Errors = @(); BrowserDataDir = $dir; BrowserProfileArgs = @('-profile', $dir) } }
        $lock = [IO.File]::Open("$dir\parent.lock", 'Create', 'ReadWrite', 'None')
        try {
            # Любой существующий файл: до запуска не дойдёт. Переменная локальна
            # для теста (у PowerShell динамические области видимости).
            if (-not $HasEngine) { $ExePath = $CoreScript }
            { Start-IdentityBrowser $plan @() } | Should Throw 'уже открыт'
        } finally { $lock.Dispose() }
        Test-Path "$dir\user.js" | Should Be $false
    }
}

Describe 'Set-ConfigScreen' {
    It 'экран = монитор, окно ужимается в рабочую область' {
        $c = [ordered]@{
            'screen.width' = 2560; 'screen.height' = 1440; 'screen.availWidth' = 2560; 'screen.availHeight' = 1400
            'window.outerWidth' = 2560; 'window.outerHeight' = 1400; 'window.innerWidth' = 2540; 'window.innerHeight' = 1300
            'window.screenX' = 0; 'window.screenY' = 0; 'screen.availLeft' = 1920
        }
        $d = [pscustomobject]@{ Width = 1920; Height = 1080; AvailWidth = 1920; AvailHeight = 1040; AvailLeft = 0; AvailTop = 0; Scale = 1.0 }
        Set-ConfigScreen $c $d
        $c['screen.width'] | Should Be 1920
        $c['screen.availHeight'] | Should Be 1040
        $c['screen.availLeft'] | Should Be 0
        $c['window.outerWidth'] | Should Be 1920      # было во весь экран — осталось во весь
        $c['window.outerHeight'] | Should Be 1040
        $c['window.innerWidth'] | Should Be 1920
    }
}

Describe 'Update-ConfigBrowserVersion' {
    It 'ставит в UA версию движка' {
        $BuildMajor = 159
        $c = [ordered]@{ 'navigator.userAgent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:158.0) Gecko/20100101 Firefox/158.0' }
        Update-ConfigBrowserVersion $c | Should Be '158'
        $c['navigator.userAgent'] | Should Be 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:159.0) Gecko/20100101 Firefox/159.0'
        Update-ConfigBrowserVersion $c | Should BeNullOrEmpty
    }
}

Describe 'Видеокарта личности против машины' {
    $gtx = 'ANGLE (NVIDIA, NVIDIA GeForce GTX 980 Direct3D11 vs_5_0 ps_5_0), or similar'
    $vbox = 'VirtualBox Graphics Adapter (WDDM)'
    It 'без подмены карты — молчит' {
        Get-RenderMismatchNote '' $null @{} $vbox $true | Should BeNullOrEmpty
    }
    It 'в VM с заявленной картой — замечание с её названием' {
        Get-RenderMismatchNote $gtx @{ gpu = $vbox } @{} $vbox $true | Should Match 'в VM отрисовка программная, а личность заявляет NVIDIA GeForce GTX 980:'
    }
    It 'создана в VM, открыта на хосте' {
        Get-RenderMismatchNote $gtx @{ gpu = $vbox } @{} 'NVIDIA GeForce RTX 3060' $false | Should Match '^личность создана в VM, а здесь отрисовку выполняет NVIDIA GeForce RTX 3060'
    }
    It 'создана на этой же машине — молчит' {
        Get-RenderMismatchNote $gtx @{ gpu = 'NVIDIA GeForce GTX 980' } @{} 'NVIDIA GeForce GTX 980' $false | Should BeNullOrEmpty
    }
    It 'старая личность без generated.gpu: по заглушке canvas camoucore' {
        $p = @{ 'privacy.baselineFingerprintingProtection.overrides' = '+CanvasImageExtractionPrompt,+CanvasExtractionBeforeUserInputIsBlocked' }
        Get-RenderMismatchNote 'ANGLE (Intel, Intel(R) HD Graphics 400 Direct3D11 vs_5_0 ps_5_0), or similar' $null $p 'NVIDIA GeForce RTX 3060' $false |
            Should Match 'Intel\(R\) HD Graphics 400 — не та видеокарта'
        Get-RenderMismatchNote $gtx $null @{} 'NVIDIA GeForce RTX 3060' $false | Should BeNullOrEmpty
    }
}

Describe 'JSON' {
    It 'ConvertTo-AsciiJson прячет не-ASCII в \u' {
        ConvertTo-AsciiJson '{"a":"Да"}' | Should BeExactly '{"a":"\u0414\u0430"}'
    }
    It 'Format-JsonText не ломает строки со скобками и запятыми' {
        $src = '{"a":"x, {y}: [z]","b":[1,2],"c":{}}'
        $out = Format-JsonText $src
        (ConvertFrom-Json $out).a | Should BeExactly 'x, {y}: [z]'
        $out | Should Match '"c": \{\}'
    }
    It 'ConvertTo-DeepHashtable: ключи с учётом регистра, одиночный массив остаётся массивом' {
        # Два ключа, отличающихся регистром, ConvertFrom-Json в PS 5.1 не читает вовсе.
        $h = ConvertTo-DeepHashtable (ConvertFrom-Json '{"webGl:renderer":"a","arr":[1],"o":{"k":[]}}')
        $h['webGl:renderer'] | Should Be 'a'
        $h.Contains('webgl:renderer') | Should Be $false
        ,$h['arr'] | Should BeOfType [object[]]
        $h['o'] | Should BeOfType [System.Collections.Specialized.OrderedDictionary]
    }
}

Describe 'Обновление лаунчера' {
    It 'не трогает своё' {
        foreach ($p in 'identities\work.json', 'identities\.last', 'presets\my-presets.json', 'engine\159\camoufox.exe', 'runtime\python\python.exe', 'addons\ublock\manifest.json') {
            Test-UpdateKeep $p | Should Be $true
        }
        foreach ($p in 'launcher\camoufox-core.ps1', 'identities\.gitkeep', 'presets\fingerprint-presets.json', 'README.md') {
            Test-UpdateKeep $p | Should Be $false
        }
    }
    It 'версии из тегов' {
        ConvertTo-LauncherVersion 'v0.0.4' | Should Be ([version]'0.0.4')
        ConvertTo-LauncherVersion 'v0.0.4-1-gaea5b94' | Should Be ([version]'0.0.4')
        ConvertTo-LauncherVersion 'aea5b94' | Should BeNullOrEmpty
    }
}

Describe 'Подпись расширений' {
    It 'находит изменённый и лишний файл, откатывает известную правку Camoufox' {
        $dir = Join-Path $TestDrive 'addon'
        [void][IO.Directory]::CreateDirectory("$dir\META-INF"); [void][IO.Directory]::CreateDirectory("$dir\js")
        $orig = [Text.Encoding]::ASCII.GetBytes("x = { autoUpdate: true, };`n")
        $hash = Get-Sha256Base64 $orig
        [IO.File]::WriteAllText("$dir\META-INF\manifest.mf", "Manifest-Version: 1.0`n`nName: js/background.js`nSHA256-Digest: $hash`n`n")
        [IO.File]::WriteAllBytes("$dir\js\background.js", [Text.Encoding]::ASCII.GetBytes("x = { autoUpdate: false, };`n"))
        @(Get-AddonSignatureProblems $dir) | Should Be @('изменён js/background.js')
        $r = Repair-AddonSignature $dir
        @($r.Fixed) | Should Be @('js/background.js')
        @($r.Problems).Count | Should Be 0
        [IO.File]::WriteAllText("$dir\extra.js", '1')
        @(Get-AddonSignatureProblems $dir) | Should Be @('лишний extra.js')
    }
}

Describe 'New-CloneDocument (личность из пресета)' {
    # Схема движка нужна для проверки собранной личности.
    It 'без базы: железо из пресета, языки и пояс не подменяются' -Skip:(-not $HasEngine) {
        $ProfilesDir = Join-Path $TestDrive 'identities'
        $r = New-CloneDocument -FromName '' -Seed 1 -NoGpu -PresetScreen
        @($r.Errors) -join '; ' | Should BeNullOrEmpty
        $c = $r.Document['config']
        $c.Contains('navigator.hardwareConcurrency') | Should Be $true
        $c.Contains('screen.width') | Should Be $true
        $c.Contains('timezone') | Should Be $false
        $c.Contains('locale:all') | Should Be $false
        @($c.Keys | Where-Object { $_ -like 'webGl:*' }).Count | Should Be 0
        $r.OsKey | Should Be 'windows'
    }
    It 'с базой: язык и пояс из базы, тот же seed — тот же пресет' -Skip:(-not $HasEngine) {
        $ProfilesDir = Join-Path $TestDrive 'identities'
        [void](New-TestIdentity 'base-us' (New-BaseDocument))
        $r = New-CloneDocument -FromName 'base-us' -Seed 1 -NoGpu -PresetScreen
        @($r.Errors) -join '; ' | Should BeNullOrEmpty
        $r.Document['config']['timezone'] | Should Be 'America/New_York'
        $r.Item.Id | Should Be (New-CloneDocument -FromName '' -Seed 1 -NoGpu -PresetScreen).Item.Id
    }
    It 'нет такой базы — ошибка' {
        $ProfilesDir = Join-Path $TestDrive 'identities'
        (New-CloneDocument -FromName 'nope' -Seed 1).Errors[0] | Should Match 'не найден'
    }
}

Describe 'Личности в identities\ (если есть)' {
    $real = @(Get-ChildItem $ProfilesDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    foreach ($f in $real) {
        It "$($f.BaseName): без ошибок" -Skip:(-not $HasEngine) {
            $s = Get-ProfileSummary $f.FullName
            @($s.Errors) -join '; ' | Should BeNullOrEmpty
        }
    }
}
