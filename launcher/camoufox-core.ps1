#Requires -Version 5.1
<#
    Общие функции лаунчера Camoufox: чтение и проверка личностей, генерация,
    поиск движка, запуск браузера. Подключаются точкой из launch-camoufox.ps1
    (командная строка и TUI) и camoufox-gui.ps1 (окно), чтобы логика была одна.

    После подключения вызовите Initialize-CamoufoxEngine [-Exe путь]: функция
    находит движок и заполняет $ExePath, $Properties (схема ключей из
    properties.json) и $BuildMajor (версия Firefox сборки).

    Функции не завершают процесс: ошибки возвращают в результатах или бросают
    исключением. Fail (exit 1) — только для командной строки.
#>
$ErrorActionPreference = 'Stop'
$Root        = Split-Path $PSScriptRoot   # корень проекта
$EngineRoot  = Join-Path $Root 'engine'
# CAMOUFOX_IDENTITIES — другая папка личностей (проверки окна и командной строки
# на копиях, чтобы не трогать настоящие личности, папки и журнал IP).
$ProfilesDir = if ($env:CAMOUFOX_IDENTITIES) { $env:CAMOUFOX_IDENTITIES } else { Join-Path $Root 'identities' }
$DataDir     = Join-Path $Root 'presets'
$PresetsFile = Join-Path $DataDir 'fingerprint-presets.json'
$MyPresetsFile = Join-Path $DataDir 'my-presets.json'   # свои пресеты и исключённые из случайного выбора
$AddonsDir   = Join-Path $Root 'addons'
$BrowserProfilesRoot = Join-Path $env:LOCALAPPDATA 'Camoufox\Profiles'
$LastPath    = Join-Path $ProfilesDir '.last'
$FavoritesPath = Join-Path $ProfilesDir '.favorites'   # избранные личности, по имени на строку
$FoldersPath = Join-Path $ProfilesDir '.folders'       # папки личностей: JSON { "имя": "папка" }
# Удалённые личности: файл и профиль браузера. Z: — общая папка VirtualBox,
# корзины Windows на ней нет, поэтому своя папка на локальном диске.
$TrashRoot   = Join-Path $env:LOCALAPPDATA 'Camoufox\Trash'
$TrashMetaName = 'deleted.json'   # в каталоге удалённой: имя, папка, избранное (для восстановления)
$LauncherCmd = Join-Path $Root 'camoufox.cmd'           # цель ярлыков, если Camoufox.exe нет
$GuiCmd      = Join-Path $Root 'camoufox-gui.cmd'
# Camoufox.exe — запуск окна и личностей без консоли; собирается из исходника
# (Update-LauncherExe), в git не хранится.
$LauncherExe    = Join-Path $Root 'Camoufox.exe'
$LauncherSource = Join-Path $PSScriptRoot 'stub\Camoufox.cs'
$LauncherIcon   = Join-Path $PSScriptRoot 'gui\camoufox.ico'
# Копия иконки на локальном диске: Explorer не всегда показывает иконки с общей
# папки VirtualBox, а путь к движку меняется при обновлении.
$LocalIcon      = Join-Path $env:LOCALAPPDATA 'Camoufox\camoufox.ico'
$ChunkSize   = 2047   # как в эталонном лончере на Windows

# Общие значения для всех профилей; профиль перекрывает совпадающие ключи.
$ConfigDefaults = [ordered]@{}
$PrefDefaults   = [ordered]@{
    'webgl.force-enabled' = $true   # WebGL работает и на blocklist/llvmpipe
    'webgl.enable-webgl2' = $true
}

# Видеоадаптеры машины и вид VM. Итог:
#   VmKind     — 'VirtualBox', 'VMware', 'Hyper-V' или '' (не VM);
#   Software   — VM без настоящей видеокарты: отрисовка программная (WARP);
#   D3dPrefs   — VM, где Firefox блокирует D3D11 по производителю адаптера (VirtualBox
#                80EE, VMware 15AD, BLOCKLIST_FEATURE_FAILURE_VM_VENDOR);
#   MachineGpu — видеокарты, которые выполняют отрисовку (пишутся в generated.gpu).
# Hyper-V: адаптер «Microsoft Hyper-V Video» (VMBUS\ или PCI\VEN_1414&DEV_5353) только
# выводит изображение. С разделением видеокарты (GPU-P) у гостя появляется настоящая карта
# под своим названием — она и выполняет отрисовку, как на хосте. «Microsoft Basic Display
# Adapter» — устройство без драйвера (в том числе карта GPU-P, если файлы драйвера хоста не
# скопированы в гостя): отрисовка программная.
# Экраны удалённого доступа (ROOT\, SWD\) не учитываются.
function Get-MachineVideoInfo($Controllers) {
    $list = @($Controllers | Where-Object { $_ -and $_.Name -and [string]$_.PNPDeviceID -notmatch '^(ROOT|SWD)\\' })
    $isHyperVDisplay = { param($c) [string]$c.PNPDeviceID -match '^VMBUS\\|VEN_1414&DEV_5353|VEN_5333&DEV_8811' -or [string]$c.Name -match 'Hyper-V' }
    $isSoftware = { param($c) [string]$c.Name -match '^Microsoft Basic (Display Adapter|Render Driver)' }
    $kind = ''
    if (@($list | Where-Object { [string]$_.PNPDeviceID -match 'VEN_80EE' }).Count) { $kind = 'VirtualBox' }
    elseif (@($list | Where-Object { [string]$_.PNPDeviceID -match 'VEN_15AD' }).Count) { $kind = 'VMware' }
    elseif (@($list | Where-Object { & $isHyperVDisplay $_ }).Count) { $kind = 'Hyper-V' }
    $names = { param($items) (@($items | ForEach-Object { ([string]$_.Name).Trim() } | Sort-Object -Unique) -join '; ') }
    if ($kind -eq 'Hyper-V') {
        $real = @($list | Where-Object { -not (& $isHyperVDisplay $_) -and -not (& $isSoftware $_) })
        $gpu = if ($real.Count) { & $names $real } else { & $names @($list | Where-Object { & $isHyperVDisplay $_ }) }
        return [pscustomobject]@{ VmKind = $kind; Software = (-not $real.Count); D3dPrefs = $false; MachineGpu = $gpu; GpuPartition = [bool]$real.Count }
    }
    $vbox = $kind -in 'VirtualBox', 'VMware'
    return [pscustomobject]@{ VmKind = $kind; Software = $vbox; D3dPrefs = $vbox; MachineGpu = (& $names $list); GpuPartition = $false }
}

# В VirtualBox и VMware Firefox блокирует D3D11 по производителю адаптера и отрисовывает
# страницы процессором. С включённым 3D-ускорением VM эти две настройки переводят WebRender
# на GPU (WebGL всё равно остаётся на WARP). На обычном хосте и в Hyper-V не добавляются.
# Профиль может перекрыть их своими prefs.
try { $videoControllers = @(Get-CimInstance Win32_VideoController -ErrorAction Stop) } catch { $videoControllers = @() }
$MachineVideo = Get-MachineVideoInfo $videoControllers
$VmKind = $MachineVideo.VmKind
# $vmGpu — VM без настоящей видеокарты (отрисовка программная): настоящую видеокарту
# личности по умолчанию не включать, предупреждать о расхождении отрисовки.
$vmGpu = [bool]$MachineVideo.Software
# Видеокарты машины: пишутся в generated.gpu при создании личности и сверяются при
# открытии — canvas и WebGL отрисовывает та машина, где запущен браузер, а не та, где
# личность создана. В Hyper-V с GPU-P — только настоящая карта, без адаптера Hyper-V Video.
$MachineGpu = $MachineVideo.MachineGpu

# Как закрепить разрешение экрана VM (оно меняется вместе с окном). -Short — для замечания
# при создании личности.
function Get-VmScreenHint([string]$Kind = $VmKind, [switch]$Short) {
    if ($Kind -eq 'Hyper-V') {
        if ($Short) { return 'в Hyper-V в расширенном сеансе это размер окна подключения' }
        return 'В Hyper-V в расширенном сеансе разрешение следует за окном подключения: задайте его при подключении («Показать параметры» → «Экран») или на хосте командой Set-VMVideo, потом подгоняйте личность'
    }
    if ($Short) { return 'в VirtualBox это размер окна VM' }
    return 'В VM разрешение меняется вместе с окном VirtualBox: сначала зафиксируйте его (полный экран или «Вид» → снять «Автоподстройку размера экрана гостевой ОС»), потом подгоняйте личность'
}

if ($MachineVideo.D3dPrefs) {
    $PrefDefaults['layers.d3d11.enable-blacklist'] = $false
    $PrefDefaults['gfx.webrender.all']             = $true
}

# Полнота личности: 8 групп, которые видит страница. WebGL-таблицы
# считаются отдельно (WebGlMode), чтобы не помечать partial каждый
# профиль без записанных Windows-лимитов.
$CompletenessGroups = [ordered]@{
    navigator = @('navigator.userAgent','navigator.platform')
    screen = @('screen.width','screen.height')
    locale = @('locale:all / locale:language / navigator.language')
    timezone = @('timezone')
    'Accept-Language' = @('headers.Accept-Language')
    geolocation = @('geolocation:latitude','geolocation:longitude')
    voices = @('voices')
    'intl prefs' = @('intl.accept_languages','intl.locale.requested')
}

function Fail([string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
    exit 1
}

function Warn([string]$Message) {
    [Console]::Error.WriteLine("WARN: $Message")
}

function Shorten([string]$Text, [int]$Max) {
    if (-not $Text) { return '' }
    if ($Text.Length -le $Max) { return $Text }
    return $Text.Substring(0, $Max - 3) + '...'
}

function Test-ProfileName([string]$Value) {
    return $Value -match '\A[\w-](?:[\w .+-]*[\w+-])?\z' -and
        $Value -notmatch '^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)'
}

# Start-Process joins ArgumentList with spaces and adds no quotes of its own.
function ConvertTo-ProcessArgument([string]$Value) {
    if ($Value -match '\s') { return '"' + $Value + '"' }
    return $Value
}

function Test-Number($Value) {
    return $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]
}

# JSON-объект -> @{}, массив -> @(), чтобы профиль и properties.json можно было
# сливать. Запятая перед массивом не даёт одноэлементному массиву развалиться в
# скаляр, а проверка на ValueType не путает числа с JSON-объектами (-is
# [PSCustomObject] в PowerShell истинно почти для всего).
function ConvertTo-DeepHashtable($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        # Case-sensitive, like MaskConfig: "webGl:renderer" and "webgl:renderer" are different keys.
        $table = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($key in $Value.Keys) { $table[$key] = ConvertTo-DeepHashtable $Value[$key] }
        return $table
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        return ,@($Value | ForEach-Object { ConvertTo-DeepHashtable $_ })
    }
    if ($Value -is [string] -or $Value -is [ValueType]) {
        return $Value
    }
    $table = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($property in $Value.PSObject.Properties) {
        $table[$property.Name] = ConvertTo-DeepHashtable $property.Value
    }
    return $table
}

function Merge-Deep([System.Collections.IDictionary]$Base, [System.Collections.IDictionary]$Over) {
    foreach ($key in $Over.Keys) {
        if ($Base[$key] -is [System.Collections.IDictionary] -and
            $Over[$key] -is [System.Collections.IDictionary]) {
            Merge-Deep $Base[$key] $Over[$key]
        } else {
            $Base[$key] = $Over[$key]
        }
    }
}

function Read-ProfileDocument([string]$Path) {
    $raw = (Get-Content $Path -Raw -Encoding UTF8)
    if ($null -eq $raw) { $raw = '' }
    $raw = $raw.TrimStart([char]0xFEFF)
    try { return ConvertTo-DeepHashtable (ConvertFrom-Json $raw) }
    catch {
        # Сообщение ConvertFrom-Json места ошибки не называет — ищем строку сами.
        $at = Get-JsonSyntaxError $raw
        if ($at) { throw "не JSON: строка $($at.Line), столбец $($at.Column) — $($at.Message)" }
        throw "не JSON: $($_.Exception.Message)"
    }
}

function Merge-Profile([System.Collections.IDictionary]$Document) {
    if ($Document['config'] -isnot [System.Collections.IDictionary]) { throw "нет объекта 'config'" }
    if ($Document.Contains('prefs') -and $Document['prefs'] -isnot [System.Collections.IDictionary]) {
        throw "prefs должен быть объектом"
    }
    $config = ConvertTo-DeepHashtable $ConfigDefaults
    Merge-Deep $config $Document['config']
    $prefs = ConvertTo-DeepHashtable $PrefDefaults
    if ($Document['prefs']) { Merge-Deep $prefs (ConvertTo-DeepHashtable $Document['prefs']) }
    return [pscustomobject]@{ Config = $config; Prefs = $prefs }
}

# ---- прокси личности ---------------------------------------------------
#
# В личности: "proxy": {"server": "socks5://host:port", "username": "...", "password": "..."}
# (формат Playwright/camoucore) или строкой "socks5://логин:пароль@host:port".
# Схемы: socks5 (socks) и http; https — HTTP-прокси с TLS до самого прокси.

function ConvertTo-ProxySpec($Value) {
    if ($null -eq $Value) { return $null }
    # Туннель (tunnels.ps1): 'tunnel:nl' или {tunnel: 'nl'} -> socks5://127.0.0.1:порт туннеля.
    if (Test-TunnelRefValue $Value) { return Get-TunnelProxySpec (Get-TunnelRefName $Value) }
    $user = $null; $pass = $null
    if ($Value -is [string]) { $server = $Value }
    elseif ($Value -is [System.Collections.IDictionary]) {
        $server = $Value['server']
        $user = $Value['username']; $pass = $Value['password']
        foreach ($k in $Value.Keys) {
            if ($k -notin 'server', 'username', 'password') { throw "proxy: неизвестное поле '$k' (есть server, username, password)" }
        }
        if ($null -ne $user -and $user -isnot [string]) { throw 'proxy.username должен быть строкой' }
        if ($null -ne $pass -and $pass -isnot [string]) { throw 'proxy.password должен быть строкой' }
    } else { throw 'proxy: строка "socks5://host:port" или объект {server, username, password}' }
    if ($server -isnot [string] -or -not $server.Trim()) { throw 'proxy.server пуст' }
    $server = $server.Trim()
    if ($server -notmatch '^(?<scheme>[a-z0-9]+)://(?:(?<user>[^:@/]*)(?::(?<pass>[^@/]*))?@)?(?<host>\[[0-9a-f:.]+\]|[^:/@\[\]]+):(?<port>\d{1,5})/?$') {
        throw "proxy.server '$server': нужен вид socks5://host:port или http://host:port"
    }
    $scheme = $Matches.scheme.ToLowerInvariant()
    $type = switch ($scheme) {
        'socks5' { 'socks' } 'socks5h' { 'socks' } 'socks' { 'socks' }
        'http' { 'http' } 'https' { 'https' }
        default { throw "proxy: схема '$scheme' не поддерживается (socks5, http, https)" }
    }
    $port = [int]$Matches.port
    if ($port -lt 1 -or $port -gt 65535) { throw "proxy: порт $port вне 1..65535" }
    if ($Matches.user) {
        if ($user) { throw 'proxy: логин и в server, и в username — оставьте одно' }
        $user = [uri]::UnescapeDataString($Matches.user)
        $pass = if ($Matches.pass) { [uri]::UnescapeDataString($Matches.pass) } else { '' }
    }
    $hostName = $Matches.host.Trim('[', ']')
    return [pscustomobject]@{
        Type = $type; Scheme = $(if ($type -eq 'socks') { 'socks5' } else { $type })
        Host = $hostName; Port = $port
        Username = $(if ($user) { $user } else { $null }); Password = $(if ($user) { [string]$pass } else { $null })
        Display = ('{0}://{1}{2}:{3}' -f $(if ($type -eq 'socks') { 'socks5' } else { $type }), $(if ($user) { "$user@" } else { '' }), $Matches.host, $port)
    }
}

# Рабочие адреса шлюза: соединение со всеми сразу, у SOCKS5 ещё и приветствие
# протокола (сервер должен ответить версией 5). Порядок — как отдал DNS.
function Test-ProxyGatewayAddresses($Addresses, $Proxy, [int]$TimeoutMs = 4000) {
    $probes = @(foreach ($a in $Addresses) {
        $c = New-Object Net.Sockets.TcpClient
        [pscustomobject]@{ Address = $a; Client = $c; Task = $c.ConnectAsync($a, [int]$Proxy.Port) }
    })
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($probes | ForEach-Object { $_.Task }), $TimeoutMs) } catch {}
    $live = @()
    foreach ($p in $probes) {
        try {
            if (-not $p.Task.IsCompleted -or $p.Task.IsFaulted -or -not $p.Client.Connected) { continue }
            if ($Proxy.Type -eq 'socks') {
                $s = $p.Client.GetStream()
                $s.ReadTimeout = [Math]::Max(1000, $TimeoutMs - [int]$sw.ElapsedMilliseconds)
                $s.Write([byte[]](5, 2, 0, 2), 0, 4)
                $b = New-Object byte[] 2
                if ($s.Read($b, 0, 2) -ne 2 -or $b[0] -ne 5) { continue }
            }
            $live += $p.Address
        } catch {} finally { $p.Client.Close() }
    }
    return $live
}

# У шлюза поставщика бывает несколько адресов (gw.dataimpulse.com — три), и не
# все отвечают из любой сети. curl перебирает их сам, а Firefox берёт один и
# ждёт тайм-аута: проверка проходит, а браузер в сеть не выходит. Поэтому и
# curl, и браузеру лаунчер передаёт рабочий адрес, один и тот же: выбор помнится
# 15 минут в tmp (проверка идёт в фоновом процессе окна, запуск — в самом окне).
# Не вышло (нет DNS, один адрес, никто не ответил) — имя как есть.
$script:GatewayHostCache = @{}
function Get-ProxyGatewayHost($Proxy) {
    $h = [string]$Proxy.Host
    $parsed = $null
    if ([Net.IPAddress]::TryParse($h, [ref]$parsed)) { return $h }
    if ($Proxy.Type -eq 'https') { return $h }   # TLS до прокси сверяет имя
    $key = ('{0}-{1}-{2}' -f $h, $Proxy.Port, $Proxy.Type) -replace '[^\w.-]', '_'
    $mem = $script:GatewayHostCache[$key]
    if ($mem -and ((Get-Date) - $mem.Time).TotalSeconds -lt 60) { return $mem.Host }
    try { $addrs = @([Net.Dns]::GetHostAddresses($h) | Where-Object { $_.AddressFamily -eq 'InterNetwork' }) } catch { return $h }
    if ($addrs.Count -le 1) { return $h }
    $file = Join-Path $env:LOCALAPPDATA "Camoufox\tmp\gateway-$key.txt"
    $pick = $null
    try {
        if ([IO.File]::Exists($file) -and ((Get-Date) - [IO.File]::GetLastWriteTime($file)).TotalMinutes -lt 15) {
            $cached = [IO.File]::ReadAllText($file).Trim()
            $known = @($addrs | Where-Object { $_.IPAddressToString -eq $cached })
            if ($known.Count -and @(Test-ProxyGatewayAddresses $known $Proxy 3000).Count) { $pick = $cached }
        }
    } catch {}
    if (-not $pick) {
        $live = @(Test-ProxyGatewayAddresses $addrs $Proxy 4000)
        if (-not $live.Count) { return $h }
        $pick = $live[0].IPAddressToString
        try {
            [void][IO.Directory]::CreateDirectory((Split-Path $file))
            [IO.File]::WriteAllText($file, $pick)
        } catch {}
    }
    $script:GatewayHostCache[$key] = @{ Host = $pick; Time = Get-Date }
    return $pick
}

# Адрес прокси для curl (--proxy); логин и пароль отдельно (--proxy-user), не в адресе.
function Get-ProxyCurlUrl($Proxy) {
    $gw = Get-ProxyGatewayHost $Proxy
    $h = if ($gw -match ':') { "[$gw]" } else { $gw }
    $scheme = if ($Proxy.Type -eq 'socks') { 'socks5h' } else { $Proxy.Type }
    return "${scheme}://${h}:$($Proxy.Port)"
}

# prefs, которые лаунчер сам задаёт в user.js профиля (перекрывают и prefs.js,
# и ручную правку в настройках). Без прокси — только WebRTC выключен: иначе
# он покажет настоящий адрес машины.
function Get-ProxyPrefs($Proxy) {
    $p = [ordered]@{}
    if (-not $Proxy) {
        $p['media.peerconnection.enabled'] = $false
        return $p
    }
    $p['network.proxy.type'] = 1
    $p['network.proxy.no_proxies_on'] = ''
    $p['network.proxy.failover_direct'] = $false     # прокси лёг — не идти напрямую
    # Первые запросы при старте отправляются ещё без логина (расширение загружается
    # позже), прокси их отклоняет, и Firefox считал бы его недоступным 30 минут.
    $p['network.proxy.failover_timeout'] = 2
    $p['network.proxy.allow_hijacking_localhost'] = $true
    if ($Proxy.Type -eq 'socks') {
        $p['network.proxy.socks'] = $Proxy.Host
        $p['network.proxy.socks_port'] = $Proxy.Port
        $p['network.proxy.socks_version'] = 5
        $p['network.proxy.socks_remote_dns'] = $true
        $p['network.proxy.socks5_remote_dns'] = $true
        $p['network.proxy.http'] = ''; $p['network.proxy.http_port'] = 0
        $p['network.proxy.ssl'] = ''; $p['network.proxy.ssl_port'] = 0
        $p['network.proxy.share_proxy_settings'] = $false
    } else {
        $p['network.proxy.http'] = $Proxy.Host; $p['network.proxy.http_port'] = $Proxy.Port
        $p['network.proxy.ssl'] = $Proxy.Host;  $p['network.proxy.ssl_port'] = $Proxy.Port
        $p['network.proxy.share_proxy_settings'] = $true
        $p['network.proxy.socks'] = ''; $p['network.proxy.socks_port'] = 0
    }
    # WebRTC включён: за прокси Firefox ведёт его только через прокси
    # (ice.proxy_only_if_behind_proxy в camoufox.cfg), свои адреса прячет за
    # mDNS, а внешний адрес Camoufox подменяет на webrtc:ipv4 личности —
    # как у обычного Firefox за прокси.
    $p['media.peerconnection.enabled'] = $true
    return $p
}

# Копия расширения прокси с логином личности: нужна только при логине.
function Get-ProxyAddonDir([string]$Name) { Join-Path $env:LOCALAPPDATA "Camoufox\ProxyAddons\$Name" }

$BookmarksMarker = 'launcher-addons\check-bookmarks.on'

function Install-ProxyAddon([string]$Name, $Proxy, [bool]$SaveTraffic = $false, $Bookmarks = $null) {
    $dir = Get-ProxyAddonDir $Name
    $template = Join-Path $PSScriptRoot 'proxy-addon'
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($f in Get-ChildItem $template -File) { Copy-Item -LiteralPath $f.FullName (Join-Path $dir $f.Name) -Force }
    $cfg = if ($Proxy -and $Proxy.Username) { ConvertTo-Json ([ordered]@{ type = $Proxy.Type; host = $Proxy.Host; port = $Proxy.Port; username = $Proxy.Username; password = $Proxy.Password }) -Compress } else { 'null' }
    $saver = if ($SaveTraffic) { ConvertTo-Json ([ordered]@{ largeMediaKB = $SaveTrafficLargeMediaKB }) -Compress } else { 'null' }
    $marks = if ($Bookmarks) { ConvertTo-Json $Bookmarks -Depth 6 -Compress } else { 'null' }
    $js = "// Пишет лаунчер при каждом запуске личности '$Name'. Не править.`nconst CAMOUFOX_PROXY = $cfg;`nconst CAMOUFOX_SAVER = $saver;`nconst CAMOUFOX_BOOKMARKS = $marks;`n"
    [IO.File]::WriteAllText((Join-Path $dir 'config.js'), $js, (New-Object Text.UTF8Encoding($false)))
    return $dir
}

function Remove-ProxyAddon([string]$Name) {
    $dir = Get-ProxyAddonDir $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}

# ---- camoucore (портативный Python в runtime\, install-runtime.cmd) -------

$RuntimePython = Join-Path $Root 'runtime\python\python.exe'
$BridgeScript  = Join-Path $PSScriptRoot 'camoucore_bridge.py'

function Test-RuntimeReady { return [bool](Test-Path -LiteralPath $RuntimePython -PathType Leaf) }

# Вызов camoucore_bridge.py: запрос — JSON в stdin, ответ — JSON из stdout.
function Invoke-CamoucoreBridge([string]$Command, $Request, [int]$TimeoutSec = 600) {
    if (-not (Test-RuntimeReady)) { throw 'генератор не установлен: запустите install-runtime.cmd (портативный Python с camoucore)' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $RuntimePython
    $psi.Arguments = '-I "{0}" {1}' -f $BridgeScript, $Command
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONNOUSERSITE'] = '1'
    # Наш конфиг движка в окружении лаунчера не должен попасть в пробный запуск camoucore.
    foreach ($k in @($psi.EnvironmentVariables.Keys)) { if ($k -like 'CAMOU_*') { $psi.EnvironmentVariables.Remove($k) } }
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes((ConvertTo-Json $Request -Depth 30 -Compress))
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.Close()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch {}
        throw "camoucore $Command не ответил за $TimeoutSec с"
    }
    $out = $outTask.Result; $err = $errTask.Result
    if ($p.ExitCode -ne 0) {
        $lines = @($err -split "`r?`n" | Where-Object { $_.Trim() })
        $msg = if ($lines.Count) { $lines[-1] } else { "код $($p.ExitCode)" }
        throw "camoucore ${Command}: $msg"
    }
    return ConvertTo-DeepHashtable (ConvertFrom-Json $out)
}

# ---- проверка прокси --------------------------------------------------

$ExitIpServices = @('https://api.ipify.org', 'https://checkip.amazonaws.com', 'https://ipinfo.io/ip', 'https://icanhazip.com')

function ConvertTo-CurlConfigValue([string]$Text) { '"' + $Text.Replace('\', '\\').Replace('"', '\"') + '"' }

# Адрес выхода прокси: curl через прокси к сервисам «мой IP» (как camoucore).
# Логин и пароль передаются curl через временный конфиг, а не в командной строке
# (Invoke-ProxyCurl, proxy-session.ps1). Ошибка — исключение, вид отказа в
# Exception.Data['kind']: auth (407), noip (503 NO_RAY), timeout, down, other.
function Get-ProxyExitIp($Proxy, [int]$TimeoutSec = 20) {
    $errors = @()
    $kind = 'other'
    foreach ($url in $ExitIpServices) {
        $r = Invoke-ProxyCurl $Proxy $url $TimeoutSec
        $ip = $null
        if ($r.Code -eq 0 -and [Net.IPAddress]::TryParse($r.Out, [ref]$ip)) {
            return [pscustomobject]@{ Ip = $ip.ToString(); Ms = $r.Ms; Service = $url; IPv6 = ($ip.AddressFamily -eq 'InterNetworkV6') }
        }
        $errors += "${url}: $(($r.Err -split "`r?`n")[-1])"
        $kind = Get-ProxyFailureKind $r.Code $r.Err
        # Прокси не пустил или не отвечает — другие сервисы не помогут.
        if ($r.Code -in 5, 6, 7, 28, 56, 97 -or $kind -ne 'other') { break }
    }
    $what = switch ($kind) {
        'auth'    { 'прокси не принял логин или пароль (407)' }
        'noip'    { 'у поставщика нет IP под этот фильтр (503 NO_RAY)' }
        'timeout' { 'прокси не ответил вовремя' }
        'down'    { 'до прокси не достучаться' }
        default   { 'прокси не отвечает' }
    }
    $ex = New-Object Exception ("${what}: " + ($errors -join '; '))
    $ex.Data['kind'] = $kind
    throw $ex
}

# Проверка прокси личности: адрес выхода, страна, пояс, координаты и что
# в личности с ними не сходится. Прокси через учётную запись проверяется так же, как
# перед запуском (Resolve-IdentityProxySession): с перебором меток, привязкой
# и журналом; $NewIp — начать со следующей метки.
function Test-IdentityProxy([string]$Name, [switch]$NewIp, [switch]$Repin, [scriptblock]$Progress) {
    $summary = Get-ProfileSummary (Get-IdentityPath $Name)
    if ($summary.ProxyRef) {
        $s = Resolve-IdentityProxySession $Name -NewIp:$NewIp -Repin:$Repin -Progress $Progress
        $config = $summary.Config
        $i = $s.Info
        $geo = $null
        $diff = @()
        if ($i.Country -and $i.TimeZone) {
            $geo = [ordered]@{ country = $i.Country; timezone = $i.TimeZone; latitude = $i.Lat; longitude = $i.Lon }
            if ($config['timezone'] -ne $i.TimeZone) { $diff += "пояс: $($config['timezone']) -> $($i.TimeZone)" }
            $lat = $config['geolocation:latitude']; $lon = $config['geolocation:longitude']
            # Координаты личности берутся из привязки, а не из каждого нового IP:
            # расхождение — только если личность вне радиуса привязки.
            $radius = if ($s.Pin -and $null -ne $s.Pin.RadiusKm) { $s.Pin.RadiusKm } else { (Read-ProxyAccounts).Options['radiusKm'] }
            if (-not (Test-Number $lat) -or ((Test-Number $i.Lat) -and (Get-GeoDistanceKm $lat $lon $i.Lat $i.Lon) -gt $radius)) {
                $diff += ('гео: {0}, {1} -> {2}, {3}' -f $lat, $lon, $i.Lat, $i.Lon)
            }
        }
        return [pscustomobject]@{
            Name = $Name; Proxy = $(if ($s.Filter) { $s.Filter } else { $summary.ProxyText }); Ip = $s.Ip; Ms = $s.Ms; IPv6 = $s.IPv6
            Geo = $geo; GeoError = $i.GeoError; Diff = $diff; IsRef = $true
            Label = $s.Label; N = $s.N; Port = $s.Port; Info = $i; Pin = $(if ($s.Pin) { Format-ProxyPin $s.Pin }); PinCreated = $s.PinCreated
            Values = $s.Values; Learned = $s.Learned; Owners = @($s.Owners); DroppedState = $s.DroppedState; Repinned = $s.Repinned; Filter = $s.Filter
            Warnings = @($s.Warnings); Attempts = @($s.Attempts | ForEach-Object { '{0}: {1}{2}' -f $_.Label, $(if ($_.Ip) { "$($_.Ip) " } else { '' }), $(if ($_.Problems.Count) { '— ' + ($_.Problems -join '; ') } else { '— подходит' }) })
        }
    }
    if ($summary.Tunnel -and -not $summary.Proxy) { throw "туннель личности '$Name': $($summary.ProxyRefError)" }
    if (-not $summary.Proxy) { throw "у личности '$Name' нет прокси (поле proxy)" }
    $kind = if ($summary.Tunnel) { 'tunnel' } else { 'proxy' }
    try { $exit = Get-ProxyExitIp $summary.Proxy }
    catch { [void](Add-IpLogEntry $Name $kind $summary.Tunnel $null $false $_.Exception.Message 'check'); throw }
    # Страна, пояс, координаты (GeoIP), провайдер (DB-IP) и город (ip-api, если включён) —
    # и для проверки, и для журнала IP.
    $info = Get-ProxyIpInfo $summary.Proxy $exit.Ip (Read-ProxyAccounts).Options
    # База адресов (журнал IP): тот же выход у других личностей и туннелей. Записи своего
    # туннеля без личности (его проверки) — не повтор.
    $seen = @(Find-IpUses $exit.Ip $Name '' | Where-Object { -not ($summary.Tunnel -and $_.Kind -eq 'tunnel' -and $_.Subject -eq $summary.Tunnel) })
    [void](Add-IpLogEntry $Name $kind $summary.Tunnel $info $true '' 'check')
    $geo = $null; $geoError = $info.GeoError
    if ($info.Country -and $info.TimeZone -and (Test-Number $info.GeoLat)) {
        $geo = [ordered]@{ country = $info.Country; timezone = $info.TimeZone; latitude = $info.GeoLat; longitude = $info.GeoLon }
    }
    $config = $summary.Config
    $diff = @()
    if ($geo) {
        if ($config['timezone'] -ne $geo['timezone']) { $diff += "пояс: $($config['timezone']) -> $($geo['timezone'])" }
        $lat = $config['geolocation:latitude']; $lon = $config['geolocation:longitude']
        if (-not (Test-Number $lat) -or [math]::Abs($lat - $geo['latitude']) -gt 1 -or [math]::Abs($lon - $geo['longitude']) -gt 1) {
            $diff += ('гео: {0}, {1} -> {2}, {3}' -f $lat, $lon, $geo['latitude'], $geo['longitude'])
        }
    }
    $key = if ($exit.IPv6) { 'webrtc:ipv6' } else { 'webrtc:ipv4' }
    if ($config[$key] -ne $exit.Ip) { $diff += "${key}: $($config[$key]) -> $($exit.Ip)" }
    $warnings = @()
    $seenText = Format-IpUses $exit.Ip $seen
    if ($seenText) { $warnings += $seenText }
    return [pscustomobject]@{
        Name = $Name; Proxy = $summary.ProxyText; Ip = $exit.Ip; Ms = $exit.Ms; IPv6 = $exit.IPv6
        Geo = $geo; GeoError = $geoError; Diff = $diff; Info = $info; Text = (Format-ProxyIpInfo $info)
        Seen = $seen; Warnings = $warnings
    }
}

# Журнал IP при запуске браузера с постоянным прокси или туннелем: адрес выхода,
# провайдер и город в этот момент (у учётной записи адрес записывает подбор сеанса).
function Register-LaunchIp([string]$Name) {
    $summary = Get-ProfileSummary (Get-IdentityPath $Name)
    if (-not $summary.Proxy -or $summary.ProxyRef) { return $null }
    $kind = if ($summary.Tunnel) { 'tunnel' } else { 'proxy' }
    try { $exit = Get-ProxyExitIp $summary.Proxy }
    catch { return Add-IpLogEntry $Name $kind $summary.Tunnel $null $false $_.Exception.Message 'launch' }
    $info = Get-ProxyIpInfo $summary.Proxy $exit.Ip (Read-ProxyAccounts).Options
    return Add-IpLogEntry $Name $kind $summary.Tunnel $info $true '' 'launch'
}

# То же в скрытом процессе (camoufox-task.ps1 -Kind ip-log): запуск браузера его не ждёт.
# CAMOUFOX_NO_IP_LOG=1 — не записывать.
function Start-LaunchIpLog([string]$Name) {
    if ($env:CAMOUFOX_NO_IP_LOG -eq '1') { return }
    $dir = Join-Path $env:LOCALAPPDATA 'Camoufox\tmp\tasks'
    [void][IO.Directory]::CreateDirectory($dir)
    $base = Join-Path $dir ('{0:yyyyMMdd-HHmmss}-iplog-{1}' -f (Get-Date), [guid]::NewGuid().ToString('N').Substring(0, 6))
    [IO.File]::WriteAllText("$base.req.json", (ConvertTo-Json @{ name = $Name } -Compress), (New-Object Text.UTF8Encoding($false)))
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', ('"{0}"' -f (Join-Path $PSScriptRoot 'camoufox-task.ps1')), '-Kind', 'ip-log',
        '-Request', "`"$base.req.json`"", '-Result', "`"$base.res.json`"", '-Log', "`"$base.log`"", '-Cleanup')
}

# Вписывает в личность результат проверки: пояс, координаты, WebRTC-адрес и
# отметку о проверке. Язык не трогается: у личности он может быть выбран
# намеренно (язык страны выхода подставляет только генератор новой личности).
function Set-IdentityFromProxyCheck([string]$Name, $Check) {
    $path = Get-IdentityPath $Name
    $doc = Read-ProfileDocument $path
    $config = $doc['config']
    # С учётной записью IP новый при каждом подключении: WebRTC-адрес лаунчер задаёт при
    # запуске, а последний адрес — в журнале IP, не в личности.
    $isRef = Test-ProxyRefValue $doc['proxy']
    if (-not $isRef) { $config[$(if ($Check.IPv6) { 'webrtc:ipv6' } else { 'webrtc:ipv4' })] = $Check.Ip }
    if ($Check.Geo) {
        $config['timezone'] = $Check.Geo['timezone']
        $config['geolocation:latitude'] = $Check.Geo['latitude']
        $config['geolocation:longitude'] = $Check.Geo['longitude']
        if (-not $config.Contains('geolocation:accuracy')) { $config['geolocation:accuracy'] = 5000 }
    }
    if (-not $isRef) {
        $doc['proxyCheck'] = [ordered]@{
            ip = $Check.Ip; country = $(if ($Check.Geo) { $Check.Geo['country'] }); checked = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        }
    }
    return Save-IdentityText $Name (ConvertTo-IdentityText $doc)
}

# ---- новая личность через camoucore (гибрид) ---------------------------
#
# Прокси -> адрес выхода -> страна (GeoIP) -> fpgen генерирует типичного
# пользователя этой страны на этой ОС (оборудование, экран, языки) -> camoucore
# дополняет её до согласованной личности (WebGL под экран, шрифты, голоса,
# mediaDevices, seed'ы canvas/audio/шрифтов) -> пояс, координаты и WebRTC —
# по адресу выхода. $Country — создать личность под страну без прокси или вместо неё.
function New-GeneratedIdentity {
    param([string]$Name, [string]$Os = 'windows', $Proxy, [string]$Country, [string]$Locale,
          [switch]$Preset, [switch]$DrawnScreen, [switch]$EnglishFirst, [switch]$Force, [switch]$SkipBrowserCheck, [scriptblock]$Progress)
    if (-not (Test-ProfileName $Name)) { throw "недопустимое имя: '$Name'" }
    $path = Get-IdentityPath $Name
    if ((Test-Path -LiteralPath $path) -and -not $Force) { throw "личность '$Name' уже есть" }
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) { throw 'движок не найден: install-engine.cmd' }
    $say = { param($t) if ($Progress) { & $Progress $t } }
    $localTunnel = $null

    # Прокси через учётную запись: '@dataimpulse country=id asn=7713' или объект {account, values}.
    $ref = $null; $pin = $null
    if ($Proxy -is [string] -and $Proxy.Trim().StartsWith('@')) { $ref = ConvertFrom-ProxyRefText $Proxy }
    elseif (Test-ProxyRefValue $Proxy) { $ref = ConvertTo-ProxyRef $Proxy }
    $spec = if ($Proxy -and -not $ref) { ConvertTo-ProxySpec $Proxy } else { $null }
    # Локальный порт туннеля: проверка через туннель (ядро запускается само).
    if ($spec -and -not $spec.PSObject.Properties['Tunnel']) {
        $tn = Find-TunnelByLocalProxy $Proxy
        if ($tn) { $spec = Get-TunnelProxySpec $tn }
    }
    $exit = $null; $geo = $null
    if ($ref) {
        $account = Get-ProxyAccount $ref.Account
        $options = (Read-ProxyAccounts).Options
        if (-not $ref.SessionId) { $ref.SessionId = New-ProxySessionId }
        & $say "подбор IP через учётную запись $($ref.Account) ($(Format-ProxyRefText $ref))..."
        $found = Find-ProxySession -Name $Name -Ref $ref -Account $account -Pin (New-ProxyPinFromValues $ref.Values) `
            -Options $options -StartN $ref.N -Progress $Progress
        if (-not $found.Ok) { throw (Format-ProxySessionFailure $found $ref) }
        $ref.N = $found.N
        $ref.Port = $found.Port
        $exit = $found.Exit
        $pin = New-ProxyPinFromInfo $found.Info $ref.Values ([double]$options['radiusKm'])
        # Фильтр, с которым получен IP: с ним идёт и проверка браузером.
        $usedValues = [ordered]@{}; foreach ($k in $ref.Values.Keys) { $usedValues[$k] = $ref.Values[$k] }
        # Автопривязка: провайдер и регион первого IP — в фильтр личности.
        if ($options['autoPin']) {
            $add = Get-ProxyAutoValues $ref $account $found.Info
            foreach ($k in $add.Keys) { $ref.Values[$k] = $add[$k]; $ref.Learned = @($ref.Learned) + $k }
            if ($add.Count) { & $say ('автопривязка: в фильтр дописано ' + (@($add.Keys | ForEach-Object { "$_=$($add[$_])" }) -join ' ')) }
        }
        $owners = @(Get-ProxyPinOwners @(Get-OtherProxyPins $Name) $pin $options['radiusKm'])
        if ($owners.Count) { & $say "внимание: провайдер и регион — как у $(Format-IdentityNameList $owners); развести: -CheckProxy -Repin или «Перепривязать» в окне" }
        $geo = @{ country = $found.Info.Country }
        if (-not $Country) { $Country = $found.Info.Country }
        if (-not $Country) { throw "страна выхода $($exit.Ip) не определилась: нужен генератор с базой GeoIP" }
    }
    if ($spec) {
        & $say "проверка прокси $($spec.Display)..."
        $exit = Get-ProxyExitIp $spec
        & $say "выход: $($exit.Ip) ($($exit.Ms) мс), определение страны..."
        $geo = Invoke-CamoucoreBridge 'geo' @{ ip = $exit.Ip } 300
        if (-not $Country) { $Country = $geo['country'] }
    }
    # Экран — монитор этой машины (Set-ConfigScreen); fpgen получает его как
    # условие, чтобы остальное оборудование подобрать под такой экран.
    $display = if ($DrawnScreen) { $null } else { Get-DisplayScreen }
    if (-not $DrawnScreen -and -not $display) { & $say 'монитор не определён: экран берётся от генератора' }
    & $say "camoucore создаёт личность ($Os$(if ($Country) { ", $Country" })$(if ($display) { ", экран $($display.Text)" }))..."
    $req = [ordered]@{ exe = $ExePath; os = $Os; ip = $(if ($exit) { $exit.Ip }); country = $Country; locale = $Locale; preset = [bool]$Preset }
    if ($display) { $req['screen'] = @{ width = $display.Width; height = $display.Height } }
    $gen = Invoke-CamoucoreBridge 'generate' $req 600
    $config = $gen['config']; $prefs = $gen['prefs']
    if ($display) { Set-ConfigScreen $config $display }

    # navigator.languages в Firefox 158 читает intl.accept_languages из ветки
    # пользователя: лаунчер пишет её в user.js профиля из prefs личности.
    $langs = if ($config['locale:all']) { $config['locale:all'] }
             else { (@($config['locale:language'], $config['locale:region']) | Where-Object { $_ }) -join '-' }
    if ($langs) { $prefs['intl.accept_languages'] = (($langs -split ',') | ForEach-Object { $_.Trim() }) -join ',' }

    $doc = [ordered]@{}
    if ($ref) { $doc['proxy'] = ConvertFrom-ProxyRef $ref; if ($pin) { $doc['proxyPin'] = ConvertFrom-ProxyPin $pin } }
    elseif ($Proxy -and (Test-TunnelRefValue $Proxy)) { $doc['proxy'] = [ordered]@{ tunnel = (Get-TunnelRefName $Proxy) } }
    elseif ($Proxy -and ($localTunnel = Find-TunnelByLocalProxy $Proxy)) {
        # socks5://127.0.0.1:<порт туннеля> — тот же туннель: ссылка по имени не зависит от порта.
        $doc['proxy'] = [ordered]@{ tunnel = $localTunnel }
        & $say "адрес $((ConvertTo-ProxySpec $Proxy).Display) — локальный порт туннеля ${localTunnel}: записано tunnel:$localTunnel"
    }
    elseif ($Proxy) { $doc['proxy'] = $Proxy }
    $doc['generated'] = [ordered]@{
        by = 'camoucore ' + (Get-RuntimeCamoucoreVersion); source = $gen['info']['source']
        os = $Os; country = $gen['info']['country']; locale = $gen['info']['locale']
        screen = $(if ($display) { 'монитор ' + $display.Text } else { 'генератор' })
        date = (Get-Date).ToString('yyyy-MM-dd HH:mm'); engine = (Get-EngineVersion)
    }
    if ($MachineGpu) { $doc['generated']['gpu'] = $MachineGpu }
    if ($exit -and -not $ref) { $doc['proxyCheck'] = [ordered]@{ ip = $exit.Ip; country = $geo['country']; checked = (Get-Date).ToString('yyyy-MM-dd HH:mm') } }
    $doc['prefs'] = $prefs
    $doc['config'] = $config
    # Английский первым: языки страны выхода остаются за ним (Get-IdentityEnglishFirstFix).
    if ($EnglishFirst) {
        foreach ($c in @(Get-IdentityEnglishFirstFix $doc)) { Set-IdentityDocValue $doc $c['S'] $c['K'] $c['Value'] }
        $doc['generated']['englishFirst'] = $true
        if ($doc['config']['locale:all']) { $doc['generated']['locale'] = $gen['info']['locale'] = [string]$doc['config']['locale:all'] }
        & $say "английский первым: $($doc['config']['locale:all'])"
    }
    $saved = Save-IdentityText $Name (ConvertTo-IdentityText $doc)
    # Проверка браузером: curl-проверка прошла, но открывает ли страницы сам
    # браузер личности. Не открыл — личность с замечанием (browserCheck).
    $browser = $null
    if ($saved.Saved -and $exit -and -not $SkipBrowserCheck) {
        try {
            $session = if ($ref) { Get-IdentityProxySession $Name $ref.N $exit.Ip $exit.IPv6 $ref.Port $usedValues } else { $null }
            $browser = Test-IdentityBrowser -Name $Name -Session $session -Progress $Progress
        } catch { $browser = [pscustomobject]@{ Ok = $false; Ip = $null; Error = $_.Exception.Message; Pages = @() } }
        $bs = Save-IdentityBrowserCheck $Name $browser
        if ($bs.Saved) { $saved = $bs }
        & $say $(if ($browser.Ok) { "проверка браузером: страницы открываются ($([math]::Round($browser.Ms / 1000)) с)" } else { "проверка браузером НЕ прошла: $($browser.Error)" })
    }
    $notes = @($gen['warnings'])
    # База адресов (журнал IP): этот выход уже был у другой личности или туннеля.
    if ($exit) {
        $ownTunnel = if ($doc['proxy'] -is [System.Collections.IDictionary] -and $doc['proxy'].Contains('tunnel')) { [string]$doc['proxy']['tunnel'] } else { '' }
        $seen = @(Find-IpUses $exit.Ip $Name '' | Where-Object { -not ($ownTunnel -and $_.Kind -eq 'tunnel' -and $_.Subject -eq $ownTunnel) })
        $seenText = Format-IpUses $exit.Ip $seen
        if ($seenText) { $notes += $seenText; & $say "внимание: $seenText" }
    }
    if ($display -and $VmKind) {
        $notes += "экран личности взят с монитора VM ($($display.Text)): $(Get-VmScreenHint -Short). Если такого разрешения не бывает у реальных мониторов, зафиксируйте разрешение VM и пересоздайте личность или нажмите «Экран по монитору»"
    }
    return [pscustomobject]@{
        Name = $Name; Saved = $saved.Saved; Summary = $saved.Summary
        Warnings = $notes; Ip = $(if ($exit) { $exit.Ip }); Country = $Country; Info = $gen['info']
        BrowserOk = $(if ($browser) { [bool]$browser.Ok } else { $null }); BrowserError = $(if ($browser -and -not $browser.Ok) { [string]$browser.Error })
    }
}

# Заявленная видеокарта против той, что выполняет отрисовку здесь. Простые проверки сверяют
# только на название, а антифрод (Microsoft/Arkose, банки) сверяет картинку WebGL
# и canvas с базой по заявленной карте. $null — расхождения не видно.
#   $MachineGpuNow / $IsVm — для тестов, по умолчанию эта машина.
function Get-RenderMismatchNote([string]$Renderer, $Generated, $Prefs, [string]$MachineGpuNow = $MachineGpu, $IsVm = $vmGpu, [bool]$RealGpu = $false) {
    if ($RealGpu) {
        if ($IsVm) { return 'в VM включена настоящая видеокарта: сайты видят программную отрисовку (Microsoft Basic Render Driver), как у серверов и VPS' }
        return $null
    }
    if (-not $Renderer) { return $null }   # карта не подменяется — отрисовка и название совпадают
    $claimed = if ($Renderer -match '^ANGLE \([^,]+, (.+?)(?: \(0x[0-9A-Fa-f]+\))? Direct3D') { $Matches[1] } else { Shorten $Renderer 40 }
    if ($IsVm) { return "в VM отрисовка программная, а личность заявляет ${claimed}: антифрод-системы (Microsoft, банки) это обнаруживают. Для регистраций используйте личность, созданную на хосте" }
    $made = if ($Generated) { [string]$Generated['gpu'] } else { '' }
    if ($made -and $MachineGpuNow -and $made -ne $MachineGpuNow) {
        $where = if ($made -match 'VirtualBox|VMware|Hyper-V') { 'в VM' } else { "на машине с $made" }
        return "личность создана $where, а здесь отрисовку выполняет ${MachineGpuNow}: WebGL и canvas не совпадут с $claimed. Запускайте личность на той машине, где она создана"
    }
    # Старые личности без generated.gpu: шум canvas camoucore включает, когда
    # заявленная карта отличается от той, на которой выполняла отрисовку машина создания (VM).
    if (-not $made -and $Prefs -and ([string]$Prefs['privacy.baselineFingerprintingProtection.overrides']) -match 'CanvasImageExtractionPrompt') {
        return "личность создана в VM или на другой машине: $claimed — не та видеокарта, что выполняет отрисовку здесь. Для регистраций используйте личность, созданную на этой машине"
    }
    return $null
}

function Get-RuntimeCamoucoreVersion {
    $lock = Join-Path $PSScriptRoot 'requirements.lock'
    if (Test-Path $lock) {
        $line = Select-String -Path $lock -Pattern '^camoucore==(.+)$' | Select-Object -First 1
        if ($line) { return $line.Matches[0].Groups[1].Value }
    }
    return '?'
}

# Задать или убрать ($Text пуст) прокси личности. Пароль хранится в файле
# личности как есть — личности в git не попадают (.gitignore).
function Set-IdentityProxy([string]$Name, [string]$Text) {
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $localTunnel = $null
    if ($Text.Trim().StartsWith('@')) {
        # Через учётную запись: метка сеанса остаётся; привязка — если учётная запись и фильтр те же.
        $ref = ConvertFrom-ProxyRefText $Text
        [void](Get-ProxyAccount $ref.Account)
        $old = if (Test-ProxyRefValue $doc['proxy']) { try { ConvertTo-ProxyRef $doc['proxy'] } catch { $null } } else { $null }
        $keepPin = $false
        if ($old) {
            $ref.SessionId = $old.SessionId; $ref.N = $old.N; if ($old.Account -eq $ref.Account) { $ref.Port = $old.Port }
            $keepPin = $old.Account -eq $ref.Account -and (Format-ProxyRefText $old) -eq (Format-ProxyRefText $ref)
            # Тот же фильтр — дописанное автопривязкой остаётся её (снимется при «Перепривязать»).
            if ($keepPin) { $ref.Learned = @($old.Learned) }
        }
        $new = [ordered]@{ proxy = (ConvertFrom-ProxyRef $ref) }
        if ($keepPin -and $doc.Contains('proxyPin')) { $new['proxyPin'] = $doc['proxyPin'] }
        foreach ($k in $doc.Keys) { if ($k -notin 'proxy', 'proxyCheck', 'proxyPin') { $new[$k] = $doc[$k] } }
        $doc = $new
    } elseif ((Test-TunnelRefValue $Text) -or ($localTunnel = Find-TunnelByLocalProxy $Text.Trim())) {
        # Через туннель: адрес и порт берутся из presets\tunnels.json при каждом запуске.
        # socks5://127.0.0.1:<порт туннеля> (адрес из карточки туннеля) записывается как tunnel:имя.
        $tunnel = if ($localTunnel) { $localTunnel } else { Get-TunnelRefName $Text }
        [void](Get-Tunnel $tunnel)
        $new = [ordered]@{ proxy = [ordered]@{ tunnel = $tunnel } }
        foreach ($k in $doc.Keys) { if ($k -notin 'proxy', 'proxyCheck', 'proxyPin') { $new[$k] = $doc[$k] } }
        $doc = $new
    } elseif ($Text.Trim()) {
        $spec = ConvertTo-ProxySpec $Text.Trim()
        $proxy = [ordered]@{ server = '{0}://{1}:{2}' -f $spec.Scheme, $(if ($spec.Host -match ':') { "[$($spec.Host)]" } else { $spec.Host }), $spec.Port }
        if ($spec.Username) { $proxy['username'] = $spec.Username; $proxy['password'] = $spec.Password }
        # Прокси идёт в начало файла, чтобы его было видно сразу.
        $new = [ordered]@{ proxy = $proxy }
        foreach ($k in $doc.Keys) { if ($k -notin 'proxy', 'proxyCheck', 'proxyPin') { $new[$k] = $doc[$k] } }
        $doc = $new
    } else {
        $doc.Remove('proxy'); $doc.Remove('proxyCheck'); $doc.Remove('proxyPin')
    }
    return Save-IdentityText $Name (ConvertTo-IdentityText $doc)
}

# ---- переключатели личности ---------------------------------------------
#
# Блок "switches" в файле личности: то, что удобно включать флажком в окне,
# не правя config и prefs руками. Применяется при запуске (Get-LaunchPlan,
# Install-ProfileAddons); config и prefs личности не меняются, поэтому
# выключил — и всё как было (например, сгенерированные медиа-устройства остаются
# в файле). В файле хранятся только значения, отличные от умолчания.
#   "switches": { "realMedia": true, "ublock": false }
#
# Group — блок в окне ($SwitchGroups): расширения, сеть, отрисовка, сеанс и закладки.
$SwitchGroups = [ordered]@{
    addons  = 'Расширения'
    net     = 'Сеть и местоположение'
    render  = 'Отрисовка и устройства'
    session = 'Сеанс и закладки'
}
$IdentitySwitches = [ordered]@{
    realMedia = @{
        Group = 'render'
        Default = $false; Title = 'Настоящие микрофон и камера'
        Hint = 'Подмена медиа-устройств выключается: сайт работает с настоящими микрофоном и камерой машины, но после разрешения видит их настоящие названия. Сгенерированные устройства остаются в файле личности.'
    }
    noWebRtc = @{
        Group = 'net'
        Default = $false; Title = 'Выключить WebRTC'
        Hint = 'WebRTC выключен всегда, даже с прокси. Без прокси он выключен и так. Звонки в браузере не работают, а у обычного Firefox WebRTC включён.'
    }
    # Включено по умолчанию: наши правки движка (engine-overrides\overrides.json,
    # set browser.startup.page = 3) и так восстанавливают сеанс у всех личностей.
    # Выключенный переключатель пишет в user.js 0 — пустая страница, как у Camoufox без правок.
    restoreSession = @{
        Group = 'session'
        Default = $true; Title = 'Открывать вкладки прошлого сеанса'
        Hint = 'При запуске браузер восстанавливает вкладки, открытые при прошлом закрытии (browser.startup.page = 3). Выключено — открывается пустая страница.'
    }
    # Движок передаёт координаты geolocation:* сразу, в обход разрешения: при запрете
    # (политика «блокировать новые запросы») сайт видел permissions = denied и
    # всё равно получал координаты — противоречие видно любой странице.
    geoAllow = @{
        Group = 'net'
        Default = $false; Title = 'Передавать сайтам координаты личности'
        Hint = 'Выключено: местоположение запрещено, как в Firefox с «Блокировать новые запросы на доступ к местоположению» — сайт видит запрет и получает отказ. Включено: разрешение выдано (granted) и сайт без вопроса получает координаты личности (geolocation:*). Включайте только для сайтов, которым нужна геолокация.'
    }
    # camoucore включает шум canvas (случайные пиксели при каждом чтении, как
    # resistFingerprinting), когда личность заявляет не ту видеокарту, на которой
    # выполняет отрисовку машина (VM, другой ПК). Сервисы проверки это сразу обнаруживают: BrowserScan −10%
    # «canvas подменён», Pixelscan «Masking detected», CreepJS «rgba noise». Без
    # шума canvas как у обычного Firefox: стабилен в сеансе, между запусками
    # меняется его собственной защитой от отпечатков (проверено на Firefox 161).
    canvasNoise = @{
        Group = 'render'
        Default = $false; Title = 'Шум canvas (как Tor Browser / LibreWolf)'
        Hint = 'Включено: чтение canvas и WebGL возвращает случайные пиксели, если личность сгенерирована с шумом (camoucore включает его, когда видеокарта личности отличается от той, на которой выполняет отрисовку машина). Сайты видят «Firefox с защитой от отпечатков» — таких браузеров мало, сервисы проверки отмечают подмену. Выключено: пиксели настоящие, как у обычного Firefox.'
    }
    # canvas и WebGL отрисовывает видеокарта машины, на которой запущен браузер.
    # Подмена названия на хосте даёт расхождение с пикселями, которое сверяет
    # антифрод; camoucore заявляет настоящую карту, только если она есть в его
    # базе, иначе выбирает другую. По умолчанию включено вне VM: в VM настоящая
    # отрисовка программная (Microsoft Basic Render Driver, как у серверов).
    realGpu = @{
        Group = 'render'
        Default = -not $vmGpu; Title = 'Настоящая видеокарта и процессор'
        Hint = 'WebGL, WebGPU и вычисления процессора — как у этой машины: подмена видеокарты и процессора из личности не применяется, браузер сообщает настоящие значения, и они совпадают с отрисовкой canvas и WebGL. По умолчанию включено на обычном компьютере и выключено в VM, где отрисовка программная.'
    }
    ublock = @{
        Group = 'addons'
        Default = $true; Title = 'uBlock Origin'
        Hint = 'Блокировщик рекламы в этой личности. Выключение удаляет uBlock из профиля вместе с его настройками.'
    }
    # Расширение с addons.mozilla.org ($ExtraAddons): скрипт в страницу оно внедряет
    # только на сайтах, где его включили кнопкой, остальные страницы не меняются.
    allowCopy = @{
        Group = 'addons'
        Default = $false; Title = 'Копирование на сайтах (Absolute Enable Right Click & Copy)'
        Hint = 'Расширение снимает запрет выделения, копирования и правого клика. Включается на нужном сайте кнопкой расширения на панели браузера, на остальных сайтах страницы не изменяются. Загружается с addons.mozilla.org при первом включении (около 30 КБ, подпись Mozilla, контрольная сумма закреплена в лаунчере). Выключение удаляет расширение из профиля.'
    }
    # Для ротируемых прокси с оплатой за трафик. Картинки и шрифты не трогаются:
    # без них не работает капча, и антибот-системы это замечают.
    saveTraffic = @{
        Group = 'net'
        Default = $false; Title = 'Экономия трафика (для повторных посещений, не для регистрации)'
        Hint = 'Видео и звук не воспроизводятся автоматически (media.autoplay.default = 5) и загружают только заголовок; видео и звук больше 50 КБ не загружаются (расширение лаунчера, как «большие медиаэлементы» в uBlock); браузер ничего не загружает заранее (prefetch, предварительные соединения). Картинки и шрифты загружаются как обычно. Сайт может обнаружить запрет автозапуска, поэтому режим предназначен для повторных посещений, а не для регистрации.'
    }
    # Закладки создаёт расширение лаунчера (bookmarks API) в профиле личности;
    # страницам закладки не видны.
    checkBookmarks = @{
        Group = 'session'
        Default = $false; Title = 'Закладки сайтов проверки IP и отпечатка'
        Hint = 'Папка «Проверка» на панели закладок: сайты проверки IP, утечек и отпечатка браузера (BrowserLeaks, 2ip.io, BrowserScan, CreepJS и другие). Создаётся расширением лаунчера при запуске браузера; удалённую вручную закладку лаунчер повторно не добавляет. Выключение удаляет папку при следующем запуске. Список — раздел bookmarks в presets\warmup-sites.json, свои закладки — в presets\my-warmup-sites.json.'
    }
}
# prefs переключателя «Экономия трафика»: записываются в блок лаунчера в user.js,
# выключил — лаунчер удаляет их оттуда и из prefs.js.
$SaveTrafficPrefs = [ordered]@{
    'media.autoplay.default' = 5                     # не играть сами ни видео, ни звук
    'media.preload.default' = 1                      # только метаданные
    'media.preload.auto' = 1
    'network.prefetch-next' = $false                 # <link rel=prefetch>
    'network.dns.disablePrefetch' = $true
    'network.dns.disablePrefetchFromHTTPS' = $true
    'network.predictor.enabled' = $false             # предсказание соединений и загрузок
    'network.predictor.enable-prefetch' = $false
    'network.http.speculative-parallel-limit' = 0    # соединения при наведении на ссылку
    'browser.urlbar.speculativeConnect.enabled' = $false
    'browser.places.speculativeConnect.enabled' = $false
}
$SaveTrafficLargeMediaKB = 50
# Переключатель «Настоящая видеокарта и процессор»: ключи config и prefs подмены,
# которые не передаются браузеру (prefs camoucore идут в ветку по умолчанию и в
# prefs.js не сохраняются).
$RealGpuConfigPattern = '^(webGl2?:|cpu:)'
$RealGpuPrefs = @('dom.webgpu.enabled', 'gfx.blacklist.webgpu', 'general.cpu_identity', 'webgl.enable-webgl2', 'webgl.force-enabled')
# Цели шума canvas camoucore (camoucore/camoufox/host_rendering.py).
$CanvasPlaceholderTargets = @('+CanvasImageExtractionPrompt', '+CanvasExtractionBeforeUserInputIsBlocked', '+CanvasExtractionFromThirdPartiesIsBlocked')
# Переключатели, которые убирают расширение из профиля: ключ -> gecko id.
$SwitchAddonIds = @{ ublock = 'uBlock0@raymondhill.net' }
# Расширения с addons.mozilla.org по переключателю (выключены по умолчанию): XPI с
# подписью Mozilla загружается один раз в runtime\addons\ и копируется в профиль.
# Сумма SHA256 закреплена: другой файл не устанавливается.
$ExtraAddons = [ordered]@{
    allowCopy = @{
        Id = '{9350bc42-47fb-4598-ae0f-825e3dd9ceba}'; Title = 'Absolute Enable Right Click & Copy'; Version = '1.3.9resigned1'
        Page = 'https://addons.mozilla.org/firefox/addon/absolute-enable-right-click/'
        Url = 'https://addons.mozilla.org/firefox/downloads/file/4274207/absolute_enable_right_click-1.3.9resigned1.xpi'
        Sha256 = '46CD0BE06EB1DECC2095B1AFD47FD11AEE80DB7D5576B59F8794246EF65301FF'
    }
}
$ExtraAddonsDir = Join-Path $Root 'runtime\addons'

# Значения переключателей с учётом умолчаний. Errors — неверные значения,
# Warnings — неизвестные ключи (их нет в этой версии лаунчера).
function Read-IdentitySwitches($Document) {
    $values = [ordered]@{}
    foreach ($k in $IdentitySwitches.Keys) { $values[$k] = $IdentitySwitches[$k].Default }
    $errors = @(); $warnings = @()
    $raw = $Document['switches']
    if ($null -ne $raw) {
        if ($raw -isnot [System.Collections.IDictionary]) { $errors += 'switches должен быть объектом { "имя": true/false }' }
        else {
            foreach ($k in $raw.Keys) {
                if (-not $IdentitySwitches.Contains($k)) { $warnings += "switches.${k}: такого переключателя нет (есть: $(@($IdentitySwitches.Keys) -join ', '))"; continue }
                if ($raw[$k] -isnot [bool]) { $errors += "switches.${k}: нужно true или false"; continue }
                $values[$k] = $raw[$k]
            }
        }
    }
    return [pscustomobject]@{ Values = $values; Errors = $errors; Warnings = $warnings }
}

# Задаёт переключатель личности и записывает файл. Блок switches находится перед
# prefs и config, чтобы его было видно сразу.
function Set-IdentitySwitch([string]$Name, [string]$Key, [bool]$On) {
    if (-not $IdentitySwitches.Contains($Key)) { throw "нет переключателя '$Key'" }
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $switches = if ($doc['switches'] -is [System.Collections.IDictionary]) { $doc['switches'] } else { [ordered]@{} }
    if ($On -eq $IdentitySwitches[$Key].Default) { $switches.Remove($Key) } else { $switches[$Key] = $On }
    $new = [ordered]@{}
    $placed = $false
    foreach ($k in $doc.Keys) {
        if ($k -eq 'switches') { continue }
        if (-not $placed -and $k -in 'prefs', 'config') {
            if ($switches.Count) { $new['switches'] = $switches }
            $placed = $true
        }
        $new[$k] = $doc[$k]
    }
    if (-not $placed -and $switches.Count) { $new['switches'] = $switches }
    return Save-IdentityText $Name (ConvertTo-IdentityText $new)
}

# Экран личности = монитор этой машины (Set-ConfigScreen) и запись файла.
function Set-IdentityScreenToDisplay([string]$Name) {
    $display = Get-DisplayScreen
    if (-not $display) { throw 'монитор не определился' }
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    if ($doc['config'] -isnot [System.Collections.IDictionary]) { throw "у личности нет объекта 'config'" }
    Set-ConfigScreen $doc['config'] $display
    return Save-IdentityText $Name (ConvertTo-IdentityText $doc)
}

# ---- резервная копия личностей ----------------------------------------------------
#
# Личности (identities\) и свои пресеты в git не хранятся: резервная копия — zip с ними.
# Профили браузера (куки, история) не входят: они большие и живут в
# %LOCALAPPDATA%\Camoufox\Profiles\.
function Get-DefaultBackupPath {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    return Join-Path $docs ('camoufox-identities-{0:yyyyMMdd-HHmm}.zip' -f (Get-Date))
}

function Backup-Identities([string]$ZipPath) {
    if (-not $ZipPath) { $ZipPath = Get-DefaultBackupPath }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $files = @()
    if (Test-Path -LiteralPath $ProfilesDir) {
        $files += @(Get-ChildItem -LiteralPath $ProfilesDir -File -Force | Where-Object { $_.Name -ne '.gitkeep' -and $_.Name -notlike '*.tmp' -and $_.Name -notlike '*.lock' } |
            ForEach-Object { @{ Path = $_.FullName; Entry = 'identities/' + $_.Name } })
    }
    if (Test-Path -LiteralPath $MyPresetsFile) { $files += @{ Path = $MyPresetsFile; Entry = 'presets/my-presets.json' } }
    if (Test-Path -LiteralPath $ProxyAccountsFile) { $files += @{ Path = $ProxyAccountsFile; Entry = 'presets/proxy-accounts.json' } }
    if (Test-Path -LiteralPath $TunnelsFile) { $files += @{ Path = $TunnelsFile; Entry = 'presets/tunnels.json' } }
    $ownWarmup = Join-Path $DataDir 'my-warmup-sites.json'
    if (Test-Path -LiteralPath $ownWarmup) { $files += @{ Path = $ownWarmup; Entry = 'presets/my-warmup-sites.json' } }
    if (-not $files.Count) { throw 'нечего сохранять: в identities\ нет файлов' }
    [void][IO.Directory]::CreateDirectory((Split-Path $ZipPath))
    $tmp = "$ZipPath.tmp"
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $fs = [IO.File]::Open($tmp, 'CreateNew')
    try {
        $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        try { foreach ($f in $files) { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.Path, $f.Entry) } }
        finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $ZipPath -Force
    return [pscustomobject]@{ Path = $ZipPath; Count = $files.Count; Size = (Get-Item -LiteralPath $ZipPath).Length }
}

# ---- версия и обновление лаунчера ---------------------------------------
#
# Релизы лаунчера — на GitHub; к каждому GitHub Actions прикладывает
# camoufox-launcher-<тег>.zip (проект + Camoufox.exe + version.txt) и
# SHA256SUMS.txt. Обновление записывает файлы релиза поверх папки лаунчера и не
# трогает своё: identities\, presets\my-presets.json, engine\, runtime\,
# addons\. Профили браузера живут в %LOCALAPPDATA% и тоже не затрагиваются.
# Заменённые файлы сначала копируются в %LOCALAPPDATA%\Camoufox\update-backup\.
$LauncherRepo     = 'HansGlorias/camoufox-launcher'
$LauncherStateDir = Join-Path $env:LOCALAPPDATA 'Camoufox'
$LauncherSettingsPath = Join-Path $LauncherStateDir 'settings.json'
$UpdateStatePath  = Join-Path $LauncherStateDir 'update-check.json'
# Что обновление не трогает (пути от корня, через \; * — всё внутри).
$UpdateKeep = @('identities\*', 'presets\my-presets.json', 'presets\proxy-accounts.json', 'presets\tunnels.json', 'engine\*', 'runtime\*', 'addons\*')

# Версия этой копии: version.txt из релиза; в git-клоне — git describe; иначе $null.
function Get-LauncherVersion {
    $file = Join-Path $Root 'version.txt'
    if (Test-Path -LiteralPath $file) { return ([IO.File]::ReadAllText($file)).Trim() }
    if (Test-LauncherIsGit) {
        $r = Invoke-Git @('describe', '--tags', '--always')
        if ($r.Code -eq 0 -and $r.Out) { return ($r.Out -split "`r?`n")[0].Trim() }
    }
    return $null
}

function Test-LauncherIsGit { return [bool](Test-Path -LiteralPath (Join-Path $Root '.git')) }

# git в папке лаунчера отдельным процессом: PowerShell 5.1 при
# ErrorActionPreference = Stop падает от любой строки git в stderr.
# Итог: Code, Out (stdout), Err (stderr); git не найден — Code = -1.
function Invoke-Git([string[]]$Arguments, [int]$TimeoutSec = 60) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.Arguments = (@('-C', "`"$Root`"") + @($Arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    try { $p = [Diagnostics.Process]::Start($psi) } catch { return [pscustomobject]@{ Code = -1; Out = ''; Err = 'git не найден' } }
    $errTask = $p.StandardError.ReadToEndAsync(); $outTask = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch { }; return [pscustomobject]@{ Code = -1; Out = ''; Err = "git не ответил за $TimeoutSec с" } }
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $outTask.Result.Trim(); Err = $errTask.Result.Trim() }
}

# 'v0.0.3' / 'v0.0.3-2-gabc' -> [version] 0.0.3; $null, если не похоже на версию.
function ConvertTo-LauncherVersion([string]$Tag) {
    if ($Tag -match '^v?(\d+\.\d+(?:\.\d+){0,2})') { return [version]$Matches[1] }
    return $null
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ConvertTo-DeepHashtable (ConvertFrom-Json ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8))) } catch { return $null }
}

function Write-JsonFile([string]$Path, $Value) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 10), (New-Object Text.UTF8Encoding($false)))
}

# Настройки лаунчера на этой машине (не личностей): %LOCALAPPDATA%\Camoufox\settings.json.
function Get-LauncherSetting([string]$Key, $Default) {
    $s = Read-JsonFile $LauncherSettingsPath
    if ($s -and $s.Contains($Key)) { return $s[$Key] }
    return $Default
}

function Set-LauncherSetting([string]$Key, $Value) {
    $s = Read-JsonFile $LauncherSettingsPath
    if (-not $s) { $s = [ordered]@{} }
    $s[$Key] = $Value
    Write-JsonFile $LauncherSettingsPath $s
}

# Последний релиз лаунчера на GitHub: тег, версия, дата, заметки, ссылки на zip и суммы.
function Get-LauncherLatestRelease {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'camoufox-launcher'; 'Accept' = 'application/vnd.github+json' }
    # Invoke-RestMethod в PowerShell 5.1 читает ответ не в UTF-8 (заметки релиза
    # по-русски превращаются в кракозябры): берём байты и декодируем сами.
    try {
        $resp = Invoke-WebRequest "https://api.github.com/repos/$LauncherRepo/releases/latest" -Headers $headers -TimeoutSec 20 -UseBasicParsing
        $r = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()))
    } catch { throw "GitHub недоступен: $($_.Exception.Message)" }
    $zip = @($r.assets | Where-Object { $_.name -like 'camoufox-launcher-*.zip' }) | Select-Object -First 1
    $sums = @($r.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' }) | Select-Object -First 1
    return [ordered]@{
        tag = [string]$r.tag_name; version = [string](ConvertTo-LauncherVersion $r.tag_name)
        published = [string]$r.published_at; page = [string]$r.html_url; notes = [string]$r.body
        zipName = $(if ($zip) { [string]$zip.name }); zipUrl = $(if ($zip) { [string]$zip.browser_download_url })
        sumsUrl = $(if ($sums) { [string]$sums.browser_download_url })
    }
}

# Проверка обновления: итог пишется в update-check.json (окно показывает его
# сразу при следующем запуске, не дожидаясь сети).
function Test-LauncherUpdate {
    # В git-клоне версия — git describe по локальным тегам: без свежих тегов
    # клон на коде новой версии считал бы себя старым.
    if (Test-LauncherIsGit) { [void](Invoke-Git @('fetch', '--tags', '--quiet', 'origin') 60) }
    $current = Get-LauncherVersion
    $latest = Get-LauncherLatestRelease
    $cur = ConvertTo-LauncherVersion $current
    $new = ConvertTo-LauncherVersion $latest.tag
    $state = [ordered]@{
        checked = (Get-Date).ToString('yyyy-MM-dd HH:mm'); current = $current
        latest = $latest.tag; page = $latest.page; notes = $latest.notes
        # Без версии (старый zip без version.txt) любой релиз считается новее.
        newer = [bool]($new -and (-not $cur -or $new -gt $cur))
    }
    Write-JsonFile $UpdateStatePath $state
    return $state
}

function Get-LauncherUpdateState { return Read-JsonFile $UpdateStatePath }

# Пора ли проверять в фоне: раз в 12 часов, если не выключено в настройках.
function Test-UpdateCheckDue {
    if (-not (Get-LauncherSetting 'updateCheck' $true)) { return $false }
    $state = Get-LauncherUpdateState
    if (-not $state -or -not $state['checked']) { return $true }
    try { $last = [datetime]::ParseExact([string]$state['checked'], 'yyyy-MM-dd HH:mm', $null) } catch { return $true }
    return ((Get-Date) - $last).TotalHours -ge 12
}

function Test-UpdateKeep([string]$Relative) {
    foreach ($pattern in $UpdateKeep) {
        if ($Relative -like $pattern) {
            # identities\.gitkeep из релиза безвреден, остальное в identities\ — своё.
            return -not ($Relative -eq 'identities\.gitkeep')
        }
    }
    return $false
}

# Обновление git-клона: git pull --ff-only (архив поверх рабочей копии
# разошёлся бы с репозиторием). Свои незакоммиченные правки не трогаем.
function Install-LauncherGitUpdate([scriptblock]$Progress) {
    $say = { param($t) if ($Progress) { & $Progress $t } }
    $from = Get-LauncherVersion
    $dirty = Invoke-Git @('status', '--porcelain', '--untracked-files=no')
    if ($dirty.Code -ne 0) { throw "git status: $($dirty.Err)" }
    if ($dirty.Out) { throw "в папке есть незакоммиченные правки — git pull не выполняется:`n$($dirty.Out)" }
    & $say 'git pull --ff-only...'
    $pull = Invoke-Git @('pull', '--ff-only', '--quiet') 180
    if ($pull.Code -ne 0) { throw "git pull: $(if ($pull.Err) { $pull.Err } else { $pull.Out })" }
    [void](Invoke-Git @('fetch', '--tags', '--quiet', 'origin') 60)
    $to = Get-LauncherVersion
    & $say "готово: $from -> $to"
    Test-LauncherUpdate | Out-Null
    return [ordered]@{ from = $from; to = $to; changed = $(if ($from -ne $to) { 'git pull' } else { 0 }); added = 0; kept = 0; backup = $null; git = $true }
}

# Устанавливает последний релиз поверх этой папки (в git-клоне — git pull).
function Install-LauncherUpdate([scriptblock]$Progress) {
    $say = { param($t) if ($Progress) { & $Progress $t } }
    if (Test-LauncherIsGit) { return Install-LauncherGitUpdate $Progress }
    $current = Get-LauncherVersion
    $rel = Get-LauncherLatestRelease
    if (-not $rel.zipUrl -or -not $rel.sumsUrl) { throw "в релизе $($rel.tag) нет архива лаунчера или SHA256SUMS.txt" }
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path -LiteralPath $curl)) { throw "нет $curl" }

    $work = Join-Path $LauncherStateDir ('tmp\update\' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($work)
    try {
        $zip = Join-Path $work $rel.zipName
        $sums = Join-Path $work 'SHA256SUMS.txt'
        & $say "загрузка $($rel.zipName)..."
        & $curl -L --fail -sS --retry 2 -o $zip $rel.zipUrl
        if ($LASTEXITCODE -ne 0) { throw "не удалось скачать $($rel.zipName) (curl $LASTEXITCODE)" }
        & $curl -L --fail -sS --retry 2 -o $sums $rel.sumsUrl
        if ($LASTEXITCODE -ne 0) { throw "не удалось скачать SHA256SUMS.txt (curl $LASTEXITCODE)" }
        $sumPattern = '^([0-9a-f]{64})\s+\*?' + [regex]::Escape($rel.zipName) + '$'
        $want = $null
        foreach ($line in [IO.File]::ReadAllLines($sums)) { if (-not $want -and $line.Trim() -match $sumPattern) { $want = $Matches[1] } }
        if (-not $want) { throw "в SHA256SUMS.txt нет суммы для $($rel.zipName)" }
        $have = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($have -ne $want) { throw "SHA256 архива не совпадает с SHA256SUMS.txt — архив не установлен" }
        & $say 'SHA256 совпадает, распаковка...'

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $unpacked = Join-Path $work 'x'
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $unpacked)
        $top = @(Get-ChildItem -LiteralPath $unpacked -Directory)
        $src = if ($top.Count -eq 1 -and -not @(Get-ChildItem -LiteralPath $unpacked -File).Count) { $top[0].FullName } else { $unpacked }
        if (-not (Test-Path -LiteralPath (Join-Path $src 'launcher\camoufox-core.ps1'))) { throw 'в архиве нет launcher\camoufox-core.ps1 — это не релиз лаунчера' }

        $stamp = '{0}-{1:yyyyMMdd-HHmmss}' -f $(if ($current) { $current } else { 'unknown' }), (Get-Date)
        $backup = Join-Path $LauncherStateDir "update-backup\$stamp"
        $changed = 0; $added = 0; $kept = 0
        foreach ($f in Get-ChildItem -LiteralPath $src -Recurse -File -Force) {
            $rel2 = $f.FullName.Substring($src.Length + 1)
            if (Test-UpdateKeep $rel2) { $kept++; continue }
            $dest = Join-Path $Root $rel2
            if (Test-Path -LiteralPath $dest) {
                if ((Get-FileHash -LiteralPath $dest).Hash -eq (Get-FileHash -LiteralPath $f.FullName).Hash) { continue }
                $b = Join-Path $backup $rel2
                [void][IO.Directory]::CreateDirectory((Split-Path $b))
                Copy-Item -LiteralPath $dest -Destination $b -Force
                $changed++
            } else { $added++ }
            [void][IO.Directory]::CreateDirectory((Split-Path $dest))
            try { Copy-Item -LiteralPath $f.FullName -Destination $dest -Force }
            catch {
                # Запущенный exe не перезаписать, но можно отодвинуть (как Update-LauncherExe).
                $old = "$dest.old"
                Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
                Rename-Item -LiteralPath $dest -NewName (Split-Path $old -Leaf)
                Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
            }
        }
        # В старых архивах (до 0.0.4) version.txt нет: версию знаем по тегу релиза.
        [IO.File]::WriteAllText((Join-Path $Root 'version.txt'), "$($rel.tag)`n")
        & $say "готово: $($rel.tag), заменено $changed, новых $added"
        Test-LauncherUpdate | Out-Null
        return [ordered]@{
            from = $current; to = $rel.tag; changed = $changed; added = $added; kept = $kept
            backup = $(if ($changed) { $backup } else { $null })
        }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Блок лаунчера в user.js профиля браузера. Ключи, которые лаунчер задавал
# раньше, а теперь не задаёт (у личности убрали прокси), удаляются и из
# prefs.js — тогда Firefox берёт свои значения по умолчанию.
$UserJsBegin = '// ==== camoufox-launcher: начало (пишет лаунчер при запуске, не править) ===='
$UserJsEnd   = '// ==== camoufox-launcher: конец ===='

function ConvertTo-UserPrefLine([string]$Name, $Value) {
    $literal = if ($Value -is [bool]) { $Value.ToString().ToLower() }
               elseif (Test-Number $Value) { [string]$Value }
               else { ConvertTo-Json ([string]$Value) -Compress }
    return 'user_pref({0}, {1});' -f (ConvertTo-Json $Name -Compress), $literal
}

function Set-ManagedUserPrefs([string]$ProfileDir, $Prefs) {
    $userJs = Join-Path $ProfileDir 'user.js'
    $prefsJs = Join-Path $ProfileDir 'prefs.js'
    $text = if (Test-Path -LiteralPath $userJs) { [IO.File]::ReadAllText($userJs) } else { '' }
    $old = @()
    $pattern = '(?s)\r?\n?' + [regex]::Escape($UserJsBegin) + '.*?' + [regex]::Escape($UserJsEnd) + '\r?\n?'
    $m = [regex]::Match($text, $pattern)
    if ($m.Success) {
        $old = @([regex]::Matches($m.Value, 'user_pref\("([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
        $text = $text.Remove($m.Index, $m.Length)
    }
    # Те же ключи вне блока (старые лаунчеры писали intl.accept_languages
    # отдельной строкой) убираются: значение одно — из блока.
    $text = (@($text -split "`r?`n" | Where-Object {
        -not ($_ -match '^\s*user_pref\("([^"]+)"' -and $Prefs.Contains($Matches[1]))
    }) -join "`r`n")
    $lines = @($UserJsBegin) + @($Prefs.Keys | ForEach-Object { ConvertTo-UserPrefLine $_ $Prefs[$_] }) + @($UserJsEnd)
    $text = $text.TrimEnd() + $(if ($text.Trim()) { "`r`n" } else { '' }) + ($lines -join "`r`n") + "`r`n"
    [IO.File]::WriteAllText($userJs, $text, (New-Object Text.UTF8Encoding($false)))

    $gone = @($old | Where-Object { -not $Prefs.Contains($_) })
    if ($gone.Count -and (Test-Path -LiteralPath $prefsJs)) {
        $kept = @([IO.File]::ReadAllLines($prefsJs) | Where-Object {
            -not ($_ -match '^user_pref\("([^"]+)"' -and $gone -contains $Matches[1])
        })
        [IO.File]::WriteAllLines($prefsJs, [string[]]$kept, (New-Object Text.UTF8Encoding($false)))
    }
}

# properties.json рядом с браузером: @{ ключ = запись }. $null, если файла нет.
function Get-PropertyMap([string]$ExePath) {
    $path = Join-Path (Split-Path $ExePath) 'properties.json'
    if (-not (Test-Path $path)) { return $null }
    try {
        $entries = ConvertTo-DeepHashtable (ConvertFrom-Json ((Get-Content $path -Raw -Encoding UTF8).TrimStart([char]0xFEFF)))
    } catch {
        Warn "properties.json не читается: $($_.Exception.Message)"
        return $null
    }
    $map = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($entry in @($entries)) {
        if ($entry -is [System.Collections.IDictionary] -and $entry['property']) {
            $map[$entry['property']] = $entry
        }
    }
    return $map
}

function Test-ConfigType($Value, [string]$Type) {
    switch ($Type) {
        'str'    { return $Value -is [string] }
        'uint'   { return ($Value -is [int] -or $Value -is [long]) -and $Value -ge 0 -and $Value -le [uint32]::MaxValue }
        'int'    { return ($Value -is [int] -or $Value -is [long]) -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue }
        'double' { return (Test-Number $Value) -and ![double]::IsNaN($Value) -and ![double]::IsInfinity($Value) }
        'bool'   { return $Value -is [bool] }
        'array'  { return $Value -is [array] }
        'dict'   { return $Value -is [System.Collections.IDictionary] }
        default  { return $false }
    }
}

function New-Finding($Key, $Value, $Reason, $Suggestion) {
    # Keep large WebGL tables and arrays out of the diagnostic report.
    $actual = if ($null -eq $Value) { 'null' }
              elseif ($Value -is [System.Collections.IDictionary]) { "объект ($($Value.Count) ключей)" }
              elseif ($Value -is [array]) { "массив ($($Value.Count) элементов)" }
              else { Shorten (ConvertTo-Json -InputObject $Value -Compress) 180 }
    [pscustomobject]@{ Key=$Key; Actual=$actual; Reason=$Reason; Suggestion=$Suggestion }
}

function Get-QualityFindings($Config, $Prefs, $PropertyMap) {
    if (!$PropertyMap) {
        New-Finding 'properties.json' $null 'Схема ключей не проверена.' 'Укажите -Exe с доступной схемой рядом с браузером.'
    } else {
        foreach ($key in $Config.Keys) {
            $entry = $PropertyMap[$key]
            if (!$entry) {
                $candidate = $key.Replace(':','.')
                $tip = 'Проверьте точное имя и регистр в properties.json.'
                if ($PropertyMap.Contains($candidate)) {
                    $tip = if ($Config.Contains($candidate)) { "Сверьте с уже заданным '$candidate'; не перезаписывайте его." }
                           else { "Используйте '$candidate'." }
                }
                New-Finding $key $Config[$key] 'Нет такого ключа в схеме сборки.' $tip
            } elseif ($entry['removed']) {
                New-Finding $key $Config[$key] "Ключ удалён в $($entry['removed'])." 'Удалите устаревший ключ из новой версии профиля.'
            } elseif (!(Test-ConfigType $Config[$key] $entry['type'])) {
                New-Finding $key $Config[$key] "Тип по схеме: $($entry['type'])." 'Используйте JSON-значение указанного типа и диапазона.'
            }
        }
    }

    foreach ($axis in 'Width','Height') {
        $total = 'screen.' + $axis.ToLowerInvariant()
        $available = "screen.avail$axis"
        foreach ($key in $total,$available) {
            if ((Test-Number $Config[$key]) -and $Config[$key] -le 0) {
                New-Finding $key $Config[$key] 'Размер экрана должен быть положительным.' 'Укажите размер в CSS-пикселях.'
            }
        }
        if ((Test-Number $Config[$available]) -and (Test-Number $Config[$total]) -and $Config[$available] -gt $Config[$total]) {
            New-Finding $available $Config[$available] "Превышает $total = $($Config[$total])." 'Сверьте полный и доступный размер одного экрана.'
        }
    }
    foreach ($item in @{ 'geolocation:latitude'=90; 'geolocation:longitude'=180 }.GetEnumerator()) {
        $v = $Config[$item.Key]
        if ((Test-Number $v) -and [Math]::Abs([double]$v) -gt $item.Value) {
            New-Finding $item.Key $v 'Координата за пределами диапазона.' "Допустимо от -$($item.Value) до $($item.Value)."
        }
    }
    foreach ($key in 'navigator.userAgent','headers.User-Agent') {
        $ua = $Config[$key]
        if (!$ua) { continue }
        if (!$BuildMajor) {
            New-Finding $key $ua 'Версия установленной сборки неизвестна.' 'Проверьте version.json или application.ini рядом с -Exe.'
        } elseif ($ua -match '(?:Firefox/|rv:)(\d+)') {
            $versions = [regex]::Matches([string]$ua,'(?:Firefox/|rv:)(\d+)')
            if (@($versions | Where-Object { $_.Groups[1].Value -ne [string]$BuildMajor }).Count) {
                New-Finding $key $ua "Версия UA отличается от Firefox $BuildMajor." "Для этой сборки используйте rv:$BuildMajor.0 и Firefox/$BuildMajor.0."
            }
        }
    }
    if ($Config['headers.User-Agent'] -and $Config['navigator.userAgent'] -and
        $Config['headers.User-Agent'] -cne $Config['navigator.userAgent']) {
        New-Finding 'headers.User-Agent' $Config['headers.User-Agent'] 'HTTP и navigator.userAgent различаются.' 'Сверьте обе строки UA.'
    }

    # Язык интерфейса intl.locale.requested может отличаться от языка контента.
    $primary = [string]$Config['navigator.language']
    $languageSources = [ordered]@{
        'locale:all' = $Config['locale:all']
        'prefs.intl.accept_languages' = $Prefs['intl.accept_languages']
        'headers.Accept-Language' = $Config['headers.Accept-Language']
    }
    $referenceList = ''
    foreach ($key in $languageSources.Keys) {
        $value = $languageSources[$key]
        if ($value -isnot [string] -or !$value.Trim()) { continue }
        $tags = @(($value -split ',') | ForEach-Object { $_.Trim() })
        if ($key -eq 'headers.Accept-Language') {
            $weighted = @()
            foreach ($token in $tags) {
                if ($token -notmatch '^(?<tag>[a-z]{1,8}(?:-[a-z0-9]{1,8})*|\*)(?:\s*;\s*q=(?<q>0(?:\.\d{0,3})?|1(?:\.0{0,3})?))?$') {
                    New-Finding $key $value 'Некорректный языковой тег или вес q.' 'Используйте, например: fi-FI,fi;q=0.9,en;q=0.8.'
                    $weighted=@(); break
                }
                $tag=$Matches.tag
                $q=if ($Matches.q) { [double]::Parse($Matches.q,[Globalization.CultureInfo]::InvariantCulture) } else { 1 }
                if ($q -gt 0 -and $tag -ne '*') { $weighted += [pscustomobject]@{ Tag=$tag; Weight=-$q; Order=$weighted.Count } }
            }
            $tags = @($weighted | Sort-Object Weight,Order | ForEach-Object { $_.Tag })
            # Свои веса (en;q=0.5 по старой формуле, пропуски) видны серверу:
            # Firefox для тех же языков шлёт 0.9, 0.8, ...
            $firefoxHeader = ConvertTo-FirefoxAcceptLanguage $tags
            if ($tags.Count -gt 1 -and $tags.Count -eq @($value -split ',').Count -and ($value -replace '\s', '') -cne $firefoxHeader) {
                New-Finding $key $value "Веса q не как у Firefox: для этих языков Firefox шлёт '$firefoxHeader'." 'Уберите headers.Accept-Language (браузер построит его сам) или «Согласовать по списку языков» в «Настройках».'
            }
        }
        if (!$tags.Count) { continue }
        $first = $tags[0]
        if (!$primary) { $primary=$first }
        elseif ($primary -ne $first) {
            New-Finding $key $value "Основной язык '$first' отличается от '$primary' в других настройках контента." 'Сверьте порядок языков и веса q; язык интерфейса менять не требуется.'
        }
        $orderedTags = $tags -join ', '
        if (!$referenceList) { $referenceList=$orderedTags }
        elseif ($referenceList -ne $orderedTags -and $first -eq $primary) {
            New-Finding $key $value "Список языков отличается от '$referenceList'." 'Сверьте дополнительные языки и их приоритеты; подтвердите намеренное различие.'
        }
    }
}

function Get-ProfileProblems([System.Collections.IDictionary]$Config, [System.Collections.IDictionary]$Prefs, $PropertyMap) {
    $errors = @()
    $warnings = @()

    foreach ($name in 'webGl:vendor', 'webGl:renderer') {
        if ($Config.Contains($name) -and $Config[$name] -isnot [string]) {
            $errors += "$name должен быть строкой"
        }
    }
    foreach ($name in 'webGl:supportedExtensions', 'webGl2:supportedExtensions') {
        if (-not $Config.Contains($name)) { continue }
        if ($Config[$name] -is [string] -or $Config[$name] -isnot [System.Collections.IEnumerable]) {
            $errors += "$name должен быть массивом строк"
            continue
        }
        foreach ($extension in $Config[$name]) {
            if ($extension -isnot [string]) { $errors += "$name должен содержать только строки"; break }
        }
    }
    foreach ($name in 'webGl:parameters', 'webGl2:parameters') {
        if (-not $Config.Contains($name)) { continue }
        if ($Config[$name] -isnot [System.Collections.IDictionary]) {
            $errors += "$name должен быть объектом"
            continue
        }
        foreach ($enum in $Config[$name].Keys) {
            $value = $Config[$name][$enum]
            if ($null -eq $value -or $value -is [bool] -or $value -is [string] -or (Test-Number $value)) { continue }
            # Массивы: диапазоны [мин, макс], VIEWPORT/SCISSOR_BOX и цвета из
            # четырёх чисел, COLOR_WRITEMASK из четырёх boolean, списки форматов.
            if ($value -is [System.Collections.IEnumerable] -and $value -isnot [string]) {
                $items = @($value)
                if (@($items | Where-Object { -not ((Test-Number $_) -or $_ -is [bool]) }).Count -eq 0) { continue }
            }
            $errors += "$name['$enum']: число, boolean, строка, null или массив чисел/boolean"
        }
    }
    foreach ($name in 'webGl:shaderPrecisionFormats', 'webGl2:shaderPrecisionFormats') {
        if (-not $Config.Contains($name)) { continue }
        if ($Config[$name] -isnot [System.Collections.IDictionary]) {
            $errors += "$name должен быть объектом"
            continue
        }
        foreach ($key in $Config[$name].Keys) {
            $format = $Config[$name][$key]
            if ($format -isnot [System.Collections.IDictionary]) {
                $errors += "$name['$key'] должен быть объектом {rangeMin, rangeMax, precision}"
                continue
            }
            foreach ($field in 'rangeMin', 'rangeMax', 'precision') {
                if ($format[$field] -isnot [int] -and $format[$field] -isnot [long]) {
                    $errors += "$name['$key']: поле '$field' должно быть целым числом"
                }
            }
        }
    }
    foreach ($key in $Prefs.Keys) {
        $value = $Prefs[$key]
        if ($value -is [string] -or $value -is [bool] -or $value -is [int] -or $value -is [long]) { continue }
        if ($value -is [double] -and $value -eq [math]::Floor($value)) { continue }
        $errors += "pref '$key': допустимы строка, целое число или boolean"
    }
    $findings = @(Get-QualityFindings $Config $Prefs $PropertyMap)
    foreach ($f in $findings) {
        $warnings += "$($f.Key) = $($f.Actual): $($f.Reason) $($f.Suggestion)"
    }

    $hasWebGl  = $Config.Contains('webGl:renderer') -or $Config.Contains('webGl:parameters') -or $Config.Contains('webGl:shaderPrecisionFormats')
    $hasWebGl2 = $Config.Contains('webGl2:parameters') -or $Config.Contains('webGl2:supportedExtensions') -or $Config.Contains('webGl2:shaderPrecisionFormats')
    if ($Config.Contains('webGl:renderer') -and -not $Config.Contains('webGl:parameters')) {
        $warnings += 'webGl:renderer без webGl:parameters: лимиты останутся от хоста'
    }
    if ($Config.Contains('webGl:parameters') -and -not $Config.Contains('webGl:renderer')) {
        $warnings += 'webGl:parameters без webGl:renderer: строка GPU останется хостовой'
    }
    if ($hasWebGl2 -and $Prefs['webgl.enable-webgl2'] -eq $false) {
        $warnings += 'есть ключи webGl2, но webgl.enable-webgl2=false'
    }
    if ($hasWebGl -and -not $hasWebGl2 -and $Prefs['webgl.enable-webgl2'] -ne $false) {
        $warnings += 'WebGL2 включён, но параметров webGl2 нет: его лимиты останутся хостовыми'
    }

    return [pscustomobject]@{ Errors = $errors; Warnings = $warnings; Findings = $findings }
}

function Get-ProfileSummary([string]$Path) {
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    $retiredNote = $null; $localTunnel = $null; $retired = $null
    $summary = [ordered]@{
        Name     = $name
        BrowserProfileArgs = @()
        BrowserDataDir = $null
        OS       = 'хост'
        Browser  = ''
        GPU      = 'хост'
        Screen   = 'хост'
        WebGL2   = 'да'
        Locale   = ''
        LangTag  = '—'
        LangList = ''
        TimeZone = '—'
        Groups   = 0
        Missing  = @()
        MissingFields = @()
        Findings = @()
        Readable = $false
        Complete = $false
        StrictOk = $false
        WebGlMode = '—'
        Keys     = 0
        WarnCount = 0
        State    = 'ok'
        StateText = 'ok'
        Changed  = ''
        Problem  = 'ok'
        Errors   = @()
        Warnings = @()
        Config   = $null
        Prefs    = $null
        Proxy    = $null
        ProxyText = 'нет'
        ProxyRef = $null          # прокси через учётную запись (proxy-session.ps1)
        ProxyRefError = $null     # учётная запись (туннель) не найдена или шаблон не собирается
        Tunnel   = $null          # прокси через туннель: имя из presets\tunnels.json (tunnels.ps1)
        ProxyPin = $null
        ProxyCheck = $null
        BrowserCheck = $null      # проверка браузером (Test-IdentityBrowser): ok, date, ip, error
        Generated = $null
        UaFrom   = $null
        Switches = $null
        Mark     = $null          # цвет метки (marks.ps1): в списке и на значке в панели задач
        Note     = ''             # комментарий личности (поле note)
        Tags     = @()            # теги личности (поле tags)
        RenderNote = $null        # видеокарта личности не та, что выполняет отрисовку (Get-RenderMismatchNote)
        Transfer = $null          # личность импортирована из файла переноса (transfer.ps1): from, exported, imported
    }
    try {
        $file = Get-Item $Path
        $summary.Changed = $file.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        $document = Read-ProfileDocument $Path
        if ($document -isnot [System.Collections.IDictionary]) { throw 'профиль должен быть JSON-объектом' }
        $merged = Merge-Profile $document
        # Без browserProfile у личности свой профиль браузера Profiles\<имя>.
        $binding = if ($document.Contains('browserProfile')) { $document['browserProfile'] } else { @{ mode = 'isolated' } }
        if ($binding) {
            if ($binding -isnot [System.Collections.IDictionary]) { throw 'browserProfile должен быть объектом' }
            switch ($binding['mode']) {
                'registered' {
                    $registered = $binding['name']
                    if ($registered -isnot [string] -or $registered -notmatch '^[\w-][\w.-]*$') { throw 'Некорректное имя зарегистрированного профиля Firefox' }
                    # -new-instance, а не -no-remote: браузер принимает адреса от второго
                    # запуска с тем же профилем (прогрев на открытой личности, marks.ps1).
                    $summary.BrowserProfileArgs = @('-new-instance','-P',$registered)
                }
                'isolated' {
                    $directory = if ($binding.Contains('directoryName')) { $binding['directoryName'] } else { $name }
                    if ($directory -isnot [string] -or !(Test-ProfileName $directory)) { throw 'Некорректное имя каталога профиля' }
                    $summary.BrowserDataDir = Join-Path $BrowserProfilesRoot $directory
                    $summary.BrowserProfileArgs = @('-new-instance','-profile',$summary.BrowserDataDir)
                }
                default { throw 'browserProfile.mode: укажите registered или isolated' }
            }
        }
        if ($document.Contains('proxy') -and $null -ne $document['proxy']) {
            if (Test-ProxyRefValue $document['proxy']) {
                # Учётная запись и шаблон хранятся в presets\proxy-accounts.json: их ошибка —
                # предупреждение (личность остаётся правимой), запуск всё равно
                # не пройдёт проверку сеанса.
                $summary.ProxyRef = ConvertTo-ProxyRef $document['proxy']
                $summary.ProxyText = Format-ProxyRefText $summary.ProxyRef
                try { $summary.Proxy = Get-ProxyRefSpec $summary.ProxyRef (Get-ProxyAccount $summary.ProxyRef.Account) $summary.ProxyRef.N }
                catch { $summary.ProxyRefError = $_.Exception.Message }
            } elseif (Test-TunnelRefValue $document['proxy']) {
                # Туннель удалён или его ссылка сломана — предупреждение, как у учётной записи;
                # запуск без прокси такой личности запрещён (Start-IdentityBrowser).
                $summary.Tunnel = Get-TunnelRefName $document['proxy']
                $summary.ProxyText = "tunnel:$($summary.Tunnel)"
                try { $summary.Proxy = Get-TunnelProxySpec $summary.Tunnel }
                catch { $summary.ProxyRefError = $_.Exception.Message }
            } else {
                $summary.Proxy = ConvertTo-ProxySpec $document['proxy']
                $summary.ProxyText = $summary.Proxy.Display
                # Адрес 127.0.0.1:<порт туннеля> — личность этого туннеля: ядро запускается
                # перед проверкой и запуском так же, как у tunnel:имя.
                $localTunnel = Find-TunnelByLocalProxy $document['proxy']
                if ($localTunnel) {
                    $summary.Tunnel = $localTunnel
                    $summary.Proxy | Add-Member -NotePropertyName Tunnel -NotePropertyValue $localTunnel -Force
                } elseif ($retired = Find-RetiredTunnelPort $document['proxy']) {
                    $retiredNote = "прокси 127.0.0.1:$retired — порт удалённого туннеля: браузер не выйдет в сеть. Задайте личности туннель (tunnel:имя) или другой прокси"
                }
            }
        }
        if ($document.Contains('proxyPin')) { $summary.ProxyPin = ConvertTo-ProxyPin $document['proxyPin'] }
        if ($document['proxyCheck'] -is [System.Collections.IDictionary]) { $summary.ProxyCheck = $document['proxyCheck'] }
        if ($document['generated'] -is [System.Collections.IDictionary]) { $summary.Generated = $document['generated'] }
        if ($document['browserCheck'] -is [System.Collections.IDictionary]) {
            $summary.BrowserCheck = $document['browserCheck']
        }
        if ($document['transfer'] -is [System.Collections.IDictionary]) { $summary.Transfer = $document['transfer'] }
        $switchRead = Read-IdentitySwitches $document
        $summary.Switches = $switchRead.Values
        $markRead = Read-IdentityMark $document
        $summary.Mark = $markRead.Key
        $noteRead = Read-IdentityNote $document
        $summary.Note = $noteRead.Note
        $summary.Tags = @($noteRead.Tags)
        $config = $merged.Config
        $prefs  = $merged.Prefs
        # UA — с версией движка (файл не меняется, меняется то, что передаётся браузеру).
        $summary.UaFrom = Update-ConfigBrowserVersion $config
        $summary.Config = $config
        $summary.Readable = $true
        $summary.Prefs  = $prefs
        $summary.Keys   = $config.Count

        $platform = [string]$config['navigator.platform']
        $ua       = [string]$config['navigator.userAgent']
        if ($platform -eq 'Win32' -or $ua -match 'Windows') { $summary.OS = 'Windows' }
        elseif ($platform -eq 'MacIntel' -or $ua -match 'Macintosh|Mac OS X') { $summary.OS = 'macOS' }
        elseif ($platform -like 'Linux*' -or $ua -match 'Linux|X11') { $summary.OS = 'Linux' }
        if ($ua -match 'rv:(\d+)') { $summary.Browser = "Firefox $($Matches[1])" }

        $renderer = [string]$config['webGl:renderer']
        $vendor   = [string]$config['webGl:vendor']
        if ($summary.Switches['realGpu'] -and $MachineGpu) { $summary.GPU = Shorten "$MachineGpu (машины)" 44 }
        elseif ($renderer) { $summary.GPU = Shorten $renderer 44 }
        elseif ($vendor) { $summary.GPU = Shorten $vendor 44 }

        if ($config['screen.width'] -and $config['screen.height']) {
            $summary.Screen = '{0}x{1}' -f $config['screen.width'], $config['screen.height']
        }

        $langAll = [string]$config['locale:all']
        $langTag = ''
        if ($langAll) { $langTag = ($langAll -split ',')[0].Trim() }
        else { $langTag = (@($config['locale:language'], $config['locale:region']) | Where-Object { $_ }) -join '-' }
        if (-not $langTag) { $langTag = [string]$config['navigator.language'] }
        if (-not $langTag) { $langTag = '—' }
        $summary.Locale   = $langTag
        $summary.LangTag  = $langTag
        $summary.LangList = if ($langAll) { $langAll } else { $langTag }
        $summary.TimeZone = if ($config['timezone']) { [string]$config['timezone'] } else { '—' }

        $required = $CompletenessGroups
        $missing = @()
        foreach ($group in $required.Keys) {
            $gaps = @(foreach ($key in $required[$group]) {
                $v = $config[$key]
                $present = switch ($group) {
                    # Без UA и platform браузер сообщает свои настоящие значения —
                    # это полная группа. Неполна только частичная подмена.
                    'navigator'   { ($v -is [string] -and ![string]::IsNullOrWhiteSpace($v)) -or
                                    (!$config['navigator.userAgent'] -and !$config['navigator.platform']) }
                    'screen'      { (Test-ConfigType $v 'uint') -and $v -gt 0 }
                    'geolocation' { Test-Number $v }
                    'voices'      { $v -is [array] -and $v.Count -gt 0 }
                    'locale'      { @('locale:all','locale:language','navigator.language' | Where-Object {
                        $config[$_] -is [string] -and ![string]::IsNullOrWhiteSpace($config[$_])
                    }).Count -gt 0 }
                    'intl prefs'  { $prefs[$key] -is [string] -and ![string]::IsNullOrWhiteSpace($prefs[$key]) }
                    # Без явного заголовка Firefox строит его из intl.accept_languages.
                    'Accept-Language' { ($v -is [string] -and ![string]::IsNullOrWhiteSpace($v)) -or
                                        ($prefs['intl.accept_languages'] -is [string] -and ![string]::IsNullOrWhiteSpace($prefs['intl.accept_languages'])) }
                    default       { $v -is [string] -and ![string]::IsNullOrWhiteSpace($v) }
                }
                if (!$present) { $key }
            })
            if ($gaps.Count) {
                $missing += $group
                $summary.MissingFields += $gaps
            }
        }
        $summary.Missing = $missing
        $summary.Complete = $missing.Count -eq 0
        $summary.Groups  = 8 - $missing.Count

        $hasTables = $false
        foreach ($tableKey in 'webGl:parameters', 'webGl:supportedExtensions', 'webGl:shaderPrecisionFormats',
                              'webGl2:parameters', 'webGl2:supportedExtensions', 'webGl2:shaderPrecisionFormats') {
            if ($config.Contains($tableKey)) { $hasTables = $true; break }
        }
        if ($hasTables) { $summary.WebGlMode = 'таблицы' }
        elseif ($config['webGl:vendor'] -or $config['webGl:renderer']) { $summary.WebGlMode = 'строки' }

        if ($prefs['webgl.enable-webgl2'] -eq $false) { $summary.WebGL2 = 'нет' }

        $problems = Get-ProfileProblems $config $prefs $Properties
        if ($summary.Proxy -and -not $summary.ProxyRef -and -not $config['webrtc:ipv4'] -and -not $config['webrtc:ipv6']) {
            $problems.Warnings = @($problems.Warnings) + 'прокси есть, а webrtc:ipv4 нет: WebRTC покажет не адрес выхода прокси. «Проверить прокси» → «Применить к личности» задаст его'
        }
        if (($summary.Proxy -or $summary.ProxyRef -or $summary.Tunnel) -and -not $summary.BrowserDataDir) {
            $problems.Errors = @($problems.Errors) + 'прокси работает только с browserProfile.mode = isolated (своя папка профиля)'
        }
        if ($summary.ProxyRefError) { $problems.Warnings = @($problems.Warnings) + "прокси: $($summary.ProxyRefError)" }
        if ($summary.ProxyPin -and -not $summary.ProxyRef) {
            $problems.Warnings = @($problems.Warnings) + 'proxyPin работает только с прокси через учётную запись (@имя_записи): сейчас не проверяется'
        }
        if ($summary.ProxyRef -and $summary.ProxyPin -and $summary.ProxyPin.TimeZone -and $config['timezone'] -and $config['timezone'] -ne $summary.ProxyPin.TimeZone) {
            $problems.Warnings = @($problems.Warnings) + "пояс личности $($config['timezone']), а привязка прокси $($summary.ProxyPin.TimeZone): «Проверить прокси» → «Применить к личности»"
        }
        if ($switchRead.Errors.Count) { $problems.Errors = @($problems.Errors) + $switchRead.Errors }
        if ($switchRead.Warnings.Count) { $problems.Warnings = @($problems.Warnings) + $switchRead.Warnings }
        if ($markRead.Error) { $problems.Warnings = @($problems.Warnings) + $markRead.Error }
        if ($noteRead.Error) { $problems.Warnings = @($problems.Warnings) + $noteRead.Error }
        $display = Get-DisplayScreen
        if ($display -and (Test-Number $config['screen.width']) -and (Test-Number $config['screen.height'])) {
            $w = [int]$config['screen.width']; $h = [int]$config['screen.height']
            $shown = "экран личности $w × $h, монитор $($display.Text)"
            if ($w -lt $display.Width -or $h -lt $display.Height) {
                $problems.Warnings = @($problems.Warnings) + "${shown}: развёрнутое окно окажется больше экрана, это видно странице. Экран должен совпадать с монитором машины, где живёт личность"
            } elseif ($w -gt $display.Width -or $h -gt $display.Height) {
                $problems.Warnings = @($problems.Warnings) + "${shown}: окно личности не поместится на монитор. Экран должен совпадать с монитором машины, где живёт личность"
            }
            # В VirtualBox разрешение гостя по умолчанию следует за размером окна VM
            # (1920 × 984 и т.п.) — подгонять под него личность значит дать ей
            # экран, которого у людей не бывает.
            if ($VmKind -and ($w -ne $display.Width -or $h -ne $display.Height)) {
                $problems.Warnings[-1] += '. ' + (Get-VmScreenHint)
            }
        }
        $gpuNote = Get-RenderMismatchNote $renderer $summary.Generated $prefs -RealGpu ([bool]$summary.Switches['realGpu'])
        if ($gpuNote) { $problems.Warnings = @($problems.Warnings) + $gpuNote; $summary.RenderNote = $gpuNote }
        $summary.Errors    = $problems.Errors
        $summary.Findings  = $problems.Findings
        $summary.Warnings  = $problems.Warnings
        # Проверка браузером не прошла — личность с замечанием, а не «ok».
        if ($summary.BrowserCheck -and $summary.BrowserCheck['ok'] -eq $false) {
            $summary.Warnings = @($summary.Warnings) + "браузер не открыл страницу через прокси (проверка $($summary.BrowserCheck['date'])): $($summary.BrowserCheck['error']). Проверить снова: «Проверить браузер» или -CheckBrowser"
        }
        if ($retiredNote) { $summary.Warnings = @($summary.Warnings) + $retiredNote }
        $summary.WarnCount = @($summary.Warnings).Count
        $summary.StrictOk = $summary.Complete -and !$summary.Errors.Count -and !$summary.WarnCount
        if ($problems.Errors.Count) { $summary.Problem = Shorten $problems.Errors[0] 50 }
        if ($problems.Errors.Count) { $summary.State = 'err' }
        elseif ($summary.Keys -eq 0) { $summary.State = 'empty' }
        elseif ($missing.Count) { $summary.State = 'partial' }
        elseif ($summary.WarnCount) { $summary.State = 'warn' }
        else { $summary.State = 'ok' }
        $summary.StateText = switch ($summary.State) {
            'err'     { 'ошибка' }
            'empty'   { 'пустой' }
            'partial' { 'частичный' }
            'warn'    { 'замечания' }
            default   { 'ok' }
        }
    } catch {
        $summary.Errors = @($_.Exception.Message)
        $summary.Problem = Shorten $_.Exception.Message 50
        $summary.State = 'err'
        $summary.StateText = 'ошибка'
    }
    return [pscustomobject]$summary
}

function Get-ProfileNames {
    return @(Get-ChildItem $ProfilesDir -Filter *.json -ErrorAction SilentlyContinue |
        Sort-Object Name | ForEach-Object { $_.BaseName })
}

function Get-ProfileSummaries {
    foreach ($name in Get-ProfileNames) {
        Get-ProfileSummary (Join-Path $ProfilesDir ($name + '.json'))
    }
}

function Get-CoresText([int]$Cores) {
    $suffix = if ($Cores % 100 -ge 11 -and $Cores % 100 -le 14) { 'ядер' } elseif ($Cores % 10 -eq 1) { 'ядро' } elseif ($Cores % 10 -ge 2 -and $Cores % 10 -le 4) { 'ядра' } else { 'ядер' }
    return "$Cores $suffix"
}

function Get-LastProfile {
    if (-not (Test-Path $LastPath)) { return $null }
    $name = (Get-Content $LastPath -Raw -ErrorAction SilentlyContinue).Trim().TrimStart([char]0xFEFF)
    if ($name) { return $name }
    return $null
}

function Set-LastProfile([string]$Name) {
    # Подсказка для меню; сбой записи не должен мешать запуску.
    try { [IO.File]::WriteAllText($LastPath, $Name, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

# ---- генерация профилей: клон = личность из базы + оборудование из пресета ----

# Пресеты оборудования: fingerprint-presets.json — как в репозитории Camoufox, не правим;
# my-presets.json — свои пресеты и список исключённых из случайного выбора:
#   { "excluded": ["<id>", ...], "presets": { "windows": [ { "label": "...", "navigator": {...}, ... } ] } }
# id пресета — первые 8 знаков SHA-1 от его оборудования (navigator, screen, webgl, speechVoices),
# поэтому он не меняется при обновлении файла Camoufox, если сам пресет не менялся.
$PresetOsKeys = @('windows', 'macos', 'linux')
$GpuVendorNames = [ordered]@{
    intel = 'Intel'; nvidia = 'NVIDIA'; amd = 'AMD'; apple = 'Apple'; software = 'программный'; other = 'другой'
}
$script:IdentityData = $null
$script:IdentityDataKey = ''
$script:PresetCatalog = $null
$script:PresetCatalogKey = ''

function Get-FileStamp([string]$Path) {
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $item) { return '-' }
    return '{0}|{1}' -f $item.LastWriteTimeUtc.Ticks, $item.Length
}

function Read-IdentityData {
    $key = Get-FileStamp $PresetsFile
    if ($null -ne $script:IdentityData -and $script:IdentityDataKey -eq $key) { return $script:IdentityData }
    if (-not (Test-Path $PresetsFile)) { $script:IdentityData = $null; return $null }
    $script:IdentityData = ConvertFrom-Json ((Get-Content $PresetsFile -Raw -Encoding UTF8).TrimStart([char]0xFEFF))
    $script:IdentityDataKey = $key
    return $script:IdentityData
}

# Свои пресеты: всегда объект с excluded (строки) и presets.<ос> (массивы).
function Read-MyPresets {
    $data = [ordered]@{ excluded = @(); presets = [ordered]@{ windows = @(); macos = @(); linux = @() } }
    if (-not (Test-Path -LiteralPath $MyPresetsFile)) { return $data }
    $text = [IO.File]::ReadAllText($MyPresetsFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
    if (-not $text.Trim()) { return $data }
    try { $json = ConvertFrom-Json $text }
    catch { throw "my-presets.json не читается: $($_.Exception.Message)" }
    $data.excluded = @($json.excluded | Where-Object { $_ } | ForEach-Object { [string]$_ })
    foreach ($os in $PresetOsKeys) {
        if ($json.presets -and $json.presets.$os) { $data.presets[$os] = @($json.presets.$os | Where-Object { $_ }) }
    }
    return $data
}

function Save-MyPresets($Data) {
    [void][IO.Directory]::CreateDirectory($DataDir)
    $out = [ordered]@{ excluded = @($Data.excluded | Sort-Object -Unique); presets = [ordered]@{} }
    foreach ($os in $PresetOsKeys) { $out.presets[$os] = @($Data.presets[$os]) }
    $json = (Format-JsonText ($out | ConvertTo-Json -Depth 20 -Compress)) + "`n"
    $tmp = $MyPresetsFile + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    [IO.File]::Copy($tmp, $MyPresetsFile, $true)
    Remove-Item -LiteralPath $tmp -Force
    $script:PresetCatalog = $null
}

# Текст для хеша: ключи по порядку, без пробелов. Не обязан быть валидным JSON.
function ConvertTo-CanonicalText($Value) {
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [System.Collections.IDictionary]) {
        [string[]]$keys = @($Value.Keys | ForEach-Object { [string]$_ })
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        $parts = foreach ($k in $keys) { '"' + $k + '":' + (ConvertTo-CanonicalText $Value[$k]) }
        return '{' + (@($parts) -join ',') + '}'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $props = @{}
        foreach ($p in $Value.PSObject.Properties) { $props[$p.Name] = $p.Value }
        [string[]]$keys = @($props.Keys)
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        $parts = foreach ($k in $keys) { '"' + $k + '":' + (ConvertTo-CanonicalText $props[$k]) }
        return '{' + (@($parts) -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = foreach ($item in $Value) { ConvertTo-CanonicalText $item }
        return '[' + (@($parts) -join ',') + ']'
    }
    return [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-PresetId($Preset) {
    $hardware = [ordered]@{
        navigator = $Preset.navigator; screen = $Preset.screen; webgl = $Preset.webgl; speechVoices = $Preset.speechVoices
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-CanonicalText $hardware))
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $hash = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    return (($hash[0..3] | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-GpuVendorKey([string]$Vendor, [string]$Renderer) {
    foreach ($text in $Renderer, $Vendor) {
        if (-not $text) { continue }
        if ($text -match 'Basic Render|SwiftShader|llvmpipe|softpipe') { return 'software' }
        if ($text -match 'NVIDIA|GeForce|Quadro') { return 'nvidia' }
        if ($text -match '\bAMD\b|Radeon|\bATI\b') { return 'amd' }
        if ($text -match 'Apple') { return 'apple' }
        if ($text -match 'Intel') { return 'intel' }
    }
    return 'other'
}

# «ANGLE (Intel, Intel(R) HD Graphics 400 Direct3D11 vs_5_0 ps_5_0), or similar» -> «Intel(R) HD Graphics 400».
function Get-GpuShortName([string]$Renderer) {
    if (-not $Renderer) { return '' }
    $name = $Renderer -replace ', or similar$', ''
    if ($name -match '^ANGLE \((.*)\)$') {
        $inner = $Matches[1]
        $comma = $inner.IndexOf(', ')
        if ($comma -ge 0) { $inner = $inner.Substring($comma + 2) }
        $name = $inner
    }
    return ($name -replace '\s+Direct3D\S*.*$', '' -replace '\s+\(0x[0-9A-Fa-f]+\)', '').Trim()
}

function New-PresetItem($Preset, [string]$OsKey, [string]$Source, [int]$Index, [string[]]$Excluded) {
    $id = Get-PresetId $Preset
    $nav = $Preset.navigator; $screen = $Preset.screen; $webgl = $Preset.webgl
    $cores = if ($nav.hardwareConcurrency -is [int] -or $nav.hardwareConcurrency -is [long]) { [int]$nav.hardwareConcurrency } else { $null }
    $width = [int]$screen.width; $height = [int]$screen.height
    $renderer = [string]$webgl.unmaskedRenderer; $vendor = [string]$webgl.unmaskedVendor
    $gpu = if ($renderer -or $vendor) { Get-GpuVendorKey $vendor $renderer } else { '' }
    return [pscustomobject]@{
        Id = $id; Os = $OsKey; Source = $Source; Index = $Index
        Label = [string]$Preset.label
        Excluded = [bool]($Excluded -contains $id)
        Preset = $Preset
        Cores = $cores
        Width = $width; Height = $height
        Screen = $(if ($width -and $height) { "${width}x${height}" } else { '' })
        Gpu = $gpu
        GpuName = $(if ($renderer) { Get-GpuShortName $renderer } else { $vendor })
        Renderer = $renderer
        Voices = @($Preset.speechVoices | Where-Object { $_ }).Count
        Touch = $nav.maxTouchPoints
    }
}

# Все пресеты: сначала Camoufox (порядок файла), затем свои. Без ОС — все три.
function Get-PresetCatalog([string]$OsKey) {
    $key = (Get-FileStamp $PresetsFile) + ';' + (Get-FileStamp $MyPresetsFile)
    if ($null -eq $script:PresetCatalog -or $script:PresetCatalogKey -ne $key) {
        $items = [System.Collections.Generic.List[object]]::new()
        $data = Read-IdentityData
        $mine = Read-MyPresets
        foreach ($os in $PresetOsKeys) {
            $i = 0
            if ($data) { foreach ($p in @($data.presets.$os)) { if ($p) { $items.Add((New-PresetItem $p $os 'camoufox' $i $mine.excluded)) }; $i++ } }
            $i = 0
            foreach ($p in @($mine.presets[$os])) { $items.Add((New-PresetItem $p $os 'own' $i $mine.excluded)); $i++ }
        }
        $script:PresetCatalog = $items.ToArray()
        $script:PresetCatalogKey = $key
    }
    if (-not $OsKey) { return $script:PresetCatalog }
    return @($script:PresetCatalog | Where-Object { $_.Os -eq $OsKey })
}

function Find-Preset([string]$Id) {
    return @(Get-PresetCatalog | Where-Object { $_.Id -eq $Id }) | Select-Object -First 1
}

# Фильтр: @{ Cores = int[]; Screen = 'ШxВ'[]; Gpu = ключи $GpuVendorNames }. Пустое поле — любое значение.
function Test-PresetFilter($Item, $Filter) {
    if (-not $Filter) { return $true }
    $cores = @($Filter.Cores | Where-Object { $_ })
    if ($cores.Count -and -not ($cores -contains $Item.Cores)) { return $false }
    $screens = @($Filter.Screen | Where-Object { $_ })
    if ($screens.Count -and -not ($screens -contains $Item.Screen)) { return $false }
    $gpus = @($Filter.Gpu | Where-Object { $_ })
    if ($gpus.Count -and -not ($gpus -contains $Item.Gpu)) { return $false }
    return $true
}

# Пул случайного выбора: пресеты ОС без исключённых, под фильтр.
function Get-PresetPool([string]$OsKey, $Filter) {
    return @(Get-PresetCatalog $OsKey | Where-Object { -not $_.Excluded -and (Test-PresetFilter $_ $Filter) })
}

function Format-PresetFilter($Filter) {
    $parts = @()
    if (@($Filter.Cores | Where-Object { $_ }).Count) { $parts += 'ядра ' + (@($Filter.Cores) -join '/') }
    if (@($Filter.Screen | Where-Object { $_ }).Count) { $parts += 'экран ' + (@($Filter.Screen) -join '/') }
    if (@($Filter.Gpu | Where-Object { $_ }).Count) { $parts += 'GPU ' + ((@($Filter.Gpu) | ForEach-Object { $GpuVendorNames[$_] }) -join '/') }
    return ($parts -join ', ')
}

function Set-PresetExcluded([string]$Id, [bool]$On) {
    $data = Read-MyPresets
    $list = @($data.excluded | Where-Object { $_ -ne $Id })
    if ($On) { $list += $Id }
    $data.excluded = $list
    Save-MyPresets $data
}

# Проверка текста своего пресета. Итог: @{ Errors; Warnings; Preset; Id }.
function Test-PresetText([string]$OsKey, [string]$Text, [string]$SelfId) {
    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{ Errors = $errors; Warnings = $warnings; Preset = $null; Id = '' }
    if ($OsKey -notin $PresetOsKeys) { $errors.Add("неизвестная ОС: '$OsKey'"); return $result }
    try { $preset = ConvertFrom-Json $Text }
    catch { $errors.Add('не JSON: ' + $_.Exception.Message); return $result }
    if ($preset -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add('пресет должен быть JSON-объектом { ... }'); return $result }
    $known = 'label', 'navigator', 'screen', 'webgl', 'speechVoices'
    foreach ($p in $preset.PSObject.Properties) { if ($p.Name -notin $known) { $warnings.Add("лишний ключ '$($p.Name)' (не используется)") } }
    $isInt = { param($v) $v -is [int] -or $v -is [long] }

    $nav = $preset.navigator
    if ($nav -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("нет объекта 'navigator'") }
    else {
        if (-not (& $isInt $nav.hardwareConcurrency) -or $nav.hardwareConcurrency -lt 1 -or $nav.hardwareConcurrency -gt 256) {
            $errors.Add('navigator.hardwareConcurrency: целое от 1 до 256')
        }
        if ($null -ne $nav.maxTouchPoints -and (-not (& $isInt $nav.maxTouchPoints) -or $nav.maxTouchPoints -lt 0)) {
            $errors.Add('navigator.maxTouchPoints: целое, 0 и больше')
        }
        if ($OsKey -ne 'windows') {
            if ([string]$nav.userAgent -notlike 'Mozilla/5.0 (*') { $errors.Add("navigator.userAgent: нужен для '$OsKey' (Mozilla/5.0 (...) ... Firefox/NN.0)") }
            if (-not $nav.platform) { $errors.Add("navigator.platform: нужен для '$OsKey'") }
            elseif ((Get-OsKey ([string]$nav.platform)) -ne $OsKey) { $errors.Add("navigator.platform '$($nav.platform)' не от '$OsKey'") }
        } elseif ($nav.platform -and [string]$nav.platform -ne 'Win32') {
            $errors.Add("navigator.platform '$($nav.platform)' не от Windows")
        }
    }

    $screen = $preset.screen
    if ($screen -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("нет объекта 'screen'") }
    else {
        foreach ($k in 'width', 'height') {
            if (-not (& $isInt $screen.$k) -or $screen.$k -lt 320 -or $screen.$k -gt 16384) { $errors.Add("screen.${k}: целое от 320 до 16384") }
        }
        foreach ($pair in @(@('availWidth', 'width'), @('availHeight', 'height'))) {
            $v = $screen.($pair[0])
            if ($null -eq $v) { continue }
            if (-not (& $isInt $v) -or $v -lt 1) { $errors.Add("screen.$($pair[0]): целое больше 0") }
            elseif ((& $isInt $screen.($pair[1])) -and $v -gt $screen.($pair[1])) { $errors.Add("screen.$($pair[0]) больше screen.$($pair[1])") }
        }
        if ($null -ne $screen.colorDepth -and $screen.colorDepth -notin 24, 30, 32, 48) { $errors.Add('screen.colorDepth: 24, 30, 32 или 48') }
    }

    $webgl = $preset.webgl
    if ($null -ne $webgl) {
        if ($webgl -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("'webgl' должен быть объектом") }
        elseif ([bool]$webgl.unmaskedVendor -ne [bool]$webgl.unmaskedRenderer) { $errors.Add('webgl: нужны оба поля, unmaskedVendor и unmaskedRenderer') }
    }
    $voices = $preset.speechVoices
    if ($null -ne $voices) {
        foreach ($v in @($voices)) {
            if ($v -isnot [string] -or $v -notmatch '^.+:[A-Za-z]{2,3}(-[A-Za-z0-9]+)*:(local|remote)$') {
                $errors.Add("speechVoices: строки вида 'Имя голоса:en-US:local', а не '$v'")
                break
            }
        }
    }
    if ($null -ne $preset.label -and $preset.label -isnot [string]) { $errors.Add("'label' должен быть строкой") }
    if ($errors.Count) { return $result }

    # Пресет должен давать корректную личность.
    try {
        $config = ConvertFrom-Preset $preset $OsKey $null
        if ($OsKey -eq 'windows') {
            $voiceObjects = ConvertTo-VoiceObjects $preset.speechVoices 'windows'
            if ($voiceObjects.Count) { $config['voices'] = @($voiceObjects) }
        }
        $merged = Merge-Profile ([ordered]@{ config = $config })
        $problems = Get-ProfileProblems $merged.Config $merged.Prefs $Properties
        foreach ($e in $problems.Errors) { $errors.Add("личность из пресета некорректна: $e") }
    } catch { $errors.Add('не удалось собрать личность из пресета: ' + $_.Exception.Message) }

    $id = Get-PresetId $preset
    $twin = Find-Preset $id
    if ($twin -and $twin.Id -ne $SelfId) {
        $where = if ($twin.Source -eq 'own') { 'среди своих' } else { 'в пресетах Camoufox' }
        $errors.Add("такой пресет уже есть $where ($($twin.Os), id $id)")
    }
    $result.Preset = $preset
    $result.Id = $id
    return $result
}

function Add-MyPreset([string]$OsKey, [string]$Text) {
    $check = Test-PresetText $OsKey $Text
    if ($check.Errors.Count) { return $check }
    $data = Read-MyPresets
    $data.presets[$OsKey] = @($data.presets[$OsKey]) + $check.Preset
    Save-MyPresets $data
    return $check
}

function Update-MyPreset([string]$Id, [string]$Text) {
    $item = Find-Preset $Id
    if (-not $item -or $item.Source -ne 'own') { throw "свой пресет '$Id' не найден" }
    $check = Test-PresetText $item.Os $Text $Id
    if ($check.Errors.Count) { return $check }
    $data = Read-MyPresets
    $list = @($data.presets[$item.Os])
    $list[$item.Index] = $check.Preset
    $data.presets[$item.Os] = $list
    if ($check.Id -ne $Id -and $data.excluded -contains $Id) {
        $data.excluded = @($data.excluded | Where-Object { $_ -ne $Id }) + $check.Id
    }
    Save-MyPresets $data
    return $check
}

function Remove-MyPreset([string]$Id) {
    $item = Find-Preset $Id
    if (-not $item -or $item.Source -ne 'own') { throw "свой пресет '$Id' не найден" }
    $data = Read-MyPresets
    $list = [System.Collections.ArrayList]@($data.presets[$item.Os])
    $list.RemoveAt($item.Index)
    $data.presets[$item.Os] = @($list)
    $data.excluded = @($data.excluded | Where-Object { $_ -ne $Id })
    Save-MyPresets $data
}

# Текст пресета для правки: без PS 5.1-отступов, label первым.
function Format-PresetText($Preset) {
    $ordered = [ordered]@{}
    foreach ($k in 'label', 'navigator', 'screen', 'webgl', 'speechVoices') {
        if ($null -ne $Preset.$k) { $ordered[$k] = $Preset.$k }
    }
    return (Format-JsonText ($ordered | ConvertTo-Json -Depth 20 -Compress)) + "`n"
}

# Оборудование личности как пресет: экран, ядра, касания, WebGL-строки, голоса.
function New-PresetFromIdentity([string]$Name) {
    $path = Get-IdentityPath $Name
    $document = Read-ProfileDocument $path
    $c = $document['config']
    if ($c -isnot [System.Collections.IDictionary]) { throw "у личности '$Name' нет объекта config" }
    $os = Get-OsKey ([string]$c['navigator.platform'])
    if (-not $os) { $os = 'windows' }
    $nav = [ordered]@{}
    if ($os -ne 'windows') {
        if ($c['navigator.userAgent']) { $nav.userAgent = [string]$c['navigator.userAgent'] }
        if ($c['navigator.platform']) { $nav.platform = [string]$c['navigator.platform'] }
    }
    $nav.hardwareConcurrency = if ($c['navigator.hardwareConcurrency']) { $c['navigator.hardwareConcurrency'] } else { 8 }
    $nav.maxTouchPoints = if ($null -ne $c['navigator.maxTouchPoints']) { $c['navigator.maxTouchPoints'] } else { 0 }
    $screen = [ordered]@{}
    foreach ($k in 'width', 'height', 'colorDepth', 'availWidth', 'availHeight') {
        if ($null -ne $c["screen.$k"]) { $screen[$k] = $c["screen.$k"] }
    }
    $preset = [ordered]@{ label = "из личности $Name"; navigator = $nav; screen = $screen }
    if ($c['webGl:vendor'] -or $c['webGl:renderer']) {
        $preset.webgl = [ordered]@{ unmaskedVendor = [string]$c['webGl:vendor']; unmaskedRenderer = [string]$c['webGl:renderer'] }
    }
    $voices = @($c['voices'] | Where-Object { $_ } | ForEach-Object {
        $type = if ($_['isLocalService'] -eq $false) { 'remote' } else { 'local' }
        '{0}:{1}:{2}' -f $_['name'], $_['lang'], $type
    })
    if ($voices.Count) { $preset.speechVoices = $voices }
    return [pscustomobject]@{ Os = $os; Text = ((Format-JsonText ($preset | ConvertTo-Json -Depth 10 -Compress)) + "`n") }
}

function Get-BuildFirefoxVersion {
    $dir = Split-Path $ExePath
    $versionJson = Join-Path $dir 'version.json'
    if (Test-Path $versionJson) {
        try {
            $j = ConvertFrom-Json ((Get-Content $versionJson -Raw -Encoding UTF8).TrimStart([char]0xFEFF))
            if ($j.version -match '^(\d+)') { return [int]$Matches[1] }
        } catch { }
    }
    $ini = Join-Path $dir 'application.ini'
    if (Test-Path $ini) {
        $line = Select-String -Path $ini -Pattern '^Version=(\d+)' | Select-Object -First 1
        if ($line) { return [int]$line.Matches[0].Groups[1].Value }
    }
    return $null
}

# Версия Firefox в UA личности — всегда версия движка. UA записывается в личность
# при генерации, а движок потом обновляется: без этого после перехода на новый
# движок страница видела бы UA старой версии при новом поведении JS, CSS и TLS.
# Правит $Config на месте (файл личности не трогает). Возвращает прежнюю версию,
# если подставил другую, иначе $null.
function Update-ConfigBrowserVersion($Config) {
    if (-not $BuildMajor -or $Config -isnot [System.Collections.IDictionary]) { return $null }
    $old = $null
    foreach ($key in 'navigator.userAgent', 'headers.User-Agent') {
        $ua = $Config[$key]
        if ($ua -isnot [string] -or $ua -notmatch '(?:Firefox/|rv:)(\d+)\.\d+') { continue }
        $was = $Matches[1]
        $new = $ua -replace 'Firefox/\d+\.\d+', "Firefox/$BuildMajor.0" -replace 'rv:\d+\.\d+', "rv:$BuildMajor.0"
        if ($new -cne $ua) {
            if (-not $old) { $old = $was }
            $Config[$key] = $new
        }
    }
    return $old
}

# Основной монитор этой машины в CSS-пикселях, как его видит Firefox: размер и
# рабочая область (без панели задач), делённые на масштаб Windows (125% ->
# 1920x1080 становится 1536x864). Поток на время замера переключается в
# per-monitor DPI, чтобы ответ не зависел от того, знает ли процесс (консоль
# или WPF-окно) о масштабе. $null, если узнать не удалось. Кэшируется.
$script:DisplayScreen = $null
$script:DisplayScreenAt = [datetime]::MinValue
function Get-DisplayScreen {
    # Кэш на 30 с: окно лаунчера живёт долго, а разрешение может смениться
    # (в VM — вместе с размером окна VirtualBox).
    if ($script:DisplayScreen -and ((Get-Date) - $script:DisplayScreenAt).TotalSeconds -lt 30) { return $script:DisplayScreen }
    if (-not ('CamoufoxDisplay' -as [type])) {
        # Имя типа не меняется между версиями: Add-Type живёт до конца процесса.
        try {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CamoufoxDisplay {
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr monitor, ref MONITORINFO info);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("shcore.dll")] static extern int GetDpiForMonitor(IntPtr monitor, int type, out uint dpiX, out uint dpiY);
    // Ширина, высота, ширина и высота рабочей области в физических пикселях, DPI,
    // сдвиг рабочей области от края монитора (панель задач слева или сверху).
    public static int[] Primary() {
        IntPtr previous = IntPtr.Zero;
        try { previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
        try {
            IntPtr monitor = MonitorFromPoint(new POINT(), 1);
            MONITORINFO info = new MONITORINFO();
            info.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            if (!GetMonitorInfo(monitor, ref info)) return null;
            uint dpi = 96, dpiY;
            try { if (GetDpiForMonitor(monitor, 0, out dpi, out dpiY) != 0) dpi = 96; }
            catch (DllNotFoundException) { } catch (EntryPointNotFoundException) { }
            return new int[] {
                info.rcMonitor.Right - info.rcMonitor.Left, info.rcMonitor.Bottom - info.rcMonitor.Top,
                info.rcWork.Right - info.rcWork.Left, info.rcWork.Bottom - info.rcWork.Top, (int)dpi,
                info.rcWork.Left - info.rcMonitor.Left, info.rcWork.Top - info.rcMonitor.Top };
        } finally {
            if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous);
        }
    }
}
'@
        } catch { return $null }
    }
    try { $raw = [CamoufoxDisplay]::Primary() } catch { return $null }
    if (-not $raw -or $raw[0] -le 0 -or $raw[1] -le 0) { return $null }
    $scale = if ($raw[4] -gt 0) { $raw[4] / 96.0 } else { 1.0 }
    $css = { param($v) [int][Math]::Round($v / $scale) }
    $script:DisplayScreen = [pscustomobject]@{
        Width = & $css $raw[0]; Height = & $css $raw[1]
        AvailWidth = & $css $raw[2]; AvailHeight = & $css $raw[3]
        AvailLeft = $(if ($raw.Count -gt 5) { & $css $raw[5] } else { 0 })
        AvailTop = $(if ($raw.Count -gt 6) { & $css $raw[6] } else { 0 })
        Scale = [Math]::Round($scale, 4)
        Text = '{0} × {1}' -f (& $css $raw[0]), (& $css $raw[1])
    }
    $script:DisplayScreenAt = Get-Date
    return $script:DisplayScreen
}

# Экран личности = монитор этой машины. Окно браузера Camoufox открывает размером
# window.outerWidth/Height, а развернуть его можно на весь настоящий монитор:
# экран меньше монитора тогда выдаёт подмену (окно шире экрана), экран больше —
# окно не помещается на монитор. Окно (outer, inner, позиция) ужимается в новую
# рабочую область; окно, занимавшее всю прежнюю рабочую область, занимает новую.
function Set-ConfigScreen($Config, $Display) {
    if (-not $Display) { return }
    $oldAvailW = $Config['screen.availWidth']; $oldAvailH = $Config['screen.availHeight']
    $Config['screen.width'] = $Display.Width
    $Config['screen.height'] = $Display.Height
    $Config['screen.availWidth'] = $Display.AvailWidth
    $Config['screen.availHeight'] = $Display.AvailHeight
    # Сдвиг рабочей области — тоже настоящий: генератор иногда выдаёт экран вторым
    # монитором (availLeft = 1920) при окне в screenX = 0, так не бывает.
    if ($Config.Contains('screen.availLeft')) { $Config['screen.availLeft'] = $Display.AvailLeft }
    if ($Config.Contains('screen.availTop')) { $Config['screen.availTop'] = $Display.AvailTop }
    foreach ($axis in 'Width', 'Height') {
        $avail = $Config["screen.avail$axis"]
        $origin = if ($axis -eq 'Width') { $Display.AvailLeft } else { $Display.AvailTop }
        $oldAvail = if ($axis -eq 'Width') { $oldAvailW } else { $oldAvailH }
        $outerKey = "window.outer$axis"
        $outer = $Config[$outerKey]
        if (Test-Number $outer) {
            $outer = if ($oldAvail -and $outer -ge $oldAvail) { $avail } else { [Math]::Min([int]$outer, $avail) }
            $Config[$outerKey] = $outer
        }
        $innerKey = "window.inner$axis"
        if (Test-Number $Config[$innerKey]) {
            $limit = if (Test-Number $outer) { $outer } else { $avail }
            $Config[$innerKey] = [Math]::Min([int]$Config[$innerKey], $limit)
        }
        $posKey = if ($axis -eq 'Width') { 'window.screenX' } else { 'window.screenY' }
        if ((Test-Number $Config[$posKey]) -and (Test-Number $outer)) {
            $Config[$posKey] = [Math]::Max($origin, [Math]::Min([int]$Config[$posKey], $origin + $avail - $outer))
        }
    }
    if ($Config.Contains('window.devicePixelRatio')) { $Config['window.devicePixelRatio'] = $Display.Scale }
}

function Get-OsKey([string]$Platform) {
    if ($Platform -eq 'Win32') { return 'windows' }
    if ($Platform -eq 'MacIntel') { return 'macos' }
    if ($Platform -like 'Linux*') { return 'linux' }
    return $null
}

function Get-PresetOscpu([string]$OsKey) {
    switch ($OsKey) {
        'windows' { return 'Windows NT 10.0; Win64; x64' }
        'macos'   { return 'Intel Mac OS X 10.15' }
        'linux'   { return 'Linux x86_64' }
        default   { return $null }
    }
}

function Get-PresetAppVersion([string]$UserAgent) {
    if (-not ($UserAgent -match '^Mozilla/5\.0 \(([^)]*)\)')) { return $null }
    $kept = @()
    foreach ($token in ($Matches[1] -split ';' | ForEach-Object { $_.Trim() })) {
        if ($token -match '^rv:' -or $token -in 'Win64', 'x64', 'Mobile', 'Tablet' -or
            $token -like 'Linux *' -or $token -like 'Intel Mac OS X*') { continue }
        if ($token -like 'Windows*') { $token = 'Windows' }
        $kept += $token
    }
    if ($kept.Count) { return '5.0 (' + ($kept -join '; ') + ')' }
    return $null
}

function ConvertFrom-Preset($Preset, [string]$OsKey, $Warnings) {
    $config = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    $nav = $Preset.navigator
    # Windows — ОС хоста: UA, platform, oscpu и appVersion не подменяем, Camoufox
    # сообщает настоящие значения своей сборки и они всегда совпадают с движком.
    # Подмена нужна только для чужой ОС (macOS/Linux на Windows-хосте).
    if ($OsKey -ne 'windows') {
        $ua = [string]$nav.userAgent
        $major = Get-BuildFirefoxVersion
        if ($major) {
            $ua = $ua -replace 'Firefox/\d+\.0', "Firefox/$major.0"
            $ua = $ua -replace 'rv:\d+\.0', "rv:$major.0"
        } elseif ($Warnings) {
            $Warnings.Add('version.json/application.ini не найдены: используется версия Firefox из пресета')
        }
        $config['navigator.userAgent'] = $ua
        if ($nav.platform) { $config['navigator.platform'] = [string]$nav.platform }
        $oscpu = Get-PresetOscpu $OsKey
        if ($oscpu) { $config['navigator.oscpu'] = $oscpu }
        $appVersion = Get-PresetAppVersion $ua
        if ($appVersion) { $config['navigator.appVersion'] = $appVersion }
    }
    if ($nav.hardwareConcurrency) { $config['navigator.hardwareConcurrency'] = $nav.hardwareConcurrency }
    if ($null -ne $nav.maxTouchPoints) { $config['navigator.maxTouchPoints'] = $nav.maxTouchPoints }

    $screen = $Preset.screen
    if ($screen.width) { $config['screen.width'] = $screen.width }
    if ($screen.height) { $config['screen.height'] = $screen.height }
    if ($screen.colorDepth) {
        $config['screen.colorDepth'] = $screen.colorDepth
        $config['screen.pixelDepth'] = $screen.colorDepth
    }
    if ($screen.availWidth) { $config['screen.availWidth'] = $screen.availWidth }
    if ($screen.availHeight) { $config['screen.availHeight'] = $screen.availHeight }

    $webgl = $Preset.webgl
    if ($webgl.unmaskedVendor) { $config['webGl:vendor'] = [string]$webgl.unmaskedVendor }
    if ($webgl.unmaskedRenderer) { $config['webGl:renderer'] = [string]$webgl.unmaskedRenderer }
    return $config
}

function ConvertTo-VoiceObjects($SpeechVoices, [string]$OsKey) {
    $out = @()
    foreach ($entry in @($SpeechVoices)) {
        if (-not $entry -or $entry -isnot [string]) { continue }
        $parts = $entry -split ':'
        if ($parts.Count -lt 3) { continue }
        $type = $parts[$parts.Count - 1]
        $lang = $parts[$parts.Count - 2]
        $name = ($parts[0..($parts.Count - 3)] -join ':')
        if ($OsKey -eq 'windows') {
            $out += [ordered]@{
                name = $name
                lang = $lang
                voiceUri = 'urn:moz-tts:sapi:' + $name + '?' + $lang
                isDefault = $false
                isLocalService = ($type -eq 'local')
            }
        }
    }
    return $out
}

function New-CloneResult([string]$Name, $Errors, $Warnings, $OsKey, [string]$PresetId) {
    return [pscustomobject]@{ Name = $Name; Errors = @($Errors); Warnings = @($Warnings); OsKey = $OsKey; PresetId = $PresetId }
}

# Собирает новую личность, ничего не записывая (для предпросмотра и New-CloneProfile).
#   -Filter   @{ Cores; Screen; Gpu } — из каких пресетов выбирать случайно (Test-PresetFilter)
#   -PresetId конкретный пресет вместо случайного выбора (можно и исключённый)
#   -NoGpu    не брать WebGL-строки из пресета: у личности остаются WebGL базы или настоящий GPU
#   -NewName  если задан, проверяется, что такой личности нет (или -Force)
# Итог: Errors, Warnings, OsKey, Document, Item (пресет из каталога), Pool (сколько участвовало в выборе), Problems.
function New-CloneDocument {
    param([string]$FromName, [string]$OsOverride, [int]$Seed, $Filter, [string]$PresetId, [switch]$NoGpu,
          [switch]$PresetScreen, [string]$NewName, [switch]$Force)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $r = [pscustomobject]@{ Errors = @(); Warnings = $warnings; OsKey = $null; Document = $null; Item = $null; Pool = 0; Problems = $null; Display = $null }

    # Без базы (первая личность, генератора нет) — пустая личность: оборудование из
    # пресета, языки и пояс настоящие с этой машины.
    if ($FromName -and !(Test-ProfileName $FromName)) { $r.Errors = @("недопустимое имя базы: '$FromName'"); return $r }
    if ($NewName) {
        $newPath = Join-Path $ProfilesDir ($NewName + '.json')
        if ((Test-Path $newPath) -and -not $Force) { $r.Errors = @("профиль '$NewName' уже существует (используйте -Force)"); return $r }
    }

    if ($FromName) {
        $fromPath = Join-Path $ProfilesDir ($FromName + '.json')
        if (-not (Test-Path $fromPath)) { $r.Errors = @("базовый профиль не найден: $fromPath"); return $r }
        try { $base = Read-ProfileDocument $fromPath }
        catch { $r.Errors = @("профиль '$FromName' не читается: " + $_.Exception.Message); return $r }
    } else {
        $base = [ordered]@{ config = [ordered]@{} }
    }
    if ($base -isnot [System.Collections.IDictionary]) { $r.Errors = @("профиль '$FromName' не является JSON-объектом"); return $r }
    if ($base['config'] -isnot [System.Collections.IDictionary]) { $r.Errors = @("у профиля '$FromName' нет объекта 'config'"); return $r }

    # ОС: из базы, либо -OS. Смена ОС сбрасывает OS-специфичные блоки (WebGL, голоса).
    $baseOs = Get-OsKey ([string]$base['config']['navigator.platform'])
    $osChanged = $false
    if ($OsOverride) {
        if ($OsOverride -notin 'windows', 'macos', 'linux') { $r.Errors = @("недопустимый -OS: '$OsOverride' (windows|macos|linux)"); return $r }
        if ($baseOs -and $OsOverride -ne $baseOs) {
            $warnings.Add("смена ОС '$baseOs' -> '$OsOverride': WebGL-блок и голоса базы будут сброшены")
            $osChanged = $true
        }
        $osKey = $OsOverride
    } elseif ($baseOs) {
        $osKey = $baseOs
    } elseif (-not $base['config']['navigator.userAgent']) {
        # Ни platform, ни UA: профиль на настоящих значениях хоста (Windows).
        $osKey = 'windows'
    } else {
        $warnings.Add("у профиля '$FromName' нет navigator.platform: использую ОС хоста (windows), OS-блоки базы сбрасываются")
        $osKey = 'windows'
        $osChanged = $true   # блоки (WebGL/голоса) с неизвестной ОС не переносим
    }
    $r.OsKey = $osKey

    $data = Read-IdentityData
    $catalog = @(Get-PresetCatalog $osKey)
    if (-not $data -and -not $catalog.Count) { $r.Errors = @("нет данных: $PresetsFile (скопируйте fingerprint-presets.json из репозитория Camoufox в presets\)"); return $r }
    if (-not $catalog.Count) { $r.Errors = @("в fingerprint-presets.json нет пресетов для '$osKey'"); return $r }
    if ($PresetId) {
        $item = @($catalog | Where-Object { $_.Id -eq $PresetId }) | Select-Object -First 1
        if (-not $item) {
            $other = Find-Preset $PresetId
            $r.Errors = @($(if ($other) { "пресет '$PresetId' — для '$($other.Os)', а ОС личности '$osKey' (укажите -OS $($other.Os))" }
                            else { "пресет '$PresetId' не найден (список: -Presets)" }))
            return $r
        }
        $r.Pool = 1
    } else {
        $pool = @(Get-PresetPool $osKey $Filter)
        $r.Pool = $pool.Count
        if (-not $pool.Count) {
            $filterText = Format-PresetFilter $Filter
            $r.Errors = @($(if ($filterText) { "нет пресетов '$osKey' под фильтр: $filterText" }
                            else { "все пресеты '$osKey' исключены из случайного выбора" }))
            return $r
        }
        $rng = if ($Seed) { [System.Random]::new($Seed) } else { [System.Random]::new() }
        $item = $pool[$rng.Next(0, $pool.Count)]
    }
    $r.Item = $item
    $preset = $item.Preset

    if (-not $FromName) {
        $warnings.Add('без базы: языки, часовой пояс и регион будут настоящие с этой машины')
    } elseif (@($base['config'].Keys).Count -eq 0) {
        $warnings.Add("база '$FromName' без личности: генерируется только оборудование")
    }

    $newConfig = ConvertTo-DeepHashtable $base['config']
    foreach ($key in 'navigator.userAgent', 'navigator.platform', 'navigator.oscpu', 'navigator.appVersion',
                     'navigator.hardwareConcurrency', 'navigator.maxTouchPoints',
                     'screen.width', 'screen.height', 'screen.availWidth', 'screen.availHeight',
                     'screen.colorDepth', 'screen.pixelDepth') {
        if ($newConfig.Contains($key)) { [void]$newConfig.Remove($key) }
    }

    # WebGL: сохраняем блок базы (рендерер + таблицы); строки пресета — только если их нет.
    $hasWebGl = $false
    foreach ($key in @($newConfig.Keys)) {
        if ($key -like 'webGl:*' -or $key -like 'webGl2:*') { $hasWebGl = $true; break }
    }
    if ($hasWebGl -and $osChanged) {
        foreach ($key in @($newConfig.Keys)) {
            if ($key -like 'webGl:*' -or $key -like 'webGl2:*') { [void]$newConfig.Remove($key) }
        }
        $hasWebGl = $false
    }

    $presetConfig = ConvertFrom-Preset $preset $osKey $warnings
    foreach ($key in $presetConfig.Keys) {
        if ($key -like 'webGl:*') {
            if (-not $hasWebGl -and -not $NoGpu) { $newConfig[$key] = $presetConfig[$key] }
            continue
        }
        $newConfig[$key] = $presetConfig[$key]
    }
    # Экран — монитор этой машины, пресет даёт остальное оборудование (-PresetScreen — экран пресета).
    if (-not $PresetScreen) {
        $display = Get-DisplayScreen
        if ($display) { Set-ConfigScreen $newConfig $display; $r.Display = $display }
        else { $warnings.Add('монитор не определился: экран взят из пресета') }
    }

    # Голоса: Windows — всегда из пресета; смена ОС на не-Windows — убираем базы.
    if ($osKey -eq 'windows') {
        foreach ($k in @('voices', 'voices:speechd')) { if ($newConfig.Contains($k)) { [void]$newConfig.Remove($k) } }
        $voices = ConvertTo-VoiceObjects $preset.speechVoices 'windows'
        if ($voices.Count) { $newConfig['voices'] = @($voices) }
    } elseif ($osChanged) {
        foreach ($k in @('voices', 'voices:speechd')) { if ($newConfig.Contains($k)) { [void]$newConfig.Remove($k) } }
    }

    $document = [ordered]@{ config = $newConfig }
    if ($base.Contains('browserProfile')) { $document['browserProfile'] = @{ mode = 'isolated' } }
    if ($base['prefs']) { $document['prefs'] = $base['prefs'] }

    # Проверяем до записи, чтобы не оставить битый файл.
    try {
        $merged = Merge-Profile $document
        $problems = Get-ProfileProblems $merged.Config $merged.Prefs $Properties
    } catch {
        $r.Errors = @('не удалось собрать профиль: ' + $_.Exception.Message)
        return $r
    }
    if ($problems.Errors.Count) {
        $r.Errors = @($problems.Errors | ForEach-Object { "сгенерированный профиль некорректен: $_" })
        return $r
    }
    $r.Document = $document
    $r.Problems = $problems
    return $r
}

# Текст файла новой личности: отступы по 2 пробела.
function ConvertTo-IdentityText($Document) {
    return (Format-JsonText ($Document | ConvertTo-Json -Depth 100 -Compress)) + "`n"
}

function New-CloneProfile {
    param([string]$FromName, [string]$NewName, [string]$OsOverride, [int]$Seed, [switch]$Force,
          $Filter, [string]$PresetId, [switch]$NoGpu, [switch]$PresetScreen)
    if (-not $NewName) { return (New-CloneResult '' 'укажите имя нового профиля' @() $null) }
    if (!(Test-ProfileName $NewName)) { return (New-CloneResult $NewName "недопустимое имя: '$NewName'" @() $null) }

    $built = New-CloneDocument -FromName $FromName -OsOverride $OsOverride -Seed $Seed -Filter $Filter `
        -PresetId $PresetId -NoGpu:$NoGpu -PresetScreen:$PresetScreen -NewName $NewName -Force:$Force
    if ($built.Errors.Count) { return (New-CloneResult $NewName $built.Errors @() $null) }

    $newPath = Join-Path $ProfilesDir ($NewName + '.json')
    $json = ConvertTo-IdentityText $built.Document
    try { [IO.File]::WriteAllText($newPath, $json, (New-Object System.Text.UTF8Encoding($false))) }
    catch { return (New-CloneResult $NewName ('не удалось записать профиль: ' + $_.Exception.Message) @() $null) }

    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($w in $built.Warnings) { $warnings.Add([string]$w) }
    foreach ($w in @($built.Problems.Warnings)) { $warnings.Add([string]$w) }
    return (New-CloneResult $NewName @() $warnings.ToArray() $built.OsKey $built.Item.Id)
}

# Пишет JSON в CAMOU_<PREFIX>_1..N, срезав прежние куски этого префикса.
function Set-CamouEnv([string]$Prefix, [string]$Json) {
    Get-ChildItem Env: | Where-Object { $_.Name -like "$Prefix*" } |
        ForEach-Object { Remove-Item "Env:$($_.Name)" }
    $index = 1
    for ($offset = 0; $offset -lt $Json.Length; $offset += $ChunkSize) {
        $length = [Math]::Min($ChunkSize, $Json.Length - $offset)
        Set-Item "Env:${Prefix}_$index" $Json.Substring($offset, $length)
        $index++
    }
}

# camoufox.cfg читает CAMOU_PREFS через ANSI getenv(), поэтому не-ASCII -> \uXXXX.
function ConvertTo-AsciiJson([string]$Json) {
    $builder = New-Object System.Text.StringBuilder
    foreach ($char in $Json.ToCharArray()) {
        if ([int]$char -gt 127) { [void]$builder.AppendFormat('\u{0:x4}', [int]$char) }
        else { [void]$builder.Append($char) }
    }
    return $builder.ToString()
}

# Движок: -Exe; иначе engine\current.txt (имя папки в engine\ или абсолютный путь);
# иначе самая новая engine\<версия>\ с camoufox.exe.
function Resolve-EngineExe {
    $pointer = Join-Path $EngineRoot 'current.txt'
    if (Test-Path $pointer) {
        $target = (Get-Content $pointer -Raw -Encoding UTF8).Trim().TrimStart([char]0xFEFF)
        if ($target) {
            if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $EngineRoot $target }
            return Join-Path $target 'camoufox.exe'
        }
    }
    $dirs = @(Get-ChildItem $EngineRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'camoufox.exe') } |
        Sort-Object { $v = $null; if ([version]::TryParse(($_.Name -replace '-.*$', '' -replace '[^\d.]', ''), [ref]$v)) { $v } else { [version]'0.0' } }, Name)
    if ($dirs.Count) { return Join-Path $dirs[-1].FullName 'camoufox.exe' }
    return Join-Path $EngineRoot 'camoufox.exe'
}

# Имя папки основного движка в engine\ ($null — движка нет или current.txt
# указывает за пределы engine\).
function Get-ActiveEngineName {
    $exe = Resolve-EngineExe
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return $null }
    $dir = Split-Path $exe
    if ((Split-Path $dir) -ne $EngineRoot) { return $null }
    return Split-Path $dir -Leaf
}

function Set-ActiveEngine([string]$Name) {
    $pointer = Join-Path $EngineRoot 'current.txt'
    [IO.File]::WriteAllText($pointer, $Name + "`r`n", (New-Object Text.UTF8Encoding($false)))
}

# Установленные движки и архивы релизов (engine\archive\) для раздела «Движок».
function Get-EngineInventory {
    $active = Get-ActiveEngineName
    $archiveDir = Join-Path $EngineRoot 'archive'
    $zips = @{}
    foreach ($z in @(Get-ChildItem $archiveDir -Filter 'camoufox-*-win.*.zip' -File -ErrorAction SilentlyContinue)) {
        if ($z.Name -match '^camoufox-(.+)-win\.(x86_64|i686)\.zip$') { $zips[$Matches[1]] = $z }
    }
    $items = @()
    foreach ($d in @(Get-ChildItem $EngineRoot -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'camoufox.exe') })) {
        $stamp = Join-Path $d.FullName 'engine-overrides.stamp'
        $items += [pscustomobject]@{
            Version = $d.Name; Installed = $true; Active = ($d.Name -eq $active); Dir = $d.FullName
            Overrides = (Test-Path $stamp); Zip = $zips[$d.Name]
        }
    }
    foreach ($v in $zips.Keys) {
        if (-not ($items | Where-Object { $_.Version -eq $v })) {
            $items += [pscustomobject]@{ Version = $v; Installed = $false; Active = $false; Dir = $null; Overrides = $false; Zip = $zips[$v] }
        }
    }
    return @($items | Sort-Object { $v = $null; if ([version]::TryParse(($_.Version -replace '-.*$', ''), [ref]$v)) { $v } else { [version]'0.0' } }, Version -Descending)
}

# ---- подпись расширений -------------------------------------------------
# Firefox требует подписи: расширение в профиле, у которого хоть один файл не
# совпадает с META-INF/manifest.mf (или есть лишний), он при старте молча
# удаляет — вместе с его настройками. Поэтому перед установкой в профиль
# подпись сверяется по SHA256 из manifest.mf.

# manifest.mf -> @{ 'путь/файла' = 'SHA256 в base64' }. Строки длиннее 72
# символов в JAR-манифесте переносятся, продолжение начинается с пробела.
function Read-AddonDigests([string]$Dir) {
    $mf = Join-Path $Dir 'META-INF\manifest.mf'
    if (-not (Test-Path -LiteralPath $mf)) { return $null }
    $digests = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($line in [IO.File]::ReadAllLines($mf)) {
        if ($line.StartsWith(' ') -and $lines.Count) { $lines[$lines.Count - 1] += $line.Substring(1) } else { $lines.Add($line) }
    }
    $name = $null
    foreach ($line in $lines) {
        if ($line -match '^Name: (.+)$') { $name = $Matches[1] }
        elseif ($name -and $line -match '^SHA256-Digest: (\S+)$') { $digests[$name] = $Matches[1] }
        elseif (-not $line.Trim()) { $name = $null }
    }
    return $digests
}

function Get-Sha256Base64([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($sha.ComputeHash($Bytes)) } finally { $sha.Dispose() }
}

# Расхождения с подписью: 'изменён x', 'лишний x', 'нет x'; пусто — подпись сходится.
function Get-AddonSignatureProblems([string]$Dir) {
    $Dir = (Get-Item -LiteralPath $Dir).FullName.TrimEnd('\')
    $digests = Read-AddonDigests $Dir
    if ($null -eq $digests) { return @('нет META-INF\manifest.mf (расширение не подписано)') }
    $left = [System.Collections.Generic.HashSet[string]]::new([string[]]@($digests.Keys), [StringComparer]::Ordinal)
    $problems = @()
    foreach ($f in Get-ChildItem -LiteralPath $Dir -Recurse -File) {
        $rel = $f.FullName.Substring($Dir.Length + 1).Replace('\', '/')
        if (-not $digests.ContainsKey($rel)) {
            # manifest.mf и файлы подписи в нём не перечислены (cose.* — перечислены).
            if (-not $rel.StartsWith('META-INF/')) { $problems += "лишний $rel" }
            continue
        }
        [void]$left.Remove($rel)
        if ((Get-Sha256Base64 ([IO.File]::ReadAllBytes($f.FullName))) -ne $digests[$rel]) { $problems += "изменён $rel" }
    }
    foreach ($rel in $left) { $problems += "нет $rel" }
    return $problems
}

# Правки Camoufox в подписанных расширениях своего релиза. Сам Camoufox грузит
# их без проверки подписи, а лаунчер устанавливает их в профиль, где подпись обязательна.
$KnownAddonEdits = @(
    # 159.0-beta.43, uBlock Origin 1.75.4: автообновление списков фильтров
    # выключено прямо в коде. У нас его выключает политика (3rdparty в
    # engine-overrides\distribution\policies.json), так что откат ничего не меняет.
    @{ File = 'js/background.js'; From = 'autoUpdate: false,'; To = 'autoUpdate: true,' }
)

# Откатывает известные правки Camoufox, если после отката файл совпадает с
# подписью (иначе файл не трогается). Итог: Fixed — что откачено, Problems —
# что не сходится и после этого (пусто — расширение можно устанавливать).
function Repair-AddonSignature([string]$Dir) {
    $problems = @(Get-AddonSignatureProblems $Dir)
    $fixed = @()
    if ($problems.Count) {
        $digests = Read-AddonDigests $Dir
        # Latin-1 переводит байты в символы один к одному: файл пишется байт в байт.
        $latin1 = [Text.Encoding]::GetEncoding(28591)
        foreach ($edit in $KnownAddonEdits) {
            if ($problems -notcontains "изменён $($edit.File)") { continue }
            $path = Join-Path $Dir $edit.File.Replace('/', '\')
            $text = $latin1.GetString([IO.File]::ReadAllBytes($path))
            if (-not $text.Contains($edit.From)) { continue }
            $bytes = $latin1.GetBytes($text.Replace($edit.From, $edit.To))
            if ((Get-Sha256Base64 $bytes) -ne $digests[$edit.File]) { continue }
            [IO.File]::WriteAllBytes($path, $bytes)
            $fixed += $edit.File
        }
        if ($fixed.Count) { $problems = @(Get-AddonSignatureProblems $Dir) }
    }
    return [pscustomobject]@{ Fixed = $fixed; Problems = $problems }
}

# Расширения из addons\<папка>\ (распакованные, подписанные) копируются в профиль
# браузера как extensions\<id>.xpi: Firefox устанавливает их сам и сохраняет установленными,
# настройки расширения сохраняются. XPI пересобирается, если версия в addons\ другая.
# Отметка о версии — в launcher-addons\ профиля, не в extensions\: файл без .xpi
# Firefox там читает как ссылку на расширение и стирает.
#   $Disabled — gecko id расширений, которых в профиле быть не должно
#   (переключатель личности): их xpi убирается, Firefox удаляет расширение сам.
function Install-ProfileAddons([string]$ProfileDir, [string[]]$Disabled = @()) {
    if (-not (Test-Path $AddonsDir)) { return }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $extDir = Join-Path $ProfileDir 'extensions'
    $stampDir = Join-Path $ProfileDir 'launcher-addons'
    foreach ($addon in Get-ChildItem $AddonsDir -Directory) {
        $manifestPath = Join-Path $addon.FullName 'manifest.json'
        if (-not (Test-Path $manifestPath)) { continue }
        try { $manifest = Get-Content $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Warn "addons\$($addon.Name): manifest.json не читается"; continue }
        $id = $manifest.browser_specific_settings.gecko.id
        if (-not $id) { $id = $manifest.applications.gecko.id }
        if (-not $id) { Warn "addons\$($addon.Name): нет gecko id в manifest.json, расширение пропущено"; continue }
        $xpi = Join-Path $extDir "$id.xpi"
        $oldStamp = "$xpi.version"
        if (Test-Path -LiteralPath $oldStamp) { Remove-Item -LiteralPath $oldStamp -Force }
        $stamp = Join-Path $stampDir "$id.version"
        if ($Disabled -contains $id) {
            foreach ($f in $xpi, $stamp) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
            continue
        }
        if ((Test-Path $xpi) -and (Test-Path $stamp) -and ((Get-Content $stamp -Raw).Trim() -eq [string]$manifest.version)) { continue }
        # Неподписанное или испорченное расширение Firefox удалит из профиля: не
        # не устанавливается поверх рабочего, остаётся уже установленный.
        $check = Repair-AddonSignature $addon.FullName
        foreach ($f in $check.Fixed) { Warn "addons\$($addon.Name): восстановлен подписанный $f (Camoufox изменяет его в своём релизе, Firefox удаляет такие расширения)" }
        if ($check.Problems.Count) {
            Warn ("addons\$($addon.Name): подпись не сходится ({0}) — Firefox удалит такое расширение, не установлено" -f ((@($check.Problems) | Select-Object -First 3) -join '; '))
            continue
        }
        [void][IO.Directory]::CreateDirectory($extDir)
        $tmp = "$xpi.tmp"
        if (Test-Path $tmp) { Remove-Item $tmp -Force }
        $fs = [IO.File]::Open($tmp, 'CreateNew')
        try {
            $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
            try {
                foreach ($f in Get-ChildItem $addon.FullName -Recurse -File) {
                    # Записи XPI — только с прямыми слешами, иначе Firefox его не примет.
                    $entry = $f.FullName.Substring($addon.FullName.Length + 1).Replace('\', '/')
                    [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $entry)
                }
            } finally { $zip.Dispose() }
        } finally { $fs.Dispose() }
        Move-Item $tmp $xpi -Force
        [void][IO.Directory]::CreateDirectory($stampDir)
        [IO.File]::WriteAllText($stamp, [string]$manifest.version)
    }
}

function Get-ExtraAddonFile([string]$Key) {
    $a = $ExtraAddons[$Key]
    return Join-Path $ExtraAddonsDir ('{0}-{1}.xpi' -f $Key, $a.Version)
}

function Test-ExtraAddonFile([string]$Key) {
    $file = Get-ExtraAddonFile $Key
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    return (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -eq $ExtraAddons[$Key].Sha256
}

# Загружает XPI расширения с addons.mozilla.org и сверяет SHA256. Итог — путь к файлу.
function Save-ExtraAddon([string]$Key) {
    if (-not $ExtraAddons.Contains($Key)) { throw "нет расширения '$Key'" }
    if (Test-ExtraAddonFile $Key) { return Get-ExtraAddonFile $Key }
    $a = $ExtraAddons[$Key]
    $file = Get-ExtraAddonFile $Key
    [void][IO.Directory]::CreateDirectory($ExtraAddonsDir)
    $tmp = "$file.part"
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    $out = & $curl -sSL --fail --max-time 60 -o $tmp $a.Url 2>&1
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "не удалось скачать $($a.Title) с addons.mozilla.org (curl $LASTEXITCODE): $(@($out) -join ' ')"
    }
    $hash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
    if ($hash -ne $a.Sha256) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "$($a.Title): контрольная сумма не совпала ($hash), файл не установлен"
    }
    Move-Item -LiteralPath $tmp -Destination $file -Force
    return $file
}

# Расширения по переключателям ($ExtraAddons): включено — XPI в extensions\<id>.xpi
# профиля (Firefox устанавливает его сам), выключено — XPI убирается, Firefox удаляет
# расширение. Нет файла и загрузка не удалась — предупреждение, запуск продолжается.
function Install-ExtraProfileAddons([string]$ProfileDir, $Switches) {
    $extDir = Join-Path $ProfileDir 'extensions'
    foreach ($key in $ExtraAddons.Keys) {
        $a = $ExtraAddons[$key]
        $xpi = Join-Path $extDir "$($a.Id).xpi"
        if (-not $Switches[$key]) {
            if (Test-Path -LiteralPath $xpi) { Remove-Item -LiteralPath $xpi -Force }
            continue
        }
        try { $src = Save-ExtraAddon $key } catch { Warn $_.Exception.Message; continue }
        if ((Test-Path -LiteralPath $xpi) -and (Get-FileHash -LiteralPath $xpi -Algorithm SHA256).Hash -eq $a.Sha256) { continue }
        [void][IO.Directory]::CreateDirectory($extDir)
        Copy-Item -LiteralPath $src -Destination $xpi -Force
    }
}

# Закладки сайтов проверки (переключатель checkBookmarks): раздел bookmarks в
# presets\warmup-sites.json и своём файле. Итог — объект для расширения лаунчера:
# { title, groups: [{ title, items: [{ title, url }] }] }.
function Get-CheckBookmarks {
    $out = [ordered]@{ title = 'Проверка'; groups = @() }
    foreach ($path in @($WarmupBuiltinFile, $WarmupFile)) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try { $doc = Read-ProfileDocument $path } catch { continue }
        $b = $doc['bookmarks']
        if ($b -isnot [System.Collections.IDictionary]) { continue }
        if ([string]$b['title']) { $out.title = [string]$b['title'] }
        foreach ($g in @($b['groups'] | Where-Object { $_ -is [System.Collections.IDictionary] })) {
            $items = @(foreach ($i in @($g['items'])) {
                if ($i -is [System.Collections.IDictionary] -and (Test-WarmupUrl ([string]$i['url']))) {
                    [ordered]@{ title = $(if ([string]$i['title']) { [string]$i['title'] } else { [string]$i['url'] }); url = [string]$i['url'] }
                }
            })
            if (-not $items.Count) { continue }
            # Свой файл: группа с тем же названием заменяет готовую.
            $out.groups = @(@($out.groups | Where-Object { $_.title -ne [string]$g['title'] }) + [ordered]@{ title = [string]$g['title']; items = $items })
        }
    }
    return $out
}

# ---- движок и запуск ---------------------------------------------------

# Компактный JSON -> отступы по 2 пробела. ConvertTo-Json в PowerShell 5.1
# выравнивает вложенность широкими отступами, читать такое неудобно.
function Format-JsonText([string]$Json) {
    $builder = New-Object System.Text.StringBuilder
    $depth = 0
    $inString = $false
    $escaped = $false
    foreach ($ch in $Json.ToCharArray()) {
        if ($inString) {
            [void]$builder.Append($ch)
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq [char]'\') { $escaped = $true }
            elseif ($ch -eq [char]'"') { $inString = $false }
            continue
        }
        if ($ch -eq [char]'"') { $inString = $true; [void]$builder.Append($ch) }
        elseif ($ch -eq [char]'{' -or $ch -eq [char]'[') {
            $depth++
            [void]$builder.Append($ch).Append("`n").Append('  ' * $depth)
        } elseif ($ch -eq [char]'}' -or $ch -eq [char]']') {
            $depth--
            [void]$builder.Append("`n").Append('  ' * $depth).Append($ch)
        } elseif ($ch -eq [char]',') { [void]$builder.Append(",`n").Append('  ' * $depth) }
        elseif ($ch -eq [char]':') { [void]$builder.Append(': ') }
        elseif (-not [char]::IsWhiteSpace($ch)) { [void]$builder.Append($ch) }
    }
    return ($builder.ToString() -replace '\{\s+\}', '{}' -replace '\[\s+\]', '[]')
}

# Находит движок (-Exe или Resolve-EngineExe) и читает схему ключей и версию.
function Initialize-CamoufoxEngine([string]$Exe) {
    $candidate = if ($Exe) { $Exe } else { Resolve-EngineExe }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidate = (Get-Item -LiteralPath $candidate).FullName }
    $script:ExePath = $candidate
    $script:Properties = if (Test-Path $candidate) { Get-PropertyMap $candidate } else { $null }
    $script:BuildMajor = if (Test-Path -LiteralPath $candidate -PathType Leaf) { Get-BuildFirefoxVersion }
}

# Полная версия сборки (158.0.1-beta.41) из application.ini; $null, если не найдена.
function Get-EngineVersion {
    if (-not $ExePath) { return $null }
    $ini = Join-Path (Split-Path $ExePath) 'application.ini'
    if (-not (Test-Path $ini)) { return $null }
    $line = Select-String -Path $ini -Pattern '^Version=(.+)$' | Select-Object -First 1
    if ($line) { return $line.Matches[0].Groups[1].Value.Trim() }
    return $null
}

# Отпечаток наших правок движка (engine-overrides\). install-engine.ps1 пишет его
# в engine\<версия>\engine-overrides.stamp, когда накладывает правки.
function Get-OverridesHash {
    $dir = Join-Path $Root 'engine-overrides'
    $text = (Get-Content (Join-Path $dir 'overrides.json') -Raw -Encoding UTF8) + "`n" +
            (Get-Content (Join-Path $dir 'distribution\policies.json') -Raw -Encoding UTF8)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text.Replace("`r", ''))) | ForEach-Object { $_.ToString('x2') }) -join '') }
    finally { $sha.Dispose() }
}

# Что не так с движком: нет его или на него не наложены (устарели) наши правки.
# $null — всё в порядке.
function Get-EngineProblem {
    if (-not $ExePath -or -not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        return 'движок не найден: установите его через install-engine.cmd'
    }
    $stamp = Join-Path (Split-Path $ExePath) 'engine-overrides.stamp'
    if (-not (Test-Path -LiteralPath $stamp)) { return 'на движок не наложены наши правки: install-engine.cmd -Apply' }
    try { $current = Get-OverridesHash } catch { return $null }
    if ((Get-Content -LiteralPath $stamp -Raw).Trim() -ne $current) {
        return 'engine-overrides\ изменились после установки движка: install-engine.cmd -Apply'
    }
    return $null
}

# Итоговый конфиг личности для запуска. JSON собирается, только если ошибок нет.
# $ProxySession — проверенный сеанс прокси через учётную запись (Resolve-IdentityProxySession
# или Get-IdentityProxySession): его логин передаётся в расширение, его IP — в WebRTC.
# Accept-Language так, как его строит современный Firefox из intl.accept_languages:
# первый язык без веса, дальше 0.9, 0.8, ... и не ниже 0.1. Замерено на обычном
# Firefox 161 (en-US,en -> en-US,en;q=0.9; 12 языков -> ...;q=0.1,q=0.1,q=0.1),
# движок Camoufox 159 шлёт так же. Старая формула Firefox (1 - i/n: en;q=0.5)
# больше не встречается — по ней личность выглядела бы старым браузером.
function ConvertTo-FirefoxAcceptLanguage($Tags) {
    $list = @(@($Tags) | ForEach-Object { ([string]$_ -split ',') } | ForEach-Object { ($_ -replace ';.*$', '').Trim() } | Where-Object { $_ })
    if (-not $list.Count) { return '' }
    $parts = for ($i = 0; $i -lt $list.Count; $i++) {
        if ($i -eq 0) { $list[0] } else { '{0};q=0.{1}' -f $list[$i], [math]::Max(1, 10 - $i) }
    }
    return ($parts -join ',')
}

function Get-LaunchPlan([string]$Path, $ProxySession) {
    $summary = Get-ProfileSummary $Path
    $plan = [pscustomobject]@{
        Name = $summary.Name; Summary = $summary; Config = $summary.Config; Prefs = $summary.Prefs
        ConfigJson = $null; PrefsJson = $null; UserPrefs = $null; ProxyAddon = $null; ProxySession = $null; Bookmarks = $null
    }
    if (-not $summary.Errors.Count) {
        if ($ProxySession -and $summary.ProxyRef) {
            $plan.ProxySession = $ProxySession
            $summary.Proxy = $ProxySession.Spec
            # WebRTC сообщает адрес этого подключения, а не прошлой проверки.
            $summary.Config[$(if ($ProxySession.IPv6) { 'webrtc:ipv6' } else { 'webrtc:ipv4' })] = $ProxySession.Ip
        }
        $sw = $summary.Switches
        # Настоящие устройства: без ключей mediaDevices:* Camoufox их не подменяет.
        if ($sw['realMedia']) {
            foreach ($k in @($summary.Config.Keys)) { if ($k -like 'mediaDevices:*') { $summary.Config.Remove($k) } }
        }
        # Настоящая видеокарта и процессор: без подмены браузер сообщает своё.
        if ($sw['realGpu']) {
            foreach ($k in @($summary.Config.Keys)) { if ($k -match $RealGpuConfigPattern) { $summary.Config.Remove($k) } }
            foreach ($k in $RealGpuPrefs) { if ($summary.Prefs.Contains($k)) { $summary.Prefs.Remove($k) } }
        }
        # Прокси и WebRTC — в user.js профиля (их же видно в итоговом конфиге);
        # логин прокси — через своё расширение, путь к нему — в config.addons.
        $plan.UserPrefs = Get-ProxyPrefs $summary.Proxy
        # Переключатели — в тот же блок: выключенный переключатель лаунчер
        # из user.js и prefs.js удаляется, браузер возвращается к своему значению.
        if ($sw['noWebRtc']) { $plan.UserPrefs['media.peerconnection.enabled'] = $false }
        $plan.UserPrefs['browser.startup.page'] = $(if ($sw['restoreSession']) { 3 } else { 0 })
        if ($sw['saveTraffic']) { foreach ($k in $SaveTrafficPrefs.Keys) { $plan.UserPrefs[$k] = $SaveTrafficPrefs[$k] } }
        # Геолокация без противоречий: запрет — так запрет (координаты движку не
        # отдаём, иначе он их выдаёт мимо разрешения), разрешение — так granted.
        if ($sw['geoAllow']) {
            $plan.UserPrefs['permissions.default.geo'] = 1
        } else {
            $plan.UserPrefs['permissions.default.geo'] = 2
            foreach ($k in @($summary.Config.Keys)) { if ($k -like 'geolocation:*') { $summary.Config.Remove($k) } }
        }
        # Шум canvas camoucore: без переключателя canvasNoise его цели убираются из
        # overrides. Значение записывается в user.js явно (пусто — значение Firefox по умолчанию):
        # старое значение могло остаться в prefs.js профиля.
        $fppKey = 'privacy.baselineFingerprintingProtection.overrides'
        if (-not $sw['canvasNoise'] -and $summary.Prefs.Contains($fppKey)) {
            $kept = @(([string]$summary.Prefs[$fppKey] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $CanvasPlaceholderTargets -notcontains $_ })
            $plan.UserPrefs[$fppKey] = $kept -join ','
        }
        # Окно «разрешите Camoufox доступ к местоположению в настройках Windows»
        # (служба местоположения выключена): с названием движка и не нужно —
        # координаты берутся из личности, а не у Windows.
        $plan.UserPrefs['geo.prompt.open_system_prefs'] = $false
        # Языки — тоже в блок лаунчера: раньше строка писалась в user.js один раз
        # при создании профиля и после правки языков личности оставалась старой.
        if ($summary.Prefs['intl.accept_languages']) {
            $plan.UserPrefs['intl.accept_languages'] = (($summary.Prefs['intl.accept_languages'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ', '
        }
        foreach ($k in $plan.UserPrefs.Keys) { $summary.Prefs[$k] = $plan.UserPrefs[$k] }
        # Закладки проверки: включено — расширение лаунчера создаёт папку; выключено, а
        # папка была создана (отметка в профиле) — удаляет её при этом запуске.
        if ($sw['checkBookmarks']) { $plan.Bookmarks = Get-CheckBookmarks }
        elseif ($summary.BrowserDataDir -and (Test-Path -LiteralPath (Join-Path $summary.BrowserDataDir $BookmarksMarker))) { $plan.Bookmarks = [ordered]@{ remove = $true } }
        # Расширение лаунчера: логин прокси, отсечка больших медиа (экономия трафика), закладки.
        if (($summary.Proxy -and $summary.Proxy.Username) -or $sw['saveTraffic'] -or $plan.Bookmarks) {
            $plan.ProxyAddon = Get-ProxyAddonDir $summary.Name
            $addons = @($summary.Config['addons'] | Where-Object { $_ }) + $plan.ProxyAddon
            $summary.Config['addons'] = $addons
        }
        $plan.ConfigJson = $summary.Config | ConvertTo-Json -Depth 100 -Compress
        $plan.PrefsJson  = ConvertTo-AsciiJson ($summary.Prefs | ConvertTo-Json -Depth 100 -Compress)
    }
    return $plan
}

# Firefox удерживает parent.lock открытым всё время работы и удаляет его при закрытии.
function Test-BrowserProfileInUse([string]$Directory) {
    if (-not $Directory) { return $false }
    $lock = Join-Path $Directory 'parent.lock'
    if (-not [IO.File]::Exists($lock)) { return $false }
    try {
        $stream = [IO.File]::Open($lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $stream.Dispose()
        return $false
    } catch { return $true }
}

# Готовит профиль браузера (каталог, расширения, user.js), передаёт конфиг через
# CAMOU_* и запускает движок. Ошибки — исключением; возвращает процесс и путь к exe.
function Start-IdentityBrowser($Plan, [string[]]$BrowserArgs, [switch]$NoLast) {
    $summary = $Plan.Summary
    if ($summary.Errors.Count) { throw ("профиль '{0}': {1}" -f $Plan.Name, ($summary.Errors -join "`n")) }
    if (-not (Test-Path $ExePath)) { throw "camoufox.exe не найден: $ExePath (установите движок через install-engine.cmd или укажите путь через -Exe)" }
    $exe = (Resolve-Path $ExePath).Path
    # Профиль уже открыт (ярлык или командная строка по запущенной личности):
    # Firefox с -no-remote ответил бы окном «уже запущен», а лаунчер до этого
    # успел бы переписать user.js, prefs.js и расширения под работающим браузером.
    if ($summary.BrowserDataDir -and (Test-BrowserProfileInUse $summary.BrowserDataDir)) {
        throw "браузер с личностью '$($Plan.Name)' уже открыт"
    }
    # Без проверенного сеанса логин собран бы с прошлой меткой, а WebRTC отдал бы старый IP.
    if ($summary.ProxyRef -and -not $Plan.ProxySession) {
        throw "личность '$($Plan.Name)' с прокси через учётную запись запускается только после проверки IP (Resolve-IdentityProxySession)"
    }
    # Туннель: без него браузер пошёл бы напрямую; ядро sing-box запускается здесь,
    # если ещё не работает или список туннелей изменился.
    if ($summary.Tunnel) {
        if (-not $summary.Proxy) { throw "туннель личности '$($Plan.Name)': $($summary.ProxyRefError)" }
        Confirm-TunnelReady $summary.Proxy
    }
    # Браузеру — рабочий адрес шлюза, тот же, через который прошла проверка
    # (Get-ProxyGatewayHost): сам Firefox из нескольких адресов берёт один.
    if ($summary.Proxy -and $Plan.UserPrefs) {
        $gw = Get-ProxyGatewayHost $summary.Proxy
        if ($gw -ne $summary.Proxy.Host) {
            $live = $summary.Proxy.PSObject.Copy()
            $live.Host = $gw
            $summary.Proxy = $live
            foreach ($k in 'network.proxy.socks', 'network.proxy.http', 'network.proxy.ssl') {
                if ($Plan.UserPrefs.Contains($k) -and $Plan.UserPrefs[$k]) { $Plan.UserPrefs[$k] = $gw; $summary.Prefs[$k] = $gw }
            }
            $Plan.PrefsJson = ConvertTo-AsciiJson ($summary.Prefs | ConvertTo-Json -Depth 100 -Compress)
        }
    }
    $arguments = @($BrowserArgs | Where-Object { $_ })

    if ($summary.BrowserProfileArgs.Count) {
        if (@($arguments | Where-Object { $_ -match '^[-/]{1,2}(?:p|profile|profilemanager|createprofile)(?:[=:]|$)' }).Count) {
            throw 'Каталог Firefox уже задан в JSON профиля.'
        }
        if ($summary.BrowserDataDir) {
            [void][IO.Directory]::CreateDirectory($summary.BrowserDataDir)
            $off = @(foreach ($k in $SwitchAddonIds.Keys) { if (-not $summary.Switches[$k]) { $SwitchAddonIds[$k] } })
            Install-ProfileAddons $summary.BrowserDataDir $off
            Install-ExtraProfileAddons $summary.BrowserDataDir $summary.Switches
            # В Firefox 158 navigator.languages читает пользовательскую ветку prefs:
            # intl.accept_languages идёт в user.js вместе с прокси (Get-LaunchPlan).
            if ($Plan.UserPrefs) { Set-ManagedUserPrefs $summary.BrowserDataDir $Plan.UserPrefs }
        }
        if ($Plan.ProxyAddon) { [void](Install-ProxyAddon $Plan.Name $summary.Proxy ([bool]$summary.Switches['saveTraffic']) $Plan.Bookmarks) }
        else { Remove-ProxyAddon $Plan.Name }
        # Отметка «папка закладок создана»: по ней выключенный переключатель удаляет папку.
        if ($summary.BrowserDataDir -and -not $NoLast) {
            $marker = Join-Path $summary.BrowserDataDir $BookmarksMarker
            if ($Plan.Bookmarks -and -not $Plan.Bookmarks['remove']) {
                [void][IO.Directory]::CreateDirectory((Split-Path $marker))
                [IO.File]::WriteAllText($marker, (Get-Date).ToString('yyyy-MM-dd HH:mm'))
            } elseif (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        }
        $arguments = $summary.BrowserProfileArgs + $arguments
    }
    Set-CamouEnv 'CAMOU_CONFIG' $Plan.ConfigJson
    Set-CamouEnv 'CAMOU_PREFS'  $Plan.PrefsJson

    # Своя кнопка и значок с меткой в панели задач (marks.ps1); служебным запускам
    # на временном профиле (-NoLast: проверка браузером, замер отпечатка) не нужны.
    if (-not $NoLast -and $summary.BrowserDataDir) {
        try { Write-WindowMarkInfo $summary; Start-WindowMarksWatcher } catch { Warn "значок в панели задач не задан: $($_.Exception.Message)" }
    }
    $start = @{ FilePath = $exe; WorkingDirectory = (Split-Path $exe); PassThru = $true }
    if ($arguments) { $start['ArgumentList'] = @($arguments | ForEach-Object { ConvertTo-ProcessArgument $_ }) }
    $process = Start-Process @start
    if (-not $NoLast) { Set-LastProfile $Plan.Name }
    # Журнал IP: адрес выхода постоянного прокси или туннеля в момент запуска (в фоне).
    if (-not $NoLast -and $summary.Proxy -and -not $summary.ProxyRef) {
        try { Start-LaunchIpLog $Plan.Name } catch { Warn "журнал IP не записан: $($_.Exception.Message)" }
    }
    return [pscustomobject]@{ Process = $process; Exe = $exe }
}

# ---- правка, переименование, удаление ---------------------------------

function Get-IdentityPath([string]$Name) { return Join-Path $ProfilesDir ($Name + '.json') }

# Проверка текста личности до записи: те же проверки, что у файла на диске
# (Get-ProfileSummary), на временной копии с тем же именем.
function Test-IdentityText([string]$Name, [string]$Text) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('camoufox-check-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    try {
        $path = Join-Path $dir ($Name + '.json')
        [IO.File]::WriteAllText($path, $Text, (New-Object System.Text.UTF8Encoding($false)))
        return Get-ProfileSummary $path
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Записывает личность, только если в ней нет ошибок. Концы строк — как в файле
# на диске (LF или CRLF), кодировка UTF-8 без BOM.
function Save-IdentityText([string]$Name, [string]$Text) {
    if (!(Test-ProfileName $Name)) { throw "недопустимое имя: '$Name'" }
    $summary = Test-IdentityText $Name $Text
    if ($summary.Errors.Count) { return [pscustomobject]@{ Saved = $false; Summary = $summary } }
    $path = Get-IdentityPath $Name
    $crlf = $false
    if (Test-Path -LiteralPath $path) { $crlf = [IO.File]::ReadAllText($path).Contains("`r`n") }
    $text = $Text.Replace("`r`n", "`n")
    if ($crlf) { $text = $text.Replace("`n", "`r`n") }
    $tmp = Join-Path $ProfilesDir ('.' + $Name + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::Copy($tmp, $path, $true)
    } finally {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
    return [pscustomobject]@{ Saved = $true; Summary = (Get-ProfileSummary $path) }
}

# Где находится профиль браузера личности. Owned = каталог назван по имени личности
# (нет явного directoryName), поэтому едет вместе с ней при переименовании.
# Файл с ошибками считается привязанным к Profiles\<имя>, как по умолчанию.
function Get-IdentityBrowserDir([string]$Name) {
    $default = Join-Path $BrowserProfilesRoot $Name
    try { $document = Read-ProfileDocument (Get-IdentityPath $Name) } catch { $document = $null }
    if ($document -isnot [System.Collections.IDictionary] -or -not $document.Contains('browserProfile')) {
        return [pscustomobject]@{ Path = $default; Owned = $true; Mode = 'isolated' }
    }
    $binding = $document['browserProfile']
    if ($binding -isnot [System.Collections.IDictionary]) {
        return [pscustomobject]@{ Path = $default; Owned = $true; Mode = 'isolated' }
    }
    if ($binding['mode'] -eq 'registered') { return [pscustomobject]@{ Path = $null; Owned = $false; Mode = 'registered' } }
    if ($binding.Contains('directoryName') -and $binding['directoryName'] -is [string] -and (Test-ProfileName $binding['directoryName'])) {
        $path = Join-Path $BrowserProfilesRoot $binding['directoryName']
        return [pscustomobject]@{ Path = $path; Owned = ($binding['directoryName'] -ceq $Name); Mode = 'isolated' }
    }
    return [pscustomobject]@{ Path = $default; Owned = $true; Mode = 'isolated' }
}

function Get-Favorites {
    if (-not (Test-Path -LiteralPath $FavoritesPath)) { return @() }
    return @([IO.File]::ReadAllLines($FavoritesPath) | ForEach-Object { $_.Trim().TrimStart([char]0xFEFF) } | Where-Object { $_ })
}

function Set-Favorites([string[]]$Names) {
    $list = @($Names | Where-Object { $_ } | Select-Object -Unique | Sort-Object)
    $text = if ($list.Count) { ($list -join "`n") + "`n" } else { '' }
    [IO.File]::WriteAllText($FavoritesPath, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-Favorite([string]$Name, [bool]$On) {
    $current = @(Get-Favorites)
    if (($current -ccontains $Name) -eq $On) { return }
    $list = @($current | Where-Object { $_ -cne $Name })
    if ($On) { $list += $Name }
    Set-Favorites $list
}

# ---- папки личностей -----------------------------------------------------
#
# identities\.folders — индекс папок. Это метаданные, а не подкаталоги: файлы
# личностей, профили браузера, ярлыки, .last, избранное и журнал IP от папок не
# зависят. Формат:
#   { "version": 2, "folders": ["ID", "Работа", "Работа/PH"], "collapsed": ["ID"],
#     "items": { "имя личности": "Работа/PH" },
#     "meta": { "Работа/PH": { "note": "комментарий", "tags": ["outlook"] } } }
# Вложенная папка — путь через «/»: «Работа/PH» лежит в «Работа». Родительские папки
# добавляются в folders сами. folders — все папки, и пустые тоже: папка живёт, пока
# её не удалят. collapsed — свёрнутые в списке окна. meta — комментарий и теги папки.
# Старый формат { "имя личности": "папка" } читается как items (папки — из значений)
# и при первой записи переводится в новый.

$FolderSegmentMax = 60
$FolderPathMax = 200

# Имя папки: пробелы схлопываются, части пути через «/» без пустых и крайних пробелов.
function ConvertTo-FolderName([string]$Name) {
    $n = ([string]$Name -replace '\s+', ' ').Trim()
    if ($n -match '[\x00-\x1f]') { throw 'папка: без управляющих символов' }
    $parts = @($n -split '/' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($p in $parts) { if ($p.Length -gt $FolderSegmentMax) { throw "папка: имя «$(Shorten $p 30)» длиннее $FolderSegmentMax знаков" } }
    $n = $parts -join '/'
    if ($n.Length -gt $FolderPathMax) { throw "папка: путь длиннее $FolderPathMax знаков" }
    return $n
}

# Родительская папка ('' — верхний уровень), последняя часть пути, глубина (0 — верхний уровень).
function Get-FolderParent([string]$Folder) { $i = $Folder.LastIndexOf('/'); if ($i -lt 0) { return '' }; return $Folder.Substring(0, $i) }
function Get-FolderLeaf([string]$Folder) { $i = $Folder.LastIndexOf('/'); if ($i -lt 0) { return $Folder }; return $Folder.Substring($i + 1) }
function Get-FolderDepth([string]$Folder) { if (-not $Folder) { return 0 }; return ($Folder.ToCharArray() | Where-Object { $_ -eq '/' }).Count }

# Папка $Folder — это $Root или вложена в неё (на любую глубину).
function Test-FolderWithin([string]$Folder, [string]$Root) {
    if (-not $Root) { return $true }
    return $Folder -ceq $Root -or $Folder.StartsWith($Root + '/', [StringComparison]::Ordinal)
}

# 'A/B/C' -> 'A', 'A/B' (без самой папки).
function Get-FolderAncestors([string]$Folder) {
    $out = @()
    $parts = @($Folder -split '/')
    for ($i = 1; $i -lt $parts.Count; $i++) { $out += ($parts[0..($i - 1)] -join '/') }
    return $out
}

# Папки в порядке дерева: родитель, затем его вложенные по алфавиту (по последней части пути).
function Get-FolderTreeOrder($Folders) {
    $all = @($Folders | Where-Object { $_ } | Select-Object -Unique)
    $children = @{}
    foreach ($f in $all) {
        $p = Get-FolderParent $f
        if (-not $children.ContainsKey($p)) { $children[$p] = New-Object System.Collections.ArrayList }
        [void]$children[$p].Add($f)
    }
    # Вложенные без родителя в списке (родитель не добавлен) — на верхний уровень.
    foreach ($p in @($children.Keys)) {
        if ($p -and $all -cnotcontains $p) {
            if (-not $children.ContainsKey('')) { $children[''] = New-Object System.Collections.ArrayList }
            foreach ($c in $children[$p]) { [void]$children[''].Add($c) }
            $children.Remove($p)
        }
    }
    $out = New-Object System.Collections.ArrayList
    $walk = $null
    $walk = {
        param($parent)
        if (-not $children.ContainsKey($parent)) { return }
        foreach ($c in @($children[$parent] | Sort-Object @{ Expression = { Get-FolderLeaf $_ } }, @{ Expression = { $_ } })) {
            [void]$out.Add($c)
            & $walk $c
        }
    }
    & $walk ''
    return @($out)
}

# Комментарий и теги: теги — через запятую или точку с запятой, «#» в начале убирается,
# повторы (без учёта регистра) отбрасываются, до 40 знаков и до 20 тегов.
function ConvertTo-TagList($Value) {
    $raw = if ($Value -is [string]) { @($Value -split '[,;]') } else { @($Value) }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($t in $raw) {
        $s = ([string]$t -replace '\s+', ' ').Trim().TrimStart('#').Trim()
        if (-not $s) { continue }
        if ($s -match '[\x00-\x1f]') { throw 'тег: без управляющих символов' }
        if ($s.Length -gt 40) { throw "тег «$(Shorten $s 20)» длиннее 40 знаков" }
        if (@($out | Where-Object { $_ -ieq $s }).Count) { continue }
        $out.Add($s)
    }
    if ($out.Count -gt 20) { throw 'не больше 20 тегов' }
    return @($out)
}

function ConvertTo-NoteText($Value) {
    $s = ([string]$Value -replace "`r`n", "`n").Trim()
    if ($s.Length -gt 2000) { throw 'комментарий: не длиннее 2000 знаков' }
    return $s
}

# '#a #b' для списка и заголовков.
function Format-TagList($Tags) { return (@($Tags | Where-Object { $_ } | ForEach-Object { "#$_" }) -join ' ') }

# Индекс папок: Items (имя -> папка), Folders (все папки с родителями, без повторов), Collapsed,
# Meta (папка -> @{ note; tags }).
function Read-FolderIndex {
    $index = [pscustomobject]@{
        Items = [ordered]@{}; Folders = New-Object System.Collections.Generic.List[string]
        Collapsed = New-Object System.Collections.Generic.List[string]; Meta = [ordered]@{}
    }
    if (-not (Test-Path -LiteralPath $FoldersPath)) { return $index }
    try { $doc = ConvertTo-DeepHashtable (ConvertFrom-Json ([IO.File]::ReadAllText($FoldersPath, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF))) } catch { return $index }
    if ($doc -isnot [System.Collections.IDictionary]) { return $index }
    $v2 = $doc['items'] -is [System.Collections.IDictionary] -or $doc['folders'] -is [array] -or (Test-Number $doc['version'])
    $items = if ($v2) { $doc['items'] } else { $doc }
    if ($items -is [System.Collections.IDictionary]) {
        foreach ($k in $items.Keys) {
            if ($items[$k] -isnot [string]) { continue }
            try { $f = ConvertTo-FolderName $items[$k] } catch { continue }
            if ($f) { $index.Items[$k] = $f }
        }
    }
    $add = { param($list, $name) try { $n = ConvertTo-FolderName $name } catch { return }; if ($n -and -not $list.Contains($n)) { $list.Add($n) } }
    if ($v2) {
        foreach ($f in @($doc['folders'])) { if ($f -is [string]) { & $add $index.Folders $f } }
        foreach ($f in @($doc['collapsed'])) { if ($f -is [string]) { & $add $index.Collapsed $f } }
        if ($doc['meta'] -is [System.Collections.IDictionary]) {
            foreach ($k in $doc['meta'].Keys) {
                $m = $doc['meta'][$k]
                if ($m -isnot [System.Collections.IDictionary]) { continue }
                try {
                    $f = ConvertTo-FolderName $k
                    $note = ConvertTo-NoteText $m['note']
                    $tags = @(ConvertTo-TagList $m['tags'])
                } catch { continue }
                if ($f -and ($note -or $tags.Count)) { $index.Meta[$f] = [ordered]@{ note = $note; tags = $tags } }
            }
        }
    }
    foreach ($k in $index.Items.Keys) { & $add $index.Folders $index.Items[$k] }
    foreach ($f in @($index.Folders)) { foreach ($a in (Get-FolderAncestors $f)) { & $add $index.Folders $a } }
    return $index
}

# Записывает индекс (всегда в новом формате); пустой — удаляет файл.
function Save-FolderIndex($Index) {
    $folders = New-Object System.Collections.Generic.List[string]
    $addAll = { param($f) foreach ($x in @(@(Get-FolderAncestors $f) + $f)) { if ($x -and -not $folders.Contains($x)) { $folders.Add($x) } } }
    foreach ($f in @($Index.Folders)) { if ($f) { & $addAll $f } }
    foreach ($k in $Index.Items.Keys) { if ($Index.Items[$k]) { & $addAll $Index.Items[$k] } }
    $items = [ordered]@{}
    foreach ($k in @($Index.Items.Keys | Sort-Object)) { if ($Index.Items[$k]) { $items[$k] = $Index.Items[$k] } }
    $collapsed = @($Index.Collapsed | Where-Object { $folders.Contains($_) } | Select-Object -Unique)
    $meta = [ordered]@{}
    if ($Index.PSObject.Properties['Meta'] -and $Index.Meta) {
        foreach ($k in @($Index.Meta.Keys | Sort-Object)) {
            $m = $Index.Meta[$k]
            if (-not $folders.Contains($k) -or -not $m) { continue }
            $tags = @($m['tags'] | Where-Object { $_ })
            if (-not $m['note'] -and -not $tags.Count) { continue }
            $o = [ordered]@{}
            if ($m['note']) { $o['note'] = [string]$m['note'] }
            if ($tags.Count) { $o['tags'] = $tags }
            $meta[$k] = $o
        }
    }
    if (-not $folders.Count -and -not $items.Count) { Remove-Item -LiteralPath $FoldersPath -Force -ErrorAction SilentlyContinue; return }
    $doc = [ordered]@{ version = 2; folders = @(Get-FolderTreeOrder $folders); collapsed = @($collapsed | Sort-Object); items = $items }
    if ($meta.Count) { $doc['meta'] = $meta }
    [void][IO.Directory]::CreateDirectory($ProfilesDir)
    $tmp = "$FoldersPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-IdentityText $doc), (New-Object Text.UTF8Encoding($false)))
        [IO.File]::Copy($tmp, $FoldersPath, $true)
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

# имя личности -> папка (только личности в папках).
function Get-IdentityFolders { return (Read-FolderIndex).Items }

# Переписывает соответствие «личность -> папка»; список папок, свёрнутые и комментарии не теряются.
function Set-IdentityFoldersMap($Map) {
    $index = Read-FolderIndex
    $index.Items = [ordered]@{}
    foreach ($k in $Map.Keys) { if ($Map[$k]) { $index.Items[$k] = $Map[$k] } }
    Save-FolderIndex $index
}

function Get-IdentityFolder([string]$Name) {
    $map = Get-IdentityFolders
    if ($map.Contains($Name)) { return $map[$Name] }
    return ''
}

# Имя папки как в индексе: «id» при существующей «ID» — это «ID» (папки не различаются
# регистром); у вложенной — каждая часть пути по существующим папкам.
function Resolve-FolderName($Index, [string]$Name) {
    if (-not $Name) { return $Name }
    $out = ''
    foreach ($part in @($Name -split '/')) {
        $candidate = if ($out) { "$out/$part" } else { $part }
        $same = @($Index.Folders | Where-Object { $_ -ieq $candidate })
        $out = if ($same.Count) { $same[0] } else { $candidate }
    }
    return $out
}

# Помещает личности в папку (папки нет — появится вместе с родительскими); пустое имя — в корень.
function Set-IdentityFolder([string[]]$Names, [string]$Folder) {
    $index = Read-FolderIndex
    $folder = Resolve-FolderName $index (ConvertTo-FolderName $Folder)
    foreach ($n in @($Names | Where-Object { $_ })) {
        if ($folder) { $index.Items[$n] = $folder } elseif ($index.Items.Contains($n)) { $index.Items.Remove($n) }
    }
    if ($folder -and -not $index.Folders.Contains($folder)) { $index.Folders.Add($folder) }
    Save-FolderIndex $index
}

# Новая пустая папка ('Работа/PH' — вложенная, родительские появятся сами). Итог — имя.
function New-IdentityFolder([string]$Name) {
    $folder = ConvertTo-FolderName $Name
    if (-not $folder) { throw 'имя папки пустое' }
    $index = Read-FolderIndex
    $same = @($index.Folders | Where-Object { $_ -ieq $folder })
    if ($same.Count) { throw "папка «$($same[0])» уже есть" }
    $folder = Resolve-FolderName $index $folder
    $index.Folders.Add($folder)
    Save-FolderIndex $index
    return $folder
}

# Удаляет папку вместе с вложенными; их личности переносятся в родительскую папку
# (у папки верхнего уровня — в корень), сами не удаляются. Итог — сколько перенесено.
function Remove-IdentityFolder([string]$Name) {
    $index = Read-FolderIndex
    if (-not $index.Folders.Contains($Name)) { throw "папки «$Name» нет" }
    $parent = Get-FolderParent $Name
    $moved = 0
    foreach ($k in @($index.Items.Keys)) {
        if (-not (Test-FolderWithin $index.Items[$k] $Name)) { continue }
        if ($parent) { $index.Items[$k] = $parent } else { $index.Items.Remove($k) }
        $moved++
    }
    foreach ($f in @($index.Folders | Where-Object { Test-FolderWithin $_ $Name })) {
        [void]$index.Folders.Remove($f); [void]$index.Collapsed.Remove($f); [void]$index.Meta.Remove($f)
    }
    Save-FolderIndex $index
    return $moved
}

# Переименовывает или переносит папку вместе с вложенными ('A' -> 'B/A' — внутрь B;
# в существующую — сливает). Итог — сколько личностей перенесено.
function Rename-IdentityFolder([string]$Old, [string]$New) {
    $new = ConvertTo-FolderName $New
    if (-not $new) { throw 'новое имя папки пустое' }
    $index = Read-FolderIndex
    if (-not $index.Folders.Contains($Old)) { throw "папки «$Old» нет" }
    if ($new.StartsWith($Old + '/', [StringComparison]::OrdinalIgnoreCase)) { throw "папку «$Old» нельзя перенести в её же вложенную папку" }
    # Сменить только регистр можно; иначе папка с тем же именем (без учёта регистра) — слияние в неё.
    if ($new -ine $Old) { $new = Resolve-FolderName $index $new }
    $map = { param($f) if ($f -ceq $Old) { $new } else { $new + $f.Substring($Old.Length) } }
    $moved = 0
    foreach ($k in @($index.Items.Keys)) {
        if (Test-FolderWithin $index.Items[$k] $Old) { $index.Items[$k] = & $map $index.Items[$k]; $moved++ }
    }
    foreach ($f in @($index.Folders | Where-Object { Test-FolderWithin $_ $Old })) {
        $to = & $map $f
        [void]$index.Folders.Remove($f)
        if (-not $index.Folders.Contains($to)) { $index.Folders.Add($to) }
        if ($index.Collapsed.Remove($f) -and -not $index.Collapsed.Contains($to)) { $index.Collapsed.Add($to) }
        if ($index.Meta.Contains($f)) {
            # Слияние: комментарий и теги папки-цели остаются, если они есть.
            if (-not $index.Meta.Contains($to)) { $index.Meta[$to] = $index.Meta[$f] }
            $index.Meta.Remove($f)
        }
    }
    Save-FolderIndex $index
    return $moved
}

# Свёрнута ли папка в списке окна (помнится в индексе между запусками).
function Set-IdentityFolderCollapsed([string[]]$Names, [bool]$Collapsed) {
    $index = Read-FolderIndex
    $changed = $false
    foreach ($n in @($Names | Where-Object { $_ })) {
        if (-not $index.Folders.Contains($n)) { continue }
        if ($Collapsed -and -not $index.Collapsed.Contains($n)) { $index.Collapsed.Add($n); $changed = $true }
        elseif (-not $Collapsed -and $index.Collapsed.Remove($n)) { $changed = $true }
    }
    if ($changed) { Save-FolderIndex $index }
}

# Комментарий и теги папки: @{ Note; Tags } (пустые, если не заданы).
function Get-FolderMeta([string]$Folder) {
    $m = (Read-FolderIndex).Meta[$Folder]
    return [pscustomobject]@{ Note = $(if ($m) { [string]$m['note'] } else { '' }); Tags = @(if ($m) { $m['tags'] | Where-Object { $_ } }) }
}

# Задаёт комментарий и теги папки (пустые — снимает). $Tags — строка через запятую или список.
function Set-FolderMeta([string]$Folder, [string]$Note, $Tags) {
    $index = Read-FolderIndex
    if (-not $index.Folders.Contains($Folder)) { throw "папки «$Folder» нет" }
    $n = ConvertTo-NoteText $Note
    $t = @(ConvertTo-TagList $Tags)
    if ($n -or $t.Count) { $index.Meta[$Folder] = [ordered]@{ note = $n; tags = $t } } else { [void]$index.Meta.Remove($Folder) }
    Save-FolderIndex $index
}

# Все папки в порядке дерева, и пустые тоже.
function Get-FolderNames { return @(Get-FolderTreeOrder (Read-FolderIndex).Folders) }

# Папка -> сколько в ней существующих личностей, без вложенных (пустые — 0).
function Get-FolderCounts {
    $index = Read-FolderIndex
    $names = @(Get-ProfileNames)
    $counts = [ordered]@{}
    foreach ($f in @(Get-FolderTreeOrder $index.Folders)) { $counts[$f] = 0 }
    foreach ($k in $index.Items.Keys) { if ($names -ccontains $k) { $counts[$index.Items[$k]]++ } }
    return $counts
}

# ---- комментарий и теги личности ----------------------------------------
#
# В файле личности: "note": "текст", "tags": ["outlook", "PH"] — рядом с "mark".
# Браузеру не передаются.

function Read-IdentityNote($Document) {
    $res = [pscustomobject]@{ Note = ''; Tags = @(); Error = $null }
    try {
        if ($null -ne $Document['note'] -and $Document['note'] -isnot [string]) { throw 'note: комментарий — строка' }
        $res.Note = ConvertTo-NoteText $Document['note']
        if ($null -ne $Document['tags'] -and $Document['tags'] -isnot [System.Collections.IList] -and $Document['tags'] -isnot [string]) { throw 'tags: список строк' }
        $res.Tags = @(ConvertTo-TagList $Document['tags'])
    } catch { $res.Error = $_.Exception.Message }
    return $res
}

# Задаёт комментарий и теги личности (пустые — удаляет поля). Поля — после mark, в начале файла.
function Set-IdentityNote([string]$Name, [string]$Note, $Tags) {
    $n = ConvertTo-NoteText $Note
    $t = @(ConvertTo-TagList $Tags)
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $new = [ordered]@{}
    if ($doc.Contains('mark')) { $new['mark'] = $doc['mark'] }
    if ($n) { $new['note'] = $n }
    if ($t.Count) { $new['tags'] = $t }
    foreach ($k in $doc.Keys) { if ($k -notin 'mark', 'note', 'tags') { $new[$k] = $doc[$k] } }
    return Save-IdentityText $Name (ConvertTo-IdentityText $new)
}

# Все теги личностей и папок (для подсказки в диалоге), по алфавиту без повторов.
function Get-AllTags {
    $all = New-Object System.Collections.Generic.List[string]
    $push = { param($t) if ($t -and -not @($all | Where-Object { $_ -ieq $t }).Count) { $all.Add($t) } }
    foreach ($n in @(Get-ProfileNames)) {
        try { $doc = Read-ProfileDocument (Get-IdentityPath $n) } catch { continue }
        foreach ($t in @((Read-IdentityNote $doc).Tags)) { & $push $t }
    }
    $meta = (Read-FolderIndex).Meta
    foreach ($k in $meta.Keys) { foreach ($t in @($meta[$k]['tags'])) { & $push $t } }
    return @($all | Sort-Object)
}

# ---- ярлыки на рабочем столе -------------------------------------------

function Get-ShortcutIdentity([string]$Arguments) {
    if ($Arguments -match '-Profile\s+"([^"]+)"') { return $Matches[1] }
    if ($Arguments -match '-Profile\s+(\S+)') { return $Matches[1] }
    return $null
}

# Camoufox.exe собирается компилятором C# из .NET Framework (есть в любой
# Windows 10/11), если его нет или исходник либо иконка новее. Возвращает
# путь к exe; $null — исходника нет; ошибку сборки бросает исключением.
function Update-LauncherExe {
    if (-not (Test-Path -LiteralPath $LauncherSource -PathType Leaf)) { return $null }
    $exe = Get-Item -LiteralPath $LauncherExe -ErrorAction SilentlyContinue
    $inputs = @(Get-Item -LiteralPath $LauncherSource, $LauncherIcon -ErrorAction SilentlyContinue)
    $newest = ($inputs | ForEach-Object { $_.LastWriteTimeUtc } | Sort-Object)[-1]
    if ($exe -and $exe.LastWriteTimeUtc -ge $newest) { return $exe.FullName }

    $csc = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) { throw "нет компилятора .NET Framework: $csc" }
    # Имя сборки csc берёт из имени файла: собираем во временную папку под именем Camoufox.exe.
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('camoufox-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($tmpDir)
    $tmp = Join-Path $tmpDir 'Camoufox.exe'
    $cscArgs = @('/nologo', '/target:winexe', '/optimize+', '/platform:anycpu', "/out:$tmp", '/r:System.Windows.Forms.dll')
    if (Test-Path -LiteralPath $LauncherIcon) { $cscArgs += "/win32icon:$LauncherIcon" }
    $cscArgs += $LauncherSource
    try {
        $output = (& $csc @cscArgs 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp)) { throw "сборка Camoufox.exe не удалась: $output" }
        if ($exe) {
            # Запущенный exe не перезаписать, но можно отодвинуть.
            $old = "$LauncherExe.old"
            Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
            try { Copy-Item -LiteralPath $tmp -Destination $LauncherExe -Force }
            catch { Rename-Item -LiteralPath $LauncherExe -NewName (Split-Path $old -Leaf); Copy-Item -LiteralPath $tmp -Destination $LauncherExe }
        } else {
            Copy-Item -LiteralPath $tmp -Destination $LauncherExe
        }
    } finally { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    return $LauncherExe
}

# Иконка для ярлыков: копия launcher\gui\camoufox.ico на локальном диске.
function Get-ShortcutIcon {
    if (-not (Test-Path -LiteralPath $LauncherIcon -PathType Leaf)) {
        if ($ExePath -and (Test-Path -LiteralPath $ExePath -PathType Leaf)) { return "$ExePath,0" }
        return $null
    }
    $source = Get-Item -LiteralPath $LauncherIcon
    $local = Get-Item -LiteralPath $LocalIcon -ErrorAction SilentlyContinue
    if (-not $local -or $local.Length -ne $source.Length -or $local.LastWriteTimeUtc -lt $source.LastWriteTimeUtc) {
        [void][IO.Directory]::CreateDirectory((Split-Path $LocalIcon))
        Copy-Item -LiteralPath $source.FullName -Destination $LocalIcon -Force
    }
    return "$LocalIcon,0"
}

function Test-LauncherExe { return [bool](Test-Path -LiteralPath $LauncherExe -PathType Leaf) }

# Ярлыки рабочего стола, которые запускают эту личность через Camoufox.exe или
# camoufox.cmd (без -Name — все ярлыки личностей).
function Get-IdentityShortcuts([string]$Name) {
    foreach ($shortcut in @(Get-LauncherShortcuts)) {
        if (-not $shortcut.Identity) { continue }
        if (-not $Name -or $shortcut.Identity -ceq $Name) { $shortcut }
    }
}

# Все ярлыки лаунчера на рабочем столе: личностей (Identity = имя) и окна
# (Identity = $null: Camoufox.exe без -Profile или camoufox-gui.cmd).
function Get-LauncherShortcuts {
    $desktop = [Environment]::GetFolderPath('Desktop')
    if (-not $desktop -or -not (Test-Path -LiteralPath $desktop)) { return @() }
    $shell = New-Object -ComObject WScript.Shell
    foreach ($file in Get-ChildItem -LiteralPath $desktop -Filter *.lnk -File -ErrorAction SilentlyContinue) {
        try { $link = $shell.CreateShortcut($file.FullName) } catch { continue }
        $target = $link.TargetPath
        if ($target -ine $LauncherCmd -and $target -ine $LauncherExe -and $target -ine $GuiCmd) { continue }
        $identity = if ($target -ine $GuiCmd) { Get-ShortcutIdentity $link.Arguments }
        if ($target -ieq $LauncherCmd -and -not $identity) { continue }   # camoufox.cmd без личности — не наш
        [pscustomobject]@{ Path = $file.FullName; Identity = $identity }
    }
}

function Get-WindowShortcuts { @(Get-LauncherShortcuts) | Where-Object { -not $_.Identity } }

# Цель, аргументы, стиль окна и иконка ярлыка; $Name пустой — ярлык окна.
function Set-ShortcutLook($Link, [string]$Name) {
    $exe = Test-LauncherExe
    if ($Name) {
        $Link.TargetPath = if ($exe) { $LauncherExe } else { $LauncherCmd }
        $Link.Arguments = '-Profile "' + $Name + '"'
        # Без Camoufox.exe консоль лаунчера свёрнута; при ошибке она останется на панели задач.
        $Link.WindowStyle = if ($exe) { 1 } else { 7 }
    } else {
        $Link.TargetPath = if ($exe) { $LauncherExe } else { $GuiCmd }
        $Link.Arguments = ''
        $Link.WindowStyle = if ($exe) { 1 } else { 7 }
    }
    $Link.WorkingDirectory = $Root
    $icon = Get-ShortcutIcon
    # Ярлык личности с меткой — значок с цветной точкой, как в панели задач (marks.ps1).
    if ($Name) {
        try {
            $mark = (Read-IdentityMark (Read-ProfileDocument (Get-IdentityPath $Name))).Key
            if ($mark) { $markIcon = Get-MarkIconPath $mark; if ($markIcon) { $icon = "$markIcon,0" } }
        } catch { }
    }
    if ($icon) { $Link.IconLocation = $icon }
}

function New-IdentityShortcut([string]$Name, [string]$Path) {
    if (-not $Path) { $Path = Join-Path ([Environment]::GetFolderPath('Desktop')) ("Camoufox - $Name.lnk") }
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Path)
    Set-ShortcutLook $link $Name
    $link.Description = "Camoufox: личность $Name"
    $link.Save()
    return $Path
}

# Ярлык окна лаунчера «Camoufox» на рабочем столе.
function New-WindowShortcut([string]$Path) {
    if (-not $Path) { $Path = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Camoufox.lnk' }
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Path)
    Set-ShortcutLook $link ''
    $link.Description = 'Camoufox: окно лаунчера личностей'
    $link.Save()
    return $Path
}

# Приводит ярлыки лаунчера к текущему виду: через Camoufox.exe, если он есть
# (иначе обратно на .cmd), и с иконкой по умолчанию. Старые ярлыки брали
# иконку из camoufox.exe движка, а она терялась при его переносе.
function Update-Shortcuts {
    $shell = New-Object -ComObject WScript.Shell
    $fixed = 0
    foreach ($shortcut in @(Get-LauncherShortcuts)) {
        $link = $shell.CreateShortcut($shortcut.Path)
        $before = @($link.TargetPath, $link.Arguments, $link.WindowStyle, $link.IconLocation, $link.WorkingDirectory) -join '|'
        $arguments = $link.Arguments   # свои ключи в ярлыке (например, адрес для браузера) не трогаем
        Set-ShortcutLook $link $shortcut.Identity
        $link.Arguments = $arguments
        $after = @($link.TargetPath, $link.Arguments, $link.WindowStyle, $link.IconLocation, $link.WorkingDirectory) -join '|'
        if ($before -ne $after) { $link.Save(); $fixed++ }
    }
    return $fixed
}

function Remove-IdentityShortcuts([string]$Name) {
    $removed = 0
    foreach ($shortcut in @(Get-IdentityShortcuts $Name)) {
        Remove-Item -LiteralPath $shortcut.Path -Force
        $removed++
    }
    return $removed
}

# Переименовывает файл личности, её профиль браузера (если каталог назван по
# имени личности), избранное, .last и ярлыки. Браузер должен быть закрыт.
function Rename-Identity([string]$Name, [string]$NewName) {
    if (!(Test-ProfileName $NewName)) { throw "недопустимое имя: '$NewName'" }
    $old = Get-IdentityPath $Name
    $new = Get-IdentityPath $NewName
    if (-not (Test-Path -LiteralPath $old)) { throw "личность не найдена: $old" }
    $caseOnly = $Name -ieq $NewName
    if ($Name -ceq $NewName) { throw 'новое имя совпадает со старым' }
    if (-not $caseOnly -and (Test-Path -LiteralPath $new)) { throw "личность '$NewName' уже есть" }

    $browser = Get-IdentityBrowserDir $Name
    if ($browser.Path -and (Test-BrowserProfileInUse $browser.Path)) { throw "браузер с личностью '$Name' открыт: закройте его и повторите" }
    $moveDir = $browser.Owned -and $browser.Path -and (Test-Path -LiteralPath $browser.Path)
    $newDir = Join-Path $BrowserProfilesRoot $NewName
    if ($moveDir -and -not $caseOnly -and (Test-Path -LiteralPath $newDir)) {
        throw "каталог профиля браузера '$NewName' уже существует: $newDir"
    }

    # Смена только регистра: через временное имя, иначе Windows считает имена равными.
    $step = if ($caseOnly) { Join-Path $ProfilesDir ('.rename-' + [guid]::NewGuid().ToString('N') + '.json') } else { $new }
    [IO.File]::Move($old, $step)
    if ($caseOnly) { [IO.File]::Move($step, $new) }
    $dirRenamed = $false
    if ($moveDir) {
        try {
            if ($caseOnly) {
                $tmpDir = Join-Path $BrowserProfilesRoot ('.rename-' + [guid]::NewGuid().ToString('N'))
                [IO.Directory]::Move($browser.Path, $tmpDir)
                [IO.Directory]::Move($tmpDir, $newDir)
            } else {
                [IO.Directory]::Move($browser.Path, $newDir)
            }
            $dirRenamed = $true
        } catch {
            [IO.File]::Move($new, $old)
            throw "профиль браузера не переименован, личность оставлена как была: $($_.Exception.Message)"
        }
    }

    $favorite = @(Get-Favorites) -ccontains $Name
    if ($favorite) { Set-Favorite $Name $false; Set-Favorite $NewName $true }
    $folders = Get-IdentityFolders
    if ($folders.Contains($Name)) { $f = $folders[$Name]; $folders.Remove($Name); $folders[$NewName] = $f; Set-IdentityFoldersMap $folders }
    if ((Get-LastProfile) -ceq $Name) { Set-LastProfile $NewName }
    $resultsNote = ''
    try { [void](Rename-IdentityResults $Name $NewName $ResultsPath) } catch { $resultsNote = "; записи журнала результатов не перенесены: $($_.Exception.Message)" }
    try { [void](Rename-IdentityTotp $Name $NewName $TotpPath) } catch { $resultsNote += "; записи 2FA не перенесены: $($_.Exception.Message)" }
    $shortcuts = 0
    foreach ($shortcut in @(Get-IdentityShortcuts $Name)) {
        $target = $shortcut.Path
        $default = Join-Path ([Environment]::GetFolderPath('Desktop')) ("Camoufox - $Name.lnk")
        if ($target -ieq $default) {
            Remove-Item -LiteralPath $target -Force
            $target = $null
        }
        [void](New-IdentityShortcut $NewName $target)
        $shortcuts++
    }
    $note = if ($dirRenamed) { 'профиль браузера переименован' }
            elseif (-not $browser.Path) { 'профиль браузера зарегистрирован в Firefox, не трогал' }
            elseif (-not $browser.Owned) { "профиль браузера задан явно ($($browser.Path)), не трогал" }
            else { 'профиля браузера ещё нет' }
    $note += $resultsNote
    return [pscustomobject]@{ Name = $NewName; BrowserDirRenamed = $dirRenamed; Shortcuts = $shortcuts; Note = $note }
}

# Переносит личность и её профиль браузера в $TrashRoot\<дата> <имя>\,
# убирает из избранного, .last и ярлыки. Браузер должен быть закрыт.
function Remove-Identity([string]$Name) {
    $path = Get-IdentityPath $Name
    if (-not (Test-Path -LiteralPath $path)) { throw "личность не найдена: $path" }
    $browser = Get-IdentityBrowserDir $Name
    if ($browser.Path -and (Test-BrowserProfileInUse $browser.Path)) { throw "браузер с личностью '$Name' открыт: закройте его и повторите" }

    $trash = Join-Path $TrashRoot ((Get-Date).ToString('yyyy-MM-dd HHmmss') + ' ' + $Name)
    [void][IO.Directory]::CreateDirectory($trash)
    # Сначала профиль браузера: его чаще удерживает открытым другой процесс (антивирус,
    # индексатор). Если не вышло, личность остаётся на месте.
    $profileMoved = $false
    if ($browser.Owned -and $browser.Path -and (Test-Path -LiteralPath $browser.Path)) {
        try {
            Move-Item -LiteralPath $browser.Path -Destination (Join-Path $trash 'profile') -ErrorAction Stop
            $profileMoved = $true
        } catch {
            Remove-Item -LiteralPath $trash -Recurse -Force -ErrorAction SilentlyContinue
            throw "профиль браузера не перенесён, личность не тронута: $($_.Exception.Message)"
        }
    }
    Copy-Item -LiteralPath $path -Destination (Join-Path $trash ($Name + '.json')) -ErrorAction Stop
    # Для Restore-Identity: папка и избранное до удаления.
    $meta = [ordered]@{ name = $Name; deleted = (Get-Date).ToString('s'); folder = (Get-IdentityFolder $Name); favorite = [bool](@(Get-Favorites) -ccontains $Name); profile = $profileMoved }
    try { [IO.File]::WriteAllText((Join-Path $trash $TrashMetaName), (ConvertTo-IdentityText $meta), (New-Object Text.UTF8Encoding($false))) } catch { }
    Remove-Item -LiteralPath $path -Force
    # Записи журнала результатов остаются в общей сводке и вернутся при восстановлении.
    try { [void](Set-IdentityResultsDeleted $Name (Split-Path $trash -Leaf) $ResultsPath) } catch { }
    # Записи 2FA тоже помечаются и возвращаются вместе с личностью.
    try { [void](Set-IdentityTotpDeleted $Name (Split-Path $trash -Leaf) $TotpPath) } catch { }

    Set-Favorite $Name $false
    Set-IdentityFolder @($Name) ''
    if ((Get-LastProfile) -ceq $Name) { Remove-Item -LiteralPath $LastPath -Force -ErrorAction SilentlyContinue }
    $shortcuts = Remove-IdentityShortcuts $Name
    return [pscustomobject]@{ Trash = $trash; ProfileMoved = $profileMoved; Shortcuts = $shortcuts }
}

# Удалённые личности в $TrashRoot, новые сверху. Каталог без файла личности пропускается.
# Удалённые до появления deleted.json: имя и дата — из имени каталога, папка неизвестна.
function Get-TrashedIdentities {
    if (-not (Test-Path -LiteralPath $TrashRoot)) { return @() }
    $items = foreach ($dir in @(Get-ChildItem -LiteralPath $TrashRoot -Directory -ErrorAction SilentlyContinue)) {
        $meta = $null
        $metaPath = Join-Path $dir.FullName $TrashMetaName
        if (Test-Path -LiteralPath $metaPath) { try { $meta = Read-ProfileDocument $metaPath } catch { $meta = $null } }
        $name = $null; $deleted = $dir.CreationTime
        if ($dir.Name -match '^(\d{4}-\d{2}-\d{2} \d{6}) (.+)$') {
            $name = $Matches[2]
            try { $deleted = [DateTime]::ParseExact($Matches[1], 'yyyy-MM-dd HHmmss', [Globalization.CultureInfo]::InvariantCulture) } catch { }
        }
        if ($meta -is [System.Collections.IDictionary] -and $meta['name'] -is [string]) { $name = $meta['name'] }
        if (-not $name -or -not (Test-Path -LiteralPath (Join-Path $dir.FullName ($name + '.json')))) { continue }
        [pscustomobject]@{
            Dir = $dir.FullName; Name = $name; Deleted = $deleted
            Folder = $(if ($meta -is [System.Collections.IDictionary] -and $meta['folder'] -is [string]) { $meta['folder'] } else { '' })
            Favorite = ($meta -is [System.Collections.IDictionary] -and $meta['favorite'] -eq $true)
            HasProfile = (Test-Path -LiteralPath (Join-Path $dir.FullName 'profile'))
        }
    }
    return @($items | Sort-Object Deleted -Descending)
}

# Возвращает личность из каталога $TrashRoot\<…>: файл в identities\, профиль браузера
# на место, папку и избранное. $NewName — если имя уже занято. Каталог удалённой затем
# удаляется. Сначала переносится профиль: не вышло — ничего не меняется.
function Restore-Identity([string]$TrashDir, [string]$NewName) {
    $item = @(Get-TrashedIdentities | Where-Object { $_.Dir -eq $TrashDir }) | Select-Object -First 1
    if (-not $item) { throw "в папке удалённых нет личности: $TrashDir" }
    $name = if ($NewName) { $NewName } else { $item.Name }
    if (-not (Test-ProfileName $name)) { throw "недопустимое имя личности: '$name'" }
    if (Test-Path -LiteralPath (Get-IdentityPath $name)) { throw "личность «$name» уже есть" }
    $source = Join-Path $item.Dir ($item.Name + '.json')
    $text = $null   # $null — файл копируется как есть
    if ($name -cne $item.Name) {
        # Профиль браузера, привязанный к прежнему имени, переходит к новому.
        $doc = Read-ProfileDocument $source
        if ($doc -is [System.Collections.IDictionary] -and $doc['browserProfile'] -is [System.Collections.IDictionary] -and
            $doc['browserProfile']['directoryName'] -ceq $item.Name) {
            $doc['browserProfile']['directoryName'] = $name
            $text = ConvertTo-IdentityText $doc
        }
    }
    $profileRestored = $false
    if ($item.HasProfile) {
        $target = Join-Path $BrowserProfilesRoot $name
        if (Test-Path -LiteralPath $target) { throw "профиль браузера $target уже существует: личность не восстановлена" }
        [void][IO.Directory]::CreateDirectory($BrowserProfilesRoot)
        try { Move-Item -LiteralPath (Join-Path $item.Dir 'profile') -Destination $target -ErrorAction Stop }
        catch { throw "профиль браузера не перенесён, личность не восстановлена: $($_.Exception.Message)" }
        $profileRestored = $true
    }
    [void][IO.Directory]::CreateDirectory($ProfilesDir)
    try {
        if ($null -eq $text) { Copy-Item -LiteralPath $source -Destination (Get-IdentityPath $name) -ErrorAction Stop }
        else { [IO.File]::WriteAllText((Get-IdentityPath $name), $text, (New-Object Text.UTF8Encoding($false))) }
    } catch {
        if ($profileRestored) { Move-Item -LiteralPath (Join-Path $BrowserProfilesRoot $name) -Destination (Join-Path $item.Dir 'profile') -ErrorAction SilentlyContinue }
        throw "файл личности не записан: $($_.Exception.Message)"
    }
    if ($item.Folder) { try { Set-IdentityFolder @($name) $item.Folder } catch { } }
    if ($item.Favorite) { Set-Favorite $name $true }
    try { [void](Restore-IdentityResults (Split-Path $item.Dir -Leaf) $name $ResultsPath) } catch { }
    try { [void](Restore-IdentityTotp (Split-Path $item.Dir -Leaf) $name $TotpPath) } catch { }
    Remove-Item -LiteralPath $item.Dir -Recurse -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Name = $name; ProfileRestored = $profileRestored; Folder = $item.Folder; Favorite = $item.Favorite }
}

# Ротируемые прокси через учётные записи поставщиков: шаблон логина, метка сеанса,
# привязка, журнал IP, проверка перед запуском.
. (Join-Path $PSScriptRoot 'proxy-session.ps1')
# Встроенные поставщики, учётные записи без ручного JSON, строки для копирования, пакет личностей.
. (Join-Path $PSScriptRoot 'proxy-providers.ps1')
# Поля личности для правки без JSON: подписи, подсказки, запись значения, проверки связанных полей.
. (Join-Path $PSScriptRoot 'identity-fields.ps1')
# Проверка браузером: открывает ли личность страницы через прокси (headless + Marionette).
. (Join-Path $PSScriptRoot 'browser-check.ps1')
# Прогрев профиля: запуск личности с набором сайтов страны, Google или Microsoft.
. (Join-Path $PSScriptRoot 'warmup.ps1')
# Журнал результатов: итоги регистраций и проверок входа с условиями на момент записи.
. (Join-Path $PSScriptRoot 'results.ps1')
# Туннели: локальные прокси поверх ссылок VPN-сервисов (vless, vmess, trojan, ss, hysteria2, tuic) через sing-box.
. (Join-Path $PSScriptRoot 'tunnels.ps1')
# Цветные метки личностей, кнопка и значок окна браузера в панели задач, адреса в открытый браузер.
. (Join-Path $PSScriptRoot 'marks.ps1')
# Сохранённые пароли браузера по личностям: просмотр и экспорт (xlsx, csv, json).
. (Join-Path $PSScriptRoot 'passwords.ps1')
# 2FA: коды TOTP по секретам, сохранённым для личности, QR для приложения, файл кодов на срок.
. (Join-Path $PSScriptRoot 'totp.ps1')
# Перенос личности на другую машину или в VM: файл .camoufox-identity (профиль браузера, 2FA по паролю).
. (Join-Path $PSScriptRoot 'transfer.ps1')
