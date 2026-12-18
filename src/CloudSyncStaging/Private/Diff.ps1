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

function Invoke-CssUserDiff {
    <#
    .SYNOPSIS
        AD のユーザー 1 件について、変更前と変更後のルールで評価し、Entra の現在値と比べる。
    #>
    param(
        [Parameter(Mandatory)]$AdObject,
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After,
        [string[]]$Targets,
        $Domain,
        $EntraIndex,
        $ScopeBefore,
        $ScopeAfter
    )
    $sb = if ($ScopeBefore) { $ScopeBefore } else { Test-CssInScope $AdObject $Before }
    $sa = if ($ScopeAfter) { $ScopeAfter } else { Test-CssInScope $AdObject $After }
    $anchor = Get-CssSourceAnchor $AdObject
    $upn = @(Get-CssAdValue $AdObject 'userPrincipalName')[0]
    $entra = $null
    $join = 'None'
    $joinNote = $null
    if ($EntraIndex) {
        if ($anchor -and $EntraIndex.ByAnchor.ContainsKey($anchor)) { $entra = $EntraIndex.ByAnchor[$anchor]; $join = 'SourceAnchor' }
        elseif ($upn -and $EntraIndex.ByUpn.ContainsKey($upn.ToLowerInvariant())) {
            $cand = $EntraIndex.ByUpn[$upn.ToLowerInvariant()]
            $join = 'UpnCandidate'
            $joinNote = if ($cand.onPremisesImmutableId) { "UPN が同じユーザー（$($cand.id)）がいるが、ソースアンカーが違う" } else { "UPN が同じクラウドのユーザー（$($cand.id)）がいる。作成のときにソフトマッチする可能性がある" }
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
        foreach ($t in $Targets) {
            $n++
            if ($Targets.Count -gt 10) { Write-Progress -Id 1 -ParentId 0 -Activity "$($AdObject.DistinguishedName) の評価" -Status "$n / $($Targets.Count): $t" -PercentComplete ([int](100 * $n / $Targets.Count)) }
            Update-CssProgress @{ AttrDone = $n; AttrTotal = $Targets.Count; Attr = $t }
            $bm = if ($category -eq 'NoChange' -and $Before.Effective.Contains($t)) { $Before.Effective[$t] } else { $null }
            $am = if ($After.Effective.Contains($t)) { $After.Effective[$t] } else { $null }
            $br = if ($bm) { Invoke-CssMappingEvaluation -Mapping $bm -AdObject $AdObject -Domain $Domain } else { $null }
            $ar = if ($am) { Invoke-CssMappingEvaluation -Mapping $am -AdObject $AdObject -Domain $Domain } else { $null }
            $ev = if ($entra) { Get-CssEntraValue $entra $t } else { $null }
            $notes = [System.Collections.Generic.List[string]]::new()

            $status = if (($br -and -not $br.Ok) -or ($ar -and -not $ar.Ok)) { 'Error' }
            elseif ($category -eq 'Create') { if ($ar) { 'New' } else { 'NoMapping' } }
            elseif (-not $bm -and -not $am) { 'NoMapping' }
            elseif (-not $bm) { 'Added' }
            elseif (-not $am) { 'Removed' }
            elseif ($br.NoFlow -ne $ar.NoFlow -or -not (Test-CssValueEqual $br.Values $ar.Values)) { 'Changed' }
            else { 'Same' }
            if ($status -eq 'Removed') { $notes.Add('マッピングがなくなる。Entra の既存の値が消えるかは未確認') }
            if ($ar -and $ar.NoFlow) { $notes.Add('変更後の値が空のため流れない（IgnoreFlowIfNullOrEmpty）') }
            if ($bm -and $bm.Merged) { $notes.Add('変更前の式は users と inetOrgPersons で違い、Coalesce でまとめて評価した') }
            if ($am -and $am.Merged) { $notes.Add('変更後の式は users と inetOrgPersons で違い、Coalesce でまとめて評価した') }

            $willChange = $null
            if ($entra -and $ev.Mapped -and $ar -and $ar.Ok -and -not $ar.NoFlow) {
                $entraValues = @($ev.Values)
                if ($t -eq 'ProxyAddresses') {
                    # Entra が自動で加える <テナント>.onmicrosoft.com のアドレスは比べない（2026-12-18 Zava で確認）
                    $auto = @($entraValues | Where-Object { $_ -imatch '^smtp:[^@]+@[^@]+\.onmicrosoft\.com$' -and @($ar.Values) -inotcontains $_ })
                    if ($auto.Count) {
                        $entraValues = @($entraValues | Where-Object { $auto -notcontains $_ })
                        $notes.Add("Entra が自動で加えるアドレス（$($auto -join ', ')）は比べない")
                    }
                }
                $willChange = -not (Test-CssValueEqual $ar.Values $entraValues)
                if ($willChange -and $t -eq 'Alias' -and @($ar.Values).Count -eq 0 -and $entraValues.Count -eq 1 -and $entra.userPrincipalName -and
                    $entraValues[0] -ieq (Get-CssUpnLocalPart $entra.userPrincipalName)) {
                    # 値が空のとき、Entra は mailNickname に UPN の @ の前を入れる（2026-12-18 Zava で確認）
                    $willChange = $false
                    $notes.Add('値が空のため、Entra では UPN の @ の前が入る')
                }
                if ($willChange -and $am.FlowType -eq 'ObjectAddOnly') { $willChange = $false; $notes.Add('作成のときだけ流れるマッピング（ObjectAddOnly）なので、既存のユーザーは変わらない') }
                if ($willChange -and $t -eq 'UserPrincipalName' -and @($ev.Values)[0] -like '*.onmicrosoft.com' -and
                    (Get-CssUpnLocalPart @($ar.Values)[0]) -ieq (Get-CssUpnLocalPart @($ev.Values)[0])) {
                    $willChange = $false
                    $notes.Add('UPN のサフィックスが Entra で確認済みのドメインでないため、Entra では onmicrosoft.com のドメインになる')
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
                    EvaluatedBy     = (@($br, $ar) | Where-Object { $_ } | ForEach-Object { $_.By } | Sort-Object -Unique) -join ','
                    Note            = if ($notes.Count) { $notes -join ' / ' } else { $null }
                })
        }
        if ($Targets.Count -gt 10) { Write-Progress -Id 1 -Activity "$($AdObject.DistinguishedName) の評価" -Completed }
        if ($category -eq 'NoChange' -and ($rows | Where-Object { $_.Status -in 'Changed', 'Added', 'Removed' })) { $category = 'Update' }
    }

    [pscustomobject]@{
        Category          = $category
        CategoryLabel     = $script:CssCategoryLabels[$category]
        DistinguishedName = $AdObject.DistinguishedName
        SamAccountName    = @(Get-CssAdValue $AdObject 'sAMAccountName')[0]
        UserPrincipalName = $upn
        DisplayName       = @(Get-CssAdValue $AdObject 'displayName')[0]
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
        ChangedAttributes = @($rows | Where-Object { $_.Status -in 'Changed', 'Added', 'Removed' } | ForEach-Object { $_.Target })
        EntraChanges      = @($rows | Where-Object { $_.EntraWillChange } | ForEach-Object { $_.Target })
        ErrorCount        = @($rows | Where-Object { $_.Status -eq 'Error' }).Count
        Attributes        = @($rows)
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
