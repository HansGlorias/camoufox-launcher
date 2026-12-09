#Requires -Version 5.1
<#
    Журнал результатов: итоги регистраций и проверок входа на сайтах по личностям.

    Запись — сервис (сайт), итог, заметка и снимок условий на момент записи: машина
    и VM, прокси и последний IP с провайдером и страной, возраст профиля, прогрев,
    uBlock, настоящая видеокарта, расхождение видеокарты с отрисовкой, проверка
    браузером. По снимкам видно, при каких условиях регистрация проходит, а при
    каких сайт отказывает.

    Новые учётные записи часто блокируются не при регистрации, а через несколько
    дней, поэтому после «Зарегистрирована» журнал напоминает проверить вход через
    1 и 7 дней ($ResultCheckDays).

    Файл общий для всех личностей: identities\.results (JSON), входит в резервную
    копию. Переименование личности переносит её записи на новое имя. Удаление
    помечает записи (deleted = каталог удалённой): они остаются в общей сводке и
    возвращаются вместе с личностью при восстановлении.
    Подключается точкой в конце camoufox-core.ps1.
#>

$ResultsPath = Join-Path $ProfilesDir '.results'
$ResultsVersion = 1
$ResultCheckDays = @(1, 7)
$ResultNoteMax = 500
$ResultServiceMax = 60

# Stage: reg — итог попытки регистрации, check — проверка входа после регистрации.
$ResultOutcomes = [ordered]@{
    registered = @{ Title = 'Зарегистрирована'; Tone = 'ok'; Stage = 'reg'; Hint = 'Учётная запись создана' }
    phone      = @{ Title = 'Запрошен телефон'; Tone = 'warn'; Stage = 'reg'; Hint = 'Сайт потребовал номер телефона; итог после ввода номера — отдельной записью' }
    captcha    = @{ Title = 'Капча'; Tone = 'warn'; Stage = 'reg'; Hint = 'Сайт показал капчу или проверку; пройдена ли — в заметке' }
    blocked    = @{ Title = 'Отказ в регистрации'; Tone = 'err'; Stage = 'reg'; Hint = 'Сайт отказал в регистрации или заблокировал попытку' }
    alive      = @{ Title = 'Вход работает'; Tone = 'ok'; Stage = 'check'; Hint = 'Вход в зарегистрированную учётную запись выполнен без ограничений' }
    suspended  = @{ Title = 'Учётная запись заблокирована'; Tone = 'err'; Stage = 'check'; Hint = 'Учётная запись заблокирована или требует подтверждения для разблокировки' }
}

# Сервисы в списке окна; введённые раньше добавляются к ним.
$ResultServices = @('Outlook', 'Gmail', 'Yahoo Mail', 'Proton Mail', 'GMX', 'Zoho Mail')

function ConvertTo-ResultDate([string]$Text) {
    try { return [datetime]::ParseExact($Text, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
}

# Все записи, от старых к новым. Битый файл — исключение: дописывать в него нельзя,
# иначе записи будут потеряны.
function Read-Results([string]$Path = $ResultsPath) {
    $list = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $Path)) { return ,$list }
    try { $doc = Read-ProfileDocument $Path }
    catch { throw "журнал результатов $Path не читается: $($_.Exception.Message)" }
    if ($doc -isnot [System.Collections.IDictionary]) { throw "журнал результатов ${Path}: нужен объект { `"entries`": [ ... ] }" }
    foreach ($e in @($doc['entries'])) {
        if ($e -is [System.Collections.IDictionary] -and $e['identity'] -and $e['service'] -and $e['outcome'] -and (ConvertTo-ResultDate ([string]$e['date']))) {
            [void]$list.Add($e)
        }
    }
    $sorted = New-Object System.Collections.ArrayList
    foreach ($e in @($list | Sort-Object { [string]$_['date'] })) { [void]$sorted.Add($e) }
    return ,$sorted
}

function Save-Results($Entries, [string]$Path = $ResultsPath) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    $doc = [ordered]@{ version = $ResultsVersion; entries = @($Entries) }
    $text = ConvertTo-Json -InputObject $doc -Depth 6
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Снимок условий для записи. Пароли и логины прокси не записываются.
function New-ResultContext($Summary) {
    $ctx = [ordered]@{ machine = $env:COMPUTERNAME; vm = [bool]$VmKind }
    if ($Summary.ProxyRef) { $ctx['proxy'] = '@' + [string]$Summary.ProxyRef.Account }
    elseif ($Summary.Proxy) { $ctx['proxy'] = 'свой' }
    else { $ctx['proxy'] = 'нет' }
    if ($Summary.Proxy -or $Summary.ProxyRef) {
        $last = $null
        try { $last = @(Read-ProxyJournal 0 | Where-Object { $_.name -ceq $Summary.Name -and $_.ok }) | Select-Object -Last 1 } catch { }
        if ($last -and $last.ip) {
            $ctx['ip'] = [string]$last.ip
            if ($null -ne $last.asn) { $ctx['asn'] = $last.asn }
            if ($last.org) { $ctx['org'] = [string]$last.org }
            if ($last.cc) { $ctx['country'] = [string]$last.cc }
            $ctx['ipChecked'] = ([string]$last.t).Substring(0, [Math]::Min(16, ([string]$last.t).Length))
        } elseif ($Summary.ProxyCheck -and $Summary.ProxyCheck['ip']) {
            $ctx['ip'] = [string]$Summary.ProxyCheck['ip']
            if ($Summary.ProxyCheck['country']) { $ctx['country'] = [string]$Summary.ProxyCheck['country'] }
            if ($Summary.ProxyCheck['checked']) { $ctx['ipChecked'] = [string]$Summary.ProxyCheck['checked'] }
        }
    }
    if ($Summary.BrowserDataDir -and (Test-Path -LiteralPath $Summary.BrowserDataDir)) {
        $ctx['profileDays'] = [int][Math]::Floor(((Get-Date) - (Get-Item -LiteralPath $Summary.BrowserDataDir).CreationTime).TotalDays)
        $warm = @(Read-WarmupLog $Summary)
        $ctx['warmups'] = $warm.Count
        if ($warm.Count) { $ctx['lastWarmup'] = [string]$warm[-1]['date'] }
    }
    if ($Summary.Switches) {
        $ctx['ublock'] = [bool]$Summary.Switches['ublock']
        $ctx['realGpu'] = [bool]$Summary.Switches['realGpu']
    }
    $ctx['gpuMismatch'] = [bool]$Summary.RenderNote
    if ($Summary.BrowserCheck) { $ctx['browserCheck'] = [bool]($Summary.BrowserCheck['ok'] -ne $false) }
    return $ctx
}

# Краткая строка снимка: «хост · IP 1.2.3.4 AS9340 ID · профиль 3 дн. · прогрев 2 · uBlock выкл».
function Format-ResultContext($Ctx) {
    if ($Ctx -isnot [System.Collections.IDictionary]) { return '' }
    $parts = @()
    $parts += $(if ($Ctx['vm']) { 'VM' } else { 'хост' })
    if ($Ctx['ip']) {
        $ip = "IP $($Ctx['ip'])"
        if ($null -ne $Ctx['asn']) { $ip += " AS$($Ctx['asn'])" }
        if ($Ctx['country']) { $ip += " $($Ctx['country'])" }
        $parts += $ip
    } elseif ($Ctx['proxy'] -eq 'нет') { $parts += 'без прокси' }
    if ($null -ne $Ctx['profileDays']) { $parts += "профиль $($Ctx['profileDays']) дн." }
    if ($null -ne $Ctx['warmups']) { $parts += $(if ($Ctx['warmups']) { "прогрев $($Ctx['warmups'])" } else { 'без прогрева' }) }
    if ($Ctx.Contains('ublock')) { $parts += $(if ($Ctx['ublock']) { 'uBlock вкл' } else { 'uBlock выкл' }) }
    if ($Ctx['gpuMismatch']) { $parts += 'видеокарта не та, что выполняет отрисовку' }
    return $parts -join ' · '
}

function Test-ResultService([string]$Service) {
    $t = $Service.Trim()
    if (-not $t) { return 'укажите сервис' }
    if ($t.Length -gt $ResultServiceMax) { return "название сервиса — не длиннее $ResultServiceMax знаков" }
    return $null
}

function Add-IdentityResult($Summary, [string]$Service, [string]$Outcome, [string]$Note, [string]$Path = $ResultsPath) {
    if (-not $ResultOutcomes.Contains($Outcome)) { throw "итог '$Outcome' неизвестен (есть: $(@($ResultOutcomes.Keys) -join ', '))" }
    $bad = Test-ResultService $Service
    if ($bad) { throw $bad }
    $note = ([string]$Note).Trim()
    if ($note.Length -gt $ResultNoteMax) { $note = $note.Substring(0, $ResultNoteMax) }
    # Название сервиса — как в списке или прежних записях (Outlook и outlook — один сервис).
    $entries = Read-Results $Path
    $service = $Service.Trim()
    $listed = @($ResultServices | Where-Object { $_ -ieq $service })
    $known = @($entries | Where-Object { [string]$_['service'] -ieq $service } | Select-Object -Last 1)
    if ($listed.Count) { $service = $listed[0] } elseif ($known.Count) { $service = [string]$known[0]['service'] }
    $entry = [ordered]@{
        id = [guid]::NewGuid().ToString('N').Substring(0, 12)
        date = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        identity = $Summary.Name; service = $service; outcome = $Outcome
    }
    if ($note) { $entry['note'] = $note }
    $entry['context'] = New-ResultContext $Summary
    [void]$entries.Add($entry)
    Save-Results $entries $Path
    return $entry
}

function Remove-IdentityResult([string]$Id, [string]$Path = $ResultsPath) {
    $entries = Read-Results $Path
    $keep = @($entries | Where-Object { [string]$_['id'] -cne $Id })
    if ($keep.Count -eq $entries.Count) { throw 'запись не найдена: возможно, она уже удалена' }
    Save-Results $keep $Path
}

# Записи личности (без помеченных удалёнными), от старых к новым.
function Get-IdentityResults([string]$Name, $Entries) {
    if ($null -eq $Entries) { $Entries = Read-Results }
    return @($Entries | Where-Object { [string]$_['identity'] -ceq $Name -and -not $_['deleted'] })
}

# Напоминания проверить вход: для каждого сервиса с последней регистрацией без
# блокировки после неё — ближайшая непроверенная отметка из $ResultCheckDays.
# Проверка засчитывается отметке, если сделана не раньше, чем за 4 часа до неё.
function Get-ResultReminders($Entries, [datetime]$Now = (Get-Date)) {
    $out = @()
    foreach ($group in @($Entries | Group-Object { ([string]$_['service']).ToLowerInvariant() })) {
        $items = @($group.Group | Sort-Object { [string]$_['date'] })
        $reg = @($items | Where-Object { $_['outcome'] -eq 'registered' }) | Select-Object -Last 1
        if (-not $reg) { continue }
        $regDate = ConvertTo-ResultDate $reg['date']
        $after = @($items | Where-Object { $ResultOutcomes[[string]$_['outcome']].Stage -eq 'check' -and (ConvertTo-ResultDate $_['date']) -ge $regDate })
        if (@($after | Where-Object { $_['outcome'] -eq 'suspended' }).Count) { continue }
        foreach ($day in $ResultCheckDays) {
            $mark = $regDate.AddDays($day)
            $done = @($after | Where-Object { (ConvertTo-ResultDate $_['date']) -ge $mark.AddHours(-4) }).Count
            if ($done) { continue }
            $out += [pscustomobject]@{ Service = [string]$reg['service']; Day = $day; Due = $mark; IsDue = ($Now -ge $mark.AddHours(-4)) }
            break
        }
    }
    return @($out | Sort-Object Due)
}

function Format-ResultReminder($Reminder, [datetime]$Now = (Get-Date)) {
    $when = if ($Reminder.IsDue) { 'пора' } elseif ($Reminder.Due.Date -eq $Now.Date) { 'сегодня после ' + $Reminder.Due.ToString('HH:mm') }
            elseif ($Reminder.Due.Date -eq $Now.Date.AddDays(1)) { 'завтра' } else { $Reminder.Due.ToString('dd.MM') }
    $after = if ($Reminder.Day -eq 1) { 'через сутки' } else { "через $($Reminder.Day) дн." }
    return "$($Reminder.Service): проверить вход $after после регистрации — $when"
}

# Сводка для -Info и окна: Entries, Reminders, Text, Error.
function Get-IdentityResultsState($Summary) {
    $state = [pscustomobject]@{ Entries = @(); Reminders = @(); Text = 'записей нет'; Error = $null }
    try { $state.Entries = @(Get-IdentityResults $Summary.Name) } catch { $state.Error = $_.Exception.Message; $state.Text = $state.Error; return $state }
    if (-not $state.Entries.Count) { return $state }
    $state.Reminders = @(Get-ResultReminders $state.Entries)
    $last = @{}
    foreach ($e in $state.Entries) { $last[([string]$e['service']).ToLowerInvariant()] = $e }
    $state.Text = (@($last.Values | Sort-Object { [string]$_['date'] } | ForEach-Object {
        '{0} — {1} {2}' -f $_['service'], $ResultOutcomes[[string]$_['outcome']].Title.ToLowerInvariant(), ([string]$_['date']).Substring(0, 10)
    }) -join '; ')
    return $state
}

# Сводка по сервисам для всех личностей, включая удалённые. Попытка — пара
# личность + сервис. Итог попытки: зарегистрирована, если есть такая запись,
# иначе последний итог регистрации. Через 7 дней: вход работает, если проверка
# сделана не раньше 7 дней после регистрации и блокировки после регистрации нет.
function Get-ResultStats($Entries) {
    $out = @()
    foreach ($svc in @($Entries | Group-Object { ([string]$_['service']).ToLowerInvariant() } | Sort-Object Name)) {
        $stat = [ordered]@{ Service = [string]@($svc.Group)[-1]['service']; Attempts = 0; Registered = 0; Phone = 0; Captcha = 0; Blocked = 0; Suspended = 0; Alive7 = 0 }
        foreach ($pair in @($svc.Group | Group-Object { [string]$_['identity'] + '|' + [string]$_['deleted'] })) {
            $items = @($pair.Group | Sort-Object { [string]$_['date'] })
            $regs = @($items | Where-Object { $ResultOutcomes[[string]$_['outcome']].Stage -eq 'reg' })
            if (-not $regs.Count) { continue }
            $stat.Attempts++
            if (@($regs | Where-Object { $_['outcome'] -eq 'phone' }).Count) { $stat.Phone++ }
            if (@($regs | Where-Object { $_['outcome'] -eq 'captcha' }).Count) { $stat.Captcha++ }
            $reg = @($regs | Where-Object { $_['outcome'] -eq 'registered' }) | Select-Object -Last 1
            if (-not $reg) {
                if ($regs[-1]['outcome'] -eq 'blocked') { $stat.Blocked++ }
                continue
            }
            $stat.Registered++
            $regDate = ConvertTo-ResultDate $reg['date']
            $checks = @($items | Where-Object { $ResultOutcomes[[string]$_['outcome']].Stage -eq 'check' -and (ConvertTo-ResultDate $_['date']) -ge $regDate })
            if (@($checks | Where-Object { $_['outcome'] -eq 'suspended' }).Count) { $stat.Suspended++; continue }
            if (@($checks | Where-Object { $_['outcome'] -eq 'alive' -and (ConvertTo-ResultDate $_['date']) -ge $regDate.AddDays(7).AddHours(-4) }).Count) { $stat.Alive7++ }
        }
        $out += [pscustomobject]$stat
    }
    return $out
}

# Переименование личности: записи переходят на новое имя.
function Rename-IdentityResults([string]$Old, [string]$New, [string]$Path = $ResultsPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-Results $Path
    $n = 0
    foreach ($e in $entries) { if ([string]$e['identity'] -ceq $Old -and -not $e['deleted']) { $e['identity'] = $New; $n++ } }
    if ($n) { Save-Results $entries $Path }
    return $n
}

# Удаление личности: записи помечаются каталогом удалённой (остаются в сводке).
function Set-IdentityResultsDeleted([string]$Name, [string]$TrashName, [string]$Path = $ResultsPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-Results $Path
    $n = 0
    foreach ($e in $entries) { if ([string]$e['identity'] -ceq $Name -and -not $e['deleted']) { $e['deleted'] = $TrashName; $n++ } }
    if ($n) { Save-Results $entries $Path }
    return $n
}

# Восстановление: записи удалённой личности возвращаются, с новым именем, если оно другое.
function Restore-IdentityResults([string]$TrashName, [string]$Name, [string]$Path = $ResultsPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $entries = Read-Results $Path
    $n = 0
    foreach ($e in $entries) {
        if ([string]$e['deleted'] -ceq $TrashName) { $e.Remove('deleted'); $e['identity'] = $Name; $n++ }
    }
    if ($n) { Save-Results $entries $Path }
    return $n
}
