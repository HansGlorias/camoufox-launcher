#Requires -Version 5.1
<#
    Тесты прогрева профиля (launcher\warmup.ps1) на Pester 3.4: страна личности,
    выбор адресов по наборам, свои наборы поверх готовых, сайты проверки IP,
    журнал в профиле браузера.
    Браузер не запускается; файлы — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript

function New-TestSummary([hashtable]$Props) {
    $s = [pscustomobject]@{ ProxyPin = $null; Generated = $null; ProxyRef = $null; Config = [ordered]@{}; BrowserDataDir = $null }
    foreach ($k in $Props.Keys) { $s.$k = $Props[$k] }
    return $s
}

Describe 'Прогрев профиля' {
    $script:SavedWarmupFile = $WarmupFile
    $WarmupFile = Join-Path $TestDrive 'my-warmup-sites.json'

    It 'готовый файл наборов читается без ошибок' {
        $data = Read-WarmupSites
        $data.Errors.Count | Should Be 0
        @($data.Sets.Keys) -contains 'common' | Should Be $true
        @($data.Sets.Keys) -contains 'google' | Should Be $true
        @($data.Sets.Keys) -contains 'microsoft' | Should Be $true
        @($data.Sets.Keys) -contains 'anthropic' | Should Be $true
        $data.Countries.Contains('*') | Should Be $true
        $data.Countries.Contains('ID') | Should Be $true
    }

    It 'страна: привязка прокси, затем генерация, затем регион языка' {
        $pin = [pscustomobject]@{ Country = 'PH' }
        Get-IdentityCountry (New-TestSummary @{ ProxyPin = $pin; Generated = @{ country = 'ID' } }) | Should Be 'PH'
        Get-IdentityCountry (New-TestSummary @{ Generated = @{ country = 'id' } }) | Should Be 'ID'
        Get-IdentityCountry (New-TestSummary @{ Config = [ordered]@{ 'navigator.language' = 'de-DE' } }) | Should Be 'DE'
        Get-IdentityCountry (New-TestSummary @{}) | Should BeNullOrEmpty
    }

    It 'сайты страны: pick случайных адресов, Google страны подставляется' {
        $s = New-TestSummary @{ Generated = @{ country = 'ID' } }
        $plan = Get-WarmupPlan $s @('common', 'google')
        $plan.Country | Should Be 'ID'
        $plan.CountryListed | Should Be $true
        $plan.Errors.Count | Should Be 0
        $plan.Urls -contains 'https://www.google.co.id/' | Should Be $true
        # 4 из сайтов страны и Википедии + 3 адреса Google.
        $plan.Urls.Count | Should Be 7
        @($plan.Urls | Select-Object -Unique).Count | Should Be 7
    }

    It 'страны нет в списке — общие сайты и google.com' {
        $plan = Get-WarmupPlan (New-TestSummary @{ Generated = @{ country = 'ZW' } }) @('google')
        $plan.CountryListed | Should Be $false
        $plan.Urls -contains 'https://www.google.com/' | Should Be $true
    }

    It 'неизвестный набор — ошибка с перечнем наборов' {
        $plan = Get-WarmupPlan (New-TestSummary @{}) @('nope')
        $plan.Urls.Count | Should Be 0
        ($plan.Errors -join ' ') | Should Match "набора прогрева 'nope' нет"
    }

    It 'свой файл: новый набор и замена страны' {
        $own = '{ "sets": { "mine": { "title": "Свой", "urls": ["https://example.org/", "{country}"] } }, "countries": { "id": { "sites": ["https://example.id/"] } } }'
        [IO.File]::WriteAllText($WarmupFile, $own, (New-Object System.Text.UTF8Encoding($false)))
        try {
            $plan = Get-WarmupPlan (New-TestSummary @{ Generated = @{ country = 'ID' } }) @('mine')
            $plan.Errors.Count | Should Be 0
            ($plan.Urls | Sort-Object) -join ' ' | Should Be 'https://example.id/ https://example.org/'
            $plan.Titles[0] | Should Be 'Свой'
        } finally { Remove-Item -LiteralPath $WarmupFile -Force }
    }

    It 'неверные адреса в своём файле — ошибка, набор пропускается' {
        $bad = '{ "sets": { "bad": { "urls": ["ftp://x", "javascript:alert(1)"] } } }'
        [IO.File]::WriteAllText($WarmupFile, $bad, (New-Object System.Text.UTF8Encoding($false)))
        try {
            $data = Read-WarmupSites
            $data.Sets.Contains('bad') | Should Be $false
            ($data.Errors -join ' ') | Should Match 'неверные адреса'
        } finally { Remove-Item -LiteralPath $WarmupFile -Force }
    }

    It 'сайты проверки IP: набор ip по умолчанию, 2ip.io и BrowserLeaks' {
        $data = Read-WarmupSites
        @($data.Checks.Keys) -contains 'ip' | Should Be $true
        @($data.Sets.Keys) -contains 'ip' | Should Be $false
        $plan = Get-WarmupPlan (New-TestSummary @{}) -Check
        $plan.Check | Should Be $true
        $plan.Errors.Count | Should Be 0
        $plan.Sets -join ',' | Should Be 'ip'
        $plan.Urls -contains 'https://2ip.io/' | Should Be $true
        $plan.Urls -contains 'https://browserleaks.com/ip' | Should Be $true
    }

    It 'неизвестный набор проверки — ошибка и Missing' {
        $plan = Get-WarmupPlan (New-TestSummary @{}) @('nope') -Check
        $plan.Urls.Count | Should Be 0
        $plan.Missing -join ',' | Should Be 'nope'
        ($plan.Errors -join ' ') | Should Match "набора проверки 'nope' нет \(есть: ip"
    }

    It 'свой файл: набор проверки заменяет готовый' {
        $own = '{ "checks": { "ip": { "title": "Свой IP", "urls": ["https://example.org/ip"] } } }'
        [IO.File]::WriteAllText($WarmupFile, $own, (New-Object System.Text.UTF8Encoding($false)))
        try {
            $plan = Get-WarmupPlan (New-TestSummary @{}) @('ip') -Check
            $plan.Errors.Count | Should Be 0
            $plan.Urls -join ' ' | Should Be 'https://example.org/ip'
            $plan.Titles[0] | Should Be 'Свой IP'
        } finally { Remove-Item -LiteralPath $WarmupFile -Force }
    }

    It 'запуск с сайтами проверки в журнал прогрева не пишется' {
        $dir = Join-Path $TestDrive 'profile-check'
        $s = New-TestSummary @{ BrowserDataDir = $dir }
        Add-WarmupLogEntry $s (Get-WarmupPlan $s -Check)
        (Get-WarmupState $s).Count | Should Be 0
        Test-Path -LiteralPath (Join-Path $dir 'camoufox-warmup.json') | Should Be $false
    }

    It 'журнал в профиле браузера: запись и сводка' {
        $dir = Join-Path $TestDrive 'profile'
        $s = New-TestSummary @{ BrowserDataDir = $dir; Generated = @{ country = 'PH' } }
        (Get-WarmupState $s).Count | Should Be 0
        (Get-WarmupState $s).Text | Should Be 'не выполнялся'
        Add-WarmupLogEntry $s (Get-WarmupPlan $s @('common'))
        Add-WarmupLogEntry $s (Get-WarmupPlan $s @('google'))
        $state = Get-WarmupState $s
        $state.Count | Should Be 2
        $state.Text | Should Match 'сегодня'
        $state.Text | Should Match 'Google и YouTube'
        $state.Text | Should Match 'всего 2'
        $state.Last['country'] | Should Be 'PH'
    }

    It 'без собственного профиля журнал не пишется' {
        $s = New-TestSummary @{}
        { Add-WarmupLogEntry $s (Get-WarmupPlan $s @('common')) } | Should Not Throw
        (Get-WarmupState $s).Count | Should Be 0
    }

    $WarmupFile = $script:SavedWarmupFile
}
