#Requires -Version 5.1
<#
    Наблюдатель окон браузеров лаунчера (marks.ps1): у каждой личности своя кнопка
    в панели задач и значок с цветом метки. Один процесс на машину; запускается
    вместе с браузером, раз в 2 с задаёт свойства новым окнам и завершается через
    30 с после закрытия последнего браузера лаунчера.
#>
$ErrorActionPreference = 'Stop'
$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\CamoufoxLauncherWindowMarks', [ref]$created)
if (-not $created) { exit 0 }
try {
    . (Join-Path $PSScriptRoot 'camoufox-core.ps1')
    Initialize-WindowMarksNative
    $idle = 0
    while ($idle -lt 15) {
        $count = 0
        try { $count = Update-BrowserWindowMarks } catch { }
        if ($count) { $idle = 0 } else { $idle++ }
        Start-Sleep -Seconds 2
    }
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
