#Requires -Version 5.1
<#
    Тесты 2FA (launcher\totp.ps1) на Pester 3.4: коды RFC 6238, base32, ссылки otpauth,
    хранилище с DPAPI, перенос с личностью, экспорт, файл кодов на срок, структура QR.
    Хранилище — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript

function Get-UnixTime([long]$Seconds) { return [datetime]::SpecifyKind([datetime]'1970-01-01', 'Utc').AddSeconds($Seconds) }

Describe '2FA: коды и ссылки' {
    It 'векторы RFC 6238: SHA1, SHA256, SHA512, 8 цифр' {
        $k1 = [Text.Encoding]::ASCII.GetBytes('12345678901234567890')
        $k256 = [Text.Encoding]::ASCII.GetBytes('12345678901234567890123456789012')
        $k512 = [Text.Encoding]::ASCII.GetBytes('1234567890123456789012345678901234567890123456789012345678901234')
        $cases = @(
            @($k1, 'SHA1', 59, '94287082'), @($k1, 'SHA1', 1111111109, '07081804'), @($k1, 'SHA1', 1234567890, '89005924'), @($k1, 'SHA1', 20000000000, '65353130'),
            @($k256, 'SHA256', 59, '46119246'), @($k256, 'SHA256', 2000000000, '90698825'),
            @($k512, 'SHA512', 59, '90693936'), @($k512, 'SHA512', 2000000000, '38618901'))
        foreach ($c in $cases) { Get-TotpCode $c[0] (Get-UnixTime $c[2]) 8 30 $c[1] | Should Be $c[3] }
        # Время без пояса считается UTC, местное переводится.
        Get-TotpCode $k1 ([datetime]'1970-01-01 00:00:59') 8 | Should Be '94287082'
        Get-TotpCode $k1 ((Get-UnixTime 59).ToLocalTime()) 8 | Should Be '94287082'
        Get-TotpCode $k1 -Digits 6 -Step 1 | Should Be '287082'
    }

    It 'base32: регистр, пробелы, дефисы, «=»; ошибки' {
        $key = [Text.Encoding]::ASCII.GetBytes('12345678901234567890')
        ConvertTo-Base32 $key | Should Be 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'
        [Text.Encoding]::ASCII.GetString((ConvertFrom-Base32 'gezd-gnbv gy3t qojq gezd gnbv gy3t qojq==')) | Should Be '12345678901234567890'
        { ConvertFrom-Base32 'ABC1' } | Should Throw 'недопустимый знак'
        { ConvertFrom-Base32 '  ' } | Should Throw 'пуст'
        ConvertTo-Base32 ([byte[]]@(0xFF)) | Should Be '74'
    }

    It 'ссылка otpauth: метка, issuer, параметры; ключ отдельно' {
        $p = ConvertFrom-OtpAuthText 'otpauth://totp/ACME%20Co:john.doe%40email.com?secret=hxdmvjecjjwsrb3hwizr4ifugftmxboz&issuer=ACME%20Co&algorithm=SHA256&digits=8&period=60'
        $p.Issuer | Should Be 'ACME Co'
        $p.Account | Should Be 'john.doe@email.com'
        $p.Secret | Should Be 'HXDMVJECJJWSRB3HWIZR4IFUGFTMXBOZ'
        $p.Digits | Should Be 8
        $p.Period | Should Be 60
        $p.Algorithm | Should Be 'SHA256'
        $q = ConvertFrom-OtpAuthText 'otpauth://totp/alice?secret=JBSWY3DPEHPK3PXP'
        $q.Issuer | Should Be ''
        $q.Account | Should Be 'alice'
        (ConvertFrom-OtpAuthText ' jbsw y3dp ehpk 3pxp ').Secret | Should Be 'JBSWY3DPEHPK3PXP'
        $uri = ConvertTo-OtpAuthUri $p.Secret $p.Issuer $p.Account $p.Digits $p.Period $p.Algorithm
        $uri | Should Be 'otpauth://totp/ACME%20Co:john.doe%40email.com?secret=HXDMVJECJJWSRB3HWIZR4IFUGFTMXBOZ&issuer=ACME%20Co&algorithm=SHA256&digits=8&period=60'
        $back = ConvertFrom-OtpAuthText $uri
        $back.Account | Should Be 'john.doe@email.com'
        $back.Period | Should Be 60
    }

    It 'ссылка otpauth: что не поддерживается' {
        { ConvertFrom-OtpAuthText 'otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP&counter=1' } | Should Throw 'HOTP'
        { ConvertFrom-OtpAuthText 'otpauth-migration://offline?data=abc' } | Should Throw 'otpauth-migration'
        { ConvertFrom-OtpAuthText 'otpauth://totp/x?issuer=a' } | Should Throw 'secret'
        { ConvertFrom-OtpAuthText 'otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=4' } | Should Throw 'digits'
        { ConvertFrom-OtpAuthText 'otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=MD5' } | Should Throw 'algorithm'
        { ConvertFrom-OtpAuthText 'JBSWY3DP' } | Should Throw 'короткий'
        { ConvertFrom-OtpAuthText '' } | Should Throw 'вставьте'
    }

    It 'запись кода: 6 и 8 цифр' {
        Format-TotpCode '123456' | Should Be '123 456'
        Format-TotpCode '12345678' | Should Be '1234 5678'
    }
}

Describe '2FA: хранилище' {
    $TotpPath = Join-Path $TestDrive '.2fa'

    It 'добавление: секрет зашифрован, код совпадает с ключом; повтор — ошибка' {
        $e = Add-IdentityTotp 't-1' 'otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub' '' '' $TotpPath
        $e.site | Should Be 'GitHub'
        $e.account | Should Be 'alice'
        $text = [IO.File]::ReadAllText($TotpPath)
        $text | Should Not Match 'JBSWY3DPEHPK3PXP'
        $now = Get-TotpNow $e
        $now.Error | Should BeNullOrEmpty
        $now.Code | Should Match '^\d{6}$'
        $now.Remaining | Should BeGreaterThan 0
        $now.Remaining | Should BeLessThan 31
        $key = ConvertFrom-Base32 'JBSWY3DPEHPK3PXP'
        $now.Code | Should Be (Get-TotpCode $key ([datetime]::UtcNow))
        { Add-IdentityTotp 't-1' 'JBSWY3DPEHPK3PXP' 'github' 'ALICE' $TotpPath } | Should Throw 'уже есть'
        { Add-IdentityTotp 't-1' 'JBSWY3DPEHPK3PXP' '' '' $TotpPath } | Should Throw 'укажите сайт'
        (Add-IdentityTotp 't-1' 'JBSWY3DPEHPK3PXQ' 'Outlook' '' $TotpPath).site | Should Be 'Outlook'
        @(Get-IdentityTotp 't-1' (Read-TotpStore $TotpPath)).Count | Should Be 2
    }

    It 'секрет другого пользователя или компьютера: ошибка в коде, не исключение' {
        $entries = Read-TotpStore $TotpPath
        $entries[0]['secret'] = [Convert]::ToBase64String([byte[]](1..64))
        $now = Get-TotpNow $entries[0]
        $now.Code | Should BeNullOrEmpty
        $now.Error | Should Match 'другом компьютере'
        $x = Get-TotpExportRows $null $entries
        $x.Rows.Count | Should Be 1
        $x.Errors.Count | Should Be 1
    }

    It 'удаление по id; неизвестный id — ошибка' {
        $id = (Read-TotpStore $TotpPath)[-1]['id']
        Remove-IdentityTotp $id $TotpPath
        @(Read-TotpStore $TotpPath | Where-Object { $_['id'] -eq $id }).Count | Should Be 0
        { Remove-IdentityTotp $id $TotpPath } | Should Throw 'не найдена'
        { Get-TotpEntry 'nope' (Read-TotpStore $TotpPath) } | Should Throw 'не найдена'
    }

    It 'битый файл: ошибка, файл не перезаписывается' {
        $bad = Join-Path $TestDrive 'bad.2fa'
        [IO.File]::WriteAllText($bad, '{ "entries": [ ')
        { Add-IdentityTotp 't-1' 'JBSWY3DPEHPK3PXP' 'X' '' $bad } | Should Throw 'не читается'
        [IO.File]::ReadAllText($bad) | Should Be '{ "entries": [ '
    }

    It 'экспорт ссылок otpauth по личностям' {
        $p = Join-Path $TestDrive 'exp.2fa'
        [void](Add-IdentityTotp 'e-1' 'otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub' '' '' $p)
        [void](Add-IdentityTotp 'e-2' 'GEZDGNBVGY3TQOJQ' 'Outlook' 'bob' $p)
        $x = Get-TotpExportRows @('e-1') (Read-TotpStore $p)
        $x.Rows.Count | Should Be 1
        $x.Rows[0].Uri | Should Be 'otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub'
        $all = Get-TotpExportRows $null (Read-TotpStore $p)
        $txt = Join-Path $TestDrive 'otp.txt'
        Export-TotpUris $all.Rows $txt | Should Be 2
        @([IO.File]::ReadAllLines($txt) | Where-Object { $_ }).Count | Should Be 2
    }

    It 'переименование, удаление и восстановление переносят записи' {
        $p = Join-Path $TestDrive 'move.2fa'
        [void](Add-IdentityTotp 'x' 'JBSWY3DPEHPK3PXP' 'GitHub' '' $p)
        Rename-IdentityTotp 'x' 'x2' $p | Should Be 1
        @(Get-IdentityTotp 'x2' (Read-TotpStore $p)).Count | Should Be 1
        Set-IdentityTotpDeleted 'x2' '2026-12-06 120000 x2' $p | Should Be 1
        @(Get-IdentityTotp 'x2' (Read-TotpStore $p)).Count | Should Be 0
        { Get-TotpEntry (Read-TotpStore $p)[0]['id'] (Read-TotpStore $p) } | Should Throw 'не найдена'
        Restore-IdentityTotp '2026-12-06 120000 x2' 'x3' $p | Should Be 1
        $back = @(Get-IdentityTotp 'x3' (Read-TotpStore $p))
        $back.Count | Should Be 1
        $back[0].Contains('deleted') | Should Be $false
    }

    It 'Remove-Identity и Restore-Identity: записи 2FA помечаются и возвращаются' {
        $ids = Join-Path $TestDrive 'ids'
        [void](New-Item -ItemType Directory -Force $ids)
        $ProfilesDir = $ids
        $ResultsPath = Join-Path $ids '.results'
        $TotpPath = Join-Path $ids '.2fa'
        $TrashRoot = Join-Path $TestDrive 'trash'
        $BrowserProfilesRoot = Join-Path $TestDrive 'profiles'
        $FavoritesPath = Join-Path $ids '.favorites'
        $FoldersPath = Join-Path $ids '.folders'
        $LastPath = Join-Path $ids '.last'
        Copy-Item (Join-Path (Split-Path $PSScriptRoot) 'examples\example-us.json') (Join-Path $ids 'del-1.json')
        [void](Add-IdentityTotp 'del-1' 'JBSWY3DPEHPK3PXP' 'GitHub' '' $TotpPath)
        Mock Remove-IdentityShortcuts { 0 }
        $r = Remove-Identity 'del-1'
        (Read-TotpStore $TotpPath)[0]['deleted'] | Should Be (Split-Path $r.Trash -Leaf)
        [void](Restore-Identity $r.Trash 'del-2')
        $back = Read-TotpStore $TotpPath
        $back[0]['identity'] | Should Be 'del-2'
        $back[0].Contains('deleted') | Should Be $false
    }
}

Describe '2FA: файл кодов и QR' {
    $TotpPath = Join-Path $TestDrive 'codes.2fa'

    It 'файл кодов: без секрета, коды с текущего интервала, срок в границах' {
        $e = Add-IdentityTotp 'c-1' 'otpauth://totp/Site%20%3Cx%3E:a?secret=JBSWY3DPEHPK3PXP&issuer=Site%20%3Cx%3E' '' '' $TotpPath
        $path = Join-Path $TestDrive 'codes.html'
        $until = New-TotpCodesFile $e 2 $path
        $html = [IO.File]::ReadAllText($path)
        $html | Should Not Match 'JBSWY3DPEHPK3PXP'
        $html | Should Match 'Site &lt;x&gt;'
        $html -match 'var START = (\d+), PERIOD = 30, DIGITS = 6, CODES = "(\d+)"' | Should Be $true
        $start = [long]$Matches[1]; $codes = $Matches[2]
        $codes.Length | Should Be (240 * 6)
        $key = ConvertFrom-Base32 'JBSWY3DPEHPK3PXP'
        $codes.Substring(0, 6) | Should Be (Get-TotpCode $key -Step $start)
        $codes.Substring(239 * 6, 6) | Should Be (Get-TotpCode $key -Step ($start + 239))
        ($until - (Get-Date)).TotalMinutes | Should BeGreaterThan 119
        { New-TotpCodesFile $e 0 $path } | Should Throw 'от 1 до'
        { New-TotpCodesFile $e ($TotpCodesMaxHours + 1) $path } | Should Throw 'от 1 до'
    }

    It 'QR: размер по версии, искатели, синхронизация, тёмный модуль, служебные биты' {
        $m = New-QrMatrix 'A'
        $m.GetLength(0) | Should Be 21
        $uri = 'otpauth://totp/ACME%20Co:john.doe%40email.com?secret=HXDMVJECJJWSRB3HWIZR4IFUGFTMXBOZ&issuer=ACME%20Co'
        $m = New-QrMatrix $uri
        $n = $m.GetLength(0)
        (($n - 17) % 4) | Should Be 0
        foreach ($c in @(@(0, 0), @(0, ($n - 7)), @(($n - 7), 0))) {
            for ($i = 0; $i -lt 7; $i++) {
                $m[$c[0], ($c[1] + $i)] | Should Be $true
                $m[($c[0] + 6), ($c[1] + $i)] | Should Be $true
                $m[($c[0] + $i), $c[1]] | Should Be $true
            }
            $m[($c[0] + 3), ($c[1] + 3)] | Should Be $true
            $m[($c[0] + 1), ($c[1] + 1)] | Should Be $false
        }
        for ($i = 8; $i -lt $n - 8; $i++) { $m[6, $i] | Should Be ($i % 2 -eq 0); $m[$i, 6] | Should Be ($i % 2 -eq 0) }
        $m[($n - 8), 8] | Should Be $true
        # Служебные биты: обе копии одинаковы, BCH-код верен, уровень коррекции M.
        $bit = { param($y, $x) if ($m[$y, $x]) { 1 } else { 0 } }
        $a = 0; $b = 0
        for ($i = 0; $i -le 5; $i++) { $a = $a -bor ((& $bit $i 8) -shl $i) }
        $a = $a -bor ((& $bit 7 8) -shl 6) -bor ((& $bit 8 8) -shl 7) -bor ((& $bit 8 7) -shl 8)
        for ($i = 9; $i -lt 15; $i++) { $a = $a -bor ((& $bit 8 (14 - $i)) -shl $i) }
        for ($i = 0; $i -lt 8; $i++) { $b = $b -bor ((& $bit 8 ($n - 1 - $i)) -shl $i) }
        for ($i = 8; $i -lt 15; $i++) { $b = $b -bor ((& $bit ($n - 15 + $i) 8) -shl $i) }
        $a | Should Be $b
        $raw = $a -bxor 0x5412
        $data = $raw -shr 10
        $rem = $data
        for ($i = 0; $i -lt 10; $i++) { $rem = ($rem -shl 1) -bxor (($rem -shr 9) * 0x537) }
        (($data -shl 10) -bor $rem) | Should Be $raw
        ($data -shr 3) | Should Be 0
        { New-QrMatrix ('x' * 3000) } | Should Throw
    }

    It 'QR в консоли и PNG' {
        $m = New-QrMatrix 'otpauth://totp/a?secret=JBSWY3DPEHPK3PXP'
        $lines = @(Format-QrText $m)
        $lines.Count | Should Be ([Math]::Ceiling(($m.GetLength(0) + 4) / 2))
        $lines[0].Length | Should Be ($m.GetLength(0) + 4)
        $png = Join-Path $TestDrive 'qr.png'
        Save-QrPng $m $png 4
        Add-Type -AssemblyName System.Drawing
        $img = [System.Drawing.Image]::FromFile($png)
        try { $img.Width | Should Be (($m.GetLength(0) + 8) * 4) } finally { $img.Dispose() }
    }
}
