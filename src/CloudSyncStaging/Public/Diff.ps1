function Initialize-CssDiffContext {
    <# 差分の評価に要るもの（スキーマ、変わったもの、評価する属性、AD の取得元）をまとめる #>
    param(
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [string[]]$Target, [switch]$AllMappings,
        [ValidateSet('User', 'Group')][string]$ObjectType = 'User'
    )
    $afterSource = 'file'
    if (-not $BeforeSchemaPath -or -not $AfterSchemaPath) {
        $r = Resolve-CssStagingSchema $WorkspacePath
        if (-not $BeforeSchemaPath) { $BeforeSchemaPath = $r.Before }
        if (-not $AfterSchemaPath) { $AfterSchemaPath = $r.After; $afterSource = $r.AfterSource }
    }
    $before = Read-CssSchemaModel -Path $BeforeSchemaPath -Label 'before' -Kind $ObjectType
    $after = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after' -Kind $ObjectType
    $warnings = [System.Collections.Generic.List[string]]::new()
    # グループを評価するときは、メンバーのユーザーのスコープを判定するので、ユーザーのモデルも読む
    $userBefore = $null; $userAfter = $null
    $kinds = @('User')
    if ($ObjectType -eq 'Group') {
        $kinds = @('User', 'Group')
        try { $userBefore = Read-CssSchemaModel -Path $BeforeSchemaPath -Label 'before' } catch { $userBefore = $null }
        try { $userAfter = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after' } catch { $userAfter = $null }
        if (-not $userBefore -or -not $userAfter) { $warnings.Add((Get-CssText 'スキーマにユーザーの object mapping がありません。グループのメンバーのユーザーは、スコープに入らないとして比べます' 'The schema has no object mapping for users. Users who are group members are treated as out of scope')) }
    }
    foreach ($w in $before.Warnings) { $warnings.Add((Get-CssText "変更前: $w" "Before: $w")) }
    foreach ($w in $after.Warnings) { $warnings.Add((Get-CssText "変更後: $w" "After: $w")) }
    $changes = @(Compare-CssSchemaModel -Before $before -After $after | ForEach-Object { $_ | Add-Member -NotePropertyName ObjectType -NotePropertyValue $ObjectType -PassThru -Force })
    $targets = Get-CssDiffTarget -Before $before -After $after -Changes $changes -Extra $Target -All:$AllMappings

    $snapshot = $null
    $domain = $null
    if ($AdSnapshotPath) {
        $snapshot = Read-CssAdSnapshot -Path $AdSnapshotPath
        $domain = $snapshot.Domain
        $need = Get-CssRequiredAdAttribute -SchemaPath $before.Path, $after.Path -ObjectType $kinds
        $missing = @($need | Where-Object { $n = $_; -not ($snapshot.Attributes | Where-Object { $_ -ieq $n }) })
        if ($missing.Count) { $warnings.Add((Get-CssText "AD のスナップショットに読んでいない属性があります（値がないものとして評価します）: $($missing -join ', ')" "The AD snapshot does not include some attributes (they are evaluated as having no value): $($missing -join ', ')")) }
        if ($ObjectType -eq 'Group' -and -not $snapshot.HasGroups -and @($snapshot.Groups).Count -eq 0) {
            $warnings.Add((Get-CssText 'AD のスナップショットにグループがありません。Export-CssAdSnapshot -IncludeGroups（モジュールのないマシンでは tools/Export-CssAdSnapshot.ps1 -IncludeGroups）で書き出し直してください' 'The AD snapshot has no groups. Export it again with Export-CssAdSnapshot -IncludeGroups (on a machine without the module, tools/Export-CssAdSnapshot.ps1 -IncludeGroups)'))
        }
        $uncovered = @(Get-CssSnapshotUncoveredBase -Snapshot $snapshot -Models @($before, $after, $userBefore, $userAfter | Where-Object { $_ }))
        if ($uncovered.Count) { $warnings.Add((Get-CssText "AD のスナップショットは、スコープの次の場所を読んでいません。そこにいるユーザーは評価に入りません（スナップショットを書き出し直してください）: $($uncovered -join '; ')" "The AD snapshot doesn't cover these scope locations. Users there aren't evaluated (export the snapshot again): $($uncovered -join '; ')")) }
    }
    else {
        $domain = Get-CssAdDomainInfo -Server $Server -Credential $Credential
    }
    foreach ($w in $warnings) { Write-Warning $w }
    [pscustomobject]@{
        ObjectType  = $ObjectType
        Before      = $before
        After       = $after
        UserBefore  = $userBefore
        UserAfter   = $userAfter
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
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0; Sim = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $reqs = @(Get-CssUserParseRequest -AdObject $ad[0] -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain)
        $null = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit $ThrottleLimit
        $u = Invoke-CssUserDiff -AdObject $ad[0] -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index
    }
    finally { Save-CssParseCache }
    if ($Raw) { return $u }
    Write-CssObjectTestResult -Object $u -Context $ctx -ThrottleLimit $ThrottleLimit -Stopwatch $sw -EntraCompared ([bool]$index)
}

function Write-CssObjectTestResult {
    <# Test-CssUser と Test-CssGroup の結果を画面に出し、属性ごとの行を返す #>
    param([Parameter(Mandatory)]$Object, [Parameter(Mandatory)]$Context, [int]$ThrottleLimit, $Stopwatch, [bool]$EntraCompared = $true)
    $u = $Object
    $ctx = $Context
    $summaryText = Get-CssApiSummaryText -ThrottleLimit $ThrottleLimit
    $elapsed = [math]::Round($Stopwatch.Elapsed.TotalSeconds, 1)
    Write-Host (Get-CssText "$($u.SamAccountName)（$($u.DistinguishedName)）: $($u.CategoryLabel)" "$($u.SamAccountName) ($($u.DistinguishedName)): $($u.CategoryLabel)")
    Write-Host (Get-CssText "  スコープ: 変更前 $($u.InScopeBefore)$(if ($u.ScopeReasonBefore) { "（$($u.ScopeReasonBefore)）" })、変更後 $($u.InScopeAfter)$(if ($u.ScopeReasonAfter) { "（$($u.ScopeReasonAfter)）" })" `
            "  Scope: before $($u.InScopeBefore)$(if ($u.ScopeReasonBefore) { " ($($u.ScopeReasonBefore))" }), after $($u.InScopeAfter)$(if ($u.ScopeReasonAfter) { " ($($u.ScopeReasonAfter))" })")
    Write-Host (Get-CssText "  評価: $summaryText。全体 $elapsed 秒" "  Evaluation: $summaryText. Total $elapsed s")
    # 紐付けの結果（画面とレポートの joinLabel と同じ文言）
    $joinText = switch ("$($u.Join)") {
        'SourceAnchor' { Get-CssText 'ソースアンカーで一致' 'Matched by source anchor' }
        'UpnCandidate' { Get-CssText 'UPN が同じユーザーがいる' 'A user with the same UPN exists' }
        'Sid' { Get-CssText 'SID で一致' 'Matched by SID' }
        'None' {
            if (-not $EntraCompared) { Get-CssText 'Entra と比べていません' 'Not compared with Entra' }
            elseif ("$($u.ObjectType)" -ieq 'group') { Get-CssText 'Entra に一致するグループなし（同期すると新しく作られる）' 'No matching group in Entra (it would be created by sync)' }
            else { Get-CssText 'Entra に一致するユーザーなし（同期すると新しく作られる）' 'No matching user in Entra (it would be created by sync)' }
        }
        default { "$($u.Join)" }
    }
    Write-Host (Get-CssText "  紐付け: $joinText$(if ($u.EntraId) { "（Entra の ID $($u.EntraId)）" })$(if ($u.JoinNote) { "。$($u.JoinNote)" })" `
            "  Matching: $joinText$(if ($u.EntraId) { " (Entra object ID $($u.EntraId))" })$(if ($u.JoinNote) { ". $($u.JoinNote)" })")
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

function Test-CssGroupIdentity {
    <# DN、sAMAccountName、cn のどれかが Identity と同じグループか（大文字小文字は区別しない） #>
    param($AdObject, [string]$Identity)
    if ($AdObject.DistinguishedName -ieq $Identity) { return $true }
    foreach ($n in 'sAMAccountName', 'cn') { foreach ($v in @(Get-CssAdValue $AdObject $n)) { if ($v -ieq $Identity) { return $true } } }
    $false
}

function New-CssGroupEvaluationInput {
    <#
        グループの評価に要る AD のオブジェクトを読み、スコープを判定する。
        グループはスキーマの OU のスコープの場所から全部読み（メンバーの入れ子のグループの判定に使う）、評価するもの（Targets）を -SearchBase か -Identity で選ぶ。
        メンバーの突き合わせに使うユーザーは、ユーザーのスキーマの OU のスコープの場所から読む。
        戻り値: Scoped（読んだグループ全部と判定）、Targets（評価するもの）、Users、MemberContext
    #>
    param([Parameter(Mandatory)]$Context, [string]$Server, [System.Management.Automation.PSCredential]$Credential, [string[]]$SearchBase, [string]$Identity)
    $ctx = $Context
    $attrs = $null
    if ($ctx.Snapshot) {
        $groups = @($ctx.Snapshot.Groups)
        $users = @($ctx.Snapshot.Objects)
    }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path -ObjectType User, Group
        $gb = Get-CssSearchBase -Models $ctx.Before, $ctx.After
        $where = if ($gb) { $gb -join '; ' } else { Get-CssText 'ドメイン全体' 'the whole domain' }
        Write-Host (Get-CssText "AD のグループを読みます: $where" "Reading AD groups: $where")
        Update-CssProgress @{ Phase = (Get-CssText 'AD を読んでいます' 'Reading AD') }
        $groups = @(Read-CssAdGroup -Server $Server -Credential $Credential -SearchBase $gb -Attributes $attrs)
        $users = @()
        if ($ctx.UserBefore -or $ctx.UserAfter) {
            $ub = Get-CssSearchBase -Models @($ctx.UserBefore, $ctx.UserAfter | Where-Object { $_ })
            $where = if ($ub) { $ub -join '; ' } else { Get-CssText 'ドメイン全体' 'the whole domain' }
            Write-Host (Get-CssText "メンバーの突き合わせのため、AD のユーザーを読みます: $where" "Reading AD users to match the members: $where")
            $users = @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $ub -Attributes $attrs)
        }
    }
    $sameScope = Test-CssSameScope $ctx.Before $ctx.After
    $scoped = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($g)
        $b = Test-CssInScope $g $ctx.Before
        $a = if ($sameScope) { $b } else { Test-CssInScope $g $ctx.After }
        $s = [pscustomobject]@{ Ad = $g; Before = $b; After = $a }
        $scoped.Add($s)
        $s
    }
    foreach ($g in $groups) { $null = & $add $g }
    $targets = $null
    if ($Identity) {
        $targets = @(foreach ($s in $scoped) { if (Test-CssGroupIdentity $s.Ad $Identity) { $s } })
        if ($targets.Count -eq 0 -and -not $ctx.Snapshot) {
            # スコープの場所の外にあるグループ（スコープ外になる）も、名前で探す
            $targets = @(foreach ($g in @(Read-CssAdGroup -Server $Server -Credential $Credential -Attributes $attrs -Identity $Identity)) { & $add $g })
        }
    }
    elseif ($SearchBase) {
        $bases = @($SearchBase | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        Write-Host (Get-CssText "評価するグループを、次の OU の中に絞ります: $($bases -join '; ')" "Narrowing the groups to evaluate to these OUs: $($bases -join '; ')")
        $targets = @(foreach ($s in $scoped) { foreach ($b in $bases) { if (Test-CssDnUnder -Dn "$($s.Ad.DistinguishedName)" -Container $b) { $s; break } } })
    }
    else { $targets = $scoped.ToArray() }
    $scopeBases = Get-CssSearchBase -Models @($ctx.Before, $ctx.After, $ctx.UserBefore, $ctx.UserAfter | Where-Object { $_ })
    $mc = New-CssMemberContext -Users $users -UserBefore $ctx.UserBefore -UserAfter $ctx.UserAfter -Groups $scoped -ScopeBases $scopeBases
    [pscustomobject]@{ Scoped = $scoped.ToArray(); Targets = @($targets); Users = $users; MemberContext = $mc }
}

function Test-CssGroup {
    <#
    .SYNOPSIS
        グループ 1 件について、スコープ判定、紐付け、属性ごとの変更前後と Entra の現在値を出す。
        Shows, for one group, the scope result, the matching, and each attribute before and after the change along with the current value in Entra.
    .DESCRIPTION
        Test-CssUser のグループ版。Entra のグループとは SID（onPremisesSecurityIdentifier）で紐付ける
        （同期ジョブは objectGUID で紐付けるが、Graph の group にはその値がない）。
        メンバー（Member）は、AD のメンバーのうち同期の対象になるもの（変更前と変更後のスキーマで、それぞれスコープに入るユーザーとグループ）を、
        Entra のグループのメンバー（ユーザーはソースアンカー、グループは SID で AD に戻したもの）と比べる。
        そのため、グループのメンバーを判定する AD のユーザーとグループも読む。Entra と比べるには Connect-CssGraph -IncludeGroups でサインインする。
        AD のスナップショットを使うときは、Export-CssAdSnapshot -IncludeGroups で書き出したものを使う。
        The group version of Test-CssUser. Groups are matched with Entra by SID (onPremisesSecurityIdentifier)
        (the sync job matches them by objectGUID, but Graph groups don't have that value).
        For Member, the AD members that are synced (users and groups in scope with the before and the after schema) are compared with
        the members of the Entra group (mapped back to AD: users by source anchor, groups by SID).
        So the AD users and groups needed to resolve the members are also read. To compare with Entra, sign in with Connect-CssGraph -IncludeGroups.
        With an AD snapshot, use one exported with Export-CssAdSnapshot -IncludeGroups.
    .PARAMETER Identity
        グループの sAMAccountName、DN、cn のどれか
        The group's sAMAccountName, DN, or cn
    .EXAMPLE
        Test-CssGroup -Identity 'CS Sales' -AllMappings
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
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings -ObjectType Group
    $in = New-CssGroupEvaluationInput -Context $ctx -Server $Server -Credential $Credential -Identity $Identity
    $found = @($in.Targets)
    if ($found.Count -eq 0) { throw (Get-CssText "AD にグループ $Identity が見つかりません" "Group $Identity was not found in AD") }
    if ($found.Count -gt 1) { throw (Get-CssText "AD にグループ $Identity が $($found.Count) 件あります" "AD has $($found.Count) groups that match $Identity") }
    $s = $found[0]
    $index = $null
    if (-not $SkipEntra) { $index = Get-CssEntraGroupIndex -Sids @(Get-CssObjectAnchor $s.Ad Group) -Mode Filter }
    Initialize-CssParseCache (Join-Path (Resolve-CssWorkspace $WorkspacePath) 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0; Sim = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $reqs = @(Get-CssUserParseRequest -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -ScopeBefore $s.Before -ScopeAfter $s.After)
        $null = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit $ThrottleLimit
        $u = Invoke-CssUserDiff -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index `
            -ScopeBefore $s.Before -ScopeAfter $s.After -Kind Group -MemberContext $in.MemberContext
    }
    finally { Save-CssParseCache }
    if ($Raw) { return $u }
    Write-CssObjectTestResult -Object $u -Context $ctx -ThrottleLimit $ThrottleLimit -Stopwatch $sw -EntraCompared ([bool]$index)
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
    .PARAMETER EvaluationMode
        関数の式の評価のしかた。Api（既定）、Sample、Simulate。どれでも、保存した parseExpression の結果（キャッシュ）があれば使う。
        - Api: すべてを parseExpression で評価する。結果は確かだが、人数とマッピングが多いと時間がかかる（並列 8 本で 1 秒に約 8.7 回）。
          保存した結果にない呼び出しが 2,000 回以上のときは、見込みの時間を出す。対象を OU で絞る（-SearchBase）ことを勧める
        - Sample: すべてをローカルで評価（シミュレーション）し、式ごとに入力の形の違うもの（IIF などの分かれ方、値の数や長さ、空白、英数字以外、
          式の中の文字列との関係で分ける）を -SampleSize 件（既定 20）まで選んで、parseExpression でも評価する。
          サンプルがすべて一致した式は、残りをシミュレーションの値にする。1 つでも違えば、その式はすべて parseExpression で評価する
        - Simulate: シミュレーションの値を使う。式ごとに -SampleSize 件（既定 5）を parseExpression でも評価して確かめ、違ったものは parseExpression の値を使って警告する。
          -SampleSize 0 なら parseExpression では確かめない。サインインしていなければ parseExpression をまったく呼ばない（シミュレーションできない式はエラーになる）
        シミュレーションは、検証テナントの parseExpression に送った 975 件の試験の結果に合わせてある。確かめていない関数や引数の形は
        シミュレーションせず、parseExpression で評価する。結果の Evaluation に、式ごとの内訳（シミュレーション、API、サンプル、違ったもの）が入る。
        How function expressions are evaluated: Api (default), Sample, or Simulate. In every mode, saved parseExpression results (the cache) are used when present.
        - Api: Evaluates everything with parseExpression. The results are reliable, but with many users and mappings it takes time (about 8.7 calls/s with 8 in parallel).
          When 2,000 or more calls are not in the saved results, the expected time is shown. Narrowing the users by OU (-SearchBase) is recommended
        - Sample: Evaluates everything locally (simulation), then for each expression selects up to -SampleSize inputs (default 20) that differ in shape
          (the branches taken in IIF and similar functions, the number and length of values, spaces, non-alphanumeric characters, and how values relate to the strings in the expression)
          and evaluates them with parseExpression too. If all samples of an expression match, the rest use the simulated values. If any differs, the whole expression is evaluated with parseExpression
        - Simulate: Uses the simulated values. For each expression, -SampleSize inputs (default 5) are checked with parseExpression; any that differ use the parseExpression value, with a warning.
          With -SampleSize 0, nothing is checked. Without a sign-in, parseExpression is not called at all (expressions that can't be simulated become errors)
        The simulation matches the results of 975 tests sent to parseExpression in a test tenant. Functions and argument forms that were not tested
        are not simulated; they are evaluated with parseExpression. Evaluation in the result has the breakdown per expression (simulated, API, samples, mismatches).
    .PARAMETER SampleSize
        式ごとのサンプル数（-EvaluationMode Sample は既定 20、Simulate は既定 5）。
        The number of samples per expression (default 20 for -EvaluationMode Sample and 5 for Simulate).
    .PARAMETER SearchBase
        評価するユーザーを、この OU（DN）の中に絞る。LDAP ではこの OU だけを読み、AD のスナップショットでは DN で絞る。
        Narrows the users to evaluate to these OUs (DNs). With LDAP, only these OUs are read; with an AD snapshot, the users are filtered by DN.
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
    .PARAMETER ObjectType
        評価するオブジェクトの種類。User（既定）か Group。Group では、スキーマのグループの object mapping で、スコープに入りうるグループを評価する。
        Entra のグループとは SID で紐付け、メンバーは同期の対象になるメンバー（スコープに入るユーザーとグループ）を比べる（Test-CssGroup の説明を参照）。
        Entra と比べるには Connect-CssGraph -IncludeGroups でサインインする。AD のスナップショットは Export-CssAdSnapshot -IncludeGroups で書き出したものを使う。
        The type of object to evaluate: User (default) or Group. With Group, the groups that can be in scope are evaluated with the schema's object mapping for groups.
        Entra groups are matched by SID, and for Member the members that are synced (users and groups in scope) are compared (see Test-CssGroup).
        To compare with Entra, sign in with Connect-CssGraph -IncludeGroups. Use an AD snapshot exported with Export-CssAdSnapshot -IncludeGroups.
    .EXAMPLE
        Invoke-CssDiff
    .EXAMPLE
        Invoke-CssDiff -ObjectType Group -AllMappings
    .EXAMPLE
        Invoke-CssDiff -EvaluationMode Sample
    .EXAMPLE
        Invoke-CssDiff -SearchBase 'OU=Pilot,DC=contoso,DC=com'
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
        [ValidateRange(1, 16)][int]$ThrottleLimit = $script:CssDefaultThrottleLimit,
        [ValidateSet('Api', 'Sample', 'Simulate')][string]$EvaluationMode = 'Api',
        [ValidateRange(0, 1000)][int]$SampleSize,
        [ValidateSet('User', 'Group')][string]$ObjectType = 'User'
    )
    $started = Get-Date
    $isGroup = $ObjectType -eq 'Group'
    $language = $script:CssLanguage
    # サンプル数（省略したときはモードの既定。-1 で渡す）
    $sampleCount = if ($PSBoundParameters.ContainsKey('SampleSize')) { $SampleSize } else { -1 }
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
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings -ObjectType $ObjectType
    if ($isGroup -and -not $SkipEntra) { Assert-CssGroupScope }
    if ($ctx.Changes.Count -eq 0 -and -not $Migration) { Write-Warning (Get-CssText '変更前と変更後で、マッピングとスコープの設定が同じです' 'The mappings and scope settings are the same before and after the change') }

    # AD
    $groupInput = $null
    $objects = if ($isGroup) {
        $groupInput = New-CssGroupEvaluationInput -Context $ctx -Server $Server -Credential $Credential -SearchBase $SearchBase
        @($groupInput.Targets | ForEach-Object { $_.Ad })
    }
    elseif ($ctx.Snapshot) {
        if ($SearchBase) {
            # スナップショットのユーザーを、指定した OU の中に絞る
            $bases = @($SearchBase | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
            Write-Host (Get-CssText "AD のスナップショットのユーザーを、次の OU の中に絞ります: $($bases -join '; ')" "Narrowing the AD snapshot users to these OUs: $($bases -join '; ')")
            @(foreach ($o in $ctx.Snapshot.Objects) { $dn = "$($o.DistinguishedName)"; foreach ($b in $bases) { if (Test-CssDnUnder -Dn $dn -Container $b) { $o; break } } })
        }
        else { $ctx.Snapshot.Objects }
    }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path
        $bases = if ($SearchBase) { $SearchBase } else { Get-CssSearchBase -Models $ctx.Before, $ctx.After }
        $where = if ($bases) { $bases -join '; ' } else { Get-CssText 'ドメイン全体' 'the whole domain' }
        Write-Host (Get-CssText "AD を読みます: $where" "Reading AD: $where")
        Update-CssProgress @{ Phase = (Get-CssText 'AD を読んでいます' 'Reading AD') }
        @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $bases -Attributes $attrs)
    }
    if ($isGroup) { Write-Host (Get-CssText "AD のグループ: $($objects.Count) 件（メンバーの突き合わせに読んだユーザー $(@($groupInput.Users).Count) 件）" "AD groups: $($objects.Count) ($(@($groupInput.Users).Count) users read to match the members)") }
    else { Write-Host (Get-CssText "AD のユーザー: $($objects.Count) 件" "AD users: $($objects.Count)") }

    # スコープ（変更前と変更後でスコープの設定が同じなら、判定は 1 回）
    Update-CssProgress @{ Phase = (Get-CssText 'スコープを判定しています' 'Checking the scope') }
    $sameScope = Test-CssSameScope $ctx.Before $ctx.After
    $scoped = [System.Collections.Generic.List[object]]::new()
    $relevant = [System.Collections.Generic.List[object]]::new()
    if ($isGroup) {
        # グループのスコープは New-CssGroupEvaluationInput で判定した
        foreach ($s in $groupInput.Targets) {
            $scoped.Add($s)
            if ($s.Before.InScope -ne $false -or $s.After.InScope -ne $false) { $relevant.Add($s) }
        }
    }
    else {
        foreach ($o in $objects) {
            $b = Test-CssInScope $o $ctx.Before
            $a = if ($sameScope) { $b } else { Test-CssInScope $o $ctx.After }
            $s = [pscustomobject]@{ Ad = $o; Before = $b; After = $a }
            $scoped.Add($s)
            if ($b.InScope -ne $false -or $a.InScope -ne $false) { $relevant.Add($s) }
        }
    }
    # スコープと上限の点検（変更後のスキーマ。読んだユーザーからわかる項目だけ）
    $checks = if ($isGroup) { @(Get-CssGroupScopeCheck -Model $ctx.After -Scoped $scoped) } else { @(Get-CssScopeCheck -Model $ctx.After -Scoped $scoped) }
    Write-CssCheck @($checks | Where-Object { $_.Level -in 'Error', 'Warning' })

    # Entra
    $index = $null
    if (-not $SkipEntra -and $isGroup) {
        Update-CssProgress @{ Phase = (Get-CssText 'Entra のグループを読んでいます' 'Reading Entra groups') }
        $sids = @(foreach ($s in $relevant) { Get-CssObjectAnchor $s.Ad Group })
        $index = Get-CssEntraGroupIndex -Sids $sids -Mode $EntraLookup
        Write-Host (Get-CssText "Entra のグループを読みました（$($index.Mode)、SID で $($index.ByAnchor.Count) 件）" "Read Entra groups ($($index.Mode), $($index.ByAnchor.Count) by SID)")
    }
    elseif (-not $SkipEntra) {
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
        $migrationResult = if ($isGroup) { Get-CssGroupMigrationCheck -Model $ctx.After -Scoped $scoped -EntraIndex $index } else { Get-CssMigrationCheck -Model $ctx.After -Scoped $scoped -EntraIndex $index }
    }

    # 評価
    $workspace = Resolve-CssWorkspace $WorkspacePath
    Initialize-CssParseCache (Join-Path $workspace 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0; Sim = 0 }
    $users = [System.Collections.Generic.List[object]]::new()
    $counts = [ordered]@{}
    foreach ($k in $script:CssCategoryLabels.Keys) { $counts[$k] = 0 }
    # 属性ごとの件数（ユーザーを評価するたびに数える。変わらない行を結果から除いても、件数はすべての行で数える）
    $attrCounts = [ordered]@{}
    foreach ($t in $ctx.Targets) { $attrCounts[$t] = [pscustomobject]@{ Target = $t; Changed = 0; New = 0; EntraChange = 0; Errors = 0 } }
    $i = 0
    $entraDiffUsers = 0   # Entra の今の値と違う属性があるユーザーの数（移行前の突き合わせで出す）
    $joinCounts = [ordered]@{ SourceAnchor = 0; UpnCandidate = 0; None = 0 }   # スコープに入るユーザーの紐付け（移行前の突き合わせで出す）
    if ($isGroup) { $joinCounts = [ordered]@{ Sid = 0; None = 0 } }
    $activity = Get-CssText '差分の評価' 'Evaluating the changes'
    $phase = Get-CssText '評価しています' 'Evaluating'
    $unit = if ($isGroup) { Get-CssText '個' 'groups' } else { Get-CssText '人' 'users' }
    $memberContext = if ($isGroup) { $groupInput.MemberContext } else { $null }
    try {
        # まだキャッシュにない parseExpression の呼び出しを、前もって並列で行う（同じ式と入力は 1 回だけ）
        Update-CssProgress @{ Phase = (Get-CssText '評価する式を集めています' 'Collecting the expressions to evaluate') }
        $reqs = @(foreach ($s in $relevant) { Get-CssUserParseRequest -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -ScopeBefore $s.Before -ScopeAfter $s.After })
        # 評価のしかた（Api、Sample、Simulate）に合わせて、parseExpression を呼び、シミュレーションの結果を用意する
        $evaluation = Invoke-CssEvaluationPlan -Requests $reqs -Mode $EvaluationMode -SampleSize $sampleCount -ThrottleLimit $ThrottleLimit
        $reqs = $null   # 結果はキャッシュ（とシミュレーションの表）に入ったので、要求の一覧は持たない（人数が多いとメモリを使う）
        if ($evaluation.Api -and $ThrottleLimit -gt 1) { Write-Host (Get-CssText "parseExpression を並列（$ThrottleLimit 本）で $($evaluation.Api) 回呼びました" "Called parseExpression $($evaluation.Api) times in parallel ($ThrottleLimit at a time)") }
        foreach ($s in $scoped) {
            $i++
            $isRelevant = $s.Before.InScope -ne $false -or $s.After.InScope -ne $false
            if (-not $isRelevant) { $counts['OutOfScope']++; if (-not $IncludeOutOfScope) { continue } }
            $st = $script:CssParseStats
            Write-Progress -Activity $activity -Status (Get-CssText "$i / $($scoped.Count)（API で $($st.Api) 回、保存した結果を使って $($st.Cache) 回）" "$i / $($scoped.Count) ($($st.Api) API calls, $($st.Cache) from saved results)") -PercentComplete ([int](100 * $i / [math]::Max(1, $scoped.Count)))
            Update-CssProgress @{ Phase = $phase; Done = $i; Total = $scoped.Count; Unit = $unit; Current = @(Get-CssAdValue $s.Ad 'sAMAccountName')[0] }
            $u = Invoke-CssUserDiff -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index -ScopeBefore $s.Before -ScopeAfter $s.After -Kind $ObjectType -MemberContext $memberContext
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
        $script:CssSimTable = $null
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
        Simulated   = [int]$script:CssParseStats.Sim
        ApiSec      = [math]::Round($script:CssParseStats.ApiMs / 1000, 1)
        Parallel    = $ThrottleLimit
        ElapsedSec  = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    }
    $result = [pscustomobject]@{
        Format        = 'CloudSyncStaging.Diff/1'
        GeneratedAt   = (Get-Date).ToString('o')
        # 評価したオブジェクトの種類（User か Group）。Group でも、オブジェクトの一覧の名前は Users のまま
        ObjectType    = $ObjectType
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
        Warnings      = @(@($ctx.Warnings) + @($evaluation.Warnings) | Where-Object { $_ })
        Checks        = @($checks)
        Migration     = $migrationResult
        # 評価のしかた（Api、Sample、Simulate）と、式ごとの内訳
        Evaluation    = $evaluation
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
    if ($EvaluationMode -ne 'Api') { Write-Host (Get-CssEvaluationText $evaluation) }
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
