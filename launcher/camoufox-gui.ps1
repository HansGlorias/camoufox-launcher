#Requires -Version 5.1
<#
    Окно лаунчера Camoufox (WPF). Запуск: Camoufox.exe в корне проекта (без
    консоли; собирается этим окном из stub\Camoufox.cs) или camoufox-gui.cmd.

    Логика общая с командной строкой: camoufox-core.ps1 (сводка и проверка
    личностей, итоговый конфиг, запуск, правка, переименование, удаление,
    избранное, ярлыки). Разметка окна — gui\main.xaml.

    Окно: список личностей по папкам (избранные сверху, пустые папки живут,
    перетаскивание строк на заголовок папки), карточка с вкладками Обзор,
    Настройки (правка полями без JSON, каталог — identity-fields.ps1),
    Пароли и 2FA (пароли браузера личности: просмотр, добавление, правка, удаление;
    коды 2FA), Проверка, JSON (номера строк, проверка на лету, с ошибками не сохраняет),
    Итоговый конфиг; меню действий (⋯ или правый клик): переименовать,
    ярлык на рабочем столе, удалить (в %LOCALAPPDATA%\Camoufox\Trash; вернуть —
    «Удалённые личности» под списком). Журнал сообщений — кнопка слева в строке состояния.
    «Новая личность» — «По прокси (camoucore)»: гибридный генератор через
    camoucore_bridge.py; «Из пресета» — как -Generate: база, ОС, фильтры
    пресетов, seed, предпросмотр. «Пресеты оборудования» — список, исключение из
    случайного выбора, свои пресеты (presets\my-presets.json). «Движок» — версии, архив
    релизов, загрузка, генератор. Карточка «Прокси» в обзоре личности: задать,
    проверить, применить пояс/гео/WebRTC к личности; для прокси через учётную запись — сеанс,
    привязка, «Сменить IP», журнал IP, а запуск идёт после фоновой проверки IP.
    Долгое — фоновые задачи camoufox-task.ps1.

    Ключи:
      -Exe <путь>          движок, как у launch-camoufox.ps1
      -Select <имя>        какую личность выбрать при открытии (иначе последняя запущенная)
      -Page <раздел>       открыть раздел: identities, generate, presets, validate, proxy, engine
      -GenMode <режим>     режим «Новой личности»: camou, preset (по умолчанию camou, если генератор установлен)
      -Tab <0..5>          вкладка карточки: Обзор, Настройки, Пароли и 2FA, Проверка, JSON, Итоговый конфиг
      -Screenshot <png>    самопроверка: снимок окна в PNG и выход
#>
[CmdletBinding()]
param(
    [string]$Exe,
    [string]$Select,
    [ValidateSet('identities', 'generate', 'presets', 'validate', 'proxy', 'engine')][string]$Page = 'identities',
    # Для самопроверки: режим «Новой личности» при открытии (camou, preset).
    [Alias('GenMode')][ValidateSet('', 'camou', 'preset')][string]$StartGenMode = '',
    [ValidateRange(0, 5)][int]$Tab = 0,
    [string]$Screenshot
)

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing

function Show-FatalError([string]$Message) {
    [void][System.Windows.MessageBox]::Show($Message, 'Camoufox', 'OK', 'Error')
}

try {
    . (Join-Path $PSScriptRoot 'camoufox-core.ps1')
} catch {
    Show-FatalError ("Не удалось загрузить camoufox-core.ps1:`n" + $_.Exception.Message)
    exit 1
}

# В окне предупреждения ядра копятся и показываются в строке состояния,
# а Fail не закрывает процесс.
$script:WarnLog = [System.Collections.Generic.List[string]]::new()
function Warn([string]$Message) { $script:WarnLog.Add($Message) }
function Fail([string]$Message) { throw $Message }

$script:Summaries  = @()
$script:Running    = @{}
$script:Starting   = @{}      # имя -> процесс, пока профиль браузера не занял parent.lock
$script:PendingWarmup = @{}   # имя -> план прогрева (Get-WarmupPlan) до запуска, в том числе после проверки прокси
$script:Current    = $null
$script:Rendered   = @{}
$script:Updating   = $false
$script:Signature  = ''
$script:Validated  = $false
$script:Favorites  = @()
$script:Folders    = [ordered]@{}   # имя личности -> папка (identities\.folders)
$script:FolderList = @()            # все папки, и пустые тоже
$script:FolderCollapsed = @{}       # свёрнутые папки списка (помнятся в identities\.folders)
$script:ActiveFolder = ''           # папка, выбранная в списке: в неё помещаются новая личность и пакет личностей
$script:PageName = 'identities'     # открытый раздел окна
$script:DragStart = $null           # перетаскивание личностей в папку: откуда начали
$script:DragItem = $null
$script:DragNames = @()             # выделенные на момент нажатия (их тащим все)
$script:DropHeader = $null          # подсвеченный заголовок папки под курсором
$script:EditorName     = $null   # чья личность в редакторе JSON
$script:EditorOriginal = ''      # текст файла на момент загрузки или сохранения
$script:EditorLoading  = $false
$script:LastSaveOk     = $false
$script:LeaveOk        = $false
$script:Prompting      = $false   # идёт вопрос о несохранённой правке
$script:Dlg            = $null    # открытый диалог (Show-Dialog, Show-PresetEditor)
$script:PanelDlg       = $null    # открытый Show-PanelDialog (пароли, 2FA)
$script:PwView         = $null    # окно паролей: строки, отбор, «Показать пароли»
$script:TotpAdd        = $null    # диалог «Добавить 2FA»
$script:GenOpening     = $false

# ---- оформление -------------------------------------------------------

function Get-Brush([string]$Key) { return $script:Window.FindResource($Key) }

# Вкладки карточки личности (порядок — как в main.xaml).
$TabIx = @{ Overview = 0; Settings = 1; Secrets = 2; Check = 3; Json = 4; Merged = 5 }

$StateStyles = @{
    ok      = @('OkBgBrush', 'OkBrush')
    warn    = @('WarnBgBrush', 'WarnBrush')
    partial = @('WarnBgBrush', 'WarnBrush')
    err     = @('ErrBgBrush', 'ErrBrush')
    empty   = @('CardHoverBrush', 'DimBrush')
}
$ToneStyles = @{
    ok   = @('OkBgBrush', 'OkBrush')
    warn = @('WarnBgBrush', 'WarnBrush')
    err  = @('ErrBgBrush', 'ErrBrush')
    ''   = @('CardBrush', 'DimBrush')
}

function New-Text([string]$Text, [string]$Brush = 'TextBrush', [double]$Size = 13, [switch]$Bold, [switch]$Mono) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.Foreground = Get-Brush $Brush
    $tb.FontSize = $Size
    $tb.TextWrapping = 'Wrap'
    if ($Bold) { $tb.FontWeight = 'SemiBold' }
    if ($Mono) { $tb.FontFamily = 'Consolas' }
    return $tb
}

# Текст, который можно выделить мышью и скопировать (Ctrl+C или меню «Копировать»):
# TextBox только для чтения без рамки и фона, на вид — как New-Text.
$script:SelectableTemplate = $null
function New-SelectableText([string]$Text, [string]$Brush = 'TextBrush', [double]$Size = 13, [switch]$Mono) {
    if (-not $script:SelectableTemplate) {
        $script:SelectableTemplate = [System.Windows.Markup.XamlReader]::Parse(
            '<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="TextBox">' +
            '<ScrollViewer x:Name="PART_ContentHost" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Background="Transparent" Focusable="False" ' +
            'HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/></ControlTemplate>')
    }
    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Template = $script:SelectableTemplate
    $tb.Text = $Text
    $tb.IsReadOnly = $true
    $tb.IsReadOnlyCaretVisible = $false
    $tb.Background = [System.Windows.Media.Brushes]::Transparent
    $tb.BorderThickness = 0
    $tb.Padding = 0
    $tb.Foreground = Get-Brush $Brush
    $tb.FontSize = $Size
    $tb.TextWrapping = 'Wrap'
    $tb.SelectionBrush = Get-Brush 'AccentBrush'
    if ($Mono) { $tb.FontFamily = 'Consolas' }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $copy = New-MenuItem 'Копировать' 0xE8C8 { param($box) Copy-SelectableText $box } -Argument $tb
    [void]$menu.Items.Add($copy)
    $tb.ContextMenu = $menu
    return $tb
}

# Выделенное или (ничего не выделено) всё значение — в буфер обмена.
function Copy-SelectableText($Box) {
    $text = if ($Box.SelectionLength) { $Box.SelectedText } else { $Box.Text }
    [System.Windows.Clipboard]::SetText($text)
    Set-Status "Скопировано: $(Shorten $text 80)" 'ok'
}

# $OnClick получает $Argument: замыкания (GetNewClosure) не видят функций скрипта,
# поэтому данные для обработчика едут в Tag кнопки.
function New-Button([string]$Text, [string]$Glyph, [scriptblock]$OnClick, $Argument, [string]$Style = 'Btn') {
    $button = New-Object System.Windows.Controls.Button
    $button.Style = $script:Window.FindResource($Style)
    $stack = New-Object System.Windows.Controls.StackPanel
    $stack.Orientation = 'Horizontal'
    if ($Glyph) {
        $icon = New-Object System.Windows.Controls.TextBlock
        $icon.Text = $Glyph
        $icon.FontSize = 12
        $icon.FontFamily = $script:Window.FindResource('IconFont')
        $icon.Margin = '0,2,7,0'
        [void]$stack.Children.Add($icon)
    }
    $label = New-Object System.Windows.Controls.TextBlock
    $label.Text = $Text
    [void]$stack.Children.Add($label)
    $button.Content = $stack
    if ($OnClick) {
        $button.Tag = @{ Action = $OnClick; Argument = $Argument }
        $button.Add_Click({ $tag = $this.Tag; Invoke-Safe { & $tag.Action $tag.Argument } })
    }
    return $button
}

# Строки карточки: строка текста, @{K='подпись'; V='значение'} или готовый элемент.
function New-Card([string]$Title, $Rows, [string]$Tone = '') {
    $style = $ToneStyles[$Tone]
    $border = New-Object System.Windows.Controls.Border
    $border.Background = Get-Brush $style[0]
    $border.CornerRadius = 8
    $border.Padding = '14,11,14,12'
    $border.Margin = '0,0,0,10'
    $stack = New-Object System.Windows.Controls.StackPanel
    if ($Title) {
        $head = New-Text $Title $style[1] 12 -Bold:($Tone -ne '')
        $head.Margin = '0,0,0,6'
        [void]$stack.Children.Add($head)
    }
    foreach ($row in @($Rows)) {
        if ($null -eq $row) { continue }
        if ($row -is [System.Windows.UIElement]) { [void]$stack.Children.Add($row); continue }
        if ($row -is [hashtable]) {
            $grid = New-Object System.Windows.Controls.Grid
            $grid.Margin = '0,1,0,2'
            $c1 = New-Object System.Windows.Controls.ColumnDefinition
            $c1.Width = if ($row.NoLabel) { '0' } else { '128' }
            $c2 = New-Object System.Windows.Controls.ColumnDefinition
            [void]$grid.ColumnDefinitions.Add($c1); [void]$grid.ColumnDefinitions.Add($c2)
            $k = New-Text ([string]$row.K) 'DimBrush' 12.5
            $value = if ($null -eq $row.V -or [string]$row.V -eq '') { '—' } else { [string]$row.V }
            # Адреса, имена туннелей и другие значения моноширинным шрифтом можно выделить и скопировать.
            $v = if ($row.Mono -and $value -ne '—') { New-SelectableText $value 'TextBrush' 13 -Mono } else { New-Text $value 'TextBrush' 13 -Mono:([bool]$row.Mono) }
            [System.Windows.Controls.Grid]::SetColumn($v, 1)
            [void]$grid.Children.Add($k); [void]$grid.Children.Add($v)
            [void]$stack.Children.Add($grid)
            continue
        }
        $line = New-Text ([string]$row) 'TextBrush' 13
        $line.Margin = '0,1,0,2'
        [void]$stack.Children.Add($line)
    }
    $border.Child = $stack
    return $border
}

# Две колонки карточек разной высоты; карточка помещается в более короткую колонку.
function New-CardColumns($Cards) {
    $grid = New-Object System.Windows.Controls.Grid
    foreach ($i in 0..2) {
        $col = New-Object System.Windows.Controls.ColumnDefinition
        $col.Width = if ($i -eq 1) { '10' } else { '*' }
        [void]$grid.ColumnDefinitions.Add($col)
    }
    $left = New-Object System.Windows.Controls.StackPanel
    $right = New-Object System.Windows.Controls.StackPanel
    [System.Windows.Controls.Grid]::SetColumn($right, 2)
    [void]$grid.Children.Add($left); [void]$grid.Children.Add($right)
    $weights = @(0, 0)
    foreach ($card in @($Cards)) {
        $weight = 2 + @($card.Child.Children).Count
        $target = if ($weights[0] -le $weights[1]) { 0 } else { 1 }
        $weights[$target] += $weight
        if ($target -eq 0) { [void]$left.Children.Add($card) } else { [void]$right.Children.Add($card) }
    }
    return $grid
}

function New-Chip([string]$Text, [string]$Tone) {
    $style = $ToneStyles[$Tone]
    $chip = New-Object System.Windows.Controls.Border
    $chip.Background = Get-Brush $style[0]
    $chip.CornerRadius = 4
    $chip.Padding = '8,2,8,3'
    $chip.Margin = '0,0,6,6'
    $chip.Child = New-Text $Text $style[1] 12
    return $chip
}

# Журнал окна: ошибки пишутся всегда, строка состояния — при CAMOUFOX_GUI_LOG=1.
$GuiLogPath = Join-Path $env:LOCALAPPDATA 'Camoufox\gui.log'
function Write-GuiLog([string]$Text) {
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path $GuiLogPath))
        $info = Get-Item -LiteralPath $GuiLogPath -ErrorAction SilentlyContinue
        if ($info -and $info.Length -gt 1MB) { Move-Item -LiteralPath $GuiLogPath -Destination "$GuiLogPath.old" -Force }
        [IO.File]::AppendAllText($GuiLogPath, ('{0:yyyy-MM-dd HH:mm:ss} {1}{2}' -f (Get-Date), $Text, "`r`n"), [Text.Encoding]::UTF8)
    } catch { }
}

# Журнал строки состояния за сеанс окна: последние 200 сообщений, повтор подряд
# не дублируется (только время). Открывается кнопкой слева или щелчком по строке.
$script:StatusLog = [System.Collections.Generic.List[object]]::new()

function Get-StatusBrushKey([string]$Tone) {
    switch ($Tone) { 'ok' { 'OkBrush' } 'warn' { 'WarnBrush' } 'err' { 'ErrBrush' } default { 'DimBrush' } }
}

function Set-Status([string]$Text, [string]$Tone = '') {
    $script:Ui.StatusText.Text = $Text
    $script:Ui.StatusText.Foreground = Get-Brush (Get-StatusBrushKey $Tone)
    $script:Ui.StatusText.ToolTip = $Text
    $log = $script:StatusLog
    if ($Text) {
        if ($log.Count -and $log[$log.Count - 1].Text -ceq $Text) { $log[$log.Count - 1].Time = Get-Date }
        else { $log.Add([pscustomobject]@{ Time = Get-Date; Text = $Text; Tone = $Tone }) }
        if ($log.Count -gt 200) { $log.RemoveAt(0) }
        if ($script:Ui.StatusPopup.IsOpen) { Update-StatusLogPanel }
    }
    if ($env:CAMOUFOX_GUI_LOG -eq '1') { Write-GuiLog "status[$Tone] $Text" }
}

function Update-StatusLogPanel {
    $panel = $script:Ui.StatusLogPanel
    $panel.Children.Clear()
    if (-not $script:StatusLog.Count) { [void]$panel.Children.Add((New-Text 'Сообщений пока нет.' 'DimBrush' 12.5)); return }
    for ($i = $script:StatusLog.Count - 1; $i -ge 0; $i--) {
        $e = $script:StatusLog[$i]
        $grid = New-Object System.Windows.Controls.Grid
        $grid.Margin = '0,0,0,5'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '64'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition
        [void]$grid.ColumnDefinitions.Add($c1); [void]$grid.ColumnDefinitions.Add($c2)
        $time = New-Text $e.Time.ToString('HH:mm:ss') 'MutedBrush' 12 -Mono
        $text = New-Text $e.Text (Get-StatusBrushKey $e.Tone) 12.5
        [System.Windows.Controls.Grid]::SetColumn($text, 1)
        [void]$grid.Children.Add($time); [void]$grid.Children.Add($text)
        [void]$panel.Children.Add($grid)
    }
}

function Show-StatusLog {
    Update-StatusLogPanel
    $script:Ui.StatusPopup.IsOpen = $true
}

function Copy-StatusLog {
    $lines = for ($i = $script:StatusLog.Count - 1; $i -ge 0; $i--) { $e = $script:StatusLog[$i]; '{0:HH:mm:ss} {1}' -f $e.Time, $e.Text }
    if (-not $lines) { return }
    [System.Windows.Clipboard]::SetText((@($lines) -join "`r`n"))
    $script:Ui.StatusPopup.IsOpen = $false
    Set-Status 'Журнал сообщений скопирован в буфер обмена' 'ok'
}

# Ошибка в обработчике события не должна ронять окно.
function Invoke-Safe([scriptblock]$Action) {
    try { & $Action }
    catch {
        Write-GuiLog ("ERROR " + $_.Exception.Message + ' ' + ($_.InvocationInfo.PositionMessage -replace '\s+', ' '))
        Set-Status ('Ошибка: ' + $_.Exception.Message) 'err'
    }
}

function Format-Value($Value) {
    if ($null -eq $Value) { return '—' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [System.Collections.IDictionary]) { return "объект ($($Value.Count) ключей)" }
    if ($Value -is [array]) { return "массив ($($Value.Count))" }
    return [string]$Value
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1MB) { return '{0:N1} МБ' -f ($Bytes / 1MB) }
    return '{0:N1} КБ' -f ($Bytes / 1KB)
}

# ---- данные -----------------------------------------------------------

function Get-IdentitiesSignature {
    $files = @(Get-ChildItem $ProfilesDir -Filter *.json -File -ErrorAction SilentlyContinue)
    # Папки (identities\.folders) — тоже: их меняет и командная строка.
    return (@($files | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.LastWriteTimeUtc.Ticks, $_.Length }) -join ';') + '|' + (Get-FileStamp $FoldersPath)
}

# $true, если у какой-то личности изменилось «запущена / не запущена».
function Update-Running {
    $changed = $false
    foreach ($s in $script:Summaries) {
        $running = Test-BrowserProfileInUse $s.BrowserDataDir
        $process = $script:Starting[$s.Name]
        if ($process) {
            if ($running -or $process.HasExited -or ([DateTime]::Now - $process.StartTime).TotalSeconds -gt 30) {
                $script:Starting.Remove($s.Name)
            } else {
                $running = $true
            }
        }
        if ([bool]$script:Running[$s.Name] -ne $running) { $changed = $true }
        $script:Running[$s.Name] = $running
    }
    return $changed
}

function Update-List([string]$SelectName) {
    $ui = $script:Ui
    # Явно названную личность (новая, «Показать в списке») показываем, даже если
    # её папка свёрнута; текущий выбор папку не разворачивает.
    $explicit = [bool]$SelectName
    if (-not $SelectName -and $ui.IdList.SelectedItem -and -not $ui.IdList.SelectedItem.IsPlaceholder) { $SelectName = $ui.IdList.SelectedItem.Name }
    # Несохранённую правку не теряем: уйти с личности можно только через вопрос,
    # а сама она всегда остаётся в списке, даже если не проходит фильтры.
    $dirty = Test-EditorDirty
    if ($dirty -and $SelectName -and $SelectName -cne $script:EditorName) {
        Confirm-LeaveEditor
        if (-not $script:LeaveOk) { $SelectName = $script:EditorName }
        $dirty = Test-EditorDirty
    }
    $query = $ui.SearchBox.Text.Trim()
    $filtered = [bool]($query -or $ui.OnlyFavorites.IsChecked -or $ui.OnlyIssues.IsChecked)
    $favorites = $script:Favorites
    $folders = $script:Folders
    $known = @($script:FolderList)
    if ($explicit -and $folders.Contains($SelectName)) { Expand-FolderPathUi $folders[$SelectName] }
    # Личности по папкам: папки деревом (вложенная — под родительской, по алфавиту), личности
    # без папки — после; внутри — избранные первыми.
    $byFolder = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($s in @($script:Summaries | Sort-Object @{ Expression = { -not ($favorites -ccontains $_.Name) } }, Name)) {
        $folder = if ($folders.Contains($s.Name)) { $folders[$s.Name] } else { '' }
        if ($folder -and $known -cnotcontains $folder) { $known += @(Get-FolderAncestors $folder) + $folder }
        if (-not $byFolder.ContainsKey($folder)) { $byFolder[$folder] = New-Object System.Collections.ArrayList }
        [void]$byFolder[$folder].Add($s)
    }
    $tree = @(Get-FolderTreeOrder $known)
    $order = $tree + @('')

    # Первый проход: строки каждой папки с учётом поиска и фильтров.
    $rowsBy = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    $shown = 0
    foreach ($folder in $order) {
        $members = if ($byFolder.ContainsKey($folder)) { @($byFolder[$folder]) } else { @() }
        $rows = New-Object System.Collections.ArrayList
        $meta = if ($folder) { $script:FolderMeta[$folder] } else { $null }
        foreach ($s in $members) {
            $favorite = $favorites -ccontains $s.Name
            $keep = $dirty -and $s.Name -ceq $script:EditorName
            if (-not $keep) {
                if ($ui.OnlyFavorites.IsChecked -and -not $favorite) { continue }
                if ($ui.OnlyIssues.IsChecked -and $s.State -eq 'ok') { continue }
                if ($query) {
                    # Поиск — и по комментарию и тегам личности и её папки (#тег).
                    $haystack = @($s.Name, $s.LangList, $s.TimeZone, $s.OS, $s.GPU, $folder, $s.Note, (Format-TagList $s.Tags),
                        $(if ($meta) { $meta['note'] }), $(if ($meta) { Format-TagList $meta['tags'] })) -join ' '
                    if ($haystack.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                }
            }
            $style = $StateStyles[$s.State]
            if (-not $style) { $style = $StateStyles['empty'] }
            $sub = @()
            if (-not $s.Readable) { $sub = @($s.Problem) }
            else {
                if ($s.LangTag -ne '—') { $sub += $s.LangTag }
                if ($s.TimeZone -ne '—') { $sub += $s.TimeZone }
                if ($s.OS -ne 'хост') { $sub += $s.OS }
                if (@($s.Tags).Count) { $sub += (Format-TagList $s.Tags) }
            }
            $visibility = if ($script:Running[$s.Name]) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
            [void]$rows.Add([pscustomobject]@{
                Name = $s.Name; Label = $s.Name; Sub = ($sub -join ' · '); StateText = $s.StateText
                MarkBrush = $(if ($s.Mark) { Get-MarkBrush $s.Mark } else { $null }); MarkVis = $(if ($s.Mark) { 'Visible' } else { 'Collapsed' })
                MarkTitle = $(if ($s.Mark) { "метка: $($IdentityMarks[$s.Mark].Title)" } else { '' })
                PillBg = (Get-Brush $style[0]); PillFg = (Get-Brush $style[1]); RunningVis = $visibility
                StarGlyph = $(if ($favorite) { [string][char]0xE735 } else { [string][char]0xE734 })
                StarBrush = (Get-Brush $(if ($favorite) { 'WarnBrush' } else { 'MutedBrush' }))
                NoteTip = $(if ($s.Note) { $s.Note } else { $null }); NoteVis = $(if ($s.Note) { 'Visible' } else { 'Collapsed' })
                Folder = $folder; FolderOpen = -not $script:FolderCollapsed[$folder]; FolderCountText = ''
                IsPlaceholder = $false; RowVis = 'Visible'; HintVis = 'Collapsed'; RootHeaderVis = 'Collapsed'
                Summary = $s
            })
        }
        $shown += $rows.Count
        $rowsBy[$folder] = @{ Rows = $rows; Members = $members.Count }
    }

    # Второй проход: заголовки и заглушки. Папка внутри свёрнутой не показывается; папка
    # без своих строк, но с вложенными — заголовок без подписи «пусто».
    $items = New-Object System.Collections.ArrayList
    foreach ($folder in $order) {
        $entry = $rowsBy[$folder]
        $rows = $entry.Rows
        if ($folder) {
            if (@(Get-FolderAncestors $folder | Where-Object { $script:FolderCollapsed[$_] }).Count) { continue }
            $nested = @($tree | Where-Object { $_.StartsWith($folder + '/', [StringComparison]::Ordinal) })
            $nestedRows = 0; $nestedMembers = 0
            foreach ($n in $nested) { $nestedRows += $rowsBy[$n].Rows.Count; $nestedMembers += $rowsBy[$n].Members }
            $nameHit = $query -and $folder.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0
            if (-not $rows.Count) {
                if ($entry.Members -and -not $nestedRows) { continue }
                if ($filtered -and -not $nestedRows -and -not $nameHit) { continue }
                [void]$rows.Add([pscustomobject]@{
                    Name = ''; Label = "пустая папка $folder"; Sub = ''; StateText = ''; PillBg = $null; PillFg = $null; RunningVis = 'Collapsed'
                    MarkBrush = $null; MarkVis = 'Collapsed'; MarkTitle = ''; NoteTip = $null; NoteVis = 'Collapsed'
                    StarGlyph = ''; StarBrush = $null; Folder = $folder; FolderOpen = -not $script:FolderCollapsed[$folder]
                    FolderCountText = ''; IsPlaceholder = $true; RowVis = 'Collapsed'
                    HintVis = $(if ($nested.Count) { 'Collapsed' } else { 'Visible' }); RootHeaderVis = 'Collapsed'; Summary = $null
                })
            }
            $own = if (-not $rows[0].IsPlaceholder -and $rows.Count -lt $entry.Members) { "$($rows.Count) из $($entry.Members)" } elseif ($rows[0].IsPlaceholder) { '0' } else { [string]$entry.Members }
            $countText = if ($nestedMembers) { "$own · во вложенных $nestedMembers" } else { $own }
            $header = Get-FolderHeaderProps $folder
            foreach ($r in $rows) {
                $r.FolderCountText = $countText
                foreach ($k in $header.Keys) { $r | Add-Member -NotePropertyName $k -NotePropertyValue $header[$k] -Force }
            }
        }
        foreach ($r in $rows) { [void]$items.Add($r) }
    }
    # Подпись «без папки» над личностями в корне — когда выше есть папки.
    if (@($items | Where-Object { $_.Folder }).Count) { foreach ($r in $items) { if (-not $r.Folder) { $r.RootHeaderVis = 'Visible' } } }

    $script:Updating = $true
    try {
        $ui.IdList.ItemsSource = $items
        $view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($items)
        if ($view -and $view.CanGroup) {
            $view.GroupDescriptions.Clear()
            [void]$view.GroupDescriptions.Add((New-Object System.Windows.Data.PropertyGroupDescription 'Folder'))
        }
        # Без названной личности — первая видимая (не в свёрнутой папке).
        $index = -1
        $hidden = -1
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i].IsPlaceholder) { continue }
            if ($SelectName -and $items[$i].Name -eq $SelectName) { $index = $i; break }
            if ($items[$i].FolderOpen) { if ($index -lt 0) { $index = $i } }
            elseif ($hidden -lt 0) { $hidden = $i }
        }
        if ($index -lt 0) { $index = $hidden }
        $ui.IdList.SelectedIndex = $index
        if ($index -ge 0) { $ui.IdList.ScrollIntoView($items[$index]) }
    } finally { $script:Updating = $false }

    $total = @($script:Summaries).Count
    $ui.CountText.Text = if ($shown -eq $total) { "всего $total" } else { "$shown из $total" }
    $ui.CountText.ToolTip = if ($shown -eq $total) { "Личностей: $total" } else { "Показано $shown из $total (поиск или фильтр)" }
    Show-Selected
}

function Import-Summaries([string]$SelectName) {
    $script:Summaries = @(Get-ProfileSummaries)
    $script:Favorites = @(Get-Favorites)
    Import-FolderIndexUi
    $script:Signature = Get-IdentitiesSignature
    [void](Update-Running)
    Update-List $SelectName
}

# Папки из identities\.folders: соответствие, все папки (и пустые), свёрнутые.
function Import-FolderIndexUi {
    $index = Read-FolderIndex
    $script:Folders = $index.Items
    $script:FolderList = @($index.Folders)
    $script:FolderCollapsed = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($f in $index.Collapsed) { $script:FolderCollapsed[$f] = $true }
    $script:FolderMeta = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($k in $index.Meta.Keys) { $script:FolderMeta[$k] = $index.Meta[$k] }
}

# Заголовок папки в списке: последняя часть пути с отступом по глубине, теги и комментарий.
function Get-FolderHeaderProps([string]$Folder) {
    $depth = Get-FolderDepth $Folder
    $meta = $script:FolderMeta[$Folder]
    $note = if ($meta) { [string]$meta['note'] } else { '' }
    $tags = if ($meta) { Format-TagList $meta['tags'] } else { '' }
    $short = (@($tags, (($note -split "`n")[0])) | Where-Object { $_ }) -join ' · '
    $tip = @("Папка «$Folder»")
    if ($tags) { $tip += "Теги: $tags" }
    if ($note) { $tip += $note }
    $tip += 'Щелчок — свернуть или развернуть; правый клик — меню папки; сюда можно перетащить личности'
    return @{
        FolderLabel = (Get-FolderLeaf $Folder)
        # Строкой: привязка WPF переводит её в Thickness сама (структура в свойстве PSObject не переводится).
        FolderIndent = "$(16 * $depth),4,0,2"
        FolderNote = (Shorten $short 70); FolderNoteVis = $(if ($short) { 'Visible' } else { 'Collapsed' })
        FolderTip = ($tip -join "`n")
    }
}

# ---- карточка личности ------------------------------------------------

function Show-Selected {
    $ui = $script:Ui
    $item = $ui.IdList.SelectedItem
    if ($item -and $item.IsPlaceholder) { $item = @($ui.IdList.SelectedItems | Where-Object { -not $_.IsPlaceholder } | Select-Object -First 1)[0] }
    # Выбрали другую личность — её папка становится папкой для новой личности и пакета.
    if ($item -and $item.Name -cne $script:LastShownName) { $script:ActiveFolder = [string]$item.Folder; $script:LastShownName = $item.Name }
    $script:Rendered = @{}
    if (-not $item) {
        $script:Current = $null
        $ui.DetailsPane.Visibility = 'Collapsed'
        $ui.EmptyText.Visibility = 'Visible'
        $ui.EmptyText.Text = if (@($script:Summaries).Count) { 'Ничего не найдено.' }
                             else { "В папке identities\ нет личностей (*.json).`nНовую личность создаёт раздел «Новая личность»: по прокси (нужен генератор) или из пресета." }
        return
    }
    $s = $item.Summary
    $script:Current = $s
    $ui.DetailsPane.Visibility = 'Visible'
    $ui.EmptyText.Visibility = 'Collapsed'

    $style = $StateStyles[$s.State]
    if (-not $style) { $style = $StateStyles['empty'] }
    $ui.DetName.Text = $s.Name
    $ui.DetPill.Background = Get-Brush $style[0]
    $ui.DetPillText.Foreground = Get-Brush $style[1]
    $ui.DetPillText.Text = if ($s.Readable) { "$($s.StateText) · $($s.Groups)/8" } else { $s.StateText }
    $running = [bool]$script:Running[$s.Name]
    $ui.DetRunning.Text = if ($running) { '● браузер запущен' } else { '' }
    $favorite = $script:Favorites -ccontains $s.Name
    $ui.BtnFavoriteGlyph.Text = if ($favorite) { [string][char]0xE735 } else { [string][char]0xE734 }
    $ui.BtnFavoriteGlyph.Foreground = Get-Brush $(if ($favorite) { 'WarnBrush' } else { 'DimBrush' })
    $ui.BtnFavorite.ToolTip = if ($favorite) { 'Убрать из избранного' } else { 'В избранное: такие личности показываются в списке первыми' }
    if ($s.Mark) {
        $ui.BtnMarkDot.Fill = Get-MarkBrush $s.Mark
        $ui.BtnMarkDot.Stroke = $ui.BtnMarkDot.Fill
        $ui.BtnMark.ToolTip = "Метка: $($IdentityMarks[$s.Mark].Title). Полоса в списке и точка на значке браузера в панели задач"
    } else {
        $ui.BtnMarkDot.Fill = $null
        $ui.BtnMarkDot.Stroke = Get-Brush 'DimBrush'
        $ui.BtnMark.ToolTip = 'Цветная метка: полоса в списке и точка на значке браузера в панели задач'
    }
    $ui.BtnMark.IsEnabled = [bool]$s.Readable

    if ($s.Errors.Count) {
        $ui.BtnLaunch.IsEnabled = $false
        $ui.BtnLaunchText.Text = 'Запустить'
        $ui.BtnLaunch.ToolTip = 'В личности ошибки — см. вкладку «Проверка»'
    } elseif ($running) {
        $ui.BtnLaunch.IsEnabled = $false
        $ui.BtnLaunchText.Text = 'Запущена'
        $ui.BtnLaunch.ToolTip = 'Браузер с этим профилем уже открыт'
    } else {
        $ui.BtnLaunch.IsEnabled = $true
        $ui.BtnLaunchText.Text = 'Запустить'
        $ui.BtnLaunch.ToolTip = 'Запустить браузер с этой личностью (Enter, двойной клик)'
    }
    $ui.BtnWarmup.IsEnabled = -not $s.Errors.Count
    $ui.BtnWarmup.ToolTip = if ($running) { 'Браузер открыт: сайты набора прогрева откроются в нём новыми вкладками' }
                            else { 'Прогрев профиля: запуск с набором обычных сайтов во вкладках (сайты страны, Google, Microsoft, Claude)' }

    $ui.TabCheck.Header = if ($s.Errors.Count) { "Проверка · $($s.Errors.Count) ош." }
                          elseif ($s.WarnCount -or $s.Missing.Count) { "Проверка · $($s.WarnCount + $s.Missing.Count)" }
                          else { 'Проверка' }
    Show-Overview $s
    Show-Check $s
    Show-CurrentTab
}

function New-NoteCard($s) {
    $rows = @()
    $folder = if ($script:Folders.Contains($s.Name)) { $script:Folders[$s.Name] } else { '' }
    if ($s.Note) { $rows += New-SelectableText $s.Note 'TextBrush' 13 }
    if (@($s.Tags).Count) {
        $wrap = New-Object System.Windows.Controls.WrapPanel
        $wrap.Margin = '0,4,0,0'
        foreach ($t in $s.Tags) { [void]$wrap.Children.Add((New-Chip "#$t" '')) }
        $rows += $wrap
    }
    if (-not $s.Note -and -not @($s.Tags).Count) { $rows += New-Text 'Нет. Комментарий и теги видны в списке и находятся поиском (#тег).' 'DimBrush' 12.5 }
    if ($folder) {
        $fm = $script:FolderMeta[$folder]
        $chain = @(@(Get-FolderAncestors $folder) + $folder)
        $line = "Папка: $($chain -join ' › ')"
        if ($fm) {
            $extra = (@((Format-TagList $fm['tags']), (([string]$fm['note'] -split "`n")[0])) | Where-Object { $_ }) -join ' · '
            if ($extra) { $line += " — $(Shorten $extra 120)" }
        }
        $ft = New-Text $line 'DimBrush' 12
        $ft.Margin = '0,6,0,0'
        $rows += $ft
    }
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,8,0,0'
    $edit = New-Button $(if ($s.Note -or @($s.Tags).Count) { 'Изменить…' } else { 'Добавить…' }) ([string][char]0xE70F) { param($n) Edit-IdentityNoteUi $n } $s.Name
    $edit.Margin = '0,0,8,0'
    [void]$bar.Children.Add($edit)
    if ($folder) {
        $fb = New-Button 'Комментарий папки…' ([string][char]0xE8B7) { param($f) Edit-FolderNoteUi $f } $folder 'BtnGhost'
        [void]$bar.Children.Add($fb)
    }
    $rows += $bar
    return New-Card 'Комментарий и теги' $rows
}

function Show-Overview($s) {
    $panel = $script:Ui.OverviewPanel
    $panel.Children.Clear()
    $path = Get-IdentityPath $s.Name

    $files = @()
    $file = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    $files += @{ K = 'Личность'; V = "identities\$($s.Name).json" }
    if ($file) { $files += @{ K = 'Изменена'; V = ('{0} · {1}' -f $s.Changed, (Format-Size $file.Length)) } }
    if ($s.BrowserDataDir) {
        $exists = Test-Path -LiteralPath $s.BrowserDataDir
        $files += @{ K = 'Профиль браузера'; V = $s.BrowserDataDir }
        if (-not $exists) { $files += @{ K = ''; V = 'ещё не создан: появится при первом запуске' } }
    } elseif ($s.BrowserProfileArgs.Count) {
        $files += @{ K = 'Профиль браузера'; V = ('зарегистрированный: ' + ($s.BrowserProfileArgs -join ' ')) }
    }
    $shortcuts = @(Get-IdentityShortcuts $s.Name)
    $files += @{ K = 'Ярлык'; V = $(if ($shortcuts.Count) { 'на рабочем столе: ' + (($shortcuts | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Path) }) -join ', ') } else { 'нет (меню ⋯ → «Ярлык на рабочем столе»)' }) }
    $buttons = New-Object System.Windows.Controls.WrapPanel
    $buttons.Margin = '0,8,0,0'
    $dir = $s.BrowserDataDir
    $openDir = New-Button 'Папка профиля' ([string][char]0xE8B7) { param($d) Start-Process explorer.exe -ArgumentList ('"' + $d + '"') } $dir
    $openDir.Margin = '0,0,8,0'
    $openDir.IsEnabled = [bool]($dir -and (Test-Path -LiteralPath $dir))
    $openDir.ToolTip = if ($openDir.IsEnabled) { $dir } else { 'Профиль браузера ещё не создан' }
    $showFile = New-Button 'Файл личности' ([string][char]0xE8A5) { param($p) Start-Process explorer.exe -ArgumentList ('/select,"' + $p + '"') } $path
    $showFile.ToolTip = $path
    [void]$buttons.Children.Add($openDir); [void]$buttons.Children.Add($showFile)
    $files += $buttons
    $filesCard = New-Card 'Файлы' $files

    if (-not $s.Readable) {
        [void]$panel.Children.Add((New-Card 'Личность не читается' @($s.Errors) 'err'))
        [void]$panel.Children.Add($filesCard)
        return
    }
    $c = $s.Config
    $p = $s.Prefs

    # Полнота: 8 групп, которые видит страница.
    $chips = New-Object System.Windows.Controls.WrapPanel
    foreach ($group in $CompletenessGroups.Keys) {
        $missing = $s.Missing -contains $group
        $mark = if ($missing) { '✕ ' } else { '✓ ' }
        $tone = if ($missing) { 'warn' } else { 'ok' }
        [void]$chips.Children.Add((New-Chip ($mark + $group) $tone))
    }
    $complete = New-Text ("Полнота $($s.Groups)/8") 'DimBrush' 12
    $complete.Margin = '0,0,0,6'
    [void]$panel.Children.Add($complete)
    $chips.Margin = '0,0,0,6'
    [void]$panel.Children.Add($chips)

    # Комментарий и теги личности (и папки, в которой она лежит) — над карточками.
    [void]$panel.Children.Add((New-NoteCard $s))

    $cards = @()
    $script:ProxyCardEl = New-ProxyCard $s
    $cards += $script:ProxyCardEl
    $cards += New-SwitchesCard $s
    $cards += New-WarmupCard $s
    $cards += New-ResultsCard $s

    $system = @()
    if ($s.OS -eq 'хост') {
        $build = if ($BuildMajor) { "Firefox $BuildMajor" } else { 'Firefox' }
        $system += @{ K = 'ОС'; V = 'Windows, как у сборки' }
        $system += @{ K = 'Браузер'; V = "$build · UA и platform не подменяются" }
    } else {
        $system += @{ K = 'ОС'; V = $s.OS }
        $system += @{ K = 'Браузер'; V = $s.Browser + $(if ($s.UaFrom) { " · в файле $($s.UaFrom), при запуске подставляется версия движка" } else { '' }) }
        $system += @{ K = 'platform'; V = $c['navigator.platform'] }
        $system += @{ K = 'User-Agent'; V = $c['navigator.userAgent'] }
    }
    if ($s.Generated) {
        $g = $s.Generated
        $system += @{ K = 'Создана'; V = ('{0} · {1}{2} · {3}' -f $g['by'], $g['source'], $(if ($g['country']) { ", $($g['country'])" } else { '' }), $g['date']) }
    }
    $cards += New-Card 'Система' $system

    $hardware = @()
    if ($c['screen.width'] -and $c['screen.height']) { $hardware += @{ K = 'Экран'; V = ('{0} × {1}' -f $c['screen.width'], $c['screen.height']) } }
    else { $hardware += @{ K = 'Экран'; V = 'как у хоста' } }
    if ($c['screen.availWidth'] -and $c['screen.availHeight']) { $hardware += @{ K = 'Доступно'; V = ('{0} × {1}' -f $c['screen.availWidth'], $c['screen.availHeight']) } }
    if ($c['screen.colorDepth']) { $hardware += @{ K = 'Цвет'; V = "$($c['screen.colorDepth']) бит" } }
    $cores = $c['navigator.hardwareConcurrency']
    $hardware += @{ K = 'Процессор'; V = $(if ($cores -is [int] -and $cores -gt 0) { Get-CoresText $cores } else { 'как у хоста' }) }
    if ($c.Contains('navigator.maxTouchPoints')) { $hardware += @{ K = 'Касания'; V = [string]$c['navigator.maxTouchPoints'] } }
    $hardwareTone = ''
    $display = Get-DisplayScreen
    if ($display -and (Test-Number $c['screen.width']) -and (Test-Number $c['screen.height']) -and
        ([int]$c['screen.width'] -ne $display.Width -or [int]$c['screen.height'] -ne $display.Height)) {
        $hardware += New-Text "Монитор этой машины — $($display.Text): экран личности с ним не совпадает." 'WarnBrush' 12.5
        $fit = New-Button "Экран по монитору" ([string][char]0xE7F4) { param($n) Set-IdentityScreenUi $n } $s.Name
        $fit.HorizontalAlignment = 'Left'; $fit.Margin = '0,6,0,0'
        $fit.ToolTip = 'Экран и рабочая область — как у монитора, окно ужимается под них; остальные параметры оборудования не меняются'
        $hardware += $fit
        $hardwareTone = 'warn'
    }
    $cards += New-Card 'Экран и оборудование' $hardware $hardwareTone

    $language = @()
    $language += @{ K = 'Языки'; V = $s.LangList }
    if ($c['navigator.language']) { $language += @{ K = 'navigator'; V = $c['navigator.language'] } }
    if ($c['headers.Accept-Language']) { $language += @{ K = 'Accept-Language'; V = $c['headers.Accept-Language'] } }
    if ($p['intl.locale.requested']) { $language += @{ K = 'Интерфейс'; V = $p['intl.locale.requested'] } }
    $cards += New-Card 'Язык' $language

    $geo = @()
    $geo += @{ K = 'Часовой пояс'; V = $s.TimeZone }
    $lat = $c['geolocation:latitude']; $lon = $c['geolocation:longitude']
    if ($null -ne $lat -and $null -ne $lon) { $geo += @{ K = 'Координаты'; V = "$lat, $lon" } }
    else { $geo += @{ K = 'Координаты'; V = 'не заданы' } }
    $accuracy = $c['geolocation:accuracy']
    if (Test-Number $accuracy) {
        $text = if ($accuracy -ge 1000) { '± {0:0.#} км' -f ($accuracy / 1000) } else { "± $accuracy м" }
        $geo += @{ K = 'Точность'; V = $text }
    }
    $cards += New-Card 'Часовой пояс и гео' $geo

    $gpu = @()
    $renderer = [string]$c['webGl:renderer']; $vendor = [string]$c['webGl:vendor']
    if ($renderer -or $vendor) {
        if ($vendor) { $gpu += @{ K = 'Производитель'; V = $vendor } }
        if ($renderer) { $gpu += @{ K = 'Видеокарта'; V = $renderer } }
    } else { $gpu += @{ K = 'Видеокарта'; V = 'как у хоста, не подменяется' } }
    $mode = switch ($s.WebGlMode) { 'таблицы' { 'строки и таблицы лимитов' } 'строки' { 'только vendor/renderer' } default { 'нет' } }
    $gpu += @{ K = 'Подмена WebGL'; V = $mode }
    foreach ($prefix in 'webGl', 'webGl2') {
        $ext = @($c["${prefix}:supportedExtensions"] | Where-Object { $_ }).Count
        $par = if ($c["${prefix}:parameters"]) { $c["${prefix}:parameters"].Count } else { 0 }
        $pre = if ($c["${prefix}:shaderPrecisionFormats"]) { $c["${prefix}:shaderPrecisionFormats"].Count } else { 0 }
        if ($ext -or $par -or $pre) {
            $label = if ($prefix -eq 'webGl') { 'WebGL1' } else { 'WebGL2' }
            $gpu += @{ K = $label; V = "$ext расш. · $par пар. · $pre precision" }
        }
    }
    $gpu += @{ K = 'WebGL2'; V = $(if ($s.WebGL2 -eq 'нет') { 'выключен' } else { 'включён' }) }
    $cards += New-Card 'GPU и WebGL' $gpu

    $voices = @($c['voices'] | Where-Object { $_ })
    $voiceRows = @()
    if ($voices.Count) {
        foreach ($voice in ($voices | Select-Object -First 6)) {
            $default = if ($voice['isDefault']) { ' · по умолчанию' } else { '' }
            $voiceRows += "$($voice['name'])$default"
        }
        if ($voices.Count -gt 6) { $voiceRows += "и ещё $($voices.Count - 6)" }
    } else { $voiceRows += 'не заданы: голоса хоста' }
    $cards += New-Card "Голоса · $($voices.Count)" $voiceRows

    $prefRows = @(foreach ($key in $p.Keys) { @{ NoLabel = $true; V = "$key = $(Format-Value $p[$key])"; Mono = $true } })
    $cards += New-Card "Prefs · $($p.Count) (с общими значениями лаунчера)" $prefRows
    $cards += $filesCard

    [void]$panel.Children.Add((New-CardColumns $cards))
}

function Show-Check($s) {
    $panel = $script:Ui.CheckPanel
    $panel.Children.Clear()

    $tone = if ($s.Errors.Count) { 'err' } elseif ($s.StrictOk) { 'ok' } else { 'warn' }
    $title = if ($s.Errors.Count) { 'Есть ошибки: личность не запустится' }
             elseif ($s.StrictOk) { 'Всё в порядке' }
             else { 'Запустится, но есть что поправить' }
    $rows = @("Ошибок: $($s.Errors.Count) · замечаний: $($s.WarnCount) · полнота $($s.Groups)/8")
    $rows += if ($s.StrictOk) { 'Строгая проверка (-Strict) пройдена.' } else { 'Строгая проверка (-Strict) не пройдена.' }
    [void]$panel.Children.Add((New-Card $title $rows $tone))

    if (-not $Properties) {
        [void]$panel.Children.Add((New-Card 'Схема ключей не проверена' @("properties.json не найден рядом с движком ($ExePath): имена и типы ключей config не сверялись.") 'warn'))
    }
    foreach ($e in $s.Errors) { [void]$panel.Children.Add((New-Card 'Ошибка' @($e) 'err')) }
    if ($s.Missing.Count) {
        [void]$panel.Children.Add((New-Card 'Не заполнено' @(
            @{ K = 'Группы'; V = ($s.Missing -join ', ') },
            @{ K = 'Ключи'; V = ($s.MissingFields -join ', '); Mono = $true }) 'warn'))
    }
    foreach ($f in $s.Findings) {
        [void]$panel.Children.Add((New-Card $f.Key @(
            @{ K = 'Значение'; V = $f.Actual; Mono = $true },
            @{ K = 'Что не так'; V = $f.Reason },
            @{ K = 'Что сделать'; V = $f.Suggestion }) 'warn'))
    }
    # Warnings = замечания по схеме (Findings) + замечания по WebGL.
    foreach ($w in @($s.Warnings | Select-Object -Skip @($s.Findings).Count)) {
        [void]$panel.Children.Add((New-Card 'Замечание' @($w) 'warn'))
    }
}

function Show-CurrentTab {
    $s = $script:Current
    if (-not $s) { return }
    $index = $script:Ui.Tabs.SelectedIndex
    # Ушли с «Настроек» — недопечатанное внести в текст.
    if ($index -ne $TabIx.Settings) { Push-SettingsPending }
    # «Настройки» — каждый раз: текст мог поменяться на вкладке JSON (без перемен перестройки нет).
    if ($index -eq $TabIx.Settings) { Show-Settings $s; return }
    # «Пароли и 2FA» — каждый раз: пароли могли измениться в браузере (перечитываются,
    # только если logins.db изменился).
    if ($index -eq $TabIx.Secrets) { Show-SecretsTab $s; return }
    if ($script:Rendered[$index]) { return }
    $script:Rendered[$index] = $true
    if ($index -eq $TabIx.Json) { Show-Json $s; Update-JsonGutter }
    elseif ($index -eq $TabIx.Merged) { Show-Merged $s }
}

# ---- редактор JSON ----------------------------------------------------

function Read-IdentityText([string]$Name) {
    $path = Get-IdentityPath $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
}

function Test-EditorDirty {
    # Недопечатанное в «Настройках» — тоже правка: сначала внести в текст.
    if ($script:SetPending.Count) { Push-SettingsPending }
    return [bool]($script:EditorName -and $script:Ui.JsonText.Text -cne $script:EditorOriginal)
}

function Update-EditorState {
    $ui = $script:Ui
    $dirty = Test-EditorDirty
    $ui.TabJson.Header = if ($dirty) { 'JSON ●' } else { 'JSON' }
    $ui.BtnSave.IsEnabled = $dirty
    $ui.BtnRevert.IsEnabled = $dirty
    if ($script:EditorName) {
        $info = "identities\$($script:EditorName).json"
        $ui.JsonInfo.Text = if ($dirty) { "$info · изменено, не сохранено (Ctrl+S)" } else { "$info · сохранено" }
        $ui.JsonInfo.Foreground = Get-Brush $(if ($dirty) { 'WarnBrush' } else { 'DimBrush' })
    }
    Update-SettingsInfo
}

# Номера строк JSON; строка с ошибкой разбора — красная, со стрелкой.
function Update-JsonGutter {
    $ui = $script:Ui
    $text = $ui.JsonText.Text
    $count = 1 + ([regex]::Matches($text, "`n")).Count
    $err = if ($script:JsonError) { [int]$script:JsonError.Line } else { 0 }
    if ($err -gt $count) { $err = $count }
    $key = "$count|$err"
    if ($script:GutterKey -eq $key) { return }
    $script:GutterKey = $key
    $g = $ui.JsonGutter
    if (-not $err) { $g.Text = (1..$count) -join "`n"; return }
    $g.Inlines.Clear()
    if ($err -gt 1) { $g.Inlines.Add((New-Object System.Windows.Documents.Run (((1..($err - 1)) -join "`n") + "`n"))) }
    $run = New-Object System.Windows.Documents.Run ([string][char]0x25B6 + $err)
    $run.Foreground = Get-Brush 'ErrBrush'
    $run.Background = Get-Brush 'ErrBgBrush'
    $run.FontWeight = 'Bold'
    $g.Inlines.Add($run)
    if ($err -lt $count) { $g.Inlines.Add((New-Object System.Windows.Documents.Run ("`n" + ((($err + 1)..$count) -join "`n")))) }
}

# Курсор на строку и столбец текста JSON.
function Select-JsonPosition([int]$Line, [int]$Column) {
    $box = $script:Ui.JsonText
    $script:Ui.Tabs.SelectedIndex = $TabIx.Json
    try {
        $index = $box.GetCharacterIndexFromLineIndex([math]::Max(0, $Line - 1)) + [math]::Max(0, $Column - 1)
        [void]$box.Focus()
        $box.Select([math]::Min($index, $box.Text.Length), 0)
        $box.ScrollToLine([math]::Max(0, $Line - 1))
    } catch { }
}

function Set-EditorText([string]$Name, [string]$Text) {
    $script:EditorLoading = $true
    try {
        $script:EditorName = $Name
        $script:EditorOriginal = $Text
        $script:Ui.JsonText.Text = $Text
    } finally { $script:EditorLoading = $false }
    Update-EditorState
    Invoke-EditorCheck
}

function Show-Json($s) {
    $disk = Read-IdentityText $s.Name
    if ($null -eq $disk) { $disk = '' }
    if ($script:EditorName -ceq $s.Name) {
        # Своя несохранённая правка — не трогаем. Только что сохранённый текст
        # отличается от диска лишь концами строк — не перезагружаем, чтобы не сбить курсор.
        if (Test-EditorDirty) { Update-EditorState; return }
        if ($disk.Replace("`r`n", "`n") -ceq $script:EditorOriginal.Replace("`r`n", "`n")) { Update-EditorState; return }
    }
    Set-EditorText $s.Name $disk
}

function Show-EditorCheck($Summary) {
    $ui = $script:Ui
    $panel = $ui.EditCheckPanel
    $panel.Children.Clear()
    $tone = if ($Summary.Errors.Count) { 'err' } elseif ($Summary.StrictOk) { 'ok' } else { 'warn' }
    $ui.EditCheck.Background = Get-Brush $ToneStyles[$tone][0]
    $head = if ($Summary.Errors.Count) { "Ошибок: $($Summary.Errors.Count) — сохранить нельзя" }
            elseif ($Summary.StrictOk) { 'Проверка пройдена: ошибок и замечаний нет, полнота 8/8' }
            else { "Сохранить можно · замечаний: $($Summary.WarnCount) · полнота $($Summary.Groups)/8" }
    [void]$panel.Children.Add((New-Text $head $ToneStyles[$tone][1] 12.5 -Bold))
    $at = $script:JsonError
    if ($at) {
        $go = New-Button "К строке $($at.Line), столбец $($at.Column)" ([string][char]0xE8AD) { param($a) Select-JsonPosition $a.Line $a.Column } $at 'BtnGhost'
        $go.HorizontalAlignment = 'Left'; $go.Margin = '-6,4,0,0'; $go.Padding = '8,3'
        [void]$panel.Children.Add($go)
    }
    $lines = @()
    foreach ($e in $Summary.Errors) { $lines += @{ T = $e; B = 'ErrBrush' } }
    if ($Summary.Missing.Count) { $lines += @{ T = "не заполнено: $($Summary.Missing -join ', ')"; B = 'WarnBrush' } }
    foreach ($w in $Summary.Warnings) { $lines += @{ T = $w; B = 'TextBrush' } }
    foreach ($line in $lines) {
        $text = New-Text ('· ' + $line.T) $line.B 12.5
        $text.Margin = '0,3,0,0'
        [void]$panel.Children.Add($text)
    }
}

function Invoke-EditorCheck {
    $script:CheckTimer.Stop()
    if (-not $script:EditorName) { return }
    $text = $script:Ui.JsonText.Text
    $summary = Test-IdentityText $script:EditorName $text
    Show-EditorResult $summary $text
}

# Итог проверки текста — во все места: плашка JSON, номера строк, поля «Настроек».
function Show-EditorResult($Summary, [string]$Text) {
    $script:JsonError = if (@($Summary.Errors).Count -and [string]$Summary.Errors[0] -like 'не JSON*') { Get-JsonSyntaxError $Text } else { $null }
    $script:LastEditorSummary = @{ Name = $script:EditorName; Summary = $Summary }
    Show-EditorCheck $Summary
    Update-JsonGutter
    if ($script:Set -and $script:Set.Name -ceq $script:EditorName) { Update-SettingsFromSummary $Summary }
}

# Итог — в $script:LastSaveOk (возвращаемое значение функции в PowerShell
# легко засорить посторонним выводом).
function Save-Editor([switch]$NoReload) {
    $script:LastSaveOk = $false
    $ui = $script:Ui
    $name = $script:EditorName
    if (-not $name) { return }
    $disk = Read-IdentityText $name
    if ($null -ne $disk -and $disk.Replace("`r`n", "`n") -cne $script:EditorOriginal.Replace("`r`n", "`n")) {
        $answer = Show-Dialog -Title "Файл «$name» изменился на диске" `
            -Message 'После того как вы открыли личность в редакторе, файл поменяли снаружи. Перезаписать его вашим текстом?' `
            -Buttons @('Перезаписать', 'Отмена') -Danger
        if ($answer.Index -ne 0) { return }
    }
    $result = Save-IdentityText $name $ui.JsonText.Text
    Show-EditorResult $result.Summary $ui.JsonText.Text
    if (-not $result.Saved) {
        Set-Status ("«$name» не сохранена: " + $result.Summary.Errors[0]) 'err'
        $ui.NavIdentities.IsChecked = $true
        # Ошибки видны у полей «Настроек» и под текстом JSON — остаёмся там, где правили.
        if ($ui.Tabs.SelectedIndex -ne $TabIx.Settings) { $ui.Tabs.SelectedIndex = $TabIx.Json }
        return
    }
    $script:EditorOriginal = $ui.JsonText.Text
    Update-EditorState
    $note = if ($result.Summary.WarnCount) { " · замечаний: $($result.Summary.WarnCount)" } else { '' }
    Set-Status "Сохранено: identities\$name.json$note" $(if ($result.Summary.WarnCount) { 'warn' } else { 'ok' })
    $script:LastSaveOk = $true
    if (-not $NoReload) { Import-Summaries $name }
}

function Undo-Editor {
    $inputErrors = $script:Set -and $script:Set.InputErrors.Count
    if (-not (Test-EditorDirty) -and -not $inputErrors) { return }
    $answer = Show-Dialog -Title "Отменить правку «$($script:EditorName)»?" -Message 'Личность вернётся к версии из файла (и поля, и JSON), несохранённые изменения будут потеряны.' -Buttons @('Отменить правку', 'Оставить')
    if ($answer.Index -ne 0) { return }
    $disk = Read-IdentityText $script:EditorName
    $script:Set = $null
    Set-EditorText $script:EditorName $(if ($null -eq $disk) { '' } else { $disk })
    if ($script:Ui.Tabs.SelectedIndex -eq $TabIx.Settings -and $script:Current) { Show-Settings $script:Current }
    Set-Status 'Правка отменена'
}

function Format-Editor {
    $box = $script:Ui.JsonText
    try { [void](ConvertFrom-Json $box.Text) }
    catch { Set-Status ('Не отформатировано: текст не JSON. ' + $_.Exception.Message) 'err'; return }
    $formatted = (Format-JsonText $box.Text) + "`n"
    if ($formatted -ceq $box.Text) { return }
    # Через выделение, а не .Text: так правку можно отменить Ctrl+Z.
    $box.SelectAll()
    $box.SelectedText = $formatted
    $box.CaretIndex = 0
}

function Restore-EditorSelection {
    $list = $script:Ui.IdList
    $script:Updating = $true
    try {
        foreach ($item in $list.Items) {
            if ($item.Name -ceq $script:EditorName) {
                $list.SelectedItem = $item
                $container = $list.ItemContainerGenerator.ContainerFromItem($item)
                if ($container) { [void]$container.Focus() }
                break
            }
        }
    } finally { $script:Updating = $false }
}

# Перед уходом с несохранённой правки: сохранить, выбросить или остаться.
# Итог — в $script:LeaveOk: $true — можно перейти к другой личности.
function Confirm-LeaveEditor {
    $script:LeaveOk = $true
    if (-not (Test-EditorDirty)) { return }
    $name = $script:EditorName
    $changed = if ($script:Set -and $script:Set.Name -ceq $name -and $script:Set.Changed) { " Изменено полей: $($script:Set.Changed)." } else { '' }
    $answer = Show-Dialog -Title "Сохранить изменения в «$name»?" -Message "Есть несохранённая правка (вкладка «Настройки» или «JSON»).$changed" -Buttons @('Сохранить', 'Не сохранять', 'Отмена')
    switch ($answer.Index) {
        0 {
            if ($script:Set -and $script:Set.Name -ceq $name -and $script:Set.InputErrors.Count) {
                Set-Status 'Не сохранено: в «Настройках» есть поле с неверным вводом' 'err'
                $script:LeaveOk = $false
                return
            }
            Save-Editor -NoReload
            $script:LeaveOk = $script:LastSaveOk
        }
        1 {
            $script:EditorName = $null
            $script:EditorOriginal = ''
            $script:Set = $null
            Update-EditorState
        }
        default { $script:LeaveOk = $false }
    }
}

function Show-Merged($s) {
    $ui = $script:Ui
    if ($s.Errors.Count) {
        $ui.MergedInfo.Text = 'В личности ошибки: итоговый конфиг не собирается. См. вкладку «Проверка».'
        $ui.MergedText.Text = ''
        return
    }
    $plan = Get-LaunchPlan (Get-IdentityPath $s.Name)
    $chunks = [math]::Ceiling($plan.ConfigJson.Length / $ChunkSize)
    $profileArgs = if ($plan.Summary.BrowserProfileArgs.Count) { $plan.Summary.BrowserProfileArgs -join ' ' } else { '—' }
    $ui.MergedInfo.Text = ("Что будет передано браузеру (как -DryRun). config: {0} ключей, {1} символов → CAMOU_CONFIG_1..{2} · prefs: {3} · аргументы: {4}" -f
        $plan.Config.Count, $plan.ConfigJson.Length, $chunks, $plan.Prefs.Count, $profileArgs)
    $prefsJson = $plan.Prefs | ConvertTo-Json -Depth 100 -Compress
    $ui.MergedText.Text = Format-JsonText ('{"config":' + $plan.ConfigJson + ',"prefs":' + $prefsJson + '}')
}

# ---- настройки личности: правка без JSON -------------------------------
#
# Вкладка «Настройки» — те же данные, что у вкладки JSON, только полями с
# подписями и подсказками (каталог — launcher\identity-fields.ps1). Правка поля
# меняет общий несохранённый текст редактора (JsonText): «Сохранить», «Отменить» и
# вопрос при уходе с несохранённой правки — общие. Файл пишется только по
# «Сохранить» (Save-IdentityText с проверкой Get-ProfileSummary). Пока печатают,
# значение ждёт 0,4 с в $script:SetPending, потом записывается в текст.

$script:Set = $null
$script:SetPending = [ordered]@{}

function Get-SetBrush([string]$Tone) { switch ($Tone) { 'err' { 'ErrBrush' } 'warn' { 'WarnBrush' } 'ok' { 'OkBrush' } default { 'DimBrush' } } }

function Show-Settings($s) {
    $ui = $script:Ui
    Show-Json $s
    $text = $ui.JsonText.Text
    $st = $script:Set
    if ($st -and $st.Name -ceq $s.Name -and $st.BuiltText -ceq $text -and $st.Ok) {
        if ($st.OrigText -cne $script:EditorOriginal) { Set-SettingsOriginal }
        Update-SettingsMarks
        return
    }
    Build-Settings $s.Name $text
}

# Разобранный текст личности или $null.
function ConvertFrom-SettingsText([string]$Text) {
    try { $d = ConvertTo-DeepHashtable (ConvertFrom-Json $Text.TrimStart([char]0xFEFF)); if ($d -is [System.Collections.IDictionary]) { return $d } } catch { }
    return $null
}

function Set-SettingsOriginal {
    $st = $script:Set
    $st.OrigText = $script:EditorOriginal
    $st.OrigDoc = ConvertFrom-SettingsText $script:EditorOriginal
    if (-not $st.OrigDoc) { $st.OrigDoc = ConvertFrom-SettingsText $st.BuiltText }
    $st.OrigCanon = if ($st.OrigDoc) { ConvertTo-IdentityText $st.OrigDoc } else { '' }
}

function Build-Settings([string]$Name, [string]$Text) {
    $ui = $script:Ui
    $panel = $ui.SetPanel
    $panel.Children.Clear()
    $script:SetPending.Clear()
    # Другая личность — с начала списка полей.
    if (-not $script:Set -or $script:Set.Name -cne $Name) { $ui.SetScroll.ScrollToTop() }
    $doc = ConvertFrom-SettingsText $Text
    $script:Set = @{ Name = $Name; BuiltText = $Text; Doc = $doc; Ok = [bool]$doc; Rows = [ordered]@{}; Groups = New-Object System.Collections.ArrayList
                     InputErrors = @{}; SummaryIssues = @{}; General = @(); OrigText = ''; OrigDoc = $null; OrigCanon = '' }
    $st = $script:Set
    if (-not $doc) {
        $at = Get-JsonSyntaxError $Text
        $where = if ($at) { "строка $($at.Line), столбец $($at.Column): $($at.Message)" } else { 'текст не разбирается как объект JSON' }
        $go = New-Button 'Открыть JSON' ([string][char]0xE943) { $script:Ui.Tabs.SelectedIndex = $TabIx.Json } $null 'BtnPrimary'
        $go.HorizontalAlignment = 'Left'; $go.Margin = '0,8,0,0'
        [void]$panel.Children.Add((New-Card 'Текст личности не разбирается' @("Поля показать нельзя: $where. Исправьте на вкладке JSON — там видна строка с ошибкой.", $go) 'err'))
        $ui.SetCheck.Visibility = 'Collapsed'
        $ui.SetInfo.Text = ''
        return
    }
    $ui.SetCheck.Visibility = 'Visible'
    Set-SettingsOriginal
    $catalog = Get-IdentityFieldIndex
    $groups = @($IdentityFieldGroups)
    foreach ($g in $groups) {
        if ($g.Id -eq 'screen') { Add-SettingsProxyGroup }
        $rows = @(foreach ($f in $g.Fields) { New-SettingsRow $f })
        Add-SettingsGroup $g.Id $g.Title $rows
    }
    Add-SettingsSwitchesGroup
    # Ключи вне каталога: prefs, config, верхний уровень (служебное — только просмотр).
    $prefRows = @(); $configRows = @(); $serviceRows = @()
    if ($doc['prefs'] -is [System.Collections.IDictionary]) {
        foreach ($k in $doc['prefs'].Keys) { if (-not $catalog.Contains("prefs|$k")) { $prefRows += New-SettingsRow (New-IdentityGenericField 'prefs' $k $doc['prefs'][$k]) } }
    }
    if ($doc['config'] -is [System.Collections.IDictionary]) {
        foreach ($k in $doc['config'].Keys) { if (-not $catalog.Contains("config|$k")) { $configRows += New-SettingsRow (New-IdentityGenericField 'config' $k $doc['config'][$k]) } }
    }
    foreach ($k in $doc.Keys) {
        if ($k -in 'prefs', 'config', 'switches') { continue }
        $title = if ($IdentityServiceKeys.Contains($k)) { $IdentityServiceKeys[$k] } else { "$k (неизвестный блок)" }
        $hint = if ($IdentityServiceKeys.Contains($k)) { 'Ведёт лаунчер сам (прокси, проверки, генерация). Только просмотр: менять — в карточке прокси или на вкладке JSON.' } else { 'Этот блок лаунчер не знает и не трогает: при сохранении он останется как есть.' }
        $serviceRows += New-SettingsRow @{ S = '_top'; K = $k; T = 'view'; L = $title; H = $hint; Top = $true }
    }
    if ($prefRows.Count) { Add-SettingsGroup 'prefs' "Настройки Firefox (prefs) · $($prefRows.Count)" $prefRows -Note 'Записываются в user.js профиля при каждом запуске. Значение — строка, целое число или да/нет; пусто — убрать pref из личности.' }
    if ($configRows.Count) { Add-SettingsGroup 'other' "Прочие ключи Camoufox · $($configRows.Count)" $configRows -Note 'Ключи config без своей подписи. Тип — по схеме движка (во всплывающей подсказке у имени); таблицы и списки — только просмотр.' }
    if ($serviceRows.Count) { Add-SettingsGroup 'service' 'Служебное' $serviceRows -Note 'Ведёт лаунчер сам (прокси, проверки, генерация): только просмотр. Менять — в карточке «Прокси» или на вкладке JSON. Блоки, которых лаунчер не знает, при сохранении остаются как есть.' }
    Update-SettingsMarks
    Update-SettingsFilter
    if ($script:LastEditorSummary -and $script:LastEditorSummary.Name -ceq $Name) { Update-SettingsFromSummary $script:LastEditorSummary.Summary }
}

# Карточка группы: заголовок, кнопки, строки.
function Add-SettingsGroup([string]$Id, [string]$Title, $Rows, $Actions, [string]$Note) {
    $Rows = @($Rows | Where-Object { $_ })
    if (-not $Rows.Count -and -not $Actions) { return }
    $border = New-Object System.Windows.Controls.Border
    $border.Background = Get-Brush 'CardBrush'
    $border.CornerRadius = 8
    $border.Padding = '14,10,14,10'
    $border.Margin = '0,0,0,10'
    $stack = New-Object System.Windows.Controls.StackPanel
    $head = New-Object System.Windows.Controls.DockPanel
    $head.Margin = '0,0,0,6'
    $titleText = New-Text $Title 'TextBrush' 13.5 -Bold
    $actionsPanel = New-Object System.Windows.Controls.StackPanel
    $actionsPanel.Orientation = 'Horizontal'
    [System.Windows.Controls.DockPanel]::SetDock($actionsPanel, 'Right')
    foreach ($a in @($Actions | Where-Object { $_ })) { $a.Margin = '6,0,0,0'; [void]$actionsPanel.Children.Add($a) }
    [void]$head.Children.Add($actionsPanel)
    [void]$head.Children.Add($titleText)
    [void]$stack.Children.Add($head)
    if ($Note) { $n = New-Text $Note 'DimBrush' 11.5; $n.Margin = '0,-2,0,6'; [void]$stack.Children.Add($n) }
    foreach ($r in $Rows) { [void]$stack.Children.Add($r.Border) }
    $border.Child = $stack
    [void]$script:Ui.SetPanel.Children.Add($border)
    [void]$script:Set.Groups.Add(@{ Id = $Id; Title = $Title; Card = $border; Rows = $Rows })
    foreach ($r in $Rows) { $r.Group = $Id }
    # Кнопки групп: языки по списку, экран по монитору.
    if ($Id -eq 'lang') {
        $b = New-Button 'Согласовать по списку языков' ([string][char]0xE8C1) { Invoke-SettingsLanguageFix } $null 'BtnGhost'
        $b.ToolTip = 'Основной язык, коды языка и региона, языки для сайтов и Accept-Language — по первому полю «Языки страницы»'
        $b.Margin = '6,0,0,0'
        [void]$actionsPanel.Children.Add($b)
        $b = New-Button 'Английский первым' ([string][char]0xE774) { Invoke-SettingsEnglishFirst } $null 'BtnGhost'
        $b.ToolTip = 'Английский — в начало «Языков страницы» (en-US, en; en-GB или en-IN, если он уже в списке), остальные языки — за ним. Основной язык, регион, языки для сайтов, Accept-Language и язык интерфейса согласуются по новому списку'
        $b.Margin = '6,0,0,0'
        [void]$actionsPanel.Children.Add($b)
    }
    if ($Id -eq 'screen' -and (Get-DisplayScreen)) {
        $b = New-Button 'Экран по монитору' ([string][char]0xE7F4) { Invoke-SettingsScreenFix } $null 'BtnGhost'
        $b.ToolTip = "Экран, рабочая область и окно — как у монитора этой машины ($((Get-DisplayScreen).Text))"
        $b.Margin = '6,0,0,0'
        [void]$actionsPanel.Children.Add($b)
    }
}

function Add-SettingsProxyGroup {
    $s = $script:Current
    if (-not $s) { return }
    $text = if ($s.ProxyRef) { "через учётную запись: $($s.ProxyText)" } elseif ($s.Tunnel) { "через туннель: $($s.ProxyText)" } elseif ($s.Proxy) { $s.ProxyText } else { 'нет: браузер подключается напрямую (или через VPN машины)' }
    $row = @{ Border = (New-Object System.Windows.Controls.Border); Field = @{ L = 'Прокси'; K = 'proxy'; H = '' }; Hay = "прокси proxy $text"; Group = 'proxy' }
    $row.Border.Padding = '8,4,8,4'
    $sp = New-Object System.Windows.Controls.StackPanel
    [void]$sp.Children.Add((New-Text $text 'TextBrush' 13))
    [void]$sp.Children.Add((New-Text 'Прокси, учётная запись, привязка и проверки — в карточке «Прокси» на вкладке «Обзор»: там же «Проверить прокси» и «Применить к личности» (пояс, гео, WebRTC).' 'DimBrush' 11.5))
    $row.Border.Child = $sp
    $go = New-Button 'Карточка прокси' ([string][char]0xE774) { Open-ProxyCardUi } $null 'BtnGhost'
    Add-SettingsGroup 'proxy' 'Прокси' @($row) @($go)
}

# На вкладку «Обзор», к карточке прокси.
function Open-ProxyCardUi {
    $script:Ui.Tabs.SelectedIndex = $TabIx.Overview
    if ($script:ProxyCardEl) { [void]$script:Window.Dispatcher.BeginInvoke([Action]{ try { $script:ProxyCardEl.BringIntoView() } catch { } }, [System.Windows.Threading.DispatcherPriority]::Loaded) }
}

function Add-SettingsSwitchesGroup {
    # Переключатели по блокам ($SwitchGroups): расширения, сеть, отрисовка, сеанс.
    foreach ($g in $SwitchGroups.Keys) {
        $rows = @()
        foreach ($key in $IdentitySwitches.Keys) {
            $meta = $IdentitySwitches[$key]
            if ($meta.Group -ne $g) { continue }
            $rows += New-SettingsRow @{ S = 'switches'; K = $key; T = 'bool'; L = $meta.Title; H = $meta.Hint; D = $(if ($meta.Default) { 'вкл' } else { 'выкл' }); Switch = $true; Default = [bool]$meta.Default }
        }
        if ($rows.Count) { Add-SettingsGroup "switches-$g" $SwitchGroups[$g] $rows }
    }
}

# Строка поля: подпись и ключ, редактор, подсказка, замечание, «вернуть».
function New-SettingsRow($Field) {
    $st = $script:Set
    $id = "$($Field.S)|$($Field.K)"
    $cur = if ($Field.Top) { @{ Present = $true; Value = $st.Doc[$Field.K] } } else { Get-IdentityDocValue $st.Doc $Field.S $Field.K }
    $row = @{ Id = $id; Field = $Field; Present = $cur.Present; Group = '' }
    $border = New-Object System.Windows.Controls.Border
    $border.CornerRadius = 6
    $border.Padding = '8,5,8,6'
    $border.Margin = '0,1,0,1'
    $border.BorderThickness = '3,0,0,0'
    $border.BorderBrush = [System.Windows.Media.Brushes]::Transparent
    $grid = New-Object System.Windows.Controls.Grid
    foreach ($w in '200', '*', 'Auto') { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$grid.ColumnDefinitions.Add($c) }
    $left = New-Object System.Windows.Controls.StackPanel
    $left.Margin = '0,3,12,0'
    $label = New-Text $Field.L 'TextBrush' $(if ($Field.Generic) { 12 } else { 13 }) -Mono:([bool]$Field.Generic)
    if ($Field.Generic) { $label.ToolTip = $Field.H }
    [void]$left.Children.Add($label)
    if (-not $Field.Generic -and -not $Field.Top -and -not $Field.Switch) {
        $key = New-Text $Field.K 'MutedBrush' 11 -Mono
        $key.TextTrimming = 'CharacterEllipsis'; $key.TextWrapping = 'NoWrap'; $key.ToolTip = "$($Field.S): $($Field.K)"
        [void]$left.Children.Add($key)
    }
    [void]$grid.Children.Add($left)

    $right = New-Object System.Windows.Controls.StackPanel
    [System.Windows.Controls.Grid]::SetColumn($right, 1)
    $editor = New-SettingsEditor $Field $cur $row
    [void]$right.Children.Add($editor)
    # У ключей вне каталога подсказка одна на группу (и во всплывающей у подписи).
    if (-not $Field.Generic -and -not $Field.Top) {
        $hint = New-Text $Field.H 'DimBrush' 11.5
        $hint.Margin = '1,3,0,0'
        [void]$right.Children.Add($hint)
    }
    $issue = New-Text '' 'WarnBrush' 12
    $issue.Margin = '1,3,0,0'
    $issue.Visibility = 'Collapsed'
    [void]$right.Children.Add($issue)
    [void]$grid.Children.Add($right)

    $revert = New-Button '' ([string][char]0xE7A7) { param($i) Undo-SettingsField $i } $id 'BtnGhost'
    $revert.Padding = '7,4'
    $revert.Margin = '8,0,0,0'
    $revert.VerticalAlignment = 'Top'
    $revert.Visibility = 'Hidden'
    [System.Windows.Controls.Grid]::SetColumn($revert, 2)
    [void]$grid.Children.Add($revert)

    $border.Child = $grid
    # Имена для экранного диктора и UI Automation: подпись поля, id «раздел|ключ».
    if ($row.Editor) {
        [System.Windows.Automation.AutomationProperties]::SetName($row.Editor, [string]$Field.L)
        [System.Windows.Automation.AutomationProperties]::SetAutomationId($row.Editor, "set:$id")
    }
    [System.Windows.Automation.AutomationProperties]::SetName($revert, "Вернуть: $($Field.L)")
    [System.Windows.Automation.AutomationProperties]::SetAutomationId($revert, "setundo:$id")
    [System.Windows.Automation.AutomationProperties]::SetAutomationId($issue, "setissue:$id")
    $row.Border = $border; $row.Issue = $issue; $row.Revert = $revert; $row.Label = $label
    $row.Hay = (@($Field.L, $Field.K, $Field.H, (Format-IdentityFieldText $cur.Value)) -join ' ')
    $st.Rows[$id] = $row
    return $row
}

# Редактор под вид поля. Значение — текущее в тексте личности.
function New-SettingsEditor($Field, $Cur, $Row) {
    $id = "$($Field.S)|$($Field.K)"
    $value = $Cur.Value
    switch ($Field.T) {
        'bool' {
            $box = New-Object System.Windows.Controls.CheckBox
            $on = if ($Cur.Present) { [bool]$value } elseif ($Field.Switch) { $Field.Default } elseif ($Field.S -eq 'prefs' -and $PrefDefaults.Contains($Field.K)) { [bool]$PrefDefaults[$Field.K] } else { $Field.D -eq 'вкл' }
            $box.IsChecked = $on
            $box.Margin = '0,4,0,0'
            $box.Content = New-Text $(if ($Cur.Present -or $Field.Switch) { 'включено' } else { "включено (не задано, по умолчанию: $($Field.D))" }) 'TextBrush' 13
            $box.Tag = $id
            $box.Add_Click({ $i = $this.Tag; $on = [bool]$this.IsChecked; Invoke-Safe { Set-SettingsValue $i $on } })
            $Row.Editor = $box
            return $box
        }
        'view' {
            $sp = New-Object System.Windows.Controls.StackPanel
            $view = Get-IdentityViewText $Field.K $value
            # Сводка слева (длинная обрезается, целиком — во всплывающей), «Показать» справа.
            $line = New-Object System.Windows.Controls.Grid
            foreach ($w in '*', 'Auto') { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$line.ColumnDefinitions.Add($c) }
            $sum = New-Text $(if ($Cur.Present) { $view.Summary } else { 'нет' }) 'TextBrush' 13
            $sum.VerticalAlignment = 'Center'
            $sum.TextWrapping = 'NoWrap'
            $sum.TextTrimming = 'CharacterEllipsis'
            $sum.ToolTip = $sum.Text
            [void]$line.Children.Add($sum)
            if ($Cur.Present -and $view.Text) {
                $btn = New-Button 'Показать' ([string][char]0xE890) { param($r) Switch-SettingsView $r } $Row 'BtnGhost'
                $btn.Margin = '10,0,0,0'
                $btn.Padding = '8,3'
                [System.Windows.Controls.Grid]::SetColumn($btn, 1)
                [void]$line.Children.Add($btn)
                $Row.ViewButton = $btn
                $Row.ViewText = $view.Text
            }
            [void]$sp.Children.Add($line)
            $Row.ViewHost = $sp
            $Row.Editor = $sp
            return $sp
        }
        { $_ -in 'choice', 'uchoice' } {
            $combo = New-Object System.Windows.Controls.ComboBox
            $combo.IsEditable = $true
            $combo.IsTextSearchEnabled = $false
            $combo.Height = 32
            $combo.Width = $(if ($Field.T -eq 'uchoice') { 160 } else { 300 })
            $combo.HorizontalAlignment = 'Left'
            foreach ($c in @($Field.C)) { [void]$combo.Items.Add($c) }
            $combo.Text = Format-IdentityFieldText $value
            $combo.Tag = $id
            $combo.ToolTip = if ($Field.D) { "Пусто — не задано: $($Field.D)" } else { $null }
            $combo.AddHandler([System.Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent,
                [System.Windows.Controls.TextChangedEventHandler]{ param($sender, $e) if (-not $script:SetLoading) { $i = $sender.Tag; $t = $sender.Text; Invoke-Safe { Add-SettingsPending $i $t } } })
            $combo.Add_LostKeyboardFocus({ if (-not $this.IsKeyboardFocusWithin) { Invoke-Safe { Push-SettingsPending } } })
            $Row.Editor = $combo
            return (Add-SettingsUnit $combo $Field)
        }
        default {
            $box = New-Object System.Windows.Controls.TextBox
            $box.Style = $script:Window.FindResource('Field')
            # Отступ поля учитывается дважды (шаблон Field и само поле): 4 — текст на 10 px от края, как подсказка «не задано».
            $box.Padding = '4,3'
            $box.Text = Format-IdentityFieldText $value
            if ($Field.T -eq 'longtext') { $box.TextWrapping = 'Wrap' }
            if ($Field.T -in 'int', 'uint', 'number') { $box.Width = 190; $box.HorizontalAlignment = 'Left'; $box.FontFamily = 'Consolas' }
            $box.Tag = $id
            $box.ToolTip = if ($Field.D) { "Пусто — не задано: $($Field.D)" } else { 'Пусто — убрать ключ из личности' }
            $box.Add_TextChanged({ if (-not $script:SetLoading) { $i = $this.Tag; $t = $this.Text; Invoke-Safe { Add-SettingsPending $i $t } } })
            $box.Add_LostKeyboardFocus({ Invoke-Safe { Push-SettingsPending } })
            $Row.Editor = $box
            # Подсказка «не задано» поверх пустого поля.
            $wrap = New-Object System.Windows.Controls.Grid
            $wrap.HorizontalAlignment = if ($Field.T -in 'int', 'uint', 'number') { 'Left' } else { 'Stretch' }
            [void]$wrap.Children.Add($box)
            if ($Field.D) {
                $ghost = New-Text "не задано — $($Field.D)" 'MutedBrush' 12.5
                $ghost.IsHitTestVisible = $false
                $ghost.Margin = '10,0,0,0'
                $ghost.VerticalAlignment = 'Center'
                $ghost.TextWrapping = 'NoWrap'
                $ghost.TextTrimming = 'CharacterEllipsis'
                if ($box.Width -gt 0) { $ghost.MaxWidth = $box.Width - 16 }
                $ghost.Visibility = if ($box.Text) { 'Collapsed' } else { 'Visible' }
                $box.Add_TextChanged({ $g = $this.Parent.Children[1]; if ($g) { $g.Visibility = if ($this.Text) { 'Collapsed' } else { 'Visible' } } })
                [void]$wrap.Children.Add($ghost)
            }
            return (Add-SettingsUnit $wrap $Field)
        }
    }
}

function Add-SettingsUnit($Element, $Field) {
    if (-not $Field.Unit) { return $Element }
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = 'Horizontal'
    [void]$sp.Children.Add($Element)
    $u = New-Text $Field.Unit 'DimBrush' 12
    $u.Margin = '8,0,0,0'; $u.VerticalAlignment = 'Center'
    [void]$sp.Children.Add($u)
    return $sp
}

# Длинное значение: показать или скрыть список (только чтение).
function Switch-SettingsView($Row) {
    if ($Row.ViewBox) {
        $Row.ViewHost.Children.Remove($Row.ViewBox)
        $Row.ViewBox = $null
        ($Row.ViewButton.Content.Children[1]).Text = 'Показать'
        return
    }
    $box = New-Object System.Windows.Controls.TextBox
    $box.Style = $script:Window.FindResource('Code')
    $box.Text = $Row.ViewText
    $box.MaxHeight = 260
    $box.Margin = '0,6,0,0'
    [void]$Row.ViewHost.Children.Add($box)
    $Row.ViewBox = $box
    ($Row.ViewButton.Content.Children[1]).Text = 'Скрыть'
}

# Ввод в текстовом поле: проверить сразу, внести в текст личности через 0,4 с.
function Add-SettingsPending([string]$Id, [string]$Text) {
    $st = $script:Set
    if (-not $st -or -not $st.Rows.Contains($Id)) { return }
    $row = $st.Rows[$Id]
    $parsed = ConvertFrom-IdentityFieldText $row.Field $Text
    if ($parsed['Error']) {
        $st.InputErrors[$Id] = $parsed['Error']
        $script:SetPending.Remove($Id)
        Update-SettingsRowIssue $row
        Update-SettingsInfo
        return
    }
    if ($st.InputErrors.ContainsKey($Id)) { $st.InputErrors.Remove($Id); Update-SettingsRowIssue $row }
    $script:SetPending[$Id] = $parsed
    $script:SetTimer.Stop()
    $script:SetTimer.Start()
}

# Внести отложенный ввод в текст личности.
function Push-SettingsPending {
    $script:SetTimer.Stop()
    if (-not $script:SetPending.Count) { return }
    $changes = @(foreach ($id in @($script:SetPending.Keys)) {
        $p = $script:SetPending[$id]
        $s, $k = $id -split '\|', 2
        @{ S = $s; K = $k; Value = $p['Value']; Remove = [bool]$p['Remove'] }
    })
    $script:SetPending.Clear()
    Invoke-SettingsApply $changes
}

# Флажок и выбор из списка — сразу.
function Set-SettingsValue([string]$Id, $Value) {
    Push-SettingsPending
    $s, $k = $Id -split '\|', 2
    $field = $script:Set.Rows[$Id].Field
    # Переключатель со значением по умолчанию в файл не пишется (как в карточке «Переключатели»).
    $remove = $field.Switch -and ([bool]$Value -eq [bool]$field.Default)
    Invoke-SettingsApply @(@{ S = $s; K = $k; Value = $Value; Remove = $remove })
}

# Правки -> текст личности (тот же, что у вкладки JSON).
function Invoke-SettingsApply($Changes) {
    $st = $script:Set
    if (-not $st -or -not $st.Ok -or $st.Name -cne $script:EditorName) { return }
    $ui = $script:Ui
    # Текст поменяли на вкладке JSON — берём его.
    if ($st.BuiltText -cne $ui.JsonText.Text) {
        $fresh = ConvertFrom-SettingsText $ui.JsonText.Text
        if (-not $fresh) { Set-Status 'Текст на вкладке JSON не разбирается: сначала исправьте его там' 'err'; return }
        $st.Doc = $fresh
    }
    foreach ($c in @($Changes)) { Set-IdentityDocValue $st.Doc $c['S'] $c['K'] $c['Value'] -Remove:([bool]$c['Remove']) }
    $text = ConvertTo-IdentityText $st.Doc
    # Вернули всё как было — текст как в файле, до буквы (и правки нет).
    if ($text -ceq $st.OrigCanon) { $text = $script:EditorOriginal }
    $st.BuiltText = $text
    if ($ui.JsonText.Text -cne $text) { $ui.JsonText.Text = $text }
    Update-SettingsMarks
}

# Вернуть поле как в файле.
function Undo-SettingsField([string]$Id) {
    $st = $script:Set
    $row = $st.Rows[$Id]
    $script:SetPending.Remove($Id)
    $st.InputErrors.Remove($Id)
    $s, $k = $Id -split '\|', 2
    $orig = Get-IdentityDocValue $st.OrigDoc $s $k
    Invoke-SettingsApply @(@{ S = $s; K = $k; Value = $orig.Value; Remove = (-not $orig.Present) })
    Set-SettingsEditorValue $row
    Update-SettingsRowIssue $row
}

# Показать в редакторе строки текущее значение (после «вернуть» и кнопок групп).
function Set-SettingsEditorValue($Row) {
    $s, $k = $Row.Id -split '\|', 2
    $cur = Get-IdentityDocValue $script:Set.Doc $s $k
    $script:SetLoading = $true
    try {
        $ed = $Row.Editor
        if ($ed -is [System.Windows.Controls.CheckBox]) {
            $f = $Row.Field
            $ed.IsChecked = if ($cur.Present) { [bool]$cur.Value } elseif ($f.Switch) { $f.Default } elseif ($f.S -eq 'prefs' -and $PrefDefaults.Contains($f.K)) { [bool]$PrefDefaults[$f.K] } else { $f.D -eq 'вкл' }
        } elseif ($ed -is [System.Windows.Controls.ComboBox] -or $ed -is [System.Windows.Controls.TextBox]) {
            $ed.Text = Format-IdentityFieldText $cur.Value
        }
    } finally { $script:SetLoading = $false }
}

# Изменённые поля, замечания связанных полей, строка состояния вкладки.
function Update-SettingsMarks {
    $st = $script:Set
    if (-not $st -or -not $st.Ok) { return }
    $changed = 0
    foreach ($row in $st.Rows.Values) {
        if (-not $row.Id -or $row.Field.Top -or $row.Field.T -eq 'view') { continue }
        $s, $k = $row.Id -split '\|', 2
        $a = Get-IdentityDocValue $st.Doc $s $k
        $b = if ($st.OrigDoc) { Get-IdentityDocValue $st.OrigDoc $s $k } else { $a }
        $diff = ($a.Present -ne $b.Present) -or ($a.Present -and -not (Test-IdentitySameValue $a.Value $b.Value))
        $row.Changed = $diff
        if ($diff) { $changed++ }
        $row.Border.Background = if ($diff) { Get-Brush 'AccentBgBrush' } else { [System.Windows.Media.Brushes]::Transparent }
        $row.Border.BorderBrush = if ($diff) { Get-Brush 'AccentBrush' } else { [System.Windows.Media.Brushes]::Transparent }
        $row.Revert.Visibility = if ($diff) { 'Visible' } else { 'Hidden' }
        if ($diff) {
            $was = if ($b.Present) { Format-IdentityFieldText $b.Value } else { 'не задано' }
            $row.Revert.ToolTip = "Вернуть как в файле: $was"
        }
    }
    $st.Changed = $changed
    # Связанные поля — сразу, без записи файла.
    $st.Relations = @{}
    foreach ($r in @(Test-IdentityFieldRelations $st.Doc)) {
        foreach ($i in $r.Ids) { if (-not $st.Relations.ContainsKey($i)) { $st.Relations[$i] = @() }; $st.Relations[$i] += $r }
    }
    foreach ($row in $st.Rows.Values) { if ($row.Id) { Update-SettingsRowIssue $row } }
    Update-SettingsInfo
}

# Замечание у поля: ошибка ввода, ошибки и замечания проверки, связанные поля.
function Update-SettingsRowIssue($Row) {
    $st = $script:Set
    $lines = @()
    $tone = 'warn'
    if ($st.InputErrors.ContainsKey($Row.Id)) { $lines += "не принято: $($st.InputErrors[$Row.Id])"; $tone = 'err' }
    foreach ($i in @($st.SummaryIssues[$Row.Id])) { if ($i) { $lines += $i.Text; if ($i.Tone -eq 'err') { $tone = 'err' } } }
    if ($st.Relations) { foreach ($r in @($st.Relations[$Row.Id])) { if ($r -and $lines -notcontains $r.Text) { $lines += $r.Text; if ($r.Tone -eq 'err') { $tone = 'err' } } } }
    $Row.Issue.Text = (@($lines | Select-Object -Unique) | ForEach-Object { "• $_" }) -join "`n"
    $Row.Issue.Foreground = Get-Brush (Get-SetBrush $tone)
    $Row.Issue.Visibility = if ($lines.Count) { 'Visible' } else { 'Collapsed' }
    $Row.HasIssue = [bool]$lines.Count
}

function Update-SettingsInfo {
    $st = $script:Set
    $ui = $script:Ui
    $dirty = Test-EditorDirty
    $ui.TabSettings.Header = if ($dirty) { 'Настройки ●' } else { 'Настройки' }
    $ui.BtnSetSave.IsEnabled = $dirty
    $ui.BtnSetRevert.IsEnabled = $dirty
    if (-not $st -or -not $st.Ok) { return }
    $parts = @("identities\$($st.Name).json")
    if ($st.Changed) { $parts += "изменено полей: $($st.Changed)" }
    if ($st.InputErrors.Count) { $parts += "не принято: $($st.InputErrors.Count)" }
    $parts += $(if ($dirty) { 'не сохранено (Ctrl+S)' } else { 'сохранено' })
    $ui.SetInfo.Text = $parts -join ' · '
    $ui.SetInfo.Foreground = Get-Brush $(if ($st.InputErrors.Count) { 'ErrBrush' } elseif ($dirty) { 'WarnBrush' } else { 'DimBrush' })
    # Неверный ввод важнее итога проверки: пока он есть, сохранить нельзя.
    if ($st.CheckHead) {
        if ($st.InputErrors.Count) {
            $st.CheckHead.Text = "Не принято полей: $($st.InputErrors.Count) — исправьте их, иначе не сохранится"
            $st.CheckHead.Foreground = Get-Brush 'ErrBrush'
        } else {
            $st.CheckHead.Text = $st.CheckHeadText
            $st.CheckHead.Foreground = Get-Brush $st.CheckHeadBrush
        }
    }
}

# Итог проверки (Get-ProfileSummary того же текста) — к полям и в общую плашку.
function Update-SettingsFromSummary($Summary) {
    $st = $script:Set
    if (-not $st -or -not $st.Ok) { return }
    $ui = $script:Ui
    $st.SummaryIssues = @{}
    $general = New-Object System.Collections.ArrayList
    $attach = {
        param($text, $tone, $ids)
        foreach ($i in $ids) { if (-not $st.SummaryIssues.ContainsKey($i)) { $st.SummaryIssues[$i] = @() }; $st.SummaryIssues[$i] += @{ Text = $text; Tone = $tone } }
    }
    $findFields = {
        param($msg)
        $ids = @()
        foreach ($row in $st.Rows.Values) {
            if (-not $row.Id -or $row.Field.Top) { continue }
            $k = $row.Field.K
            $pattern = if ($row.Field.S -eq 'switches') { "switches\.$([regex]::Escape($k))\b" } else { "(?<![\w.:-])$([regex]::Escape($k))(?![\w:-]|\.\w)" }
            if ($msg -match $pattern) { $ids += $row.Id }
        }
        if ($msg -match '^экран личности') { $ids += 'config|screen.width', 'config|screen.height' }
        if ($msg -match '^пояс личности') { $ids += 'config|timezone' }
        return @($ids | Select-Object -Unique | Where-Object { $st.Rows.Contains($_) })
    }
    foreach ($f in @($Summary.Findings)) {
        $id = if ($f.Key -like 'prefs.*') { 'prefs|' + $f.Key.Substring(6) } else { "config|$($f.Key)" }
        $text = "$($f.Reason) $($f.Suggestion)"
        if ($st.Rows.Contains($id)) { & $attach $text 'warn' @($id) } else { [void]$general.Add(@{ Text = "$($f.Key): $text"; Tone = 'warn' }) }
    }
    foreach ($e in @($Summary.Errors)) {
        $ids = & $findFields $e
        if ($ids.Count) { & $attach $e 'err' $ids } else { [void]$general.Add(@{ Text = $e; Tone = 'err' }) }
    }
    foreach ($w in @($Summary.Warnings | Select-Object -Skip @($Summary.Findings).Count)) {
        $ids = & $findFields $w
        if ($ids.Count) { & $attach $w 'warn' $ids } else { [void]$general.Add(@{ Text = $w; Tone = 'warn' }) }
    }
    foreach ($m in @($Summary.MissingFields)) {
        foreach ($k in @($m -split ' / ')) {
            foreach ($id in "config|$k", "prefs|$k") { if ($st.Rows.Contains($id)) { & $attach 'не заполнено: без этого поля личность неполная (полнота)' 'warn' @($id); break } }
        }
    }
    foreach ($row in $st.Rows.Values) { if ($row.Id) { Update-SettingsRowIssue $row } }
    # Общая плашка: итог и то, что к полю не привязалось.
    $panel = $ui.SetCheckPanel
    $panel.Children.Clear()
    $tone = if ($Summary.Errors.Count) { 'err' } elseif ($Summary.StrictOk) { 'ok' } else { 'warn' }
    $ui.SetCheck.Background = Get-Brush $ToneStyles[$tone][0]
    $withIssues = @($st.Rows.Values | Where-Object { $_.HasIssue }).Count
    $head = if ($Summary.Errors.Count) { "Ошибок: $($Summary.Errors.Count) — сохранить нельзя. Поля с ошибками отмечены красным." }
            elseif ($Summary.StrictOk) { 'Проверка пройдена: ошибок и замечаний нет, полнота 8/8' }
            else { "Сохранить можно · замечаний: $($Summary.WarnCount) · полнота $($Summary.Groups)/8" + $(if ($withIssues) { " · у полей: $withIssues" }) }
    $st.CheckHead = New-Text $head $ToneStyles[$tone][1] 12.5 -Bold
    $st.CheckHeadText = $head
    $st.CheckHeadBrush = $ToneStyles[$tone][1]
    [void]$panel.Children.Add($st.CheckHead)
    foreach ($g in $general) {
        $t = New-Text ('· ' + $g.Text) (Get-SetBrush $g.Tone) 12
        $t.Margin = '0,3,0,0'
        [void]$panel.Children.Add($t)
    }
    if ($withIssues) {
        $jump = New-Button 'К первому полю с замечанием' ([string][char]0xE70D) { Show-SettingsFirstIssue } $null 'BtnGhost'
        $jump.HorizontalAlignment = 'Left'; $jump.Margin = '-6,4,0,0'; $jump.Padding = '8,3'
        [void]$panel.Children.Add($jump)
    }
    Update-SettingsInfo
}

function Show-SettingsFirstIssue {
    $ui = $script:Ui
    $ui.SetSearch.Text = ''
    foreach ($row in $script:Set.Rows.Values) {
        if ($row.HasIssue) { $row.Border.BringIntoView(); if ($row.Editor -is [System.Windows.UIElement]) { [void]$row.Editor.Focus() }; return }
    }
}

# Поиск по полям; редкие пустые поля видны только при поиске.
function Update-SettingsFilter {
    $st = $script:Set
    if (-not $st -or -not $st.Ok) { return }
    $q = $script:Ui.SetSearch.Text.Trim()
    $script:Ui.SetSearchHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }
    foreach ($g in $st.Groups) {
        $groupHit = $q -and $g.Title.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0
        $visible = 0
        foreach ($row in $g.Rows) {
            $show = $true
            if ($row.Field.Opt -and -not $row.Present -and -not $row.Changed) { $show = [bool]$q }
            if ($q -and -not $groupHit) { $show = $show -and $row.Hay.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
            $row.Border.Visibility = if ($show) { 'Visible' } else { 'Collapsed' }
            if ($show) { $visible++ }
        }
        $g.Card.Visibility = if ($visible) { 'Visible' } else { 'Collapsed' }
    }
}

# Кнопка группы «Язык и регион».
function Invoke-SettingsLanguageFix {
    Push-SettingsPending
    $st = $script:Set
    $fix = @(Get-IdentityLanguageFix $st.Doc)
    if (-not $fix.Count) { Set-Status $(if ((Get-IdentityDocValue $st.Doc 'config' 'locale:all').Present) { 'Языки уже согласованы' } else { 'Сначала задайте «Языки страницы» (locale:all)' }) 'ok'; return }
    Invoke-SettingsApply $fix
    foreach ($c in $fix) { $id = "$($c['S'])|$($c['K'])"; if ($st.Rows.Contains($id)) { Set-SettingsEditorValue $st.Rows[$id] } }
    Update-SettingsFilter
    Set-Status ("Языки согласованы по списку: " + (($fix | ForEach-Object { $_['K'] }) -join ', ') + ' — не сохранено') 'warn'
}

# Кнопка группы «Язык и регион»: английский первым (Get-IdentityEnglishFirstFix).
function Invoke-SettingsEnglishFirst {
    Push-SettingsPending
    $st = $script:Set
    $fix = @(Get-IdentityEnglishFirstFix $st.Doc)
    if (-not $fix.Count) { Set-Status 'Английский уже первый, языки согласованы' 'ok'; return }
    Invoke-SettingsApply $fix
    foreach ($c in $fix) { $id = "$($c['S'])|$($c['K'])"; if ($st.Rows.Contains($id)) { Set-SettingsEditorValue $st.Rows[$id] } }
    Update-SettingsFilter
    $all = [string](Get-IdentityDocValue $st.Doc 'config' 'locale:all').Value
    Set-Status "Английский первым: $all; изменены $(($fix | ForEach-Object { $_['K'] }) -join ', ') — не сохранено" 'warn'
}

# Кнопка группы «Экран и окно».
function Invoke-SettingsScreenFix {
    Push-SettingsPending
    $st = $script:Set
    $display = Get-DisplayScreen
    if (-not $display) { Set-Status 'Монитор не определился' 'err'; return }
    $cfg = if ($st.Doc['config'] -is [System.Collections.IDictionary]) { ConvertTo-DeepHashtable $st.Doc['config'] } else { [ordered]@{} }
    $before = ConvertTo-DeepHashtable $cfg
    Set-ConfigScreen $cfg $display
    $fix = @(foreach ($k in $cfg.Keys) { if (-not $before.Contains($k) -or -not (Test-IdentitySameValue $before[$k] $cfg[$k])) { @{ S = 'config'; K = $k; Value = $cfg[$k]; Remove = $false } } })
    if (-not $fix.Count) { Set-Status "Экран уже как у монитора: $($display.Text)" 'ok'; return }
    Invoke-SettingsApply $fix
    foreach ($c in $fix) { $id = "config|$($c['K'])"; if ($st.Rows.Contains($id)) { Set-SettingsEditorValue $st.Rows[$id] } }
    Update-SettingsFilter
    Set-Status "Экран — как у монитора ($($display.Text)); сайты, где личность уже бывала, увидят другой экран — не сохранено" 'warn'
}

# Сохранить из любой вкладки: сначала внести отложенный ввод; поле с неверным
# вводом не даёт сохранить (иначе молча записалось бы старое значение).
function Save-EditorUi {
    Push-SettingsPending
    $st = $script:Set
    if ($st -and $st.Name -ceq $script:EditorName -and $st.InputErrors.Count) {
        $first = @($st.InputErrors.Keys)[0]
        $row = $st.Rows[$first]
        Set-Status ("Не сохранено: поле «$($row.Field.L)» — $($st.InputErrors[$first])") 'err'
        $script:Ui.Tabs.SelectedIndex = $TabIx.Settings
        try { $row.Border.BringIntoView(); [void]$row.Editor.Focus() } catch { }
        return
    }
    if (Test-EditorDirty) { Save-Editor }
}

# ---- действия ---------------------------------------------------------

# $WarmupSets — наборы прогрева, с -Check — наборы сайтов проверки IP.
function Start-CurrentIdentity([string[]]$WarmupSets, [switch]$Check) {
    $s = $script:Current
    if (-not $s) { return }
    $name = $s.Name
    if ($script:Running[$name]) {
        # Браузер открыт: прогрев и сайты проверки — новыми вкладками в нём.
        if ($WarmupSets -or $Check) { Open-WarmupInRunning $s $WarmupSets -Check:$Check; return }
        Set-Status "'$name' уже запущена" 'warn'; return
    }
    $path = Get-IdentityPath $name
    if (-not (Test-Path -LiteralPath $path)) { Import-Summaries; Set-Status "Файл личности '$name' пропал с диска" 'err'; return }

    $script:WarnLog.Clear()
    $plan = Get-LaunchPlan $path
    if ($plan.Summary.Errors.Count) {
        Set-Status ("'$name' не запущена: " + $plan.Summary.Errors[0]) 'err'
        $script:Ui.Tabs.SelectedIndex = $TabIx.Check
        return
    }
    # Прогрев: адреса выбираются сейчас и ждут запуска (после проверки прокси тоже).
    # Обычный запуск снимает план, оставшийся от неудачного прогрева.
    $script:PendingWarmup.Remove($name)
    if ($WarmupSets -or $Check) {
        $warm = Get-WarmupPlan $plan.Summary $WarmupSets -Check:$Check
        if (-not $warm.Urls.Count) {
            $why = if ($warm.Missing.Count) { $warm.Errors[-1] } elseif ($Check) { 'в наборе проверки нет адресов' } else { 'в наборе прогрева нет адресов' }
            Set-Status "«$name» не запущена: $why" 'err'; return
        }
        # Замечания прогрева — в строку состояния при запуске (проверка прокси очищает WarnLog).
        if (-not $Check -and -not $warm.CountryListed) {
            $warm.Errors += $(if ($warm.Country) { "сайтов страны $($warm.Country) нет в списке прогрева, открыты общие" } else { 'страна личности не определена, открыты общие сайты' })
        }
        $script:PendingWarmup[$name] = $warm
    }
    # Прокси через учётную запись: сначала IP этого подключения (метка сеанса, ASN, привязка,
    # журнал) — в фоне, это секунды на попытку; запуск — по готовности.
    if ($plan.Summary.ProxyRef) {
        if (Test-TaskRunning "proxy:$name") { Set-Status "Для «$name» уже идёт проверка прокси" 'warn'; return }
        $script:ProxyResults.Remove($name)
        if (Start-BackgroundTask "proxy:$name" 'proxy-check' @{ name = $name } 'Complete-ProxyLaunch' $name) {
            Set-Status "«$name»: подбор IP через учётную запись $($plan.Summary.ProxyRef.Account)…"
            if ($script:Current -and $script:Current.Name -eq $name) { Show-Overview $script:Current }
        }
        return
    }
    Start-PlannedIdentity $plan
}

# Прогрев или сайты проверки на уже открытом браузере личности: адреса передаются
# ему вкладками (marks.ps1, Open-IdentityUrlsInBrowser), прогрев записывается в журнал.
function Open-WarmupInRunning($Summary, [string[]]$WarmupSets, [switch]$Check) {
    $name = $Summary.Name
    $warm = Get-WarmupPlan $Summary $WarmupSets -Check:$Check
    if (-not $warm.Urls.Count) {
        $why = if ($warm.Missing.Count) { $warm.Errors[-1] } elseif ($Check) { 'в наборе проверки нет адресов' } else { 'в наборе прогрева нет адресов' }
        Set-Status "«$name»: $why" 'err'; return
    }
    $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try { Open-IdentityUrlsInBrowser $Summary $warm.Urls }
    catch { Set-Status "«$name»: адреса не открыты: $($_.Exception.Message)" 'err'; return }
    finally { $script:Window.ClearValue([System.Windows.FrameworkElement]::CursorProperty) }
    if ($Check) { Set-Status "«$name»: сайты проверки открыты в запущенном браузере: $($warm.Titles -join ', '), вкладок $($warm.Urls.Count)" 'ok'; return }
    $notes = @()
    try { Add-WarmupLogEntry $Summary $warm } catch { $notes += "журнал прогрева не записан: $($_.Exception.Message)" }
    if (-not $warm.CountryListed) { $notes += $(if ($warm.Country) { "сайтов страны $($warm.Country) нет в списке прогрева, открыты общие" } else { 'страна личности не определена, открыты общие сайты' }) }
    Set-Status ("«$name»: прогрев в запущенном браузере: $($warm.Titles -join ', '), вкладок $($warm.Urls.Count)" + $(if ($notes.Count) { ' · ' + ($notes -join '; ') })) $(if ($notes.Count) { 'warn' } else { 'ok' })
    if ($script:Current -and $script:Current.Name -eq $name) { Show-Overview $script:Current }
}

# Запуск по готовому плану (после проверки прокси — тоже сюда).
function Start-PlannedIdentity($Plan) {
    $name = $Plan.Name
    $warm = $script:PendingWarmup[$name]
    $script:PendingWarmup.Remove($name)
    $urls = if ($warm) { @($warm.Urls) } else { @() }
    if ($warm) { foreach ($e in $warm.Errors) { [void]$script:WarnLog.Add($e) } }
    $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        $launch = Start-IdentityBrowser $Plan $urls
    } catch {
        Set-Status ("'$name' не запущена: " + $_.Exception.Message) 'err'
        [void][System.Windows.MessageBox]::Show($_.Exception.Message, "Camoufox: $name", 'OK', 'Error')
        return
    } finally { $script:Window.ClearValue([System.Windows.FrameworkElement]::CursorProperty) }

    $script:Starting[$name] = $launch.Process
    $message = "Запущена '$name', PID $($launch.Process.Id)"
    $tone = 'ok'
    if ((Test-EditorDirty) -and $script:EditorName -ceq $name) {
        $message += ' · запущена версия с диска, правка в редакторе не сохранена'
        $tone = 'warn'
    }
    if ($Plan.ProxySession) { $message += " · IP $($Plan.ProxySession.Ip), сеанс $($Plan.ProxySession.Label)" }
    if ($warm -and $warm.Check) {
        $message += " · сайты проверки: $($warm.Titles -join ', '), вкладок $($warm.Urls.Count)"
    } elseif ($warm) {
        try { Add-WarmupLogEntry $Plan.Summary $warm } catch { [void]$script:WarnLog.Add("журнал прогрева не записан: $($_.Exception.Message)") }
        $message += " · прогрев: $($warm.Titles -join ', '), вкладок $($warm.Urls.Count)"
    }
    if ($script:WarnLog.Count) {
        $message += " · предупреждения: " + ($script:WarnLog -join '; ')
        $tone = 'warn'
    }
    Set-Status $message $tone
    [void](Update-Running)
    Update-List $name
}

# ---- диалоги ----------------------------------------------------------

# Тёмный модальный диалог. Первая кнопка — основная (Enter), последняя — отмена (Esc).
# -WithInput -InputText — поле ввода с начальным текстом; -Validate { param($text, $context) } возвращает
# текст ошибки, '' (нельзя, но молча) или $null (можно). Итог: @{ Index; Text }, Index -1 — закрыли.
# Меню выбора прокси под кнопкой $Anchor: туннели (по папкам) и учётные записи;
# выбранное подставляется в поле $Box (tunnel:имя или @учётная_запись).
function Show-ProxyPickMenu($Anchor, $Box) {
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $all = $null
    try { $all = Read-Tunnels } catch { }
    $users = @{}
    try { $users = Get-TunnelUsersMap } catch { }
    $pick = { param($a) $a.Box.Text = $a.Text; [void]$a.Box.Focus(); $a.Box.CaretIndex = $a.Box.Text.Length }
    $newItem = {
        param($t)
        $n = @($users[$t.Name] | Where-Object { $_ }).Count
        $label = "tunnel:$($t.Name)" + $(if ($t.Title) { " · $($t.Title)" } else { '' }) + $(if ($t.Port) { " · :$($t.Port)" } else { '' }) + $(if ($n) { " · личностей: $n" } else { '' })
        $it = New-MenuItem $label 0xE71B $pick -Enabled (-not $t.Errors.Count) -Argument @{ Box = $Box; Text = "tunnel:$($t.Name)" }
        if ($t.Errors.Count) { $it.ToolTip = $t.Errors -join '; ' }
        elseif ($n) { $it.ToolTip = "Уже на этом туннеле: $(Format-IdentityNameList $users[$t.Name]). У личностей одного туннеля один IP выхода" }
        return $it
    }
    if ($all -and $all.Tunnels.Count) {
        $folders = Get-TunnelFolders $all
        foreach ($f in $folders.Keys) {
            if (-not $f) { continue }
            $sub = New-MenuItem "$f ($($folders[$f].Count))" 0xE8B7 {}
            foreach ($t in $folders[$f]) { [void]$sub.Items.Add((& $newItem $t)) }
            [void]$menu.Items.Add($sub)
        }
        if ($folders.Contains('')) { foreach ($t in $folders['']) { [void]$menu.Items.Add((& $newItem $t)) } }
    } else {
        [void]$menu.Items.Add((New-MenuItem 'Туннелей нет: раздел «Прокси» → «Туннели»' 0xE71B {} -Enabled $false))
    }
    $accounts = @()
    try { $accounts = @((Read-ProxyAccounts).Accounts.Keys) } catch { }
    if ($accounts.Count) {
        [void]$menu.Items.Add((New-MenuSeparator))
        foreach ($a in $accounts) { [void]$menu.Items.Add((New-MenuItem "@$a (учётная запись, допишите фильтр)" 0xE77B $pick -Argument @{ Box = $Box; Text = "@$a " })) }
    }
    $menu.PlacementTarget = $Anchor
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

function Show-Dialog {
    param(
        [string]$Title, [string]$Message, [string[]]$Buttons = @('OK', 'Отмена'),
        [string]$InputText, [switch]$WithInput, [scriptblock]$Validate, $Context, [switch]$Danger,
        [switch]$ProxyPicker
    )
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" SizeToContent="Height" Width="480"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border x:Name="DFrame" Background="#1E2126" BorderBrush="#3A404A" BorderThickness="1" CornerRadius="10" Padding="22,18,22,18" Margin="14">
    <Border.Effect><DropShadowEffect BlurRadius="20" ShadowDepth="0" Opacity="0.55"/></Border.Effect>
    <StackPanel>
      <TextBlock x:Name="DTitle" FontSize="16" FontWeight="SemiBold" Foreground="#E7E9EC" TextWrapping="Wrap"/>
      <TextBlock x:Name="DMessage" Margin="0,10,0,0" TextWrapping="Wrap" Foreground="#B4BCC6" LineHeight="19"/>
      <TextBox x:Name="DInput" Margin="0,14,0,0" Visibility="Collapsed"/>
      <ContentControl x:Name="DExtra" Margin="0,6,0,0"/>
      <TextBlock x:Name="DError" Foreground="#FF6F6F" FontSize="12" Margin="2,6,0,0" TextWrapping="Wrap"/>
      <StackPanel x:Name="DButtons" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $dialog = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $script:Dlg = @{
        Window = $dialog; Choice = -1; Validate = $Validate; Context = $Context
        Input = $dialog.FindName('DInput'); Error = $dialog.FindName('DError'); Primary = $null
    }
    $dialog.FindName('DTitle').Text = $Title
    $messageBox = $dialog.FindName('DMessage')
    $messageBox.Text = $Message
    if (-not $Message) { $messageBox.Visibility = 'Collapsed' }
    $dialog.FindName('DFrame').Add_MouseLeftButtonDown({ try { $script:Dlg.Window.DragMove() } catch { } })

    $panel = $dialog.FindName('DButtons')
    for ($i = 0; $i -lt $Buttons.Count; $i++) {
        $button = New-Object System.Windows.Controls.Button
        $button.Style = $script:Window.FindResource($(if ($i -eq 0) { 'BtnPrimary' } else { 'Btn' }))
        if ($i -eq 0 -and $Danger) {
            $button.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0xD9, 0x48, 0x4D))
            $button.BorderBrush = $button.Background
        }
        $button.Content = $Buttons[$i]
        $button.Margin = '8,0,0,0'
        $button.MinWidth = 96
        $button.Tag = $i
        if ($i -eq 0) { $button.IsDefault = $true; $script:Dlg.Primary = $button }
        if ($i -eq $Buttons.Count - 1 -and $Buttons.Count -gt 1) { $button.IsCancel = $true }
        $button.Add_Click({
            $index = [int]$this.Tag
            if ($index -eq 0 -and -not $script:Dlg.Primary.IsEnabled) { return }
            $script:Dlg.Choice = $index
            $script:Dlg.Window.Close()
        })
        [void]$panel.Children.Add($button)
    }

    if ($WithInput) {
        $box = $script:Dlg.Input
        $box.Style = $script:Window.FindResource('Field')
        $box.Visibility = 'Visible'
        $box.Text = $InputText
        $box.Add_TextChanged({ Update-DialogValidation })
        $dialog.Add_ContentRendered({ [void]$script:Dlg.Input.Focus(); $script:Dlg.Input.SelectAll() })
        Update-DialogValidation
        if ($ProxyPicker) {
            $pickBtn = New-Button 'Выбрать туннель или учётную запись…' ([string][char]0xE71B) { param($b) Show-ProxyPickMenu $b $script:Dlg.Input } $null 'BtnGhost'
            $pickBtn.Tag.Argument = $pickBtn
            $pickBtn.HorizontalAlignment = 'Left'
            $pickBtn.Margin = '-6,0,0,0'
            $dialog.FindName('DExtra').Content = $pickBtn
        }
    }
    if ($script:Window.IsLoaded) { $dialog.Owner = $script:Window } else { $dialog.WindowStartupLocation = 'CenterScreen' }
    [void]$dialog.ShowDialog()
    $result = [pscustomobject]@{ Index = $script:Dlg.Choice; Text = $script:Dlg.Input.Text }
    $script:Dlg = $null
    return $result
}

function Update-DialogValidation {
    $dlg = $script:Dlg
    if (-not $dlg.Validate) { return }
    $message = & $dlg.Validate $dlg.Input.Text $dlg.Context
    $dlg.Error.Text = [string]$message
    $dlg.Primary.IsEnabled = ($null -eq $message)
}

# ---- меню действий ----------------------------------------------------

# $Argument передаётся в $Action первым параметром (как у New-Button).
function New-MenuItem([string]$Header, [int]$Glyph, [scriptblock]$Action, [string]$Gesture, [switch]$Danger, [bool]$Enabled = $true, $Argument) {
    $item = New-Object System.Windows.Controls.MenuItem
    $item.Style = $script:Window.FindResource('MenuItemDark')
    $item.Header = $Header
    $icon = New-Object System.Windows.Controls.TextBlock
    $icon.Text = [string][char]$Glyph
    $icon.FontFamily = $script:Window.FindResource('IconFont')
    $icon.FontSize = 13
    $item.Icon = $icon
    if ($Gesture) { $item.InputGestureText = $Gesture }
    if ($Danger) { $item.Foreground = Get-Brush 'ErrBrush' }
    $item.IsEnabled = $Enabled
    $item.Tag = @{ Action = $Action; Argument = $Argument }
    # Не $action: имена переменных без учёта регистра, и внутри Invoke-Safe
    # оно совпало бы с его параметром $Action — блок вызывал бы сам себя.
    # Пункт с подменю (Items) щелчком только открывает подменю.
    $item.Add_Click({
        param($sender, $e)
        if ($e.OriginalSource -ne $this -or $this.HasItems) { return }
        $menuTag = $this.Tag
        Invoke-Safe { & $menuTag.Action $menuTag.Argument }
    })
    return $item
}

function New-MenuSeparator {
    $separator = New-Object System.Windows.Controls.Separator
    $separator.Style = $script:Window.FindResource('SeparatorDark')
    return $separator
}

# Имена выбранных в списке личностей (выделение Ctrl/Shift).
function Get-SelectedNames { return @($script:Ui.IdList.SelectedItems | Where-Object { -not $_.IsPlaceholder } | ForEach-Object { $_.Name }) }

# Меню кнопки «Прогрев»: наборы сайтов (presets\warmup-sites.json и свои).
function Show-WarmupMenu($Target) {
    $s = $script:Current
    if (-not $s) { return }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $data = Read-WarmupSites
    $country = Get-IdentityCountry $s
    $listed = $country -and $data.Countries.Contains($country)
    foreach ($key in $data.Sets.Keys) {
        $set = $data.Sets[$key]
        $header = $set.Title
        if ($key -eq 'common' -or @($set.Urls) -contains '{country}') { $header += $(if ($listed) { " ($country)" } else { ' (общие)' }) }
        $item = New-MenuItem $header 0xE774 { param($k) Start-CurrentIdentity @($k) } -Argument $key
        $item.ToolTip = $(if ($set.Hint) { $set.Hint } else { $set.Title })
        [void]$menu.Items.Add($item)
    }
    [void]$menu.Items.Add((New-MenuSeparator))
    $own = New-MenuItem 'Свои сайты прогрева…' 0xE70F { Open-WarmupSitesFile }
    $own.ToolTip = 'presets\my-warmup-sites.json: свои наборы и страны, тот же ключ заменяет готовый'
    [void]$menu.Items.Add($own)
    foreach ($e in $data.Errors) { Set-Status "Сайты прогрева: $e" 'warn' }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

# Свой файл наборов: при первом открытии создаётся с примером.
function Open-WarmupSitesFile {
    if (-not (Test-Path -LiteralPath $WarmupFile)) {
        $sample = @'
{
  "_comment": "Свои наборы прогрева и страны. Тот же ключ заменяет готовый из presets\\warmup-sites.json. pick — сколько адресов выбрать случайно, {country} — сайты страны личности, {google} — домен Google страны. Свои сайты проверки IP — раздел checks того же вида (кнопка «Сайты проверки IP»).",
  "sets": {
    "mine": {
      "title": "Свой набор",
      "hint": "Пример: замените адреса",
      "pick": 3,
      "urls": ["https://www.wikipedia.org/", "https://www.bbc.com/", "https://www.booking.com/", "https://www.imdb.com/"]
    }
  },
  "countries": {}
}
'@
        [IO.File]::WriteAllText($WarmupFile, $sample, (New-Object System.Text.UTF8Encoding($false)))
    }
    Start-Process notepad.exe -ArgumentList ('"' + $WarmupFile + '"')
}

# Кнопка «Сайты проверки IP»: запуск с набором проверки (раздел checks);
# наборов несколько (свои в presets\my-warmup-sites.json) — меню.
function Start-CheckSites($Target) {
    $s = $script:Current
    if (-not $s) { return }
    $data = Read-WarmupSites
    if ($data.Checks.Count -le 1) { Start-CurrentIdentity -Check; return }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    foreach ($key in $data.Checks.Keys) {
        $set = $data.Checks[$key]
        $item = New-MenuItem $set.Title 0xE909 { param($k) Start-CurrentIdentity @($k) -Check } -Argument $key
        $item.ToolTip = $(if ($set.Hint) { $set.Hint } else { @($set.Urls) -join ', ' })
        [void]$menu.Items.Add($item)
    }
    foreach ($e in $data.Errors) { Set-Status "Сайты прогрева: $e" 'warn' }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

# Карточка «Прогрев» в обзоре: журнал профиля и как прогревать.
function New-WarmupCard($s) {
    $rows = @()
    if (-not $s.BrowserDataDir) {
        $rows += 'Журнал прогрева ведётся только для собственного профиля личности.'
        return New-Card 'Прогрев' $rows
    }
    $state = Get-WarmupState $s
    $rows += @{ K = 'Прогрев'; V = $state.Text }
    $country = Get-IdentityCountry $s
    $rows += @{ K = 'Страна сайтов'; V = $(if ($country) { $country } else { 'не определена: общие сайты' }) }
    $rows += New-Text 'Кнопка «Прогрев» запускает личность с набором сайтов во вкладках. Просмотрите и прокрутите страницы, ответьте на запрос cookies, как обычный посетитель. Лучше несколько коротких сеансов за 1–3 дня до регистрации, а не непосредственно перед ней.' 'DimBrush' 12.5
    return New-Card 'Прогрев' $rows
}

# ---- журнал результатов ------------------------------------------------

$ResultsCardMax = 6

# Карточка «Регистрации» в обзоре: напоминания проверить вход и последние записи.
function New-ResultsCard($s) {
    $rows = @()
    $state = Get-IdentityResultsState $s
    if ($state.Error) {
        $rows += New-Text $state.Error 'ErrBrush' 12.5
    } else {
        foreach ($r in $state.Reminders) {
            $t = New-Text (Format-ResultReminder $r) $(if ($r.IsDue) { 'WarnBrush' } else { 'DimBrush' }) 12.5
            $t.Margin = '0,0,0,6'
            $rows += $t
        }
        $recent = @($state.Entries | Select-Object -Last $ResultsCardMax)
        [array]::Reverse($recent)
        foreach ($e in $recent) { $rows += New-ResultRow $e }
        if ($state.Entries.Count -gt $ResultsCardMax) {
            $rows += New-Text "Показаны последние $ResultsCardMax из $($state.Entries.Count). Все записи и сводка по сервисам: camoufox.cmd -Results" 'DimBrush' 12
        }
        if (-not $state.Entries.Count) {
            $rows += New-Text 'Записей нет. После попытки регистрации запишите итог: вместе с ним сохраняются условия (машина, IP, возраст профиля, прогрев, uBlock, видеокарта), и по записям видно, при каких условиях сайт пропускает регистрацию.' 'DimBrush' 12.5
        }
    }
    $add = New-Button 'Записать результат…' ([string][char]0xE710) { param($n) Show-ResultDialog $n } $s.Name
    $add.HorizontalAlignment = 'Left'
    $add.Margin = '0,8,0,0'
    $add.ToolTip = 'Итог регистрации или проверки входа на сайте; условия записываются автоматически'
    $add.IsEnabled = -not $state.Error
    $rows += $add
    return New-Card 'Регистрации' $rows
}

# Строка записи: дата, сервис, итог; заметка; условия. Правый клик — удалить.
function New-ResultRow($Entry) {
    $outcome = $ResultOutcomes[[string]$Entry['outcome']]
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = '0,0,0,7'
    $panel.Background = [System.Windows.Media.Brushes]::Transparent
    $head = New-Object System.Windows.Controls.TextBlock
    $head.TextWrapping = 'Wrap'
    $head.FontSize = 13
    $date = New-Object System.Windows.Documents.Run (([datetime]::ParseExact([string]$Entry['date'], 'yyyy-MM-dd HH:mm', $null)).ToString('dd.MM HH:mm') + '  ')
    $date.Foreground = Get-Brush 'DimBrush'
    $svc = New-Object System.Windows.Documents.Run ([string]$Entry['service'] + ' · ')
    $svc.Foreground = Get-Brush 'TextBrush'
    $res = New-Object System.Windows.Documents.Run ($(if ($outcome) { $outcome.Title } else { [string]$Entry['outcome'] }))
    $res.Foreground = Get-Brush $(if ($outcome) { $ToneStyles[$outcome.Tone][1] } else { 'DimBrush' })
    $head.Inlines.Add($date); $head.Inlines.Add($svc); $head.Inlines.Add($res)
    [void]$panel.Children.Add($head)
    if ($Entry['note']) {
        $note = New-Text ([string]$Entry['note']) 'TextBrush' 12.5
        $note.Margin = '0,1,0,0'
        [void]$panel.Children.Add($note)
    }
    $ctxText = Format-ResultContext $Entry['context']
    if ($ctxText) {
        $ctx = New-Text $ctxText 'MutedBrush' 11.5
        $ctx.Margin = '0,1,0,0'
        [void]$panel.Children.Add($ctx)
    }
    $c = $Entry['context']
    if ($c -is [System.Collections.IDictionary]) {
        $tip = @("машина: $($c['machine'])$(if ($c['vm']) { ' (VM)' })", "прокси: $($c['proxy'])")
        if ($c['ip']) { $tip += "IP: $($c['ip'])$(if ($c['org']) { " ($($c['org']))" }), проверен $($c['ipChecked'])" }
        if ($c['lastWarmup']) { $tip += "последний прогрев: $($c['lastWarmup'])" }
        if ($c.Contains('realGpu')) { $tip += "настоящая видеокарта: $(if ($c['realGpu']) { 'да' } else { 'нет' })" }
        if ($c.Contains('browserCheck')) { $tip += "проверка браузером: $(if ($c['browserCheck']) { 'пройдена' } else { 'не пройдена' })" }
        $panel.ToolTip = ($tip -join "`n") + "`nПравый клик — удалить запись"
    }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    [void]$menu.Items.Add((New-MenuItem 'Удалить запись' 0xE74D { param($id) Remove-ResultUi $id } -Danger -Argument ([string]$Entry['id'])))
    $panel.ContextMenu = $menu
    return $panel
}

function Remove-ResultUi([string]$Id) {
    $answer = Show-Dialog -Title 'Удалить запись?' -Message 'Запись журнала результатов будет удалена без возможности восстановления.' -Buttons @('Удалить', 'Отмена') -Danger
    if ($answer.Index -ne 0) { return }
    Remove-IdentityResult $Id
    Set-Status 'Запись журнала результатов удалена' 'ok'
    Show-Selected
}

# Диалог записи результата: сервис (список или свой), итог, заметка; ниже — условия,
# которые запишутся вместе с итогом.
function Show-ResultDialog([string]$Name) {
    $s = if ($script:Current -and $script:Current.Name -ceq $Name) { $script:Current } else { Get-ProfileSummary (Get-IdentityPath $Name) }
    $all = Read-Results
    $mine = @(Get-IdentityResults $Name $all)
    $reminders = @(Get-ResultReminders $mine)
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" SizeToContent="Height" Width="520"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border x:Name="RFrame" Background="#1E2126" BorderBrush="#3A404A" BorderThickness="1" CornerRadius="10" Padding="22,18,22,18" Margin="14">
    <Border.Effect><DropShadowEffect BlurRadius="20" ShadowDepth="0" Opacity="0.55"/></Border.Effect>
    <StackPanel>
      <TextBlock x:Name="RTitle" FontSize="16" FontWeight="SemiBold" Foreground="#E7E9EC" TextWrapping="Wrap"/>
      <TextBlock Text="Сервис" Foreground="#9AA3AF" Margin="0,14,0,4"/>
      <ComboBox x:Name="RService" IsEditable="True" IsTextSearchEnabled="True" Height="34"/>
      <TextBlock Text="Итог" Foreground="#9AA3AF" Margin="0,12,0,4"/>
      <ComboBox x:Name="ROutcome" Height="34"/>
      <TextBlock x:Name="RHint" Foreground="#9AA3AF" FontSize="12" Margin="2,5,0,0" TextWrapping="Wrap"/>
      <TextBlock Text="Заметка (необязательно)" Foreground="#9AA3AF" Margin="0,12,0,4"/>
      <TextBox x:Name="RNote"/>
      <TextBlock x:Name="RContext" Foreground="#9AA3AF" FontSize="12" Margin="0,14,0,0" TextWrapping="Wrap"/>
      <TextBlock x:Name="RError" Foreground="#FF6F6F" FontSize="12" Margin="2,6,0,0" TextWrapping="Wrap"/>
      <StackPanel x:Name="RButtons" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $dialog = [System.Windows.Markup.XamlReader]::Parse($xaml)
    foreach ($key in [System.Windows.Controls.Primitives.ScrollBar], [System.Windows.Controls.ComboBox], [System.Windows.Controls.ComboBoxItem], [System.Windows.SystemColors]::ControlBrushKey) {
        $dialog.Resources[$key] = $script:Window.FindResource($key)
    }
    $script:Dlg = @{
        Window = $dialog; Choice = -1; Service = $dialog.FindName('RService'); Outcome = $dialog.FindName('ROutcome')
        Note = $dialog.FindName('RNote'); Hint = $dialog.FindName('RHint'); Error = $dialog.FindName('RError')
    }
    $dialog.FindName('RTitle').Text = "Результат: $Name"
    $dialog.FindName('RFrame').Add_MouseLeftButtonDown({ param($sender, $e) if ($e.OriginalSource -is [System.Windows.Controls.Border]) { try { $script:Dlg.Window.DragMove() } catch { } } })

    # Сервисы: стандартный список и введённые раньше, без повторов.
    $services = New-Object System.Collections.ArrayList
    # Не $name: переменные без учёта регистра, это параметр $Name.
    foreach ($svcName in @($ResultServices) + @($all | ForEach-Object { [string]$_['service'] })) {
        if ($svcName -and -not @($services | Where-Object { $_ -ieq $svcName }).Count) { [void]$services.Add($svcName) }
    }
    $svc = $script:Dlg.Service
    $svc.Style = $script:Window.FindResource([System.Windows.Controls.ComboBox])
    $svc.ItemContainerStyle = $script:Window.FindResource([System.Windows.Controls.ComboBoxItem])
    foreach ($svcName in $services) { [void]$svc.Items.Add($svcName) }
    $svc.Text = if ($reminders.Count) { $reminders[0].Service } elseif ($mine.Count) { [string]$mine[-1]['service'] } else { $ResultServices[0] }

    $out = $script:Dlg.Outcome
    $out.Style = $script:Window.FindResource([System.Windows.Controls.ComboBox])
    $out.ItemContainerStyle = $script:Window.FindResource([System.Windows.Controls.ComboBoxItem])
    $defaultOutcome = if (@($reminders | Where-Object { $_.IsDue }).Count) { 'alive' } else { 'registered' }
    Set-ComboItems $out @($ResultOutcomes.Keys | ForEach-Object { @{ Text = $ResultOutcomes[$_].Title; Tag = $_; Tip = $ResultOutcomes[$_].Hint } }) $defaultOutcome
    $out.Add_SelectionChanged({ $script:Dlg.Hint.Text = $ResultOutcomes[(Get-ComboTag $script:Dlg.Outcome)].Hint })
    $script:Dlg.Hint.Text = $ResultOutcomes[$defaultOutcome].Hint

    $script:Dlg.Note.Style = $script:Window.FindResource('Field')
    $script:Dlg.Note.MaxLength = $ResultNoteMax
    $dialog.FindName('RContext').Text = 'Вместе с итогом записываются условия: ' + (Format-ResultContext (New-ResultContext $s))

    $panel = $dialog.FindName('RButtons')
    $labels = @('Записать', 'Отмена')
    for ($i = 0; $i -lt $labels.Count; $i++) {
        $button = New-Object System.Windows.Controls.Button
        $button.Style = $script:Window.FindResource($(if ($i -eq 0) { 'BtnPrimary' } else { 'Btn' }))
        $button.Content = $labels[$i]
        $button.Margin = '8,0,0,0'
        $button.MinWidth = 96
        $button.Tag = $i
        if ($i -eq 0) { $button.IsDefault = $true } else { $button.IsCancel = $true }
        $button.Add_Click({
            $index = [int]$this.Tag
            if ($index -eq 0) {
                $bad = Test-ResultService $script:Dlg.Service.Text
                if ($bad) { $script:Dlg.Error.Text = $bad; return }
            }
            $script:Dlg.Choice = $index
            $script:Dlg.Window.Close()
        })
        [void]$panel.Children.Add($button)
    }
    $dialog.Add_ContentRendered({ [void]$script:Dlg.Outcome.Focus() })
    $dialog.Owner = $script:Window
    [void]$dialog.ShowDialog()
    $choice = $script:Dlg.Choice
    $values = @{ Service = $script:Dlg.Service.Text; Outcome = (Get-ComboTag $script:Dlg.Outcome); Note = $script:Dlg.Note.Text }
    $script:Dlg = $null
    if ($choice -ne 0) { return }
    $entry = Add-IdentityResult $s $values.Service $values.Outcome $values.Note
    Set-Status ("Результат записан: {0} · {1} — {2}" -f $Name, $entry.service, $ResultOutcomes[$values.Outcome].Title) 'ok'
    Show-Selected
}

# ---- комментарий и теги -------------------------------------------------

# Диалог «Комментарий и теги»: многострочный комментарий, теги через запятую, щелчок по
# тегу из уже заданных дописывает его. Итог — @{ Note; Tags } или $null (отмена).
function Show-NoteDialog([string]$Title, [string]$Note, $Tags) {
    $stack = New-Object System.Windows.Controls.StackPanel
    $label = { param($t) $l = New-Text $t 'DimBrush' 12; $l.Margin = '0,8,0,4'; $l }
    $noteBox = New-Object System.Windows.Controls.TextBox
    $noteBox.Style = $script:Window.FindResource('Field')
    $noteBox.AcceptsReturn = $true
    $noteBox.TextWrapping = 'Wrap'
    $noteBox.Height = 96
    $noteBox.VerticalContentAlignment = 'Top'
    $noteBox.VerticalScrollBarVisibility = 'Auto'
    $noteBox.Text = $Note
    [System.Windows.Automation.AutomationProperties]::SetName($noteBox, 'Комментарий')
    $tagBox = New-Object System.Windows.Controls.TextBox
    $tagBox.Style = $script:Window.FindResource('Field')
    $tagBox.Text = (@($Tags | Where-Object { $_ }) -join ', ')
    [System.Windows.Automation.AutomationProperties]::SetName($tagBox, 'Теги')
    $err = New-Text '' 'ErrBrush' 12
    $err.Margin = '0,6,0,0'
    [void]$stack.Children.Add((& $label 'Комментарий (до 2000 знаков): для чего личность или папка, учётные записи, договорённости'))
    [void]$stack.Children.Add($noteBox)
    [void]$stack.Children.Add((& $label 'Теги через запятую, например: outlook, PH, прогрет. Поиск по списку: #тег'))
    [void]$stack.Children.Add($tagBox)
    $known = @()
    try { $known = @(Get-AllTags) } catch { }
    if ($known.Count) {
        [void]$stack.Children.Add((& $label 'Уже заданные теги (щелчок — добавить):'))
        $wrap = New-Object System.Windows.Controls.WrapPanel
        foreach ($t in ($known | Select-Object -First 40)) {
            $b = New-Button "#$t" '' { param($a) $cur = @(ConvertTo-TagList $a.Box.Text); if (-not @($cur | Where-Object { $_ -ieq $a.Tag }).Count) { $a.Box.Text = (@($cur) + $a.Tag) -join ', ' } } @{ Box = $tagBox; Tag = $t } 'BtnGhost'
            $b.Margin = '0,0,4,4'
            $b.Padding = '6,2,6,2'
            [void]$wrap.Children.Add($b)
        }
        [void]$stack.Children.Add($wrap)
    }
    [void]$stack.Children.Add($err)
    $script:NoteDlg = @{ Note = $noteBox; Tags = $tagBox; Error = $err; Result = $null }
    $noteBox.Add_Loaded({ [void]$script:NoteDlg.Note.Focus(); $script:NoteDlg.Note.CaretIndex = $script:NoteDlg.Note.Text.Length })
    $choice = Show-PanelDialog $Title $stack @('Сохранить', 'Отмена') {
        param($index)
        $d = $script:NoteDlg
        try {
            $d.Result = @{ Note = (ConvertTo-NoteText $d.Note.Text); Tags = @(ConvertTo-TagList $d.Tags.Text) }
            return $false
        } catch { $d.Error.Text = $_.Exception.Message; return $true }
    } 560
    $result = if ($choice -eq 0) { $script:NoteDlg.Result } else { $null }
    $script:NoteDlg = $null
    return $result
}

function Edit-IdentityNoteUi([string]$Name) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $s = Get-ProfileSummary (Get-IdentityPath $Name)
    $r = Show-NoteDialog "Комментарий и теги «$Name»" $s.Note $s.Tags
    if (-not $r) { return }
    $saved = Set-IdentityNote $Name $r.Note $r.Tags
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    Import-Summaries $Name
    Set-Status ("«$Name»: " + $(if ($r.Note -or $r.Tags.Count) { "комментарий и теги сохранены$(if ($r.Tags.Count) { ' · ' + (Format-TagList $r.Tags) })" } else { 'комментарий и теги сняты' })) 'ok'
}

# Теги нескольким личностям сразу: дописываются к их тегам (комментарии не меняются).
function Add-TagsToIdentitiesUi([string[]]$Names) {
    $answer = Show-Dialog -Title "Добавить теги: личностей $($Names.Count)" -WithInput -InputText '' -Buttons @('Добавить', 'Отмена') `
        -Message 'Теги через запятую. Они дописываются к тегам каждой выбранной личности; комментарии и прежние теги не меняются.' `
        -Validate { param($text) try { if (-not @(ConvertTo-TagList $text).Count) { return '' }; return $null } catch { return $_.Exception.Message } }
    if ($answer.Index -ne 0) { return }
    $add = @(ConvertTo-TagList $answer.Text)
    $done = 0; $failed = @()
    foreach ($n in $Names) {
        if ((Test-EditorDirty) -and $script:EditorName -ceq $n) { $failed += "«$n» (несохранённая правка JSON)"; continue }
        try {
            $s = Get-ProfileSummary (Get-IdentityPath $n)
            $saved = Set-IdentityNote $n $s.Note (@($s.Tags) + $add)
            if ($saved.Saved) { $done++ } else { $failed += "«$n»" }
        } catch { $failed += "«$n»: $($_.Exception.Message)" }
    }
    Import-Summaries $(if ($script:Current) { $script:Current.Name })
    Set-Status ("Теги $(Format-TagList $add) добавлены личностям: $done" + $(if ($failed.Count) { "; не записано: $($failed -join ', ')" } else { '' })) $(if ($failed.Count) { 'warn' } else { 'ok' })
}

function Edit-FolderNoteUi([string]$Folder) {
    $m = Get-FolderMeta $Folder
    $r = Show-NoteDialog "Комментарий и теги папки «$Folder»" $m.Note $m.Tags
    if (-not $r) { return }
    try { Set-FolderMeta $Folder $r.Note $r.Tags } catch { Set-Status "Не записано: $($_.Exception.Message)" 'err'; return }
    Update-FolderStateUi
    Update-List
    Set-Status ("Папка «$Folder»: " + $(if ($r.Note -or $r.Tags.Count) { "комментарий и теги сохранены$(if ($r.Tags.Count) { ' · ' + (Format-TagList $r.Tags) })" } else { 'комментарий и теги сняты' })) 'ok'
}

# ---- пароли и 2FA -------------------------------------------------------

# Модальное окно в стиле диалогов: заголовок, содержимое ($Content — элемент WPF),
# кнопки справа (первая — основная, последняя — отмена). $OnClick { param($index) }
# вызывается при нажатии; вернул $true — окно остаётся открытым. Итог — индекс кнопки
# (-1 — закрыли). Состояние — в $script:PanelDlg (обработчики событий не видят
# локальных переменных функции).
function Show-PanelDialog([string]$Title, $Content, [string[]]$Buttons, [scriptblock]$OnClick, [int]$Width = 520, [switch]$Danger) {
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" SizeToContent="Height"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border x:Name="PFrame" Background="#1E2126" BorderBrush="#3A404A" BorderThickness="1" CornerRadius="10" Padding="22,18,22,18" Margin="14">
    <Border.Effect><DropShadowEffect BlurRadius="20" ShadowDepth="0" Opacity="0.55"/></Border.Effect>
    <StackPanel>
      <TextBlock x:Name="PTitle" FontSize="16" FontWeight="SemiBold" Foreground="#E7E9EC" TextWrapping="Wrap"/>
      <ContentControl x:Name="PBody" Margin="0,12,0,0" Focusable="False"/>
      <StackPanel x:Name="PButtons" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $dialog = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $dialog.Width = $Width + 28
    foreach ($key in [System.Windows.Controls.Primitives.ScrollBar], [System.Windows.Controls.ComboBox], [System.Windows.Controls.ComboBoxItem],
                     [System.Windows.Controls.CheckBox], [System.Windows.Controls.ToolTip], [System.Windows.SystemColors]::ControlBrushKey) {
        try { $dialog.Resources[$key] = $script:Window.FindResource($key) } catch { }
    }
    $prev = $script:PanelDlg
    $script:PanelDlg = @{ Window = $dialog; Choice = -1; OnClick = $OnClick; Prev = $prev }
    $dialog.FindName('PTitle').Text = $Title
    $dialog.FindName('PBody').Content = $Content
    $dialog.FindName('PFrame').Add_MouseLeftButtonDown({ param($sender, $e) if ($e.OriginalSource -is [System.Windows.Controls.Border] -or $e.OriginalSource -is [System.Windows.Controls.StackPanel]) { try { $script:PanelDlg.Window.DragMove() } catch { } } })
    $panel = $dialog.FindName('PButtons')
    for ($i = 0; $i -lt $Buttons.Count; $i++) {
        $button = New-Object System.Windows.Controls.Button
        $button.Style = $script:Window.FindResource($(if ($i -eq 0 -and $Buttons.Count -gt 1) { 'BtnPrimary' } else { 'Btn' }))
        if ($i -eq 0 -and $Danger) {
            $button.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0xD9, 0x48, 0x4D))
            $button.BorderBrush = $button.Background
        }
        $button.Content = $Buttons[$i]
        $button.Margin = '8,0,0,0'
        $button.MinWidth = 96
        $button.Tag = $i
        if ($i -eq $Buttons.Count - 1) { $button.IsCancel = $true }
        $button.Add_Click({
            $index = [int]$this.Tag
            $dlg = $script:PanelDlg
            $keep = $false
            if ($dlg.OnClick -and $index -ne ($this.Parent.Children.Count - 1)) {
                try { $keep = [bool](& $dlg.OnClick $index) }
                catch { Write-GuiLog ('ERROR ' + $_.Exception.Message); Set-Status ('Ошибка: ' + $_.Exception.Message) 'err'; $keep = $true }
            }
            if ($keep) { return }
            $dlg.Choice = $index
            $dlg.Window.Close()
        })
        [void]$panel.Children.Add($button)
    }
    if ($script:Window.IsLoaded) { $dialog.Owner = $script:Window } else { $dialog.WindowStartupLocation = 'CenterScreen' }
    [void]$dialog.ShowDialog()
    $choice = $script:PanelDlg.Choice
    $script:PanelDlg = $prev
    return $choice
}

# $Done — сообщение в строке состояния после копирования.
function Copy-ToClipboardUi([string]$Text, [string]$Done) {
    if (-not $Text) { Set-Status 'Копировать нечего: значение пустое' 'warn'; return }
    [System.Windows.Clipboard]::SetText($Text)
    Set-Status $Done 'ok'
}

# ---- вкладка «Пароли и 2FA» ------------------------------------------------

# Состояние вкладки: Name, Dir, Stamp (файлы паролей и 2FA), Running, Rows, Errors, Show,
# Filter, Table, Count, Editable, Totp (записи 2FA личности), Scope, Names.
$script:SecView = $null
$script:SecretsPending = $null
$script:LoginDlg = $null   # диалог «Пароль для сайта»

# Отметка изменений: файл паролей профиля и хранилище 2FA. Изменились — вкладка строится заново.
function Get-SecretsStamp([string]$Dir) {
    $parts = @()
    $f = Get-LoginsStoreFile $Dir
    $parts += if ($f) { "$($f.Name)|$($f.LastWriteTimeUtc.Ticks)|$($f.Length)" } else { '-' }
    $t = Get-Item -LiteralPath $TotpPath -ErrorAction SilentlyContinue
    $parts += if ($t) { [string]$t.LastWriteTimeUtc.Ticks } else { '-' }
    return $parts -join ';'
}

# Состояние из таймера окна (Update-Running, раз в 2 с): лишний раз parent.lock не открывается.
# Запись паролей всё равно проверяет блокировку профиля сама.
function Test-SecretsBrowserOpen($s) {
    return [bool]$script:Running[$s.Name]
}

# Вкладка строится после отрисовки выбора в списке: при быстром переходе по личностям
# расшифровываются пароли только последней выбранной.
function Show-SecretsTab($s, [switch]$Reload) {
    if (-not $s) { return }
    $v = $script:SecView
    $stamp = Get-SecretsStamp $s.BrowserDataDir
    $running = Test-SecretsBrowserOpen $s
    if (-not $Reload -and $v -and $v.Name -ceq $s.Name -and $v.Stamp -eq $stamp -and $v.Running -eq $running -and $script:Ui.SecretsPanel.Children.Count) { return }
    if (-not ($v -and $v.Name -ceq $s.Name)) {
        $panel = $script:Ui.SecretsPanel
        $panel.Children.Clear()
        [void]$panel.Children.Add((New-Text 'Расшифровка паролей…' 'DimBrush' 12.5))
    }
    $script:SecretsPending = $s.Name
    [void]$script:Window.Dispatcher.BeginInvoke([Action]{
        $name = $script:SecretsPending
        $cur = $script:Current
        if (-not $cur -or $cur.Name -cne $name -or $script:Ui.Tabs.SelectedIndex -ne $TabIx.Secrets) { return }
        Invoke-Safe { Build-SecretsTab $cur }
    }, [System.Windows.Threading.DispatcherPriority]::Background)
}

function Build-SecretsTab($s) {
    $panel = $script:Ui.SecretsPanel
    $prev = $script:SecView
    $same = $prev -and $prev.Name -ceq $s.Name
    $dir = $s.BrowserDataDir
    $running = Test-SecretsBrowserOpen $s
    $stamp = Get-SecretsStamp $dir
    $v = @{ Name = $s.Name; Dir = $dir; Stamp = $stamp; Running = $running; Rows = @(); Errors = @(); Editable = $true
            Show = $(if ($same) { $prev.Show } else { $false }); Filter = $(if ($same) { $prev.Filter } else { '' })
            Table = $null; Count = $null; Totp = @(); Scope = "личность «$($s.Name)»"; Names = @($s.Name); Multi = $false }
    $hasStore = [bool]($dir -and (Get-LoginsStoreFile $dir))
    if ($hasStore) {
        $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
        try { $res = Get-IdentityLogins (Get-LoginTargets @($s.Name)); $v.Rows = @($res.Rows); $v.Errors = @($res.Errors) }
        catch { $v.Errors = @($_.Exception.Message) }
        finally { $script:Window.Cursor = $null }
    }
    $totpError = $null
    try { $v.Totp = @(Get-IdentityTotp $s.Name) } catch { $totpError = $_.Exception.Message }
    $script:SecView = $v
    $script:TotpLive.Clear()
    $panel.Children.Clear()

    # ---- пароли
    $rows = @()
    if (-not $dir) {
        $rows += New-Text 'У личности нет собственного профиля браузера: пароли хранятся только в нём.' 'DimBrush' 12.5
        $v.Editable = $false
    } elseif (-not (Test-Path -LiteralPath $dir)) {
        $rows += New-Text 'Профиль браузера ещё не создан: он появится при первом запуске личности. После этого пароли можно добавлять здесь, а браузер сохраняет их сам после входа на сайт.' 'DimBrush' 12.5
        $v.Editable = $false
    } else {
        if ($running) {
            $t = New-Text 'Браузер личности открыт: пароли можно смотреть и копировать. Добавление, правка и удаление — после закрытия браузера: он работает с той же базой паролей.' 'WarnBrush' 12.5
            $t.Margin = '0,0,0,8'
            $rows += $t
        }
        foreach ($e in $v.Errors) { $t = New-Text $e 'ErrBrush' 12.5; $t.Margin = '0,0,0,6'; $rows += $t }
        $bar = New-Object System.Windows.Controls.Grid
        foreach ($w in @('Auto', '*', 'Auto')) { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$bar.ColumnDefinitions.Add($c) }
        $buttons = New-Object System.Windows.Controls.StackPanel
        $buttons.Orientation = 'Horizontal'
        $add = New-Button 'Добавить пароль…' ([string][char]0xE710) { param($n) Show-LoginDialog $n $null } $s.Name 'BtnPrimary'
        $add.IsEnabled = -not $running
        $add.ToolTip = if ($running) { 'Закройте браузер личности: пароли изменяются только при закрытом браузере' } else { 'Сайт, логин и пароль: браузер личности подставит их на странице входа' }
        $add.Margin = '0,0,8,0'
        [void]$buttons.Children.Add($add)
        $exp = New-Button 'Экспорт…' ([string][char]0xEDE1) { Export-PasswordsUi $script:SecView $script:Window } $null 'BtnGhost'
        $exp.IsEnabled = [bool]($v.Rows.Count -or $v.Totp.Count)
        $exp.ToolTip = 'Пароли (и записи 2FA) в Excel, CSV или JSON. Пароли папки или всех личностей — правый клик по заголовку папки в списке'
        $exp.Margin = '0,0,4,0'
        [void]$buttons.Children.Add($exp)
        $refresh = New-Button '' ([string][char]0xE72C) { Show-SecretsTab $script:Current -Reload } $null 'BtnGhost'
        $refresh.ToolTip = 'Перечитать пароли из профиля браузера'
        [void]$buttons.Children.Add($refresh)
        [void]$bar.Children.Add($buttons)
        $right = New-Object System.Windows.Controls.StackPanel
        $right.Orientation = 'Horizontal'
        [System.Windows.Controls.Grid]::SetColumn($right, 2)
        if ($v.Rows.Count -gt 6) {
            $filter = New-Object System.Windows.Controls.TextBox
            $filter.Style = $script:Window.FindResource('Field')
            $filter.Width = 200
            $filter.Text = $v.Filter
            $filter.ToolTip = 'Отбор по сайту или логину'
            $filter.Add_TextChanged({ $script:SecView.Filter = $this.Text; Invoke-Safe { Update-PasswordsTable $script:SecView } })
            [void]$right.Children.Add($filter)
        }
        $showBox = New-Object System.Windows.Controls.CheckBox
        $showBox.Content = New-Text 'Показать пароли' 'TextBrush' 13
        $showBox.VerticalAlignment = 'Center'
        $showBox.Margin = '14,0,0,0'
        $showBox.IsChecked = $v.Show
        $showBox.Add_Click({ $script:SecView.Show = [bool]$this.IsChecked; Invoke-Safe { Update-PasswordsTable $script:SecView } })
        [void]$right.Children.Add($showBox)
        [void]$bar.Children.Add($right)
        $rows += $bar
        $count = New-Text '' 'DimBrush' 12
        $count.Margin = '0,10,0,6'
        $rows += $count
        $table = New-Object System.Windows.Controls.StackPanel
        $rows += $table
        $v.Table = $table; $v.Count = $count
        if ($v.Rows.Count) {
            $note = New-Text ('Щелчок по логину, паролю или коду 2FA копирует его. Изменить или удалить запись — двойной щелчок по строке или кнопка ⋯. ' +
                'Пароли хранятся в профиле браузера личности: браузер подставляет их на странице входа сайта и сам сохраняет новые после входа.') 'MutedBrush' 11.5
            $note.Margin = '0,10,0,0'
            $rows += $note
        }
    }
    [void]$panel.Children.Add((New-Card 'Пароли браузера' $rows))
    if ($v.Table) { Update-PasswordsTable $v }

    # ---- 2FA
    $trows = @()
    if ($totpError) { $trows += New-Text $totpError 'ErrBrush' 12.5 }
    foreach ($e in $v.Totp) { $trows += New-TotpRow $e }
    if (-not $totpError -and -not $v.Totp.Count) {
        $trows += New-Text ('Записей нет. Ключ 2FA сайт показывает при включении двухфакторной защиты через приложение-аутентификатор (QR-код и строка «ввести ключ вручную»). ' +
            'Добавить его можно здесь или из меню ⋯ записи пароля — тогда сайт и логин подставляются сами.') 'DimBrush' 12.5
    }
    $tadd = New-Button 'Добавить 2FA…' ([string][char]0xE710) { param($n) Show-AddTotpDialog $n } $s.Name
    $tadd.HorizontalAlignment = 'Left'
    $tadd.Margin = '0,8,0,0'
    $tadd.IsEnabled = -not $totpError
    $tadd.ToolTip = 'Ключ из настроек 2FA сайта или ссылка otpauth:// из приложения-аутентификатора'
    $trows += $tadd
    $hint = New-Text ('Коды на другом устройстве: «QR для приложения на телефоне» — постоянно (секрет передаётся приложению); «Файл кодов на срок» — коды на 1–168 ч без секрета. Оба пункта — в меню ⋯ записи.') 'MutedBrush' 11.5
    $hint.Margin = '0,10,0,0'
    $trows += $hint
    [void]$panel.Children.Add((New-Card '2FA' $trows))
    if ($script:TotpLive.Count) { Start-TotpTimer }
}

# Запись 2FA для строки пароля: тот же сайт (или его поддомен; название без точки, например
# «GitHub», — часть домена) и тот же логин (или запись без логина).
function Find-LoginTotp($Row, $Entries) {
    $h = ([string]$Row.Host -replace ':\d+$', '').ToLowerInvariant()
    foreach ($e in @($Entries)) {
        $site = ([string]$e['site']).Trim().ToLowerInvariant() -replace '^https?://', '' -replace '/.*$', '' -replace '^www\.', ''
        if (-not $site) { continue }
        $hit = if ($site.Contains('.')) { $h -eq $site -or $h.EndsWith('.' + $site) } else { @($h.Split('.')) -contains ($site -replace '\s', '') }
        if (-not $hit) { continue }
        $acc = [string]$e['account']
        if ($acc -and $acc -ine [string]$Row.Username) { continue }
        return $e
    }
    return $null
}

# Меню записи пароля (вкладка «Пароли и 2FA»).
function Show-LoginMenu([string]$Guid) {
    $v = $script:SecView
    $r = @($v.Rows | Where-Object { $_.Guid -ceq $Guid }) | Select-Object -First 1
    if (-not $r) { return }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $editable = $v.Editable -and -not $v.Running
    $totp = Find-LoginTotp $r $v.Totp
    $items = @(
        (New-MenuItem 'Копировать логин' 0xE8C8 { param($x) Copy-ToClipboardUi $x.Username "Логин ($($x.Host)) скопирован в буфер обмена" } -Enabled:([bool]$r.Username) -Argument $r)
        (New-MenuItem 'Копировать пароль' 0xE8C8 { param($x) Copy-ToClipboardUi $x.Password "Пароль ($($x.Host)) скопирован в буфер обмена" } -Argument $r)
        (New-MenuItem 'Копировать адрес сайта' 0xE71B { param($x) Copy-ToClipboardUi $x.Url "Адрес $($x.Url) скопирован в буфер обмена" } -Argument $r)
        (New-MenuSeparator)
        (New-MenuItem 'Изменить…' 0xE70F { param($x) Show-LoginDialog $script:SecView.Name $x } -Enabled:$editable -Argument $r)
    )
    if ($totp) { $items += New-MenuItem 'Копировать код 2FA' 0xE8C8 { param($i) Copy-TotpCodeUi $i } -Argument ([string]$totp['id']) }
    else { $items += New-MenuItem 'Добавить 2FA для этого входа…' 0xE72E { param($x) Show-AddTotpDialog $script:SecView.Name $x.Host $x.Username } -Argument $r }
    $items += New-MenuSeparator
    $items += New-MenuItem 'Удалить…' 0xE74D { param($x) Remove-LoginUi $x } -Danger -Enabled:$editable -Argument $r
    if (-not $editable -and $v.Running) { $items += New-MenuItem 'Изменение — после закрытия браузера' 0xE946 { } -Enabled:$false }
    foreach ($it in $items) { [void]$menu.Items.Add($it) }
    $menu.Placement = 'MousePoint'
    $menu.IsOpen = $true
}

# Диалог «Пароль для сайта»: новая запись ($Row = $null) или правка.
function Show-LoginDialog([string]$Name, $Row) {
    $s = @($script:Summaries | Where-Object { $_.Name -ceq $Name }) | Select-Object -First 1
    if ($s -and (Test-SecretsBrowserOpen $s)) { Set-Status "Браузер личности «$Name» открыт: закройте его, затем измените пароль" 'warn'; return }
    $body = New-Object System.Windows.Controls.StackPanel
    $label = { param($t) $x = New-Text $t 'DimBrush' 13; $x.Margin = '0,10,0,4'; $x }
    $intro = New-Text $(if ($Row) { 'Запись в профиле браузера личности. Пустое поле пароля оставляет прежний пароль.' }
                        else { 'Запись появится в профиле браузера личности: на странице входа сайта браузер предложит этот логин и пароль.' }) 'DimBrush' 12.5
    [void]$body.Children.Add($intro)
    [void]$body.Children.Add((& $label 'Сайт (домен или адрес страницы входа)'))
    $site = New-Object System.Windows.Controls.TextBox
    $site.Style = $script:Window.FindResource('Field')
    if ($Row) { $site.Text = $Row.Url }
    if ($Row -and $Row.HttpRealm) { $site.IsEnabled = $false; $site.ToolTip = "Вход HTTP (область «$($Row.HttpRealm)»): адрес не изменяется" }
    [void]$body.Children.Add($site)
    $siteHint = New-Text 'Пароль подставляется на страницах этого домена: вход в Outlook идёт через login.live.com, в Google — через accounts.google.com.' 'MutedBrush' 11.5
    $siteHint.Margin = '2,4,0,0'
    [void]$body.Children.Add($siteHint)
    [void]$body.Children.Add((& $label 'Логин (адрес почты, имя или телефон)'))
    $user = New-Object System.Windows.Controls.TextBox
    $user.Style = $script:Window.FindResource('Field')
    if ($Row) { $user.Text = $Row.Username }
    [void]$body.Children.Add($user)
    [void]$body.Children.Add((& $label $(if ($Row) { 'Новый пароль' } else { 'Пароль' })))
    $pwGrid = New-Object System.Windows.Controls.Grid
    foreach ($w in @('*', 'Auto')) { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$pwGrid.ColumnDefinitions.Add($c) }
    $pass = New-Object System.Windows.Controls.TextBox
    $pass.Style = $script:Window.FindResource('Field')
    $pass.FontFamily = 'Consolas'
    [void]$pwGrid.Children.Add($pass)
    $gen = New-Button 'Создать' ([string][char]0xE8CB) { $script:LoginDlg.Pass.Text = New-RandomPassword 16; [void]$script:LoginDlg.Pass.Focus() } $null 'BtnGhost'
    $gen.ToolTip = 'Случайный пароль из 16 знаков: буквы, цифры и знаки'
    $gen.Margin = '8,0,0,0'
    [System.Windows.Controls.Grid]::SetColumn($gen, 1)
    [void]$pwGrid.Children.Add($gen)
    [void]$body.Children.Add($pwGrid)
    if ($Row) {
        $old = New-Text "Текущий пароль: $('•' * [Math]::Min(12, [Math]::Max(6, $Row.Password.Length))) (щелчок — показать)" 'MutedBrush' 11.5
        $old.Margin = '2,4,0,0'
        $old.Cursor = [System.Windows.Input.Cursors]::Hand
        $old.Tag = $Row.Password
        $old.Add_MouseLeftButtonUp({ $this.Text = 'Текущий пароль: ' + [string]$this.Tag; $this.FontFamily = 'Consolas' })
        [void]$body.Children.Add($old)
    }
    $err = New-Text '' 'ErrBrush' 12.5
    $err.Margin = '0,10,0,0'
    [void]$body.Children.Add($err)
    $note = New-Text 'Перед изменением копия базы паролей сохраняется в папке профиля (logins.db.launcher-backup).' 'MutedBrush' 11.5
    $note.Margin = '0,6,0,0'
    [void]$body.Children.Add($note)
    $script:LoginDlg = @{ Name = $Name; Row = $Row; Site = $site; User = $user; Pass = $pass; Error = $err; Done = $null }
    $(if ($Row) { $pass } else { $site }).Add_Loaded({ [void]$this.Focus() })
    $title = if ($Row) { "Пароль: $($Row.Host)" } else { "Новый пароль для «$Name»" }
    $choice = Show-PanelDialog $title $body @('Сохранить', 'Отмена') {
        param($i)
        $d = $script:LoginDlg
        $d.Error.Text = ''
        $script:PanelDlg.Window.Cursor = [System.Windows.Input.Cursors]::Wait
        try {
            if ($d.Row) {
                $newSite = if ($d.Site.IsEnabled -and $d.Site.Text.Trim() -cne $d.Row.Url) { $d.Site.Text } else { $null }
                $newUser = if ($d.User.Text -cne $d.Row.Username) { $d.User.Text } else { $null }
                $newPass = if ($d.Pass.Text) { $d.Pass.Text } else { $null }
                if ($null -eq $newSite -and $null -eq $newUser -and $null -eq $newPass) { $d.Done = 'none'; return $false }
                Set-IdentityLogin $d.Name $d.Row.Guid $newSite $newUser $newPass
                $d.Done = 'update'
            } else {
                $d.Guid = Add-IdentityLogin $d.Name $d.Site.Text $d.User.Text $d.Pass.Text
                $d.Done = 'add'
            }
        } catch { $d.Error.Text = $_.Exception.Message; return $true }
        finally { $script:PanelDlg.Window.Cursor = $null }
        return $false
    } 520
    $d = $script:LoginDlg
    $script:LoginDlg = $null
    if ($choice -ne 0 -or -not $d.Done) { return }
    $what = if ($d.Row) { "$($d.Row.Host)$(if ($d.Row.Username) { " · $($d.Row.Username)" })" } else { "$(Get-LoginHost (ConvertTo-LoginOrigin $d.Site.Text))$(if ($d.User.Text) { " · $($d.User.Text)" })" }
    switch ($d.Done) {
        'none'   { Set-Status 'Пароль не изменён: поля совпадают с сохранёнными' }
        'update' { Set-Status "Пароль изменён в профиле личности «$Name»: $what" 'ok' }
        'add'    { Set-Status "Пароль сохранён в профиле личности «$Name»: $what. Браузер подставит его на странице входа" 'ok' }
    }
    Show-SecretsTab $script:Current -Reload
}

function Remove-LoginUi($Row) {
    $name = $script:SecView.Name
    $what = $Row.Host + $(if ($Row.Username) { " · $($Row.Username)" } else { '' })
    $answer = Show-Dialog -Title "Удалить пароль ${what}?" -Buttons @('Удалить', 'Отмена') -Danger `
        -Message "Запись будет удалена из профиля браузера личности «$name». Копия базы паролей до изменения сохраняется в папке профиля (logins.db.launcher-backup)."
    if ($answer.Index -ne 0) { return }
    $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try { Remove-IdentityLogin $name $Row.Guid } finally { $script:Window.Cursor = $null }
    Set-Status "Пароль удалён: $name · $what" 'ok'
    Show-SecretsTab $script:Current -Reload
}

# Окно паролей: личность, выбранные, папка или все. Пароли расшифровываются при
# открытии (отдельным процессом, около секунды), в памяти окна — до закрытия.
function Show-PasswordsWindow([string[]]$Names, [string]$ScopeText) {
    $Names = @($Names | Where-Object { $_ })
    if (-not $Names.Count) { Set-Status 'Личностей для просмотра паролей нет' 'warn'; return }
    Set-Status "Расшифровка паролей ($ScopeText)…"
    $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try { $res = Get-IdentityLogins (Get-LoginTargets $Names) }
    finally { $script:Window.Cursor = $null }
    $multi = $Names.Count -gt 1
    $totp = @()
    try { $all = Read-TotpStore; $totp = @($all | Where-Object { -not $_['deleted'] -and $Names -ccontains [string]$_['identity'] }) } catch { }
    $script:PwView = @{ Rows = @($res.Rows); Names = $Names; Scope = $ScopeText; Multi = $multi; Show = $false; Filter = ''; Table = $null; Count = $null; Editable = $false; Totp = $totp }

    $body = New-Object System.Windows.Controls.StackPanel
    foreach ($e in $res.Errors) { $t = New-Text $e 'ErrBrush' 12.5; $t.Margin = '0,0,0,6'; [void]$body.Children.Add($t) }
    $bar = New-Object System.Windows.Controls.Grid
    foreach ($w in @('*', 'Auto')) { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$bar.ColumnDefinitions.Add($c) }
    $filter = New-Object System.Windows.Controls.TextBox
    $filter.Style = $script:Window.FindResource('Field')
    $filter.ToolTip = 'Отбор по личности, папке, сайту или логину'
    $filter.Add_TextChanged({ $script:PwView.Filter = $this.Text; Invoke-Safe { Update-PasswordsTable $script:PwView } })
    [void]$bar.Children.Add($filter)
    $showBox = New-Object System.Windows.Controls.CheckBox
    $showBox.Content = New-Text 'Показать пароли' 'TextBrush' 13
    $showBox.VerticalAlignment = 'Center'
    $showBox.Margin = '14,0,0,0'
    $showBox.Add_Click({ $script:PwView.Show = [bool]$this.IsChecked; Invoke-Safe { Update-PasswordsTable $script:PwView } })
    [System.Windows.Controls.Grid]::SetColumn($showBox, 1)
    [void]$bar.Children.Add($showBox)
    $hint = New-Text 'Отбор по личности, папке, сайту или логину' 'MutedBrush' 11.5
    $hint.Margin = '2,0,0,4'
    [void]$body.Children.Add($hint)
    [void]$body.Children.Add($bar)
    $count = New-Text '' 'DimBrush' 12
    $count.Margin = '0,8,0,6'
    [void]$body.Children.Add($count)
    $scroll = New-Object System.Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'
    $scroll.MaxHeight = [Math]::Max(240, [System.Windows.SystemParameters]::WorkArea.Height - 330)
    $table = New-Object System.Windows.Controls.StackPanel
    $scroll.Content = $table
    [void]$body.Children.Add($scroll)
    $note = New-Text 'Щелчок по логину, паролю или коду 2FA копирует его. Изменение паролей — на вкладке «Пароли и 2FA» личности. Экспорт — всё, что показано в таблице; в Excel и JSON добавляются записи 2FA этих личностей (лист «2FA»). Файл экспорта содержит пароли открытым текстом.' 'MutedBrush' 11.5
    $note.Margin = '0,10,0,0'
    [void]$body.Children.Add($note)
    $script:PwView.Table = $table
    $script:PwView.Count = $count
    Update-PasswordsTable $script:PwView
    Set-Status ("Пароли ($ScopeText): $($res.Rows.Count)" + $(if ($res.Errors.Count) { ", ошибок: $($res.Errors.Count)" } else { '' })) $(if ($res.Errors.Count) { 'warn' } else { 'ok' })
    $width = if ($multi) { 1020 } else { 900 }
    [void](Show-PanelDialog "Пароли: $ScopeText" $body @('Экспорт…', 'Закрыть') { param($i) Export-PasswordsUi $script:PwView $script:PanelDlg.Window; return $true } $width)
    $script:PwView = $null
    # Коды 2FA закрытого окна больше не обновляются; таблица вкладки — заново.
    foreach ($item in @($script:TotpLive | Where-Object { $_.InTable })) { $script:TotpLive.Remove($item) }
    if ($script:SecView -and $script:SecView.Table) { Update-PasswordsTable $script:SecView }
}

function Get-PasswordsFiltered($v) {
    $f = ([string]$v.Filter).Trim()
    if (-not $f) { return @($v.Rows) }
    return @($v.Rows | Where-Object { $_.Identity -like "*$f*" -or $_.Folder -like "*$f*" -or $_.Host -like "*$f*" -or $_.Url -like "*$f*" -or $_.Username -like "*$f*" })
}

# Таблица паролей окна «Пароли …» ($script:PwView) или вкладки «Пароли и 2FA» ($script:SecView).
# Editable — столбец с кнопкой ⋯ и правка двойным щелчком; код 2FA — в строке, если для
# сайта и логина есть запись 2FA.
function Update-PasswordsTable($v) {
    if (-not $v -or -not $v.Table) { return }
    $rows = @(Get-PasswordsFiltered $v)
    $v.Count.Text = if (-not $v.Rows.Count) { '' } elseif ($rows.Count -eq $v.Rows.Count) { "Записей: $($rows.Count)" } else { "Показано $($rows.Count) из $($v.Rows.Count)" }
    $table = $v.Table
    $table.Children.Clear()
    # Коды 2FA строк таблицы обновляются тем же таймером, что и записи 2FA.
    foreach ($item in @($script:TotpLive | Where-Object { $_.InTable })) { $script:TotpLive.Remove($item) }
    if (-not $v.Rows.Count) {
        $empty = if ($v.Editable) { 'Сохранённых паролей нет. Браузер сохраняет пароль после входа на сайт, если подтвердить сохранение в его запросе; добавить запись можно и здесь — «Добавить пароль…».' }
                 else { 'Сохранённых паролей нет.' }
        [void]$table.Children.Add((New-Text $empty 'DimBrush' 12.5)); return
    }
    $hasTotp = @($v.Totp).Count -gt 0
    # Ширины столбцов; 0 — остаток (логин). Пароль скрыт точками — узкий, пока не показан.
    $widths = @()
    if ($v.Multi) { $widths += 140 }
    $widths += @(160, 0, $(if ($v.Show) { 170 } else { 110 }))
    if ($hasTotp) { $widths += 72 }
    $widths += 100
    if ($v.Editable) { $widths += 34 }
    $newRow = {
        param($cells, [string]$brush)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,1,0,3'
        foreach ($w in $widths) {
            $c = New-Object System.Windows.Controls.ColumnDefinition
            $c.Width = if ($w) { New-Object System.Windows.GridLength $w } else { New-Object System.Windows.GridLength(1, 'Star') }
            [void]$g.ColumnDefinitions.Add($c)
        }
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $cell = $cells[$i]
            if ($cell -is [System.Windows.UIElement]) { $t = $cell }
            else { $t = New-Text ([string]$cell) $brush 12.5; $t.TextWrapping = 'NoWrap'; $t.TextTrimming = 'CharacterEllipsis'; $t.ToolTip = [string]$cell }
            $t.Margin = '0,0,10,0'
            [System.Windows.Controls.Grid]::SetColumn($t, $i)
            [void]$g.Children.Add($t)
        }
        return $g
    }
    $head = @()
    if ($v.Multi) { $head += 'Личность' }
    $head += @('Сайт', 'Логин', 'Пароль')
    if ($hasTotp) { $head += '2FA' }
    $head += 'Изменён'
    if ($v.Editable) { $head += '' }
    [void]$table.Children.Add((& $newRow $head 'MutedBrush'))
    foreach ($r in @($rows | Select-Object -First 1000)) {
        $login = New-Text $(if ($r.Username) { $r.Username } else { '(без логина)' }) $(if ($r.Username) { 'TextBrush' } else { 'MutedBrush' }) 12.5
        $login.TextWrapping = 'NoWrap'; $login.TextTrimming = 'CharacterEllipsis'
        $login.Cursor = [System.Windows.Input.Cursors]::Hand
        $login.Tag = @{ Text = $r.Username; What = "Логин ($($r.Host)) скопирован в буфер обмена" }
        $login.ToolTip = "$($r.Username)`nЩелчок — скопировать логин"
        $login.Add_MouseLeftButtonUp({ $tag = $this.Tag; Invoke-Safe { Copy-ToClipboardUi $tag.Text $tag.What } })
        $pw = New-Text $(if ($v.Show) { $r.Password } else { '•' * [Math]::Min(12, [Math]::Max(6, $r.Password.Length)) }) 'TextBrush' 12.5 -Mono:$v.Show
        $pw.TextWrapping = 'NoWrap'; $pw.TextTrimming = 'CharacterEllipsis'
        $pw.Cursor = [System.Windows.Input.Cursors]::Hand
        $pw.Tag = @{ Text = $r.Password; What = "Пароль ($($r.Host)) скопирован в буфер обмена" }
        $pw.ToolTip = 'Щелчок — скопировать пароль'
        $pw.Add_MouseLeftButtonUp({ $tag = $this.Tag; Invoke-Safe { Copy-ToClipboardUi $tag.Text $tag.What } })
        $site = $r.Host + $(if ($r.HttpRealm) { " ($($r.HttpRealm))" } else { '' })
        $changed = if ($r.Changed) { $r.Changed.ToString('dd.MM.yy HH:mm') } else { '' }
        $cells = @()
        if ($v.Multi) { $cells += $r.Identity }
        $cells += @($site, $login, $pw)
        if ($hasTotp) {
            $te = Find-LoginTotp $r @($v.Totp | Where-Object { [string]$_['identity'] -ceq $r.Identity })
            $code = New-Text '' 'TextBrush' 12.5 -Mono
            if ($te) {
                $code.Cursor = [System.Windows.Input.Cursors]::Hand
                $code.ToolTip = "2FA: $(Format-TotpTitle $te)`nЩелчок — скопировать код"
                $code.Tag = [string]$te['id']
                $code.Add_MouseLeftButtonUp({ $id = $this.Tag; Invoke-Safe { Copy-TotpCodeUi $id } })
                $key = $null
                try { $key = ConvertFrom-Base32 (Get-TotpSecret $te) } catch { $code.Text = 'нет'; $code.ToolTip = $_.Exception.Message }
                if ($key) {
                    $item = @{ Entry = $te; Key = $key; Code = $code; Left = (New-Object System.Windows.Controls.TextBlock); InTable = $true }
                    [void]$script:TotpLive.Add($item)
                    Update-TotpLiveRow $item
                }
            }
            $cells += $code
        }
        $cells += $changed
        if ($v.Editable) {
            $more = New-Button '' ([string][char]0xE712) { param($g) Show-LoginMenu $g } $r.Guid 'BtnGhost'
            $more.Padding = '6,2'
            $more.ToolTip = 'Копировать, изменить, удалить, добавить 2FA'
            $cells += $more
        }
        $g = & $newRow $cells 'TextBrush'
        $g.ToolTip = $r.Url + $(if ($r.Folder) { "`nпапка: $($r.Folder)" } else { '' }) + $(if ($r.LastUsed) { "`nпоследнее использование: $($r.LastUsed.ToString('dd.MM.yyyy HH:mm'))" } else { '' })
        if ($v.Editable) {
            $g.Background = [System.Windows.Media.Brushes]::Transparent
            $g.Tag = $r.Guid
            $g.Add_MouseLeftButtonDown({
                param($sender, $e)
                if ($e.ClickCount -ne 2) { return }
                $e.Handled = $true
                $guid = $this.Tag
                Invoke-Safe {
                    $sv = $script:SecView
                    $row = @($sv.Rows | Where-Object { $_.Guid -ceq $guid }) | Select-Object -First 1
                    if (-not $row) { return }
                    if ($sv.Running) { Set-Status "Браузер личности «$($sv.Name)» открыт: закройте его, затем измените пароль" 'warn'; return }
                    Show-LoginDialog $sv.Name $row
                }
            })
        }
        [void]$table.Children.Add($g)
    }
    if ($rows.Count -gt 1000) { [void]$table.Children.Add((New-Text "Показаны первые 1000 из $($rows.Count): уточните отбор или используйте экспорт." 'DimBrush' 12)) }
    if ($script:TotpLive.Count) { Start-TotpTimer }
}

# Экспорт строк таблицы ($v — $script:PwView или $script:SecView); $Owner — окно для диалога сохранения.
function Export-PasswordsUi($v, $Owner) {
    $rows = @(Get-PasswordsFiltered $v)
    $f = ([string]$v.Filter).Trim()
    $totp = @()
    try {
        $tx = Get-TotpExportRows $v.Names
        $totp = @($tx.Rows | Where-Object { -not $f -or $_.Identity -like "*$f*" -or $_.Folder -like "*$f*" -or $_.Site -like "*$f*" -or $_.Account -like "*$f*" })
        foreach ($e in $tx.Errors) { Set-Status "2FA: $e" 'warn' }
    } catch { Set-Status "2FA: $($_.Exception.Message)" 'warn' }
    if (-not $rows.Count -and -not $totp.Count) { Set-Status 'Экспортировать нечего: в таблице нет паролей' 'warn'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Title = 'Экспорт паролей'
    $dlg.Filter = @($LoginExportFormats.Values) -join '|'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
    $safe = ($v.Scope -replace '[\\/:*?"<>|«»]', '').Trim()
    $dlg.FileName = "Пароли - $safe - $((Get-Date).ToString('yyyy-MM-dd'))"
    $dlg.OverwritePrompt = $true
    if (-not $dlg.ShowDialog($Owner)) { return }
    $path = $dlg.FileName
    $isCsv = [IO.Path]::GetExtension($path) -ieq '.csv'
    $n = Export-IdentityLogins $rows $path $(if ($isCsv) { $null } else { $totp })
    $t = if ($totp.Count -and -not $isCsv) { ", записей 2FA: $($totp.Count)" } else { '' }
    Set-Status "Экспортировано паролей: $n$t → $path. Файл содержит пароли открытым текстом: храните его в надёжном месте или удалите после использования" 'ok'
    Start-Process explorer.exe -ArgumentList ('/select,"' + $path + '"')
}

# ---- 2FA ------------------------------------------------------------------

# Живые коды 2FA: Entry, Key, Code, Left (и InTable — код в строке таблицы паролей).
# Записи 2FA — на вкладке «Пароли и 2FA» (Build-SecretsTab).
$script:TotpLive = New-Object System.Collections.ArrayList
$script:TotpTimer = $null

function New-TotpRow($Entry) {
    $g = New-Object System.Windows.Controls.Grid
    $g.Margin = '0,0,0,8'
    foreach ($w in @('*', 'Auto')) { $c = New-Object System.Windows.Controls.ColumnDefinition; $c.Width = $w; [void]$g.ColumnDefinitions.Add($c) }
    $left = New-Object System.Windows.Controls.StackPanel
    $title = New-Text (Format-TotpTitle $Entry) 'DimBrush' 12.5
    [void]$left.Children.Add($title)
    $line = New-Object System.Windows.Controls.StackPanel
    $line.Orientation = 'Horizontal'
    $code = New-Text '' 'TextBrush' 20 -Bold -Mono
    $code.Cursor = [System.Windows.Input.Cursors]::Hand
    $code.ToolTip = 'Щелчок — скопировать код'
    $code.Tag = [string]$Entry['id']
    $code.Add_MouseLeftButtonUp({ $id = $this.Tag; Invoke-Safe { Copy-TotpCodeUi $id } })
    $sec = New-Text '' 'MutedBrush' 12
    $sec.VerticalAlignment = 'Bottom'
    $sec.Margin = '10,0,0,4'
    [void]$line.Children.Add($code); [void]$line.Children.Add($sec)
    [void]$left.Children.Add($line)
    [void]$g.Children.Add($left)
    $more = New-Button '' ([string][char]0xE712) { param($id) Show-TotpMenu $id } ([string]$Entry['id']) 'BtnGhost'
    $more.VerticalAlignment = 'Center'
    $more.ToolTip = 'QR для телефона, файл кодов на срок, удаление'
    [System.Windows.Controls.Grid]::SetColumn($more, 1)
    [void]$g.Children.Add($more)
    $key = $null; $keyError = $null
    try { $key = ConvertFrom-Base32 (Get-TotpSecret $Entry) } catch { $keyError = $_.Exception.Message }
    if ($keyError) { $code.Text = 'нет кода'; $code.Foreground = Get-Brush 'ErrBrush'; $code.FontSize = 13; $sec.Text = $keyError; $sec.TextWrapping = 'Wrap'; return $g }
    [void]$script:TotpLive.Add(@{ Entry = $Entry; Key = $key; Code = $code; Left = $sec })
    Update-TotpLiveRow $script:TotpLive[$script:TotpLive.Count - 1]
    return $g
}

function Update-TotpLiveRow($Item) {
    $e = $Item.Entry
    $period = [int]$e['period']; if ($period -le 0) { $period = 30 }
    $digits = [int]$e['digits']; if ($digits -le 0) { $digits = 6 }
    $unix = Get-UnixSeconds ([datetime]::UtcNow)
    $code = Get-TotpCode $Item.Key -Digits $digits -Period $period -Algorithm ([string]$e['algorithm']) -Step ([long][Math]::Floor($unix / $period))
    $rest = [int]($period - ($unix % $period))
    $Item.Code.Text = Format-TotpCode $code
    $Item.Left.Text = "ещё $rest с"
    $Item.Left.Foreground = Get-Brush $(if ($rest -le 5) { 'WarnBrush' } else { 'MutedBrush' })
}

function Start-TotpTimer {
    if (-not $script:TotpTimer) {
        $script:TotpTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:TotpTimer.Interval = [TimeSpan]::FromSeconds(1)
        $script:TotpTimer.Add_Tick({
            if (-not $script:TotpLive.Count) { $script:TotpTimer.Stop(); return }
            foreach ($item in @($script:TotpLive)) { try { Update-TotpLiveRow $item } catch { } }
        })
    }
    if (-not $script:TotpTimer.IsEnabled) { $script:TotpTimer.Start() }
}

function Copy-TotpCodeUi([string]$Id) {
    $e = Get-TotpEntry $Id
    $now = Get-TotpNow $e
    if ($now.Error) { Set-Status $now.Error 'err'; return }
    [System.Windows.Clipboard]::SetText($now.Code)
    Set-Status ("Код 2FA {0} скопирован, действует ещё {1} с" -f (Format-TotpTitle $e), $now.Remaining) 'ok'
}

function Show-TotpMenu([string]$Id) {
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $items = @(
        (New-MenuItem 'Копировать код' 0xE8C8 { param($i) Copy-TotpCodeUi $i } -Argument $Id)
        (New-MenuItem 'QR для приложения на телефоне…' 0xED14 { param($i) Show-TotpQrDialog $i } -Argument $Id)
        (New-MenuItem 'Файл кодов на срок…' 0xE8A5 { param($i) New-TotpCodesFileUi $i } -Argument $Id)
        (New-MenuItem 'Копировать ссылку otpauth' 0xE71B { param($i) Copy-ToClipboardUi (Get-TotpUri (Get-TotpEntry $i)) 'Ссылка otpauth скопирована в буфер обмена; она содержит секрет 2FA' } -Argument $Id)
        (New-MenuSeparator)
        (New-MenuItem 'Удалить…' 0xE74D { param($i) Remove-TotpUi $i } -Danger -Argument $Id)
    )
    foreach ($it in $items) { [void]$menu.Items.Add($it) }
    $menu.Placement = 'MousePoint'
    $menu.IsOpen = $true
}

function Remove-TotpUi([string]$Id) {
    $e = Get-TotpEntry $Id
    $answer = Show-Dialog -Title "Удалить 2FA «$(Format-TotpTitle $e)»?" -Buttons @('Удалить', 'Отмена') -Danger `
        -Message 'Секрет будет удалён из лаунчера. Если его нет в приложении-аутентификаторе на телефоне, вход на сайт с 2FA будет возможен только по резервным кодам сайта.'
    if ($answer.Index -ne 0) { return }
    Remove-IdentityTotp $Id
    Set-Status "2FA удалена: $($e['identity']) · $(Format-TotpTitle $e)" 'ok'
    Show-Selected
}

# Диалог «Добавить 2FA»: ключ или ссылка otpauth, сайт, учётная запись; код считается
# сразу, чтобы сверить его с сайтом или приложением до сохранения.
function Show-AddTotpDialog([string]$Name, [string]$PresetSite, [string]$PresetAccount) {
    $body = New-Object System.Windows.Controls.StackPanel
    $label = { param($t) $x = New-Text $t 'DimBrush' 13; $x.Margin = '0,10,0,4'; $x }
    $intro = New-Text ('Ключ показывает сайт при включении 2FA через приложение-аутентификатор: строка под QR-кодом или пункт «ввести ключ вручную». ' +
        'Из приложения на телефоне подойдёт ссылка otpauth://totp/… (экспорт кодов открытым текстом). Чтобы коды были и в лаунчере, и на телефоне, отсканируйте тот же QR телефоном или откройте потом «QR для приложения на телефоне».') 'DimBrush' 12.5
    [void]$body.Children.Add($intro)
    [void]$body.Children.Add((& $label 'Ключ или ссылка otpauth'))
    $secret = New-Object System.Windows.Controls.TextBox
    $secret.Style = $script:Window.FindResource('Field')
    $secret.FontFamily = 'Consolas'
    [void]$body.Children.Add($secret)
    [void]$body.Children.Add((& $label 'Сайт или сервис'))
    $site = New-Object System.Windows.Controls.TextBox
    $site.Style = $script:Window.FindResource('Field')
    $site.MaxLength = $TotpSiteMax
    [void]$body.Children.Add($site)
    [void]$body.Children.Add((& $label 'Учётная запись (логин на сайте, необязательно)'))
    $account = New-Object System.Windows.Controls.TextBox
    $account.Style = $script:Window.FindResource('Field')
    [void]$body.Children.Add($account)
    $preview = New-Text '' 'DimBrush' 12.5
    $preview.Margin = '0,12,0,0'
    [void]$body.Children.Add($preview)
    $script:TotpAdd = @{ Name = $Name; Secret = $secret; Site = $site; Account = $account; Preview = $preview; SiteAuto = $true; AccountAuto = $true; Filling = $false }
    $site.Add_TextChanged({ if (-not $script:TotpAdd.Filling) { $script:TotpAdd.SiteAuto = -not $this.Text } })
    $account.Add_TextChanged({ if (-not $script:TotpAdd.Filling) { $script:TotpAdd.AccountAuto = -not $this.Text } })
    $secret.Add_TextChanged({ Invoke-Safe { Update-AddTotpPreview } })
    # Сайт и логин — из записи пароля (меню ⋯ строки пароля), иначе сайт из сохранённых
    # паролей личности, если сайт один.
    $s = @($script:Summaries | Where-Object { $_.Name -ceq $Name }) | Select-Object -First 1
    if ($PresetSite) {
        $script:TotpAdd.Filling = $true
        $site.Text = $PresetSite -replace ':\d+$', ''
        if ($PresetAccount) { $account.Text = $PresetAccount }
        $script:TotpAdd.Filling = $false
        $script:TotpAdd.SiteAuto = $false
        $script:TotpAdd.AccountAuto = -not $PresetAccount
    } elseif ($s -and $s.BrowserDataDir) {
        $hosts = @((Get-LoginsFileInfo $s.BrowserDataDir).Hosts)
        if ($hosts.Count -eq 1) { $script:TotpAdd.Filling = $true; $site.Text = $hosts[0]; $script:TotpAdd.Filling = $false }
    }
    $secret.Add_Loaded({ [void]$this.Focus() })
    $choice = Show-PanelDialog "2FA для «$Name»" $body @('Добавить', 'Отмена') {
        param($i)
        $a = $script:TotpAdd
        try { $entry = Add-IdentityTotp $a.Name $a.Secret.Text $a.Site.Text $a.Account.Text }
        catch { $a.Preview.Text = $_.Exception.Message; $a.Preview.Foreground = Get-Brush 'ErrBrush'; return $true }
        $a.Entry = $entry
        return $false
    } 560
    $entry = $script:TotpAdd.Entry
    $script:TotpAdd = $null
    if ($choice -ne 0 -or -not $entry) { return }
    Set-Status "2FA добавлена: $Name · $(Format-TotpTitle $entry). Сверьте код на вкладке «Пароли и 2FA» с сайтом или приложением" 'ok'
    Show-Selected
}

function Update-AddTotpPreview {
    $a = $script:TotpAdd
    if (-not $a) { return }
    $text = $a.Secret.Text
    if (-not $text.Trim()) { $a.Preview.Text = ''; return }
    try { $p = ConvertFrom-OtpAuthText $text }
    catch { $a.Preview.Text = $_.Exception.Message; $a.Preview.Foreground = Get-Brush 'ErrBrush'; return }
    $a.Filling = $true
    try {
        if ($a.SiteAuto -and $p.Issuer) { $a.Site.Text = $p.Issuer }
        if ($a.AccountAuto -and $p.Account) { $a.Account.Text = $p.Account }
    } finally { $a.Filling = $false }
    $code = Get-TotpCode (ConvertFrom-Base32 $p.Secret) -Digits $p.Digits -Period $p.Period -Algorithm $p.Algorithm
    $extra = if ($p.Digits -ne 6 -or $p.Period -ne 30 -or $p.Algorithm -ne 'SHA1') { " ($($p.Digits) цифр, $($p.Period) с, $($p.Algorithm))" } else { '' }
    $a.Preview.Text = "Текущий код: $(Format-TotpCode $code)$extra — сверьте с сайтом или приложением"
    $a.Preview.Foreground = Get-Brush 'OkBrush'
}

# QR для приложения-аутентификатора: модули — прямоугольники в DrawingImage, без сглаживания.
function New-QrImage([string]$Text, [double]$Size = 260) {
    $m = New-QrMatrix $Text
    $n = $m.GetLength(0)
    $group = New-Object System.Windows.Media.GeometryGroup
    for ($y = 0; $y -lt $n; $y++) {
        for ($x = 0; $x -lt $n; $x++) {
            if ($m[$y, $x]) { [void]$group.Children.Add((New-Object System.Windows.Media.RectangleGeometry (New-Object System.Windows.Rect($x, $y, 1, 1)))) }
        }
    }
    # Поле в 4 модуля: прозрачная рамка задаёт границы рисунка.
    [void]$group.Children.Add((New-Object System.Windows.Media.RectangleGeometry (New-Object System.Windows.Rect(-4, -4, 0.001, 0.001))))
    [void]$group.Children.Add((New-Object System.Windows.Media.RectangleGeometry (New-Object System.Windows.Rect(($n + 4), ($n + 4), 0.001, 0.001))))
    $drawing = New-Object System.Windows.Media.GeometryDrawing ([System.Windows.Media.Brushes]::Black), $null, $group
    $img = New-Object System.Windows.Controls.Image
    $img.Source = New-Object System.Windows.Media.DrawingImage $drawing
    $img.Width = $Size; $img.Height = $Size
    [System.Windows.Media.RenderOptions]::SetEdgeMode($img, 'Aliased')
    $frame = New-Object System.Windows.Controls.Border
    $frame.Background = [System.Windows.Media.Brushes]::White
    $frame.CornerRadius = 6
    $frame.HorizontalAlignment = 'Center'
    $frame.Child = $img
    return $frame
}

function Show-TotpQrDialog([string]$Id) {
    $e = Get-TotpEntry $Id
    $uri = Get-TotpUri $e
    $body = New-Object System.Windows.Controls.StackPanel
    $t = New-Text 'Отсканируйте в приложении-аутентификаторе на телефоне (Ente Auth, Google Authenticator, Aegis и др.: добавить запись → сканировать QR-код). Коды в приложении и в лаунчере будут одинаковыми.' 'DimBrush' 12.5
    $t.Margin = '0,0,0,12'
    [void]$body.Children.Add($t)
    [void]$body.Children.Add((New-QrImage $uri 280))
    $w = New-Text 'QR содержит секрет 2FA: не показывайте его посторонним, не сохраняйте снимок экрана.' 'WarnBrush' 12
    $w.Margin = '0,12,0,0'
    [void]$body.Children.Add($w)
    $script:TotpQrUri = $uri
    [void](Show-PanelDialog "QR: $($e['identity']) · $(Format-TotpTitle $e)" $body @('Копировать ссылку', 'Закрыть') { param($i) Copy-ToClipboardUi $script:TotpQrUri 'Ссылка otpauth скопирована в буфер обмена; она содержит секрет 2FA'; return $true } 420)
    $script:TotpQrUri = $null
}

# Файл кодов на срок: срок в часах, затем место сохранения.
function New-TotpCodesFileUi([string]$Id) {
    $e = Get-TotpEntry $Id
    $answer = Show-Dialog -Title "Файл кодов: $(Format-TotpTitle $e)" -WithInput -InputText '24' -Buttons @('Далее', 'Отмена') `
        -Message ("Файл HTML с кодами, вычисленными заранее на заданное число часов (1–$TotpCodesMaxHours). Его можно отправить на другое устройство и открыть в любом браузере: " +
            'он показывает текущий код. Секрета 2FA в файле нет, после срока коды кончаются. Пока срок не истёк, файл даёт коды любому, у кого он есть.') `
        -Validate { param($text) $h = 0; if (-not [int]::TryParse($text.Trim(), [ref]$h)) { return '' }; if ($h -lt 1 -or $h -gt $TotpCodesMaxHours) { return "Срок — от 1 до $TotpCodesMaxHours ч" }; return $null }
    if ($answer.Index -ne 0) { return }
    $hours = [int]$answer.Text.Trim()
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Title = 'Файл кодов 2FA'
    $dlg.Filter = 'Страница HTML (*.html)|*.html'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
    $dlg.FileName = ("Коды 2FA - $($e['identity']) - $(Format-TotpTitle $e)" -replace '[\\/:*?"<>|]', '_')
    if (-not $dlg.ShowDialog($script:Window)) { return }
    $until = New-TotpCodesFile $e $hours $dlg.FileName
    Set-Status ("Файл кодов сохранён: {0}, действует до {1:dd.MM.yyyy HH:mm}" -f $dlg.FileName, $until) 'ok'
    Start-Process explorer.exe -ArgumentList ('/select,"' + $dlg.FileName + '"')
}

function Show-ActionsMenu($Target, [switch]$AtMouse) {
    $s = $script:Current
    if (-not $s) { return }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $selected = @(Get-SelectedNames)
    if ($selected.Count -gt 1) {
        # Несколько личностей: только папки.
        $inFolders = @($selected | Where-Object { $script:Folders.Contains($_) }).Count
        $items = @(
            (New-MenuItem "Выбрано личностей: $($selected.Count)" 0xE762 { } -Enabled:$false)
            (New-MenuSeparator)
            (New-MarkSubmenu $selected)
            (New-MenuItem 'Добавить теги выбранным…' 0xE70F { param($n) Add-TagsToIdentitiesUi $n } -Argument $selected)
            (New-MoveToFolderMenu $selected)
            (New-MenuItem 'Убрать из папки' 0xE8B7 { param($n) Set-FolderUi $n '' } -Enabled:([bool]$inFolders) -Argument $selected)
            (New-MenuItem 'Новая папка с ними…' 0xE8F4 { param($n) [void](New-FolderUi $n) } -Argument $selected)
            (New-MenuItem 'Перетащите выделенные на заголовок папки' 0xE7C2 { } -Enabled:$false)
            (New-MenuSeparator)
            (New-MenuItem 'Пароли выбранных…' 0xE8D7 { param($n) Show-PasswordsWindow $n "выбранные личности ($($n.Count))" } -Argument $selected)
        )
        foreach ($item in $items) { [void]$menu.Items.Add($item) }
        $menu.PlacementTarget = $Target
        $menu.Placement = if ($AtMouse) { 'MousePoint' } else { 'Bottom' }
        $menu.IsOpen = $true
        return
    }
    $running = [bool]$script:Running[$s.Name]
    $favorite = $script:Favorites -ccontains $s.Name
    $hasShortcut = @(Get-IdentityShortcuts $s.Name).Count -gt 0
    $dir = $s.BrowserDataDir
    $folder = if ($script:Folders.Contains($s.Name)) { $script:Folders[$s.Name] } else { '' }

    $items = @(
        (New-MenuItem 'Запустить' 0xE768 { Start-CurrentIdentity } 'Enter' -Enabled:(-not $running -and -not $s.Errors.Count))
        (New-MenuSeparator)
        (New-MenuItem $(if ($favorite) { 'Убрать из избранного' } else { 'В избранное' }) $(if ($favorite) { 0xE735 } else { 0xE734 }) { Switch-Favorite $script:Current.Name })
        (New-MarkSubmenu @($s.Name))
        (New-MenuItem 'Комментарий и теги…' 0xE70F { Edit-IdentityNoteUi $script:Current.Name } -Enabled:([bool]$s.Readable))
        (New-MenuItem 'Переименовать…' 0xE8AC { Rename-CurrentIdentity } 'F2')
        (New-MenuItem 'Новая личность на основе этой…' 0xE710 { Open-Generator $script:Current.Name '' '' } 'Ctrl+N' -Enabled:([bool]$s.Readable))
        (New-MenuItem 'Сохранить оборудование как пресет…' 0xE7F4 { Add-PresetFromIdentity $script:Current.Name } -Enabled:([bool]$s.Readable))
        (New-MenuItem $(if ($hasShortcut) { 'Пересоздать ярлык на рабочем столе' } else { 'Ярлык на рабочем столе' }) 0xE71B { New-CurrentShortcut })
    )
    if ($hasShortcut) { $items += New-MenuItem 'Убрать ярлык с рабочего стола' 0xE894 { Remove-CurrentShortcut } }
    $items += @(
        (New-MenuSeparator)
        (New-MoveToFolderMenu @($s.Name))
    )
    if ($folder) {
        $items += @(
            (New-MenuItem "Убрать из папки «$folder»" 0xE8B7 { param($n) Set-FolderUi @($n) '' } -Argument $s.Name)
            (New-MenuItem "Переименовать папку «$folder»…" 0xE8AC { param($f) Rename-FolderUi $f } -Argument $folder)
        )
    }
    $items += New-MenuItem 'Новая папка…' 0xE8F4 { [void](New-FolderUi @()) } 'Ctrl+Shift+N'
    $items += @(
        (New-MenuSeparator)
        (New-MenuItem 'Пароли и 2FA' 0xE8D7 { $script:Ui.Tabs.SelectedIndex = $TabIx.Secrets })
        (New-MenuItem 'Добавить 2FA…' 0xE72E { Show-AddTotpDialog $script:Current.Name })
        (New-MenuItem 'Папка профиля браузера' 0xE8B7 { Start-Process explorer.exe -ArgumentList ('"' + $script:Current.BrowserDataDir + '"') } -Enabled:([bool]($dir -and (Test-Path -LiteralPath $dir))))
        (New-MenuItem 'Показать файл личности' 0xE8A5 { Start-Process explorer.exe -ArgumentList ('/select,"' + (Get-IdentityPath $script:Current.Name) + '"') })
        (New-MenuItem 'Экспорт для переноса…' 0xEDE1 { Show-ExportIdentityDialog $script:Current.Name })
        (New-MenuItem 'Импорт личности из файла…' 0xE8B5 { Show-ImportIdentityDialog })
        $(
            $trashMenu = New-MenuItem 'Удалённые личности' 0xE7A7 { }
            foreach ($ti in @(New-TrashMenuItems)) { [void]$trashMenu.Items.Add($ti) }
            $trashMenu
        )
        (New-MenuSeparator)
        (New-MenuItem 'Удалить…' 0xE74D { Remove-CurrentIdentity } 'Del' -Danger -Enabled:(-not $running))
    )
    foreach ($item in $items) { [void]$menu.Items.Add($item) }
    $menu.PlacementTarget = $Target
    $menu.Placement = if ($AtMouse) { 'MousePoint' } else { 'Bottom' }
    $menu.IsOpen = $true
}

# ---- цветные метки ----------------------------------------------------

$script:MarkBrushes = @{}
function Get-MarkBrush([string]$Key) {
    if (-not $Key -or -not $IdentityMarks.Contains($Key)) { return $null }
    if (-not $script:MarkBrushes.Contains($Key)) {
        $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($IdentityMarks[$Key].Color))
        $b.Freeze()
        # Без обёртки PSObject: привязка WPF (полоса в списке) обёртку как кисть не принимает.
        $script:MarkBrushes[$Key] = $b.PSObject.BaseObject
    }
    return $script:MarkBrushes[$Key]
}

# Пункты выбора цвета: кружок цвета, отмечен текущий; последний — «Без метки».
function New-MarkMenuItems([string[]]$Names) {
    $current = @($Names | ForEach-Object { $n = $_; @($script:Summaries | Where-Object { $_.Name -ceq $n })[0].Mark } | Select-Object -Unique)
    $items = @()
    foreach ($key in $IdentityMarks.Keys) {
        $item = New-MenuItem $IdentityMarks[$key].Title 0xE91F { param($a) Set-MarkUi $a.Names $a.Key } -Argument @{ Names = $Names; Key = $key }
        $dot = New-Object System.Windows.Shapes.Ellipse
        $dot.Width = 12; $dot.Height = 12
        $dot.Fill = Get-MarkBrush $key
        $item.Icon = $dot
        if ($current.Count -eq 1 -and $current[0] -eq $key) { $item.FontWeight = 'SemiBold'; $item.Header = "$($IdentityMarks[$key].Title) ✓" }
        $items += $item
    }
    $items += New-MenuSeparator
    $items += New-MenuItem 'Без метки' 0xE894 { param($a) Set-MarkUi $a.Names '' } -Enabled:([bool]@($current | Where-Object { $_ }).Count) -Argument @{ Names = $Names; Key = '' }
    return $items
}

function New-MarkSubmenu([string[]]$Names) {
    $menu = New-MenuItem 'Цветная метка' 0xE790 { }
    foreach ($i in @(New-MarkMenuItems $Names)) { [void]$menu.Items.Add($i) }
    return $menu
}

# Кнопка-кружок в заголовке карточки: меню цветов для выбранных личностей.
function Show-MarkMenu($Target) {
    $names = @(Get-SelectedNames)
    if (-not $names.Count -and $script:Current) { $names = @($script:Current.Name) }
    if (-not $names.Count) { return }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    foreach ($i in @(New-MarkMenuItems $names)) { [void]$menu.Items.Add($i) }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

function Set-MarkUi([string[]]$Names, [string]$Key) {
    if ((Test-EditorDirty) -and $Names -ccontains $script:EditorName) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $failed = @()
    foreach ($n in $Names) {
        try { $saved = Set-IdentityMark $n $Key; if (-not $saved.Saved) { $failed += "$n ($($saved.Summary.Errors[0]))" } }
        catch { $failed += "$n ($($_.Exception.Message))" }
    }
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { $Names[0] })
    if ($failed.Count) { Set-Status "Метка не записана: $($failed -join '; ')" 'err'; return }
    $who = if ($Names.Count -eq 1) { "«$($Names[0])»" } else { "Личности ($($Names.Count))" }
    $what = if ($Key) { "метка «$($IdentityMarks[$Key].Title)»" } else { 'метка снята' }
    $running = @($Names | Where-Object { $script:Running[$_] }).Count
    Set-Status ("${who}: $what" + $(if ($running) { ' · значок открытого браузера обновится в течение нескольких секунд' } else { '' })) 'ok'
}

# ---- папки ------------------------------------------------------------

# Папка — группа в списке, не подкаталог (identities\.folders). Пустые папки живут,
# пока их не удалят; свёрнутые помнятся между запусками окна. Личности помещаются в
# папку перетаскиванием (и нескольких выделенных), меню «Переместить в папку».

# После записи .folders: перечитать индекс и подпись, чтобы таймер не перечитывал всё.
function Update-FolderStateUi {
    Import-FolderIndexUi
    $script:Signature = Get-IdentitiesSignature
}

function Set-FolderCollapsedUi([string[]]$Names, [bool]$Collapsed) {
    foreach ($n in $Names) { if ($Collapsed) { $script:FolderCollapsed[$n] = $true } else { $script:FolderCollapsed.Remove($n) } }
    try { Set-IdentityFolderCollapsed $Names $Collapsed; $script:Signature = Get-IdentitiesSignature }
    catch { Write-GuiLog ('WARN свёрнутые папки не записаны: ' + $_.Exception.Message) }
}

# Личностей в папке вместе с вложенными.
function Get-FolderCountUi([string]$Folder) {
    return @($script:Summaries | Where-Object { $script:Folders.Contains($_.Name) -and (Test-FolderWithin $script:Folders[$_.Name] $Folder) }).Count
}

# Развернуть папку и все папки над ней (личность в ней должна быть видна).
function Expand-FolderPathUi([string]$Folder) {
    if (-not $Folder) { return }
    $closed = @(@(Get-FolderAncestors $Folder) + $Folder | Where-Object { $script:FolderCollapsed[$_] })
    if ($closed.Count) { Set-FolderCollapsedUi $closed $false }
}

function Set-FolderUi([string[]]$Names, [string]$Folder) {
    $Names = @($Names | Where-Object { $_ })
    if (-not $Names.Count) { return }
    Set-IdentityFolder $Names $Folder
    $folder = Get-IdentityFolder $Names[0]
    Update-FolderStateUi
    Expand-FolderPathUi $folder
    $script:ActiveFolder = $folder
    Update-List $Names[0]
    # Выделение нескольких сохраняем: их удобно тащить дальше.
    if ($Names.Count -gt 1) {
        $script:Updating = $true
        try { foreach ($item in $script:Ui.IdList.Items) { if ($Names -ccontains $item.Name) { [void]$script:Ui.IdList.SelectedItems.Add($item) } } }
        finally { $script:Updating = $false }
    }
    $who = if ($Names.Count -eq 1) { "«$($Names[0])»" } else { "Личностей: $($Names.Count)" }
    Set-Status $(if ($folder) { "$who → папка «$folder»" } else { "$who — без папки" }) 'ok'
}

# Проверка имени новой папки для диалога: $null — годится, '' — молча нельзя, текст — ошибка.
function Test-NewFolderName([string]$Text) {
    try { $n = ConvertTo-FolderName $Text } catch { return $_.Exception.Message }
    if (-not $n) { return '' }
    $same = @(Get-FolderNames | Where-Object { $_ -ieq $n })
    if ($same.Count) { return "Папка «$($same[0])» уже есть." }
    return $null
}

# Новая папка; с -Names — сразу переложить в неё эти личности; $Parent — вложенная в эту папку.
# Итог — имя или $null.
function New-FolderUi([string[]]$Names, [string]$Parent) {
    $Names = @($Names | Where-Object { $_ })
    $what = if ($Names.Count -eq 1) { " В неё будет перемещена «$($Names[0])»." } elseif ($Names.Count) { " В неё будут перемещены выбранные личности: $($Names.Count)." } else { ' Личности помещаются в неё перетаскиванием, через меню «Переместить в папку» или сразу при создании («Новая личность», «Пакет личностей»).' }
    $answer = Show-Dialog -Title $(if ($Parent) { "Новая папка в «$Parent»" } else { 'Новая папка' }) -WithInput -InputText $(if ($Parent) { "$Parent/" } else { '' }) -Buttons @('Создать', 'Отмена') `
        -Message ("Папка — группа в списке личностей, а не каталог на диске: файлы личностей, профили браузера и ярлыки остаются на месте. Вложенная папка — через «/»: Работа/PH.$what") `
        -Validate { param($text) Test-NewFolderName $text }
    if ($answer.Index -ne 0) { return $null }
    $folder = New-IdentityFolder $answer.Text
    $script:ActiveFolder = $folder
    if ($Names.Count) { Set-FolderUi $Names $folder; return $folder }
    Update-FolderStateUi
    Expand-FolderPathUi (Get-FolderParent $folder)
    Update-List
    Set-Status "Папка «$folder» создана — перетащите в неё личности или создайте новую из меню папки (правый клик по заголовку)" 'ok'
    return $folder
}

function Rename-FolderUi([string]$Folder) {
    if (-not $Folder) { return }
    $answer = Show-Dialog -Title "Переименовать папку «$Folder»" -WithInput -InputText $Folder -Buttons @('Переименовать', 'Отмена') `
        -Message 'Путь папки через «/»: изменить его — значит перенести папку вместе с вложенными (например, «Архив/PH»). Если папка с таким именем уже есть, папки объединятся.' -Context $Folder `
        -Validate { param($text, $old) try {
            $n = ConvertTo-FolderName $text
            if (-not $n -or $n -ceq $old) { return '' }
            if ($n.StartsWith($old + '/', [StringComparison]::OrdinalIgnoreCase)) { return 'Папку нельзя перенести в её же вложенную папку.' }
            return $null } catch { return $_.Exception.Message } }
    if ($answer.Index -ne 0) { return }
    $count = Rename-IdentityFolder $Folder $answer.Text
    Update-FolderStateUi
    $new = @($script:FolderList | Where-Object { $_ -ieq (ConvertTo-FolderName $answer.Text) } | Select-Object -First 1)
    if ($script:ActiveFolder -ceq $Folder -and $new.Count) { $script:ActiveFolder = $new[0] }
    Update-List
    Set-Status ("Папка «$Folder» → «$(if ($new.Count) { $new[0] } else { ConvertTo-FolderName $answer.Text })»" + $(if ($count) { ", личностей: $count" } else { '' })) 'ok'
}

function Remove-FolderUi([string]$Folder) {
    if (-not $Folder) { return }
    $count = Get-FolderCountUi $Folder
    $parent = Get-FolderParent $Folder
    $nested = @($script:FolderList | Where-Object { $_.StartsWith($Folder + '/', [StringComparison]::Ordinal) }).Count
    if ($count -or $nested) {
        $answer = Show-Dialog -Title "Удалить папку «$Folder»?" -Buttons @('Удалить папку', 'Отмена') -Danger `
            -Message ($(if ($nested) { "Вложенные папки ($nested) тоже будут удалены. " } else { '' }) +
                      $(if ($count) { "Личности ($count) не удаляются: они перейдут $(if ($parent) { "в папку «$parent»" } else { 'в список без папки' }). " } else { '' }) +
                      'Файлы, профили браузера и ярлыки не трогаются.')
        if ($answer.Index -ne 0) { return }
    }
    $moved = Remove-IdentityFolder $Folder
    if ($script:ActiveFolder -and (Test-FolderWithin $script:ActiveFolder $Folder)) { $script:ActiveFolder = $parent }
    Update-FolderStateUi
    Update-List
    Set-Status ("Папка «$Folder» удалена" + $(if ($moved) { "; личности ($moved) — $(if ($parent) { "в папке «$parent»" } else { 'без папки' })" } else { '' })) 'ok'
}

function Set-AllFoldersCollapsedUi([bool]$Collapsed) {
    $all = @($script:FolderList)
    if (-not $all.Count) { return }
    Set-FolderCollapsedUi $all $Collapsed
    Update-List
}

# Подменю «Переместить в папку»: существующие папки, «Без папки», «Новая папка…».
function New-MoveToFolderMenu([string[]]$Names) {
    $menu = New-MenuItem 'Переместить в папку' 0xE8DE { }
    $current = @($Names | ForEach-Object { if ($script:Folders.Contains($_)) { $script:Folders[$_] } else { '' } } | Select-Object -Unique)
    $one = if ($current.Count -eq 1) { [string]$current[0] } else { $null }
    $move = { param($a) Set-FolderUi $a.Names $a.Folder }
    # Дерево: вложенные — с отступом под родительской.
    foreach ($f in @(Get-FolderTreeOrder $script:FolderList)) {
        $item = New-MenuItem (([string][char]0x2003 * (2 * (Get-FolderDepth $f))) + (Get-FolderLeaf $f)) 0xE8B7 $move -Enabled:($f -cne $one) -Argument @{ Names = $Names; Folder = $f }
        $item.ToolTip = $f
        [void]$menu.Items.Add($item)
    }
    if ($script:FolderList.Count) { [void]$menu.Items.Add((New-MenuSeparator)) }
    [void]$menu.Items.Add((New-MenuItem 'Без папки' 0xE8B7 $move -Enabled:($one -ne '') -Argument @{ Names = $Names; Folder = '' }))
    [void]$menu.Items.Add((New-MenuItem 'Новая папка…' 0xE8F4 { param($n) [void](New-FolderUi $n) } -Argument $Names))
    return $menu
}

# Меню заголовка папки (правый клик) и пустого места списка ($Folder = '').
function Show-FolderMenu([string]$Folder, $Target) {
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    $items = @()
    if ($Folder) {
        $script:ActiveFolder = $Folder
        $count = Get-FolderCountUi $Folder
        $items += New-MenuItem "Папка «$Folder» · $count" 0xE8B7 { } -Enabled:$false
        $items += New-MenuSeparator
        $items += New-MenuItem 'Новая личность в папке…' 0xE710 { param($f) Open-Generator '' '' '' $f } -Argument $Folder
        $items += New-MenuItem 'Пакет личностей в папку…' 0xE8F4 { param($f) Open-ProxyBatch $f } -Argument $Folder
        $items += New-MenuItem 'Пароли папки…' 0xE8D7 { param($f) Show-PasswordsWindow @(Get-ScopeIdentityNames '' $f) "папка «$f»" } -Enabled:([bool]$count) -Argument $Folder
        $items += New-MenuItem 'Новая вложенная папка…' 0xE8F4 { param($f) [void](New-FolderUi @() $f) } -Argument $Folder
        $items += New-MenuItem 'Комментарий и теги папки…' 0xE70F { param($f) Edit-FolderNoteUi $f } -Argument $Folder
        $items += New-MenuItem 'Переименовать или перенести…' 0xE8AC { param($f) Rename-FolderUi $f } -Argument $Folder
        $items += New-MenuItem 'Удалить папку…' 0xE74D { param($f) Remove-FolderUi $f } -Danger -Argument $Folder
        $items += New-MenuSeparator
    }
    $items += New-MenuItem 'Новая папка…' 0xE8F4 { [void](New-FolderUi @()) } 'Ctrl+Shift+N'
    if ($script:FolderList.Count) {
        $items += New-MenuItem 'Свернуть все папки' 0xE70E { Set-AllFoldersCollapsedUi $true }
        $items += New-MenuItem 'Развернуть все папки' 0xE70D { Set-AllFoldersCollapsedUi $false }
    }
    if (-not $Folder) { $items += New-MenuItem 'Новая личность…' 0xE710 { Open-Generator '' '' '' '' } 'Ctrl+N' }
    $items += New-MenuSeparator
    $items += New-MenuItem 'Пароли всех личностей…' 0xE8D7 { Show-PasswordsWindow @(Get-ScopeIdentityNames '' $null) 'все личности' } -Enabled:([bool]$script:Summaries.Count)
    foreach ($item in $items) { [void]$menu.Items.Add($item) }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'MousePoint'
    $menu.IsOpen = $true
}

# ---- перетаскивание личностей в папки ----------------------------------

# Предок элемента нужного типа (визуальное дерево, для текста — логическое).
function Find-UiAncestor($Node, [type]$Type, [string]$Tag) {
    while ($Node) {
        if ($Node -is $Type -and (-not $Tag -or [string]$Node.Tag -eq $Tag)) { return $Node }
        try {
            $parent = if ($Node -is [System.Windows.Media.Visual] -or $Node -is [System.Windows.Media.Media3D.Visual3D]) { [System.Windows.Media.VisualTreeHelper]::GetParent($Node) } else { $null }
            if (-not $parent) { $parent = [System.Windows.LogicalTreeHelper]::GetParent($Node) }
        } catch { $parent = $null }
        $Node = $parent
    }
    return $null
}

# Куда упадут личности: @{ Folder; Header } или $null (не над списком).
function Get-DropTarget($Source) {
    $header = Find-UiAncestor $Source ([System.Windows.Controls.Primitives.ToggleButton]) 'folderHeader'
    if ($header) { return @{ Folder = [string]$header.DataContext.Name; Header = $header } }
    $item = Find-UiAncestor $Source ([System.Windows.Controls.ListBoxItem])
    if ($item -and $item.DataContext) { return @{ Folder = [string]$item.DataContext.Folder; Header = $null } }
    $group = Find-UiAncestor $Source ([System.Windows.Controls.GroupItem])
    if ($group -and $group.DataContext) { return @{ Folder = [string]$group.DataContext.Name; Header = $null } }
    return @{ Folder = ''; Header = $null }
}

function Set-DropHighlight($Header) {
    if ($script:DropHeader -and $script:DropHeader -ne $Header) { $script:DropHeader.ClearValue([System.Windows.Controls.Control]::BackgroundProperty) }
    $script:DropHeader = $Header
    if ($Header) { $Header.Background = Get-Brush 'AccentBgBrush' }
}

function Start-IdentityDrag {
    $item = $script:DragItem
    $script:DragStart = $null
    if (-not $item -or $item.IsPlaceholder) { return }
    $selected = @($script:DragNames)
    if ($selected.Count -lt 2) { $selected = @(Get-SelectedNames) }
    # @() снаружи: if с одним элементом развернул бы массив в строку.
    $names = @(if ($selected -ccontains $item.Name) { $selected } else { $item.Name })
    # Выделение, сброшенное щелчком, возвращаем: видно, что тащатся все.
    if ($names.Count -gt 1) {
        $script:Updating = $true
        try { foreach ($row in $script:Ui.IdList.Items) { if ($names -ccontains $row.Name -and -not $script:Ui.IdList.SelectedItems.Contains($row)) { [void]$script:Ui.IdList.SelectedItems.Add($row) } } }
        finally { $script:Updating = $false }
    }
    $data = New-Object System.Windows.DataObject
    $data.SetData('CamoufoxIdentities', [string[]]$names)
    $data.SetData([System.Windows.DataFormats]::UnicodeText, ($names -join "`n"))
    $script:Ui.DropRootZone.Visibility = if (@($names | Where-Object { $script:Folders.Contains($_) }).Count) { 'Visible' } else { 'Collapsed' }
    Set-Status $(if ($names.Count -eq 1) { "Тащу «$($names[0])»: отпустите на заголовке папки" } else { "Тащу личностей: $($names.Count) — отпустите на заголовке папки" })
    try { [void][System.Windows.DragDrop]::DoDragDrop($script:Ui.IdList, $data, [System.Windows.DragDropEffects]::Move) }
    finally {
        $script:Ui.DropRootZone.Visibility = 'Collapsed'
        Set-DropHighlight $null
    }
}

function Get-DraggedNames($Data) {
    if (-not $Data -or -not $Data.GetDataPresent('CamoufoxIdentities')) { return @() }
    return @($Data.GetData('CamoufoxIdentities'))
}

function Complete-IdentityDrop([string[]]$Names, [string]$Folder) {
    $Names = @($Names | Where-Object { $_ })
    if (-not $Names.Count) { return }
    $moving = @($Names | Where-Object { $(if ($script:Folders.Contains($_)) { $script:Folders[$_] } else { '' }) -cne $Folder })
    if (-not $moving.Count) { Set-Status $(if ($Folder) { "Уже в папке «$Folder»" } else { 'Уже без папки' }); return }
    Set-FolderUi $Names $Folder
}

# ---- действия с личностью ---------------------------------------------

function Switch-Favorite([string]$Name) {
    $on = -not ($script:Favorites -ccontains $Name)
    Set-Favorite $Name $on
    $script:Favorites = @(Get-Favorites)
    Update-List
    Set-Status $(if ($on) { "«$Name» в избранном" } else { "«$Name» убрана из избранного" })
}

function Rename-CurrentIdentity {
    $s = $script:Current
    if (-not $s) { return }
    $name = $s.Name
    if ($script:Running[$name]) { Set-Status "Закройте браузер с «$name», потом переименуйте" 'warn'; return }
    if ((Test-EditorDirty) -and $script:EditorName -ceq $name) {
        Confirm-LeaveEditor
        if (-not $script:LeaveOk) { return }
    }
    $browser = Get-IdentityBrowserDir $name
    $what = if ($browser.Owned -and $browser.Path -and (Test-Path -LiteralPath $browser.Path)) { 'Файл личности и профиль браузера переименуются вместе' } else { 'Файл личности переименуется' }
    $answer = Show-Dialog -Title "Переименовать «$name»" -Message "$what; избранное, ярлыки и «последняя личность» обновятся." `
        -Buttons @('Переименовать', 'Отмена') -WithInput -InputText $name -Context $name -Validate {
            param($text, $old)
            $value = $text.Trim()
            if (-not $value -or $value -ceq $old) { return '' }
            if (!(Test-ProfileName $value)) { return 'Можно буквы, цифры, пробел, точку, «+», «-» и «_»; без пробела и точки в начале и в конце.' }
            if ($value -ine $old -and (Test-Path -LiteralPath (Get-IdentityPath $value))) { return "Личность «$value» уже есть." }
            return $null
        }
    if ($answer.Index -ne 0) { return }
    $newName = $answer.Text.Trim()
    $result = Rename-Identity $name $newName
    if ($script:EditorName -ceq $name) { $script:EditorName = $null; $script:EditorOriginal = ''; $script:Set = $null; $script:SetPending.Clear() }
    Import-Summaries $newName
    $note = $result.Note
    if ($result.Shortcuts) { $note += ", ярлыков обновлено: $($result.Shortcuts)" }
    Set-Status "Переименована: «$name» → «$newName» · $note" 'ok'
}

function Get-FolderSize([string]$Path) {
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        return [long]$sum
    } catch { return 0 }
}

function Remove-CurrentIdentity {
    $s = $script:Current
    if (-not $s) { return }
    $name = $s.Name
    if ($script:Running[$name]) { Set-Status "Закройте браузер с «$name», потом удаляйте" 'warn'; return }
    $browser = Get-IdentityBrowserDir $name
    $lines = @("Файл identities\$name.json")
    if ($browser.Owned -and $browser.Path -and (Test-Path -LiteralPath $browser.Path)) {
        $lines += "и профиль браузера: куки, история, пароли, закладки, кэш ($(Format-Size (Get-FolderSize $browser.Path)))"
    }
    $message = ($lines -join ' ') + " будут перемещены в папку удалённых:`n$TrashRoot`nВосстановить — «Удалённые личности»: кнопка под списком или меню действий."
    $shortcuts = @(Get-IdentityShortcuts $name).Count
    if ($shortcuts) { $message += "`nЯрлыки на рабочем столе ($shortcuts) будут удалены." }
    if ((Test-EditorDirty) -and $script:EditorName -ceq $name) { $message += "`nНесохранённые изменения в редакторе будут потеряны." }
    $answer = Show-Dialog -Title "Удалить «$name»?" -Message $message -Buttons @('Удалить', 'Отмена') -Danger
    if ($answer.Index -ne 0) { return }
    $result = Remove-Identity $name
    if ($script:EditorName -ceq $name) { $script:EditorName = $null; $script:EditorOriginal = ''; $script:Set = $null; $script:SetPending.Clear() }
    Import-Summaries
    Set-Status "«$name» удалена → $($result.Trash). Восстановить — «Удалённые личности» под списком" 'ok'
}

# Пункты меню удалённых личностей: новые сверху, не больше 25; последний — папка удалённых.
function New-TrashMenuItems {
    $items = @()
    $trashed = @(Get-TrashedIdentities)
    if (-not $trashed.Count) { $items += New-MenuItem 'Удалённых личностей нет' 0xE74D { } -Enabled:$false }
    foreach ($t in @($trashed | Select-Object -First 25)) {
        $label = '{0} · удалена {1:dd.MM HH:mm}{2}' -f $t.Name, $t.Deleted, $(if ($t.Folder) { " · папка «$($t.Folder)»" })
        $items += New-MenuItem $label 0xE7A7 { param($dir) Restore-IdentityUi $dir } -Argument $t.Dir
    }
    if ($trashed.Count -gt 25) { $items += New-MenuItem "ещё $($trashed.Count - 25) — в папке удалённых" 0xE712 { } -Enabled:$false }
    $items += New-MenuSeparator
    $items += New-MenuItem 'Открыть папку удалённых' 0xE8B7 { Open-Trash }
    return $items
}

function Show-TrashMenu($Target) {
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    foreach ($item in @(New-TrashMenuItems)) { [void]$menu.Items.Add($item) }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'Top'
    $menu.IsOpen = $true
}

function Restore-IdentityUi([string]$Dir) {
    $t = @(Get-TrashedIdentities | Where-Object { $_.Dir -eq $Dir }) | Select-Object -First 1
    if (-not $t) { Set-Status 'Этой личности уже нет в папке удалённых' 'warn'; Import-Summaries; return }
    $newName = ''
    $parts = @("Файл личности$(if ($t.HasProfile) { ' и профиль браузера (куки, история, закладки)' }) вернутся на место.")
    if ($t.Folder) { $parts += "Папка: «$($t.Folder)»." }
    if (Test-Path -LiteralPath (Get-IdentityPath $t.Name)) {
        # Имя заняло другую личность (например, пакет продолжил нумерацию): нужно другое.
        $answer = Show-Dialog -Title "Восстановить «$($t.Name)» под другим именем" -Message (($parts -join ' ') + " Имя «$($t.Name)» уже занято.") `
            -Buttons @('Восстановить', 'Отмена') -WithInput -InputText "$($t.Name)-restored" -Validate {
                param($text)
                $n = $text.Trim()
                if (-not $n) { return '' }
                if (-not (Test-ProfileName $n)) { return 'Буквы, цифры, точка, «-», «_»' }
                if (Test-Path -LiteralPath (Get-IdentityPath $n)) { return "Личность «$n» уже есть" }
                if (Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot $n)) { return "Профиль браузера с именем «$n» уже есть" }
                return $null
            }
        if ($answer.Index -ne 0) { return }
        $newName = $answer.Text.Trim()
    } else {
        $answer = Show-Dialog -Title "Восстановить «$($t.Name)»?" -Message ($parts -join ' ') -Buttons @('Восстановить', 'Отмена')
        if ($answer.Index -ne 0) { return }
    }
    $r = Restore-Identity $t.Dir $newName
    Import-Summaries
    Open-Identity $r.Name
    Set-Status ("«$($r.Name)» восстановлена" + $(if ($r.Folder) { " в папку «$($r.Folder)»" }) + $(if (-not $r.ProfileRestored) { '; профиля браузера в папке удалённых не было' })) 'ok'
}

# ---- перенос личности на другой компьютер или в VM ----------------------------

function New-TransferPassField {
    $p = New-Object System.Windows.Controls.PasswordBox
    $p.Style = $script:Window.FindResource('PassField')
    return $p
}

function New-TransferCheck([string]$Text, [bool]$On, [bool]$Enabled = $true) {
    $c = New-Object System.Windows.Controls.CheckBox
    $t = New-Text $Text 'TextBrush' 13
    $t.TextWrapping = 'Wrap'
    $c.Content = $t
    $c.IsChecked = $On
    $c.IsEnabled = $Enabled
    $c.Margin = '0,10,0,0'
    return $c
}

# «Экспорт для переноса…»: что войдёт, пароль для секретов, затем путь файла и фоновая задача.
function Show-ExportIdentityDialog([string]$Name) {
    if ($script:Tasks.Contains("identity-export:$Name")) { Set-Status "Экспорт «$Name» уже выполняется" 'warn'; return }
    $browser = Get-IdentityBrowserDir $Name
    $hasProfile = [bool]($browser.Path -and (Test-Path -LiteralPath $browser.Path))
    $sec = Get-IdentityTransferSecretsInfo $Name
    $body = New-Object System.Windows.Controls.StackPanel
    $intro = New-Text ('Файл .camoufox-identity переносит личность на другой компьютер или в VM: файл личности, папку, комментарий, журнал результатов и журнал IP. ' +
        'На другой машине — кнопка «Импорт личности» под списком личностей. canvas и WebGL отрисовывает видеокарта той машины, где запущен браузер: для той же картины в VM нужна та же видеокарта (в Hyper-V — разделение видеокарты, GPU-P).') 'DimBrush' 12.5
    [void]$body.Children.Add($intro)
    $profText = if ($hasProfile) { "Профиль браузера: куки, хранилища сайтов, история, сохранённые пароли, сеанс ($(Format-Size (Get-FolderSize $browser.Path)) вместе с кэшем; кэш не переносится)" }
                elseif (-not $browser.Path) { 'Профиль браузера зарегистрирован в Firefox и не переносится' }
                else { 'Профиля браузера ещё нет: личность не запускалась' }
    $prof = New-TransferCheck $profText $hasProfile $hasProfile
    [void]$body.Children.Add($prof)
    $what = @()
    if ($sec.Totp) { $what += "2FA ($($sec.Totp))" }
    if ($sec.Account) { $what += "учётная запись прокси «$($sec.Account)»" }
    if ($sec.Tunnel) { $what += "туннель «$($sec.Tunnel)»" }
    $secText = if ($what.Count) { "Секреты под паролем: $($what -join ', ')" } else { 'Секреты под паролем: 2FA, учётная запись прокси, туннель (у этой личности их нет)' }
    $secBox = New-TransferCheck $secText $sec.Any
    [void]$body.Children.Add($secBox)
    $passPanel = New-Object System.Windows.Controls.StackPanel
    $passPanel.Margin = '24,6,0,0'
    $l1 = New-Text "Пароль экспорта (не короче $TransferPasswordMin знаков; при импорте его нужно ввести)" 'DimBrush' 12.5
    $l1.Margin = '0,0,0,4'
    [void]$passPanel.Children.Add($l1)
    $p1 = New-TransferPassField
    [void]$passPanel.Children.Add($p1)
    $l2 = New-Text 'Пароль ещё раз' 'DimBrush' 12.5
    $l2.Margin = '0,8,0,4'
    [void]$passPanel.Children.Add($l2)
    $p2 = New-TransferPassField
    [void]$passPanel.Children.Add($p2)
    [void]$body.Children.Add($passPanel)
    $remove = New-TransferCheck 'После экспорта переместить личность в удалённые: здесь её не запустить по ошибке, вернуть — «Удалённые личности»' $false
    [void]$body.Children.Add($remove)
    $err = New-Text '' 'ErrBrush' 12.5
    $err.Margin = '0,10,0,0'
    $err.TextWrapping = 'Wrap'
    [void]$body.Children.Add($err)
    $script:ExportDlg = @{ Name = $Name; Browser = $browser; Profile = $prof; Secrets = $secBox; P1 = $p1; P2 = $p2; PassPanel = $passPanel; Remove = $remove; Error = $err; Result = $null }
    $passPanel.IsEnabled = [bool]$secBox.IsChecked
    $secBox.Add_Click({ $script:ExportDlg.PassPanel.IsEnabled = [bool]$this.IsChecked })
    if ($sec.Any) { $p1.Add_Loaded({ [void]$this.Focus() }) }
    $choice = Show-PanelDialog "Экспорт «$Name» для переноса" $body @('Далее…', 'Отмена') {
        param($i)
        $d = $script:ExportDlg
        $d.Error.Text = ''
        $withProfile = [bool]$d.Profile.IsChecked
        if ($withProfile -and (Test-BrowserProfileInUse $d.Browser.Path)) { $d.Error.Text = "Браузер с «$($d.Name)» открыт: закройте его, профиль переносится только закрытым"; return $true }
        $pass = ''
        if ($d.Secrets.IsChecked) {
            $pass = $d.P1.Password
            $bad = Test-TransferPassword $pass
            if ($bad) { $d.Error.Text = "Пароль: $bad"; return $true }
            if ($d.P2.Password -cne $pass) { $d.Error.Text = 'Пароли не совпадают'; return $true }
        }
        $d.Result = @{ Password = $pass; NoProfile = -not $withProfile; RemoveAfter = [bool]$d.Remove.IsChecked }
        return $false
    } 560
    $opts = $script:ExportDlg.Result
    $script:ExportDlg = $null
    if ($choice -ne 0 -or -not $opts) { return }
    $dialog = New-Object Microsoft.Win32.SaveFileDialog
    $dialog.Title = "Файл переноса «$Name»"
    $default = Get-DefaultTransferPath $Name
    $dialog.InitialDirectory = Split-Path $default
    $dialog.FileName = Split-Path $default -Leaf
    $dialog.Filter = "Файл переноса личности (*$TransferExtension)|*$TransferExtension"
    $dialog.OverwritePrompt = $true
    if (-not $dialog.ShowDialog($script:Window)) { return }
    $req = @{ name = $Name; path = $dialog.FileName; password = (Protect-TransferTaskPassword $opts.Password); noProfile = [bool]$opts.NoProfile; removeAfter = [bool]$opts.RemoveAfter }
    if (Start-BackgroundTask "identity-export:$Name" 'identity-export' $req 'Complete-ExportIdentityUi' $Name) {
        Set-Status "Экспорт «$Name» для переноса…"
    }
}

function Complete-ExportIdentityUi($Result, $Context) {
    if (-not $Result['ok']) { Set-Status "Экспорт «$Context» не выполнен: $($Result['error'])" 'err'; return }
    $d = $Result['data']
    $parts = @("Файл: $($d['path']) ($(Format-Size ([long]$d['size'])))")
    $parts += $(if ([int]$d['files']) { "Профиль браузера: $($d['files']) файлов, $(Format-Size ([long]$d['profileSize']))." } else { 'Профиль браузера в файл не вошёл.' })
    $inside = @()
    if ([int]$d['totp']) { $inside += "2FA: $($d['totp'])" }
    if ($d['account']) { $inside += "учётная запись прокси «$($d['account'])»" }
    if ($d['tunnel']) { $inside += "туннель «$($d['tunnel'])»" }
    if ([int]$d['results']) { $inside += "записей журнала результатов: $($d['results'])" }
    if ([int]$d['journal']) { $inside += "записей журнала IP: $($d['journal'])" }
    if ($inside.Count) { $parts += ($inside -join '; ') + '.' }
    if ($d['secrets']) { $parts += 'Секреты зашифрованы паролем экспорта: без него их не прочитать. Файл с профилем содержит куки и сохранённые пароли сайтов — передавайте его как пароль.' }
    foreach ($n in @($d['notes'])) { if ($n) { $parts += "Замечание: $n." } }
    if ($d['removed']) { $parts += "Личность перемещена в удалённые: $($d['removed'])."; Import-Summaries }
    Set-Status "«$Context» экспортирована: $($d['path'])" 'ok'
    $answer = Show-Dialog -Title "«$Context» экспортирована" -Message ($parts -join "`n") -Buttons @('Показать файл', 'Закрыть')
    if ($answer.Index -eq 0) { Start-Process explorer.exe -ArgumentList ('/select,"' + $d['path'] + '"') }
}

# «Импорт»: выбор файла, состав и сверка оборудования, имя, папка, пароль — затем фоновая задача.
function Show-ImportIdentityDialog([string]$Path) {
    if (-not $Path) {
        $open = New-Object Microsoft.Win32.OpenFileDialog
        $open.Title = 'Импорт личности'
        $open.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
        $open.Filter = "Файл переноса личности (*$TransferExtension)|*$TransferExtension|Все файлы (*.*)|*.*"
        if (-not $open.ShowDialog($script:Window)) { return }
        $Path = $open.FileName
    }
    $pkg = Read-IdentityPackage $Path
    $m = $pkg.Manifest
    $c = $m['contents']
    $body = New-Object System.Windows.Controls.StackPanel
    $label = { param($t) $x = New-Text $t 'DimBrush' 12.5; $x.Margin = '0,10,0,4'; $x }
    $lines = @("Экспорт $($m['exported']), движок $($m['engine'])", "Исходная машина: $($pkg.Machine)", "Эта машина: $(Format-TransferMachine (Get-TransferMachineInfo))")
    $inside = @($(if ($c['profile']) { "профиль браузера ($($c['profileFiles']) файлов, $(Format-Size ([long]$c['profileSize'])))" } else { 'без профиля браузера' }))
    if ([int]$c['totp']) { $inside += "2FA: $($c['totp'])" }
    if ($c['account']) { $inside += "учётная запись прокси «$($c['account'])»" }
    if ($c['tunnel']) { $inside += "туннель «$($c['tunnel'])»" }
    if ([int]$c['results']) { $inside += "результатов: $($c['results'])" }
    if ([int]$c['journal']) { $inside += "журнал IP: $($c['journal'])" }
    $lines += 'В файле: ' + ($inside -join '; ')
    $info = New-Text ($lines -join "`n") 'DimBrush' 12.5
    $info.TextWrapping = 'Wrap'
    [void]$body.Children.Add($info)
    if ($pkg.EngineNote) {
        $e = New-Text $pkg.EngineNote 'ErrBrush' 12.5; $e.TextWrapping = 'Wrap'; $e.Margin = '0,10,0,0'
        [void]$body.Children.Add($e)
    }
    foreach ($n in $pkg.Notes) {
        $w = New-Text "• $n" 'WarnBrush' 12.5; $w.TextWrapping = 'Wrap'; $w.Margin = '0,8,0,0'
        [void]$body.Children.Add($w)
    }
    [void]$body.Children.Add((& $label 'Имя личности'))
    $nameBox = New-Object System.Windows.Controls.TextBox
    $nameBox.Style = $script:Window.FindResource('Field')
    $nameBox.Text = Get-FreeImportName $pkg.Name
    [void]$body.Children.Add($nameBox)
    [void]$body.Children.Add((& $label 'Папка (пусто — без папки)'))
    $folderBox = New-Object System.Windows.Controls.TextBox
    $folderBox.Style = $script:Window.FindResource('Field')
    $folderBox.Text = $pkg.Folder
    [void]$body.Children.Add($folderBox)
    $passBox = $null; $skip = $null
    if ($pkg.Encrypted) {
        [void]$body.Children.Add((& $label 'Пароль экспорта (секреты: 2FA, учётная запись прокси, туннель)'))
        $passBox = New-TransferPassField
        [void]$body.Children.Add($passBox)
        $skip = New-TransferCheck 'Импортировать без секретов (пароль не нужен)' $false
        [void]$body.Children.Add($skip)
        $skip.Add_Click({ $script:ImportDlg.Pass.IsEnabled = -not [bool]$this.IsChecked })
    }
    $err = New-Text '' 'ErrBrush' 12.5
    $err.Margin = '0,10,0,0'
    $err.TextWrapping = 'Wrap'
    [void]$body.Children.Add($err)
    $script:ImportDlg = @{ Path = $Path; Pkg = $pkg; Name = $nameBox; Folder = $folderBox; Pass = $passBox; Skip = $skip; Error = $err; Result = $null }
    if ($passBox) { $passBox.Add_Loaded({ [void]$this.Focus() }) } else { $nameBox.Add_Loaded({ [void]$this.Focus(); $this.SelectAll() }) }
    $choice = Show-PanelDialog "Импорт личности «$($pkg.Name)»" $body @('Импортировать', 'Отмена') {
        param($i)
        $d = $script:ImportDlg
        $d.Error.Text = ''
        if ($d.Pkg.EngineNote) { $d.Error.Text = 'Сначала установите движок не старше исходного (см. выше)'; return $true }
        $n = $d.Name.Text.Trim()
        if (-not (Test-ProfileName $n)) { $d.Error.Text = 'Имя: буквы, цифры, точка, «-», «_»'; return $true }
        if (Test-Path -LiteralPath (Get-IdentityPath $n)) { $d.Error.Text = "Личность «$n» уже есть: задайте другое имя"; return $true }
        if ($d.Pkg.Manifest['contents']['profile'] -and (Test-Path -LiteralPath (Join-Path $BrowserProfilesRoot $n))) { $d.Error.Text = "Профиль браузера с именем «$n» уже есть: задайте другое имя"; return $true }
        try { $f = ConvertTo-FolderName $d.Folder.Text } catch { $d.Error.Text = $_.Exception.Message; return $true }
        $pass = ''; $skipSecrets = $false
        if ($d.Pass) {
            if ($d.Skip.IsChecked) { $skipSecrets = $true }
            else {
                $pass = $d.Pass.Password
                $bad = Test-IdentityPackagePassword $d.Path $pass $d.Pkg.Manifest
                if ($bad) { $d.Error.Text = "Пароль: $bad"; return $true }
            }
        }
        $d.Result = @{ Name = $n; Folder = $(if ($f) { $f } else { '-' }); Password = $pass; Skip = $skipSecrets }
        return $false
    } 600
    $opts = $script:ImportDlg.Result
    $script:ImportDlg = $null
    if ($choice -ne 0 -or -not $opts) { return }
    $req = @{ path = $Path; name = $opts.Name; folder = $opts.Folder; password = (Protect-TransferTaskPassword $opts.Password); skipSecrets = [bool]$opts.Skip }
    if (Start-BackgroundTask "identity-import:$($opts.Name)" 'identity-import' $req 'Complete-ImportIdentityUi' $opts.Name) {
        Set-Status "Импорт личности «$($opts.Name)»…"
    }
}

function Complete-ImportIdentityUi($Result, $Context) {
    if (-not $Result['ok']) { Set-Status "Импорт «$Context» не выполнен: $($Result['error'])" 'err'; return }
    $d = $Result['data']
    Import-Summaries $d['name']
    Open-Identity $d['name']
    $parts = @("С машины: $($d['from'])")
    $parts += $(if ($d['profile']) { "Профиль браузера: $($d['files']) файлов." } else { 'Профиля браузера в файле не было.' })
    $inside = @()
    if ($d['folder']) { $inside += "папка «$($d['folder'])»" }
    if ([int]$d['totp']) { $inside += "2FA: $($d['totp'])" }
    if ($d['account']) { $inside += "учётная запись прокси «$($d['account'])»" }
    if ($d['tunnel']) { $inside += "туннель «$($d['tunnel'])»" }
    if ([int]$d['results']) { $inside += "записей журнала результатов: $($d['results'])" }
    if ([int]$d['journal']) { $inside += "записей журнала IP: $($d['journal'])" }
    if ($inside.Count) { $parts += ($inside -join '; ') + '.' }
    $notes = @($d['notes'] | Where-Object { $_ })
    if ($notes.Count) { $parts += ''; $parts += 'Замечания:'; foreach ($n in $notes) { $parts += "• $n" } }
    Set-Status "Личность «$($d['name'])» импортирована$(if ($notes.Count) { ", замечаний: $($notes.Count)" })" $(if ($notes.Count) { 'warn' } else { 'ok' })
    [void](Show-Dialog -Title "«$($d['name'])» импортирована" -Message ($parts -join "`n") -Buttons @('OK'))
}

function New-CurrentShortcut {
    $s = $script:Current
    if (-not $s) { return }
    foreach ($old in @(Get-IdentityShortcuts $s.Name)) { Remove-Item -LiteralPath $old.Path -Force }
    $path = New-IdentityShortcut $s.Name
    Show-Overview $s
    Set-Status "Ярлык на рабочем столе: $path" 'ok'
}

function Remove-CurrentShortcut {
    $s = $script:Current
    if (-not $s) { return }
    $count = Remove-IdentityShortcuts $s.Name
    Show-Overview $s
    Set-Status "Ярлыков убрано: $count"
}

# При старте: собрать Camoufox.exe (если его нет или исходник новее), привести
# ярлыки к нему и к иконке по умолчанию, показать кнопку ярлыка окна.
function Initialize-Launcher {
    $notes = @()
    $hadExe = Test-LauncherExe
    try {
        [void](Update-LauncherExe)
        if (-not $hadExe -and (Test-LauncherExe)) { $notes += 'собран Camoufox.exe: окно и ярлыки запускаются без консоли' }
    } catch {
        Write-GuiLog ('ERROR Camoufox.exe: ' + $_.Exception.Message)
        $notes += 'Camoufox.exe не собран (подробности в gui.log), ярлыки остаются на .cmd'
    }
    $fixed = Update-Shortcuts
    if ($fixed) { $notes += "ярлыков обновлено: $fixed" }
    if (-not $Exe) {
        $engineProblem = Get-EngineProblem
        if ($engineProblem) { $notes += $engineProblem; Write-GuiLog "WARN $engineProblem" }
    }
    Update-WindowShortcutButton
    if ($notes) { Set-Status (($notes -join '; ').Substring(0, 1).ToUpper() + ($notes -join '; ').Substring(1)) }
}

function Update-WindowShortcutButton {
    $script:Ui.BtnWindowShortcut.Visibility = if (@(Get-WindowShortcuts).Count) { 'Collapsed' } else { 'Visible' }
}

function New-CurrentWindowShortcut {
    try { [void](Update-LauncherExe) } catch { Write-GuiLog ('ERROR Camoufox.exe: ' + $_.Exception.Message) }
    $path = New-WindowShortcut
    Update-WindowShortcutButton
    $how = if (Test-LauncherExe) { 'запуск без консоли' } else { 'через camoufox-gui.cmd: Camoufox.exe не собран' }
    Set-Status "Ярлык окна на рабочем столе: $path ($how)" 'ok'
}

function Open-Trash {
    if (-not (Test-Path -LiteralPath $TrashRoot) -or -not (Get-ChildItem -LiteralPath $TrashRoot -Force)) {
        Set-Status 'Папка удалённых пуста'
        return
    }
    Start-Process explorer.exe -ArgumentList ('"' + $TrashRoot + '"')
}

# ---- выпадающие списки ------------------------------------------------

# $Items: @(@{ Text; Tag; Tip }). Выбор сохраняется по Tag; события выбора на время заполнения глушатся.
function Set-ComboItems($Combo, $Items, $SelectTag) {
    $prev = $script:GenLoading
    $script:GenLoading = $true
    try {
        $Combo.Items.Clear()
        $index = 0; $i = 0
        foreach ($it in @($Items)) {
            $ci = New-Object System.Windows.Controls.ComboBoxItem
            $ci.Content = [string]$it.Text
            $ci.Tag = [string]$it.Tag
            if ($it.Tip) { $ci.ToolTip = [string]$it.Tip }
            [void]$Combo.Items.Add($ci)
            if ([string]$it.Tag -ceq [string]$SelectTag) { $index = $i }
            $i++
        }
        $Combo.SelectedIndex = if ($Combo.Items.Count) { $index } else { -1 }
    } finally { $script:GenLoading = $prev }
}

function Get-ComboTag($Combo) {
    if ($Combo.SelectedItem) { return [string]$Combo.SelectedItem.Tag }
    return ''
}

function Get-VoicesText([int]$Count) {
    $n = $Count % 100
    $word = if ($n -ge 11 -and $n -le 14) { 'голосов' } elseif ($n % 10 -eq 1) { 'голос' } elseif ($n % 10 -in 2, 3, 4) { 'голоса' } else { 'голосов' }
    return "$Count $word"
}

function Format-PresetLine($Item) {
    $parts = @($Item.Id, ($Item.Screen -replace 'x', ' × '), "$($Item.Cores) яд.")
    if ($Item.GpuName) { $parts += $Item.GpuName }
    if ($Item.Source -eq 'own') { $parts += $(if ($Item.Label) { "свой: $($Item.Label)" } else { 'свой' }) }
    return ($parts -join ' · ')
}

# ---- новая личность ---------------------------------------------------

$script:GenLoading  = $false
$script:GenReady    = $false
$script:GenNameAuto = ''      # имя, которое окно предложило само (пока его не правили)
$script:GenResult   = $null
$script:GenBaseOs   = 'windows'
$GenNoBase = ':none'   # тег пункта «без базы» (имя личности таким быть не может)
$script:GenForced   = ''      # пресет, выбранный в разделе «Пресеты» (может быть вне фильтра и исключённым)
$script:GenGpuDefaultFor = '' # для какой базы уже выставлен флажок «не подменять GPU»

function Get-GenOsKey {
    $tag = Get-ComboTag $script:Ui.GenOs
    if ($tag) { return $tag }
    return $script:GenBaseOs
}

function Get-GenFilter {
    $ui = $script:Ui
    $cores = Get-ComboTag $ui.GenCores; $gpu = Get-ComboTag $ui.GenGpu
    # С экраном монитора экран пресета не важен: фильтр по нему не применяется.
    $screen = if ($ui.GenRealScreen.IsChecked) { '' } else { Get-ComboTag $ui.GenScreen }
    return @{
        Cores = @(if ($cores) { [int]$cores })
        Screen = @(if ($screen) { $screen })
        Gpu = @(if ($gpu) { $gpu })
    }
}

function New-GenSeed { return [System.Random]::new().Next(1, 1000000) }

# Список баз: все личности; выбор сохраняется.
function Update-GenBases([string]$Select) {
    $ui = $script:Ui
    if (-not $Select) { $Select = Get-ComboTag $ui.GenBase }
    if (-not $Select -and $script:Current) { $Select = $script:Current.Name }
    $items = @(foreach ($s in $script:Summaries) {
        $note = if ($s.Errors.Count) { ' · с ошибками' } elseif ($s.OS -ne 'хост') { " · $($s.OS)" } else { '' }
        @{ Text = ("$($s.Name)  ·  $($s.LangTag) · $($s.TimeZone)$note"); Tag = $s.Name }
    })
    # Без базы — первая личность или личность «как эта машина» с оборудованием из пресета.
    $items += @{ Text = 'без базы · языки и пояс этой машины'; Tag = $GenNoBase
                 Tip = 'Пустая личность: оборудование из пресета, языки, часовой пояс и регион — настоящие с этой машины' }
    if (-not $Select) { $Select = $items[0].Tag }
    Set-ComboItems $ui.GenBase $items $Select
    Update-GenBaseOs
}

# Имя базы из списка; '' — «без базы».
function Get-GenBaseName {
    $tag = Get-ComboTag $script:Ui.GenBase
    if ($tag -ceq $GenNoBase) { return '' }
    return $tag
}

function Update-GenBaseOs {
    $name = Get-GenBaseName
    if (-not $name -and $script:GenGpuDefaultFor -cne $GenNoBase) {
        # Без базы видеокарту по умолчанию не подменяем: личность «как эта машина».
        $script:GenGpuDefaultFor = $GenNoBase
        $script:Ui.GenNoGpu.IsChecked = $true
    }
    $s = @($script:Summaries | Where-Object { $_.Name -ceq $name }) | Select-Object -First 1
    $os = $null
    if ($s -and $s.Readable) { $os = Get-OsKey ([string]$s.Config['navigator.platform']) }
    $script:GenBaseOs = if ($os) { $os } else { 'windows' }
    # «Не подменять GPU» по умолчанию — как у базы: база без WebGL-строк (настоящая видеокарта)
    # даёт личность тоже без них. Флажок меняется только при смене базы, ручной выбор сохраняется.
    if ($s -and $script:GenGpuDefaultFor -cne $name) {
        $script:GenGpuDefaultFor = $name
        $script:Ui.GenNoGpu.IsChecked = -not ($s.Readable -and ($s.Config['webGl:renderer'] -or $s.Config['webGl:vendor']))
    }
    $selected = Get-ComboTag $script:Ui.GenOs
    $items = @(
        @{ Text = "как у базы ($($script:GenBaseOs))"; Tag = '' }
        @{ Text = 'windows'; Tag = 'windows' }
        @{ Text = 'macos'; Tag = 'macos'; Tip = 'Чужая ОС: подменяются UA, platform, oscpu; шрифты и рендеринг останутся от Windows' }
        @{ Text = 'linux'; Tag = 'linux'; Tip = 'Чужая ОС: подменяются UA, platform, oscpu; шрифты и рендеринг останутся от Windows' }
    )
    Set-ComboItems $script:Ui.GenOs $items $selected
}

# Варианты фильтров — из пресетов выбранной ОС, что участвуют в случайном выборе.
function Update-GenFilters {
    $ui = $script:Ui
    $catalog = @(Get-PresetCatalog (Get-GenOsKey) | Where-Object { -not $_.Excluded })
    $cores = @(@{ Text = "любые · $($catalog.Count)"; Tag = '' })
    foreach ($g in ($catalog | Where-Object { $_.Cores } | Group-Object Cores | Sort-Object { [int]$_.Name })) {
        $cores += @{ Text = "$(Get-CoresText ([int]$g.Name)) · $($g.Count)"; Tag = $g.Name }
    }
    Set-ComboItems $ui.GenCores $cores (Get-ComboTag $ui.GenCores)
    $screens = @(@{ Text = "любой · $($catalog.Count)"; Tag = '' })
    foreach ($g in ($catalog | Where-Object { $_.Screen } | Group-Object Screen | Sort-Object { $_.Group[0].Width }, { $_.Group[0].Height })) {
        $screens += @{ Text = "$($g.Name -replace 'x', ' × ') · $($g.Count)"; Tag = $g.Name }
    }
    Set-ComboItems $ui.GenScreen $screens (Get-ComboTag $ui.GenScreen)
    $gpus = @(@{ Text = "любая · $($catalog.Count)"; Tag = '' })
    $byGpu = $catalog | Where-Object { $_.Gpu } | Group-Object Gpu
    foreach ($key in $GpuVendorNames.Keys) {
        $g = @($byGpu | Where-Object { $_.Name -eq $key }) | Select-Object -First 1
        if ($g) { $gpus += @{ Text = "$($GpuVendorNames[$key]) · $($g.Count)"; Tag = $key } }
    }
    Set-ComboItems $ui.GenGpu $gpus (Get-ComboTag $ui.GenGpu)
    Update-GenPresets
}

function Update-GenPresets {
    $ui = $script:Ui
    $os = Get-GenOsKey
    $pool = @(Get-PresetPool $os (Get-GenFilter))
    $items = @(@{ Text = "случайный из подходящих · $($pool.Count)"; Tag = '' })
    foreach ($p in $pool) { $items += @{ Text = (Format-PresetLine $p); Tag = $p.Id; Tip = $p.Renderer } }
    $forced = $script:GenForced
    if ($forced -and -not ($pool | Where-Object { $_.Id -eq $forced })) {
        $p = @(Get-PresetCatalog $os | Where-Object { $_.Id -eq $forced }) | Select-Object -First 1
        if ($p) {
            $why = if ($p.Excluded) { 'исключён из случайного выбора' } else { 'вне фильтра' }
            $items += @{ Text = ((Format-PresetLine $p) + " · $why"); Tag = $p.Id }
        }
    }
    $select = Get-ComboTag $ui.GenPreset
    if ($forced) { $select = $forced }
    Set-ComboItems $ui.GenPreset $items $select
    $total = @(Get-PresetCatalog $os).Count
    $excluded = @(Get-PresetCatalog $os | Where-Object { $_.Excluded }).Count
    $note = if ($excluded) { ", исключено $excluded" } else { '' }
    $ui.GenPoolText.Text = if (Get-ComboTag $ui.GenPreset) { "Выбран конкретный пресет: seed не участвует. Пресетов $os всего $total$note." }
                           else { "Случайный выбор среди $($pool.Count) из $total пресетов $os$note." }
    # Блок WebGL базы (строки и таблицы лимитов) переносится как есть, если ОС не меняется.
    $baseName = Get-GenBaseName
    $base = @($script:Summaries | Where-Object { $_.Name -ceq $baseName }) | Select-Object -First 1
    $osTag = Get-ComboTag $ui.GenOs
    if ($base -and $base.Readable -and ($base.Config['webGl:renderer'] -or $base.Config['webGl:vendor']) -and (-not $osTag -or $osTag -eq $script:GenBaseOs)) {
        $ui.GenPoolText.Text += " У «$baseName» свой WebGL-блок: видеокарта останется из базы, фильтр «Видеокарта» на неё не влияет."
    }
    $ui.GenSeed.IsEnabled = -not [bool](Get-ComboTag $ui.GenPreset)
    $ui.GenSeedNew.IsEnabled = $ui.GenSeed.IsEnabled
}

# Первое свободное имя «префикс-N», N с 1.
function Get-FreeIdentityName([string]$Stem) {
    for ($i = 1; $i -lt 1000; $i++) {
        $candidate = "$Stem-$i"
        if (-not (Test-Path -LiteralPath (Get-IdentityPath $candidate))) { return $candidate }
    }
    return ''
}

# «Новая личность» по прокси: страна сменилась, а имя предложено окном (не правилось
# вручную) или пусто — имя по стране: ph-1, ph-2…
function Update-GenNameFromCountry {
    $ui = $script:Ui
    $c = Get-PxCountry $ui.GenCountry
    if ($c -notmatch '^[A-Za-z]{2}$') { return }
    $current = $ui.GenName.Text.Trim()
    if ($current -and $ui.GenName.Text -cne $script:GenNameAuto) { return }
    $stem = $c.ToLowerInvariant()
    # Имя уже по этой стране (ph-3) — не перебирать номер заново.
    if ($current -match "^$stem-\d+$") { return }
    $name = Get-FreeIdentityName $stem
    if (-not $name) { return }
    $script:GenNameAuto = $name
    $prev = $script:GenLoading; $script:GenLoading = $true
    try { $ui.GenName.Text = $name } finally { $script:GenLoading = $prev }
}

function Get-GenSuggestedName([string]$Base) {
    if (-not $Base) { return '' }
    $stem = $Base -replace '-\d+$', ''
    for ($i = 2; $i -lt 1000; $i++) {
        $candidate = "$stem-$i"
        if (-not (Test-Path -LiteralPath (Get-IdentityPath $candidate))) { return $candidate }
    }
    return ''
}

function Update-GenName {
    $ui = $script:Ui
    if ($ui.GenName.Text -ceq $script:GenNameAuto) {
        $suggested = Get-GenSuggestedName (Get-GenBaseName)
        $script:GenNameAuto = $suggested
        $prev = $script:GenLoading; $script:GenLoading = $true
        try { $ui.GenName.Text = $suggested } finally { $script:GenLoading = $prev }
    }
}

# $null — имя годится, иначе текст ошибки.
function Test-GenName([string]$Name) {
    if (-not $Name) { return 'Введите имя новой личности.' }
    if (!(Test-ProfileName $Name)) { return 'Можно буквы, цифры, пробел, точку, «+», «-» и «_»; без пробела и точки в начале и в конце.' }
    if (Test-Path -LiteralPath (Get-IdentityPath $Name)) { return "Личность «$Name» уже есть." }
    return $null
}

function Initialize-Generator([string]$Base, [string]$Os, [string]$PresetId) {
    $ui = $script:Ui
    $script:GenForced = $PresetId
    Update-GenBases $Base
    if ($PresetId) {
        # Пресет из раздела «Пресеты»: фильтры сбрасываем, ОС — пресета.
        Set-ComboItems $ui.GenCores @(@{ Text = 'любые'; Tag = '' }) ''
        Set-ComboItems $ui.GenScreen @(@{ Text = 'любой'; Tag = '' }) ''
        Set-ComboItems $ui.GenGpu @(@{ Text = 'любая'; Tag = '' }) ''
        $ui.GenOs.SelectedIndex = 0
        if ($Os -and $Os -ne $script:GenBaseOs) {
            foreach ($ci in $ui.GenOs.Items) { if ($ci.Tag -eq $Os) { $prev = $script:GenLoading; $script:GenLoading = $true; try { $ui.GenOs.SelectedItem = $ci } finally { $script:GenLoading = $prev } } }
        }
    }
    if (-not $ui.GenSeed.Text) {
        $prev = $script:GenLoading; $script:GenLoading = $true
        try { $ui.GenSeed.Text = [string](New-GenSeed) } finally { $script:GenLoading = $prev }
    }
    Update-GenFilters
    Update-GenName
    $script:GenReady = $true
    Update-GenPreview
}

function Request-GenPreview {
    if ($script:GenLoading) { return }
    $script:GenTimer.Stop()
    $script:GenTimer.Start()
}

function New-ChangeRow([string]$Key, [string]$Text, [string]$Brush = 'TextBrush') {
    $grid = New-Object System.Windows.Controls.Grid
    $grid.Margin = '0,1,0,2'
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '220'
    $c2 = New-Object System.Windows.Controls.ColumnDefinition
    [void]$grid.ColumnDefinitions.Add($c1); [void]$grid.ColumnDefinitions.Add($c2)
    $k = New-Text $Key 'DimBrush' 12 -Mono
    $v = New-Text $Text $Brush 12.5
    [System.Windows.Controls.Grid]::SetColumn($v, 1)
    [void]$grid.Children.Add($k); [void]$grid.Children.Add($v)
    return $grid
}

function Format-Short([string]$Key, $Value) {
    if ($null -eq $Value) { return '—' }
    if ($Key -like 'voices*') { return (Get-VoicesText @($Value).Count) }
    if ($Value -is [System.Collections.IDictionary]) { return "объект, $($Value.Count) ключей" }
    if ($Value -is [System.Collections.IList]) { return "массив, $(@($Value).Count)" }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    $text = [string]$Value
    if ($text.Length -gt 64) { $text = $text.Substring(0, 61) + '…' }
    return $text
}

function Show-GenPreview($Built) {
    $ui = $script:Ui
    $panel = $ui.GenPreviewPanel
    $panel.Children.Clear()
    if ($Built.Errors.Count) {
        [void]$panel.Children.Add((New-Card 'Личность не собирается' @($Built.Errors) 'err'))
        $ui.GenJson.Text = ''
        return
    }
    $item = $Built.Item
    $p = $item.Preset
    $noGpu = [bool]$ui.GenNoGpu.IsChecked
    $config = $Built.Document['config']

    $rows = @()
    $rows += @{ K = 'Источник'; V = $(if ($item.Source -eq 'own') { 'свой пресет' + $(if ($item.Label) { ": $($item.Label)" } else { '' }) } else { 'пресеты Camoufox' }) }
    $rows += @{ K = 'ОС'; V = $Built.OsKey }
    if ($Built.Display) {
        $d = $Built.Display
        $rows += @{ K = 'Экран'; V = ('{0} · монитор этой машины (у пресета {1} × {2})' -f $d.Text, $p.screen.width, $p.screen.height) }
        $rows += @{ K = 'Доступно'; V = ('{0} × {1}' -f $d.AvailWidth, $d.AvailHeight) }
    } else {
        $rows += @{ K = 'Экран'; V = ('{0} × {1} · из пресета' -f $p.screen.width, $p.screen.height) }
        if ($p.screen.availWidth) { $rows += @{ K = 'Доступно'; V = ('{0} × {1}' -f $p.screen.availWidth, $p.screen.availHeight) } }
    }
    if ($item.Cores) { $rows += @{ K = 'Процессор'; V = (Get-CoresText $item.Cores) } }
    $gpuText = if ($noGpu) {
        if ($config['webGl:renderer']) { 'не подменяется: WebGL из базы' } else { 'не подменяется: настоящая видеокарта' }
    } elseif ($config['webGl:renderer'] -and $config['webGl:renderer'] -ne $p.webgl.unmaskedRenderer) {
        "из базы (у базы свой WebGL-блок): $(Get-GpuShortName ([string]$config['webGl:renderer']))"
    } elseif ($item.GpuName) { "$($item.GpuName) · $($GpuVendorNames[$item.Gpu])" } else { 'не задана' }
    $rows += @{ K = 'Видеокарта'; V = $gpuText }
    $voices = @($p.speechVoices | Where-Object { $_ })
    $voiceText = if ($Built.OsKey -ne 'windows') { 'голоса не подменяются для ' + $Built.OsKey }
                 elseif ($voices.Count) { (Get-VoicesText $voices.Count) + ': ' + ((@($voices | Select-Object -First 3) | ForEach-Object { ($_ -split ':')[0] }) -join ', ') + $(if ($voices.Count -gt 3) { '…' } else { '' }) }
                 else { 'нет: голоса хоста' }
    $rows += @{ K = 'Голоса'; V = $voiceText }
    $title = if ($Built.Pool -gt 1) { "Пресет $($item.Id) · выпал из $($Built.Pool)" } else { "Пресет $($item.Id)" }
    [void]$panel.Children.Add((New-Card $title $rows))

    # Что меняется относительно базы.
    $base = $null
    $baseName = Get-GenBaseName
    if ($baseName) { try { $base = Read-ProfileDocument (Get-IdentityPath $baseName) } catch { } }
    $old = if ($base -and $base['config'] -is [System.Collections.IDictionary]) { $base['config'] } else { [ordered]@{} }
    $changes = @(); $same = 0
    foreach ($key in $config.Keys) {
        if (-not $old.Contains($key)) { $changes += New-ChangeRow $key ('+ ' + (Format-Short $key $config[$key])) 'OkBrush'; continue }
        if ((ConvertTo-CanonicalText $old[$key]) -ceq (ConvertTo-CanonicalText $config[$key])) { $same++; continue }
        $from = Format-Short $key $old[$key]; $to = Format-Short $key $config[$key]
        if ($from -ceq $to) { $to = "другие, $to" }
        $changes += New-ChangeRow $key ($from + '  →  ' + $to)
    }
    foreach ($key in $old.Keys) {
        if (-not $config.Contains($key)) { $changes += New-ChangeRow $key ('убран: ' + (Format-Short $key $old[$key])) 'WarnBrush' }
    }
    $prefs = if ($Built.Document['prefs']) { $Built.Document['prefs'].Count } else { 0 }
    if ($baseName) {
        $changes += New-Text "Без изменений из «$baseName»: $same ключей config, prefs: $prefs." 'DimBrush' 12
        if (@($changes).Count -eq 1) { $changes = @((New-Text 'Оборудование совпадает с базой: ключи config не меняются.' 'DimBrush' 12.5)) + $changes }
    } else {
        $changes += New-Text 'Остальное (языки, часовой пояс, регион, шрифты) браузер возьмёт настоящее с этой машины.' 'DimBrush' 12
    }
    [void]$panel.Children.Add((New-Card $(if ($baseName) { "Что изменится относительно «$baseName»" } else { 'Что подменяется (без базы)' }) $changes))

    $notes = @($Built.Warnings) + @($Built.Problems.Warnings)
    if ($notes.Count) { [void]$panel.Children.Add((New-Card "Замечания · $($notes.Count)" @($notes | ForEach-Object { "· $_" }) 'warn')) }
    else { [void]$panel.Children.Add((New-Card 'Проверка пройдена' @('Ошибок и замечаний нет.') 'ok')) }
    $ui.GenJson.Text = ConvertTo-IdentityText $Built.Document
}

function Update-GenPreview {
    $script:GenTimer.Stop()
    if (-not $script:GenReady) { return }
    $ui = $script:Ui
    $seedText = $ui.GenSeed.Text.Trim()
    $seed = 0
    $presetId = Get-ComboTag $ui.GenPreset
    $seedError = $null
    if (-not $presetId -and (-not [int]::TryParse($seedText, [ref]$seed) -or $seed -lt 1)) {
        $seedError = 'Seed — целое число от 1 до 2147483647.'
    }
    if ($seedError) {
        $built = [pscustomobject]@{ Errors = @($seedError); Warnings = @(); Item = $null; Document = $null; Problems = $null; Pool = 0; OsKey = $null }
    } else {
        $osTag = Get-ComboTag $ui.GenOs
        $built = New-CloneDocument -FromName (Get-GenBaseName) -OsOverride $osTag -Seed $seed -Filter (Get-GenFilter) `
            -PresetId $presetId -NoGpu:([bool]$ui.GenNoGpu.IsChecked) -PresetScreen:(-not $ui.GenRealScreen.IsChecked)
    }
    $script:GenResult = $built
    Show-GenPreview $built
    Update-GenCreateState
}

# Папка новой личности: список папок и выбранная (по умолчанию — папка, выбранная в списке личностей).
function Set-GenFolder([string]$Folder) {
    $combo = $script:Ui.GenFolder
    $combo.Items.Clear()
    [void]$combo.Items.Add('')
    foreach ($f in @($script:FolderList | Sort-Object)) { [void]$combo.Items.Add($f) }
    $combo.Text = $Folder
}

# Папка из формы: @{ Folder; Error }.
function Get-GenFolder {
    try { return @{ Folder = (ConvertTo-FolderName $script:Ui.GenFolder.Text); Error = $null } }
    catch { return @{ Folder = ''; Error = $_.Exception.Message } }
}

function Get-GenTargetText([string]$Name) {
    $f = (Get-GenFolder).Folder
    return "Запишется identities\$Name.json" + $(if ($f) { " в папку «$f»" } else { ' (без папки)' })
}

function Update-GenCreateState {
    $ui = $script:Ui
    $nameError = Test-GenName $ui.GenName.Text.Trim()
    # Генератор записывает личность до проверки браузером: пока задача идёт, файл с этим
    # именем уже есть, но это та же личность, а не повтор имени.
    if ($nameError -and $script:GenBusyName -and $ui.GenName.Text.Trim() -ieq $script:GenBusyName -and (Test-TaskRunning 'generate')) { $nameError = $null }
    $ui.GenNameError.Text = if ($nameError -and $ui.GenName.Text) { $nameError } else { '' }
    $folderError = (Get-GenFolder).Error
    $ui.GenFolderError.Text = [string]$folderError
    if ($folderError -and -not $nameError) { $nameError = 'Проверьте имя папки.' }
    if ($script:GenMode -eq 'camou') {
        $form = Test-CamouForm
        $ui.GenProxyError.Text = [string]$form.Proxy
        $ui.GenCountryError.Text = if ($form.Country -and ($ui.GenCountry.Text -or $ui.GenProxy.Text)) { [string]$form.Country } else { '' }
        $busy = Test-TaskRunning 'generate'
        $ready = Test-RuntimeReady
        $ok = $ready -and -not $busy -and -not $nameError -and -not $form.Proxy -and -not $form.Country
        $ui.GenCreate.IsEnabled = [bool]$ok
        $ui.GenCreateHint.Text = if (-not $ready) { 'Сначала установите генератор (справа).' }
            elseif ($busy) { 'Создание…' }
            elseif ($nameError) { $nameError }
            elseif ($form.Proxy) { 'Проверьте адрес прокси.' }
            elseif ($form.Country) { $form.Country }
            else { Get-GenTargetText $ui.GenName.Text.Trim() }
        $ui.GenCreateHint.Foreground = Get-Brush $(if ($ok -or $busy) { 'DimBrush' } else { 'WarnBrush' })
        return
    }
    $built = $script:GenResult
    $ok = $built -and -not $built.Errors.Count -and -not $nameError
    $ui.GenCreate.IsEnabled = [bool]$ok
    $ui.GenCreateHint.Text = if (-not $built) { '' }
        elseif ($built.Errors.Count) { 'Исправьте ошибки в предпросмотре.' }
        elseif ($nameError) { $nameError }
        else { Get-GenTargetText $ui.GenName.Text.Trim() }
    $ui.GenCreateHint.Foreground = Get-Brush $(if ($ok) { 'DimBrush' } else { 'WarnBrush' })
}

function Invoke-GenCreate {
    $ui = $script:Ui
    if ($script:GenMode -eq 'camou') {
        Update-GenCreateState
        if ($ui.GenCreate.IsEnabled) { Start-CamouGenerate }
        return
    }
    Update-GenPreview
    if (-not $ui.GenCreate.IsEnabled) { return }
    $name = $ui.GenName.Text.Trim()
    $base = Get-GenBaseName
    $presetId = Get-ComboTag $ui.GenPreset
    $seed = 0
    if (-not $presetId) { $seed = [int]$ui.GenSeed.Text.Trim() }
    $result = New-CloneProfile -FromName $base -NewName $name -OsOverride (Get-ComboTag $ui.GenOs) -Seed $seed `
        -Filter (Get-GenFilter) -PresetId $presetId -NoGpu:([bool]$ui.GenNoGpu.IsChecked) -PresetScreen:(-not $ui.GenRealScreen.IsChecked)
    if ($result.Errors.Count) { Set-Status ("«$name» не создана: " + $result.Errors[0]) 'err'; return }
    $folder = (Get-GenFolder).Folder
    if ($folder) { Set-IdentityFolder @($name) $folder; $script:ActiveFolder = $folder }

    $script:GenForced = ''
    $script:GenNameAuto = $ui.GenName.Text
    $prev = $script:GenLoading; $script:GenLoading = $true
    try { $ui.GenSeed.Text = [string](New-GenSeed) } finally { $script:GenLoading = $prev }
    $ui.NavIdentities.IsChecked = $true
    Import-Summaries $name
    $note = if ($result.Warnings.Count) { " · замечаний: $($result.Warnings.Count)" } else { '' }
    $how = if ($presetId) { "пресет $($result.PresetId)" } else { "пресет $($result.PresetId), seed $seed" }
    Set-Status "Создана «$name»$(if ($folder) { " в папке «$folder»" }): $(if ($base) { "база «$base»" } else { 'без базы' }), ОС $($result.OsKey), $how$note" $(if ($result.Warnings.Count) { 'warn' } else { 'ok' })
}

# $Folder: $null — папка, выбранная в списке личностей; '' — без папки.
function Open-Generator([string]$Base, [string]$Os, [string]$PresetId, $Folder = $null) {
    $ui = $script:Ui
    if (-not $Base -and $script:Current) { $Base = $script:Current.Name }
    $script:GenOpening = $true
    try { $ui.NavGenerate.IsChecked = $true } finally { $script:GenOpening = $false }
    Initialize-Generator $Base $Os $PresetId
    Set-GenFolder $(if ($null -ne $Folder) { [string]$Folder } else { $script:ActiveFolder })
    Update-GenCreateState
    [void]$ui.GenName.Focus()
    $ui.GenName.SelectAll()
}

# ---- пресеты оборудования ---------------------------------------------------

$script:PresetStamp = ''
$script:PresetLoading = $false

function Get-PresetsStamp { return (Get-FileStamp $PresetsFile) + ';' + (Get-FileStamp $MyPresetsFile) }

function Update-PresetList([string]$SelectKey) {
    $ui = $script:Ui
    if (-not $SelectKey -and $ui.PresetList.SelectedItem) { $SelectKey = $ui.PresetList.SelectedItem.Key }
    $os = Get-ComboTag $ui.PresetOs
    $all = @(Get-PresetCatalog $os)
    $query = $ui.PresetSearch.Text.Trim()
    $rows = New-Object System.Collections.ArrayList
    foreach ($p in $all) {
        if ($ui.PresetOnlyOwn.IsChecked -and $p.Source -ne 'own') { continue }
        if ($ui.PresetOnlyExcluded.IsChecked -and -not $p.Excluded) { continue }
        $gpuText = if ($p.Label) { "$($p.Label) · $($p.GpuName)" } elseif ($p.GpuName) { $p.GpuName } else { '—' }
        if ($query) {
            $haystack = @($p.Id, $p.Screen, ($p.Screen -replace 'x', ' × '), "$($p.Cores)", $p.GpuName, $p.Label, $GpuVendorNames[$p.Gpu], $p.Renderer) -join ' '
            if ($haystack.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        }
        [void]$rows.Add([pscustomobject]@{
            Key = "$($p.Os)/$($p.Source)/$($p.Index)"; Id = $p.Id
            Screen = ($p.Screen -replace 'x', ' × '); Cores = $(if ($p.Cores) { [string]$p.Cores } else { '—' })
            GpuText = $gpuText; Renderer = $(if ($p.Renderer) { $p.Renderer } else { $null })
            Voices = $(if ($p.Voices) { [string]$p.Voices } else { '—' })
            InPool = (-not $p.Excluded); RowOpacity = $(if ($p.Excluded) { 0.5 } else { 1.0 })
            SourceVis = $(if ($p.Source -eq 'own') { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed })
            SourceBg = (Get-Brush 'AccentBgBrush')
            Item = $p
        })
    }
    $script:PresetLoading = $true
    try {
        $ui.PresetList.ItemsSource = $rows
        $index = 0
        for ($i = 0; $i -lt $rows.Count; $i++) { if ($rows[$i].Key -eq $SelectKey) { $index = $i; break } }
        $ui.PresetList.SelectedIndex = if ($rows.Count) { $index } else { -1 }
        if ($rows.Count) { $ui.PresetList.ScrollIntoView($rows[$index]) }
    } finally { $script:PresetLoading = $false }
    $inPool = @($all | Where-Object { -not $_.Excluded }).Count
    $own = @($all | Where-Object { $_.Source -eq 'own' }).Count
    $shown = if ($rows.Count -ne $all.Count) { "показано $($rows.Count) · " } else { '' }
    $ui.PresetCount.Text = "${shown}$os`: всего $($all.Count), участвуют $inPool, исключено $($all.Count - $inPool), своих $own"
    $script:PresetStamp = Get-PresetsStamp
    Show-PresetDetail
}

function Show-PresetDetail {
    $ui = $script:Ui
    $panel = $ui.PresetDetail
    $panel.Children.Clear()
    $row = $ui.PresetList.SelectedItem
    if (-not $row) {
        [void]$panel.Children.Add((New-Text 'Ничего не найдено.' 'DimBrush' 13))
        return
    }
    $item = $row.Item
    $p = $item.Preset

    $head = New-Object System.Windows.Controls.WrapPanel
    $head.Margin = '0,0,0,10'
    $title = New-Text "Пресет $($item.Id)" 'TextBrush' 17 -Bold
    $title.Margin = '0,0,10,4'
    $title.TextWrapping = 'NoWrap'
    [void]$head.Children.Add($title)
    [void]$head.Children.Add((New-Chip $(if ($item.Source -eq 'own') { 'свой' } else { 'Camoufox' }) ''))
    [void]$head.Children.Add((New-Chip $(if ($item.Excluded) { 'исключён' } else { 'участвует' }) $(if ($item.Excluded) { 'warn' } else { 'ok' })))
    [void]$panel.Children.Add($head)

    $buttons = New-Object System.Windows.Controls.WrapPanel
    $buttons.Margin = '0,0,0,8'
    $use = New-Button 'Новая личность с ним' ([string][char]0xE710) { param($i) Open-Generator '' $i.Os $i.Id } $item 'BtnPrimary'
    $use.Name = 'BtnPresetUse'
    $use.Margin = '0,0,8,8'
    $toggle = New-Button $(if ($item.Excluded) { 'Вернуть в случайный выбор' } else { 'Исключить из случайного выбора' }) $(if ($item.Excluded) { [string][char]0xE73E } else { [string][char]0xE894 }) { param($i) Switch-PresetExcluded $i } $item
    $toggle.Name = 'BtnPresetToggle'
    $toggle.Margin = '0,0,8,8'
    [void]$buttons.Children.Add($use); [void]$buttons.Children.Add($toggle)
    $copy = New-Button 'Копия в свои…' ([string][char]0xE8C8) { param($i) Copy-PresetToOwn $i } $item
    $copy.Name = 'BtnPresetCopy'
    $copy.Margin = '0,0,8,8'
    [void]$buttons.Children.Add($copy)
    if ($item.Source -eq 'own') {
        $edit = New-Button 'Изменить…' ([string][char]0xE70F) { param($i) Edit-OwnPreset $i } $item
        $edit.Name = 'BtnPresetEdit'
        $edit.Margin = '0,0,8,8'
        $delete = New-Button 'Удалить…' ([string][char]0xE74D) { param($i) Remove-OwnPreset $i } $item
        $delete.Name = 'BtnPresetDelete'
        $delete.Margin = '0,0,8,8'
        $delete.Foreground = Get-Brush 'ErrBrush'
        [void]$buttons.Children.Add($edit); [void]$buttons.Children.Add($delete)
    }
    [void]$panel.Children.Add($buttons)

    $rows = @()
    if ($item.Label) { $rows += @{ K = 'Название'; V = $item.Label } }
    $rows += @{ K = 'Экран'; V = ('{0} × {1}' -f $p.screen.width, $p.screen.height) }
    if ($p.screen.availWidth) { $rows += @{ K = 'Доступно'; V = ('{0} × {1}' -f $p.screen.availWidth, $p.screen.availHeight) } }
    if ($p.screen.colorDepth) { $rows += @{ K = 'Цвет'; V = "$($p.screen.colorDepth) бит" } }
    if ($item.Cores) { $rows += @{ K = 'Процессор'; V = (Get-CoresText $item.Cores) } }
    if ($null -ne $p.navigator.maxTouchPoints) { $rows += @{ K = 'Касания'; V = [string]$p.navigator.maxTouchPoints } }
    if ($item.Gpu) { $rows += @{ K = 'Видеокарта'; V = "$($GpuVendorNames[$item.Gpu]) · $($item.GpuName)" } }
    if ($p.webgl.unmaskedVendor) { $rows += @{ K = 'WebGL vendor'; V = [string]$p.webgl.unmaskedVendor; Mono = $true } }
    if ($p.webgl.unmaskedRenderer) { $rows += @{ K = 'WebGL renderer'; V = [string]$p.webgl.unmaskedRenderer; Mono = $true } }
    if ($item.Os -ne 'windows') {
        $rows += @{ K = 'platform'; V = [string]$p.navigator.platform }
        $rows += @{ K = 'User-Agent'; V = [string]$p.navigator.userAgent }
    }
    [void]$panel.Children.Add((New-Card "Оборудование · $($item.Os)" $rows))

    $voices = @($p.speechVoices | Where-Object { $_ })
    $voiceRows = if ($voices.Count) { @($voices | Select-Object -First 8 | ForEach-Object { ($_ -split ':')[0] }) } else { @('нет: у личности будут голоса хоста') }
    if ($voices.Count -gt 8) { $voiceRows += "и ещё $($voices.Count - 8)" }
    [void]$panel.Children.Add((New-Card "Голоса · $($voices.Count)" $voiceRows))

    $code = New-Object System.Windows.Controls.TextBox
    $code.Style = $script:Window.FindResource('Code')
    $code.Text = Format-PresetText $p
    $code.MaxHeight = 260
    [void]$panel.Children.Add((New-Card 'JSON' @($code)))
}

function Switch-PresetExcluded($Item, [object]$On) {
    $exclude = if ($null -eq $On) { -not $Item.Excluded } else { [bool]$On }
    if ($exclude -eq $Item.Excluded) { return }
    Set-PresetExcluded $Item.Id $exclude
    $key = if ($script:Ui.PresetList.SelectedItem) { $script:Ui.PresetList.SelectedItem.Key } else { '' }
    Update-PresetList $key
    if ($script:GenReady) { Update-GenFilters; Request-GenPreview }
    $left = @(Get-PresetPool $Item.Os $null).Count
    $text = if ($exclude) { "Пресет $($Item.Id) исключён из случайного выбора · участвуют ($($Item.Os)): $left" } else { "Пресет $($Item.Id) снова участвует в случайном выборе · участвуют ($($Item.Os)): $left" }
    Set-Status $text $(if ($left -eq 0) { 'warn' } else { 'ok' })
}

function Copy-PresetToOwn($Item) {
    $data = [ordered]@{ label = "копия $($Item.Id)" }
    foreach ($k in 'navigator', 'screen', 'webgl', 'speechVoices') { if ($null -ne $Item.Preset.$k) { $data[$k] = $Item.Preset.$k } }
    $text = (Format-JsonText ($data | ConvertTo-Json -Depth 20 -Compress)) + "`n"
    $answer = Show-PresetEditor -Title "Свой пресет на основе $($Item.Id)" -Os $Item.Os -Text $text `
        -Hint 'Измените оборудование (экран, ядра, видеокарту): точная копия не сохранится — такой пресет уже есть.'
    if ($answer) { Save-NewPreset $answer }
}

function Add-OwnPreset {
    $os = Get-ComboTag $script:Ui.PresetOs
    if (-not $os) { $os = 'windows' }
    $template = @'
{
  "label": "мой ноутбук",
  "navigator": {
    "hardwareConcurrency": 8,
    "maxTouchPoints": 0
  },
  "screen": {
    "width": 1920,
    "height": 1080,
    "colorDepth": 24,
    "availWidth": 1920,
    "availHeight": 1032
  },
  "webgl": {
    "unmaskedVendor": "Google Inc. (Intel)",
    "unmaskedRenderer": "ANGLE (Intel, Intel(R) UHD Graphics 620 Direct3D11 vs_5_0 ps_5_0), or similar"
  },
  "speechVoices": [
    "Microsoft David - English (United States):en-US:local",
    "Microsoft Zira - English (United States):en-US:local"
  ]
}
'@
    $answer = Show-PresetEditor -Title 'Свой пресет' -Os $os -Text ($template.Replace("`r`n", "`n")) -AllowOs `
        -Hint 'Формат как в fingerprint-presets.json. Для macOS и Linux нужны navigator.userAgent и navigator.platform.'
    if ($answer) { Save-NewPreset $answer }
}

function Add-PresetFromIdentity([string]$Name) {
    $made = New-PresetFromIdentity $Name
    $answer = Show-PresetEditor -Title "Пресет из личности «$Name»" -Os $made.Os -Text $made.Text -AllowOs `
        -Hint 'Экран, ядра, WebGL-строки и голоса личности. Таблицы WebGL-лимитов в пресет не входят.'
    if ($answer) { Save-NewPreset $answer }
}

function Save-NewPreset($Answer) {
    $check = Add-MyPreset $Answer.Os $Answer.Text
    if ($check.Errors.Count) { Set-Status ('Пресет не сохранён: ' + $check.Errors[0]) 'err'; return }
    Show-PresetsPage $Answer.Os ("$($Answer.Os)/own/" + (@(Get-PresetCatalog $Answer.Os | Where-Object { $_.Source -eq 'own' }).Count - 1))
    if ($script:GenReady) { Update-GenFilters; Request-GenPreview }
    Set-Status "Свой пресет $($check.Id) ($($Answer.Os)) сохранён в presets\my-presets.json" 'ok'
}

function Edit-OwnPreset($Item) {
    $answer = Show-PresetEditor -Title "Свой пресет $($Item.Id)" -Os $Item.Os -Text (Format-PresetText $Item.Preset) -SelfId $Item.Id
    if (-not $answer) { return }
    $check = Update-MyPreset $Item.Id $answer.Text
    if ($check.Errors.Count) { Set-Status ('Пресет не сохранён: ' + $check.Errors[0]) 'err'; return }
    Update-PresetList "$($Item.Os)/own/$($Item.Index)"
    if ($script:GenReady) { Update-GenFilters; Request-GenPreview }
    $note = if ($check.Id -ne $Item.Id) { " · новый id $($check.Id)" } else { '' }
    Set-Status "Пресет сохранён$note" 'ok'
}

function Remove-OwnPreset($Item) {
    $answer = Show-Dialog -Title "Удалить свой пресет $($Item.Id)?" -Danger -Buttons @('Удалить', 'Отмена') `
        -Message "$(Format-PresetLine $Item)`nУже созданные из него личности не изменятся."
    if ($answer.Index -ne 0) { return }
    Remove-MyPreset $Item.Id
    Update-PresetList
    if ($script:GenReady) { Update-GenFilters; Request-GenPreview }
    Set-Status "Пресет $($Item.Id) удалён" 'ok'
}

function Show-IdentityPicker($Target) {
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Style = $script:Window.FindResource('MenuDark')
    foreach ($s in $script:Summaries) {
        if (-not $s.Readable) { continue }
        $name = $s.Name
        $item = New-MenuItem "$name  ·  $($s.Screen)" 0xE77B ([scriptblock]::Create("Add-PresetFromIdentity '$($name -replace "'", "''")'"))
        [void]$menu.Items.Add($item)
    }
    if (-not $menu.Items.Count) { Set-Status 'Нет личностей, из которых можно взять оборудование' 'warn'; return }
    $menu.PlacementTarget = $Target
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

function Show-PresetsPage([string]$Os, [string]$SelectKey) {
    $ui = $script:Ui
    if ($Os) {
        foreach ($ci in $ui.PresetOs.Items) {
            if ($ci.Tag -eq $Os) { $script:PresetLoading = $true; try { $ui.PresetOs.SelectedItem = $ci } finally { $script:PresetLoading = $false } }
        }
    }
    $ui.PresetSearch.Text = ''
    $ui.PresetOnlyExcluded.IsChecked = $false
    if ($SelectKey -like '*/own/*') { } else { $ui.PresetOnlyOwn.IsChecked = $false }
    $ui.NavPresets.IsChecked = $true
    Update-PresetList $SelectKey
}

# Редактор своего пресета. Итог: @{ Os; Text } или $null.
function Show-PresetEditor {
    param([string]$Title, [string]$Os, [string]$Text, [string]$SelfId, [switch]$AllowOs, [string]$Hint)
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" Width="720" Height="640"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border x:Name="PFrame" Background="#1E2126" BorderBrush="#3A404A" BorderThickness="1" CornerRadius="10" Padding="22,18,22,18" Margin="14">
    <Border.Effect><DropShadowEffect BlurRadius="20" ShadowDepth="0" Opacity="0.55"/></Border.Effect>
    <DockPanel>
      <Grid DockPanel.Dock="Top">
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBlock x:Name="PTitle" FontSize="16" FontWeight="SemiBold" Foreground="#E7E9EC" TextWrapping="Wrap" VerticalAlignment="Center"/>
        <StackPanel x:Name="POsPanel" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="ОС" Foreground="#9AA3AF" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <ComboBox x:Name="POs" Width="120"/>
        </StackPanel>
      </Grid>
      <TextBlock x:Name="PHint" DockPanel.Dock="Top" Margin="0,8,0,10" TextWrapping="Wrap" Foreground="#B4BCC6"/>
      <StackPanel x:Name="PButtons" DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0"/>
      <Border x:Name="PCheck" DockPanel.Dock="Bottom" CornerRadius="8" Padding="12,9" Margin="0,10,0,0">
        <ScrollViewer MaxHeight="110" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="PCheckPanel"/></ScrollViewer>
      </Border>
      <TextBox x:Name="PText"/>
    </DockPanel>
  </Border>
</Window>
'@
    $dialog = [System.Windows.Markup.XamlReader]::Parse($xaml)
    # Тёмные полосы прокрутки и выпадающий список — из ресурсов главного окна.
    foreach ($key in [System.Windows.Controls.Primitives.ScrollBar], [System.Windows.Controls.ComboBox], [System.Windows.Controls.ComboBoxItem], [System.Windows.SystemColors]::ControlBrushKey) {
        $dialog.Resources[$key] = $script:Window.FindResource($key)
    }
    $script:Dlg = @{
        Window = $dialog; Choice = -1; Text = $dialog.FindName('PText'); Os = $dialog.FindName('POs'); SelfId = $SelfId
        Check = $dialog.FindName('PCheck'); CheckPanel = $dialog.FindName('PCheckPanel'); Primary = $null; Valid = $false
    }
    $dialog.FindName('PTitle').Text = $Title
    $hintBox = $dialog.FindName('PHint')
    $hintBox.Text = $Hint
    if (-not $Hint) { $hintBox.Visibility = 'Collapsed' }
    $dialog.FindName('PFrame').Add_MouseLeftButtonDown({ param($sender, $e) if ($e.OriginalSource -is [System.Windows.Controls.Border]) { try { $script:Dlg.Window.DragMove() } catch { } } })

    $combo = $script:Dlg.Os
    $combo.Style = $script:Window.FindResource([System.Windows.Controls.ComboBox])
    $combo.ItemContainerStyle = $script:Window.FindResource([System.Windows.Controls.ComboBoxItem])
    Set-ComboItems $combo @($PresetOsKeys | ForEach-Object { @{ Text = $_; Tag = $_ } }) $Os
    $combo.IsEnabled = [bool]$AllowOs
    $combo.Add_SelectionChanged({ Update-PresetEditorCheck })

    $box = $script:Dlg.Text
    # Правка, Enter и Tab — стилем CodeEdit (свойства TextBoxBase только сеттерами, см. main.xaml).
    $box.Style = $script:Window.FindResource('CodeEdit')
    $box.Text = $Text
    $box.Add_TextChanged({ Update-PresetEditorCheck })

    $panel = $dialog.FindName('PButtons')
    $labels = @('Сохранить', 'Отмена')
    for ($i = 0; $i -lt $labels.Count; $i++) {
        $button = New-Object System.Windows.Controls.Button
        $button.Style = $script:Window.FindResource($(if ($i -eq 0) { 'BtnPrimary' } else { 'Btn' }))
        $button.Content = $labels[$i]
        $button.Margin = '8,0,0,0'
        $button.MinWidth = 96
        $button.Tag = $i
        if ($i -eq 0) { $script:Dlg.Primary = $button } else { $button.IsCancel = $true }
        $button.Add_Click({
            $index = [int]$this.Tag
            if ($index -eq 0 -and -not $script:Dlg.Valid) { return }
            $script:Dlg.Choice = $index
            $script:Dlg.Window.Close()
        })
        [void]$panel.Children.Add($button)
    }
    $dialog.Add_PreviewKeyDown({
        param($sender, $e)
        if ($e.Key -eq 'S' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control') {
            $e.Handled = $true
            if ($script:Dlg.Valid) { $script:Dlg.Choice = 0; $script:Dlg.Window.Close() }
        }
    })
    $dialog.Add_ContentRendered({ [void]$script:Dlg.Text.Focus() })
    Update-PresetEditorCheck
    $dialog.Owner = $script:Window
    [void]$dialog.ShowDialog()
    $result = if ($script:Dlg.Choice -eq 0) { [pscustomobject]@{ Os = (Get-ComboTag $script:Dlg.Os); Text = $script:Dlg.Text.Text } } else { $null }
    $script:Dlg = $null
    return $result
}

function Update-PresetEditorCheck {
    $dlg = $script:Dlg
    if (-not $dlg -or -not $dlg.CheckPanel) { return }
    $check = Test-PresetText (Get-ComboTag $dlg.Os) $dlg.Text.Text $dlg.SelfId
    $dlg.Valid = -not $check.Errors.Count
    $dlg.Primary.IsEnabled = $dlg.Valid
    $panel = $dlg.CheckPanel
    $panel.Children.Clear()
    $tone = if ($check.Errors.Count) { 'err' } elseif ($check.Warnings.Count) { 'warn' } else { 'ok' }
    $dlg.Check.Background = Get-Brush $ToneStyles[$tone][0]
    $head = if ($check.Errors.Count) { "Ошибок: $($check.Errors.Count) — сохранить нельзя" } else { "Пресет корректен · id $($check.Id)" }
    [void]$panel.Children.Add((New-Text $head $ToneStyles[$tone][1] 12.5 -Bold))
    foreach ($line in @($check.Errors) + @($check.Warnings)) {
        $t = New-Text ('· ' + $line) 'TextBrush' 12.5
        $t.Margin = '0,3,0,0'
        [void]$panel.Children.Add($t)
    }
}

function Invoke-ValidateAll {
    $ui = $script:Ui
    $strict = [bool]$ui.StrictBox.IsChecked
    $selected = if ($ui.IdList.SelectedItem) { $ui.IdList.SelectedItem.Name } else { $null }
    $script:Summaries = @(Get-ProfileSummaries)
    $script:Signature = Get-IdentitiesSignature
    [void](Update-Running)
    Update-List $selected

    $panel = $ui.ValidatePanel
    $panel.Children.Clear()
    if (-not $Properties) {
        [void]$panel.Children.Add((New-Card 'Схема ключей не проверена' @("properties.json не найден (нет camoufox.exe рядом): ключи личностей не проверялись.") 'warn'))
    }
    $failed = 0; $clean = 0; $warned = 0; $broken = 0
    foreach ($s in $script:Summaries) {
        $ok = if ($strict) { $s.StrictOk } else { $s.Errors.Count -eq 0 }
        if (-not $ok) { $failed++ }
        if ($s.Errors.Count) { $broken++ } elseif ($s.StrictOk) { $clean++ } else { $warned++ }
        $tone = if ($s.Errors.Count) { 'err' } elseif ($s.StrictOk) { 'ok' } else { 'warn' }
        $label = if ($s.Errors.Count) { 'FAIL' } elseif ($ok) { 'OK' } else { 'FAIL (Strict)' }
        $style = $ToneStyles[$tone]

        $head = New-Object System.Windows.Controls.DockPanel
        $head.Margin = '0,0,0,4'
        $name = $s.Name
        $open = New-Button 'Открыть' '' { param($n) Open-Identity $n } $name 'BtnGhost'
        [System.Windows.Controls.DockPanel]::SetDock($open, 'Right')
        [void]$head.Children.Add($open)
        $title = New-Text ("$label   $name · полнота $($s.Groups)/8") $style[1] 13.5 -Bold
        $title.VerticalAlignment = 'Center'
        [void]$head.Children.Add($title)

        $rows = @($head)
        foreach ($e in $s.Errors) { $rows += "– $e" }
        if ($s.Missing.Count) {
            $rows += "$($s.StateText): нет: $($s.Missing -join ', ')"
            $rows += "заполнить: $($s.MissingFields -join ', ')"
        }
        foreach ($w in $s.Warnings) { $rows += "! $w" }
        [void]$panel.Children.Add((New-Card '' $rows $tone))
    }
    $total = @($script:Summaries).Count
    $mode = if ($strict) { 'строго' } else { 'обычная' }
    $ui.ValidateSummary.Text = "Проверено: $total ($mode) · без замечаний: $clean · с замечаниями: $warned · с ошибками: $broken"
    $ui.ValidateSummary.Foreground = Get-Brush $(if ($failed) { 'WarnBrush' } else { 'OkBrush' })
    if ($broken) { $ui.ValidateSummary.Foreground = Get-Brush 'ErrBrush' }
    $result = if ($failed) { "не прошли: $failed" } else { 'все прошли' }
    Set-Status "Проверка ($mode): $result" $(if ($failed) { 'warn' } else { 'ok' })
    $script:Validated = $true
}

function Open-Identity([string]$Name) {
    $script:Ui.NavIdentities.IsChecked = $true
    $script:Ui.SearchBox.Text = ''
    $script:Ui.OnlyIssues.IsChecked = $false
    Update-List $Name
}

function Show-Page([string]$Name) {
    $ui = $script:Ui
    $from = $script:PageName
    $script:PageName = $Name
    # В «Новую личность» из списка — папка, выбранная в списке.
    if ($Name -eq 'generate' -and -not $script:GenOpening) { Set-GenFolder $(if ($from -eq 'identities') { $script:ActiveFolder } else { $ui.GenFolder.Text }) }
    $ui.PageIdentities.Visibility = if ($Name -eq 'identities') { 'Visible' } else { 'Collapsed' }
    $ui.PageGenerate.Visibility = if ($Name -eq 'generate') { 'Visible' } else { 'Collapsed' }
    $ui.PagePresets.Visibility = if ($Name -eq 'presets') { 'Visible' } else { 'Collapsed' }
    $ui.PageValidate.Visibility = if ($Name -eq 'validate') { 'Visible' } else { 'Collapsed' }
    $ui.PageEngine.Visibility = if ($Name -eq 'engine') { 'Visible' } else { 'Collapsed' }
    $ui.PageProxy.Visibility = if ($Name -eq 'proxy') { 'Visible' } else { 'Collapsed' }
    if ($Name -eq 'proxy') {
        # Первое открытие: учётных записей нет, а туннели есть — сразу вкладка «Туннели».
        if (-not $script:ProxyOpened) {
            $script:ProxyOpened = $true
            if ($script:ProxyMode -eq 'view' -and -not (Read-ProxyAccounts).Accounts.Count -and (Read-Tunnels).Tunnels.Count) { $script:ProxyMode = 'tunnels' }
        }
        Update-ProxyAccountList
    }
    if ($Name -eq 'validate' -and -not $script:Validated) { Invoke-ValidateAll }
    if ($Name -eq 'engine') { Show-EnginePage }
    if ($Name -eq 'generate' -and $script:GenMode -eq 'camou') { Show-CamouPanel }
    # Open-Generator сам заполнит форму нужной базой и пресетом.
    if ($Name -eq 'generate' -and -not $script:GenOpening) {
        if ($script:GenReady) { Update-GenBases; Update-GenFilters; Update-GenName; Update-GenPreview }
        else { Initialize-Generator '' '' '' }
    }
    if ($Name -eq 'presets' -and $script:PresetStamp -ne (Get-PresetsStamp)) { Update-PresetList }
}

function Invoke-Tick {
    # Пока открыт диалог (вложенный цикл сообщений), список не трогаем: иначе
    # таймер перечитает его поверх вопроса «Сохранить изменения?» и задаст второй.
    if ($script:Dlg) { return }
    $signature = Get-IdentitiesSignature
    if ($signature -ne $script:Signature) {
        $dirty = Test-EditorDirty
        Import-Summaries
        if ($script:Validated -and $script:Ui.PageValidate.Visibility -eq 'Visible') { Invoke-ValidateAll }
        else { $script:Validated = $false }
        if ($dirty) { Set-Status 'Файлы личностей изменились на диске; ваша правка в редакторе не сохранена' 'warn' }
        else { Set-Status 'Личности перечитаны с диска' }
        if ($script:GenReady -and $script:Ui.PageGenerate.Visibility -eq 'Visible') { Update-GenBases; Update-GenName; Request-GenPreview }
        return
    }
    if ($script:PresetStamp -and $script:PresetStamp -ne (Get-PresetsStamp)) {
        if ($script:Ui.PagePresets.Visibility -eq 'Visible') { Update-PresetList } else { $script:PresetStamp = '' }
        if ($script:GenReady) { Update-GenFilters; Request-GenPreview }
    }
    if (Update-Running) { Update-List }
    # «Пароли и 2FA»: браузер открыли или закрыли, пароли изменились в браузере — вкладка заново.
    if ($script:Current -and -not $script:PanelDlg -and $script:Ui.PageIdentities.Visibility -eq 'Visible' -and $script:Ui.Tabs.SelectedIndex -eq $TabIx.Secrets) {
        Show-SecretsTab $script:Current
    }
}

# ---- фоновые задачи ---------------------------------------------------
#
# Долгое (проверка прокси, генерация, загрузка движка, установка генератора)
# идёт в скрытом процессе camoufox-task.ps1; окно раз в 0,4 с проверяет его
# журнал и итог. По завершении вызывается функция $OnDone ($итог, $контекст).

$script:Tasks = [ordered]@{}
$TaskDir = Join-Path $env:LOCALAPPDATA 'Camoufox\tmp\tasks'

function Start-BackgroundTask([string]$Key, [string]$Kind, $Request, [string]$OnDone, $Context) {
    if ($script:Tasks.Contains($Key)) { return $false }
    [void][IO.Directory]::CreateDirectory($TaskDir)
    $id = '{0:yyyyMMdd-HHmmss}-{1}' -f (Get-Date), [guid]::NewGuid().ToString('N').Substring(0, 6)
    $base = Join-Path $TaskDir $id
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText("$base.req.json", (ConvertTo-Json -InputObject $Request -Depth 30 -Compress), $utf8)
    [IO.File]::WriteAllText("$base.log", '', $utf8)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Kind {1} -Request "{2}.req.json" -Result "{2}.res.json" -Log "{2}.log"' -f
        (Join-Path $PSScriptRoot 'camoufox-task.ps1'), $Kind, $base)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [Diagnostics.Process]::Start($psi)
    $script:Tasks[$Key] = @{ Key = $Key; Kind = $Kind; Base = $base; Proc = $proc; OnDone = $OnDone; Context = $Context; Started = Get-Date; Last = ''
        Lines = @(); Title = (Get-TaskTitle $Key $Kind $Context $Request); Cancelled = $false }
    Update-TaskIndicators
    return $true
}

# Название операции для панели «Операции».
function Get-TaskTitle([string]$Key, [string]$Kind, $Context, $Request) {
    $n = if ($Request -is [System.Collections.IDictionary] -and $Request['name']) { [string]$Request['name'] } elseif ($Context -is [string]) { $Context } else { '' }
    switch ($Kind) {
        'proxy-check'    { if ($Request['repin']) { return "Перепривязка прокси «$n»" } elseif ($Request['newIp']) { return "Смена IP «$n»" } else { return "Проверка прокси «$n»" } }
        'browser-check'  { return "Проверка браузером «$n»" }
        'account-check'  { return "Проверка учётной записи «$n»" }
        'provider-check' { return 'Проверка поставщика' }
        'batch'          { return "Пакет личностей: $($Request['count']) по «$($Request['account'])»" }
        'generate'       { return "Создание личности «$n»" }
        'tunnel-check'   { if ($n) { return "Проверка туннеля «$n»" } else { return 'Проверка всех туннелей' } }
        'tunnel-subscription' { return "Загрузка подписки «$n»" }
        'releases'       { return 'Релизы движка на GitHub' }
        'engine'         { if ($Context -is [System.Collections.IDictionary] -and $Context['Title']) { return [string]$Context['Title'] } else { return 'Движок' } }
        'runtime'        { if ($Context -is [System.Collections.IDictionary] -and $Context['Title']) { return [string]$Context['Title'] } else { return 'Установка генератора' } }
        'update-check'   { return 'Проверка обновлений лаунчера' }
        'identity-export' { return "Экспорт «$n» для переноса" }
        'identity-import' { return "Импорт личности$(if ($n) { " «$n»" })" }
        'self-update'    { return 'Обновление лаунчера' }
        default          { return $Kind }
    }
}

# Ход по журналу задачи: «3/10», «3 из 10» или «45%» в последних строках. $null — неизвестен.
function Get-TaskProgress($Task) {
    foreach ($line in @($Task.Lines)[-1..-([math]::Min(6, @($Task.Lines).Count))]) {
        if (-not $line) { continue }
        if ($line -match '(\d+(?:[.,]\d+)?)\s*%') { $v = [double]($Matches[1] -replace ',', '.'); if ($v -le 100) { return $v } }
        if ($line -match '\b(\d+)\s*(?:/|из)\s*(\d+)\b' -and [int]$Matches[2] -gt 0 -and [int]$Matches[1] -le [int]$Matches[2]) { return 100.0 * [int]$Matches[1] / [int]$Matches[2] }
    }
    return $null
}

# «Прервать»: пакет — сначала мягко (после текущей личности), повторно — сразу;
# остальное — сразу, вместе с дочерними процессами. Обновление лаунчера не прерывается.
function Stop-TaskUi([string]$Key) {
    $t = $script:Tasks[$Key]
    if (-not $t) { return }
    if ($t.Kind -eq 'self-update') { Set-Status 'Обновление лаунчера прерывать нельзя: файлы заменяются' 'warn'; return }
    if ($t.Kind -eq 'batch' -and -not $t.StopRequested) { Stop-ProxyBatchUi; Show-TasksPanel; return }
    $t.Cancelled = $true
    Stop-BackgroundTask $Key
    Set-Status "$($t.Title): прервано" 'warn'
}

$script:TaskHistory = New-Object System.Collections.ArrayList   # завершённые за сеанс окна (новые сверху)

function Format-TaskDuration([TimeSpan]$Span) {
    if ($Span.TotalMinutes -ge 1) { return '{0} мин {1} с' -f [int][math]::Floor($Span.TotalMinutes), $Span.Seconds }
    return '{0} с' -f [int]$Span.TotalSeconds
}

function Show-TasksPanel {
    $panel = $script:Ui.TasksPanel
    $panel.Children.Clear()
    if (-not $script:Tasks.Count -and -not $script:TaskHistory.Count) { [void]$panel.Children.Add((New-Text 'Операций в этом сеансе окна не было.' 'DimBrush' 12.5)); return }
    foreach ($t in @($script:Tasks.Values)) {
        $rows = @()
        $head = New-Object System.Windows.Controls.DockPanel
        $btns = New-Object System.Windows.Controls.StackPanel
        $btns.Orientation = 'Horizontal'
        [System.Windows.Controls.DockPanel]::SetDock($btns, 'Right')
        $log = New-Button 'Журнал' ([string][char]0xE8A5) { param($p) Open-TaskLog $p } "$($t.Base).log" 'BtnGhost'
        $log.Margin = '0,0,4,0'
        [void]$btns.Children.Add($log)
        if ($t.Kind -ne 'self-update') {
            $soft = $t.Kind -eq 'batch' -and -not $t.StopRequested
            $stop = New-Button $(if ($soft) { 'Остановить' } else { 'Прервать' }) ([string][char]0xE71A) { param($k) Stop-TaskUi $k } $t.Key 'Btn'
            $stop.ToolTip = if ($soft) { 'Текущая личность создаётся до конца, остальные — нет. Повторное нажатие прерывает сразу' } else { 'Остановить операцию сейчас (процесс завершается вместе с curl и браузером без окна)' }
            [void]$btns.Children.Add($stop)
        }
        [void]$head.Children.Add($btns)
        $title = New-Text ("$($t.Title) · $(Format-TaskDuration ((Get-Date) - $t.Started))") 'TextBrush' 13 -Bold
        $title.VerticalAlignment = 'Center'
        $title.TextTrimming = 'CharacterEllipsis'
        [void]$head.Children.Add($title)
        $rows += $head
        $bar = New-Object System.Windows.Controls.ProgressBar
        $bar.Height = 5; $bar.Margin = '0,8,0,6'; $bar.BorderThickness = 0
        $bar.Background = Get-Brush 'LineBrush'; $bar.Foreground = Get-Brush 'AccentBrush'
        $p = Get-TaskProgress $t
        if ($null -ne $p) { $bar.Value = $p } else { $bar.IsIndeterminate = $true }
        $rows += $bar
        if ($t.StopRequested) { $rows += New-Text 'Остановка после текущего шага…' 'WarnBrush' 12 }
        $lines = @($t.Lines | Select-Object -Last 8)
        if ($lines.Count) { foreach ($l in $lines) { $x = New-Text $l 'DimBrush' 11.5 -Mono; $x.TextWrapping = 'Wrap'; $rows += $x } }
        else { $rows += New-Text 'Запуск…' 'DimBrush' 12 }
        [void]$panel.Children.Add((New-Card '' $rows))
    }
    if ($script:TaskHistory.Count) {
        $h = New-Text 'Завершённые' 'DimBrush' 12 -Bold
        $h.Margin = '0,4,0,6'
        [void]$panel.Children.Add($h)
        foreach ($e in @($script:TaskHistory | Select-Object -First 12)) {
            $line = New-Object System.Windows.Controls.DockPanel
            $line.Margin = '0,0,0,4'
            $log = New-Button 'Журнал' ([string][char]0xE8A5) { param($p) Open-TaskLog $p } $e.Log 'BtnGhost'
            $log.Padding = '6,1,6,2'
            [System.Windows.Controls.DockPanel]::SetDock($log, 'Right')
            [void]$line.Children.Add($log)
            $mark = if ($e.Cancelled) { '■' } elseif ($e.Ok) { '✓' } else { '✕' }
            $text = New-Text ('{0} {1} {2} · {3}{4}' -f $e.Finished.ToString('HH:mm:ss'), $mark, $e.Title, $e.Duration, $(if ($e.Error) { " · $($e.Error)" })) $(if ($e.Cancelled) { 'WarnBrush' } elseif ($e.Ok) { 'TextBrush' } else { 'ErrBrush' }) 12
            $text.TextWrapping = 'NoWrap'
            $text.TextTrimming = 'CharacterEllipsis'
            $text.ToolTip = $text.Text
            $text.VerticalAlignment = 'Center'
            [void]$line.Children.Add($text)
            [void]$panel.Children.Add($line)
        }
    }
}

function Open-TasksPanel {
    Show-TasksPanel
    # По правому краю строки состояния, над кнопкой «Операции» (ширина панели 620 + поля).
    $script:Ui.TasksPopup.HorizontalOffset = [math]::Max(0, $script:Ui.StatusBar.ActualWidth - 640)
    $script:Ui.TasksPopup.IsOpen = $true
}

function Test-TaskRunning([string]$Key) { return $script:Tasks.Contains($Key) }

function Get-TaskLastLine([string]$Key) {
    $t = $script:Tasks[$Key]
    if (-not $t) { return '' }
    return $t.Last
}

function Stop-BackgroundTask([string]$Key) {
    $t = $script:Tasks[$Key]
    if (-not $t) { return }
    # Вместе с дочерними процессами (powershell -> curl).
    try { & taskkill.exe /T /F /PID $t.Proc.Id 2>$null | Out-Null } catch { }
}

# Мягкая остановка: задача сама проверяет файл <задача>.stop между шагами
# (пакет личностей — между личностями). $true, если запрос записан.
function Request-TaskStop([string]$Key) {
    $t = $script:Tasks[$Key]
    if (-not $t) { return $false }
    try { [IO.File]::WriteAllText("$($t.Base).stop", '') } catch { return $false }
    $t.StopRequested = $true
    return $true
}

function Test-TaskStopRequested([string]$Key) { $t = $script:Tasks[$Key]; return [bool]($t -and $t.StopRequested) }

function Update-BackgroundTasks {
    if (-not $script:Tasks.Count) { return }
    $changed = $false
    foreach ($key in @($script:Tasks.Keys)) {
        $t = $script:Tasks[$key]
        try {
            $lines = [IO.File]::ReadAllLines("$($t.Base).log", [Text.Encoding]::UTF8)
            $last = @($lines | Where-Object { $_.Trim() })
            if ($last.Count -and $last[-1] -ne $t.Last) { $t.Last = $last[-1]; $t.Lines = @($last | Select-Object -Last 40); $changed = $true }
        } catch { }
        if (-not $t.Proc.HasExited) { continue }
        $script:Tasks.Remove($key)
        $result = $null
        if ($t.Cancelled) { $result = @{ ok = $false; error = 'прервано кнопкой «Прервать»' } }
        else {
            try { $result = ConvertTo-DeepHashtable (ConvertFrom-Json ([IO.File]::ReadAllText("$($t.Base).res.json", [Text.Encoding]::UTF8))) }
            catch { $result = @{ ok = $false; error = $(if ($t.Last) { "прервано: $($t.Last)" } else { 'задача прервана' }) } }
        }
        $result['log'] = "$($t.Base).log"
        $script:TaskHistory.Insert(0, [pscustomobject]@{
            Title = $t.Title; Ok = [bool]$result['ok']; Cancelled = [bool]$t.Cancelled; Error = $(if (-not $result['ok']) { (([string]$result['error']) -split "`r?`n")[0] } else { '' })
            Duration = (Format-TaskDuration ((Get-Date) - $t.Started)); Finished = Get-Date; Log = "$($t.Base).log"
        })
        while ($script:TaskHistory.Count -gt 30) { $script:TaskHistory.RemoveAt($script:TaskHistory.Count - 1) }
        foreach ($ext in '.req.json', '.res.json', '.stop') { Remove-Item -LiteralPath "$($t.Base)$ext" -Force -ErrorAction SilentlyContinue }
        if ($t.OnDone) { Invoke-Safe { & $t.OnDone $result $t.Context } }
        $changed = $true
    }
    if ($changed) { Update-TaskIndicators }
}

# Что показать, пока задачи идут: карточки разделов перерисовываются.
function Update-TaskIndicators {
    $ui = $script:Ui
    # Строка состояния: индикатор и число операций; открытая панель — заново.
    $count = $script:Tasks.Count
    if ($count) {
        $ui.BtnTasks.Visibility = 'Visible'
        $first = @($script:Tasks.Values)[0]
        $p = Get-TaskProgress $first
        $ui.TasksProgress.Visibility = 'Visible'
        if ($null -ne $p) { $ui.TasksProgress.IsIndeterminate = $false; $ui.TasksProgress.Value = $p } else { $ui.TasksProgress.IsIndeterminate = $true }
        $ui.TasksText.Text = if ($count -eq 1) { $first.Title } else { "Операций: $count" }
        $ui.BtnTasks.ToolTip = (@($script:Tasks.Values | ForEach-Object { "$($_.Title): $($_.Last)" }) -join "`n") + "`nЩелчок — ход, журнал и «Прервать»"
    } elseif ($script:TaskHistory.Count) {
        $ui.BtnTasks.Visibility = 'Visible'
        $ui.TasksProgress.IsIndeterminate = $false
        $ui.TasksProgress.Visibility = 'Collapsed'
        $ui.TasksText.Text = 'Операции'
        $ui.BtnTasks.ToolTip = 'Завершённые операции этого сеанса: итог и журнал'
    } else { $ui.BtnTasks.Visibility = 'Collapsed' }
    if ($ui.TasksPopup.IsOpen) { Show-TasksPanel }
    $engineBusy = @($script:Tasks.Keys | Where-Object { $_ -like 'engine*' -or $_ -eq 'runtime' }).Count
    $ui.NavEngineText.Text = if ($engineBusy) { 'Движок · идёт…' } else { 'Движок' }
    if ($ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
    # Пакет: строка хода работы в карточке, без перерисовки полей.
    if ($script:Tasks.Contains('batch') -and $script:PxBatchStatus) { $script:PxBatchStatus.Text = Get-TaskLastLine 'batch' }
    if ($ui.PageGenerate.Visibility -eq 'Visible' -and $script:GenMode -eq 'camou') { Show-CamouPanel; Update-GenCreateState }
    if ($ui.PageIdentities.Visibility -eq 'Visible' -and $script:Current -and $ui.Tabs.SelectedIndex -eq $TabIx.Overview) {
        $name = $script:Current.Name
        if ($script:Tasks.Contains("proxy:$name") -or $script:Tasks.Contains("browser:$name") -or $script:ProxyResults.Contains($name)) { Show-Overview $script:Current }
    }
}

# Подробный журнал задачи — в Блокноте.
function Open-TaskLog([string]$Path) { if ($Path -and (Test-Path -LiteralPath $Path)) { Start-Process notepad.exe -ArgumentList ('"' + $Path + '"') } }

# ---- прокси личности --------------------------------------------------

$script:ProxyResults = @{}   # имя -> итог последней проверки в этом окне

function New-ProxyCard($s) {
    $name = $s.Name
    $rows = @()
    $tone = ''
    $buttons = New-Object System.Windows.Controls.WrapPanel
    $buttons.Margin = '0,8,0,0'
    $afterButtons = @()
    $running = Test-TaskRunning "proxy:$name"
    if ($s.ProxyRef) {
        # Ротируемый прокси через учётную запись: IP новый при каждом подключении, сохраняются
        # страна, провайдер и район (привязка).
        $ref = $s.ProxyRef
        $acc = (Read-ProxyAccounts).Accounts[$ref.Account]
        $rows += @{ K = 'Учётная запись'; V = ('{0}{1}' -f $ref.Account, $(if ($acc -and $acc.Server) { " · $($acc.Server)" } else { '' })) }
        $rows += @{ K = 'Фильтр'; V = $(if ($ref.Values.Count) { (@($ref.Values.Keys | ForEach-Object { "$_=$($ref.Values[$_])" }) -join ' ') } else { 'нет (любой IP учётной записи)' }); Mono = $true }
        $learned = @(@($ref.Learned) | Where-Object { $ref.Values.Contains($_) })
        if ($learned.Count) {
            $what = @($learned | ForEach-Object { switch ($_) { 'asn' { "провайдер AS$($ref.Values['asn'])" } 'state' { "регион $($ref.Values['state'])" } default { "$_=$($ref.Values[$_])" } } })
            $rows += @{ K = 'Закреплено'; V = (($what -join ', ') + ' — автопривязка по первому IP') }
        } elseif (-not $s.ProxyPin -and (Read-ProxyAccounts).Options['autoPin']) {
            $rows += @{ K = 'Закреплено'; V = 'пока ничего: провайдер и регион возьмутся с первого удачного IP' }
        }
        $rows += @{ K = 'Сеанс'; V = $(if ($ref.SessionId) { "$(if ($s.Proxy) { $s.Proxy.Label } else { Get-ProxySessionLabel $ref.SessionId $ref.N }) (подключение № $($ref.N))" } else { 'метка появится при первой проверке' }); Mono = $true }
        $pinText = if ($s.ProxyPin) { Format-ProxyPin $s.ProxyPin (Read-ProxyAccounts).Options['radiusKm'] } else { 'ещё нет — запомнится при первой удачной проверке' }
        $rows += @{ K = 'Привязка'; V = $pinText }
        if ($s.ProxyRefError) { $rows += New-Text $s.ProxyRefError 'ErrBrush' 12.5; $tone = 'err' }
        $journal = @(Get-IdentityProxyJournal $name $ref.SessionId 5)
        $lastOk = @($journal | Where-Object { $_.ok }) | Select-Object -First 1
        $rows += @{ K = 'Последний IP'; V = $(if ($lastOk) { '{0} · {1}{2}' -f $lastOk.ip, $(if ($lastOk.asn) { "AS$($lastOk.asn) " }), $lastOk.t } else { 'ещё не было' }); Mono = $true }
        if ($running) { $rows += New-Text ('Проверка… ' + (Get-TaskLastLine "proxy:$name")) 'DimBrush' 12 }
        $btn = New-Button $(if ($running) { 'Проверка…' } else { 'Проверить прокси' }) ([string][char]0xE9D9) { param($n) Start-ProxyCheck $n } $name 'BtnPrimary'
        $btn.IsEnabled = -not $running
        $btn.ToolTip = 'Подбирает IP так же, как перед запуском: метка сеанса, страна, пояс, провайдер, расстояние до привязки, журнал IP'
        $btn.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($btn)
        $newIp = New-Button 'Сменить IP' ([string][char]0xE72C) { param($n) Start-ProxyCheck $n -NewIp } $name
        $newIp.IsEnabled = -not $running
        $newIp.ToolTip = 'Следующая метка сеанса (n + 1) и проверка. Открытый браузер останется на прежнем IP до перезапуска.'
        $newIp.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($newIp)
        $repin = New-Button 'Перепривязать' ([string][char]0xE895) { param($n) Start-ProxyRepin $n } $name
        $repin.IsEnabled = -not $running
        $repin.ToolTip = 'Снять привязку и то, что автопривязка дописала в фильтр (провайдер, регион), и взять заново — по возможности провайдера и регион, которых нет у других личностей. Не найдётся подходящий IP — останется старая привязка.'
        $repin.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($repin)
        $pinBtn = New-Button 'Привязка…' ([string][char]0xE707) { param($n) Edit-IdentityProxyPin $n } $name
        $pinBtn.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($pinBtn)
        $edit = New-Button 'Изменить…' ([string][char]0xE70F) { param($n) Edit-IdentityProxy $n } $name
        $edit.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($edit)
        $accBtn = New-Button 'Учётная запись' ([string][char]0xE77B) { param($a) Open-ProxyAccountPage $a } $ref.Account 'BtnGhost'
        $accBtn.ToolTip = "Учётная запись «$($ref.Account)» в разделе «Прокси»: проверка, изменение, пакет личностей"
        $accBtn.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($accBtn)
        [void]$buttons.Children.Add((New-Button 'Убрать' ([string][char]0xE711) { param($n) Remove-IdentityProxyUi $n } $name 'BtnGhost'))
        # Журнал — под кнопками (их добавляет общий код ниже).
        if ($journal.Count) {
            $head = New-Text 'Журнал IP (новые сверху)' 'DimBrush' 12
            $head.Margin = '0,6,0,2'
            $afterButtons += $head
            foreach ($e in $journal) {
                $line = '{0} {1} {2}{3}' -f ([string]$e.t).Substring(5, 11), $(if ($e.ok) { '+' } else { '−' }), $(if ($e.ip) { $e.ip } else { '—' }),
                    $(if ($e.ok) { $(if ($e.asn) { " AS$($e.asn)" } else { '' }) } else { " · $($e.why)" })
                $t = New-Text $line $(if ($e.ok) { 'TextBrush' } else { 'DimBrush' }) 12 -Mono
                $t.ToolTip = [string]$e.why
                $afterButtons += $t
            }
        }
    } elseif ($s.Proxy -or $s.Tunnel) {
        $rows += @{ K = 'Адрес'; V = $s.ProxyText; Mono = $true }
        if ($s.Tunnel) {
            # Туннель: локальный порт ядра sing-box поверх ссылки VPN-сервиса.
            $tun = (Read-Tunnels).Tunnels[$s.Tunnel]
            if ($tun -and -not $tun.Errors.Count) {
                $rows += @{ K = 'Туннель'; V = ('{0} · {1} · {2}:{3} · локальный порт {4}{5}' -f $tun.Name, $tun.Kind, $tun.Server, $tun.ServerPort, $tun.Port, $(if ($tun.Title) { " · $($tun.Title)" })) }
                if ($s.ProxyText -notlike 'tunnel:*') {
                    $rows += New-Text "Задан адресом локального порта туннеля «$($tun.Name)». «Изменить…» → «Сохранить» запишет tunnel:$($tun.Name): ссылка по имени не зависит от номера порта." 'DimBrush' 12
                }
                $others = @(Get-TunnelUsers $s.Tunnel | Where-Object { $_ -ne $name })
                if ($others.Count) { $rows += New-Text "На этом туннеле также $(Format-IdentityNameList $others): IP выхода общий, сайты могут связать эти личности" 'WarnBrush' 12.5; $tone = 'warn' }
            }
            if ($s.ProxyRefError) { $rows += New-Text $s.ProxyRefError 'ErrBrush' 12.5; $tone = 'err' }
        } else {
            $rows += @{ K = 'Логин'; V = $(if ($s.Proxy.Username) { 'есть, передаёт расширение лаунчера' } else { 'без логина' }) }
        }
        $check = $s.ProxyCheck
        if ($check) { $rows += @{ K = 'Проверен'; V = ('{0} · выход {1}{2}' -f $check['checked'], $check['ip'], $(if ($check['country']) { ", $($check['country'])" } else { '' })) } }
        else { $rows += @{ K = 'Проверен'; V = 'ещё нет' } }
        # Журнал IP: проверки и запуски браузера (новые сверху).
        $journal = @(Get-IpLog $name '' 0 5)
        if ($journal.Count) {
            $head = New-Text 'Журнал IP (новые сверху)' 'DimBrush' 12
            $head.Margin = '0,6,0,2'
            $afterButtons += $head
            foreach ($e in $journal) {
                $place = (@($e.city, $e.cc) | Where-Object { $_ }) -join ', '
                $line = '{0} {1} {2}{3}' -f ([string]$e.t).Substring(5, 11), $(if ($e.ok) { '+' } else { '−' }), $(if ($e.ip) { $e.ip } else { '—' }),
                    $(if ($e.ok) { $(if ($e.asn) { " AS$($e.asn)" } else { '' }) + $(if ($place) { " · $place" } else { '' }) } else { " · $($e.why)" })
                $t = New-Text $line $(if ($e.ok) { 'TextBrush' } else { 'DimBrush' }) 12 -Mono
                $t.ToolTip = $(if ($e.ok) { [string]$e.org } else { [string]$e.why })
                $afterButtons += $t
            }
        }
        $webrtc = if ($s.Config['webrtc:ipv4']) { $s.Config['webrtc:ipv4'] } elseif ($s.Config['webrtc:ipv6']) { $s.Config['webrtc:ipv6'] } else { $null }
        $rows += @{ K = 'WebRTC'; V = $(if ($webrtc) { "включён, адрес $webrtc" } else { 'включён, адрес не задан — проверьте прокси' }) }
        if (-not $webrtc) { $tone = 'warn' }
        $running = Test-TaskRunning "proxy:$name"
        $btn = New-Button $(if ($running) { 'Проверка…' } else { 'Проверить прокси' }) ([string][char]0xE9D9) { param($n) Start-ProxyCheck $n } $name 'BtnPrimary'
        $btn.IsEnabled = -not $running -and [bool]$s.Proxy
        $btn.ToolTip = 'Адрес выхода через прокси, страна, пояс и координаты по базе GeoIP'
        $btn.Margin = '0,0,8,0'
        [void]$buttons.Children.Add($btn)
        $edit = New-Button 'Изменить…' ([string][char]0xE70F) { param($n) Edit-IdentityProxy $n } $name
        $edit.Margin = '0,0,8,0'
        [void]$buttons.Children.Add($edit)
        if ($s.Tunnel) {
            $tunBtn = New-Button 'Туннели' ([string][char]0xE71B) { Open-ProxyTunnelsPage } $null 'BtnGhost'
            $tunBtn.ToolTip = 'Туннели в разделе «Прокси»: ссылки VPN-сервиса, ядро sing-box, проверка'
            $tunBtn.Margin = '0,0,8,0'
            [void]$buttons.Children.Add($tunBtn)
        }
        [void]$buttons.Children.Add((New-Button 'Убрать' ([string][char]0xE711) { param($n) Remove-IdentityProxyUi $n } $name 'BtnGhost'))
    } else {
        $rows += 'Нет: браузер подключается напрямую (или через VPN машины). WebRTC выключен.'
        $set = New-Button 'Задать прокси…' ([string][char]0xE710) { param($n) Edit-IdentityProxy $n } $name
        $set.Margin = '0,0,8,0'
        [void]$buttons.Children.Add($set)
        $accBtn = New-Button 'Учётные записи' ([string][char]0xE77B) { Open-ProxyAccountPage '' } $null 'BtnGhost'
        $accBtn.ToolTip = 'Учётные записи поставщиков ротируемых прокси — раздел «Прокси»: добавление, проверка, пакет личностей'
        [void]$buttons.Children.Add($accBtn)
    }
    if ($s.ProxyRef -or $s.Proxy) {
        # Проверка браузером: открывает ли сам браузер личности страницы через прокси.
        $bRunning = Test-TaskRunning "browser:$name"
        $bc = $s.BrowserCheck
        $bText = if ($bRunning) { 'проверка… ' + (Get-TaskLastLine "browser:$name") }
                 elseif (-not $bc) { 'не проверялся' }
                 elseif ($bc['ok']) { "$($bc['date']) · страницы открываются$(if ($bc['ip']) { ", выход $($bc['ip'])" })" }
                 else { "$($bc['date']) · НЕ открыл страницы: $($bc['error'])" }
        $rows += @{ K = 'Браузер'; V = $bText }
        if ($bc -and $bc['ok'] -eq $false -and $tone -ne 'err') { $tone = 'warn' }
        $bBtn = New-Button $(if ($bRunning) { 'Проверка браузера…' } else { 'Проверить браузер' }) ([string][char]0xE774) { param($n) Start-BrowserCheck $n } $name
        $bBtn.IsEnabled = -not $bRunning -and -not $running
        $bBtn.ToolTip = 'Запустить личность без окна на временном профиле и открыть ipify и Google через её прокси (15–30 с). Настоящий профиль браузера не трогается.'
        $bBtn.Margin = '0,0,8,6'
        $buttons.Children.Insert([math]::Min(1, $buttons.Children.Count), $bBtn)
    }
    # Сайты проверки IP: запуск личности в её профиле с 2ip.io и BrowserLeaks во вкладках.
    $sitesBtn = New-Button 'Сайты проверки IP' ([string][char]0xE909) { param($b) Start-CheckSites $b } $null
    $sitesBtn.Tag.Argument = $sitesBtn
    $sitesBtn.Margin = '0,0,8,6'
    if ($script:Running[$name]) {
        $sitesBtn.IsEnabled = -not $s.Errors.Count
        $sitesBtn.ToolTip = 'Браузер открыт: сайты проверки IP (2ip.io, BrowserLeaks) откроются в нём новыми вкладками'
    } else {
        $sitesBtn.IsEnabled = -not $s.Errors.Count -and -not $running
        $sitesBtn.ToolTip = 'Запустить личность, как кнопка «Запустить», с сайтами проверки IP во вкладках: адрес выхода, страна, провайдер и WebRTC так, как их видят сайты. В журнал прогрева не записывается.'
    }
    $buttons.Children.Insert([math]::Min($(if ($s.ProxyRef -or $s.Proxy) { 2 } else { 1 }), $buttons.Children.Count), $sitesBtn)
    # Идёт проверка прокси или браузером — «Прервать» рядом.
    foreach ($tk in "proxy:$name", "browser:$name") {
        if (-not (Test-TaskRunning $tk)) { continue }
        $stopBtn = New-Button 'Прервать проверку' ([string][char]0xE71A) { param($k) Stop-TaskUi $k } $tk 'BtnGhost'
        $stopBtn.Margin = '0,0,8,6'
        $stopBtn.ToolTip = 'Остановить проверку сейчас; ход и журнал — кнопка «Операции» в строке состояния'
        $buttons.Children.Insert(0, $stopBtn)
    }
    if ($s.ProxyRef -or $s.Proxy -or $s.Tunnel) {
        $logBtn = New-Button 'Журнал IP' ([string][char]0xE81C) { param($n) Open-IpJournal $n '' } $name 'BtnGhost'
        $logBtn.ToolTip = 'Все адреса выхода этой личности по датам: провайдер, город, смена адреса (раздел «Прокси», вкладка «Журнал IP»)'
        $logBtn.Margin = '0,0,8,6'
        [void]$buttons.Children.Add($logBtn)
    }
    $rows += $buttons
    $rows += $afterButtons

    $r = $script:ProxyResults[$name]
    if ($r) {
        $rows += New-Text ' ' 'DimBrush' 4
        if (-not $r['ok']) {
            $rows += New-Text ('Проверка не прошла: ' + $r['error']) 'ErrBrush' 12.5
            $tone = 'err'
        } else {
            $d = $r['data']
            $rows += @{ K = 'Выход'; V = ('{0} · {1} мс' -f $d['Ip'], $d['Ms']); Mono = $true }
            if ($d['IsRef']) {
                $i = $d['Info']
                $rows += @{ K = 'Провайдер'; V = $(if ($null -ne $i['Asn']) { "AS$($i['Asn']) $($i['AsnOrg'])$(if ($i['AsnSource'] -eq 'ip-api') { ' (по ip-api)' })" } else { 'не определился' }) }
                $flags = @()
                $place = @(@($i['City'], $i['Region']) | Where-Object { $_ } | Select-Object -Unique)
                if ($place.Count) { $flags += "ip-api: $($place -join ', ')" }
                if ($i['Mobile']) { $flags += 'мобильный' }
                if ($i['Hosting']) { $flags += 'дата-центр' }
                if ($flags.Count) { $rows += @{ K = 'Онлайн'; V = ($flags -join ' · ') } }
                if ($d['PinCreated']) { $rows += New-Text ($(if ($d['Repinned']) { 'Перепривязано: ' } else { 'Привязка запомнена: ' }) + $d['Pin']) 'OkBrush' 12.5 }
                $learnedNow = $d['Learned']
                if ($learnedNow -is [System.Collections.IDictionary] -and $learnedNow.Count) {
                    $rows += New-Text ('В фильтр дописано: ' + (@($learnedNow.Keys | ForEach-Object { "$_=$($learnedNow[$_])" }) -join ' ') + ' — логин с ними со следующего подключения') 'OkBrush' 12.5
                }
                foreach ($w in @($d['Warnings'] | Where-Object { $_ })) { $rows += New-Text "! $w" 'WarnBrush' 12.5 }
                # Провайдер и регион совпали с другой личностью — предложить взять ещё раз.
                if (@($d['Owners'] | Where-Object { $_ }).Count -and -not $d['Repinned']) {
                    $again = New-Button 'Взять другие провайдера и регион' ([string][char]0xE895) { param($n) Start-ProxyCheck $n -Repin } $name
                    $again.ToolTip = 'То же, что «Перепривязать»: новый IP, по возможности с провайдером и регионом, которых нет у других личностей'
                    $again.Margin = '0,4,0,4'
                    $again.HorizontalAlignment = 'Left'
                    $rows += $again
                }
                if (@($d['Attempts']).Count -gt 1) { foreach ($a in @($d['Attempts'])) { $rows += @{ NoLabel = $true; V = "· $a"; Mono = $true } } }
            } else {
                # База адресов: этот выход уже был у другой личности или туннеля.
                foreach ($w in @($d['Warnings'] | Where-Object { $_ })) { $rows += New-Text "! $w" 'WarnBrush' 12.5; if ($tone -ne 'err') { $tone = 'warn' } }
            }
            if ($d['Geo']) {
                $g = $d['Geo']
                $rows += @{ K = 'Страна, пояс'; V = ('{0} · {1}' -f $g['country'], $g['timezone']) }
                $rows += @{ K = 'Координаты'; V = ('{0}, {1}' -f $g['latitude'], $g['longitude']) }
            } elseif ($d['GeoError']) { $rows += @{ K = 'GeoIP'; V = $d['GeoError'] } }
            $diff = @($d['Diff'] | Where-Object { $_ })
            if ($diff.Count) {
                $rows += New-Text 'Расходится с личностью:' 'WarnBrush' 12.5
                foreach ($line in $diff) { $rows += @{ NoLabel = $true; V = "· $line"; Mono = $true } }
                $apply = New-Button 'Применить к личности' ([string][char]0xE74E) { param($n) Start-ProxyApply $n } $name 'BtnPrimary'
                $apply.ToolTip = $(if ($d['IsRef']) { 'Пояс и координаты — по выходу прокси (адрес WebRTC лаунчер задаёт при каждом запуске). Язык не меняется.' } else { 'Пояс, координаты и WebRTC-адрес — по выходу прокси. Язык не меняется.' })
                $apply.Margin = '0,6,0,0'
                $apply.HorizontalAlignment = 'Left'
                $rows += $apply
                if ($tone -ne 'err') { $tone = 'warn' }
            } else {
                $rows += New-Text $(if ($d['IsRef']) { 'IP подходит: страна, пояс, провайдер и район — как в привязке.' } else { 'Пояс, координаты и WebRTC совпадают с выходом прокси.' }) 'OkBrush' 12.5
            }
        }
    }
    return New-Card 'Прокси' $rows $tone
}

function Start-ProxyCheck([string]$Name, [switch]$NewIp, [switch]$Repin) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON: проверка пишет метку сеанса в личность' 'warn'; return }
    $script:ProxyResults.Remove($Name)
    if (Start-BackgroundTask "proxy:$Name" 'proxy-check' @{ name = $Name; newIp = [bool]$NewIp; repin = [bool]$Repin } 'Complete-ProxyCheck' $Name) {
        Set-Status $(if ($Repin) { "«$Name»: перепривязка — поиск IP с другими провайдером и регионом…" } elseif ($NewIp) { "«$Name»: следующая метка сеанса…" } else { "Проверка прокси «$Name»…" })
        if ($script:Current -and $script:Current.Name -eq $Name) { Show-Overview $script:Current }
    }
}

# «Проверить браузер»: личность без окна открывает страницы через свой прокси.
function Start-BrowserCheck([string]$Name) {
    if ($script:Running[$Name]) { Set-Status "«$Name» сейчас открыта: закройте браузер и проверьте снова" 'warn'; return }
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON: проверка пишет итог в личность' 'warn'; return }
    if (Start-BackgroundTask "browser:$Name" 'browser-check' @{ name = $Name } 'Complete-BrowserCheck' $Name) {
        Set-Status "«$Name»: проверка, открывает ли браузер страницы через прокси…"
        if ($script:Current -and $script:Current.Name -eq $Name) { Show-Overview $script:Current }
    }
}

function Complete-BrowserCheck($Result, $Name) {
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { $Name })
    if (-not $Result['ok']) { Set-Status "«$Name»: проверка браузером не прошла: $($Result['error'])" 'err'; return }
    $d = $Result['data']
    if ($d['Ok']) { Set-Status "«$Name»: браузер открывает страницы через прокси$(if ($d['Ip']) { ", выход $($d['Ip'])" })" 'ok' }
    else { Set-Status "«$Name»: браузер НЕ открыл страницы: $($d['Error'])" 'err' }
}

# «Перепривязать»: снять привязку и дописанное автопривязкой, взять заново.
function Start-ProxyRepin([string]$Name) {
    $s = Get-ProfileSummary (Get-IdentityPath $Name)
    if ($s.ProxyPin) {
        $answer = Show-Dialog -Title "Перепривязать «$Name»?" -Buttons @('Перепривязать', 'Отмена') `
            -Message ("Сейчас: $(Format-ProxyPin $s.ProxyPin (Read-ProxyAccounts).Options['radiusKm']).`n" +
                      'Лаунчер возьмёт новый IP только по стране (и тому, что вы задали в фильтре сами), запомнит его провайдера и регион и будет сохранять их дальше. По возможности — не те, что у других личностей. Не найдётся подходящий IP — останется старая привязка.')
        if ($answer.Index -ne 0) { return }
    }
    Start-ProxyCheck $Name -Repin
}

# Проверка перед запуском закончилась: удача — запуск с этим сеансом.
function Complete-ProxyLaunch($Result, $Name) {
    $script:ProxyResults[$Name] = $Result
    # Проверка могла записать в личность метку сеанса и привязку; выбор в списке не трогаем.
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { $Name })
    if (-not $Result['ok']) {
        Set-Status "«$Name» не запущена: $(($Result['error'] -split "`r?`n")[0])" 'err'
        return
    }
    $d = $Result['data']
    if ($script:Running[$Name]) { Set-Status "«$Name» уже запущена" 'warn'; return }
    $script:WarnLog.Clear()
    try { $session = Get-IdentityProxySession $Name ([int]$d['N']) ([string]$d['Ip']) ([bool]$d['IPv6']) $d['Port'] $d['Values'] }
    catch { Set-Status "«$Name» не запущена: $($_.Exception.Message)" 'err'; return }
    $session | Add-Member -NotePropertyName Info -NotePropertyValue $d['Info']
    $plan = Get-LaunchPlan (Get-IdentityPath $Name) $session
    if ($plan.Summary.Errors.Count) { Set-Status ("«$Name» не запущена: " + $plan.Summary.Errors[0]) 'err'; return }
    foreach ($w in @($d['Warnings'] | Where-Object { $_ })) { [void]$script:WarnLog.Add([string]$w) }
    Start-PlannedIdentity $plan
}

function Complete-ProxyCheck($Result, $Name) {
    $script:ProxyResults[$Name] = $Result
    # Проверка могла записать в личность метку сеанса и привязку; выбор в списке не трогаем.
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { $Name })
    if ($Result['ok']) {
        $d = $Result['data']
        $diff = @($d['Diff'] | Where-Object { $_ }).Count
        $seen = @($d['Seen'] | Where-Object { $_ }).Count
        Set-Status ("Прокси «$Name»: выход $($d['Ip']), $($d['Ms']) мс" + $(if ($diff) { " · расходится с личностью: $diff" } elseif (-not $d['Geo']) { ' · страна не определена, пояс и координаты не проверены' } else { ' · всё совпадает' }) +
            $(if ($seen) { ' · IP уже встречался у других личностей или туннелей' } else { '' })) $(if ($diff -or $seen -or -not $d['Geo']) { 'warn' } else { 'ok' })
    } else { Set-Status "Прокси «$Name» не прошёл проверку: $($Result['error'])" 'err' }
}

function Start-ProxyApply([string]$Name) {
    $r = $script:ProxyResults[$Name]
    if (-not $r -or -not $r['ok']) { return }
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $saved = Set-IdentityFromProxyCheck $Name ([pscustomobject]@{ Ip = $r['data']['Ip']; IPv6 = [bool]$r['data']['IPv6']; Geo = $r['data']['Geo'] })
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    $script:ProxyResults.Remove($Name)
    Import-Summaries $Name
    Set-Status "«$Name»: пояс, координаты и WebRTC взяты по выходу прокси" 'ok'
}

function Edit-IdentityProxy([string]$Name) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $s = Get-ProfileSummary (Get-IdentityPath $Name)
    $current = ''
    if ($s.ProxyRef) { $current = Format-ProxyRefText $s.ProxyRef }
    elseif ($s.Tunnel) { $current = "tunnel:$($s.Tunnel)" }
    elseif ($s.Proxy) {
        $current = '{0}://' -f $s.Proxy.Scheme
        if ($s.Proxy.Username) { $current += [uri]::EscapeDataString($s.Proxy.Username) + ':' + [uri]::EscapeDataString($s.Proxy.Password) + '@' }
        $current += $(if ($s.Proxy.Host -match ':') { "[$($s.Proxy.Host)]" } else { $s.Proxy.Host }) + ":$($s.Proxy.Port)"
    }
    $accounts = Read-ProxyAccounts
    $have = @($accounts.Accounts.Keys)
    $accText = if ($have.Count) { "Учётные записи: $($have -join ', ') (раздел «Прокси»)." } else { 'Учётных записей пока нет: добавляются в разделе «Прокси» → «Добавить учётную запись».' }
    $tunnels = @((Read-Tunnels).Tunnels.Keys)
    $tunText = if ($tunnels.Count) { "Туннели: $($tunnels -join ', ')." } else { 'Туннелей пока нет: добавляются в разделе «Прокси» → «Туннели…».' }
    $answer = Show-Dialog -Title "Прокси «$Name»" -WithInput -InputText $current -Buttons @('Сохранить', 'Отмена') -ProxyPicker `
        -Message ("Постоянный прокси: socks5://логин:пароль@хост:порт или http://… Без логина — socks5://хост:порт.`n" +
                  "Ротируемый через учётную запись поставщика: @имя_записи и фильтр, например @dataimpulse country=id city=jakarta asn=7713. Тогда IP подбирается перед каждым запуском, а страна, провайдер и район закреплены привязкой. $accText`n" +
                  "Через туннель VPN-сервиса (ссылка vless:// и др.): tunnel:имя, например tunnel:nl, — или кнопка «Выбрать туннель или учётную запись…». Адрес socks5://127.0.0.1:порт туннеля тоже принимается и записывается как tunnel:имя. $tunText") `
        -Validate { param($text) if (-not $text.Trim()) { return '' }; return (Test-ProxyInputText $text) }
    if ($answer.Index -ne 0) { return }
    $saved = Set-IdentityProxy $Name $answer.Text
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    $script:ProxyResults.Remove($Name)
    Import-Summaries $Name
    Set-Status "«$Name»: прокси сохранён — проверьте его кнопкой «Проверить прокси»" 'ok'
}

# Привязка ротируемого прокси: правка текстом, пусто — сбросить (запомнится заново).
function Edit-IdentityProxyPin([string]$Name) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $s = Get-ProfileSummary (Get-IdentityPath $Name)
    $answer = Show-Dialog -Title "Привязка прокси «$Name»" -WithInput -InputText (Format-ProxyPinText $s.ProxyPin) -Buttons @('Сохранить', 'Отмена') `
        -Message ("Что сохраняется между подключениями, хотя IP каждый раз новый: country=ID (страна), asn=7713 или asn=4775,132199 (провайдер), near=широта,долгота и radius=км (район: так надёжнее названия города — GeoIP путает, например, Кесон-Сити и Макати), tz=Asia/Jakarta (пояс), region=West_Java и city=Jakarta (подписи; регион ещё и для разнесения личностей).`n" +
                  'Пусто — сбросить: привязка (и то, что автопривязка дописала в фильтр) запомнится заново при следующей удачной проверке.') `
        -Validate { param($text) if (-not $text.Trim()) { return $null }; try { [void](ConvertFrom-ProxyPinText $text.Trim()); return $null } catch { return $_.Exception.Message } }
    if ($answer.Index -ne 0) { return }
    $saved = Set-IdentityProxyPin $Name $answer.Text
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    $script:ProxyResults.Remove($Name)
    Import-Summaries $Name
    Set-Status $(if ($answer.Text.Trim()) { "«$Name»: привязка сохранена" } else { "«$Name»: привязка сброшена, запомнится при следующей проверке" }) 'ok'
}

# Раздел «Прокси» с выбранной учётной записью ('' — как было). Учётных записей
# нет — сразу форма добавления.
function Open-ProxyAccountPage([string]$Account) {
    $script:ProxyMode = 'view'
    if ($script:Ui.NavProxy.IsChecked) { Update-ProxyAccountList $Account }
    else {
        $script:Ui.NavProxy.IsChecked = $true
        if ($Account) { Update-ProxyAccountList $Account }
    }
    if (-not $script:Ui.ProxyAccList.SelectedItem) { Open-ProxyForm '' }
    elseif ($Account -and $script:Ui.ProxyAccList.SelectedItem.Name -ne $Account) { Set-Status "Учётной записи «$Account» нет в presets\proxy-accounts.json" 'warn' }
}

function Remove-IdentityProxyUi([string]$Name) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $answer = Show-Dialog -Title "Убрать прокси у «$Name»?" -Buttons @('Убрать', 'Отмена') -Danger `
        -Message 'Браузер этой личности пойдёт напрямую (или через VPN машины), WebRTC выключится. Пояс, координаты и webrtc:ipv4 в личности останутся — поправьте их сами, если нужно. Привязка прокси удаляется, журнал IP остаётся.'
    if ($answer.Index -ne 0) { return }
    $saved = Set-IdentityProxy $Name ''
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    $script:ProxyResults.Remove($Name)
    Import-Summaries $Name
    Set-Status "«$Name»: прокси убран" 'ok'
}

# ---- переключатели личности -------------------------------------------

# Переключатели по блокам ($SwitchGroups): карточка на блок. Под флажком — короткое
# пояснение; подробности — в подсказке.
function New-SwitchesCard($s) {
    $cards = @()
    foreach ($g in $SwitchGroups.Keys) {
        $rows = @()
        foreach ($key in $IdentitySwitches.Keys) {
            $meta = $IdentitySwitches[$key]
            if ($meta.Group -ne $g) { continue }
            $box = New-Object System.Windows.Controls.CheckBox
            $box.IsChecked = [bool]$s.Switches[$key]
            $box.Margin = '0,3,0,4'
            $box.VerticalContentAlignment = 'Top'
            $box.Content = New-Text $meta.Title 'TextBrush' 13
            $box.ToolTip = $meta.Hint
            $box.Tag = @{ Name = $s.Name; Key = $key }
            [System.Windows.Automation.AutomationProperties]::SetName($box, $meta.Title)
            $box.Add_Click({ $t = $this.Tag; $on = [bool]$this.IsChecked; Invoke-Safe { Set-IdentitySwitchUi $t.Name $t.Key $on } })
            $rows += $box
            # Расширение с addons.mozilla.org включено, а файла нет: загрузится при запуске.
            if ($ExtraAddons.Contains($key) -and $s.Switches[$key] -and -not (Test-ExtraAddonFile $key)) {
                $rows += New-Text '  файл расширения ещё не загружен: загрузится при запуске браузера' 'WarnBrush' 12
            }
            if ($key -eq 'checkBookmarks' -and $s.Switches[$key]) {
                $b = Get-CheckBookmarks
                $rows += New-Text ("  папка «$($b.title)»: " + (@($b.groups | ForEach-Object { "$($_.title) ($(@($_.items).Count))" }) -join ', ')) 'DimBrush' 12
            }
        }
        if (-not $rows.Count) { continue }
        if ($g -eq 'addons') {
            $note = New-Text 'Расширения не видны страницам: сайт не может получить их список.' 'DimBrush' 12
            $note.Margin = '0,4,0,0'
            $rows += $note
        }
        $cards += New-Card $SwitchGroups[$g] $rows
    }
    $note = New-Text 'Переключатели меняют файл личности и действуют со следующего запуска браузера. Подробности — в подсказке у каждого пункта.' 'DimBrush' 12
    if ($cards.Count) { [void]$cards[-1].Child.Children.Add($note) }
    return $cards
}

function Set-IdentitySwitchUi([string]$Name, [string]$Key, [bool]$On) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) {
        Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'
        Show-Selected
        return
    }
    $saved = Set-IdentitySwitch $Name $Key $On
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; Show-Selected; return }
    $extra = ''
    $tone = 'ok'
    # Расширение с addons.mozilla.org: загрузить сразу, чтобы запуск не ждал сети.
    if ($On -and $ExtraAddons.Contains($Key) -and -not (Test-ExtraAddonFile $Key)) {
        Set-Status "Загрузка расширения $($ExtraAddons[$Key].Title) с addons.mozilla.org…"
        $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
        try { [void](Save-ExtraAddon $Key); $extra = ' · расширение загружено' }
        catch { $extra = " · $($_.Exception.Message); будет повторено при запуске"; $tone = 'warn' }
        finally { $script:Window.ClearValue([System.Windows.FrameworkElement]::CursorProperty) }
    }
    Import-Summaries $Name
    $title = $IdentitySwitches[$Key].Title
    $when = if ($script:Running[$Name]) { ' · браузер открыт: подействует после перезапуска' } else { '' }
    Set-Status ("«$Name»: $title — " + $(if ($On) { 'включено' } else { 'выключено' }) + $extra + $when) $tone
}

# Экран личности не совпадает с монитором этой машины — подогнать одной кнопкой.
function Set-IdentityScreenUi([string]$Name) {
    if ((Test-EditorDirty) -and $script:EditorName -ceq $Name) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $d = Get-DisplayScreen
    $answer = Show-Dialog -Title "Экран «$Name» по монитору?" -Buttons @('Подогнать', 'Отмена') `
        -Message "Экран личности станет $($d.Text) (рабочая область $($d.AvailWidth) × $($d.AvailHeight)), окно браузера ужмётся под него. Остальные параметры оборудования не меняются. Сайты, где личность уже бывала, увидят другой экран."
    if ($answer.Index -ne 0) { return }
    $saved = Set-IdentityScreenToDisplay $Name
    if (-not $saved.Saved) { Set-Status ('Не записано: ' + ($saved.Summary.Errors -join '; ')) 'err'; return }
    Import-Summaries $Name
    Set-Status "«$Name»: экран $($d.Text), как у монитора" 'ok'
}

# ---- резервная копия личностей --------------------------------------------------

function Backup-IdentitiesUi {
    $dialog = New-Object Microsoft.Win32.SaveFileDialog
    $dialog.Title = 'Резервная копия личностей'
    $default = Get-DefaultBackupPath
    $dialog.InitialDirectory = Split-Path $default
    $dialog.FileName = Split-Path $default -Leaf
    $dialog.Filter = 'Zip-архив (*.zip)|*.zip'
    $dialog.OverwritePrompt = $true
    if (-not $dialog.ShowDialog($script:Window)) { return }
    $r = Backup-Identities $dialog.FileName
    Set-Status ('Резервная копия: {0} ({1} файлов, {2}). Профили браузера (куки, история) в него не входят.' -f $r.Path, $r.Count, (Format-Size $r.Size)) 'ok'
}

# ---- версия и обновление лаунчера --------------------------------------

$script:LauncherVersion = $null
$script:UpdateState = $null    # последняя проверка (update-check.json)
$script:UpdateError = $null    # ошибка последней проверки или обновления в этом окне

function Update-UpdateIndicator {
    $ui = $script:Ui
    $st = $script:UpdateState
    if ($st -and $st['newer']) {
        $ui.BtnUpdate.Visibility = 'Visible'
        $ui.BtnUpdateText.Text = "Обновление $($st['latest'])"
    } else { $ui.BtnUpdate.Visibility = 'Collapsed' }
    $ui.FooterText.Text = $Root + "`n" + $(if ($script:LauncherVersion) { "лаунчер $($script:LauncherVersion)" } else { 'версия лаунчера неизвестна' })
}

# Сохранённый итог прошлой проверки — с поправкой на текущую версию (могли обновиться руками).
function Import-UpdateState {
    $script:LauncherVersion = Get-LauncherVersion
    $st = Get-LauncherUpdateState
    if ($st) {
        $cur = ConvertTo-LauncherVersion $script:LauncherVersion
        $new = ConvertTo-LauncherVersion ([string]$st['latest'])
        $st['newer'] = [bool]($new -and (-not $cur -or $new -gt $cur))
    }
    $script:UpdateState = $st
    Update-UpdateIndicator
}

function New-LauncherCard {
    $rows = @()
    $st = $script:UpdateState
    $isGit = Test-LauncherIsGit
    $rows += @{ K = 'Версия'; V = $(if ($script:LauncherVersion) { $script:LauncherVersion } else { 'неизвестна (нет version.txt — копия не из релиза)' }) }
    $rows += @{ K = 'На GitHub'; V = $(if ($st) { "$($st['latest']) · проверено $($st['checked'])" } else { 'ещё не проверялось' }) }
    $tone = ''
    if ($st -and $st['newer']) { $rows += New-Text "Вышла $($st['latest']). Личности, профили браузера, движок и генератор при обновлении не трогаются." 'WarnBrush' 12.5; $tone = 'warn' }
    elseif ($st) { $rows += New-Text 'Установлена последняя версия.' 'OkBrush' 12.5 }
    if ($isGit) { $rows += New-Text 'Папка — git-клон: «Обновить» выполняет git pull --ff-only (если нет незакоммиченных правок), версия — по тегам GitHub.' 'DimBrush' 12 }
    if ($script:UpdateError) { $rows += New-Text $script:UpdateError 'ErrBrush' 12.5; $tone = 'err' }

    $checking = Test-TaskRunning 'update-check'; $updating = Test-TaskRunning 'self-update'
    if ($updating) { $rows += New-Text ('Обновление… ' + (Get-TaskLastLine 'self-update')) 'DimBrush' 12 }
    $wrap = New-Object System.Windows.Controls.WrapPanel
    $wrap.Margin = '0,8,0,0'
    if ($st -and $st['newer']) {
        $up = New-Button ("Обновить до $($st['latest'])" + $(if ($isGit) { ' (git pull)' } else { '' })) ([string][char]0xE896) { Start-SelfUpdate } $null 'BtnPrimary'
        $up.IsEnabled = -not $updating -and -not $checking
        $up.Margin = '0,0,8,0'
        [void]$wrap.Children.Add($up)
    }
    $check = New-Button $(if ($checking) { 'Проверка…' } else { 'Проверить обновления' }) ([string][char]0xE72C) { Start-UpdateCheck } $null
    $check.IsEnabled = -not $checking -and -not $updating
    $check.Margin = '0,0,8,0'
    [void]$wrap.Children.Add($check)
    if ($st -and $st['page']) {
        $page = New-Button 'Что нового' ([string][char]0xE8A7) { param($u) Start-Process $u } ([string]$st['page']) 'BtnGhost'
        $page.ToolTip = [string]$st['page']
        [void]$wrap.Children.Add($page)
    }
    $rows += $wrap
    $auto = New-Object System.Windows.Controls.CheckBox
    $auto.IsChecked = [bool](Get-LauncherSetting 'updateCheck' $true)
    $auto.Content = New-Text 'Проверять обновления при запуске (раз в 12 часов, запрос к api.github.com)' 'TextBrush' 12.5
    $auto.Margin = '0,8,0,0'
    $auto.Add_Click({ $on = [bool]$this.IsChecked; Invoke-Safe { Set-LauncherSetting 'updateCheck' $on; Set-Status $(if ($on) { 'Проверка обновлений при запуске включена' } else { 'Проверка обновлений при запуске выключена' }) } })
    $rows += $auto
    return New-Card 'Лаунчер' $rows $tone
}

function Start-UpdateCheck([switch]$Quiet) {
    $script:UpdateError = $null
    if (Start-BackgroundTask 'update-check' 'update-check' @{} 'Complete-UpdateCheck' @{ Quiet = [bool]$Quiet; Title = 'проверка обновлений' }) {
        if (-not $Quiet) { Set-Status 'Проверка обновлений лаунчера…' }
    }
}

function Complete-UpdateCheck($Result, $Context) {
    if ($Result['ok']) {
        $script:UpdateState = $Result['data']
        Update-UpdateIndicator
        $st = $script:UpdateState
        if ($st['newer']) { Set-Status "Вышла новая версия лаунчера: $($st['latest']) (раздел «Движок» → «Лаунчер»)" 'warn' }
        elseif (-not $Context.Quiet) { Set-Status "Лаунчер свежий: $($st['latest'])" 'ok' }
    } else {
        # Тихая проверка при запуске (нет сети) не шумит в строке состояния.
        if (-not $Context.Quiet) { $script:UpdateError = 'Проверка не удалась: ' + $Result['error']; Set-Status $script:UpdateError 'err' }
        Write-GuiLog ('update-check: ' + $Result['error'])
    }
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

function Start-SelfUpdate {
    $st = $script:UpdateState
    if (Test-EditorDirty) { Set-Status 'Сначала сохраните или отмените правку в JSON' 'warn'; return }
    $message = if (Test-LauncherIsGit) {
        'Папка — git-клон: сделаю git pull --ff-only. Если в отслеживаемых файлах есть незакоммиченные правки, ничего не трону и скажу. Личности, свои пресеты, engine\, runtime\ и профили браузера в git не хранятся и не меняются. Потом окно попросит перезапуск.'
    } else {
        "Лаунчер скачает архив релиза с GitHub, проверит SHA256 и запишет его файлы поверх этой папки. Не изменяются: identities\, свои пресеты, engine\, runtime\, addons\ и профили браузера. Заменённые файлы сохранятся в $LauncherStateDir\update-backup\. Потом окно попросит перезапуск."
    }
    $answer = Show-Dialog -Title "Обновить лаунчер до $($st['latest'])?" -Buttons @('Обновить', 'Отмена') -Message $message
    if ($answer.Index -ne 0) { return }
    $script:UpdateError = $null
    if (Start-BackgroundTask 'self-update' 'self-update' @{} 'Complete-SelfUpdate' @{ Title = 'обновление лаунчера' }) {
        Set-Status 'Обновление лаунчера…'
        if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
    }
}

function Complete-SelfUpdate($Result, $Context) {
    if (-not $Result['ok']) {
        $script:UpdateError = 'Обновление не удалось: ' + $Result['error']
        Set-Status $script:UpdateError 'err'
        if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
        return
    }
    $d = $Result['data']
    Import-UpdateState
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
    $backup = if ($d['backup']) { " Прежние файлы — в $($d['backup'])." } else { '' }
    $what = if ($d['git']) { 'Сделан git pull.' } else { "Заменено файлов: $($d['changed']), новых: $($d['added']).$backup" }
    $answer = Show-Dialog -Title "Лаунчер обновлён до $($d['to'])" -Buttons @('Перезапустить окно', 'Позже') `
        -Message ("$what Окно работает на старом коде, пока его не перезапустить.")
    Set-Status "Лаунчер обновлён: $($d['from']) → $($d['to'])" 'ok'
    if ($answer.Index -eq 0) { Restart-LauncherWindow }
}

function Restart-LauncherWindow {
    if (Test-LauncherExe) { Start-Process -FilePath $LauncherExe -WorkingDirectory $Root }
    else { Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f (Join-Path $PSScriptRoot 'camoufox-gui.ps1')) }
    $script:Window.Close()
}

# ---- новая личность через camoucore -----------------------------------

$script:GenMode = 'preset'
$script:CamouLast = $null   # итог последней генерации

function Set-GenMode([string]$Mode) {
    $ui = $script:Ui
    $script:GenMode = $Mode
    $camou = $Mode -eq 'camou'
    $ui.GenCamouFields.Visibility = if ($camou) { 'Visible' } else { 'Collapsed' }
    $ui.GenPresetFields.Visibility = if ($camou) { 'Collapsed' } else { 'Visible' }
    $ui.GenCamouScroll.Visibility = if ($camou) { 'Visible' } else { 'Collapsed' }
    $ui.GenTabs.Visibility = if ($camou) { 'Collapsed' } else { 'Visible' }
    $ui.GenModeHint.Text = if ($camou) {
        'fpgen генерирует типичного пользователя страны выхода прокси (оборудование, языки), camoucore дополняет его до согласованной личности. Пояс, координаты и WebRTC — по адресу выхода.'
    } else { 'Язык, часовой пояс, гео и prefs берутся из базы, оборудование (ядра, GPU, голоса) — из пресета.' }
    $prev = $script:GenLoading; $script:GenLoading = $true
    try { $ui.GenModeCamou.IsChecked = $camou; $ui.GenModePreset.IsChecked = -not $camou } finally { $script:GenLoading = $prev }
    if ($camou) { Show-CamouPanel }
    Update-GenCreateState
}

# Ошибки формы camoucore: @{ Proxy; Country }; $null в поле — годится.
function Test-CamouForm {
    $ui = $script:Ui
    $res = @{ Proxy = $null; Country = $null }
    $text = $ui.GenProxy.Text.Trim()
    if ($text) { $res.Proxy = Test-ProxyInputText $text }
    $c = Get-PxCountry $ui.GenCountry
    if ($c -and $c -notmatch '^[A-Za-z]{2}$') { $res.Country = 'Выберите страну из списка или введите код из двух латинских букв: ID, KZ, DE…' }
    if (-not $text -and -not $c) { $res.Country = 'Без прокси укажите страну: под неё будет создана личность.' }
    return $res
}

function Show-CamouPanel {
    $ui = $script:Ui
    $panel = $ui.GenCamouPanel
    $panel.Children.Clear()
    if (-not (Test-RuntimeReady)) {
        $rows = @('Генератор — портативный Python с camoucore в runtime\ проекта (~250 МБ на диске, загружается один раз, общий для VM и хоста).')
        $running = Test-TaskRunning 'runtime'
        if ($running) { $rows += New-Text ('Установка… ' + (Get-TaskLastLine 'runtime')) 'DimBrush' 12 }
        $b = New-Button $(if ($running) { 'Установка…' } else { 'Установить генератор' }) ([string][char]0xE896) { Start-RuntimeInstall } $null 'BtnPrimary'
        $b.IsEnabled = -not $running; $b.HorizontalAlignment = 'Left'; $b.Margin = '0,8,0,0'
        $rows += $b
        [void]$panel.Children.Add((New-Card 'Генератор не установлен' $rows 'warn'))
    }
    if (Test-TaskRunning 'generate') {
        $t = $script:Tasks['generate']
        $sec = [int]((Get-Date) - $t.Started).TotalSeconds
        # Ход создания: шаги из журнала задачи по мере выполнения, «Прервать».
        $rows = @()
        $steps = @($t.Lines | Select-Object -Last 8)
        if ($steps.Count) { foreach ($l in $steps) { $x = New-Text "· $l" $(if ($l -ceq $t.Last) { 'TextBrush' } else { 'DimBrush' }) 12 -Mono; $x.TextWrapping = 'Wrap'; $rows += $x } }
        else { $rows += New-Text 'Запуск…' 'DimBrush' 12 }
        $bar = New-Object System.Windows.Controls.ProgressBar
        $bar.Height = 5; $bar.Margin = '0,8,0,8'; $bar.BorderThickness = 0; $bar.IsIndeterminate = $true
        $bar.Background = Get-Brush 'LineBrush'; $bar.Foreground = Get-Brush 'AccentBrush'
        $rows += $bar
        $rows += New-Text 'Обычно 20–60 секунд: camoucore один раз открывает движок без подмены, чтобы определить видеокарту, на которой выполняется отрисовка. С прокси — ещё 15–30 секунд: личность без окна открывает ipify и Google, чтобы убедиться, что браузер выходит в сеть.' 'DimBrush' 12
        $btns = New-Object System.Windows.Controls.WrapPanel
        $btns.Margin = '0,8,0,0'
        $stop = New-Button 'Прервать' ([string][char]0xE71A) { Stop-TaskUi 'generate' } $null
        $stop.Margin = '0,0,8,0'
        $stop.ToolTip = 'Остановить создание: личность не записывается'
        [void]$btns.Children.Add($stop)
        [void]$btns.Children.Add((New-Button 'Журнал' ([string][char]0xE8A5) { param($p) Open-TaskLog $p } "$($t.Base).log" 'BtnGhost'))
        $rows += $btns
        [void]$panel.Children.Add((New-Card "Создание «$($t.Context)» · $sec с" $rows))
    }
    $last = $script:CamouLast
    if ($last) {
        if (-not $last['ok']) {
            $rows = @($last['error'])
            $log = New-Button 'Журнал' ([string][char]0xE8A5) { param($p) Open-TaskLog $p } $last['log'] 'BtnGhost'
            $log.HorizontalAlignment = 'Left'
            $rows += $log
            [void]$panel.Children.Add((New-Card 'Не получилось' $rows 'err'))
        } else {
            $d = $last['data']
            $rows = @()
            $rows += @{ K = 'Личность'; V = "identities\$($d['name']).json" }
            if ($d['ip']) { $rows += @{ K = 'Выход прокси'; V = "$($d['ip']) · $($d['country'])" } }
            elseif ($d['country']) { $rows += @{ K = 'Страна'; V = $d['country'] } }
            $rows += @{ K = 'Система'; V = $d['os'] }
            $rows += @{ K = 'Экран'; V = $d['screen'] }
            $rows += @{ K = 'Видеокарта'; V = $d['gpu'] }
            $rows += @{ K = 'Языки'; V = $d['langs'] }
            $rows += @{ K = 'Пояс'; V = $d['tz'] }
            if ($null -ne $d['browserOk']) {
                $rows += @{ K = 'Браузер'; V = $(if ($d['browserOk']) { 'страницы через прокси открываются' } else { "НЕ открыл страницы: $($d['browserError'])" }) }
            }
            $open = New-Button 'Открыть личность' ([string][char]0xE8A7) { param($n) Open-Identity $n } $d['name'] 'BtnPrimary'
            $open.HorizontalAlignment = 'Left'; $open.Margin = '0,8,0,0'
            $rows += $open
            $tone = if (@($d['errors']).Count) { 'err' } elseif ($d['browserOk'] -eq $false) { 'warn' } else { 'ok' }
            $title = if (-not $d['saved']) { 'Не записана: есть ошибки' } elseif ($d['browserOk'] -eq $false) { 'Создана, но браузер не выходит в сеть' } else { 'Создана' }
            [void]$panel.Children.Add((New-Card $title $rows $tone))
            $notes = @(@($d['errors']) + @($d['warnings']) + @($d['problems']) | Where-Object { $_ })
            if ($notes.Count) { [void]$panel.Children.Add((New-Card "Замечания · $($notes.Count)" @($notes | ForEach-Object { "· $_" }) 'warn')) }
        }
    }
    $how = @(
        '1. Через прокси определяется адрес выхода, по базе GeoIP — страна, пояс и координаты.',
        '2. fpgen (модель реального трафика Scrapfly) генерирует пользователя Firefox этой страны на выбранной ОС: ядра, языки, оборудование под экран. Экран — как у монитора этой машины (флажок слева), иначе тоже от fpgen.',
        '3. camoucore дополняет остальное: WebGL под экран и видеокарту, шрифты, голоса, устройства, правила согласованности.',
        '4. Личность записывается в identities\ вместе с прокси; запускается обычным образом.',
        'Видеокарта: на машине той же ОС camoucore заявляет настоящую (ту, на которой движок выполняет отрисовку); если она другая или программная, как в VM, личность получает другую видеокарту, а пиксели canvas формирует эта машина. Шум canvas (как в LibreWolf), который camoucore включает в этом случае, лаунчер отключает: сервисы проверки его обнаруживают. Личность лучше создавать и запускать на одной машине.'
    )
    [void]$panel.Children.Add((New-Card 'Как создаётся личность' $how))
}

function Start-CamouGenerate {
    $ui = $script:Ui
    $name = $ui.GenName.Text.Trim()
    $proxy = $ui.GenProxy.Text.Trim()
    $req = [ordered]@{
        name = $name; os = (Get-ComboTag $ui.GenCamouOs)
        proxy = $(if ($proxy) { $proxy } else { $null })
        country = (Get-PxCountry $ui.GenCountry).ToUpper(); preset = $false
        drawnScreen = -not $ui.GenRealScreen.IsChecked
        englishFirst = [bool]$ui.GenEnglishFirst.IsChecked
        folder = (Get-GenFolder).Folder
    }
    $script:CamouLast = $null
    $script:GenBusyName = $name
    if (Start-BackgroundTask 'generate' 'generate' $req 'Complete-CamouGenerate' $name) {
        Set-Status "Создание личности «$name»…"
        Show-CamouPanel; Update-GenCreateState
    }
}

function Complete-CamouGenerate($Result, $Name) {
    $script:CamouLast = $Result
    if ($Result['ok'] -and $Result['data']['saved']) {
        Import-Summaries
        $script:Ui.GenProxy.Text = ''
        $script:Ui.GenCountry.Text = ''
        $next = Get-GenSuggestedName $Name
        $prev = $script:GenLoading; $script:GenLoading = $true
        try { $script:Ui.GenName.Text = $next } finally { $script:GenLoading = $prev }
        $script:GenNameAuto = $next
        if ($Result['data']['browserOk'] -eq $false) {
            Set-Status "«$Name» создана, но браузер не открыл страницы через прокси: $($Result['data']['browserError'])" 'warn'
        } else {
            $f = Get-IdentityFolder $Name
            Set-Status "Создана «$Name»$(if ($f) { " в папке «$f»" }): $($Result['data']['os']), $($Result['data']['screen']), $($Result['data']['langs']), $($Result['data']['tz'])$(if ($Result['data']['browserOk']) { '; браузер открывает страницы' })" 'ok'
        }
    } elseif ($Result['ok']) {
        Set-Status "«$Name» не записана: есть ошибки" 'err'
    } else { Set-Status "«$Name» не создана: $($Result['error'])" 'err' }
    $script:GenBusyName = $null
    # Состояние формы — и когда страница скрыта: иначе надпись об ошибке имени от
    # промежуточной проверки (поля прокси и страны очищаются раньше имени) остаётся.
    Update-GenCreateState
    if ($script:Ui.PageGenerate.Visibility -eq 'Visible') { Show-CamouPanel }
}

function Start-RuntimeInstall {
    if (Start-BackgroundTask 'runtime' 'runtime' @{ args = @() } 'Complete-RuntimeInstall' $null) {
        Set-Status 'Установка генератора (портативный Python с camoucore)…'
    }
}

function Start-GeoipUpdate {
    if (Start-BackgroundTask 'runtime' 'runtime' @{ args = @('-UpdateGeoip') } 'Complete-RuntimeInstall' @{ geoip = $true; Title = 'Обновление GeoIP' }) {
        Set-Status 'Загрузка базы GeoIP (~120 МБ)…'
    }
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

function Start-AsnUpdate {
    if (Start-BackgroundTask 'runtime' 'runtime' @{ args = @('-UpdateAsn') } 'Complete-RuntimeInstall' @{ asn = $true; Title = 'Обновление базы ASN' }) {
        Set-Status 'Загрузка базы ASN (DB-IP ASN Lite, ~5 МБ)…'
    }
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

function Complete-RuntimeInstall($Result, $Context) {
    if ($Context -and $Context['singbox']) {
        if ($Result['ok']) { Set-Status 'sing-box установлен: туннели готовы к работе' 'ok' }
        else { Set-Status "sing-box не установлен: $($Result['error'])" 'err' }
        Update-TunnelsView
        return
    }
    if ($Context -and $Context['asn']) {
        if ($Result['ok']) { Set-Status 'База ASN обновлена' 'ok' }
        else { Set-Status "База ASN не обновлена: $($Result['error'])" 'err' }
    }
    elseif ($Context -and $Context['geoip']) {
        if ($Result['ok']) { Set-Status 'База GeoIP обновлена' 'ok' }
        else { Set-Status "База GeoIP не обновлена: $($Result['error'])" 'err' }
    }
    elseif ($Result['ok']) { Set-Status 'Генератор установлен' 'ok' }
    else { Set-Status "Генератор не установлен: $($Result['error'])" 'err' }
    if ($script:Ui.PageGenerate.Visibility -eq 'Visible') { Show-CamouPanel; Update-GenCreateState }
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

# ---- движок ------------------------------------------------------------

$script:Releases = $null       # релизы с GitHub (после «Релизы на GitHub»)
$script:ReleasesError = $null

function Get-EngineArchiveDir { Join-Path $EngineRoot 'archive' }

function Get-ArchivePartSize([string]$Version) {
    $part = Get-ChildItem (Get-EngineArchiveDir) -Filter "camoufox-$Version-win.*.zip.part" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($part) { return $part.Length }
    return 0
}

function Show-EnginePage {
    $ui = $script:Ui
    $panel = $ui.EnginePanel
    $panel.Children.Clear()
    $inv = @(Get-EngineInventory)
    $busyEngine = @($script:Tasks.Keys | Where-Object { $_ -like 'engine*' })

    # Сам лаунчер: версия и обновление с GitHub.
    [void]$panel.Children.Add((New-LauncherCard))

    # Установленные версии.
    $installed = @($inv | Where-Object { $_.Installed })
    $cards = @()
    if (-not $installed.Count) { $cards += New-Card 'Движок не установлен' @('Нажмите «Релизы на GitHub» и установите последнюю версию.') 'warn' }
    foreach ($e in $installed) {
        $rows = @()
        $rows += @{ K = 'Папка'; V = "engine\$($e.Version)" }
        $rows += @{ K = 'Правки'; V = $(if ($e.Overrides) { 'наложены' } else { 'не наложены' }) }
        $rows += @{ K = 'Архив'; V = $(if ($e.Zip) { '{0} ({1})' -f $e.Zip.Name, (Format-Size $e.Zip.Length) } else { 'нет — скачайте «Только в архив», чтобы была копия' }) }
        $wrap = New-Object System.Windows.Controls.WrapPanel
        $wrap.Margin = '0,8,0,0'
        if (-not $e.Active) {
            $b = New-Button 'Сделать основным' ([string][char]0xE73E) { param($v) Set-ActiveEngineUi $v } $e.Version 'BtnPrimary'
            $b.Margin = '0,0,8,0'; [void]$wrap.Children.Add($b)
        }
        $apply = New-Button 'Наложить правки' ([string][char]0xE90F) { param($v) Start-EngineTask "engine-apply:$v" @('-Apply', '-Engine', $v) "Правки на $v" } $e.Version
        $apply.Margin = '0,0,8,0'; $apply.IsEnabled = -not $busyEngine.Count
        $apply.ToolTip = 'Заново собрать camoufox.cfg и policies.json из исходных файлов релиза и engine-overrides\'
        [void]$wrap.Children.Add($apply)
        if (-not $e.Active) {
            $del = New-Button 'Удалить' ([string][char]0xE74D) { param($v) Remove-EngineUi $v } $e.Version 'BtnGhost'
            $del.IsEnabled = -not $busyEngine.Count
            [void]$wrap.Children.Add($del)
        }
        $rows += $wrap
        $title = if ($e.Active) { "Camoufox $($e.Version) · основной" } else { "Camoufox $($e.Version)" }
        $cards += New-Card $title $rows $(if ($e.Active) { 'ok' } elseif (-not $e.Overrides) { 'warn' } else { '' })
    }
    $head = New-Text 'Установлено' 'TextBrush' 13.5 -Bold
    $head.Margin = '0,0,0,8'
    [void]$panel.Children.Add($head)
    [void]$panel.Children.Add((New-CardColumns $cards))

    # Только в архиве.
    $archived = @($inv | Where-Object { -not $_.Installed })
    if ($archived.Count) {
        $rows = @()
        foreach ($a in $archived) {
            $g = New-Object System.Windows.Controls.DockPanel
            $g.Margin = '0,2,0,4'
            $b = New-Button 'Установить из архива' ([string][char]0xE896) { param($z) Start-EngineTask "engine-install" @('-ZipPath', $z) 'Установка из архива' } $a.Zip.FullName
            $b.IsEnabled = -not $busyEngine.Count
            [System.Windows.Controls.DockPanel]::SetDock($b, 'Right')
            [void]$g.Children.Add($b)
            [void]$g.Children.Add((New-Text ('{0} · {1}' -f $a.Version, (Format-Size $a.Zip.Length)) 'TextBrush' 13))
            $rows += $g
        }
        [void]$panel.Children.Add((New-Card 'В архиве, не установлены' $rows))
    }

    # Идущая задача движка.
    foreach ($k in $busyEngine) {
        $t = $script:Tasks[$k]
        $rows = @()
        $line = Get-TaskLastLine $k
        if ($t.Context -and $t.Context.Size) {
            $done = Get-ArchivePartSize $t.Context.Version
            if ($done -gt 0) { $rows += ('Скачано {0:N0} из {1:N0} МБ ({2:P0})' -f ($done / 1MB), ($t.Context.Size / 1MB), ($done / $t.Context.Size)) }
        }
        if ($line) { $rows += New-Text $line 'DimBrush' 12 }
        $stop = New-Button 'Остановить' ([string][char]0xE71A) { param($key) Stop-BackgroundTask $key } $k
        $stop.HorizontalAlignment = 'Left'; $stop.Margin = '0,8,0,0'
        $stop.ToolTip = 'Скачанная часть сохранится: в следующий раз curl продолжит загрузку с места остановки'
        $rows += $stop
        $title = if ($t.Context -and $t.Context.Title) { $t.Context.Title } else { 'Идёт' }
        [void]$panel.Children.Add((New-Card "$title · $([int]((Get-Date) - $t.Started).TotalMinutes) мин" $rows 'warn'))
    }

    # Релизы на GitHub.
    $head2 = New-Text 'Релизы на GitHub' 'TextBrush' 13.5 -Bold
    $head2.Margin = '0,10,0,8'
    [void]$panel.Children.Add($head2)
    if (Test-TaskRunning 'releases') { [void]$panel.Children.Add((New-Card '' @('Спрашиваю GitHub…'))) }
    elseif ($script:ReleasesError) { [void]$panel.Children.Add((New-Card 'GitHub не ответил' @($script:ReleasesError) 'err')) }
    elseif (-not $script:Releases) { [void]$panel.Children.Add((New-Card '' @('Нажмите «Релизы на GitHub» вверху.'))) }
    else {
        $rows = @()
        foreach ($r in @($script:Releases | Select-Object -First 12)) {
            $v = $r['version']
            $have = $inv | Where-Object { $_.Version -eq $v } | Select-Object -First 1
            $part = Get-ArchivePartSize $v
            $state = if ($have -and $have.Installed) { 'установлен' } elseif ($have) { 'в архиве' } elseif ($part) { 'начат: {0:P0}' -f ($part / [double]$r['size']) } else { '' }
            $g = New-Object System.Windows.Controls.DockPanel
            $g.Margin = '0,2,0,4'
            $btns = New-Object System.Windows.Controls.StackPanel
            $btns.Orientation = 'Horizontal'
            [System.Windows.Controls.DockPanel]::SetDock($btns, 'Right')
            $ctx = @{ Version = $v; Size = [long]$r['size'] }
            if (-not ($have -and $have.Installed)) {
                $b1 = New-Button $(if ($have) { 'Установить' } else { 'Скачать и установить' }) ([string][char]0xE896) { param($c) Start-EngineTask 'engine-install' @('-Version', $c.Version) "Установка $($c.Version)" $c } $ctx
                $b1.IsEnabled = -not $busyEngine.Count; $b1.Margin = '0,0,6,0'
                [void]$btns.Children.Add($b1)
            }
            if (-not $have) {
                $b2 = New-Button 'Только в архив' ([string][char]0xE8B7) { param($c) Start-EngineTask 'engine-archive' @('-Version', $c.Version, '-ArchiveOnly') "В архив $($c.Version)" $c } $ctx 'BtnGhost'
                $b2.IsEnabled = -not $busyEngine.Count
                $b2.ToolTip = 'Скачать и проверить SHA256 без установки: резервная копия'
                [void]$btns.Children.Add($b2)
            }
            [void]$g.Children.Add($btns)
            $text = '{0}   {1:yyyy-MM-dd}   {2:N0} МБ{3}{4}' -f $v, [datetime]$r['published'], ([long]$r['size'] / 1MB), $(if ($r['pre']) { '   пререлиз' } else { '' }), $(if ($state) { "   · $state" } else { '' })
            $t = New-Text $text $(if ($state -eq 'установлен') { 'DimBrush' } else { 'TextBrush' }) 13 -Mono
            $t.VerticalAlignment = 'Center'
            [void]$g.Children.Add($t)
            $rows += $g
        }
        [void]$panel.Children.Add((New-Card '' $rows))
    }

    # Генератор.
    $head3 = New-Text 'Генератор личностей (camoucore)' 'TextBrush' 13.5 -Bold
    $head3.Margin = '0,10,0,8'
    [void]$panel.Children.Add($head3)
    $rows = @()
    if (Test-RuntimeReady) {
        $stamp = Join-Path $Root 'runtime\runtime.json'
        $info = $null
        try { $info = Get-Content $stamp -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
        $rows += @{ K = 'Python'; V = $(if ($info) { $info.python } else { 'есть' }) }
        $rows += @{ K = 'camoucore'; V = $(if ($info) { $info.camoucore } else { Get-RuntimeCamoucoreVersion }) }
        $rows += @{ K = 'Папка'; V = (Join-Path $Root 'runtime') }
        # База GeoIP сама не обновляется (иначе camoucore загружал бы 120 МБ посреди
        # проверки прокси) — дата и кнопка здесь.
        $mmdb = @(Get-ChildItem (Join-Path $Root 'runtime\data\geoip\mmdb') -Filter '*.mmdb' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | Select-Object -Last 1)
        $rows += @{ K = 'База GeoIP'; V = $(if ($mmdb.Count) {
            $age = [int]((Get-Date) - $mmdb[0].LastWriteTime).TotalDays
            '{0:yyyy-MM-dd} ({1} дн.){2}' -f $mmdb[0].LastWriteTime, $age, $(if ($age -gt 60) { ' — рекомендуется обновить' } else { '' })
        } else { 'нет (скачается при первой проверке прокси)' }) }
        # Провайдер по IP (ASN) для ротируемых прокси: DB-IP ASN Lite, ~5 МБ, раз в месяц.
        $asnDate = Get-AsnDbDate
        $rows += @{ K = 'База ASN'; V = $(if ($asnDate) {
            $age = [int]((Get-Date) - $asnDate).TotalDays
            '{0:yyyy-MM-dd} ({1} дн.){2}' -f $asnDate, $age, $(if ($age -gt 45) { ' — рекомендуется обновить' } else { '' })
        } else { 'нет — без неё провайдер прокси сверяется только онлайн (ip-api)' }) }
    } else { $rows += 'Не установлен: нужен для «Новая личность → По прокси» и «Проверить прокси» (страна, пояс).' }
    $running = Test-TaskRunning 'runtime'
    if ($running) { $rows += New-Text (Get-TaskLastLine 'runtime') 'DimBrush' 12 }
    $btns = New-Object System.Windows.Controls.WrapPanel
    $btns.Margin = '0,8,0,0'
    $b = New-Button $(if ($running) { 'Установка…' } elseif (Test-RuntimeReady) { 'Проверить и дополнить' } else { 'Установить' }) ([string][char]0xE896) { Start-RuntimeInstall } $null
    $b.IsEnabled = -not $running; $b.Margin = '0,0,8,0'
    [void]$btns.Children.Add($b)
    if (Test-RuntimeReady) {
        $g = New-Button 'Обновить GeoIP' ([string][char]0xE72C) { Start-GeoipUpdate } $null
        $g.ToolTip = 'Заново скачать базу «страна и пояс по IP» (~120 МБ) и базу ASN'
        $g.IsEnabled = -not $running
        $g.Margin = '0,0,8,0'
        [void]$btns.Children.Add($g)
        $a = New-Button 'Обновить базу ASN' ([string][char]0xE72C) { Start-AsnUpdate } $null
        $a.ToolTip = 'DB-IP ASN Lite (~5 МБ): провайдер по IP для привязки ротируемых прокси'
        $a.IsEnabled = -not $running
        [void]$btns.Children.Add($a)
    }
    $rows += $btns
    [void]$panel.Children.Add((New-Card '' $rows $(if (Test-RuntimeReady) { '' } else { 'warn' })))
}

function Start-EngineTask([string]$Key, [string[]]$Arguments, [string]$Title, $Context) {
    if (@($script:Tasks.Keys | Where-Object { $_ -like 'engine*' }).Count) { Set-Status 'С движком уже идёт работа' 'warn'; return }
    $ctx = if ($Context) { $Context.Clone() } else { @{} }
    $ctx.Title = $Title
    if (Start-BackgroundTask $Key 'engine' @{ args = $Arguments } 'Complete-EngineTask' $ctx) { Set-Status "$Title…"; Show-EnginePage }
}

function Complete-EngineTask($Result, $Context) {
    if ($Result['ok']) { Set-Status "$($Context.Title): готово" 'ok' }
    else {
        Set-Status "$($Context.Title): $($Result['error'])" 'err'
        $script:EngineLastLog = $Result['log']
    }
    Update-EngineState
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

# Движок поменялся (поставлен, переключён): перечитать exe, схему и личности.
function Update-EngineState {
    Initialize-CamoufoxEngine $Exe
    $ui = $script:Ui
    $version = Get-EngineVersion
    if (Test-Path -LiteralPath $ExePath -PathType Leaf) {
        $ui.EngineText.Text = if ($version) { "движок $version" } else { 'движок найден' }
        $ui.EngineText.Foreground = Get-Brush 'DimBrush'
    } else {
        $ui.EngineText.Text = 'движок не найден'
        $ui.EngineText.Foreground = Get-Brush 'ErrBrush'
    }
    $ui.EngineText.ToolTip = $ExePath
    $problem = Get-EngineProblem
    if ($problem) { $ui.EngineText.Text += ' · правки!'; $ui.EngineText.Foreground = Get-Brush 'WarnBrush'; $ui.EngineText.ToolTip = $problem }
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { '' })
}

function Set-ActiveEngineUi([string]$Version) {
    if ($Exe) { Set-Status 'Окно открыто с ключом -Exe: основной движок не меняется' 'warn'; return }
    Set-ActiveEngine $Version
    Update-EngineState
    Show-EnginePage
    Set-Status "Основной движок: $Version. Уже открытые браузеры работают на прежнем до перезапуска" 'ok'
}

function Remove-EngineUi([string]$Version) {
    $dir = Join-Path $EngineRoot $Version
    $zip = @(Get-EngineInventory | Where-Object { $_.Version -eq $Version -and $_.Zip })
    $note = if ($zip.Count) { 'Архив в engine\archive\ сохранится — установить заново можно без интернета.' } else { 'Архива этой версии нет: вернуть можно только скачав заново.' }
    $answer = Show-Dialog -Title "Удалить Camoufox ${Version}?" -Buttons @('Удалить', 'Отмена') -Danger `
        -Message "Папка engine\$Version будет удалена насовсем (не в корзину). Профили браузеров и личности не трогаются. $note"
    if ($answer.Index -ne 0) { return }
    try { Remove-Item -LiteralPath $dir -Recurse -Force } catch { Set-Status "Не удалено: $($_.Exception.Message) (браузер с этой версией открыт?)" 'err'; return }
    Show-EnginePage
    Set-Status "Camoufox $Version удалён" 'ok'
}

function Start-ReleasesFetch {
    $script:ReleasesError = $null
    if (Start-BackgroundTask 'releases' 'releases' @{} 'Complete-ReleasesFetch' $null) { Show-EnginePage }
}

function Complete-ReleasesFetch($Result, $Context) {
    if ($Result['ok']) { $script:Releases = @($Result['data']); Set-Status "Релизов на GitHub: $(@($Result['data']).Count)" }
    else { $script:ReleasesError = $Result['error']; Set-Status "GitHub: $($Result['error'])" 'err' }
    if ($script:Ui.PageEngine.Visibility -eq 'Visible') { Show-EnginePage }
}

function Save-WindowPng([string]$Path, $Element) {
    $element = if ($Element) { $Element } else { $script:Ui.RootBorder }
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
        [int]$element.ActualWidth, [int]$element.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($element)
    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($Path)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

# ---- раздел «Прокси» --------------------------------------------------
#
# Учётные записи поставщиков (presets\proxy-accounts.json) без правки JSON: список
# слева, справа — учётная запись (проверка, правка, удаление), пакет личностей и
# строки для копирования, или форма добавления/правки.

$script:ProxyMode = 'view'          # view | form
$script:ProxyFormName = $null       # правка: имя учётной записи; новая — $null
$script:ProxyCheckResults = @{}     # учётная запись -> итог «Проверить учётную запись»
$script:ProxyLines = @{ Account = ''; Text = '' }
$script:ProxyBatchResult = $null    # @{ Account; Result } последнего пакета
$script:ProxyBatchLast = @{ Country = 'ID'; Auto = $true; Count = '5'; Prefix = ''; Folder = ''; Os = 'windows'; State = ''; City = ''; Asn = '' }
$script:PxF = @{}; $script:PxL = @{}; $script:PxB = @{}

function New-PxField([string]$Text = '', [string]$Style = 'Field', [double]$Width = 0) {
    $box = New-Object System.Windows.Controls.TextBox
    $box.Style = $script:Window.FindResource($Style)
    $box.Text = $Text
    if ($Width) { $box.Width = $Width; $box.HorizontalAlignment = 'Left' }
    return $box
}

function New-PxLabel([string]$Text) {
    $t = New-Text $Text 'DimBrush' 12
    $t.Margin = '0,10,0,4'
    return $t
}

# Ряд полей: подпись над каждым.
function New-PxRow($Pairs) {
    $wrap = New-Object System.Windows.Controls.WrapPanel
    foreach ($p in $Pairs) {
        # DockPanel, а не StackPanel: поле растягивается на высоту ряда, и списки
        # (ниже текстовых полей) встают вровень с ними.
        $col = New-Object System.Windows.Controls.DockPanel
        $col.Margin = '0,0,12,0'
        $lab = New-PxLabel $p[0]
        [System.Windows.Controls.DockPanel]::SetDock($lab, 'Top')
        [void]$col.Children.Add($lab)
        # Подпись — и имя поля для UI Automation и экранных чтецов.
        [System.Windows.Automation.AutomationProperties]::SetName($p[1], $p[0])
        [void]$col.Children.Add($p[1])
        [void]$wrap.Children.Add($col)
    }
    return $wrap
}

# Страны выхода: сначала Юго-Восточная Азия, дальше частые. Список с вводом:
# можно выбрать, начать печатать название или ввести любой код ISO.
$PxCountries = [ordered]@{
    ID = 'Индонезия'; PH = 'Филиппины'; VN = 'Вьетнам'; TH = 'Таиланд'; MY = 'Малайзия'; SG = 'Сингапур'
    KH = 'Камбоджа'; MM = 'Мьянма'; LA = 'Лаос'; IN = 'Индия'; BD = 'Бангладеш'; PK = 'Пакистан'
    JP = 'Япония'; KR = 'Южная Корея'; TW = 'Тайвань'; HK = 'Гонконг'; CN = 'Китай'; AU = 'Австралия'
    KZ = 'Казахстан'; UZ = 'Узбекистан'; TR = 'Турция'; AE = 'ОАЭ'; SA = 'Саудовская Аравия'; EG = 'Египет'
    NG = 'Нигерия'; ZA = 'ЮАР'; BR = 'Бразилия'; MX = 'Мексика'; AR = 'Аргентина'; CO = 'Колумбия'
    US = 'США'; CA = 'Канада'; GB = 'Великобритания'; DE = 'Германия'; FR = 'Франция'; ES = 'Испания'
    IT = 'Италия'; NL = 'Нидерланды'; PL = 'Польша'; UA = 'Украина'; RU = 'Россия'
}

function Format-PxCountry([string]$Code) {
    $c = $Code.Trim().ToUpperInvariant()
    if ($c -and $PxCountries.Contains($c)) { return "$($PxCountries[$c]) ($c)" }
    return $c
}

function New-PxCountry([string]$Code, [bool]$AllowEmpty = $false) {
    $combo = New-Object System.Windows.Controls.ComboBox
    $combo.IsEditable = $true
    $combo.IsTextSearchEnabled = $true
    $combo.Width = 190
    $combo.HorizontalAlignment = 'Left'
    $combo.ToolTip = 'Выберите из списка, начните печатать название или введите код ISO из двух букв'
    if ($AllowEmpty) { [void]$combo.Items.Add('') }
    foreach ($k in $PxCountries.Keys) { [void]$combo.Items.Add("$($PxCountries[$k]) ($k)") }
    $combo.Text = Format-PxCountry $Code
    return $combo
}

# Код страны из списка: «Индонезия (ID)», «ID», «id» → ID; название без кода —
# поиск по списку; иначе текст как есть (проверка формата — у вызывающего).
function Get-PxCountry($Combo) {
    $t = ([string]$Combo.Text).Trim()
    if ($t -match '\(([A-Za-z]{2})\)\s*$') { return $Matches[1].ToUpperInvariant() }
    if ($t -match '^[A-Za-z]{2}$') { return $t.ToUpperInvariant() }
    foreach ($k in $PxCountries.Keys) { if ($PxCountries[$k] -ieq $t) { return $k } }
    return $t
}

function New-PxCombo($Items, [string]$Select, [double]$Width = 0) {
    $combo = New-Object System.Windows.Controls.ComboBox
    if ($Width) { $combo.Width = $Width; $combo.HorizontalAlignment = 'Left' }
    Set-ComboItems $combo $Items $Select
    return $combo
}

function Update-ProxyAccountList([string]$Select) {
    $ui = $script:Ui
    if (-not $Select -and $ui.ProxyAccList.SelectedItem) { $Select = $ui.ProxyAccList.SelectedItem.Name }
    $all = Read-ProxyAccounts
    $items = New-Object System.Collections.ArrayList
    foreach ($a in $all.Accounts.Values) {
        # Метка — итог «Проверить учётную запись» в этом окне; без проверки исправность
        # неизвестна (ошибки полей — сразу).
        $check = $script:ProxyCheckResults[$a.Name]
        $running = Test-TaskRunning "acc:$($a.Name)"
        $state, $text = if ($a.Errors.Count) { 'err', 'ошибка' }
            elseif ($running) { 'empty', 'проверка…' }
            elseif ($check -and $check['Ok']) { 'ok', 'работает' }
            elseif ($check) { 'err', 'не работает' }
            else { 'empty', 'не проверена' }
        $style = $StateStyles[$state]
        [void]$items.Add([pscustomobject]@{
            Name = $a.Name; Account = $a
            Sub = $(if ($a.Provider) { "$($a.ProviderTitle) · $($a.Protocol) · $($a.Login)" } else { "свой шаблон · $($a.Server)" })
            StateText = $text
            PillBg = (Get-Brush $style[0]); PillFg = (Get-Brush $style[1])
        })
    }
    $script:ProxyListLoading = $true
    try {
        $ui.ProxyAccList.ItemsSource = $items
        $idx = -1
        for ($i = 0; $i -lt $items.Count; $i++) { if ($items[$i].Name -eq $Select) { $idx = $i } }
        if ($idx -lt 0 -and $items.Count) { $idx = 0 }
        $ui.ProxyAccList.SelectedIndex = $idx
    } finally { $script:ProxyListLoading = $false }
    Show-ProxyPanel
}

# Вкладки раздела «Прокси» по режиму панели: отметка, счётчики, список учётных
# записей слева — только во вкладке «Учётные записи».
function Update-ProxyTabs {
    $ui = $script:Ui
    $tab = switch ($script:ProxyMode) { 'tunnels' { 'tunnels' } { $_ -in 'providers', 'pform' } { 'providers' } 'journal' { 'journal' } default { 'accounts' } }
    $script:ProxyTabSync = $true
    try {
        $ui.ProxyTabTunnels.IsChecked = $tab -eq 'tunnels'
        $ui.ProxyTabAccounts.IsChecked = $tab -eq 'accounts'
        $ui.ProxyTabProviders.IsChecked = $tab -eq 'providers'
        $ui.ProxyTabJournal.IsChecked = $tab -eq 'journal'
    } finally { $script:ProxyTabSync = $false }
    $tn = @((Read-Tunnels).Tunnels.Keys).Count
    $ac = @((Read-ProxyAccounts).Accounts.Keys).Count
    $ui.ProxyTabTunnelsText.Text = if ($tn) { "Туннели · $tn" } else { 'Туннели' }
    $ui.ProxyTabAccountsText.Text = if ($ac) { "Учётные записи · $ac" } else { 'Учётные записи' }
    $left = $tab -eq 'accounts'
    $ui.ProxyLeft.Visibility = if ($left) { 'Visible' } else { 'Collapsed' }
    $ui.ProxyLeftCol.Width = if ($left) { New-Object System.Windows.GridLength 300 } else { New-Object System.Windows.GridLength 0 }
}

function Show-ProxyPanel {
    $panel = $script:Ui.ProxyPanel
    $panel.Children.Clear()
    $script:PxBatchStatus = $null
    Update-ProxyTabs
    if ($script:ProxyMode -eq 'form') { [void]$panel.Children.Add((New-ProxyFormCard)); return }
    if ($script:ProxyMode -eq 'providers') { foreach ($c in @(New-ProxyProvidersView)) { [void]$panel.Children.Add($c) }; return }
    if ($script:ProxyMode -eq 'pform') { foreach ($c in @(New-ProxyProviderForm)) { [void]$panel.Children.Add($c) }; return }
    if ($script:ProxyMode -eq 'tunnels') { foreach ($c in @(New-ProxyTunnelsView)) { [void]$panel.Children.Add($c) }; return }
    if ($script:ProxyMode -eq 'journal') { foreach ($c in @(New-IpJournalView)) { [void]$panel.Children.Add($c) }; return }
    $all = Read-ProxyAccounts
    foreach ($e in $all.Errors) { [void]$panel.Children.Add((New-Card 'Файл учёток' @(New-Text $e 'ErrBrush' 12.5) 'err')) }
    $item = $script:Ui.ProxyAccList.SelectedItem
    if (-not $item) {
        $rows = @(
            'Учётных записей пока нет. «Добавить учётную запись» внизу слева: поставщик, логин, пароль и протокол из личного кабинета; остальные параметры лаунчер берёт из описания поставщика.'
            'Шлюз, порт, синтаксис параметров в логине и срок липкого сеанса берутся у поставщика (DataImpulse проверен, NodeMaven — нет). Другой поставщик — вкладка «Поставщики» → «Вставить строку из кабинета».'
            'Учётные записи нужны для ротируемых прокси: пакет личностей, строки для программ. Прокси из ссылок VPN-сервиса — вкладка «Туннели».'
        )
        [void]$panel.Children.Add((New-Card 'Прокси' $rows))
        return
    }
    $a = $item.Account
    $head = New-Text $a.Name 'TextBrush' 20 -Bold
    $head.Margin = '0,0,0,12'
    [void]$panel.Children.Add($head)
    [void]$panel.Children.Add((New-ProxyAccountCard $a))
    if (-not $a.Errors.Count) {
        $script:PxBatchCard = New-ProxyBatchCard $a
        [void]$panel.Children.Add($script:PxBatchCard)
        [void]$panel.Children.Add((New-ProxyLinesCard $a))
    }
}

function New-ProxyAccountCard($a) {
    $rows = @()
    $rows += @{ K = 'Поставщик'; V = $(if ($a.Provider) { "$($a.ProviderTitle)$(if ($a.Verified) { ' · синтаксис проверен' } else { ' · синтаксис НЕ проверен' })" } else { 'свой шаблон' }) }
    $rows += @{ K = 'Шлюз'; V = $a.Server; Mono = $true }
    if ($a.Login) { $rows += @{ K = 'Логин'; V = $a.Login; Mono = $true } }
    $rows += @{ K = 'Пароль'; V = $(if ($a.Password) { '•' * [math]::Min(12, $a.Password.Length) } else { 'нет' }) }
    $rows += @{ K = 'Липкость'; V = $(if (Test-ProxyPortMode $a) { "порт на IP: $($a.PortFrom)-$($a.PortTo), удерживается $($a.HoldMinutes) мин" } else { "метка в логине, сеанс $(if ($a.Ttl) { "$($a.Ttl) мин" } else { 'по умолчанию поставщика' })$(if ($a.MaxTtl) { " (не больше $($a.MaxTtl))" })" }) }
    $rows += @{ K = 'Шаблон логина'; V = $a.Username; Mono = $true }
    $users = @(Get-ProxyAccountUsers $a.Name)
    $rows += @{ K = 'Личности'; V = $(if ($users.Count) { "$($users.Count): $(Format-IdentityNameList $users)" } else { 'пока ни одной' }) }
    if ($a.Note) { $rows += New-Text $a.Note $(if ($a.Provider -and -not $a.Verified) { 'WarnBrush' } else { 'DimBrush' }) 12 }
    $tone = ''
    foreach ($e in $a.Errors) { $rows += New-Text "! $e" 'ErrBrush' 12.5; $tone = 'err' }

    # Проверка: одно подключение, страна по желанию.
    $running = Test-TaskRunning "acc:$($a.Name)"
    $country = New-PxCountry $(if ($script:PxF['CheckCountry']) { $script:PxF['CheckCountry'] } else { '' }) $true
    $country.ToolTip = 'Страна для проверки (пусто — любая)'
    $script:PxL['CheckCountryBox'] = $country
    $check = New-Button $(if ($running) { 'Проверка…' } else { 'Проверить учётную запись' }) ([string][char]0xE9D9) { param($n) Start-ProxyAccountCheck $n } $a.Name 'BtnPrimary'
    $check.IsEnabled = -not $running -and -not $a.Errors.Count
    $check.Margin = '8,0,8,0'
    $check.ToolTip = 'Один запрос через учётную запись с новой меткой: IP, страна, провайдер. В журнал IP не записывается.'
    $edit = New-Button 'Изменить…' ([string][char]0xE70F) { param($n) Open-ProxyForm $n } $a.Name
    $edit.Margin = '0,0,8,0'
    $del = New-Button 'Удалить' ([string][char]0xE74D) { param($n) Remove-ProxyAccountUi $n } $a.Name 'BtnGhost'
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,10,0,0'
    $lbl = New-Text 'страна' 'DimBrush' 12
    $lbl.VerticalAlignment = 'Center'; $lbl.Margin = '0,0,6,0'
    foreach ($c in $lbl, $country, $check, $edit, $del) { [void]$bar.Children.Add($c) }
    $rows += $bar
    $r = $script:ProxyCheckResults[$a.Name]
    if ($r) {
        if ($r['Ok']) {
            $rows += New-Text ('Работает: {0} · {1} мс · сеанс {2}' -f $r['Text'], $r['Ms'], $r['Label']) 'OkBrush' 12.5
            if ($r['Info'] -and $r['Info']['Hosting'] -and (Read-ProxyAccounts).Options['rejectHosting']) { $rows += New-Text '! ip-api считает адрес дата-центром — для личностей такой отбракуется' 'WarnBrush' 12.5 }
        } else { $rows += New-Text ('Не работает: ' + $r['Error']) 'ErrBrush' 12.5; if ($tone -ne 'err') { $tone = 'warn' } }
    }
    return New-Card 'Учётная запись' $rows $tone
}

function Start-ProxyAccountCheck([string]$Name) {
    $country = if ($script:PxL['CheckCountryBox']) { Get-PxCountry $script:PxL['CheckCountryBox'] } else { '' }
    if ($country -and $country -notmatch '^[A-Za-z]{2}$') { Set-Status "Страна «$country»: выберите из списка или введите код из двух букв" 'warn'; return }
    $script:PxF['CheckCountry'] = $country
    $script:ProxyCheckResults.Remove($Name)
    if (Start-BackgroundTask "acc:$Name" 'account-check' @{ name = $Name; country = $country } 'Complete-ProxyAccountCheck' $Name) {
        Set-Status "Проверка учётной записи «$Name»…"
        Update-ProxyAccountList
    }
}

function Complete-ProxyAccountCheck($Result, $Name) {
    $data = if ($Result['ok']) { $Result['data'] } else { @{ Ok = $false; Error = $Result['error'] } }
    $script:ProxyCheckResults[$Name] = $data
    if ($script:Ui.PageProxy.Visibility -eq 'Visible' -and $script:ProxyMode -eq 'view') { Update-ProxyAccountList }
    if ($data['Ok']) { Set-Status "Учётная запись «$Name» работает: $($data['Ip'])" 'ok' } else { Set-Status "Учётная запись «$Name»: $($data['Error'])" 'err' }
}

function Remove-ProxyAccountUi([string]$Name) {
    $users = @(Get-ProxyAccountUsers $Name)
    if ($users.Count) { Set-Status "Учётную запись «$Name» используют личности: $(Format-IdentityNameList $users). Сначала смените им прокси" 'warn'; return }
    $answer = Show-Dialog -Title "Удалить учётную запись «$Name»?" -Message 'Логин и пароль будут удалены из presets\proxy-accounts.json. Личности эту запись не используют.' -Buttons @('Удалить', 'Отмена') -Danger
    if ($answer.Index -ne 0) { return }
    Remove-ProxyAccount $Name
    $script:ProxyCheckResults.Remove($Name)
    Update-ProxyAccountList
    Set-Status "Учётная запись «$Name» удалена" 'ok'
}

# ---- форма учётной записи ----

function Open-ProxyForm([string]$Name) {
    $script:ProxyMode = 'form'
    $script:ProxyFormName = if ($Name) { $Name } else { $null }
    Show-ProxyPanel
}

function New-ProxyFormCard {
    $name = $script:ProxyFormName
    $raw = $null
    if ($name) { try { $raw = (Read-ProxyAccountsDocument)['accounts'][$name] } catch { $raw = $null } }
    $provider = if ($raw -and $raw['provider'] -and -not $raw.Contains('server')) { [string]$raw['provider'] } elseif ($raw) { 'custom' } else { 'dataimpulse' }
    $f = @{}
    $script:PxF = $f
    $rows = @()
    $all = Get-ProxyProviders
    $providers = @($all.Keys | ForEach-Object { @{ Text = $all[$_].Title + $(if ($all[$_].Errors.Count) { ' (ошибка в полях)' } elseif (-not $all[$_].Verified) { ' (не проверен)' }); Tag = $_ } }) + @(@{ Text = 'Свой шаблон логина целиком'; Tag = 'custom' })
    $f.Provider = New-PxCombo $providers $provider 260
    $f.Name = New-PxField $(if ($name) { $name } else { Get-FreeProxyAccountName $provider }) 'Field' 260
    $f.Name.IsEnabled = -not $name
    $f.Name.ToolTip = $(if ($name) { 'Имя учётной записи изменить нельзя: на него ссылаются личности' } else { 'По этому имени личности ссылаются на учётную запись: @имя country=id' })
    $rows += New-PxRow @(@('Поставщик', $f.Provider), @('Имя учётной записи', $f.Name))

    # Встроенный поставщик: логин, пароль, протокол.
    $f.Login = New-PxField $(if ($raw) { [string]$raw['login'] } else { '' }) 'Field' 260
    $f.Login.FontFamily = 'Consolas'
    $f.Password = New-Object System.Windows.Controls.PasswordBox
    $f.Password.Style = $script:Window.FindResource('PassField')
    $f.Password.Width = 260
    if ($raw -and $raw['password']) { $f.Password.Password = [string]$raw['password'] }
    $f.Protocol = New-PxCombo @(@{ Text = 'socks5'; Tag = 'socks5' }, @{ Text = 'http'; Tag = 'http' }) $(if ($raw -and $raw['protocol']) { [string]$raw['protocol'] } else { 'socks5' }) 120
    $f.ProviderBox = New-Object System.Windows.Controls.StackPanel
    [void]$f.ProviderBox.Children.Add((New-PxRow @(@('Логин из кабинета', $f.Login), @('Пароль', $f.Password), @('Протокол', $f.Protocol))))
    # Поставщик с липкостью портами: свой диапазон купленных портов (пусто — как у поставщика).
    $f.AccPorts = New-PxField $(if ($raw -and $raw['ports'] -and $provider -ne 'custom') { [string]$raw['ports'] } else { '' }) 'Field' 160
    $f.AccPortsRow = New-PxRow @(,@('Липкие порты учётной записи (пусто — как у поставщика)', $f.AccPorts))
    [void]$f.ProviderBox.Children.Add($f.AccPortsRow)
    $f.ProviderNote = New-Text '' 'DimBrush' 12
    $f.ProviderNote.Margin = '0,8,0,0'
    [void]$f.ProviderBox.Children.Add($f.ProviderNote)
    $rows += $f.ProviderBox

    # Свой: адрес шлюза, шаблон логина, пароль, срок сеанса.
    $f.Server = New-PxField $(if ($raw -and $raw['server']) { [string]$raw['server'] } else { 'socks5://' }) 'Field' 340
    $f.Server.FontFamily = 'Consolas'
    $f.Username = New-PxField $(if ($raw -and $raw['username']) { [string]$raw['username'] } else { '' }) 'Field' 560
    $f.Username.FontFamily = 'Consolas'
    $f.CustomPassword = New-Object System.Windows.Controls.PasswordBox
    $f.CustomPassword.Style = $script:Window.FindResource('PassField')
    $f.CustomPassword.Width = 260
    if ($raw -and $raw['password'] -and $provider -eq 'custom') { $f.CustomPassword.Password = [string]$raw['password'] }
    $f.Ttl = New-PxField $(if ($raw -and $raw['ttl']) { [string]$raw['ttl'] } else { '' }) 'Field' 80
    $f.Ports = New-PxField $(if ($raw -and $raw['ports']) { [string]$raw['ports'] } else { '' }) 'Field' 140
    $f.CustomBox = New-Object System.Windows.Controls.StackPanel
    [void]$f.CustomBox.Children.Add((New-PxRow @(@('Шлюз: socks5://хост:порт или http://…', $f.Server), @('Пароль', $f.CustomPassword))))
    [void]$f.CustomBox.Children.Add((New-PxRow @(,@('Шаблон логина', $f.Username))))
    [void]$f.CustomBox.Children.Add((New-PxRow @(@('Срок сеанса ({ttl})', $f.Ttl), @('Порты ({port}), например 10000-10099', $f.Ports))))
    $hint = New-Text ("Подстановки: {country} {state} {city} {asn} — фильтр личности, {session} — метка сеанса (лаунчер меняет её для нового IP), {ttl} — срок сеанса. " +
        "[ … ] — необязательная часть: опускается, если значения нет. Пример: МОЙЛОГИН-country-{country}[-city-{city}]-session-{session}. " +
        "Липкость — {session} в логине или {port} в шлюзе с диапазоном портов.") 'DimBrush' 12
    $hint.Margin = '0,8,0,0'
    [void]$f.CustomBox.Children.Add($hint)
    $rows += $f.CustomBox

    $f.Error = New-Text '' 'ErrBrush' 12.5
    $f.Error.Margin = '0,8,0,0'
    $rows += $f.Error
    $bar = New-Object System.Windows.Controls.StackPanel
    $bar.Orientation = 'Horizontal'
    $bar.Margin = '0,12,0,0'
    $save = New-Button 'Сохранить' ([string][char]0xE74E) { Save-ProxyFormUi } $null 'BtnPrimary'
    $save.Margin = '0,0,8,0'
    [void]$bar.Children.Add($save)
    [void]$bar.Children.Add((New-Button 'Отмена' '' { $script:ProxyMode = 'view'; Show-ProxyPanel } $null))
    $rows += $bar

    $f.Provider.Add_SelectionChanged({ Invoke-Safe { Update-ProxyFormMode } })
    Update-ProxyFormMode
    return New-Card $(if ($name) { "Учётная запись «$name»" } else { 'Новая учётная запись' }) $rows
}

function Update-ProxyFormMode {
    $f = $script:PxF
    $key = Get-ComboTag $f.Provider
    $custom = $key -eq 'custom'
    $f.ProviderBox.Visibility = if ($custom) { 'Collapsed' } else { 'Visible' }
    $f.CustomBox.Visibility = if ($custom) { 'Visible' } else { 'Collapsed' }
    if (-not $custom) {
        $p = Get-ProxyProvider $key
        $ports = if ($p.Sticky -eq 'ports') { "липкие порты $($p.PortFrom)-$($p.PortTo)" } else { (@($p.Ports.Keys | ForEach-Object { "$($p.Ports[$_]) ($_)" }) -join ' / ') }
        $f.ProviderNote.Text = ("Шлюз $($p.Host), $ports$(if ($p.MaxTtl) { ", сеанс до $($p.MaxTtl) $($p.TtlUnit)" }). $($p.Note)" +
            $(if ($p.Errors.Count) { " Ошибка в полях поставщика: $($p.Errors -join '; ')" }))
        $f.ProviderNote.Foreground = Get-Brush $(if ($p.Errors.Count) { 'ErrBrush' } elseif ($p.Verified) { 'DimBrush' } else { 'WarnBrush' })
        $f.AccPortsRow.Visibility = if ($p.Sticky -eq 'ports') { 'Visible' } else { 'Collapsed' }
    }
    $base = $f.Name.Text -replace '-\d+$', ''
    if ($f.Name.IsEnabled -and ($base -eq 'proxy' -or (Get-ProxyProviders).Contains($base))) {
        $f.Name.Text = Get-FreeProxyAccountName $(if ($custom) { 'proxy' } else { $key })
    }
}

function Save-ProxyFormUi {
    $f = $script:PxF
    $key = Get-ComboTag $f.Provider
    $name = $f.Name.Text.Trim()
    try {
        if (-not $script:ProxyFormName) {
            if ($name -notmatch '^[\w.-]+$') { throw 'имя учётной записи: латиница, цифры, точка, дефис, подчёркивание' }
            if ((Read-ProxyAccounts).Accounts.Contains($name)) { throw "учётная запись «$name» уже существует" }
        }
        $form = if ($key -eq 'custom') {
            @{ Provider = 'custom'; Server = $f.Server.Text; Username = $f.Username.Text; Password = $f.CustomPassword.Password; Ttl = $f.Ttl.Text.Trim(); Ports = $f.Ports.Text.Trim() }
        } else {
            @{ Provider = $key; Login = $f.Login.Text; Password = $f.Password.Password; Protocol = (Get-ComboTag $f.Protocol)
               Ports = $(if ((Get-ProxyProvider $key).Sticky -eq 'ports') { $f.AccPorts.Text.Trim() } else { '' }) }
        }
        if ($form['Ttl'] -and $form['Ttl'] -notmatch '^\d+$') { throw 'срок сеанса: целое число' }
        # Своё примечание у учётной записи сохраняется.
        if ($script:ProxyFormName) {
            $old = (Read-ProxyAccountsDocument)['accounts'][$name]
            if ($old -and $old['note'] -and -not ($old['provider'] -and $key -ne 'custom')) { $form['Note'] = $old['note'] }
        }
        [void](Save-ProxyAccount $name (New-ProxyAccountValue $form))
    } catch { $f.Error.Text = $_.Exception.Message; return }
    $script:ProxyMode = 'view'
    $script:ProxyCheckResults.Remove($name)
    Update-ProxyAccountList $name
    $users = @(Get-ProxyAccountUsers $name).Count
    Set-Status ("Учётная запись «$name» сохранена" + $(if ($users) { " — применяется к личностям: $users" } else { ' — проверьте её кнопкой «Проверить учётную запись»' })) 'ok'
}

# ---- туннели ----
#
# Локальные прокси поверх ссылок VPN-сервиса (tunnels.ps1): ядро sing-box, список
# туннелей с портами, добавление ссылок и подписки, проверка выхода.

$script:TunnelChecks = @{}      # итог «Проверить» в этом окне: имя -> @{ Ok; Text; Error; Ms; Info }
$script:TnF = @{}               # поля добавления: ссылки, имя, подписка
$script:TnDraft = @{ Links = ''; Name = ''; Folder = ''; SubName = 'vpn'; SubUrl = '' }   # текст полей между перерисовками

function Open-ProxyTunnels {
    $script:ProxyMode = 'tunnels'
    Show-ProxyPanel
}

# Из карточки личности: раздел «Прокси», вид туннелей.
function Open-ProxyTunnelsPage {
    $script:ProxyMode = 'tunnels'
    if ($script:Ui.NavProxy.IsChecked) { Show-ProxyPanel } else { $script:Ui.NavProxy.IsChecked = $true }
}

function Save-TunnelDraft {
    $f = $script:TnF
    if ($f.Links) { $script:TnDraft.Links = $f.Links.Text; $script:TnDraft.Name = $f.Name.Text; $script:TnDraft.Folder = $f.Folder.Text; $script:TnDraft.SubName = $f.SubName.Text; $script:TnDraft.SubUrl = $f.SubUrl.Text }
}

function Update-TunnelsView {
    if ($script:Ui.PageProxy.Visibility -eq 'Visible' -and $script:ProxyMode -eq 'tunnels') { Save-TunnelDraft; Show-ProxyPanel }
}

function New-ProxyTunnelsView {
    $out = @()
    $head = New-Text 'Туннели' 'TextBrush' 20 -Bold
    $head.Margin = '0,0,0,6'
    $out += $head
    $intro = New-Text ('Туннель — локальный прокси поверх ссылки VPN-сервиса (vless://, vmess://, trojan://, ss://, hysteria2://, tuic://). ' +
        'Ядро sing-box открывает для каждого туннеля свой порт на 127.0.0.1 и связывает его со своим сервером, поэтому личности на разных туннелях выходят в интернет с разных адресов. ' +
        'Личности туннель задаётся в карточке «Прокси» («Задать прокси…» или «Изменить…»): tunnel:имя. Ядро запускается само перед проверкой прокси и запуском браузера.') 'DimBrush' 12.5
    $intro.Margin = '0,0,0,10'
    $out += $intro
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,0,0,12'
    $all = Read-Tunnels
    if ($all.Tunnels.Count) {
        $log = New-Button 'Журнал IP туннелей' ([string][char]0xE81C) { Open-IpJournal '' '*' } $null 'BtnGhost'
        $log.Margin = '0,0,8,6'
        $log.ToolTip = 'Адреса выхода туннелей по датам: проверки и запуски личностей на туннелях'
        [void]$bar.Children.Add($log)
        $checkAll = New-Button 'Проверить все' ([string][char]0xE9D9) { Start-TunnelCheckUi '' } $null
        $checkAll.Margin = '0,0,8,6'
        $checkAll.IsEnabled = -not (Test-TaskRunning 'tunnel-check')
        $checkAll.ToolTip = 'Адрес выхода, страна и провайдер каждого туннеля'
        [void]$bar.Children.Add($checkAll)
    }
    $out += $bar
    $out += New-TunnelCoreCard
    $out += New-TunnelAddCard
    foreach ($e in $all.Errors) { $out += New-Card 'Файл туннелей' @(New-Text $e 'ErrBrush' 12.5) 'err' }
    foreach ($s in $all.Subscriptions.Values) { $out += New-TunnelSubscriptionCard $s }
    $users = Get-TunnelUsersMap
    # Туннели по папкам (свёртка помнится в настройках окна этой машины), без папки — в конце.
    $folders = Get-TunnelFolders $all
    $collapsed = @(Get-LauncherSetting 'tunnelFoldersCollapsed' @())
    $named = @($folders.Keys | Where-Object { $_ } | Sort-Object)
    foreach ($f in $named) {
        $isCollapsed = $collapsed -contains $f
        $out += New-TunnelFolderHeader $f @($folders[$f]) $isCollapsed $users
        if ($isCollapsed) { continue }
        foreach ($t in $folders[$f]) { $out += New-TunnelCard $t @($users[$t.Name]) }
    }
    if ($folders.Contains('')) {
        if ($named.Count) { $out += New-TunnelFolderHeader '' @($folders['']) $false $users }
        foreach ($t in $folders['']) { $out += New-TunnelCard $t @($users[$t.Name]) }
    }
    return $out
}

# Заголовок папки туннелей: щелчок сворачивает и разворачивает, меню — переименование.
function New-TunnelFolderHeader([string]$Folder, $Tunnels, [bool]$Collapsed, $Users) {
    $border = New-Object System.Windows.Controls.Border
    $border.Background = Get-Brush 'PanelBrush'
    $border.BorderBrush = Get-Brush 'LineBrush'
    $border.BorderThickness = '0,0,0,1'
    $border.Padding = '6,6,6,6'
    $border.Margin = '0,6,0,8'
    $panel = New-Object System.Windows.Controls.DockPanel
    $glyph = New-Object System.Windows.Controls.TextBlock
    $glyph.FontFamily = $script:Window.FindResource('IconFont')
    $glyph.FontSize = 11
    $glyph.Margin = '0,3,8,0'
    $glyph.Foreground = Get-Brush 'DimBrush'
    $glyph.Text = if (-not $Folder) { [string][char]0xE8B7 } elseif ($Collapsed) { [string][char]0xE76C } else { [string][char]0xE70D }
    [void]$panel.Children.Add($glyph)
    $count = @($Tunnels).Count
    $people = @($Tunnels | ForEach-Object { @($Users[$_.Name]) } | Where-Object { $_ }).Count
    $title = New-Text $(if ($Folder) { $Folder } else { 'Без папки' }) 'TextBrush' 13.5 -Bold
    [void]$panel.Children.Add($title)
    $meta = New-Text (" · туннелей: $count" + $(if ($people) { " · личностей: $people" } else { '' })) 'DimBrush' 12.5
    $meta.Margin = '0,1,0,0'
    [void]$panel.Children.Add($meta)
    $border.Child = $panel
    if ($Folder) {
        $border.Cursor = [System.Windows.Input.Cursors]::Hand
        $border.ToolTip = $(if ($Collapsed) { 'Развернуть папку' } else { 'Свернуть папку' }) + '; правый щелчок — переименовать или убрать папку'
        [System.Windows.Automation.AutomationProperties]::SetName($border, "Папка туннелей $Folder")
        $border.Tag = $Folder
        $border.Add_MouseLeftButtonUp({ $f = [string]$this.Tag; Invoke-Safe { Switch-TunnelFolder $f } })
        $menu = New-Object System.Windows.Controls.ContextMenu
        $menu.Style = $script:Window.FindResource('MenuDark')
        [void]$menu.Items.Add((New-MenuItem $(if ($Collapsed) { 'Развернуть' } else { 'Свернуть' }) 0xE70D { param($f) Switch-TunnelFolder $f } -Argument $Folder))
        [void]$menu.Items.Add((New-MenuItem 'Переименовать папку…' 0xE8AC { param($f) Rename-TunnelFolderUi $f } -Argument $Folder))
        [void]$menu.Items.Add((New-MenuItem 'Убрать папку (туннели — без папки)' 0xE711 { param($f) Remove-TunnelFolderUi $f } -Argument $Folder))
        $border.ContextMenu = $menu
    }
    return $border
}

function Switch-TunnelFolder([string]$Folder) {
    $list = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-LauncherSetting 'tunnelFoldersCollapsed' @())) { if ($f) { [void]$list.Add([string]$f) } }
    if ($list -contains $Folder) { $list.Remove($Folder) } else { [void]$list.Add($Folder) }
    Set-LauncherSetting 'tunnelFoldersCollapsed' @($list)
    Update-TunnelsView
}

function Get-TunnelFolderNames { return @((Read-Tunnels).Tunnels.Values | ForEach-Object { $_.Folder } | Where-Object { $_ } | Sort-Object -Unique) }

function Move-TunnelFolderUi([string]$Name) {
    $t = (Read-Tunnels).Tunnels[$Name]
    $have = @(Get-TunnelFolderNames)
    $answer = Show-Dialog -Title "Папка туннеля «$Name»" -WithInput -InputText $(if ($t) { $t.Folder } else { '' }) -Buttons @('Сохранить', 'Отмена') `
        -Message ("Имя папки в списке туннелей (до 60 знаков). Пусто — без папки. Папки не влияют на имена и порты туннелей." +
                  $(if ($have.Count) { "`nЕсть: $($have -join ', ')." } else { '' })) `
        -Validate { param($text) if ($text.Trim().Length -gt 60) { return 'до 60 знаков' }; return $null }
    if ($answer.Index -ne 0) { return }
    $f = ConvertTo-TunnelFolderName $answer.Text
    try { [void](Set-TunnelFolder @($Name) $f) } catch { Set-Status "Папка не задана: $($_.Exception.Message)" 'err'; return }
    Update-TunnelsView
    Set-Status $(if ($f) { "Туннель «$Name» → папка «$f»" } else { "Туннель «$Name» — без папки" }) 'ok'
}

function Rename-TunnelFolderUi([string]$Folder) {
    $answer = Show-Dialog -Title "Переименовать папку «$Folder»" -WithInput -InputText $Folder -Buttons @('Переименовать', 'Отмена') `
        -Message 'Если папка с таким именем уже есть, папки объединятся.' `
        -Validate { param($text) $n = $text.Trim(); if (-not $n) { return 'введите имя папки' }; if ($n.Length -gt 60) { return 'до 60 знаков' }; return $null }
    if ($answer.Index -ne 0) { return }
    $new = ConvertTo-TunnelFolderName $answer.Text
    $n = Rename-TunnelFolder $Folder $new
    $c = @(Get-LauncherSetting 'tunnelFoldersCollapsed' @())
    if ($c -contains $Folder) { Set-LauncherSetting 'tunnelFoldersCollapsed' @(@($c | Where-Object { $_ -ne $Folder }) + $new | Select-Object -Unique) }
    Update-TunnelsView
    Set-Status "Папка «$Folder» → «$new» (туннелей: $n)" 'ok'
}

function Remove-TunnelFolderUi([string]$Folder) {
    $names = @((Read-Tunnels).Tunnels.Values | Where-Object { $_.Folder -ceq $Folder } | ForEach-Object { $_.Name })
    [void](Set-TunnelFolder $names '')
    Update-TunnelsView
    Set-Status "Папка «$Folder» убрана: туннели ($($names.Count)) — без папки" 'ok'
}

function New-TunnelCoreCard {
    $st = Get-TunnelCoreState
    $rows = @()
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,8,0,0'
    if (-not $st.Installed) {
        $installing = Test-TaskRunning 'runtime'
        $rows += 'sing-box не установлен. Загрузка ~33 МБ с GitHub (SagerNet/sing-box 1.14.7), SHA256 архива сверяется с закреплённым. Хранится в runtime\sing-box\, общий для VM и хоста.'
        if ($installing) { $rows += New-Text ('Установка… ' + (Get-TaskLastLine 'runtime')) 'DimBrush' 12 }
        $b = New-Button $(if ($installing) { 'Установка…' } else { 'Установить sing-box' }) ([string][char]0xE896) { Start-SingBoxInstall } $null 'BtnPrimary'
        $b.IsEnabled = -not $installing
        [void]$bar.Children.Add($b)
        $rows += $bar
        return New-Card 'Ядро sing-box' $rows 'warn'
    }
    $rows += @{ K = 'Состояние'; V = $(if ($st.Running) { "работает · PID $($st.Pid) · запущено $($st.Started) · порты $(@($st.Ports) -join ', ')" } else { 'остановлено: запустится само при проверке прокси или запуске личности' }) }
    $rows += @{ K = 'Журнал'; V = (Join-Path $TunnelStateDir 'sing-box.log'); Mono = $true }
    $tail = @(Get-SingBoxLogTail 3)
    if ($tail.Count) {
        $t = New-Text ($tail -join "`n") 'DimBrush' 11.5 -Mono
        $t.Margin = '0,4,0,0'
        $rows += $t
    }
    $start = New-Button $(if ($st.Running) { 'Перезапустить' } else { 'Запустить' }) ([string][char]0xE768) { Start-TunnelCoreUi } $null
    $start.Margin = '0,0,8,6'
    $start.ToolTip = 'Перезапуск прерывает соединения открытых браузеров на этих туннелях: браузер переподключается сам'
    [void]$bar.Children.Add($start)
    $stop = New-Button 'Остановить' ([string][char]0xE71A) { Stop-TunnelCoreUi } $null 'BtnGhost'
    $stop.Margin = '0,0,8,6'
    $stop.IsEnabled = $st.Running
    $stop.ToolTip = 'Остановить ядро: браузеры на туннелях потеряют сеть до следующего запуска'
    [void]$bar.Children.Add($stop)
    $folder = New-Button 'Папка ядра' ([string][char]0xE8B7) {
        [void][IO.Directory]::CreateDirectory($TunnelStateDir)
        Start-Process explorer.exe -ArgumentList ('"' + $TunnelStateDir + '"')
    } $null 'BtnGhost'
    $folder.Margin = '0,0,8,6'
    $folder.ToolTip = 'config.json, sing-box.log и state.json ядра этой машины'
    [void]$bar.Children.Add($folder)
    $rows += $bar
    return New-Card 'Ядро sing-box' $rows
}

function New-TunnelAddCard {
    $f = @{}
    $script:TnF = $f
    $rows = @()
    $f.Links = New-PxField $script:TnDraft.Links 'Field'
    $f.Links.AcceptsReturn = $true
    $f.Links.TextWrapping = 'Wrap'
    $f.Links.VerticalScrollBarVisibility = 'Auto'
    $f.Links.Height = 92
    $f.Links.VerticalContentAlignment = 'Top'
    $f.Links.FontFamily = 'Consolas'
    $f.Links.FontSize = 12
    [System.Windows.Automation.AutomationProperties]::SetName($f.Links, 'Ссылки VPN-сервиса')
    $rows += New-PxLabel 'Ссылки VPN-сервиса — по одной на строку (или содержимое подписки в base64)'
    $rows += $f.Links
    $f.Name = New-PxField $script:TnDraft.Name 'Field' 160
    $f.Name.ToolTip = 'Только для одной ссылки. Пусто — имя из названия в ссылке (флаг 🇳🇱 → nl)'
    $f.Folder = New-PxField $script:TnDraft.Folder 'Field' 180
    $f.Folder.ToolTip = 'Папка в списке туннелей для всех добавляемых ссылок. Пусто — без папки'
    $add = New-Button 'Добавить' ([string][char]0xE710) { Add-TunnelsUi } $null 'BtnPrimary'
    $add.VerticalAlignment = 'Bottom'
    $row = New-PxRow @(@('Имя туннеля (необязательно)', $f.Name), @('Папка (необязательно)', $f.Folder))
    [void]$row.Children.Add($add)
    $rows += $row
    $f.SubName = New-PxField $script:TnDraft.SubName 'Field' 120
    $f.SubUrl = New-PxField $script:TnDraft.SubUrl 'Field' 420
    $f.SubUrl.FontFamily = 'Consolas'
    $running = Test-TaskRunning 'tunnel-sub'
    $sub = New-Button $(if ($running) { 'Загрузка…' } else { 'Добавить подписку' }) ([string][char]0xE896) { Start-TunnelSubscriptionUi '' } $null
    $sub.VerticalAlignment = 'Bottom'
    $sub.IsEnabled = -not $running
    $sub.ToolTip = 'Загрузить список серверов по адресу подписки: каждый сервер — свой туннель. Повторная загрузка обновляет ссылки, имена и порты сохраняются'
    $srow = New-PxRow @(@('Имя подписки', $f.SubName), @('Адрес подписки (https://…)', $f.SubUrl))
    [void]$srow.Children.Add($sub)
    $rows += $srow
    $hint = New-Text ('Имя туннеля — латиница, цифры, точка, дефис. Порт — следующий свободный от 10801 и дальше не меняется; порты удалённых туннелей повторно не выдаются. ' +
        'Туннели подписки попадают в папку с её именем. Ссылки хранятся в presets\tunnels.json: в git не попадают, входят в резервную копию.') 'DimBrush' 12
    $hint.Margin = '0,8,0,0'
    $rows += $hint
    $f.Error = New-Text '' 'ErrBrush' 12.5
    $f.Error.Margin = '0,6,0,0'
    $rows += $f.Error
    return New-Card 'Добавить туннели' $rows
}

function New-TunnelSubscriptionCard($s) {
    $rows = @()
    $rows += @{ K = 'Адрес'; V = $s.Url; Mono = $true }
    $count = @((Read-Tunnels).Tunnels.Values | Where-Object { $_.Subscription -eq $s.Name }).Count
    $rows += @{ K = 'Туннели'; V = "$count · обновлена $($s.Updated)" }
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,8,0,0'
    $running = Test-TaskRunning 'tunnel-sub'
    $upd = New-Button $(if ($running) { 'Загрузка…' } else { 'Обновить' }) ([string][char]0xE72C) { param($n) Start-TunnelSubscriptionUi $n } $s.Name
    $upd.IsEnabled = -not $running
    $upd.Margin = '0,0,8,6'
    [void]$bar.Children.Add($upd)
    $del = New-Button 'Удалить подписку' ([string][char]0xE74D) { param($n) Remove-TunnelSubscriptionUi $n } $s.Name 'BtnGhost'
    $del.Margin = '0,0,8,6'
    [void]$bar.Children.Add($del)
    $rows += $bar
    return New-Card "Подписка «$($s.Name)»" $rows
}

function New-TunnelCard($t, $Users) {
    $rows = @()
    $tone = ''
    $users = @($Users | Where-Object { $_ })
    $rows += @{ K = 'Для личности'; V = "tunnel:$($t.Name)"; Mono = $true }
    if ($t.Port) { $rows += @{ K = 'Для программ'; V = "socks5://${TunnelHost}:$($t.Port) · http://${TunnelHost}:$($t.Port)"; Mono = $true } }
    if ($t.Protocol) { $rows += @{ K = 'Сервер'; V = "$($t.Kind) · $($t.Server):$($t.ServerPort)" } }
    if ($t.Title) { $rows += @{ K = 'Название'; V = $t.Title } }
    if ($t.Subscription) { $rows += @{ K = 'Подписка'; V = $t.Subscription } }
    if ($t.Missing) { $rows += New-Text 'В подписке этого сервера больше нет: туннель оставлен, потому что на нём есть личности. Смените им прокси.' 'WarnBrush' 12.5; $tone = 'warn' }
    $rows += @{ K = 'Личности'; V = $(if ($users.Count) { "$($users.Count): $(Format-IdentityNameList $users)" } else { 'пока ни одной' }) }
    $lastIp = @(Get-IpLog '' $t.Name 0 20 | Where-Object { $_.ok -and $_.ip }) | Select-Object -First 1
    if ($lastIp) { $rows += @{ K = 'Последний IP'; V = ('{0}{1}{2} · {3}' -f $lastIp.ip, $(if ($lastIp.asn) { " AS$($lastIp.asn)" }), $(if ($lastIp.city) { " · $($lastIp.city)" }), ([string]$lastIp.t).Substring(0, 16)) } }
    if ($users.Count -gt 1) { $rows += New-Text 'У личностей на одном туннеле один IP выхода: сайты могут связать их между собой.' 'WarnBrush' 12.5; if (-not $tone) { $tone = 'warn' } }
    foreach ($e in $t.Errors) { $rows += New-Text "! $e" 'ErrBrush' 12.5; $tone = 'err' }
    $running = (Test-TaskRunning "tunnel:$($t.Name)") -or (Test-TaskRunning 'tunnel-check')
    $r = $script:TunnelChecks[$t.Name]
    if ($running) { $rows += New-Text 'Проверка…' 'DimBrush' 12.5 }
    elseif ($r) {
        if ($r['Ok']) {
            $rows += New-Text ('Работает: {0} · {1} мс' -f $r['Text'], $r['Ms']) 'OkBrush' 12.5
            if ($r['Info'] -and $r['Info']['Hosting']) { $rows += New-Text 'Адрес дата-центра (ip-api): для регистраций хуже домашнего (резидентного) прокси.' 'WarnBrush' 12.5 }
            # База адресов (журнал IP): тот же выход у другого туннеля или личности.
            if ($r['SeenText']) { $rows += New-Text "! $($r['SeenText'])" 'WarnBrush' 12.5; if (-not $tone) { $tone = 'warn' } }
        } else { $rows += New-Text ('Не работает: ' + $r['Error']) 'ErrBrush' 12.5; if ($tone -ne 'err') { $tone = 'warn' } }
    }
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,8,0,0'
    $check = New-Button $(if ($running) { 'Проверка…' } else { 'Проверить' }) ([string][char]0xE9D9) { param($n) Start-TunnelCheckUi $n } $t.Name 'BtnPrimary'
    $check.IsEnabled = -not $running -and -not $t.Errors.Count
    $check.ToolTip = 'Через туннель: адрес выхода, страна, провайдер (ASN), признак дата-центра'
    $check.Margin = '0,0,8,6'
    [void]$bar.Children.Add($check)
    $copyRef = New-Button 'Копировать для личности' ([string][char]0xE8C8) { param($n) [System.Windows.Clipboard]::SetText("tunnel:$n"); Set-Status "Скопировано: tunnel:$n — вставьте в поле прокси личности" 'ok' } $t.Name
    $copyRef.ToolTip = "tunnel:$($t.Name) — для поля прокси личности. Ссылка по имени не зависит от номера порта"
    $copyRef.Margin = '0,0,8,6'
    [void]$bar.Children.Add($copyRef)
    $copy = New-Button 'Копировать адрес' ([string][char]0xE8C8) { param($p) [System.Windows.Clipboard]::SetText("socks5://${TunnelHost}:$p"); Set-Status "Скопировано: socks5://${TunnelHost}:$p" 'ok' } $t.Port
    $copy.IsEnabled = [bool]$t.Port
    $copy.ToolTip = 'socks5://127.0.0.1:порт — для других программ. Личность с этим адресом тоже считается личностью туннеля'
    $copy.Margin = '0,0,8,6'
    [void]$bar.Children.Add($copy)
    $folderBtn = New-Button 'Папка…' ([string][char]0xE8B7) { param($n) Move-TunnelFolderUi $n } $t.Name 'BtnGhost'
    $folderBtn.Margin = '0,0,8,6'
    $folderBtn.ToolTip = $(if ($t.Folder) { "Сейчас: «$($t.Folder)». Перенести в другую папку или убрать из папки" } else { 'Перенести в папку списка туннелей' })
    [void]$bar.Children.Add($folderBtn)
    $ren = New-Button 'Переименовать…' ([string][char]0xE8AC) { param($n) Rename-TunnelUi $n } $t.Name
    $ren.Margin = '0,0,8,6'
    [void]$bar.Children.Add($ren)
    $log = New-Button 'Журнал IP' ([string][char]0xE81C) { param($n) Open-IpJournal '' $n } $t.Name 'BtnGhost'
    $log.Margin = '0,0,8,6'
    $log.ToolTip = 'Адреса выхода этого туннеля по датам'
    [void]$bar.Children.Add($log)
    $del = New-Button 'Удалить' ([string][char]0xE74D) { param($n) Remove-TunnelUi $n } $t.Name 'BtnGhost'
    $del.Margin = '0,0,8,6'
    [void]$bar.Children.Add($del)
    $rows += $bar
    return New-Card $t.Name $rows $tone
}

function Add-TunnelsUi {
    $f = $script:TnF
    $f.Error.Text = ''
    try { $r = Add-Tunnels $f.Links.Text $f.Name.Text.Trim() '' $f.Folder.Text } catch { $f.Error.Text = $_.Exception.Message; return }
    $script:TnDraft.Folder = $f.Folder.Text
    $failed = @($r.Failed | ForEach-Object { "$($_.Link): $($_.Error)" })
    $script:TnDraft.Links = $(if ($failed.Count) { (@($r.Failed | ForEach-Object { $_.Link }) -join "`r`n") } else { '' })
    $script:TnDraft.Name = ''
    Show-ProxyPanel
    if ($failed.Count) { $script:TnF.Error.Text = 'Не добавлены: ' + ($failed -join '; ') }
    $msg = if ($r.Added.Count) { "Добавлены туннели: $(@($r.Added | ForEach-Object { "$($_.Name) (порт $($_.Port))" }) -join ', ')" } else { 'Новых туннелей нет' }
    if ($r.Skipped.Count) { $msg += "; уже были: $(@($r.Skipped | ForEach-Object { $_.Name }) -join ', ')" }
    Set-Status $msg $(if ($failed.Count) { 'warn' } elseif ($r.Added.Count) { 'ok' } else { '' })
}

function Start-TunnelSubscriptionUi([string]$Name) {
    $url = $null
    if (-not $Name) {
        $f = $script:TnF
        $Name = $f.SubName.Text.Trim()
        $url = $f.SubUrl.Text.Trim()
        $f.Error.Text = ''
        if (-not (Test-TunnelName $Name)) { $f.Error.Text = 'Имя подписки: латиница, цифры, точка, дефис'; return }
        if ($url -notmatch '^https?://') { $f.Error.Text = 'Адрес подписки: https://… (ссылка из личного кабинета VPN-сервиса)'; return }
        Save-TunnelDraft
    }
    if (Start-BackgroundTask 'tunnel-sub' 'tunnel-subscription' @{ name = $Name; url = $url } 'Complete-TunnelSubscription' $Name) {
        Set-Status "Загрузка подписки «$Name»…"
        Update-TunnelsView
    }
}

function Complete-TunnelSubscription($Result, $Name) {
    if ($Result['ok']) {
        $d = $Result['data']
        $parts = @()
        if (@($d['Added']).Count) { $parts += "добавлены $(@($d['Added'] | ForEach-Object { $_['Name'] }) -join ', ')" }
        if (@($d['Updated']).Count) { $parts += "обновлены $(@($d['Updated']) -join ', ')" }
        if (@($d['Removed']).Count) { $parts += "удалены $(@($d['Removed']) -join ', ')" }
        if (@($d['Kept']).Count) { $parts += "нет в подписке, оставлены для личностей: $(@($d['Kept']) -join ', ')" }
        if (@($d['Failed']).Count) { $parts += "не разобраны: $(@($d['Failed'] | ForEach-Object { $_['Error'] }) -join '; ')" }
        if ($script:TnDraft.SubUrl) { $script:TnDraft.SubUrl = '' }
        Set-Status ("Подписка «$Name»: " + $(if ($parts.Count) { $parts -join '; ' } else { 'без изменений' })) $(if (@($d['Failed']).Count -or @($d['Kept']).Count) { 'warn' } else { 'ok' })
    } else { Set-Status "Подписка «$Name» не загружена: $($Result['error'])" 'err' }
    $script:TnDraft.Links = $(if ($script:TnF.Links) { $script:TnF.Links.Text } else { $script:TnDraft.Links })
    if ($script:Ui.PageProxy.Visibility -eq 'Visible' -and $script:ProxyMode -eq 'tunnels') { Show-ProxyPanel }
}

function Remove-TunnelSubscriptionUi([string]$Name) {
    $count = @((Read-Tunnels).Tunnels.Values | Where-Object { $_.Subscription -eq $Name }).Count
    $answer = Show-Dialog -Title "Удалить подписку «$Name»?" -Buttons @('Удалить', 'Отмена') -Danger `
        -Message "Её туннели ($count) будут удалены. Туннели, на которых есть личности, останутся как отдельные, без подписки."
    if ($answer.Index -ne 0) { return }
    $kept = @(Remove-TunnelSubscription $Name)
    Update-TunnelsView
    Set-Status ("Подписка «$Name» удалена" + $(if ($kept.Count) { "; оставлены туннели с личностями: $($kept -join ', ')" } else { '' })) 'ok'
}

function Start-TunnelCheckUi([string]$Name) {
    $key = if ($Name) { "tunnel:$Name" } else { 'tunnel-check' }
    if ($Name) { $script:TunnelChecks.Remove($Name) } else { $script:TunnelChecks.Clear() }
    if (Start-BackgroundTask $key 'tunnel-check' @{ name = $Name } 'Complete-TunnelCheck' $Name) {
        Set-Status $(if ($Name) { "Проверка туннеля «$Name»…" } else { 'Проверка всех туннелей…' })
        Update-TunnelsView
    }
}

function Complete-TunnelCheck($Result, $Name) {
    if (-not $Result['ok']) {
        if ($Name) { $script:TunnelChecks[$Name] = @{ Ok = $false; Error = $Result['error'] } }
        Set-Status "Проверка туннелей: $($Result['error'])" 'err'
    } else {
        $list = @($Result['data'])
        foreach ($c in $list) { $script:TunnelChecks[[string]$c['Name']] = $c }
        $bad = @($list | Where-Object { -not $_['Ok'] })
        if ($Name -and $list.Count -eq 1) {
            $c = $list[0]
            if ($c['Ok']) { Set-Status "Туннель «$Name» работает: $($c['Text'])" 'ok' } else { Set-Status "Туннель «$Name»: $($c['Error'])" 'err' }
        } else {
            Set-Status ("Проверено туннелей: $($list.Count), работают: $($list.Count - $bad.Count)" + $(if ($bad.Count) { "; не работают: $(@($bad | ForEach-Object { $_['Name'] }) -join ', ')" } else { '' })) $(if ($bad.Count) { 'warn' } else { 'ok' })
        }
    }
    Update-TunnelsView
}

function Rename-TunnelUi([string]$Name) {
    $answer = Show-Dialog -Title "Переименовать туннель «$Name»" -WithInput -InputText $Name -Buttons @('Переименовать', 'Отмена') `
        -Message 'Новое имя: латиница, цифры, точка, дефис. Личности на этом туннеле будут переписаны на новое имя.' `
        -Validate { param($text) $n = $text.Trim(); if (-not (Test-TunnelName $n)) { return 'латиница, цифры, точка, дефис, _ (до 40 знаков)' }; return $null }
    if ($answer.Index -ne 0) { return }
    $new = $answer.Text.Trim()
    try { $users = @(Rename-Tunnel $Name $new) } catch { Set-Status "Не переименован: $($_.Exception.Message)" 'err'; return }
    if ($script:TunnelChecks.Contains($Name)) { $script:TunnelChecks[$new] = $script:TunnelChecks[$Name]; $script:TunnelChecks.Remove($Name) }
    if ($users.Count) { Import-Summaries }
    Update-TunnelsView
    Set-Status ("Туннель «$Name» переименован в «$new»" + $(if ($users.Count) { "; личности переписаны: $($users.Count)" } else { '' })) 'ok'
}

function Remove-TunnelUi([string]$Name) {
    $users = @(Get-TunnelUsers $Name)
    if ($users.Count) { Set-Status "Туннель «$Name» используют личности: $(Format-IdentityNameList $users). Сначала смените им прокси" 'warn'; return }
    $port = (Read-Tunnels).Tunnels[$Name].Port
    $answer = Show-Dialog -Title "Удалить туннель «$Name»?" -Buttons @('Удалить', 'Отмена') -Danger `
        -Message ("Ссылка будет удалена из presets\tunnels.json (прежний файл — tunnels.json.bak). Личности этот туннель не используют. " +
                  "Порты других туннелей не меняются$(if ($port) { "; порт $port новым туннелям не выдаётся" }).")
    if ($answer.Index -ne 0) { return }
    Remove-Tunnel $Name
    $script:TunnelChecks.Remove($Name)
    Update-TunnelsView
    Set-Status "Туннель «$Name» удалён" 'ok'
}

function Start-TunnelCoreUi {
    $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        $r = Start-TunnelCore -Force
        Set-Status ("Ядро туннелей {0}: PID {1}, порты {2}" -f $(if ($r.Restarted) { 'перезапущено' } else { 'запущено' }), $r.State.Pid, (@($r.State.Ports) -join ', ')) 'ok'
    } catch { Set-Status "Ядро туннелей не запущено: $($_.Exception.Message)" 'err' }
    finally { $script:Window.ClearValue([System.Windows.FrameworkElement]::CursorProperty) }
    Update-TunnelsView
}

function Stop-TunnelCoreUi {
    $answer = Show-Dialog -Title 'Остановить ядро туннелей?' -Buttons @('Остановить', 'Отмена') `
        -Message 'Открытые браузеры на туннелях потеряют сеть: соединения через прокси не будут проходить (напрямую браузер не пойдёт). Ядро снова запустится при проверке прокси или запуске личности.'
    if ($answer.Index -ne 0) { return }
    $was = Stop-TunnelCore
    Update-TunnelsView
    Set-Status $(if ($was) { 'Ядро туннелей остановлено' } else { 'Ядро туннелей не работало' }) 'ok'
}

function Start-SingBoxInstall {
    if (Start-BackgroundTask 'runtime' 'runtime' @{ args = @('-SingBox') } 'Complete-RuntimeInstall' @{ singbox = $true }) {
        Set-Status 'Загрузка sing-box (~33 МБ)…'
        Update-TunnelsView
    }
}

# ---- поставщики ----

$script:PvF = @{}               # поля формы поставщика
$script:PvForm = $null          # @{ Key; IsNew; Value; Sample } — что открыто в форме
$script:PvCheck = $null         # итог «Проверить поставщика» для формы

function Open-ProxyProviders {
    $script:ProxyMode = 'providers'
    Show-ProxyPanel
}

# ---- журнал IP ----
#
# identities\.proxy-journal.log: подбор IP учётной записи, проверки постоянного прокси
# и туннелей, запуски браузера. Фильтр: личность или туннель ('*' — все туннели), период.

$script:IpLogFilter = @{ Subject = ''; Days = 30; OnlyOk = $false }

function Open-IpJournal([string]$Name, [string]$Tunnel) {
    $script:IpLogFilter.Subject = if ($Name) { "id:$Name" } elseif ($Tunnel) { "tn:$Tunnel" } else { $script:IpLogFilter.Subject }
    $script:ProxyMode = 'journal'
    if ($script:Ui.NavProxy.IsChecked) { Show-ProxyPanel } else { $script:Ui.NavProxy.IsChecked = $true }
}

function Get-IpLogSubjectKey($e) { if ($e.name) { "id:$($e.name)" } elseif ($e.tunnel) { "tn:$($e.tunnel)" } else { '' } }

function New-IpJournalView {
    $out = @()
    $f = $script:IpLogFilter
    $head = New-Text 'Журнал IP' 'TextBrush' 20 -Bold
    $head.Margin = '0,0,0,6'
    $out += $head
    $intro = New-Text ('Адрес выхода, провайдер и город на момент подключения: подбор IP учётной записи, «Проверить прокси», проверка туннеля и каждый запуск браузера ' +
        'с постоянным прокси или туннелем. Город — по ip-api (если включена онлайн-проверка), провайдер — по базе DB-IP. Смена адреса у той же личности или туннеля отмечена точкой.') 'DimBrush' 12.5
    $intro.Margin = '0,0,0,10'
    $out += $intro

    $all = @(Read-ProxyJournal 0)
    $subjects = [ordered]@{}
    foreach ($e in $all) { $k = Get-IpLogSubjectKey $e; if ($k -and -not $subjects.Contains($k)) { $subjects[$k] = $true } }
    $items = @(@{ Text = 'Все личности и туннели'; Tag = '' }, @{ Text = 'Все туннели'; Tag = 'tn:*' })
    foreach ($k in @($subjects.Keys | Sort-Object)) { $items += @{ Text = $(if ($k -like 'id:*') { "личность $($k.Substring(3))" } else { "туннель $($k.Substring(3))" }); Tag = $k } }
    if ($f.Subject -and -not $subjects.Contains($f.Subject) -and $f.Subject -ne 'tn:*') {
        $items += @{ Text = $(if ($f.Subject -like 'id:*') { "личность $($f.Subject.Substring(3))" } else { "туннель $($f.Subject.Substring(3))" }); Tag = $f.Subject }
    }
    $who = New-PxCombo $items $f.Subject 280
    $who.Add_SelectionChanged({ $script:IpLogFilter.Subject = [string](Get-ComboTag $this); Invoke-Safe { Show-ProxyPanel } })
    $period = New-PxCombo @(@{ Text = '7 дней'; Tag = '7' }, @{ Text = '30 дней'; Tag = '30' }, @{ Text = '90 дней'; Tag = '90' }, @{ Text = 'всё время'; Tag = '0' }) ([string]$f.Days) 120
    $period.Add_SelectionChanged({ $script:IpLogFilter.Days = [int](Get-ComboTag $this); Invoke-Safe { Show-ProxyPanel } })
    $okOnly = New-Object System.Windows.Controls.CheckBox
    $okOnly.Content = New-Text 'только удачные' 'TextBrush' 13
    $okOnly.IsChecked = $f.OnlyOk
    $okOnly.VerticalAlignment = 'Bottom'; $okOnly.Margin = '0,0,12,8'
    $okOnly.Add_Click({ $script:IpLogFilter.OnlyOk = [bool]$this.IsChecked; Invoke-Safe { Show-ProxyPanel } })
    $row = New-PxRow @(@('Чей журнал', $who), @('Период', $period))
    [void]$row.Children.Add($okOnly)
    $file = New-Button 'Файл журнала' ([string][char]0xE8A5) { if (Test-Path -LiteralPath $ProxyJournalPath) { Start-Process notepad.exe -ArgumentList ('"' + $ProxyJournalPath + '"') } } $null 'BtnGhost'
    $file.VerticalAlignment = 'Bottom'; $file.Margin = '0,0,0,2'
    $file.ToolTip = $ProxyJournalPath
    [void]$row.Children.Add($file)
    $out += $row

    # База адресов: IP, который был у нескольких личностей или туннелей (за всё время).
    # Проверка туннеля и личность на этом же туннеле — один владелец.
    $owners = @{}
    foreach ($e in $all) {
        if (-not $e.ok -or -not $e.ip) { continue }
        if (-not $owners.ContainsKey($e.ip)) { $owners[$e.ip] = @{ Ids = @{}; Tunnels = @{}; IdTunnels = @{} } }
        $o = $owners[$e.ip]
        if ($e.name) { $o.Ids[[string]$e.name] = $true; if ($e.tunnel) { $o.IdTunnels[[string]$e.tunnel] = $true } }
        elseif ($e.tunnel) { $o.Tunnels[[string]$e.tunnel] = $true }
    }
    $shared = @{}
    foreach ($ip in $owners.Keys) {
        $o = $owners[$ip]
        $list = @($o.Ids.Keys | Sort-Object | ForEach-Object { "личность «$_»" }) + @($o.Tunnels.Keys | Where-Object { -not $o.IdTunnels.ContainsKey($_) } | Sort-Object | ForEach-Object { "туннель $_" })
        if ($list.Count -gt 1) { $shared[$ip] = $list }
    }

    # Отбор и отметка смены адреса (по каждой личности или туннелю — от старых к новым).
    $cutoff = if ($f.Days -gt 0) { (Get-Date).AddDays(-$f.Days).ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
    $last = @{}
    $rows = New-Object System.Collections.ArrayList
    foreach ($e in $all) {
        $key = Get-IpLogSubjectKey $e
        $changed = $false
        if ($e.ok -and $e.ip) {
            if ($last.Contains($key) -and $last[$key] -ne $e.ip) { $changed = $true }
            $last[$key] = $e.ip
        }
        if ($cutoff -and [string]$e.t -lt $cutoff) { continue }
        if ($f.Subject -eq 'tn:*') { if (-not $e.tunnel) { continue } }
        elseif ($f.Subject -like 'tn:*') { if ($e.tunnel -ne $f.Subject.Substring(3)) { continue } }
        elseif ($f.Subject -like 'id:*') { if ($e.name -ne $f.Subject.Substring(3)) { continue } }
        if ($f.OnlyOk -and -not $e.ok) { continue }
        [void]$rows.Add([pscustomobject]@{ E = $e; Changed = $changed })
    }
    $rows.Reverse()

    # Сводка: адреса, провайдеры, города за период.
    $ok = @($rows | Where-Object { $_.E.ok -and $_.E.ip })
    if ($ok.Count) {
        $ips = @($ok | ForEach-Object { $_.E.ip } | Select-Object -Unique)
        $asns = @($ok | Where-Object { $_.E.asn } | ForEach-Object { "AS$($_.E.asn)" } | Select-Object -Unique)
        $cities = @($ok | Where-Object { $_.E.city } | ForEach-Object { $_.E.city } | Select-Object -Unique)
        $changes = @($rows | Where-Object { $_.Changed }).Count
        $sum = @()
        $sum += @{ K = 'Подключений'; V = "$($rows.Count), удачных $($ok.Count)" }
        $sum += @{ K = 'Разных IP'; V = "$($ips.Count)$(if ($changes) { ", смен адреса $changes" })" }
        $sum += @{ K = 'Провайдеры'; V = $(if ($asns.Count) { ($asns | Select-Object -First 6) -join ', ' } else { 'не определены' }) }
        if ($cities.Count) { $sum += @{ K = 'Города'; V = (($cities | Select-Object -First 8) -join ', ') } }
        $out += New-Card 'За период' $sum
    }
    $sharedHere = @($ok | ForEach-Object { $_.E.ip } | Select-Object -Unique | Where-Object { $shared.ContainsKey($_) })
    if ($sharedHere.Count) {
        $lines = @($sharedHere | Select-Object -First 12 | ForEach-Object { @{ K = $_; V = ($shared[$_] -join ', '); Mono = $false } })
        $lines += New-Text 'Один адрес у разных личностей связывает их для сайтов. Такие адреса отмечены в таблице.' 'DimBrush' 12
        $out += New-Card "Повторы IP · $($sharedHere.Count)" $lines 'warn'
    }
    if (-not $rows.Count) {
        $out += New-Card 'Записей нет' @('За этот период записей нет. Журнал пополняется при проверке прокси и туннелей, подборе IP учётной записи и запуске браузера с прокси.')
        return $out
    }

    # Таблица: дата, IP, провайдер, место, чей адрес.
    $table = New-Object System.Windows.Controls.StackPanel
    $widths = @(118, 14, 132, 230, 0, 200)
    $newRow = {
        param($cells, [string]$brush, [bool]$mono, [string]$tip)
        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = '0,1,0,2'
        foreach ($w in $widths) {
            $c = New-Object System.Windows.Controls.ColumnDefinition
            $c.Width = if ($w) { New-Object System.Windows.GridLength $w } else { New-Object System.Windows.GridLength(1, 'Star') }
            [void]$g.ColumnDefinitions.Add($c)
        }
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $cell = $cells[$i]
            if ($cell -is [System.Windows.UIElement]) { $t = $cell }
            else {
                $t = New-Text ([string]$cell) $brush 12.5 -Mono:($mono -and $i -in 0, 2)
                $t.TextWrapping = 'NoWrap'
                $t.TextTrimming = 'CharacterEllipsis'
                $t.ToolTip = [string]$cell
            }
            $t.Margin = '0,0,8,0'
            [System.Windows.Controls.Grid]::SetColumn($t, $i)
            [void]$g.Children.Add($t)
        }
        if ($tip) { $g.ToolTip = $tip }
        return $g
    }
    [void]$table.Children.Add((& $newRow @('Дата', '', 'IP', 'Провайдер', 'Место', 'Чей адрес') 'MutedBrush' $false ''))
    foreach ($r in @($rows | Select-Object -First 300)) {
        $e = $r.E
        $when = $(try { ([datetime]::ParseExact([string]$e.t, 'yyyy-MM-dd HH:mm:ss', $null)).ToString('dd.MM.yy HH:mm') } catch { [string]$e.t })
        $dot = New-Text $(if ($r.Changed) { '●' } else { '' }) 'AccentBrush' 11
        $dot.ToolTip = 'адрес сменился по сравнению с прошлым подключением'
        $src = switch ($e.src) { 'launch' { 'запуск' } 'check' { 'проверка' } 'tunnel' { 'проверка туннеля' } default { $(if ($e.account) { 'подбор IP' } else { '' }) } }
        $whoText = (Format-IpLogSubject $e) + $(if ($src) { " · $src" })
        if ($e.ok) {
            $prov = if ($e.asn) { "AS$($e.asn) $($e.org)" } else { '—' }
            $place = (@($e.city, $e.region, $e.cc) | Where-Object { $_ } | Select-Object -Unique) -join ', '
            $ipCell = [string]$e.ip
            if ($shared.ContainsKey($ipCell)) {
                $ipCell = New-Text "$($e.ip) !" 'WarnBrush' 12.5 -Mono
                $ipCell.TextWrapping = 'NoWrap'
                $ipCell.ToolTip = "Этот IP был также: $($shared[[string]$e.ip] -join ', ')"
            }
            [void]$table.Children.Add((& $newRow @($when, $dot, $ipCell, $prov, $(if ($place) { $place } else { '—' }), $whoText) 'TextBrush' $true ''))
        } else {
            $why = [string]$e.why
            [void]$table.Children.Add((& $newRow @($when, $dot, $(if ($e.ip) { [string]$e.ip } else { '—' }), "не подошёл: $why", '', $whoText) 'DimBrush' $true $why))
        }
    }
    if ($rows.Count -gt 300) { [void]$table.Children.Add((New-Text "Показаны последние 300 из $($rows.Count): остальные — в файле журнала." 'DimBrush' 12)) }
    $out += New-Card "Подключения · $($rows.Count)" @($table)
    return $out
}

function Get-ProxyProviderSourceText($p) {
    switch ($p.Source) { 'builtin' { 'готовый' } 'override' { 'готовый, поправлен у вас' } default { 'свой' } }
}

function New-ProxyProvidersView {
    $out = @()
    $head = New-Text 'Поставщики прокси' 'TextBrush' 20 -Bold
    $head.Margin = '0,0,0,6'
    $out += $head
    $intro = New-Text ('Поставщик — это шлюз, порты и то, как к логину добавляются страна, регион, город, провайдер и метка сеанса. ' +
        'Учётная запись ссылается на поставщика и хранит только логин и пароль. Готовых поставщиков (DataImpulse, NodeMaven) можно изменить или скопировать; ' +
        'свой проще всего завести по строке из генератора в кабинете поставщика.') 'DimBrush' 12.5
    $intro.Margin = '0,0,0,10'
    $out += $intro
    $bar = New-Object System.Windows.Controls.WrapPanel
    $bar.Margin = '0,0,0,12'
    $paste = New-Button 'Вставить строку из кабинета…' ([string][char]0xE77F) { Open-ProxyProviderForm -Paste } $null 'BtnPrimary'
    $paste.Margin = '0,0,8,6'
    [void]$bar.Children.Add($paste)
    $new = New-Button 'Новый поставщик…' ([string][char]0xE710) { Open-ProxyProviderForm } $null
    $new.Margin = '0,0,8,6'
    [void]$bar.Children.Add($new)
    $out += $bar
    $all = Read-ProxyProviders
    foreach ($e in $all.Errors) { $out += New-Card 'Файл поставщиков' @(New-Text $e 'ErrBrush' 12.5) 'err' }
    foreach ($p in $all.Providers.Values) {
        $rows = @()
        $rows += @{ K = 'Ключ'; V = "$($p.Key) · $(Get-ProxyProviderSourceText $p)$(if ($p.Verified) { ' · синтаксис проверен' } else { ' · синтаксис не проверен' })" }
        $ports = if ($p.Sticky -eq 'ports') { "липкие порты $($p.PortFrom)-$($p.PortTo)" } else { (@($p.Ports.Keys | ForEach-Object { "$_ $($p.Ports[$_])" }) -join ', ') }
        $rows += @{ K = 'Шлюз'; V = "$($p.Host) · $ports"; Mono = $true }
        $pv = Get-ProxyProviderPreview $p.Value
        if ($pv.Line) { $rows += @{ K = 'Пример'; V = $pv.Line; Mono = $true } }
        $rows += @{ K = 'Хвост логина'; V = $p.Suffix; Mono = $true }
        $users = @(Get-ProxyProviderUsers $p.Key)
        $rows += @{ K = 'Учётные записи'; V = $(if ($users.Count) { $users -join ', ' } else { 'нет' }) }
        if ($p.Note) { $rows += New-Text $p.Note $(if ($p.Verified) { 'DimBrush' } else { 'WarnBrush' }) 12 }
        foreach ($e in $p.Errors) { $rows += New-Text "! $e" 'ErrBrush' 12.5 }
        $btns = New-Object System.Windows.Controls.WrapPanel
        $btns.Margin = '0,8,0,0'
        $edit = New-Button 'Изменить…' ([string][char]0xE70F) { param($k) Open-ProxyProviderForm -Key $k } $p.Key
        $edit.Margin = '0,0,8,0'
        if ($p.Source -eq 'builtin') { $edit.ToolTip = 'Правка сохранится у вас (presets\my-proxy-providers.json) поверх готового; «Вернуть готовый» её снимет' }
        [void]$btns.Children.Add($edit)
        $copy = New-Button 'Копировать…' ([string][char]0xE8C8) { param($k) Open-ProxyProviderForm -Key $k -Copy } $p.Key
        $copy.Margin = '0,0,8,0'
        [void]$btns.Children.Add($copy)
        if ($p.Source -ne 'builtin') {
            [void]$btns.Children.Add((New-Button $(if ($p.Source -eq 'override') { 'Вернуть готовый' } else { 'Удалить' }) ([string][char]0xE74D) { param($k) Remove-ProxyProviderUi $k } $p.Key 'BtnGhost'))
        }
        $rows += $btns
        $out += New-Card $p.Title $rows $(if ($p.Errors.Count) { 'err' } elseif (-not $p.Verified) { 'warn' } else { '' })
    }
    return $out
}

function Remove-ProxyProviderUi([string]$Key) {
    $p = Get-ProxyProvider $Key
    $override = $p.Source -eq 'override'
    $msg = if ($override) { 'Ваши изменения будут удалены, вернутся поля готового поставщика. Учётные записи сохранятся.' } else { 'Поставщик будет удалён из presets\my-proxy-providers.json.' }
    $answer = Show-Dialog -Title $(if ($override) { "Вернуть готового «$($p.Title)»?" } else { "Удалить поставщика «$($p.Title)»?" }) -Message $msg -Buttons @($(if ($override) { 'Вернуть' } else { 'Удалить' }), 'Отмена') -Danger
    if ($answer.Index -ne 0) { return }
    try { Remove-ProxyProvider $Key } catch { Set-Status $_.Exception.Message 'warn'; return }
    Update-ProxyAccountList
    $script:ProxyMode = 'providers'; Show-ProxyPanel
    Set-Status $(if ($override) { "«$($p.Title)»: вернулся готовый" } else { "Поставщик «$($p.Title)» удалён" }) 'ok'
}

# Форма поставщика: -Key — правка (или копия с -Copy), без ключа — новый; -Paste — сразу к вставке строки.
function Open-ProxyProviderForm([string]$Key, [switch]$Copy, [switch]$Paste) {
    $value = $null; $isNew = $true; $formKey = ''
    if ($Key) {
        $p = Get-ProxyProvider $Key
        $value = ConvertTo-DeepHashtable $p.Value
        if ($Copy) { $formKey = Get-FreeProxyProviderKey $Key; $value['title'] = "$($p.Title) (копия)"; $value['verified'] = $false }
        else { $formKey = $Key; $isNew = $false }
    } else { $value = New-ProxyProviderDefaults; $formKey = '' }
    $script:PvForm = @{ Key = $formKey; IsNew = $isNew; Value = $value; Paste = [bool]$Paste; Notes = @() }
    $script:PvCheck = $null
    $script:ProxyMode = 'pform'
    Show-ProxyPanel
}

function New-ProxyProviderForm {
    $st = $script:PvForm
    $v = $st.Value
    $f = @{}
    $script:PvF = $f
    $script:PvLoading = $true
    $out = @()
    $title = if ($st.IsNew) { 'Новый поставщик' } else { "Поставщик «$($v['title'])»" }

    # Вставка строки из кабинета.
    $pasteRows = @(
        (New-Text 'Вставьте пример липкой строки из генератора в кабинете поставщика — лаунчер разберёт шлюз, порт, логин, пароль, разделители и имена параметров и заполнит поля ниже. Останется проверить и сохранить.' 'DimBrush' 12)
    )
    $f.Sample = New-PxField '' 'Field' 0
    $f.Sample.FontFamily = 'Consolas'
    $f.Sample.Margin = '0,8,0,0'
    [System.Windows.Automation.AutomationProperties]::SetName($f.Sample, 'Строка из кабинета')
    $f.Sample.ToolTip = 'логин__cr.id;state.jakarta;sessid.abc:пароль@gw.example.com:824, socks5://логин-country-id-sid-abc:пароль@хост:порт или хост:порт:логин:пароль'
    $pasteRows += $f.Sample
    $parse = New-Button 'Разобрать' ([string][char]0xE8B3) { Invoke-ProviderSampleUi } $null 'BtnPrimary'
    $parse.Margin = '0,8,0,0'; $parse.HorizontalAlignment = 'Left'
    $pasteRows += $parse
    $f.SampleNotes = New-Object System.Windows.Controls.StackPanel
    $pasteRows += $f.SampleNotes
    $out += New-Card 'Вставить строку из кабинета' $pasteRows

    # Поля.
    $rows = @()
    $f.Key = New-PxField $st.Key 'Field' 180
    $f.Key.IsEnabled = $st.IsNew
    $f.Key.ToolTip = $(if ($st.IsNew) { 'По этому ключу учётная запись ссылается на поставщика: латиница в нижнем регистре, цифры, точка, дефис' } else { 'Ключ изменить нельзя: на него ссылаются учётные записи' })
    $f.Title = New-PxField ([string]$v['title']) 'Field' 200
    $f.Host = New-PxField ([string]$v['host']) 'Field' 240
    $f.Host.FontFamily = 'Consolas'
    $ports = $v['ports']
    $f.PortSocks = New-PxField $(if ($ports -and $ports['socks5']) { [string]$ports['socks5'] } else { '' }) 'Field' 80
    $f.PortHttp = New-PxField $(if ($ports -and $ports['http']) { [string]$ports['http'] } else { '' }) 'Field' 80
    $rows += New-PxRow @(@('Ключ', $f.Key), @('Название', $f.Title))
    $rows += New-PxRow @(@('Шлюз (хост)', $f.Host), @('Порт socks5', $f.PortSocks), @('Порт http', $f.PortHttp))

    $f.ModeFields = New-Object System.Windows.Controls.RadioButton
    $f.ModeFields.GroupName = 'pvmode'; $f.ModeFields.Content = New-Text 'Параметры по полям'; $f.ModeFields.Margin = '0,12,16,0'
    $f.ModeTemplate = New-Object System.Windows.Controls.RadioButton
    $f.ModeTemplate.GroupName = 'pvmode'; $f.ModeTemplate.Content = New-Text 'Свой хвост логина целиком (расширенный)'; $f.ModeTemplate.Margin = '0,12,0,0'
    $modeBar = New-Object System.Windows.Controls.WrapPanel
    [void]$modeBar.Children.Add($f.ModeFields); [void]$modeBar.Children.Add($f.ModeTemplate)
    $rows += $modeBar

    $names = $v['names']
    $f.FieldsBox = New-Object System.Windows.Controls.StackPanel
    $sepTip = 'Пусто — ничего; например __ ; . - _ ='
    $f.LoginSep = New-PxField ([string]$v['loginSep']) 'Field' 70; $f.LoginSep.FontFamily = 'Consolas'; $f.LoginSep.ToolTip = $sepTip
    $f.ParamSep = New-PxField ([string]$v['paramSep']) 'Field' 70; $f.ParamSep.FontFamily = 'Consolas'; $f.ParamSep.ToolTip = $sepTip
    $f.KvSep = New-PxField ([string]$v['kvSep']) 'Field' 70; $f.KvSep.FontFamily = 'Consolas'; $f.KvSep.ToolTip = $sepTip
    [void]$f.FieldsBox.Children.Add((New-PxRow @(@('После логина', $f.LoginSep), @('Между параметрами', $f.ParamSep), @('Ключ и значение', $f.KvSep))))
    $f.Names = @{}
    $pairs = @()
    foreach ($k in @($ProxyProviderParamKeys) + 'session', 'ttl') {
        $box = New-PxField $(if ($names) { [string]$names[$k] } else { '' }) 'Field' 92
        $box.FontFamily = 'Consolas'
        $box.ToolTip = "Как поставщик называет «$($ProxyProviderKeyTitles[$k])»; пусто — не поддерживается"
        $f.Names[$k] = $box
        $pairs += , @("ключ: $($ProxyProviderKeyTitles[$k])", $box)
    }
    [void]$f.FieldsBox.Children.Add((New-PxRow $pairs))
    $rows += $f.FieldsBox
    $f.Template = New-PxField ([string]$v['template']) 'Field' 560
    $f.Template.FontFamily = 'Consolas'
    $f.TemplateBox = New-Object System.Windows.Controls.StackPanel
    [void]$f.TemplateBox.Children.Add((New-PxRow @(,@('Хвост логина после логина пользователя', $f.Template))))
    [void]$f.TemplateBox.Children.Add((New-Text 'Подстановки {country} {state} {city} {asn} {isp} {session} {ttl}; [ … ] — необязательная часть, опускается без значения. Пример: -country-{country}[-city-{city}]-session-{session}' 'DimBrush' 12))
    $rows += $f.TemplateBox

    $f.Ttl = New-PxField $(if ($null -ne $v['ttl']) { [string]$v['ttl'] } else { '' }) 'Field' 70
    $f.MaxTtl = New-PxField $(if ($null -ne $v['maxTtl']) { [string]$v['maxTtl'] } else { '' }) 'Field' 70
    $f.TtlSuffix = New-PxField ([string]$v['ttlSuffix']) 'Field' 60
    $f.TtlSuffix.ToolTip = 'Что дописать к сроку: m (60m), пусто — просто число'
    $f.ValueJoin = New-PxCombo @(@{ Text = 'westjava'; Tag = '' }, @{ Text = 'west_java'; Tag = '_' }, @{ Text = 'west-java'; Tag = '-' }, @{ Text = 'west+java'; Tag = '+' }) ([string]$v['valueJoin']) 130
    $f.ValueCase = New-PxCombo @(@{ Text = 'нижний регистр'; Tag = 'lower' }, @{ Text = 'как в ip-api'; Tag = 'asis' }) $(if ($v['valueCase']) { [string]$v['valueCase'] } else { 'lower' }) 150
    $rows += New-PxRow @(@('Срок сеанса, мин', $f.Ttl), @('Максимум', $f.MaxTtl), @('Единица', $f.TtlSuffix), @('Регион из слов', $f.ValueJoin), @('Регистр', $f.ValueCase))

    $f.StickySession = New-Object System.Windows.Controls.RadioButton
    $f.StickySession.GroupName = 'pvsticky'; $f.StickySession.Content = New-Text 'Липкость меткой сеанса в логине'; $f.StickySession.Margin = '0,12,16,0'
    $f.StickyPorts = New-Object System.Windows.Controls.RadioButton
    $f.StickyPorts.GroupName = 'pvsticky'; $f.StickyPorts.Content = New-Text 'Липкость диапазоном портов (порт на IP)'; $f.StickyPorts.Margin = '0,12,0,0'
    $stBar = New-Object System.Windows.Controls.WrapPanel
    [void]$stBar.Children.Add($f.StickySession); [void]$stBar.Children.Add($f.StickyPorts)
    $rows += $stBar
    $f.PortRange = New-PxField ([string]$v['stickyPorts']) 'Field' 140
    $f.PortRangeRow = New-PxRow @(,@('Диапазон липких портов', $f.PortRange))
    $rows += $f.PortRangeRow
    $f.Verified = New-Object System.Windows.Controls.CheckBox
    $f.Verified.Content = 'Синтаксис проверен (строка сверена с кабинетом)'
    $f.Verified.IsChecked = [bool]$v['verified']
    $f.Verified.Margin = '0,12,0,0'
    $rows += $f.Verified
    $f.Note = New-PxField ([string]$v['note']) 'Field' 560
    $rows += New-PxRow @(,@('Заметка', $f.Note))

    # Предпросмотр.
    $f.PreviewHead = New-Text 'Предпросмотр (страна id, регион jakarta, ASN 7713, метка abc123)' 'DimBrush' 12
    $f.PreviewHead.Margin = '0,14,0,4'
    $rows += $f.PreviewHead
    $f.Preview = New-Text '' 'TextBrush' 12.5 -Mono
    $f.Preview.TextWrapping = 'Wrap'
    $rows += $f.Preview
    $f.PreviewNote = New-Text '' 'DimBrush' 12
    $rows += $f.PreviewNote
    $f.Error = New-Text '' 'ErrBrush' 12.5
    $f.Error.Margin = '0,6,0,0'
    $rows += $f.Error
    $out += New-Card $title $rows

    # Проверка поставщика.
    $chk = @()
    $chk += New-Text 'Один запрос через поставщика с этими логином и паролем (из вставленной строки или своей учётной записи). Ничего не сохраняется, в журнал IP не записывается.' 'DimBrush' 12
    $f.Login = New-PxField $(if ($st['Login']) { $st['Login'] } else { '' }) 'Field' 200
    $f.Login.FontFamily = 'Consolas'
    $f.Password = New-Object System.Windows.Controls.PasswordBox
    $f.Password.Style = $script:Window.FindResource('PassField')
    $f.Password.Width = 180
    if ($st['Password']) { $f.Password.Password = $st['Password'] }
    $f.Protocol = New-PxCombo @(@{ Text = 'socks5'; Tag = 'socks5' }, @{ Text = 'http'; Tag = 'http' }) $(if ($st['Protocol']) { $st['Protocol'] } else { 'socks5' }) 110
    $f.Country = New-PxCountry 'ID' $true
    $chk += New-PxRow @(@('Логин', $f.Login), @('Пароль', $f.Password), @('Протокол', $f.Protocol), @('Страна', $f.Country))
    $f.CheckBtn = New-Button $(if (Test-TaskRunning 'provider-check') { 'Проверка…' } else { 'Проверить поставщика' }) ([string][char]0xE9D9) { Start-ProviderCheckUi } $null
    $f.CheckBtn.Margin = '0,10,0,0'; $f.CheckBtn.HorizontalAlignment = 'Left'
    $f.CheckBtn.IsEnabled = -not (Test-TaskRunning 'provider-check')
    $chk += $f.CheckBtn
    $f.CheckResult = New-Text '' 'DimBrush' 12.5
    $f.CheckResult.Margin = '0,6,0,0'
    $chk += $f.CheckResult
    $out += New-Card 'Проверить поставщика' $chk

    $bar = New-Object System.Windows.Controls.StackPanel
    $bar.Orientation = 'Horizontal'
    $bar.Margin = '0,4,0,0'
    $save = New-Button 'Сохранить поставщика' ([string][char]0xE74E) { Save-ProviderFormUi } $null 'BtnPrimary'
    $save.Margin = '0,0,8,0'
    [void]$bar.Children.Add($save)
    [void]$bar.Children.Add((New-Button 'Отмена' '' { $script:ProxyMode = 'providers'; Show-ProxyPanel } $null))
    $out += $bar

    if ($v['template']) { $f.ModeTemplate.IsChecked = $true } else { $f.ModeFields.IsChecked = $true }
    if ($v['sticky'] -eq 'ports') { $f.StickyPorts.IsChecked = $true } else { $f.StickySession.IsChecked = $true }
    # Предпросмотр обновляется при любом изменении полей.
    $upd = { if (-not $script:PvLoading) { Invoke-Safe { Update-ProviderPreviewUi } } }
    foreach ($b in @($f.Title, $f.Host, $f.PortSocks, $f.PortHttp, $f.LoginSep, $f.ParamSep, $f.KvSep, $f.Template, $f.Ttl, $f.MaxTtl, $f.TtlSuffix, $f.PortRange, $f.Login) + @($f.Names.Values)) { $b.Add_TextChanged($upd) }
    foreach ($c in $f.ValueJoin, $f.ValueCase) { $c.Add_SelectionChanged($upd) }
    foreach ($r in $f.ModeFields, $f.ModeTemplate, $f.StickySession, $f.StickyPorts) { $r.Add_Checked($upd) }
    $script:PvLoading = $false
    foreach ($n in @($st.Notes)) { [void]$f.SampleNotes.Children.Add((New-Text "· $n" 'WarnBrush' 12)) }
    Update-ProviderPreviewUi
    if ($st.Paste) { $st.Paste = $false; [void]$script:Window.Dispatcher.BeginInvoke([Action]{ try { $script:PvF.Sample.Focus() } catch { } }, [System.Windows.Threading.DispatcherPriority]::Loaded) }
    return $out
}

# Поля формы -> значение поставщика (как в файле).
function Get-ProviderFormValue {
    $f = $script:PvF
    $form = @{ Title = $f.Title.Text; Host = $f.Host.Text; Port_socks5 = $f.PortSocks.Text; Port_http = $f.PortHttp.Text
        ttl = $f.Ttl.Text; maxTtl = $f.MaxTtl.Text; TtlSuffix = $f.TtlSuffix.Text
        ValueJoin = (Get-ComboTag $f.ValueJoin); ValueCase = (Get-ComboTag $f.ValueCase)
        Sticky = $(if ($f.StickyPorts.IsChecked) { 'ports' } else { 'session' }); StickyPorts = $f.PortRange.Text
        Verified = [bool]$f.Verified.IsChecked; Note = $f.Note.Text.Trim() }
    if ($f.ModeTemplate.IsChecked) { $form['Template'] = $f.Template.Text.Trim(); if (-not $form['Template']) { $form['Template'] = ' ' } }
    else { $form['LoginSep'] = $f.LoginSep.Text; $form['ParamSep'] = $f.ParamSep.Text; $form['KvSep'] = $f.KvSep.Text; foreach ($k in $f.Names.Keys) { $form["Key_$k"] = $f.Names[$k].Text } }
    return New-ProxyProviderValue $form
}

function Update-ProviderPreviewUi {
    $f = $script:PvF
    if (-not $f.Preview) { return }
    $tpl = [bool]$f.ModeTemplate.IsChecked
    $f.FieldsBox.Visibility = if ($tpl) { 'Collapsed' } else { 'Visible' }
    $f.TemplateBox.Visibility = if ($tpl) { 'Visible' } else { 'Collapsed' }
    $f.PortRangeRow.Visibility = if ($f.StickyPorts.IsChecked) { 'Visible' } else { 'Collapsed' }
    $pv = Get-ProxyProviderPreview (Get-ProviderFormValue) $f.Login.Text.Trim()
    if ($pv.Line) { $f.Preview.Text = $pv.Line; $f.Preview.Foreground = Get-Brush 'TextBrush' }
    else { $f.Preview.Text = '—'; $f.Preview.Foreground = Get-Brush 'DimBrush' }
    $f.PreviewNote.Text = $(if ($pv.Suffix) { "хвост логина: $($pv.Suffix)" }) + $(if ($pv.Unsupported.Count) { "  ·  не поддерживается: $($pv.Unsupported -join ', ')" })
    $f.Error.Text = (@($pv.Errors) | ForEach-Object { "! $_" }) -join "`n"
}

function Invoke-ProviderSampleUi {
    $f = $script:PvF
    $r = ConvertFrom-ProxyProviderSample $f.Sample.Text
    $f.SampleNotes.Children.Clear()
    if ($r.Error) { [void]$f.SampleNotes.Children.Add((New-Text $r.Error 'ErrBrush' 12.5)); return }
    $st = $script:PvForm
    $v = $r.Value
    # Правка существующего: ключ, название и заметка остаются.
    if (-not $st.IsNew) { $v['title'] = $f.Title.Text; $v['note'] = $f.Note.Text; $v['verified'] = [bool]$f.Verified.IsChecked }
    $st.Value = $v
    if ($st.IsNew) { $st.Key = $r.Key }
    $st['Login'] = $r.Login; $st['Password'] = $r.Password; $st['Protocol'] = $r.Protocol
    $vals = @($r.Values.Keys | ForEach-Object { "$_=$($r.Values[$_])" })
    $st.Notes = @("разобрано: логин $($r.Login), шлюз $($v['host']):$($r.Port)$(if ($vals.Count) { ', в примере ' + ($vals -join ' ') })") + @($r.Notes)
    $sample = $f.Sample.Text
    $script:PvCheck = $null
    Show-ProxyPanel
    $script:PvF.Sample.Text = $sample
    Set-Status 'Строка разобрана: сверьте поля и предпросмотр, «Проверить поставщика», затем «Сохранить поставщика»' 'ok'
}

function Save-ProviderFormUi {
    $f = $script:PvF
    $st = $script:PvForm
    $key = $f.Key.Text.Trim()
    try {
        if ($st.IsNew) {
            if ($key -notmatch '^[a-z0-9][a-z0-9_.-]*$') { throw 'ключ: латиница в нижнем регистре, цифры, точка, дефис' }
            if ((Get-ProxyProviders).Contains($key)) { throw "поставщик «$key» уже есть: другой ключ или «Изменить» у него" }
        }
        $value = Get-ProviderFormValue
        if ($value['template'] -eq ' ') { throw 'свой хвост логина пуст' }
        [void](Save-ProxyProvider $key $value)
    } catch { $f.Error.Text = '! ' + $_.Exception.Message; return }
    $script:ProxyMode = 'providers'
    Update-ProxyAccountList
    $script:ProxyMode = 'providers'
    Show-ProxyPanel
    $users = @(Get-ProxyProviderUsers $key).Count
    Set-Status ("Поставщик «$($value['title'])» сохранён" + $(if ($users) { " — применяется к учётным записям: $users" } else { ' — теперь его можно выбрать в «Добавить учётную запись»' })) 'ok'
}

function Start-ProviderCheckUi {
    $f = $script:PvF
    $country = Get-PxCountry $f.Country
    if ($country -and $country -notmatch '^[A-Za-z]{2}$') { $f.CheckResult.Text = "страна «$country»: из списка или код из двух букв"; return }
    if (-not $f.Login.Text.Trim() -or -not $f.Password.Password) { $f.CheckResult.Text = 'нужны логин и пароль: вставьте строку из кабинета или введите их'; $f.CheckResult.Foreground = Get-Brush 'WarnBrush'; return }
    $req = @{ value = (Get-ProviderFormValue); login = $f.Login.Text.Trim(); password = $f.Password.Password; protocol = (Get-ComboTag $f.Protocol); country = $country }
    if (Start-BackgroundTask 'provider-check' 'provider-check' $req 'Complete-ProviderCheckUi' $null) {
        $f.CheckBtn.IsEnabled = $false; $f.CheckBtn.Content = 'Проверка…'
        $f.CheckResult.Text = 'проверка…'; $f.CheckResult.Foreground = Get-Brush 'DimBrush'
        Set-Status 'Проверка поставщика…'
    }
}

# Итог проверки — только в строку итога: форма не перерисовывается, введённые данные сохраняются.
function Complete-ProviderCheckUi($Result, $Context) {
    $d = if ($Result['ok']) { $Result['data'] } else { @{ Ok = $false; Error = $Result['error'] } }
    $script:PvCheck = $d
    $f = $script:PvF
    if ($script:ProxyMode -eq 'pform' -and $f.CheckResult) {
        $f.CheckBtn.IsEnabled = $true; $f.CheckBtn.Content = 'Проверить поставщика'
        if ($d['Ok']) { $f.CheckResult.Text = "Работает: $($d['Text']) · $($d['Ms']) мс · сеанс $($d['Label'])"; $f.CheckResult.Foreground = Get-Brush 'OkBrush' }
        else { $f.CheckResult.Text = "Не работает: $($d['Error'])"; $f.CheckResult.Foreground = Get-Brush 'ErrBrush' }
    }
    if ($d['Ok']) { Set-Status "Поставщик работает: $($d['Ip'])" 'ok' } else { Set-Status "Поставщик: $($d['Error'])" 'err' }
}

# ---- строки для копирования ----

function New-ProxyLinesCard($a) {
    $l = $script:PxL
    $keep = $l['Values']
    if (-not $keep) { $keep = @{ country = ''; state = ''; city = ''; asn = ''; count = '10'; format = 'url' } }
    $l.Country = New-PxCountry $keep['country'] $true
    $l.State = New-PxField $keep['state'] 'Field' 130
    $l.City = New-PxField $keep['city'] 'Field' 130
    $l.Asn = New-PxField $keep['asn'] 'Field' 90
    $l.Count = New-PxField $keep['count'] 'Field' 70
    $l.Format = New-PxCombo @($ProxyLineFormats.Keys | ForEach-Object { @{ Text = $ProxyLineFormats[$_]; Tag = $_ } }) $keep['format'] 260
    $rows = @(
        (New-Text 'Липкие строки для программ вне лаунчера — как генератор в кабинете, только для любого поставщика. У каждой строки своя метка сеанса, т. е. свой IP. В журнал IP лаунчера они не попадают.' 'DimBrush' 12)
        (New-PxRow @(@('Страна', $l.Country), @('Регион (state)', $l.State), @('Город', $l.City), @('ASN', $l.Asn)))
        (New-PxRow @(@('Сколько', $l.Count), @('Вид строки', $l.Format)))
    )
    $go = New-Button 'Сгенерировать' ([string][char]0xE8C8) { param($n) New-ProxyLinesUi $n } $a.Name 'BtnPrimary'
    $go.Margin = '0,12,8,0'
    $go.HorizontalAlignment = 'Left'
    $rows += $go
    $l.Error = New-Text '' 'ErrBrush' 12.5
    $rows += $l.Error
    $l.Output = New-PxField '' 'Code'
    $l.Output.Height = 170
    $l.Output.Margin = '0,10,0,0'
    if ($script:ProxyLines.Account -eq $a.Name) { $l.Output.Text = $script:ProxyLines.Text }
    $rows += $l.Output
    $bar = New-Object System.Windows.Controls.StackPanel
    $bar.Orientation = 'Horizontal'
    $bar.Margin = '0,8,0,0'
    $copy = New-Button 'Копировать' ([string][char]0xE8C8) { Copy-ProxyLinesUi } $null
    $copy.Margin = '0,0,8,0'
    [void]$bar.Children.Add($copy)
    [void]$bar.Children.Add((New-Button 'Сохранить в файл…' ([string][char]0xE74E) { param($n) Save-ProxyLinesUi $n } $a.Name))
    $rows += $bar
    return New-Card 'Строки для копирования' $rows
}

function New-ProxyLinesUi([string]$Name) {
    $l = $script:PxL
    $l.Error.Text = ''
    $cc = Get-PxCountry $l.Country
    if ($cc -and $cc -notmatch '^[A-Za-z]{2}$') { $l.Error.Text = "страна «$cc»: выберите из списка или введите код из двух букв"; return }
    $values = [ordered]@{ country = $cc.ToLowerInvariant(); state = $l.State.Text.Trim(); city = $l.City.Text.Trim(); asn = $l.Asn.Text.Trim() }
    $l['Values'] = @{ country = $cc; state = $values.state; city = $values.city; asn = $values.asn; count = $l.Count.Text.Trim(); format = (Get-ComboTag $l.Format) }
    try {
        $count = 0
        if (-not [int]::TryParse($l.Count.Text.Trim(), [ref]$count)) { throw 'сколько строк: число' }
        $lines = @(Get-ProxyStickyLines $Name $values $count (Get-ComboTag $l.Format))
    } catch { $l.Error.Text = $_.Exception.Message; return }
    $text = ($lines -join "`r`n")
    $l.Output.Text = $text
    $script:ProxyLines = @{ Account = $Name; Text = $text }
    Set-Status "Строк: $($lines.Count) — «Копировать» или «Сохранить в файл…»" 'ok'
}

function Copy-ProxyLinesUi {
    $text = $script:PxL.Output.Text
    if (-not $text) { Set-Status 'Сначала «Сгенерировать»' 'warn'; return }
    [System.Windows.Clipboard]::SetText($text)
    Set-Status "Скопировано строк: $(@($text -split "`r?`n" | Where-Object { $_ }).Count)" 'ok'
}

function Save-ProxyLinesUi([string]$Name) {
    $text = $script:PxL.Output.Text
    if (-not $text) { Set-Status 'Сначала «Сгенерировать»' 'warn'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.FileName = "$Name-proxies.txt"
    $dlg.Filter = 'Текст (*.txt)|*.txt|Все файлы|*.*'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
    if (-not $dlg.ShowDialog($script:Window)) { return }
    [IO.File]::WriteAllText($dlg.FileName, $text + "`r`n", (New-Object Text.UTF8Encoding($false)))
    Set-Status "Строки сохранены: $($dlg.FileName)" 'ok'
}

# ---- пакет личностей ----

function New-ProxyBatchCard($a) {
    $b = @{}
    $script:PxB = $b
    $last = $script:ProxyBatchLast
    $running = Test-TaskRunning 'batch'
    $ready = Test-RuntimeReady
    $b.Account = $a.Name
    $b.Country = New-PxCountry $last.Country
    $b.Count = New-PxField $last.Count 'Field' 60
    $b.Prefix = New-PxField $(if ($last.Prefix) { $last.Prefix } else { $last.Country.ToLowerInvariant() }) 'Field' 150
    $b.Prefix.ToolTip = 'id-test → id-test-1, id-test-2, … (номера — после уже занятых). Пока префикс не изменён вручную, он следует за страной'
    # Префикс по стране: меняется вместе со страной, пока его не правили вручную.
    $b.PrefixAuto = if (-not $last.Prefix) { $b.Prefix.Text } else { $null }
    $b.Country.AddHandler([System.Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent,
        [System.Windows.Controls.TextChangedEventHandler]{ Invoke-Safe { Update-PxBatchPrefix } })
    $b.Country.Add_SelectionChanged({ Invoke-Safe { Update-PxBatchPrefix } })
    $folders = @(Get-FolderNames)
    $b.Folder = New-Object System.Windows.Controls.ComboBox
    $b.Folder.IsEditable = $true
    $b.Folder.Width = 200
    $b.Folder.HorizontalAlignment = 'Left'
    foreach ($fo in $folders) { [void]$b.Folder.Items.Add($fo) }
    $b.Folder.Text = $last.Folder
    $b.Folder.ToolTip = 'Папка в списке личностей (пусто — без папки)'
    $b.Os = New-PxCombo @(@{ Text = 'Windows'; Tag = 'windows' }, @{ Text = 'macOS'; Tag = 'macos' }, @{ Text = 'Linux'; Tag = 'linux' }) $last.Os 120
    $b.Auto = New-Object System.Windows.Controls.RadioButton
    $b.Auto.GroupName = 'pxbatch'
    $b.Auto.Content = New-Text 'Авто: каждой личности — первый подходящий IP страны, его провайдер и регион закрепляются (автопривязка)'
    $b.Auto.Foreground = Get-Brush 'TextBrush'
    $b.Auto.Margin = '0,12,0,0'
    $b.Manual = New-Object System.Windows.Controls.RadioButton
    $b.Manual.GroupName = 'pxbatch'
    $b.Manual.Content = New-Text 'Вручную: регион, город или ASN — одинаковые для всего пакета'
    $b.Manual.Foreground = Get-Brush 'TextBrush'
    $b.Manual.Margin = '0,6,0,0'
    $b.State = New-PxField $last.State 'Field' 130
    $b.City = New-PxField $last.City 'Field' 130
    $b.Asn = New-PxField $last.Asn 'Field' 90
    $b.ManualRow = New-PxRow @(@('Регион (state)', $b.State), @('Город', $b.City), @('ASN', $b.Asn))
    $b.ManualRow.Margin = '22,0,0,0'
    if ($last.Auto) { $b.Auto.IsChecked = $true } else { $b.Manual.IsChecked = $true }
    $b.ManualRow.IsEnabled = -not $last.Auto
    $b.Auto.Add_Checked({ $script:PxB.ManualRow.IsEnabled = $false })
    $b.Manual.Add_Checked({ $script:PxB.ManualRow.IsEnabled = $true })
    $b.English = New-Object System.Windows.Controls.CheckBox
    $b.English.Content = New-Text 'английский — первый язык, языки страны — за ним'
    $b.English.Foreground = Get-Brush 'TextBrush'
    $b.English.Margin = '0,12,0,0'
    $b.English.IsChecked = [bool](Get-LauncherSetting 'englishFirst' $false)
    $b.English.ToolTip = 'Как флажок в разделе «Новая личность»: en-US, en, затем языки страны (id-ID, id). Сайты открываются на английском, местный язык в списке сохраняется.'

    $rows = @(
        (New-Text 'Несколько личностей сразу: у каждой своя метка сеанса и первый IP, camoucore создаёт личность под этот IP, привязка запоминается. Журнал разносит IP; если у новой личности провайдер и регион как у другой — предупреждение в отчёте.' 'DimBrush' 12)
        (New-PxRow @(@('Страна', $b.Country), @('Сколько', $b.Count), @('Имя: префикс', $b.Prefix), @('Папка', $b.Folder), @('ОС', $b.Os)))
        $b.Auto, $b.Manual, $b.ManualRow, $b.English
    )
    $go = New-Button $(if ($running) { 'Создание пакета…' } else { 'Создать пакет' }) ([string][char]0xE8F4) { Start-ProxyBatch } $null 'BtnPrimary'
    $go.IsEnabled = -not $running -and $ready
    $go.Margin = '0,0,8,0'
    $goBar = New-Object System.Windows.Controls.StackPanel
    $goBar.Orientation = 'Horizontal'
    $goBar.Margin = '0,14,0,0'
    [void]$goBar.Children.Add($go)
    if ($running) {
        $stopping = Test-TaskStopRequested 'batch'
        $stop = New-Button $(if ($stopping) { 'Остановка после текущей личности…' } else { 'Остановить' }) ([string][char]0xE71A) { Stop-ProxyBatchUi } $null 'BtnGhost'
        $stop.IsEnabled = -not $stopping
        $stop.ToolTip = 'Текущая личность создаётся до конца, остальные не создаются. Созданные остаются в списке.'
        [void]$goBar.Children.Add($stop)
    }
    $rows += $goBar
    if (-not $ready) { $rows += New-Text 'Нужен генератор camoucore: раздел «Движок» → установить генератор.' 'WarnBrush' 12.5 }
    $b.Error = New-Text '' 'ErrBrush' 12.5
    $rows += $b.Error
    $script:PxBatchStatus = New-Text $(if ($running) { Get-TaskLastLine 'batch' } else { '' }) 'DimBrush' 12 -Mono
    $rows += $script:PxBatchStatus
    $res = $script:ProxyBatchResult
    if ($res -and $res.Account -eq $a.Name) {
        $rows += New-ProxyBatchReport $res
    }
    return New-Card 'Пакет личностей' $rows
}

function Update-PxBatchPrefix {
    $b = $script:PxB
    if (-not $b.Prefix) { return }
    $c = Get-PxCountry $b.Country
    if ($c -notmatch '^[A-Za-z]{2}$') { return }
    $text = $b.Prefix.Text.Trim()
    if ($text -and $b.Prefix.Text -cne $b.PrefixAuto) { return }
    $b.PrefixAuto = $c.ToLowerInvariant()
    $b.Prefix.Text = $b.PrefixAuto
}

function New-ProxyBatchReport($Res) {
    $out = @()
    $r = $Res.Result
    if (-not $r['ok']) { return @(New-Text ('Пакет не создан: ' + $r['error']) 'ErrBrush' 12.5) }
    $d = $r['data']
    $created = @($d['Created'] | Where-Object { $_ })
    $failed = @($d['Failed'] | Where-Object { $_ })
    $flagged = @($created | Where-Object { $_['BrowserOk'] -eq $false })
    $skipped = @($d['Skipped'] | Where-Object { $_ })
    $out += New-Text ('Создано {0} из {1}{2}{3}{4}' -f $created.Count, ($created.Count + $failed.Count + $skipped.Count), $(if ($d['Folder']) { ", папка «$($d['Folder'])»" }),
        $(if ($flagged.Count) { "; браузер не открыл страницы у $($flagged.Count)" }), $(if ($skipped.Count) { "; остановлено, не создано $($skipped.Count)" })) $(if ($failed.Count -or $flagged.Count -or $skipped.Count) { 'WarnBrush' } else { 'OkBrush' }) 13 -Bold
    foreach ($c in $created) {
        if ($c['BrowserOk'] -eq $false) { $out += New-Text "! $($c['Name']) · $($c['Ip']): создана, но браузер не открыл страницы — $($c['BrowserError'])" 'WarnBrush' 12 }
        else { $out += @{ NoLabel = $true; V = "+ $($c['Name']) · $($c['Ip'])$(if ($c['Pin']) { ' · ' + $c['Pin'] })"; Mono = $true } }
    }
    foreach ($f in $failed) { $out += New-Text "− $($f['Name']): $($f['Error'])" 'ErrBrush' 12 }
    foreach ($w in @($d['Warnings'] | Where-Object { $_ })) { $out += New-Text "! $w" 'WarnBrush' 12 }
    if ($created.Count) {
        $open = New-Button 'Показать в списке' ([string][char]0xE8A7) { param($n) Open-Identity $n } ([string]$created[0]['Name'])
        $open.Margin = '0,8,0,0'
        $open.HorizontalAlignment = 'Left'
        $out += $open
    }
    return $out
}

function Start-ProxyBatch {
    $b = $script:PxB
    $b.Error.Text = ''
    $country = Get-PxCountry $b.Country
    $count = 0
    $prefix = $b.Prefix.Text.Trim()
    $folder = $b.Folder.Text
    try {
        if ($country -notmatch '^[A-Za-z]{2}$') { throw 'страна: выберите из списка или введите код из двух букв (ID, PH, VN)' }
        if (-not [int]::TryParse($b.Count.Text.Trim(), [ref]$count) -or $count -lt 1 -or $count -gt 100) { throw 'сколько: от 1 до 100' }
        if (-not (Test-ProfileName "$prefix-1")) { throw "префикс имени '$prefix': буквы, цифры, точка, «-», «_»" }
        $folder = ConvertTo-FolderName $folder
    } catch { $b.Error.Text = $_.Exception.Message; return }
    $values = [ordered]@{}
    if ($b.Manual.IsChecked) {
        foreach ($k in 'State', 'City', 'Asn') { $v = $b[$k].Text.Trim(); if ($v) { $values[$k.ToLowerInvariant()] = $v } }
        if (-not $values.Count) { $b.Error.Text = 'вручную: задайте регион, город или ASN (или выберите «Авто»)'; return }
    }
    # Префикс по стране запоминается пустым: в следующий раз он снова следует за страной.
    $script:ProxyBatchLast = @{ Country = $country.ToUpperInvariant(); Auto = [bool]$b.Auto.IsChecked; Count = [string]$count
        Prefix = $(if ($b.Prefix.Text -ceq $b.PrefixAuto) { '' } else { $prefix }); Folder = $folder
        Os = (Get-ComboTag $b.Os); State = $b.State.Text.Trim(); City = $b.City.Text.Trim(); Asn = $b.Asn.Text.Trim() }
    $english = [bool]$b.English.IsChecked
    Set-LauncherSetting 'englishFirst' $english
    if ($script:Ui.GenEnglishFirst) { $script:Ui.GenEnglishFirst.IsChecked = $english }
    $req = @{ account = $b.Account; country = $country; values = $values; count = $count; prefix = $prefix; folder = $folder; os = (Get-ComboTag $b.Os); englishFirst = $english }
    if (Start-BackgroundTask 'batch' 'batch' $req 'Complete-ProxyBatch' $b.Account) {
        $script:ProxyBatchResult = $null
        $script:Ui.NavProxyText.Text = 'Прокси · пакет…'
        Set-Status "Пакет: $count личностей по учётной записи «$($b.Account)»…"
        Show-ProxyPanel
    }
}

function Stop-ProxyBatchUi {
    if (-not (Request-TaskStop 'batch')) { return }
    Set-Status 'Пакет: остановка после текущей личности…' 'warn'
    if ($script:Ui.PageProxy.Visibility -eq 'Visible' -and $script:ProxyMode -eq 'view') { Show-ProxyPanel }
}

function Complete-ProxyBatch($Result, $Account) {
    $script:ProxyBatchResult = @{ Account = $Account; Result = $Result }
    $script:Ui.NavProxyText.Text = 'Прокси'
    Import-Summaries $(if ($script:Current) { $script:Current.Name } else { $null })
    if ($script:Ui.PageProxy.Visibility -eq 'Visible' -and $script:ProxyMode -eq 'view') { Show-ProxyPanel }
    if ($Result['ok']) {
        $d = $Result['data']
        $ok = @($d['Created'] | Where-Object { $_ }).Count; $bad = @($d['Failed'] | Where-Object { $_ }).Count
        $flag = @($d['Created'] | Where-Object { $_ -and $_['BrowserOk'] -eq $false }).Count
        $skip = @($d['Skipped'] | Where-Object { $_ }).Count
        Set-Status ($(if ($skip) { "Пакет остановлен: создано $ok, отменено $skip" } else { "Пакет готов: создано $ok" }) +
            $(if ($flag) { ", у $flag браузер не открыл страницы" }) + $(if ($bad) { ", не создано $bad" }) +
            $(if ($bad -or $flag) { ' — подробности в разделе «Прокси»' } else { '' })) $(if ($bad -or $flag -or $skip) { 'warn' } else { 'ok' })
    } else { Set-Status "Пакет не создан: $($Result['error'])" 'err' }
}

# Из «Новой личности» и меню папки: в раздел «Прокси», к пакету. $Folder — папка
# пакета ($null — папка, выбранная в списке личностей).
function Open-ProxyBatch($Folder = $null) {
    $script:ProxyMode = 'view'
    $script:ProxyBatchLast.Folder = if ($null -ne $Folder) { [string]$Folder } else { $script:ActiveFolder }
    if ($script:Ui.NavProxy.IsChecked) { Show-ProxyPanel } else { $script:Ui.NavProxy.IsChecked = $true }
    if (-not $script:Ui.ProxyAccList.SelectedItem) { Set-Status 'Сначала добавьте учётную запись прокси: «Добавить учётную запись»' 'warn'; return }
    if ($script:PxBatchCard) { [void]$script:Window.Dispatcher.BeginInvoke([Action]{ try { $script:PxBatchCard.BringIntoView() } catch { } }, [System.Windows.Threading.DispatcherPriority]::Loaded) }
}

# ---- окно -------------------------------------------------------------

try {
    Initialize-CamoufoxEngine $Exe

    $xaml = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'gui\main.xaml'), [Text.Encoding]::UTF8)
    $script:Window = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $script:Ui = @{}
    foreach ($match in [regex]::Matches($xaml, '\bx:Name="(\w+)"')) {
        $element = $script:Window.FindName($match.Groups[1].Value)
        if ($element) { $script:Ui[$match.Groups[1].Value] = $element }
    }
    $ui = $script:Ui
    $window = $script:Window

    # Иконка (launcher\gui\camoufox.ico, все размеры; без неё — из движка) и шапка:
    # версия движка, схема, режим отрисовки.
    $iconSet = $false
    if (Test-Path -LiteralPath $LauncherIcon -PathType Leaf) {
        try {
            $decoder = New-Object System.Windows.Media.Imaging.IconBitmapDecoder((New-Object Uri $LauncherIcon),
                [System.Windows.Media.Imaging.BitmapCreateOptions]::None, [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
            $window.Icon = $decoder.Frames[0]
            $small = @($decoder.Frames | Where-Object { $_.PixelWidth -ge 32 } | Sort-Object PixelWidth)
            $ui.AppIcon.Source = if ($small.Count) { $small[0] } else { $decoder.Frames[0] }
            $iconSet = $true
        } catch { }
    }
    if (Test-Path -LiteralPath $ExePath -PathType Leaf) {
        if (-not $iconSet) {
            try {
                $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($ExePath)
                $source = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($icon.Handle,
                    [System.Windows.Int32Rect]::Empty, [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
                $window.Icon = $source
                $ui.AppIcon.Source = $source
            } catch { }
        }
        $version = Get-EngineVersion
        $ui.EngineText.Text = if ($version) { "движок $version" } else { 'движок найден' }
        $ui.EngineText.ToolTip = $ExePath
    } else {
        $ui.EngineText.Text = 'движок не найден'
        $ui.EngineText.Foreground = Get-Brush 'ErrBrush'
        $ui.EngineText.ToolTip = "Нет $ExePath. Положите релиз в engine\<версия>\ или укажите путь в engine\current.txt."
    }
    $right = @(if ($Properties) { 'схема ключей: есть' } else { 'схема ключей: нет' })
    if ($MachineVideo.D3dPrefs) { $right += 'VM: отрисовка на GPU' }
    elseif ($VmKind -eq 'Hyper-V') { $right += $(if ($MachineVideo.GpuPartition) { "Hyper-V: видеокарта $MachineGpu" } else { 'Hyper-V: программная отрисовка' }) }
    $ui.StatusRight.Text = $right -join ' · '
    Import-UpdateState
    Set-Status 'Готово'

    # Рамка окна: свои кнопки, при развороте окно выходит за экран на ширину рамки.
    $ui.BtnMin.Add_Click({ $script:Window.WindowState = 'Minimized' })
    $ui.BtnMax.Add_Click({
        $script:Window.WindowState = if ($script:Window.WindowState -eq 'Maximized') { 'Normal' } else { 'Maximized' }
    })
    $ui.BtnClose.Add_Click({ $script:Window.Close() })
    $window.Add_StateChanged({
        $max = $script:Window.WindowState -eq 'Maximized'
        $script:Ui.RootBorder.BorderThickness = if ($max) { '0' } else { '1' }
        $script:Ui.RootBorder.Margin = if ($max) { '7' } else { '0' }
        $script:Ui.BtnMax.Content = if ($max) { [string][char]0xE923 } else { [string][char]0xE922 }
        $script:Ui.BtnMax.ToolTip = if ($max) { 'Восстановить' } else { 'Развернуть' }
    })

    $ui.NavIdentities.Add_Checked({ Invoke-Safe { Show-Page 'identities' } })
    $ui.NavValidate.Add_Checked({ Invoke-Safe { Show-Page 'validate' } })
    $ui.NavGenerate.Add_Checked({ Invoke-Safe { Show-Page 'generate' } })
    $ui.NavPresets.Add_Checked({ Invoke-Safe { Show-Page 'presets' } })
    $ui.BtnNew.Add_Click({ Invoke-Safe { Open-Generator '' '' '' } })
    $ui.BtnBackup.Add_Click({ Invoke-Safe { Backup-IdentitiesUi } })
    $ui.BtnImport.Add_Click({ Invoke-Safe { Show-ImportIdentityDialog } })
    $ui.BtnTrash.Add_Click({ Invoke-Safe { Show-TrashMenu $script:Ui.BtnTrash } })
    # Щелчок по кнопке при открытом журнале сначала закрывает его (StaysOpen=False):
    # повторно не открывать, иначе кнопка не работала бы как переключатель.
    $script:StatusPopupClosed = [DateTime]::MinValue
    $ui.StatusPopup.Add_Closed({ $script:StatusPopupClosed = [DateTime]::Now })
    $ui.BtnStatusLog.Add_Click({ Invoke-Safe { if (([DateTime]::Now - $script:StatusPopupClosed).TotalMilliseconds -gt 300) { Show-StatusLog } } })
    $ui.StatusText.Add_MouseLeftButtonUp({ Invoke-Safe { if (([DateTime]::Now - $script:StatusPopupClosed).TotalMilliseconds -gt 300) { Show-StatusLog } } })
    $ui.BtnStatusLogCopy.Add_Click({ Invoke-Safe { Copy-StatusLog } })
    $ui.BtnUpdate.Add_Click({ Invoke-Safe { $script:Ui.NavEngine.IsChecked = $true } })
    # Двойной клик по имени в шапке карточки — переименовать (двойной клик по строке списка запускает).
    $ui.DetName.Add_MouseLeftButtonDown({
        param($sender, $e)
        if ($e.ClickCount -eq 2) { $e.Handled = $true; Invoke-Safe { Rename-CurrentIdentity } }
    })
    $ui.BtnWindowShortcut.Add_Click({ Invoke-Safe { New-CurrentWindowShortcut } })

    # Новая личность: любое изменение формы — новый предпросмотр через 0,25 с.
    $script:GenTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:GenTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:GenTimer.Add_Tick({ Invoke-Safe { Update-GenPreview } })
    $ui.GenBase.Add_SelectionChanged({
        if ($script:GenLoading) { return }
        Invoke-Safe { Update-GenBaseOs; Update-GenFilters; Update-GenName; Request-GenPreview }
    })
    $ui.GenOs.Add_SelectionChanged({
        if ($script:GenLoading) { return }
        Invoke-Safe { $script:GenForced = ''; Update-GenFilters; Request-GenPreview }
    })
    foreach ($combo in $ui.GenCores, $ui.GenScreen, $ui.GenGpu) {
        $combo.Add_SelectionChanged({
            if ($script:GenLoading) { return }
            Invoke-Safe { Update-GenPresets; Request-GenPreview }
        })
    }
    $ui.GenPreset.Add_SelectionChanged({
        if ($script:GenLoading) { return }
        Invoke-Safe {
            if ((Get-ComboTag $script:Ui.GenPreset) -ne $script:GenForced) { $script:GenForced = '' }
            Update-GenPresets; Request-GenPreview
        }
    })
    $ui.GenNoGpu.Add_Click({ Invoke-Safe { Request-GenPreview } })
    # Экран личности = монитор этой машины (по умолчанию); иначе — экран пресета или генератора.
    $display = Get-DisplayScreen
    if ($display) {
        $ui.GenRealScreenText.Text = "экран как у этой машины: $($display.Text)" + $(if ($display.Scale -ne 1) { " (масштаб $([int]($display.Scale * 100))%)" } else { '' })
    } else {
        $ui.GenRealScreen.IsChecked = $false; $ui.GenRealScreen.IsEnabled = $false
        $ui.GenRealScreenText.Text = 'экран как у этой машины: монитор не определился'
    }
    $ui.GenScreen.IsEnabled = -not $ui.GenRealScreen.IsChecked
    # Английский первым — настройка этой машины (settings.json), общая с пакетом личностей.
    $ui.GenEnglishFirst.IsChecked = [bool](Get-LauncherSetting 'englishFirst' $false)
    $ui.GenEnglishFirst.Add_Click({ Invoke-Safe { Set-LauncherSetting 'englishFirst' ([bool]$script:Ui.GenEnglishFirst.IsChecked) } })
    $ui.GenRealScreen.Add_Click({ Invoke-Safe {
        $script:Ui.GenScreen.IsEnabled = -not $script:Ui.GenRealScreen.IsChecked
        if ($script:GenMode -ne 'camou') { Update-GenPresets; Request-GenPreview }
    } })
    $ui.GenSeed.Add_TextChanged({ if (-not $script:GenLoading) { Request-GenPreview } })
    $ui.GenName.Add_TextChanged({ if (-not $script:GenLoading -and $script:GenReady) { Invoke-Safe { Update-GenCreateState } } })
    # Папка: подсказка «Запишется … в папку» и ошибка имени папки — сразу (ввод и выбор из списка).
    $ui.GenFolder.AddHandler([System.Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent,
        [System.Windows.Controls.TextChangedEventHandler]{ if (-not $script:GenLoading -and $script:GenReady) { Invoke-Safe { Update-GenCreateState } } })
    $ui.GenFolder.Add_SelectionChanged({ if (-not $script:GenLoading -and $script:GenReady) { $script:Window.Dispatcher.BeginInvoke([Action]{ Invoke-Safe { Update-GenCreateState } }) | Out-Null } })
    $ui.GenSeedNew.Add_Click({ Invoke-Safe { $script:Ui.GenSeed.Text = [string](New-GenSeed) } })
    $ui.GenCreate.Add_Click({ Invoke-Safe { Invoke-GenCreate } })

    # Новая личность через camoucore: режим, прокси, ОС, страна.
    Set-ComboItems $ui.GenCamouOs @(@{ Text = 'Windows'; Tag = 'windows' }, @{ Text = 'macOS'; Tag = 'macos' }, @{ Text = 'Linux'; Tag = 'linux' }) 'windows'
    $ui.GenCamouOs.ToolTip = 'Если ОС личности отличается от ОС машины, canvas содержит шум, а текст отрисовывается шрифтами машины: лучше выбрать ту же ОС'
    $ui.GenModeCamou.Add_Checked({ if (-not $script:GenLoading) { Invoke-Safe { Set-GenMode 'camou' } } })
    $ui.GenModePreset.Add_Checked({ if (-not $script:GenLoading) { Invoke-Safe { Set-GenMode 'preset' } } })
    $ui.GenProxy.Add_TextChanged({ if ($script:GenMode -eq 'camou') { Invoke-Safe { Update-GenCreateState } } })
    $ui.GenProxyPick.Add_Click({ Invoke-Safe { Show-ProxyPickMenu $script:Ui.GenProxyPick $script:Ui.GenProxy } })
    # Страна — список с вводом, как в пакете: пустая строка сверху — по выходу прокси.
    [void]$ui.GenCountry.Items.Add('')
    foreach ($k in $PxCountries.Keys) { [void]$ui.GenCountry.Items.Add("$($PxCountries[$k]) ($k)") }
    $ui.GenCountry.AddHandler([System.Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent,
        [System.Windows.Controls.TextChangedEventHandler]{ if ($script:GenMode -eq 'camou') { Invoke-Safe { Update-GenNameFromCountry; Update-GenCreateState } } })

    # Движок.
    $ui.NavEngine.Add_Checked({ Invoke-Safe { Show-Page 'engine' } })
    $ui.NavProxy.Add_Checked({ Invoke-Safe { Show-Page 'proxy' } })
    $ui.BtnProxyAdd.Add_Click({ Invoke-Safe { Open-ProxyForm '' } })
    $ui.ProxyTabTunnels.Add_Checked({ if (-not $script:ProxyTabSync) { Invoke-Safe { Open-ProxyTunnels } } })
    $ui.ProxyTabAccounts.Add_Checked({ if (-not $script:ProxyTabSync) { Invoke-Safe { $script:ProxyMode = 'view'; Show-ProxyPanel } } })
    $ui.ProxyTabProviders.Add_Checked({ if (-not $script:ProxyTabSync) { Invoke-Safe { Open-ProxyProviders } } })
    $ui.ProxyTabJournal.Add_Checked({ if (-not $script:ProxyTabSync) { Invoke-Safe { Open-IpJournal '' '' } } })
    $ui.ProxyAccList.Add_SelectionChanged({
        if ($script:ProxyListLoading) { return }
        Invoke-Safe { $script:ProxyMode = 'view'; Show-ProxyPanel }
    })
    $ui.GenBatchBtn.Add_Click({ Invoke-Safe { Open-ProxyBatch (Get-GenFolder).Folder } })
    $ui.BtnEngineReleases.Add_Click({ Invoke-Safe { Start-ReleasesFetch } })
    $ui.BtnEngineArchive.Add_Click({ Invoke-Safe {
        $dir = Get-EngineArchiveDir
        [void][IO.Directory]::CreateDirectory($dir)
        Start-Process explorer.exe -ArgumentList ('"' + $dir + '"')
    } })

    # Фоновые задачи: раз в 0,4 с журнал и итог.
    $script:TaskTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:TaskTimer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:TaskTimer.Add_Tick({ Invoke-Safe { Update-BackgroundTasks } })
    $script:TaskTimer.Start()
    # Загрузка движка в архив и проценты: раз в 2 с, пока раздел открыт.
    $script:EngineTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:EngineTimer.Interval = [TimeSpan]::FromSeconds(2)
    $script:EngineTimer.Add_Tick({
        if ($script:Ui.PageEngine.Visibility -eq 'Visible' -and @($script:Tasks.Keys | Where-Object { $_ -like 'engine*' }).Count) { Invoke-Safe { Show-EnginePage } }
        if ($script:Ui.PageGenerate.Visibility -eq 'Visible' -and (Test-TaskRunning 'generate')) { Invoke-Safe { Show-CamouPanel } }
    })
    $script:EngineTimer.Start()

    # Пресеты оборудования.
    Set-ComboItems $ui.PresetOs @($PresetOsKeys | ForEach-Object { @{ Text = $_; Tag = $_ } }) 'windows'
    $ui.PresetOs.Add_SelectionChanged({ if (-not $script:PresetLoading -and -not $script:GenLoading) { Invoke-Safe { Update-PresetList } } })
    $ui.PresetSearch.Add_TextChanged({
        $script:Ui.PresetSearchHint.Visibility = if ($script:Ui.PresetSearch.Text) { 'Collapsed' } else { 'Visible' }
        if (-not $script:PresetLoading) { Invoke-Safe { Update-PresetList } }
    })
    $ui.PresetOnlyOwn.Add_Click({ Invoke-Safe { Update-PresetList } })
    $ui.PresetOnlyExcluded.Add_Click({ Invoke-Safe { Update-PresetList } })
    $ui.PresetList.Add_SelectionChanged({ if (-not $script:PresetLoading) { Invoke-Safe { Show-PresetDetail } } })
    $ui.PresetList.Add_MouseDoubleClick({
        param($sender, $e)
        $row = $script:Ui.PresetList.SelectedItem
        if ($row -and $e.OriginalSource -isnot [System.Windows.Controls.Primitives.ScrollBar]) { Invoke-Safe { Open-Generator '' $row.Item.Os $row.Item.Id } }
    })
    # Флажок «участвует» в строке: Checked/Unchecked всплывают до списка. При заполнении
    # списка привязка тоже их вызывает — тогда состояние уже совпадает и ничего не делается.
    $poolHandler = [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $box = $e.OriginalSource
        if ($script:PresetLoading -or $box -isnot [System.Windows.Controls.CheckBox] -or $box.Tag -ne 'pool' -or -not $box.DataContext) { return }
        $item = $box.DataContext.Item
        $exclude = -not [bool]$box.IsChecked
        if ($exclude -ne $item.Excluded) { Invoke-Safe { Switch-PresetExcluded $item $exclude } }
    }
    $ui.PresetList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, $poolHandler)
    $ui.PresetList.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, $poolHandler)
    $ui.BtnPresetAdd.Add_Click({ Invoke-Safe { Add-OwnPreset } })
    $ui.BtnPresetFromIdentity.Add_Click({ Invoke-Safe { Show-IdentityPicker $script:Ui.BtnPresetFromIdentity } })
    $ui.IdList.Add_SelectionChanged({
        param($sender, $e)
        if ($script:Updating -or $script:Prompting) { return }
        Invoke-Safe {
            $selected = $script:Ui.IdList.SelectedItem
            if ((Test-EditorDirty) -and (-not $selected -or $selected.Name -cne $script:EditorName)) {
                $script:Prompting = $true
                try { Confirm-LeaveEditor } finally { $script:Prompting = $false }
                if (-not $script:LeaveOk) {
                    # Остаёмся на личности с правкой. Возвращаем выбор после того, как
                    # ListBox закончит обработку стрелки или щелчка: иначе он сам выберет
                    # строку заново и вопрос появится ещё раз.
                    $script:Prompting = $true
                    [void]$script:Window.Dispatcher.BeginInvoke([Action]{
                        try { Restore-EditorSelection } finally { $script:Prompting = $false }
                    }, [System.Windows.Threading.DispatcherPriority]::Background)
                    return
                }
            }
            Show-Selected
        }
    })
    # Звезда в строке списка: переключает избранное, не меняя выбор. Строка — начало
    # перетаскивания в папку; заголовок папки — папка для новой личности и пакета.
    # PreviewMouseDown, а не PreviewMouseLeftButtonDown: отметка Handled у второго
    # не доходит до строки списка, и она всё равно сбрасывает выделение.
    $ui.IdList.Add_PreviewMouseDown({
        param($sender, $e)
        if ($e.ChangedButton -ne 'Left') { return }
        $source = $e.OriginalSource
        $script:DragStart = $null
        if ($source -is [System.Windows.Controls.TextBlock] -and $source.Tag -eq 'star' -and $source.DataContext) {
            $e.Handled = $true
            $name = $source.DataContext.Name
            Invoke-Safe { Switch-Favorite $name }
            return
        }
        $header = Find-UiAncestor $source ([System.Windows.Controls.Primitives.ToggleButton]) 'folderHeader'
        if ($header) { $script:ActiveFolder = [string]$header.DataContext.Name; return }
        $row = Find-UiAncestor $source ([System.Windows.Controls.ListBoxItem])
        if (-not $row -or -not $row.DataContext -or $row.DataContext.IsPlaceholder -or $e.ClickCount -gt 1) { return }
        $script:DragStart = $e.GetPosition($script:Ui.IdList)
        $script:DragItem = $row.DataContext
        # Щелчок по одной из нескольких выделенных: ListBox сразу оставит выделенной
        # одну (Handled у строки не перехватить), поэтому выделение запоминаем —
        # если начнётся перетаскивание, потащатся все.
        $script:DragNames = @()
        # Не -eq 'None': у ModifierKeys свой конвертер, строка 'None' с ним не сравнивается.
        if ($row.IsSelected -and [System.Windows.Input.Keyboard]::Modifiers -eq [System.Windows.Input.ModifierKeys]::None) { $script:DragNames = @(Get-SelectedNames) }
    })
    $ui.IdList.Add_PreviewMouseMove({
        param($sender, $e)
        if (-not $script:DragStart -or $e.LeftButton -ne 'Pressed') { return }
        $pos = $e.GetPosition($script:Ui.IdList)
        if ([Math]::Abs($pos.X - $script:DragStart.X) -lt [System.Windows.SystemParameters]::MinimumHorizontalDragDistance -and
            [Math]::Abs($pos.Y - $script:DragStart.Y) -lt [System.Windows.SystemParameters]::MinimumVerticalDragDistance) { return }
        Invoke-Safe { Start-IdentityDrag }
    })
    $ui.IdList.Add_PreviewMouseLeftButtonUp({ $script:DragStart = $null })
    $dragOver = [System.Windows.DragEventHandler]{
        param($sender, $e)
        $names = @(Get-DraggedNames $e.Data)
        if (-not $names.Count) { $e.Effects = 'None'; $e.Handled = $true; return }
        $target = if ($sender -eq $script:Ui.DropRootZone) { @{ Folder = ''; Header = $null } } else { Get-DropTarget $e.OriginalSource }
        Set-DropHighlight $target.Header
        $e.Effects = 'Move'
        $e.Handled = $true
        $text = if ($target.Folder) { "Отпустите: в папку «$($target.Folder)»" } else { 'Отпустите: без папки' }
        if ($script:Ui.StatusText.Text -cne $text) { Set-Status $text }
    }
    $drop = [System.Windows.DragEventHandler]{
        param($sender, $e)
        $names = @(Get-DraggedNames $e.Data)
        $target = if ($sender -eq $script:Ui.DropRootZone) { @{ Folder = ''; Header = $null } } else { Get-DropTarget $e.OriginalSource }
        $e.Handled = $true
        Set-DropHighlight $null
        if ($names.Count) { Invoke-Safe { Complete-IdentityDrop $names $target.Folder } }
    }
    foreach ($el in $ui.IdList, $ui.DropRootZone) {
        $el.AddHandler([System.Windows.DragDrop]::DragOverEvent, $dragOver)
        $el.AddHandler([System.Windows.DragDrop]::DropEvent, $drop)
    }
    $ui.IdList.Add_DragLeave({ Set-DropHighlight $null })
    $ui.IdList.Add_PreviewMouseRightButtonUp({
        param($sender, $e)
        $source = $e.OriginalSource
        $node = Find-UiAncestor $source ([System.Windows.Controls.ListBoxItem])
        if ($node -and $node.DataContext -and -not $node.DataContext.IsPlaceholder) {
            $e.Handled = $true
            # Правый клик внутри выделения нескольких — меню для всех; иначе — только эта.
            if (-not $node.IsSelected) { $script:Ui.IdList.SelectedItems.Clear(); $node.IsSelected = $true }
            if ($node.IsSelected) { Invoke-Safe { Show-ActionsMenu $script:Ui.IdList -AtMouse } }
            return
        }
        # Заголовок папки или её заглушка — меню папки; пустое место — общее меню списка.
        $e.Handled = $true
        $target = Get-DropTarget $source
        Invoke-Safe { Show-FolderMenu $target.Folder $script:Ui.IdList }
    })
    # Папки списка: свёрнутая остаётся свёрнутой после обновления и между запусками окна.
    $folderToggle = [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $exp = $e.OriginalSource
        if ($exp -isnot [System.Windows.Controls.Expander] -or $null -eq $exp.Tag) { return }
        $name = [string]$exp.Tag
        $collapsed = -not $exp.IsExpanded
        if ([bool]$script:FolderCollapsed[$name] -ne $collapsed) {
            Invoke-Safe { Set-FolderCollapsedUi @($name) $collapsed }
            # Вложенные папки — отдельные группы списка: свернуть или показать их вместе с родительской.
            if (@($script:FolderList | Where-Object { $_.StartsWith($name + '/', [StringComparison]::Ordinal) }).Count) {
                $script:Window.Dispatcher.BeginInvoke([Action]{ Invoke-Safe { Update-List } }) | Out-Null
            }
        }
    }
    $ui.IdList.AddHandler([System.Windows.Controls.Expander]::ExpandedEvent, $folderToggle)
    $ui.IdList.AddHandler([System.Windows.Controls.Expander]::CollapsedEvent, $folderToggle)
    $ui.BtnNewFolder.Add_Click({ Invoke-Safe { [void](New-FolderUi @()) } })
    $ui.BtnFavorite.Add_Click({ Invoke-Safe { if ($script:Current) { Switch-Favorite $script:Current.Name } } })
    $ui.BtnMore.Add_Click({ Invoke-Safe { Show-ActionsMenu $script:Ui.BtnMore } })
    $ui.BtnMark.Add_Click({ Invoke-Safe { Show-MarkMenu $script:Ui.BtnMark } })
    $ui.BtnTasks.Add_Click({ Invoke-Safe { Open-TasksPanel } })
    $ui.BtnWarmup.Add_Click({ Invoke-Safe { Show-WarmupMenu $script:Ui.BtnWarmup } })
    $ui.OnlyFavorites.Add_Click({ Invoke-Safe { Update-List } })

    # Редактор JSON: проверка через 0,6 с после последней правки.
    $script:CheckTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:CheckTimer.Interval = [TimeSpan]::FromMilliseconds(600)
    $script:CheckTimer.Add_Tick({ Invoke-Safe { Invoke-EditorCheck } })
    $ui.JsonText.Add_TextChanged({
        Invoke-Safe { Update-JsonGutter }
        if ($script:EditorLoading) { return }
        Invoke-Safe { Update-EditorState }
        $script:CheckTimer.Stop()
        $script:CheckTimer.Start()
    })
    # Номера строк прокручиваются вместе с текстом.
    $ui.JsonText.AddHandler([System.Windows.Controls.ScrollViewer]::ScrollChangedEvent, [System.Windows.Controls.ScrollChangedEventHandler]{
        param($sender, $e)
        $script:Ui.JsonGutterScroll.ScrollToVerticalOffset($e.VerticalOffset)
    })
    $ui.BtnSave.Add_Click({ Invoke-Safe { Save-EditorUi } })
    $ui.BtnRevert.Add_Click({ Invoke-Safe { Undo-Editor } })
    $ui.BtnFormat.Add_Click({ Invoke-Safe { Format-Editor } })
    # «Настройки»: ввод в поле записывается в текст личности через 0,4 с после последней буквы.
    $script:SetTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:SetTimer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:SetTimer.Add_Tick({ Invoke-Safe { Push-SettingsPending } })
    $ui.BtnSetSave.Add_Click({ Invoke-Safe { Save-EditorUi } })
    $ui.BtnSetRevert.Add_Click({ Invoke-Safe { Undo-Editor } })
    $ui.SetSearch.Add_TextChanged({ Invoke-Safe { Update-SettingsFilter } })
    $window.Add_Closing({
        param($sender, $e)
        try {
            if (Test-EditorDirty) {
                Confirm-LeaveEditor
                if (-not $script:LeaveOk) { $e.Cancel = $true; return }
            }
            # Задачи — отдельные процессы: без окна они доработают сами, но молча.
            $busy = @($script:Tasks.Values | ForEach-Object { if ($_.Context -is [hashtable] -and $_.Context.Title) { $_.Context.Title } else { $_.Kind } })
            if ($busy.Count) {
                $answer = Show-Dialog -Title 'Идёт работа' -Buttons @('Остановить и закрыть', 'Закрыть, работа продолжится', 'Не закрывать') `
                    -Message ("Сейчас: $($busy -join ', '). «Остановить» — скачанная часть сохранится, curl потом продолжит загрузку. «Закрыть, работа продолжится» — окно закроется, задача завершится в фоне.")
                if ($answer.Index -eq 0) { foreach ($k in @($script:Tasks.Keys)) { Stop-BackgroundTask $k } }
                elseif ($answer.Index -ne 1) { $e.Cancel = $true }
            }
        } catch { }
    })
    $ui.IdList.Add_MouseDoubleClick({
        param($sender, $e)
        # Только двойной клик по строке, а не по полосе прокрутки или пустому месту.
        $node = $e.OriginalSource
        try {
            while ($node -and $node -isnot [System.Windows.Controls.ListBoxItem]) {
                $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
            }
        } catch { $node = $null }
        if ($node) { Invoke-Safe { Start-CurrentIdentity } }
    })
    $ui.IdList.Add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq 'Return') { $e.Handled = $true; Invoke-Safe { Start-CurrentIdentity } }
        elseif ($e.Key -eq 'F2') { $e.Handled = $true; Invoke-Safe { Rename-CurrentIdentity } }
        elseif ($e.Key -eq 'Delete') { $e.Handled = $true; Invoke-Safe { Remove-CurrentIdentity } }
        elseif ($e.Key -eq 'Apps') { $e.Handled = $true; Invoke-Safe { Show-ActionsMenu $script:Ui.BtnMore } }
    })
    $ui.Tabs.Add_SelectionChanged({
        param($sender, $e)
        if ($e.OriginalSource -eq $script:Ui.Tabs) { Invoke-Safe { Show-CurrentTab } }
    })
    $ui.SearchBox.Add_TextChanged({
        $script:Ui.SearchHint.Visibility = if ($script:Ui.SearchBox.Text) { 'Collapsed' } else { 'Visible' }
        Invoke-Safe { Update-List }
    })
    $ui.OnlyIssues.Add_Click({ Invoke-Safe { Update-List } })
    $ui.BtnRefresh.Add_Click({ Invoke-Safe { Import-Summaries; Set-Status 'Личности перечитаны' } })
    $ui.BtnLaunch.Add_Click({ Invoke-Safe { Start-CurrentIdentity } })
    $ui.BtnValidate.Add_Click({ Invoke-Safe { Invoke-ValidateAll } })
    $ui.StrictBox.Add_Click({ Invoke-Safe { Invoke-ValidateAll } })
    $window.Add_PreviewKeyDown({
        param($sender, $e)
        if ($e.Key -eq 'F5') { $e.Handled = $true; Invoke-Safe { Import-Summaries; Set-Status 'Личности перечитаны' } }
        elseif ($e.Key -eq 'F' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control') {
            $e.Handled = $true
            if ($script:Ui.PagePresets.Visibility -eq 'Visible') { [void]$script:Ui.PresetSearch.Focus() }
            else {
                $script:Ui.NavIdentities.IsChecked = $true
                [void]$script:Ui.SearchBox.Focus()
            }
        }
        elseif ($e.Key -eq 'N' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control') {
            $e.Handled = $true
            Invoke-Safe { Open-Generator '' '' '' }
        }
        elseif ($e.Key -eq 'N' -and [System.Windows.Input.Keyboard]::Modifiers -eq ([System.Windows.Input.ModifierKeys]::Control -bor [System.Windows.Input.ModifierKeys]::Shift)) {
            $e.Handled = $true
            Invoke-Safe { $script:Ui.NavIdentities.IsChecked = $true; [void](New-FolderUi @()) }
        }
        elseif ($e.Key -eq 'F9' -and $script:Ui.PageGenerate.Visibility -eq 'Visible') {
            $e.Handled = $true
            if ($script:Ui.GenSeed.IsEnabled) { $script:Ui.GenSeed.Text = [string](New-GenSeed) }
        }
        elseif ($e.Key -eq 'Return' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control' -and $script:Ui.PageGenerate.Visibility -eq 'Visible') {
            $e.Handled = $true
            Invoke-Safe { Invoke-GenCreate }
        }
        elseif ($e.Key -eq 'S' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control') {
            $e.Handled = $true
            Invoke-Safe { Save-EditorUi }
        }
    })

    # Раз в 2 секунды: изменились ли файлы личностей и какие браузеры запущены.
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromSeconds(2)
    $script:Timer.Add_Tick({ Invoke-Safe { Invoke-Tick } })

    $initial = if ($Select) { $Select } else { Get-LastProfile }
    Import-Summaries $initial
    $ui.Tabs.SelectedIndex = $Tab
    if ($Page -eq 'validate') { $ui.NavValidate.IsChecked = $true }
    elseif ($Page -eq 'generate') { $ui.NavGenerate.IsChecked = $true }
    elseif ($Page -eq 'presets') { $ui.NavPresets.IsChecked = $true }
    elseif ($Page -eq 'engine') { $ui.NavEngine.IsChecked = $true }
    elseif ($Page -eq 'proxy') { $ui.NavProxy.IsChecked = $true }
    # Новая личность: по прокси, если генератор установлен, иначе из пресета.
    $mode = if ($StartGenMode) { $StartGenMode } elseif (Test-RuntimeReady) { 'camou' } else { 'preset' }
    Set-GenMode $mode
    $problem = Get-EngineProblem
    if ($problem -and (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        $ui.EngineText.Text += ' · правки!'; $ui.EngineText.Foreground = Get-Brush 'WarnBrush'; $ui.EngineText.ToolTip = $problem
    }
    if (-not $Screenshot) {
        $window.Add_ContentRendered({
            [void]$script:Ui.IdList.Focus()
            $script:Timer.Start()
            Invoke-Safe { Initialize-Launcher }
            Invoke-Safe { if (Test-UpdateCheckDue) { Start-UpdateCheck -Quiet } }
        })
        # Для проверок: при CAMOUFOX_GUI_SHOTS=<папка> окно по файлу-запросу
        # <папка>\shot.req (внутри — имя снимка) сохраняет себя в <папка>\<имя>.png.
        # Нужно, когда экран не обновляется (виртуальная машина без монитора).
        if ($env:CAMOUFOX_GUI_SHOTS) {
            $script:ShotDir = $env:CAMOUFOX_GUI_SHOTS
            $script:ShotPoll = New-Object System.Windows.Threading.DispatcherTimer
            $script:ShotPoll.Interval = [TimeSpan]::FromMilliseconds(300)
            $script:ShotPoll.Add_Tick({
                $req = Join-Path $script:ShotDir 'shot.req'
                if (-not (Test-Path -LiteralPath $req)) { return }
                $name = ([IO.File]::ReadAllText($req)).Trim()
                Remove-Item -LiteralPath $req -Force -ErrorAction SilentlyContinue
                if (-not $name) { $name = 'shot' }
                Invoke-Safe {
                    Save-WindowPng (Join-Path $script:ShotDir "$name.png")
                    # Открытые диалоги (свои окна) — рядом: <имя>-dlg1.png…
                    $i = 0
                    foreach ($ow in $script:Window.OwnedWindows) {
                        if (-not $ow.IsVisible -or -not $ow.Content) { continue }
                        $i++
                        Save-WindowPng (Join-Path $script:ShotDir "$name-dlg$i.png") $ow.Content
                    }
                }
            })
            $script:ShotPoll.Start()
        }
    } else {
        $script:ShotPath = [IO.Path]::GetFullPath($Screenshot)
        $window.Add_ContentRendered({
            $script:ShotTimer = New-Object System.Windows.Threading.DispatcherTimer
            $script:ShotTimer.Interval = [TimeSpan]::FromMilliseconds(800)
            $script:ShotTimer.Add_Tick({
                $script:ShotTimer.Stop()
                try { Save-WindowPng $script:ShotPath } finally { $script:Window.Close() }
            })
            $script:ShotTimer.Start()
        })
    }
    [void]$window.ShowDialog()
} catch {
    $message = $_.Exception.Message
    if ($_.InvocationInfo) { $message += "`n`n" + $_.InvocationInfo.PositionMessage }
    if ($Screenshot) { [Console]::Error.WriteLine("ERROR: $message"); exit 1 }
    Show-FatalError $message
    exit 1
}
