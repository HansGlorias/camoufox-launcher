#Requires -Version 5.1
<#
    Расшифровка и изменение сохранённых паролей профилей браузера через nss3.dll движка.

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

    Изменение (-Write): добавление, правка и удаление записей в logins.db, как это делает
    сам браузер (таблица loginsL, secFields — JWE A256GCM ключом as-logins-key; ключ
    создаётся, если его ещё нет). Только при закрытом браузере: база ключей и logins.db
    открываются на запись. Перед изменением logins.db копируется в
    logins.db.launcher-backup (и key4.db — в key4.db.launcher-backup, если создаётся ключ).
    Профили со старым logins.json не изменяются.

    Ключи:
      -Engine <папка движка с nss3.dll>
      -Dirs <base64 от JSON-массива путей профилей>
      -Encrypt <base64 от JSON-массива строк> -Dirs <один профиль>  зашифровать строки
          ключом профиля (PK11SDR, формат logins.json; для тестов); ключ создаётся, если его нет
      -Write -Dirs <один профиль>  изменения — из stdin: base64 от JSON-массива
          [ { op: add|update|remove, guid, origin, httpRealm, username, password } ]
          (через stdin, чтобы пароли не попадали в командную строку процесса)
    Вывод — JSON в UTF-8 на stdout:
      расшифровка: [ { dir, error, source, logins: [ { hostname, httpRealm, formSubmitURL,
                     username, password, guid, timeCreated, timeLastUsed,
                     timePasswordChanged, timesUsed } ] } ]
      -Encrypt:    { error, items: [ "base64", ... ] }
      -Write:      { error, keyCreated, migrated, results: [ { op, guid } ] }
                   migrated — лаунчер завершил перенос паролей в logins.db (в профиле не было
                   logins.json с записями, браузер ещё не обращался к паролям)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Engine,
    [Parameter(Mandatory = $true)][string]$Dirs,
    [string]$Encrypt,
    [switch]$Write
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
    static extern int PK11_Encrypt(IntPtr key, uint mechanism, ref SECItem param, byte[] output, out uint outLen, uint maxLen, byte[] data, uint dataLen);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_GenerateRandom(byte[] data, int len);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr PK11_ImportSymKeyWithFlags(IntPtr slot, uint type, int origin, uint operation, ref SECItem key, uint flags, int isPerm, IntPtr wincx);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int PK11_SetSymKeyNickname(IntPtr key, byte[] nickname);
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
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_bind_text(IntPtr stmt, int i, byte[] text, int n, IntPtr destructor);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_bind_int64(IntPtr stmt, int i, long value);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_bind_null(IntPtr stmt, int i);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_changes(IntPtr db);
    [DllImport("nss3", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_busy_timeout(IntPtr db, int ms);

    const uint NSS_INIT_READONLY = 1;
    const uint CKM_AES_CBC = 0x1082;
    const uint CKM_AES_GCM = 0x1087;
    const uint CKA_ENCRYPT = 0x104;
    const uint CKF_DECRYPT = 0x200;
    const int PK11_OriginUnwrap = 4;
    // Заголовок JWE, как у браузера: {"alg":"dir","enc":"A256GCM"}.
    const string JweHeader = "eyJhbGciOiJkaXIiLCJlbmMiOiJBMjU2R0NNIn0";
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

    // Ключ паролей есть в key4.db? (без исключения)
    public static bool HasKey(string nickname) {
        IntPtr slot = PK11_GetInternalKeySlot();
        try {
            IntPtr key = PK11_ListFixedKeysInSlot(slot, Z(nickname), IntPtr.Zero);
            if (key == IntPtr.Zero) return false;
            while (key != IntPtr.Zero) { IntPtr n2 = PK11_GetNextSymKey(key); PK11_FreeSymKey(key); key = n2; }
            return true;
        } finally { PK11_FreeSlot(slot); }
    }

    // Новый постоянный ключ AES-256 с именем nickname в key4.db (NSS открыт на запись).
    // Так ключ создаёт и браузер: случайные 32 байта, импорт в слот как постоянный объект.
    public static void CreateKey(string nickname) {
        byte[] raw = new byte[32];
        if (PK11_GenerateRandom(raw, raw.Length) != 0) throw new Exception("NSS " + PORT_GetError());
        IntPtr p = Marshal.AllocHGlobal(raw.Length);
        IntPtr slot = PK11_GetInternalKeySlot();
        try {
            Marshal.Copy(raw, 0, p, raw.Length);
            SECItem item = new SECItem { type = 0, data = p, len = (uint)raw.Length };
            IntPtr key = PK11_ImportSymKeyWithFlags(slot, CKM_AES_GCM, PK11_OriginUnwrap, CKA_ENCRYPT, ref item, CKF_DECRYPT, 1, IntPtr.Zero);
            if (key == IntPtr.Zero) throw new Exception("ключ паролей не создан (NSS " + PORT_GetError() + ")");
            try {
                if (PK11_SetSymKeyNickname(key, Z(nickname)) != 0) throw new Exception("имя ключа паролей не задано (NSS " + PORT_GetError() + ")");
            } finally { PK11_FreeSymKey(key); }
        } finally {
            Array.Clear(raw, 0, raw.Length);
            for (int i = 0; i < raw.Length; i++) Marshal.WriteByte(p, i, 0);
            Marshal.FreeHGlobal(p);
            PK11_FreeSlot(slot);
        }
    }

    static string ToBase64Url(byte[] b, int off, int len) {
        return Convert.ToBase64String(b, off, len).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    }

    // JWE compact dir+A256GCM: заголовок..iv.шифротекст.тег; AAD — заголовок в base64url.
    public static string EncryptJwe(IntPtr key, string plain) {
        byte[] iv = new byte[12];
        if (PK11_GenerateRandom(iv, iv.Length) != 0) throw new Exception("NSS " + PORT_GetError());
        byte[] aad = Encoding.ASCII.GetBytes(JweHeader);
        byte[] data = Encoding.UTF8.GetBytes(plain);
        GCHandle hIv = GCHandle.Alloc(iv, GCHandleType.Pinned), hAad = GCHandle.Alloc(aad, GCHandleType.Pinned);
        GcmParams gp = new GcmParams { pIv = hIv.AddrOfPinnedObject(), ulIvLen = (uint)iv.Length, ulIvBits = (uint)iv.Length * 8,
                                       pAAD = hAad.AddrOfPinnedObject(), ulAADLen = (uint)aad.Length, ulTagBits = 128 };
        IntPtr pp = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(GcmParams)));
        try {
            Marshal.StructureToPtr(gp, pp, false);
            SECItem param = new SECItem { type = 0, data = pp, len = (uint)Marshal.SizeOf(typeof(GcmParams)) };
            byte[] output = new byte[data.Length + 16];
            uint outLen;
            if (PK11_Encrypt(key, CKM_AES_GCM, ref param, output, out outLen, (uint)output.Length, data, (uint)data.Length) != 0)
                throw new Exception("шифрование пароля не выполнено (NSS " + PORT_GetError() + ")");
            if (outLen < 16) throw new Exception("шифрование пароля: неверная длина результата");
            int ctLen = (int)outLen - 16;
            return JweHeader + ".." + ToBase64Url(iv, 0, iv.Length) + "." + ToBase64Url(output, 0, ctLen) + "." + ToBase64Url(output, ctLen, 16);
        } finally { Marshal.FreeHGlobal(pp); hIv.Free(); hAad.Free(); Array.Clear(data, 0, data.Length); }
    }

    // ---- SQLite на запись: одно соединение на весь пакет изменений ----

    public static IntPtr DbOpen(string file) {
        IntPtr db;
        int rc = sqlite3_open_v2(Z(file), out db, SQLITE_OPEN_READWRITE, IntPtr.Zero);
        if (rc != 0) { if (db != IntPtr.Zero) sqlite3_close(db); throw new Exception("logins.db не открыт на запись (SQLite " + rc + ")"); }
        sqlite3_busy_timeout(db, 3000);
        return db;
    }

    public static void DbClose(IntPtr db) { if (db != IntPtr.Zero) sqlite3_close(db); }

    // Запрос с параметрами (string, long или null). Возвращает строки; для изменений —
    // пустой список, число изменённых строк — DbChanges.
    public static List<string[]> DbQuery(IntPtr db, string sql, object[] args) {
        IntPtr stmt;
        if (sqlite3_prepare_v2(db, Z(sql), -1, out stmt, IntPtr.Zero) != 0)
            throw new Exception("logins.db: " + Marshal.PtrToStringAnsi(sqlite3_errmsg(db)));
        var rows = new List<string[]>();
        try {
            for (int i = 0; args != null && i < args.Length; i++) {
                object a = args[i];
                if (a == null) sqlite3_bind_null(stmt, i + 1);
                else if (a is long || a is int) sqlite3_bind_int64(stmt, i + 1, Convert.ToInt64(a));
                else { byte[] t = Encoding.UTF8.GetBytes(a.ToString()); sqlite3_bind_text(stmt, i + 1, t, t.Length, new IntPtr(-1)); }
            }
            int cols = sqlite3_column_count(stmt), rc;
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
    }

    public static int DbChanges(IntPtr db) { return sqlite3_changes(db); }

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
    if ($Write) { Write-Utf8Output (ConvertTo-Json -InputObject ([ordered]@{ error = $msg; keyCreated = $false; results = @() }) -Compress) }
    elseif ($Encrypt) { Write-Utf8Output (ConvertTo-Json -InputObject ([ordered]@{ error = $msg; items = @() }) -Compress) }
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

if ($Write) {
    $res = [ordered]@{ error = $null; keyCreated = $false; migrated = $false; results = @() }
    $ctx = [IntPtr]::Zero; $db = [IntPtr]::Zero; $key = [IntPtr]::Zero; $inTx = $false
    try {
        $dir = [string]@(ConvertFrom-Base64Json $Dirs)[0]
        # Изменения — из stdin (base64 от JSON): пароли не передаются в командной строке.
        $reader = New-Object System.IO.StreamReader ([Console]::OpenStandardInput()), ([Text.Encoding]::ASCII)
        $ops = @(ConvertFrom-Base64Json ($reader.ReadToEnd().Trim()))
        $dbFile = Join-Path $dir 'logins.db'
        $jsonFile = Join-Path $dir 'logins.json'
        $dbItem = Get-Item -LiteralPath $dbFile -ErrorAction SilentlyContinue
        $jsonItem = Get-Item -LiteralPath $jsonFile -ErrorAction SilentlyContinue
        if (-not $dbItem) {
            if ($jsonItem) { throw 'пароли профиля хранятся в logins.json (прежняя версия движка): изменение поддерживается только для logins.db (Firefox 13x и новее)' }
            throw 'в профиле ещё нет хранилища паролей (logins.db): запустите браузер личности один раз и закройте его'
        }
        if ($jsonItem -and $jsonItem.LastWriteTimeUtc -gt $dbItem.LastWriteTimeUtc) { throw 'профиль использует logins.json (прежняя версия движка): изменение поддерживается только для logins.db' }
        if (Test-Path -LiteralPath (Join-Path $dir 'parent.lock')) {
            try { $lock = [IO.File]::Open((Join-Path $dir 'parent.lock'), 'Open', 'Read', 'None'); $lock.Dispose() }
            catch { throw 'браузер личности открыт: пароли изменяются только при закрытом браузере' }
        }
        # Firefox 159 считает logins.db главным хранилищем только после переноса из
        # logins.json (signon.storage.rust.active = true в prefs.js). До переноса при первом
        # обращении к паролям браузер очищает logins.db и копирует туда logins.json — записи
        # лаунчера были бы потеряны. Перенос выполняет браузер (LoginStorageMigrator).
        $prefsFile = Join-Path $dir 'prefs.js'
        $active = $false
        foreach ($pf in @($prefsFile, (Join-Path $dir 'user.js'))) {
            if (-not (Test-Path -LiteralPath $pf)) { continue }
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($pf), 'user_pref\(\s*"signon\.storage\.rust\.active"\s*,\s*(true|false)\s*\)')) { $active = $m.Groups[1].Value -eq 'true' }
        }
        if (-not $active) {
            $jsonCount = 0
            if ($jsonItem) {
                try { $jsonCount = @((ConvertFrom-Json ([IO.File]::ReadAllText($jsonFile, [Text.Encoding]::UTF8))).logins | Where-Object { $_ }).Count } catch { $jsonCount = 1 }
            }
            if ($jsonCount) { throw 'пароли профиля ещё не перенесены браузером из logins.json в logins.db: откройте в браузере личности страницу about:logins, закройте браузер и повторите' }
            # Переносить нечего: итог тот же, что у браузера после переноса пустого logins.json
            # (LoginStorageMigrator.#completeMigration).
            $add = "`nuser_pref(`"signon.storage.rust.active`", true);`nuser_pref(`"signon.storage.rust.migrationAttempts`", 0);`nuser_pref(`"signon.storage.rust.restoreAttempts`", 0);`nuser_pref(`"signon.storage.rust.restoreVersion`", 0);`n"
            [IO.File]::AppendAllText($prefsFile, $add, (New-Object System.Text.UTF8Encoding($false)))
            $res.migrated = $true
        }
        $ctx = [CamoufoxNss]::Open($dir, $true)
        $needKey = @($ops | Where-Object { $_.op -ne 'remove' }).Count -gt 0
        Copy-Item -LiteralPath $dbFile -Destination "$dbFile.launcher-backup" -Force
        if (-not [CamoufoxNss]::HasKey('as-logins-key')) {
            # Ключа нет, а записи есть — расшифровать их будет нечем: не изменять.
            $existing = [CamoufoxNss]::Query($dbFile, 'SELECT count(*) FROM loginsL WHERE is_deleted = 0')
            if ([int]$existing[0][0] -gt 0) { throw 'в key4.db нет ключа паролей, хотя записи в logins.db есть: профиль повреждён или key4.db заменён' }
            if ($needKey) {
                Copy-Item -LiteralPath (Join-Path $dir 'key4.db') -Destination (Join-Path $dir 'key4.db.launcher-backup') -Force
                [CamoufoxNss]::CreateKey('as-logins-key')
                $res.keyCreated = $true
            }
        }
        if ($needKey -or [CamoufoxNss]::HasKey('as-logins-key')) { $key = [CamoufoxNss]::FindKey('as-logins-key') }
        $db = [CamoufoxNss]::DbOpen($dbFile)
        [void][CamoufoxNss]::DbQuery($db, 'BEGIN IMMEDIATE', $null)
        $inTx = $true
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $secJson = { param($u, $p) ConvertTo-Json -InputObject ([ordered]@{ u = [string]$u; p = [string]$p }) -Compress }
        # Записи сайта (не удалённые): guid, логин — для проверки повторов, как у браузера:
        # тот же сайт, тот же адрес формы или область HTTP, тот же логин.
        $sameSite = {
            param([string]$Origin, $Realm)
            $q = 'SELECT guid, secFields, httpRealm, formActionOrigin FROM loginsL WHERE is_deleted = 0 AND origin = ?1 ' +
                 'UNION ALL SELECT guid, secFields, httpRealm, formActionOrigin FROM loginsM WHERE is_overridden = 0 AND origin = ?1'
            @(foreach ($r in [CamoufoxNss]::DbQuery($db, $q, [object[]]@($Origin))) {
                if ([bool]$Realm -ne [bool]$r[2]) { continue }
                if ($Realm -and $r[2] -cne $Realm) { continue }
                $u = $null
                try { $u = [string](ConvertFrom-Json ([CamoufoxNss]::DecryptJwe($key, [string]$r[1]))).u } catch { }
                [pscustomobject]@{ Guid = $r[0]; Username = $u }
            })
        }
        $results = New-Object System.Collections.ArrayList
        foreach ($op in $ops) {
            switch ([string]$op.op) {
                'add' {
                    $origin = [string]$op.origin; $realm = if ($op.httpRealm) { [string]$op.httpRealm } else { $null }
                    if (-not $origin) { throw 'не указан сайт' }
                    if (-not [string]$op.password) { throw 'пароль пуст: браузер не сохраняет записи без пароля' }
                    $dup = @(& $sameSite $origin $realm | Where-Object { $_.Username -ceq [string]$op.username })
                    if ($dup.Count) { throw "для $origin уже сохранён логин «$($op.username)»: измените существующую запись" }
                    $guid = '{' + [guid]::NewGuid().ToString() + '}'
                    $sec = [CamoufoxNss]::EncryptJwe($key, (& $secJson $op.username $op.password))
                    $form = if ($realm) { $null } else { $origin }
                    [void][CamoufoxNss]::DbQuery($db,
                        'INSERT INTO loginsL (origin, httpRealm, formActionOrigin, usernameField, passwordField, timesUsed, timeCreated, timeLastUsed, timePasswordChanged, secFields, guid, local_modified, is_deleted, sync_status) ' +
                        'VALUES (?1, ?2, ?3, '''', '''', 1, ?4, ?4, ?4, ?5, ?6, ?4, 0, 2)',
                        [object[]]@($origin, $realm, $form, [long]$now, $sec, $guid))
                    [void]$results.Add([ordered]@{ op = 'add'; guid = $guid })
                }
                'update' {
                    $guid = [string]$op.guid
                    $rows = [CamoufoxNss]::DbQuery($db, 'SELECT origin, httpRealm, formActionOrigin, secFields FROM loginsL WHERE guid = ?1 AND is_deleted = 0', [object[]]@($guid))
                    if (-not $rows.Count) {
                        $m = [CamoufoxNss]::DbQuery($db, 'SELECT 1 FROM loginsM WHERE guid = ?1', [object[]]@($guid))
                        if ($m.Count) { throw 'запись получена синхронизацией Firefox: изменяйте её в браузере' }
                        throw 'запись не найдена: возможно, её изменили или удалили в браузере. Обновите список'
                    }
                    $old = $rows[0]
                    $oldSec = ConvertFrom-Json ([CamoufoxNss]::DecryptJwe($key, [string]$old[3]))
                    $origin = if ($op.origin) { [string]$op.origin } else { [string]$old[0] }
                    $user = if ($null -ne $op.username) { [string]$op.username } else { [string]$oldSec.u }
                    $pass = if ($null -ne $op.password -and [string]$op.password -ne '') { [string]$op.password } else { [string]$oldSec.p }
                    if (-not $pass) { throw 'пароль пуст: браузер не сохраняет записи без пароля' }
                    $realm = if ($old[1]) { [string]$old[1] } else { $null }
                    $dup = @(& $sameSite $origin $realm | Where-Object { $_.Guid -cne $guid -and $_.Username -ceq $user })
                    if ($dup.Count) { throw "для $origin уже сохранён логин «$user» в другой записи" }
                    # Адрес формы следует за сайтом, если совпадал с ним.
                    $form = if ($realm) { $null } elseif ([string]$old[2] -ceq [string]$old[0] -or -not $old[2]) { $origin } else { [string]$old[2] }
                    $sec = [CamoufoxNss]::EncryptJwe($key, (& $secJson $user $pass))
                    $changedPw = $pass -cne [string]$oldSec.p
                    [void][CamoufoxNss]::DbQuery($db,
                        'UPDATE loginsL SET origin = ?1, formActionOrigin = ?2, secFields = ?3, local_modified = ?4, ' +
                        'timePasswordChanged = CASE WHEN ?5 = 1 THEN ?4 ELSE timePasswordChanged END, ' +
                        'sync_status = CASE WHEN sync_status = 0 THEN 1 ELSE sync_status END WHERE guid = ?6 AND is_deleted = 0',
                        [object[]]@($origin, $form, $sec, [long]$now, [long]$(if ($changedPw) { 1 } else { 0 }), $guid))
                    [void]$results.Add([ordered]@{ op = 'update'; guid = $guid })
                }
                'remove' {
                    $guid = [string]$op.guid
                    $rows = [CamoufoxNss]::DbQuery($db, 'SELECT sync_status FROM loginsL WHERE guid = ?1 AND is_deleted = 0', [object[]]@($guid))
                    if (-not $rows.Count) {
                        $m = [CamoufoxNss]::DbQuery($db, 'SELECT 1 FROM loginsM WHERE guid = ?1', [object[]]@($guid))
                        if ($m.Count) { throw 'запись получена синхронизацией Firefox: удаляйте её в браузере' }
                        throw 'запись не найдена: возможно, её уже удалили в браузере. Обновите список'
                    }
                    # Как у браузера: новая (ещё не синхронизированная) запись удаляется, иначе
                    # остаётся пометка удаления без данных.
                    if ([string]$rows[0][0] -eq '2') {
                        [void][CamoufoxNss]::DbQuery($db, 'DELETE FROM loginsL WHERE guid = ?1', [object[]]@($guid))
                    } else {
                        [void][CamoufoxNss]::DbQuery($db,
                            'UPDATE loginsL SET local_modified = ?1, sync_status = 1, is_deleted = 1, secFields = '''', origin = '''', httpRealm = NULL, formActionOrigin = NULL WHERE guid = ?2',
                            [object[]]@([long]$now, $guid))
                    }
                    [void]$results.Add([ordered]@{ op = 'remove'; guid = $guid })
                }
                default { throw "неизвестное действие «$($op.op)»" }
            }
        }
        [void][CamoufoxNss]::DbQuery($db, 'COMMIT', $null)
        $inTx = $false
        $res.results = @($results)
    } catch {
        $res.error = Get-InnerMessage $_
        if ($inTx) { try { [void][CamoufoxNss]::DbQuery($db, 'ROLLBACK', $null) } catch { } }
    } finally {
        [CamoufoxNss]::DbClose($db)
        [CamoufoxNss]::FreeKey($key)
        [CamoufoxNss]::Close($ctx)
    }
    Write-Utf8Output (ConvertTo-Json -InputObject $res -Compress -Depth 4)
    exit 0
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
