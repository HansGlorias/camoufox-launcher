#Requires -Version 5.1
# Тесты лаунчера на Pester 3.4 (встроен в Windows). Код выхода — число упавших тестов.
param([string]$TestName)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 3.4.0
$params = @{ Path = $PSScriptRoot; PassThru = $true }
if ($TestName) { $params['TestName'] = $TestName }
$r = Invoke-Pester @params
exit $r.FailedCount
