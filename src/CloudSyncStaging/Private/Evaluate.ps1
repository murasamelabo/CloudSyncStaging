# 属性の式の評価
#
# - source.type が Attribute（属性をそのまま流す）と Constant（定数）は、ローカルで値を決める
# - それ以外（関数）は Graph の parseExpression で評価する。式と入力の組み合わせでキャッシュする
# - %DomainFQDN%、%DomainNetBios% は送る前にドメインの値へ置き換える（parseExpression には値がない）
# - IIF の空の引数は、parseExpression が受け付けないので、目印の文字列にして送り、結果の目印を「値なし」に戻す
# - 多くのユーザーを評価するときは、まだキャッシュにない呼び出しを前もって並列で行う（Invoke-CssParsePrefetch）
# - 差分の評価は、モードによってローカルの評価（シミュレーション）の結果も使う（EvaluationMode.ps1、Simulate.ps1）

$script:CssParseCache = @{}
$script:CssParseCachePath = $null
$script:CssParseCacheDirty = $false
$script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0; Sim = 0 }
$script:CssParsePrefetched = $null
$script:CssModuleManifest = Join-Path (Split-Path $PSScriptRoot -Parent) 'CloudSyncStaging.psd1'
# 並列の数の既定。Zava で 16 本・2,000 回続けて呼んでも 429 は出なかった（2026-12-19）
$script:CssDefaultThrottleLimit = 8
$script:CssNoValueMarker = '__CSS_NO_VALUE__'

# 進み具合の受け皿（Web UI が使う）。ハッシュテーブルを入れると、差分の評価がそこに進み具合を書く
$script:CssProgress = $null

function Update-CssProgress {
    param([hashtable]$Values)
    $p = $script:CssProgress
    if ($null -eq $p) { return }
    foreach ($k in $Values.Keys) { $p[$k] = $Values[$k] }
    $p['Api'] = $script:CssParseStats.Api
    $p['Cache'] = $script:CssParseStats.Cache
    $p['Local'] = $script:CssParseStats.Local
    $p['Sim'] = [int]$script:CssParseStats.Sim
    $p['UpdatedAt'] = (Get-Date).ToString('o')
}

# parseExpression を呼ぶ処理。テストではこれを差し替える
$script:CssParseInvoker = {
    param([string]$Expression, [object[]]$Properties)
    $body = [ordered]@{
        expression                = $Expression
        targetAttributeDefinition = $null
        testInputObject           = [ordered]@{ definition = $null; properties = @($Properties) }
    } | ConvertTo-Json -Depth 10 -Compress
    $res = Invoke-CssGraphRequest -Method POST -Path (Get-CssParseExpressionPath) -Body $body
    Assert-CssGraphOk $res 'parseExpression'
    $b = $res.Body
    [pscustomobject]@{
        Ok     = [bool]($b.parsingSucceeded -and $b.evaluationSucceeded)
        Values = @($b.evaluationResult | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        Error  = if ($b.parsingSucceeded -and $b.evaluationSucceeded) { $null } elseif ($b.error) { "$($b.error.code): $($b.error.message)" } else { Get-CssText '評価に失敗（理由なし）' 'Evaluation failed (no reason given)' }
    }
}
# 並列の呼び出しで、テストの代わりの処理を使っているかを見分けるため、既定の処理を覚えておく
$script:CssDefaultParseInvoker = $script:CssParseInvoker

function Initialize-CssParseCache {
    <# キャッシュをファイルから読む（作業フォルダーの cache/parse-cache.json） #>
    param([string]$Path)
    if ($script:CssParseCachePath -eq $Path) { return }
    $script:CssParseCachePath = $Path
    # Web UI では複数のランスペースで同じ表を使うので、同期をとる表にする
    $script:CssParseCache = [hashtable]::Synchronized(@{})
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        # 日時の形の文字列（DateFromNum の結果など）を日時の値に変えないよう、-DateKind String で読む
        $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        foreach ($k in $data.Keys) { $script:CssParseCache[$k] = [pscustomobject]$data[$k] }
    }
}

function Save-CssParseCache {
    if (-not $script:CssParseCachePath -or -not $script:CssParseCacheDirty) { return }
    $dir = Split-Path $script:CssParseCachePath -Parent
    if ($dir) { $null = New-Item -ItemType Directory -Force -Path $dir }
    # 書き出しのあいだは、ほかのランスペース（Web UI）が表を変えないようにする
    $lock = $script:CssParseCache.SyncRoot
    [System.Threading.Monitor]::Enter($lock)
    try { $script:CssParseCache | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $script:CssParseCachePath -Encoding utf8 }
    finally { [System.Threading.Monitor]::Exit($lock) }
    $script:CssParseCacheDirty = $false
}

$script:CssExpressionVariables = @('DomainFQDN', 'DomainNetBios')

function Get-CssVariableValue {
    <# 変数（DomainFQDN、DomainNetBios）の値 #>
    param([string]$Name, $Domain)
    $v = switch ($Name) {
        'DomainFQDN' { if ($Domain) { $Domain.Fqdn } }
        'DomainNetBios' { if ($Domain) { $Domain.NetBiosName } }
    }
    if (-not $v) { throw (Get-CssText "変数 %$Name% の値がありません（AD のドメインの情報が要ります）" "No value for the variable %$Name% (the AD domain information is required)") }
    $v
}

function Resolve-CssExpressionVariable {
    <# 式の %DomainFQDN% と %DomainNetBios% をドメインの値（文字列の定数）に置き換える #>
    param([string]$Expression, $Domain)
    $out = $Expression
    foreach ($name in $script:CssExpressionVariables) {
        if ($out -match "%$name%") { $out = $out -replace "%$name%", ('"' + (Get-CssVariableValue $name $Domain) + '"') }
    }
    $out
}

function Get-CssExpressionInput {
    <# 式が参照する属性だけを、parseExpression の testInputObject.properties の形にする（値のない属性は入れない） #>
    param([string[]]$AttributeNames, $AdObject)
    foreach ($name in ($AttributeNames | Sort-Object -Unique)) {
        $vals = @(Get-CssAdValue $AdObject $name)
        if ($vals.Count -eq 0) { continue }
        # objectSid は、AD の読み取りで S-1-… の文字列にしている。同期のエージェントは式にバイナリを渡す（StringFromSID の引数）ので、
        # parseExpression にも Base64 のバイナリで渡す（S-1-… の文字列を渡すと、StringFromSID は値なしを返す。2026-12-19 Zava で確認）
        if ($name -eq 'objectSid') { $vals = @($vals | ForEach-Object { $b = ConvertTo-CssSidBase64 "$_"; if ($b) { $b } else { $_ } }) }
        if ($vals.Count -gt 1 -or $name -in 'proxyAddresses', 'memberOf', 'member', 'objectClass', 'otherTelephone', 'otherMobile', 'url', 'postOfficeBox') {
            [ordered]@{ key = $name; 'value@odata.type' = '#Collection(String)'; value = @($vals) }
        }
        else {
            [ordered]@{ key = $name; value = $vals[0] }
        }
    }
}

function Get-CssCacheKey {
    param([string]$Expression, [object[]]$Properties)
    $text = $Expression + "`n" + (@($Properties) | ConvertTo-Json -Depth 5 -Compress)
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text))
    [Convert]::ToHexString($hash)
}

function Resolve-CssErrorFunctionResult {
    <#
    .SYNOPSIS
        Error 関数が選ばれた評価の結果を、エラーにする。
        parseExpression は Error("…") を評価すると、失敗にせず、呼び出しごとに違う GUID を値として返す（2026-12-18 Zava で確認）。
        式に Error( があり、結果が入力の値にない GUID 1 つなら、Error 関数が選ばれたとみなす（同期では、そのオブジェクトはエラーになる）
    #>
    param([Parameter(Mandatory)][string]$Expression, [object[]]$Properties, [Parameter(Mandatory)]$Result)
    if (-not $Result.Ok -or @($Result.Values).Count -ne 1) { return $Result }
    $noStrings = [regex]::Replace($Expression, '"(?:[^"\\]|\\.)*"', '""')
    if ($noStrings -notmatch '(?<![A-Za-z0-9_])Error\s*\(') { return $Result }
    $v = "$(@($Result.Values)[0])"
    if ($v -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { return $Result }
    foreach ($p in @($Properties)) { if (@($p.value) -contains $v) { return $Result } }
    $messages = @([regex]::Matches($Expression, '(?<![A-Za-z0-9_])Error\s*\(\s*"((?:[^"\\]|\\.)*)"\s*\)') | ForEach-Object { $_.Groups[1].Value -replace '\\(.)', '$1' } | Sort-Object -Unique)
    $msg = if ($messages.Count -eq 1) { Get-CssText "Error 関数が選ばれました: $($messages[0])" "The Error function was selected: $($messages[0])" } else { Get-CssText 'Error 関数が選ばれました' 'The Error function was selected' }
    [pscustomobject]@{ Ok = $false; Values = @(); Error = (Get-CssText "$msg（同期では、このオブジェクトはエラーになり、同期されません）" "$msg (sync fails for this object, and it is not synced)"); By = $Result.By }
}

function Invoke-CssMappingEvaluation {
    <#
    .SYNOPSIS
        マッピング 1 件を AD のオブジェクト 1 件について評価する。
        戻り値: Values（文字列の配列）、Ok、Error、By（local / cache / api）、NoFlow（IgnoreFlowIfNullOrEmpty で流れない）
    #>
    param([Parameter(Mandatory)]$Mapping, [Parameter(Mandatory)]$AdObject, $Domain)
    $result = $null
    if ($Mapping.Type -eq 'Attribute' -and -not $Mapping.Merged) {
        $script:CssParseStats.Local++
        $result = [pscustomobject]@{ Ok = $true; Values = @(Get-CssAdValue $AdObject $Mapping.Name); Error = $null; By = 'local' }
    }
    elseif ($Mapping.Type -eq 'Constant' -and -not $Mapping.Merged) {
        # 変数（%DomainFQDN% など）は Constant として保存されている
        $script:CssParseStats.Local++
        try {
            $value = $Mapping.Name
            if ($value -match '^%([A-Za-z]+)%$') { $value = Get-CssVariableValue $Matches[1] $Domain }
            $result = [pscustomobject]@{ Ok = $true; Values = @($value | Where-Object { $_ -ne '' }); Error = $null; By = 'local' }
        }
        catch { $result = [pscustomobject]@{ Ok = $false; Values = @(); Error = $_.Exception.Message; By = 'local' } }
    }
    else {
        $req = Get-CssParseRequest -Mapping $Mapping -AdObject $AdObject -Domain $Domain
        if ($req.Error) { return [pscustomobject]@{ Ok = $false; Values = @(); Error = $req.Error; By = 'local'; NoFlow = $false; Note = $null } }
        $result = Get-CssParseResult $req
        $note = $null
        if ($req.Rewritten) {
            $result = Resolve-CssNoValueResult $result
            $note = if ($req.Nested) {
                Get-CssText 'IIF の空の引数（値なし）は parseExpression が受け付けないため、目印の文字列か、入力に渡さない属性（ほかの関数の中にあるとき）に置き換えて評価した' 'parseExpression does not accept empty IIF arguments (no value), so the tool replaced them with a marker string, or with an attribute that is not passed as input (inside other functions), for the evaluation'
            }
            else { Get-CssText 'IIF の空の引数（値なし）は parseExpression が受け付けないため、目印の文字列に置き換えて評価した' 'parseExpression does not accept empty IIF arguments (no value), so the tool replaced them with a marker string for the evaluation' }
        }
        $result = Resolve-CssErrorFunctionResult -Expression $req.Expression -Properties $req.Properties -Result $result
        $result | Add-Member -NotePropertyName Note -NotePropertyValue $note -Force
    }
    if (-not $result.PSObject.Properties['Note']) { $result | Add-Member -NotePropertyName Note -NotePropertyValue $null }
    $noFlow = $false
    if ($result.Ok -and @($result.Values).Count -eq 0) {
        if ($Mapping.DefaultValue) { $result.Values = @($Mapping.DefaultValue) }
        elseif ($Mapping.Expression -match '^\s*IgnoreFlowIfNullOrEmpty\(') { $noFlow = $true }
    }
    $result | Add-Member -NotePropertyName NoFlow -NotePropertyValue $noFlow -PassThru
}

function ConvertTo-CssParseableExpression {
    <#
    .SYNOPSIS
        IIF の空の引数を、目印の文字列（"__CSS_NO_VALUE__"）に置き換える。
        parseExpression は、IIF の 2 番目か 3 番目の引数が空だと ExpressionInvalid（A required parameter is missing）を返す
        （既定の LastPasswordChangeTimestamp の式など。2026-12-18 Zava で確認）。ほかの関数（Join、FormatDateTime など）の空の引数は受け付けるので、そのままにする。
        目印の文字列は、IIF の枝だけを通って式の結果になるときに使う（結果が目印なら値なし）。ほかの関数の引数や IIF の条件の中にあると、
        目印が値として扱われる（Coalesce が次の引数に進まないなど）ので、入力に渡さない属性 [__CSS_NO_VALUE__] にする（値なしになる）。
        戻り値: Expression（送る式）、Rewritten（置き換えたか）、Nested（属性に置き換えたものがあるか）
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Expression)
    $s = $Expression
    $inserts = [System.Collections.Generic.List[object]]::new()
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $i = 0
    while ($i -lt $s.Length) {
        $c = $s[$i]
        if ($c -eq '"') {
            # 文字列の定数は読み飛ばす（\" は文字列の中の引用符）
            $i++
            while ($i -lt $s.Length -and $s[$i] -ne '"') { if ($s[$i] -eq '\') { $i++ }; $i++ }
            $i++
            continue
        }
        if ($c -eq '[') {
            $end = $s.IndexOf(']', $i)
            if ($end -lt 0) { break }
            $i = $end + 1
            continue
        }
        if ($c -eq '(') {
            $j = $i - 1
            while ($j -ge 0 -and [char]::IsWhiteSpace($s[$j])) { $j-- }
            $k = $j
            while ($k -ge 0 -and ([char]::IsLetterOrDigit($s[$k]) -or $s[$k] -eq '_')) { $k-- }
            $name = if ($j -gt $k) { $s.Substring($k + 1, $j - $k) } else { '' }
            $stack.Push([pscustomobject]@{ Name = $name; ArgStart = $i + 1; ArgIndex = 0 })
            $i++
            continue
        }
        if (($c -eq ',' -or $c -eq ')') -and $stack.Count) {
            $top = $stack.Peek()
            $arg = $s.Substring($top.ArgStart, $i - $top.ArgStart)
            if (-not $arg.Trim() -and $top.Name -ieq 'IIF' -and $top.ArgIndex -ge 1) {
                # 外側がすべて IIF の枝（2 番目か 3 番目の引数）なら、目印の文字列。そうでなければ、入力にない属性
                $outer = @($stack)
                $nested = $false
                for ($f = 1; $f -lt $outer.Count; $f++) { if ($outer[$f].Name -ine 'IIF' -or $outer[$f].ArgIndex -lt 1) { $nested = $true; break } }
                $inserts.Add([pscustomobject]@{ Pos = $i; Nested = $nested })
            }
            if ($c -eq ',') { $top.ArgIndex++; $top.ArgStart = $i + 1 } else { $null = $stack.Pop() }
        }
        $i++
    }
    if ($inserts.Count -eq 0) { return [pscustomobject]@{ Expression = $Expression; Rewritten = $false; Nested = $false } }
    $sb = [System.Text.StringBuilder]::new($s)
    foreach ($x in ($inserts | Sort-Object Pos -Descending)) {
        $text = if ($x.Nested) { " [$script:CssNoValueMarker]" } else { " `"$script:CssNoValueMarker`"" }
        $null = $sb.Insert($x.Pos, $text)
    }
    [pscustomobject]@{ Expression = $sb.ToString(); Rewritten = $true; Nested = [bool](@($inserts | Where-Object Nested).Count) }
}

function Resolve-CssNoValueResult {
    <# 目印の文字列（IIF の空の引数）を「値なし」に戻す。目印が値の一部になったときは、評価できないものとする #>
    param([Parameter(Mandatory)]$Result)
    if (-not $Result.Ok) { return $Result }
    $vals = @($Result.Values)
    if (@($vals | Where-Object { "$_" -ne $script:CssNoValueMarker -and "$_".Contains($script:CssNoValueMarker) }).Count) {
        return [pscustomobject]@{ Ok = $false; Values = @(); Error = (Get-CssText 'IIF の空の引数（値なし）がほかの値とつながるため、評価できません' 'Cannot evaluate: an empty IIF argument (no value) is joined with other values'); By = $Result.By }
    }
    [pscustomobject]@{ Ok = $true; Values = @($vals | Where-Object { "$_" -ne $script:CssNoValueMarker }); Error = $null; By = $Result.By }
}

function Get-CssParseRequest {
    <#
    .SYNOPSIS
        関数の式を parseExpression で評価するのに要るもの（送る式、入力、キャッシュのキー）。
        ローカルで値が決まるもの（[属性] だけ、定数だけ）は $null。変数の値がないときは Error に理由を入れる
    #>
    param([Parameter(Mandatory)]$Mapping, [Parameter(Mandatory)]$AdObject, $Domain, [string]$Target)
    if ($Mapping.Type -in 'Attribute', 'Constant' -and -not $Mapping.Merged) { return $null }
    try { $expr = Resolve-CssExpressionVariable -Expression $Mapping.Expression -Domain $Domain }
    catch { return [pscustomobject]@{ Error = $_.Exception.Message } }
    $conv = ConvertTo-CssParseableExpression $expr
    $props = @(Get-CssExpressionInput -AttributeNames $Mapping.Attributes -AdObject $AdObject)
    [pscustomobject]@{
        Expression = $conv.Expression
        Rewritten  = $conv.Rewritten
        Nested     = $conv.Nested
        Properties = $props
        Key        = Get-CssCacheKey -Expression $conv.Expression -Properties $props
        Error      = $null
        Target     = $Target   # 評価のまとめに出す属性名（差分の評価で使う）
    }
}

function Get-CssParseResult {
    <#
    .SYNOPSIS
        parseExpression の結果を、キャッシュ、シミュレーションの結果、API の順に探して得る。戻り値: Ok、Values、Error、By（cache / sim / api）
        前もって並列で呼んだもの（Invoke-CssParsePrefetch）は、最初に使うときに By を api にする（逐次のときと数え方をそろえる）。
        シミュレーションの結果（$script:CssSimTable）は、差分の評価で Sample か Simulate のモードのときだけある（EvaluationMode.ps1）
    #>
    param([Parameter(Mandatory)]$Request)
    $key = $Request.Key
    if ($script:CssParseCache.ContainsKey($key)) {
        $c = $script:CssParseCache[$key]
        $by = 'cache'
        if ($script:CssParsePrefetched -and $script:CssParsePrefetched.Remove($key)) { $by = 'api' }
        else { $script:CssParseStats.Cache++ }
        return [pscustomobject]@{ Ok = [bool]$c.Ok; Values = @($c.Values); Error = $c.Error; By = $by }
    }
    if ($script:CssSimTable) {
        $s = $script:CssSimTable[$key]
        if ($s) {
            $script:CssParseStats.Sim++
            return [pscustomobject]@{ Ok = [bool]$s.Ok; Values = @($s.Values); Error = $s.Error; By = 'sim' }
        }
    }
    Invoke-CssParseApiCall $Request
}

function Invoke-CssParseApiCall {
    <# parseExpression を 1 回呼び、結果をキャッシュに入れる。戻り値: Ok、Values、Error、By（api） #>
    param([Parameter(Mandatory)]$Request)
    $key = $Request.Key
    $script:CssParseStats.Api++
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = & $script:CssParseInvoker $Request.Expression $Request.Properties
    $script:CssParseStats.ApiMs += $sw.ElapsedMilliseconds
    $script:CssParseCache[$key] = [pscustomobject]@{ Ok = $r.Ok; Values = @($r.Values); Error = $r.Error }
    $script:CssParseCacheDirty = $true
    [pscustomobject]@{ Ok = $r.Ok; Values = @($r.Values); Error = $r.Error; By = 'api' }
}

function Get-CssUserParseRequest {
    <#
    .SYNOPSIS
        Invoke-CssUserDiff がユーザー 1 人について parseExpression に送るもの（前もって並列で呼ぶため）。
        Invoke-CssUserDiff と同じく、変更後にスコープに入るユーザーだけ。変更前のマッピングは、変更前もスコープに入るときだけ
    #>
    param([Parameter(Mandatory)]$AdObject, [Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After, [string[]]$Targets, $Domain, $ScopeBefore, $ScopeAfter)
    $sb = if ($ScopeBefore) { $ScopeBefore } else { Test-CssInScope $AdObject $Before }
    $sa = if ($ScopeAfter) { $ScopeAfter } else { Test-CssInScope $AdObject $After }
    if ($null -eq $sb.InScope -or $null -eq $sa.InScope -or -not $sa.InScope) { return }
    foreach ($t in $Targets) {
        if ($sb.InScope -and $Before.Effective.Contains($t)) { Get-CssParseRequest -Mapping $Before.Effective[$t] -AdObject $AdObject -Domain $Domain -Target $t }
        if ($After.Effective.Contains($t)) { Get-CssParseRequest -Mapping $After.Effective[$t] -AdObject $AdObject -Domain $Domain -Target $t }
    }
}

# 並列の呼び出しの作業（ランスペースごとに 1 つ）。キューから取り出して parseExpression を呼び、結果をキューに入れる
$script:CssParseWorker = {
    param($Connection, $InvokerText, $Queue, $Results, $Control, $Language)
    $ErrorActionPreference = 'Stop'
    & (Get-Module CloudSyncStaging) {
        param($Connection, $InvokerText, $Queue, $Results, $Control, $Language)
        $script:CssConnection = $Connection
        # 表示の言語は、呼び出した側と同じにする（警告やエラーの文言）
        if ($Language) { $script:CssLanguage = $Language }
        if ($InvokerText) { $script:CssParseInvoker = [scriptblock]::Create($InvokerText) }
        $item = $null
        while (-not $Control.Stop -and $Queue.TryDequeue([ref]$item)) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $r = & $script:CssParseInvoker $item.Expression $item.Properties
                $Results.Enqueue([pscustomobject]@{ Key = $item.Key; Ok = [bool]$r.Ok; Values = @($r.Values); Error = $r.Error; Ms = $sw.ElapsedMilliseconds; Failure = $null })
            }
            catch {
                $Control.Stop = $true
                $Results.Enqueue([pscustomobject]@{ Key = $item.Key; Ok = $false; Values = @(); Error = $null; Ms = $sw.ElapsedMilliseconds; Failure = $_.Exception.Message })
            }
        }
    } $Connection $InvokerText $Queue $Results $Control $Language
}

function Invoke-CssParsePrefetch {
    <#
    .SYNOPSIS
        まだキャッシュにない parseExpression の呼び出しを、まとめて並列で行い、キャッシュに入れる。
    .DESCRIPTION
        同じ式と入力の組み合わせは 1 回だけ呼ぶ。ThrottleLimit が 1 以下なら何もしない（評価のときに 1 件ずつ呼ぶ）。
        ランスペースごとにこのモジュールを読み込み、接続（トークン）は同じものを使う。429 は各ランスペースで Retry-After に従って再試行する。
        -Append なら、前に呼んだものの記録（最初に使うときに API の結果として数えるもの）を残す。
        戻り値: 呼んだ件数
    #>
    param([object[]]$Requests, [int]$ThrottleLimit = $script:CssDefaultThrottleLimit, [switch]$Append)
    if (-not $Append -or $null -eq $script:CssParsePrefetched) { $script:CssParsePrefetched = [System.Collections.Generic.HashSet[string]]::new() }
    $todo = [ordered]@{}
    foreach ($r in $Requests) {
        if (-not $r -or $r.Error -or $todo.Contains($r.Key) -or $script:CssParseCache.ContainsKey($r.Key)) { continue }
        $todo[$r.Key] = $r
    }
    $n = $todo.Count
    if ($ThrottleLimit -le 1 -or $n -le 1) { return 0 }
    $workers = [math]::Min($ThrottleLimit, $n)
    $queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    foreach ($r in $todo.Values) { $queue.Enqueue([pscustomobject]@{ Key = $r.Key; Expression = $r.Expression; Properties = $r.Properties }) }
    $results = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $control = [hashtable]::Synchronized(@{ Stop = $false })
    $conn = $script:CssConnection
    # トークンの更新を 1 つのランスペースずつにするための鍵
    if ($conn -and -not $conn.PSObject.Properties['Lock']) { $conn | Add-Member -NotePropertyName Lock -NotePropertyValue ([object]::new()) }
    $invokerText = if ([object]::ReferenceEquals($script:CssParseInvoker, $script:CssDefaultParseInvoker)) { $null } else { $script:CssParseInvoker.ToString() }
    $iss = [initialsessionstate]::CreateDefault2()
    $iss.ImportPSModule($script:CssModuleManifest)
    $pool = [runspacefactory]::CreateRunspacePool($iss)
    $null = $pool.SetMinRunspaces(1)
    $null = $pool.SetMaxRunspaces($workers)
    $pool.Open()
    $handles = @(foreach ($w in 1..$workers) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            $null = $ps.AddScript($script:CssParseWorker.ToString()).AddArgument($conn).AddArgument($invokerText).AddArgument($queue).AddArgument($results).AddArgument($control).AddArgument($script:CssLanguage)
            [pscustomobject]@{ PowerShell = $ps; Handle = $ps.BeginInvoke() }
        })
    $done = 0
    $failure = $null
    $phase = Get-CssText "parseExpression を並列で呼んでいます（$workers 本）" "Calling parseExpression in parallel ($workers at a time)"
    try {
        while ($true) {
            $allDone = @($handles | Where-Object { -not $_.Handle.IsCompleted }).Count -eq 0
            $item = $null
            while ($results.TryDequeue([ref]$item)) {
                $done++
                if ($item.Failure) { if (-not $failure) { $failure = $item.Failure }; continue }
                $script:CssParseStats.Api++
                $script:CssParseStats.ApiMs += $item.Ms
                $script:CssParseCache[$item.Key] = [pscustomobject]@{ Ok = $item.Ok; Values = @($item.Values); Error = $item.Error }
                $script:CssParseCacheDirty = $true
                $null = $script:CssParsePrefetched.Add($item.Key)
                if ($done % 100 -eq 0) { Save-CssParseCache }
            }
            Write-Progress -Activity $phase -Status "$done / $n" -PercentComplete ([int](100 * $done / $n))
            Update-CssProgress @{ Phase = $phase; Done = $done; Total = $n; Unit = (Get-CssText '回' 'calls'); Current = $null; AttrTotal = $null; AttrDone = $null }
            if ($allDone) { break }
            Start-Sleep -Milliseconds 200
        }
        foreach ($h in $handles) {
            try { $null = $h.PowerShell.EndInvoke($h.Handle) }
            catch { if (-not $failure) { $failure = $_.Exception.Message } }
            foreach ($e in $h.PowerShell.Streams.Error) { if (-not $failure) { $failure = "$e" } }
        }
        # 再試行の警告（Graph.ps1 の Invoke-CssGraphRequest）を数える。文言は表示の言語で変わるので、日本語と英語のどちらでも数える
        $waits = @($handles | ForEach-Object { $_.PowerShell.Streams.Warning } | Where-Object { $_.Message -match '再試行|retry|retried' }).Count
        if ($waits) { Write-Warning (Get-CssText "parseExpression の並列の呼び出しで、Graph が HTTP 429 などを返し、待って再試行したことが $waits 回ありました" "Retries after HTTP 429 or a similar status from Graph during the parallel parseExpression calls: $waits") }
    }
    finally {
        $control.Stop = $true
        Write-Progress -Activity $phase -Completed
        foreach ($h in $handles) { try { if (-not $h.Handle.IsCompleted) { $h.PowerShell.Stop() } } catch { }; $h.PowerShell.Dispose() }
        $pool.Close()
        $pool.Dispose()
        Save-CssParseCache
    }
    if ($failure) { throw (Get-CssText "parseExpression の呼び出しに失敗しました: $failure" "The parseExpression call failed: $failure") }
    $n
}

function Get-CssSourceAnchor {
    <# ソースアンカー（mS-DS-ConsistencyGuid があればそれ、なければ objectGUID。Base64）。Entra の onPremisesImmutableId と比べる #>
    param($AdObject)
    $c = @(Get-CssAdValue $AdObject 'mS-DS-ConsistencyGuid')
    if ($c.Count) { return $c[0] }
    $g = @(Get-CssAdValue $AdObject 'objectGUID')
    if ($g.Count) { return $g[0] }
    $null
}
