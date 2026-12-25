# 英語の表示のテスト（評価、差分、スキーマ、AD の読み取り、準備のツール）
# Run-Tests.ps1 が最後に読み込む。Start-TGroup、Test-It、InModule、Assert-*、$root、$tmp と、
# Run-Tests.ps1 の差分のテストで作ったファイル（$beforePath、$afterPath、$snapPath）、Reset-TGraph、Get-TCalls を使う。
# 言語は Set-CssLanguage en で切り替え、finally で必ず ja に戻す（ほかのテストは日本語の文言で確かめている）。

Start-TGroup '英語の表示（評価、差分、ツール）'

# 日本語の文字（ひらがな、カタカナ、漢字、全角の記号）
$script:TJa = '[\p{IsHiragana}\p{IsKatakana}\p{IsCJKUnifiedIdeographs}\p{IsCJKSymbolsandPunctuation}\p{IsHalfwidthandFullwidthForms}]'

function Get-TInfoText([object[]]$Records) {
    # Write-Host の出力（6>&1 で受けた InformationRecord）の文字列だけを取り出す
    @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
}

Test-It '差分: 英語では分類、注記、理由、警告が英語になり、結果と JSON に Language が入る（コードは変わらない）' {
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
    # 変わらない行（Title と UPN）の注記も確かめるので、-IncludeUnchanged ですべての行を入れる
    $p = @{ BeforeSchemaPath = $beforePath; AfterSchemaPath = $afterPath; AdSnapshotPath = $snapPath; Target = 'UserPrincipalName'; IncludeUnchanged = $true; WarningAction = 'SilentlyContinue' }
    $ja = Invoke-CssDiff @p -WorkspacePath (Join-Path $tmp 'diff-lang-ja') 6>$null
    try {
        Set-CssLanguage en
        $en = Invoke-CssDiff @p -WorkspacePath (Join-Path $tmp 'diff-lang-en') 6>$null
    }
    finally { Set-CssLanguage ja }

    Assert-Equal 'ja|en' "$($ja.Language)|$($en.Language)" 'Language'
    Assert-Equal 'en' (Get-Content $en.JsonPath -Raw | ConvertFrom-Json).Language 'JSON の Language'
    Assert-Equal 'ja' (Get-Content $ja.JsonPath -Raw | ConvertFrom-Json).Language 'JSON の Language（日本語）'
    Assert-Equal (($ja.Users | ForEach-Object { "$($_.SamAccountName):$($_.Category):$($_.Join)" }) -join ',') (($en.Users | ForEach-Object { "$($_.SamAccountName):$($_.Category):$($_.Join)" }) -join ',') '分類と紐付けのコードは同じ'
    Assert-Equal (($ja.Users.Attributes | ForEach-Object { "$($_.Target):$($_.Status):$($_.EntraWillChange)" }) -join ',') (($en.Users.Attributes | ForEach-Object { "$($_.Target):$($_.Status):$($_.EntraWillChange)" }) -join ',') '属性の Status は同じ'

    $svc = $en.Users | Where-Object SamAccountName -eq 'svc-backup'
    Assert-Equal 'Leaves scope (treated as delete)' $svc.CategoryLabel
    Assert-Equal 'Scoping filter: DefaultUserExclusions: does not meet sAMAccountName NOT REGEX MATCH ^svc-' $svc.ScopeReasonAfter
    $u3 = $en.Users | Where-Object SamAccountName -eq 'u3'
    Assert-Equal 'Create|Outside the OU scope' "$($u3.CategoryLabel)|$($u3.ScopeReasonBefore)"
    $u1 = $en.Users | Where-Object SamAccountName -eq 'u1'
    $t = $u1.Attributes | Where-Object Target -eq 'Title'
    Assert-True ($t.Note -like 'The expression after the change differs between the AD user and inetOrgPerson mappings.*(Coalesce)') $t.Note
    $upn = $u1.Attributes | Where-Object Target -eq 'UserPrincipalName'
    Assert-Equal 'The UPN suffix is not a verified domain in Entra, so Entra uses the onmicrosoft.com domain' $upn.Note
    Assert-True (@($en.Warnings | Where-Object { $_ -like 'After: The expression for Title differs between the AD user and inetOrgPerson mappings (inetOrgPerson, user).*' }).Count -eq 1) ($en.Warnings -join ' | ')
    Assert-True ($en.AdSource -like "snapshot: *ad.json (2026-12-18*)") $en.AdSource

    # 人が読む文言に日本語が残っていない
    $texts = @($en.Warnings) + @($en.AdSource) + @($en.Users | ForEach-Object { $_.CategoryLabel; $_.ScopeReasonBefore; $_.ScopeReasonAfter; $_.JoinNote; $_.Attributes | ForEach-Object { $_.Note; $_.BeforeError; $_.AfterError } })
    $left = @($texts | Where-Object { $_ -and $_ -match $script:TJa })
    Assert-Equal '' ($left -join ' | ') '日本語の残り'

    # CSV: 列名（英語のコード）は同じで、分類の列は英語
    $head = '"Category","SamAccountName","UserPrincipalName","DistinguishedName","EntraId","Attribute","Status","Before","After","Entra","EntraWillChange","Error","Note"'
    Assert-Equal $head (Get-Content $en.CsvPath -TotalCount 1)
    Assert-Equal $head (Get-Content $ja.CsvPath -TotalCount 1)
    $csv = @(Import-Csv $en.CsvPath)
    Assert-True ($csv | Where-Object { $_.SamAccountName -eq 'svc-backup' -and $_.Category -eq 'Leaves scope (treated as delete)' }) '削除相当の行'
    Assert-True ($csv | Where-Object { $_.SamAccountName -eq 'u1' -and $_.Attribute -eq 'Department' -and $_.Status -eq 'Changed' }) 'Status はコードのまま'
    Assert-True (Test-Path $en.HtmlPath) 'HTML'
}

Test-It 'ユーザー 1 件の評価: 英語では紐付けの注記（ソフトマッチ）と画面の出力が英語になる' {
    InModule {
        $script:TSavedEntraIndex = ${function:Get-CssEntraUserIndex}
        function script:Get-CssEntraUserIndex {
            param($Anchors, $UserPrincipalNames, $Mode)
            [pscustomobject]@{ ByAnchor = @{}; ByUpn = @{ 'u3@contoso.example' = [pscustomobject]@{ id = 'e-u3'; userPrincipalName = 'u3@contoso.example'; onPremisesImmutableId = $null } }; Mode = 'Fake' }
        }
    }
    $p = @{ Identity = 'u3'; BeforeSchemaPath = $beforePath; AfterSchemaPath = $afterPath; AdSnapshotPath = $snapPath; WorkspacePath = (Join-Path $tmp 'diff-lang-en'); WarningAction = 'SilentlyContinue' }
    try {
        Set-CssLanguage en
        $u = Test-CssUser @p -Raw 6>$null
        $out = Get-TInfoText @(Test-CssUser @p 6>&1)
        $nobody = $p.Clone(); $nobody.Identity = 'nobody'
        Assert-Throws { Test-CssUser @nobody 6>$null } 'User nobody was not found in AD'
    }
    finally {
        Set-CssLanguage ja
        InModule { Set-Item -Path function:script:Get-CssEntraUserIndex -Value $script:TSavedEntraIndex }
    }
    Assert-Equal 'Create|UpnCandidate|Create' "$($u.Category)|$($u.Join)|$($u.CategoryLabel)"
    Assert-Equal 'A cloud user with the same UPN (e-u3) exists. Sync might match the AD user to it instead of creating a new user (soft match)' $u.JoinNote
    Assert-Equal 'u3 (CN=u3,OU=Other,DC=contoso,DC=example): Create' $out[0]
    Assert-Equal '  Scope: before False (Outside the OU scope), after True' $out[1]
    Assert-True ($out[2] -like '  Evaluation: * API calls (* s*), * from saved results, * without the API. Total * s') $out[2]
    Assert-Equal "  Matching: A user with the same UPN exists. $($u.JoinNote)" $out[3]
}

Test-It '評価とスコープ: 英語では Error 関数、IIF、変数のエラーと注記、スコープの理由が英語になる' {
    try {
        Set-CssLanguage en
        InModule {
            param($fake)
            $g = [pscustomobject]@{ Ok = $true; Values = @('17e8efa5-e2f0-4a05-b5e9-bc2f955708af'); Error = $null; By = 'api' }
            $r = Resolve-CssErrorFunctionResult -Expression 'IIF([c]="JP", Error("JP only"), "ok")' -Properties @(@{ key = 'c'; value = 'JP' }) -Result $g
            Assert-Equal 'The Error function was selected: JP only (sync fails for this object, and it is not synced)' $r.Error
            $r = Resolve-CssErrorFunctionResult -Expression 'IIF([c]="JP", Error("a"), Error("b"))' -Properties @() -Result $g
            Assert-Equal 'The Error function was selected (sync fails for this object, and it is not synced)' $r.Error

            $script:CssParseInvoker = $fake
            $script:CssParseCache = @{}; $script:CssParseCachePath = $null
            $m = [pscustomobject]@{ Target = 'Title'; Type = 'Function'; Name = 'IIF'; Expression = 'IIF(IsPresent([title]), Trim([title]), )'; Attributes = @('title'); FlowType = 'Always'; DefaultValue = $null; Merged = $false }
            $r = Invoke-CssMappingEvaluation -Mapping $m -AdObject ([pscustomobject]@{ DistinguishedName = 'y'; ObjectType = 'user'; Attributes = @{ department = 'D' } }) -Domain $null
            Assert-Equal 'parseExpression does not accept empty IIF arguments (no value), so the tool replaced them with a marker string for the evaluation' $r.Note
            $r = Resolve-CssNoValueResult ([pscustomobject]@{ Ok = $true; Values = @('a__CSS_NO_VALUE__'); Error = $null; By = 'api' })
            Assert-Equal 'Cannot evaluate: an empty IIF argument (no value) is joined with other values' $r.Error
            $c = [pscustomobject]@{ Target = 'DnsDomainName'; Type = 'Constant'; Name = '%DomainFQDN%'; Expression = '%DomainFQDN%'; Attributes = @(); Merged = $false }
            $r = Invoke-CssMappingEvaluation -Mapping $c -AdObject ([pscustomobject]@{ Attributes = @{} }) -Domain $null
            Assert-Equal 'No value for the variable %DomainFQDN% (the AD domain information is required)' $r.Error

            $model = ConvertTo-CssSchemaModel -Json (New-TSchema)
            $obj = { param($Sam, $Ou = 'OU=Pilot,DC=contoso,DC=example', $Type = 'user', $MemberOf = @()) [pscustomobject]@{ DistinguishedName = "CN=$Sam,$Ou"; ObjectType = $Type; Attributes = @{ sAMAccountName = $Sam; memberOf = $MemberOf } } }
            Assert-Equal 'Outside the OU scope' (Test-CssInScope (& $obj 'a' 'OU=Other,DC=contoso,DC=example') $model).Reason
            Assert-Equal 'Scoping filter: DefaultUserExclusions: does not meet sAMAccountName NOT REGEX MATCH ^MSOL_' (Test-CssInScope (& $obj 'MSOL_1') $model).Reason
            Assert-Equal 'No object mapping for the object type computer' (Test-CssInScope (& $obj 'a' -Type 'computer') $model).Reason
            $model.GroupFilter = @('CN=G1,OU=Groups,DC=contoso,DC=example')
            Assert-Equal 'Outside the group scope (not a direct member of an included group)' (Test-CssInScope (& $obj 'a' -MemberOf @('CN=G2,OU=Groups,DC=contoso,DC=example')) $model).Reason
            $model.GroupFilter = @()
            $model.ObjectMappings['user'].Enabled = $false
            Assert-Equal 'The object mapping "Provision Active Directory users" is disabled' (Test-CssInScope (& $obj 'a') $model).Reason
            $odd = ConvertTo-CssSchemaModel -Json (New-TSchema -Clauses @(New-TClause 'department' 'SOUNDS LIKE' 'x'))
            $r = Test-CssInScope (& $obj 'a') $odd
            Assert-Equal '|Scoping filter: DefaultUserExclusions: cannot evaluate the operator SOUNDS LIKE' "$($r.InScope)|$($r.Reason)"

            Assert-Throws { Get-CssUserRule ([System.Text.Json.Nodes.JsonNode]::Parse('{"synchronizationRules":[]}')) } 'The schema has no object mapping for User'
            $before = ConvertTo-CssSchemaModel -Json (New-TSchema)
            $after = ConvertTo-CssSchemaModel -Json ((New-TSchema) -replace '"flowType": "Always"', '"flowType": "ObjectAddOnly"')
            $opt = @(Compare-CssSchemaModel -Before $before -After $after) | Select-Object -First 1
            Assert-Equal "OptionChanged|flowType Always→ObjectAddOnly, defaultValue ''→''" "$($opt.Change)|$($opt.Detail)"
            Assert-Equal 'Leaves scope (treated as delete)|Stays out of scope' "$(Get-CssCategoryLabel 'Delete')|$(Get-CssCategoryLabel 'OutOfScope')"
        } $script:TFakeParse
        $ja = InModule { Set-CssLanguage ja; "$(Get-CssCategoryLabel 'Delete')|$(Get-CssApiSummaryText -ThrottleLimit 1)" }
        Assert-Equal 'スコープ外になる（削除相当）' ($ja -split '\|')[0] '日本語の分類名はそのまま'
    }
    finally { Set-CssLanguage ja }
}

Test-It '並列の呼び出し: ランスペースも呼び出した側の言語で動き、再試行の警告は日本語でも英語でも数える' {
    InModule {
        param($d)
        # Graph.ps1 の再試行の警告と同じ形の警告を、値が a のときだけ出す。値には今の言語の文字列を付ける
        $script:CssParseInvoker = {
            param($e, $p)
            if ($p[0].value -eq 'a') { Write-Warning (Get-CssText 'Graph が HTTP 429 を返しました。1 秒待って再試行します（1 回目）' 'Graph returned HTTP 429. Retrying in 1 seconds (attempt 1)') }
            [pscustomobject]@{ Ok = $true; Values = @("$($p[0].value)-$(Get-CssText 'ja' 'en')"); Error = $null }
        }
        $m = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $reqs = @(foreach ($v in 'a', 'b', 'c') { Get-CssParseRequest -Mapping $m.Effective['Department'] -AdObject ([pscustomobject]@{ Attributes = @{ department = $v } }) -Domain $d })
        foreach ($lang in 'en', 'ja') {
            try {
                Set-CssLanguage $lang
                $script:CssParseCache = [hashtable]::Synchronized(@{}); $script:CssParseCachePath = $null
                $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
                # Invoke-CssParsePrefetch は高度な関数ではないので、警告はリダイレクトで受ける
                $out = @(Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit 3 3>&1)
                $pw = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object Message)
                Assert-Equal '3' "$($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })"
                Assert-Equal "a-$lang|b-$lang|c-$lang" (($script:CssParseCache.Values | ForEach-Object { $_.Values } | Sort-Object) -join '|') "${lang}: ランスペースの言語"
                $expected = if ($lang -eq 'en') { 'Retries after HTTP 429 or a similar status from Graph during the parallel parseExpression calls: 1' } else { 'parseExpression の並列の呼び出しで、Graph が HTTP 429 などを返し、待って再試行したことが 1 回ありました' }
                Assert-Equal $expected "$pw" "${lang}: 再試行の警告"
            }
            finally { Set-CssLanguage ja }
        }
    } $domain
}

Test-It 'マッピングの編集と読み込み: 英語では結果、警告、エラー、表示が英語になる（Graph には書き込まない）' {
    $f = Join-Path $tmp 'en-schema.json'
    Copy-Item -LiteralPath $beforePath -Destination $f -Force
    $oneSided = Join-Path $tmp 'en-one-sided.json'
    New-TSchema -UserMappings (Set-TMapping (Get-TUserMappings) 'Title' (New-TFunc 'Upper' @(New-TAttr 'title'))) | Set-Content -LiteralPath $oneSided -Encoding utf8
    $w = Join-Path $tmp 'ws-en-import'
    try {
        Set-CssLanguage en
        $r = Set-CssUserMapping -SchemaPath $f -TargetAttribute EmployeeId -SourceJson '{"expression":"[employeeID]","name":"employeeID","type":"Attribute","parameters":[]}' -Confirm:$false
        Assert-Equal '(none)|[employeeID]|2' "$($r.Before)|$($r.After)|$($r.ObjectMappings)"
        $r = Set-CssUserMapping -SchemaPath $f -TargetAttribute EmployeeId -Remove -Confirm:$false
        Assert-Equal '[employeeID]|(removed)' "$($r.Before)|$($r.After)"
        Assert-Throws { Set-CssUserMapping -SchemaPath $f -TargetAttribute NoSuchAttribute -Remove -Confirm:$false } 'There is no mapping for NoSuchAttribute'
        Assert-Throws { Set-CssUserMapping -WorkspacePath (Join-Path $tmp 'en-no-workspace') -TargetAttribute Title -Remove -Confirm:$false } 'Specify -SchemaPath (the workspace folder has no schema-proposed.json; Start-CssStaging creates it)'

        $null = Get-CssUserMapping -SchemaPath $oneSided -WarningVariable wv -WarningAction SilentlyContinue
        # -like では [ ] が文字の集まりになるので、StartsWith と EndsWith で比べる
        Assert-True ("$wv".StartsWith('The expression for Title differs between the AD user and inetOrgPerson mappings (inetOrgPerson, user). The service combines') -and "$wv".EndsWith(': Coalesce([title], Upper([title]))')) "$wv"
        $null = Compare-CssSchema -BeforeSchemaPath $beforePath -AfterSchemaPath $oneSided -WarningVariable cv -WarningAction SilentlyContinue
        Assert-True ("$cv" -like 'After: The expression for Title differs*') "$cv"

        Reset-TGraph (New-TSchema)
        Assert-Throws { Import-CssProposedSchema -Path $oneSided -WorkspacePath $w -Confirm:$false 6>$null } 'Staging is not in progress. Run Start-CssStaging first'
        $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
        $out = Get-TInfoText @(Import-CssProposedSchema -Path $oneSided -WorkspacePath $w -Confirm:$false -WarningVariable iv -WarningAction SilentlyContinue 6>&1)
        Assert-True ("$iv" -like '*The expression for Title differs between the AD user and inetOrgPerson mappings*') "$iv"
        Assert-True (@($out | Where-Object { $_ -like 'Backed up the previous schema-proposed.json: *' }).Count -eq 1) ($out -join ' | ')
        Assert-True (@($out | Where-Object { $_ -like 'Imported the proposed schema: *schema-proposed.json' }).Count -eq 1) ($out -join ' | ')
        $out = Get-TInfoText @(Import-CssProposedSchema -Path $oneSided -WorkspacePath $w -Confirm:$false -WarningAction SilentlyContinue 6>&1)
        Assert-True ($out -contains 'Same as the current schema-proposed.json (not imported)') ($out -join ' | ')
    }
    finally { Set-CssLanguage ja }
    Assert-Equal 'POST pause' (Get-TCalls) 'Graph にはステージング開始の一時停止だけ'
}

Test-It 'スナップショット: 英語では形式のエラーが英語になる。エンコードしたスナップショットを戻すツールも英語で表示する' {
    $bad = Join-Path $tmp 'en-bad-snapshot.json'
    '{"format":"other"}' | Set-Content -LiteralPath $bad -Encoding utf8
    $json = '{"format":"CloudSyncStaging.AdSnapshot/1","objects":[]}'
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $ms = [System.IO.MemoryStream]::new()
    $gz = [System.IO.Compression.GZipStream]::new($ms, [System.IO.Compression.CompressionMode]::Compress)
    $gz.Write($bytes, 0, $bytes.Length); $gz.Close()
    $hash = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($bytes)) -replace '-', '').ToLowerInvariant()
    $log = Join-Path $tmp 'en-encoded.txt'
    @('job log', "-----BEGIN CSS SNAPSHOT $($bytes.Length) $hash-----", [Convert]::ToBase64String($ms.ToArray()), '-----END CSS SNAPSHOT-----') | Set-Content -LiteralPath $log -Encoding utf8
    $decoded = Join-Path $tmp 'en-decoded.json'
    $tool = Join-Path $root 'tools/ConvertFrom-CssEncodedSnapshot.ps1'
    $savedEnv = $env:CSS_LANGUAGE
    try {
        Set-CssLanguage en
        Assert-Throws { Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $beforePath -AdSnapshotPath $bad -WorkspacePath (Join-Path $tmp 'diff-lang-bad') -SkipEntra 6>$null } 'The AD snapshot has an unexpected format: other'
        $env:CSS_LANGUAGE = 'en'
        $out = Get-TInfoText @(& $tool -InputPath $log -Path $decoded 6>&1)
        Assert-Equal "Wrote: $decoded ($($bytes.Length) bytes)" ($out -join ' | ')
        Assert-Equal $json (Get-Content -LiteralPath $decoded -Raw)
        Assert-Throws { & $tool -InputPath $bad -Path $decoded } 'The input has no BEGIN CSS SNAPSHOT line'
        $env:CSS_LANGUAGE = 'ja'
        Assert-Throws { & $tool -InputPath $bad -Path $decoded } '入力に BEGIN CSS SNAPSHOT の行がありません'
    }
    finally { $env:CSS_LANGUAGE = $savedEnv; Set-CssLanguage ja }
}

Test-It 'エクスポートした関数とツールのヘルプは、日本語の後に英語がある' {
    $hasBoth = {
        param([string]$Text)
        $lines = @($Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        (@($lines | Where-Object { $_ -match $script:TJa }).Count -gt 0) -and (@($lines | Where-Object { $_ -notmatch $script:TJa -and $_ -match '[A-Za-z]+ [A-Za-z]+ [A-Za-z(]' }).Count -gt 0)
    }
    $names = 'Save-CssJobSchema', 'Get-CssUserMapping', 'Set-CssUserMapping', 'Compare-CssSchema', 'Import-CssProposedSchema',
    'Get-CssAdUser', 'Export-CssAdSnapshot', 'Get-CssRequiredAdAttribute', 'Test-CssUser', 'Invoke-CssDiff', 'Export-CssDiffReport'
    foreach ($n in $names) {
        $h = Get-Help $n
        Assert-True (& $hasBoth "$($h.Synopsis)") "$n の SYNOPSIS: $($h.Synopsis)"
        if ($h.description) { Assert-True (& $hasBoth (($h.description | ForEach-Object Text) -join "`n")) "$n の DESCRIPTION" }
    }
    Assert-True (& $hasBoth (Get-Help Get-CssUserMapping -Parameter Target).description.Text) 'Get-CssUserMapping -Target'
    foreach ($t in 'Register-CssApp.ps1', 'Export-CssAdSnapshot.ps1', 'ConvertFrom-CssEncodedSnapshot.ps1') {
        $h = Get-Help (Join-Path $root "tools/$t")
        Assert-True (& $hasBoth "$($h.Synopsis)") "$t の SYNOPSIS: $($h.Synopsis)"
    }
    $reg = Join-Path $root 'tools/Register-CssApp.ps1'
    foreach ($p in 'TenantId', 'DisplayName', 'ClientId', 'ConsentInBrowser', 'SkipConsent', 'UseDeviceCode', 'ConsentWaitMinutes') {
        Assert-True (& $hasBoth (Get-Help $reg -Parameter $p).description.Text) "Register-CssApp.ps1 -$p"
    }
    Assert-True (& $hasBoth (Get-Help (Join-Path $root 'tools/Export-CssAdSnapshot.ps1') -Parameter Encoded).description.Text) 'Export-CssAdSnapshot.ps1 -Encoded'
}

Test-It '文言は Get-CssText で日本語と英語を並べる（日本語だけの文字列が残っていない）' {
    # 日本語の文字列は、Get-CssText の引数の中だけにある。例外は下の表（分類の日本語名の表、再試行の警告を数える正規表現、
    # I18n.ps1 も AdReader.ps1 もないときの、2 か国語を並べたエラー）
    $allowed = @(
        'src/CloudSyncStaging/Private/Diff.ps1: 新規作成', 'src/CloudSyncStaging/Private/Diff.ps1: スコープ外になる（削除相当）',
        'src/CloudSyncStaging/Private/Diff.ps1: 属性更新', 'src/CloudSyncStaging/Private/Diff.ps1: 変化なし',
        'src/CloudSyncStaging/Private/Diff.ps1: スコープ外のまま', 'src/CloudSyncStaging/Private/Diff.ps1: 判定できない',
        'src/CloudSyncStaging/Private/Evaluate.ps1: 再試行|retry|retried',
        'tools/Export-CssAdSnapshot.ps1: AdReader.ps1 が見つかりません。このスクリプトと同じフォルダーに置いてください'
    )
    $files = 'src/CloudSyncStaging/Private/Diff.ps1', 'src/CloudSyncStaging/Private/Evaluate.ps1', 'src/CloudSyncStaging/Private/Schema.ps1',
    'src/CloudSyncStaging/Private/Scope.ps1', 'src/CloudSyncStaging/Private/Entra.ps1', 'src/CloudSyncStaging/Private/AdReader.ps1',
    'src/CloudSyncStaging/Public/Diff.ps1', 'src/CloudSyncStaging/Public/Schema.ps1', 'src/CloudSyncStaging/Public/Ad.ps1',
    'tools/Register-CssApp.ps1', 'tools/Export-CssAdSnapshot.ps1', 'tools/ConvertFrom-CssEncodedSnapshot.ps1'
    $found = [System.Collections.Generic.List[string]]::new()
    $oneArg = [System.Collections.Generic.List[string]]::new()
    foreach ($rel in $files) {
        $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $rel), [ref]$null, [ref]$errs)
        Assert-Equal 0 @($errs).Count "$rel の構文"
        $strings = $ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $n.Value -match $script:TJa }, $true)
        foreach ($s in $strings) {
            $p = $s.Parent; $inText = $false
            while ($p) { if ($p -is [System.Management.Automation.Language.CommandAst] -and $p.GetCommandName() -eq 'Get-CssText') { $inText = $true; break }; $p = $p.Parent }
            if (-not $inText) { $found.Add("${rel}: $($s.Value)") }
        }
        foreach ($c in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-CssText' }, $true)) {
            # 呼び出しは日本語と英語の 2 つの引数を渡す
            if ($c.CommandElements.Count -ne 3) { $oneArg.Add("${rel}: $($c.Extent.Text)") }
        }
    }
    Assert-Equal (($allowed | Sort-Object) -join "`n") (($found | Sort-Object -Unique) -join "`n") '日本語だけの文字列'
    Assert-Equal '' ($oneArg -join "`n") '英語のない Get-CssText'
}

Test-It '準備のスクリプトは I18n.ps1 を Auth.ps1 より先に読み込む（オフラインでは -WhatIf も実行しない。サインインが要るため）' {
    $tool = Join-Path $root 'tools/Register-CssApp.ps1'
    $e = $null; $null = [System.Management.Automation.Language.Parser]::ParseFile($tool, [ref]$null, [ref]$e)
    Assert-Equal '0' "$($e.Count)" 'PowerShell 7 での構文'
    $text = Get-Content -Raw $tool
    $i = $text.IndexOf("'../src/CloudSyncStaging/Private/I18n.ps1'")
    $a = $text.IndexOf("'../src/CloudSyncStaging/Private/Auth.ps1'")
    Assert-True ($i -gt 0 -and $a -gt $i) "I18n.ps1 ($i) を Auth.ps1 ($a) より先に"
    foreach ($s in 'App registrations > this app > API permissions', 'Grant admin consent for <tenant>', 'Mobile and desktop applications', 'Allow public client flows',
        'Hybrid Identity Administrator, Application Administrator, or Cloud Application Administrator', 'Cloud Application Administrator, Application Administrator, or Privileged Role Administrator') {
        Assert-True ($text.Contains($s)) "英語の文言: $s"
    }
}

Test-It 'Windows PowerShell 5.1: AdReader.ps1 だけでも Get-CssText の代わりがあり、I18n.ps1 を先に読めばそちらを使う' {
    $ps51 = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $ps51) { Write-Host '      （powershell.exe がないので飛ばします）'; return }
    $reader = Join-Path $root 'src/CloudSyncStaging/Private/AdReader.ps1'
    $i18n = Join-Path $root 'src/CloudSyncStaging/Private/I18n.ps1'
    $run = { param([string]$Command) @(& $ps51.Source -NoProfile -NonInteractive -Command "`$ErrorActionPreference='Stop'; $Command" 2>&1 | ForEach-Object { "$_" }) -join '|' }
    Assert-Equal 'Yes|AdReader.ps1' (& $run "`$env:CSS_LANGUAGE='en'; . '$reader'; Get-CssText 'はい' 'Yes'; Split-Path (Get-Command Get-CssText).ScriptBlock.File -Leaf")
    Assert-Equal 'True|ja-only|AQIDBAUGBwgJCgsMDQ4PEA==' (& $run "`$env:CSS_LANGUAGE='ja'; . '$reader'; (Get-CssText 'はい' 'Yes') -ne 'Yes'; Get-CssText 'ja-only'; [byte[]]`$g = 1..16; ConvertTo-CssAdValue -Name objectGUID -Value `$g")
    Assert-Equal 'Yes|I18n.ps1' (& $run "`$env:CSS_LANGUAGE='en'; . '$i18n'; . '$reader'; Get-CssText 'はい' 'Yes'; Split-Path (Get-Command Get-CssText).ScriptBlock.File -Leaf")
}

Test-It 'Windows PowerShell 5.1: スナップショットの書き出しツールは I18n.ps1 を先に読み、AdReader.ps1 がなければ AD に触れずに止まる' {
    $ps51 = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $ps51) { Write-Host '      （powershell.exe がないので飛ばします）'; return }
    $tool = Join-Path $root 'tools/Export-CssAdSnapshot.ps1'
    $bytes = [System.IO.File]::ReadAllBytes($tool)
    Assert-True ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) '5.1 のために UTF-8 の BOM がある'
    $text = [System.IO.File]::ReadAllText($tool)
    Assert-True ($text.IndexOf("'I18n.ps1'") -gt 0 -and $text.IndexOf("'I18n.ps1'") -lt $text.IndexOf("'AdReader.ps1'")) 'I18n.ps1 を AdReader.ps1 より先に探す'
    # ツールだけを置いたフォルダー（AdReader.ps1 も I18n.ps1 もない）と、I18n.ps1 だけを足したフォルダーで動かす
    $alone = Join-Path $tmp 'snapshot-tool-alone'
    $withI18n = Join-Path $tmp 'snapshot-tool-i18n'
    foreach ($d in $alone, $withI18n) { $null = New-Item -ItemType Directory -Force -Path $d; Copy-Item -LiteralPath $tool -Destination $d }
    Copy-Item -LiteralPath (Join-Path $root 'src/CloudSyncStaging/Private/I18n.ps1') -Destination $withI18n
    $run = { param([string]$Lang, [string]$Dir) @(& $ps51.Source -NoProfile -NonInteractive -Command "`$env:CSS_LANGUAGE='$Lang'; try { & '$Dir\Export-CssAdSnapshot.ps1' -Path '$Dir\out.json' } catch { 'ERR ' + `$_.Exception.Message }" 2>&1 | ForEach-Object { "$_" }) -join '|' }
    Assert-Equal 'ERR AdReader.ps1 was not found. Put it in the same folder as this script' (& $run 'en' $withI18n)
    $ja = & $run 'ja' $withI18n
    Assert-True ($ja -like 'ERR AdReader.ps1 *' -and $ja -notlike '*was not found*') "日本語: $ja"
    Assert-True ((& $run 'en' $alone) -like 'ERR AdReader.ps1 * / AdReader.ps1 was not found. Put it in the same folder as this script') 'I18n.ps1 もなければ 2 か国語'
    Assert-True (-not (Test-Path (Join-Path $alone 'out.json')) -and -not (Test-Path (Join-Path $withI18n 'out.json'))) 'スナップショットは書かない'
}
