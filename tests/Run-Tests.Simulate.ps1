# 式のローカルの評価（シミュレーター）と、評価のしかた（Invoke-CssDiff の -EvaluationMode）のテスト
# Run-Tests.ps1 が最後に読み込む。Start-TGroup、Test-It、InModule、Assert-*、$root、$tmp と、
# Run-Tests.ps1 の差分のテストで作ったファイル（$beforePath、$afterPath、$snapPath）、$script:TFakeParse を使う。
# シミュレーターは、tests/conformance/recorded.json（検証テナントの parseExpression に送った試験の結果）と突き合わせる。Graph には触れない。

Start-TGroup '式のシミュレーターと評価のしかた'

$script:TRecorded = Get-Content -LiteralPath (Join-Path $root 'tests/conformance/recorded.json') -Raw | ConvertFrom-Json -AsHashtable -DateKind String

Test-It 'シミュレーター: parseExpression の記録と同じ結果になる（シミュレーションできるものすべて）' {
    $r = InModule {
        param($cases)
        $guid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        $out = @{ Match = 0; Unsupported = 0; Diff = [System.Collections.Generic.List[string]]::new(); UnsupportedDefault = [System.Collections.Generic.List[string]]::new() }
        foreach ($c in $cases) {
            $s = Invoke-CssSimulatedParse -Expression $c.expression -Properties $c.properties
            if (-not $s.Supported) { $out.Unsupported++; if ($c.id -like 'default.*') { $out.UnsupportedDefault.Add($c.id) }; continue }
            $ok = switch ($c.compare) {
                'Any' { $s.Ok -eq $c.ok }
                'Guid' { $s.Ok -and @($s.Values).Count -eq 1 -and $s.Values[0] -match $guid }
                default { ($s.Ok -eq $c.ok) -and (-not $c.ok -or ((@($s.Values) -join "`u{1}") -ceq (@($c.values) -join "`u{1}") -and @($s.Values).Count -eq @($c.values).Count)) }
            }
            if ($ok) { $out.Match++ } else { $out.Diff.Add("$($c.id): $($c.expression) → 記録 $(if ($c.ok) { @($c.values) -join ' | ' } else { "エラー $($c.error)" })、シミュレーション $(if ($s.Ok) { @($s.Values) -join ' | ' } else { "エラー $($s.Error)" })") }
        }
        $out
    } (, @($script:TRecorded.cases))
    Assert-Equal '' ($r.Diff -join "`n") '記録と違うもの'
    Assert-Equal '' ($r.UnsupportedDefault -join ',') '既定のスキーマの式は、すべてシミュレーションできる'
    Assert-True ($r.Match -ge 850) "一致 $($r.Match) 件、シミュレーションしない $($r.Unsupported) 件"
    Assert-True (@($script:TRecorded.cases).Count -ge 898) "記録 $(@($script:TRecorded.cases).Count) 件"
}

Test-It 'シミュレーター: Connect Sync にだけある関数は、parseExpression と同じ文言のエラーにする（位置と、書いたままの名前）' {
    $r = InModule {
        param($cases)
        $out = @{ Count = 0; Diff = [System.Collections.Generic.List[string]]::new() }
        foreach ($c in $cases) {
            if ($c.ok -or "$($c.error)" -notlike '*function was not recognized*') { continue }
            $out.Count++
            $s = Invoke-CssSimulatedParse -Expression $c.expression -Properties $c.properties
            if (-not $s.Supported -or $s.Error -cne $c.error) { $out.Diff.Add("$($c.id): 記録 $($c.error)、シミュレーション $(if ($s.Supported) { $s.Error } else { "なし（$($s.Reason)）" })") }
        }
        $out
    } (, @($script:TRecorded.cases))
    Assert-Equal '' ($r.Diff -join "`n") '文言の違うもの'
    Assert-True ($r.Count -ge 30) "記録 $($r.Count) 件"
    InModule {
        $s = Invoke-CssSimulatedParse -Expression ' Trim(UCase([a]))' -Properties @(@{ key = 'a'; value = 'x' })
        Assert-Equal "True|False|ExpressionInvalid: The name of the function was not recognized. Position 6, value: 'UCase'" "$($s.Supported)|$($s.Ok)|$($s.Error)"
        # 認識されない関数より前に、エラーかどうかを決められない形（ここでは多すぎる引数）があれば parseExpression に回す
        Assert-Equal $false (Invoke-CssSimulatedParse -Expression 'Mid([a], 1, 2, Right([a], 1))' -Properties @()).Supported
    }
}

Test-It 'シミュレーター: 確かめていない関数と形はシミュレーションしない（parseExpression に回す）' {
    InModule {
        $p = @(@{ key = 'a'; value = 'x' }, @{ key = 'b'; value = 'y' })
        foreach ($e in 'Now()', 'Replace([a], "o", , "(?<g>x)", "g", "b", "t")', 'Not([a]="x")', 'ToLower(IgnoreFlowIfNullOrEmpty([a]))', 'IIF([a]>"#", "y", "n")', 'CDate("12:00")', 'Trim([a]', 'Mid([a], 1)', 'PCase([a], "x")',
            'DateDiff("m", "2025-01-01T00:00:00Z", "2025-01-16T05:02:24Z")') {
            $s = Invoke-CssSimulatedParse -Expression $e -Properties $p
            Assert-Equal $false $s.Supported $e
            Assert-True ([bool]$s.Reason) "理由: $e"
        }
        # 確かめた形はシミュレーションする。IIF などの通り方を記録する
        $s = Invoke-CssSimulatedParse -Expression 'IIF(IsPresent([c]), [c], Coalesce([d], [a]))' -Properties $p
        Assert-Equal 'True|x|i0c1' "$($s.Supported)|$(@($s.Values) -join ',')|$($s.Trace)"
        # 実行時の失敗は、parseExpression と同じく評価の失敗にする
        $s = Invoke-CssSimulatedParse -Expression 'Mid([a], 0, 1)' -Properties $p
        Assert-Equal 'True|False' "$($s.Supported)|$($s.Ok)"
        Assert-True ($s.Error -like '*start*') $s.Error
    }
}

Test-It 'シミュレーター: Coalesce と Switch は引数をすべて評価するが、通り道は順に調べたときと同じ（選んだものまで）' {
    InModule {
        foreach ($c in @(
                @('Switch([a], IIF(IsPresent([b]), "d1", "d2"), "k", "v")', @{ a = 'k'; b = 'x' }, 'v|s2'),
                @('Switch([a], IIF(IsPresent([b]), "d1", "d2"), "k", "v")', @{ a = 'k' }, 'v|s2'),
                @('Switch([a], "d", IIF(IsPresent([b]), "k", "j"), "v")', @{ a = 'q'; b = 'x' }, 'd|i1s-'),
                @('Switch([a], "d", IIF(IsPresent([b]), "k", "j"), "v", "z", IIF(IsPresent([b]), "1", "2"))', @{ a = 'z'; b = 'x' }, '1|i1i1s4'),
                @('Coalesce([b], IIF(IsPresent([a]), "x", "y"), IIF(IsPresent([c]), "p", "q"))', @{ a = 'k' }, 'x|i1c1'))) {
            $p = @(foreach ($k in $c[1].Keys) { @{ key = $k; value = $c[1][$k] } })
            $s = Invoke-CssSimulatedParse -Expression $c[0] -Properties $p
            Assert-Equal $c[2] "$(@($s.Values) -join ',')|$($s.Trace)" $c[0]
        }
        # 記録で確かめていない形はシミュレーションしない
        $p = @(@{ key = 'a'; value = 'zz' }, @{ key = 'm'; value = @('y', 'x') })
        foreach ($e in 'Switch([a], "d", "zz", "v", [b], "w")', 'Switch([m], "def", "x", "X", "y", "Y")') {
            $s = Invoke-CssSimulatedParse -Expression $e -Properties $p
            Assert-Equal $false $s.Supported $e
        }
    }
}

Test-It 'シミュレーター: Error と Guid の値は GUID。結果の比べ方は GUID どうしを同じとする' {
    InModule {
        $s = Invoke-CssSimulatedParse -Expression 'IIF(IsPresent([a]), Error("x"), "ok")' -Properties @(@{ key = 'a'; value = 'v' })
        Assert-True ($s.Values[0] -match '^[0-9a-f-]{36}$') "$($s.Values)"
        $api = [pscustomobject]@{ Ok = $true; Values = @([guid]::NewGuid().ToString()) }
        Assert-True (Test-CssSimResultMatch -Simulated $s -Api $api -Random $true)
        Assert-True (-not (Test-CssSimResultMatch -Simulated $s -Api $api -Random $false)) 'Error と Guid のない式は、文字どおりに比べる'
        Assert-True (-not (Test-CssSimResultMatch -Simulated ([pscustomobject]@{ Ok = $true; Values = @('a') }) -Api ([pscustomobject]@{ Ok = $true; Values = @('A') }) -Random $false)) '大文字小文字を区別する'
    }
}

Test-It 'objectSid は、式には SID のバイナリ（Base64）で渡す' {
    InModule {
        Assert-Equal 'AQEAAAAAAAUSAAAA' (ConvertTo-CssSidBase64 'S-1-5-18')
        $b = ConvertTo-CssSidBase64 'S-1-5-21-1-2-3-1001'
        Assert-Equal 'S-1-5-21-1-2-3-1001' (ConvertFrom-CssSidBase64 $b)
        Assert-Equal $null (ConvertTo-CssSidBase64 'not-a-sid')
        $props = @(Get-CssExpressionInput -AttributeNames 'objectSid' -AdObject ([pscustomobject]@{ Attributes = @{ objectSid = 'S-1-5-21-1-2-3-1001' } }))
        Assert-Equal $b $props[0].value
        $s = Invoke-CssSimulatedParse -Expression 'StringFromSID([objectSid])' -Properties $props
        Assert-Equal 'S-1-5-21-1-2-3-1001' (@($s.Values) -join ',')
    }
}

# 差分の行を比べる形にする（評価のしかたが違っても、同じになるべきもの）
function Get-TDiffRows($Result) {
    (@($Result.Users | Sort-Object SamAccountName | ForEach-Object {
                $u = $_
                @($u.Attributes | Sort-Object Target | ForEach-Object { "$($u.SamAccountName)/$($_.Target)=$($_.Status)|$(@($_.Before) -join ',')|$(@($_.After) -join ',')|$([bool]$_.BeforeError)|$([bool]$_.AfterError)" })
            })) -join "`n"
}
function Invoke-TModeDiff([string]$Name, [hashtable]$Extra) {
    $w = Join-Path $tmp "mode-$Name"
    if (Test-Path -LiteralPath $w) { Remove-Item -LiteralPath $w -Recurse -Force }
    $p = @{ BeforeSchemaPath = $beforePath; AfterSchemaPath = $afterPath; AdSnapshotPath = $snapPath; WorkspacePath = $w; SkipEntra = $true; ThrottleLimit = 1; IncludeUnchanged = $true; WarningAction = 'SilentlyContinue' }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    Invoke-CssDiff @p 6>$null
}
# 模擬の parseExpression: Department の変更後の式（(staged) を付ける）だけ、違う値を返す
$script:TLyingParse = { param([string]$Expression, [object[]]$Properties) if ($Expression -like '*(staged)*') { return [pscustomobject]@{ Ok = $true; Values = @('LIE'); Error = $null } }; & $script:TFakeParse $Expression $Properties }

Test-It '評価のしかた: Sample と Simulate は、parseExpression と同じ結果なら Api と同じ差分になる' {
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
    $api = Invoke-TModeDiff 'api' @{}
    $sample = Invoke-TModeDiff 'sample' @{ EvaluationMode = 'Sample'; SampleSize = 1 }
    $sim = Invoke-TModeDiff 'sim' @{ EvaluationMode = 'Simulate'; SampleSize = 1 }
    $expect = Get-TDiffRows $api
    Assert-Equal $expect (Get-TDiffRows $sample) 'Sample'
    Assert-Equal $expect (Get-TDiffRows $sim) 'Simulate'
    Assert-Equal 'Api' $api.Evaluation.Mode
    Assert-Equal 'Sample|1' "$($sample.Evaluation.Mode)|$($sample.Evaluation.SampleSize)"
    # Department の式はシミュレーションした（サンプルは 1 件ずつ）。Title は確かめていない関数（Upper）があるので API
    $dept = @($sample.Evaluation.Expressions | Where-Object { @($_.Targets) -contains 'Department' })
    Assert-Equal 2 $dept.Count '変更前と変更後の式'
    foreach ($d in $dept) { Assert-Equal 'Simulated|1|0' "$($d.Status)|$($d.Sampled)|$($d.Mismatched)" $d.Expression }
    Assert-True (@($dept | Where-Object { $_.Simulated -ge 1 }).Count -eq 2) 'サンプルのほかはシミュレーション'
    $title = @($sample.Evaluation.Expressions | Where-Object { @($_.Targets) -contains 'Title' -and $_.Expression -like '*Upper*' })[0]
    Assert-Equal 'Api|0' "$($title.Status)|$($title.Simulated)"
    Assert-True (@($title.Reasons) -like '*Upper*') (@($title.Reasons) -join ' / ')
    Assert-True ($sample.Summary.Simulated -gt 0 -and $sample.Summary.Api -lt $api.Summary.Api) "API $($sample.Summary.Api) 回（Api では $($api.Summary.Api) 回）、シミュレーション $($sample.Summary.Simulated) 回"
    $j = Get-Content -LiteralPath $sample.JsonPath -Raw | ConvertFrom-Json
    Assert-Equal 'Sample' $j.Evaluation.Mode 'JSON の Evaluation'
    # サンプルがすべての組み合わせを覆うと、値はすべて API のもの。状態は「保存した結果」ではなく API にする
    $all = Invoke-TModeDiff 'sample-all' @{ EvaluationMode = 'Sample'; SampleSize = 1000 }
    Assert-Equal 'Api' ((@($all.Evaluation.Expressions | ForEach-Object Status) | Sort-Object -Unique) -join ',') '式ごとの状態'
    Assert-Equal "0|0|$($all.Evaluation.Unique)" "$($all.Evaluation.Simulated)|$($all.Evaluation.Mismatched)|$($all.Evaluation.Api)"
}

Test-It '評価のしかた: Sample は、サンプルが違った式をすべて parseExpression で評価する' {
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TLyingParse
    $api = Invoke-TModeDiff 'lie-api' @{}
    $sample = Invoke-TModeDiff 'lie-sample' @{ EvaluationMode = 'Sample'; SampleSize = 1 }
    Assert-Equal (Get-TDiffRows $api) (Get-TDiffRows $sample) '違った式は API の値になる'
    $staged = @($sample.Evaluation.Expressions | Where-Object { $_.Expression -like '*(staged)*' })[0]
    Assert-Equal 'Api|1|0' "$($staged.Status)|$($staged.Mismatched)|$($staged.Simulated)"
    Assert-True (@($staged.Examples).Count -ge 1 -and $staged.Examples[0].Api -eq 'LIE') (@($staged.Examples) | ConvertTo-Json -Compress)
    Assert-True (@($sample.Warnings) -like '*parseExpression で評価します*') (@($sample.Warnings) -join ' / ')
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
}

Test-It '評価のしかた: Simulate は、確かめて違ったものだけ parseExpression の値にし、警告する' {
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TLyingParse
    $sim = Invoke-TModeDiff 'lie-sim' @{ EvaluationMode = 'Simulate'; SampleSize = 1 }
    $staged = @($sim.Evaluation.Expressions | Where-Object { $_.Expression -like '*(staged)*' })[0]
    Assert-Equal 'Mismatch|1|1' "$($staged.Status)|$($staged.Sampled)|$($staged.Mismatched)"
    $after = @($sim.Users | ForEach-Object { $_.Attributes } | Where-Object Target -eq 'Department' | ForEach-Object { @($_.After) -join ',' })
    Assert-Equal 1 @($after | Where-Object { $_ -eq 'LIE' }).Count "確かめた 1 件だけが API の値: $($after -join ' / ')"
    Assert-True (@($sim.Warnings) -like '*Department*Sample か Api*') (@($sim.Warnings) -join ' / ')
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
}

Test-It '評価のしかた: サインインせずに Simulate -SampleSize 0 は API を呼ばない。シミュレーションできない式はエラーにする' {
    $saved = InModule { $c = $script:CssConnection; $script:CssConnection = $null; $script:CssParseInvoker = $script:CssDefaultParseInvoker; $c }
    try {
        $sim = Invoke-TModeDiff 'offline' @{ EvaluationMode = 'Simulate'; SampleSize = 0 }
        Assert-Equal 'True|0' "$($sim.Evaluation.Offline)|$($sim.Summary.Api)"
        $u1 = $sim.Users | Where-Object SamAccountName -eq 'u1'
        Assert-Equal 'Sales|Sales (staged)' "$(@(($u1.Attributes | Where-Object Target -eq 'Department').Before) -join ',')|$(@(($u1.Attributes | Where-Object Target -eq 'Department').After) -join ',')"
        $t = $u1.Attributes | Where-Object Target -eq 'Title'
        Assert-True ($t.AfterError -like '*シミュレーションできない*Connect-CssGraph*') $t.AfterError
        Assert-Throws { Invoke-TModeDiff 'offline-sample' @{ EvaluationMode = 'Sample' } } '*サインイン*'
    }
    finally { InModule { param($c, $fake) $script:CssConnection = $c; $script:CssParseInvoker = $fake } $saved, $script:TFakeParse }
}

Test-It '評価のしかた: Api は、呼ぶ回数が多いと見込みの時間を出し、OU で絞ることを勧める' {
    InModule { $script:CssApiWarnCalls = 1 }
    try {
        $r = Invoke-TModeDiff 'warn' @{}
        $text = @($r.Warnings) -join ' / '
        Assert-True ($text -like '*-SearchBase*' -and $text -like '*見込み*' -and $text -like '*Sample*') $text
        Assert-True ($r.Evaluation.EstimatedSec -gt 0) "$($r.Evaluation.EstimatedSec)"
    }
    finally { InModule { $script:CssApiWarnCalls = 2000 } }
}

Test-It '-SearchBase は、AD のスナップショットのユーザーも OU で絞る' {
    $r = Invoke-TModeDiff 'ou' @{ SearchBase = 'OU=Other,DC=contoso,DC=example' }
    Assert-Equal 1 $r.Summary.Users
    Assert-Equal 'u3' (@($r.Users | ForEach-Object SamAccountName) -join ',')
    $r = Invoke-TModeDiff 'ou2' @{ SearchBase = 'ou=svc,ou=pilot,dc=contoso,dc=example', 'OU=Other,DC=contoso,DC=example' }
    Assert-Equal 2 $r.Summary.Users '大文字小文字を区別しない。複数の OU'
}

Test-It 'サンプルの選び方: 通り方と入力の形の違うものを先に選ぶ' {
    InModule {
        $items = @(
            foreach ($i in 1..5) { [pscustomobject]@{ Key = "a$i"; Trace = 'i1'; Signature = 'i1|short'; Cached = $false } }
            [pscustomobject]@{ Key = 'b1'; Trace = 'i0'; Signature = 'i0|short'; Cached = $false }
            [pscustomobject]@{ Key = 'c1'; Trace = 'i1'; Signature = 'i1|long'; Cached = $false }
            [pscustomobject]@{ Key = 'c2'; Trace = 'i1'; Signature = 'i1|long'; Cached = $true }
        )
        Assert-Equal 'a1,b1' ((Select-CssSimSample -Items $items -Size 2 | ForEach-Object Key) -join ',') '通り方ごとに 1 件'
        Assert-Equal 'a1,b1,c2' ((Select-CssSimSample -Items $items -Size 3 | ForEach-Object Key) -join ',') '次は層ごとに 1 件（保存した結果があるものを先に）'
        Assert-Equal 8 @(Select-CssSimSample -Items $items -Size 100).Count '数が足りなければ全部'
        Assert-Equal 0 @(Select-CssSimSample -Items $items -Size 0).Count
    }
}

Test-It 'Web UI の全体実行: 評価のしかた、サンプル数、対象の OU を確かめる' {
    $w = Join-Path $tmp 'web-mode'
    $shared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    Assert-Throws { InModule { param($s) Start-CssWebJob $s -Kind diff -EvaluationMode 'Bogus' } $shared } '*評価のしかた*'
    Assert-Throws { InModule { param($s) Start-CssWebJob $s -Kind diff -EvaluationMode 'Sample' -SampleSize 'x' } $shared } '*0〜1000*'
    Assert-Throws { InModule { param($s) Start-CssWebJob $s -Kind diff -SearchBase 'Pilot' } $shared } '*DN*'
    Assert-Throws { InModule { param($s) Start-CssWebJob $s -Kind diff -SearchBase 'OU=a/b,DC=x' } $shared } '*DN*'
}
