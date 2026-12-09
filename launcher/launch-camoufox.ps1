#Requires -Version 5.1
<#
    Запускает Camoufox с сохранённой личностью.

    Структура проекта (корень — папка над launcher\):
      engine\<версия>\        движок (релиз Camoufox как есть); берётся самая новая версия,
                              либо путь из engine\current.txt, либо -Exe
      engine-overrides\       наши правки файлов движка (policies.json, camoufox.cfg)
      identities\<имя>.json   личности
      presets\                пресеты оборудования для -Generate
      addons\<папка>\         расширения; устанавливаются в профиль браузера каждой личности
      %LOCALAPPDATA%\Camoufox\Profiles\<имя>\   профиль браузера: куки, история, пароли, кэш

    В тексте ниже «профиль» = личность. Личность — identities\<имя>.json:
      {
        "prefs":  { "webgl.enable-webgl2": true },
        "config": { "webGl:parameters": { "3379": 16384 } }
      }

    "prefs" необязателен и передаётся в CAMOU_PREFS, "config" — это CAMOU_CONFIG.

    Режимы:
      (без ключей)        запуск; без -Profile — интерактивное меню
      -Menu               открыть меню (для launch-camoufox.cmd -Menu)
      -List               таблица профилей
      -Info -Profile x    подробности профиля
      -Validate [-Profile x]  статическая проверка одного или всех профилей
      -Validate -Strict       код 1 также при неполноте или замечаниях статической проверки
      -Generate -Profile x [-From y]  клонировать профиль: личность из y, оборудование из случайного пресета;
                          без -From — языки и пояс настоящие с этой машины
      -Presets [-OS os]   пресеты оборудования: id, экран, ядра, GPU, участвует ли в случайном выборе
      -Edit -Profile x    открыть профиль в блокноте, затем проверить
      -DryRun             напечатать итоговый конфиг и не запускать
      -Wait               ждать закрытия браузера (код возврата = код браузера)
      -TimeoutSec <N>     таймаут для -Wait в секундах (0 — без таймаута)
      -Last               запустить последний использованный профиль
      -Json               только JSON в stdout; ошибки и предупреждения — в stderr
      -CheckUpdate        есть ли новая версия лаунчера на GitHub
      -Update             установить её поверх этой папки (личности, движок, генератор не изменяются)
      -Backup [-BackupPath x.zip]  zip с identities\ и своими пресетами (по умолчанию — в Документы)
      Перенос личности на другой компьютер или в VM (файл .camoufox-identity):
      -ExportIdentity -Profile x [-Out файл] [-Password пароль | -NoSecrets] [-NoBrowserProfile] [-RemoveAfter]
                          личность, профиль браузера (куки, хранилища, сохранённые пароли, сеанс;
                          браузер должен быть закрыт), папка, журналы результатов и IP. Секреты (2FA,
                          учётная запись прокси, туннель) — под паролем экспорта (без -Password он
                          запрашивается). -RemoveAfter — затем переместить личность в удалённые
      -ImportIdentity файл [-Profile новое_имя] [-Password пароль | -NoSecrets] [-Folder y]
                          импорт; -DryRun — только состав файла и сверка оборудования этой машины
      -CheckProxy -Profile x [-ApplyProxy] [-NewIp]  адрес выхода прокси, страна, пояс и что в личности
      -CheckBrowser -Profile x                     открывает ли браузер личности страницы через прокси (без окна)
                          не сходится; -ApplyProxy вписывает пояс, координаты и WebRTC (как в окне).
                          Прокси через учётную запись: подбор метки сеанса, ASN, привязка, журнал IP;
                          -NewIp — сразу следующая метка («Сменить IP»); -Repin — перепривязать:
                          снять привязку и дописанное автопривязкой (asn, state) и взять заново,
                          по возможности с провайдером и регионом, которых нет у других личностей
      -New -Profile x -Proxy socks5://логин:пароль@host:port [-Country XX] [-Locale ru-RU,ru] [-OS os]
                          новая личность через camoucore под страну выхода прокси (нужен
                          install-runtime.cmd); без -Proxy — под -Country; -PresetScreen — экран
                          от генератора, а не монитор; -Force — перезаписать.
                          -EnglishFirst — английский первым языком, языки страны — за ним
                          (en-US, en, pt-BR, pt); то же для пакета (-Count)
                          Через учётную запись: -Proxy "@dataimpulse country=id city=jakarta asn=7713"
      -ProxyAccounts      учётные записи поставщиков прокси (presets\proxy-accounts.json) и их ошибки
      -New -Profile pref -Proxy "@имя_записи country=id" -Count 5 [-Folder x]
                          пакет личностей pref-1..5 (номера — после уже занятых); у каждой своя
                          метка, первый IP, личность от camoucore и привязка; неудачные — в отчёте
      -New ... -Folder x  поместить новую личность (пакет) в папку; то же для -Generate
      -List [-Folder x]   список; с -Folder — только личности этой папки
      -NewFolder x        создать пустую папку (папка живёт и пустой, пока её не удалят);
                          вложенная — через «/»: -NewFolder "Работа/PH"
      -RemoveFolder x     удалить папку вместе с вложенными: личности переносятся в родительскую
                          папку (у папки верхнего уровня — в корень), сами не удаляются
      -RenameFolder x -Folder y  переименовать или перенести папку вместе с вложенными
      -Profile x -Folder y   (без других режимов) переложить личность в папку; -Folder "" — в корень
      -Profile x -Comment "текст" [-Tags "a, b"]  комментарий и теги личности ("" — снять);
      -Folder y -Comment "текст" [-Tags "a, b"]   то же для папки. Видны в списке окна, поиск: #тег
      -ProxyLines -Proxy "@имя_записи country=id" -Count 10 [-LineFormat url|hpup|uphp]
                          N липких строк протокол://логин:пароль@хост:порт для программ вне
                          лаунчера (hpup — хост:порт:логин:пароль, uphp — логин:пароль@хост:порт)
      -Warmup [-WarmupSet common,google,microsoft]  запуск с сайтами для прогрева профиля во
                          вкладках (presets\warmup-sites.json; по умолчанию — сайты страны
                          личности); прогрев записывается в журнал профиля, см. -Info.
                          Браузер личности уже открыт — адреса открываются в нём новыми вкладками
      -CheckSites [-CheckSet ip]  запуск с сайтами проверки IP во вкладках (2ip.io, BrowserLeaks;
                          раздел checks в presets\warmup-sites.json); в журнал прогрева не записывается.
                          На открытом браузере — тоже новыми вкладками
      -IpLog [-Profile x | -TunnelName t] [-Days 30]  журнал IP (новые сверху): адрес выхода,
                          провайдер, город по датам — подбор IP учётной записи, проверки прокси
                          и туннелей, запуски браузера с постоянным прокси или туннелем
      -Mark <цвет> -Profile x  цветная метка личности: red, orange, yellow, green, teal, blue, purple,
                          pink, brown, gray; "" — снять. Полоса в списке окна и точка на значке
                          браузера в панели задач (у каждой личности своя кнопка)
      -AddResult <итог> -Profile x -Service Outlook [-Note "текст"]  записать итог регистрации или
                          проверки входа: registered (зарегистрирована), phone (запрошен телефон),
                          captcha (капча), blocked (отказ в регистрации), alive (вход работает),
                          suspended (учётная запись заблокирована); вместе с итогом записываются
                          условия: машина, IP прокси, возраст профиля, прогрев, uBlock, видеокарта
      -Results [-Profile x] [-Service y]  журнал результатов (identities\.results) и сводка по
                          сервисам: попытки, регистрации, телефон, отказы, живые через 7 дней
      -Passwords [-Profile x | -Folder y] [-ShowPasswords]  сохранённые в браузере пароли личности,
                          папки или всех личностей (пароли скрыты без -ShowPasswords)
      -Passwords ... -Export файл.xlsx|.csv|.json  экспорт паролей; в xlsx и json — и записи 2FA этих
                          личностей с секретами. Файл содержит пароли открытым текстом
      Изменение паролей в профиле браузера личности (браузер должен быть закрыт; копия базы до
      изменения — logins.db.launcher-backup в папке профиля):
      -AddLogin <сайт> -Profile x [-Login логин] [-Password пароль | -RandomPassword]  новая запись;
                          без -Password пароль запрашивается (ввод скрыт)
      -SetLogin <номер|сайт> -Profile x [-Site сайт] [-Login логин] [-Password пароль | -RandomPassword]
                          изменить запись; номер — из -Passwords -Profile x, сайт — если запись одна
      -RemoveLogin <номер|сайт> -Profile x  удалить запись
      2FA — коды TOTP по секретам, сохранённым для личности (identities\.2fa, секреты зашифрованы
      для этого пользователя Windows):
      -Totp [-Profile x] [-Service y]  записи 2FA и текущие коды
      -AddTotp "otpauth://totp/...|КЛЮЧ" -Profile x [-Service сайт] [-Account логин]  добавить 2FA:
                          ссылка из приложения-аутентификатора или ключ из настроек 2FA сайта
      -RemoveTotp <id>    удалить запись 2FA
      -TotpQr <id> [-Out файл.png]  QR для приложения-аутентификатора на телефоне (в консоли или PNG)
      -TotpCodes <id> [-Hours 24] [-Out файл.html]  файл с кодами на срок (1–168 ч) для другого
                          устройства: секрета в нём нет, после срока коды кончаются
      -TotpExport файл.txt [-Profile x | -Folder y]  ссылки otpauth по строке — импорт в Ente Auth,
                          Aegis и др.; файл содержит секреты открытым текстом
      Туннели — локальные прокси поверх ссылок VPN-сервисов (presets\tunnels.json, ядро sing-box:
      install-runtime.cmd -SingBox). Личности задаётся -Proxy tunnel:имя (в окне — так же):
      -Tunnels            туннели, их порты 127.0.0.1:N и состояние ядра
      -AddTunnel "vless://...#Название" [-TunnelName nl] [-Folder y]  добавить ссылки (несколько — по
                          строке, или путь к файлу со ссылками); имя — из названия в ссылке, порт —
                          свободный и дальше не меняется
      -Tunnels -TunnelName x -Folder y  папка туннеля в списке ("" — без папки)
      -RemoveTunnel x     удалить туннель (нельзя, пока на нём есть личности, в том числе заданные
                          адресом socks5://127.0.0.1:порт); его порт новым туннелям не выдаётся
      -RenameTunnel x -TunnelName y  переименовать; личности на нём переписываются на новое имя
      -CheckTunnel [-TunnelName x]  адрес выхода, страна и ASN каждого туннеля (или одного)
      -TunnelStart / -TunnelStop  запустить (перезапустить) или остановить ядро туннелей
      -Subscription имя [-SubscriptionUrl https://...]  добавить подписку VPN-сервиса или обновить
                          её туннели: те же названия сохраняют имя и порт, новые добавляются

    Личность с прокси через учётную запись (@имя_записи) перед каждым запуском проверяет IP:
    метка сеанса -> адрес выхода -> страна, пояс, ASN, расстояние до привязки и
    журнал IP; не подошло — следующая метка. -NewIp при запуске — начать со следующей,
    -Repin — перепривязать и запустить. Автопривязка: первое подключение — с фильтром личности
    (обычно только страна), его провайдер и регион дописываются в фильтр и дальше сохраняются.

    Переключатели личности ("switches" в её JSON, в окне — карточка «Переключатели»):
      realMedia (false) настоящие микрофон и камера вместо подменённых
      noWebRtc  (false) WebRTC выключен даже с прокси
      restoreSession (true) открывать вкладки прошлого сеанса (false — пустая страница)
      geoAllow  (false) передавать сайтам координаты личности (granted); выключено — местоположение
                        запрещено и координаты браузеру не передаются
      canvasNoise (false) оставить шум canvas camoucore (случайные пиксели, как Tor/LibreWolf);
                        выключено — пиксели настоящие, как у обычного Firefox
      realGpu   (true вне VM, false в VM) настоящая видеокарта и процессор: подмена WebGL,
                        WebGPU и процессора из личности не применяется
      ublock    (true)  uBlock Origin в профиле
      saveTraffic (false) экономия трафика: без автозапуска медиа и загрузки заранее, видео и
                        звук больше 50 КБ не загружаются; для повторных посещений, не для регистрации

    Для -Generate:
      -From <имя>         базовый профиль (регион/язык/GPU/таблицы берутся из него);
                          без него — пустая база (первая личность без генератора)
      -OS <windows|macos|linux>  ОС пресета (по умолчанию — ОС базы)
      -Seed <N>           seed жеребьёвки (0 — случайный)
      -Cores <N[,N]>      случайный выбор только среди пресетов с таким числом ядер
      -Screen <ШxВ[,..]>  ... с таким экраном пресета, например 1920x1080
      -PresetScreen       экран из пресета; по умолчанию экран личности = монитор этой машины
      -Gpu <vendor[,..]>  ... с такой видеокартой: intel, nvidia, amd, apple, software, other
      -Preset <id>        конкретный пресет вместо случайного выбора (id из -Presets)
      -NoGpu              не подменять GPU: WebGL-строки пресета не берутся
      -Force              перезаписать существующий профиль

    Свои пресеты и исключённые из случайного выбора — presets\my-presets.json (правится в окне, раздел «Пресеты»).

    Аргументы после параметров передаются браузеру:
      .\launch-camoufox.ps1 -Profile work -- -private-window https://example.com

    camoufox.cmd в корне проекта без аргументов запускает последнюю личность (-Last);
    меню профилей — .\launch-camoufox.ps1 без аргументов.

    Логика (проверка, генерация, запуск) находится в camoufox-core.ps1 и общая с окном
    camoufox-gui.ps1 (camoufox-gui.cmd в корне). Здесь — ключи, текстовый вывод и TUI.
#>
[CmdletBinding()]
param(
    [string]$Profile,
    [string]$Exe,
    [switch]$List,
    [switch]$Info,
    [switch]$Validate,
    [switch]$Strict,
    [switch]$Generate,
    [string]$From,
    [ValidateSet('windows', 'macos', 'linux')][string]$OS,
    [int]$Seed = 0,
    [string[]]$Cores,
    [string[]]$Screen,
    [string[]]$Gpu,
    [string]$Preset,
    [switch]$NoGpu,
    [switch]$PresetScreen,
    [switch]$Presets,
    [switch]$Force,
    [switch]$Edit,
    [switch]$Menu,
    [switch]$DryRun,
    [switch]$Wait,
    [int]$TimeoutSec = 0,
    [switch]$Json,
    [switch]$Last,
    [switch]$CheckUpdate,
    [switch]$Update,
    [switch]$Backup,
    [string]$BackupPath,
    [switch]$ExportIdentity,
    [string]$ImportIdentity,
    [switch]$NoSecrets,
    [switch]$NoBrowserProfile,
    [switch]$RemoveAfter,
    [switch]$CheckProxy,
    [switch]$CheckBrowser,
    [switch]$NoBrowserCheck,
    [switch]$ApplyProxy,
    [switch]$New,
    [string]$Proxy,
    [string]$Country,
    [string]$Locale,
    [switch]$EnglishFirst,
    [switch]$NewIp,
    [switch]$Repin,
    [switch]$ProxyAccounts,
    [string]$Folder,
    [string]$NewFolder,
    [string]$RemoveFolder,
    [string]$RenameFolder,
    [AllowEmptyString()][string]$Comment,
    [AllowEmptyString()][string]$Tags,
    [int]$Count = 0,
    [switch]$ProxyLines,
    [ValidateSet('url', 'hpup', 'uphp')][string]$LineFormat = 'url',
    [switch]$Warmup,
    [string[]]$WarmupSet,
    [switch]$CheckSites,
    [string[]]$CheckSet,
    [ValidateSet('registered', 'phone', 'captcha', 'blocked', 'alive', 'suspended')][string]$AddResult,
    [string]$Service,
    [string]$Note,
    [switch]$Results,
    [switch]$Passwords,
    [switch]$ShowPasswords,
    [string]$Export,
    [string]$AddLogin,
    [string]$SetLogin,
    [string]$RemoveLogin,
    [string]$Site,
    [AllowEmptyString()][string]$Login,
    [string]$Password,
    [switch]$RandomPassword,
    [switch]$Totp,
    [string]$AddTotp,
    [string]$Account,
    [string]$RemoveTotp,
    [string]$TotpQr,
    [string]$TotpCodes,
    [int]$Hours = 24,
    [string]$Out,
    [string]$TotpExport,
    [AllowEmptyString()][string]$Mark,
    [switch]$IpLog,
    [int]$Days = 0,
    [switch]$Tunnels,
    [string]$AddTunnel,
    [string]$TunnelName,
    [string]$RemoveTunnel,
    [string]$RenameTunnel,
    [switch]$CheckTunnel,
    [switch]$TunnelStart,
    [switch]$TunnelStop,
    [string]$Subscription,
    [string]$SubscriptionUrl,
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)][string[]]$BrowserArgs
)

# Camoufox.exe (ярлыки на рабочем столе) читает вывод без консоли и ждёт UTF-8,
# иначе русские сообщения об ошибке придут в кодовой странице OEM.
if ($env:CAMOUFOX_UTF8_OUTPUT) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}

# Общие функции (проверка, генерация, запуск) — те же, что у окна camoufox-gui.ps1.
. (Join-Path $PSScriptRoot 'camoufox-core.ps1')

# ---- вид списка: общий для -List и TUI --------------------------------

$script:TuiTheme = @{
    Border = [ConsoleColor]::DarkGray
    Title  = [ConsoleColor]::Cyan
    Muted  = [ConsoleColor]::DarkGray
    Text   = [ConsoleColor]::Gray
    SelFg  = [ConsoleColor]::White
    SelBg  = [ConsoleColor]::DarkCyan
    Ok     = [ConsoleColor]::Green
    Warn   = [ConsoleColor]::Yellow
    Err    = [ConsoleColor]::Red
    Empty  = [ConsoleColor]::DarkGray
}
$script:TuiBaseFg = $null
$script:TuiBaseBg = $null
# Ширины колонок списка и x колонки статуса — из одного места, чтобы правка
# ширины не сдвигала цветной оверлей статуса.
$script:TuiCol = @{ Name = 19; Lang = 10; Tz = 15; State = 9 }
# x колонки статуса = левая рамка + ' ' + marker + #2 + имя + язык + пояс + разделители.
$script:TuiStatusX = 1 + (1 + 1 + 2 + 1 + $script:TuiCol.Name + 1 + $script:TuiCol.Lang + 1 + $script:TuiCol.Tz + 1)

function Format-Cell([string]$Text, [int]$Width, [switch]$Right) {
    if ($null -eq $Text) { $Text = '' }
    if ($Text.Length -gt $Width) { $Text = $Text.Substring(0, $Width - 1) + '…' }
    if ($Right) { return $Text.PadLeft($Width) }
    return $Text.PadRight($Width)
}

function Get-StateColor([string]$State) {
    switch ($State) {
        'ok'      { return $script:TuiTheme.Ok }
        'partial' { return $script:TuiTheme.Warn }
        'warn'    { return $script:TuiTheme.Warn }
        'err'     { return $script:TuiTheme.Err }
        default   { return $script:TuiTheme.Empty }
    }
}


# Строка списка: ' ' + marker + #2 + имя19 + язык10 + пояс15 + статус9 + ' ' = 62.
function Get-ListHeader {
    return '  ' + (Format-Cell '#' 2 -Right) + ' ' + (Format-Cell 'ИМЯ' $script:TuiCol.Name) + ' ' +
        (Format-Cell 'ЯЗЫК' $script:TuiCol.Lang) + ' ' + (Format-Cell 'ПОЯС' $script:TuiCol.Tz) + ' ' +
        (Format-Cell 'СТАТУС' $script:TuiCol.State) + ' '
}

function Format-ListRow([int]$Index, [string]$Name, [string]$Lang, [string]$Tz, [string]$StateText, [switch]$Selected) {
    $marker = if ($Selected) { '>' } else { ' ' }
    return ' ' + $marker + (Format-Cell ([string]$Index) 2 -Right) + ' ' +
        (Format-Cell $Name $script:TuiCol.Name) + ' ' + (Format-Cell $Lang $script:TuiCol.Lang) + ' ' +
        (Format-Cell $Tz $script:TuiCol.Tz) + ' ' + (Format-Cell $StateText $script:TuiCol.State) + ' '
}

# Строки списка для обоих режимов: рамка, маркер, цвет статуса.
function Draw-ListRows($List, [int]$Selected, [int]$Offset, [int]$Visible, [int]$Inner) {
    $theme = $script:TuiTheme
    $firstRow = 4
    for ($i = 0; $i -lt $Visible; $i++) {
        $y = $firstRow + $i
        $idx = $Offset + $i
        Write-At 0 $y '│' $theme.Border
        if ($idx -lt $List.Count) {
            $row = Format-ListRow ($idx + 1) $List[$idx].Name $List[$idx].LangTag $List[$idx].TimeZone $List[$idx].StateText -Selected:($idx -eq $Selected)
            $fg = if ($idx -eq $Selected) { $theme.SelFg } else { $theme.Text }
            $bg = if ($idx -eq $Selected) { $theme.SelBg } else { $null }
            Write-At 1 $y $row $fg $bg
            # статус остаётся цветным и на выбранной строке; фон строки сохраняется
            Write-At $script:TuiStatusX $y (Format-Cell $List[$idx].StateText $script:TuiCol.State) (Get-StateColor $List[$idx].State) $bg
        } else {
            Write-At 1 $y (' ' * $Inner) $theme.Text
        }
        Write-At (1 + $Inner) $y '│' $theme.Border
    }
}

function Show-ProfileTable($Summaries) {
    $list = @($Summaries)
    Write-Host ('┌' + ('─' * 62) + '┐')
    Write-Host ('│' + (Get-ListHeader) + '│')
    Write-Host ('├' + ('─' * 62) + '┤')
    for ($i = 0; $i -lt $list.Count; $i++) {
        $row = Format-ListRow ($i + 1) $list[$i].Name $list[$i].LangTag $list[$i].TimeZone $list[$i].StateText
        Write-Host ('│' + $row + '│')
    }
    Write-Host ('└' + ('─' * 62) + '┘')
}

# ---- интерактивное меню ------------------------------------------------

function Test-TuiAvailable {
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
    if ($Host.Name -ne 'ConsoleHost') { return $false }
    try {
        if ([Console]::WindowWidth -lt 64 -or [Console]::WindowHeight -lt 18) { return $false }
    } catch { return $false }
    return $true
}

function Get-ConsoleSize {
    try {
        return [pscustomobject]@{ Width = [Console]::WindowWidth; Height = [Console]::WindowHeight }
    } catch { return $null }
}

function Write-At([int]$X, [int]$Y, [string]$Text, $Fg, $Bg) {
    try { $width = [Console]::WindowWidth; $height = [Console]::WindowHeight } catch { return }
    if ($Y -lt 0 -or $Y -ge $height -or $X -ge $width) { return }
    if ($null -eq $Text) { $Text = '' }
    $max = $width - $X
    if ($max -le 0) { return }
    if ($Text.Length -gt $max) { $Text = $Text.Substring(0, $max) }
    if ($null -eq $Fg) { $Fg = $script:TuiBaseFg }
    if ($null -eq $Bg) { $Bg = $script:TuiBaseBg }
    try { [Console]::SetCursorPosition($X, $Y) } catch { return }
    [Console]::ForegroundColor = $Fg
    [Console]::BackgroundColor = $Bg
    [Console]::Write($Text)
}

function Get-MenuLayout([int]$Width = 0, [int]$Height = 0) {
    if ($Width -le 0) { $Width = [Console]::WindowWidth }
    if ($Height -le 0) { $Height = [Console]::WindowHeight }
    $w = $Width
    $h = $Height
    $inner = 62
    if ($w -ge 100 -and $h -ge 20) {
        $visible = $h - 7
        $bottom = 4 + $visible
        return [pscustomobject]@{
            Mode = 'wide'; Width = $w; Height = $h; ListInner = $inner
            Details = [Math]::Max(30, $w - $inner - 3); VisibleRows = $visible
            ToastY = $bottom + 1; FooterY = $bottom + 2
        }
    }
    $visible = [Math]::Max(1, $h - 10)
    $bottom = 4 + $visible
    return [pscustomobject]@{
        Mode = 'stack'; Width = $w; Height = $h; ListInner = $inner
        Details = [Math]::Max(20, $w - 2); VisibleRows = $visible
        ToastY = $bottom + 4; FooterY = $bottom + 5
    }
}

function Draw-TooSmall($Size) {
    $theme = $script:TuiTheme
    Write-At 0 0 ' CAMOUFOX' $theme.Title
    Write-At 0 2 ' Окно слишком маленькое для меню.' $theme.Warn
    Write-At 0 3 (" Нужно не меньше 64x18, сейчас {0}x{1}." -f $Size.Width, $Size.Height) $theme.Text
    Write-At 0 5 ' Увеличьте окно или нажмите q.' $theme.Muted
}

# Однострочный ввод внутри фрейма: Enter — коммит, Esc — отмена, Backspace — стереть.
# $Validate(строка) возвращает $null (ok) или текст ошибки; ошибка выводится красным в той же строке.
function Read-Inline([int]$X, [int]$Y, [int]$MaxLen, [string]$Prompt, [scriptblock]$Validate, [string]$Default) {
    $theme = $script:TuiTheme
    $buffer = [string]$Default
    while ($true) {
        $err = ''
        if ($Validate) { $err = & $Validate $buffer }
        $width = 0
        try { $width = [Console]::WindowWidth } catch { return $null }
        $field = $Prompt + $buffer
        Write-At $X $Y (Format-Cell $field ($width - $X)) $theme.Text
        if ($err) {
            $errX = $X + $field.Length + 2
            if ($errX -lt $width) { Write-At $errX $Y (Format-Cell $err ($width - $errX)) $theme.Err }
        }
        $key = [Console]::ReadKey($true)
        switch ($key.Key.ToString()) {
            'Enter'     { if (-not $err) { return $buffer } }
            'Escape'    { return $null }
            'Backspace' { if ($buffer.Length -gt 0) { $buffer = $buffer.Substring(0, $buffer.Length - 1) } }
            default {
                $c = $key.KeyChar
                if ([char]::IsControl($c)) { continue }
                if ($buffer.Length -lt $MaxLen) { $buffer += $c }
            }
        }
    }
}

function Get-ProfileDetails($Summary, [int]$Width, [switch]$Compact) {
    $theme = $script:TuiTheme
    $lines = @()
    if (-not $Summary.Config) {
        $lines += [pscustomobject]@{ Text = (Format-Cell $Summary.Name $Width); Fg = (Get-StateColor $Summary.State) }
        $lines += [pscustomobject]@{ Text = (Format-Cell ('Ошибка: ' + $Summary.Problem) $Width); Fg = $theme.Err }
        return $lines
    }

    $coresValue = $Summary.Config['navigator.hardwareConcurrency']
    $cores = if ($coresValue -is [int] -and $coresValue -gt 0) { Get-CoresText $coresValue } else { '' }

    if ($Compact) {
        $l1 = $Summary.Name
        if ($Summary.OS -ne 'хост') { $l1 += ' · ' + $Summary.OS }
        if ($Summary.LangTag -ne '—') { $l1 += ' · ' + $Summary.LangTag }
        if ($Summary.TimeZone -ne '—') { $l1 += ' · ' + $Summary.TimeZone }
        $l2 = @()
        if ($Summary.Screen -ne 'хост') { $l2 += $Summary.Screen }
        if ($cores) { $l2 += $cores }
        $l2 += 'WebGL ' + $Summary.WebGlMode
        $l2 += 'ключей ' + $Summary.Keys
        $l3 = if ($Summary.Errors.Count) { '! ' + $Summary.Errors[0] }
              elseif ($Summary.Missing.Count) { 'Полнота ' + $Summary.Groups + '/8 · нет: ' + ($Summary.Missing -join ', ') }
              elseif ($Summary.WarnCount) { '! ' + $Summary.WarnCount + ' замечаний (i — подробно)' }
              else { 'ok' }
        $lines += [pscustomobject]@{ Text = (Format-Cell $l1 $Width); Fg = (Get-StateColor $Summary.State) }
        $lines += [pscustomobject]@{ Text = (Format-Cell ($l2 -join ' · ') $Width); Fg = $theme.Text }
        $lines += [pscustomobject]@{ Text = (Format-Cell $l3 $Width); Fg = $(if ($Summary.Errors.Count) { $theme.Err } elseif ($Summary.Missing.Count -or $Summary.WarnCount) { $theme.Warn } else { $theme.Ok }) }
        return $lines
    }

    $head = $Summary.Name + '  ' + $Summary.StateText
    $lines += [pscustomobject]@{ Text = (Format-Cell $head $Width); Fg = (Get-StateColor $Summary.State) }

    $osParts = @($Summary.OS)
    if ($Summary.Browser) { $osParts += $Summary.Browser }
    $lines += [pscustomobject]@{ Text = (Format-Cell ('ОС      ' + ($osParts -join ' · ')) $Width); Fg = $theme.Text }

    $langs = if ($Summary.LangList -and $Summary.LangList -ne $Summary.LangTag) { $Summary.LangList } else { $Summary.LangTag }
    $lines += [pscustomobject]@{ Text = (Format-Cell ('Язык    ' + $langs) $Width); Fg = $theme.Text }
    $lines += [pscustomobject]@{ Text = (Format-Cell ('Пояс    ' + $Summary.TimeZone) $Width); Fg = $theme.Text }

    $hardware = @()
    if ($Summary.Screen -ne 'хост') { $hardware += $Summary.Screen }
    if ($cores) { $hardware += $cores }
    $screenText = if ($hardware.Count) { $hardware -join ' · ' } else { '—' }
    $lines += [pscustomobject]@{ Text = (Format-Cell ('Экран   ' + $screenText) $Width); Fg = $theme.Text }

    $gpu = [string]$Summary.Config['webGl:renderer']
    if (-not $gpu) { $gpu = [string]$Summary.Config['webGl:vendor'] }
    if ($gpu) { $lines += [pscustomobject]@{ Text = (Format-Cell ('GPU     ' + $gpu) $Width); Fg = $theme.Text } }

    $webgl2 = if ($Summary.WebGL2 -eq 'нет') { 'выкл' } else { 'вкл' }
    $lines += [pscustomobject]@{ Text = (Format-Cell ('WebGL   ' + $Summary.WebGlMode + ' · WebGL2 ' + $webgl2) $Width); Fg = $theme.Text }

    $full = 'Полнота ' + $Summary.Groups + '/8'
    if ($Summary.Missing.Count) { $full += ' · нет: ' + ($Summary.Missing -join ', ') }
    $lines += [pscustomobject]@{ Text = (Format-Cell $full $Width); Fg = $(if ($Summary.Missing.Count) { $theme.Warn } else { $theme.Text }) }

    if ($Summary.WarnCount) {
        $lines += [pscustomobject]@{ Text = (Format-Cell ('! ' + $Summary.Warnings[0]) $Width); Fg = $theme.Warn }
    }
    return $lines
}

function Draw-ProfileMenu($Summaries, [int]$Selected, [int]$Offset, $Layout, [string]$Toast) {
    $theme = $script:TuiTheme
    $list = @($Summaries)
    $w = $Layout.Width
    $h = $Layout.Height
    $inner = $Layout.ListInner
    $visible = $Layout.VisibleRows
    $firstRow = 4
    $bottom = $firstRow + $visible

    Write-At 0 0 ' CAMOUFOX · запуск профиля' $theme.Title
    $countText = "$($list.Count) профилей"
    if (($countText.Length + 1) -lt $w) { Write-At ($w - $countText.Length) 0 $countText $theme.Muted }

    if ($Layout.Mode -eq 'wide') {
        $d = $Layout.Details
        $detailWidth = $d - 2
        $dx = $inner + 3
        Write-At 0 1 ('┌' + ('─' * $inner) + '┬' + ('─' * $d) + '┐') $theme.Border
        Write-At 0 2 ('│' + (Get-ListHeader) + '│') $theme.Border
        Write-At 0 3 ('├' + ('─' * $inner) + '│') $theme.Border

        $details = @(Get-ProfileDetails $list[$Selected] $detailWidth)
        for ($i = 0; $i -lt ($bottom - 2); $i++) {
            $y = 2 + $i
            if ($i -lt $details.Count) { Write-At $dx $y $details[$i].Text $details[$i].Fg }
            else { Write-At $dx $y (' ' * $detailWidth) $theme.Text }
            $tail = $w - 1 - ($dx + $detailWidth)
            if ($tail -gt 0) { Write-At ($dx + $detailWidth) $y (' ' * $tail) $theme.Text }
            Write-At ($w - 1) $y '│' $theme.Border
        }

        Draw-ListRows $list $Selected $Offset $visible $inner
        Write-At 0 $bottom ('└' + ('─' * $inner) + '┴' + ('─' * $d) + '┘') $theme.Border
    } else {
        Write-At 0 1 ('┌' + ('─' * $inner) + '┐') $theme.Border
        Write-At 0 2 ('│' + (Get-ListHeader) + '│') $theme.Border
        Write-At 0 3 ('├' + ('─' * $inner) + '┤') $theme.Border
        Draw-ListRows $list $Selected $Offset $visible $inner
        Write-At 0 $bottom ('└' + ('─' * $inner) + '┘') $theme.Border

        $details = @(Get-ProfileDetails $list[$Selected] $Layout.Details -Compact)
        for ($i = 0; $i -lt 3; $i++) {
            $y = $bottom + 1 + $i
            if ($i -lt $details.Count) { Write-At 0 $y (' ' + $details[$i].Text) $details[$i].Fg }
            else { Write-At 0 $y (' ' * ($w - 1)) $theme.Text }
        }
    }

    $toastY = $Layout.ToastY
    if ($toastY -lt $h) {
        if ($Toast) { Write-At 0 $toastY (Format-Cell $Toast ($w - 1)) $theme.Warn }
        else { Write-At 0 $toastY (' ' * ($w - 1)) $theme.Text }
    }
    $footerY = $Layout.FooterY
    if ($footerY -lt $h) {
        Write-At 0 $footerY ' ↑↓/jk выбор · Enter запуск · c клон · i инфо · r обновить · q выход' $theme.Muted
    }
}

function Show-ProfileMenu($Summaries) {
    $list = @($Summaries)
    if (-not $list.Count) { return $null }

    $selected = -1
    $last = Get-LastProfile
    if ($last) {
        for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].Name -eq $last) { $selected = $i; break } }
    }
    if ($selected -lt 0 -and ($list.Name -contains 'default')) {
        for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].Name -eq 'default') { $selected = $i; break } }
    }
    if ($selected -lt 0 -and $list.Count) { $selected = 0 }

    $offset = 0
    $toast = ''
    $toastDeadline = $null
    $forceClear = $false
    $lastWidth = 0
    $lastHeight = 0
    $baseFg = [Console]::ForegroundColor
    $baseBg = [Console]::BackgroundColor
    $script:TuiBaseFg = $baseFg
    $script:TuiBaseBg = $baseBg
    $origVisible = $null
    try { $origVisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }
    try {
        while ($true) {
            $size = Get-ConsoleSize
            if ($null -eq $size) { return $null }

            # Очищаем только при смене размера (или после info/клона):
            # перерисовка поверх изменившегося кадра оставляет старую рамку, а очистка каждый кадр мерцает.
            if ($forceClear -or $size.Width -ne $lastWidth -or $size.Height -ne $lastHeight) {
                try { Clear-Host } catch { return $null }
                try { [Console]::CursorVisible = $false } catch { }
                $forceClear = $false
                $lastWidth = $size.Width
                $lastHeight = $size.Height
            }

            $tooSmall = ($size.Width -lt 64 -or $size.Height -lt 18)
            if ($tooSmall) {
                Draw-TooSmall $size
            } else {
                $layout = Get-MenuLayout $size.Width $size.Height
                $visible = $layout.VisibleRows
                if ($selected -lt 0) { $selected = 0 }
                if ($selected -ge $list.Count) { $selected = $list.Count - 1 }
                if ($selected -lt $offset) { $offset = $selected }
                if ($selected -ge $offset + $visible) { $offset = $selected - $visible + 1 }
                if ($offset -lt 0) { $offset = 0 }
                Draw-ProfileMenu $list $selected $offset $layout $toast
            }

            # Ждём клавишу, замечая ресайз и авто-сброс тоста.
            $redraw = $false
            while ($true) {
                $hasKey = $false
                try { $hasKey = [Console]::KeyAvailable } catch { return $null }
                if ($hasKey) { break }
                Start-Sleep -Milliseconds 100
                $now = Get-ConsoleSize
                if ($null -eq $now) { return $null }
                if ($now.Width -ne $size.Width -or $now.Height -ne $size.Height) { $redraw = $true; break }
                if ($toast -and $null -ne $toastDeadline -and [DateTime]::Now -ge $toastDeadline) {
                    $toast = ''; $toastDeadline = $null; $redraw = $true; break
                }
            }
            if ($redraw) { continue }

            try { $key = [Console]::ReadKey($true) } catch { return $null }
            $toast = ''
            $toastDeadline = $null

            if ($tooSmall) {
                # В маленьком окне Enter не должен запускать профиль.
                if ($key.Key.ToString() -eq 'Q' -or $key.Key.ToString() -eq 'Escape') { return $null }
                continue
            }

            $layout = Get-MenuLayout $size.Width $size.Height
            $promptY = $layout.ToastY

            switch ($key.Key.ToString()) {
                'UpArrow'   { $selected = ($selected - 1 + $list.Count) % $list.Count }
                'K'         { $selected = ($selected - 1 + $list.Count) % $list.Count }
                'DownArrow' { $selected = ($selected + 1) % $list.Count }
                'J'         { $selected = ($selected + 1) % $list.Count }
                'PageUp'    { $selected = [Math]::Max(0, $selected - $visible) }
                'PageDown'  { $selected = [Math]::Min($list.Count - 1, $selected + $visible) }
                'Home'      { $selected = 0 }
                'End'       { $selected = $list.Count - 1 }
                'Enter' {
                    if ($list[$selected].State -eq 'err') { $toast = 'профиль с ошибками: ' + $list[$selected].Problem }
                    else { return $list[$selected].Name }
                }
                'I' {
                    Clear-Host
                    Show-ProfileInfo (Join-Path $ProfilesDir ($list[$selected].Name + '.json'))
                    [void][Console]::ReadKey($true)
                    $forceClear = $true
                }
                'R' {
                    $fresh = @(Get-ProfileSummaries)
                    if (-not $fresh.Count) { $toast = 'в каталоге нет профилей' }
                    else {
                        $current = $list[$selected].Name
                        $list = $fresh
                        $selected = 0
                        for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].Name -eq $current) { $selected = $i; break } }
                        $offset = 0
                        $toast = 'обновлено'
                    }
                }
                'C' {
                    $baseName = $list[$selected].Name
                    $validate = { param($v) if ($v -and !(Test-ProfileName $v)) { return "недопустимое имя: '$v'" } }
                    $name = Read-Inline 1 $promptY 40 ("Имя клона из '$baseName': ") $validate ''
                    if ($name) {
                        $force = $false
                        if (Test-Path (Join-Path $ProfilesDir ($name + '.json'))) {
                            $ans = Read-Inline 1 $promptY 40 ("профиль '$name' существует, перезаписать? [y/N] ") $null ''
                            if ($ans -match '^[yYдД]$') { $force = $true } else { $name = '' }
                        }
                        if ($name) {
                            $result = New-CloneProfile -FromName $baseName -NewName $name -OsOverride '' -Seed 0 -Force:$force
                            if ($result.Errors.Count) {
                                $toast = $result.Errors[0]
                            } else {
                                $list = @(Get-ProfileSummaries)
                                $selected = 0
                                for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].Name -eq $name) { $selected = $i; break } }
                                $offset = 0
                                $toast = "создан '$name'"
                            }
                        }
                    }
                    $forceClear = $true
                }
                'Q'      { return $null }
                'Escape' { return $null }
                default {
                    if ([char]::IsDigit($key.KeyChar)) {
                        $n = [int][string]$key.KeyChar
                        if ($n -ge 1 -and $n -le $list.Count) { $selected = $n - 1 }
                    }
                }
            }

            if ($toast -and $null -eq $toastDeadline) { $toastDeadline = [DateTime]::Now.AddSeconds(3) }
        }
    } finally {
        try { [Console]::ForegroundColor = $baseFg; [Console]::BackgroundColor = $baseBg } catch { }
        try { if ($null -ne $origVisible) { [Console]::CursorVisible = $origVisible } } catch { }
        try { Clear-Host } catch { }
    }
    return $null
}

function Show-ProfileInfo([string]$Path) {
    if (-not (Test-Path $Path)) {
        # Не Fail: сюда приходит TUI, а exit 1 убьёт весь лаунчер, а не экран.
        Write-Host "Профиль не найден: $Path" -ForegroundColor Red
        Write-Host ''
        return
    }
    $s    = Get-ProfileSummary $Path
    $file = Get-Item $Path -ErrorAction SilentlyContinue

    Write-Host ''
    Write-Host "Профиль  : $($s.Name)"
    Write-Host "Файл     : $Path"
    if ($s.BrowserProfileArgs.Count) { Write-Host ('Firefox  : ' + ($s.BrowserProfileArgs -join ' ')) }
    $changed = if ($s.Changed) { $s.Changed } else { '—' }
    $size = if ($file) { '{0:N1} КБ' -f ($file.Length / 1KB) } else { '—' }
    Write-Host ('Изменён  : {0}, {1}' -f $changed, $size)
    if (-not $s.Config) {
        Write-Host "Ошибка   : $($s.Problem)" -ForegroundColor Red
        Write-Host ''
        return
    }

    $identity = @($s.OS)
    if ($s.Browser) { $identity += $s.Browser + $(if ($s.UaFrom) { " (в файле $($s.UaFrom), подставляется версия движка)" } else { '' }) }
    if ($s.Locale)  { $identity += $s.Locale }
    Write-Host "Личность : $($identity -join ' · ')"
    $display = Get-DisplayScreen
    Write-Host ("Экран    : $($s.Screen)" + $(if ($display) { " · монитор $($display.Text -replace ' × ', 'x')" } else { '' }))
    if ($s.Switches) {
        $changed = @(foreach ($k in $IdentitySwitches.Keys) {
            if ($s.Switches[$k] -ne $IdentitySwitches[$k].Default) { '{0}: {1}' -f $IdentitySwitches[$k].Title, $(if ($s.Switches[$k]) { 'вкл' } else { 'выкл' }) }
        })
        Write-Host ('Переключ.: ' + $(if ($changed.Count) { $changed -join ' · ' } else { 'по умолчанию' }))
    }
    if ($s.Proxy -or $s.ProxyRef) {
        Write-Host ('Прокси   : ' + $s.ProxyText + $(if ($s.ProxyRef -and $s.ProxyRef.SessionId) { " · сеанс $(if ($s.Proxy) { $s.Proxy.Label } else { Get-ProxySessionLabel $s.ProxyRef.SessionId $s.ProxyRef.N })" } else { '' }))
        if ($s.ProxyRef) { Write-Host ('Привязка : ' + $(if ($s.ProxyPin) { Format-ProxyPin $s.ProxyPin } else { 'ещё нет (запомнится при первой проверке)' })) }
        if ($s.ProxyRef -and @($s.ProxyRef.Learned).Count) {
            Write-Host ('Автопривязка: ' + (@($s.ProxyRef.Learned | ForEach-Object { "$_=$($s.ProxyRef.Values[$_])" }) -join ' ') + ' (снять и взять заново: -CheckProxy -Repin)')
        }
    }
    if ($s.Mark) { Write-Host ('Метка    : ' + $IdentityMarks[$s.Mark].Title) }
    $inFolder = Get-IdentityFolder $s.Name
    if ($inFolder) { Write-Host ('Папка    : ' + $inFolder) }
    if (@($s.Tags).Count) { Write-Host ('Теги     : ' + (Format-TagList $s.Tags)) }
    if ($s.Note) { Write-Host ('Коммент. : ' + (($s.Note -split "`n") -join "`n           ")) }
    if ($s.BrowserDataDir) { Write-Host ('Прогрев  : ' + (Get-WarmupState $s).Text) }
    if ($s.Transfer) { Write-Host ('Перенос  : ' + (Format-IdentityTransfer $s.Transfer)) }
    $res = Get-IdentityResultsState $s
    Write-Host ('Результаты: ' + $res.Text) -ForegroundColor $(if ($res.Error) { 'Red' } else { 'Gray' })
    foreach ($r in $res.Reminders) { Write-Host ('  ' + (Format-ResultReminder $r)) -ForegroundColor $(if ($r.IsDue) { 'Yellow' } else { 'DarkGray' }) }
    if ($s.BrowserDataDir) {
        $li = Get-LoginsFileInfo $s.BrowserDataDir
        Write-Host ('Пароли   : ' + $(if ($li.Error) { $li.Error } elseif ($li.Count) { "$($li.Count): $($li.Hosts -join ', ') (-Passwords -Profile $($s.Name))" } else { 'не сохранены' }))
    }
    try { $tf = @(Get-IdentityTotp $s.Name) } catch { $tf = @() }
    if ($tf.Count) { Write-Host ('2FA      : ' + (@($tf | ForEach-Object { "$(Format-TotpTitle $_) (id $($_['id']))" }) -join ', ') + ' (коды: -Totp)') }

    $renderer = [string]$s.Config['webGl:renderer']
    $vendor   = [string]$s.Config['webGl:vendor']
    if ($s.Switches['realGpu']) { Write-Host "GPU      : $(if ($MachineGpu) { $MachineGpu } else { 'видеокарта машины' }) (подмена из личности не применяется)" }
    elseif ($renderer) { Write-Host "GPU      : $renderer" }
    elseif ($vendor) { Write-Host "GPU      : $vendor" }

    $hardware = @()
    if ($s.Config['navigator.hardwareConcurrency'] -is [int] -and $s.Config['navigator.hardwareConcurrency'] -gt 0) {
        $hardware += (Get-CoresText $s.Config['navigator.hardwareConcurrency'])
    }
    if ($s.Config['timezone']) { $hardware += [string]$s.Config['timezone'] }
    if ($hardware) { Write-Host "Система  : $($hardware -join ' · ')" }

    $webgl = @()
    foreach ($prefix in 'webGl', 'webGl2') {
        $extensions = @($s.Config["${prefix}:supportedExtensions"] | Where-Object { $_ }).Count
        $parameters = if ($s.Config["${prefix}:parameters"]) { $s.Config["${prefix}:parameters"].Count } else { 0 }
        $precision  = if ($s.Config["${prefix}:shaderPrecisionFormats"]) { $s.Config["${prefix}:shaderPrecisionFormats"].Count } else { 0 }
        if ($extensions -or $parameters -or $precision) {
            $label = if ($prefix -eq 'webGl') { 'WebGL1' } else { 'WebGL2' }
            $webgl += "${label}: $extensions расш. / $parameters пар. / $precision precision"
        }
    }
    $webglState = if ($s.WebGL2 -eq 'нет') { 'WebGL2 выключен (webgl.enable-webgl2=false)' } else { 'WebGL2 включён' }
    if ($webgl.Count) {
        Write-Host "WebGL    : $($webgl -join ' · '); $webglState"
    } elseif ($renderer -or $vendor) {
        Write-Host "WebGL    : только vendor/renderer, лимиты и расширения от хоста; $webglState"
    } else {
        Write-Host "WebGL    : не подменяется (значения хоста); $webglState"
    }

    $prefsText = @($s.Prefs.Keys | ForEach-Object {
        $value = $s.Prefs[$_]
        if ($value -is [bool]) { $value = if ($value) { 'true' } else { 'false' } }
        "$_=$value"
    }) -join ', '
    Write-Host "Prefs    : $prefsText"
    Write-Host "Ключи    : config $($s.Config.Count), prefs $($s.Prefs.Count)"
    $full = "$($s.Groups)/8"
    if ($s.Missing.Count) { $full += ' · нет: ' + ($s.Missing -join ', ') }
    Write-Host "Полнота  : $full"
    if ($s.MissingFields.Count) { Write-Host ('Заполнить: ' + ($s.MissingFields -join ', ')) }

    if ($s.Errors.Count) {
        Write-Host 'Проверка : ошибки' -ForegroundColor Red
        $s.Errors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    } elseif ($s.StrictOk) {
        Write-Host 'Проверка : ok' -ForegroundColor Green
    } else {
        Write-Host 'Проверка : файл читается; строгая проверка не пройдена' -ForegroundColor Yellow
    }
    $s.Warnings | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
    Write-Host ''
}

function Read-ProfileChoice($Summaries) {
    $list = @($Summaries)
    if (-not $list) { Fail "в каталоге $ProfilesDir нет профилей (*.json)" }
    if ($list.Count -eq 1) { return $list[0].Name }

    $last = Get-LastProfile
    if ($last -and ($list.Name -contains $last)) { $fallback = $last }
    elseif ($list.Name -contains 'default') { $fallback = 'default' }
    else { $fallback = $list[0].Name }

    Show-ProfileTable $list
    while ($true) {
        $answer = (Read-Host "Профиль [1-$($list.Count)], 'i N' - подробности, Enter = $fallback").Trim()
        if (-not $answer) { return $fallback }
        if ($answer -match '^[iI]\s*(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -ge 1 -and $n -le $list.Count) {
                Show-ProfileInfo (Join-Path $ProfilesDir ($list[$n - 1].Name + '.json'))
                continue
            }
        }
        if ($answer -match '^\d+$' -and [int]$answer -ge 1 -and [int]$answer -le $list.Count) {
            return $list[[int]$answer - 1].Name
        }
        if ($list.Name -contains $answer) { return $answer }
        Write-Host 'Нет такого профиля (номер, имя или i N).' -ForegroundColor Yellow
    }
}

function Select-Profile {
    $summaries = @(Get-ProfileSummaries)
    if (-not $summaries) { Fail "в каталоге $ProfilesDir нет профилей (*.json)" }
    if ($summaries.Count -eq 1) { return $summaries[0].Name }
    if (Test-TuiAvailable) { return Show-ProfileMenu $summaries }
    return Read-ProfileChoice $summaries
}

Initialize-CamoufoxEngine $Exe
if (-not $Exe) { $engineProblem = Get-EngineProblem; if ($engineProblem) { Warn $engineProblem } }

if ($Strict -and (!$Validate -or $List)) { Fail 'используйте -Strict только с -Validate' }
if ($ApplyProxy -and !$CheckProxy) { Fail 'используйте -ApplyProxy только с -CheckProxy' }
if (($Proxy -or $Country -or $Locale) -and !$New -and !$ProxyLines) { Fail '-Proxy, -Country и -Locale — только для -New' }
if ($EnglishFirst -and !$New) { Fail '-EnglishFirst — только для -New' }
# -Profile x -Folder y без других режимов — переложить личность в папку.
$noteMode = $PSBoundParameters.ContainsKey('Comment') -or $PSBoundParameters.ContainsKey('Tags')
# -Folder как цель: пароли и 2FA папки, комментарий и теги папки, перенос папки, папка туннеля.
$folderScoped = $Passwords -or $TotpExport -or ($noteMode -and -not $Profile) -or $RenameFolder -or $AddTunnel -or $Tunnels
$transferMode = $ExportIdentity -or $ImportIdentity
$folderMove = $PSBoundParameters.ContainsKey('Folder') -and $Profile -and !$New -and !$List -and !$Generate -and !$folderScoped -and !$noteMode -and !$transferMode
if ($PSBoundParameters.ContainsKey('Folder') -and !$New -and !$List -and !$Generate -and !$folderMove -and !$folderScoped -and !$ImportIdentity) { Fail '-Folder — с -New, -Generate, -List, -Passwords, -TotpExport, -ImportIdentity или с -Profile (переложить личность в папку)' }
if ($NoSecrets -and $Password) { Fail '-Password и -NoSecrets — по одному' }
if (($NoBrowserProfile -or $RemoveAfter) -and !$ExportIdentity) { Fail '-NoBrowserProfile и -RemoveAfter — только с -ExportIdentity' }
if ($NoSecrets -and !$transferMode) { Fail '-NoSecrets — только с -ExportIdentity и -ImportIdentity' }
if ($folderScoped -and $Profile -and $PSBoundParameters.ContainsKey('Folder')) { Fail '-Profile и -Folder — по одному: личность или папка' }
if (($ShowPasswords -or $Export) -and !$Passwords) { Fail '-ShowPasswords и -Export — только с -Passwords' }
if ($Account -and !$AddTotp) { Fail '-Account — только с -AddTotp' }
$loginEdit = $AddLogin -or $SetLogin -or $RemoveLogin
if (($PSBoundParameters.ContainsKey('Login') -or $RandomPassword) -and -not ($AddLogin -or $SetLogin)) { Fail '-Login и -RandomPassword — только с -AddLogin и -SetLogin' }
if ($Password -and -not ($AddLogin -or $SetLogin -or $transferMode)) { Fail '-Password — только с -AddLogin, -SetLogin, -ExportIdentity и -ImportIdentity' }
if ($Site -and !$SetLogin) { Fail '-Site — только с -SetLogin (новый адрес сайта записи)' }
if ($Password -and $RandomPassword) { Fail '-Password и -RandomPassword — по одному' }
if (($PSBoundParameters.ContainsKey('Hours')) -and !$TotpCodes) { Fail '-Hours — только с -TotpCodes' }
if ($Out -and !$TotpQr -and !$TotpCodes -and !$ExportIdentity) { Fail '-Out — только с -TotpQr, -TotpCodes и -ExportIdentity' }
if ($NewFolder -and $RemoveFolder) { Fail '-NewFolder и -RemoveFolder — по одному' }
if ($Count -and !$New -and !$ProxyLines) { Fail '-Count — только с -New (пакет) и -ProxyLines' }
if ($NoBrowserCheck -and !$New) { Fail '-NoBrowserCheck — только с -New' }

if ($Profile -and !(Test-ProfileName $Profile)) { Fail "недопустимое имя профиля: '$Profile'" }

# Порядок ниже фиксирован; при нескольких режимах выводится предупреждение, какой
# из них выполнится, вместо молчаливого выбора.
if (($NewIp -or $Repin) -and ($List -or $Presets -or $Validate -or $New -or $Generate -or $Edit -or $Info -or $ProxyAccounts -or $DryRun)) {
    Fail '-NewIp и -Repin — только с -CheckProxy или при запуске личности'
}
$modeNames = 'ExportIdentity', 'ImportIdentity', 'List', 'Presets', 'Validate', 'ProxyAccounts', 'ProxyLines', 'IpLog', 'Mark', 'AddResult', 'Results',
    'Passwords', 'AddLogin', 'SetLogin', 'RemoveLogin', 'Totp', 'AddTotp', 'RemoveTotp', 'TotpQr', 'TotpCodes', 'TotpExport',
    'Tunnels', 'AddTunnel', 'RemoveTunnel', 'RenameTunnel', 'CheckTunnel', 'TunnelStart', 'TunnelStop', 'Subscription', 'CheckProxy', 'CheckBrowser', 'New', 'Generate', 'Edit', 'Info', 'Menu'
$given = @($modeNames | Where-Object { $PSBoundParameters.ContainsKey($_) })
if ($given.Count -gt 1) {
    Warn ("указано несколько режимов (" + ($given -join ', ') + "): выполняется " + $given[0])
}

# Комментарий и теги: -Profile x — личности, -Folder "Работа/PH" — папки. Не заданный ключ
# сохраняет прежнее значение, пустая строка — снимает.
if ($noteMode) {
    try {
        if ($Profile) {
            if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личности '$Profile' нет" }
            $cur = Get-ProfileSummary (Get-IdentityPath $Profile)
            $n = if ($PSBoundParameters.ContainsKey('Comment')) { $Comment } else { $cur.Note }
            $t = if ($PSBoundParameters.ContainsKey('Tags')) { $Tags } else { @($cur.Tags) }
            $saved = Set-IdentityNote $Profile $n $t
            if (-not $saved.Saved) { Fail ('не записано: ' + ($saved.Summary.Errors -join '; ')) }
            $s = $saved.Summary
            $what = "'$Profile'"
        } elseif ($PSBoundParameters.ContainsKey('Folder')) {
            $f = Resolve-FolderName (Read-FolderIndex) (ConvertTo-FolderName $Folder)
            $cur = Get-FolderMeta $f
            $n = if ($PSBoundParameters.ContainsKey('Comment')) { $Comment } else { $cur.Note }
            $t = if ($PSBoundParameters.ContainsKey('Tags')) { $Tags } else { @($cur.Tags) }
            Set-FolderMeta $f $n $t
            $s = Get-FolderMeta $f
            $what = "папка «$f»"
        } else { Fail '-Comment и -Tags — с -Profile <имя> (личность) или -Folder <папка>' }
    } catch { Fail $_.Exception.Message }
    if ($Json) { [pscustomobject]@{ Note = $s.Note; Tags = @($s.Tags) } | ConvertTo-Json; return }
    Write-Host ("{0}: {1}{2}" -f $what, $(if ($s.Note) { "комментарий «$(Shorten (($s.Note -split "`n")[0]) 60)»" } else { 'без комментария' }), $(if (@($s.Tags).Count) { ' · ' + (Format-TagList $s.Tags) } else { ', без тегов' })) -ForegroundColor Green
    return
}

if ($RenameFolder) {
    if (-not $PSBoundParameters.ContainsKey('Folder')) { Fail 'укажите новое имя или путь: -RenameFolder "старая" -Folder "новая" (вложенная — через /)' }
    try {
        $old = Resolve-FolderName (Read-FolderIndex) (ConvertTo-FolderName $RenameFolder)
        $moved = Rename-IdentityFolder $old $Folder
    } catch { Fail $_.Exception.Message }
    Write-Host ("папка «{0}» → «{1}»{2}" -f $old, (ConvertTo-FolderName $Folder), $(if ($moved) { ", личностей: $moved" } else { '' })) -ForegroundColor Green
    return
}

if ($NewFolder -or $RemoveFolder -or $folderMove) {
    try {
        if ($NewFolder) {
            $made = New-IdentityFolder $NewFolder
            if (-not $Json) { Write-Host "папка «$made» создана (пустая)" -ForegroundColor Green }
        } elseif ($RemoveFolder) {
            $rf = Resolve-FolderName (Read-FolderIndex) (ConvertTo-FolderName $RemoveFolder)
            $moved = Remove-IdentityFolder $rf
            $parent = Get-FolderParent $rf
            if (-not $Json) { Write-Host ("папка «{0}» удалена вместе с вложенными{1}" -f $rf, $(if ($moved) { ", личностей $(if ($parent) { "в «$parent»" } else { 'в корень' }): $moved" } else { '' })) -ForegroundColor Green }
        } else {
            if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личности '$Profile' нет" }
            Set-IdentityFolder @($Profile) $Folder
            $to = ConvertTo-FolderName $Folder
            if (-not $Json) { Write-Host $(if ($to) { "'$Profile' → папка «$to»" } else { "'$Profile' — в корне, без папки" }) -ForegroundColor Green }
        }
    } catch { Fail $_.Exception.Message }
    if ($Json) { Get-FolderCounts | ConvertTo-Json -Depth 3 }
    return
}

if ($List) {
    $summaries = @(Get-ProfileSummaries)
    if (-not $summaries) { Fail "в каталоге $ProfilesDir нет профилей (*.json)" }
    $folders = Get-IdentityFolders
    if ($PSBoundParameters.ContainsKey('Folder')) {
        $want = ConvertTo-FolderName $Folder
        $summaries = @($summaries | Where-Object { $(if ($folders.Contains($_.Name)) { $folders[$_.Name] } else { '' }) -ceq $want })
        if (-not $summaries.Count -and -not $Json) { Fail $(if ($want) { "в папке «$want» личностей нет" } else { 'личностей без папки нет' }) }
    }
    if ($Json) {
        @($summaries | Select-Object Name, @{ n = 'Folder'; e = { if ($folders.Contains($_.Name)) { $folders[$_.Name] } else { '' } } }, State, StateText, LangTag, TimeZone, OS, GPU,
            Screen, WebGlMode, WebGL2, Groups, WarnCount, Missing, Problem, Readable, Complete, StrictOk) |
            ConvertTo-Json -Depth 4
        return
    }
    Show-ProfileTable $summaries
    $counts = Get-FolderCounts
    if ($counts.Count -and -not $PSBoundParameters.ContainsKey('Folder')) {
        Write-Host ('папки: ' + (@($counts.Keys | ForEach-Object { '{0} ({1})' -f $_, $counts[$_] }) -join ', ') + '  — список папки: -List -Folder "имя"') -ForegroundColor DarkGray
    }
    return
}

if ($ProxyLines) {
    if (-not $Proxy -or -not $Proxy.Trim().StartsWith('@')) { Fail 'укажите -Proxy "@имя_записи country=id ..." (учётная запись из presets\proxy-accounts.json)' }
    try {
        $ref = ConvertFrom-ProxyRefText $Proxy
        $lines = @(Get-ProxyStickyLines $ref.Account $ref.Values $(if ($Count) { $Count } else { 10 }) $LineFormat)
    } catch { Fail $_.Exception.Message }
    if ($Json) { ConvertTo-Json -InputObject $lines; return }
    $lines | ForEach-Object { Write-Output $_ }
    return
}

if ($IpLog) {
    $entries = @(Get-IpLog $Profile $TunnelName $Days 200)
    if ($Json) { ConvertTo-Json -InputObject $entries -Depth 4; return }
    if (-not $entries.Count) { Write-Host 'журнал IP: записей нет'; return }
    foreach ($e in $entries) {
        $place = (@($e.city, $e.region, $e.cc) | Where-Object { $_ } | Select-Object -Unique) -join ', '
        $line = '{0}  {1}  {2,-15}  {3}{4}  ({5})' -f $e.t, $(if ($e.ok) { '+' } else { '-' }), $(if ($e.ip) { $e.ip } else { '—' }),
            $(if ($e.ok) { $(if ($e.asn) { "AS$($e.asn) $($e.org)" } else { '' }) } else { "не подошёл: $($e.why)" }), $(if ($e.ok -and $place) { " · $place" }), (Format-IpLogSubject $e)
        Write-Host $line -ForegroundColor $(if ($e.ok) { 'Gray' } else { 'DarkGray' })
    }
    return
}

if ($PSBoundParameters.ContainsKey('Mark')) {
    if (-not $Profile) { Fail 'укажите -Profile <имя>' }
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личности '$Profile' нет" }
    $key = ([string]$Mark).Trim().ToLowerInvariant()
    try { $saved = Set-IdentityMark $Profile $key } catch { Fail $_.Exception.Message }
    if (-not $saved.Saved) { Fail ('не записано: ' + ($saved.Summary.Errors -join '; ')) }
    Write-Host $(if ($key) { "метка '$Profile': $($IdentityMarks[$key].Title)" } else { "метка '$Profile' снята" }) -ForegroundColor Green
    return
}

if ($AddResult) {
    if (-not $Profile) { Fail 'укажите -Profile <имя>' }
    if (-not $Service) { Fail 'укажите -Service <сервис>, например -Service Outlook' }
    $path = Get-IdentityPath $Profile
    if (-not (Test-Path -LiteralPath $path)) { Fail "личности '$Profile' нет" }
    try { $entry = Add-IdentityResult (Get-ProfileSummary $path) $Service $AddResult $Note } catch { Fail $_.Exception.Message }
    if ($Json) { ConvertTo-Json -InputObject $entry -Depth 5; return }
    Write-Host ("записано: {0} · {1} · {2}" -f $entry.service, $ResultOutcomes[$AddResult].Title, $Profile) -ForegroundColor Green
    Write-Host ('условия: ' + (Format-ResultContext $entry.context)) -ForegroundColor DarkGray
    return
}

if ($Results) {
    try { $all = Read-Results } catch { Fail $_.Exception.Message }
    $shown = @($all | Where-Object { (-not $Profile -or ([string]$_['identity'] -ceq $Profile -and -not $_['deleted'])) -and (-not $Service -or [string]$_['service'] -ieq $Service) })
    if ($Json) {
        [pscustomobject]@{ Entries = $shown; Stats = @(Get-ResultStats $shown) } | ConvertTo-Json -Depth 6
        return
    }
    if (-not $shown.Count) { Write-Host "записей нет ($ResultsPath)"; return }
    foreach ($e in $shown) {
        $o = $ResultOutcomes[[string]$e['outcome']]
        $color = switch ($o.Tone) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'err' { 'Red' } default { 'Gray' } }
        $who = [string]$e['identity'] + $(if ($e['deleted']) { ' (удалена)' } else { '' })
        Write-Host ('{0}  {1,-14} {2,-12} {3}' -f $e['date'], $who, $e['service'], $o.Title) -ForegroundColor $color
        if ($e['note']) { Write-Host "                  $($e['note'])" }
        $ctx = Format-ResultContext $e['context']
        if ($ctx) { Write-Host "                  $ctx" -ForegroundColor DarkGray }
    }
    Write-Host ''
    Write-Host 'Сводка (попытка — личность и сервис):' -ForegroundColor Cyan
    foreach ($st in @(Get-ResultStats $shown)) {
        Write-Host ('{0}: попыток {1}, зарегистрировано {2}, телефон {3}, капча {4}, отказ {5}, заблокировано после регистрации {6}, вход работает через 7 дней {7}' -f
            $st.Service, $st.Attempts, $st.Registered, $st.Phone, $st.Captcha, $st.Blocked, $st.Suspended, $st.Alive7)
    }
    return
}

if ($Passwords -or $TotpExport) {
    try { $names = @(Get-ScopeIdentityNames $Profile $(if ($PSBoundParameters.ContainsKey('Folder')) { $Folder } else { $null })) } catch { Fail $_.Exception.Message }
    if (-not $names.Count) { Fail $(if ($PSBoundParameters.ContainsKey('Folder')) { "в папке «$(ConvertTo-FolderName $Folder)» личностей нет" } else { "в каталоге $ProfilesDir нет личностей" }) }
    $scope = if ($Profile) { "личность $Profile" } elseif ($PSBoundParameters.ContainsKey('Folder')) { $(if (ConvertTo-FolderName $Folder) { "папка «$(ConvertTo-FolderName $Folder)»" } else { 'личности без папки' }) } else { 'все личности' }
    $totpRows = @()
    try {
        $tx = Get-TotpExportRows $names
        $totpRows = @($tx.Rows)
        foreach ($e in $tx.Errors) { Warn "2FA: $e" }
    } catch { if ($TotpExport) { Fail $_.Exception.Message } else { Warn "2FA: $($_.Exception.Message)" } }
    if ($TotpExport) {
        if (-not $totpRows.Count) { Fail "записей 2FA нет ($scope)" }
        $n = Export-TotpUris $totpRows $TotpExport
        Write-Host "экспортировано ссылок otpauth: $n ($scope) → $TotpExport" -ForegroundColor Green
        Write-Host 'Файл содержит секреты 2FA открытым текстом: после импорта в приложение удалите его.' -ForegroundColor Yellow
        return
    }
    try { $res = Get-IdentityLogins (Get-LoginTargets $names) } catch { Fail $_.Exception.Message }
    foreach ($e in $res.Errors) { Warn $e }
    if ($Export) {
        try { $n = Export-IdentityLogins $res.Rows $Export $totpRows } catch { Fail $_.Exception.Message }
        $ext = ([IO.Path]::GetExtension($Export)).ToLowerInvariant()
        $t = if ($totpRows.Count -and $ext -ne '.csv') { ", записей 2FA: $($totpRows.Count)" } else { '' }
        Write-Host "экспортировано паролей: $n$t ($scope) → $Export" -ForegroundColor Green
        Write-Host 'Файл содержит пароли открытым текстом: храните его в надёжном месте или удалите после использования.' -ForegroundColor Yellow
        return
    }
    if ($Json) {
        @($res.Rows | Select-Object Identity, Folder, Url, Username, @{ n = 'Password'; e = { if ($ShowPasswords) { $_.Password } else { $null } } },
            HttpRealm, FormAction, Guid, @{ n = 'Changed'; e = { Format-LoginTime $_.Changed } }, @{ n = 'LastUsed'; e = { Format-LoginTime $_.LastUsed } }, TimesUsed) | ConvertTo-Json -Depth 3
        return
    }
    if (-not $res.Rows.Count) { Write-Host "сохранённых паролей нет ($scope, профилей просмотрено: $($res.Checked))"; return }
    $prev = ''
    foreach ($r in $res.Rows) {
        if ($r.Identity -cne $prev) { Write-Host ''; Write-Host ($r.Identity + $(if ($r.Folder) { "  ($($r.Folder))" } else { '' })) -ForegroundColor Cyan; $prev = $r.Identity }
        $pw = if ($ShowPasswords) { $r.Password } else { '•' * [Math]::Min(10, [Math]::Max(6, $r.Password.Length)) }
        Write-Host ('  {0}  {1,-28} {2,-32} {3,-20} {4}' -f (Format-LoginId $r.Guid), $r.Host, $r.Username, $pw, (Format-LoginTime $r.Changed))
    }
    Write-Host ''
    Write-Host ("паролей: $($res.Rows.Count), личностей с паролями: $(@($res.Rows | Select-Object -ExpandProperty Identity -Unique).Count) ($scope)" + $(if (-not $ShowPasswords) { '; показать пароли: -ShowPasswords' } else { '' }) + '; изменить запись: -SetLogin <номер> -Profile <имя>') -ForegroundColor DarkGray
    return
}

if ($loginEdit) {
    if (-not $Profile) { Fail 'укажите -Profile <имя>' }
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личности '$Profile' нет" }
    # Пароль: -Password, -RandomPassword или скрытый ввод (для -AddLogin обязателен).
    $newPass = $null
    if ($RandomPassword) { $newPass = New-RandomPassword 16 }
    elseif ($Password) { $newPass = $Password }
    elseif ($AddLogin) {
        if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) { Fail 'укажите -Password <пароль> или -RandomPassword' }
        $sec = Read-Host -AsSecureString "пароль для $AddLogin"
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $newPass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    try {
        if ($AddLogin) {
            $guid = Add-IdentityLogin $Profile $AddLogin $Login $newPass
            Write-Host ("пароль сохранён: {0} · {1}{2} (номер {3})" -f $Profile, (Get-LoginHost (ConvertTo-LoginOrigin $AddLogin)), $(if ($Login) { " · $Login" } else { '' }), (Format-LoginId $guid)) -ForegroundColor Green
        } elseif ($SetLogin) {
            $row = Resolve-IdentityLogin $Profile $SetLogin
            $newUser = if ($PSBoundParameters.ContainsKey('Login')) { $Login } else { $null }
            if (-not $Site -and $null -eq $newUser -and -not $newPass) { Fail 'нечего менять: укажите -Site, -Login, -Password или -RandomPassword' }
            Set-IdentityLogin $Profile $row.Guid $(if ($Site) { $Site } else { $null }) $newUser $newPass
            Write-Host ("запись изменена: {0} · {1}{2}" -f $Profile, $row.Host, $(if ($row.Username) { " · $($row.Username)" } else { '' })) -ForegroundColor Green
        } else {
            $row = Resolve-IdentityLogin $Profile $RemoveLogin
            Remove-IdentityLogin $Profile $row.Guid
            Write-Host ("запись удалена: {0} · {1}{2}" -f $Profile, $row.Host, $(if ($row.Username) { " · $($row.Username)" } else { '' })) -ForegroundColor Green
        }
    } catch { Fail $_.Exception.Message }
    if ($RandomPassword) { Write-Host "новый пароль: $newPass" }
    return
}

if ($AddTotp) {
    if (-not $Profile) { Fail 'укажите -Profile <имя>' }
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личности '$Profile' нет" }
    try { $entry = Add-IdentityTotp $Profile $AddTotp $Service $Account } catch { Fail $_.Exception.Message }
    $now = Get-TotpNow $entry
    Write-Host ("2FA добавлена: {0} · {1} (id {2}), текущий код {3}" -f $Profile, (Format-TotpTitle $entry), $entry.id, (Format-TotpCode $now.Code)) -ForegroundColor Green
    Write-Host 'Сверьте код с приложением-аутентификатором или сайтом.' -ForegroundColor DarkGray
    return
}

if ($RemoveTotp) {
    try { $entry = Get-TotpEntry $RemoveTotp; Remove-IdentityTotp $RemoveTotp } catch { Fail $_.Exception.Message }
    Write-Host ("запись 2FA удалена: {0} · {1}" -f $entry['identity'], (Format-TotpTitle $entry)) -ForegroundColor Green
    return
}

if ($TotpQr) {
    try { $entry = Get-TotpEntry $TotpQr; $uri = Get-TotpUri $entry } catch { Fail $_.Exception.Message }
    $matrix = New-QrMatrix $uri
    if ($Out) {
        Save-QrPng $matrix $Out
        Write-Host "QR сохранён: $Out" -ForegroundColor Green
        Write-Host 'Изображение содержит секрет 2FA: после сканирования удалите файл.' -ForegroundColor Yellow
        return
    }
    Write-Host ("{0} · {1} — отсканируйте в приложении-аутентификаторе:" -f $entry['identity'], (Format-TotpTitle $entry))
    Format-QrText $matrix | ForEach-Object { Write-Host $_ }
    Write-Host 'Если телефон не распознаёт код в консоли — -Out файл.png' -ForegroundColor DarkGray
    return
}

if ($TotpCodes) {
    try { $entry = Get-TotpEntry $TotpCodes } catch { Fail $_.Exception.Message }
    $path = if ($Out) { $Out } else {
        $safe = ((Format-TotpTitle $entry) -replace '[\\/:*?"<>|]', '_')
        Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("Коды 2FA - $($entry['identity']) - $safe.html")
    }
    try { $until = New-TotpCodesFile $entry $Hours $path } catch { Fail $_.Exception.Message }
    Write-Host ("файл кодов: $path`nдействует до {0:dd.MM.yyyy HH:mm} ({1} ч); секрета в файле нет" -f $until, $Hours) -ForegroundColor Green
    return
}

if ($Totp) {
    try { $all = Read-TotpStore } catch { Fail $_.Exception.Message }
    $shown = @($all | Where-Object { -not $_['deleted'] -and (-not $Profile -or [string]$_['identity'] -ceq $Profile) -and (-not $Service -or [string]$_['site'] -ieq $Service) } |
        Sort-Object { [string]$_['identity'] }, { [string]$_['site'] })
    $items = @(foreach ($e in $shown) { $now = Get-TotpNow $e; [pscustomobject]@{ Id = $e['id']; Identity = $e['identity']; Site = $e['site']; Account = $e['account']; Code = $now.Code; Remaining = $now.Remaining; Error = $now.Error; Added = $e['added'] } })
    if ($Json) { ConvertTo-Json -InputObject $items -Depth 3; return }
    if (-not $items.Count) { Write-Host "записей 2FA нет ($TotpPath)"; return }
    foreach ($i in $items) {
        $what = $i.Site + $(if ($i.Account) { " · $($i.Account)" } else { '' })
        if ($i.Error) { Write-Host ('{0}  {1,-16} {2,-40} {3}' -f $i.Id, $i.Identity, $what, $i.Error) -ForegroundColor Red; continue }
        Write-Host ('{0}  {1,-16} {2,-40} {3}  ещё {4} с' -f $i.Id, $i.Identity, $what, (Format-TotpCode $i.Code), $i.Remaining)
    }
    return
}

if ($Presets) {
    $items = @(Get-PresetCatalog $OS)
    if (-not $items) { Fail "нет пресетов: $PresetsFile" }
    if ($Json) {
        @($items | Select-Object Id, Os, Source, Label, Excluded, Screen, Cores, Gpu, GpuName, Voices) | ConvertTo-Json -Depth 3
        return
    }
    foreach ($os in $PresetOsKeys) {
        $group = @($items | Where-Object { $_.Os -eq $os })
        if (-not $group) { continue }
        $active = @($group | Where-Object { -not $_.Excluded }).Count
        Write-Host ("{0}: {1} пресетов, участвуют в выборе {2}" -f $os, $group.Count, $active) -ForegroundColor Cyan
        foreach ($p in $group) {
            $mark = if ($p.Excluded) { '-' } else { ' ' }
            $source = if ($p.Source -eq 'own') { 'свой' } else { '' }
            $gpuText = if ($p.Gpu) { $GpuVendorNames[$p.Gpu] } else { '—' }
            $line = '{0} {1}  {2,-10} {3,3} ядер  {4,-12} {5,-4} {6}' -f $mark, $p.Id, $p.Screen, $p.Cores, $gpuText, $source, $(if ($p.Label) { $p.Label } else { $p.GpuName })
            Write-Host $line -ForegroundColor $(if ($p.Excluded) { 'DarkGray' } else { 'Gray' })
        }
    }
    Write-Host '«-» — исключён из случайного выбора; -Generate -Preset <id> берёт и исключённый.' -ForegroundColor DarkGray
    return
}

if ($Validate) {
    $paths = if ($Profile) { @(Join-Path $ProfilesDir ($Profile + '.json')) }
             else { @(Get-ProfileNames | ForEach-Object { Join-Path $ProfilesDir ($_ + '.json') }) }
    if (-not $paths) { Fail "в каталоге $ProfilesDir нет профилей" }
    if (-not $Properties) {
        Warn 'properties.json не найден (нет camoufox.exe рядом): ключи профиля не проверялись'
    }
    $failed = 0
    $validated = @()
    foreach ($path in $paths) {
        if (-not (Test-Path $path)) { Fail "профиль не найден: $path" }
        $s = Get-ProfileSummary $path
        $ok = if ($Strict) { $s.StrictOk } else { $s.Errors.Count -eq 0 }
        if (!$ok) { $failed++ }
        if ($Json) {
            $validated += [pscustomobject]@{
                Name = $s.Name; Ok = $ok; StrictOk = $s.StrictOk; Readable = $s.Readable
                Complete = $s.Complete; Groups = $s.Groups; Findings = $s.Findings; MissingFields = $s.MissingFields
                Errors = $s.Errors; Warnings = $s.Warnings; Missing = $s.Missing
            }
            continue
        }
        if ($s.Errors.Count) {
            Write-Host "FAIL $($s.Name): $($s.Errors[0])" -ForegroundColor Red
            $s.Errors | Select-Object -Skip 1 | ForEach-Object { Write-Host "     - $_" -ForegroundColor Red }
        } else {
            $label = if ($ok) { 'OK' } else { 'FAIL (Strict)' }
            $color = if ($s.StrictOk) { 'Green' } else { 'Yellow' }
            Write-Host "$label   $($s.Name) · полнота $($s.Groups)/8" -ForegroundColor $color
            if ($s.Missing.Count) {
                Write-Host ('     ' + $s.StateText + ': нет: ' + ($s.Missing -join ', ')) -ForegroundColor Yellow
                Write-Host ('     заполнить: ' + ($s.MissingFields -join ', '))
            }
        }
        $s.Warnings | ForEach-Object { Write-Host "     ! $_" -ForegroundColor Yellow }
    }
    if ($Json) {
        $validated | ConvertTo-Json -Depth 4
        if ($failed) { exit 1 }
        return
    }
    if ($failed) { exit 1 }
    return
}

if ($CheckUpdate -or $Update) {
    try {
        $st = Test-LauncherUpdate
        Write-Host ("Лаунчер: {0}, на GitHub: {1}" -f $(if ($st['current']) { $st['current'] } else { 'версия неизвестна' }), $st['latest'])
        if (-not $st['newer']) { Write-Host 'Обновлять нечего.'; return }
        if (-not $Update) { Write-Host "Вышла $($st['latest']): $($st['page'])`nПоставить: camoufox.cmd -Update"; return }
        $r = Install-LauncherUpdate -Progress { param($t) Write-Host "  $t" }
        Write-Host ("Обновлено: {0} -> {1}, заменено {2}, новых {3}" -f $r['from'], $r['to'], $r['changed'], $r['added']) -ForegroundColor Green
        if ($r['backup']) { Write-Host "Прежние файлы: $($r['backup'])" }
    } catch { Fail $_.Exception.Message }
    return
}

if ($Backup) {
    try { $r = Backup-Identities $BackupPath } catch { Fail $_.Exception.Message }
    Write-Host ('Резервная копия: {0} ({1} файлов, {2:N0} КБ). Профили браузера в него не входят.' -f $r.Path, $r.Count, ($r.Size / 1KB)) -ForegroundColor Green
    return
}

# Пароль экспорта: из -Password или с клавиатуры (ввод скрыт).
function Read-TransferPasswordCli([string]$Prompt, [switch]$Twice) {
    if ($Password) { return $Password }
    if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) { Fail 'укажите -Password <пароль> или -NoSecrets' }
    $read = {
        param($p)
        $sec = Read-Host -AsSecureString $p
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    $first = & $read $Prompt
    if ($Twice) {
        $bad = Test-TransferPassword $first
        if ($bad) { Fail $bad }
        if ((& $read 'повторите пароль') -cne $first) { Fail 'пароли не совпадают' }
    }
    return $first
}

if ($ExportIdentity) {
    if (-not $Profile) { Fail 'укажите -Profile <имя>' }
    $pass = if ($NoSecrets) { '' } else { Read-TransferPasswordCli 'пароль экспорта (для 2FA, учётной записи прокси и туннеля)' -Twice }
    try {
        $r = Export-IdentityPackage -Name $Profile -Path $Out -Password $pass -NoProfile:$NoBrowserProfile -RemoveAfter:$RemoveAfter -Progress { param($t) Write-Host "  $t" }
    } catch { Fail $_.Exception.Message }
    Write-Host ('Файл переноса: {0} ({1:N0} КБ)' -f $r.Path, ($r.Size / 1KB)) -ForegroundColor Green
    Write-Host ('  профиль браузера: {0}' -f $(if ($r.Files) { '{0} файлов, {1:N1} МБ' -f $r.Files, ($r.ProfileSize / 1MB) } else { 'нет' }))
    Write-Host ('  2FA: {0}; результатов: {1}; записей журнала IP: {2}' -f $r.Totp, $r.Results, $r.Journal)
    if ($r.Account) { Write-Host "  учётная запись прокси: $($r.Account)" }
    if ($r.Tunnel) { Write-Host "  туннель: $($r.Tunnel)" }
    $r.Notes | ForEach-Object { Write-Host "  замечание: $_" -ForegroundColor Yellow }
    if ($r.Removed) { Write-Host "Личность перемещена в удалённые: $($r.Removed)" }
    return
}

if ($ImportIdentity) {
    try { $pkg = Read-IdentityPackage $ImportIdentity } catch { Fail $_.Exception.Message }
    $m = $pkg.Manifest
    if ($DryRun) {
        Write-Host "Личность: $($pkg.Name), экспорт $($m['exported']), движок $($m['engine'])"
        Write-Host "Исходная машина: $($pkg.Machine)"
        Write-Host "Эта машина:      $(Format-TransferMachine (Get-TransferMachineInfo))"
        $c = $m['contents']
        Write-Host ('Состав: профиль браузера {0}; 2FA {1}; результатов {2}; журнал IP {3}{4}{5}' -f
            $(if ($c['profile']) { '{0} файлов, {1:N1} МБ' -f $c['profileFiles'], ([double]$c['profileSize'] / 1MB) } else { 'нет' }), $c['totp'], $c['results'], $c['journal'],
            $(if ($c['account']) { "; учётная запись прокси $($c['account'])" }), $(if ($c['tunnel']) { "; туннель $($c['tunnel'])" }))
        if ($pkg.Encrypted) { Write-Host 'Секреты зашифрованы паролем экспорта.' }
        if ($pkg.EngineNote) { Write-Host "ОШИБКА: $($pkg.EngineNote)" -ForegroundColor Red }
        $pkg.Notes | ForEach-Object { Write-Host "замечание: $_" -ForegroundColor Yellow }
        return
    }
    $pass = if ($NoSecrets -or -not $pkg.Encrypted) { '' } else { Read-TransferPasswordCli 'пароль экспорта' }
    $folderArg = if ($PSBoundParameters.ContainsKey('Folder')) { if ($Folder) { $Folder } else { '-' } } else { '' }
    try {
        $r = Import-IdentityPackage -Path $ImportIdentity -NewName $Profile -Password $pass -SkipSecrets:$NoSecrets -Folder $folderArg -Progress { param($t) Write-Host "  $t" }
    } catch { Fail $_.Exception.Message }
    Write-Host "Импортирована личность «$($r.Name)» (с $($r.From))" -ForegroundColor Green
    Write-Host ('  профиль браузера: {0}' -f $(if ($r.ProfileRestored) { "$($r.Files) файлов" } else { 'нет' }))
    Write-Host ('  2FA: {0}; результатов: {1}; записей журнала IP: {2}' -f $r.Totp, $r.Results, $r.Journal)
    if ($r.Folder) { Write-Host "  папка: $($r.Folder)" }
    if ($r.Account) { Write-Host "  учётная запись прокси: $($r.Account)" }
    if ($r.Tunnel) { Write-Host "  туннель: $($r.Tunnel)" }
    $r.Notes | ForEach-Object { Write-Host "  замечание: $_" -ForegroundColor Yellow }
    return
}

if ($ProxyAccounts) {
    $acc = Read-ProxyAccounts
    if ($Json) {
        [pscustomobject]@{
            Path = $acc.Path; Exists = $acc.Exists; Errors = @($acc.Errors); Options = $acc.Options
            Accounts = @($acc.Accounts.Values | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Server = $_.Server; Username = $_.Username; Ttl = $_.Ttl; Errors = @($_.Errors) } })
        } | ConvertTo-Json -Depth 5
        if ($acc.Errors.Count -or @($acc.Accounts.Values | Where-Object { $_.Errors.Count }).Count) { exit 1 }
        return
    }
    if (-not $acc.Exists) { Fail "нет $($acc.Path): скопируйте examples\proxy-accounts.example.json и введите логин и пароль" }
    $acc.Errors | ForEach-Object { Write-Host "ОШИБКА: $_" -ForegroundColor Red }
    foreach ($a in $acc.Accounts.Values) {
        Write-Host ("{0}: {1}" -f $a.Name, $(if ($a.Server) { $a.Server } else { '—' })) -ForegroundColor $(if ($a.Errors.Count) { 'Yellow' } else { 'Green' })
        if ($a.Provider) { Write-Host "  $($a.ProviderTitle)$(if (-not $a.Verified) { ' (синтаксис не проверен)' }) · логин $($a.Login) · $($a.Protocol)$(if ($a.Ttl) { " · сеанс $($a.Ttl) мин" })" }
        else { Write-Host "  логин: $($a.Username)$(if ($a.Ttl) { "  (ttl $($a.Ttl))" })" }
        if ($a.Note) { Write-Host "  $($a.Note)" -ForegroundColor DarkGray }
        $a.Errors | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
    }
    Write-Host ('настройки: ' + (@($acc.Options.Keys | ForEach-Object { "$_=$($acc.Options[$_])" }) -join ', ')) -ForegroundColor DarkGray
    if ($acc.Errors.Count -or @($acc.Accounts.Values | Where-Object { $_.Errors.Count }).Count) { exit 1 }
    return
}

function Write-TunnelList {
    $all = Read-Tunnels
    $all.Errors | ForEach-Object { Write-Host "ОШИБКА: $_" -ForegroundColor Red }
    if (-not $all.Tunnels.Count) { Write-Host "туннелей нет ($($all.Path)): -AddTunnel `"vless://...`"" }
    $users = Get-TunnelUsersMap
    $folders = Get-TunnelFolders $all
    foreach ($f in @(@($folders.Keys | Where-Object { $_ } | Sort-Object) + @($folders.Keys | Where-Object { -not $_ }))) {
        if ($f -or $folders.Count -gt 1) { Write-Host "[$(if ($f) { $f } else { 'без папки' })]" -ForegroundColor Cyan }
        foreach ($t in $folders[$f]) {
            $color = if ($t.Errors.Count) { 'Yellow' } elseif ($t.Missing) { 'DarkYellow' } else { 'Green' }
            Write-Host ('{0,-16} {1}:{2,-6} {3,-22} {4}:{5}  {6}' -f $t.Name, $TunnelHost, $t.Port, $t.Kind, $t.Server, $t.ServerPort, $t.Title) -ForegroundColor $color
            if ($t.Subscription) { Write-Host "  подписка $($t.Subscription)$(if ($t.Missing) { ' · в подписке больше нет, оставлен для личностей' })" -ForegroundColor DarkGray }
            if (@($users[$t.Name] | Where-Object { $_ }).Count) { Write-Host "  личности: $(@($users[$t.Name]) -join ', ')" -ForegroundColor DarkGray }
            $t.Errors | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
        }
    }
    if (@($all.RetiredPorts).Count) { Write-Host "порты удалённых туннелей (не выдаются): $(@($all.RetiredPorts) -join ', ')" -ForegroundColor DarkGray }
    foreach ($s in $all.Subscriptions.Values) { Write-Host "подписка $($s.Name): обновлена $($s.Updated)" -ForegroundColor DarkGray }
    $st = Get-TunnelCoreState
    $core = if (-not $st.Installed) { 'sing-box не установлен: install-runtime.cmd -SingBox' } elseif ($st.Running) { "работает (PID $($st.Pid), с $($st.Started))" } else { 'остановлено: запустится само при проверке или запуске личности' }
    Write-Host "ядро: $core" -ForegroundColor DarkGray
}

if ($Tunnels -or $AddTunnel -or $RemoveTunnel -or $RenameTunnel -or $CheckTunnel -or $TunnelStart -or $TunnelStop -or $Subscription) {
    try {
        if ($AddTunnel) {
            $text = if ((Test-Path -LiteralPath $AddTunnel -PathType Leaf)) { [IO.File]::ReadAllText((Resolve-Path -LiteralPath $AddTunnel).Path, [Text.Encoding]::UTF8) } else { $AddTunnel }
            $r = Add-Tunnels $text $TunnelName '' $Folder
            if ($Json) { $r | ConvertTo-Json -Depth 4; return }
            foreach ($a in $r.Added) { Write-Host ("добавлен {0}: {1}:{2} -> {3} {4} {5}" -f $a.Name, $TunnelHost, $a.Port, $a.Kind, $a.Server, $a.Title) -ForegroundColor Green }
            foreach ($s in $r.Skipped) { Write-Host "уже есть: $($s.Name)" -ForegroundColor DarkGray }
            foreach ($f in $r.Failed) { Write-Host "не добавлен $($f.Link): $($f.Error)" -ForegroundColor Red }
            if ($r.Added.Count) { Write-Host 'личности: -Proxy tunnel:имя (в окне — поле прокси)' -ForegroundColor DarkGray }
            if ($r.Failed.Count) { exit 1 }
            return
        }
        if ($RemoveTunnel) { Remove-Tunnel $RemoveTunnel; Write-Host "туннель «$RemoveTunnel» удалён; порты других туннелей не изменились" -ForegroundColor Green; return }
        # -Tunnels -TunnelName nl -Folder "Европа": папка туннеля в списке (пусто — без папки).
        if ($Tunnels -and $TunnelName -and $PSBoundParameters.ContainsKey('Folder')) {
            [void](Set-TunnelFolder @($TunnelName -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) $Folder)
            Write-Host $(if ($Folder.Trim()) { "туннель «$TunnelName» → папка «$($Folder.Trim())»" } else { "туннель «$TunnelName» — без папки" }) -ForegroundColor Green
            return
        }
        if ($RenameTunnel) {
            if (-not $TunnelName) { Fail 'укажите новое имя: -TunnelName' }
            $users = @(Rename-Tunnel $RenameTunnel $TunnelName)
            Write-Host ("туннель «{0}» переименован в «{1}»{2}" -f $RenameTunnel, $TunnelName, $(if ($users.Count) { ", личности переписаны: $($users -join ', ')" } else { '' })) -ForegroundColor Green
            return
        }
        if ($Subscription) {
            $r = Update-TunnelSubscription $Subscription $SubscriptionUrl
            if ($Json) { $r | ConvertTo-Json -Depth 4; return }
            foreach ($a in $r.Added) { Write-Host ("добавлен {0}: {1}:{2} -> {3} {4}" -f $a.Name, $TunnelHost, $a.Port, $a.Kind, $a.Title) -ForegroundColor Green }
            if ($r.Updated.Count) { Write-Host "обновлены: $($r.Updated -join ', ')" }
            if ($r.Removed.Count) { Write-Host "удалены (нет в подписке): $($r.Removed -join ', ')" }
            if ($r.Kept.Count) { Write-Host "нет в подписке, оставлены для личностей: $($r.Kept -join ', ')" -ForegroundColor Yellow }
            foreach ($f in $r.Failed) { Write-Host "не добавлен $($f.Link): $($f.Error)" -ForegroundColor Red }
            Write-Host "подписка «$Subscription»: туннелей $(@((Read-Tunnels).Tunnels.Values | Where-Object { $_.Subscription -eq $Subscription -and -not $_.Missing }).Count)" -ForegroundColor DarkGray
            return
        }
        if ($TunnelStop) { $was = Stop-TunnelCore; Write-Host $(if ($was) { 'ядро туннелей остановлено' } else { 'ядро туннелей не работало' }) -ForegroundColor Green; return }
        if ($TunnelStart) {
            $r = Start-TunnelCore -Force
            Write-Host ("ядро туннелей {0}: PID {1}, порты {2}" -f $(if ($r.Restarted) { 'перезапущено' } else { 'запущено' }), $r.State.Pid, (@($r.State.Ports) -join ', ')) -ForegroundColor Green
            return
        }
        if ($CheckTunnel) {
            $names = if ($TunnelName) { @($TunnelName) } else { @((Read-Tunnels).Tunnels.Keys) }
            if (-not $names.Count) { Fail 'туннелей нет: -AddTunnel "vless://..."' }
            $out = @(); $bad = 0
            foreach ($n in $names) {
                if (-not $Json) { Write-Host "проверка $n..." -ForegroundColor DarkGray }
                $c = Test-TunnelLive $n
                if (-not $c.Ok) { $bad++ }
                $out += $c
                if ($Json) { continue }
                if ($c.Ok) {
                    Write-Host ("{0}: {1} ({2} мс)" -f $n, $c.Text, $c.Ms) -ForegroundColor Green
                    if ($c.Info.Hosting) { Write-Host '  адрес дата-центра: для регистраций хуже домашнего (резидентного) прокси' -ForegroundColor Yellow }
                    if ($c.SeenText) { Write-Host "  $($c.SeenText)" -ForegroundColor Yellow }
                } else { Write-Host "${n}: $($c.Error)" -ForegroundColor Red }
            }
            if ($Json) { $out | ConvertTo-Json -Depth 5 }
            if ($bad) { exit 1 }
            return
        }
        if ($Json) {
            $all = Read-Tunnels
            [pscustomobject]@{
                Path = $all.Path; Errors = @($all.Errors); Core = (Get-TunnelCoreState)
                Tunnels = @($all.Tunnels.Values | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Port = $_.Port; Kind = $_.Kind; Server = $_.Server; ServerPort = $_.ServerPort; Title = $_.Title; Subscription = $_.Subscription; Folder = $_.Folder; Missing = $_.Missing; Errors = @($_.Errors) } })
                RetiredPorts = @($all.RetiredPorts)
            } | ConvertTo-Json -Depth 5
            return
        }
        Write-TunnelList
    } catch { Fail $_.Exception.Message }
    return
}

if ($CheckProxy) {
    if (-not $Profile) { Fail 'укажите -Profile <имя> (личность с прокси)' }
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личность не найдена: $(Get-IdentityPath $Profile)" }
    if (-not $Json) { Write-Host "проверка прокси '$Profile'..." -ForegroundColor DarkGray }
    $say = { param($t) if (-not $Json) { Write-Host "  $t" -ForegroundColor DarkGray } }
    try { $check = Test-IdentityProxy $Profile -NewIp:$NewIp -Repin:$Repin -Progress $say } catch { Fail $_.Exception.Message }
    if (($NewIp -or $Repin) -and -not $check.IsRef) { Warn '-NewIp и -Repin действуют только для прокси через учётную запись: здесь адрес задан явно' }
    $applied = $false
    if ($ApplyProxy -and $check.Diff.Count) {
        $saved = Set-IdentityFromProxyCheck $Profile $check
        if (-not $saved.Saved) { Fail ('не записано: ' + ($saved.Summary.Errors -join '; ')) }
        $applied = $true
    }
    if ($Json) {
        $o = [ordered]@{
            Profile = $Profile; Proxy = $check.Proxy; Ip = $check.Ip; Ms = $check.Ms
            Country = $(if ($check.Geo) { $check.Geo['country'] }); TimeZone = $(if ($check.Geo) { $check.Geo['timezone'] })
            GeoError = $check.GeoError; Diff = @($check.Diff); Applied = $applied
        }
        if ($check.IsRef) {
            $o['Label'] = $check.Label; $o['N'] = $check.N; $o['Port'] = $check.Port; $o['Asn'] = $check.Info.Asn; $o['AsnOrg'] = $check.Info.AsnOrg
            $o['City'] = $check.Info.City; $o['Hosting'] = $check.Info.Hosting; $o['Mobile'] = $check.Info.Mobile
            $o['Pin'] = $check.Pin; $o['PinCreated'] = $check.PinCreated; $o['Warnings'] = @($check.Warnings); $o['Attempts'] = @($check.Attempts)
            $o['Region'] = $check.Info.Region; $o['Filter'] = $check.Filter; $o['Learned'] = $check.Learned; $o['Owners'] = @($check.Owners)
            $o['DroppedState'] = $check.DroppedState; $o['Repinned'] = $check.Repinned
        } else { $o['Warnings'] = @($check.Warnings); $o['Seen'] = @($check.Seen) }
        [pscustomobject]$o | ConvertTo-Json -Depth 4
        return
    }
    $where = if ($check.Geo) { "$($check.Geo['country']), $($check.Geo['timezone'])" } else { "страна не определена: $($check.GeoError)" }
    Write-Host ("{0}: выход {1} ({2} мс), {3}" -f $check.Proxy, $check.Ip, $check.Ms, $where) -ForegroundColor Green
    if ($check.IsRef) {
        Write-Host ("  сеанс {0} · {1}" -f $check.Label, (Format-ProxyIpInfo $check.Info))
        Write-Host ("  привязка: {0}{1}" -f $check.Pin, $(if ($check.Repinned) { ' (перепривязано)' } elseif ($check.PinCreated) { ' (запомнена сейчас)' } else { '' }))
        if ($check.Learned -and $check.Learned.Count) {
            Write-Host ("  автопривязка: в фильтр дописано {0} — теперь {1}" -f (@($check.Learned.Keys | ForEach-Object { "$_=$($check.Learned[$_])" }) -join ' '), $check.Filter)
        }
        $check.Warnings | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
        $s = Get-ProfileSummary (Get-IdentityPath $Profile)
        # Не $last: это ключ -Last скрипта (переменные без учёта регистра).
        $recent = @(Get-IdentityProxyJournal $Profile $s.ProxyRef.SessionId 5)
        if ($recent.Count) {
            Write-Host '  журнал:' -ForegroundColor DarkGray
            foreach ($e in $recent) { Write-Host ('    {0} {1} {2} {3}{4}' -f $e.t, $(if ($e.ok) { '+' } else { '-' }), $e.label, $(if ($e.ip) { $e.ip } else { '—' }), $(if ($e.why) { "  $($e.why)" } else { '' })) -ForegroundColor DarkGray }
        }
    } else { $check.Warnings | Where-Object { $_ } | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow } }
    if (-not $check.Diff.Count) {
        if ($check.Geo) { Write-Host 'личность сходится с прокси' } else { Write-Host 'WebRTC-адрес сходится; пояс и координаты не проверены (нет страны)' -ForegroundColor Yellow }
        return
    }
    $check.Diff | ForEach-Object { Write-Host "  не сходится: $_" -ForegroundColor Yellow }
    if ($applied) { Write-Host 'применено к личности (пояс, координаты, WebRTC; язык не изменяется)' -ForegroundColor Green }
    else { Write-Host 'применить к личности: добавьте -ApplyProxy' }
    return
}

if ($CheckBrowser) {
    if (-not $Profile) { Fail 'укажите -Profile <имя> (личность с прокси)' }
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Profile))) { Fail "личность не найдена: $(Get-IdentityPath $Profile)" }
    $say = { param($t) if ($Json) { [Console]::Error.WriteLine($t) } else { Write-Host "  $t" -ForegroundColor DarkGray } }
    try { $bc = Invoke-IdentityBrowserCheck -Name $Profile -Progress $say } catch { Fail $_.Exception.Message }
    if ($Json) {
        [pscustomobject]@{ Profile = $Profile; Ok = [bool]$bc.Ok; Ip = $bc.Ip; ExpectedIp = $bc.ExpectedIp; Error = $bc.Error; Ms = $bc.Ms; Pages = @($bc.Pages) } | ConvertTo-Json -Depth 4
    } elseif ($bc.Ok) { Write-Host ("браузер открывает страницы через прокси{0} ({1} с)" -f $(if ($bc.Ip) { ", выход $($bc.Ip)" }), [math]::Round($bc.Ms / 1000)) -ForegroundColor Green }
    else { Write-Host "браузер НЕ открыл страницы: $($bc.Error)" -ForegroundColor Red }
    if (-not $bc.Ok) { exit 1 }
    return
}

if ($New) {
    if (-not $Profile) { Fail 'укажите -Profile <имя новой личности>' }
    if (-not $Proxy -and -not $Country) { Fail 'укажите -Proxy socks5://логин:пароль@host:port и/или -Country XX' }
    $os = if ($OS) { $OS } else { 'windows' }
    $proxyValue = if ($Proxy -and $Proxy.Trim().StartsWith('@')) {
        # Через учётную запись: проверка и метка сеанса — внутри New-GeneratedIdentity.
        $bad = Test-ProxyInputText $Proxy
        if ($bad) { Fail $bad }
        $Proxy.Trim()
    } elseif ($Proxy -and (Test-TunnelRefValue $Proxy)) {
        # Через туннель: в личность записывается имя, порт берётся при каждом запуске.
        $bad = Test-ProxyInputText $Proxy
        if ($bad) { Fail $bad }
        [ordered]@{ tunnel = (Get-TunnelRefName $Proxy) }
    } elseif ($Proxy) {
        # Как в окне: логин и пароль — отдельными полями, не в адресе.
        try { $spec = ConvertTo-ProxySpec $Proxy.Trim() } catch { Fail $_.Exception.Message }
        $p = [ordered]@{ server = '{0}://{1}:{2}' -f $spec.Scheme, $(if ($spec.Host -match ':') { "[$($spec.Host)]" } else { $spec.Host }), $spec.Port }
        if ($spec.Username) { $p['username'] = $spec.Username; $p['password'] = $spec.Password }
        $p
    } else { $null }
    if ($Count -gt 1) {
        # Пакет по учётной записи: имена Profile-1..N.
        if ($proxyValue -isnot [string]) { Fail 'пакет (-Count) — только через учётную запись: -Proxy "@имя_записи country=id"' }
        $ref = ConvertFrom-ProxyRefText $proxyValue
        $say = { param($t) if ($Json) { [Console]::Error.WriteLine($t) } else { Write-Host "  $t" -ForegroundColor DarkGray } }
        try { $b = New-IdentityBatch -Account $ref.Account -Values $ref.Values -Count $Count -Prefix $Profile -Folder $Folder -Os $os -EnglishFirst:$EnglishFirst -SkipBrowserCheck:$NoBrowserCheck -Progress $say }
        catch { Fail $_.Exception.Message }
        if ($Json) { $b | ConvertTo-Json -Depth 5; if ($b.Failed.Count) { exit 1 }; return }
        foreach ($c in $b.Created) {
            if ($c.BrowserOk -eq $false) { Write-Host ("создана {0}, но браузер не открыл страницы: {1}" -f $c.Name, $c.BrowserError) -ForegroundColor Yellow }
            else { Write-Host ("создана {0}: {1}{2}" -f $c.Name, $c.Ip, $(if ($c.Pin) { " · $($c.Pin)" })) -ForegroundColor Green }
        }
        foreach ($f in $b.Failed) { Write-Host ("не вышло {0}: {1}" -f $f.Name, $f.Error) -ForegroundColor Red }
        $b.Warnings | ForEach-Object { Warn $_ }
        Write-Host ("итог: создано {0} из {1}{2}" -f $b.Created.Count, $Count, $(if ($b.Folder) { ", папка «$($b.Folder)»" }))
        if ($b.Failed.Count) { exit 1 }
        return
    }
    try {
        $r = New-GeneratedIdentity -Name $Profile -Os $os -Proxy $proxyValue -Country $Country -Locale $Locale `
            -DrawnScreen:$PresetScreen -EnglishFirst:$EnglishFirst -Force:$Force -SkipBrowserCheck:$NoBrowserCheck -Progress { param($t) if (-not $Json) { Write-Host "  $t" -ForegroundColor DarkGray } }
    } catch { Fail $_.Exception.Message }
    if ($r.Saved -and $Folder) { Set-IdentityFolder @($r.Name) $Folder }
    if ($Json) {
        [pscustomobject]@{ Name = $r.Name; Ok = [bool]$r.Saved; Ip = $r.Ip; Country = $r.Country; Warnings = @($r.Warnings); BrowserOk = $r.BrowserOk; BrowserError = $r.BrowserError
            Errors = @($r.Summary.Errors) } | ConvertTo-Json -Depth 4
        if (-not $r.Saved) { exit 1 }
        return
    }
    if (-not $r.Saved){ Fail ('не записано: ' + ($r.Summary.Errors -join '; ')) }
    $r.Warnings | ForEach-Object { Warn $_ }
    Write-Host ("создана личность '{0}' ({1}{2})" -f $r.Name, $os, $(if ($r.Country) { ", $($r.Country)" })) -ForegroundColor Green
    if ($r.BrowserOk -eq $false) { Warn "браузер не открыл страницы через прокси: $($r.BrowserError) (личность помечена; проверить снова: -CheckBrowser -Profile $($r.Name))" }
    Show-ProfileInfo (Get-IdentityPath $r.Name)
    return
}

if ($Generate) {
    # Списки через запятую: powershell -File (camoufox.cmd) передаёт «8,12» одной строкой.
    $split = { param($values) @($values | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $coreList = @(& $split $Cores)
    foreach ($c in $coreList) { if ($c -notmatch '^\d+$') { Fail "-Cores: нужно число ядер, а не '$c'" } }
    $screenList = @(& $split $Screen | ForEach-Object { $_ -replace '[×X*]', 'x' })
    foreach ($s in $screenList) { if ($s -notmatch '^\d+x\d+$') { Fail "-Screen: нужно ШxВ, например 1920x1080, а не '$s'" } }
    $gpuList = @(& $split $Gpu | ForEach-Object { $_.ToLowerInvariant() })
    foreach ($g in $gpuList) { if (-not $GpuVendorNames.Contains($g)) { Fail ("-Gpu: '$g' — нужно одно из: " + (@($GpuVendorNames.Keys) -join ', ')) } }
    $filter = @{ Cores = @($coreList | ForEach-Object { [int]$_ }); Screen = $screenList; Gpu = $gpuList }
    $result = New-CloneProfile -FromName $From -NewName $Profile -OsOverride $OS -Seed $Seed -Force:$Force `
        -Filter $filter -PresetId $Preset -NoGpu:$NoGpu -PresetScreen:$PresetScreen
    if (-not $result.Errors.Count -and $Folder) { Set-IdentityFolder @($result.Name) $Folder }
    if ($Json) {
        [pscustomobject]@{
            Name = $result.Name; OsKey = $result.OsKey; PresetId = $result.PresetId; Ok = ($result.Errors.Count -eq 0)
            Errors = $result.Errors; Warnings = $result.Warnings
        } | ConvertTo-Json -Depth 4
        if ($result.Errors.Count) { exit 1 }
        return
    }
    if ($result.Errors.Count) { Fail ($result.Errors -join "`n") }
    $result.Warnings | ForEach-Object { Warn $_ }
    Write-Host "создан профиль '$($result.Name)' (ОС $($result.OsKey), оборудование из пресета $($result.PresetId)) $(if ($From) { "из '$From'" } else { 'без базы' })"
    Show-ProfileInfo (Join-Path $ProfilesDir ($result.Name + '.json'))
    return
}

if ($Edit) {
    if (-not $Profile) { Fail 'укажите -Profile <имя> (список: -List)' }
    $path = Join-Path $ProfilesDir ($Profile + '.json')
    if (-not (Test-Path $path)) { Fail "профиль не найден: $path" }
    & notepad.exe $path
    if (-not [Console]::IsInputRedirected) {
        [void](Read-Host 'Нажмите Enter после сохранения файла')
    }
    Show-ProfileInfo $path
    return
}

if ($Info) {
    if (-not $Profile) { Fail 'укажите -Profile <имя> (список: -List)' }
    $infoPath = Join-Path $ProfilesDir ($Profile + '.json')
    if (-not (Test-Path $infoPath)) { Fail "профиль не найден: $infoPath" }
    if ($Json) {
        $s = Get-ProfileSummary $infoPath
        $s | Select-Object Name, State, StateText, LangTag, Locale, LangList, TimeZone,
            OS, Browser, UaFrom, GPU, Screen, WebGlMode, WebGL2, Groups, Missing, WarnCount,
            Keys, Changed, Problem, Errors, Warnings, Findings, MissingFields, Readable, Complete, StrictOk | ConvertTo-Json -Depth 4
        return
    }
    Show-ProfileInfo $infoPath
    return
}

# Без TTY меню не показываем: иначе скрипт зависнет при вызове из другого скрипта.
if ($Menu) {
    if (-not (Test-TuiAvailable)) {
        Fail 'интерактивное меню недоступно: нужна консоль ConsoleHost (не менее 64x18) без перенаправления'
    }
    $all = @(Get-ProfileSummaries)
    if (-not $all) { Fail "в каталоге $ProfilesDir нет профилей (*.json)" }
    $ProfileName = Show-ProfileMenu $all
    if (-not $ProfileName) { return }
} elseif ($PSBoundParameters.ContainsKey('Profile')) {
    $ProfileName = $Profile
} elseif ($Last) {
    $ProfileName = Get-LastProfile
    if (-not $ProfileName) { Fail 'нет сохранённого профиля (profiles\.last)' }
} elseif ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
    $ProfileName = 'default'
} else {
    $ProfileName = Select-Profile
    if (-not $ProfileName) { return }
}

$path = Join-Path $ProfilesDir ($ProfileName + '.json')
if (-not (Test-Path $path)) {
    Fail ("профиль '{0}' не найден: {1}`nДоступные: {2}" -f $ProfileName, $path, ((Get-ProfileNames) -join ', '))
}

if (-not $Properties) {
    Warn 'properties.json не найден: ключи профиля не проверялись'
}

$plan = Get-LaunchPlan $path
$summary = $plan.Summary
$summary.Warnings | ForEach-Object { Warn $_ }
if ($summary.Errors.Count) {
    Fail ("профиль '{0}': {1}" -f $ProfileName, ($summary.Errors -join "`n"))
}
if (($NewIp -or $Repin) -and -not $summary.ProxyRef) { Warn '-NewIp и -Repin действуют только для прокси через учётную запись (@имя_записи)' }

# Прокси через учётную запись: перед запуском — свой IP этого подключения (метка сеанса,
# ASN, привязка, журнал). -DryRun сеть не трогает и показывает логин с текущей меткой.
# Браузер личности уже открыт: -Warmup и -CheckSites передают ему адреса вкладками.
$isCheckSites = [bool]($CheckSites -or $CheckSet)
if (-not $DryRun -and ($Warmup -or $WarmupSet -or $isCheckSites) -and $summary.BrowserDataDir -and (Test-BrowserProfileInUse $summary.BrowserDataDir)) {
    if (($Warmup -or $WarmupSet) -and $isCheckSites) { Fail '-Warmup и -CheckSites вместе не используются: запустите их по очереди' }
    $sets = @(@(if ($isCheckSites) { $CheckSet } else { $WarmupSet }) | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $openPlan = Get-WarmupPlan $summary $sets -Check:$isCheckSites
    if ($openPlan.Missing.Count) { Fail ($openPlan.Errors -join "`n") }
    if (-not $openPlan.Urls.Count) { Fail 'в выбранных наборах нет адресов' }
    try { Open-IdentityUrlsInBrowser $summary $openPlan.Urls } catch { Fail $_.Exception.Message }
    if (-not $isCheckSites) { try { Add-WarmupLogEntry $summary $openPlan } catch { Warn "журнал прогрева не записан: $($_.Exception.Message)" } }
    $what = if ($isCheckSites) { 'сайты проверки' } else { 'прогрев' }
    Write-Host ("${what} в запущенном браузере '$ProfileName': $($openPlan.Titles -join ', ') · вкладок $($openPlan.Urls.Count)")
    return
}
if ($summary.ProxyRef -and -not $DryRun) {
    if ($summary.BrowserDataDir -and (Test-BrowserProfileInUse $summary.BrowserDataDir)) { Fail "браузер с личностью '$ProfileName' уже открыт" }
    if (-not $Json) { Write-Host "прокси: подбор IP для '$ProfileName' ($($summary.ProxyText))..." -ForegroundColor DarkGray }
    $say = { param($t) if ($Json) { [Console]::Error.WriteLine($t) } else { Write-Host "  $t" -ForegroundColor DarkGray } }
    try { $session = Resolve-IdentityProxySession $ProfileName -NewIp:$NewIp -Repin:$Repin -Progress $say } catch { Fail $_.Exception.Message }
    $session.Warnings | ForEach-Object { Warn $_ }
    if ($session.PinCreated) { Warn ("привязка прокси $(if ($session.Repinned) { 'перепривязана' } else { 'запомнена' }): " + (Format-ProxyPin $session.Pin)) }
    if ($session.Learned.Count) { Warn ("автопривязка: в фильтр дописано " + (@($session.Learned.Keys | ForEach-Object { "$_=$($session.Learned[$_])" }) -join ' ')) }
    $plan = Get-LaunchPlan $path $session
    $summary = $plan.Summary
    if ($summary.Errors.Count) { Fail ("профиль '{0}': {1}" -f $ProfileName, ($summary.Errors -join "`n")) }
}
$config = $plan.Config
$prefs  = $plan.Prefs
$configJson = $plan.ConfigJson
$prefsJson  = $plan.PrefsJson

if ($DryRun -and $Json) {
    [pscustomobject]@{
        Profile = $ProfileName
        BrowserProfileArgs = $summary.BrowserProfileArgs
        ConfigKeys = $config.Count
        PrefsKeys = $prefs.Count
        ConfigChars = $configJson.Length
        PrefsChars = $prefsJson.Length
        Chunks = [math]::Ceiling($configJson.Length / $ChunkSize)
        Config = $config
        Prefs = $prefs
    } | ConvertTo-Json -Depth 100
    return
}

if ($DryRun) {
    Write-Host "профиль : $ProfileName"
    if ($summary.BrowserProfileArgs.Count) { Write-Host ('Firefox : ' + ($summary.BrowserProfileArgs -join ' ')) }
    Write-Host "config  : $($config.Count) ключей, $($configJson.Length) символов"
    Write-Host "prefs   : $($prefs.Count) шт., $($prefsJson.Length) символов"
    Write-Host ("чанков  : CAMOU_CONFIG_1..{0}" -f [math]::Ceiling($configJson.Length / $ChunkSize))
    $config | ConvertTo-Json -Depth 100
    return
}

$warmupPlan = $null
$isCheckSites = [bool]($CheckSites -or $CheckSet)
if (($Warmup -or $WarmupSet) -and $isCheckSites) { Fail '-Warmup и -CheckSites вместе не используются: запустите их по очереди' }
if ($Warmup -or $WarmupSet -or $isCheckSites) {
    $sets = @(@(if ($isCheckSites) { $CheckSet } else { $WarmupSet }) | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $warmupPlan = Get-WarmupPlan $summary $sets -Check:$isCheckSites
    $what = if ($isCheckSites) { 'сайты проверки' } else { 'прогрев' }
    if ($warmupPlan.Missing.Count) { Fail ($warmupPlan.Errors -join "`n") }
    $warmupPlan.Errors | ForEach-Object { Warn $_ }
    if (-not $warmupPlan.Urls.Count) { Fail "${what}: в выбранных наборах нет адресов" }
    if (-not $isCheckSites -and -not $warmupPlan.CountryListed) {
        Warn $(if ($warmupPlan.Country) { "прогрев: сайтов страны $($warmupPlan.Country) нет в списке, используются общие" } else { 'прогрев: страна личности не определена, используются общие сайты' })
    }
    $BrowserArgs = @($BrowserArgs | Where-Object { $_ }) + $warmupPlan.Urls
}

try { $launch = Start-IdentityBrowser $plan $BrowserArgs } catch { Fail $_.Exception.Message }
$process = $launch.Process
if ($warmupPlan) {
    if (-not $warmupPlan.Check) {
        try { Add-WarmupLogEntry $summary $warmupPlan } catch { Warn "журнал прогрева не записан: $($_.Exception.Message)" }
    }
    if (-not $Json) { Write-Host ("${what}: $($warmupPlan.Titles -join ', ') · вкладок $($warmupPlan.Urls.Count)") }
}

if ($Json) {
    [pscustomobject]@{ Profile = $ProfileName; Pid = $process.Id; Exe = $launch.Exe } |
        ConvertTo-Json -Depth 2
} else {
    $details = @()
    if ($summary.OS -ne 'хост') { $details += $summary.OS }
    if ($summary.GPU -ne 'хост') { $details += $summary.GPU }
    $where = if ($details.Count) { " ($($details -join ', '))" } else { '' }
    Write-Host ("Camoufox запущен: '{0}'{1}, PID {2}" -f $ProfileName, $where, $process.Id)
    if ($plan.ProxySession) { Write-Host ("прокси: {0}, сеанс {1}" -f (Format-ProxyIpInfo $plan.ProxySession.Info), $plan.ProxySession.Label) }
}
if ($Wait) {
    if ($TimeoutSec -gt 0) {
        if (-not $process.WaitForExit($TimeoutSec * 1000)) {
            Fail "таймаут $TimeoutSec с: процесс не завершился"
        }
    } else { $process.WaitForExit() }
    exit $process.ExitCode
}
