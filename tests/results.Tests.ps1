#Requires -Version 5.1
<#
    Тесты журнала результатов (launcher\results.ps1) на Pester 3.4: запись и снимок
    условий, напоминания проверить вход, сводка по сервисам, перенос записей при
    переименовании, удалении и восстановлении личности. Файлы — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript

function New-ResultSummary([hashtable]$Props) {
    $s = [pscustomobject]@{
        Name = 'r-1'; Proxy = $null; ProxyRef = $null; ProxyCheck = $null; BrowserDataDir = $null
        Switches = @{ ublock = $true; realGpu = $true }; RenderNote = $null; BrowserCheck = $null
    }
    foreach ($k in $Props.Keys) { $s.$k = $Props[$k] }
    return $s
}

function New-ResultEntry([string]$Identity, [string]$Service, [string]$Outcome, [datetime]$Date, [string]$Deleted) {
    $e = [ordered]@{ id = [guid]::NewGuid().ToString('N').Substring(0, 12); date = $Date.ToString('yyyy-MM-dd HH:mm'); identity = $Identity; service = $Service; outcome = $Outcome }
    if ($Deleted) { $e['deleted'] = $Deleted }
    return $e
}

Describe 'Журнал результатов' {
    $path = Join-Path $TestDrive '.results'
    $ProxyJournalPath = Join-Path $TestDrive '.proxy-journal.log'

    It 'запись без прокси: итог, заметка, снимок условий; файл читается обратно' {
        $dir = Join-Path $TestDrive 'profile-r1'
        [void](New-Item -ItemType Directory -Force $dir)
        $s = New-ResultSummary @{ BrowserDataDir = $dir; Switches = @{ ublock = $false; realGpu = $true } }
        $e = Add-IdentityResult $s 'Outlook' 'registered' '  с первого раза  ' $path
        $e.outcome | Should Be 'registered'
        $e.note | Should Be 'с первого раза'
        $e.context['proxy'] | Should Be 'нет'
        $e.context['ublock'] | Should Be $false
        $e.context['warmups'] | Should Be 0
        $e.context['profileDays'] | Should Be 0
        $all = Read-Results $path
        $all.Count | Should Be 1
        $all[0]['identity'] | Should Be 'r-1'
        (Format-ResultContext $all[0]['context']) | Should Match 'без прокси'
        (Format-ResultContext $all[0]['context']) | Should Match 'uBlock выкл'
    }

    It 'прокси через учётную запись: IP, ASN и страна из последней удачной строки журнала IP' {
        $lines = @(
            '{"t":"2026-12-05 10:00:00","name":"r-2","ip":"1.1.1.1","asn":1,"cc":"ID","ok":true}'
            '{"t":"2026-12-06 09:00:00","name":"r-2","ip":"2.2.2.2","asn":9340,"org":"Indosat","cc":"ID","ok":true}'
            '{"t":"2026-12-06 09:05:00","name":"r-2","ip":"3.3.3.3","ok":false}'
            '{"t":"2026-12-06 09:06:00","name":"other","ip":"4.4.4.4","ok":true}'
        )
        [IO.File]::WriteAllText($ProxyJournalPath, ($lines -join "`n") + "`n")
        $s = New-ResultSummary @{ Name = 'r-2'; ProxyRef = [pscustomobject]@{ Account = 'dataimpulse' } }
        $ctx = New-ResultContext $s
        $ctx['proxy'] | Should Be '@dataimpulse'
        $ctx['ip'] | Should Be '2.2.2.2'
        $ctx['asn'] | Should Be 9340
        $ctx['country'] | Should Be 'ID'
        $ctx['ipChecked'] | Should Be '2026-12-06 09:00'
        (Format-ResultContext $ctx) | Should Match 'IP 2\.2\.2\.2 AS9340 ID'
    }

    It 'название сервиса берётся как в прежних записях, неверный итог и пустой сервис — ошибка' {
        $s = New-ResultSummary @{}
        (Add-IdentityResult $s 'outlook' 'alive' '' $path).service | Should Be 'Outlook'
        (Add-IdentityResult $s 'My Site' 'registered' '' $path).service | Should Be 'My Site'
        (Add-IdentityResult $s 'my site' 'alive' '' $path).service | Should Be 'My Site'
        { Add-IdentityResult $s 'Outlook' 'nope' '' $path } | Should Throw 'неизвестен'
        { Add-IdentityResult $s '   ' 'alive' '' $path } | Should Throw 'укажите сервис'
    }

    It 'удаление записи по id' {
        $id = (Read-Results $path)[-1]['id']
        Remove-IdentityResult $id $path
        @(Read-Results $path | Where-Object { $_['id'] -eq $id }).Count | Should Be 0
        { Remove-IdentityResult $id $path } | Should Throw 'не найдена'
    }

    It 'битый файл: ошибка, файл не перезаписывается' {
        $bad = Join-Path $TestDrive 'bad.results'
        [IO.File]::WriteAllText($bad, '{ "entries": [ ')
        { Add-IdentityResult (New-ResultSummary @{}) 'Gmail' 'registered' '' $bad } | Should Throw 'не читается'
        [IO.File]::ReadAllText($bad) | Should Be '{ "entries": [ '
    }

    It 'напоминания: через сутки, затем через 7 дней; после блокировки — нет' {
        $reg = [datetime]'2026-12-01 12:00'
        $e = @(New-ResultEntry 'a' 'Outlook' 'registered' $reg)
        $r = @(Get-ResultReminders $e ([datetime]'2026-12-01 20:00'))
        $r.Count | Should Be 1
        $r[0].Day | Should Be 1
        $r[0].IsDue | Should Be $false
        @(Get-ResultReminders $e ([datetime]'2026-12-02 11:00'))[0].IsDue | Should Be $true
        (Format-ResultReminder $r[0] ([datetime]'2026-12-01 20:00')) | Should Match 'Outlook: проверить вход через сутки после регистрации — завтра'

        $e += New-ResultEntry 'a' 'Outlook' 'alive' ([datetime]'2026-12-02 13:00')
        $r = @(Get-ResultReminders $e ([datetime]'2026-12-03 10:00'))
        $r[0].Day | Should Be 7
        $r[0].Due | Should Be ([datetime]'2026-12-08 12:00')
        $r[0].IsDue | Should Be $false

        $e2 = $e + @(New-ResultEntry 'a' 'Outlook' 'alive' ([datetime]'2026-12-08 13:00'))
        @(Get-ResultReminders $e2 ([datetime]'2026-12-09 10:00')).Count | Should Be 0
        $e3 = $e + @(New-ResultEntry 'a' 'Outlook' 'suspended' ([datetime]'2026-12-04 09:00'))
        @(Get-ResultReminders $e3 ([datetime]'2026-12-09 10:00')).Count | Should Be 0
        # Проверка раньше суток не засчитывается отметке «через сутки».
        $e4 = @((New-ResultEntry 'a' 'Gmail' 'registered' $reg), (New-ResultEntry 'a' 'Gmail' 'alive' ([datetime]'2026-12-01 14:00')))
        @(Get-ResultReminders $e4 ([datetime]'2026-12-02 12:30'))[0].Day | Should Be 1
    }

    It 'сводка по сервисам: попытки, регистрации, телефон, отказы, блокировки, живые через 7 дней' {
        $d = [datetime]'2026-11-20 10:00'
        $e = @(
            (New-ResultEntry 'a' 'Outlook' 'captcha' $d)
            (New-ResultEntry 'a' 'Outlook' 'registered' $d.AddMinutes(5))
            (New-ResultEntry 'a' 'Outlook' 'alive' $d.AddDays(7))
            (New-ResultEntry 'b' 'Outlook' 'blocked' $d)
            (New-ResultEntry 'c' 'outlook' 'phone' $d)
            (New-ResultEntry 'c' 'Outlook' 'registered' $d.AddMinutes(10))
            (New-ResultEntry 'c' 'Outlook' 'suspended' $d.AddDays(2))
            # Удалённая личность с тем же именем — отдельная попытка.
            (New-ResultEntry 'b' 'Outlook' 'registered' $d 'trash-b')
            (New-ResultEntry 'a' 'Gmail' 'phone' $d)
        )
        $stats = @(Get-ResultStats $e)
        $o = $stats | Where-Object { $_.Service -ieq 'Outlook' }
        $o.Attempts | Should Be 4
        $o.Registered | Should Be 3
        $o.Captcha | Should Be 1
        $o.Phone | Should Be 1
        $o.Blocked | Should Be 1
        $o.Suspended | Should Be 1
        $o.Alive7 | Should Be 1
        $g = $stats | Where-Object { $_.Service -eq 'Gmail' }
        $g.Attempts | Should Be 1
        $g.Registered | Should Be 0
        $g.Blocked | Should Be 0
    }

    It 'переименование, удаление и восстановление переносят записи' {
        $p = Join-Path $TestDrive 'move.results'
        Save-Results @((New-ResultEntry 'x' 'Outlook' 'registered' (Get-Date)), (New-ResultEntry 'y' 'Gmail' 'phone' (Get-Date))) $p
        Rename-IdentityResults 'x' 'x2' $p | Should Be 1
        @(Get-IdentityResults 'x2' (Read-Results $p)).Count | Should Be 1
        Set-IdentityResultsDeleted 'x2' '2026-12-06 120000 x2' $p | Should Be 1
        @(Get-IdentityResults 'x2' (Read-Results $p)).Count | Should Be 0
        # Новая личность с тем же именем не получает записи удалённой.
        Rename-IdentityResults 'x2' 'x3' $p | Should Be 0
        Restore-IdentityResults '2026-12-06 120000 x2' 'x4' $p | Should Be 1
        $back = @(Get-IdentityResults 'x4' (Read-Results $p))
        $back.Count | Should Be 1
        $back[0].Contains('deleted') | Should Be $false
        @(Get-IdentityResults 'y' (Read-Results $p)).Count | Should Be 1
    }

    It 'Remove-Identity и Restore-Identity: записи помечаются и возвращаются' {
        $ids = Join-Path $TestDrive 'ids'
        [void](New-Item -ItemType Directory -Force $ids)
        $ProfilesDir = $ids
        $ResultsPath = Join-Path $ids '.results'
        $TrashRoot = Join-Path $TestDrive 'trash'
        $BrowserProfilesRoot = Join-Path $TestDrive 'profiles'
        $FavoritesPath = Join-Path $ids '.favorites'
        $FoldersPath = Join-Path $ids '.folders'
        $LastPath = Join-Path $ids '.last'
        Copy-Item (Join-Path (Split-Path $PSScriptRoot) 'examples\example-us.json') (Join-Path $ids 'del-1.json')
        Save-Results @(New-ResultEntry 'del-1' 'Outlook' 'registered' (Get-Date)) $ResultsPath
        Mock Remove-IdentityShortcuts { 0 }
        $r = Remove-Identity 'del-1'
        $marked = Read-Results $ResultsPath
        $marked[0]['deleted'] | Should Be (Split-Path $r.Trash -Leaf)
        [void](Restore-Identity $r.Trash 'del-2')
        $back = Read-Results $ResultsPath
        $back[0]['identity'] | Should Be 'del-2'
        $back[0].Contains('deleted') | Should Be $false
    }
}
