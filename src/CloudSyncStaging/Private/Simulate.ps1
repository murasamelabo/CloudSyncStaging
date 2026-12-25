# 属性の式のローカルの評価（シミュレーター）
#
# parseExpression と同じ結果を、API を呼ばずに出す。動きは、検証テナントの parseExpression に送った試験の記録
# （tests/conformance/recorded.json。Learn に書かれていないことも多い）に合わせた。主なもの:
# - 属性名は大文字小文字を区別する。値のない属性は「値なし」で、多くの関数は値なしを返す（Append、Not、InStr など）
# - IIF の条件に値なしがあると、IIF 全体が値なし。条件は文字列が true（大文字小文字は区別しない）のときだけ真。
#   比較は IIF の最初の引数だけで使える。= は大文字小文字を区別しない。> などは、両方が数なら数として比べる
# - IIF と Coalesce は、複数値のときは最初の値だけを返す。Trim、Left などは値ごとに処理する
# - Switch のキーは大文字小文字を区別する。Join は値なしと空の文字列を飛ばす。Split は空の要素を除く
# - NormalizeDiacritics は決まった表で置き換える（ß→ss、ø→oe など。結合文字や仮名の濁点は変えない）
# - FormatDateTime はインバリアント カルチャーで、サーバーのローカル時刻は UTC として動く
# - CDate、DateAdd は M/d/yyyy h:mm:ss tt（UTC）の文字列を返す。日時は .NET の DateTime.Parse（インバリアント、時差がなければ UTC）で読む。
#   DateDiff は差を単位で割って四捨五入する（偶数への丸め。m と yyyy は平均の長さで割る）
# - PCase は、区切りの指定がなければ en-US の小文字にしてから ToTitleCase。指定すれば、区切りの後の文字だけを大文字にする
# - Connect Sync にだけある関数（Right、UCase など）は、parseExpression と同じ「認識されない関数」のエラーにする
# 記録で確かめた形だけを評価する。確かめていない関数や引数の形は「シミュレーションできない」とし、呼び出し側が parseExpression に回す。
# 入力と出力は parseExpression の呼び出し（$script:CssParseInvoker）と同じ: 式（変数と IIF の空の引数を置き換えた後）と入力 → Ok、Values、Error

class CssSimMulti {
    [object[]]$Items
    CssSimMulti([object[]]$Items) { $this.Items = $Items }
}
# シミュレーションできない（parseExpression に回す）
class CssSimUnsupported : System.Exception {
    CssSimUnsupported([string]$Message) : base($Message) { }
}
# parseExpression なら評価に失敗するもの（Ok が false の結果にする）
class CssSimFailure : System.Exception {
    CssSimFailure([string]$Message) : base($Message) { }
}

$script:CssSimInvariant = [cultureinfo]::InvariantCulture
# PCase の大文字と小文字は en-US（トルコ語の İ が i になる。ToLower と ToUpper はインバリアントで、İ は変わらない。記録で確認）
$script:CssSimEnglish = [cultureinfo]::GetCultureInfo('en-US')
$script:CssSimDateStyles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
$script:CssSimAstCache = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new()

# 関数ごとの引数の数（記録で確かめた範囲。ほかの数は parseExpression に回す）
$script:CssSimArity = @{
    append = 2, 2; bitand = 2, 2; cbool = 1, 1; cdate = 1, 1; cstr = 1, 1; coalesce = 1, 64; convertfrombase64 = 1, 2; converttobase64 = 1, 1
    converttoutf8hex = 1, 1; count = 1, 1; dateadd = 3, 3; datediff = 3, 3; datefromnum = 1, 1; dncomponent = 2, 2; error = 1, 1
    formatdatetime = 3, 4; guid = 0, 0; ignoreflowifnullorempty = 1, 1; iif = 3, 3; instr = 2, 4; isnull = 1, 1; isnullorempty = 1, 1
    ispresent = 1, 1; isstring = 1, 1; item = 2, 2; join = 2, 64; left = 2, 2; len = 1, 1; mid = 3, 3; normalizediacritics = 1, 1
    normalizediacriticsbyculture = 2, 2; not = 1, 1; numfromdate = 1, 1; pcase = 1, 2; redact = 1, 1; removeduplicates = 1, 1
    replace = 5, 7; split = 2, 2; stringfromsid = 1, 1; stripspaces = 1, 1; switch = 3, 65; tolower = 1, 2; toupper = 1, 2
    trim = 1, 1; word = 3, 3
}
$script:CssSimEncodings = @{ unicode = [System.Text.Encoding]::Unicode; ascii = [System.Text.Encoding]::ASCII; utf8 = [System.Text.Encoding]::UTF8 }

# parseExpression が「認識されない関数」とした名前（Connect Sync の関数など。大文字小文字は区別しない。記録で確認）
$script:CssSimRejected = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
        'bitor', 'certthumbprint', 'cguid', 'cnum', 'contains', 'convertfromutf8hex', 'cref', 'dncomponentrev', 'escapedncomponent', 'foo', 'instrrev',
        'isbitset', 'isdate', 'isempty', 'isguid', 'isnumber', 'isnumeric', 'itemornull', 'lcase', 'ltrim', 'padleft', 'padright', 'randomnum',
        'replacechars', 'right', 'rtrim', 'stringfromguid', 'ucase'))

# DateAdd と DateDiff の間隔（大文字小文字を区別する。y と w は日。q はエラー。記録で確認）
$script:CssSimIntervals = 'yyyy', 'm', 'd', 'ww', 'h', 'n', 's', 'y', 'w'

# NormalizeDiacritics の置き換えの表（1 文字目が元の文字、残りが置き換え後）。
# U+0080〜U+04FF、U+1D00〜U+1EFF、U+2010〜U+2027、U+2C60〜U+2C7F、U+A720〜U+A7FF、U+AB30〜U+AB6F の全文字を parseExpression に送って作った
# （2026-12-19、2026-12-20 Zava）。表にない文字は変わらない（結合文字も変わらない）
$script:CssSimDiacritics = [System.Collections.Generic.Dictionary[char, string]]::new()
foreach ($pair in (@'
ÀA ÁA ÂA ÃA ÄA ÅA ÆAE ÇC ÈE ÉE ÊE ËE ÌI ÍI ÎI ÏI ÑN ÒO ÓO ÔO ÕO ÖO ØOE ÙU ÚU ÛU ÜU ÝY ßss
àa áa âa ãa äa åa æae çc èe ée êe ëe ìi íi îi ïi ñn òo óo ôo õo öo øoe ùu úu ûu üu ýy ÿy
ĀA āa ĂA ăa ĄA ąa ĆC ćc ČC čc ĎD ďd ĐD đd ĒE ēe ĖE ėe ĘE ęe ĚE ěe ĞG ğg ĨI ĩi ĪI īi İI ıi
ĽL ľl ŁL łl ŃN ńn ŇN ňn ŌO ōo ŐO őo ŘR řr ŚS śs ŞS şs ŠS šs ŤT ťt ŪU ūu ŮU ůu ŰU űu ŸY ŹZ
źz ŻZ żz ŽZ žz ƯU ưu ǕU ǖu ǞA ǟa ǠA ǡa ǢAE ǣae ǬO ǭo ȘS șs ȚT țt ȪO ȫo ȬO ȭo ȰO ȱo ȲY ȳy
ḎD ḏd ḔE ḕe ḖE ḗe ḠG ḡg ḸL ḹl ḺL ḻl ṈN ṉn ṐO ṑo ṒO ṓo ṜR ṝr ṞR ṟr ṮT ṯt ṺU ṻu ẔZ ẕz ẠA ạa
ẢA ảa ẤA ấa ẦA ầa ẨA ẩa ẪA ẫa ẬA ậa ẮA ắa ẰA ằa ẲA ẳa ẴA ẵa ẶA ặa ẸE ẹe ẺE ẻe ẼE ẽe ẾE ếe
ỀE ềe ỂE ểe ỄE ễe ỆE ệe ỈI ỉi ỊI ịi ỌO ọo ỎO ỏo ỐO ốo ỒO ồo ỔO ổo ỖO ỗo ỘO ộo ỚO ớo ỜO ờo
ỞO ởo ỠO ỡo ỢO ợo ỤU ụu ỦU ủu ỨU ứu ỪU ừu ỬU ửu ỮU ữu ỰU ựu ỲY ỳy ỴY ỵy ỶY ỷy ỸY ỹy
'@ -split '\s+')) { if ($pair) { $script:CssSimDiacritics[$pair[0]] = $pair.Substring(1) } }
# NormalizeDiacriticsByCulture の "de" で、NormalizeDiacritics と違う文字（ß→ss などは同じ）
$script:CssSimGerman = [System.Collections.Generic.Dictionary[char, string]]::new()
foreach ($pair in 'äae', 'ÄAe', 'öoe', 'ÖOe', 'üue', 'ÜUe') { $script:CssSimGerman[$pair[0]] = $pair.Substring(1) }

function ConvertTo-CssConformanceInput {
    <# 試験の入力（属性名と値の表。配列は複数値）を、parseExpression の testInputObject.properties の形にする #>
    param([System.Collections.IDictionary]$Inputs)
    if (-not $Inputs) { return }
    foreach ($name in @($Inputs.Keys | Sort-Object)) {
        $v = $Inputs[$name]
        if ($v -is [array]) { [ordered]@{ key = $name; 'value@odata.type' = '#Collection(String)'; value = @($v | ForEach-Object { "$_" }) } }
        elseif ($v -is [bool]) { [ordered]@{ key = $name; value = $v } }
        else { [ordered]@{ key = $name; value = "$v" } }
    }
}

#region 式の解析

function Read-CssSimSpace([hashtable]$St) {
    $s = $St.S
    while ($St.I -lt $s.Length -and [char]::IsWhiteSpace($s[$St.I])) { $St.I++ }
}

function Read-CssSimPrimary([hashtable]$St) {
    Read-CssSimSpace $St
    $s = $St.S
    if ($St.I -ge $s.Length) { throw [CssSimUnsupported]::new('式が途中で終わっています') }
    $c = $s[$St.I]
    if ($c -eq '[') {
        $end = $s.IndexOf(']', $St.I + 1)
        if ($end -lt 0) { throw [CssSimUnsupported]::new('] がありません') }
        $name = $s.Substring($St.I + 1, $end - $St.I - 1)
        $St.I = $end + 1
        return @{ K = 'attr'; N = $name }
    }
    if ($c -eq '"') {
        # \" と \\ だけを置き換える。ほかの \ はそのまま残る（"\n" は \ と n の 2 文字。記録で確認）
        $sb = [System.Text.StringBuilder]::new()
        $i = $St.I + 1
        while ($true) {
            if ($i -ge $s.Length) { throw [CssSimUnsupported]::new('文字列が閉じていません') }
            $ch = $s[$i]
            if ($ch -eq '\' -and $i + 1 -lt $s.Length -and ($s[$i + 1] -eq '"' -or $s[$i + 1] -eq '\')) { $null = $sb.Append($s[$i + 1]); $i += 2; continue }
            if ($ch -eq '"') { break }
            $null = $sb.Append($ch)
            $i++
        }
        $St.I = $i + 1
        return @{ K = 'str'; V = $sb.ToString() }
    }
    $m = [regex]::Match($s.Substring($St.I), '^-?\d+(\.\d+)?')
    if ($m.Success) {
        # 数の定数は、書いたとおりの文字列として扱う（007 は 007。記録で確認）
        $St.I += $m.Length
        return @{ K = 'num'; V = $m.Value }
    }
    $m = [regex]::Match($s.Substring($St.I), '^[A-Za-z_][A-Za-z0-9_]*')
    if (-not $m.Success) { throw [CssSimUnsupported]::new("解釈できない文字があります: $c") }
    $pos = $St.I
    $St.I += $m.Length
    $name = $m.Value
    Read-CssSimSpace $St
    if ($St.I -lt $s.Length -and $s[$St.I] -eq '(') {
        $St.I++
        $args = [System.Collections.Generic.List[object]]::new()
        Read-CssSimSpace $St
        if ($St.I -lt $s.Length -and $s[$St.I] -eq ')') { $St.I++; return @{ K = 'call'; F = $name.ToLowerInvariant(); Name = $name; A = @(); P = $pos } }
        while ($true) {
            Read-CssSimSpace $St
            if ($St.I -lt $s.Length -and ($s[$St.I] -eq ',' -or $s[$St.I] -eq ')')) { $args.Add(@{ K = 'empty' }) }
            else { $args.Add((Read-CssSimArgument $St)) }
            Read-CssSimSpace $St
            if ($St.I -ge $s.Length) { throw [CssSimUnsupported]::new('閉じかっこがありません') }
            if ($s[$St.I] -eq ',') { $St.I++; continue }
            if ($s[$St.I] -eq ')') { $St.I++; break }
            throw [CssSimUnsupported]::new("引数の区切りがありません: $($s[$St.I])")
        }
        return @{ K = 'call'; F = $name.ToLowerInvariant(); Name = $name; A = $args.ToArray(); P = $pos }
    }
    if ($name -ceq 'True') { return @{ K = 'bool'; V = $true } }
    if ($name -ceq 'False') { return @{ K = 'bool'; V = $false } }
    @{ K = 'ident'; N = $name }
}

function Read-CssSimArgument([hashtable]$St) {
    $left = Read-CssSimPrimary $St
    Read-CssSimSpace $St
    $m = [regex]::Match($St.S.Substring($St.I), '^(<>|<=|>=|=|<|>)')
    if (-not $m.Success) { return $left }
    $St.I += $m.Length
    $right = Read-CssSimPrimary $St
    @{ K = 'cmp'; Op = $m.Value; L = $left; R = $right }
}

function Assert-CssSimNode {
    <# 記録で確かめた形だけかを調べる。違えば CssSimUnsupported #>
    param([hashtable]$Node, [bool]$ComparisonAllowed = $false)
    switch ($Node.K) {
        'cmp' {
            if (-not $ComparisonAllowed) { throw [CssSimUnsupported]::new('比較（= など）は IIF の最初の引数でだけ確かめています') }
            foreach ($side in $Node.L, $Node.R) { if ($side.K -in 'cmp', 'empty', 'ident') { throw [CssSimUnsupported]::new('比較の形を確かめていません') }; Assert-CssSimNode $side }
        }
        'ident' { throw [CssSimUnsupported]::new("名前 $($Node.N) は確かめていません") }
        'call' {
            $f = $Node.F
            if (-not $script:CssSimArity.ContainsKey($f)) { throw [CssSimUnsupported]::new("関数 $($Node.Name) はシミュレーションしていません") }
            $min, $max = $script:CssSimArity[$f]
            $n = $Node.A.Count
            if ($n -lt $min -or $n -gt $max) { throw [CssSimUnsupported]::new("関数 $($Node.Name) の引数の数（$n）を確かめていません") }
            for ($i = 0; $i -lt $n; $i++) {
                $a = $Node.A[$i]
                if ($f -eq 'convertfrombase64' -and $i -eq 1 -and $a.K -eq 'ident') {
                    if (-not $script:CssSimEncodings.ContainsKey($a.N.ToLowerInvariant())) { throw [CssSimUnsupported]::new("文字コード $($a.N) は確かめていません") }
                    continue
                }
                if ($a.K -eq 'empty') {
                    # 空の引数は、Replace、FormatDateTime、Switch の既定値、Join の値と、省略できる引数（parseExpression が返す式の形。省略と同じ）でだけ確かめている
                    if (-not (($f -eq 'replace' -and $i -ge 1) -or ($f -eq 'formatdatetime' -and $i -in 1, 2) -or ($f -eq 'switch' -and $i -eq 1) -or ($f -eq 'join' -and $i -ge 1) -or
                            ($f -in 'tolower', 'toupper', 'pcase', 'convertfrombase64' -and $i -eq 1) -or ($f -eq 'instr' -and $i -in 2, 3))) {
                        throw [CssSimUnsupported]::new("関数 $($Node.Name) の空の引数を確かめていません")
                    }
                    continue
                }
                if ($a.K -eq 'call' -and $a.F -eq 'ignoreflowifnullorempty' -and -not (Test-CssSimIgnoreFlowParent $f $i)) {
                    throw [CssSimUnsupported]::new("関数 $($Node.Name) の引数に直に IgnoreFlowIfNullOrEmpty を入れる形は確かめていません")
                }
                Assert-CssSimNode $a ($f -eq 'iif' -and $i -eq 0)
            }
            if ($f -eq 'switch' -and ($n % 2) -eq 0) { foreach ($k in 2..($n - 1)) { if ($Node.A[$k].K -eq 'empty') { throw [CssSimUnsupported]::new('Switch の空のキーと値を確かめていません') } } }
            # InStr の 4 番目（比べ方）は、空のときだけ確かめている（"vbBinaryCompare" などの文字列では値なしになる）
            if ($f -eq 'instr' -and $n -eq 4 -and $Node.A[3].K -ne 'empty') { throw [CssSimUnsupported]::new('InStr の比べ方の引数を確かめていません') }
        }
    }
}

function Test-CssSimIgnoreFlowParent([string]$Function, [int]$Index) {
    <# IgnoreFlowIfNullOrEmpty を直に引数にしてよい位置（記録で確かめたもの。IIF の条件と Switch の source は、値がなければエラー） #>
    switch ($Function) {
        { $_ -in 'join', 'coalesce', 'ispresent', 'trim', 'iif' } { return $true }
        'switch' { return $Index -eq 0 }
    }
    $false
}

function Find-CssSimRejectedCall {
    <#
    .SYNOPSIS
        parseExpression が「認識されない関数」のエラーにする最初の呼び出しを探す。なければ $null。
        parseExpression は、式を左から順に調べ、名前を確かめてから引数を調べ、引数が多すぎればその引数の前で、足りなければ引数の後でエラーにする
        （記録で確認: Trim(Right(…), 2) は Right、Now(Right(…)) は Now、Join(",", Mid([a], 1), Right(…)) は Mid のエラー）。
        認識されない関数の前に、エラーかどうかを決められない形（確かめていない引数の数など）があれば CssSimUnsupported
    #>
    param([hashtable]$Node, [bool]$ComparisonAllowed = $false)
    switch ($Node.K) {
        'cmp' {
            if (-not $ComparisonAllowed) { throw [CssSimUnsupported]::new('比較の形を確かめていません') }
            foreach ($side in $Node.L, $Node.R) { $hit = Find-CssSimRejectedCall $side; if ($hit) { return $hit } }
            return $null
        }
        'ident' { throw [CssSimUnsupported]::new("名前 $($Node.N) は確かめていません") }
        'call' {
            if ($script:CssSimRejected.Contains($Node.F)) { return $Node }
            if (-not $script:CssSimArity.ContainsKey($Node.F)) { throw [CssSimUnsupported]::new("関数 $($Node.Name) の引数の数を確かめていません") }
            $min, $max = $script:CssSimArity[$Node.F]
            for ($i = 0; $i -lt $Node.A.Count; $i++) {
                if ($i -ge $max) { throw [CssSimUnsupported]::new("関数 $($Node.Name) の引数の数（$($Node.A.Count)）を確かめていません") }
                $a = $Node.A[$i]
                if ($a.K -eq 'empty') { continue }
                if ($Node.F -eq 'convertfrombase64' -and $i -eq 1 -and $a.K -eq 'ident') { continue }
                $hit = Find-CssSimRejectedCall $a ($Node.F -eq 'iif' -and $i -eq 0)
                if ($hit) { return $hit }
            }
            if ($Node.A.Count -lt $min) { throw [CssSimUnsupported]::new("関数 $($Node.Name) の引数の数（$($Node.A.Count)）を確かめていません") }
            return $null
        }
    }
    $null
}

function Test-CssSimHasRejected([hashtable]$Node) {
    if ($Node.K -eq 'cmp') { return (Test-CssSimHasRejected $Node.L) -or (Test-CssSimHasRejected $Node.R) }
    if ($Node.K -ne 'call') { return $false }
    if ($script:CssSimRejected.Contains($Node.F)) { return $true }
    foreach ($a in $Node.A) { if (Test-CssSimHasRejected $a) { return $true } }
    $false
}

function Get-CssSimProgram {
    <# 式を解析し、シミュレーションできるかを調べる（式ごとに 1 回）。戻り値: Node（できるとき）、Reason（できないとき） #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Expression)
    $hit = $null
    if ($script:CssSimAstCache.TryGetValue($Expression, [ref]$hit)) { return $hit }
    $prog = try {
        $st = @{ S = $Expression; I = 0 }
        $node = Read-CssSimArgument $st
        Read-CssSimSpace $st
        if ($st.I -lt $Expression.Length) { throw [CssSimUnsupported]::new("式の後ろに余分な文字があります: $($Expression.Substring($st.I))") }
        if ($node.K -eq 'cmp') { throw [CssSimUnsupported]::new('式全体が比較の形は確かめていません') }
        if (Test-CssSimHasRejected $node) {
            $hit = Find-CssSimRejectedCall $node
            if (-not $hit) { throw [CssSimUnsupported]::new('認識されない関数の前の形を確かめていません') }
            $message = "ExpressionInvalid: The name of the function was not recognized. Position $($hit.P), value: '$($hit.Name)'"
            [pscustomobject]@{ Node = @{ K = 'fail'; M = $message }; Reason = $null; Random = $false }
        }
        else {
            Assert-CssSimNode $node
            $random = [regex]::IsMatch(($Expression -replace '"(?:[^"\\]|\\.)*"', '""'), '(?<![A-Za-z0-9_])(Guid|Error)\s*\(', 'IgnoreCase')
            [pscustomobject]@{ Node = $node; Reason = $null; Random = $random }
        }
    }
    catch [CssSimUnsupported] { [pscustomobject]@{ Node = $null; Reason = $_.Exception.Message; Random = $false } }
    $null = $script:CssSimAstCache.TryAdd($Expression, $prog)
    $prog
}

#endregion

#region 値

function ConvertTo-CssSimString($Value) {
    if ($Value -is [string]) { return $Value }
    if ($Value -is [bool]) { if ($Value) { return 'True' }; return 'False' }
    if ($Value -is [datetime]) { return $Value.ToString('o', $script:CssSimInvariant) }
    if ($Value -is [int] -or $Value -is [long]) { return $Value.ToString($script:CssSimInvariant) }
    if ($Value -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値をこの位置で使う形は確かめていません') }
    "$Value"
}

function ConvertTo-CssSimInt($Value) {
    <# 整数にする。できなければ $null（Left の文字数が数でないときなど） #>
    if ($null -eq $Value) { return $null }
    if ($Value -is [int]) { return $Value }
    $s = ConvertTo-CssSimString $Value
    $r = 0
    if ([int]::TryParse($s, [System.Globalization.NumberStyles]::Integer, $script:CssSimInvariant, [ref]$r)) { return $r }
    $null
}

function Get-CssSimSingle($Value) {
    <# IIF と Coalesce の結果: 複数値なら最初の値 #>
    if ($Value -is [CssSimMulti]) { if ($Value.Items.Count) { return $Value.Items[0] }; return $null }
    $Value
}

function Invoke-CssSimMap($Value, [scriptblock]$Body) {
    <# 値ごとに処理する（複数値なら値ごと）。値なしは値なしのまま。$Body の中では $_ が値 #>
    if ($null -eq $Value) { return $null }
    if ($Value -is [CssSimMulti]) {
        $out = [object[]]::new($Value.Items.Count)
        for ($k = 0; $k -lt $out.Length; $k++) { $_ = $Value.Items[$k]; $out[$k] = & $Body }
        return [CssSimMulti]::new($out)
    }
    $_ = $Value
    & $Body
}

function Test-CssSimTrue($Value) {
    if ($Value -is [bool]) { return $Value }
    [string]::Equals((ConvertTo-CssSimString $Value), 'true', [StringComparison]::OrdinalIgnoreCase)
}

#endregion

#region 評価

function Invoke-CssSimNode {
    param([hashtable]$Node, [hashtable]$Ctx)
    switch ($Node.K) {
        'str' { return $Node.V }
        'num' { return $Node.V }
        'bool' { return $Node.V }
        'empty' { return $null }
        'attr' {
            $v = $null
            if ($Ctx.P.TryGetValue($Node.N, [ref]$v)) { return $v }
            return $null
        }
        'call' { return (Invoke-CssSimCall $Node $Ctx) }
        'fail' { throw [CssSimFailure]::new($Node.M) }
    }
    throw [CssSimUnsupported]::new("解釈できない形です: $($Node.K)")
}

function Test-CssSimIgnoredNull([hashtable]$Node, $Value) {
    <# IgnoreFlowIfNullOrEmpty を直に置いて、値がない（IIF の条件、比較、Switch の source ではエラーになる。記録で確認） #>
    $null -eq $Value -and $Node.K -eq 'call' -and $Node.F -eq 'ignoreflowifnullorempty'
}

function Invoke-CssSimCompare {
    <# IIF の条件の比較。どちらかが値なしなら $null #>
    param([hashtable]$Node, [hashtable]$Ctx)
    $l = Invoke-CssSimNode $Node.L $Ctx
    $r = Invoke-CssSimNode $Node.R $Ctx
    if ((Test-CssSimIgnoredNull $Node.L $l) -or (Test-CssSimIgnoredNull $Node.R $r)) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: IIF の比較の IgnoreFlowIfNullOrEmpty に値がありません') }
    if ($null -eq $l -or $null -eq $r) { return $null }
    foreach ($side in 'l', 'r') {
        $v = Get-Variable -Name $side -ValueOnly
        if ($v -is [CssSimMulti]) {
            if ($v.Items.Count -ne 1) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: IIF の比較に複数値が渡されました') }
            Set-Variable -Name $side -Value $v.Items[0]
        }
    }
    $ls = ConvertTo-CssSimString $l
    $rs = ConvertTo-CssSimString $r
    switch ($Node.Op) {
        '=' { return [string]::Equals($ls, $rs, [StringComparison]::OrdinalIgnoreCase) }
        '<>' { return -not [string]::Equals($ls, $rs, [StringComparison]::OrdinalIgnoreCase) }
    }
    $ld = 0.0; $rd = 0.0
    $style = [System.Globalization.NumberStyles]::Float
    if ([double]::TryParse($ls, $style, $script:CssSimInvariant, [ref]$ld) -and [double]::TryParse($rs, $style, $script:CssSimInvariant, [ref]$rd)) { $c = $ld.CompareTo($rd) }
    else {
        # 英数字だけのときは、大文字小文字を区別しない比べ方と並びが同じになる。記号や英字以外の文字の並びは確かめていない
        if ($ls -notmatch '^[A-Za-z0-9]*$' -or $rs -notmatch '^[A-Za-z0-9]*$') { throw [CssSimUnsupported]::new('英数字以外を含む文字列の大小の比較は確かめていません') }
        $c = [string]::Compare($ls, $rs, [StringComparison]::OrdinalIgnoreCase)
    }
    switch ($Node.Op) {
        '>' { return $c -gt 0 }
        '<' { return $c -lt 0 }
        '>=' { return $c -ge 0 }
        '<=' { return $c -le 0 }
    }
}

function Invoke-CssSimCall {
    param([hashtable]$Node, [hashtable]$Ctx)
    $A = $Node.A
    switch ($Node.F) {
        'trim' { return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { (ConvertTo-CssSimString $_).Trim() }) }
        'iif' {
            $c = $A[0]
            $truth = $null
            if ($c.K -eq 'cmp') { $truth = Invoke-CssSimCompare $c $Ctx }
            else {
                $v = Invoke-CssSimNode $c $Ctx
                if (Test-CssSimIgnoredNull $c $v) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: IIF の条件の IgnoreFlowIfNullOrEmpty に値がありません') }
                if ($v -is [CssSimMulti]) {
                    if ($v.Items.Count -ne 1) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: IIF の条件に複数値が渡されました') }
                    $v = $v.Items[0]
                }
                if ($null -ne $v) { $truth = Test-CssSimTrue $v }
            }
            if ($null -eq $truth) { $null = $Ctx.T.Append('i-'); return $null }
            $null = $Ctx.T.Append($(if ($truth) { 'i1' } else { 'i0' }))
            return (Get-CssSimSingle (Invoke-CssSimNode $(if ($truth) { $A[1] } else { $A[2] }) $Ctx))
        }
        'ispresent' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $false }
            if ($v -is [CssSimMulti]) {
                if (@($v.Items | Where-Object { "$_" -ne '' }).Count -eq 0) { throw [CssSimUnsupported]::new('空の値だけの複数値の IsPresent は確かめていません') }
                return $true
            }
            if ($v -is [string]) { return $v -ne '' }
            return $true
        }
        'isnull' { return ($null -eq (Invoke-CssSimNode $A[0] $Ctx)) }
        'isnullorempty' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $true }
            if ($v -is [CssSimMulti]) {
                if (@($v.Items | Where-Object { "$_" -eq '' }).Count) { throw [CssSimUnsupported]::new('空の値を含む複数値の IsNullOrEmpty は確かめていません') }
                return $false
            }
            return ($v -is [string] -and $v -eq '')
        }
        'isstring' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $false }
            return (Invoke-CssSimMap $v { $_ -is [string] -and $_ -ne '' })
        }
        'left' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $n = ConvertTo-CssSimInt (Invoke-CssSimNode $A[1] $Ctx)
            if ($null -eq $n) { return $null }
            return (Invoke-CssSimMap $v { $s = ConvertTo-CssSimString $_; if ($n -eq 0) { '' } elseif ($n -lt 0 -or $n -ge $s.Length) { $s } else { $s.Substring(0, $n) } })
        }
        'mid' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $start = ConvertTo-CssSimInt (Invoke-CssSimNode $A[1] $Ctx)
            $len = ConvertTo-CssSimInt (Invoke-CssSimNode $A[2] $Ctx)
            if ($null -eq $start -or $null -eq $len) { throw [CssSimUnsupported]::new('Mid の位置か文字数が数でない形は確かめていません') }
            if ($start -lt 1) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Parameter 'start' of the function 'Mid' has an invalid value: '$start'") }
            if ($len -lt 1) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Parameter 'length' of the function 'Mid' has an invalid value: '$len'") }
            return (Invoke-CssSimMap $v { $s = ConvertTo-CssSimString $_; if ($start -gt $s.Length) { '' } else { $s.Substring($start - 1, [math]::Min($len, $s.Length - $start + 1)) } })
        }
        'append' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $suffix = Invoke-CssSimNode $A[1] $Ctx
            $sfx = if ($null -eq $suffix) { '' } else { ConvertTo-CssSimString $suffix }
            return (Invoke-CssSimMap $v { (ConvertTo-CssSimString $_) + $sfx })
        }
        'join' {
            $sepValue = Invoke-CssSimNode $A[0] $Ctx
            $sep = if ($null -eq $sepValue) { '' } else { ConvertTo-CssSimString $sepValue }
            $parts = [System.Collections.Generic.List[string]]::new()
            for ($k = 1; $k -lt $A.Count; $k++) {
                $v = Invoke-CssSimNode $A[$k] $Ctx
                if ($null -eq $v) { continue }
                if ($v -is [CssSimMulti]) { foreach ($x in $v.Items) { if ($null -ne $x) { $t = ConvertTo-CssSimString $x; if ($t -ne '') { $parts.Add($t) } } } }
                else { $t = ConvertTo-CssSimString $v; if ($t -ne '') { $parts.Add($t) } }
            }
            return [string]::Join($sep, $parts)
        }
        'coalesce' {
            # parseExpression は Coalesce の引数をすべて評価し、どれかが失敗すると式が失敗する（選ばない引数でも。2026-12-20 Zava の記録）。
            # 通り道には、選んだ引数までの分だけを残す
            $vals = [object[]]::new($A.Count)
            $marks = [int[]]::new($A.Count)
            for ($k = 0; $k -lt $A.Count; $k++) { $vals[$k] = Invoke-CssSimNode $A[$k] $Ctx; $marks[$k] = $Ctx.T.Length }
            for ($k = 0; $k -lt $A.Count; $k++) {
                $v = $vals[$k]
                if ($null -eq $v) { continue }
                if ($v -is [CssSimMulti]) {
                    if ($v.Items.Count -eq 0) { continue }
                    if ("$($v.Items[0])" -eq '') { throw [CssSimUnsupported]::new('最初の値が空の複数値の Coalesce は確かめていません') }
                    $Ctx.T.Length = $marks[$k]
                    $null = $Ctx.T.Append("c$k")
                    return $v.Items[0]
                }
                if ($v -is [string] -and $v -eq '') { continue }
                $Ctx.T.Length = $marks[$k]
                $null = $Ctx.T.Append("c$k")
                return $v
            }
            $null = $Ctx.T.Append('c-')
            return $null
        }
        'switch' {
            if (($A.Count % 2) -ne 0) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Function 'Switch' requires an even number of parameters") }
            $src = Invoke-CssSimNode $A[0] $Ctx
            if (Test-CssSimIgnoredNull $A[0] $src) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Function 'Switch' is missing required parameter 'source'") }
            $items = if ($null -eq $src) { @() } elseif ($src -is [CssSimMulti]) { @($src.Items | ForEach-Object { ConvertTo-CssSimString $_ }) } else { @(ConvertTo-CssSimString $src) }
            # parseExpression は Switch の既定の値、キー、値をすべて評価し、どれかが失敗すると式が失敗する（選ばないものでも。2026-12-20 Zava の記録）。
            # 通り道は、順に調べたときと同じく、一致したキーまでのキーと、選んだ値の分にする
            $vals = [object[]]::new($A.Count)
            $seg = [string[]]::new($A.Count)
            $start = $Ctx.T.Length
            $prev = $start
            for ($k = 1; $k -lt $A.Count; $k++) {
                $vals[$k] = Invoke-CssSimNode $A[$k] $Ctx
                $seg[$k] = $Ctx.T.ToString($prev, $Ctx.T.Length - $prev)
                $prev = $Ctx.T.Length
            }
            $Ctx.T.Length = $start
            # 記録で確かめていない形: 値なしのキー（一致したキーより後ろも）、複数値のソースが別々のキーに当たるもの
            $hit = 0
            for ($k = 2; $k -lt $A.Count; $k += 2) {
                if ($null -eq $vals[$k]) { throw [CssSimUnsupported]::new('Switch のキーが値なしの形は確かめていません') }
                $ks = ConvertTo-CssSimString $vals[$k]
                if (@($items | Where-Object { [string]::Equals($_, $ks, [StringComparison]::Ordinal) }).Count) { $hit++ }
            }
            if ($hit -gt 1 -and $items.Count -gt 1) { throw [CssSimUnsupported]::new('複数値のソースが Switch の別々のキーに当たる形は確かめていません') }
            for ($k = 2; $k -lt $A.Count; $k += 2) {
                $key = $vals[$k]
                $null = $Ctx.T.Append($seg[$k])
                $ks = ConvertTo-CssSimString $key
                foreach ($x in $items) {
                    if ([string]::Equals($x, $ks, [StringComparison]::Ordinal)) {
                        $null = $Ctx.T.Append($seg[$k + 1])
                        $null = $Ctx.T.Append("s$k")
                        $r = $vals[$k + 1]
                        if ($r -is [CssSimMulti]) { throw [CssSimUnsupported]::new('Switch が複数値を返す形は確かめていません') }
                        return $r
                    }
                }
            }
            $null = $Ctx.T.Append($seg[1])
            $null = $Ctx.T.Append('s-')
            $d = $vals[1]
            if ($d -is [CssSimMulti]) { throw [CssSimUnsupported]::new('Switch が複数値を返す形は確かめていません') }
            return $d
        }
        'not' {
            return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { if ($_ -is [bool]) { -not $_ } else { -not [string]::Equals((ConvertTo-CssSimString $_), 'True', [StringComparison]::Ordinal) } })
        }
        'cbool' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $false }
            return (Invoke-CssSimMap $v {
                    if ($_ -is [bool]) { $_ }
                    elseif ($_ -is [int] -or $_ -is [long]) { $_ -ne 0 }
                    else {
                        $s = ConvertTo-CssSimString $_
                        $b = $false; $d = 0.0
                        if ($s -eq '') { $false }
                        elseif ([bool]::TryParse($s, [ref]$b)) { $b }
                        elseif ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float, $script:CssSimInvariant, [ref]$d)) { $d -ne 0 }
                        else { $true }
                    }
                })
        }
        'cstr' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return '' }
            return (Invoke-CssSimMap $v { ConvertTo-CssSimString $_ })
        }
        'bitand' {
            $x = Invoke-CssSimNode $A[0] $Ctx
            $y = Invoke-CssSimNode $A[1] $Ctx
            if ($x -is [CssSimMulti] -or $y -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値の BitAnd は確かめていません') }
            # 32 ビットの整数にできない値は 0（記録で確認。4294967295 も 0 になる）
            $xi = ConvertTo-CssSimInt $x; if ($null -eq $xi) { $xi = 0 }
            $yi = ConvertTo-CssSimInt $y; if ($null -eq $yi) { $yi = 0 }
            return [int]($xi -band $yi)
        }
        'count' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return [int]0 }
            if ($v -is [CssSimMulti]) {
                if (@($v.Items | Where-Object { "$_" -eq '' }).Count) { throw [CssSimUnsupported]::new('空の値を含む複数値の Count は確かめていません') }
                return [int]$v.Items.Count
            }
            if ($v -is [string] -and $v -eq '') { return [int]0 }
            return [int]1
        }
        'item' {
            $idx = ConvertTo-CssSimInt (Invoke-CssSimNode $A[1] $Ctx)
            if ($null -eq $idx) { throw [CssSimUnsupported]::new('Item の位置が数でない形は確かめていません') }
            if ($idx -lt 1) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Item の位置が正しくありません: '$idx'") }
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            if ($v -is [CssSimMulti]) { if ($idx -le $v.Items.Count) { return $v.Items[$idx - 1] }; return $null }
            if ($idx -eq 1) { return $v }
            throw [CssSimUnsupported]::new('単一の値の Item で 2 以上の位置は確かめていません')
        }
        'removeduplicates' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($v -isnot [CssSimMulti]) { return $v }
            $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $out = [System.Collections.Generic.List[object]]::new()
            foreach ($x in $v.Items) { if ($seen.Add((ConvertTo-CssSimString $x))) { $out.Add($x) } }
            return [CssSimMulti]::new($out.ToArray())
        }
        'split' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $dv = Invoke-CssSimNode $A[1] $Ctx
            if ($null -eq $dv) { throw [CssSimUnsupported]::new('Split の区切りが値なしの形は確かめていません') }
            $delim = ConvertTo-CssSimString $dv
            $out = [System.Collections.Generic.List[object]]::new()
            $sources = if ($v -is [CssSimMulti]) { $v.Items } else { @($v) }
            foreach ($x in $sources) {
                $s = ConvertTo-CssSimString $x
                if ($delim -eq '') { if ($s -ne '') { $out.Add($s) }; continue }
                foreach ($p in $s.Split([string[]]@($delim), [StringSplitOptions]::RemoveEmptyEntries)) { $out.Add($p) }
            }
            if ($out.Count -eq 0) { return $null }
            return [CssSimMulti]::new($out.ToArray())
        }
        'ignoreflowifnullorempty' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($v -is [string] -and $v -eq '') { return $null }
            return $v
        }
        'error' { return [guid]::NewGuid().ToString() }
        'guid' { return [guid]::NewGuid().ToString() }
        'replace' { return (Invoke-CssSimReplace $A $Ctx) }
        { $_ -in 'tolower', 'toupper' } {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $culture = $script:CssSimInvariant
            if ($A.Count -ge 2 -and $A[1].K -ne 'empty') {
                $cv = Invoke-CssSimNode $A[1] $Ctx
                if ($null -eq $cv) { throw [CssSimUnsupported]::new('カルチャーが値なしの形は確かめていません') }
                $name = ConvertTo-CssSimString $cv
                if ($name) { try { $culture = [cultureinfo]::GetCultureInfo($name) } catch { $culture = $script:CssSimInvariant } }
            }
            $upper = $Node.F -eq 'toupper'
            return (Invoke-CssSimMap $v { $s = ConvertTo-CssSimString $_; if ($upper) { $s.ToUpper($culture) } else { $s.ToLower($culture) } })
        }
        'stripspaces' { return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { (ConvertTo-CssSimString $_).Replace(' ', '') }) }
        'normalizediacritics' { return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { ConvertTo-CssSimNormalized (ConvertTo-CssSimString $_) }) }
        'word' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $n = ConvertTo-CssSimInt (Invoke-CssSimNode $A[1] $Ctx)
            if ($null -eq $n) { throw [CssSimUnsupported]::new('Word の番号が数でない形は確かめていません') }
            $dv = Invoke-CssSimNode $A[2] $Ctx
            # 区切りが値なしなら値なし、空の文字列なら空白（char.IsWhiteSpace。タブ、改行、全角の空白、NBSP）で分ける（記録で確認）
            if ($null -eq $dv) { return $null }
            $chars = (ConvertTo-CssSimString $dv).ToCharArray()
            return (Invoke-CssSimMap $v {
                    $words = (ConvertTo-CssSimString $_).Split($chars, [StringSplitOptions]::RemoveEmptyEntries)
                    if ($n -lt 1 -or $n -gt $words.Length) { '' } else { $words[$n - 1] }
                })
        }
        'instr' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $mv = Invoke-CssSimNode $A[1] $Ctx
            if ($null -eq $mv) { throw [CssSimUnsupported]::new('InStr の探す文字列が値なしの形は確かめていません') }
            $match = ConvertTo-CssSimString $mv
            if ($match -eq '') { return $null }
            $start = 1
            if ($A.Count -ge 3 -and $A[2].K -ne 'empty') {
                $start = ConvertTo-CssSimInt (Invoke-CssSimNode $A[2] $Ctx)
                if ($null -eq $start) { throw [CssSimUnsupported]::new('InStr の開始位置が数でない形は確かめていません') }
                if ($start -lt 1) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: InStr の開始位置が正しくありません: '$start'") }
            }
            return (Invoke-CssSimMap $v {
                    $s = ConvertTo-CssSimString $_
                    if ($start - 1 -gt $s.Length) { [int]0 } else { [int]($s.IndexOf($match, $start - 1, [StringComparison]::Ordinal) + 1) }
                })
        }
        'datefromnum' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            if ($v -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値の DateFromNum は確かめていません') }
            $s = ConvertTo-CssSimString $v
            $d = 0.0
            # 数は倍精度の小数として読む（記録の 134098596123456789 が …784 になることから）
            if (-not [double]::TryParse($s, [System.Globalization.NumberStyles]::Float, $script:CssSimInvariant, [ref]$d)) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: The mapping function cannot execute for source value $s") }
            $base = [datetime]::new(1601, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            if ($d -ge 9.2233720368547E18 -or $d -le -9.2233720368547E18) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: DateFromNum の値が範囲を超えています: $s") }
            $ticks = [long]$d
            if ($ticks -gt ([datetime]::MaxValue.Ticks - $base.Ticks) -or $ticks -lt (-$base.Ticks)) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: DateFromNum の値が範囲を超えています: $s") }
            return $base.AddTicks($ticks)
        }
        'formatdatetime' {
            if ($A.Count -ne 4) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: FormatDateTime の引数は 4 つです（source、dateTimeStyles、inputFormat、outputFormat）') }
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $styles = if ($A[1].K -eq 'empty') { '' } else { ConvertTo-CssSimString (Invoke-CssSimNode $A[1] $Ctx) }
            $inFmt = if ($A[2].K -eq 'empty') { '' } else { ConvertTo-CssSimString (Invoke-CssSimNode $A[2] $Ctx) }
            $outValue = Invoke-CssSimNode $A[3] $Ctx
            if ($null -eq $outValue) { throw [CssSimUnsupported]::new('FormatDateTime の outputFormat が値なしの形は確かめていません') }
            $outFmt = ConvertTo-CssSimString $outValue
            return (Invoke-CssSimMap $v {
                    if ($_ -is [datetime] -and $inFmt) { throw [CssSimUnsupported]::new('DateFromNum の結果に inputFormat を付けた形は確かめていません') }
                    Format-CssSimDateTime -Source (ConvertTo-CssSimString $_) -Styles $styles -InputFormat $inFmt -OutputFormat $outFmt
                })
        }
        'dncomponent' {
            $n = ConvertTo-CssSimInt (Invoke-CssSimNode $A[1] $Ctx)
            if ($null -eq $n) { throw [CssSimUnsupported]::new('DNComponent の番号が数でない形は確かめていません') }
            if ($n -lt 1) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: DNComponent の番号が正しくありません: '$n'") }
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            if ($v -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値の DNComponent は確かめていません') }
            $parts = (ConvertTo-CssSimString $v).Split(',')
            if ($n -gt $parts.Length) { return '' }
            $kv = $parts[$n - 1].Split('=')
            return $kv[$kv.Length - 1].Trim()
        }
        'stringfromsid' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            if ($v -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値の StringFromSID は確かめていません') }
            return (ConvertFrom-CssSidBase64 (ConvertTo-CssSimString $v))
        }
        'converttobase64' { return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes((ConvertTo-CssSimString $_))) }) }
        'converttoutf8hex' { return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) { [Convert]::ToHexString([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-CssSimString $_))) }) }
        'convertfrombase64' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $enc = [System.Text.Encoding]::Unicode
            if ($A.Count -ge 2 -and $A[1].K -ne 'empty') {
                $name = if ($A[1].K -eq 'ident') { $A[1].N } else { ConvertTo-CssSimString (Invoke-CssSimNode $A[1] $Ctx) }
                $key = "$name".ToLowerInvariant()
                if (-not $script:CssSimEncodings.ContainsKey($key)) { throw [CssSimUnsupported]::new("文字コード $name は確かめていません") }
                $enc = $script:CssSimEncodings[$key]
            }
            return (Invoke-CssSimMap $v {
                    try { $bytes = [Convert]::FromBase64String((ConvertTo-CssSimString $_)) }
                    catch { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: ConvertFromBase64 の値が Base64 ではありません') }
                    $enc.GetString($bytes)
                })
        }
        'len' {
            # 値なしは 0。値ごとに UTF-16 の文字数（絵文字は 2）。数や真偽は文字列にしてから数える（記録で確認）
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return [int]0 }
            return (Invoke-CssSimMap $v { [int](ConvertTo-CssSimString $_).Length })
        }
        # Redact は値を変えない（ログで隠すだけ。記録で確認）
        'redact' { return (Invoke-CssSimNode $A[0] $Ctx) }
        'pcase' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            $seps = ''
            if ($A.Count -ge 2) {
                $sv = Invoke-CssSimNode $A[1] $Ctx
                # 区切りが値なしか空の文字列なら、指定しないときと同じ（記録で確認）
                if ($null -ne $sv) { $seps = ConvertTo-CssSimString $sv }
            }
            if ($seps -match '\p{L}') { throw [CssSimUnsupported]::new('PCase の区切りに文字（英字など）を入れる形は確かめていません') }
            # 空の文字列は値なし（空白だけの文字列はそのまま。記録で確認）
            if ($v -is [string] -and $v -eq '') { return $null }
            if ($v -is [CssSimMulti] -and @($v.Items | Where-Object { "$_" -eq '' }).Count) { throw [CssSimUnsupported]::new('空の値を含む複数値の PCase は確かめていません') }
            return (Invoke-CssSimMap $v { ConvertTo-CssSimProperCase (ConvertTo-CssSimString $_) $seps })
        }
        'normalizediacriticsbyculture' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            $cv = Invoke-CssSimNode $A[1] $Ctx
            # カルチャーが値なしか空ならエラー。"de"（大文字小文字は区別しない）だけがドイツ語の表で、ほかは NormalizeDiacritics と同じ（Learn と記録で確認）
            $culture = if ($null -eq $cv -or $cv -is [CssSimMulti]) { $null } else { ConvertTo-CssSimString $cv }
            if ($null -eq $v) {
                if ($culture) { return $null }
                throw [CssSimUnsupported]::new('source とカルチャーの両方に値がない形は確かめていません')
            }
            if ($cv -is [CssSimMulti]) { throw [CssSimUnsupported]::new('カルチャーが複数値の形は確かめていません') }
            if (-not $culture) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: An error occurred while evaluating this function: 'NormalizeDiacriticsByCulture'") }
            $german = [string]::Equals($culture, 'de', [StringComparison]::OrdinalIgnoreCase)
            return (Invoke-CssSimMap $v { ConvertTo-CssSimNormalized (ConvertTo-CssSimString $_) $german })
        }
        'cdate' {
            $v = Invoke-CssSimNode $A[0] $Ctx
            if ($null -eq $v) { return $null }
            if ($v -is [CssSimMulti]) {
                # 複数値は、空白でない値をすべて読み（読めない値があればエラー）、最後の値を返す（記録で確認）
                $last = $null
                foreach ($x in $v.Items) {
                    if ([string]::IsNullOrWhiteSpace("$x")) { continue }
                    $last = ConvertTo-CssSimCDate $x
                }
                if ($null -eq $last) { throw [CssSimUnsupported]::new('空の値だけの複数値の CDate は確かめていません') }
                return $last
            }
            # 空の文字列と空白だけの文字列は、そのまま返す（記録で確認）
            if ($v -is [string] -and [string]::IsNullOrWhiteSpace($v)) { return $v }
            return (ConvertTo-CssSimCDate $v)
        }
        'numfromdate' {
            return (Invoke-CssSimMap (Invoke-CssSimNode $A[0] $Ctx) {
                    $x = $_
                    $d = ConvertFrom-CssSimDate $x
                    if ($null -eq $d) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: This function has an invalid date parameter: NumFromDate. The invalid value is $(ConvertTo-CssSimString $x).") }
                    if ($d -lt [datetime]::new(1601, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: An error occurred while evaluating this function: 'NumFromDate'") }
                    $d.ToFileTimeUtc().ToString($script:CssSimInvariant)
                })
        }
        'dateadd' {
            $interval = Get-CssSimInterval (Invoke-CssSimNode $A[0] $Ctx)
            $nv = Invoke-CssSimNode $A[1] $Ctx
            $dv = Invoke-CssSimNode $A[2] $Ctx
            if ($nv -is [CssSimMulti]) { throw [CssSimUnsupported]::new('DateAdd の数が複数値の形は確かめていません') }
            $valid = $interval -cin $script:CssSimIntervals
            # 数か日時が値なしなら値なし（記録で確認）
            if ($null -eq $nv -or $null -eq $dv) { if ($valid) { return $null }; throw [CssSimUnsupported]::new('DateAdd の間隔が正しくなく、値もない形は確かめていません') }
            if (-not $valid) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: This function has an invalid date parameter: DateAdd. The invalid value is $interval.") }
            # 数は 32 ビットの整数（前後の空白と + を許す。1.5 や 3000000000 はエラー。記録で確認）
            $ns = ConvertTo-CssSimString $nv
            $n = 0
            if (-not [int]::TryParse($ns, [System.Globalization.NumberStyles]::Integer, $script:CssSimInvariant, [ref]$n)) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: The mapping function cannot execute for source value $ns. Expected Format is Number") }
            $d = Get-CssSimFirstDate $dv
            try {
                $r = switch -CaseSensitive ($interval) {
                    'yyyy' { $d.AddYears($n) } 'm' { $d.AddMonths($n) } 'ww' { $d.AddDays(7.0 * $n) } 'h' { $d.AddHours($n) } 'n' { $d.AddMinutes($n) } 's' { $d.AddSeconds($n) }
                    default { $d.AddDays($n) }
                }
            }
            catch [System.ArgumentOutOfRangeException] { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: An error occurred while evaluating this function: 'DateAdd'") }
            return (Format-CssSimUsDate $r)
        }
        'datediff' {
            $interval = Get-CssSimInterval (Invoke-CssSimNode $A[0] $Ctx)
            $av = Invoke-CssSimNode $A[1] $Ctx
            $bv = Invoke-CssSimNode $A[2] $Ctx
            # 日時が値なしならエラー（記録で確認）
            if ($null -eq $av -or $null -eq $bv) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: An error occurred while evaluating this function: 'DateDiff'") }
            if ($interval -cnotin $script:CssSimIntervals) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Parameter 'interval' of the function 'DateDiff' has an invalid value: '$interval'") }
            $span = (Get-CssSimFirstDate $bv) - (Get-CssSimFirstDate $av)
            return (Get-CssSimDateDiff $interval $span)
        }
    }
    throw [CssSimUnsupported]::new("関数 $($Node.Name) はシミュレーションしていません")
}

function Get-CssSimInterval($Value) {
    if ($null -eq $Value -or $Value -is [CssSimMulti]) { throw [CssSimUnsupported]::new('間隔が値なしか複数値の形は確かめていません') }
    ConvertTo-CssSimString $Value
}

function Get-CssSimFirstDate($Value) {
    <# DateAdd と DateDiff の日時。複数値は最初の値（記録で確認。ほかの値も読めるときだけ）。読めなければエラー #>
    $items = @(if ($Value -is [CssSimMulti]) { $Value.Items } else { $Value })
    if ($items.Count -eq 0) { throw [CssSimUnsupported]::new('値のない複数値の日時は確かめていません') }
    $first = $null
    for ($k = 0; $k -lt $items.Count; $k++) {
        $d = ConvertFrom-CssSimDate $items[$k]
        if ($null -eq $d) {
            if ($k -gt 0) { throw [CssSimUnsupported]::new('2 つ目以降に読めない値がある複数値の日時は確かめていません') }
            throw [CssSimFailure]::new("ExpressionErrorDuringExecution: The mapping function cannot execute for source value $(ConvertTo-CssSimString $items[$k]). Expected Format is DateTime")
        }
        if ($k -eq 0) { $first = $d }
    }
    $first
}

function Get-CssSimDateDiff([string]$Interval, [timespan]$Span) {
    <#
    .SYNOPSIS
        DateDiff の結果。差を単位で割って四捨五入する（偶数への丸め: 2.5 週は 2）。y と w は日（記録で確認）。
        m と yyyy の 1 か月と 1 年の長さは、記録からは 30.39〜30.66 日、363.4〜367.07 日のどこかとしかわからない。
        よく使う長さ（365 日、365.2425 日、365.25 日とその 12 分の 1）のどれでも同じ結果になるときだけ答え、違えば parseExpression に回す
    #>
    $values = switch -CaseSensitive ($Interval) {
        'h' { $Span.TotalHours } 'n' { $Span.TotalMinutes } 's' { $Span.TotalSeconds } 'ww' { $Span.TotalDays / 7 }
        'm' { $Span.TotalDays / (365 / 12); $Span.TotalDays / (365.2425 / 12); $Span.TotalDays / (365.25 / 12) }
        'yyyy' { $Span.TotalDays / 365; $Span.TotalDays / 365.2425; $Span.TotalDays / 365.25 }
        default { $Span.TotalDays }
    }
    $rounded = @($values | ForEach-Object { [long][math]::Round($_) } | Sort-Object -Unique)
    if ($rounded.Count -ne 1) { throw [CssSimUnsupported]::new("DateDiff の $Interval で、1 か月か 1 年の長さで結果が変わる差は確かめていません") }
    $rounded[0]
}

function ConvertFrom-CssSimDate {
    <#
    .SYNOPSIS
        日付の関数の入力を UTC の日時にする。読めなければ $null。
        .NET の DateTime.Parse（インバリアント カルチャー、時差がなければ UTC）と同じ（ISO 8601、M/d/yyyy、December 18, 2025、RFC 1123 などを記録で確認）。
        4 桁の年がない形（時刻だけ、年のない日付）は、今日の日付や今年が入るので、読めるときは確かめていないとする
    #>
    param($Value)
    if ($Value -is [datetime]) { return $Value }
    if ($Value -is [CssSimMulti]) { throw [CssSimUnsupported]::new('複数値の日時をこの位置で使う形は確かめていません') }
    $s = ConvertTo-CssSimString $Value
    $d = [datetime]::MinValue
    if (-not [datetime]::TryParse($s, $script:CssSimInvariant, $script:CssSimDateStyles, [ref]$d)) { return $null }
    if ($s -notmatch '\d{4}') { throw [CssSimUnsupported]::new("年のない日時の形（$s）は確かめていません") }
    $d
}

function ConvertTo-CssSimCDate($Value) {
    $d = ConvertFrom-CssSimDate $Value
    if ($null -eq $d) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: This function has an invalid date parameter: CDate. The invalid value is $(ConvertTo-CssSimString $Value).") }
    Format-CssSimUsDate $d
}

function Format-CssSimUsDate([datetime]$Date) {
    <# CDate と DateAdd の結果の形（Learn: M/d/yyyy h:mm:ss tt。秒より細かい部分は落ちる。記録で確認） #>
    $Date.ToString('M/d/yyyy h:mm:ss tt', $script:CssSimInvariant)
}

function ConvertTo-CssSimProperCase([string]$Text, [string]$Separators) {
    <#
    .SYNOPSIS
        PCase の 1 つの値。区切りの指定がなければ、en-US の小文字にしてから ToTitleCase（Learn と記録で確認。全部大文字の語も変える）。
        指定すれば、先頭と区切りの直後の文字を大文字に、ほかを小文字にする（en-US。ǆ は大文字の Ǆ になる）
    #>
    $en = $script:CssSimEnglish
    if ($Separators -eq '') { return $en.TextInfo.ToTitleCase($Text.ToLower($en)) }
    $chars = $Text.ToCharArray()
    for ($k = 0; $k -lt $chars.Length; $k++) {
        $chars[$k] = if ($k -eq 0 -or $Separators.IndexOf($Text[$k - 1]) -ge 0) { [char]::ToUpper($Text[$k], $en) } else { [char]::ToLower($Text[$k], $en) }
    }
    [string]::new($chars)
}

function Invoke-CssSimReplace {
    <# Replace(source, oldValue, regexPattern, regexGroupName, replacementValue, replacementAttributeName, template) #>
    param([object[]]$A, [hashtable]$Ctx)
    $given = { param($i) $A.Count -gt $i -and $A[$i].K -ne 'empty' }
    if (& $given 5) { return (Invoke-CssSimReplaceFromAttribute $A $Ctx) }
    $v = Invoke-CssSimNode $A[0] $Ctx
    if ($null -eq $v) { return $null }
    if (& $given 1) {
        $old = Invoke-CssSimNode $A[1] $Ctx
        if ($null -eq $old) { throw [CssSimUnsupported]::new('Replace の oldValue が値なしの形は確かめていません') }
        $oldText = ConvertTo-CssSimString $old
        if ($oldText -eq '') { throw [CssSimUnsupported]::new('Replace の oldValue が空の形は確かめていません') }
        $hasRepl = & $given 4
        $hasTemplate = & $given 6
        if ($hasRepl -and $hasTemplate) { throw [CssSimUnsupported]::new('Replace で replacementValue と template の両方を使う形は確かめていません') }
        if ($hasTemplate) {
            $template = Invoke-CssSimNode $A[6] $Ctx
            if ($null -eq $template) { throw [CssSimUnsupported]::new('Replace の template が値なしの形は確かめていません') }
            $tt = ConvertTo-CssSimString $template
            return (Invoke-CssSimMap $v { $tt.Replace($oldText, (ConvertTo-CssSimString $_)) })
        }
        if (-not $hasRepl) { throw [CssSimUnsupported]::new('Replace で oldValue だけを使う形は確かめていません') }
        $repl = Invoke-CssSimNode $A[4] $Ctx
        # replacementValue が値なしなら、結果も値なし（記録で確認）
        if ($null -eq $repl) { return $null }
        $rt = ConvertTo-CssSimString $repl
        return (Invoke-CssSimMap $v { (ConvertTo-CssSimString $_).Replace($oldText, $rt) })
    }
    if (-not (& $given 2)) { throw [CssSimUnsupported]::new('Replace で oldValue も regexPattern もない形は確かめていません') }
    if (-not (& $given 4) -or (& $given 6)) { throw [CssSimUnsupported]::new('この Replace の引数の組み合わせは確かめていません') }
    $pattern = ConvertTo-CssSimString (Invoke-CssSimNode $A[2] $Ctx)
    $repl = Invoke-CssSimNode $A[4] $Ctx
    if ($null -eq $repl) { throw [CssSimUnsupported]::new('Replace の replacementValue が値なしの形は確かめていません') }
    $rt = ConvertTo-CssSimString $repl
    try { $rx = [regex]::new($pattern) }
    catch { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Replace の正規表現が正しくありません: $pattern") }
    if (& $given 3) {
        # regexGroupName と replacementValue: 一致した部分全体を replacementValue にする（記録で確認。グループの部分だけではない）
        if ($rt.Contains('$')) { throw [CssSimUnsupported]::new('regexGroupName と、$ を含む replacementValue の組み合わせは確かめていません') }
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator] { param($m) $rt }
        return (Invoke-CssSimMap $v { $rx.Replace((ConvertTo-CssSimString $_), $evaluator) })
    }
    return (Invoke-CssSimMap $v { $rx.Replace((ConvertTo-CssSimString $_), $rt) })
}

function Invoke-CssSimReplaceFromAttribute {
    <#
    .SYNOPSIS
        Replace の replacementAttributeName（6 番目の引数）。アプリのプロビジョニングの Learn の説明と記録で確かめた動き:
        - regexGroupName か regexPattern がなければ値なし
        - source に空白でない値があれば source をそのまま返す（replacementValue は使わない）
        - なければ、replacementAttributeName の値を属性の名前として（大文字小文字を区別する）、その属性の値に正規表現を当て、
          最初の一致の regexGroupName の部分を返す。一致しない、グループがない、グループが一致に入らないときは、その属性の値をそのまま返す
        - 名前の属性がなければ source をそのまま返す（値なし、空の文字列、空白）。属性の値が空の文字列か複数値ならエラー
    #>
    param([object[]]$A, [hashtable]$Ctx)
    $given = { param($i) $A.Count -gt $i -and $A[$i].K -ne 'empty' }
    if ((& $given 1) -or (& $given 6)) { throw [CssSimUnsupported]::new('Replace の replacementAttributeName と、oldValue か template の組み合わせは確かめていません') }
    $v = Invoke-CssSimNode $A[0] $Ctx
    $items = @(if ($v -is [CssSimMulti]) { $v.Items } elseif ($null -ne $v) { $v })
    $hasValue = @($items | Where-Object { -not [string]::IsNullOrWhiteSpace((ConvertTo-CssSimString $_)) }).Count -gt 0
    if (-not (& $given 3)) { return $null }
    if (-not (& $given 2)) {
        if ($null -eq $v) { return $null }
        throw [CssSimUnsupported]::new('Replace の replacementAttributeName で、regexPattern がなく source に値がある形は確かめていません')
    }
    if ($hasValue) { return $v }
    $nameValue = Invoke-CssSimNode $A[5] $Ctx
    if ($nameValue -is [CssSimMulti]) { throw [CssSimUnsupported]::new('replacementAttributeName が複数値の形は確かめていません') }
    if ($null -eq $nameValue) { return $v }
    $other = $null
    if (-not $Ctx.P.TryGetValue((ConvertTo-CssSimString $nameValue), [ref]$other) -or $null -eq $other) { return $v }
    if ($other -is [CssSimMulti]) { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: replacementAttributeName の属性が複数値です') }
    $text = ConvertTo-CssSimString $other
    if ($text -eq '') { throw [CssSimFailure]::new('ExpressionErrorDuringExecution: replacementAttributeName の属性の値が空です') }
    if ([string]::IsNullOrWhiteSpace($text)) { throw [CssSimUnsupported]::new('replacementAttributeName の属性の値が空白だけの形は確かめていません') }
    $pattern = ConvertTo-CssSimString (Invoke-CssSimNode $A[2] $Ctx)
    $group = ConvertTo-CssSimString (Invoke-CssSimNode $A[3] $Ctx)
    try { $rx = [regex]::new($pattern) }
    catch { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: Replace の正規表現が正しくありません: $pattern") }
    $m = $rx.Match($text)
    if (-not $m.Success -or $rx.GroupNumberFromName($group) -lt 0 -or -not $m.Groups[$group].Success) { return $text }
    if ($m.Groups[$group].Value -eq '') { throw [CssSimUnsupported]::new('regexGroupName の部分が空の一致は確かめていません') }
    $m.Groups[$group].Value
}

function ConvertTo-CssSimNormalized {
    <# NormalizeDiacritics（-German なら NormalizeDiacriticsByCulture の "de"）の 1 つの値 #>
    param([string]$Text, [bool]$German = $false)
    $sb = $null
    for ($k = 0; $k -lt $Text.Length; $k++) {
        $ch = $Text[$k]
        $rep = $null
        if (($German -and $script:CssSimGerman.TryGetValue($ch, [ref]$rep)) -or $script:CssSimDiacritics.TryGetValue($ch, [ref]$rep)) {
            if ($null -eq $sb) { $sb = [System.Text.StringBuilder]::new($Text.Substring(0, $k)) }
            $null = $sb.Append($rep)
        }
        elseif ($null -ne $sb) { $null = $sb.Append($ch) }
    }
    if ($null -eq $sb) { return $Text }
    $sb.ToString()
}

function ConvertFrom-CssSidBase64 {
    <# SID（Base64 のバイナリ）を S-1-… の文字列にする。SID として読めなければ $null（記録で確認） #>
    param([string]$Text)
    try { $b = [Convert]::FromBase64String($Text) } catch { return $null }
    if ($b.Length -lt 8 -or $b[0] -ne 1 -or $b.Length -ne 8 + 4 * $b[1]) { return $null }
    [long]$auth = 0
    for ($k = 2; $k -lt 8; $k++) { $auth = $auth * 256 + $b[$k] }
    if ($auth -ge 4294967296) { throw [CssSimUnsupported]::new('識別子機関が 32 ビットを超える SID は確かめていません') }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("S-1-$auth")
    for ($k = 0; $k -lt $b[1]; $k++) { $parts.Add([BitConverter]::ToUInt32($b, 8 + 4 * $k).ToString($script:CssSimInvariant)) }
    $parts -join '-'
}

function ConvertTo-CssSidBase64 {
    <# S-1-… の文字列を SID のバイナリ（Base64）にする。読めなければ $null #>
    param([string]$Sddl)
    if ($Sddl -notmatch '^S-1-(\d+)((?:-\d+)*)$') { return $null }
    $auth = [long]$Matches[1]
    $subs = @($Matches[2] -split '-' | Where-Object { $_ })
    if ($auth -ge 281474976710656 -or $subs.Count -gt 15) { return $null }
    $b = [byte[]]::new(8 + 4 * $subs.Count)
    $b[0] = 1
    $b[1] = $subs.Count
    for ($k = 7; $k -ge 2; $k--) { $b[$k] = [byte]($auth % 256); $auth = [math]::Floor($auth / 256) }
    for ($k = 0; $k -lt $subs.Count; $k++) {
        $u = [uint32]0
        if (-not [uint32]::TryParse($subs[$k], [ref]$u)) { return $null }
        [BitConverter]::GetBytes($u).CopyTo($b, 8 + 4 * $k)
    }
    [Convert]::ToBase64String($b)
}

function Format-CssSimDateTime {
    <#
    .SYNOPSIS
        FormatDateTime の 1 つの値。インバリアント カルチャーで読み書きし、サーバーのローカル時刻を UTC として扱う
        （記録で確認: AssumeUniversal の結果の K が +00:00、zzz が +00:00）
    #>
    param([string]$Source, [string]$Styles, [string]$InputFormat, [string]$OutputFormat)
    $S = [System.Globalization.DateTimeStyles]
    $st = $S::None
    if ($Styles) {
        $tmp = $S::None
        # 読めない名前は None と同じ（記録で確認）
        if ([Enum]::TryParse([System.Globalization.DateTimeStyles], $Styles, $true, [ref]$tmp)) { $st = $tmp }
    }
    $known = $S::AdjustToUniversal -bor $S::AssumeLocal -bor $S::AssumeUniversal -bor $S::RoundtripKind
    if (($st -band (-bnot $known)) -ne 0) { throw [CssSimUnsupported]::new("dateTimeStyles の $Styles は確かめていません") }
    $adjust = $st.HasFlag($S::AdjustToUniversal)
    $assume = $st.HasFlag($S::AssumeUniversal) -or $st.HasFlag($S::AssumeLocal)
    $roundtrip = $st.HasFlag($S::RoundtripKind)
    if ($roundtrip -and ($adjust -or $assume)) { throw [CssSimUnsupported]::new('RoundtripKind とほかの dateTimeStyles の組み合わせは確かめていません') }
    $p = [datetime]::MinValue
    $ok = if ($InputFormat) { [datetime]::TryParseExact($Source, $InputFormat, $script:CssSimInvariant, $S::RoundtripKind, [ref]$p) }
    else { [datetime]::TryParse($Source, $script:CssSimInvariant, $S::RoundtripKind, [ref]$p) }
    if (-not $ok) { throw [CssSimFailure]::new("ExpressionErrorDuringExecution: FormatDateTime で日時として読めません: $Source") }
    # 時差の付いた入力は、この PC のローカル時刻になっているので、UTC に戻す（サーバーのローカル時刻は UTC）
    $zone = $p.Kind
    $clock = if ($zone -eq [System.DateTimeKind]::Local) { $p.ToUniversalTime() } else { $p }
    $kind = if ($zone -ne [System.DateTimeKind]::Unspecified) {
        if ($roundtrip) { $zone } elseif ($adjust) { [System.DateTimeKind]::Utc } else { [System.DateTimeKind]::Local }
    }
    elseif ($adjust -and $assume) { [System.DateTimeKind]::Utc }
    elseif ($assume -and -not $adjust) { [System.DateTimeKind]::Local }
    else { [System.DateTimeKind]::Unspecified }
    $dt = [datetime]::SpecifyKind($clock, $kind)
    $dt.ToString((ConvertTo-CssSimDateFormat $OutputFormat $kind), $script:CssSimInvariant)
}

function ConvertTo-CssSimDateFormat {
    <# 書式の K と z を、サーバー（UTC）での値の文字列に置き換える。この PC の時差を使わないため #>
    param([string]$Format, [System.DateTimeKind]$Kind)
    $k = switch ($Kind) { 'Utc' { 'Z' } 'Local' { '+00:00' } default { '' } }
    if ($Format.Length -eq 1) {
        if ($Format -cin 'o', 'O') { return "yyyy'-'MM'-'dd'T'HH':'mm':'ss'.'fffffff'$k'" }
        if ($Format -cin 'd', 'D', 'f', 'F', 'g', 'G', 'm', 'M', 'r', 'R', 's', 't', 'T', 'u', 'y', 'Y') { return $Format }
        throw [CssSimUnsupported]::new("書式 $Format は確かめていません")
    }
    if ($Format -eq '') { throw [CssSimUnsupported]::new('空の書式は確かめていません') }
    $sb = [System.Text.StringBuilder]::new()
    $i = 0
    while ($i -lt $Format.Length) {
        $c = $Format[$i]
        if ($c -eq "'" -or $c -eq '"') {
            $j = $Format.IndexOf($c, $i + 1)
            if ($j -lt 0) { throw [CssSimUnsupported]::new('閉じていない引用符のある書式は確かめていません') }
            $null = $sb.Append($Format, $i, $j - $i + 1)
            $i = $j + 1
            continue
        }
        if ($c -eq '\' -and $i + 1 -lt $Format.Length) { $null = $sb.Append($Format, $i, 2); $i += 2; continue }
        if ($c -eq '%') { throw [CssSimUnsupported]::new('% の付いた書式は確かめていません') }
        if ($c -ceq 'K') { if ($k) { $null = $sb.Append("'$k'") }; $i++; continue }
        if ($c -ceq 'z') {
            $n = 0
            while ($i -lt $Format.Length -and $Format[$i] -ceq 'z') { $n++; $i++ }
            $null = $sb.Append($(switch ($n) { 1 { "'+0'" } 2 { "'+00'" } default { "'+00:00'" } }))
            continue
        }
        $null = $sb.Append($c)
        $i++
    }
    $sb.ToString()
}

#endregion

function Invoke-CssSimulatedParse {
    <#
    .SYNOPSIS
        式を入力についてローカルで評価する（parseExpression の代わり）。
        戻り値: Supported（シミュレーションできたか）、Ok、Values、Error、Reason（できないときの理由）、Trace（IIF、Switch、Coalesce の通り方）
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Expression, [object[]]$Properties)
    $prog = Get-CssSimProgram $Expression
    if (-not $prog.Node) { return [pscustomobject]@{ Supported = $false; Ok = $false; Values = @(); Error = $null; Reason = $prog.Reason; Trace = $null } }
    $props = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($p in @($Properties)) {
        if ($null -eq $p) { continue }
        $key = if ($p -is [System.Collections.IDictionary]) { $p['key'] } else { $p.key }
        $val = if ($p -is [System.Collections.IDictionary]) { $p['value'] } else { $p.value }
        $multi = if ($p -is [System.Collections.IDictionary]) { $p.Contains('value@odata.type') } else { $null -ne $p.PSObject.Properties['value@odata.type'] }
        if ($multi -or $val -is [array] -or $val -is [System.Collections.IList]) { $props[$key] = [CssSimMulti]::new([object[]]@($val | ForEach-Object { "$_" })) }
        elseif ($val -is [bool]) { $props[$key] = $val }
        elseif ($null -ne $val) { $props[$key] = "$val" }
    }
    $ctx = @{ P = $props; T = [System.Text.StringBuilder]::new() }
    try {
        $v = Invoke-CssSimNode $prog.Node $ctx
        $values = [System.Collections.Generic.List[string]]::new()
        if ($v -is [CssSimMulti]) { foreach ($x in $v.Items) { if ($null -ne $x) { $values.Add((Repair-CssSimSurrogate (ConvertTo-CssSimString $x))) } } }
        elseif ($null -ne $v) { $values.Add((Repair-CssSimSurrogate (ConvertTo-CssSimString $v))) }
        [pscustomobject]@{ Supported = $true; Ok = $true; Values = $values.ToArray(); Error = $null; Reason = $null; Trace = $ctx.T.ToString() }
    }
    catch [CssSimFailure] { [pscustomobject]@{ Supported = $true; Ok = $false; Values = @(); Error = $_.Exception.Message; Reason = $null; Trace = $ctx.T.ToString() } }
    catch [CssSimUnsupported] { [pscustomobject]@{ Supported = $false; Ok = $false; Values = @(); Error = $null; Reason = $_.Exception.Message; Trace = $null } }
    catch {
        # シミュレーターの不具合は、parseExpression に回す（間違った値を出さない）
        [pscustomobject]@{ Supported = $false; Ok = $false; Values = @(); Error = $null; Reason = "シミュレーターのエラー: $($_.Exception.Message)"; Trace = $null }
    }
}

function Repair-CssSimSurrogate([string]$Text) {
    <# 対になっていないサロゲートは U+FFFD にする（parseExpression の応答と同じ。Left で絵文字を半分にしたときなど） #>
    if ($Text -notmatch '[\uD800-\uDFFF]') { return $Text }
    [regex]::Replace($Text, '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]', [string][char]0xFFFD)
}

function Test-CssSimResultMatch {
    <# シミュレーションの結果と parseExpression の結果が同じか。Guid と Error の値（呼び出しごとに違う GUID）は、どちらも GUID なら同じとする #>
    param($Simulated, $Api, [bool]$Random)
    if ([bool]$Simulated.Ok -ne [bool]$Api.Ok) { return $false }
    if (-not $Api.Ok) { return $true }
    $s = @($Simulated.Values); $a = @($Api.Values)
    if ($s.Count -ne $a.Count) { return $false }
    $guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    for ($k = 0; $k -lt $s.Count; $k++) {
        if ([string]::Equals("$($s[$k])", "$($a[$k])", [StringComparison]::Ordinal)) { continue }
        if ($Random -and ("$($s[$k])" -replace $guid, '<guid>') -ceq ("$($a[$k])" -replace $guid, '<guid>')) { continue }
        return $false
    }
    $true
}
