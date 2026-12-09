#Requires -Version 5.1
<#
    Фоновая задача окна лаунчера: окно запускает этот скрипт скрытым процессом,
    чтобы долгие дела (проверка прокси, генерация личности, загрузка движка,
    установка генератора) не вешали окно.

      camoufox-task.ps1 -Kind <вид> -Request <запрос.json> -Result <итог.json> -Log <журнал.txt>

    Журнал — строки прогресса по мере работы (окно показывает последнюю).
    Итог — {"ok": true, "data": ...} или {"ok": false, "error": "..."}.

    Виды:
      proxy-check     {name, newIp, repin}                Test-IdentityProxy (с учётной записью — подбор метки сеанса)
      proxy-apply     {name, check}                       Set-IdentityFromProxyCheck
      provider-check  {value, login, password, protocol, country}  Test-ProxyProviderLive (поставщик из формы, до сохранения)
      browser-check   {name}                              Invoke-IdentityBrowserCheck (без окна, Marionette)
      account-check   {name, country}                     Test-ProxyAccountLive (одно подключение через учётную запись)
      batch           {account, country, values, count, prefix, folder, os, englishFirst}  New-IdentityBatch
                      (файл <задача>.stop рядом с запросом — завершить после текущей личности)
      generate        {name, os, proxy, country, preset, drawnScreen, englishFirst, folder}  New-GeneratedIdentity (и в папку)
      tunnel-check    {name}                              Test-TunnelLive (пусто — все туннели), итог — список
      tunnel-subscription {name, url}                     Update-TunnelSubscription (загрузка подписки VPN-сервиса)
      ip-log          {name}                              Register-LaunchIp: адрес выхода при запуске браузера — в журнал IP
      releases        {}                                  релизы движка на GitHub
      engine          {args: [...]}                       install-engine.ps1 с этими ключами
      runtime         {args: [...]}                       install-runtime.ps1 с этими ключами
      update-check    {}                                  Test-LauncherUpdate (последний релиз лаунчера)
      self-update     {}                                  Install-LauncherUpdate (установить его поверх)
      identity-export {name, path, password, noProfile, removeAfter}  Export-IdentityPackage (файл переноса)
      identity-import {path, name, password, skipSecrets, folder}     Import-IdentityPackage
                      (password — зашифрован DPAPI на время передачи: Protect-TransferTaskPassword)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Kind,
    [Parameter(Mandatory)][string]$Request,
    [Parameter(Mandatory)][string]$Result,
    [Parameter(Mandatory)][string]$Log,
    [switch]$Cleanup    # задача без окна (ip-log при запуске): удалить файлы запроса, итога и журнала
)

$utf8 = New-Object Text.UTF8Encoding($false)
function Add-Log([string]$Text) {
    if (-not $Text.Trim()) { return }
    [IO.File]::AppendAllText($Log, $Text.TrimEnd() + "`r`n", $utf8)
}
function Write-Result($Object) {
    $tmp = "$Result.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Object -Depth 40 -Compress), $utf8)
    Move-Item -LiteralPath $tmp -Destination $Result -Force
}
function Invoke-ChildScript([string]$Script, [string[]]$Arguments) {
    # Отдельный процесс: install-* завершаются через exit и пишут в консоль.
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $quoted = @($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ } })
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Script, ($quoted -join ' '))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8; $psi.StandardErrorEncoding = $utf8
    $psi.EnvironmentVariables['CAMOUFOX_UTF8_OUTPUT'] = '1'
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $psi
    $handler = { if ($EventArgs.Data) { [IO.File]::AppendAllText($Event.MessageData, $EventArgs.Data + "`r`n", (New-Object Text.UTF8Encoding($false))) } }
    $e1 = Register-ObjectEvent $p OutputDataReceived -Action $handler -MessageData $Log
    $e2 = Register-ObjectEvent $p ErrorDataReceived -Action $handler -MessageData $Log
    [void]$p.Start(); $p.BeginOutputReadLine(); $p.BeginErrorReadLine()
    while (-not $p.HasExited) { Start-Sleep -Milliseconds 300 }
    $p.WaitForExit()
    Start-Sleep -Milliseconds 300
    Unregister-Event -SourceIdentifier $e1.Name; Unregister-Event -SourceIdentifier $e2.Name
    return $p.ExitCode
}

try {
    . (Join-Path $PSScriptRoot 'camoufox-core.ps1')
    function Warn([string]$Message) { Add-Log "WARN: $Message" }
    function Fail([string]$Message) { throw $Message }
    Initialize-CamoufoxEngine
    $req = ConvertTo-DeepHashtable (ConvertFrom-Json ([IO.File]::ReadAllText($Request, [Text.Encoding]::UTF8)))
    $data = $null
    switch ($Kind) {
        'proxy-check' {
            Add-Log "проверка прокси личности $($req['name'])..."
            $data = Test-IdentityProxy $req['name'] -NewIp:([bool]$req['newIp']) -Repin:([bool]$req['repin']) -Progress { param($t) Add-Log $t }
        }
        'account-check' {
            Add-Log "проверка учётной записи $($req['name'])..."
            $data = Test-ProxyAccountLive $req['name'] $req['country']
        }
        'batch' {
            Add-Log "пакет: $($req['count']) личностей по учётной записи $($req['account'])..."
            $data = New-IdentityBatch -Account $req['account'] -Country $req['country'] -Values $req['values'] -Count ([int]$req['count']) `
                -Prefix $req['prefix'] -Folder $req['folder'] -Os $req['os'] -EnglishFirst:([bool]$req['englishFirst']) -Progress { param($t) Add-Log $t } `
                -StopFile ($Request -replace '\.req\.json$', '.stop')
        }
        'provider-check' {
            Add-Log 'проверка поставщика...'
            $data = Test-ProxyProviderLive $req['value'] $req['login'] $req['password'] $req['protocol'] $req['country']
        }
        'browser-check' {
            Add-Log "проверка браузером: $($req['name'])..."
            $r = Invoke-IdentityBrowserCheck -Name $req['name'] -Progress { param($t) Add-Log $t }
            $data = [ordered]@{ Ok = [bool]$r.Ok; Ip = $r.Ip; Error = $r.Error; Ms = $r.Ms
                Pages = @($r.Pages | ForEach-Object { [ordered]@{ What = $_.What; Ok = $_.Ok; Ms = $_.Ms; Text = $_.Text } }) }
        }
        'proxy-apply' {
            $c = $req['check']
            $check = [pscustomobject]@{ Ip = $c['Ip']; IPv6 = [bool]$c['IPv6']; Geo = $c['Geo'] }
            $saved = Set-IdentityFromProxyCheck $req['name'] $check
            if (-not $saved.Saved) { throw ('не записано: ' + ($saved.Summary.Errors -join '; ')) }
            $data = @{ saved = $true }
        }
        'generate' {
            $r = New-GeneratedIdentity -Name $req['name'] -Os $req['os'] -Proxy $req['proxy'] -Country $req['country'] `
                -Preset:([bool]$req['preset']) -DrawnScreen:([bool]$req['drawnScreen']) -EnglishFirst:([bool]$req['englishFirst']) -Progress { param($t) Add-Log $t }
            if ($r.Saved -and $req['folder']) { Set-IdentityFolder @($r.Name) $req['folder'] }
            $data = [ordered]@{
                name = $r.Name; saved = $r.Saved; ip = $(if ($r.Ip) { [string]$r.Ip } else { $null })
                country = $(if ($r.Country) { [string]$r.Country } else { $null }); info = $r.Info
                warnings = @($r.Warnings); errors = @($r.Summary.Errors); problems = @($r.Summary.Warnings)
                os = $r.Summary.OS; screen = $r.Summary.Screen; gpu = $r.Summary.GPU; langs = $r.Summary.LangList; tz = $r.Summary.TimeZone
                browserOk = $r.BrowserOk; browserError = $r.BrowserError
            }
        }
        'tunnel-check' {
            $names = if ($req['name']) { @($req['name']) } else { @((Read-Tunnels).Tunnels.Keys) }
            $list = @()
            foreach ($n in $names) {
                Add-Log "проверка туннеля $n..."
                $list += Test-TunnelLive $n
            }
            $data = $list
        }
        'ip-log' {
            $data = Register-LaunchIp $req['name']
        }
        'tunnel-subscription' {
            Add-Log "загрузка подписки $($req['name'])..."
            $data = Update-TunnelSubscription $req['name'] $req['url']
        }
        'releases' {
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = 'powershell.exe'
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -List -Json' -f (Join-Path $PSScriptRoot 'install-engine.ps1')
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = $utf8; $psi.StandardErrorEncoding = $utf8
            $p = [Diagnostics.Process]::Start($psi)
            $err = $p.StandardError.ReadToEndAsync()
            $out = $p.StandardOutput.ReadToEnd()
            $p.WaitForExit()
            if ($p.ExitCode -ne 0) { throw (($err.Result -split "`r?`n" | Where-Object { $_ }) -join ' ') }
            # ConvertFrom-Json в PowerShell 5.1 возвращает массив одним объектом — разворачиваем.
            $data = @((ConvertFrom-Json $out) | ForEach-Object { $_ })
        }
        'engine' {
            $code = Invoke-ChildScript (Join-Path $PSScriptRoot 'install-engine.ps1') (@($req['args']) + '-NoProgress')
            if ($code -ne 0) { throw "install-engine завершился с кодом $code (подробности в журнале)" }
            $data = @{ code = 0 }
        }
        'runtime' {
            $code = Invoke-ChildScript (Join-Path $PSScriptRoot 'install-runtime.ps1') @($req['args'])
            if ($code -ne 0) { throw "install-runtime завершился с кодом $code (подробности в журнале)" }
            $data = @{ code = 0 }
        }
        'update-check' {
            Add-Log 'проверка обновлений лаунчера на GitHub...'
            $data = Test-LauncherUpdate
        }
        'self-update' {
            $data = Install-LauncherUpdate -Progress { param($t) Add-Log $t }
        }
        'identity-export' {
            Add-Log "экспорт личности $($req['name'])..."
            $r = Export-IdentityPackage -Name $req['name'] -Path $req['path'] -Password (Unprotect-TransferTaskPassword $req['password']) `
                -NoProfile:([bool]$req['noProfile']) -RemoveAfter:([bool]$req['removeAfter']) -Progress { param($t) Add-Log $t }
            $data = [ordered]@{ path = $r.Path; size = $r.Size; files = $r.Files; profileSize = $r.ProfileSize; totp = $r.Totp; results = $r.Results
                journal = $r.Journal; account = $r.Account; tunnel = $r.Tunnel; secrets = $r.Secrets; notes = @($r.Notes); removed = $r.Removed }
        }
        'identity-import' {
            Add-Log "импорт личности из $($req['path'])..."
            $r = Import-IdentityPackage -Path $req['path'] -NewName $req['name'] -Password (Unprotect-TransferTaskPassword $req['password']) `
                -SkipSecrets:([bool]$req['skipSecrets']) -Folder $req['folder'] -Progress { param($t) Add-Log $t }
            $data = [ordered]@{ name = $r.Name; profile = $r.ProfileRestored; files = $r.Files; totp = $r.Totp; results = $r.Results; journal = $r.Journal
                account = $r.Account; tunnel = $r.Tunnel; folder = $r.Folder; from = $r.From; notes = @($r.Notes) }
        }
        default { throw "неизвестная задача '$Kind'" }
    }
    Write-Result @{ ok = $true; data = $data }
} catch {
    Add-Log ("ERROR: " + $_.Exception.Message)
    Write-Result @{ ok = $false; error = $_.Exception.Message }
}
if ($Cleanup) { foreach ($f in $Request, $Result, $Log) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
