#Requires -Version 5.1
<#
    Поля личности для правки без JSON (вкладка «Настройки» в окне): подписи,
    подсказки, редакторы, запись значения в документ личности без потери
    порядка ключей и неизвестных полей, проверки связанных полей и поиск места
    ошибки в тексте JSON. Подключается в конце camoufox-core.ps1.

    Поле — хэш-таблица:
      S  раздел документа: config, prefs, switches
      K  ключ в разделе
      T  вид: text, longtext, int, uint, number, bool, choice (строка с вариантами),
         uchoice (целое с вариантами), view (только просмотр: массивы, таблицы)
      L  подпись, H  подсказка: что это и на что влияет
      Min, Max, C (варианты), D (что значит «не задано»), Unit
      Opt  редкое поле: без значения в личности показывается только при поиске
    Значение пишется Set-IdentityDocValue: существующий ключ меняется на месте,
    новый — в конец раздела, пустое поле убирает ключ из личности.
#>

# Группы и поля в том порядке, в каком их видит человек.
$IdentityFieldGroups = @(
    [ordered]@{ Id = 'system'; Title = 'Система и браузер'; Fields = @(
        @{ S = 'config'; K = 'navigator.platform'; T = 'choice'; L = 'Платформа (ОС)'; C = @('Win32', 'MacIntel', 'Linux x86_64')
           H = 'ОС, которую видит сайт (navigator.platform). Должна сходиться с User-Agent. Не задано — как у сборки (Windows).'; D = 'как у сборки' }
        @{ S = 'config'; K = 'navigator.userAgent'; T = 'longtext'; L = 'User-Agent'
           H = 'Строка браузера для скриптов страницы. Версию Firefox при запуске лаунчер подставляет из движка сам; ОС в строке должна совпадать с платформой.'; D = 'как у сборки' }
        @{ Opt = $true; S = 'config'; K = 'headers.User-Agent'; T = 'longtext'; L = 'User-Agent в запросах'
           H = 'Заголовок, который отправляется на сервер. Должен совпадать со строкой выше; обычно не задают.'; D = 'как navigator.userAgent' }
        @{ Opt = $true; S = 'config'; K = 'navigator.oscpu'; T = 'text'; L = 'oscpu'; H = 'Версия и разрядность ОС (Windows NT 10.0; Win64; x64). Сходится с User-Agent.'; D = 'как у сборки' }
        @{ Opt = $true; S = 'config'; K = 'navigator.appVersion'; T = 'text'; L = 'appVersion'; H = 'Короткая версия браузера: 5.0 (Windows).'; D = 'как у сборки' }
        @{ S = 'config'; K = 'navigator.maxTouchPoints'; T = 'uint'; L = 'Касания (сенсор)'; Min = 0; Max = 20
           H = 'Сколько касаний поддерживает экран: 0 у обычного ПК, 5–10 у сенсорного ноутбука или планшета.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'navigator.doNotTrack'; T = 'choice'; L = 'Do Not Track'; C = @('unspecified', '0', '1')
           H = 'Заголовок «не отслеживать». У большинства людей не включён (unspecified).'; D = 'как у Firefox' }
        @{ Opt = $true; S = 'config'; K = 'navigator.globalPrivacyControl'; T = 'bool'; L = 'Global Privacy Control'; H = 'Сигнал запрета продажи данных. У большинства выключен.'; D = 'выкл' }
    ) }
    [ordered]@{ Id = 'lang'; Title = 'Язык и регион'; Fields = @(
        @{ S = 'config'; K = 'locale:all'; T = 'text'; L = 'Языки страницы'
           H = 'Языки в порядке приоритета через запятую: en-US, en. Первый — основной. С ним должны сходиться основной язык, Accept-Language и список для сайтов.'; D = 'как у машины' }
        @{ S = 'config'; K = 'navigator.language'; T = 'text'; L = 'Основной язык'; H = 'navigator.language: первый язык из списка (en-US).'; D = 'первый из списка' }
        @{ S = 'config'; K = 'locale:language'; T = 'text'; L = 'Язык (код)'; H = 'Двухбуквенный код основного языка: en, ru, id.'; D = 'из списка языков' }
        @{ S = 'config'; K = 'locale:region'; T = 'text'; L = 'Регион (код)'; H = 'Страна основного языка: US, ID, KZ. Влияет на форматы дат и чисел.'; D = 'из списка языков' }
        @{ Opt = $true; S = 'config'; K = 'locale:script'; T = 'text'; L = 'Письменность'; H = 'Код письменности: Latn, Cyrl. Обычно не задают.'; D = 'по языку' }
        @{ S = 'prefs'; K = 'intl.accept_languages'; T = 'text'; L = 'Языки для сайтов'
           H = 'intl.accept_languages: список, из которого браузер строит Accept-Language. Через запятую без пробелов, тот же порядок, что у языков страницы.'; D = 'как у Firefox' }
        @{ S = 'config'; K = 'headers.Accept-Language'; T = 'text'; L = 'Accept-Language'
           H = 'Заголовок с весами, как у Firefox: en-US,en;q=0.9 (дальше 0.8, 0.7, ... не ниже 0.1). Не задано — браузер строит его из списка выше сам.'; D = 'из языков для сайтов' }
        @{ S = 'prefs'; K = 'intl.locale.requested'; T = 'text'; L = 'Язык интерфейса'; H = 'Язык меню браузера. Может отличаться от языков страниц.'; D = 'как у сборки' }
        @{ Opt = $true; S = 'prefs'; K = 'browser.search.region'; T = 'text'; L = 'Регион поиска'; H = 'Страна для поисковых систем браузера: US, ID.'; D = 'как у Firefox' }
    ) }
    [ordered]@{ Id = 'geo'; Title = 'Часовой пояс и гео'; Fields = @(
        @{ S = 'config'; K = 'timezone'; T = 'choice'; L = 'Часовой пояс'
           C = @('Asia/Jakarta', 'Asia/Makassar', 'Asia/Manila', 'Asia/Ho_Chi_Minh', 'Asia/Bangkok', 'Asia/Kuala_Lumpur', 'Asia/Singapore', 'Asia/Almaty', 'Asia/Tashkent', 'Europe/Moscow', 'Europe/Berlin', 'Europe/London', 'America/New_York', 'America/Chicago', 'America/Los_Angeles', 'UTC')
           H = 'Пояс IANA (Asia/Jakarta). Должен соответствовать стране выхода прокси: «Проверить прокси» → «Применить к личности» задаёт его автоматически.'; D = 'как у машины' }
        @{ S = 'config'; K = 'geolocation:latitude'; T = 'number'; L = 'Широта'; Min = -90; Max = 90; H = 'Координаты, которые получит сайт при запросе геопозиции. От −90 до 90.'; D = 'не задана' }
        @{ S = 'config'; K = 'geolocation:longitude'; T = 'number'; L = 'Долгота'; Min = -180; Max = 180; H = 'От −180 до 180. Задаётся парой с широтой.'; D = 'не задана' }
        @{ S = 'config'; K = 'geolocation:accuracy'; T = 'number'; L = 'Точность, м'; Min = 0; Max = 100000; H = 'Радиус точности в метрах: у компьютера без GPS — сотни метров и больше.'; D = 'по умолчанию' }
        @{ S = 'config'; K = 'webrtc:ipv4'; T = 'text'; L = 'WebRTC IPv4'
           H = 'Адрес, который WebRTC покажет сайтам, — адрес выхода прокси. У прокси через учётную запись лаунчер подставляет его сам при каждом запуске.'; D = 'не задан' }
        @{ Opt = $true; S = 'config'; K = 'webrtc:ipv6'; T = 'text'; L = 'WebRTC IPv6'; H = 'То же для IPv6, если прокси его поддерживает.'; D = 'не задан' }
    ) }
    [ordered]@{ Id = 'screen'; Title = 'Экран и окно'; Fields = @(
        @{ S = 'config'; K = 'screen.width'; T = 'uint'; L = 'Ширина экрана'; Min = 320; Max = 16384; Unit = 'px'
           H = 'В CSS-пикселях (с учётом масштаба Windows). Должна совпадать с монитором машины, где живёт личность.'; D = 'как у машины' }
        @{ S = 'config'; K = 'screen.height'; T = 'uint'; L = 'Высота экрана'; Min = 240; Max = 16384; Unit = 'px'; H = 'Пара к ширине.'; D = 'как у машины' }
        @{ S = 'config'; K = 'screen.availWidth'; T = 'uint'; L = 'Доступно: ширина'; Min = 0; Max = 16384; Unit = 'px'; H = 'Рабочая область без панели задач. Не больше ширины экрана.'; D = 'как у машины' }
        @{ S = 'config'; K = 'screen.availHeight'; T = 'uint'; L = 'Доступно: высота'; Min = 0; Max = 16384; Unit = 'px'; H = 'Обычно высота экрана минус панель задач (40–48 px).'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'screen.availTop'; T = 'uint'; L = 'Доступно: отступ сверху'; Min = 0; Max = 16384; Unit = 'px'; H = 'Где начинается рабочая область (панель задач сверху).'; D = '0' }
        @{ Opt = $true; S = 'config'; K = 'screen.availLeft'; T = 'uint'; L = 'Доступно: отступ слева'; Min = 0; Max = 16384; Unit = 'px'; H = 'Панель задач слева.'; D = '0' }
        @{ S = 'config'; K = 'screen.colorDepth'; T = 'uchoice'; L = 'Глубина цвета'; C = @('24', '30', '32'); Unit = 'бит'; H = 'Почти у всех 24. Сходится с pixelDepth.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'screen.pixelDepth'; T = 'uchoice'; L = 'pixelDepth'; C = @('24', '30', '32'); Unit = 'бит'; H = 'Равна глубине цвета.'; D = 'как у машины' }
        @{ S = 'config'; K = 'window.outerWidth'; T = 'uint'; L = 'Окно: ширина'; Min = 0; Max = 16384; Unit = 'px'; H = 'Размер окна браузера при запуске. Не больше рабочей области.'; D = 'по экрану' }
        @{ S = 'config'; K = 'window.outerHeight'; T = 'uint'; L = 'Окно: высота'; Min = 0; Max = 16384; Unit = 'px'; H = 'Не больше доступной высоты.'; D = 'по экрану' }
        @{ Opt = $true; S = 'config'; K = 'window.innerWidth'; T = 'uint'; L = 'Страница: ширина'; Min = 0; Max = 16384; Unit = 'px'; H = 'Видимая часть страницы. Обычно не задают — считается от окна.'; D = 'от окна' }
        @{ Opt = $true; S = 'config'; K = 'window.innerHeight'; T = 'uint'; L = 'Страница: высота'; Min = 0; Max = 16384; Unit = 'px'; H = 'Обычно не задают.'; D = 'от окна' }
        @{ Opt = $true; S = 'config'; K = 'window.screenX'; T = 'int'; L = 'Окно: x'; Min = -16384; Max = 16384; Unit = 'px'; H = 'Где окно на экране.'; D = '0' }
        @{ Opt = $true; S = 'config'; K = 'window.screenY'; T = 'int'; L = 'Окно: y'; Min = -16384; Max = 16384; Unit = 'px'; H = 'Где окно на экране.'; D = '0' }
        @{ Opt = $true; S = 'config'; K = 'window.devicePixelRatio'; T = 'number'; L = 'Масштаб (DPR)'; Min = 0.5; Max = 4; H = 'Масштаб Windows: 1 = 100%, 1.25 = 125%. Обычно не задают.'; D = 'как у машины' }
    ) }
    [ordered]@{ Id = 'hardware'; Title = 'Оборудование и звук'; Fields = @(
        @{ S = 'config'; K = 'navigator.hardwareConcurrency'; T = 'uchoice'; L = 'Ядра процессора'; C = @('2', '4', '6', '8', '12', '16', '20', '24', '32'); Min = 1; Max = 256
           H = 'Сколько логических ядер видит страница. Типично 4–16; у дешёвых ноутбуков 2–4.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'cpu:arch'; T = 'choice'; L = 'Архитектура'; C = @('x86', 'arm'); H = 'Архитектура процессора для страницы.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'cpu:manufacturer'; T = 'choice'; L = 'Производитель ЦП'; C = @('intel', 'amd', 'apple'); H = 'Должен сходиться с видеокартой и ОС (Apple — только macOS).'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'AudioContext:sampleRate'; T = 'uchoice'; L = 'Частота звука'; C = @('44100', '48000'); Unit = 'Гц'; H = 'Частота звуковой карты: у Windows чаще 48000.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'AudioContext:maxChannelCount'; T = 'uchoice'; L = 'Каналы звука'; C = @('2', '6', '8'); H = '2 — стерео, 6 и 8 — объёмный звук.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'AudioContext:outputLatency'; T = 'number'; L = 'Задержка звука, с'; Min = 0; Max = 1; H = 'Задержка вывода звука в секундах. Обычно не задают.'; D = 'как у машины' }
    ) }
    [ordered]@{ Id = 'gpu'; Title = 'Видеокарта и WebGL'; Fields = @(
        @{ S = 'config'; K = 'webGl:vendor'; T = 'longtext'; L = 'Производитель (WebGL)'
           H = 'Что WebGL отвечает на вопрос «чья видеокарта». Менять только вместе с моделью и таблицами ниже — иначе лимиты не сойдутся с моделью.'; D = 'настоящая' }
        @{ S = 'config'; K = 'webGl:renderer'; T = 'longtext'; L = 'Видеокарта (WebGL)'; H = 'Модель видеокарты для страницы. Пусто — настоящая (в VM — программная).'; D = 'настоящая' }
        @{ S = 'prefs'; K = 'webgl.enable-webgl2'; T = 'bool'; L = 'WebGL2 включён'; H = 'Почти у всех включён. Выключенный WebGL2 сам по себе редкость.'; D = 'вкл' }
        @{ S = 'prefs'; K = 'webgl.force-enabled'; T = 'bool'; L = 'WebGL всегда включён'; H = 'Включать WebGL даже там, где Firefox его блокирует (старые драйверы, VM).'; D = 'вкл' }
        @{ S = 'config'; K = 'webGl:supportedExtensions'; T = 'view'; L = 'Расширения WebGL1'; H = 'Список расширений, который видит страница. Берётся генератором под модель — руками не правится.' }
        @{ S = 'config'; K = 'webGl:parameters'; T = 'view'; L = 'Лимиты WebGL1'; H = 'Таблица лимитов видеокарты (номер параметра → значение). Только просмотр.' }
        @{ S = 'config'; K = 'webGl:shaderPrecisionFormats'; T = 'view'; L = 'Точность шейдеров WebGL1'; H = 'Таблица точности. Только просмотр.' }
        @{ S = 'config'; K = 'webGl2:supportedExtensions'; T = 'view'; L = 'Расширения WebGL2'; H = 'Только просмотр.' }
        @{ S = 'config'; K = 'webGl2:parameters'; T = 'view'; L = 'Лимиты WebGL2'; H = 'Только просмотр.' }
        @{ S = 'config'; K = 'webGl2:shaderPrecisionFormats'; T = 'view'; L = 'Точность шейдеров WebGL2'; H = 'Только просмотр.' }
        @{ Opt = $true; S = 'config'; K = 'webGl:shaderPrecisionFormats:blockIfNotDefined'; T = 'bool'; L = 'Блок неописанной точности (1)'; H = 'Не отвечать на запросы точности, которых нет в таблице.'; D = 'выкл' }
        @{ Opt = $true; S = 'config'; K = 'webGl2:shaderPrecisionFormats:blockIfNotDefined'; T = 'bool'; L = 'Блок неописанной точности (2)'; H = 'То же для WebGL2.'; D = 'выкл' }
    ) }
    [ordered]@{ Id = 'media'; Title = 'Шрифты, голоса и устройства'; Fields = @(
        @{ S = 'config'; K = 'fonts'; T = 'view'; L = 'Шрифты'; H = 'Какие шрифты есть «в системе» для страницы. Набор под ОС от генератора — руками не правится.' }
        @{ S = 'config'; K = 'voices'; T = 'view'; L = 'Голоса речи'; H = 'Голоса синтеза речи (speechSynthesis). Только просмотр.' }
        @{ Opt = $true; S = 'config'; K = 'voices:blockIfNotDefined'; T = 'bool'; L = 'Только эти голоса'; H = 'Не показывать настоящие голоса машины, кроме перечисленных.'; D = 'выкл' }
        @{ Opt = $true; S = 'config'; K = 'mediaDevices:enabled'; T = 'bool'; L = 'Подменять устройства'; H = 'Камеры и микрофоны для страницы — из личности, а не настоящие. Переключатель «Настоящие микрофон и камера» отключает подмену без правки.'; D = 'выкл' }
        @{ Opt = $true; S = 'config'; K = 'mediaDevices:micros'; T = 'uint'; L = 'Микрофонов'; Min = 0; Max = 10; H = 'Сколько микрофонов видит страница.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'mediaDevices:webcams'; T = 'uint'; L = 'Камер'; Min = 0; Max = 10; H = 'Сколько камер видит страница.'; D = 'как у машины' }
        @{ Opt = $true; S = 'config'; K = 'mediaDevices:speakers'; T = 'uint'; L = 'Динамиков'; Min = 0; Max = 10; H = 'Сколько устройств вывода звука.'; D = 'как у машины' }
        @{ S = 'config'; K = 'mediaDevices:microphoneLabels'; T = 'view'; L = 'Названия микрофонов'; H = 'Сайт видит их после разрешения доступа. Только просмотр.' }
        @{ S = 'config'; K = 'mediaDevices:webcamLabels'; T = 'view'; L = 'Названия камер'; H = 'Только просмотр.' }
        @{ S = 'config'; K = 'mediaDevices:speakerLabels'; T = 'view'; L = 'Названия динамиков'; H = 'Только просмотр.' }
        @{ Opt = $true; S = 'config'; K = 'media:spoof_codecs'; T = 'bool'; L = 'Подмена кодеков'; H = 'Отвечать про видео- и аудиокодеки как типичный браузер этой ОС.'; D = 'выкл' }
    ) }
)

# Ключи, которые лаунчер ведёт сам (прокси, привязка, проверки): в «Служебном», только просмотр.
$IdentityServiceKeys = [ordered]@{
    proxy = 'Прокси'; proxyPin = 'Привязка прокси'; proxyCheck = 'Последняя проверка прокси'
    browserCheck = 'Проверка браузером'; generated = 'Как создана'; browserProfile = 'Профиль браузера'
    mark = 'Цветная метка'
}

# Частые параметры WebGL по номеру: для просмотра таблиц лимитов.
$WebGlParamNames = @{
    '2849' = 'LINE_WIDTH'; '2928' = 'DEPTH_RANGE'; '2978' = 'VIEWPORT'; '3379' = 'MAX_TEXTURE_SIZE'; '3386' = 'MAX_VIEWPORT_DIMS'
    '3408' = 'SUBPIXEL_BITS'; '3410' = 'RED_BITS'; '3411' = 'GREEN_BITS'; '3412' = 'BLUE_BITS'; '3413' = 'ALPHA_BITS'; '3414' = 'DEPTH_BITS'; '3415' = 'STENCIL_BITS'
    '7936' = 'VENDOR'; '7937' = 'RENDERER'; '7938' = 'VERSION'; '33901' = 'ALIASED_POINT_SIZE_RANGE'; '33902' = 'ALIASED_LINE_WIDTH_RANGE'
    '34024' = 'MAX_RENDERBUFFER_SIZE'; '34076' = 'MAX_CUBE_MAP_TEXTURE_SIZE'; '34921' = 'MAX_VERTEX_ATTRIBS'; '34930' = 'MAX_TEXTURE_IMAGE_UNITS'
    '35660' = 'MAX_VERTEX_TEXTURE_IMAGE_UNITS'; '35661' = 'MAX_COMBINED_TEXTURE_IMAGE_UNITS'; '35724' = 'SHADING_LANGUAGE_VERSION'
    '36347' = 'MAX_VERTEX_UNIFORM_VECTORS'; '36348' = 'MAX_VARYING_VECTORS'; '36349' = 'MAX_FRAGMENT_UNIFORM_VECTORS'; '34047' = 'MAX_TEXTURE_MAX_ANISOTROPY'
    '32883' = 'MAX_3D_TEXTURE_SIZE'; '35071' = 'MAX_ARRAY_TEXTURE_LAYERS'; '34852' = 'MAX_DRAW_BUFFERS'; '36063' = 'MAX_COLOR_ATTACHMENTS'; '36183' = 'MAX_SAMPLES'
    '35376' = 'MAX_UNIFORM_BLOCK_SIZE'; '35375' = 'MAX_UNIFORM_BUFFER_BINDINGS'; '37154' = 'MAX_VERTEX_OUTPUT_COMPONENTS'; '37157' = 'MAX_FRAGMENT_INPUT_COMPONENTS'
}

# Все поля каталога: id -> поле. id = «раздел|ключ» (в ключах config бывает двоеточие).
function Get-IdentityFieldIndex {
    $index = [ordered]@{}
    foreach ($g in $IdentityFieldGroups) { foreach ($f in $g.Fields) { $index["$($f.S)|$($f.K)"] = $f } }
    return $index
}

# Поле для ключа вне каталога: вид — по значению и схеме движка.
function New-IdentityGenericField([string]$Section, [string]$Key, $Value) {
    $type = if ($Section -eq 'config' -and $Properties -and $Properties[$Key]) { [string]$Properties[$Key]['type'] } else { '' }
    $kind = if ($Value -is [bool] -or $type -eq 'bool') { 'bool' }
            elseif ($Value -is [System.Collections.IDictionary] -or $Value -is [array] -or $type -in 'array', 'dict') { 'view' }
            elseif ($type -eq 'uint') { 'uint' }
            elseif ($type -eq 'int') { 'int' }
            elseif ($type -eq 'double') { 'number' }
            elseif ($Value -is [int] -or $Value -is [long]) { 'int' }
            elseif (Test-Number $Value) { 'number' }
            else { 'text' }
    $hint = if ($Section -eq 'prefs') { 'Настройка Firefox (pref): записывается в user.js профиля при каждом запуске.' }
            elseif ($type) { "Ключ Camoufox, тип по схеме: $type." }
            elseif ($Properties) { 'Такого ключа нет в схеме этого движка: Camoufox его не знает и не применит.' }
            else { 'Ключ Camoufox (схема движка не найдена — тип не сверялся).' }
    return @{ S = $Section; K = $Key; T = $kind; L = $Key; H = $hint; Generic = $true }
}

# Значение поля в документе: @{ Present; Value }.
function Get-IdentityDocValue($Doc, [string]$Section, [string]$Key) {
    $part = $Doc[$Section]
    if ($part -is [System.Collections.IDictionary] -and $part.Contains($Key)) { return @{ Present = $true; Value = $part[$Key] } }
    return @{ Present = $false; Value = $null }
}

# Задаёт (или с -Remove убирает) значение раздела. Существующий ключ меняется на
# месте, новый — в конец раздела; раздела нет — создаётся: switches перед prefs,
# prefs перед config, config в конце. Остальные ключи и их порядок не трогаются.
function Set-IdentityDocValue($Doc, [string]$Section, [string]$Key, $Value, [switch]$Remove) {
    if ($Doc -isnot [System.Collections.IDictionary]) { throw 'личность должна быть JSON-объектом' }
    $part = $Doc[$Section]
    if ($null -ne $part -and $part -isnot [System.Collections.IDictionary]) { throw "$Section должен быть объектом" }
    if ($Remove) {
        if ($part -and $part.Contains($Key)) { $part.Remove($Key) }
        return
    }
    if ($null -eq $part) {
        $part = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        $before = switch ($Section) { 'switches' { @('prefs', 'config') } 'prefs' { @('config') } default { @() } }
        $keys = @($Doc.Keys)
        $at = -1
        for ($i = 0; $i -lt $keys.Count; $i++) { if ($before -contains $keys[$i]) { $at = $i; break } }
        if ($at -ge 0 -and $Doc -is [System.Collections.Specialized.OrderedDictionary]) { $Doc.Insert($at, $Section, $part) } else { $Doc[$Section] = $part }
    }
    $part[$Key] = $Value
}

# Текст из поля редактора -> значение: @{ Value; Remove; Error }. Пусто — убрать ключ.
function ConvertFrom-IdentityFieldText($Field, [string]$Text) {
    $t = ([string]$Text).Trim()
    if ($t -eq '') { return @{ Remove = $true; Value = $null; Error = $null } }
    switch ($Field.T) {
        { $_ -in 'int', 'uint', 'uchoice' } {
            $n = 0L
            if (-not [long]::TryParse(($t -replace '\s', ''), [Globalization.NumberStyles]::AllowLeadingSign, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return @{ Error = 'нужно целое число'; Remove = $false; Value = $null } }
            if ($Field.T -ne 'int' -and $n -lt 0) { return @{ Error = 'нужно целое число не меньше 0'; Remove = $false; Value = $null } }
            if ($null -ne $Field.Min -and $n -lt $Field.Min) { return @{ Error = "не меньше $($Field.Min)"; Remove = $false; Value = $null } }
            if ($null -ne $Field.Max -and $n -gt $Field.Max) { return @{ Error = "не больше $($Field.Max)"; Remove = $false; Value = $null } }
            $v = if ($n -ge [int]::MinValue -and $n -le [int]::MaxValue) { [int]$n } else { $n }
            return @{ Value = $v; Remove = $false; Error = $null }
        }
        'number' {
            $d = 0.0
            if (-not [double]::TryParse(($t -replace ',', '.' -replace '\s', '' -replace '−', '-'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -or [double]::IsNaN($d) -or [double]::IsInfinity($d)) {
                return @{ Error = 'нужно число (дробная часть через точку)'; Remove = $false; Value = $null }
            }
            if ($null -ne $Field.Min -and $d -lt $Field.Min) { return @{ Error = "не меньше $($Field.Min)"; Remove = $false; Value = $null } }
            if ($null -ne $Field.Max -and $d -gt $Field.Max) { return @{ Error = "не больше $($Field.Max)"; Remove = $false; Value = $null } }
            # Целое остаётся целым: 5000, а не 5000.0.
            $v = if ($d -eq [math]::Floor($d) -and [math]::Abs($d) -lt 2147483647) { [int]$d } else { $d }
            return @{ Value = $v; Remove = $false; Error = $null }
        }
        'bool' {
            if ($t -in 'true', 'да', '1') { return @{ Value = $true; Remove = $false; Error = $null } }
            if ($t -in 'false', 'нет', '0') { return @{ Value = $false; Remove = $false; Error = $null } }
            return @{ Error = 'да или нет'; Remove = $false; Value = $null }
        }
        default {
            # Строку храним как ввели (без пробелов по краям), переводы строк — нет.
            if ($t -match '[\r\n]') { return @{ Error = 'в одну строку'; Remove = $false; Value = $null } }
            return @{ Value = $t; Remove = $false; Error = $null }
        }
    }
}

# Значение -> текст для редактора.
function Format-IdentityFieldText($Value) {
    if ($null -eq $Value) { return '' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [double] -or $Value -is [decimal] -or $Value -is [single]) { return ([double]$Value).ToString('R', [Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [array]) { return (ConvertTo-Json -InputObject $Value -Depth 20 -Compress) }
    return [string]$Value
}

# Одинаковы ли два значения (тип тоже: 1 и "1" — разные, 1 и 1.0 — одно).
function Test-IdentitySameValue($A, $B) {
    if ($null -eq $A -or $null -eq $B) { return ($null -eq $A -and $null -eq $B) }
    if ((Test-Number $A) -and (Test-Number $B)) { return ([double]$A -eq [double]$B) }
    if ($A -is [bool] -or $B -is [bool]) { return ($A -is [bool] -and $B -is [bool] -and $A -eq $B) }
    if ($A -is [string] -and $B -is [string]) { return ($A -ceq $B) }
    return ((ConvertTo-Json -InputObject $A -Depth 30 -Compress) -ceq (ConvertTo-Json -InputObject $B -Depth 30 -Compress))
}

# Краткое описание длинного значения для просмотра: @{ Summary; Text }.
function Get-IdentityViewText([string]$Key, $Value) {
    if ($null -eq $Value) { return @{ Summary = 'нет'; Text = '' } }
    if ($Value -is [array]) {
        $items = @($Value)
        if ($Key -eq 'voices') {
            $lines = @($items | ForEach-Object { if ($_ -is [System.Collections.IDictionary]) { "$($_['name']) · $($_['lang'])$(if ($_['isDefault']) { ' · по умолчанию' })" } else { [string]$_ } })
            return @{ Summary = "$($items.Count) голосов"; Text = ($lines -join "`n") }
        }
        $lines = @($items | ForEach-Object { if ($_ -is [System.Collections.IDictionary] -or $_ -is [array]) { ConvertTo-Json -InputObject $_ -Depth 10 -Compress } else { [string]$_ } })
        $what = if ($Key -eq 'fonts') { 'шрифтов' } elseif ($Key -like '*Extensions') { 'расширений' } else { 'шт.' }
        return @{ Summary = "$($items.Count) $what"; Text = ($lines -join "`n") }
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $lines = foreach ($k in $Value.Keys) {
            $v = $Value[$k]
            $shown = if ($v -is [System.Collections.IDictionary] -or $v -is [array]) { ConvertTo-Json -InputObject $v -Depth 10 -Compress } else { Format-IdentityFieldText $v }
            $name = if ($Key -like '*:parameters' -and $WebGlParamNames.ContainsKey([string]$k)) { "$k $($WebGlParamNames[[string]$k])" } else { [string]$k }
            "$name = $shown"
        }
        # Сводка строкой из простых значений: «ok: true · ip: … · ещё 2». Таблицы
        # чисел (лимиты WebGL и т. п.) — просто числом значений.
        $summary = "$($Value.Count) значений"
        if ($Key -notlike '*:*') {
            $parts = New-Object System.Collections.Generic.List[string]
            $len = 0
            foreach ($k in $Value.Keys) {
                $v = $Value[$k]
                if ($v -is [System.Collections.IDictionary] -or $v -is [array]) { continue }
                $p = "${k}: $(Format-IdentityFieldText $v)"
                if ($parts.Count -ge 4 -or $len + $p.Length -gt 90) { break }
                $parts.Add($p); $len += $p.Length + 3
            }
            if ($parts.Count) {
                $rest = $Value.Count - $parts.Count
                $summary = ($parts -join ' · ') + $(if ($rest -gt 0) { " · ещё $rest" })
            }
        }
        return @{ Summary = $summary; Text = (@($lines) -join "`n") }
    }
    return @{ Summary = (Format-IdentityFieldText $Value); Text = (Format-IdentityFieldText $Value) }
}

# Меняет текст личности: правки — список @{ S; K; Value; Remove }. Порядок ключей,
# неизвестные поля и всё, что не правилось, остаются как были (значения — те же,
# форматирование — как у ConvertTo-IdentityText). Итог — новый текст.
function Update-IdentityText([string]$Text, $Changes) {
    try { $doc = ConvertTo-DeepHashtable (ConvertFrom-Json $Text.TrimStart([char]0xFEFF)) }
    catch { throw 'текст личности не JSON: сначала исправьте его на вкладке JSON' }
    if ($doc -isnot [System.Collections.IDictionary]) { throw 'личность должна быть JSON-объектом' }
    # Через индексатор: $c.Remove у хэш-таблицы без такого ключа — её метод Remove (истина).
    foreach ($c in @($Changes)) { Set-IdentityDocValue $doc $c['S'] $c['K'] $c['Value'] -Remove:([bool]$c['Remove']) }
    return ConvertTo-IdentityText $doc
}

# Первый язык из списка «en-US, en» или «en-US,en;q=0.9».
function Get-FirstLanguageTag([string]$List) {
    if (-not $List) { return '' }
    return (($List -split ',')[0] -replace ';.*$', '').Trim()
}

# Согласовать языки по списку языков страницы (locale:all): основной язык, код
# языка и региона, список для сайтов и Accept-Language (если он задан). Итог —
# список правок @{ S; K; Value } (пустой, если всё сходится).
function Get-IdentityLanguageFix($Doc) {
    $all = [string](Get-IdentityDocValue $Doc 'config' 'locale:all').Value
    $tags = @(($all -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $tags.Count) { return @() }
    $changes = @()
    $want = [ordered]@{}
    $want['config|navigator.language'] = $tags[0]
    if ($tags[0] -match '^([a-zA-Z]{2,3})(?:-([A-Za-z]{4}))?(?:-([A-Za-z]{2}|\d{3}))?$') {
        $want['config|locale:language'] = $Matches[1].ToLowerInvariant()
        if ($Matches[3]) { $want['config|locale:region'] = $Matches[3].ToUpperInvariant() }
    }
    $want['prefs|intl.accept_languages'] = ($tags -join ',')
    $header = (Get-IdentityDocValue $Doc 'config' 'headers.Accept-Language')
    if ($header.Present) {
        # Веса как у Firefox: 0.9, 0.8, ... не ниже 0.1.
        $want['config|headers.Accept-Language'] = ConvertTo-FirefoxAcceptLanguage $tags
    }
    foreach ($id in $want.Keys) {
        $s, $k = $id -split '\|', 2
        $cur = Get-IdentityDocValue $Doc $s $k
        # Коды языка и региона задаются, только если они уже есть в личности.
        if (-not $cur.Present -and $k -in 'locale:language', 'locale:region') { continue }
        if (-not $cur.Present -and $k -eq 'navigator.language' -and -not (Get-IdentityDocValue $Doc 'config' 'locale:language').Present) { continue }
        if ($cur.Present -and $cur.Value -is [string] -and $cur.Value -ceq $want[$id]) { continue }
        $changes += @{ S = $s; K = $k; Value = $want[$id]; Remove = $false }
    }
    return $changes
}

# Список языков с английским на первом месте: английские теги с регионом
# (en-GB, en-IN, если генератор их дал; иначе en-US), затем en, затем остальные
# языки в прежнем порядке. Местные языки сохраняются: язык не по стране IP —
# признак VPN, а английский первым при местном вторым встречается часто.
# Список уже с английским первым не меняется.
function ConvertTo-EnglishFirstLanguages($Tags) {
    $seen = @{}
    $clean = @(@($Tags) | ForEach-Object { ([string]$_ -split ',') } | ForEach-Object { ($_ -replace ';.*$', '').Trim() } |
        Where-Object { $_ -and -not $seen.ContainsKey($_.ToLowerInvariant()) } | ForEach-Object { $seen[$_.ToLowerInvariant()] = 1; $_ })
    if (-not $clean.Count) { return @('en-US', 'en') }
    if ($clean[0] -match '^en(-|$)') { return $clean }
    $regional = @($clean | Where-Object { $_ -match '^en-' })
    if (-not $regional.Count) { $regional = @('en-US') }
    return @($regional) + @('en') + @($clean | Where-Object { $_ -notmatch '^en(-|$)' })
}

# Английский первым в личности: «Языки страницы» (locale:all) переставляются,
# по ним согласуются основной язык, коды языка и региона, языки для сайтов и
# Accept-Language (Get-IdentityLanguageFix). Письменность и язык интерфейса
# меняются, только если они заданы: camoucore выводит их из основного языка
# (en-Latn-US), иначе меню браузера останется на местном языке. Регион поиска
# (browser.search.region) не меняется: настоящий Firefox берёт его по IP, а не по языку.
# Итог — список правок @{ S; K; Value; Remove } (пустой, если менять нечего).
function Get-IdentityEnglishFirstFix($Doc) {
    $all = Get-IdentityDocValue $Doc 'config' 'locale:all'
    $source = [string]$all.Value
    if (-not $source) { $source = [string](Get-IdentityDocValue $Doc 'config' 'navigator.language').Value }
    if (-not $source) {
        $source = (@([string](Get-IdentityDocValue $Doc 'config' 'locale:language').Value, [string](Get-IdentityDocValue $Doc 'config' 'locale:region').Value) | Where-Object { $_ }) -join '-'
    }
    $tags = @(ConvertTo-EnglishFirstLanguages $source)
    $text = $tags -join ', '
    $copy = ConvertTo-DeepHashtable $Doc
    $changes = @()
    $current = @(($source -split ',') | ForEach-Object { ($_ -replace ';.*$', '').Trim() } | Where-Object { $_ }) -join ', '
    if (-not $all.Present -or $current -cne $text) {
        $changes += @{ S = 'config'; K = 'locale:all'; Value = $text; Remove = $false }
        Set-IdentityDocValue $copy 'config' 'locale:all' $text
    }
    $changes += @(Get-IdentityLanguageFix $copy)
    foreach ($c in $changes) { if ($c['K'] -ne 'locale:all') { Set-IdentityDocValue $copy $c['S'] $c['K'] $c['Value'] } }
    $first = $tags[0]
    if ($first -match '^([a-zA-Z]{2,3})(?:-([A-Za-z]{4}))?(?:-([A-Za-z]{2}|\d{3}))?$') {
        $lang = $Matches[1].ToLowerInvariant(); $region = if ($Matches[3]) { $Matches[3].ToUpperInvariant() } else { '' }
        $script = if ($Matches[2]) { (Get-Culture).TextInfo.ToTitleCase($Matches[2].ToLowerInvariant()) } else { 'Latn' }
        $scriptKey = Get-IdentityDocValue $copy 'config' 'locale:script'
        if ($scriptKey.Present -and [string]$scriptKey.Value -cne $script) { $changes += @{ S = 'config'; K = 'locale:script'; Value = $script; Remove = $false } }
        $requested = Get-IdentityDocValue $copy 'prefs' 'intl.locale.requested'
        if ($requested.Present) {
            $want = (@($lang, $(if ($scriptKey.Present) { $script }), $region) | Where-Object { $_ }) -join '-'
            if ([string]$requested.Value -cne $want) { $changes += @{ S = 'prefs'; K = 'intl.locale.requested'; Value = $want; Remove = $false } }
        }
    }
    return $changes
}

# Проверки связанных полей, которых нет в Get-ProfileSummary (или которые он не
# привязывает к полю). Итог — список @{ Ids = @('config|…'); Text; Tone = warn|err }.
function Test-IdentityFieldRelations($Doc) {
    $out = New-Object System.Collections.ArrayList
    $v = { param($s, $k) (Get-IdentityDocValue $Doc $s $k).Value }
    $add = { param($ids, $text, $tone = 'warn') [void]$out.Add(@{ Ids = @($ids); Text = $text; Tone = $tone }) }

    foreach ($axis in @(@('Width', 'ширин'), @('Height', 'высот'))) {
        $screen = & $v 'config' "screen.$($axis[0].ToLowerInvariant())"
        $avail = & $v 'config' "screen.avail$($axis[0])"
        $outer = & $v 'config' "window.outer$($axis[0])"
        if ((Test-Number $screen) -and (Test-Number $avail) -and $avail -gt $screen) {
            & $add "config|screen.avail$($axis[0])" "доступная $($axis[1])а ($avail) больше экрана ($screen)"
        }
        $limit = if (Test-Number $avail) { $avail } else { $screen }
        if ((Test-Number $outer) -and (Test-Number $limit) -and $outer -gt $limit) {
            & $add "config|window.outer$($axis[0])" "окно ($outer) больше $(if (Test-Number $avail) { 'рабочей области' } else { 'экрана' }) ($limit): так не бывает"
        }
    }
    $color = & $v 'config' 'screen.colorDepth'; $pixel = & $v 'config' 'screen.pixelDepth'
    if ((Test-Number $color) -and (Test-Number $pixel) -and $color -ne $pixel) { & $add @('config|screen.colorDepth', 'config|screen.pixelDepth') "глубина цвета $color, а pixelDepth ${pixel}: у настоящих экранов они равны" }

    $lat = Get-IdentityDocValue $Doc 'config' 'geolocation:latitude'; $lon = Get-IdentityDocValue $Doc 'config' 'geolocation:longitude'
    if ($lat.Present -ne $lon.Present) { & $add @('config|geolocation:latitude', 'config|geolocation:longitude') 'широта и долгота задаются парой' }

    $tz = & $v 'config' 'timezone'
    if ($tz -is [string] -and $tz -and $tz -notmatch '^(UTC|GMT|Etc/[A-Za-z0-9+\-]+|[A-Z][A-Za-z_]+(/[A-Za-z0-9_+\-]+)+)$') {
        & $add 'config|timezone' "«$tz» не похоже на пояс IANA (Регион/Город, например Asia/Jakarta)"
    }
    foreach ($k in 'webrtc:ipv4') {
        $ip = & $v 'config' $k
        $parsed = $null
        if ($ip -is [string] -and $ip -and -not ([Net.IPAddress]::TryParse($ip, [ref]$parsed) -and $parsed.AddressFamily -eq 'InterNetwork' -and $ip -match '^\d+\.\d+\.\d+\.\d+$')) { & $add "config|$k" "«$ip» — не адрес IPv4" 'err' }
    }
    $ip6 = & $v 'config' 'webrtc:ipv6'
    $p6 = $null
    if ($ip6 -is [string] -and $ip6 -and -not ([Net.IPAddress]::TryParse($ip6, [ref]$p6) -and $p6.AddressFamily -eq 'InterNetworkV6')) { & $add 'config|webrtc:ipv6' "«$ip6» — не адрес IPv6" 'err' }

    # Языки: основной язык и коды языка/региона — по первому из списка.
    $first = Get-FirstLanguageTag ([string](& $v 'config' 'locale:all'))
    if ($first) {
        $nav = & $v 'config' 'navigator.language'
        if ($nav -is [string] -and $nav -and $nav -ne $first) { & $add 'config|navigator.language' "основной язык $nav, а первый в списке языков — $first" }
        $lang = & $v 'config' 'locale:language'; $region = & $v 'config' 'locale:region'
        if ($lang -is [string] -and $lang -and $first -notmatch "^$([regex]::Escape($lang))(-|$)") { & $add 'config|locale:language' "код языка $lang, а первый в списке — $first" }
        if ($region -is [string] -and $region -and $first -match '-([A-Za-z]{2})$' -and $Matches[1] -ne $region) { & $add 'config|locale:region' "регион $region, а у первого языка в списке — $($Matches[1].ToUpperInvariant())" }
    }
    $accept = & $v 'prefs' 'intl.accept_languages'
    if ($accept -is [string] -and $accept -match ',\s') { & $add 'prefs|intl.accept_languages' 'в списке для сайтов пробелы после запятых: Firefox пишет без них (en-US,en)' }

    # ОС: User-Agent и платформа.
    $ua = [string](& $v 'config' 'navigator.userAgent'); $platform = [string](& $v 'config' 'navigator.platform')
    if ($ua -and $platform) {
        $uaOs = if ($ua -match 'Windows') { 'Win32' } elseif ($ua -match 'Macintosh') { 'MacIntel' } elseif ($ua -match 'Linux|X11') { 'Linux' } else { '' }
        if ($uaOs -and $platform -notlike "$uaOs*") { & $add @('config|navigator.platform', 'config|navigator.userAgent') "платформа $platform, а User-Agent — $(@{ Win32 = 'Windows'; MacIntel = 'macOS'; Linux = 'Linux' }[$uaOs])" }
    }
    $cpu = & $v 'config' 'cpu:manufacturer'
    if ($cpu -eq 'apple' -and $platform -and $platform -ne 'MacIntel') { & $add 'config|cpu:manufacturer' 'процессор Apple бывает только у macOS' }
    return $out
}

# Место ошибки в тексте JSON: @{ Line; Column; Index; Message } или $null, если
# синтаксис в порядке. Обнаруживает и повтор ключа без учёта регистра: Camoufox такие
# ключи различает, а разбор JSON в PowerShell 5.1 — нет.
function Get-JsonSyntaxError([string]$Text) {
    $tokens = [regex]::Matches($Text, '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null|[{}\[\]:,]|[ \t\r\n]+|[\s\S]')
    $stack = New-Object System.Collections.Generic.List[object]
    $expect = 'value'
    $fail = $null
    $lastKey = $null
    foreach ($m in $tokens) {
        $t = $m.Value
        $c = $t[0]
        if ($c -eq ' ' -or $c -eq "`t" -or $c -eq "`r" -or $c -eq "`n") { continue }
        $isString = $c -eq '"' -and $t.Length -ge 2
        $isScalar = $isString -or $t -in 'true', 'false', 'null' -or $t -match '^-?\d'
        $top = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
        $msg = $null
        switch ($expect) {
            'end' { $msg = 'лишний текст после конца JSON' }
            'colon' { if ($t -eq ':') { $expect = 'value' } else { $msg = "после ключа «$lastKey» нужно двоеточие" } }
            { $_ -in 'key', 'keyOrEnd' } {
                if ($t -eq '}' -and $expect -eq 'keyOrEnd') { $stack.RemoveAt($stack.Count - 1); $expect = $(if ($stack.Count) { 'commaOrEnd' } else { 'end' }) }
                elseif ($t -eq '}') { $msg = 'лишняя запятая перед }' }
                elseif ($isString) {
                    $lastKey = $t.Substring(1, $t.Length - 2)
                    if ($top.Keys.Contains($lastKey.ToLowerInvariant())) { $msg = "ключ «$lastKey» повторяется в этом объекте (без учёта регистра)" }
                    else { [void]$top.Keys.Add($lastKey.ToLowerInvariant()); $expect = 'colon' }
                }
                elseif ($c -eq '"') { $msg = 'кавычка не закрыта (или перевод строки внутри строки)' }
                else { $msg = 'нужно имя ключа в двойных кавычках' }
            }
            { $_ -in 'value', 'valueOrEnd' } {
                if ($t -eq ']' -and $expect -eq 'valueOrEnd') { $stack.RemoveAt($stack.Count - 1); $expect = $(if ($stack.Count) { 'commaOrEnd' } else { 'end' }) }
                elseif ($t -eq ']' -or $t -eq '}') { $msg = $(if ($top) { "лишняя запятая перед $t" } else { "лишняя $t" }) }
                elseif ($isScalar) { $expect = $(if ($stack.Count) { 'commaOrEnd' } else { 'end' }) }
                elseif ($t -eq '{') { $stack.Add([pscustomobject]@{ Kind = 'obj'; Keys = (New-Object System.Collections.Generic.HashSet[string]) }); $expect = 'keyOrEnd' }
                elseif ($t -eq '[') { $stack.Add([pscustomobject]@{ Kind = 'arr'; Keys = $null }); $expect = 'valueOrEnd' }
                elseif ($c -eq '"') { $msg = 'кавычка не закрыта (или перевод строки внутри строки)' }
                elseif ($c -eq "'") { $msg = 'строки — только в двойных кавычках' }
                else { $msg = "нужно значение: строка в кавычках, число, true, false, null, { или [ (а здесь «$t»)" }
            }
            'commaOrEnd' {
                if ($t -eq ',') { $expect = $(if ($top.Kind -eq 'obj') { 'key' } else { 'value' }) }
                elseif (($t -eq '}' -and $top.Kind -eq 'obj') -or ($t -eq ']' -and $top.Kind -eq 'arr')) { $stack.RemoveAt($stack.Count - 1); $expect = $(if ($stack.Count) { 'commaOrEnd' } else { 'end' }) }
                elseif ($t -eq '}' -or $t -eq ']') { $msg = "скобка $t не та: открыта $(if ($top.Kind -eq 'obj') { '{' } else { '[' })" }
                else { $msg = 'не хватает запятой перед этим местом' }
            }
        }
        if ($msg) { $fail = @{ Index = $m.Index; Message = $msg }; break }
    }
    if (-not $fail -and $expect -ne 'end') {
        $fail = @{ Index = $Text.Length; Message = $(if ($stack.Count) { 'JSON оборвался: не закрыта скобка ' + $(if ($stack[$stack.Count - 1].Kind -eq 'obj') { '{' } else { '[' }) } else { 'пустой текст' }) }
    }
    if (-not $fail) { return $null }
    $before = $Text.Substring(0, [math]::Min($fail.Index, $Text.Length))
    $line = ([regex]::Matches($before, "`n")).Count + 1
    $col = $before.Length - ($before.LastIndexOf("`n") + 1) + 1
    return @{ Line = $line; Column = $col; Index = $fail.Index; Message = $fail.Message }
}
