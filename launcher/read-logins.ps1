#Requires -Version 5.1
<#
    Расшифровка сохранённых паролей профилей браузера через nss3.dll движка.

    Запускается отдельным процессом из passwords.ps1 (Read-BrowserLogins): библиотека
    NSS загружается в этот процесс, а не в окно лаунчера, поэтому папку движка можно
    удалить или обновить при открытом окне, а сбой NSS не закрывает окно.

    Где браузер хранит пароли:
      logins.db   — Firefox 13x и новее (signon.storage.rust.active): SQLite, таблицы
                    loginsL (локальные) и loginsM (синхронизированные). Логин и пароль —
                    в secFields: JWE {"alg":"dir","enc":"A256GCM"}, внутри {"u":…,"p":…};
                    ключ AES-256 «as-logins-key» хранится в key4.db.
      logins.json — прежние версии: encryptedUsername и encryptedPassword (PK11SDR).
    Если есть оба файла, читается более новый: прежний после переноса в logins.db не
    обновляется и может содержать удалённые записи.
    logins.db копируется во временную папку и читается из копии: файл открытого
    браузера не блокируется. Основной пароль в профилях лаунчера не задаётся; если он
    задан, профиль возвращается с ошибкой.

    Ключи:
      -Engine <папка движка с nss3.dll>
      -Dirs <base64 от JSON-массива путей профилей>
      -Encrypt <base64 от JSON-массива строк> -Dirs <один профиль>  зашифровать строки
          ключом профиля (PK11SDR, формат logins.json; для тестов); ключ создаётся, если его нет
    Вывод — JSON в UTF-8 на stdout:
      расшифровка: [ { dir, error, source, logins: [ { hostname, httpRealm, formSubmitURL,
                     username, password, guid, timeCreated, timeLastUsed,
                     timePasswordChanged, timesUsed } ] } ]
      -Encrypt:    { error, items: [ "base64", ... ] }
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Engine,
    [Parameter(Mandatory = $true)][string]$Dirs,
    [string]$Encrypt
)

$ErrorActionPreference = 'Stop'

function Write-Utf8Output([string]$Text) {
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
    $out = [Console]::OpenStandardOutput()
    $out.Write($bytes, 0, $bytes.Length)
    $out.Flush()
}

function ConvertFrom-Base64Json([string]$Text) {
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Text))
    # ConvertFrom-Json в PowerShell 5.1 возвращает массив одним объектом.
    $parsed = ConvertFrom-Json $json
    return @($parsed | ForEach-Object { $_ })
}

function Get-InnerMessage($ErrorRecord) {
    if ($ErrorRecord.Exception.InnerException) { return $ErrorRecord.Exception.InnerException.Message }
    return $ErrorRecord.Exception.Message
}

$source = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class CamoufoxNss {
    [StructLayout(LayoutKind.Sequential)]
    struct SECItem { public int type; public IntPtr data; public uint len; }

    // CK_GCM_PARAMS (PKCS #11 v3): CK_ULONG в Windows — 32 бита.
    [StructLayout(LayoutKind.Sequential)]
    struct GcmParams { public IntPtr pIv; public uint ulIvLen; public uint ulIvBits; public IntPtr pAAD; public uint ulAADLen; public uint ulTagBits; }

    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
    const uint LOAD_WITH_ALTERED_SEARCH_PATH = 8;

    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr NSS_InitContext(byte[] configdir, byte[] certPrefix, byte[] keyPrefix, byte[] secmodName, IntPtr initParams, uint flags);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int NSS_ShutdownContext(IntPtr context);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr PK11_GetInternalKeySlot();
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern void PK11_FreeSlot(IntPtr slot);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_NeedUserInit(IntPtr slot);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_InitPin(IntPtr slot, byte[] ssopw, byte[] userpw);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_CheckUserPassword(IntPtr slot, byte[] pw);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11SDR_Decrypt(ref SECItem data, ref SECItem result, IntPtr cx);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11SDR_EncryptWithMechanism(IntPtr slot, ref SECItem keyid, uint mechanism, ref SECItem data, ref SECItem result, IntPtr cx);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr PK11_ListFixedKeysInSlot(IntPtr slot, byte[] nickname, IntPtr cx);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr PK11_GetNextSymKey(IntPtr key);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern void PK11_FreeSymKey(IntPtr key);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_Decrypt(IntPtr key, uint mechanism, ref SECItem param, byte[] output, out uint outLen, uint maxLen, byte[] enc, uint encLen);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern void SECITEM_ZfreeItem(ref SECItem item, int freeit);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PORT_GetError();

    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_step(IntPtr stmt);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_count(IntPtr stmt);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_type(IntPtr stmt, int i);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_text(IntPtr stmt, int i);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_bytes(IntPtr stmt, int i);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_close(IntPtr db);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_errmsg(IntPtr db);

    const uint NSS_INIT_READONLY = 1;
    const uint CKM_AES_CBC = 0x1082;
    const uint CKM_AES_GCM = 0x1087;
    const int SEC_ERROR_BAD_PASSWORD = -8177;
    const int SQLITE_OPEN_READWRITE = 2;
    const int SQLITE_ROW = 100;
    const int SQLITE_NULL = 5;

    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }

    public static void Load(string engineDir) {
        string path = System.IO.Path.Combine(engineDir, "nss3.dll");
        if (LoadLibraryExW(path, IntPtr.Zero, LOAD_WITH_ALTERED_SEARCH_PATH) == IntPtr.Zero)
            throw new Exception("nss3.dll не загружена (" + path + ", код " + Marshal.GetLastWin32Error() + ")");
    }

    // Открывает базу ключей профиля. create — создать ключ, если его нет (только для -Encrypt).
    public static IntPtr Open(string profileDir, bool create) {
        // Только чтение: нужны key4.db и cert9.db профиля (с флагами NOCERTDB или NOMODDB
        // ключ паролей as-logins-key в слоте не виден).
        uint flags = create ? 0u : NSS_INIT_READONLY;
        IntPtr ctx = NSS_InitContext(Z("sql:" + profileDir), Z(""), Z(""), Z("secmod.db"), IntPtr.Zero, flags);
        if (ctx == IntPtr.Zero) throw new Exception("база ключей key4.db не открыта (NSS " + PORT_GetError() + ")");
        IntPtr slot = PK11_GetInternalKeySlot();
        try {
            if (create && PK11_NeedUserInit(slot) != 0) PK11_InitPin(slot, Z(""), Z(""));
            if (PK11_CheckUserPassword(slot, Z("")) != 0) {
                int err = PORT_GetError();
                NSS_ShutdownContext(ctx);
                if (err == SEC_ERROR_BAD_PASSWORD) throw new Exception("в профиле задан основной пароль Firefox: пароли не расшифровываются");
                throw new Exception("база ключей не открыта (NSS " + err + ")");
            }
        } finally { PK11_FreeSlot(slot); }
        return ctx;
    }

    public static void Close(IntPtr ctx) { if (ctx != IntPtr.Zero) NSS_ShutdownContext(ctx); }

    // ---- logins.json: PK11SDR ----

    public static string Decrypt(string base64) {
        if (String.IsNullOrEmpty(base64)) return "";
        byte[] input = Convert.FromBase64String(base64);
        SECItem data = new SECItem(); SECItem result = new SECItem();
        data.data = Marshal.AllocHGlobal(input.Length);
        data.len = (uint)input.Length;
        try {
            Marshal.Copy(input, 0, data.data, input.Length);
            if (PK11SDR_Decrypt(ref data, ref result, IntPtr.Zero) != 0) throw new Exception("NSS " + PORT_GetError());
            byte[] output = new byte[result.len];
            Marshal.Copy(result.data, output, 0, (int)result.len);
            SECITEM_ZfreeItem(ref result, 0);
            return Encoding.UTF8.GetString(output);
        } finally { Marshal.FreeHGlobal(data.data); }
    }

    public static string Encrypt(string text) {
        byte[] input = Encoding.UTF8.GetBytes(text);
        SECItem keyid = new SECItem(); SECItem data = new SECItem(); SECItem result = new SECItem();
        data.data = Marshal.AllocHGlobal(Math.Max(1, input.Length));
        data.len = (uint)input.Length;
        IntPtr slot = PK11_GetInternalKeySlot();
        try {
            Marshal.Copy(input, 0, data.data, input.Length);
            if (PK11SDR_EncryptWithMechanism(slot, ref keyid, CKM_AES_CBC, ref data, ref result, IntPtr.Zero) != 0) throw new Exception("NSS " + PORT_GetError());
            byte[] output = new byte[result.len];
            Marshal.Copy(result.data, output, 0, (int)result.len);
            SECITEM_ZfreeItem(ref result, 0);
            return Convert.ToBase64String(output);
        } finally { PK11_FreeSlot(slot); Marshal.FreeHGlobal(data.data); }
    }

    // ---- logins.db: JWE с ключом as-logins-key ----

    public static IntPtr FindKey(string nickname) {
        IntPtr slot = PK11_GetInternalKeySlot();
        try {
            IntPtr key = PK11_ListFixedKeysInSlot(slot, Z(nickname), IntPtr.Zero);
            if (key == IntPtr.Zero) throw new Exception("в key4.db нет ключа паролей «" + nickname + "»");
            // Список ключей с тем же именем: первый используется, остальные освобождаются.
            IntPtr next = PK11_GetNextSymKey(key);
            while (next != IntPtr.Zero) { IntPtr n2 = PK11_GetNextSymKey(next); PK11_FreeSymKey(next); next = n2; }
            return key;
        } finally { PK11_FreeSlot(slot); }
    }

    public static void FreeKey(IntPtr key) { if (key != IntPtr.Zero) PK11_FreeSymKey(key); }

    static byte[] Base64Url(string s) {
        s = s.Replace('-', '+').Replace('_', '/');
        switch (s.Length % 4) { case 2: s += "=="; break; case 3: s += "="; break; }
        return Convert.FromBase64String(s);
    }

    // JWE compact: заголовок..iv.шифротекст.тег (ключ «dir» — пустая вторая часть).
    public static string DecryptJwe(IntPtr key, string jwe) {
        string[] p = jwe.Split('.');
        if (p.Length != 5) throw new Exception("secFields: не JWE");
        string header = Encoding.UTF8.GetString(Base64Url(p[0]));
        if (header.IndexOf("A256GCM") < 0) throw new Exception("secFields: шифр " + header + " не поддерживается");
        byte[] iv = Base64Url(p[2]), ct = Base64Url(p[3]), tag = Base64Url(p[4]), aad = Encoding.ASCII.GetBytes(p[0]);
        byte[] enc = new byte[ct.Length + tag.Length];
        Array.Copy(ct, enc, ct.Length); Array.Copy(tag, 0, enc, ct.Length, tag.Length);
        GCHandle hIv = GCHandle.Alloc(iv, GCHandleType.Pinned), hAad = GCHandle.Alloc(aad, GCHandleType.Pinned);
        GcmParams gp = new GcmParams { pIv = hIv.AddrOfPinnedObject(), ulIvLen = (uint)iv.Length, ulIvBits = (uint)iv.Length * 8,
                                       pAAD = hAad.AddrOfPinnedObject(), ulAADLen = (uint)aad.Length, ulTagBits = (uint)tag.Length * 8 };
        IntPtr pp = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(GcmParams)));
        try {
            Marshal.StructureToPtr(gp, pp, false);
            SECItem param = new SECItem { type = 0, data = pp, len = (uint)Marshal.SizeOf(typeof(GcmParams)) };
            byte[] output = new byte[enc.Length];
            uint outLen;
            if (PK11_Decrypt(key, CKM_AES_GCM, ref param, output, out outLen, (uint)output.Length, enc, (uint)enc.Length) != 0)
                throw new Exception("NSS " + PORT_GetError());
            return Encoding.UTF8.GetString(output, 0, (int)outLen);
        } finally { Marshal.FreeHGlobal(pp); hIv.Free(); hAad.Free(); }
    }

    // Строки запроса к SQLite: значения как строки, NULL — null.
    public static List<string[]> Query(string file, string sql) {
        IntPtr db;
        int rc = sqlite3_open_v2(Z(file), out db, SQLITE_OPEN_READWRITE, IntPtr.Zero);
        if (rc != 0) { if (db != IntPtr.Zero) sqlite3_close(db); throw new Exception("logins.db не открыт (SQLite " + rc + ")"); }
        try {
            IntPtr stmt;
            if (sqlite3_prepare_v2(db, Z(sql), -1, out stmt, IntPtr.Zero) != 0)
                throw new Exception("logins.db: " + Marshal.PtrToStringAnsi(sqlite3_errmsg(db)));
            var rows = new List<string[]>();
            try {
                int cols = sqlite3_column_count(stmt);
                while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
                    string[] row = new string[cols];
                    for (int i = 0; i < cols; i++) {
                        if (sqlite3_column_type(stmt, i) == SQLITE_NULL) continue;
                        int n = sqlite3_column_bytes(stmt, i);
                        byte[] b = new byte[n];
                        if (n > 0) Marshal.Copy(sqlite3_column_text(stmt, i), b, 0, n);
                        row[i] = Encoding.UTF8.GetString(b);
                    }
                    rows.Add(row);
                }
                if (rc != 101) throw new Exception("logins.db: " + Marshal.PtrToStringAnsi(sqlite3_errmsg(db)));
            } finally { sqlite3_finalize(stmt); }
            return rows;
        } finally { sqlite3_close(db); }
    }
}
'@

try {
    if (-not [Environment]::Is64BitProcess) { throw 'нужен 64-разрядный PowerShell: nss3.dll движка 64-разрядная' }
    if (-not (Test-Path -LiteralPath (Join-Path $Engine 'nss3.dll'))) { throw "в папке движка нет nss3.dll: $Engine" }
    Add-Type -TypeDefinition $source
    [CamoufoxNss]::Load($Engine)
} catch {
    $msg = $_.Exception.Message
    if ($Encrypt) { Write-Utf8Output (ConvertTo-Json -InputObject ([ordered]@{ error = $msg; items = @() }) -Compress) }
    else { Write-Utf8Output (ConvertTo-Json -InputObject @(ConvertFrom-Base64Json $Dirs | ForEach-Object { [ordered]@{ dir = [string]$_; error = $msg; source = $null; logins = @() } }) -Compress -Depth 4) }
    exit 0
}

if ($Encrypt) {
    $res = [ordered]@{ error = $null; items = @() }
    $ctx = [IntPtr]::Zero
    try {
        $target = @(ConvertFrom-Base64Json $Dirs)
        $ctx = [CamoufoxNss]::Open([string]$target[0], $true)
        $res.items = @(ConvertFrom-Base64Json $Encrypt | ForEach-Object { [CamoufoxNss]::Encrypt([string]$_) })
    } catch { $res.error = Get-InnerMessage $_ }
    finally { [CamoufoxNss]::Close($ctx) }
    Write-Utf8Output (ConvertTo-Json -InputObject $res -Compress)
    exit 0
}

function ConvertTo-LoginTime($Value) { if ($null -eq $Value -or $Value -eq '') { return $null }; return [long]$Value }

# Записи logins.db (из копии во временной папке). Возвращает строки и число нерасшифрованных.
function Read-RustLogins([string]$Dir) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('camoufox-logins-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($tmp)
    try {
        $copy = Join-Path $tmp 'logins.db'
        Copy-Item -LiteralPath (Join-Path $Dir 'logins.db') -Destination $copy
        foreach ($sfx in '-wal', '-journal') {
            $side = Join-Path $Dir "logins.db$sfx"
            if (Test-Path -LiteralPath $side) { Copy-Item -LiteralPath $side -Destination "$copy$sfx" }
        }
        $cols = 'origin, httpRealm, formActionOrigin, secFields, guid, timeCreated, timeLastUsed, timePasswordChanged, timesUsed'
        $rows = [CamoufoxNss]::Query($copy, "SELECT $cols FROM loginsL WHERE is_deleted = 0 UNION ALL SELECT $cols FROM loginsM WHERE is_overridden = 0")
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    $list = New-Object System.Collections.ArrayList
    $failed = 0
    if (-not $rows.Count) { return @{ Logins = @(); Failed = 0; Total = 0 } }
    $key = [CamoufoxNss]::FindKey('as-logins-key')
    try {
        foreach ($r in $rows) {
            try { $sec = ConvertFrom-Json ([CamoufoxNss]::DecryptJwe($key, [string]$r[3])) } catch { $failed++; continue }
            [void]$list.Add([ordered]@{
                hostname = $r[0]; httpRealm = $r[1]; formSubmitURL = $r[2]
                username = [string]$sec.u; password = [string]$sec.p; guid = [string]$r[4]
                timeCreated = (ConvertTo-LoginTime $r[5]); timeLastUsed = (ConvertTo-LoginTime $r[6])
                timePasswordChanged = (ConvertTo-LoginTime $r[7]); timesUsed = $(if ($r[8]) { [int]$r[8] } else { 0 })
            })
        }
    } finally { [CamoufoxNss]::FreeKey($key) }
    return @{ Logins = @($list); Failed = $failed; Total = $rows.Count }
}

# Записи logins.json.
function Read-JsonLogins([string]$Dir) {
    try { $doc = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $Dir 'logins.json'), [Text.Encoding]::UTF8)) }
    catch { throw "logins.json не читается: $($_.Exception.Message)" }
    $items = @($doc.logins | Where-Object { $_ })
    $list = New-Object System.Collections.ArrayList
    $failed = 0
    foreach ($l in $items) {
        try {
            $user = [CamoufoxNss]::Decrypt([string]$l.encryptedUsername)
            $pass = [CamoufoxNss]::Decrypt([string]$l.encryptedPassword)
        } catch { $failed++; continue }
        [void]$list.Add([ordered]@{
            hostname = [string]$l.hostname; httpRealm = $l.httpRealm; formSubmitURL = $l.formSubmitURL
            username = $user; password = $pass; guid = [string]$l.guid
            timeCreated = $l.timeCreated; timeLastUsed = $l.timeLastUsed
            timePasswordChanged = $l.timePasswordChanged; timesUsed = $l.timesUsed
        })
    }
    return @{ Logins = @($list); Failed = $failed; Total = $items.Count }
}

$out = New-Object System.Collections.ArrayList
foreach ($dir in @(ConvertFrom-Base64Json $Dirs)) {
    $entry = [ordered]@{ dir = [string]$dir; error = $null; source = $null; logins = @() }
    [void]$out.Add($entry)
    $db = Get-Item -LiteralPath (Join-Path $dir 'logins.db') -ErrorAction SilentlyContinue
    $json = Get-Item -LiteralPath (Join-Path $dir 'logins.json') -ErrorAction SilentlyContinue
    if ($db -and $json) { if ($json.LastWriteTimeUtc -gt $db.LastWriteTimeUtc) { $db = $null } else { $json = $null } }
    if (-not $db -and -not $json) { continue }
    $entry.source = $(if ($db) { 'logins.db' } else { 'logins.json' })
    $ctx = [IntPtr]::Zero
    try {
        $ctx = [CamoufoxNss]::Open([string]$dir, $false)
        $r = if ($db) { Read-RustLogins $dir } else { Read-JsonLogins $dir }
        $entry.logins = @($r.Logins)
        if ($r.Failed) { $entry.error = "не расшифровано записей: $($r.Failed) из $($r.Total) (ключ key4.db не подходит к $($entry.source))" }
    } catch {
        $entry.error = Get-InnerMessage $_
    } finally { [CamoufoxNss]::Close($ctx) }
}
Write-Utf8Output (ConvertTo-Json -InputObject @($out) -Compress -Depth 5)
