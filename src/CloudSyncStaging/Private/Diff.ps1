# 差分の計算: 現行ルールの結果 / 変更後ルールの結果 / Entra の現在値 を突き合わせる
#
# ユーザーの分類（ルールの変更による）
#   Create      新規作成: 変更後だけスコープに入る
#   Delete      スコープ外になる（削除相当）: 変更前だけスコープに入る
#   Update      属性更新: 両方でスコープに入り、評価した属性のどれかの値が変わる
#   NoChange    変化なし: 両方でスコープに入り、値が変わらない
#   OutOfScope  スコープ外のまま
#   Unknown     スコープを判定できない（知らない演算子など）
# 属性ごとに、変更後の値が Entra の現在値と違うか（EntraWillChange）も出す。ルールの変更と関係なく
# Entra とずれている値（ドリフト）も、ここでわかる。

$script:CssCategoryLabels = [ordered]@{
    Create     = '新規作成'
    Delete     = 'スコープ外になる（削除相当）'
    Update     = '属性更新'
    NoChange   = '変化なし'
    OutOfScope = 'スコープ外のまま'
    Unknown    = '判定できない'
}
$script:CssCategoryLabelsEn = [ordered]@{
    Create     = 'Create'
    Delete     = 'Leaves scope (treated as delete)'
    Update     = 'Attribute update'
    NoChange   = 'No change'
    OutOfScope = 'Stays out of scope'
    Unknown    = 'Cannot determine'
}

function Get-CssCategoryLabel {
    <# 分類の表示名（今の言語） #>
    param([string]$Category)
    Get-CssText "$($script:CssCategoryLabels[$Category])" "$($script:CssCategoryLabelsEn[$Category])"
}

function Get-CssDiffTarget {
    <# 評価するターゲット属性。既定は変わったマッピングだけ。-All なら両方のスキーマのすべて #>
    param($Before, $After, [object[]]$Changes, [string[]]$Extra, [switch]$All)
    $set = [System.Collections.Generic.List[string]]::new()
    $add = { param($t) if ($t -and -not $set.Contains($t)) { $set.Add($t) } }
    if ($All) { foreach ($t in @($Before.Effective.Keys) + @($After.Effective.Keys)) { & $add $t } }
    foreach ($c in $Changes) { if ($c.Kind -eq 'Mapping') { & $add $c.Target } }
    foreach ($t in $Extra) { & $add $t }
    @($set)
}

function Format-CssValue {
    param($Values)
    if ($null -eq $Values) { return $null }
    (@($Values) | ForEach-Object { "$_" }) -join '; '
}

function Get-CssUpnLocalPart([string]$Upn) { if ($Upn) { ($Upn -split '@')[0] } }

function Get-CssApiSummaryText {
    <# parseExpression の呼び出しの数え方の説明（CLI の出力と Web UI で使う） #>
    param([int]$ThrottleLimit)
    $s = $script:CssParseStats
    $sec = [math]::Round($s.ApiMs / 1000, 1)
    $par = if ($ThrottleLimit -gt 1 -and $s.Api -gt 1) { Get-CssText "、並列 $ThrottleLimit 本。時間は呼び出しごとの合計" "; $ThrottleLimit in parallel, time is the sum of all calls" } else { '' }
    $text = Get-CssText "API で $($s.Api) 回（$sec 秒$par）、保存した結果を使って $($s.Cache) 回、API を使わずに $($s.Local) 回" "$($s.Api) API calls ($sec s$par), $($s.Cache) from saved results, $($s.Local) without the API"
    if ($s.Sim) { $text += Get-CssText "、シミュレーションで $($s.Sim) 回" ", $($s.Sim) simulated" }
    $text
}

function Invoke-CssUserDiff {
    <#
    .SYNOPSIS
        AD のユーザー 1 件（-Kind Group ならグループ 1 件）について、変更前と変更後のルールで評価し、Entra の現在値と比べる。
        グループは SID で Entra と紐付ける。MemberContext（New-CssMemberContext）があれば、メンバー（Member）を、同期の対象になるメンバーの DN の一覧にして比べる
    #>
    param(
        [Parameter(Mandatory)]$AdObject,
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After,
        [string[]]$Targets,
        $Domain,
        $EntraIndex,
        $ScopeBefore,
        $ScopeAfter,
        [ValidateSet('User', 'Group')][string]$Kind = 'User',
        $MemberContext
    )
    $sb = if ($ScopeBefore) { $ScopeBefore } else { Test-CssInScope $AdObject $Before }
    $sa = if ($ScopeAfter) { $ScopeAfter } else { Test-CssInScope $AdObject $After }
    $anchor = Get-CssObjectAnchor $AdObject $Kind
    $upn = @(Get-CssAdValue $AdObject 'userPrincipalName')[0]
    $entra = $null
    $join = 'None'
    $joinNote = $null
    if ($EntraIndex) {
        if ($anchor -and $EntraIndex.ByAnchor.ContainsKey($anchor)) { $entra = $EntraIndex.ByAnchor[$anchor]; $join = if ($Kind -eq 'Group') { 'Sid' } else { 'SourceAnchor' } }
        elseif ($Kind -eq 'User' -and $upn -and $EntraIndex.ByUpn.ContainsKey($upn.ToLowerInvariant())) {
            $cand = $EntraIndex.ByUpn[$upn.ToLowerInvariant()]
            $join = 'UpnCandidate'
            $joinNote = if ($cand.onPremisesImmutableId) { Get-CssText "UPN が同じユーザー（$($cand.id)）がいるが、ソースアンカーが違う" "A user with the same UPN ($($cand.id)) exists, but its source anchor is different" }
            else { Get-CssText "UPN が同じクラウドのユーザー（$($cand.id)）がいる。同期すると、新しく作らずにそのユーザーに紐付けられる（ソフトマッチ）可能性がある" "A cloud user with the same UPN ($($cand.id)) exists. Sync might match the AD user to it instead of creating a new user (soft match)" }
        }
    }

    $category = if ($null -eq $sb.InScope -or $null -eq $sa.InScope) { 'Unknown' }
    elseif ($sb.InScope -and $sa.InScope) { 'NoChange' }
    elseif ($sa.InScope) { 'Create' }
    elseif ($sb.InScope) { 'Delete' }
    else { 'OutOfScope' }

    $rows = [System.Collections.Generic.List[object]]::new()
    if ($category -in 'NoChange', 'Create') {
        $n = 0
        $activity = Get-CssText "$($AdObject.DistinguishedName) の評価" "Evaluating $($AdObject.DistinguishedName)"
        foreach ($t in $Targets) {
            $n++
            if ($Targets.Count -gt 10) { Write-Progress -Id 1 -ParentId 0 -Activity $activity -Status "$n / $($Targets.Count): $t" -PercentComplete ([int](100 * $n / $Targets.Count)) }
            Update-CssProgress @{ AttrDone = $n; AttrTotal = $Targets.Count; Attr = $t }
            $bm = if ($category -eq 'NoChange' -and $Before.Effective.Contains($t)) { $Before.Effective[$t] } else { $null }
            $am = if ($After.Effective.Contains($t)) { $After.Effective[$t] } else { $null }
            $br = if ($bm) { Invoke-CssMappingEvaluation -Mapping $bm -AdObject $AdObject -Domain $Domain } else { $null }
            $ar = if ($am) { Invoke-CssMappingEvaluation -Mapping $am -AdObject $AdObject -Domain $Domain } else { $null }
            $ev = if ($entra) { Get-CssEntraValue $entra $t -Kind $Kind } else { $null }
            $notes = [System.Collections.Generic.List[string]]::new()
            if ($Kind -eq 'Group' -and $t -eq 'Member' -and $MemberContext) {
                # メンバーは参照の属性。同期の対象になるメンバーだけが Entra のメンバーになるので、スコープに入るメンバーの DN にして比べる
                $rb = $null; $ra = $null; $em = $null
                if ($br -and $br.Ok) { $rb = Resolve-CssGroupMember $br.Values $MemberContext Before; $br = [pscustomobject]@{ Ok = $true; Values = $rb.Values; Error = $null; By = $br.By; Note = $br.Note; NoFlow = $false } }
                if ($ar -and $ar.Ok) { $ra = Resolve-CssGroupMember $ar.Values $MemberContext After; $ar = [pscustomobject]@{ Ok = $true; Values = $ra.Values; Error = $null; By = $ar.By; Note = $ar.Note; NoFlow = $false } }
                if ($entra) {
                    $em = ConvertTo-CssEntraMemberValue (Get-CssEntraGroupMember $entra.id) $MemberContext
                    $ev = [pscustomobject]@{ Mapped = $true; Values = $em.Values }
                }
                foreach ($x in (Get-CssMemberNote $(if ($ra) { $ra } else { $rb }) $em)) { $notes.Add($x) }
            }

            $status = if (($br -and -not $br.Ok) -or ($ar -and -not $ar.Ok)) { 'Error' }
            elseif ($category -eq 'Create') { if ($ar) { 'New' } else { 'NoMapping' } }
            elseif (-not $bm -and -not $am) { 'NoMapping' }
            elseif (-not $bm) { 'Added' }
            elseif (-not $am) { 'Removed' }
            elseif ($br.NoFlow -ne $ar.NoFlow -or -not (Test-CssValueEqual $br.Values $ar.Values)) { 'Changed' }
            else { 'Same' }
            if ($status -eq 'Removed') { $notes.Add((Get-CssText 'マッピングがなくなる。Entra の既存の値が消えるかは未確認' 'The mapping is removed. Whether the existing value in Entra is cleared has not been verified')) }
            if ($Kind -eq 'Group' -and $t -like 'ExtensionAttribute*' -and $entra -and $ev.Mapped) { $notes.Add((Get-CssText 'グループの拡張属性（onPremisesExtensionAttributes）を Cloud Sync が Entra に書くかは未確認' 'Whether Cloud Sync writes group extension attributes (onPremisesExtensionAttributes) to Entra has not been verified')) }
            if ($ar -and $ar.NoFlow) { $notes.Add((Get-CssText '変更後の値が空なので、この属性は Entra に送られず、Entra の今の値がそのまま残る（式の IgnoreFlowIfNullOrEmpty）' 'The value after the change is empty, so this attribute is not sent to Entra and the current value in Entra stays (IgnoreFlowIfNullOrEmpty in the expression)')) }
            if ($bm -and $bm.Merged) { $notes.Add((Get-CssText '変更前の式は、AD の user と inetOrgPerson のマッピングで違う。サービスと同じく、スキーマで先に並ぶマッピングの式に値があればその値を、なければもう一方の値を使って評価した（Coalesce）' 'The expression before the change differs between the AD user and inetOrgPerson mappings. As the service does, the tool used the value of the mapping listed first in the schema, or the other value if that one is empty (Coalesce)')) }
            if ($am -and $am.Merged) { $notes.Add((Get-CssText '変更後の式は、AD の user と inetOrgPerson のマッピングで違う。サービスと同じく、スキーマで先に並ぶマッピングの式に値があればその値を、なければもう一方の値を使って評価した（Coalesce）' 'The expression after the change differs between the AD user and inetOrgPerson mappings. As the service does, the tool used the value of the mapping listed first in the schema, or the other value if that one is empty (Coalesce)')) }
            if ($br -and $br.Note) { $notes.Add($br.Note) }
            if ($ar -and $ar.Note -and -not ($br -and $br.Note -ceq $ar.Note)) { $notes.Add($ar.Note) }

            $willChange = $null
            if ($entra -and $ev.Mapped -and $ar -and $ar.Ok -and -not $ar.NoFlow) {
                $entraValues = @($ev.Values)
                if ($t -eq 'ProxyAddresses') {
                    # Entra が自動で加える <テナント>.onmicrosoft.com のアドレスは比べない（2026-12-18 Zava で確認）
                    $auto = @($entraValues | Where-Object { $_ -imatch '^smtp:[^@]+@[^@]+\.onmicrosoft\.com$' -and @($ar.Values) -inotcontains $_ })
                    if ($auto.Count) {
                        $entraValues = @($entraValues | Where-Object { $auto -notcontains $_ })
                        $notes.Add((Get-CssText "Entra が自動で加えるアドレス（$($auto -join ', ')）は比べない" "Addresses that Entra adds automatically ($($auto -join ', ')) are not compared"))
                    }
                }
                $willChange = -not (Test-CssValueEqual $ar.Values $entraValues)
                if ($willChange -and $t -eq 'Alias' -and @($ar.Values).Count -eq 0 -and $entraValues.Count -eq 1 -and $entra.userPrincipalName -and
                    $entraValues[0] -ieq (Get-CssUpnLocalPart $entra.userPrincipalName)) {
                    # 値が空のとき、Entra は mailNickname に UPN の @ の前を入れる（2026-12-18 Zava で確認）
                    $willChange = $false
                    $notes.Add((Get-CssText '値が空のため、Entra では UPN の @ の前が入る' 'The value is empty, so Entra uses the part of the UPN before the @'))
                }
                if ($willChange -and $Kind -eq 'Group' -and $t -eq 'Alias' -and @($ar.Values).Count -eq 0 -and $entraValues.Count -eq 1 -and $entra.displayName -and
                    $entraValues[0] -ceq ($entra.displayName -replace '\s', '_')) {
                    # 値が空のとき、Entra はグループの mailNickname に、表示名の空白を _ にした値を入れる（2026-12-20 Zava で、CSS Test Sales が CSS_Test_Sales になった）
                    $willChange = $false
                    $notes.Add((Get-CssText '値が空のため、Entra では表示名の空白を _ にした値が入る' 'The value is empty, so Entra uses the display name with spaces replaced by _'))
                }
                if ($willChange -and $am.FlowType -eq 'ObjectAddOnly') { $willChange = $false; $notes.Add((Get-CssText '作成のときだけ流れるマッピング（ObjectAddOnly）なので、既存のユーザーは変わらない' 'This mapping flows only when a user is created (ObjectAddOnly), so existing users do not change')) }
                if ($willChange -and $t -eq 'UserPrincipalName' -and @($ev.Values)[0] -like '*.onmicrosoft.com' -and
                    (Get-CssUpnLocalPart @($ar.Values)[0]) -ieq (Get-CssUpnLocalPart @($ev.Values)[0])) {
                    $willChange = $false
                    $notes.Add((Get-CssText 'UPN のサフィックスが Entra で確認済みのドメインでないため、Entra では onmicrosoft.com のドメインになる' 'The UPN suffix is not a verified domain in Entra, so Entra uses the onmicrosoft.com domain'))
                }
            }
            $rows.Add([pscustomobject]@{
                    Target          = $t
                    Status          = $status
                    Before          = if ($br) { @($br.Values) } else { $null }
                    After           = if ($ar) { @($ar.Values) } else { $null }
                    Entra           = if ($ev -and $ev.Mapped) { @($ev.Values) } else { $null }
                    EntraMapped     = [bool]($ev -and $ev.Mapped)
                    EntraWillChange = $willChange
                    BeforeError     = if ($br -and -not $br.Ok) { $br.Error } else { $null }
                    AfterError      = if ($ar -and -not $ar.Ok) { $ar.Error } else { $null }
                    EvaluatedBy     = $(if ($br -and $ar -and $br.By -cne $ar.By) { (@($br.By, $ar.By) | Sort-Object) -join ',' } elseif ($br) { $br.By } elseif ($ar) { $ar.By } else { '' })
                    Note            = if ($notes.Count) { $notes -join ' / ' } else { $null }
                })
        }
        if ($Targets.Count -gt 10) { Write-Progress -Id 1 -Activity $activity -Completed }
    }
    # 行の集計（多くのユーザーで呼ぶので、1 回のループで数える）
    $changedAttrs = [System.Collections.Generic.List[string]]::new()
    $entraChanges = [System.Collections.Generic.List[string]]::new()
    $errorCount = 0
    foreach ($r in $rows) {
        if ($r.Status -in 'Changed', 'Added', 'Removed') { $changedAttrs.Add($r.Target) }
        elseif ($r.Status -eq 'Error') { $errorCount++ }
        if ($r.EntraWillChange) { $entraChanges.Add($r.Target) }
    }
    if ($category -eq 'NoChange' -and $changedAttrs.Count) { $category = 'Update' }

    [pscustomobject]@{
        Category          = $category
        CategoryLabel     = Get-CssCategoryLabel $category
        DistinguishedName = $AdObject.DistinguishedName
        SamAccountName    = @(Get-CssAdValue $AdObject 'sAMAccountName')[0]
        UserPrincipalName = $upn
        DisplayName       = $(if ($Kind -eq 'Group') { $dn0 = @(Get-CssAdValue $AdObject 'displayName')[0]; if ($dn0) { $dn0 } else { @(Get-CssAdValue $AdObject 'cn')[0] } } else { @(Get-CssAdValue $AdObject 'displayName')[0] })
        ObjectType        = $AdObject.ObjectType
        SourceAnchor      = $anchor
        EntraId           = if ($entra) { $entra.id } else { $null }
        EntraLastSync     = if ($entra) { $entra.onPremisesLastSyncDateTime } else { $null }
        Join              = $join
        JoinNote          = $joinNote
        InScopeBefore     = $sb.InScope
        InScopeAfter      = $sa.InScope
        ScopeReasonBefore = $sb.Reason
        ScopeReasonAfter  = $sa.Reason
        ChangedAttributes = $changedAttrs.ToArray()
        EntraChanges      = $entraChanges.ToArray()
        ErrorCount        = $errorCount
        Attributes        = $rows.ToArray()
    }
}

function ConvertTo-CssDiffCsvRow {
    <# 差分のユーザーを CSV の行（ユーザーと属性ごとに 1 行）にする #>
    param($User, [switch]$IncludeUnchanged)
    $base = [ordered]@{
        Category          = $User.CategoryLabel
        SamAccountName    = $User.SamAccountName
        UserPrincipalName = $User.UserPrincipalName
        DistinguishedName = $User.DistinguishedName
        EntraId           = $User.EntraId
    }
    $rows = @($User.Attributes | Where-Object { $IncludeUnchanged -or $_.Status -ne 'Same' -or $_.EntraWillChange })
    if ($rows.Count -eq 0) {
        if ($User.Category -in 'NoChange', 'OutOfScope' -and -not $IncludeUnchanged) { return }
        $note = @($User.ScopeReasonBefore, $User.ScopeReasonAfter, $User.JoinNote) | Where-Object { $_ }
        return [pscustomobject]($base + [ordered]@{ Attribute = $null; Status = $null; Before = $null; After = $null; Entra = $null; EntraWillChange = $null; Error = $null; Note = ($note -join ' / ') })
    }
    foreach ($r in $rows) {
        [pscustomobject]($base + [ordered]@{
                Attribute       = $r.Target
                Status          = $r.Status
                Before          = Format-CssValue $r.Before
                After           = Format-CssValue $r.After
                Entra           = Format-CssValue $r.Entra
                EntraWillChange = $r.EntraWillChange
                Error           = (@($r.BeforeError, $r.AfterError) | Where-Object { $_ }) -join ' / '
                Note            = $r.Note
            })
    }
}
