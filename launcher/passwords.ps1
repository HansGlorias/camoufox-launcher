#Requires -Version 5.1
<#
    Сохранённые пароли браузера по личностям: просмотр, добавление, правка, удаление
    и экспорт. Изменение — только при закрытом браузере личности, через read-logins.ps1
    -Write (тот же формат logins.db, что у браузера).

    Браузер личности сохраняет пароли в своём профиле, как Firefox: logins.db (Firefox
    13x и новее) или logins.json (прежние версии), ключ — в key4.db. Расшифровка —
    отдельным процессом read-logins.ps1 через nss3.dll движка: окно не загружает NSS и
    не удерживает файлы движка.

    Без расшифровки (быстро, для карточки) читаются число записей и сайты: адреса
    сайтов не зашифрованы, логин и пароль — зашифрованы.

    Экспорт: .xlsx (Excel, лист «Пароли» и, если есть, лист «2FA»), .csv (столбцы как
    у экспорта Firefox — для импорта в менеджер паролей или другой браузер), .json.
    Файл экспорта содержит пароли открытым текстом.
    Подключается точкой в конце camoufox-core.ps1.
#>

$LoginsReaderScript = Join-Path $PSScriptRoot 'read-logins.ps1'
$LoginsReaderTimeoutSec = 120

# 64-разрядный powershell.exe: nss3.dll движка 64-разрядная, а окно может работать
# в 32-разрядном процессе.
function Get-Powershell64 {
    $sysnative = Join-Path $env:windir 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
    if (-not [Environment]::Is64BitProcess -and (Test-Path -LiteralPath $sysnative)) { return $sysnative }
    return Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

function Get-LoginsEngineDir {
    $exe = if ($script:ExePath) { $script:ExePath } else { Resolve-EngineExe }
    $dir = Split-Path $exe
    if (-not $dir -or -not (Test-Path -LiteralPath (Join-Path $dir 'nss3.dll'))) {
        throw 'движок не установлен: для расшифровки паролей нужна nss3.dll из папки движка (раздел «Движок»)'
    }
    return $dir
}

# Запуск read-logins.ps1; возвращает разобранный JSON из stdout.
function Invoke-LoginsReader([string[]]$Dirs, [string[]]$EncryptStrings) {
    $engine = Get-LoginsEngineDir
    $b64 = { param($v) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($v) -Compress))) }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Engine "{1}" -Dirs {2}' -f $LoginsReaderScript, $engine, (& $b64 $Dirs)
    if ($EncryptStrings) { $argLine += ' -Encrypt ' + (& $b64 $EncryptStrings) }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-Powershell64
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit($LoginsReaderTimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        throw "расшифровка паролей не завершилась за $LoginsReaderTimeoutSec с"
    }
    $text = $outTask.Result
    if (-not $text) {
        $err = ($errTask.Result -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' '
        throw "расшифровка паролей завершилась без результата (код $($p.ExitCode)): $err"
    }
    # ConvertFrom-Json в PowerShell 5.1 возвращает массив одним объектом.
    $parsed = ConvertFrom-Json $text
    if ($parsed -is [array]) { return @($parsed | ForEach-Object { $_ }) }
    return $parsed
}

# Пары { Dir; Logins; Error } по каждому профилю. Профили без logins.json в
# дочерний процесс не передаются.
function Read-BrowserLogins([string[]]$Dirs) {
    $result = [ordered]@{}
    $todo = @()
    foreach ($d in @($Dirs | Where-Object { $_ } | Select-Object -Unique)) {
        $result[$d] = [pscustomobject]@{ Dir = $d; Logins = @(); Error = $null }
        if ((Test-Path -LiteralPath (Join-Path $d 'logins.db')) -or (Test-Path -LiteralPath (Join-Path $d 'logins.json'))) { $todo += $d }
    }
    if (-not $todo.Count) { return $result }
    try { $data = @(Invoke-LoginsReader $todo) }
    catch { foreach ($d in $todo) { $result[$d].Error = $_.Exception.Message }; return $result }
    foreach ($item in $data) {
        $r = $result[[string]$item.dir]
        if (-not $r) { continue }
        $r.Logins = @($item.logins)
        $r.Error = $item.error
    }
    return $result
}

# ---- изменение паролей ----------------------------------------------------

# Изменения в logins.db профиля: @( @{ op = 'add'|'update'|'remove'; guid; origin; httpRealm;
# username; password } ). Пароли передаются дочернему процессу через stdin.
# Возвращает { keyCreated; results }; ошибка — исключение с текстом.
function Invoke-LoginsWriter([string]$Dir, $Ops) {
    $engine = Get-LoginsEngineDir
    $dirs = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($Dir) -Compress)))
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($Ops) -Compress -Depth 4)))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-Powershell64
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Engine "{1}" -Dirs {2} -Write' -f $LoginsReaderScript, $engine, $dirs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $p.StandardInput.Write($payload)
    $p.StandardInput.Close()
    if (-not $p.WaitForExit($LoginsReaderTimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        throw "запись пароля не завершилась за $LoginsReaderTimeoutSec с"
    }
    $text = $outTask.Result
    if (-not $text) {
        $err = ($errTask.Result -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' '
        throw "запись пароля завершилась без результата (код $($p.ExitCode)): $err"
    }
    $res = ConvertFrom-Json $text
    if ($res.error) { throw [string]$res.error }
    return $res
}

# Адрес сайта для записи пароля: «outlook.com», «https://login.live.com/login.srf» ->
# «https://outlook.com», «https://login.live.com». Браузер подставляет пароль на страницах
# с тем же адресом (схема, домен и порт).
function ConvertTo-LoginOrigin([string]$Text) {
    $t = ([string]$Text).Trim()
    if (-not $t) { throw 'укажите сайт: адрес страницы входа или домен, например login.live.com' }
    if ($t -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $t = 'https://' + $t }
    $u = $null
    if (-not [Uri]::TryCreate($t, [UriKind]::Absolute, [ref]$u) -or -not $u.Host -or $u.Scheme -notin @('http', 'https')) {
        throw "«$Text» — не адрес сайта: нужен домен или адрес вида https://example.com"
    }
    if ($u.Host -notmatch '\.' -and $u.Host -ne 'localhost') { throw "«$Text» — не адрес сайта: в домене нет точки" }
    $origin = $u.Scheme + '://' + $u.IdnHost.ToLowerInvariant()
    if (-not $u.IsDefaultPort) { $origin += ':' + $u.Port }
    return $origin
}

# Папка профиля браузера личности для изменения паролей; браузер должен быть закрыт.
function Get-LoginsEditDir([string]$Name) {
    if (-not (Test-Path -LiteralPath (Get-IdentityPath $Name))) { throw "личности '$Name' нет" }
    $b = Get-IdentityBrowserDir $Name
    if (-not $b.Path) { throw "у личности «$Name» нет собственного профиля браузера: пароли изменяются только в нём" }
    if (-not (Test-Path -LiteralPath $b.Path)) { throw "профиль браузера личности «$Name» ещё не создан: запустите браузер один раз и закройте его" }
    if (Test-BrowserProfileInUse $b.Path) { throw "браузер личности «$Name» открыт: закройте его, затем повторите. Просмотр и копирование паролей работают и при открытом браузере" }
    return $b.Path
}

# Новая запись пароля в профиле личности. Возвращает guid записи.
function Add-IdentityLogin([string]$Name, [string]$Site, [string]$Username, [string]$Password, [string]$HttpRealm) {
    $origin = ConvertTo-LoginOrigin $Site
    if (-not $Password) { throw 'пароль пуст: браузер не сохраняет записи без пароля' }
    $dir = Get-LoginsEditDir $Name
    $op = @{ op = 'add'; origin = $origin; username = [string]$Username; password = $Password }
    if ($HttpRealm) { $op.httpRealm = $HttpRealm }
    $res = Invoke-LoginsWriter $dir @($op)
    return [string]@($res.results)[0].guid
}

# Правка записи: $Site, $Username, $Password — $null оставляет прежнее значение
# (пустой логин — допустим, пустой пароль — нет).
function Set-IdentityLogin([string]$Name, [string]$Guid, $Site, $Username, $Password) {
    if (-not $Guid) { throw 'не указана запись (guid)' }
    $op = @{ op = 'update'; guid = $Guid }
    if ($null -ne $Site) { $op.origin = ConvertTo-LoginOrigin $Site }
    if ($null -ne $Username) { $op.username = [string]$Username }
    if ($null -ne $Password) {
        if (-not $Password) { throw 'пароль пуст: браузер не сохраняет записи без пароля' }
        $op.password = [string]$Password
    }
    $dir = Get-LoginsEditDir $Name
    [void](Invoke-LoginsWriter $dir @($op))
}

function Remove-IdentityLogin([string]$Name, [string]$Guid) {
    if (-not $Guid) { throw 'не указана запись (guid)' }
    $dir = Get-LoginsEditDir $Name
    [void](Invoke-LoginsWriter $dir @(@{ op = 'remove'; guid = $Guid }))
}

# Короткий номер записи для командной строки: первые 8 знаков guid.
function Format-LoginId([string]$Guid) { $g = $Guid.Trim('{', '}'); if ($g.Length -gt 8) { return $g.Substring(0, 8) }; return $g }

# Запись пароля личности по ссылке из командной строки: guid, его начало (от 4 знаков,
# как в -Passwords) или сайт, если на нём одна запись.
function Resolve-IdentityLogin([string]$Name, [string]$Ref) {
    $ref = ([string]$Ref).Trim()
    if (-not $ref) { throw 'укажите запись: номер из -Passwords -Profile или сайт' }
    $res = Get-IdentityLogins (Get-LoginTargets @($Name))
    if ($res.Errors.Count) { throw ($res.Errors -join '; ') }
    $rows = @($res.Rows)
    $id = $ref.Trim('{', '}')
    $hit = @($rows | Where-Object { $_.Guid.Trim('{', '}') -ieq $id })
    if (-not $hit.Count -and $id.Length -ge 4 -and $id -match '^[0-9a-fA-F-]+$') { $hit = @($rows | Where-Object { $_.Guid.Trim('{', '}').StartsWith($id, [StringComparison]::OrdinalIgnoreCase) }) }
    if (-not $hit.Count) {
        $siteHost = $null
        try { $siteHost = Get-LoginHost (ConvertTo-LoginOrigin $ref) } catch { }
        if ($siteHost) { $hit = @($rows | Where-Object { $_.Host -ieq $siteHost }) }
    }
    if (-not $hit.Count) { throw "у личности «$Name» нет записи «$ref» (список: -Passwords -Profile $Name)" }
    if ($hit.Count -gt 1) {
        throw ("«$ref» — записей несколько, укажите номер: " + (@($hit | ForEach-Object { "$(Format-LoginId $_.Guid) ($($_.Host)$(if ($_.Username) { ' · ' + $_.Username }))" }) -join ', '))
    }
    return $hit[0]
}

# Случайный пароль: буквы обоих регистров, цифры и знаки, хотя бы по одному из каждой
# группы (требование большинства сайтов). Без похожих знаков (0/O, 1/l/I).
function New-RandomPassword([int]$Length = 16) {
    if ($Length -lt 8) { $Length = 8 }
    $groups = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#$%&*+-=?@_')
    $all = -join $groups
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    # Случайное число 0..n-1 без смещения: значения за последним полным кругом отбрасываются.
    $below = {
        param([int]$n)
        $b = New-Object byte[] 4
        $limit = [uint32]::MaxValue - ([uint32]::MaxValue % [uint32]$n)
        do { $rng.GetBytes($b); $v = [BitConverter]::ToUInt32($b, 0) } while ($v -ge $limit)
        [int]($v % [uint32]$n)
    }
    try {
        $chars = New-Object System.Collections.Generic.List[char]
        foreach ($g in $groups) { $chars.Add($g[(& $below $g.Length)]) }
        while ($chars.Count -lt $Length) { $chars.Add($all[(& $below $all.Length)]) }
        # Перемешивание (Фишер — Йетс), чтобы группы не стояли в начале.
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = & $below ($i + 1)
            $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
        }
        return -join $chars
    } finally { $rng.Dispose() }
}

# Зашифровать строки ключом профиля (создаётся, если его нет). Для тестов:
# подготовка logins.json в формате Firefox.
function Protect-BrowserStrings([string]$Dir, [string[]]$Strings) {
    $res = Invoke-LoginsReader @($Dir) $Strings
    if ($res.error) { throw $res.error }
    return @($res.items)
}

# Файл паролей профиля: logins.db (Firefox 13x+) или logins.json (прежние версии);
# есть оба — более новый (как в read-logins.ps1). $null — паролей нет.
function Get-LoginsStoreFile([string]$Dir) {
    if (-not $Dir) { return $null }
    $db = Get-Item -LiteralPath (Join-Path $Dir 'logins.db') -ErrorAction SilentlyContinue
    $json = Get-Item -LiteralPath (Join-Path $Dir 'logins.json') -ErrorAction SilentlyContinue
    if ($db -and $json) { if ($json.LastWriteTimeUtc -gt $db.LastWriteTimeUtc) { return $json }; return $db }
    if ($db) { return $db }
    return $json
}

# Адреса сайтов из logins.db без NSS: SQLite Windows (winsqlite3.dll), только чтение
# без блокировок (immutable) — файл открытого браузера не задерживается.
if (-not ('CamoufoxLoginsDb' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class CamoufoxLoginsDb {
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_open_v2(byte[] f, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr st, IntPtr tail);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_step(IntPtr st);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern IntPtr sqlite3_column_text(IntPtr st, int i);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_column_bytes(IntPtr st, int i);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_finalize(IntPtr st);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_close(IntPtr db);
    [DllImport("winsqlite3", CallingConvention = CallingConvention.Winapi)] static extern IntPtr sqlite3_errmsg(IntPtr db);
    const int SQLITE_OPEN_READONLY = 1, SQLITE_OPEN_URI = 0x40;
    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    public static List<string> Origins(string path) {
        string uri = "file:///" + Uri.EscapeUriString(path.Replace('\\', '/')).Replace("?", "%3F").Replace("#", "%23") + "?immutable=1";
        IntPtr db;
        int rc = sqlite3_open_v2(Z(uri), out db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, IntPtr.Zero);
        if (rc != 0) { if (db != IntPtr.Zero) sqlite3_close(db); throw new Exception("logins.db не открыт (SQLite " + rc + ")"); }
        try {
            IntPtr st;
            string sql = "SELECT origin FROM loginsL WHERE is_deleted = 0 UNION ALL SELECT origin FROM loginsM WHERE is_overridden = 0";
            if (sqlite3_prepare_v2(db, Z(sql), -1, out st, IntPtr.Zero) != 0) throw new Exception("logins.db: " + Marshal.PtrToStringAnsi(sqlite3_errmsg(db)));
            var list = new List<string>();
            try {
                while (sqlite3_step(st) == 100) {
                    int n = sqlite3_column_bytes(st, 0);
                    byte[] b = new byte[n];
                    if (n > 0) Marshal.Copy(sqlite3_column_text(st, 0), b, 0, n);
                    list.Add(Encoding.UTF8.GetString(b));
                }
            } finally { sqlite3_finalize(st); }
            return list;
        } finally { sqlite3_close(db); }
    }
}
'@
}

# Без расшифровки: число записей и сайты. Error — файл не читается.
function Get-LoginsFileInfo([string]$Dir) {
    $info = [pscustomobject]@{ Count = 0; Hosts = @(); Error = $null }
    $file = Get-LoginsStoreFile $Dir
    if (-not $file) { return $info }
    $origins = @()
    if ($file.Name -eq 'logins.db') {
        try { $origins = @([CamoufoxLoginsDb]::Origins($file.FullName)) }
        catch { $info.Error = $_.Exception.InnerException.Message; if (-not $info.Error) { $info.Error = $_.Exception.Message }; return $info }
    } else {
        try { $doc = ConvertFrom-Json ([IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)) }
        catch { $info.Error = "logins.json не читается: $($_.Exception.Message)"; return $info }
        $origins = @($doc.logins | Where-Object { $_ } | ForEach-Object { [string]$_.hostname })
    }
    $info.Count = $origins.Count
    $info.Hosts = @($origins | ForEach-Object { Get-LoginHost $_ } | Select-Object -Unique)
    return $info
}

# «https://www.claude.ai:8443» -> «claude.ai:8443»; не адрес — как есть.
function Get-LoginHost([string]$Url) {
    if (-not $Url) { return '' }
    $u = $null
    if ([Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u) -and $u.Host) {
        $h = $u.Host -replace '^www\.', ''
        if (-not $u.IsDefaultPort) { $h += ':' + $u.Port }
        return $h
    }
    return $Url
}

function ConvertFrom-LoginTime($Ms) {
    if ($null -eq $Ms -or [double]$Ms -le 0) { return $null }
    return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$Ms).LocalDateTime
}

# Имена личностей: одна ($Profile), папка ($Folder, '' — без папки) или все ($null).
function Get-ScopeIdentityNames([string]$Profile, $Folder) {
    $all = @(Get-ChildItem -LiteralPath $ProfilesDir -Filter *.json -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName } | Sort-Object)
    if ($Profile) {
        if ($all -cnotcontains $Profile) { throw "личности '$Profile' нет" }
        return @($Profile)
    }
    if ($null -eq $Folder) { return $all }
    $want = ConvertTo-FolderName ([string]$Folder)
    $map = Get-IdentityFolders
    # Папка — вместе с вложенными; '' — только личности без папки.
    return @($all | Where-Object {
        $f = if ($map.Contains($_)) { $map[$_] } else { '' }
        if ($want) { Test-FolderWithin $f $want } else { -not $f }
    })
}

# Лёгкие сводки для чтения паролей: имя и папка профиля браузера (без проверки личности).
function Get-LoginTargets([string[]]$Names) {
    return @(foreach ($n in $Names) {
        $b = Get-IdentityBrowserDir $n
        [pscustomobject]@{ Name = $n; BrowserDataDir = $(if ($b.Path) { $b.Path } else { $null }) }
    })
}

# Строки паролей по личностям ($Summaries — сводки Get-ProfileSummary или Get-LoginTargets):
# Rows — Identity, Folder, Url, Host, Username, Password, HttpRealm, FormAction, Guid,
# Created, LastUsed, Changed, TimesUsed; Errors — «личность: текст»; Checked — сколько
# профилей просмотрено.
function Get-IdentityLogins($Summaries) {
    $folders = Get-IdentityFolders
    $byDir = [ordered]@{}
    foreach ($s in @($Summaries)) { if ($s.BrowserDataDir) { $byDir[$s.BrowserDataDir] = $s } }
    $read = Read-BrowserLogins @($byDir.Keys)
    $rows = New-Object System.Collections.ArrayList
    $errors = @()
    foreach ($dir in $byDir.Keys) {
        $s = $byDir[$dir]
        $r = $read[$dir]
        if ($r.Error) { $errors += "$($s.Name): $($r.Error)" }
        foreach ($l in @($r.Logins)) {
            [void]$rows.Add([pscustomobject]@{
                Identity = $s.Name
                Folder = $(if ($folders.Contains($s.Name)) { $folders[$s.Name] } else { '' })
                Url = [string]$l.hostname; Host = Get-LoginHost ([string]$l.hostname)
                Username = [string]$l.username; Password = [string]$l.password
                HttpRealm = $(if ($l.httpRealm) { [string]$l.httpRealm } else { '' })
                FormAction = $(if ($l.formSubmitURL) { [string]$l.formSubmitURL } else { '' })
                Guid = [string]$l.guid
                Created = ConvertFrom-LoginTime $l.timeCreated
                LastUsed = ConvertFrom-LoginTime $l.timeLastUsed
                Changed = ConvertFrom-LoginTime $l.timePasswordChanged
                TimesUsed = $(if ($null -ne $l.timesUsed) { [int]$l.timesUsed } else { 0 })
            })
        }
    }
    $sorted = @($rows | Sort-Object Identity, Host, Username)
    return [pscustomobject]@{ Rows = $sorted; Errors = $errors; Checked = $byDir.Count }
}

function Format-LoginTime($Date) { if ($Date) { return $Date.ToString('yyyy-MM-dd HH:mm') } else { return '' } }

# ---- экспорт -----------------------------------------------------------

$LoginExportFormats = [ordered]@{
    xlsx = 'Excel (*.xlsx)|*.xlsx'
    csv  = 'CSV, формат экспорта Firefox (*.csv)|*.csv'
    json = 'JSON (*.json)|*.json'
}

# Экспорт строк паролей (и, если переданы, записей 2FA с секретами) в файл по
# расширению. Возвращает число записанных строк паролей.
function Export-IdentityLogins($Rows, [string]$Path, $TotpRows) {
    $ext = ([IO.Path]::GetExtension($Path)).TrimStart('.').ToLowerInvariant()
    if (-not $LoginExportFormats.Contains($ext)) { throw "формат «.$ext» не поддерживается: .xlsx, .csv или .json" }
    $rows = @($Rows)
    $totp = @($TotpRows | Where-Object { $_ })
    $dir = Split-Path $Path
    if ($dir) { [void][IO.Directory]::CreateDirectory($dir) }
    switch ($ext) {
        'json' {
            $doc = [ordered]@{
                exported = (Get-Date).ToString('s')
                logins = @($rows | ForEach-Object {
                    [ordered]@{
                        identity = $_.Identity; folder = $_.Folder; url = $_.Url; username = $_.Username; password = $_.Password
                        httpRealm = $_.HttpRealm; formActionOrigin = $_.FormAction; guid = $_.Guid
                        created = (Format-LoginTime $_.Created); lastUsed = (Format-LoginTime $_.LastUsed)
                        passwordChanged = (Format-LoginTime $_.Changed); timesUsed = $_.TimesUsed
                    }
                })
            }
            if ($totp.Count) {
                $doc['totp'] = @($totp | ForEach-Object {
                    [ordered]@{ identity = $_.Identity; folder = $_.Folder; site = $_.Site; account = $_.Account; otpauth = $_.Uri; added = $_.Added }
                })
            }
            [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $doc -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        }
        'csv' {
            # Столбцы и порядок — как у экспорта паролей Firefox; identity и folder в конце
            # (импорт Firefox и менеджеров паролей лишние столбцы пропускает).
            $lines = New-Object System.Collections.Generic.List[string]
            $lines.Add('"url","username","password","httpRealm","formActionOrigin","guid","timeCreated","timeLastUsed","timePasswordChanged","identity","folder"')
            foreach ($r in $rows) {
                $ms = { param($d) if ($d) { [string]([DateTimeOffset]::new($d).ToUnixTimeMilliseconds()) } else { '' } }
                $cells = @($r.Url, $r.Username, $r.Password, $r.HttpRealm, $r.FormAction, $r.Guid, (& $ms $r.Created), (& $ms $r.LastUsed), (& $ms $r.Changed), $r.Identity, $r.Folder)
                $lines.Add((@($cells | ForEach-Object { '"' + ([string]$_).Replace('"', '""') + '"' }) -join ','))
            }
            [IO.File]::WriteAllText($Path, ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        }
        'xlsx' {
            $sheets = @(@{
                Name = 'Пароли'
                Headers = @('Личность', 'Папка', 'Сайт', 'Логин', 'Пароль', 'Адрес', 'Изменён', 'Последнее использование', 'Создан')
                Widths = @(18, 14, 24, 28, 22, 34, 17, 17, 17)
                Rows = @($rows | ForEach-Object { , @($_.Identity, $_.Folder, $_.Host, $_.Username, $_.Password, $_.Url, (Format-LoginTime $_.Changed), (Format-LoginTime $_.LastUsed), (Format-LoginTime $_.Created)) })
            })
            if ($totp.Count) {
                $sheets += @{
                    Name = '2FA'
                    Headers = @('Личность', 'Папка', 'Сайт', 'Учётная запись', 'Секрет', 'Ссылка otpauth', 'Добавлена')
                    Widths = @(18, 14, 24, 28, 36, 60, 17)
                    Rows = @($totp | ForEach-Object { , @($_.Identity, $_.Folder, $_.Site, $_.Account, $_.Secret, $_.Uri, $_.Added) })
                }
            }
            Write-XlsxFile $Path $sheets
        }
    }
    return $rows.Count
}

# ---- xlsx без Office ----------------------------------------------------

function ConvertTo-XmlText([string]$Text) {
    if ($null -eq $Text) { return '' }
    # Управляющие символы XML 1.0 не допускает.
    $clean = [regex]::Replace($Text, '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    return [Security.SecurityElement]::Escape($clean)
}

function Get-XlsxColumn([int]$Index) {
    $name = ''
    $n = $Index + 1
    while ($n -gt 0) { $m = ($n - 1) % 26; $name = [char](65 + $m) + $name; $n = [int][Math]::Floor(($n - 1) / 26) }
    return $name
}

# Книга Excel из листов @{ Name; Headers; Rows (массив массивов строк); Widths }.
# Все значения — текст (inline strings): пароль вида «=1+1» не становится формулой.
# Заголовок полужирный и закреплён, на нём фильтр.
function Write-XlsxFile([string]$Path, $Sheets) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $sheets = @($Sheets)
    $files = [ordered]@{}
    $ct = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>' +
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>' +
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
    $wbSheets = ''; $wbRels = ''; $defined = ''
    for ($i = 0; $i -lt $sheets.Count; $i++) {
        $n = $i + 1
        $ct += "<Override PartName=`"/xl/worksheets/sheet$n.xml`" ContentType=`"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml`"/>"
        $sheetName = ConvertTo-XmlText ([string]$sheets[$i].Name)
        $wbSheets += "<sheet name=`"$sheetName`" sheetId=`"$n`" r:id=`"rId$n`"/>"
        $wbRels += "<Relationship Id=`"rId$n`" Type=`"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet`" Target=`"worksheets/sheet$n.xml`"/>"
        $headers = @($sheets[$i].Headers)
        $rows = @($sheets[$i].Rows)
        $lastCol = Get-XlsxColumn ($headers.Count - 1)
        $ref = "A1:$lastCol$($rows.Count + 1)"
        $defined += "<definedName name=`"_xlnm._FilterDatabase`" localSheetId=`"$i`" hidden=`"1`">'$sheetName'!`$A`$1:`$$lastCol`$$($rows.Count + 1)</definedName>"
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">')
        [void]$sb.Append('<sheetViews><sheetView workbookViewId="0"' + $(if ($i -eq 0) { ' tabSelected="1"' } else { '' }) + '><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>')
        $widths = @($sheets[$i].Widths)
        if ($widths.Count) {
            [void]$sb.Append('<cols>')
            for ($c = 0; $c -lt $widths.Count; $c++) { [void]$sb.AppendFormat('<col min="{0}" max="{0}" width="{1}" customWidth="1"/>', ($c + 1), $widths[$c]) }
            [void]$sb.Append('</cols>')
        }
        [void]$sb.Append('<sheetData>')
        $all = @(, $headers) + $rows
        for ($r = 0; $r -lt $all.Count; $r++) {
            [void]$sb.AppendFormat('<row r="{0}">', ($r + 1))
            $cells = @($all[$r])
            for ($c = 0; $c -lt $cells.Count; $c++) {
                $v = ConvertTo-XmlText ([string]$cells[$c])
                if ($v -eq '' -and $r -gt 0) { continue }
                $style = if ($r -eq 0) { ' s="1"' } else { '' }
                [void]$sb.AppendFormat('<c r="{0}{1}" t="inlineStr"{2}><is><t xml:space="preserve">{3}</t></is></c>', (Get-XlsxColumn $c), ($r + 1), $style, $v)
            }
            [void]$sb.Append('</row>')
        }
        [void]$sb.Append("</sheetData><autoFilter ref=`"$ref`"/></worksheet>")
        $files["xl/worksheets/sheet$n.xml"] = $sb.ToString()
    }
    $files['[Content_Types].xml'] = $ct + '</Types>'
    $files['_rels/.rels'] = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
    $files['xl/workbook.xml'] = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">' +
        "<sheets>$wbSheets</sheets><definedNames>$defined</definedNames></workbook>"
    $n = $sheets.Count + 1
    $files['xl/_rels/workbook.xml.rels'] = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
        $wbRels + "<Relationship Id=`"rId$n`" Type=`"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles`" Target=`"styles.xml`"/></Relationships>"
    $files['xl/styles.xml'] = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">' +
        '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>' +
        '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>' +
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>' +
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>' +
        '<cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs>' +
        '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>'

    $tmp = "$Path.tmp"
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $stream = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        foreach ($name in $files.Keys) {
            $entry = $zip.CreateEntry($name)
            $w = $entry.Open()
            $bytes = $utf8.GetBytes([string]$files[$name])
            $w.Write($bytes, 0, $bytes.Length)
            $w.Dispose()
        }
        $zip.Dispose()
    } finally { $stream.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
