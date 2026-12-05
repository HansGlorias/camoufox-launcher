#Requires -Version 5.1
<#
    Тесты проверки браузером (launcher\browser-check.ps1) на Pester 3.4: протокол
    Marionette, текст сетевых ошибок, итог в личности и замечание в сводке.
    Браузер не запускается; всё на диск — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine

Describe 'Проверка браузером' {
    It 'сообщение Marionette «длина:JSON» читается целиком, с кириллицей' {
        $json = '[1,5,null,{"value":["about:blank","Привет",""]}]'
        $body = [Text.Encoding]::UTF8.GetBytes($json)
        $bytes = [Text.Encoding]::ASCII.GetBytes("$($body.Length):") + $body
        $ms = New-Object IO.MemoryStream (, [byte[]]$bytes)
        $r = Read-MarionetteMessage $ms
        $r[1] | Should Be 5
        $r[3].value[1] | Should Be 'Привет'
    }
    It 'ошибка Marionette — исключением с текстом браузера' {
        $ms = New-Object IO.MemoryStream
        $json = '[1,7,{"error":"unknown error","message":"Reached error page: about:neterror?e=proxyConnectFailure&u=https"},null]'
        $body = [Text.Encoding]::UTF8.GetBytes($json)
        $reply = [Text.Encoding]::ASCII.GetBytes("$($body.Length):") + $body
        # Поток, где запись уходит в никуда, а чтение отдаёт готовый ответ.
        $in = New-Object IO.MemoryStream (, [byte[]]$reply)
        $duplex = New-Module -AsCustomObject -ScriptBlock {
            param($In)
            function ReadByte { $In.ReadByte() }
            function Read([byte[]]$b, [int]$o, [int]$c) { $In.Read($b, $o, $c) }
            function Write([byte[]]$b, [int]$o, [int]$c) { }
            function Flush { }
            Export-ModuleMember -Function *
        } -ArgumentList $in
        { Invoke-MarionetteCommand $duplex 7 'WebDriver:Navigate' @{ url = 'https://x' } } | Should Throw 'proxyConnectFailure'
        Format-BrowserNetError 'Reached error page: about:neterror?e=proxyConnectFailure&u=https' | Should Be 'прокси не принял соединение (proxyConnectFailure)'
        Format-BrowserNetError 'Navigation timed out after 45000 ms' | Should Be 'страница не загрузилась за 45 с'
    }
    It 'успех по заголовку или тексту; медленно — не провал; тайм-аут при показанной странице — успех' {
        $g = @{ What = 'Google' }; $ipify = @{ What = 'ipify'; Ip = $true }
        $r = Get-BrowserPageResult $g @('https://www.google.com/', 'Google', '') $null 18000 ''
        $r.Ok | Should Be $true; $r.Slow | Should Be $false; $r.Text | Should Be 'Google'
        $r = Get-BrowserPageResult $g @('https://www.google.com/', '', 'Поиск Картинки') $null 34000 ''
        $r.Ok | Should Be $true; $r.Slow | Should Be $true
        # Навигация упёрлась в тайм-аут, но DOM уже есть — успех, медленный.
        $r = Get-BrowserPageResult $g @('https://www.google.com/', 'Google', '') 'Navigation timed out after 60000 ms' 60000 ''
        $r.Ok | Should Be $true; $r.Slow | Should Be $true
        # А пустая страница после тайм-аута — провал с понятным текстом.
        $r = Get-BrowserPageResult $g @('about:blank', '', '') 'Navigation timed out after 60000 ms' 60000 ''
        $r.Ok | Should Be $false; $r.Error | Should Be 'страница не загрузилась за 60 с'
        (Get-BrowserPageResult $g @('about:neterror?e=proxyConnectFailure&u=x', '', '') $null 900 '').Error | Should Match 'proxyConnectFailure'
        $r = Get-BrowserPageResult $ipify @('https://api.ipify.org/', '', '{"ip":"1.2.3.4"}') $null 11000 '1.2.3.4'
        $r.Ok | Should Be $true; $r.Ip | Should Be '1.2.3.4'
        (Get-BrowserPageResult $ipify @('https://api.ipify.org/', '', '{"ip":"5.6.7.8"}') $null 3000 '1.2.3.4').Error | Should Match 'вышел с 5.6.7.8'
        Format-BrowserMs 11500 | Should Be ('{0:0.#} с' -f 11.5)
    }
    It 'итог пишется в личность перед prefs и config; не прошло — замечание, прошло — нет' {
        $ProfilesDir = Join-Path $TestDrive 'ids-b'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        $doc = [ordered]@{ proxy = 'socks5://h.example:1080'; prefs = [ordered]@{}; config = [ordered]@{ timezone = 'Asia/Jakarta' } }
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'b1.json'), (ConvertTo-IdentityText $doc))
        $before = (Get-ProfileSummary (Get-IdentityPath 'b1')).WarnCount
        $saved = Save-IdentityBrowserCheck 'b1' ([pscustomobject]@{ Ok = $false; Ip = $null; Error = 'ipify: страница не ответила вовремя (netTimeout)' })
        $saved.Saved | Should Be $true
        $d = Read-ProfileDocument (Get-IdentityPath 'b1')
        @($d.Keys) | Should Be @('proxy', 'browserCheck', 'prefs', 'config')
        $d['browserCheck']['ok'] | Should Be $false
        $s = Get-ProfileSummary (Get-IdentityPath 'b1')
        $s.WarnCount | Should Be ($before + 1)
        ($s.Warnings -join ' ') | Should Match 'браузер не открыл страницу.*netTimeout'
        [void](Save-IdentityBrowserCheck 'b1' ([pscustomobject]@{ Ok = $true; Ip = '1.2.3.4'; Error = $null; Times = 'ipify 11 с · Google 34 с'; Warning = 'медленный IP: Google 34 с' }))
        $d = Read-ProfileDocument (Get-IdentityPath 'b1')
        $d['browserCheck']['ip'] | Should Be '1.2.3.4'
        $d['browserCheck']['times'] | Should Be 'ipify 11 с · Google 34 с'
        $d['browserCheck']['warning'] | Should Match 'медленный IP'
        $d['browserCheck'].Contains('error') | Should Be $false
        (Get-ProfileSummary (Get-IdentityPath 'b1')).WarnCount | Should Be $before
    }
    It 'без прокси проверять нечего' {
        $ProfilesDir = Join-Path $TestDrive 'ids-b2'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'b2.json'), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
        { Invoke-IdentityBrowserCheck -Name 'b2' } | Should Throw 'нет прокси'
    }
}
