#Requires -Version 5.1
<#
    Цветные метки личностей и окна браузера в панели задач.

    Метка — поле "mark" файла личности (имя цвета из $IdentityMarks). В списке окна
    она показывается полосой у строки, в панели задач Windows — точкой этого цвета
    на значке Camoufox.

    Панель задач. У каждого окна браузера личности задаются свойства AppUserModel:
    свой ID (Camoufox.Identity.<имя>) — у каждой личности своя кнопка, значок
    (RelaunchIconResource) — значок Camoufox с цветной точкой, название и команда
    запуска личности через лаунчер (для закрепления на панели задач). Значок окна
    (заголовок, Alt+Tab) задаётся сообщением WM_SETICON. Страницам эти свойства
    не видны: это свойства окна Windows, а не браузера.

    Задаёт их наблюдатель window-marks.ps1 — один скрытый процесс на все браузеры:
    раз в 2 с находит окна браузеров лаунчера и задаёт свойства новым окнам.
    Запускается вместе с браузером (Start-IdentityBrowser) и завершается через 30 с
    после закрытия последнего браузера. Что задать окну профиля, лаунчер записывает
    при запуске в <профиль>\launcher-addons\window-mark.json.

    Окно браузера лаунчера находится по окну приёма команд Firefox: класс
    Mozilla_<программа>_<путь профиля>_RemoteWindow. Его создаёт браузер,
    запущенный без -no-remote (лаунчер запускает с -new-instance), и через него
    второй запуск camoufox.exe -profile <путь> -new-tab <адрес> передаёт адреса
    уже открытому браузеру (прогрев и сайты проверки на запущенной личности).

    Подключается точкой в конце camoufox-core.ps1.
#>

# Цвета меток: ключ (в файле личности) -> название и цвет.
$IdentityMarks = [ordered]@{
    red    = @{ Title = 'красный';    Color = '#E5484D' }
    orange = @{ Title = 'оранжевый';  Color = '#F76B15' }
    yellow = @{ Title = 'жёлтый';     Color = '#FFC53D' }
    green  = @{ Title = 'зелёный';    Color = '#30A46C' }
    teal   = @{ Title = 'бирюзовый';  Color = '#12A594' }
    blue   = @{ Title = 'синий';      Color = '#0090FF' }
    purple = @{ Title = 'фиолетовый'; Color = '#8E4EC6' }
    pink   = @{ Title = 'розовый';    Color = '#D6409F' }
    brown  = @{ Title = 'коричневый'; Color = '#AD7F58' }
    gray   = @{ Title = 'серый';      Color = '#8B8D98' }
}
$WindowMarkFile = 'window-mark.json'
$WindowMarksDir = Join-Path $env:LOCALAPPDATA 'Camoufox\marks'
$WindowMarksMutex = 'Local\CamoufoxLauncherWindowMarks'

# Метка из документа личности: Key (или $null), Error.
function Read-IdentityMark($Document) {
    $raw = $Document['mark']
    if ($null -eq $raw -or ($raw -is [string] -and -not $raw)) { return [pscustomobject]@{ Key = $null; Error = $null } }
    if ($raw -isnot [string] -or -not $IdentityMarks.Contains($raw.ToLowerInvariant())) {
        return [pscustomobject]@{ Key = $null; Error = "mark: цвет метки — один из: $(@($IdentityMarks.Keys) -join ', ')" }
    }
    return [pscustomobject]@{ Key = $raw.ToLowerInvariant(); Error = $null }
}

# Задаёт или снимает ($Key пусто) метку и записывает файл. Поле mark — в начале файла.
function Set-IdentityMark([string]$Name, [string]$Key) {
    if ($Key -and -not $IdentityMarks.Contains($Key)) { throw "нет цвета метки '$Key' (есть: $(@($IdentityMarks.Keys) -join ', '))" }
    $doc = Read-ProfileDocument (Get-IdentityPath $Name)
    $new = [ordered]@{}
    if ($Key) { $new['mark'] = $Key }
    foreach ($k in $doc.Keys) { if ($k -ne 'mark') { $new[$k] = $doc[$k] } }
    $saved = Save-IdentityText $Name (ConvertTo-IdentityText $new)
    if (-not $saved.Saved) { return $saved }
    # Браузер личности открыт — наблюдатель возьмёт новый значок из window-mark.json.
    if ($saved.Summary.BrowserDataDir -and (Test-BrowserProfileInUse $saved.Summary.BrowserDataDir)) {
        try { Write-WindowMarkInfo $saved.Summary } catch { }
    }
    # Ярлыки личности на рабочем столе — с новым значком.
    try {
        $shell = New-Object -ComObject WScript.Shell
        foreach ($sc in @(Get-IdentityShortcuts $Name)) {
            $link = $shell.CreateShortcut($sc.Path)
            $arguments = $link.Arguments
            Set-ShortcutLook $link $Name
            $link.Arguments = $arguments
            $link.Save()
        }
    } catch { }
    return $saved
}

# Значок Camoufox с точкой цвета метки: %LOCALAPPDATA%\Camoufox\marks\<цвет>.ico.
# Без метки — значок лаунчера. Файл создаётся один раз (и заново, если значок лаунчера новее).
function Get-MarkIconPath([string]$Key) {
    if (-not $Key -or -not $IdentityMarks.Contains($Key)) { return $LauncherIcon }
    $path = Join-Path $WindowMarksDir "$Key.ico"
    $src = Get-Item -LiteralPath $LauncherIcon -ErrorAction SilentlyContinue
    $have = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if ($have -and (-not $src -or $have.LastWriteTimeUtc -ge $src.LastWriteTimeUtc)) { return $path }
    if (-not $src) { return $null }
    [void][IO.Directory]::CreateDirectory($WindowMarksDir)
    New-MarkIcon $LauncherIcon $IdentityMarks[$Key].Color $path
    return $path
}

# ICO из PNG размеров 16–256: значок источника и круг цвета метки в правом нижнем углу.
function New-MarkIcon([string]$Source, [string]$Hex, [string]$Path) {
    Add-Type -AssemblyName System.Drawing
    $color = [System.Drawing.ColorTranslator]::FromHtml($Hex)
    $sizes = @(16, 20, 24, 32, 40, 48, 64, 256)
    $images = New-Object System.Collections.ArrayList
    foreach ($s in $sizes) {
        $icon = New-Object System.Drawing.Icon($Source, $s, $s)
        $base = $icon.ToBitmap()
        $bmp = New-Object System.Drawing.Bitmap($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        try {
            $g.SmoothingMode = 'AntiAlias'
            $g.InterpolationMode = 'HighQualityBicubic'
            $g.DrawImage($base, 0, 0, $s, $s)
            # Круг — половина значка, с белой обводкой: виден и на тёмной, и на светлой панели.
            $d = [math]::Max(7.0, $s * 0.54)
            $x = $s - $d - 0.5
            $ring = [math]::Max(1.0, $s / 16.0)
            $white = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
            $fill = New-Object System.Drawing.SolidBrush $color
            $g.FillEllipse($white, [single]($x - $ring / 2), [single]($x - $ring / 2), [single]($d + $ring), [single]($d + $ring))
            $g.FillEllipse($fill, [single]($x + $ring / 2), [single]($x + $ring / 2), [single]($d - $ring), [single]($d - $ring))
            $white.Dispose(); $fill.Dispose()
        } finally { $g.Dispose(); $base.Dispose(); $icon.Dispose() }
        [void]$images.Add((ConvertTo-IconFrame $bmp))
        $bmp.Dispose()
    }
    $out = New-Object IO.MemoryStream
    $w = New-Object IO.BinaryWriter($out)
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    for ($i = 0; $i -lt $sizes.Count; $i++) {
        $s = $sizes[$i]
        $dim = if ($s -ge 256) { 0 } else { $s }
        $w.Write([byte]$dim); $w.Write([byte]$dim); $w.Write([byte]0); $w.Write([byte]0)
        $w.Write([uint16]1); $w.Write([uint16]32); $w.Write([uint32]$images[$i].Length); $w.Write([uint32]$offset)
        $offset += $images[$i].Length
    }
    foreach ($img in $images) { $w.Write([byte[]]$img) }
    $w.Flush()
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllBytes($tmp, $out.ToArray())
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Кадр ICO: 256 — PNG, меньше — 32-битный DIB с маской (PNG малых размеров
# не читают System.Drawing и часть программ).
function ConvertTo-IconFrame($Bitmap) {
    $s = $Bitmap.Width
    $ms = New-Object IO.MemoryStream
    if ($s -ge 256) { $Bitmap.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); return $ms.ToArray() }
    $w = New-Object IO.BinaryWriter($ms)
    $maskRow = [int]([math]::Ceiling($s / 32.0) * 4)
    $w.Write([uint32]40); $w.Write([int32]$s); $w.Write([int32]($s * 2)); $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]0); $w.Write([uint32]($s * $s * 4 + $maskRow * $s)); $w.Write([int32]0); $w.Write([int32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    $rect = New-Object System.Drawing.Rectangle(0, 0, $s, $s)
    $data = $Bitmap.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $row = New-Object byte[] ($s * 4)
        # Строки снизу вверх, BGRA — как в памяти Format32bppArgb.
        for ($y = $s - 1; $y -ge 0; $y--) {
            [Runtime.InteropServices.Marshal]::Copy([IntPtr]($data.Scan0.ToInt64() + $y * $data.Stride), $row, 0, $row.Length)
            $w.Write($row)
        }
    } finally { $Bitmap.UnlockBits($data) }
    $w.Write((New-Object byte[] ($maskRow * $s)))
    $w.Flush()
    return $ms.ToArray()
}

# Команда запуска личности через лаунчер — как у ярлыка на рабочем столе.
function Get-IdentityRelaunchCommand([string]$Name) {
    $target = if (Test-LauncherExe) { $LauncherExe } else { $LauncherCmd }
    return ('"{0}" -Profile "{1}"' -f $target, $Name)
}

# Что задать окнам браузера личности: пишется в профиль при каждом запуске
# (и при смене метки у открытого браузера), читает наблюдатель window-marks.ps1.
function Write-WindowMarkInfo($Summary) {
    if (-not $Summary.BrowserDataDir) { return }
    $icon = Get-MarkIconPath $Summary.Mark
    $info = [ordered]@{
        name = $Summary.Name
        mark = $Summary.Mark
        aumid = 'Camoufox.Identity.' + ($Summary.Name -replace '[^\w.-]', '_')
        icon = $icon
        title = "Camoufox · $($Summary.Name)"
        relaunch = Get-IdentityRelaunchCommand $Summary.Name
    }
    $dir = Join-Path $Summary.BrowserDataDir 'launcher-addons'
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir $WindowMarkFile), (ConvertTo-Json $info -Compress), (New-Object Text.UTF8Encoding($false)))
}

# ---- окна Windows ---------------------------------------------------------

function Initialize-WindowMarksNative {
    if ('CamoufoxLauncher.Windows' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CamoufoxLauncher {
    public static class Windows {
        delegate bool EnumProc(IntPtr hwnd, IntPtr lparam);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lparam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr hwnd, StringBuilder name, int max);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);
        [DllImport("user32.dll")] static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadImageW(IntPtr inst, string name, uint type, int cx, int cy, uint flags);
        [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);
        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PROPVARIANT pv);

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, out PROPERTYKEY key);
            [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT value);
            [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT value);
            [PreserveSig] int Commit();
        }
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct PROPERTYKEY { public Guid fmtid; public uint pid; }
        // 24 байта, как PROPVARIANT в 64-битном процессе: GetValue пишет его целиком.
        [StructLayout(LayoutKind.Explicit, Size = 24)] struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; }

        static readonly Guid AppUserModel = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        static readonly Dictionary<string, IntPtr> Icons = new Dictionary<string, IntPtr>(StringComparer.OrdinalIgnoreCase);

        // Окна приёма команд Firefox: "pid\tкласс" для классов Mozilla_*_RemoteWindow.
        public static List<string> RemoteWindows() {
            var list = new List<string>();
            EnumWindows(delegate (IntPtr h, IntPtr l) {
                var cls = new StringBuilder(512);
                GetClassNameW(h, cls, cls.Capacity);
                string c = cls.ToString();
                if (c.StartsWith("Mozilla_") && c.EndsWith("_RemoteWindow")) {
                    uint pid; GetWindowThreadProcessId(h, out pid);
                    list.Add(pid + "\t" + c);
                }
                return true;
            }, IntPtr.Zero);
            return list;
        }

        // Видимые окна браузера процесса (класс MozillaWindowClass без владельца).
        public static List<IntPtr> BrowserWindows(uint pid) {
            var list = new List<IntPtr>();
            EnumWindows(delegate (IntPtr h, IntPtr l) {
                uint p; GetWindowThreadProcessId(h, out p);
                if (p != pid || !IsWindowVisible(h) || GetWindow(h, 4) != IntPtr.Zero) return true;
                var cls = new StringBuilder(64);
                GetClassNameW(h, cls, cls.Capacity);
                if (cls.ToString() == "MozillaWindowClass") list.Add(h);
                return true;
            }, IntPtr.Zero);
            return list;
        }

        static string GetString(IPropertyStore store, uint pid) {
            var key = new PROPERTYKEY { fmtid = AppUserModel, pid = pid };
            var v = new PROPVARIANT();
            if (store.GetValue(ref key, out v) != 0) return null;
            string s = v.vt == 31 && v.p != IntPtr.Zero ? Marshal.PtrToStringUni(v.p) : null;
            PropVariantClear(ref v);
            return s;
        }

        static int SetString(IPropertyStore store, uint pid, string value) {
            var key = new PROPERTYKEY { fmtid = AppUserModel, pid = pid };
            var v = new PROPVARIANT();
            v.vt = 31;
            v.p = Marshal.StringToCoTaskMemUni(value);
            int hr = store.SetValue(ref key, ref v);
            PropVariantClear(ref v);
            return hr;
        }

        // Свойства AppUserModel окна: ID, значок, название и команда для закрепления.
        // Уже заданные не переписываются. Итог: 0 — ничего не менялось, 1 — заданы, < 0 — ошибка.
        public static int SetAppModel(IntPtr hwnd, string id, string icon, string title, string relaunch) {
            var iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
            IPropertyStore store;
            int hr = SHGetPropertyStoreForWindow(hwnd, ref iid, out store);
            if (hr != 0) return hr;
            try {
                string iconRes = icon + ",0";
                if (GetString(store, 5) == id && GetString(store, 3) == iconRes && GetString(store, 4) == title && GetString(store, 2) == relaunch) return 0;
                // Команда, значок и название — до ID: кнопка панели задач создаётся уже с ними.
                SetString(store, 2, relaunch);
                SetString(store, 3, iconRes);
                SetString(store, 4, title);
                hr = SetString(store, 5, id);
                if (hr == 0) hr = store.Commit();
                return hr == 0 ? 1 : hr;
            } finally { Marshal.ReleaseComObject(store); }
        }

        static IntPtr LoadIcon(string path, int size) {
            string key = path + "|" + size;
            IntPtr h;
            if (Icons.TryGetValue(key, out h)) return h;
            h = LoadImageW(IntPtr.Zero, path, 1, size, size, 0x10);
            if (h != IntPtr.Zero) Icons[key] = h;
            return h;
        }

        // Значок окна (заголовок, Alt+Tab). Значки живут, пока жив этот процесс.
        public static int SetIcon(IntPtr hwnd, string path) {
            IntPtr big = LoadIcon(path, 32), small = LoadIcon(path, 16), cur;
            if (big == IntPtr.Zero || small == IntPtr.Zero) return -1;
            SendMessageTimeoutW(hwnd, 0x7F, new IntPtr(1), IntPtr.Zero, 2, 1000, out cur);
            if (cur == big) return 0;
            SendMessageTimeoutW(hwnd, 0x80, new IntPtr(1), big, 2, 1000, out cur);
            SendMessageTimeoutW(hwnd, 0x80, IntPtr.Zero, small, 2, 1000, out cur);
            return 1;
        }
    }
}
'@
}

# Открытые браузеры, которые принимают команды: Pid и Profile (путь профиля, как
# при запуске). Браузер, запущенный с -no-remote (лаунчер до этой версии), не входит.
function Get-RemoteBrowsers {
    Initialize-WindowMarksNative
    $out = @()
    foreach ($line in [CamoufoxLauncher.Windows]::RemoteWindows()) {
        $pid_, $cls = $line -split "`t", 2
        if ($cls -match '^Mozilla_[^_]+_(.+)_RemoteWindow$') { $out += [pscustomobject]@{ Pid = [uint32]$pid_; Profile = $Matches[1] } }
    }
    return $out
}

function Test-SamePath([string]$A, [string]$B) {
    if (-not $A -or -not $B) { return $false }
    try { $A = [IO.Path]::GetFullPath($A).TrimEnd('\'); $B = [IO.Path]::GetFullPath($B).TrimEnd('\') } catch { }
    return [string]::Equals($A, $B, [StringComparison]::OrdinalIgnoreCase)
}

# Процессы движка, в командной строке которых есть путь профиля: Pid, Exe, NoRemote.
function Get-ProfileBrowserProcesses([string]$Dir) {
    if (-not $Dir) { return @() }
    $full = try { [IO.Path]::GetFullPath($Dir).TrimEnd('\') } catch { $Dir }
    $out = @()
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='camoufox.exe'" -ErrorAction Stop)) {
            $cmd = [string]$p.CommandLine
            if (-not $cmd -or $cmd.IndexOf($full, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            # Дочерние процессы содержимого (-contentproc) окна приёма команд не создают.
            if ($cmd -match '\s-contentproc\b') { continue }
            $out += [pscustomobject]@{ Pid = [uint32]$p.ProcessId; Exe = [string]$p.ExecutablePath; NoRemote = [bool]($cmd -match '\s-no-remote\b') }
        }
    } catch { }
    return $out
}

# Открытый браузер личности, который принимает адреса: Pid, Profile (строка профиля
# из класса окна — её и нужно передать второму запуску), Exe или $null. Сначала по
# пути профиля; не совпал (регистр, короткое имя 8.3, другая запись пути) — по
# процессу, у которого этот путь в командной строке.
function Get-IdentityRemoteBrowser($Summary) {
    if (-not $Summary.BrowserDataDir) { return $null }
    $remotes = @(Get-RemoteBrowsers)
    $hit = @($remotes | Where-Object { Test-SamePath $_.Profile $Summary.BrowserDataDir }) | Select-Object -First 1
    $procs = @(Get-ProfileBrowserProcesses $Summary.BrowserDataDir)
    if (-not $hit) {
        $pids = @($procs | ForEach-Object { $_.Pid })
        $hit = @($remotes | Where-Object { $pids -contains $_.Pid }) | Select-Object -First 1
    }
    if (-not $hit) { return $null }
    $exe = @($procs | Where-Object { $_.Pid -eq $hit.Pid -and $_.Exe } | ForEach-Object { $_.Exe }) | Select-Object -First 1
    return [pscustomobject]@{ Pid = $hit.Pid; Profile = $hit.Profile; Exe = $exe }
}

# Адреса — во вкладки уже открытого браузера личности: второй запуск движка с
# тем же профилем передаёт их через окно приёма команд и сразу завершается.
function Open-IdentityUrlsInBrowser($Summary, [string[]]$Urls) {
    if (-not @($Urls).Count) { throw 'нет адресов' }
    if (-not (Test-BrowserProfileInUse $Summary.BrowserDataDir)) { throw "браузер личности '$($Summary.Name)' не открыт" }
    $remote = Get-IdentityRemoteBrowser $Summary
    if (-not $remote) {
        $procs = @(Get-ProfileBrowserProcesses $Summary.BrowserDataDir)
        if (@($procs | Where-Object { $_.NoRemote }).Count) {
            throw "браузер личности '$($Summary.Name)' запущен прежней версией лаунчера (-no-remote) и не принимает адреса: закройте его и запустите снова"
        }
        if (-not $procs.Count) {
            throw "профиль личности '$($Summary.Name)' занят, но процесс браузера не найден: закройте браузер или удалите parent.lock в $($Summary.BrowserDataDir)"
        }
        throw "браузер личности '$($Summary.Name)' (PID $(@($procs | ForEach-Object { $_.Pid }) -join ', ')) не создал окно приёма команд: закройте его и запустите снова"
    }
    # Тот же exe, что у открытого браузера: после смены движка $ExePath указывает на другой.
    $exe = if ($remote.Exe -and (Test-Path -LiteralPath $remote.Exe)) { $remote.Exe } else { (Resolve-Path $ExePath).Path }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.WorkingDirectory = Split-Path $exe
    # Строка профиля точно как в классе окна приёма команд: по ней второй запуск его находит.
    $parts = @('-profile', $remote.Profile)
    foreach ($u in $Urls) { $parts += '-new-tab'; $parts += $u }
    $psi.Arguments = (@($parts | ForEach-Object { ConvertTo-ProcessArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    # Конфиг другой личности в окружении лаунчера этому запуску не нужен.
    foreach ($k in @($psi.EnvironmentVariables.Keys)) { if ($k -like 'CAMOU_*') { $psi.EnvironmentVariables.Remove($k) } }
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch { }; throw 'браузер не принял адреса за 20 с' }
    if ($p.ExitCode -ne 0) { throw "браузер не принял адреса (код $($p.ExitCode))" }
}

# Один проход наблюдателя: окнам браузеров лаунчера — свойства из window-mark.json
# их профиля. Итог: сколько браузеров лаунчера открыто.
$script:WindowMarkCache = @{}
function Update-BrowserWindowMarks {
    $count = 0
    foreach ($b in @(Get-RemoteBrowsers)) {
        $file = Join-Path $b.Profile "launcher-addons\$WindowMarkFile"
        $item = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        $count++
        $cached = $script:WindowMarkCache[$file]
        if (-not $cached -or $cached.Stamp -ne $item.LastWriteTimeUtc.Ticks) {
            try { $info = ConvertFrom-Json ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)) } catch { continue }
            $cached = @{ Stamp = $item.LastWriteTimeUtc.Ticks; Info = $info }
            $script:WindowMarkCache[$file] = $cached
        }
        $info = $cached.Info
        if (-not $info.icon -or -not (Test-Path -LiteralPath $info.icon)) { continue }
        foreach ($h in [CamoufoxLauncher.Windows]::BrowserWindows($b.Pid)) {
            [void][CamoufoxLauncher.Windows]::SetAppModel($h, [string]$info.aumid, [string]$info.icon, [string]$info.title, [string]$info.relaunch)
            [void][CamoufoxLauncher.Windows]::SetIcon($h, [string]$info.icon)
        }
    }
    return $count
}

# Наблюдатель окон: один на машину (мьютекс), скрытый процесс window-marks.ps1.
function Start-WindowMarksWatcher {
    if ($env:CAMOUFOX_NO_WINDOW_MARKS -eq '1') { return }
    $m = $null
    if ([Threading.Mutex]::TryOpenExisting($WindowMarksMutex, [ref]$m)) { $m.Dispose(); return }
    # Start-Process (ShellExecute), а не Process.Start без оболочки: дескрипторы
    # консоли не наследуются, и командная строка, вывод которой читает другая
    # программа, не ждёт завершения наблюдателя.
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', ('"{0}"' -f (Join-Path $PSScriptRoot 'window-marks.ps1')))
}
