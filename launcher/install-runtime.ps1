#Requires -Version 5.1
<#
    Устанавливает портативный Python с camoucore (генератор личностей: fpgen, правила
    согласованности, geoip) в runtime\ проекта. В систему ничего не устанавливается,
    PATH не трогается; удалить — стереть runtime\.

      install-runtime.cmd            установить или дополнить недостающее
      install-runtime.cmd -Check     что установлено, без загрузки
      install-runtime.cmd -Force     переставить Python и пакеты заново
                                     (скачанное из runtime\cache берётся повторно)
      install-runtime.cmd -UpdateGeoip  заново скачать базу GeoIP (~120 МБ) и базу ASN. Сама
                                     она больше не обновляется посреди проверки прокси
      install-runtime.cmd -UpdateAsn    только база ASN (DB-IP ASN Lite, ~5 МБ): провайдер
                                     по IP для привязки ротируемых прокси
      install-runtime.cmd -SingBox   только ядро туннелей sing-box (~33 МБ, версия и SHA256
                                     закреплены ниже): локальные прокси поверх ссылок vless://,
                                     vmess://, trojan://, ss://, hysteria2://, tuic:// (tunnels.ps1)

    runtime\ находится рядом с лаунчером (на Z:, общей папке VirtualBox), поэтому
    виртуальная машина и хост используют одну копию и загружают всё один раз. В git не хранится.

      runtime\python\             Python из официального пакета python.org на nuget.org
                                  (SHA512 пакета сверяется с каталогом nuget.org)
      runtime\cache\              скачанный пакет Python и колёса pip — переустановка
                                  без интернета
      runtime\data\geoip\         база GeoIP (daijro/geoip-all-in-one): загружается при первой
                                  проверке прокси, обновляется -UpdateGeoip
      runtime\data\asn\           база ASN (DB-IP ASN Lite, CC BY 4.0, обновляется раз в
                                  месяц): -UpdateAsn или -UpdateGeoip
      runtime\sing-box\           ядро туннелей sing-box (SagerNet, GPL-3.0) — только по -SingBox
      runtime\runtime.json        что и когда поставлено

    Модель fpgen (scrapfly) устанавливает сам camoucore при первом запуске генератора,
    с проверкой SHA256 по своей закреплённой версии; хранится внутри runtime\python.
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Force,
    [switch]$UpdateGeoip,
    [switch]$UpdateAsn,
    [switch]$SingBox,
    [string]$PythonVersion = '3.14.10',
    [string]$CamoucoreVersion = '0.6.3'
)

$ErrorActionPreference = 'Stop'
# Окно (camoufox-task.ps1) читает вывод без консоли и ждёт UTF-8.
if ($env:CAMOUFOX_UTF8_OUTPUT) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}
$Root        = Split-Path $PSScriptRoot
$RuntimeDir  = Join-Path $Root 'runtime'
$PythonDir   = Join-Path $RuntimeDir 'python'
$CacheDir    = Join-Path $RuntimeDir 'cache'
$WheelsDir   = Join-Path $CacheDir 'wheels'
$LockFile    = Join-Path $PSScriptRoot 'requirements.lock'   # в git: одинаковые версии на всех машинах
$StampFile   = Join-Path $RuntimeDir 'runtime.json'
$PythonExe   = Join-Path $PythonDir 'python.exe'
$Requirement = "camoucore[geoip]==$CamoucoreVersion"

function Say([string]$Text, [string]$Color = '') {
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

function Invoke-Python([string[]]$Arguments) {
    # Портативный Python не должен видеть чужие пакеты пользователя и переменные.
    $env:PYTHONNOUSERSITE = '1'
    Remove-Item Env:PYTHONPATH, Env:PYTHONHOME -ErrorAction SilentlyContinue
    # Сообщения pip и camoucore идут в stderr; в PowerShell 5.1 при Stop это
    # обрывало бы установку. Успех решает код выхода.
    $ErrorActionPreference = 'Continue'
    & $PythonExe @Arguments 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "python $($Arguments -join ' '): код $LASTEXITCODE" }
}

function Get-RuntimeState {
    $state = [ordered]@{ Python = $null; Camoucore = $null }
    if (Test-Path $PythonExe) {
        $env:PYTHONNOUSERSITE = '1'
        $ErrorActionPreference = 'Continue'
        # Без двойных кавычек в коде: PowerShell 5.1 съедает их в аргументах.
        $state.Python = (& $PythonExe -c 'import sys; print(sys.version.split()[0])' 2>$null)
        $state.Camoucore = (& $PythonExe -c "import importlib.metadata as m; print(m.version('camoucore'))" 2>$null)
        if ($LASTEXITCODE -ne 0) { $state.Camoucore = $null }
    }
    return [pscustomobject]$state
}

# ---- Python из nuget.org -----------------------------------------------

function Get-NugetPackageInfo([string]$Version) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $leaf = Invoke-RestMethod "https://api.nuget.org/v3/registration5-semver1/python/$Version.json" -TimeoutSec 30
    $entry = Invoke-RestMethod $leaf.catalogEntry -TimeoutSec 30
    if ($entry.packageHashAlgorithm -ne 'SHA512') { throw "nuget.org: неожиданный алгоритм хэша $($entry.packageHashAlgorithm)" }
    return [pscustomobject]@{ Url = $leaf.packageContent; Sha512 = $entry.packageHash; Size = [long]$entry.packageSize }
}

function Get-FileSha512Base64([string]$Path) {
    $sha = [Security.Cryptography.SHA512]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try { return [Convert]::ToBase64String($sha.ComputeHash($stream)) } finally { $stream.Dispose(); $sha.Dispose() }
}

function Install-PortablePython {
    $pkg = Join-Path $CacheDir "python.$PythonVersion.nupkg"
    [void][IO.Directory]::CreateDirectory($CacheDir)
    $info = $null
    try { $info = Get-NugetPackageInfo $PythonVersion } catch {
        if (-not (Test-Path $pkg)) { throw "nuget.org недоступен, а пакета $pkg нет: $($_.Exception.Message)" }
        Say "WARN: nuget.org недоступен — $pkg используется без сверки хэша с каталогом" 'Yellow'
    }
    if ($info -and (Test-Path $pkg) -and (Get-FileSha512Base64 $pkg) -ne $info.Sha512) {
        Say 'Пакет Python в кэше не совпадает с каталогом — загрузка заново' 'Yellow'
        Remove-Item $pkg -Force
    }
    if (-not (Test-Path $pkg)) {
        $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
        Say ("Загрузка Python {0} ({1:N1} МБ) с nuget.org..." -f $PythonVersion, ($info.Size / 1MB))
        & $curl -L --fail --retry 3 -o "$pkg.part" $info.Url
        if ($LASTEXITCODE -ne 0) { throw "curl: код $LASTEXITCODE" }
        $actual = Get-FileSha512Base64 "$pkg.part"
        if ($actual -ne $info.Sha512) { Remove-Item "$pkg.part" -Force; throw 'SHA512 пакета Python не совпал с каталогом nuget.org — пакет удалён' }
        Move-Item "$pkg.part" $pkg -Force
        Say 'SHA512 совпал с каталогом nuget.org' 'Green'
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $RuntimeDir '.python-unpack'
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    [IO.Compression.ZipFile]::ExtractToDirectory($pkg, $tmp)
    $tools = Join-Path $tmp 'tools'
    if (-not (Test-Path (Join-Path $tools 'python.exe'))) { Remove-Item $tmp -Recurse -Force; throw 'в пакете нет tools\python.exe' }
    if (Test-Path $PythonDir) { Remove-Item $PythonDir -Recurse -Force }
    Move-Item $tools $PythonDir
    Remove-Item $tmp -Recurse -Force
    Say "Python $PythonVersion -> $PythonDir"
    Invoke-Python @('-m', 'ensurepip', '--upgrade', '--default-pip')
}

# ---- пакеты ------------------------------------------------------------

function Install-Packages {
    [void][IO.Directory]::CreateDirectory($WheelsDir)
    $pipBase = @('-m', 'pip', '--disable-pip-version-check', '--no-input')
    # Сначала в кэш колёс (повторная установка возьмёт их без интернета), затем
    # из кэша. Если есть requirements.lock — точно те версии, что в нём.
    $spec = if (Test-Path $LockFile) { @('-r', $LockFile) } else { @($Requirement) }
    Say "Пакеты: $($spec -join ' ')"
    try { Invoke-Python ($pipBase + @('download', '--only-binary=:all:', '-d', $WheelsDir) + $spec) }
    catch { Say "WARN: не удалось скачать ($($_.Exception.Message)) — установка из кэша" 'Yellow' }
    Invoke-Python ($pipBase + @('install', '--no-warn-script-location', '--no-index', '--find-links', $WheelsDir, '--upgrade') + $spec)
    if (-not (Test-Path $LockFile)) {
        $frozen = & $PythonExe -m pip freeze --disable-pip-version-check --exclude pip
        [IO.File]::WriteAllText($LockFile, (($frozen | Where-Object { $_ }) -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
        Say "Версии записаны в $LockFile"
    }
}

# ---- база ASN ----------------------------------------------------------
#
# DB-IP «IP to ASN Lite» (CC BY 4.0, db-ip.com): mmdb в формате GeoLite2-ASN,
# выходит 1-го числа каждого месяца. Читает её мост (camoucore_bridge lookup)
# через maxminddb, который уже установлен вместе с camoucore[geoip].
$AsnDir = Join-Path $RuntimeDir 'data\asn'
$AsnDb  = Join-Path $AsnDir 'dbip-asn-lite.mmdb'

function Update-AsnDatabase {
    [void][IO.Directory]::CreateDirectory($AsnDir)
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    $gz = Join-Path $AsnDir 'download.mmdb.gz'
    $now = (Get-Date).ToUniversalTime()
    $got = $null
    # Свежий месяц появляется не сразу после полуночи 1-го — тогда прошлый.
    foreach ($month in $now, $now.AddMonths(-1)) {
        $url = 'https://download.db-ip.com/free/dbip-asn-lite-{0:yyyy-MM}.mmdb.gz' -f $month
        Say "Загрузка $url ..."
        & $curl -L --fail --retry 3 -s -S -o $gz $url
        if ($LASTEXITCODE -eq 0) { $got = $url; break }
        Say "  нет ($LASTEXITCODE)" 'Yellow'
    }
    if (-not $got) { throw 'не удалось скачать базу ASN (download.db-ip.com)' }
    $tmp = "$AsnDb.tmp"
    $in = [IO.File]::OpenRead($gz)
    try {
        $unzip = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
        $out = [IO.File]::Create($tmp)
        try { $unzip.CopyTo($out) } finally { $out.Dispose(); $unzip.Dispose() }
    } finally { $in.Dispose() }
    Remove-Item -LiteralPath $gz -Force
    # Метка метаданных MaxMind DB в конце файла: иначе это не mmdb (например, страница ошибки).
    $bytes = [IO.File]::ReadAllBytes($tmp)
    $tail = [Text.Encoding]::ASCII.GetString($bytes, [math]::Max(0, $bytes.Length - 200000), [math]::Min(200000, $bytes.Length))
    if ($bytes.Length -lt 1MB -or -not $tail.Contains('MaxMind.com')) { Remove-Item -LiteralPath $tmp -Force; throw 'скачанный файл — не база mmdb' }
    Move-Item -LiteralPath $tmp -Destination $AsnDb -Force
    Say ('База ASN: {0} ({1:N1} МБ) <- {2}' -f $AsnDb, ((Get-Item $AsnDb).Length / 1MB), $got) 'Green'
}

# ---- ядро туннелей sing-box -----------------------------------------------
#
# Релиз SagerNet/sing-box на GitHub, архив windows-amd64. Версия и SHA256 закреплены
# (SHA256 — из сведений о файле релиза GitHub): другой архив не устанавливается.
$SingBoxVersion = '1.14.7'
$SingBoxSha256  = '61b1041bf371c8c275fca15987419110a1a4f4fae3221d89b40c6b4b84cb9924'
$SingBoxDir     = Join-Path $RuntimeDir 'sing-box'

function Get-FileSha256Hex([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

function Install-SingBox {
    $name = "sing-box-$SingBoxVersion-windows-amd64"
    $zip = Join-Path $CacheDir "$name.zip"
    [void][IO.Directory]::CreateDirectory($CacheDir)
    if ((Test-Path $zip) -and (Get-FileSha256Hex $zip) -ne $SingBoxSha256) {
        Say 'Архив sing-box в кэше не совпадает с закреплённым SHA256 — загрузка заново' 'Yellow'
        Remove-Item $zip -Force
    }
    if (-not (Test-Path $zip)) {
        $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
        $url = "https://github.com/SagerNet/sing-box/releases/download/v$SingBoxVersion/$name.zip"
        Say "Загрузка sing-box $SingBoxVersion (~33 МБ) с GitHub..."
        & $curl -L --fail --retry 3 -o "$zip.part" $url
        if ($LASTEXITCODE -ne 0) { throw "curl: код $LASTEXITCODE" }
        if ((Get-FileSha256Hex "$zip.part") -ne $SingBoxSha256) { Remove-Item "$zip.part" -Force; throw 'SHA256 архива sing-box не совпал с закреплённым — архив удалён' }
        Move-Item "$zip.part" $zip -Force
        Say 'SHA256 совпал' 'Green'
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $RuntimeDir '.sing-box-unpack'
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
    $exe = Get-ChildItem $tmp -Recurse -Filter 'sing-box.exe' | Select-Object -First 1
    if (-not $exe) { Remove-Item $tmp -Recurse -Force; throw 'в архиве нет sing-box.exe' }
    # Работающее ядро держит exe: замена — после его остановки.
    $running = @(Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { try { $_.Path -like "$SingBoxDir\*" } catch { $false } })
    if ($running.Count) { Remove-Item $tmp -Recurse -Force; throw 'ядро туннелей запущено из runtime\sing-box: остановите его (окно туннелей → «Остановить» или camoufox.cmd -TunnelStop) и повторите' }
    if (Test-Path $SingBoxDir) { Remove-Item $SingBoxDir -Recurse -Force }
    Move-Item $exe.Directory.FullName $SingBoxDir
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Say "sing-box $SingBoxVersion -> $SingBoxDir" 'Green'
}

# ---- режимы ------------------------------------------------------------

try {
    $state = Get-RuntimeState
    if ($Check) {
        Say "Python:    $(if ($state.Python) { "$($state.Python) ($PythonDir)" } else { 'нет' })"
        Say "camoucore: $(if ($state.Camoucore) { $state.Camoucore } else { 'нет' })"
        $mmdb = @(Get-ChildItem (Join-Path $RuntimeDir 'data\geoip\mmdb') -Filter '*.mmdb' -File -ErrorAction SilentlyContinue)
        Say "GeoIP:     $(if ($mmdb.Count) { 'скачана {0:yyyy-MM-dd}' -f ($mmdb | Sort-Object LastWriteTime | Select-Object -Last 1).LastWriteTime } else { 'нет (скачается при первой проверке прокси)' })"
        Say "ASN:       $(if (Test-Path $AsnDb) { 'скачана {0:yyyy-MM-dd}' -f (Get-Item $AsnDb).LastWriteTime } else { 'нет (install-runtime.cmd -UpdateAsn)' })"
        Say "sing-box:  $(if (Test-Path (Join-Path $SingBoxDir 'sing-box.exe')) { "есть ($SingBoxDir)" } else { 'нет (install-runtime.cmd -SingBox: нужен только для туннелей)' })"
        if (Test-Path $StampFile) { Say (Get-Content $StampFile -Raw -Encoding UTF8) 'DarkGray' }
        exit $(if ($state.Python -and $state.Camoucore) { 0 } else { 1 })
    }
    if ($SingBox) {
        [void][IO.Directory]::CreateDirectory($RuntimeDir)
        Install-SingBox
        exit 0
    }
    if ($UpdateAsn -and -not $UpdateGeoip) {
        Update-AsnDatabase
        exit 0
    }
    if ($UpdateGeoip) {
        if (-not $state.Camoucore) { throw 'генератор не установлен: сначала install-runtime.cmd' }
        # Сначала маленькая база ASN: большую GeoIP на медленной сети могут прервать.
        try { Update-AsnDatabase } catch { Say "WARN: база ASN не обновлена: $($_.Exception.Message)" 'Yellow' }
        Say 'Загрузка базы GeoIP...'
        $env:PYTHONNOUSERSITE = '1'
        $ErrorActionPreference = 'Continue'
        $out = '{}' | & $PythonExe -I (Join-Path $PSScriptRoot 'camoucore_bridge.py') 'geoip-update' 2>&1 | ForEach-Object { "$_" }
        if ($LASTEXITCODE -ne 0) { throw "geoip-update: $(@($out)[-1])" }
        $r = (@($out)[-1]) | ConvertFrom-Json
        Say ('База GeoIP обновлена: данные были {0} дн., стали {1} дн.' -f [int]$r.before_days, [int]$r.after_days) 'Green'
        exit 0
    }
    [void][IO.Directory]::CreateDirectory($RuntimeDir)
    if ($Force -or -not $state.Python -or $state.Python -ne $PythonVersion) { Install-PortablePython }
    if ($Force -or $state.Camoucore -ne $CamoucoreVersion -or -not $state.Python) { Install-Packages }

    # Модель fpgen: camoucore устанавливает закреплённую версию со сверкой SHA256.
    Say 'Модель fpgen...'
    Invoke-Python @('-c', 'from camoucore.fpgen_model import ensure_fpgen_model; ensure_fpgen_model()')

    $state = Get-RuntimeState
    $stamp = [ordered]@{ python = $state.Python; camoucore = $state.Camoucore; installed = (Get-Date).ToString('s') }
    [IO.File]::WriteAllText($StampFile, (ConvertTo-Json $stamp), (New-Object Text.UTF8Encoding($false)))
    Say "Готово: Python $($state.Python), camoucore $($state.Camoucore) в $RuntimeDir" 'Green'
    exit 0
} catch {
    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")
    exit 1
}
