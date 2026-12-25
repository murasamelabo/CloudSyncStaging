# 評価のしかた（評価のモード）。Invoke-CssDiff の -EvaluationMode
#
# - Api: キャッシュにない式と入力の組み合わせを、すべて parseExpression で評価する（今までと同じ）。
#   呼ぶ回数が多いときは、見込みの時間を出し、対象を OU で絞るか、Sample か Simulate を使うよう勧める
# - Sample: すべてをローカルで評価（シミュレーション）し、式ごとに入力の形の違うものを選んで parseExpression でも評価する（サンプル）。
#   サンプルがすべて一致した式は、残りをシミュレーションの値にする。1 つでも違えば、その式はすべて parseExpression で評価する
# - Simulate: シミュレーションの値を使う。式ごとに少しだけ parseExpression でも評価して確かめ（既定 5 件。0 なら API を呼ばない）、
#   違ったものは parseExpression の値を使い、その式を警告する
# どのモードでも、シミュレーションできない式と入力（確かめていない関数など）は parseExpression で評価する。
# 保存した parseExpression の結果（キャッシュ）があれば、シミュレーションより優先して使い、シミュレーションの結果を確かめるのにも使う（API を呼ばない）

$script:CssSimTable = $null   # キャッシュのキー → シミュレーションの結果（差分の評価のあいだだけ持つ）
# 並列の本数ごとの parseExpression の速さ（回/秒）。2026-12-19 に Zava で測った値で、見込みの時間に使う（テナントや時間で変わる）
$script:CssParseRates = @(@(1, 0.5), @(4, 2.4), @(8, 8.7), @(16, 13.1))   # （並列の本数、回/秒）
# この回数より多く parseExpression を呼ぶときは、見込みの時間を警告する
$script:CssApiWarnCalls = 2000
$script:CssDefaultSampleSize = @{ Sample = 20; Simulate = 5 }

function Get-CssParseRate {
    <# 並列の本数での parseExpression の速さの見込み（回/秒。測った値のあいだは直線で補う） #>
    param([int]$ThrottleLimit)
    $pts = $script:CssParseRates
    $t = [math]::Max(1, $ThrottleLimit)
    if ($t -ge $pts[-1][0]) { return $pts[-1][1] }
    for ($i = 1; $i -lt $pts.Count; $i++) {
        $lo = $pts[$i - 1]; $hi = $pts[$i]
        if ($t -le $hi[0]) { return $lo[1] + ($t - $lo[0]) * ($hi[1] - $lo[1]) / ($hi[0] - $lo[0]) }
    }
}

function Format-CssDuration {
    <# 秒を「約 N 分」「約 N 時間」の形にする #>
    param([double]$Seconds)
    if ($Seconds -lt 90) { return (Get-CssText "約 $([math]::Max(1, [math]::Round($Seconds))) 秒" "about $([math]::Max(1, [math]::Round($Seconds))) s") }
    if ($Seconds -lt 5400) { return (Get-CssText "約 $([math]::Round($Seconds / 60)) 分" "about $([math]::Round($Seconds / 60)) min") }
    $h = [math]::Round($Seconds / 3600, 1)
    Get-CssText "約 $h 時間" "about $h h"
}

function Test-CssParseOffline {
    <# parseExpression を呼べないか（サインインしていない。テストで呼び出しを差し替えているときは呼べるものとする） #>
    -not $script:CssConnection -and [object]::ReferenceEquals($script:CssParseInvoker, $script:CssDefaultParseInvoker)
}

function Get-CssSimExpressionInfo {
    <# 式の中の属性名と文字列の定数（サンプルの層を分けるのに使う） #>
    param([string]$Expression)
    $consts = @([regex]::Matches($Expression, '"((?:[^"\\]|\\.)*)"') | ForEach-Object { $_.Groups[1].Value -replace '\\(["\\])', '$1' } |
        Where-Object { $_ -and $_ -ne $script:CssNoValueMarker } | Sort-Object -Unique)
    $noStrings = [regex]::Replace($Expression, '"(?:[^"\\]|\\.)*"', '""')
    $attrs = @([regex]::Matches($noStrings, '\[([^\]]+)\]') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -ne $script:CssNoValueMarker } | Sort-Object -Unique)
    [pscustomobject]@{ Constants = $consts; Attributes = $attrs }
}

function Get-CssSimValueShape {
    <# 値 1 つの形: 長さの段（0、1、2〜3、4〜7、…）、前後の空白、英数字以外、式の定数と同じか含むか #>
    param([string]$Value, [string[]]$Constants)
    $len = $Value.Length
    $bucket = if ($len -eq 0) { 0 } else { [int][math]::Floor([math]::Log($len, 2)) + 1 }
    $flags = ''
    if ($len -and ([char]::IsWhiteSpace($Value[0]) -or [char]::IsWhiteSpace($Value[$len - 1]))) { $flags += 'w' }
    if ($Value -match '[^\x00-\x7F]') { $flags += 'u' }
    if ($Value -match '^-?\d+$') { $flags += 'd' }
    elseif ($Value -match '[^A-Za-z0-9 ]') { $flags += 'p' }
    for ($i = 0; $i -lt $Constants.Count; $i++) {
        $c = $Constants[$i]
        if ([string]::Equals($Value, $c, [StringComparison]::OrdinalIgnoreCase)) { $flags += "=$i"; if ($Value -cne $c) { $flags += 'i' } }
        elseif ($Value.IndexOf($c, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $flags += "~$i" }
    }
    "$bucket$flags"
}

function Get-CssSimSignature {
    <#
    .SYNOPSIS
        サンプルの層。IIF、Switch、Coalesce の通り方、結果の形、入力の属性ごとの形（ない、値の数、長さ、空白、英数字以外、式の定数との関係）
    #>
    param($Request, $Simulated, $Info)
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("t:$($Simulated.Trace)")
    $parts.Add($(if ($Simulated.Ok) { "r:$(@($Simulated.Values).Count)$(if (@($Simulated.Values) -contains '') { 'e' })" } else { 'r:err' }))
    $byKey = @{}
    foreach ($p in @($Request.Properties)) { if ($p) { $byKey[[string]$p['key']] = $p } }
    foreach ($a in $Info.Attributes) {
        $p = $byKey[$a]
        if (-not $p) { $parts.Add("$($a):-"); continue }
        $vals = @($p['value'])
        $shape = if ($p.Contains('value@odata.type')) { "m$([math]::Min(3, $vals.Count)):" } else { '' }
        $shape += (@($vals | Select-Object -First 3 | ForEach-Object { Get-CssSimValueShape "$_" $Info.Constants }) -join ',')
        $parts.Add("$($a):$shape")
    }
    $parts -join '|'
}

function Select-CssSimSample {
    <#
    .SYNOPSIS
        層ごとに散らして、サンプルを選ぶ。まず通り方（IIF などの分かれ方）ごとに 1 件、次に層ごとに 1 件、その後は層を順に回る。
        同じ層では、保存した結果（キャッシュ）があるものを先にする（API を呼ばずに確かめられる）
    #>
    param([object[]]$Items, [int]$Size)
    if ($Size -le 0 -or -not $Items) { return @() }
    $groups = [ordered]@{}
    foreach ($it in $Items) {
        if (-not $groups.Contains($it.Signature)) { $groups[$it.Signature] = [System.Collections.Generic.List[object]]::new() }
        $groups[$it.Signature].Add($it)
    }
    foreach ($k in @($groups.Keys)) { $groups[$k] = [System.Collections.Generic.List[object]]@($groups[$k] | Sort-Object { -not $_.Cached }) }
    $picked = [System.Collections.Generic.List[object]]::new()
    $used = [System.Collections.Generic.HashSet[string]]::new()
    $traces = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($k in $groups.Keys) {
        if ($picked.Count -ge $Size) { break }
        $first = $groups[$k][0]
        if ($traces.Add("$($first.Trace)")) { $picked.Add($first); $null = $used.Add($first.Key) }
    }
    $round = 0
    while ($picked.Count -lt $Size) {
        $added = $false
        foreach ($k in $groups.Keys) {
            if ($picked.Count -ge $Size) { break }
            $g = $groups[$k]
            if ($round -lt $g.Count -and $used.Add($g[$round].Key)) { $picked.Add($g[$round]); $added = $true }
            elseif ($round -lt $g.Count) { $added = $true }
        }
        if (-not $added) { break }
        $round++
    }
    $picked.ToArray()
}

function Invoke-CssParseApiBatch {
    <#
    .SYNOPSIS
        parseExpression の呼び出しをまとめて行い、キャッシュに入れる（並列。並列が 1 なら 1 件ずつ）。
        評価のときに最初に使う結果は、API の結果として数える（Invoke-CssParsePrefetch と同じ数え方）
    #>
    param([object[]]$Requests, [int]$ThrottleLimit)
    $todo = @($Requests | Where-Object { $_ -and -not $script:CssParseCache.ContainsKey($_.Key) })
    if (-not $todo.Count) { return 0 }
    $null = Invoke-CssParsePrefetch -Requests $todo -ThrottleLimit $ThrottleLimit -Append
    $n = 0
    foreach ($r in $todo) {
        if ($script:CssParseCache.ContainsKey($r.Key)) { $n++; continue }
        $null = Invoke-CssParseApiCall $r
        $null = $script:CssParsePrefetched.Add($r.Key)
        $n++
    }
    $n
}

function Invoke-CssEvaluationPlan {
    <#
    .SYNOPSIS
        差分の評価の前に、モードに合わせて parseExpression を呼び、シミュレーションの結果を用意する。
        評価のあいだ、Get-CssParseResult は、キャッシュ → シミュレーションの結果（$script:CssSimTable） → API の順に使う。
        戻り値: 評価のまとめ（結果の JSON の Evaluation）
    #>
    param(
        [object[]]$Requests,
        [ValidateSet('Api', 'Sample', 'Simulate')][string]$Mode = 'Api',
        [int]$SampleSize = -1,
        [int]$ThrottleLimit = $script:CssDefaultThrottleLimit
    )
    if ($SampleSize -lt 0) { $SampleSize = if ($Mode -eq 'Api') { 0 } else { $script:CssDefaultSampleSize[$Mode] } }
    $offline = Test-CssParseOffline
    if ($Mode -eq 'Sample' -and $offline) { throw (Get-CssText 'サンプルを parseExpression で確かめる（-EvaluationMode Sample）には、Connect-CssGraph でのサインインが要ります' 'Checking samples with parseExpression (-EvaluationMode Sample) needs a sign-in with Connect-CssGraph') }
    if ($Mode -eq 'Sample' -and $SampleSize -lt 1) { throw (Get-CssText '-EvaluationMode Sample では、-SampleSize を 1 以上にしてください' 'With -EvaluationMode Sample, set -SampleSize to 1 or more') }
    $script:CssParsePrefetched = [System.Collections.Generic.HashSet[string]]::new()
    $script:CssSimTable = $null
    $warns = [System.Collections.Generic.List[string]]::new()   # 結果の Warnings にも入れる

    # 式ごとに、同じ式と入力の組み合わせを 1 つにまとめる
    $total = 0
    $unique = [ordered]@{}
    $exprs = [ordered]@{}
    foreach ($r in $Requests) {
        if (-not $r -or $r.Error) { continue }
        $total++
        $g = $exprs[$r.Expression]
        if (-not $g) {
            $g = [pscustomobject]@{ Expression = $r.Expression; Targets = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase); Requests = 0; Keys = [System.Collections.Generic.List[string]]::new() }
            $exprs[$r.Expression] = $g
        }
        $g.Requests++
        if ($r.PSObject.Properties['Target'] -and $r.Target) { $null = $g.Targets.Add($r.Target) }
        if (-not $unique.Contains($r.Key)) { $unique[$r.Key] = $r; $g.Keys.Add($r.Key) }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $apiCalls = 0
    $rate = Get-CssParseRate $ThrottleLimit
    if ($Mode -eq 'Api') {
        $todo = @($unique.Values | Where-Object { -not $script:CssParseCache.ContainsKey($_.Key) })
        $estimate = $todo.Count / $rate
        if ($todo.Count -ge $script:CssApiWarnCalls) {
            Add-CssEvaluationWarning $warns (Get-CssText "parseExpression を $(Format-CssCount $todo.Count) 回呼びます（保存した結果にない式と入力の組み合わせ）。並列 $ThrottleLimit 本で$(Format-CssDuration $estimate)かかる見込みです（検証テナントで測った $([math]::Round($rate, 1)) 回/秒から）。対象を OU で絞る（-SearchBase）か、サンプルだけを API で確かめる -EvaluationMode Sample、シミュレーションで出す -EvaluationMode Simulate を検討してください" `
                    "Calling parseExpression $(Format-CssCount $todo.Count) times (expression and input combinations not in the saved results). With $ThrottleLimit in parallel, this is expected to take $(Format-CssDuration $estimate) (from $([math]::Round($rate, 1)) calls/s measured in a test tenant). Consider narrowing the users by OU (-SearchBase), checking only samples with the API (-EvaluationMode Sample), or simulating (-EvaluationMode Simulate)")
        }
        Update-CssProgress @{ Phase = (Get-CssText 'parseExpression を呼んでいます' 'Calling parseExpression') }
        $null = Invoke-CssParsePrefetch -Requests $todo -ThrottleLimit $ThrottleLimit -Append
        foreach ($g in $exprs.Values) {
            $cached = @($g.Keys | Where-Object { $script:CssParseCache.ContainsKey($_) -and -not $script:CssParsePrefetched.Contains($_) }).Count
            $rows.Add([pscustomobject]@{ Targets = @($g.Targets); Expression = (Format-CssSentExpression $g.Expression); Requests = $g.Requests; Unique = $g.Keys.Count; Cached = $cached; Simulated = 0; Api = $g.Keys.Count - $cached; Sampled = 0; Mismatched = 0; Unsupported = 0; Status = $(if ($cached -eq $g.Keys.Count) { 'Cached' } else { 'Api' }); Reasons = @(); Examples = @() })
        }
        return (New-CssEvaluationSummary -Mode $Mode -SampleSize 0 -Offline $offline -Requests $total -Rows $rows -ApiCalls $todo.Count -EstimatedSec ([math]::Round($estimate, 1)) -Warnings $warns)
    }

    # Sample と Simulate: まず全部をシミュレーションする
    $script:CssSimTable = @{}
    $phase = Get-CssText 'ローカルで評価しています（シミュレーション）' 'Evaluating locally (simulation)'
    $done = 0
    $plans = [System.Collections.Generic.List[object]]::new()
    $sampleReqs = [System.Collections.Generic.List[object]]::new()
    foreach ($g in $exprs.Values) {
        $info = Get-CssSimExpressionInfo $g.Expression
        $prog = Get-CssSimProgram $g.Expression
        $items = [System.Collections.Generic.List[object]]::new()
        $unsupported = [System.Collections.Generic.List[object]]::new()
        $reasons = [ordered]@{}
        foreach ($k in $g.Keys) {
            $done++
            if ($done % 500 -eq 0) { Update-CssProgress @{ Phase = $phase; Done = $done; Total = $unique.Count; Unit = (Get-CssText '組' 'combinations'); Current = $null } }
            $req = $unique[$k]
            $sim = if ($prog.Node) { Invoke-CssSimulatedParse -Expression $req.Expression -Properties $req.Properties } else { [pscustomobject]@{ Supported = $false; Reason = $prog.Reason } }
            if (-not $sim.Supported) {
                $unsupported.Add($req)
                if (-not $reasons.Contains($sim.Reason)) { $reasons[$sim.Reason] = 0 }
                $reasons[$sim.Reason]++
                continue
            }
            $cached = $script:CssParseCache.ContainsKey($k)
            if (-not $cached) { $script:CssSimTable[$k] = $sim }
            $items.Add([pscustomobject]@{ Key = $k; Request = $req; Sim = $sim; Cached = $cached; Trace = $sim.Trace; Signature = (Get-CssSimSignature -Request $req -Simulated $sim -Info $info) })
        }
        $samples = @(Select-CssSimSample -Items $items -Size $(if ($offline) { 0 } else { $SampleSize }))
        foreach ($s in $samples) { if (-not $s.Cached) { $sampleReqs.Add($s.Request) } }
        $plans.Add([pscustomobject]@{ Group = $g; Items = $items; Samples = $samples; Unsupported = $unsupported; Reasons = $reasons; Random = [bool]$prog.Random })
    }

    # サンプルと、シミュレーションできないものを parseExpression で評価する（オフラインなら、シミュレーションできないものはエラーにする）
    $apiFirst = @($sampleReqs) + @($plans | ForEach-Object { $_.Unsupported })
    if ($offline) {
        foreach ($p in $plans) {
            foreach ($req in $p.Unsupported) {
                if ($script:CssParseCache.ContainsKey($req.Key)) { continue }
                $why = @($p.Reasons.Keys)[0]
                $script:CssSimTable[$req.Key] = [pscustomobject]@{ Supported = $true; Ok = $false; Values = @(); Error = (Get-CssText "シミュレーションできない式です（$why）。parseExpression で評価するには、Connect-CssGraph でサインインしてください" "This expression can't be simulated ($why). Sign in with Connect-CssGraph to evaluate it with parseExpression"); Trace = $null }
            }
        }
        $apiFirst = @()
    }
    Update-CssProgress @{ Phase = (Get-CssText 'parseExpression で確かめています' 'Checking with parseExpression') }
    $apiCalls += Invoke-CssParseApiBatch -Requests $apiFirst -ThrottleLimit $ThrottleLimit

    # サンプルの結果を比べる
    $apiSecond = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $plans) {
        $mismatch = [System.Collections.Generic.List[object]]::new()
        foreach ($s in $p.Samples) {
            $api = $script:CssParseCache[$s.Key]
            if (-not $api) { continue }
            if (-not (Test-CssSimResultMatch -Simulated $s.Sim -Api $api -Random $p.Random)) { $mismatch.Add([pscustomobject]@{ Item = $s; Api = $api }) }
        }
        $p | Add-Member -NotePropertyName Mismatch -NotePropertyValue $mismatch
        if ($Mode -eq 'Sample' -and $mismatch.Count) {
            # 1 つでも違えば、この式はすべて parseExpression で評価する
            foreach ($it in $p.Items) { if (-not $it.Cached) { $apiSecond.Add($it.Request); $null = $script:CssSimTable.Remove($it.Key) } }
        }
    }
    if ($apiSecond.Count) {
        $estimate = $apiSecond.Count / $rate
        Add-CssEvaluationWarning $warns (Get-CssText "サンプルがシミュレーションと違った式があるので、その式を parseExpression で評価します（$(Format-CssCount $apiSecond.Count) 回。$(Format-CssDuration $estimate)の見込み）" "Some expressions had samples that differ from the simulation, so they are evaluated with parseExpression ($(Format-CssCount $apiSecond.Count) calls, expected to take $(Format-CssDuration $estimate))")
        Update-CssProgress @{ Phase = (Get-CssText 'parseExpression で評価しています' 'Evaluating with parseExpression') }
        $apiCalls += Invoke-CssParseApiBatch -Requests $apiSecond -ThrottleLimit $ThrottleLimit
    }

    foreach ($p in $plans) {
        $g = $p.Group
        $cachedBefore = @($p.Items | Where-Object Cached).Count + @($p.Unsupported | Where-Object { $script:CssParseCache.ContainsKey($_.Key) -and -not $script:CssParsePrefetched.Contains($_.Key) }).Count
        $simulated = @($p.Items | Where-Object { $script:CssSimTable.ContainsKey($_.Key) -and -not $script:CssParseCache.ContainsKey($_.Key) }).Count
        $api = @($g.Keys | Where-Object { $script:CssParsePrefetched.Contains($_) }).Count
        $status = if ($p.Mismatch.Count) { if ($Mode -eq 'Sample') { 'Api' } else { 'Mismatch' } }
        elseif ($p.Items.Count -eq 0) { if ($offline) { 'Unsupported' } else { 'Api' } }
        elseif ($p.Unsupported.Count) { 'Partial' }
        elseif ($simulated -eq 0) { if ($api) { 'Api' } else { 'Cached' } }   # サンプルがすべての組み合わせを覆ったときは、すべて API の値
        elseif (-not $p.Samples.Count) { 'Unverified' }
        else { 'Simulated' }
        $examples = @($p.Mismatch | Select-Object -First 3 | ForEach-Object {
                [pscustomobject]@{
                    Input     = @($_.Item.Request.Properties | ForEach-Object { if ($_.Contains('value@odata.type')) { "$($_['key'])=[$(@($_['value']) -join ', ')]" } else { "$($_['key'])=$($_['value'])" } }) -join '; '
                    Simulated = $(if ($_.Item.Sim.Ok) { @($_.Item.Sim.Values) -join ' | ' } else { Get-CssText "（エラー）$($_.Item.Sim.Error)" "(error) $($_.Item.Sim.Error)" })
                    Api       = $(if ($_.Api.Ok) { @($_.Api.Values) -join ' | ' } else { Get-CssText "（エラー）$($_.Api.Error)" "(error) $($_.Api.Error)" })
                }
            })
        $rows.Add([pscustomobject]@{
                Targets     = @($g.Targets)
                Expression  = (Format-CssSentExpression $g.Expression)
                Requests    = $g.Requests
                Unique      = $g.Keys.Count
                Cached      = $cachedBefore
                Simulated   = $simulated
                Api         = $api
                Sampled     = $p.Samples.Count
                Mismatched  = $p.Mismatch.Count
                Unsupported = $p.Unsupported.Count
                Status      = $status
                Reasons     = @($p.Reasons.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Key)（$($_.Value)）" })
                Examples    = $examples
            })
    }
    $bad = @($rows | Where-Object Status -eq 'Mismatch')
    if ($bad.Count) {
        Add-CssEvaluationWarning $warns (Get-CssText "シミュレーションと parseExpression の結果が違った式が $($bad.Count) 個あります（$(@($bad | ForEach-Object { @($_.Targets) -join '/' }) -join '、')）。違ったサンプルは parseExpression の値を使いましたが、残りはシミュレーションの値です。その式は -EvaluationMode Sample か Api で確かめてください" `
                "$($bad.Count) expressions gave results that differ from parseExpression ($(@($bad | ForEach-Object { @($_.Targets) -join '/' }) -join ', ')). The samples that differed use the parseExpression values, but the rest are simulated. Check those expressions with -EvaluationMode Sample or Api")
    }
    if ($offline -and @($rows | Where-Object Simulated).Count) {
        Add-CssEvaluationWarning $warns (Get-CssText 'サインインしていないので、シミュレーションの結果を parseExpression で確かめていません' 'Not signed in, so the simulated results were not checked with parseExpression')
    }
    New-CssEvaluationSummary -Mode $Mode -SampleSize $SampleSize -Offline $offline -Requests $total -Rows $rows -ApiCalls $apiCalls -EstimatedSec $null -Warnings $warns
}

function Add-CssEvaluationWarning {
    <# 警告を出し、結果の Warnings にも入れる #>
    param([System.Collections.Generic.List[string]]$List, [string]$Text)
    Write-Warning $Text
    $List.Add($Text)
}

function Format-CssSentExpression {
    <# 送った式を、まとめに出す形にする（IIF の空の引数の目印を空に戻す） #>
    param([string]$Expression)
    $Expression.Replace(" `"$script:CssNoValueMarker`"", '').Replace(" [$script:CssNoValueMarker]", '')
}

function New-CssEvaluationSummary {
    param([string]$Mode, [int]$SampleSize, [bool]$Offline, [int]$Requests, $Rows, [int]$ApiCalls, $EstimatedSec, $Warnings)
    $sum = { param($name) [int](@($Rows | ForEach-Object { $_.$name }) | Measure-Object -Sum).Sum }
    [pscustomobject]@{
        Mode         = $Mode
        SampleSize   = $SampleSize
        Offline      = $Offline
        Requests     = $Requests
        Unique       = & $sum 'Unique'
        Cached       = & $sum 'Cached'
        Simulated    = & $sum 'Simulated'
        Api          = $ApiCalls
        Sampled      = & $sum 'Sampled'
        Mismatched   = & $sum 'Mismatched'
        Unsupported  = & $sum 'Unsupported'
        EstimatedSec = $EstimatedSec
        Warnings     = @($Warnings)
        Expressions  = @($Rows | Sort-Object @{ Expression = { switch ($_.Status) { 'Mismatch' { 0 } 'Api' { 1 } 'Partial' { 2 } 'Unsupported' { 3 } default { 4 } } } }, @{ Expression = { -$_.Unique } })
    }
}

function Get-CssEvaluationText {
    <# 評価のまとめの 1 行（CLI の出力） #>
    param($Evaluation)
    $e = $Evaluation
    if (-not $e) { return '' }
    $modeText = switch ($e.Mode) { 'Sample' { Get-CssText "サンプルを API で確かめ、残りはシミュレーション（式ごとに最大 $($e.SampleSize) 件）" "check samples with the API and simulate the rest (up to $($e.SampleSize) per expression)" } 'Simulate' { if ($e.Offline -or $e.SampleSize -eq 0) { Get-CssText 'シミュレーション（API では確かめない）' 'simulation (not checked with the API)' } else { Get-CssText "シミュレーション（式ごとに $($e.SampleSize) 件を API で確かめる）" "simulation ($($e.SampleSize) per expression checked with the API)" } } default { Get-CssText 'すべて API' 'all with the API' } }
    $t = Get-CssText "評価のしかた: $modeText。式と入力の組み合わせ $(Format-CssCount $e.Unique) 組のうち、保存した結果 $(Format-CssCount $e.Cached)、シミュレーション $(Format-CssCount $e.Simulated)、API $(Format-CssCount $e.Api)" `
        "Evaluation: $modeText. Of $(Format-CssCount $e.Unique) expression and input combinations: $(Format-CssCount $e.Cached) from saved results, $(Format-CssCount $e.Simulated) simulated, $(Format-CssCount $e.Api) by API"
    if ($e.Mode -ne 'Api') {
        $t += Get-CssText "。サンプル $(Format-CssCount $e.Sampled) 件のうち違ったもの $($e.Mismatched) 件、シミュレーションできないもの $(Format-CssCount $e.Unsupported) 組" ". $($e.Mismatched) of $(Format-CssCount $e.Sampled) samples differed, $(Format-CssCount $e.Unsupported) combinations can't be simulated"
    }
    $t
}
