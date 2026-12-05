#Requires -Version 5.1
<#
    Тесты прогрева профиля (launcher\warmup.ps1) на Pester 3.4: страна личности,
    выбор адресов по наборам, свои наборы поверх готовых, журнал в профиле браузера.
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
