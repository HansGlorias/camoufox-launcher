#Requires -Version 5.1
<#
    Правка личности без JSON (launcher\identity-fields.ps1): запись поля не теряет
    ключи, порядок и неизвестные поля; разбор ввода; связанные поля; место ошибки
    в тексте JSON. Всё на диске — в TestDrive:.
#>

$CoreScript = Join-Path (Split-Path $PSScriptRoot) 'launcher\camoufox-core.ps1'
. $CoreScript
Initialize-CamoufoxEngine

function New-RichText {
    # Как у настоящей личности: служебные блоки, неизвестные ключи, вложенные
    # объекты и массивы, пустые значения, дробные числа, не-ASCII.
    return @'
{
  "proxy": { "account": "di", "values": { "country": "id" }, "sessionId": "abcd1234", "n": 3 },
  "zzzUnknownTop": { "nested": [1, 2.5, { "deep": null }], "empty": [], "obj": {} },
  "switches": { "ublock": false },
  "prefs": {
    "intl.accept_languages": "en-US,en",
    "custom.pref": 7,
    "flag.pref": true
  },
  "config": {
    "navigator.userAgent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:159.0) Gecko/20100101 Firefox/159.0",
    "screen.width": 1920,
    "screen.height": 1080,
    "geolocation:latitude": -6.234922,
    "fonts": ["Arial", "宋体", "맑은 고딕"],
    "someFutureKey": { "a": [true, false], "b": "x" },
    "timezone": "Asia/Jakarta",
    "locale:all": "en-US, en"
  },
  "trailingUnknown": "в конце"
}
'@
}

function Get-KeyOrder($Text) { $d = ConvertTo-DeepHashtable (ConvertFrom-Json $Text); return @($d.Keys) }

Describe 'Правка полей: ключи, порядок и неизвестные поля не теряются' {
    $orig = New-RichText
    $origDoc = ConvertTo-DeepHashtable (ConvertFrom-Json $orig)

    It 'меняется только правленое, порядок верхних ключей и ключей config тот же' {
        $new = Update-IdentityText $orig @(@{ S = 'config'; K = 'screen.width'; Value = 1536 })
        $doc = ConvertTo-DeepHashtable (ConvertFrom-Json $new)
        @($doc.Keys) | Should Be @($origDoc.Keys)
        @($doc['config'].Keys) | Should Be @($origDoc['config'].Keys)
        $doc['config']['screen.width'] | Should Be 1536
        foreach ($k in $origDoc.Keys) {
            if ($k -eq 'config') { continue }
            (ConvertTo-Json -InputObject $doc[$k] -Depth 30 -Compress) | Should BeExactly (ConvertTo-Json -InputObject $origDoc[$k] -Depth 30 -Compress)
        }
        foreach ($k in $origDoc['config'].Keys) {
            if ($k -eq 'screen.width') { continue }
            (ConvertTo-Json -InputObject $doc['config'][$k] -Depth 30 -Compress) | Should BeExactly (ConvertTo-Json -InputObject $origDoc['config'][$k] -Depth 30 -Compress)
        }
    }
    It 'новый ключ — в конец раздела, пустое поле убирает ключ' {
        $new = Update-IdentityText $orig @(
            @{ S = 'config'; K = 'navigator.hardwareConcurrency'; Value = 8 }
            @{ S = 'config'; K = 'timezone'; Remove = $true }
            @{ S = 'prefs'; K = 'intl.locale.requested'; Value = 'en-US' })
        $doc = ConvertTo-DeepHashtable (ConvertFrom-Json $new)
        @($doc['config'].Keys)[-1] | Should Be 'navigator.hardwareConcurrency'
        $doc['config'].Contains('timezone') | Should Be $false
        @($doc['prefs'].Keys) | Should Be @('intl.accept_languages', 'custom.pref', 'flag.pref', 'intl.locale.requested')
        $doc['zzzUnknownTop']['nested'][2].Contains('deep') | Should Be $true
        @($doc['zzzUnknownTop']['empty']).Count | Should Be 0
        $doc['trailingUnknown'] | Should BeExactly 'в конце'
        @($doc['config']['fonts']) | Should Be @('Arial', '宋体', '맑은 고딕')
    }
    It 'правка и возврат значения дают тот же документ' {
        $a = Update-IdentityText $orig @(@{ S = 'config'; K = 'screen.height'; Value = 864 })
        $b = Update-IdentityText $a @(@{ S = 'config'; K = 'screen.height'; Value = 1080 })
        $b | Should BeExactly (ConvertTo-IdentityText $origDoc)
    }
    It 'типы не меняются: дробное остаётся дробным, булево булевым' {
        $new = Update-IdentityText $orig @(@{ S = 'prefs'; K = 'flag.pref'; Value = $false })
        $doc = ConvertTo-DeepHashtable (ConvertFrom-Json $new)
        $doc['prefs']['flag.pref'] | Should Be $false
        ($doc['prefs']['flag.pref'] -is [bool]) | Should Be $true
        [double]$doc['config']['geolocation:latitude'] | Should Be -6.234922
        $new | Should Match '"geolocation:latitude": -6.234922'
    }
    It 'нет раздела prefs — появляется перед config; switches — перед prefs' {
        $doc = [ordered]@{ generated = [ordered]@{ by = 'x' }; config = [ordered]@{ timezone = 'UTC' } }
        Set-IdentityDocValue $doc 'prefs' 'intl.accept_languages' 'en-US,en'
        @($doc.Keys) | Should Be @('generated', 'prefs', 'config')
        Set-IdentityDocValue $doc 'switches' 'saveTraffic' $true
        @($doc.Keys) | Should Be @('generated', 'switches', 'prefs', 'config')
        { Set-IdentityDocValue ([ordered]@{ config = 'строка' }) 'config' 'a' 1 } | Should Throw 'объектом'
    }
    It 'сохранение через Save-IdentityText: файл проходит проверку, всё на месте' {
        $ProfilesDir = Join-Path $TestDrive 'ed'
        [void][IO.Directory]::CreateDirectory($ProfilesDir)
        [IO.File]::WriteAllText((Join-Path $ProfilesDir 'e1.json'), $orig, (New-Object Text.UTF8Encoding($false)))
        $new = Update-IdentityText $orig @(@{ S = 'config'; K = 'screen.width'; Value = 1536 }, @{ S = 'config'; K = 'screen.height'; Value = 864 })
        Mock Get-ProxyAccount { [ordered]@{ provider = 'custom'; server = 'socks5://127.0.0.1:1080'; username = 'u'; password = 'p' } }
        $r = Save-IdentityText 'e1' $new
        $r.Saved | Should Be $true
        $disk = [IO.File]::ReadAllText((Join-Path $ProfilesDir 'e1.json'), [Text.Encoding]::UTF8)
        Get-KeyOrder $disk | Should Be @(Get-KeyOrder $orig)
        $disk | Should Match 'someFutureKey'
        $disk | Should Match 'zzzUnknownTop'
    }
    It 'текст не JSON — понятная ошибка, а не порча файла' {
        { Update-IdentityText '{ "config": ' @(@{ S = 'config'; K = 'a'; Value = 1 }) } | Should Throw 'не JSON'
    }
}

Describe 'Ввод в поле' {
    $fields = Get-IdentityFieldIndex
    It 'целые: диапазон, знак, пробелы' {
        $f = $fields['config|screen.width']
        (ConvertFrom-IdentityFieldText $f '1 920').Value | Should Be 1920
        (ConvertFrom-IdentityFieldText $f '1920').Value -is [int] | Should Be $true
        (ConvertFrom-IdentityFieldText $f '100').Error | Should Match 'не меньше'
        (ConvertFrom-IdentityFieldText $f '-5').Error | Should Match 'не меньше 0'
        (ConvertFrom-IdentityFieldText $f '19.5').Error | Should Match 'целое'
        (ConvertFrom-IdentityFieldText $fields['config|window.screenX'] '-8').Value | Should Be -8
    }
    It 'дробные: запятая и точка, целое остаётся целым' {
        $f = $fields['config|geolocation:latitude']
        (ConvertFrom-IdentityFieldText $f '-6,2088').Value | Should Be -6.2088
        (ConvertFrom-IdentityFieldText $f '-6.2088').Value | Should Be -6.2088
        (ConvertFrom-IdentityFieldText $f '91').Error | Should Match 'не больше 90'
        $acc = ConvertFrom-IdentityFieldText $fields['config|geolocation:accuracy'] '5000'
        $acc.Value | Should Be 5000
        ($acc.Value -is [int]) | Should Be $true
    }
    It 'пусто — убрать ключ; строка — как ввели, без пробелов по краям' {
        (ConvertFrom-IdentityFieldText $fields['config|timezone'] '  ').Remove | Should Be $true
        (ConvertFrom-IdentityFieldText $fields['config|timezone'] ' Asia/Jakarta ').Value | Should BeExactly 'Asia/Jakarta'
    }
    It 'ключ вне каталога: вид по значению' {
        (New-IdentityGenericField 'prefs' 'x.y' $true).T | Should Be 'bool'
        (New-IdentityGenericField 'prefs' 'x.y' 5).T | Should Be 'int'
        (New-IdentityGenericField 'config' 'x' @(1, 2)).T | Should Be 'view'
        (New-IdentityGenericField 'config' 'x' 'abc').T | Should Be 'text'
    }
    It 'служебные блоки и списки свёрнуты в строку-сводку, целиком — в просмотре' {
        $check = [ordered]@{ ok = $true; date = '2026-12-03 06:58'; ip = '157.15.46.66' }
        $v = Get-IdentityViewText 'browserCheck' $check
        $v.Summary | Should BeExactly 'ok: true · date: 2026-12-03 06:58 · ip: 157.15.46.66'
        $v.Text | Should Match 'ip = 157\.15\.46\.66'
        $proxy = [ordered]@{ account = 'di'; values = [ordered]@{ country = 'id' }; sessionId = 'abcd1234'; n = 6; learned = @('asn') }
        (Get-IdentityViewText 'proxy' $proxy).Summary | Should BeExactly 'account: di · sessionId: abcd1234 · n: 6 · ещё 2'
        (Get-IdentityViewText 'webgl:parameters' ([ordered]@{ '3379' = 16384; '34921' = 16 })).Summary | Should Be '2 значений'
        (Get-IdentityViewText 'fonts' @('Arial', 'Tahoma', 'Verdana')).Summary | Should Be '3 шрифтов'
    }
    It 'каталог: у каждого поля подпись, подсказка и известный вид' {
        foreach ($f in (Get-IdentityFieldIndex).Values) {
            $f.L | Should Not BeNullOrEmpty
            $f.H | Should Not BeNullOrEmpty
            (@('text', 'longtext', 'int', 'uint', 'number', 'bool', 'choice', 'uchoice', 'view') -contains $f.T) | Should Be $true
        }
    }
}

Describe 'Связанные поля' {
    It 'доступная область больше экрана, окно больше рабочей области' {
        $doc = [ordered]@{ config = [ordered]@{ 'screen.width' = 1366; 'screen.height' = 768; 'screen.availWidth' = 1920; 'screen.availHeight' = 728; 'window.outerHeight' = 800 } }
        $r = @(Test-IdentityFieldRelations $doc)
        @($r | Where-Object { $_.Ids -contains 'config|screen.availWidth' }).Count | Should Be 1
        @($r | Where-Object { $_.Ids -contains 'config|window.outerHeight' }).Count | Should Be 1
    }
    It 'широта без долготы, кривой пояс, кривой WebRTC' {
        $doc = [ordered]@{ config = [ordered]@{ 'geolocation:latitude' = 1.5; timezone = 'Jakarta'; 'webrtc:ipv4' = '1.2.3' } }
        $r = @(Test-IdentityFieldRelations $doc)
        @($r | Where-Object { $_.Ids -contains 'config|geolocation:longitude' }).Count | Should Be 1
        @($r | Where-Object { $_.Ids -contains 'config|timezone' }).Count | Should Be 1
        @($r | Where-Object { $_.Ids -contains 'config|webrtc:ipv4' -and $_.Tone -eq 'err' }).Count | Should Be 1
    }
    It 'языки: основной язык и коды сверяются с первым в списке; согласование' {
        $doc = [ordered]@{
            prefs = [ordered]@{ 'intl.accept_languages' = 'ru-RU,ru' }
            config = [ordered]@{ 'locale:all' = 'id-ID, id, en-US'; 'navigator.language' = 'en-US'; 'locale:language' = 'en'; 'locale:region' = 'US'; 'headers.Accept-Language' = 'en-US,en;q=0.9' }
        }
        $r = @(Test-IdentityFieldRelations $doc)
        @($r | Where-Object { $_.Ids -contains 'config|navigator.language' }).Count | Should Be 1
        @($r | Where-Object { $_.Ids -contains 'config|locale:language' }).Count | Should Be 1
        @($r | Where-Object { $_.Ids -contains 'config|locale:region' }).Count | Should Be 1
        $fix = @(Get-IdentityLanguageFix $doc)
        foreach ($c in $fix) { Set-IdentityDocValue $doc $c.S $c.K $c.Value }
        $doc['config']['navigator.language'] | Should Be 'id-ID'
        $doc['config']['locale:language'] | Should Be 'id'
        $doc['config']['locale:region'] | Should Be 'ID'
        $doc['prefs']['intl.accept_languages'] | Should Be 'id-ID,id,en-US'
        $doc['config']['headers.Accept-Language'] | Should Be 'id-ID,id;q=0.9,en-US;q=0.8'
        @(Test-IdentityFieldRelations $doc).Count | Should Be 0
        @(Get-IdentityLanguageFix $doc).Count | Should Be 0
    }
    It 'платформа против User-Agent' {
        $doc = [ordered]@{ config = [ordered]@{ 'navigator.platform' = 'MacIntel'; 'navigator.userAgent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:159.0) Gecko/20100101 Firefox/159.0' } }
        @(Test-IdentityFieldRelations $doc | Where-Object { $_.Ids -contains 'config|navigator.platform' }).Count | Should Be 1
    }
}

Describe 'Английский первым' {
    It 'порядок списка: английский с регионом, en, затем остальные' {
        (ConvertTo-EnglishFirstLanguages 'pt-BR, pt') -join ',' | Should Be 'en-US,en,pt-BR,pt'
        (ConvertTo-EnglishFirstLanguages 'id-ID,id,en-US,en') -join ',' | Should Be 'en-US,en,id-ID,id'
        (ConvertTo-EnglishFirstLanguages 'fil-PH, fil, en-PH, en') -join ',' | Should Be 'en-PH,en,fil-PH,fil'
        (ConvertTo-EnglishFirstLanguages 'hi-IN,hi;q=0.9,en;q=0.8') -join ',' | Should Be 'en-US,en,hi-IN,hi'
        (ConvertTo-EnglishFirstLanguages 'en-GB, en') -join ',' | Should Be 'en-GB,en'
        (ConvertTo-EnglishFirstLanguages '') -join ',' | Should Be 'en-US,en'
        (ConvertTo-EnglishFirstLanguages 'ru-RU, ru, RU-ru') -join ',' | Should Be 'en-US,en,ru-RU,ru'
    }
    It 'личность camoucore: языки, письменность и язык интерфейса согласуются, регион поиска остаётся' {
        $doc = [ordered]@{
            prefs = [ordered]@{ 'intl.accept_languages' = 'kk-KZ,kk,ru'; 'intl.locale.requested' = 'kk-Cyrl-KZ'; 'browser.search.region' = 'KZ' }
            config = [ordered]@{ 'locale:all' = 'kk-KZ, kk, ru'; 'navigator.language' = 'kk-KZ'; 'locale:language' = 'kk'; 'locale:region' = 'KZ'; 'locale:script' = 'Cyrl'; timezone = 'Asia/Almaty' }
        }
        $fix = @(Get-IdentityEnglishFirstFix $doc)
        foreach ($c in $fix) { Set-IdentityDocValue $doc $c.S $c.K $c.Value }
        $doc['config']['locale:all'] | Should Be 'en-US, en, kk-KZ, kk, ru'
        $doc['config']['navigator.language'] | Should Be 'en-US'
        $doc['config']['locale:language'] | Should Be 'en'
        $doc['config']['locale:region'] | Should Be 'US'
        $doc['config']['locale:script'] | Should Be 'Latn'
        $doc['prefs']['intl.accept_languages'] | Should Be 'en-US,en,kk-KZ,kk,ru'
        $doc['prefs']['intl.locale.requested'] | Should Be 'en-Latn-US'
        $doc['prefs']['browser.search.region'] | Should Be 'KZ'
        $doc['config']['timezone'] | Should Be 'Asia/Almaty'
        @(Test-IdentityFieldRelations $doc).Count | Should Be 0
        @(Get-IdentityEnglishFirstFix $doc).Count | Should Be 0
    }
    It 'без locale:all: список — из кода языка и региона; язык интерфейса без письменности' {
        $doc = [ordered]@{
            prefs = [ordered]@{ 'intl.locale.requested' = 'vi-VN' }
            config = [ordered]@{ 'locale:language' = 'vi'; 'locale:region' = 'VN' }
        }
        $fix = @(Get-IdentityEnglishFirstFix $doc)
        foreach ($c in $fix) { Set-IdentityDocValue $doc $c.S $c.K $c.Value }
        $doc['config']['locale:all'] | Should Be 'en-US, en, vi-VN'
        $doc['config']['locale:language'] | Should Be 'en'
        $doc['config']['locale:region'] | Should Be 'US'
        $doc['config'].Contains('locale:script') | Should Be $false
        $doc['prefs']['intl.locale.requested'] | Should Be 'en-US'
    }
    It 'уже английский первым и всё согласовано — правок нет' {
        $doc = [ordered]@{
            prefs = [ordered]@{ 'intl.accept_languages' = 'en-US,en'; 'intl.locale.requested' = 'en-Latn-US' }
            config = [ordered]@{ 'locale:all' = 'en-US, en'; 'navigator.language' = 'en-US'; 'locale:language' = 'en'; 'locale:region' = 'US'; 'locale:script' = 'Latn' }
        }
        @(Get-IdentityEnglishFirstFix $doc).Count | Should Be 0
    }
}

Describe 'Место ошибки в JSON' {
    It 'правильный JSON — ошибки нет' {
        Get-JsonSyntaxError (New-RichText) | Should Be $null
        Get-JsonSyntaxError '[]' | Should Be $null
    }
    It 'нет запятой — строка и столбец' {
        $e = Get-JsonSyntaxError "{`n  `"a`": 1`n  `"b`": 2`n}"
        $e.Line | Should Be 3
        $e.Column | Should Be 3
        $e.Message | Should Match 'запятой'
    }
    It 'лишняя запятая, незакрытая скобка, одинарные кавычки, повтор ключа' {
        (Get-JsonSyntaxError "{`"a`": 1,`n}").Message | Should Match 'лишняя запятая'
        (Get-JsonSyntaxError "{`"a`": [1, 2`n").Message | Should Match 'оборвался'
        (Get-JsonSyntaxError "{`"a`": 'x'}").Message | Should Match 'двойных кавычках'
        $dup = Get-JsonSyntaxError "{`"webGl:renderer`": `"a`",`n`"webgl:renderer`": `"b`"}"
        $dup.Message | Should Match 'повторяется'
        $dup.Line | Should Be 2
    }
    It 'Read-ProfileDocument называет строку ошибки' {
        $p = Join-Path $TestDrive 'bad.json'
        [IO.File]::WriteAllText($p, "{`n  `"config`": {`n    `"a`": 1`n    `"b`": 2`n  }`n}")
        { Read-ProfileDocument $p } | Should Throw 'строка 4'
    }
}
