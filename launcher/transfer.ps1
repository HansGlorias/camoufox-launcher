#Requires -Version 5.1
<#
    Перенос личности на другой компьютер или в VM: экспорт в один файл и импорт из него.

    Файл <имя>.camoufox-identity — zip:
      manifest.json  формат, имя, дата, версии лаунчера и движка, оборудование исходной
                     машины (видеокарта, процессор, ядра, экран, Windows, VM), состав;
      identity.json  файл личности как есть;
      meta.json      папка (с комментарием и тегами папок пути), избранное;
      results.json   записи журнала результатов личности;
      journal.log    записи журнала IP личности (по имени и по метке сеанса);
      secrets.bin    по паролю экспорта: секреты 2FA, учётная запись прокси (и свой поставщик),
                     туннель. Секреты 2FA на этой машине зашифрованы DPAPI и на другой не
                     расшифровываются, поэтому при экспорте они расшифровываются и шифруются
                     паролем, а при импорте снова шифруются DPAPI новой машины.
                     Формат: base64(0x01 | iv | AES-256-CBC |
                     HMAC-SHA256), ключи — PBKDF2-SHA256 от пароля (соль и число итераций
                     в manifest.json);
      profile/…      профиль браузера (куки, хранилища сайтов, история, сохранённые пароли
                     logins.db и key4.db, сеанс) без кэшей. Только при закрытом браузере.

    Импорт: имя не должно быть занято (можно задать другое), движок здесь — не старше
    исходного (Firefox не открывает профиль более новой версии). Учётная запись прокси и
    туннель добавляются, если их здесь нет; туннель с той же ссылкой под другим именем —
    личность переходит на него. Итог — сверка оборудования: видеокарта, ядра, экран,
    Windows, VM. canvas и WebGL отрисовывает видеокарта той машины, где запущен браузер.

    Подключается точкой в конце camoufox-core.ps1.
#>

$TransferExtension = '.camoufox-identity'
$TransferFormat = 1
$TransferKind = 'camoufox-identity'
# Число итераций PBKDF2; тесты уменьшают его, чтобы не ждать.
$TransferKdfIterations = 200000
$TransferPasswordMin = 8

# Каталоги и файлы профиля браузера, которые не переносятся: кэши (браузер создаст
# заново), отчёты о сбоях, телеметрия, базы безопасного просмотра (загружаются сами),
# замки работающего браузера.
$TransferSkipDirs = @('cache2', 'startupCache', 'thumbnails', 'crashes', 'minidumps', 'saved-telemetry-pings',
    'datareporting', 'shader-cache', 'jumpListCache', 'safebrowsing', 'safebrowsing-updating', 'OfflineCache', 'storage\temporary')
$TransferSkipFiles = @('parent.lock', 'lock', '.parentlock')

# ---- оборудование машины ---------------------------------------------------

# Windows 10 и 11 сообщают одну версию NT 10.0; различаются номером сборки (11 — от 22000).
function Get-WindowsTitle([int]$Build) {
    if ($Build -ge 22000) { return 'Windows 11' }
    if ($Build -ge 10240) { return 'Windows 10' }
    return 'Windows'
}

# Что видит страница с этой машины помимо личности: видеокарта (canvas, WebGL, WebGPU при
# включённой настоящей видеокарте), ядра (navigator.hardwareConcurrency), экран, шрифты Windows.
function Get-TransferMachineInfo {
    $build = [Environment]::OSVersion.Version.Build
    $cpu = ''
    try { $cpu = ((@(Get-CimInstance Win32_Processor -ErrorAction Stop) | Select-Object -First 1).Name -replace '\s+', ' ').Trim() } catch { }
    $display = $null
    try { $display = Get-DisplayScreen } catch { }
    return [ordered]@{
        computer = $env:COMPUTERNAME
        windows = Get-WindowsTitle $build; build = $build
        vm = $VmKind; gpuPartition = [bool]$MachineVideo.GpuPartition; software = [bool]$vmGpu
        gpu = $MachineGpu; cpu = $cpu; cores = [Environment]::ProcessorCount
        screen = $(if ($display) { '{0}x{1}' -f $display.Width, $display.Height } else { '' })
    }
}

function Format-TransferMachine($M) {
    if ($M -isnot [System.Collections.IDictionary]) { return '' }
    $parts = @()
    if ($M['computer']) { $parts += [string]$M['computer'] }
    if ($M['vm']) { $parts += "VM $($M['vm'])" }
    if ($M['windows']) { $parts += "$($M['windows']) ($($M['build']))" }
    if ($M['gpu']) { $parts += [string]$M['gpu'] }
    if ($M['cores']) { $parts += "ядер $($M['cores'])" }
    if ($M['screen']) { $parts += "экран $($M['screen'] -replace 'x', ' × ')" }
    return $parts -join ' · '
}

# Расхождения оборудования исходной машины $From и этой $To: список строк для итога импорта.
function Compare-TransferMachine($From, $To) {
    $notes = @()
    if ($From -isnot [System.Collections.IDictionary] -or $To -isnot [System.Collections.IDictionary]) { return $notes }
    $fromGpu = [string]$From['gpu']; $toGpu = [string]$To['gpu']
    if ($To['software'] -and -not ($From['software'] -and $fromGpu -eq $toGpu)) {
        $notes += "здесь VM без видеокарты ($toGpu): canvas и WebGL выполняет программная отрисовка (Microsoft Basic Render Driver), а личность использовалась с $(if ($fromGpu) { $fromGpu } else { 'другой видеокартой' }). Подключите видеокарту к VM (в Hyper-V — разделение видеокарты, GPU-P) или запускайте личность на исходной машине"
    } elseif ($fromGpu -and $toGpu -and $fromGpu -ne $toGpu) {
        $notes += "видеокарта другая: была $fromGpu, здесь $toGpu. Снимки canvas и WebGL изменятся — сайт увидит ту же личность с другой видеокартой"
    }
    if ($From['cores'] -and $To['cores'] -and [int]$From['cores'] -ne [int]$To['cores']) {
        $what = if ($To['vm']) { ": задайте VM $($From['cores']) виртуальных процессоров" } else { '' }
        $notes += "ядер процессора (navigator.hardwareConcurrency) было $($From['cores']), здесь $($To['cores'])$what"
    }
    if ($From['cpu'] -and $To['cpu'] -and [string]$From['cpu'] -ne [string]$To['cpu']) {
        $notes += "процессор другой: был $($From['cpu']), здесь $($To['cpu']). Скорость вычислений и набор инструкций видны сайтам через замеры"
    }
    if ($From['screen'] -and $To['screen'] -and [string]$From['screen'] -ne [string]$To['screen']) {
        $hint = if ($To['vm']) { '. ' + (Get-VmScreenHint ([string]$To['vm'])) } else { '' }
        $notes += "монитор другой: был $($From['screen'] -replace 'x', ' × '), здесь $($To['screen'] -replace 'x', ' × '). Экран личности должен совпадать с монитором машины$hint"
    }
    if ($From['windows'] -and $To['windows'] -and [string]$From['windows'] -ne [string]$To['windows']) {
        $notes += "Windows другая: была $($From['windows']), здесь $($To['windows']). Набор системных шрифтов отличается, сайты это видят"
    }
    return $notes
}

# «импортирована 2026-12-09 18:00 с HOST (экспорт 2026-12-09 17:40, прежнее имя x)» — для сводки.
function Format-IdentityTransfer($T) {
    if ($T -isnot [System.Collections.IDictionary]) { return '' }
    $s = "импортирована $($T['imported'])"
    if ($T['from']) { $s += " с $($T['from'])" }
    $extra = @()
    if ($T['exported']) { $extra += "экспорт $($T['exported'])" }
    if ($T['name']) { $extra += "прежнее имя $($T['name'])" }
    if ($extra.Count) { $s += " ($($extra -join ', '))" }
    return $s
}

# ---- версии движка ---------------------------------------------------------

# '159.0-beta.44' -> Version 159.0, Beta 44; выпуск без beta старше любой беты той же версии.
function ConvertTo-EngineVersionKey([string]$Text) {
    if ([string]$Text -notmatch '^(\d+(?:\.\d+){1,3})(?:-beta\.(\d+))?') { return $null }
    return [pscustomobject]@{ Version = [version]$Matches[1]; Beta = $(if ($Matches[2]) { [int]$Matches[2] } else { [int]::MaxValue }) }
}

# -1: $A старше (меньше) $B, 0: равны, 1: новее; $null — не сравнить.
function Compare-EngineVersion([string]$A, [string]$B) {
    # Не $a и $b: имена переменных без учёта регистра, а параметры [string].
    $ka = ConvertTo-EngineVersionKey $A; $kb = ConvertTo-EngineVersionKey $B
    if (-not $ka -or -not $kb) { return $null }
    $c = $ka.Version.CompareTo($kb.Version)
    if ($c -ne 0) { return [math]::Sign($c) }
    return [math]::Sign($ka.Beta.CompareTo($kb.Beta))
}

# ---- пароль экспорта --------------------------------------------------------

function Test-TransferPassword([string]$Password) {
    if (-not $Password) { return 'пароль не задан' }
    if ($Password.Length -lt $TransferPasswordMin) { return "пароль — не короче $TransferPasswordMin знаков" }
    return $null
}

function Get-TransferKeys([string]$Password, [byte[]]$Salt, [int]$Iterations) {
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes ([Text.Encoding]::UTF8.GetBytes($Password)), $Salt, $Iterations, ([Security.Cryptography.HashAlgorithmName]::SHA256)
    try { $bytes = $kdf.GetBytes(64) } finally { $kdf.Dispose() }
    return [pscustomobject]@{ Enc = [byte[]]$bytes[0..31]; Mac = [byte[]]$bytes[32..63] }
}

function New-TransferRandomBytes([int]$Count) {
    $b = New-Object byte[] $Count
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    return ,$b
}

# base64(0x01 | iv | AES-256-CBC | HMAC-SHA256): в .NET Framework нет AES-GCM.
function Protect-TransferRecord([byte[]]$Data, $Keys) {
    $iv = New-TransferRandomBytes 16
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = [Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [Security.Cryptography.PaddingMode]::PKCS7
        $aes.KeySize = 256
        $aes.Key = $Keys.Enc
        $aes.IV = $iv
        $tr = $aes.CreateEncryptor()
        try { $ct = $tr.TransformFinalBlock($Data, 0, $Data.Length) } finally { $tr.Dispose() }
    } finally { $aes.Dispose() }
    $all = New-Object byte[] (1 + 16 + $ct.Length + 32)
    $all[0] = 1
    [Array]::Copy($iv, 0, $all, 1, 16)
    [Array]::Copy($ct, 0, $all, 17, $ct.Length)
    $m = New-Object Security.Cryptography.HMACSHA256 (, $Keys.Mac)
    try { $tag = $m.ComputeHash($all, 0, 17 + $ct.Length) } finally { $m.Dispose() }
    [Array]::Copy($tag, 0, $all, 17 + $ct.Length, 32)
    return [Convert]::ToBase64String($all)
}

function Unprotect-TransferRecord([string]$Text, $Keys) {
    $all = [Convert]::FromBase64String(([string]$Text).Trim())
    if ($all.Length -lt 1 + 16 + 16 + 32 -or $all[0] -ne 1) { throw 'запись другого формата' }
    $n = $all.Length - 32
    $m = New-Object Security.Cryptography.HMACSHA256 (, $Keys.Mac)
    try { $tag = $m.ComputeHash($all, 0, $n) } finally { $m.Dispose() }
    $diff = 0
    for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($tag[$i] -bxor $all[$n + $i]) }
    if ($diff) { throw 'подпись не сходится' }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = [Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [Security.Cryptography.PaddingMode]::PKCS7
        $aes.KeySize = 256
        $aes.Key = $Keys.Enc
        $aes.IV = [byte[]]$all[1..16]
        $tr = $aes.CreateDecryptor()
        try { return ,$tr.TransformFinalBlock($all, 17, $n - 17) } finally { $tr.Dispose() }
    } finally { $aes.Dispose() }
}

function Protect-TransferSecrets($Secrets, [string]$Password, [byte[]]$Salt, [int]$Iterations) {
    $json = ConvertTo-Json -InputObject $Secrets -Depth 12 -Compress
    return Protect-TransferRecord ([Text.Encoding]::UTF8.GetBytes($json)) (Get-TransferKeys $Password $Salt $Iterations)
}

function Unprotect-TransferSecrets([string]$Text, [string]$Password, [byte[]]$Salt, [int]$Iterations) {
    try { $bytes = Unprotect-TransferRecord $Text (Get-TransferKeys $Password $Salt $Iterations) }
    catch { throw 'неверный пароль экспорта или файл переноса повреждён' }
    return ConvertTo-DeepHashtable (ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($bytes)))
}

# Пароль в запросе фоновой задачи окна: шифруется DPAPI на время передачи (файл запроса
# находится на диске, пока задача выполняется).
$TransferTaskEntropy = [Text.Encoding]::UTF8.GetBytes('Camoufox.Transfer.Task.v1')
function Protect-TransferTaskPassword([string]$Password) {
    if (-not $Password) { return '' }
    return [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Password), $TransferTaskEntropy, 'CurrentUser'))
}
function Unprotect-TransferTaskPassword([string]$Protected) {
    if (-not $Protected) { return '' }
    return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Protected), $TransferTaskEntropy, 'CurrentUser'))
}

# ---- zip -------------------------------------------------------------------

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

function Add-ZipText($Zip, [string]$Entry, [string]$Text) {
    $e = $Zip.CreateEntry($Entry, [IO.Compression.CompressionLevel]::Optimal)
    $s = $e.Open()
    try { $b = (New-Object Text.UTF8Encoding($false)).GetBytes($Text); $s.Write($b, 0, $b.Length) } finally { $s.Dispose() }
}

function Read-ZipText($Zip, [string]$Entry) {
    $e = $Zip.GetEntry($Entry)
    if (-not $e) { return $null }
    $r = New-Object IO.StreamReader ($e.Open()), ([Text.Encoding]::UTF8)
    try { return $r.ReadToEnd() } finally { $r.Dispose() }
}

# Файлы профиля браузера для переноса: RelPath (через \), Path, Size.
function Get-TransferProfileFiles([string]$Dir) {
    $root = (Resolve-Path -LiteralPath $Dir).Path.TrimEnd('\')
    $out = New-Object System.Collections.ArrayList
    $walk = $null
    $walk = {
        param([string]$Path, [string]$Rel)
        foreach ($d in @([IO.Directory]::GetDirectories($Path))) {
            $r = if ($Rel) { "$Rel\$([IO.Path]::GetFileName($d))" } else { [IO.Path]::GetFileName($d) }
            if (@($TransferSkipDirs | Where-Object { $_ -ieq $r }).Count) { continue }
            # Ссылки и точки соединения не обходятся: профиль Firefox их не создаёт.
            if (([IO.File]::GetAttributes($d) -band [IO.FileAttributes]::ReparsePoint)) { continue }
            & $walk $d $r
        }
        foreach ($f in @([IO.Directory]::GetFiles($Path))) {
            $n = [IO.Path]::GetFileName($f)
            if ($TransferSkipFiles -icontains $n) { continue }
            $r = if ($Rel) { "$Rel\$n" } else { $n }
            [void]$out.Add([pscustomobject]@{ RelPath = $r; Path = $f; Size = (New-Object IO.FileInfo $f).Length })
        }
    }
    & $walk $root ''
    return @($out)
}

# ---- экспорт ---------------------------------------------------------------

function Get-DefaultTransferPath([string]$Name) {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    return Join-Path $docs ($Name + $TransferExtension)
}

# Записи журнала IP личности: по имени и по метке сеанса учётной записи (строки как есть).
function Get-TransferJournalLines([string]$Name, [string]$SessionId, [string]$Path = $ProxyJournalPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $out = @()
    foreach ($line in [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $e = ConvertFrom-Json $line } catch { continue }
        if ([string]$e.name -ceq $Name -or ($SessionId -and [string]$e.sid -ceq $SessionId)) { $out += $line.Trim() }
    }
    return $out
}

# Экспорт личности $Name в файл $Path (по умолчанию «Документы\<имя>.camoufox-identity»).
#   $Password      — пароль для секретов (2FA, учётная запись прокси, туннель); пусто — без них;
#   -NoProfile     — без профиля браузера (только личность и журналы);
#   -RemoveAfter   — после экспорта переместить личность в удалённые (запуск здесь
#                    исключается, вернуть можно через «Удалённые»).
# Итог: Path, Size, Files (файлов профиля), ProfileSize, Totp, Results, Journal, Account,
# Tunnel, Secrets (зашифрованы ли), Notes, Removed.
function Export-IdentityPackage([string]$Name, [string]$Path, [string]$Password, [switch]$NoProfile, [switch]$RemoveAfter, [scriptblock]$Progress) {
    $say = { param($t) if ($Progress) { & $Progress $t } }
    $idPath = Get-IdentityPath $Name
    if (-not (Test-Path -LiteralPath $idPath)) { throw "личность не найдена: $Name" }
    if ($Password) { $bad = Test-TransferPassword $Password; if ($bad) { throw $bad } }
    if (-not $Path) { $Path = Get-DefaultTransferPath $Name }
    if ($Path -notmatch '\.[^\\/.]+$') { $Path += $TransferExtension }
    $Path = [IO.Path]::GetFullPath($Path)
    $notes = @()

    $idText = [IO.File]::ReadAllText($idPath, [Text.Encoding]::UTF8)
    $doc = Read-ProfileDocument $idPath
    if ($doc -isnot [System.Collections.IDictionary]) { throw "файл личности $Name — не JSON-объект" }
    $browser = Get-IdentityBrowserDir $Name
    $files = @()
    if (-not $NoProfile) {
        if (-not $browser.Path) { $notes += 'профиль браузера зарегистрирован в Firefox (browserProfile.mode = registered) и не переносится' }
        elseif (-not (Test-Path -LiteralPath $browser.Path)) { $notes += 'профиля браузера ещё нет: личность не запускалась' }
        else {
            if (Test-BrowserProfileInUse $browser.Path) { throw "браузер с личностью «$Name» открыт: закройте его и повторите экспорт" }
            & $say 'сбор файлов профиля браузера...'
            $files = @(Get-TransferProfileFiles $browser.Path)
        }
    }

    # Учётная запись прокси, туннель, 2FA — в секреты (по паролю).
    $ref = $null
    if (Test-ProxyRefValue $doc['proxy']) { try { $ref = ConvertTo-ProxyRef $doc['proxy'] } catch { $ref = $null } }
    $tunnelName = Get-DocTunnelName $doc
    $totpRows = @()
    try { $totpRows = @(Get-IdentityTotp $Name (Read-TotpStore)) } catch { $notes += "2FA не прочитаны: $($_.Exception.Message)" }
    $secrets = [ordered]@{ totp = @() }
    if ($Password) {
        foreach ($e in $totpRows) {
            try {
                $secrets['totp'] += [ordered]@{ site = [string]$e['site']; account = [string]$e['account']; secret = (Get-TotpSecret $e)
                    digits = $e['digits']; period = $e['period']; algorithm = $e['algorithm']; added = [string]$e['added'] }
            } catch { $notes += "2FA $($e['site']): $($_.Exception.Message)" }
        }
        if ($ref) {
            $accDoc = $null
            try { $accDoc = Read-ProxyAccountsDocument } catch { $notes += "учётные записи прокси не прочитаны: $($_.Exception.Message)" }
            if ($accDoc -and $accDoc['accounts'].Contains($ref.Account)) {
                $value = $accDoc['accounts'][$ref.Account]
                $secrets['account'] = [ordered]@{ name = $ref.Account; value = $value }
                # Свой поставщик (не из готовых) — вместе с учётной записью.
                $pk = if ($value -is [System.Collections.IDictionary]) { [string]$value['provider'] } else { '' }
                if ($pk -and $pk -ne 'custom') {
                    try {
                        $pdoc = Read-ProxyProvidersDocument
                        if ($pdoc['providers'].Contains($pk)) { $secrets['provider'] = [ordered]@{ key = $pk; value = $pdoc['providers'][$pk] } }
                    } catch { }
                }
            } else { $notes += "учётной записи прокси «$($ref.Account)» нет в presets\proxy-accounts.json: не перенесена" }
        }
        if ($tunnelName) {
            try {
                $tdoc = Read-TunnelsDocument
                if ($tdoc['tunnels'].Contains($tunnelName)) {
                    $tv = $tdoc['tunnels'][$tunnelName]
                    $t = [ordered]@{ link = [string]$tv['link'] }
                    foreach ($k in 'title', 'folder', 'note') { if ($tv[$k]) { $t[$k] = $tv[$k] } }
                    $secrets['tunnel'] = [ordered]@{ name = $tunnelName; value = $t }
                } else { $notes += "туннеля «$tunnelName» нет в presets\tunnels.json: не перенесён" }
            } catch { $notes += "туннели не прочитаны: $($_.Exception.Message)" }
        }
    } else {
        if ($totpRows.Count) { $notes += "2FA ($($totpRows.Count)) не перенесены: для секретов нужен пароль экспорта" }
        if ($ref) { $notes += "учётная запись прокси «$($ref.Account)» не перенесена: нужен пароль экспорта. На другой машине она должна быть с тем же именем" }
        if ($tunnelName) { $notes += "туннель «$tunnelName» не перенесён: нужен пароль экспорта. На другой машине он должен быть с тем же именем" }
    }

    $results = @()
    try { $results = @(Get-IdentityResults $Name (Read-Results)) } catch { $notes += "журнал результатов не прочитан: $($_.Exception.Message)" }
    $journal = @(Get-TransferJournalLines $Name $(if ($ref) { $ref.SessionId } else { '' }))
    $folder = Get-IdentityFolder $Name
    $folderMeta = [ordered]@{}
    if ($folder) {
        foreach ($f in @(@(Get-FolderAncestors $folder) + $folder)) {
            $m = Get-FolderMeta $f
            if ($m.Note -or $m.Tags.Count) { $folderMeta[$f] = [ordered]@{ note = $m.Note; tags = @($m.Tags) } }
        }
    }
    $meta = [ordered]@{ folder = $folder; folderMeta = $folderMeta; favorite = [bool](@(Get-Favorites) -ccontains $Name) }

    $profileSize = [long]0
    foreach ($f in $files) { $profileSize += $f.Size }
    $salt = New-TransferRandomBytes 16
    $manifest = [ordered]@{
        format = $TransferFormat; kind = $TransferKind; name = $Name
        exported = (Get-Date).ToString('yyyy-MM-dd HH:mm'); launcher = (Get-LauncherVersion); engine = (Get-EngineVersion)
        machine = (Get-TransferMachineInfo)
        contents = [ordered]@{
            profile = [bool]$files.Count; profileFiles = $files.Count; profileSize = $profileSize
            totp = $(if ($Password) { @($secrets['totp']).Count } else { 0 }); results = $results.Count; journal = $journal.Count
            account = $(if ($secrets.Contains('account')) { $secrets['account']['name'] } else { '' })
            tunnel = $(if ($secrets.Contains('tunnel')) { $secrets['tunnel']['name'] } else { '' })
        }
        secrets = $(if ($Password) { [ordered]@{ kdf = 'PBKDF2-SHA256'; iterations = $TransferKdfIterations; salt = [Convert]::ToBase64String($salt); cipher = 'AES-256-CBC+HMAC-SHA256' } } else { $null })
    }

    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    $tmp = "$Path.tmp"
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $fs = [IO.File]::Open($tmp, 'CreateNew')
    try {
        $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        try {
            Add-ZipText $zip 'manifest.json' (ConvertTo-IdentityText $manifest)
            Add-ZipText $zip 'identity.json' $idText
            Add-ZipText $zip 'meta.json' (ConvertTo-IdentityText $meta)
            Add-ZipText $zip 'results.json' (ConvertTo-Json -InputObject @($results) -Depth 8)
            if ($journal.Count) { Add-ZipText $zip 'journal.log' (($journal -join "`n") + "`n") }
            if ($Password) {
                & $say 'шифрование секретов паролем...'
                Add-ZipText $zip 'secrets.bin' (Protect-TransferSecrets $secrets $Password $salt $TransferKdfIterations)
            }
            $done = [long]0; $shown = -1
            foreach ($f in $files) {
                $entry = $zip.CreateEntry('profile/' + $f.RelPath.Replace('\', '/'), [IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = [IO.File]::GetLastWriteTime($f.Path)
                $src = New-Object IO.FileStream $f.Path, ([IO.FileMode]::Open), ([IO.FileAccess]::Read), ([IO.FileShare]::ReadWrite)
                try { $dst = $entry.Open(); try { $src.CopyTo($dst) } finally { $dst.Dispose() } } finally { $src.Dispose() }
                $done += $f.Size
                $pct = if ($profileSize) { [int][math]::Floor(100 * $done / $profileSize) } else { 100 }
                if ($pct -ge $shown + 5) { $shown = $pct; & $say "профиль браузера: $pct%" }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $Path -Force

    $removed = $null
    if ($RemoveAfter) {
        try { $removed = (Remove-Identity $Name).Trash }
        catch { $notes += "личность не перемещена в удалённые: $($_.Exception.Message)" }
    }
    return [pscustomobject]@{
        Path = $Path; Size = (Get-Item -LiteralPath $Path).Length; Files = $files.Count; ProfileSize = $profileSize
        Totp = $manifest.contents.totp; Results = $results.Count; Journal = $journal.Count
        Account = $manifest.contents.account; Tunnel = $manifest.contents.tunnel; Secrets = [bool]$Password
        Notes = $notes; Removed = $removed
    }
}

# ---- импорт ----------------------------------------------------------------

# Что в файле переноса, без изменений на этой машине: Name, Manifest, Machine (строка),
# Encrypted (есть секреты под паролем), Notes (сверка оборудования), EngineNote.
function Read-IdentityPackage([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "файл не найден: $Path" }
    try { $zip = [IO.Compression.ZipFile]::OpenRead($Path) } catch { throw "файл переноса не читается (нужен zip $TransferExtension): $($_.Exception.Message)" }
    try {
        $mtext = Read-ZipText $zip 'manifest.json'
        if (-not $mtext) { throw 'в файле нет manifest.json: это не файл переноса личности' }
        $m = ConvertTo-DeepHashtable (ConvertFrom-Json $mtext)
        if ($m['kind'] -ne $TransferKind) { throw 'это не файл переноса личности Camoufox' }
        if (-not (Test-Number $m['format']) -or [int]$m['format'] -gt $TransferFormat) { throw "файл сделан более новой версией лаунчера (формат $($m['format'])): обновите лаунчер" }
        if (-not $zip.GetEntry('identity.json')) { throw 'в файле нет identity.json' }
        $hasSecrets = [bool]$zip.GetEntry('secrets.bin')
        $folder = ''
        try { $meta = ConvertTo-DeepHashtable (ConvertFrom-Json (Read-ZipText $zip 'meta.json')); if ($meta -is [System.Collections.IDictionary]) { $folder = [string]$meta['folder'] } } catch { }
    } finally { $zip.Dispose() }
    $engineNote = $null
    $here = Get-EngineVersion
    if ($m['contents'] -is [System.Collections.IDictionary] -and $m['contents']['profile'] -and $m['engine'] -and $here) {
        if ((Compare-EngineVersion ([string]$m['engine']) $here) -eq 1) {
            $engineNote = "профиль браузера сохранён движком $($m['engine']), здесь ${here}: Firefox не открывает профиль более новой версии. Установите движок $($m['engine']) или новее (раздел «Движок»)"
        }
    }
    return [pscustomobject]@{
        Name = [string]$m['name']; Manifest = $m; Machine = (Format-TransferMachine $m['machine']); Folder = $folder
        Encrypted = $hasSecrets; Notes = @(Compare-TransferMachine $m['machine'] (Get-TransferMachineInfo)); EngineNote = $engineNote
    }
}

# Подходит ли пароль к секретам файла: $null — подходит, иначе текст ошибки.
function Test-IdentityPackagePassword([string]$Path, [string]$Password, $Manifest) {
    if (-not $Password) { return 'введите пароль экспорта' }
    $s = $Manifest['secrets']
    if ($s -isnot [System.Collections.IDictionary]) { return 'в manifest.json нет параметров шифрования' }
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try { [void](Unprotect-TransferSecrets (Read-ZipText $zip 'secrets.bin') $Password ([Convert]::FromBase64String([string]$s['salt'])) ([int]$s['iterations'])) }
    catch { return $_.Exception.Message }
    finally { $zip.Dispose() }
    return $null
}

# Что войдёт в секреты экспорта: 2FA, учётная запись прокси, туннель (для подписи в окне).
function Get-IdentityTransferSecretsInfo([string]$Name) {
    $doc = $null
    try { $doc = Read-ProfileDocument (Get-IdentityPath $Name) } catch { }
    $totp = 0
    try { $totp = @(Get-IdentityTotp $Name (Read-TotpStore)).Count } catch { }
    $account = ''; $tunnel = ''
    if ($doc -is [System.Collections.IDictionary]) {
        if (Test-ProxyRefValue $doc['proxy']) { $account = [string]$doc['proxy']['account'] }
        else { $tunnel = [string](Get-DocTunnelName $doc) }
    }
    return [pscustomobject]@{ Totp = $totp; Account = $account; Tunnel = $tunnel; Any = [bool]($totp -or $account -or $tunnel) }
}

# Свободное имя для импорта: name, name-2, name-3… (не Get-FreeIdentityName: так называется
# функция окна «префикс-N» для новой личности).
function Get-FreeImportName([string]$Base) {
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Base))) { return $Base }
    for ($i = 2; ; $i++) { $n = "$Base-$i"; if (-not (Test-Path -LiteralPath (Get-IdentityPath $n))) { return $n } }
}

# Значения учётной записи (туннеля) совпадают: сравнение по JSON.
function Test-SameJsonValue($A, $B) {
    return (ConvertTo-Json -InputObject $A -Depth 10 -Compress) -ceq (ConvertTo-Json -InputObject $B -Depth 10 -Compress)
}

# Импорт личности из файла переноса.
#   $NewName     — другое имя (по умолчанию — из файла; занято — ошибка);
#   $Password    — пароль экспорта (если в файле есть секреты);
#   -SkipSecrets — без 2FA, учётной записи прокси и туннеля, пароль не нужен;
#   $Folder      — папка (по умолчанию — из файла; '-' — без папки).
# Итог: Name, ProfileRestored, Files, Totp, Results, Journal, Account, Tunnel, Folder,
# From (исходная машина), Notes (сверка оборудования и что не перенесено).
function Import-IdentityPackage([string]$Path, [string]$NewName, [string]$Password, [switch]$SkipSecrets, [string]$Folder, [scriptblock]$Progress) {
    $say = { param($t) if ($Progress) { & $Progress $t } }
    $info = Read-IdentityPackage $Path
    $m = $info.Manifest
    if ($info.EngineNote) { throw $info.EngineNote }
    $name = if ($NewName) { $NewName.Trim() } else { $info.Name }
    if (-not (Test-ProfileName $name)) { throw "недопустимое имя личности: '$name'" }
    if (Test-Path -LiteralPath (Get-IdentityPath $name)) { throw "личность «$name» уже есть: задайте другое имя" }
    $target = Join-Path $BrowserProfilesRoot $name
    $notes = @()

    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    $profileMade = $false
    try {
        $secrets = $null
        if ($info.Encrypted -and -not $SkipSecrets) {
            if (-not $Password) { throw 'в файле есть секреты (2FA, учётная запись прокси, туннель): введите пароль экспорта или импортируйте без них' }
            $s = $m['secrets']
            if ($s -isnot [System.Collections.IDictionary] -or -not $s['salt'] -or -not (Test-Number $s['iterations'])) { throw 'в manifest.json нет параметров шифрования' }
            & $say 'расшифровка секретов...'
            $secrets = Unprotect-TransferSecrets (Read-ZipText $zip 'secrets.bin') $Password ([Convert]::FromBase64String([string]$s['salt'])) ([int]$s['iterations'])
        } elseif ($info.Encrypted) { $notes += '2FA, учётная запись прокси и туннель из файла не импортированы (без пароля)' }

        $doc = ConvertTo-DeepHashtable (ConvertFrom-Json (Read-ZipText $zip 'identity.json'))
        if ($doc -isnot [System.Collections.IDictionary]) { throw 'identity.json — не JSON-объект' }
        $profileEntries = @($zip.Entries | Where-Object { $_.FullName.StartsWith('profile/') -and $_.Name })
        if ($profileEntries.Count) {
            if ($doc['browserProfile'] -is [System.Collections.IDictionary] -and $doc['browserProfile']['mode'] -eq 'registered') { throw 'личность с зарегистрированным профилем Firefox не может получить профиль из файла' }
            if (Test-Path -LiteralPath $target) { throw "каталог профиля браузера уже существует: $target" }
        }
        # Профиль браузера — в каталог по новому имени (у личности он и так по имени, если не задан явно).
        if ($doc['browserProfile'] -is [System.Collections.IDictionary] -and $doc['browserProfile'].Contains('directoryName')) { $doc['browserProfile']['directoryName'] = $name }

        # Учётная запись прокси и туннель.
        $accountNote = ''; $tunnelNote = ''
        if (Test-ProxyRefValue $doc['proxy']) {
            $accName = [string]$doc['proxy']['account']
            $here = $null
            try { $here = (Read-ProxyAccountsDocument)['accounts'][$accName] } catch { }
            $from = if ($secrets -and $secrets['account'] -is [System.Collections.IDictionary] -and $secrets['account']['name'] -ceq $accName) { $secrets['account']['value'] } else { $null }
            if ($null -ne $here) {
                if ($from -and -not (Test-SameJsonValue $here $from)) { $notes += "учётная запись прокси «$accName» здесь отличается от исходной: оставлена здешняя" }
                $accountNote = $accName
            } elseif ($from) {
                if ($secrets['provider'] -is [System.Collections.IDictionary]) {
                    $pk = [string]$secrets['provider']['key']
                    if (-not (Get-ProxyProvider $pk)) {
                        try { [void](Save-ProxyProvider $pk $secrets['provider']['value']); $notes += "добавлен поставщик прокси «$pk»" } catch { $notes += "поставщик прокси «$pk» не добавлен: $($_.Exception.Message)" }
                    }
                }
                try { [void](Save-ProxyAccount $accName $from); $accountNote = $accName; $notes += "добавлена учётная запись прокси «$accName»" }
                catch { $notes += "учётная запись прокси «$accName» не добавлена: $($_.Exception.Message)" }
            } else { $notes += "учётной записи прокси «$accName» здесь нет: добавьте её в разделе «Прокси» с тем же именем" }
        } else {
            # Порт 127.0.0.1 исходной машины здесь ничего не значит: туннель по адресу — только из секретов.
            $tname = if (Test-TunnelRefValue $doc['proxy']) { Get-TunnelRefName $doc['proxy'] } else { $null }
            $local = $null
            if (-not $tname -and $null -ne $doc['proxy'] -and $secrets -and $secrets['tunnel'] -is [System.Collections.IDictionary]) {
                # Адрес 127.0.0.1:<порт> исходной машины: здесь порт туннеля другой, личность — на tunnel:имя.
                try { $spec = ConvertTo-ProxySpec $doc['proxy'] } catch { $spec = $null }
                if ($spec -and (Test-LocalHostName $spec.Host)) { $tname = [string]$secrets['tunnel']['name']; $local = $true }
            }
            if ($tname) {
                $tdoc = Read-TunnelsDocument
                $from = if ($secrets -and $secrets['tunnel'] -is [System.Collections.IDictionary] -and $secrets['tunnel']['name'] -ceq $tname) { $secrets['tunnel']['value'] } else { $null }
                $use = $null
                if ($from) {
                    # Та же ссылка уже есть (под любым именем) — личность переходит на неё.
                    foreach ($k in $tdoc['tunnels'].Keys) { if ([string]$tdoc['tunnels'][$k]['link'] -ceq [string]$from['link']) { $use = $k; break } }
                    if (-not $use) {
                        $use = Get-FreeTunnelName $tname @($tdoc['tunnels'].Keys)
                        $v = [ordered]@{ link = [string]$from['link']; port = (Get-FreeTunnelPort (Get-TunnelTakenPorts $tdoc)) }
                        foreach ($k in 'title', 'folder', 'note') { if ($from[$k]) { $v[$k] = $from[$k] } }
                        $tdoc['tunnels'][$use] = $v
                        Write-TunnelsDocument $tdoc
                        $notes += "добавлен туннель «$use» (порт $($v['port']))"
                        if (-not (Test-SingBoxInstalled)) { $notes += 'для туннелей нужен sing-box: install-runtime.cmd -SingBox' }
                    }
                } elseif ($tdoc['tunnels'].Contains($tname)) { $use = $tname }
                else { $notes += "туннеля «$tname» здесь нет: добавьте его ссылку в разделе «Прокси» → «Туннели» с тем же именем" }
                if ($use) {
                    if ($use -cne $tname -or $local -or -not (Test-TunnelRefValue $doc['proxy'])) {
                        $new = [ordered]@{ proxy = [ordered]@{ tunnel = $use } }
                        foreach ($k in $doc.Keys) { if ($k -notin 'proxy', 'proxyCheck', 'proxyPin') { $new[$k] = $doc[$k] } }
                        $doc = $new
                        if ($use -cne $tname) { $notes += "туннель «$tname» здесь называется «$use»: личность переведена на него" }
                    }
                    $tunnelNote = $use
                }
            }
        }

        # Профиль браузера: сначала во временный каталог, затем на место.
        $files = 0
        if ($profileEntries.Count) {
            [void][IO.Directory]::CreateDirectory($BrowserProfilesRoot)
            $tmpDir = Join-Path $BrowserProfilesRoot ('.import-' + [guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($tmpDir)
            $rootFull = [IO.Path]::GetFullPath($tmpDir).TrimEnd('\') + '\'
            try {
                $total = [long]0; foreach ($e in $profileEntries) { $total += $e.Length }
                $done = [long]0; $shown = -1
                foreach ($e in $profileEntries) {
                    $rel = $e.FullName.Substring('profile/'.Length).Replace('/', '\')
                    $dest = [IO.Path]::GetFullPath((Join-Path $tmpDir $rel))
                    if (-not $dest.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { throw "недопустимый путь в файле переноса: $($e.FullName)" }
                    [void][IO.Directory]::CreateDirectory((Split-Path $dest))
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dest, $true)
                    $files++
                    $done += $e.Length
                    $pct = if ($total) { [int][math]::Floor(100 * $done / $total) } else { 100 }
                    if ($pct -ge $shown + 5) { $shown = $pct; & $say "профиль браузера: $pct%" }
                }
                [IO.Directory]::Move($tmpDir, $target)
                $profileMade = $true
            } catch {
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
                throw
            }
        }

        # Файл личности: отметка о переносе — откуда и когда.
        $fromPc = if ($m['machine'] -is [System.Collections.IDictionary]) { [string]$m['machine']['computer'] } else { '' }
        $doc['transfer'] = [ordered]@{ from = $fromPc; exported = [string]$m['exported']; imported = (Get-Date).ToString('yyyy-MM-dd HH:mm'); engine = [string]$m['engine'] }
        if ($name -cne $info.Name) { $doc['transfer']['name'] = $info.Name }
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        try { [IO.File]::WriteAllText((Get-IdentityPath $name), (ConvertTo-IdentityText $doc), (New-Object Text.UTF8Encoding($false))) }
        catch { throw "файл личности не записан: $($_.Exception.Message)" }
    } catch {
        if ($profileMade) { Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue }
        throw
    } finally { $zip.Dispose() }

    # Остальное — после записи личности: ошибка здесь не отменяет импорт, а попадает в замечания.
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $meta = $null
        try { $meta = ConvertTo-DeepHashtable (ConvertFrom-Json (Read-ZipText $zip 'meta.json')) } catch { }
        $folderSet = ''
        $wanted = if ($Folder -eq '-') { '' } elseif ($Folder) { $Folder } elseif ($meta -is [System.Collections.IDictionary]) { [string]$meta['folder'] } else { '' }
        if ($wanted) {
            try {
                Set-IdentityFolder @($name) $wanted
                $folderSet = Get-IdentityFolder $name
                if (-not $Folder -and $meta['folderMeta'] -is [System.Collections.IDictionary]) {
                    foreach ($f in $meta['folderMeta'].Keys) {
                        $have = Get-FolderMeta $f
                        if ($have.Note -or $have.Tags.Count) { continue }
                        try { Set-FolderMeta $f ([string]$meta['folderMeta'][$f]['note']) @($meta['folderMeta'][$f]['tags']) } catch { }
                    }
                }
            } catch { $notes += "папка не задана: $($_.Exception.Message)" }
        }
        if ($meta -is [System.Collections.IDictionary] -and $meta['favorite'] -eq $true) { Set-Favorite $name $true }

        $totpAdded = 0
        if ($secrets -and @($secrets['totp']).Count) {
            try {
                $entries = Read-TotpStore
                foreach ($t in @($secrets['totp'])) {
                    if ($t -isnot [System.Collections.IDictionary] -or -not $t['secret']) { continue }
                    $same = @($entries | Where-Object { [string]$_['identity'] -ceq $name -and -not $_['deleted'] -and [string]$_['site'] -ieq [string]$t['site'] -and [string]$_['account'] -ieq [string]$t['account'] })
                    if ($same.Count) { continue }
                    [void]$entries.Add([ordered]@{
                        id = [guid]::NewGuid().ToString('N').Substring(0, 8)
                        identity = $name; site = [string]$t['site']; account = [string]$t['account']
                        secret = Protect-TotpSecret ([string]$t['secret'])
                        digits = $t['digits']; period = $t['period']; algorithm = $t['algorithm']
                        added = $(if ($t['added']) { [string]$t['added'] } else { (Get-Date).ToString('yyyy-MM-dd HH:mm') })
                    })
                    $totpAdded++
                }
                if ($totpAdded) { Save-TotpStore $entries }
            } catch { $notes += "2FA не импортированы: $($_.Exception.Message)" }
        }

        $resultsAdded = 0
        try {
            $rtext = Read-ZipText $zip 'results.json'
            $list = if ($rtext -and $rtext.Trim()) { @(ConvertTo-DeepHashtable (ConvertFrom-Json $rtext)) } else { @() }
            if ($list.Count) {
                $entries = Read-Results
                $ids = @{}; foreach ($e in $entries) { if ($e['id']) { $ids[[string]$e['id']] = $true } }
                foreach ($r in $list) {
                    if ($r -isnot [System.Collections.IDictionary] -or ($r['id'] -and $ids.ContainsKey([string]$r['id']))) { continue }
                    $r['identity'] = $name
                    [void]$entries.Add($r); $resultsAdded++
                }
                if ($resultsAdded) { Save-Results $entries }
            }
        } catch { $notes += "журнал результатов не импортирован: $($_.Exception.Message)" }

        $journalAdded = 0
        try {
            $jtext = Read-ZipText $zip 'journal.log'
            if ($jtext) { $journalAdded = Import-TransferJournal $jtext $info.Name $name }
        } catch { $notes += "журнал IP не импортирован: $($_.Exception.Message)" }
    } finally { $zip.Dispose() }

    $notes += @($info.Notes)
    return [pscustomobject]@{
        Name = $name; ProfileRestored = $profileMade; Files = $files; Totp = $totpAdded; Results = $resultsAdded; Journal = $journalAdded
        Account = $accountNote; Tunnel = $tunnelNote; Folder = $folderSet; From = $info.Machine; Notes = $notes
    }
}

# Дописывает записи журнала IP из файла переноса (имя — новое), без повторов, по времени.
function Import-TransferJournal([string]$Text, [string]$OldName, [string]$Name, [string]$Path = $ProxyJournalPath) {
    $incoming = @()
    foreach ($line in ($Text -split "`r?`n")) {
        if (-not $line.Trim()) { continue }
        try { $e = ConvertTo-DeepHashtable (ConvertFrom-Json $line) } catch { continue }
        if ([string]$e['name'] -ceq $OldName) { $e['name'] = $Name }
        $incoming += $e
    }
    if (-not $incoming.Count) { return 0 }
    return Invoke-WithProxyJournalLock {
        [void][IO.Directory]::CreateDirectory((Split-Path $Path))
        $lines = if (Test-Path -LiteralPath $Path) { @([IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8) | Where-Object { $_.Trim() }) } else { @() }
        # Повтор — та же запись: время, личность, адрес, метка, вид и итог (повторный импорт того же файла).
        $keyOf = { param($e)
            $isDict = $e -is [System.Collections.IDictionary]
            (@('t', 'name', 'ip', 'sid', 'label', 'kind', 'tunnel', 'ok') | ForEach-Object { if ($isDict) { [string]$e[$_] } else { [string]$e.$_ } }) -join '|' }
        $seen = @{}
        $rows = New-Object System.Collections.ArrayList
        foreach ($l in $lines) {
            $t = ''
            try { $o = ConvertFrom-Json $l; $t = [string]$o.t; $seen[(& $keyOf $o)] = $true } catch { }
            [void]$rows.Add([pscustomobject]@{ T = $t; Ix = $rows.Count; Line = $l.Trim() })
        }
        $added = 0
        foreach ($e in $incoming) {
            $l = ConvertTo-Json -InputObject $e -Compress
            $k = & $keyOf $e
            if ($seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            [void]$rows.Add([pscustomobject]@{ T = [string]$e['t']; Ix = $rows.Count; Line = $l }); $added++
        }
        if ($added) {
            $sorted = @($rows | Sort-Object T, Ix | ForEach-Object { $_.Line })
            $utf8 = New-Object Text.UTF8Encoding($false)
            [IO.File]::WriteAllText("$Path.tmp", (($sorted -join "`n") + "`n"), $utf8)
            Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
        }
        $added
    }
}
