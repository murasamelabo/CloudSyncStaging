function Initialize-CssDiffContext {
    <# 差分の評価に要るもの（スキーマ、変わったもの、評価する属性、AD の取得元）をまとめる #>
    param(
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [string[]]$Target, [switch]$AllMappings
    )
    $afterSource = 'file'
    if (-not $BeforeSchemaPath -or -not $AfterSchemaPath) {
        $r = Resolve-CssStagingSchema $WorkspacePath
        if (-not $BeforeSchemaPath) { $BeforeSchemaPath = $r.Before }
        if (-not $AfterSchemaPath) { $AfterSchemaPath = $r.After; $afterSource = $r.AfterSource }
    }
    $before = Read-CssSchemaModel -Path $BeforeSchemaPath -Label 'before'
    $after = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after'
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($w in $before.Warnings) { $warnings.Add((Get-CssText "変更前: $w" "Before: $w")) }
    foreach ($w in $after.Warnings) { $warnings.Add((Get-CssText "変更後: $w" "After: $w")) }
    $changes = @(Compare-CssSchemaModel -Before $before -After $after)
    $targets = Get-CssDiffTarget -Before $before -After $after -Changes $changes -Extra $Target -All:$AllMappings

    $snapshot = $null
    $domain = $null
    if ($AdSnapshotPath) {
        $snapshot = Read-CssAdSnapshot -Path $AdSnapshotPath
        $domain = $snapshot.Domain
        $need = Get-CssRequiredAdAttribute -SchemaPath $before.Path, $after.Path
        $missing = @($need | Where-Object { $n = $_; -not ($snapshot.Attributes | Where-Object { $_ -ieq $n }) })
        if ($missing.Count) { $warnings.Add((Get-CssText "AD のスナップショットに読んでいない属性があります（値がないものとして評価します）: $($missing -join ', ')" "The AD snapshot does not include some attributes (they are evaluated as having no value): $($missing -join ', ')")) }
        $uncovered = @(Get-CssSnapshotUncoveredBase -Snapshot $snapshot -Models $before, $after)
        if ($uncovered.Count) { $warnings.Add((Get-CssText "AD のスナップショットは、スコープの次の場所を読んでいません。そこにいるユーザーは評価に入りません（スナップショットを書き出し直してください）: $($uncovered -join '; ')" "The AD snapshot doesn't cover these scope locations. Users there aren't evaluated (export the snapshot again): $($uncovered -join '; ')")) }
    }
    else {
        $domain = Get-CssAdDomainInfo -Server $Server -Credential $Credential
    }
    foreach ($w in $warnings) { Write-Warning $w }
    [pscustomobject]@{
        Before      = $before
        After       = $after
        AfterSource = $afterSource
        Changes     = $changes
        Targets     = $targets
        Snapshot    = $snapshot
        Domain      = $domain
        Warnings    = @($warnings)
    }
}

function Test-CssUser {
    <#
    .SYNOPSIS
        ユーザー 1 件について、スコープ判定、紐付け、属性ごとの変更前後と Entra の現在値を出す。
        Shows, for one user, the scope result, the matching, and each attribute before and after the change along with the current value in Entra.
    .DESCRIPTION
        評価する属性は、既定では変わったマッピングだけ。-AllMappings ですべて、-Target で指定したものを加える。
        スキーマを省略すると作業フォルダーのもの（Start-CssStaging で退避した変更前と、変更後）を使う。
        AD はライブ（LDAP）か、-AdSnapshotPath のスナップショットから読む。Entra の現在値には Connect-CssGraph が要る。
        By default, only the changed mappings are evaluated. -AllMappings evaluates all of them, and -Target adds the ones you name.
        If you omit the schemas, the ones in the workspace folder are used (before: the one backed up by Start-CssStaging; and after).
        AD is read live (LDAP) or from the snapshot in -AdSnapshotPath. The current values in Entra require Connect-CssGraph.
    .EXAMPLE
        Test-CssUser -Identity cs-user01 -AllMappings
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [string[]]$Target, [switch]$AllMappings, [switch]$SkipEntra, [switch]$Raw,
        [ValidateRange(1, 16)][int]$ThrottleLimit = $script:CssDefaultThrottleLimit
    )
    $ctx = Initialize-CssDiffContext -BeforeSchemaPath $BeforeSchemaPath -AfterSchemaPath $AfterSchemaPath -WorkspacePath $WorkspacePath `
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings
    $ad = if ($ctx.Snapshot) { @(Find-CssAdObject -Objects $ctx.Snapshot.Objects -Identity $Identity) }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path
        @(Read-CssAdUser -Server $Server -Credential $Credential -Attributes $attrs -Identity $Identity)
    }
    if ($ad.Count -eq 0) { throw (Get-CssText "AD にユーザー $Identity が見つかりません" "User $Identity was not found in AD") }
    if ($ad.Count -gt 1) { throw (Get-CssText "AD にユーザー $Identity が $($ad.Count) 件あります" "AD has $($ad.Count) users that match $Identity") }
    $index = $null
    if (-not $SkipEntra) {
        $index = Get-CssEntraUserIndex -Anchors @(Get-CssSourceAnchor $ad[0]) -UserPrincipalNames @(Get-CssAdValue $ad[0] 'userPrincipalName') -Mode Filter
    }
    Initialize-CssParseCache (Join-Path (Resolve-CssWorkspace $WorkspacePath) 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $reqs = @(Get-CssUserParseRequest -AdObject $ad[0] -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain)
        $null = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit $ThrottleLimit
        $u = Invoke-CssUserDiff -AdObject $ad[0] -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index
    }
    finally { Save-CssParseCache }
    if ($Raw) { return $u }
    $summaryText = Get-CssApiSummaryText -ThrottleLimit $ThrottleLimit
    $elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    Write-Host (Get-CssText "$($u.SamAccountName)（$($u.DistinguishedName)）: $($u.CategoryLabel)" "$($u.SamAccountName) ($($u.DistinguishedName)): $($u.CategoryLabel)")
    Write-Host (Get-CssText "  スコープ: 変更前 $($u.InScopeBefore)$(if ($u.ScopeReasonBefore) { "（$($u.ScopeReasonBefore)）" })、変更後 $($u.InScopeAfter)$(if ($u.ScopeReasonAfter) { "（$($u.ScopeReasonAfter)）" })" `
            "  Scope: before $($u.InScopeBefore)$(if ($u.ScopeReasonBefore) { " ($($u.ScopeReasonBefore))" }), after $($u.InScopeAfter)$(if ($u.ScopeReasonAfter) { " ($($u.ScopeReasonAfter))" })")
    Write-Host (Get-CssText "  評価: $summaryText。全体 $elapsed 秒" "  Evaluation: $summaryText. Total $elapsed s")
    Write-Host (Get-CssText "  紐付け: $($u.Join)$(if ($u.EntraId) { "（Entra の ID $($u.EntraId)）" })$(if ($u.JoinNote) { "。$($u.JoinNote)" })" `
            "  Matching: $($u.Join)$(if ($u.EntraId) { " (Entra object ID $($u.EntraId))" })$(if ($u.JoinNote) { ". $($u.JoinNote)" })")
    if ($ctx.Targets.Count -eq 0) { Write-Host (Get-CssText '  評価する属性がありません（マッピングの変更がありません。-AllMappings ですべて評価します）' '  No attributes to evaluate (no mapping changed; use -AllMappings to evaluate all mappings)') }
    $u.Attributes | ForEach-Object {
        [pscustomobject]@{
            Target          = $_.Target
            Status          = $_.Status
            Before          = Format-CssValue $_.Before
            After           = Format-CssValue $_.After
            Entra           = Format-CssValue $_.Entra
            EntraWillChange = $_.EntraWillChange
            Error           = (@($_.BeforeError, $_.AfterError) | Where-Object { $_ }) -join ' / '
            Note            = $_.Note
        }
    }
}

function Invoke-CssDiff {
    <#
    .SYNOPSIS
        スコープに入りうるユーザー全件を評価し、ルールの変更による差分を JSON と CSV に書き出す。
        Evaluates every user who can be in scope and writes the changes caused by the rule change to JSON and CSV.
    .DESCRIPTION
        AD は、変更前と変更後の OU のスコープを合わせた場所から読む（どちらかに OU のスコープがなければドメイン全体）。
        評価する属性は、既定では変わったマッピングだけ（-AllMappings ですべて）。parseExpression の結果は
        作業フォルダーの cache/parse-cache.json にキャッシュする（式と、式が参照する属性の値が同じなら API を呼ばない）。
        キャッシュにない呼び出しは、評価の前にまとめて並列で行う（-ThrottleLimit、既定 8。1 なら 1 件ずつ）。
        結果（JSON、CSV、HTML のレポート）には、既定では値の変わる属性の行と、一覧に出すユーザーだけを入れる。
        変わらない属性の行（Entra の値も変わらないもの）と、変化なしのユーザーは、件数だけを数える。入れるには -IncludeUnchanged。
        書き出す先は既定で作業フォルダーの reports。戻り値は結果（Summary、Users、JsonPath、CsvPath）。
        AD is read from the combined OU scopes before and after the change (the whole domain if either has no OU scope).
        By default, only the changed mappings are evaluated (-AllMappings evaluates all of them). parseExpression results are
        cached in cache/parse-cache.json in the workspace folder (the API is not called again for the same expression and the same values of the attributes it uses).
        Calls that are not in the cache are made in parallel before the evaluation (-ThrottleLimit, default 8; 1 makes them one at a time).
        By default, the result (JSON, CSV, and the HTML report) contains only the attribute rows whose values change and the users to list.
        Attribute rows that do not change (and whose values in Entra do not change either) and users with no change are only counted. Use -IncludeUnchanged to include them.
        The output goes to reports in the workspace folder by default. Returns the result (Summary, Users, JsonPath, CsvPath).
        結果には、変更後のスキーマでのスコープと上限の点検（Checks。Test-CssSyncScope と同じ項目のうち、読んだユーザーからわかるもの）も入れる。
        The result also contains the scope and limits checks for the after schema (Checks: the items of Test-CssSyncScope that the users read can show).
    .PARAMETER Migration
        移行前の突き合わせ。ステージングを始めずに、同期ジョブの今のスキーマのすべてのマッピングで評価し、
        Entra の今の値（Connect Sync が書いた値）と比べる。移行ツールが作った、まだ有効にしていない構成で使うことを想定している
        （無効の構成のジョブでは、まだ試していない）。Entra のユーザーは全員を読み、次も調べる。
        - Entra で同期しているユーザー（onPremisesSyncEnabled）のうち、このスキーマでは同期の対象にならない人（スコープ外、読んだ AD にいない）
        - このスキーマのマッピングにない属性で、Entra に値があるもの（Cloud Sync に移ると、その値は更新されない）
        ステージング中なら、退避したスキーマと変更後のスキーマを使う。-BeforeSchemaPath か -AfterSchemaPath の片方だけなら、両方に使う。
        Pre-migration comparison. Without starting staging, evaluates all mappings of the sync job's current schema and compares the results with
        the current values in Entra (the values Connect Sync wrote). It's meant for a configuration that the migration tool created and that isn't enabled yet
        (it hasn't been tried on the job of a disabled configuration yet). All Entra users are read, and these are checked too:
        - Users synced to Entra (onPremisesSyncEnabled) that this schema doesn't sync (out of scope, or not in the AD that was read)
        - Attributes that no mapping in this schema writes but that have values in Entra (after the move to Cloud Sync, those values are no longer updated)
        During staging, the saved schema and the after schema are used. If only one of -BeforeSchemaPath and -AfterSchemaPath is given, it is used for both.
    .EXAMPLE
        Invoke-CssDiff
    .EXAMPLE
        Invoke-CssDiff -Migration
    .EXAMPLE
        Invoke-CssDiff -BeforeSchemaPath .\before.json -AfterSchemaPath .\after.json -AdSnapshotPath .\ad.json -SkipEntra
    #>
    [CmdletBinding()]
    param(
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential, [string[]]$SearchBase,
        [string[]]$Target, [switch]$AllMappings, [switch]$SkipEntra,
        [ValidateSet('Auto', 'Filter', 'All')][string]$EntraLookup = 'Auto',
        [string]$OutputPath, [switch]$IncludeUnchanged, [switch]$IncludeOutOfScope, [switch]$Migration,
        [ValidateRange(1, 16)][int]$ThrottleLimit = $script:CssDefaultThrottleLimit
    )
    $started = Get-Date
    $language = $script:CssLanguage
    if ($Migration) {
        # 移行前の突き合わせ: すべてのマッピングを評価し、Entra のユーザーは全員を読む
        if ($SkipEntra) { throw (Get-CssText '移行前の突き合わせ（-Migration）は Entra と比べるので、-SkipEntra とは一緒に使えません' 'The pre-migration comparison (-Migration) compares with Entra, so it can''t be used with -SkipEntra') }
        if (-not $script:CssConnection) { throw (Get-CssText '移行前の突き合わせ（-Migration）には、Connect-CssGraph でのサインインが要ります' 'The pre-migration comparison (-Migration) needs a sign-in with Connect-CssGraph') }
        $AllMappings = [switch]$true
        $EntraLookup = 'All'
        if (-not $BeforeSchemaPath -and -not $AfterSchemaPath) {
            $state = Get-CssStagingStateFile $WorkspacePath
            if (-not ($state -and $state.Status -eq 'Staging' -and $state.JobId -eq $script:CssConnection.JobId)) {
                $live = Save-CssSchemaFile -WorkspacePath $WorkspacePath -Label 'live'
                $BeforeSchemaPath = $live
                $AfterSchemaPath = $live
            }
        }
        elseif (-not $BeforeSchemaPath) { $BeforeSchemaPath = $AfterSchemaPath }
        elseif (-not $AfterSchemaPath) { $AfterSchemaPath = $BeforeSchemaPath }
    }
    $ctx = Initialize-CssDiffContext -BeforeSchemaPath $BeforeSchemaPath -AfterSchemaPath $AfterSchemaPath -WorkspacePath $WorkspacePath `
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings
    if ($ctx.Changes.Count -eq 0 -and -not $Migration) { Write-Warning (Get-CssText '変更前と変更後で、マッピングとスコープの設定が同じです' 'The mappings and scope settings are the same before and after the change') }

    # AD
    $objects = if ($ctx.Snapshot) { $ctx.Snapshot.Objects }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path
        $bases = if ($SearchBase) { $SearchBase } else { Get-CssSearchBase -Models $ctx.Before, $ctx.After }
        $where = if ($bases) { $bases -join '; ' } else { Get-CssText 'ドメイン全体' 'the whole domain' }
        Write-Host (Get-CssText "AD を読みます: $where" "Reading AD: $where")
        Update-CssProgress @{ Phase = (Get-CssText 'AD を読んでいます' 'Reading AD') }
        @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $bases -Attributes $attrs)
    }
    Write-Host (Get-CssText "AD のユーザー: $($objects.Count) 件" "AD users: $($objects.Count)")

    # スコープ（変更前と変更後でスコープの設定が同じなら、判定は 1 回）
    Update-CssProgress @{ Phase = (Get-CssText 'スコープを判定しています' 'Checking the scope') }
    $sameScope = Test-CssSameScope $ctx.Before $ctx.After
    $scoped = [System.Collections.Generic.List[object]]::new()
    $relevant = [System.Collections.Generic.List[object]]::new()
    foreach ($o in $objects) {
        $b = Test-CssInScope $o $ctx.Before
        $a = if ($sameScope) { $b } else { Test-CssInScope $o $ctx.After }
        $s = [pscustomobject]@{ Ad = $o; Before = $b; After = $a }
        $scoped.Add($s)
        if ($b.InScope -ne $false -or $a.InScope -ne $false) { $relevant.Add($s) }
    }
    # スコープと上限の点検（変更後のスキーマ。読んだユーザーからわかる項目だけ）
    $checks = @(Get-CssScopeCheck -Model $ctx.After -Scoped $scoped)
    Write-CssCheck @($checks | Where-Object { $_.Level -in 'Error', 'Warning' })

    # Entra
    $index = $null
    if (-not $SkipEntra) {
        Update-CssProgress @{ Phase = (Get-CssText 'Entra のユーザーを読んでいます' 'Reading Entra users') }
        $anchors = [System.Collections.Generic.List[string]]::new()
        $upns = [System.Collections.Generic.List[string]]::new()
        foreach ($s in $relevant) {
            $anchor = Get-CssSourceAnchor $s.Ad
            if ($anchor) { $anchors.Add($anchor) }
            if (-not $s.Before.InScope -and $s.After.InScope) { $upn = @(Get-CssAdValue $s.Ad 'userPrincipalName')[0]; if ($upn) { $upns.Add($upn) } }
        }
        $index = Get-CssEntraUserIndex -Anchors $anchors -UserPrincipalNames $upns -Mode $EntraLookup
        Write-Host (Get-CssText "Entra のユーザーを読みました（$($index.Mode)、ソースアンカーで $($index.ByAnchor.Count) 件）" "Read Entra users ($($index.Mode), $($index.ByAnchor.Count) by source anchor)")
    }
    $migrationResult = $null
    if ($Migration) {
        Update-CssProgress @{ Phase = (Get-CssText 'Entra の同期ユーザーと突き合わせています' 'Comparing with the users synced to Entra') }
        $migrationResult = Get-CssMigrationCheck -Model $ctx.After -Scoped $scoped -EntraIndex $index
    }

    # 評価
    $workspace = Resolve-CssWorkspace $WorkspacePath
    Initialize-CssParseCache (Join-Path $workspace 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
    $users = [System.Collections.Generic.List[object]]::new()
    $counts = [ordered]@{}
    foreach ($k in $script:CssCategoryLabels.Keys) { $counts[$k] = 0 }
    # 属性ごとの件数（ユーザーを評価するたびに数える。変わらない行を結果から除いても、件数はすべての行で数える）
    $attrCounts = [ordered]@{}
    foreach ($t in $ctx.Targets) { $attrCounts[$t] = [pscustomobject]@{ Target = $t; Changed = 0; New = 0; EntraChange = 0; Errors = 0 } }
    $i = 0
    $entraDiffUsers = 0   # Entra の今の値と違う属性があるユーザーの数（移行前の突き合わせで出す）
    $joinCounts = [ordered]@{ SourceAnchor = 0; UpnCandidate = 0; None = 0 }   # スコープに入るユーザーの紐付け（移行前の突き合わせで出す）
    $activity = Get-CssText '差分の評価' 'Evaluating the changes'
    $phase = Get-CssText '評価しています' 'Evaluating'
    $unit = Get-CssText '人' 'users'
    try {
        # まだキャッシュにない parseExpression の呼び出しを、前もって並列で行う（同じ式と入力は 1 回だけ）
        Update-CssProgress @{ Phase = (Get-CssText '評価する式を集めています' 'Collecting the expressions to evaluate') }
        $reqs = @(foreach ($s in $relevant) { Get-CssUserParseRequest -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -ScopeBefore $s.Before -ScopeAfter $s.After })
        $prefetched = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit $ThrottleLimit
        $reqs = $null   # 結果はキャッシュに入ったので、要求の一覧は持たない（人数が多いとメモリを使う）
        if ($prefetched) { Write-Host (Get-CssText "parseExpression を並列（$ThrottleLimit 本）で $prefetched 回呼びました" "Called parseExpression $prefetched times in parallel ($ThrottleLimit at a time)") }
        foreach ($s in $scoped) {
            $i++
            $isRelevant = $s.Before.InScope -ne $false -or $s.After.InScope -ne $false
            if (-not $isRelevant) { $counts['OutOfScope']++; if (-not $IncludeOutOfScope) { continue } }
            $st = $script:CssParseStats
            Write-Progress -Activity $activity -Status (Get-CssText "$i / $($scoped.Count)（API で $($st.Api) 回、保存した結果を使って $($st.Cache) 回）" "$i / $($scoped.Count) ($($st.Api) API calls, $($st.Cache) from saved results)") -PercentComplete ([int](100 * $i / [math]::Max(1, $scoped.Count)))
            Update-CssProgress @{ Phase = $phase; Done = $i; Total = $scoped.Count; Unit = $unit; Current = @(Get-CssAdValue $s.Ad 'sAMAccountName')[0] }
            $u = Invoke-CssUserDiff -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index -ScopeBefore $s.Before -ScopeAfter $s.After
            if ($isRelevant) { $counts[$u.Category]++ }
            $kept = [System.Collections.Generic.List[object]]::new()
            if ($u.EntraChanges.Count) { $entraDiffUsers++ }
            if ($s.After.InScope -eq $true -and $joinCounts.Contains("$($u.Join)")) { $joinCounts["$($u.Join)"]++ }
            foreach ($row in $u.Attributes) {
                $ac = $attrCounts[$row.Target]
                if ($ac) {
                    if ($row.Status -in 'Changed', 'Added', 'Removed') { $ac.Changed++ }
                    elseif ($row.Status -eq 'New') { $ac.New++ }
                    elseif ($row.Status -eq 'Error') { $ac.Errors++ }
                    if ($row.EntraWillChange) { $ac.EntraChange++ }
                }
                if ($IncludeUnchanged -or $row.Status -notin 'Same', 'NoMapping' -or $row.EntraWillChange) { $kept.Add($row) }
            }
            if (-not $IncludeUnchanged) {
                # 変わらない行は結果に入れない。変化なしで、出す行も紐付けの注記もないユーザーは、件数だけを数える
                if ($u.Category -eq 'NoChange' -and $kept.Count -eq 0 -and -not $u.JoinNote) { if ($i % 50 -eq 0) { Save-CssParseCache }; continue }
                $u.Attributes = $kept.ToArray()
            }
            $users.Add($u)
            if ($i % 50 -eq 0) { Save-CssParseCache }
        }
    }
    finally {
        Write-Progress -Activity $activity -Completed
        Save-CssParseCache
    }

    $attrSummary = @($attrCounts.Values)
    if ($migrationResult) {
        $migrationResult | Add-Member -NotePropertyName EntraDiffUsers -NotePropertyValue $entraDiffUsers
        $migrationResult | Add-Member -NotePropertyName InScopeByJoin -NotePropertyValue ([pscustomobject]$joinCounts)
    }
    $summary = [pscustomobject]@{
        Users       = $objects.Count
        Categories  = [pscustomobject]$counts
        Attributes  = @($attrSummary)
        Api         = $script:CssParseStats.Api
        CacheHits   = $script:CssParseStats.Cache
        Local       = $script:CssParseStats.Local
        ApiSec      = [math]::Round($script:CssParseStats.ApiMs / 1000, 1)
        Parallel    = $ThrottleLimit
        ElapsedSec  = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    }
    $result = [pscustomobject]@{
        Format        = 'CloudSyncStaging.Diff/1'
        GeneratedAt   = (Get-Date).ToString('o')
        # Staging（ルールの変更の差分）か Migration（移行前の突き合わせ）
        Mode          = $(if ($Migration) { 'Migration' } else { 'Staging' })
        # 注記や理由を書いた言語（ja か en）。HTML レポートの表示もこの言語にする
        Language      = $language
        Configuration = if ($script:CssConnection) { $script:CssConnection.ConfigurationName } else { $null }
        JobId         = if ($script:CssConnection) { $script:CssConnection.JobId } else { $null }
        BeforeSchema  = [pscustomobject]@{ Path = $ctx.Before.Path; Version = $ctx.Before.Version }
        AfterSchema   = [pscustomobject]@{ Path = $ctx.After.Path; Version = $ctx.After.Version; Source = $ctx.AfterSource }
        AdSource      = if ($ctx.Snapshot) { Get-CssText "snapshot: $AdSnapshotPath（$($ctx.Snapshot.ExportedAt)）" "snapshot: $AdSnapshotPath ($($ctx.Snapshot.ExportedAt))" } else { "ldap: $($ctx.Domain.Server)" }
        Domain        = [pscustomobject]@{ Fqdn = $ctx.Domain.Fqdn; NetBiosName = $ctx.Domain.NetBiosName }
        EntraCompared = -not $SkipEntra
        AllMappings   = [bool]$AllMappings
        # 変わらない属性の行と、変化なしのユーザーを除いたか（-IncludeUnchanged でないとき）。レポートはこれを見て表示を変える
        UnchangedOmitted = -not $IncludeUnchanged
        Targets       = @($ctx.Targets)
        SchemaChanges = @($ctx.Changes)
        Warnings      = @($ctx.Warnings)
        Checks        = @($checks)
        Migration     = $migrationResult
        Summary       = $summary
        Users         = @($users)
    }

    $outDir = if ($OutputPath) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) } else { Join-Path $workspace 'reports' }
    $null = New-Item -ItemType Directory -Force -Path $outDir
    $stamp = '{0:yyyyMMdd-HHmmss}' -f $started
    $jsonPath = Join-Path $outDir "diff-$stamp.json"
    $csvPath = Join-Path $outDir "diff-$stamp.csv"
    $htmlPath = Join-Path $outDir "diff-$stamp.html"
    $result | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $jsonPath -Encoding utf8
    $csvRows = @($users | ForEach-Object { ConvertTo-CssDiffCsvRow -User $_ -IncludeUnchanged:$IncludeUnchanged })
    if ($csvRows.Count) { $csvRows | Export-Csv -LiteralPath $csvPath -Encoding utf8BOM }
    else { Set-Content -LiteralPath $csvPath -Value '"Category","SamAccountName","UserPrincipalName","DistinguishedName","EntraId","Attribute","Status","Before","After","Entra","EntraWillChange","Error","Note"' -Encoding utf8BOM }
    Write-CssReportFile -Diff $result -Path $htmlPath

    $categoryText = ($counts.GetEnumerator() | ForEach-Object { "$(Get-CssCategoryLabel $_.Key) $($_.Value)" }) -join (Get-CssText '、' ', ')
    Write-Host (Get-CssText "分類: $categoryText" "Categories: $categoryText")
    $summaryText = Get-CssApiSummaryText -ThrottleLimit $ThrottleLimit
    Write-Host (Get-CssText "式の評価: $summaryText。全体 $($summary.ElapsedSec) 秒" "Expression evaluation: $summaryText. Total $($summary.ElapsedSec) s")
    if ($migrationResult) { Write-CssMigrationSummary -Migration $migrationResult -Attributes $attrSummary }
    Write-Host "HTML: $htmlPath"
    Write-Host "JSON: $jsonPath"
    Write-Host "CSV: $csvPath"
    $result | Add-Member -NotePropertyName JsonPath -NotePropertyValue $jsonPath
    $result | Add-Member -NotePropertyName CsvPath -NotePropertyValue $csvPath
    $result | Add-Member -NotePropertyName HtmlPath -NotePropertyValue $htmlPath -PassThru
}

function Export-CssDiffReport {
    <#
    .SYNOPSIS
        差分の JSON（Invoke-CssDiff が書き出したもの）から、単一ファイルの HTML レポートを作る。作ったファイルのパスを返す。
        Creates a single-file HTML report from a diff JSON file (written by Invoke-CssDiff). Returns the path of the created file.
    .DESCRIPTION
        Invoke-CssDiff は HTML も書き出すので、これは JSON から作り直すときに使う。
        レポートは差分のデータを JSON で埋め込んだ 1 つのファイルで、ブラウザーで開くと、分類や属性での絞り込み、検索、
        ユーザーごとの属性の変更前後と Entra の現在値の比較ができる。外部のファイルやネットワークには何も取りに行かない。
        Invoke-CssDiff also writes the HTML, so use this to rebuild the report from the JSON.
        The report is one file with the diff data embedded as JSON. Open it in a browser to filter by category or attribute, search,
        and compare each user's attributes before and after the change with the current values in Entra. It loads no external files and uses no network.
    .EXAMPLE
        Export-CssDiffReport -Path .\staging\reports\diff-20261218-111451.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)][Alias('JsonPath')][string]$Path,
        [string]$OutputPath
    )
    process {
        $full = (Resolve-Path -LiteralPath $Path).ProviderPath
        $diff = Get-Content -LiteralPath $full -Raw | ConvertFrom-Json -Depth 50 -DateKind String
        if ($diff.Format -ne 'CloudSyncStaging.Diff/1') { throw (Get-CssText "差分の JSON の形式が違います: $($diff.Format)" "The diff JSON has an unexpected format: $($diff.Format)") }
        $out = if ($OutputPath) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) } else { [System.IO.Path]::ChangeExtension($full, '.html') }
        Write-CssReportFile -Diff $diff -Path $out
        $out
    }
}
