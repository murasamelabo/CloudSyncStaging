# グループの評価（Entra のグループの読み取り、メンバーの突き合わせ、点検、移行前の突き合わせ。どれも読み取りだけ）
#
# 紐付け: 同期ジョブはグループを OnPremisesObjectIdentifier（objectGUID）で紐付ける（スキーマの matchingPriority）が、
# Graph の group にはその値も onPremisesImmutableId もない。このツールは SID（AD の objectSid と Entra の onPremisesSecurityIdentifier）で引く
# メンバー: Member のマッピング（[member]）は参照の属性で、同期の対象になるオブジェクトだけが Entra のメンバーになる。
# AD のメンバー（DN）のうち、読んだ AD のユーザーとグループで、それぞれのスキーマのスコープに入るものを、メンバーの予測にする

$script:CssEntraGroupPropertyMap = [ordered]@{
    Alias                       = 'mailNickname'
    Description                 = 'description'
    DisplayName                 = 'displayName'
    DnsDomainName               = 'onPremisesDomainName'
    Mail                        = 'mail'
    NetBiosName                 = 'onPremisesNetBiosName'
    OnPremiseSecurityIdentifier = 'onPremisesSecurityIdentifier'
    OnPremisesSamAccountName    = 'onPremisesSamAccountName'
    ProxyAddresses              = 'proxyAddresses'
    SecurityEnabled             = 'securityEnabled'
}
foreach ($i in 1..15) { $script:CssEntraGroupPropertyMap["ExtensionAttribute$i"] = "onPremisesExtensionAttributes.extensionAttribute$i" }

# Entra のメンバーを読むときの $select（ユーザーとグループの、AD との突き合わせに使うプロパティ）
$script:CssEntraMemberSelect = 'id,displayName,userPrincipalName,onPremisesImmutableId,onPremisesSecurityIdentifier,onPremisesDistinguishedName,onPremisesSyncEnabled'
# グループのメンバーの上限（Learn の FAQ: OU のスコープで同期できるグループのメンバーは 5 万まで）
$script:CssGroupMemberLimit = 50000
# 読んだ Entra のグループのメンバー（グループの ID ごと）。差分の評価のたびに作り直す
$script:CssEntraMemberCache = @{}

function Get-CssEntraPropertyMap {
    <# ターゲット属性 → Graph のプロパティの表（-Kind User か Group） #>
    param([string]$Kind = 'User')
    if ($Kind -eq 'Group') { $script:CssEntraGroupPropertyMap } else { $script:CssEntraPropertyMap }
}

function Get-CssObjectAnchor {
    <# AD のオブジェクトを Entra と突き合わせる値。ユーザーはソースアンカー（Base64）、グループは SID（S-1-5-…） #>
    param($AdObject, [string]$Kind = 'User')
    if ($Kind -eq 'Group') { return @(Get-CssAdValue $AdObject 'objectSid')[0] }
    Get-CssSourceAnchor $AdObject
}

function Get-CssKindAdObject {
    <# AD のオブジェクトのうち、種類（User: user と inetOrgPerson、Group: group）に合うもの #>
    param($Objects, [string]$Kind = 'User')
    $types = $script:CssObjectKinds[$Kind].Sources
    foreach ($o in @($Objects)) { if ($null -ne $o -and $types -contains "$($o.ObjectType)") { $o } }
}

function Get-CssEntraGroupSelect {
    $props = @('id', 'onPremisesSyncEnabled', 'onPremisesLastSyncDateTime') + @($script:CssEntraGroupPropertyMap.Values | ForEach-Object { ($_ -split '\.')[0] })
    ($props | Sort-Object -Unique) -join ','
}

function Get-CssEntraGroupIndex {
    <#
    .SYNOPSIS
        SID（onPremisesSecurityIdentifier）で Entra のグループを引ける表を作る。ByAnchor のキーは SID。
        Mode=Filter: SID ごとに $filter で 1 回ずつ問い合わせる（少ないとき）
        Mode=All: グループを全部ページングで読む（多いとき。移行前の突き合わせ）
    #>
    param([string[]]$Sids, [ValidateSet('Auto', 'Filter', 'All')][string]$Mode = 'Auto')
    Assert-CssGroupScope
    $select = Get-CssEntraGroupSelect
    $bySid = @{}
    $list = @($Sids | Where-Object { $_ } | Sort-Object -Unique)
    if ($Mode -eq 'Auto') { $Mode = if ($list.Count -le 200) { 'Filter' } else { 'All' } }
    $what = Get-CssText 'Entra のグループの取得' 'Getting Entra groups'
    $all = $null
    if ($Mode -eq 'All') {
        $all = [System.Collections.Generic.List[object]]::new()
        foreach ($g in (Invoke-CssGraphPagedGet -Path "/v1.0/groups?`$select=$select&`$top=999" -What $what)) {
            if ($g.onPremisesSecurityIdentifier) { $bySid[$g.onPremisesSecurityIdentifier] = $g }
            $all.Add($g)
        }
    }
    else {
        foreach ($s in $list) {
            $q = [uri]::EscapeDataString("onPremisesSecurityIdentifier eq '$($s -replace "'", "''")'")
            foreach ($g in (Invoke-CssGraphPagedGet -Path "/v1.0/groups?`$filter=$q&`$select=$select" -What $what)) { $bySid[$g.onPremisesSecurityIdentifier] = $g }
        }
    }
    $script:CssEntraMemberCache = @{}
    [pscustomobject]@{ Kind = 'Group'; ByAnchor = $bySid; ByUpn = @{}; Mode = $Mode; All = $(if ($all) { $all.ToArray() } else { $null }) }
}

function Get-CssEntraGroupMember {
    <# Entra のグループの直接のメンバー（読んだものは覚えておく）。メンバーの $select には高度なクエリ（ConsistencyLevel: eventual）が要る #>
    param([Parameter(Mandatory)][string]$GroupId)
    if ($script:CssEntraMemberCache.ContainsKey($GroupId)) { return $script:CssEntraMemberCache[$GroupId] }
    $path = "/v1.0/groups/$GroupId/members?`$select=$script:CssEntraMemberSelect&`$top=999&`$count=true"
    $members = @(Invoke-CssGraphPagedGet -Path $path -What (Get-CssText 'Entra のグループのメンバーの取得' 'Getting the members of an Entra group') -Eventual)
    $script:CssEntraMemberCache[$GroupId] = $members
    $members
}

function New-CssMemberContext {
    <#
    .SYNOPSIS
        グループのメンバーの突き合わせに使う表を作る。
        Users: 読んだ AD のユーザー。UserBefore、UserAfter: ユーザーのスコープを判定するモデル（なければユーザーはスコープに入らないとする）
        Groups: 読んだ AD のグループと、変更前と変更後のスコープの判定（.Ad、.Before、.After）
        ScopeBases: スコープの OU（Get-CssSearchBase。$null ならドメイン全体）。読んだ AD にない DN のうち、この外にあるものはスコープ外として数える
    #>
    param($Users, $UserBefore, $UserAfter, $Groups, [string[]]$ScopeBases)
    $byDn = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $byUserAnchor = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $byGroupSid = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $none = [pscustomobject]@{ InScope = $false; Reason = (Get-CssText 'スキーマにユーザーの object mapping がない' 'The schema has no object mapping for users') }
    $same = ($UserBefore -and $UserAfter) -and (Test-CssSameScope $UserBefore $UserAfter)
    foreach ($u in @($Users)) {
        if ($null -eq $u -or $byDn.ContainsKey($u.DistinguishedName)) { continue }
        $b = if ($UserBefore) { Test-CssInScope $u $UserBefore } else { $none }
        $a = if ($same) { $b } elseif ($UserAfter) { Test-CssInScope $u $UserAfter } else { $none }
        $byDn[$u.DistinguishedName] = [pscustomobject]@{ Kind = 'User'; Ad = $u; Before = $b; After = $a }
        $anchor = Get-CssSourceAnchor $u
        if ($anchor -and -not $byUserAnchor.ContainsKey($anchor)) { $byUserAnchor[$anchor] = $u.DistinguishedName }
    }
    foreach ($g in @($Groups)) {
        if ($null -eq $g -or $byDn.ContainsKey($g.Ad.DistinguishedName)) { continue }
        $byDn[$g.Ad.DistinguishedName] = [pscustomobject]@{ Kind = 'Group'; Ad = $g.Ad; Before = $g.Before; After = $g.After }
        $sid = @(Get-CssAdValue $g.Ad 'objectSid')[0]
        if ($sid -and -not $byGroupSid.ContainsKey($sid)) { $byGroupSid[$sid] = $g.Ad.DistinguishedName }
    }
    [pscustomobject]@{ ByDn = $byDn; ByUserAnchor = $byUserAnchor; ByGroupSid = $byGroupSid; ScopeBases = @($ScopeBases | Where-Object { $_ }) }
}

function Resolve-CssGroupMember {
    <#
        グループの member（DN の一覧）から、同期の対象になるメンバー（変更前か変更後のスコープに入る、読んだユーザーとグループ）を選ぶ。
        戻り値: Values（DN の一覧）、OutOfScope、NotRead（読んだ AD にない DN。連絡先、コンピューター、読んでいない場所のオブジェクトなど）、Unknown
    #>
    param($Values, [Parameter(Mandatory)]$Context, [ValidateSet('Before', 'After')][string]$Side)
    $in = [System.Collections.Generic.List[string]]::new()
    $out = 0; $notRead = 0; $unknown = 0
    foreach ($dn in @($Values)) {
        if (-not $dn) { continue }
        $e = $null
        if (-not $Context.ByDn.TryGetValue("$dn", [ref]$e)) {
            # スコープの OU の外にあるメンバーは、読んでいなくてもスコープ外とわかる
            $under = $true
            if ($Context.ScopeBases.Count) { $under = $false; foreach ($b in $Context.ScopeBases) { if (Test-CssDnUnder "$dn" $b) { $under = $true; break } } }
            if ($under) { $notRead++ } else { $out++ }
            continue
        }
        $s = $e.$Side
        if ($s.InScope -eq $true) { $in.Add($e.Ad.DistinguishedName) }
        elseif ($null -eq $s.InScope) { $unknown++ }
        else { $out++ }
    }
    [pscustomobject]@{ Values = $in.ToArray(); OutOfScope = $out; NotRead = $notRead; Unknown = $unknown }
}

function ConvertTo-CssEntraMemberValue {
    <#
        Entra のグループのメンバーを、AD の DN にして比べられる形にする。
        ユーザーはソースアンカー（onPremisesImmutableId）、グループは SID で、読んだ AD のオブジェクトに戻す。
        戻せないメンバーのうち、同期したユーザーで、AD の DN（onPremisesDistinguishedName）が読んだ AD にないものと、
        ユーザーとグループ以外（連絡先、デバイスなど）は比べない（数だけ返す）。それ以外は「Entra だけのメンバー」として名前で返す
    #>
    param($Members, [Parameter(Mandatory)]$Context)
    $vals = [System.Collections.Generic.List[string]]::new()
    $skipped = 0; $other = 0
    foreach ($m in @($Members)) {
        $type = "$($m.'@odata.type')"
        $dn = $null
        if ($type -eq '#microsoft.graph.user') {
            $a = "$($m.onPremisesImmutableId)"
            if ($a -and $Context.ByUserAnchor.ContainsKey($a)) { $dn = $Context.ByUserAnchor[$a] }
            elseif ($m.onPremisesDistinguishedName -and -not $Context.ByDn.ContainsKey("$($m.onPremisesDistinguishedName)")) { $skipped++; continue }
        }
        elseif ($type -eq '#microsoft.graph.group') {
            $s = "$($m.onPremisesSecurityIdentifier)"
            if ($s -and $Context.ByGroupSid.ContainsKey($s)) { $dn = $Context.ByGroupSid[$s] }
            elseif ($s) { $skipped++; continue }
        }
        else { $other++; continue }
        if ($dn) { $vals.Add($dn) }
        else {
            $name = if ($m.userPrincipalName) { $m.userPrincipalName } elseif ($m.displayName) { $m.displayName } else { $m.id }
            $vals.Add((Get-CssText "（Entra だけのメンバー）$name（$($m.id)）" "(Entra-only member) $name ($($m.id))"))
        }
    }
    [pscustomobject]@{ Values = $vals.ToArray(); Skipped = $skipped; Other = $other }
}

function Get-CssMemberNote {
    <# メンバーの行の注記（比べなかったメンバーの数） #>
    param($Resolved, $Entra)
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($Resolved) {
        if ($Resolved.OutOfScope) { $parts.Add((Get-CssText "スコープ外のメンバー $($Resolved.OutOfScope) 件は、同期されないので入れない" "$($Resolved.OutOfScope) members are out of scope and aren't synced, so they aren't included")) }
        if ($Resolved.NotRead) { $parts.Add((Get-CssText "読んだ AD にないメンバー $($Resolved.NotRead) 件（連絡先、コンピューター、読んでいない場所のオブジェクトなど）は比べない" "$($Resolved.NotRead) members aren't in the AD that was read (contacts, computers, objects in locations that weren't read, and so on) and aren't compared")) }
        if ($Resolved.Unknown) { $parts.Add((Get-CssText "スコープを判定できないメンバー $($Resolved.Unknown) 件は入れない" "$($Resolved.Unknown) members whose scope can't be determined aren't included")) }
    }
    if ($Entra) {
        if ($Entra.Skipped) { $parts.Add((Get-CssText "Entra のメンバーのうち、読んだ AD にない $($Entra.Skipped) 件は比べない" "$($Entra.Skipped) Entra members aren't in the AD that was read and aren't compared")) }
        if ($Entra.Other) { $parts.Add((Get-CssText "Entra のメンバーのうち、ユーザーとグループ以外の $($Entra.Other) 件（連絡先、デバイスなど）は比べない" "$($Entra.Other) Entra members that aren't users or groups (contacts, devices, and so on) aren't compared")) }
    }
    $parts.ToArray()
}

function Get-CssGroupScopeCheck {
    <#
        グループの点検。Scoped は読んだ AD のグループと、変更後のスキーマでの判定（.Ad と .After）。
        スコープに入るグループの数、メンバーの多いグループ（5 万を超える）、スコープのグループそのもの、判定できないグループ
    #>
    param([Parameter(Mandatory)]$Model, $Scoped)
    $checks = [System.Collections.Generic.List[object]]::new()
    $items = @($Scoped)
    $inScope = 0; $unknown = 0
    $big = [System.Collections.Generic.List[string]]::new()
    $limit = $script:CssGroupMemberLimit
    foreach ($s in $items) {
        if ($s.After.InScope -eq $true) {
            $inScope++
            $n = @(Get-CssAdValue $s.Ad 'member').Count
            if ($n -gt $limit) { $big.Add("$($s.Ad.DistinguishedName): $(Format-CssCount $n)") }
        }
        elseif ($null -eq $s.After.InScope) { $unknown++ }
    }
    $checks.Add((New-CssCheck -Id 'group-count' -Level Info -Title (Get-CssText 'スコープに入るグループ' 'Groups in scope') -Detail (Get-CssText "このスキーマでスコープに入るグループは $inScope 個です（読んだグループは $($items.Count) 個）" "$inScope groups are in scope with this schema ($($items.Count) groups were read)")))
    $title = Get-CssText 'メンバーの多いグループ' 'Groups with many members'
    $max = Format-CssCount $limit
    if ($big.Count) {
        $checks.Add((New-CssCheck -Id 'group-large' -Level Warning -Title $title -Items $big -Source $script:CssLearnFaqUrl -Detail (Get-CssText "直接のメンバーが $max を超えるグループがあります。Cloud Sync が OU のスコープで同期できるグループのメンバーは $max までです" "Some groups have more than $max direct members. With OU scoping, Cloud Sync supports groups with up to $max members")))
    }
    else {
        $checks.Add((New-CssCheck -Id 'group-large' -Level Ok -Title $title -Source $script:CssLearnFaqUrl -Detail (Get-CssText "スコープに入るグループの直接のメンバーは、どれも $max 以下です" "All groups in scope have up to $max direct members")))
    }
    if (@($Model.GroupFilter).Count) {
        $checks.Add((New-CssCheck -Id 'group-scoping-self' -Level Info -Title (Get-CssText 'スコープのグループそのもの' 'The scope groups themselves') -Items @($Model.GroupFilter) -Detail (Get-CssText 'グループのスコープに指定したグループそのものが同期されるかは、Learn に書かれていません。ツールは「判定できない」として出します' 'Learn doesn''t say whether the groups selected for group scoping are synced themselves. The tool shows them as "can''t determine"')))
    }
    if ($unknown) {
        $checks.Add((New-CssCheck -Id 'scope-unknown' -Level Warning -Title (Get-CssText 'スコープを判定できないグループ' 'Groups whose scope can''t be determined') -Detail (Get-CssText "$unknown 個あります。スコープの条件にツールが再現できない演算子があるか、グループのスコープに指定したグループそのものです" "$unknown found. The scope conditions use an operator that the tool can't reproduce, or they are the groups selected for group scoping")))
    }
    $checks.ToArray()
}

function Get-CssGroupMigrationCheck {
    <#
        移行前の突き合わせ（グループ）。Entra で同期しているグループ全員（EntraIndex.All）を、読んだ AD のグループ（Scoped）と、
        これから使うスキーマでのスコープの判定に突き合わせる。形は Get-CssMigrationCheck と同じ（EntraOnly の UserPrincipalName にはグループの名前を入れる）
    #>
    param([Parameter(Mandatory)]$Model, $Scoped, [Parameter(Mandatory)]$EntraIndex, [int]$MaxList = 5000)
    $bySid = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($s in @($Scoped)) {
        $sid = @(Get-CssAdValue $s.Ad 'objectSid')[0]
        if ($sid -and -not $bySid.ContainsKey($sid)) { $bySid[$sid] = $s }
    }
    $synced = 0
    $matched = [System.Collections.Generic.List[object]]::new()
    $only = [System.Collections.Generic.List[object]]::new()
    $byReason = [ordered]@{ OutOfScope = 0; NotInAd = 0; Unknown = 0 }
    foreach ($g in @($EntraIndex.All)) {
        if ($g.onPremisesSyncEnabled -ne $true) { continue }
        $synced++
        $sid = "$($g.onPremisesSecurityIdentifier)"
        $hit = $null
        if ($sid -and $bySid.ContainsKey($sid)) { $hit = $bySid[$sid] }
        if ($hit -and $hit.After.InScope -eq $true) { $matched.Add($g); continue }
        $reason = if (-not $hit) { 'NotInAd' } elseif ($null -eq $hit.After.InScope) { 'Unknown' } else { 'OutOfScope' }
        $byReason[$reason]++
        if ($only.Count -lt $MaxList) {
            $only.Add([pscustomobject]@{
                    UserPrincipalName           = $(if ($g.onPremisesSamAccountName) { $g.onPremisesSamAccountName } else { $g.displayName })
                    DisplayName                 = $g.displayName
                    EntraId                     = $g.id
                    ImmutableId                 = $sid
                    OnPremisesDistinguishedName = $null
                    LastSync                    = $g.onPremisesLastSyncDateTime
                    Reason                      = $reason
                    ReasonText                  = (Get-CssMigrationReasonText $reason)
                    AdDistinguishedName         = $(if ($hit) { $hit.Ad.DistinguishedName } else { $null })
                    ScopeReason                 = $(if ($hit) { $hit.After.Reason } else { $null })
                })
        }
    }
    $total = $byReason.OutOfScope + $byReason.NotInAd + $byReason.Unknown
    $mapped = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in $Model.Effective.Keys) { $null = $mapped.Add("$k") }
    $attrs = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $script:CssEntraGroupPropertyMap.Keys) {
        if ($mapped.Contains($t)) { continue }
        $path = $script:CssEntraGroupPropertyMap[$t]
        $count = 0
        $samples = [System.Collections.Generic.List[string]]::new()
        foreach ($g in $matched) {
            $ev = Get-CssEntraValue $g $t -Kind Group
            if (@($ev.Values).Count) { $count++; if ($samples.Count -lt 5) { $samples.Add("$($g.displayName)") } }
        }
        if ($count) { $attrs.Add([pscustomobject]@{ Target = $t; Property = $path; Users = $count; Samples = $samples.ToArray() }) }
    }
    [pscustomobject]@{
        ObjectType         = 'Group'
        EntraUsers         = @($EntraIndex.All).Count
        EntraSynced        = $synced
        Matched            = $matched.Count
        EntraOnlyCount     = $total
        EntraOnlyByReason  = [pscustomobject]$byReason
        EntraOnly          = $only.ToArray()
        EntraOnlyTruncated = ($total -gt $only.Count)
        UnmappedAttributes = $attrs.ToArray()
    }
}
