# スコープと上限の点検と、移行前の突き合わせ（どちらも読み取りだけ）
#
# 上限と制限は Learn で確かめた（2026-12-19）
# - how-to-prerequisites の既知の制限: スコープの構成は 4 MB まで（標準の環境で、OU かグループが約 50）。今の大きさを確かめる方法はない。
#   グループのスコープの差分同期は 5 万メンバーまで。スコープの OU やグループの名前を変えても、ジョブは気づかず正常のまま。
#   InetOrgPerson はパスワード ハッシュ同期の対象外
# - reference-cloud-sync-faq: グループのスコープでは、入れ子の 2 段目からのメンバーは入らない
# - connect-to-cloud-sync-decision-guide: ドメインあたり 15 万オブジェクトまで

$script:CssScopeLimits = [ordered]@{ ScopeItems = 50; GroupMembers = 50000; DomainObjects = 150000 }

function Format-CssCount([long]$N) { $N.ToString('N0', [cultureinfo]::InvariantCulture) }
$script:CssLearnLimitsUrl = 'https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-prerequisites#known-limitations'
$script:CssLearnFaqUrl = 'https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-cloud-sync-faq'
$script:CssLearnDecisionUrl = 'https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/connect-to-cloud-sync-decision-guide'

function New-CssCheck {
    param([string]$Id, [ValidateSet('Error', 'Warning', 'Info', 'Ok')][string]$Level, [string]$Title, [string]$Detail, [object[]]$Items = @(), [string]$Source)
    [pscustomobject]@{ Id = $Id; Level = $Level; Title = $Title; Detail = $Detail; Items = @($Items); Source = $Source }
}

function Get-CssScopeCheck {
    <#
        スコープと上限の点検。Model はこれから同期に使うスキーマ、Scoped は読んだ AD のユーザーと、そのスキーマでの判定（.Ad と .After）。
        Probe（Server、Credential、DomainDn）を渡すと、LDAP で AD に問い合わせる項目（OU とグループがあるか、グループのメンバーの数と入れ子）を足す。
        CountDomain を付けると、ドメインのユーザー、グループ、連絡先も数える（ドメイン全体を読むので時間がかかる）
    #>
    param([Parameter(Mandatory)]$Model, $Scoped, $Probe, [switch]$CountDomain)
    $lim = $script:CssScopeLimits
    $maxMembers = Format-CssCount $lim.GroupMembers
    $maxObjects = Format-CssCount $lim.DomainObjects
    $checks = [System.Collections.Generic.List[object]]::new()
    $ous = @($Model.ContainerFilter | Where-Object { $_ })
    $grps = @($Model.GroupFilter | Where-Object { $_ })
    $items = @($Scoped)

    # 1. スコープの OU とグループの数（スコープの構成の 4 MB の上限）
    $n = $ous.Count + $grps.Count
    $title = Get-CssText 'スコープの OU とグループの数' 'Number of scope OUs and groups'
    if ($n -eq 0) {
        $checks.Add((New-CssCheck -Id 'scope-count' -Level Info -Title $title -Detail (Get-CssText 'OU もグループも指定していません（ドメイン全体が対象です）' 'No OU or group is specified (the whole domain is in scope)')))
    }
    elseif ($n -gt $lim.ScopeItems) {
        $checks.Add((New-CssCheck -Id 'scope-count' -Level Warning -Title $title -Source $script:CssLearnLimitsUrl -Detail (Get-CssText "OU $($ous.Count) 個とグループ $($grps.Count) 個で、合わせて $n 個です。スコープの構成は 4 MB までで、標準の環境では OU とグループが約 $($lim.ScopeItems) 個に当たります。入れ子の OU なら、親の OU 1 つにまとめられます" "$($ous.Count) OUs and $($grps.Count) groups, $n in total. The scope configuration is limited to 4 MB, which is about $($lim.ScopeItems) OUs or groups in a standard environment. Nested OUs can be covered by one parent OU")))
    }
    else {
        $checks.Add((New-CssCheck -Id 'scope-count' -Level Ok -Title $title -Source $script:CssLearnLimitsUrl -Detail (Get-CssText "OU $($ous.Count) 個とグループ $($grps.Count) 個です（目安は約 $($lim.ScopeItems) 個まで。スコープの構成の大きさそのものは、確かめる方法がありません）" "$($ous.Count) OUs and $($grps.Count) groups (the guideline is about $($lim.ScopeItems). The size of the scope configuration itself can't be checked)")))
    }

    # 2. 入れ子の OU（親の OU だけで足りる）
    $redundant = [System.Collections.Generic.List[string]]::new()
    foreach ($o in $ous) {
        foreach ($p in $ous) {
            if ($p -ne $o -and (Test-CssDnUnder $o $p)) { $redundant.Add((Get-CssText "$o（$p の下）" "$o (under $p)")); break }
        }
    }
    if ($redundant.Count) {
        $checks.Add((New-CssCheck -Id 'scope-nested-ou' -Level Info -Title (Get-CssText '親の OU と重なる OU' 'OUs under another scope OU') -Items $redundant -Detail (Get-CssText 'ほかのスコープの OU の下にある OU です。親の OU だけで同じユーザーが入るので、外すとスコープの OU の数を減らせます' 'These OUs are under another scope OU. The parent OU already covers the same users, so removing them reduces the number of scope OUs')))
    }

    # 読んだユーザーを、OU とグループごとに数える。スコープ内の inetOrgPerson と、判定できないユーザーも数える
    $ouUsers = [ordered]@{}
    foreach ($o in $ous) { $ouUsers[$o] = 0 }
    $grpUsers = [System.Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($g in $grps) { $grpUsers[$g] = 0 }
    $inScope = 0
    $unknown = 0
    $missingGroups = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $inet = [System.Collections.Generic.List[string]]::new()
    foreach ($s in $items) {
        if ($ous.Count) { foreach ($o in $ous) { if (Test-CssDnUnder $s.Ad.DistinguishedName $o) { $ouUsers[$o]++ } } }
        if ($grps.Count) { foreach ($m in @(Get-CssAdValue $s.Ad 'memberOf')) { if ($grpUsers.ContainsKey($m)) { $grpUsers[$m]++ } } }
        if ($s.After.InScope -eq $true) {
            $inScope++
            if ("$($s.Ad.ObjectType)" -ieq 'inetOrgPerson') {
                $sam = @(Get-CssAdValue $s.Ad 'sAMAccountName')[0]
                $inet.Add($(if ($sam) { $sam } else { $s.Ad.DistinguishedName }))
            }
        }
        elseif ($null -eq $s.After.InScope) { $unknown++ }
    }

    # 3. スコープの OU とグループが AD にあるか（名前を変えた、移した、消した）
    if ($n -gt 0) {
        $title = Get-CssText 'スコープの OU とグループが AD にあるか' 'Whether the scope OUs and groups exist in AD'
        $missing = [System.Collections.Generic.List[string]]::new()
        $empty = [System.Collections.Generic.List[string]]::new()
        foreach ($o in $ous) {
            if ($Probe -and -not (Test-CssAdDn -Server $Probe.Server -Credential $Probe.Credential -Dn $o)) { $missing.Add("OU: $o"); continue }
            if ($ouUsers[$o] -eq 0) { $empty.Add("OU: $o") }
        }
        foreach ($g in $grps) {
            if ($Probe -and -not (Test-CssAdDn -Server $Probe.Server -Credential $Probe.Credential -Dn $g)) { $missing.Add((Get-CssText "グループ: $g" "Group: $g")); $null = $missingGroups.Add($g); continue }
            if ($grpUsers[$g] -eq 0) { $empty.Add((Get-CssText "グループ: $g" "Group: $g")) }
        }
        if ($missing.Count) {
            $checks.Add((New-CssCheck -Id 'scope-missing' -Level Error -Title $title -Items $missing -Source $script:CssLearnLimitsUrl -Detail (Get-CssText 'AD にありません。名前を変えたか、移したか、消した可能性があります。名前を変えたときは、同期ジョブは気づかず、隔離にもならずに正常のままです。スコープの設定を今の DN に直してください' 'Not found in AD. They may have been renamed, moved, or deleted. When an OU or group is renamed, the sync job doesn''t recognize the change, doesn''t go into quarantine, and stays healthy. Update the scope settings to the current DNs')))
        }
        if ($empty.Count) {
            $detail = if ($Probe) { Get-CssText 'AD にはありますが、この OU の下のユーザーや、このグループのメンバーのユーザーがいません' 'They exist in AD, but there are no users under the OU or no users who are members of the group' }
            else { Get-CssText '読んだ AD のユーザーに、この OU の下の人や、このグループのメンバーがいません。名前を変えたか、移したか、空の可能性があります（OU やグループが AD にあるかは、AD に届く所で、スナップショットを使わずに Test-CssSyncScope を流すと確かめられます）' 'None of the AD users that were read are under the OU or members of the group. They may have been renamed, moved, or be empty (to check whether the OU or group exists in AD, run Test-CssSyncScope without a snapshot where AD can be reached)' }
            $checks.Add((New-CssCheck -Id 'scope-empty' -Level $(if ($Probe) { 'Info' } else { 'Warning' }) -Title (Get-CssText 'ユーザーのいないスコープの OU とグループ' 'Scope OUs and groups with no users') -Items $empty -Detail $detail))
        }
        if (-not $missing.Count -and -not $empty.Count) {
            $detail = if ($Probe) { Get-CssText 'どれも AD にあり、ユーザーがいます' 'All of them exist in AD and have users' } else { Get-CssText 'どれにも、読んだ AD のユーザーがいます' 'All of them have users among the AD users that were read' }
            $checks.Add((New-CssCheck -Id 'scope-missing' -Level Ok -Title $title -Detail $detail))
        }
    }

    # 4. グループのメンバーの数と、入れ子のグループ
    if ($grps.Count) {
        $counts = [System.Collections.Generic.List[string]]::new()
        $big = [System.Collections.Generic.List[string]]::new()
        $nested = [System.Collections.Generic.List[string]]::new()
        foreach ($g in $grps) {
            if ($missingGroups.Contains($g)) { continue }   # AD にないグループは数えない（上でエラーにした）
            if ($Probe) {
                $c = Get-CssAdGroupMemberCount -Server $Probe.Server -Credential $Probe.Credential -DomainDn $Probe.DomainDn -GroupDn $g
                $direct = $c.Direct
                if ($c.NestedGroups -gt 0) { $nested.Add((Get-CssText "${g}: 入れ子のグループ $($c.NestedGroups) 個。そのグループを通してだけメンバーのユーザー $($c.NestedOnlyUsers) 人" "${g}: $($c.NestedGroups) nested groups. $($c.NestedOnlyUsers) users are members only through them")) }
            }
            else { $direct = $grpUsers[$g] }
            $counts.Add("${g}: $(Format-CssCount $direct)")
            if ($direct -gt $lim.GroupMembers) { $big.Add("${g}: $(Format-CssCount $direct)") }
        }
        $title = Get-CssText 'スコープのグループのメンバーの数' 'Number of members in scope groups'
        $what = if ($Probe) { Get-CssText '数は直接のメンバーの数（ユーザー以外も含む）' 'The numbers are direct members (including non-users)' } else { Get-CssText '数は、読んだ AD のユーザーのうちの直接のメンバーで、ユーザーだけを数えています' 'The numbers are direct members among the AD users that were read, counting users only' }
        if ($big.Count) {
            $checks.Add((New-CssCheck -Id 'group-members' -Level Warning -Title $title -Items $big -Source $script:CssLearnLimitsUrl -Detail (Get-CssText "$maxMembers を超えています。グループのスコープの差分同期は $maxMembers メンバーまでです。$what" "Over $maxMembers. Delta sync with group scoping supports up to $maxMembers members. $what")))
        }
        else {
            $checks.Add((New-CssCheck -Id 'group-members' -Level Ok -Title $title -Items $counts -Source $script:CssLearnLimitsUrl -Detail (Get-CssText "$maxMembers 以下です。$what" "Up to $maxMembers. $what")))
        }
        $title = Get-CssText 'スコープのグループの入れ子' 'Nested groups in scope groups'
        if (-not $Probe) {
            $checks.Add((New-CssCheck -Id 'group-nested' -Level Info -Title $title -Source $script:CssLearnFaqUrl -Detail (Get-CssText 'グループのスコープでは、入れ子のグループのメンバーはスコープに入りません。入れ子があるかは、ユーザーの情報からはわかりません。AD に届く所で、スナップショットを使わずに Test-CssSyncScope を流すと調べられます' 'With group scoping, members of nested groups are not in scope. The user data doesn''t show whether there are nested groups. Run Test-CssSyncScope without a snapshot where AD can be reached to check')))
        }
        elseif ($nested.Count) {
            $checks.Add((New-CssCheck -Id 'group-nested' -Level Warning -Title $title -Items $nested -Source $script:CssLearnFaqUrl -Detail (Get-CssText 'グループのスコープでは、入れ子のグループのメンバーはスコープに入りません。そのグループを通してだけメンバーのユーザーは、同期されません' 'With group scoping, members of nested groups are not in scope. Users who are members only through nested groups are not synced')))
        }
        else {
            $checks.Add((New-CssCheck -Id 'group-nested' -Level Ok -Title $title -Source $script:CssLearnFaqUrl -Detail (Get-CssText 'スコープのグループに、入れ子のグループはありません' 'The scope groups have no nested groups')))
        }
    }

    # 5. 数（ドメインあたり 15 万オブジェクト）
    $title = Get-CssText 'オブジェクトの数' 'Number of objects'
    if ($CountDomain -and $Probe) {
        $d = Get-CssAdDomainObjectCount -Server $Probe.Server -Credential $Probe.Credential -DomainDn $Probe.DomainDn
        $checks.Add((New-CssCheck -Id 'object-count' -Level $(if ($d -gt $lim.DomainObjects) { 'Warning' } else { 'Ok' }) -Title $title -Source $script:CssLearnDecisionUrl -Detail (Get-CssText "ドメインのユーザー、グループ、連絡先は $(Format-CssCount $d) 個です（Cloud Sync はドメインあたり $maxObjects オブジェクトまで）。このスキーマでスコープに入るユーザーは $(Format-CssCount $inScope) 人です" "The domain has $(Format-CssCount $d) users, groups, and contacts (Cloud Sync supports up to $maxObjects objects per domain). $inScope users are in scope with this schema")))
    }
    else {
        $checks.Add((New-CssCheck -Id 'object-count' -Level $(if ($inScope -gt $lim.DomainObjects) { 'Warning' } else { 'Info' }) -Title $title -Source $script:CssLearnDecisionUrl -Detail (Get-CssText "このスキーマでスコープに入るユーザーは $inScope 人です（読んだユーザーは $($items.Count) 人）。Cloud Sync はドメインあたり $maxObjects オブジェクトまでで、グループと連絡先も数えます（Test-CssSyncScope -CountDomain で、ドメイン全体を数えられます）" "$inScope users are in scope with this schema ($($items.Count) users were read). Cloud Sync supports up to $maxObjects objects per domain, counting groups and contacts too (Test-CssSyncScope -CountDomain counts the whole domain)")))
    }

    # 6. スコープ内の inetOrgPerson（パスワード ハッシュ同期の対象外）
    $title = Get-CssText 'スコープ内の inetOrgPerson' 'inetOrgPerson objects in scope'
    if ($inet.Count) {
        $shown = @($inet | Select-Object -First 20)
        if ($inet.Count -gt 20) { $shown += (Get-CssText "ほか $($inet.Count - 20) 人" "and $($inet.Count - 20) more") }
        $checks.Add((New-CssCheck -Id 'inetorgperson' -Level Warning -Title $title -Items $shown -Source $script:CssLearnLimitsUrl -Detail (Get-CssText "$($inet.Count) 人います。パスワード ハッシュ同期を使っていても、inetOrgPerson のパスワードは同期されません" "$($inet.Count) found. Even with password hash sync, passwords of inetOrgPerson objects are not synced")))
    }
    else {
        $checks.Add((New-CssCheck -Id 'inetorgperson' -Level Ok -Title $title -Source $script:CssLearnLimitsUrl -Detail (Get-CssText 'スコープに inetOrgPerson はいません' 'No inetOrgPerson objects are in scope')))
    }

    # 7. スコープを判定できないユーザー
    if ($unknown) {
        $checks.Add((New-CssCheck -Id 'scope-unknown' -Level Warning -Title (Get-CssText 'スコープを判定できないユーザー' 'Users whose scope can''t be determined') -Detail (Get-CssText "$unknown 人います。スコープの条件に、ツールが再現できない演算子があります" "$unknown found. The scope conditions use an operator that the tool can't reproduce")))
    }
    $checks.ToArray()
}

function Get-CssCheckLevelLabel {
    param([string]$Level)
    switch ($Level) {
        'Error' { Get-CssText 'エラー' 'Error' }
        'Warning' { Get-CssText '警告' 'Warning' }
        'Info' { Get-CssText '情報' 'Info' }
        default { Get-CssText '問題なし' 'OK' }
    }
}

function Write-CssCheck {
    <# 点検の結果を画面に出す。項目は先頭の MaxItems 件まで #>
    param($Checks, [int]$MaxItems = 10)
    foreach ($c in @($Checks)) {
        $color = switch ($c.Level) { 'Error' { 'Red' } 'Warning' { 'Yellow' } 'Ok' { 'Green' } default { 'Gray' } }
        Write-Host "[$(Get-CssCheckLevelLabel $c.Level)] $($c.Title): $($c.Detail)" -ForegroundColor $color
        $list = @($c.Items)
        foreach ($it in @($list | Select-Object -First $MaxItems)) { Write-Host "    $it" }
        if ($list.Count -gt $MaxItems) { Write-Host (Get-CssText "    ほか $($list.Count - $MaxItems) 件" "    and $($list.Count - $MaxItems) more") }
    }
}

function Get-CssMigrationReasonText {
    param([string]$Reason)
    switch ($Reason) {
        'OutOfScope' { Get-CssText 'AD にいるが、スコープ外' 'In AD, but out of scope' }
        'Unknown' { Get-CssText 'AD にいるが、スコープを判定できない' 'In AD, but the scope can''t be determined' }
        default { Get-CssText '読んだ AD に見つからない' 'Not found in the AD that was read' }
    }
}

function Get-CssMigrationCheck {
    <#
        移行前の突き合わせ。Entra で同期しているユーザー全員（EntraIndex.All。Mode が All のときだけある）を、読んだ AD のユーザー（Scoped）と、
        これから使うスキーマ（Model）でのスコープの判定に突き合わせる。
        EntraOnly: Entra では同期しているが、このスキーマでは同期の対象にならないユーザー（Connect Sync だけが同期している人など）
        UnmappedAttributes: スキーマのマッピングにない属性で、スコープ内のユーザーの Entra に値があるもの（Cloud Sync に移ると、この値は更新されない）
    #>
    param([Parameter(Mandatory)]$Model, $Scoped, [Parameter(Mandatory)]$EntraIndex, [int]$MaxList = 5000)
    $byAnchor = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($s in @($Scoped)) {
        $anchor = Get-CssSourceAnchor $s.Ad
        if ($anchor -and -not $byAnchor.ContainsKey($anchor)) { $byAnchor[$anchor] = $s }
    }
    $synced = 0
    $matchedUsers = [System.Collections.Generic.List[object]]::new()
    $only = [System.Collections.Generic.List[object]]::new()
    $byReason = [ordered]@{ OutOfScope = 0; NotInAd = 0; Unknown = 0 }
    foreach ($u in @($EntraIndex.All)) {
        if ($u.onPremisesSyncEnabled -ne $true) { continue }
        $synced++
        $anchor = "$($u.onPremisesImmutableId)"
        $hit = $null
        if ($anchor -and $byAnchor.ContainsKey($anchor)) { $hit = $byAnchor[$anchor] }
        if ($hit -and $hit.After.InScope -eq $true) { $matchedUsers.Add($u); continue }
        $reason = if (-not $hit) { 'NotInAd' } elseif ($null -eq $hit.After.InScope) { 'Unknown' } else { 'OutOfScope' }
        $byReason[$reason]++
        if ($only.Count -lt $MaxList) {
            $only.Add([pscustomobject]@{
                    UserPrincipalName           = $u.userPrincipalName
                    DisplayName                 = $u.displayName
                    EntraId                     = $u.id
                    ImmutableId                 = $anchor
                    OnPremisesDistinguishedName = $u.onPremisesDistinguishedName
                    LastSync                    = $u.onPremisesLastSyncDateTime
                    Reason                      = $reason
                    ReasonText                  = Get-CssMigrationReasonText $reason
                    AdDistinguishedName         = $(if ($hit) { $hit.Ad.DistinguishedName } else { $null })
                    ScopeReason                 = $(if ($hit) { $hit.After.Reason } else { $null })
                })
        }
    }
    $total = $byReason.OutOfScope + $byReason.NotInAd + $byReason.Unknown

    # スキーマのマッピングにない属性（ソースアンカーは紐付けで入るので除く）
    $mapped = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in $Model.Effective.Keys) { $null = $mapped.Add("$k") }
    $attrs = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $script:CssEntraPropertyMap.Keys) {
        if ($t -eq 'SourceAnchor' -or $mapped.Contains($t)) { continue }
        $path = $script:CssEntraPropertyMap[$t]
        $parts = $path -split '\.'
        $count = 0
        $samples = [System.Collections.Generic.List[string]]::new()
        foreach ($u in $matchedUsers) {
            $v = $u
            foreach ($part in $parts) {
                if ($null -eq $v) { break }
                $pp = $v.PSObject.Properties[$part]
                $v = if ($pp) { $pp.Value } else { $null }
            }
            $has = $false
            foreach ($x in @($v)) { if ($null -ne $x -and "$x" -ne '') { $has = $true; break } }
            if ($has) { $count++; if ($samples.Count -lt 5) { $samples.Add("$($u.userPrincipalName)") } }
        }
        if ($count) { $attrs.Add([pscustomobject]@{ Target = $t; Property = $path; Users = $count; Samples = $samples.ToArray() }) }
    }
    [pscustomobject]@{
        EntraUsers         = @($EntraIndex.All).Count
        EntraSynced        = $synced
        Matched            = $matchedUsers.Count
        EntraOnlyCount     = $total
        EntraOnlyByReason  = [pscustomobject]$byReason
        EntraOnly          = $only.ToArray()
        EntraOnlyTruncated = ($total -gt $only.Count)
        UnmappedAttributes = $attrs.ToArray()
    }
}

function Get-CssScopeAttribute {
    <# スコープの判定に要る AD の属性（基本の属性と、スコープの条件が参照する属性） #>
    param([Parameter(Mandatory)]$Model)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($a in $script:CssAdBaseAttributes) { $null = $names.Add($a) }
    foreach ($om in $Model.ObjectMappings.Values) {
        foreach ($g in @($om.ScopeGroups)) { foreach ($c in @($g.clauses)) { if ($c.sourceOperandName) { $null = $names.Add($c.sourceOperandName) } } }
    }
    @($names | Sort-Object)
}

function Invoke-CssScopeCheck {
    <#
        スキーマ（モデル）と AD のユーザーから、スコープと上限を点検する。Test-CssSyncScope と Web UI が使う。
        AdObjects を渡さないと LDAP で読み、OU とグループが AD にあるか、グループのメンバーの数と入れ子も調べる
    #>
    param([Parameter(Mandatory)]$Model, $AdObjects, $Snapshot, [string]$Server, [System.Management.Automation.PSCredential]$Credential, [switch]$CountDomain)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $probe = $null
    if ($null -ne $AdObjects) { $objects = @($AdObjects) }
    elseif ($Snapshot) {
        $objects = @($Snapshot.Objects)
        $uncovered = @(Get-CssSnapshotUncoveredBase -Snapshot $Snapshot -Models $Model)
        if ($uncovered.Count) { $warnings.Add((Get-CssText "AD のスナップショットは、スコープの次の場所を読んでいません。そこにいるユーザーは数えていません: $($uncovered -join '; ')" "The AD snapshot doesn't cover these scope locations. Users there aren't counted: $($uncovered -join '; ')")) }
    }
    else {
        $domain = Get-CssAdDomainInfo -Server $Server -Credential $Credential
        $probe = [pscustomobject]@{ Server = $Server; Credential = $Credential; DomainDn = $domain.DistinguishedName }
        $bases = Get-CssSearchBase -Models $Model
        Update-CssProgress @{ Phase = (Get-CssText 'AD を読んでいます' 'Reading AD') }
        $objects = @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $bases -Attributes (Get-CssScopeAttribute $Model))
    }
    if ($CountDomain -and -not $probe) { $warnings.Add((Get-CssText 'スナップショットでは、ドメインのオブジェクトを数えられません（-CountDomain は LDAP のときだけ）' 'A snapshot can''t count the objects in the domain (-CountDomain works only with LDAP)')) }
    Update-CssProgress @{ Phase = (Get-CssText 'スコープを判定しています' 'Checking the scope') }
    $scoped = [System.Collections.Generic.List[object]]::new()
    foreach ($o in $objects) { $scoped.Add([pscustomobject]@{ Ad = $o; After = (Test-CssInScope $o $Model) }) }
    Update-CssProgress @{ Phase = (Get-CssText 'スコープと上限を点検しています' 'Checking the scope and limits') }
    $checks = @(Get-CssScopeCheck -Model $Model -Scoped $scoped -Probe $probe -CountDomain:$CountDomain)
    [pscustomobject]@{
        CheckedAt = (Get-Date).ToString('o')
        Users     = $objects.Count
        Probed    = [bool]$probe
        Warnings  = @($warnings)
        Checks    = $checks
    }
}

function Write-CssMigrationSummary {
    <# 移行前の突き合わせの結果を画面に出す #>
    param([Parameter(Mandatory)]$Migration, $Attributes)
    $m = $Migration
    $r = $m.EntraOnlyByReason
    if ($m.PSObject.Properties['ObjectType'] -and $m.ObjectType -eq 'Group') {
        Write-Host (Get-CssText "Entra で同期しているグループ $($m.EntraSynced) 個のうち、このスキーマで同期の対象になるのは $($m.Matched) 個です（SID で突き合わせています）" "Of the $($m.EntraSynced) groups synced to Entra, $($m.Matched) are synced by this schema (matched by SID)")
        if ($m.InScopeByJoin) { Write-Host (Get-CssText "  このスキーマのスコープに入る AD のグループ: Entra のグループと SID で一致 $($m.InScopeByJoin.Sid) 個、Entra にない（新しく作られる） $($m.InScopeByJoin.None) 個" "  AD groups in this schema's scope: $($m.InScopeByJoin.Sid) match an Entra group by SID, $($m.InScopeByJoin.None) are not in Entra (they would be created)") }
        if ($m.EntraOnlyCount) {
            Write-Host (Get-CssText "  同期の対象にならないグループ: $($m.EntraOnlyCount) 個（スコープ外 $($r.OutOfScope)、読んだ AD にない $($r.NotInAd)、判定できない $($r.Unknown)）" "  Groups not synced: $($m.EntraOnlyCount) (out of scope $($r.OutOfScope), not in the AD that was read $($r.NotInAd), can't determine $($r.Unknown))") -ForegroundColor Yellow
            foreach ($g in @($m.EntraOnly | Select-Object -First 10)) { Write-Host "    $($g.UserPrincipalName)  $($g.ReasonText)" }
            if ($m.EntraOnlyCount -gt 10) { Write-Host (Get-CssText "    ほか $($m.EntraOnlyCount - 10) 個（レポートと JSON にあります）" "    and $($m.EntraOnlyCount - 10) more (in the report and the JSON)") }
        }
        $drift = @($Attributes | Where-Object { $_.EntraChange -gt 0 })
        if ($drift.Count) {
            $text = ($drift | ForEach-Object { "$($_.Target) $($_.EntraChange)" }) -join (Get-CssText '、' ', ')
            Write-Host (Get-CssText "  Entra の今の値と、このスキーマの結果が違うグループ: $($m.EntraDiffUsers) 個。属性（個数）: $text" "  Groups whose current Entra values differ from this schema's results: $($m.EntraDiffUsers). Attributes (groups): $text") -ForegroundColor Yellow
        }
        elseif ($m.InScopeByJoin -and -not $m.InScopeByJoin.Sid) { Write-Host (Get-CssText '  スコープに入る AD のグループのうち、Entra のグループと一致するものがないので、Entra の今の値とは比べていません' '  No AD group in scope matches an Entra group, so nothing was compared with the current values in Entra') }
        else { Write-Host (Get-CssText '  比べられる属性は、すべて Entra の今の値と同じです' '  All comparable attributes match the current values in Entra') }
        if (@($m.UnmappedAttributes).Count) {
            $text = (@($m.UnmappedAttributes) | ForEach-Object { "$($_.Target) $($_.Users)" }) -join (Get-CssText '、' ', ')
            Write-Host (Get-CssText "  このスキーマのマッピングにないが、Entra に値がある属性（個数）: $text" "  Attributes that no mapping in this schema writes but that have values in Entra (groups): $text") -ForegroundColor Yellow
        }
        return
    }
    Write-Host (Get-CssText "Entra で同期しているユーザー $($m.EntraSynced) 人のうち、このスキーマで同期の対象になるのは $($m.Matched) 人です" "Of the $($m.EntraSynced) users synced to Entra, $($m.Matched) are synced by this schema")
    if ($m.InScopeByJoin) {
        $j = $m.InScopeByJoin
        Write-Host (Get-CssText "  このスキーマのスコープに入る AD のユーザー: Entra のユーザーとソースアンカーで一致 $($j.SourceAnchor) 人、UPN が同じユーザーがいる $($j.UpnCandidate) 人、Entra にいない（新しく作られる） $($j.None) 人" "  AD users in this schema's scope: $($j.SourceAnchor) match an Entra user by source anchor, $($j.UpnCandidate) have an Entra user with the same UPN, $($j.None) are not in Entra (they would be created)")
    }
    if ($m.EntraOnlyCount) {
        Write-Host (Get-CssText "  同期の対象にならない人: $($m.EntraOnlyCount) 人（スコープ外 $($r.OutOfScope)、読んだ AD にいない $($r.NotInAd)、判定できない $($r.Unknown)）" "  Not synced: $($m.EntraOnlyCount) (out of scope $($r.OutOfScope), not in the AD that was read $($r.NotInAd), can't determine $($r.Unknown))") -ForegroundColor Yellow
        foreach ($u in @($m.EntraOnly | Select-Object -First 10)) { Write-Host "    $($u.UserPrincipalName)  $($u.ReasonText)" }
        if ($m.EntraOnlyCount -gt 10) { Write-Host (Get-CssText "    ほか $($m.EntraOnlyCount - 10) 人（レポートと JSON にあります）" "    and $($m.EntraOnlyCount - 10) more (in the report and the JSON)") }
    }
    $drift = @($Attributes | Where-Object { $_.EntraChange -gt 0 })
    if ($drift.Count) {
        $text = ($drift | ForEach-Object { "$($_.Target) $($_.EntraChange)" }) -join (Get-CssText '、' ', ')
        Write-Host (Get-CssText "  Entra の今の値と、このスキーマの結果が違うユーザー: $($m.EntraDiffUsers) 人。属性（人数）: $text" "  Users whose current Entra values differ from this schema's results: $($m.EntraDiffUsers). Attributes (users): $text") -ForegroundColor Yellow
    }
    elseif ($m.InScopeByJoin -and -not $m.InScopeByJoin.SourceAnchor) { Write-Host (Get-CssText '  スコープに入る AD のユーザーのうち、ソースアンカーで Entra のユーザーと一致する人がいないので、Entra の今の値とは比べていません' '  No AD user in scope matches an Entra user by source anchor, so nothing was compared with the current values in Entra') }
    else { Write-Host (Get-CssText '  比べられる属性は、すべて Entra の今の値と同じです' '  All comparable attributes match the current values in Entra') }
    if (@($m.UnmappedAttributes).Count) {
        $text = (@($m.UnmappedAttributes) | ForEach-Object { "$($_.Target) $($_.Users)" }) -join (Get-CssText '、' ', ')
        Write-Host (Get-CssText "  このスキーマのマッピングにないが、Entra に値がある属性（人数）: $text" "  Attributes that no mapping in this schema writes but that have values in Entra (users): $text") -ForegroundColor Yellow
    }
}
