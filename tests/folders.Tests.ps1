#Requires -Version 5.1
<#
    Папки личностей (identities\.folders): пустые папки, создание, удаление,
    переименование, перенос, свёрнутые, совместимость со старым форматом
    { "личность": "папка" }. Всё пишется в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine

function Use-FolderDir([string]$Name, [string[]]$Identities = @('a1', 'a2', 'b1')) {
    $dir = Join-Path $TestDrive $Name
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($n in $Identities) {
        [IO.File]::WriteAllText((Join-Path $dir "$n.json"), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
    }
    return $dir
}

function Read-FoldersFile { ConvertTo-DeepHashtable (ConvertFrom-Json ([IO.File]::ReadAllText($FoldersPath, [Text.Encoding]::UTF8))) }

Describe 'Папки: пустые, создание, удаление' {
    $ProfilesDir = Use-FolderDir 'f1'
    $FoldersPath = Join-Path $ProfilesDir '.folders'

    It 'новая папка пустая и живёт в индексе' {
        New-IdentityFolder '  Новая   папка ' | Should Be 'Новая папка'
        @(Get-FolderNames) | Should Be @('Новая папка')
        (Get-FolderCounts)['Новая папка'] | Should Be 0
        $doc = Read-FoldersFile
        $doc['version'] | Should Be 2
        @($doc['folders']) | Should Be @('Новая папка')
        $doc['items'].Count | Should Be 0
    }
    It 'такая же папка (без учёта регистра) — ошибка, пустое имя — ошибка' {
        { New-IdentityFolder 'новая ПАПКА' } | Should Throw 'уже есть'
        { New-IdentityFolder '   ' } | Should Throw 'пустое'
        { New-IdentityFolder ('x' * 61) } | Should Throw '60'
    }
    It 'перенос в пустую папку и обратно в корень; папка остаётся' {
        Set-IdentityFolder @('a1', 'a2') 'Новая папка'
        (Get-FolderCounts)['Новая папка'] | Should Be 2
        Set-IdentityFolder @('a1') ''
        Get-IdentityFolder 'a1' | Should Be ''
        Get-IdentityFolder 'a2' | Should Be 'Новая папка'
        Set-IdentityFolder @('a2') ''
        @(Get-FolderNames) | Should Be @('Новая папка')
    }
    It 'удаление папки: личности уходят в корень, файлы личностей на месте' {
        Set-IdentityFolder @('a1', 'b1') 'Новая папка'
        Remove-IdentityFolder 'Новая папка' | Should Be 2
        @(Get-FolderNames).Count | Should Be 0
        Get-IdentityFolder 'a1' | Should Be ''
        Test-Path (Join-Path $ProfilesDir 'a1.json') | Should Be $true
        Test-Path $FoldersPath | Should Be $false
        { Remove-IdentityFolder 'нет такой' } | Should Throw 'нет'
    }
}

Describe 'Папки: переименование и свёрнутые' {
    $ProfilesDir = Use-FolderDir 'f2'
    $FoldersPath = Join-Path $ProfilesDir '.folders'

    It 'свёрнутая папка помнится и переезжает при переименовании' {
        Set-IdentityFolder @('a1') 'ID'
        [void](New-IdentityFolder 'PH')
        Set-IdentityFolderCollapsed @('ID') $true
        @((Read-FolderIndex).Collapsed) | Should Be @('ID')
        Rename-IdentityFolder 'ID' 'Индонезия' | Should Be 1
        @((Read-FolderIndex).Collapsed) | Should Be @('Индонезия')
        @(Get-FolderNames) | Should Be @('Индонезия', 'PH')
        Set-IdentityFolderCollapsed @('Индонезия') $false
        @((Read-FolderIndex).Collapsed).Count | Should Be 0
    }
    It 'переименование пустой папки и слияние с существующей' {
        Rename-IdentityFolder 'PH' 'Филиппины' | Should Be 0
        @(Get-FolderNames) | Should Be @('Индонезия', 'Филиппины')
        Set-IdentityFolder @('b1') 'Филиппины'
        Rename-IdentityFolder 'Филиппины' 'Индонезия' | Should Be 1
        @(Get-FolderNames) | Should Be @('Индонезия')
        (Get-FolderCounts)['Индонезия'] | Should Be 2
    }
    It 'свернуть можно только существующую папку' {
        Set-IdentityFolderCollapsed @('нет такой') $true
        @((Read-FolderIndex).Collapsed).Count | Should Be 0
    }
}

Describe 'Папки: старый формат .folders' {
    $ProfilesDir = Use-FolderDir 'f3' @('a1', 'a2', 'folders', 'items')
    $FoldersPath = Join-Path $ProfilesDir '.folders'

    It 'читается как есть, в том числе личности с именами folders и items' {
        $old = [ordered]@{ a1 = 'ID'; a2 = 'ID'; folders = 'PH'; items = 'PH'; gone = 'Старое' }
        [IO.File]::WriteAllText($FoldersPath, (ConvertTo-IdentityText $old), (New-Object Text.UTF8Encoding($false)))
        Get-IdentityFolder 'a1' | Should Be 'ID'
        Get-IdentityFolder 'folders' | Should Be 'PH'
        Get-IdentityFolder 'items' | Should Be 'PH'
        @(Get-FolderNames) | Should Be @('ID', 'PH', 'Старое')
        $counts = Get-FolderCounts
        $counts['ID'] | Should Be 2
        $counts['PH'] | Should Be 2
        # Личности «gone» нет: папка есть, но в ней 0.
        $counts['Старое'] | Should Be 0
    }
    It 'при первой записи переводится в новый формат без потерь' {
        [void](New-IdentityFolder 'Пустая')
        $doc = Read-FoldersFile
        $doc['version'] | Should Be 2
        @($doc['folders']) | Should Be @('ID', 'PH', 'Пустая', 'Старое')
        $doc['items']['a2'] | Should Be 'ID'
        $doc['items']['items'] | Should Be 'PH'
        $doc['items']['folders'] | Should Be 'PH'
        Get-IdentityFolder 'a1' | Should Be 'ID'
    }
    It 'битый файл не роняет: папок просто нет' {
        [IO.File]::WriteAllText($FoldersPath, '{ не json')
        @(Get-FolderNames).Count | Should Be 0
        Get-IdentityFolder 'a1' | Should Be ''
    }
}

Describe 'Папки: переименование и удаление личности' {
    $ProfilesDir = Use-FolderDir 'f4'
    $FoldersPath = Join-Path $ProfilesDir '.folders'
    $FavoritesPath = Join-Path $ProfilesDir '.favorites'
    $LastPath = Join-Path $ProfilesDir '.last'
    $BrowserProfilesRoot = Join-Path $TestDrive 'browser4'
    $TrashRoot = Join-Path $TestDrive 'trash4'
    Mock Get-IdentityShortcuts { }

    It 'папка едет с личностью; удалённая личность из папки уходит, папка остаётся' {
        Set-IdentityFolder @('a1') 'ID'
        Set-IdentityFolderCollapsed @('ID') $true
        [void](Rename-Identity 'a1' 'a1-new')
        Get-IdentityFolder 'a1-new' | Should Be 'ID'
        @((Read-FolderIndex).Collapsed) | Should Be @('ID')
        [void](Remove-Identity 'a1-new')
        (Get-IdentityFolders).Contains('a1-new') | Should Be $false
        @(Get-FolderNames) | Should Be @('ID')
    }
}

Describe 'Удалённые личности: список и восстановление' {
    $ProfilesDir = Use-FolderDir 'f5'
    $FoldersPath = Join-Path $ProfilesDir '.folders'
    $FavoritesPath = Join-Path $ProfilesDir '.favorites'
    $LastPath = Join-Path $ProfilesDir '.last'
    $BrowserProfilesRoot = Join-Path $TestDrive 'browser5'
    $TrashRoot = Join-Path $TestDrive 'trash5'
    Mock Get-IdentityShortcuts { }

    It 'возвращается файл, профиль браузера, папка и избранное; каталог удалённой удаляется' {
        $pdir = Join-Path $BrowserProfilesRoot 'a1'
        [void][IO.Directory]::CreateDirectory($pdir)
        [IO.File]::WriteAllText((Join-Path $pdir 'cookies.sqlite'), 'x')
        $before = [IO.File]::ReadAllBytes((Get-IdentityPath 'a1'))
        Set-IdentityFolder @('a1') 'PH'
        Set-Favorite 'a1' $true
        $removed = Remove-Identity 'a1'
        Test-Path -LiteralPath (Get-IdentityPath 'a1') | Should Be $false
        $t = @(Get-TrashedIdentities)
        $t.Count | Should Be 1
        $t[0].Name | Should Be 'a1'
        $t[0].Folder | Should Be 'PH'
        $t[0].Favorite | Should Be $true
        $t[0].HasProfile | Should Be $true
        $r = Restore-Identity $removed.Trash ''
        $r.Name | Should Be 'a1'
        $r.ProfileRestored | Should Be $true
        [IO.File]::ReadAllBytes((Get-IdentityPath 'a1')) | Should Be $before
        Test-Path -LiteralPath (Join-Path $pdir 'cookies.sqlite') | Should Be $true
        Get-IdentityFolder 'a1' | Should Be 'PH'
        @(Get-Favorites) -ccontains 'a1' | Should Be $true
        Test-Path -LiteralPath $removed.Trash | Should Be $false
        @(Get-TrashedIdentities).Count | Should Be 0
    }
    It 'имя занято — ошибка; под новым именем профиль привязывается к нему' {
        [IO.File]::WriteAllText((Get-IdentityPath 'a2'), (ConvertTo-IdentityText ([ordered]@{ browserProfile = [ordered]@{ directoryName = 'a2' }; config = [ordered]@{ timezone = 'Asia/Manila' } })))
        [void][IO.Directory]::CreateDirectory((Join-Path $BrowserProfilesRoot 'a2'))
        $removed = Remove-Identity 'a2'
        [IO.File]::WriteAllText((Get-IdentityPath 'a2'), (ConvertTo-IdentityText ([ordered]@{ config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
        { Restore-Identity $removed.Trash '' } | Should Throw 'уже есть'
        Test-Path -LiteralPath $removed.Trash | Should Be $true
        $r = Restore-Identity $removed.Trash 'a2-old'
        $r.Name | Should Be 'a2-old'
        (Read-ProfileDocument (Get-IdentityPath 'a2-old'))['browserProfile']['directoryName'] | Should Be 'a2-old'
        Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot 'a2-old') | Should Be $true
        (Read-ProfileDocument (Get-IdentityPath 'a2'))['config']['timezone'] | Should Be 'Asia/Jakarta'
    }
    It 'каталог без deleted.json (удалена до этой версии): имя и дата из имени каталога' {
        $old = Join-Path $TrashRoot '2026-11-30 101500 b1'
        [void][IO.Directory]::CreateDirectory($old)
        Copy-Item -LiteralPath (Get-IdentityPath 'b1') -Destination (Join-Path $old 'b1.json')
        Remove-Item -LiteralPath (Get-IdentityPath 'b1')
        $t = @(Get-TrashedIdentities | Where-Object { $_.Name -eq 'b1' })
        $t.Count | Should Be 1
        $t[0].Deleted | Should Be ([datetime]'2026-11-30 10:15:00')
        $t[0].Folder | Should Be ''
        (Restore-Identity $old '').ProfileRestored | Should Be $false
        Test-Path -LiteralPath (Get-IdentityPath 'b1') | Should Be $true
    }
}

Describe 'Вложенные папки' {
    $ProfilesDir = Use-FolderDir 'fn1' @('a1', 'a2', 'b1', 'c1')
    $FoldersPath = Join-Path $ProfilesDir '.folders'

    It 'путь через «/»: части без пробелов и пустых, родительские папки появляются сами, порядок — деревом' {
        ConvertTo-FolderName ' Работа /  PH / ' | Should Be 'Работа/PH'
        { ConvertTo-FolderName ('x' * 61 + '/y') } | Should Throw '60'
        New-IdentityFolder 'Работа/PH/Манила' | Should Be 'Работа/PH/Манила'
        New-IdentityFolder 'Архив' | Should Be 'Архив'
        New-IdentityFolder 'Работа B' | Should Be 'Работа B'
        @(Get-FolderNames) -join '|' | Should Be 'Архив|Работа|Работа/PH|Работа/PH/Манила|Работа B'
        Get-FolderParent 'Работа/PH' | Should Be 'Работа'
        Get-FolderLeaf 'Работа/PH' | Should Be 'PH'
        Get-FolderDepth 'Работа/PH/Манила' | Should Be 2
        Test-FolderWithin 'Работа/PH' 'Работа' | Should Be $true
        Test-FolderWithin 'Работа B' 'Работа' | Should Be $false
    }
    It 'регистр частей пути — по существующим папкам' {
        Set-IdentityFolder @('a1') 'работа/ph'
        Get-IdentityFolder 'a1' | Should Be 'Работа/PH'
        { New-IdentityFolder 'работа/ph' } | Should Throw 'уже есть'
    }
    It 'перенос папки вместе с вложенными, свёрнутыми и комментарием; в свою вложенную — нельзя' {
        Set-IdentityFolder @('a2') 'Работа/PH/Манила'
        Set-IdentityFolderCollapsed @('Работа/PH/Манила') $true
        Set-FolderMeta 'Работа/PH' 'для Outlook' 'outlook, #PH, Outlook'
        (Get-FolderMeta 'Работа/PH').Tags -join ',' | Should Be 'outlook,PH'
        { Rename-IdentityFolder 'Работа' 'Работа/Старое' } | Should Throw 'вложенную'
        Rename-IdentityFolder 'Работа/PH' 'Архив/PH' | Should Be 2
        Get-IdentityFolder 'a1' | Should Be 'Архив/PH'
        Get-IdentityFolder 'a2' | Should Be 'Архив/PH/Манила'
        $index = Read-FolderIndex
        $index.Collapsed -contains 'Архив/PH/Манила' | Should Be $true
        (Get-FolderMeta 'Архив/PH').Note | Should Be 'для Outlook'
        $index.Folders -contains 'Работа/PH' | Should Be $false
        $index.Folders -contains 'Работа' | Should Be $true
        (Read-FoldersFile)['meta']['Архив/PH']['tags'] -join ',' | Should Be 'outlook,PH'
    }
    It 'удаление папки: вложенные удаляются, личности — в родительскую папку' {
        Set-IdentityFolder @('b1') 'Архив'
        Remove-IdentityFolder 'Архив/PH' | Should Be 2
        Get-IdentityFolder 'a1' | Should Be 'Архив'
        Get-IdentityFolder 'a2' | Should Be 'Архив'
        (Read-FolderIndex).Folders -contains 'Архив/PH/Манила' | Should Be $false
        (Get-FolderMeta 'Архив/PH').Note | Should Be ''
        Remove-IdentityFolder 'Архив' | Should Be 3
        Get-IdentityFolder 'a1' | Should Be ''
    }
}

Describe 'Комментарий и теги личности' {
    $ProfilesDir = Use-FolderDir 'fn2' @('n1', 'n2')
    $FoldersPath = Join-Path $ProfilesDir '.folders'

    It 'теги: запятая и точка с запятой, «#» убирается, повторы без учёта регистра отбрасываются' {
        @(ConvertTo-TagList ' #outlook; PH, Outlook ,, прогрет ') -join '|' | Should Be 'outlook|PH|прогрет'
        @(ConvertTo-TagList @('a', 'A', 'b')) -join '|' | Should Be 'a|b'
        { ConvertTo-TagList ('x' * 41) } | Should Throw '40'
        Format-TagList @('a', 'b') | Should Be '#a #b'
    }
    It 'Set-IdentityNote пишет note и tags в начало файла, сводка их видит, пустые — удаляют поля' {
        $saved = Set-IdentityNote 'n1' "Outlook`r`nвторая строка" 'outlook, PH'
        $saved.Saved | Should Be $true
        $doc = Read-ProfileDocument (Get-IdentityPath 'n1')
        @($doc.Keys)[0] | Should Be 'note'
        $doc['tags'] -join ',' | Should Be 'outlook,PH'
        $s = Get-ProfileSummary (Get-IdentityPath 'n1')
        $s.Note | Should Be "Outlook`nвторая строка"
        @($s.Tags) -join ',' | Should Be 'outlook,PH'
        $s.Config['timezone'] | Should Be 'Asia/Jakarta'
        @(Get-AllTags) -join ',' | Should Be 'outlook,PH'
        [void](Set-IdentityNote 'n1' '' '')
        $doc = Read-ProfileDocument (Get-IdentityPath 'n1')
        $doc.Contains('note') | Should Be $false
        $doc.Contains('tags') | Should Be $false
    }
    It 'неверные поля в файле — замечание, а не ошибка' {
        [IO.File]::WriteAllText((Get-IdentityPath 'n2'), (ConvertTo-IdentityText ([ordered]@{ note = 5; config = [ordered]@{ timezone = 'Asia/Jakarta' } })))
        $s = Get-ProfileSummary (Get-IdentityPath 'n2')
        @($s.Errors).Count | Should Be 0
        ($s.Warnings -join ' ') | Should Match 'note'
    }
}