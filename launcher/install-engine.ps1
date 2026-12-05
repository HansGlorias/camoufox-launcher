#Requires -Version 5.1
<#
    Устанавливает движок Camoufox из релизов https://github.com/daijro/camoufox и
    накладывает на него наши правки (engine-overrides\).

      install-engine.cmd                     последний релиз в engine\<версия>\
      install-engine.cmd -Version 159.0-beta.43   конкретный релиз (тег с «v» или без)
      install-engine.cmd -Pre                последний, включая пререлизы
      install-engine.cmd -List               релизы и установленные версии
      install-engine.cmd -Apply              заново наложить правки на текущий движок
                                             (после правки engine-overrides\)
      install-engine.cmd -Apply -Engine 158.0.1-beta.41   ... на конкретный
      install-engine.cmd -ZipPath <zip>      установить из уже скачанного архива

    Что делает:
      1. Берёт описание релиза через GitHub API, находит архив под Windows
         (x86_64 или i686 по разрядности системы) и его SHA256 (поле digest).
      2. Загружает архив curl.exe в %LOCALAPPDATA%\Camoufox\Downloads (продолжение загрузки при
         обрыве), сверяет SHA256. Не совпало — архив удаляется, установки нет.
      3. Распаковывает во временную папку рядом с engine\ и переименовывает в
         engine\<версия>\. Старые версии не трогает: откат — engine\current.txt.
      4. Накладывает правки: camoufox.cfg и distribution\policies.json собираются
         из исходных файлов релиза (копии рядом: *.stock) и engine-overrides\
         overrides.json; uBlock Origin из релиза копируется в addons\ublock-origin,
         если там его нет или он старее.

    Лаунчер берёт самую новую версию из engine\, если нет engine\current.txt.
#>
[CmdletBinding()]
param(
    [string]$Version,
    [switch]$Pre,
    [switch]$List,
    [switch]$Apply,
    [string]$Engine,
    [string]$ZipPath,
    [ValidateSet('', 'x86_64', 'i686')][string]$Arch = '',
    [switch]$Force,
    # Только скачать и проверить архив в engine\archive\ (резервная копия), без установки.
    [switch]$ArchiveOnly,
    # Сделать установленную версию основной (engine\current.txt).
    [string]$Use,
    # Для окна: -List выводит JSON; curl без полосы прогресса (окно следит за размером .part).
    [switch]$Json,
    [switch]$NoProgress,
    [string]$Repo = 'daijro/camoufox',
    # Для проверок: куда устанавливать вместо engine\ (папка версий).
    [string]$EngineRootOverride
)

# Окно (camoufox-task.ps1) читает вывод без консоли и ждёт UTF-8.
if ($env:CAMOUFOX_UTF8_OUTPUT) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}

. (Join-Path $PSScriptRoot 'camoufox-core.ps1')
if ($EngineRootOverride) { $EngineRoot = $EngineRootOverride }

$OverridesDir  = Join-Path $Root 'engine-overrides'
$OverridesFile = Join-Path $OverridesDir 'overrides.json'
$OurPolicies   = Join-Path $OverridesDir 'distribution\policies.json'
# Архивы релизов — резервная копия движка на своём диске на случай, если релиз
# будет удалён с GitHub (CloverLabsAI/camoufox уже в архиве, camoufox/camoufox — 404).
# Хранятся рядом с движками (engine\ в git не хранится), не удаляются.
$DownloadDir   = Join-Path $EngineRoot 'archive'
$OldDownloadDir = Join-Path $env:LOCALAPPDATA 'Camoufox\Downloads'
$CfgMarker     = '// ==== engine-overrides'

function Say([string]$Text, [string]$Color = '') {
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

# ---- релизы ------------------------------------------------------------

function Get-Releases {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'camoufox-launcher'; 'Accept' = 'application/vnd.github+json' }
    try { $all = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases?per_page=30" -Headers $headers -TimeoutSec 30 }
    catch { throw "GitHub API недоступен ($Repo): $($_.Exception.Message)" }
    $arch = if ($Arch) { $Arch } elseif ([Environment]::Is64BitOperatingSystem) { 'x86_64' } else { 'i686' }
    foreach ($r in @($all)) {
        if ($r.draft) { continue }
        $asset = @($r.assets) | Where-Object { $_.name -match "^camoufox-(.+)-win\.$([regex]::Escape($arch))\.zip$" } | Select-Object -First 1
        if (-not $asset) { continue }   # font-bundle и прочие служебные релизы
        [void]($asset.name -match "^camoufox-(.+)-win\.$([regex]::Escape($arch))\.zip$")
        $sha = if ($asset.digest -and $asset.digest -like 'sha256:*') { $asset.digest.Substring(7).ToLower() } else { $null }
        [pscustomobject]@{
            Tag = $r.tag_name; Version = $Matches[1]; Pre = [bool]$r.prerelease
            Published = $r.published_at; Asset = $asset.name; Url = $asset.browser_download_url
            Size = [long]$asset.size; Sha256 = $sha; Page = $r.html_url
        }
    }
}

function Get-InstalledVersions {
    @(Get-ChildItem $EngineRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'camoufox.exe') } | ForEach-Object Name)
}

function Format-Size([long]$Bytes) { '{0:N0} МБ' -f ($Bytes / 1MB) }

# ---- загрузка и распаковка ---------------------------------------------

function Get-FileSha256([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower() }

function Save-ReleaseZip($Release) {
    [void][IO.Directory]::CreateDirectory($DownloadDir)
    $zip = Join-Path $DownloadDir $Release.Asset
    # Старое место загрузок: перенести, что там осталось, чтобы не загружать заново.
    $old = Join-Path $OldDownloadDir $Release.Asset
    if (-not (Test-Path $zip) -and (Test-Path $old)) {
        Say "Перенос архива из $OldDownloadDir в $DownloadDir..."
        Move-Item $old $zip
    }
    if ((Test-Path $zip) -and $Release.Sha256) {
        if ((Get-FileSha256 $zip) -eq $Release.Sha256) {
            Say "Архив уже скачан и проверен: $zip" 'DarkGray'
            return $zip
        }
        Say "Архив $zip повреждён (SHA256 не совпадает) — загрузка заново" 'Yellow'
        Remove-Item $zip -Force
    }
    $part = "$zip.part"
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path $curl)) { throw "нет $curl (есть в Windows 10 1803+). Скачайте $($Release.Url) вручную и запустите с -ZipPath" }
    # Один архив загружает один процесс: второй curl в тот же .part испортил бы его.
    try { $lock = [IO.File]::Open("$zip.lock", 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "$($Release.Asset) уже загружается другим процессом (окно или install-engine.cmd). Дождитесь его или остановите" }
    try {
        Say "Загрузка $($Release.Asset) ($(Format-Size $Release.Size))..."
        [string[]]$quiet = if ($NoProgress) { @('-sS') } else { @() }
        & $curl -L --fail --retry 3 --retry-delay 5 @quiet -C - -o $part $Release.Url
        if ($LASTEXITCODE -ne 0) { throw "curl завершился с кодом $LASTEXITCODE; запустите ещё раз — загрузка продолжится с места обрыва" }
        if ((Get-Item $part).Length -ne $Release.Size) {
            throw "размер не совпал: $((Get-Item $part).Length) вместо $($Release.Size). Удалите $part и запустите заново"
        }
        if (Test-Path $zip) { Remove-Item $zip -Force }
        Move-Item $part $zip
    } finally {
        $lock.Dispose()
        Remove-Item "$zip.lock" -Force -ErrorAction SilentlyContinue
    }
    return $zip
}

function Test-ZipHash([string]$Zip, $Release) {
    if (-not $Release -or -not $Release.Sha256) {
        Say 'SHA256 архива не с чем сверить (нет данных о релизе) — проверка пропущена' 'Yellow'
        return
    }
    Say 'Проверка SHA256...'
    $actual = Get-FileSha256 $Zip
    if ($actual -ne $Release.Sha256) {
        Remove-Item $Zip -Force
        throw "SHA256 не совпал: $actual, ожидался $($Release.Sha256). Архив удалён"
    }
    Say "SHA256 совпал: $actual" 'Green'
}

function Expand-EngineZip([string]$Zip, [string]$Target) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $EngineRoot ('.unpack-' + [IO.Path]::GetFileNameWithoutExtension($Zip))
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    Say "Распаковка в $Target..."
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $tmp)
    $source = $tmp
    if (-not (Test-Path (Join-Path $tmp 'camoufox.exe'))) {
        $inner = @(Get-ChildItem $tmp -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'camoufox.exe') })
        if ($inner.Count -ne 1) { Remove-Item $tmp -Recurse -Force; throw 'в архиве нет camoufox.exe' }
        $source = $inner[0].FullName
    }
    Move-Item $source $Target
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
}

# ---- правки ------------------------------------------------------------

function Read-Overrides {
    $raw = (Get-Content $OverridesFile -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
    return ConvertTo-DeepHashtable (ConvertFrom-Json $raw)
}

# Исходная копия файла движка. Создаётся из самого файла, пока он не изменён
# нами. Если в релизе файла нет, рядом остаётся отметка <копия>.none ($null —
# исходного файла нет), чтобы следующий -Apply не принял файл лаунчера за исходный.
# Если файл уже изменён лаунчером, а копии нет (установки до этой отметки), исходный берётся
# из архива релиза в engine\archive\; без архива — честная ошибка вместо порчи.
#   $Entry — путь файла внутри архива релиза, например distribution/policies.json
function Get-StockCopy([string]$Path, [string]$StockPath, [scriptblock]$IsOurs, [string]$EngineDir, [string]$Entry) {
    if (Test-Path -LiteralPath $StockPath) { return $StockPath }
    $none = "$StockPath.none"
    if (Test-Path -LiteralPath $none) { return $null }
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-TextFile $none "В релизе нет ${Entry}: исходного файла нет, $([IO.Path]::GetFileName($Path)) целиком из правок лаунчера.`n"
        return $null
    }
    if (& $IsOurs (Get-Content -LiteralPath $Path -Raw -Encoding UTF8)) {
        $zip = Join-Path $DownloadDir ('camoufox-{0}-win.x86_64.zip' -f (Split-Path $EngineDir -Leaf))
        if (-not (Test-Path -LiteralPath $zip)) {
            throw "$Path уже с правками лаунчера, а исходной копии $([IO.Path]::GetFileName($StockPath)) нет, архива релиза тоже. Переустановите движок (-Force)"
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $item = $archive.Entries | Where-Object { $_.FullName -eq $Entry } | Select-Object -First 1
            if (-not $item) {
                Write-TextFile $none "В релизе нет $Entry (проверено по $([IO.Path]::GetFileName($zip))): исходного файла нет.`n"
                Say "Исходной копии $([IO.Path]::GetFileName($StockPath)) не было: по архиву релиза файла $Entry в нём нет" 'DarkGray'
                return $null
            }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($item, $StockPath)
            Say "Исходная копия $([IO.Path]::GetFileName($StockPath)) восстановлена из архива релиза" 'DarkGray'
            return $StockPath
        } finally { $archive.Dispose() }
    }
    Copy-Item -LiteralPath $Path $StockPath
    return $StockPath
}

function ConvertTo-PrefLiteral($Value) {
    if ($Value -is [bool]) { return $Value.ToString().ToLower() }
    if (Test-Number $Value) { return [string]$Value }
    return (ConvertTo-Json ([string]$Value) -Compress)
}

function Build-CamoufoxCfg([string]$StockText, $Edits) {
    $drop = $Edits['drop']; $set = $Edits['set']
    $found = @{}
    $lines = $StockText.TrimStart([char]0xFEFF) -split "`r?`n"
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        if ($line -match '^\s*(defaultPref|pref|lockPref|sticky_pref)\(\s*["'']([^"'']+)["'']' -and $drop.Contains($Matches[2])) {
            $found[$Matches[2]] = $true
            $out.Add("// [engine-overrides] $line")
        } else { $out.Add($line) }
    }
    $missing = @($drop.Keys | Where-Object { -not $found[$_] })
    $out.Add('')
    $out.Add("$CfgMarker =====================================================")
    $out.Add('// Собрано launcher\install-engine.ps1 из camoufox.cfg.stock и')
    $out.Add('// engine-overrides\overrides.json. Строки с пометкой [engine-overrides]')
    $out.Add('// выше закомментированы нами (причины — в overrides.json). Править')
    $out.Add('// overrides.json, затем install-engine.cmd -Apply.')
    foreach ($name in $set.Keys) {
        $entry = $set[$name]
        $why = if ($entry['why']) { ' // ' + $entry['why'] } else { '' }
        $out.Add(('defaultPref({0}, {1});{2}' -f (ConvertTo-Json $name -Compress), (ConvertTo-PrefLiteral $entry['value']), $why))
    }
    return [pscustomobject]@{ Text = ($out -join "`n"); Missing = $missing }
}

function Build-Policies($StockDoc, $Remove, $Ours) {
    $doc = if ($StockDoc) { $StockDoc } else { [ordered]@{ policies = [ordered]@{} } }
    if ($doc['policies'] -isnot [System.Collections.IDictionary]) { $doc['policies'] = [ordered]@{} }
    $absent = @()
    foreach ($key in $Remove.Keys) {
        if ($doc['policies'].Contains($key)) { $doc['policies'].Remove($key) } else { $absent += $key }
    }
    Merge-Deep $doc $Ours
    $doc['__COMMENT__ engine-overrides'] = 'Собрано launcher\install-engine.ps1 из policies.stock.json и engine-overrides\. Не править здесь.'
    return [pscustomobject]@{ Doc = $doc; Absent = $absent }
}

function Write-TextFile([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

# uBlock Origin из релиза -> addons\ublock-origin (лаунчер устанавливает его в профили).
# Подпись обязательна: Firefox удаляет из профиля расширение, не совпадающее с
# подписью, поэтому версия из релиза берётся, только если после отката известных
# правок Camoufox (Repair-AddonSignature) она подписана; иначе остаётся прежняя.
function Update-ProjectUblock([string]$EngineDir) {
    $ubo = Join-Path $EngineDir 'addons\UBO'
    $manifest = Join-Path $ubo 'manifest.json'
    $ours = Join-Path $AddonsDir 'ublock-origin'
    $oursManifest = Join-Path $ours 'manifest.json'
    $old = if (Test-Path $oursManifest) { [version](Get-Content $oursManifest -Raw -Encoding UTF8 | ConvertFrom-Json).version } else { $null }
    if ($old) {
        # Своя копия могла прийти испорченной из прошлых версий лаунчера.
        $own = Repair-AddonSignature $ours
        foreach ($f in $own.Fixed) { Say "uBlock Origin $old (addons\ublock-origin): восстановлен подписанный $f" }
        if ($own.Problems.Count) { Say ("WARN: uBlock Origin $old в addons\ublock-origin не сходится с подписью: " + ((@($own.Problems) | Select-Object -First 3) -join '; ')) 'Yellow' }
    }
    if (-not (Test-Path $manifest)) { return }
    $new = [version](Get-Content $manifest -Raw -Encoding UTF8 | ConvertFrom-Json).version
    if ($old -and $old -ge $new -and -not $own.Problems.Count) { return }

    # Сначала проверяем копию из релиза рядом, свою папку трогаем, только если она годится.
    $staging = Join-Path $AddonsDir ('.ublock-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($AddonsDir)
    Copy-Item $ubo $staging -Recurse
    try {
        $check = Repair-AddonSignature $staging
        foreach ($f in $check.Fixed) { Say "uBlock Origin ${new}: Camoufox изменяет $f, это нарушает подпись — восстановлен подписанный файл (автообновление фильтров отключает политика лаунчера)" }
        if ($check.Problems.Count) {
            Say ("WARN: uBlock Origin $new из релиза не совпадает с подписью (" + ((@($check.Problems) | Select-Object -First 3) -join '; ') + '): Firefox его удалит, ' + $(if ($old) { "остаётся $old" } else { 'в addons\ не копируется' })) 'Yellow'
            return
        }
        if ($old) { Remove-Item $ours -Recurse -Force; Say "uBlock Origin: $old -> $new (addons\ublock-origin)" }
        else { Say "uBlock Origin $new -> addons\ublock-origin" }
        Move-Item $staging $ours
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    }
}

# Get-OverridesHash (camoufox-core.ps1) пишется в engine-overrides.stamp: лаунчер
# сравнивает его с текущим и напоминает про -Apply, если engine-overrides\ поменялись.
function Set-EngineOverrides([string]$EngineDir) {
    $edits = Read-Overrides
    $warnings = @()

    $cfg = Join-Path $EngineDir 'camoufox.cfg'
    $cfgStock = Get-StockCopy $cfg "$cfg.stock" { param($t) $t.Contains($CfgMarker) } $EngineDir 'camoufox.cfg'
    if (-not $cfgStock) { throw "нет $cfg" }
    $built = Build-CamoufoxCfg (Get-Content -LiteralPath $cfgStock -Raw -Encoding UTF8) $edits['camoufox.cfg']
    Write-TextFile $cfg $built.Text
    foreach ($m in $built.Missing) { $warnings += "camoufox.cfg: строки $m в исходном файле нет — правка не нужна или имя изменилось" }

    $dist = Join-Path $EngineDir 'distribution'
    [void][IO.Directory]::CreateDirectory($dist)
    $pol = Join-Path $dist 'policies.json'
    $polStock = Get-StockCopy $pol (Join-Path $dist 'policies.stock.json') { param($t) $t.Contains('__COMMENT__ engine-overrides') } $EngineDir 'distribution/policies.json'
    $stockDoc = if ($polStock) { ConvertTo-DeepHashtable (ConvertFrom-Json ((Get-Content -LiteralPath $polStock -Raw -Encoding UTF8).TrimStart([char]0xFEFF))) } else { $null }
    if (-not $polStock) { $warnings += 'в релизе нет distribution\policies.json — устанавливается только файл лаунчера' }
    $ours = ConvertTo-DeepHashtable (ConvertFrom-Json ((Get-Content $OurPolicies -Raw -Encoding UTF8).TrimStart([char]0xFEFF)))
    $policies = Build-Policies $stockDoc $edits['policies.json']['remove'] $ours
    Write-TextFile $pol (Format-JsonText (ConvertTo-Json $policies.Doc -Depth 30 -Compress))
    if ($polStock) { foreach ($k in $policies.Absent) { $warnings += "policies.json: ключа $k в исходном файле нет" } }

    Update-ProjectUblock $EngineDir
    Write-TextFile (Join-Path $EngineDir 'engine-overrides.stamp') (Get-OverridesHash)
    foreach ($w in $warnings) { Say "WARN: $w" 'Yellow' }
    Say "Правки наложены: $EngineDir" 'Green'
}

# ---- режимы ------------------------------------------------------------

try {
    if ($List -and $Json) {
        $rows = @(Get-Releases | ForEach-Object {
            [ordered]@{ version = $_.Version; pre = $_.Pre; published = $_.Published; size = $_.Size; asset = $_.Asset; sha256 = $_.Sha256; page = $_.Page }
        })
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
        [Console]::Out.Write((ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress))
        exit 0
    }
    if ($List) {
        $installed = Get-InstalledVersions
        Say "Установлено в $EngineRoot`: $(if ($installed) { $installed -join ', ' } else { 'ничего' })"
        Say "Релизы $Repo`:"
        foreach ($r in Get-Releases) {
            $mark = if ($installed -contains $r.Version) { '  [установлен]' } else { '' }
            Say ('  {0,-22} {1:yyyy-MM-dd} {2,10}{3}{4}' -f $r.Version, [datetime]$r.Published, (Format-Size $r.Size), $(if ($r.Pre) { '  пререлиз' } else { '' }), $mark)
        }
        exit 0
    }

    if ($Use) {
        $name = $Use.TrimStart('v')
        if (-not (Test-Path (Join-Path $EngineRoot "$name\camoufox.exe"))) { throw "версия $name не установлена. Установлено: $((Get-InstalledVersions) -join ', ')" }
        Set-ActiveEngine $name
        Say "Основной движок: $name" 'Green'
        exit 0
    }

    if ($Apply) {
        $dir = if ($Engine) { if ([IO.Path]::IsPathRooted($Engine)) { $Engine } else { Join-Path $EngineRoot $Engine } } else { Split-Path (Resolve-EngineExe) }
        if (-not (Test-Path (Join-Path $dir 'camoufox.exe'))) { throw "движок не найден: $dir. Сначала install-engine.cmd" }
        Set-EngineOverrides $dir
        exit 0
    }

    $release = $null
    if ($ZipPath) {
        if (-not (Test-Path -LiteralPath $ZipPath)) { throw "нет файла $ZipPath" }
        $name = [IO.Path]::GetFileName($ZipPath)
        if ($name -notmatch '^camoufox-(.+)-win\.(x86_64|i686)\.zip$') { throw "имя архива не похоже на релиз Camoufox под Windows: $name" }
        $version = $Matches[1]
        try { $release = @(Get-Releases) | Where-Object { $_.Asset -eq $name } | Select-Object -First 1 }
        catch { Say "WARN: $($_.Exception.Message)" 'Yellow' }
    } else {
        $releases = @(Get-Releases)
        if ($Version) {
            $want = $Version.TrimStart('v')
            $release = $releases | Where-Object { $_.Version -eq $want } | Select-Object -First 1
            if (-not $release) { throw "релиз $Version не найден среди последних 30 ($Repo). Список: -List" }
        } else {
            $release = $releases | Where-Object { $Pre -or -not $_.Pre } | Select-Object -First 1
            if (-not $release) { throw "в $Repo нет релизов под Windows" }
        }
        $version = $release.Version
    }

    if ($ArchiveOnly) {
        if ($ZipPath) { throw '-ArchiveOnly загружает релиз; с -ZipPath скопируйте архив в engine\archive\' }
        $zip = Save-ReleaseZip $release
        Test-ZipHash $zip $release
        Say "Архив $version сохранён: $zip" 'Green'
        exit 0
    }

    $target = Join-Path $EngineRoot $version
    if (Test-Path $target) {
        if (-not $Force) {
            Say "Версия $version уже установлена: $target" 'Yellow'
            Say 'Наложить правки заново: -Apply; переустановить: -Force'
            exit 0
        }
        Say "Удаление старой установки $target"
        Remove-Item $target -Recurse -Force
    }
    [void][IO.Directory]::CreateDirectory($EngineRoot)
    # Какой движок был основным до установки: новая версия его не подменяет
    # (личности могли проверяться на нём), переключение — -Use или в окне.
    $before = Get-ActiveEngineName

    $zip = if ($ZipPath) { (Resolve-Path -LiteralPath $ZipPath).Path } else { Save-ReleaseZip $release }
    Test-ZipHash $zip $release
    Expand-EngineZip $zip $target
    Set-EngineOverrides $target

    Say "Готово: Camoufox $version в $target" 'Green'
    if ($before -and $before -ne $version) {
        Set-ActiveEngine $before
        Say "Основным остаётся $before. Переключить на новый: install-engine.cmd -Use $version (или в окне, раздел «Движок»)" 'Yellow'
    } else { Say "Основной движок: $version" }
    if (-not $ZipPath) { Say "Архив сохранён как резервная копия: $zip" 'DarkGray' }
    exit 0
} catch {
    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")
    exit 1
}
