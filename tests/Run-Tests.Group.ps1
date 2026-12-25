# グループの評価（Invoke-CssDiff -ObjectType Group、Test-CssGroup）のテスト
# Run-Tests.ps1 が最後に読み込む。Start-TGroup、Test-It、InModule、Assert-*、$root、$tmp と、Fixtures.ps1 の関数を使う。
# AD と Graph には触れない（Entra のグループとメンバーの取得は、テストの中だけ差し替えて戻す）。

Start-TGroup 'グループ'

$script:TPilot = 'OU=Pilot,DC=contoso,DC=example'
$script:TOther = 'OU=Other,DC=contoso,DC=example'
function New-TGroupSid([int]$N) { "S-1-5-21-1-2-3-$(2000 + $N)" }
function New-TAdGroup([int]$N, [string]$Name, [string]$Ou = $script:TPilot, [hashtable]$Extra = @{}) {
    $dn = "CN=$Name,$Ou"
    $a = [ordered]@{
        distinguishedName = $dn; cn = $Name; sAMAccountName = $Name
        objectGUID = (New-TGuid (500 + $N)); objectSid = (New-TGroupSid $N)
        objectClass = @('top', 'group'); groupType = '-2147483646'
    }
    foreach ($k in $Extra.Keys) { $a[$k] = $Extra[$k] }
    [ordered]@{ distinguishedName = $dn; objectType = 'group'; attributes = $a }
}
function Get-TGroupMappings([object]$Description = (New-TFunc 'Trim' @(New-TAttr 'description')), [switch]$Alias) {
    @(
        if ($Alias) { New-TMapping 'Alias' (New-TAttr 'mailNickname') }
        New-TMapping 'DisplayName' (New-TFunc 'IIF' @((New-TFunc 'IsPresent' @(New-TAttr 'displayName')), (New-TAttr 'displayName'), (New-TAttr 'cn')))
        New-TMapping 'Description' $Description
        New-TMapping 'Mail' (New-TAttr 'mail')
        New-TMapping 'Member' (New-TAttr 'member')
        New-TMapping 'OnPremiseSecurityIdentifier' (New-TAttr 'objectSid')
        New-TMapping 'OnPremisesObjectIdentifier' (New-TAttr 'objectGUID') 1
    )
}
function New-TGroupSchema {
    param([string[]]$Containers = @($script:TPilot), [object]$Description = (New-TFunc 'Trim' @(New-TAttr 'description')), [string[]]$Groups = @(), [switch]$Alias)
    $j = New-TSchema -Containers $Containers | ConvertFrom-Json -Depth 50 -AsHashtable
    $om = New-TObjectMapping 'Provision Active Directory groups' 'group' 'Group' (Get-TGroupMappings $Description -Alias:$Alias) @(
        New-TClause 'isCriticalSystemObject' 'IS FALSE'
        New-TClause 'adminDescription' 'NOT REGEX MATCH' '^Group_'
    )
    $j.synchronizationRules[0].objectMappings = @($j.synchronizationRules[0].objectMappings) + @($om)
    $j.synchronizationRules[0].groupFilter.includedGroups = @($Groups)
    $j | ConvertTo-Json -Depth 50
}

$gBefore = Join-Path $tmp 'group-before.json'
$gAfter = Join-Path $tmp 'group-after.json'
$gSnap = Join-Path $tmp 'group-ad.json'
$gWork = Join-Path $tmp 'group-work'
New-TGroupSchema | Set-Content -LiteralPath $gBefore -Encoding utf8
New-TGroupSchema -Containers $script:TPilot, $script:TOther -Description (New-TFunc 'Join' @((New-TConst ' '), (New-TFunc 'Trim' @(New-TAttr 'description')), (New-TConst '(staged)'))) | Set-Content -LiteralPath $gAfter -Encoding utf8
# ユーザーは差分のテストと同じ（u1 はスコープ内、u2 は除外の条件に当たる、u3 は OU=Other）。グループを足す
New-TSnapshot -Path $gSnap -Attributes (Get-CssRequiredAdAttribute -SchemaPath $gBefore, $gAfter -ObjectType User, Group)
$snapData = Get-Content -LiteralPath $gSnap -Raw | ConvertFrom-Json -AsHashtable
$snapData.includeGroups = $true
$snapData.objects = @($snapData.objects) + @(
    New-TAdGroup 1 'G1' -Extra @{ description = ' Sales team '; member = @(
            "CN=u1,$script:TPilot", "CN=u2,$script:TPilot", "CN=u3,$script:TOther", "CN=G2,$script:TPilot",
            "CN=Contact1,$script:TPilot", 'CN=x,OU=Elsewhere2,DC=contoso,DC=example') }
    New-TAdGroup 2 'G2'
    New-TAdGroup 3 'G3' -Ou $script:TOther -Extra @{ description = 'Dev' }
    New-TAdGroup 4 'Gcrit' -Extra @{ isCriticalSystemObject = 'True' }
)
$snapData | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $gSnap -Encoding utf8

# Entra の代わり: G1 と G2 が同期済み
function Use-TEntraGroup([scriptblock]$Body) {
    InModule {
        param($sid1, $sid2, $anchor1)
        $script:TSavedConn = $script:CssConnection
        $script:TSavedGroupIndex = ${function:Get-CssEntraGroupIndex}
        $script:TSavedGroupMember = ${function:Get-CssEntraGroupMember}
        $script:CssConnection = [pscustomobject]@{ GrantedScopes = @('GroupMember.Read.All'); ServicePrincipalId = 'sp'; JobId = 'job'; ConfigurationName = 'contoso.example' }
        $script:TEg1 = [pscustomobject]@{ id = 'e-g1'; displayName = 'G1'; description = 'Sales team'; onPremisesSecurityIdentifier = $sid1; onPremisesSyncEnabled = $true; onPremisesSamAccountName = 'G1'; mailNickname = 'g1' }
        $script:TEg2 = [pscustomobject]@{ id = 'e-g2'; displayName = 'G2'; onPremisesSecurityIdentifier = $sid2; onPremisesSyncEnabled = $true; onPremisesSamAccountName = 'G2' }
        $script:TEgOld = [pscustomobject]@{ id = 'e-old'; displayName = 'Old'; onPremisesSecurityIdentifier = 'S-1-5-21-1-2-3-2999'; onPremisesSyncEnabled = $true; onPremisesSamAccountName = 'Old' }
        $script:TEgCloud = [pscustomobject]@{ id = 'e-cloud'; displayName = 'Cloud only' }
        $script:TAnchor1 = $anchor1
        function script:Get-CssEntraGroupIndex {
            param($Sids, $Mode)
            [pscustomobject]@{ Kind = 'Group'; ByAnchor = @{ $script:TEg1.onPremisesSecurityIdentifier = $script:TEg1; $script:TEg2.onPremisesSecurityIdentifier = $script:TEg2 }; ByUpn = @{}; Mode = 'Fake'; All = @($script:TEg1, $script:TEg2, $script:TEgOld, $script:TEgCloud) }
        }
        function script:Get-CssEntraGroupMember {
            param($GroupId)
            if ($GroupId -ne 'e-g1') { return @() }
            @(
                [pscustomobject]@{ '@odata.type' = '#microsoft.graph.user'; id = 'e-u1'; userPrincipalName = 'u1@tenant.onmicrosoft.com'; onPremisesImmutableId = $script:TAnchor1 }
                [pscustomobject]@{ '@odata.type' = '#microsoft.graph.group'; id = 'e-g2'; displayName = 'G2'; onPremisesSecurityIdentifier = $script:TEg2.onPremisesSecurityIdentifier }
                [pscustomobject]@{ '@odata.type' = '#microsoft.graph.user'; id = 'e-cloud1'; userPrincipalName = 'cloud1@tenant.onmicrosoft.com' }
                [pscustomobject]@{ '@odata.type' = '#microsoft.graph.user'; id = 'e-gone'; userPrincipalName = 'gone@contoso.example'; onPremisesImmutableId = 'zzz'; onPremisesDistinguishedName = 'CN=gone,OU=Pilot,DC=contoso,DC=example' }
                [pscustomobject]@{ '@odata.type' = '#microsoft.graph.orgContact'; id = 'e-c1'; displayName = 'Contact' }
            )
        }
    } (New-TGroupSid 1), (New-TGroupSid 2), (New-TGuid 1)
    try { & $Body }
    finally {
        InModule {
            $script:CssConnection = $script:TSavedConn
            Set-Item -Path function:script:Get-CssEntraGroupIndex -Value $script:TSavedGroupIndex
            Set-Item -Path function:script:Get-CssEntraGroupMember -Value $script:TSavedGroupMember
        }
    }
}

Test-It 'Graph の許可リスト: グループとメンバーの読み取りだけを通す' {
    InModule {
        $null = Test-CssGraphAllowed GET "/v1.0/groups?`$filter=onPremisesSecurityIdentifier%20eq%20'S-1-5-21-1'&`$select=id"
        $null = Test-CssGraphAllowed GET "/v1.0/groups/11111111-2222-3333-4444-555555555555/members?`$select=id&`$top=999&`$count=true"
        Assert-Throws { Test-CssGraphAllowed POST '/v1.0/groups' '{}' } '*許可リスト*'
        Assert-Throws { Test-CssGraphAllowed GET '/v1.0/groups/11111111-2222-3333-4444-555555555555/owners' } '*許可リスト*'
        Assert-Throws { Test-CssGraphAllowed GET '/v1.0/groups/11111111-2222-3333-4444-555555555555/members/$ref' } '*許可リスト*'
    }
}
Test-It 'グループを読む権限がトークンになければ、サインインのし直し方を出す' {
    InModule {
        $saved = $script:CssConnection
        try {
            $script:CssConnection = [pscustomobject]@{ GrantedScopes = @('User.Read.All') }
            Assert-Throws { Assert-CssGroupScope } '*Connect-CssGraph -IncludeGroups*'
            # Web UI の警告は、新しい PowerShell での起動を案内する（サインイン済みの PowerShell では、Start-CssWebUI がサインインし直さない）
            Assert-Equal $false (Test-CssWebGroupScope)
            $lang = $script:CssLanguage
            try {
                $script:CssLanguage = 'ja'
                Assert-True ((Get-CssWebGroupScopeWarning) -like '*新しい PowerShell*Start-CssWebUI*-TenantId、-ClientId、-IncludeGroups*GroupMember.Read.All*') (Get-CssWebGroupScopeWarning)
                $script:CssLanguage = 'en'
                Assert-True ((Get-CssWebGroupScopeWarning) -like '*"Quit"*new PowerShell session*Start-CssWebUI*-TenantId, -ClientId, and -IncludeGroups*GroupMember.Read.All*') (Get-CssWebGroupScopeWarning)
            }
            finally { $script:CssLanguage = $lang }
            $script:CssConnection = [pscustomobject]@{ GrantedScopes = @('Directory.Read.All') }
            Assert-CssGroupScope
            Assert-Equal $true (Test-CssWebGroupScope)
        }
        finally { $script:CssConnection = $saved }
    }
}
Test-It 'スキーマのモデル: グループの object mapping を読む。ないときはエラー' {
    InModule {
        param($p)
        $m = Read-CssSchemaModel -Path $p -Kind Group
        Assert-Equal 'Group' $m.Kind
        Assert-True ($m.Effective.Contains('Member') -and -not $m.Effective.Contains('Department')) (@($m.Effective.Keys) -join ',')
        Assert-Equal 'group' (@($m.ObjectMappings.Keys) -join ',')
        Assert-Throws { ConvertTo-CssSchemaModel -Json (New-TSchema) -Kind Group } '*Group 向けの object mapping がありません*'
    } $gBefore
}
Test-It 'AD の属性: グループでは member と groupType も読む' {
    $a = Get-CssRequiredAdAttribute -SchemaPath $gBefore -ObjectType Group
    Assert-True ($a -contains 'member' -and $a -contains 'groupType' -and $a -contains 'description') ($a -join ',')
    $u = Get-CssRequiredAdAttribute -SchemaPath $gBefore
    Assert-True ($u -notcontains 'member') 'ユーザーだけなら読まない'
    $both = Get-CssRequiredAdAttribute -SchemaPath (Join-Path $tmp 'schema-before.json') -ObjectType User, Group
    Assert-True ($both -contains 'member') 'グループの object mapping がないスキーマでも、ユーザーの分は返す'
}
Test-It 'AD のスナップショット: ユーザーとグループを分けて読む' {
    InModule {
        param($p)
        $s = Read-CssAdSnapshot -Path $p
        Assert-Equal 8 @($s.Objects).Count 'Objects はユーザーだけ（前と同じ）'
        Assert-Equal 'G1,G2,G3,Gcrit' ((@($s.Groups) | ForEach-Object { Get-CssAdValue $_ 'cn' }) -join ',')
        Assert-True $s.HasGroups
        Assert-Equal 6 @(Get-CssAdValue $s.Groups[0] 'member').Count
    } $gSnap
}
Test-It 'AD の読み取り: 値が多い member は、範囲を指定して残りを読む' {
    InModule {
        $saved = ${function:Get-CssAdRangedValue}
        try {
            function script:Get-CssAdRangedValue { param($Server, $Credential, $Dn, $Name, $Start) $script:TRanged = "$Dn|$Name|$Start"; @('CN=b,DC=x', 'CN=c,DC=x') }
            # LDAP の検索結果の代わり（Contains、PropertyNames、添え字）。名前は小文字で返る
            $h = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
            $h['distinguishedname'] = @('CN=G,DC=x'); $h['member;range=0-1499'] = @('CN=a,DC=x'); $h['objectclass'] = @('top', 'group')
            $h | Add-Member -NotePropertyName PropertyNames -NotePropertyValue @($h.Keys)
            $o = ConvertFrom-CssSearchResult -Result ([pscustomobject]@{ Properties = $h }) -Attributes @('distinguishedName', 'objectClass', 'member')
            Assert-Equal 'CN=G,DC=x|member|1500' $script:TRanged '1,500 番目から読む'
            Assert-Equal 'CN=a,DC=x|CN=b,DC=x|CN=c,DC=x' (@($o.Attributes['member']) -join '|')
            Assert-Equal 'group' $o.ObjectType
            # 値が 1 つでも member は配列
            $h2 = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
            $h2['distinguishedname'] = @('CN=H,DC=x'); $h2['member'] = @('CN=a,DC=x'); $h2['objectclass'] = @('top', 'group')
            $h2 | Add-Member -NotePropertyName PropertyNames -NotePropertyValue @($h2.Keys)
            $o2 = ConvertFrom-CssSearchResult -Result ([pscustomobject]@{ Properties = $h2 }) -Attributes @('distinguishedName', 'objectClass', 'member')
            Assert-True ($o2.Attributes['member'] -is [array]) "$($o2.Attributes['member'].GetType())"
        }
        finally { Set-Item -Path function:script:Get-CssAdRangedValue -Value $saved }
    }
}
Test-It 'スコープ: グループのスコープに指定したグループそのものは「判定できない」' {
    InModule {
        param($p, $pilot)
        $json = (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json -AsHashtable)
        $json.synchronizationRules[0].groupFilter.includedGroups = @("CN=G1,$pilot")
        $m = ConvertTo-CssSchemaModel -Json ($json | ConvertTo-Json -Depth 50) -Kind Group
        $g1 = [pscustomobject]@{ DistinguishedName = "CN=G1,$pilot"; ObjectType = 'group'; Attributes = @{ cn = 'G1' } }
        $r = Test-CssInScope $g1 $m
        Assert-True ($null -eq $r.InScope) "$($r.InScope)"
        Assert-True ($r.Reason -like '*Learn に書かれていない*') $r.Reason
        $g2 = [pscustomobject]@{ DistinguishedName = "CN=G2,$pilot"; ObjectType = 'group'; Attributes = @{ cn = 'G2'; memberOf = @("CN=G1,$pilot") } }
        Assert-Equal 'True' "$((Test-CssInScope $g2 $m).InScope)" 'スコープのグループの直接のメンバーのグループはスコープに入る'
    } $gBefore, $script:TPilot
}
Test-It 'メンバー: スコープに入るユーザーとグループの DN にし、入らないものと読んでいないものを数える' {
    InModule {
        param($b, $a, $snap, $pilot, $other)
        $s = Read-CssAdSnapshot -Path $snap
        $ub = Read-CssSchemaModel -Path $b; $ua = Read-CssSchemaModel -Path $a
        $gb = Read-CssSchemaModel -Path $b -Kind Group; $ga = Read-CssSchemaModel -Path $a -Kind Group
        $groups = @(foreach ($g in $s.Groups) { [pscustomobject]@{ Ad = $g; Before = (Test-CssInScope $g $gb); After = (Test-CssInScope $g $ga) } })
        $ctx = New-CssMemberContext -Users $s.Objects -UserBefore $ub -UserAfter $ua -Groups $groups -ScopeBases (Get-CssSearchBase -Models $ub, $ua, $gb, $ga)
        $member = @(Get-CssAdValue $s.Groups[0] 'member')
        $rb = Resolve-CssGroupMember $member $ctx Before
        Assert-Equal "CN=u1,$pilot|CN=G2,$pilot" ($rb.Values -join '|')
        Assert-Equal 'out=3 notRead=1' "out=$($rb.OutOfScope) notRead=$($rb.NotRead)" '変更前: u2（除外の条件）、u3（OU の外）、OU の外の DN はスコープ外。OU の中の連絡先は読んでいない'
        $ra = Resolve-CssGroupMember $member $ctx After
        Assert-Equal "CN=u1,$pilot|CN=u3,$other|CN=G2,$pilot" ($ra.Values -join '|')
    } $gBefore, $gAfter, $gSnap, $script:TPilot, $script:TOther
}
Test-It 'メンバー: Entra のメンバーを AD の DN に戻す（ユーザーはソースアンカー、グループは SID）' {
    Use-TEntraGroup {
        InModule {
            param($snap, $pilot)
            $s = Read-CssAdSnapshot -Path $snap
            $groups = @(foreach ($g in $s.Groups) { [pscustomobject]@{ Ad = $g; Before = $null; After = $null } })
            $ctx = New-CssMemberContext -Users $s.Objects -Groups $groups
            $e = ConvertTo-CssEntraMemberValue (Get-CssEntraGroupMember 'e-g1') $ctx
            Assert-Equal "CN=u1,$pilot|CN=G2,$pilot|（Entra だけのメンバー）cloud1@tenant.onmicrosoft.com（e-cloud1）" ($e.Values -join '|')
            Assert-Equal 'skipped=1 other=1' "skipped=$($e.Skipped) other=$($e.Other)" '読んだ AD にない同期ユーザーと、連絡先は比べない'
        } $gSnap, $script:TPilot
    }
}
$script:GDiff = $null
Test-It '全件の差分（グループ）: 分類、SID での紐付け、メンバーの前後と Entra' {
    Use-TEntraGroup {
        InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
        $script:GDiff = Invoke-CssDiff -ObjectType Group -BeforeSchemaPath $gBefore -AfterSchemaPath $gAfter -AdSnapshotPath $gSnap -WorkspacePath $gWork -AllMappings -WarningAction SilentlyContinue 6>$null
    }
    $r = $script:GDiff
    Assert-Equal 'Group' $r.ObjectType
    $c = $r.Summary.Categories
    Assert-Equal 'Create=1 Update=2 OutOfScope=1' "Create=$($c.Create) Update=$($c.Update) OutOfScope=$($c.OutOfScope)"
    $g1 = $r.Users | Where-Object SamAccountName -eq 'G1'
    Assert-Equal 'Sid|e-g1|G1' "$($g1.Join)|$($g1.EntraId)|$($g1.DisplayName)"
    $m = $g1.Attributes | Where-Object Target -eq 'Member'
    Assert-Equal 'Changed|True' "$($m.Status)|$($m.EntraWillChange)"
    Assert-Equal "CN=u1,$script:TPilot|CN=u3,$script:TOther|CN=G2,$script:TPilot" (@($m.After) -join '|')
    Assert-True ((@($m.Entra) -join '|') -like '*Entra だけのメンバー*cloud1*') (@($m.Entra) -join '|')
    Assert-True ($m.Note -like '*スコープ外のメンバー*' -and $m.Note -like '*連絡先、デバイスなど*') $m.Note
    $d = $g1.Attributes | Where-Object Target -eq 'Description'
    Assert-Equal 'Changed|Sales team|Sales team (staged)|Sales team|True' "$($d.Status)|$($d.Before)|$($d.After)|$($d.Entra)|$($d.EntraWillChange)"
    $sid = $g1.Attributes | Where-Object Target -eq 'OnPremiseSecurityIdentifier'
    Assert-True ($null -eq $sid) 'SID は変わらず Entra とも同じなので、行を入れない'
    $g3 = $r.Users | Where-Object SamAccountName -eq 'G3'
    Assert-Equal 'Create|None' "$($g3.Category)|$($g3.Join)"
    Assert-True (@($r.Checks | Where-Object Id -eq 'group-count').Count -eq 1) '点検はグループの項目'
    Assert-True (Test-Path -LiteralPath $r.HtmlPath) 'レポートを書いた'
}
Test-It 'Test-CssGroup: グループ 1 件を評価し、cn でも探せる' {
    Use-TEntraGroup {
        InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
        $u = Test-CssGroup -Identity 'G1' -BeforeSchemaPath $gBefore -AfterSchemaPath $gAfter -AdSnapshotPath $gSnap -WorkspacePath $gWork -AllMappings -Raw -WarningAction SilentlyContinue 6>$null
        Assert-Equal 'Update|Sid' "$($u.Category)|$($u.Join)"
        Assert-Equal 'Changed' ($u.Attributes | Where-Object Target -eq 'Member').Status
        Assert-Throws { Test-CssGroup -Identity 'nope' -BeforeSchemaPath $gBefore -AfterSchemaPath $gAfter -AdSnapshotPath $gSnap -WorkspacePath $gWork -SkipEntra -WarningAction SilentlyContinue 6>$null } '*見つかりません*'
    }
}
Test-It 'Entra が自分で入れるグループの mailNickname（表示名の空白を _ にした値）は違いとしない' {
    $p = Join-Path $tmp 'group-alias.json'
    New-TGroupSchema -Alias | Set-Content -LiteralPath $p -Encoding utf8
    Use-TEntraGroup {
        InModule {
            param($fake)
            $script:CssParseInvoker = $fake
            $script:TEg1.displayName = 'Sales Team'
            $script:TEg1.mailNickname = 'Sales_Team'
            $script:TEg2 | Add-Member -NotePropertyName mailNickname -NotePropertyValue 'other' -Force
        } $script:TFakeParse
        $q = @{ BeforeSchemaPath = $p; AfterSchemaPath = $p; AdSnapshotPath = $gSnap; WorkspacePath = $gWork; AllMappings = $true; Raw = $true; WarningAction = 'SilentlyContinue' }
        $a1 = (Test-CssGroup -Identity 'G1' @q 6>$null).Attributes | Where-Object Target -eq 'Alias'
        Assert-Equal '|Sales_Team|False' "$($a1.After)|$($a1.Entra)|$($a1.EntraWillChange)"
        Assert-True ($a1.Note -like '*_*') $a1.Note
        $a2 = (Test-CssGroup -Identity 'G2' @q 6>$null).Attributes | Where-Object Target -eq 'Alias'
        Assert-Equal '|other|True' "$($a2.After)|$($a2.Entra)|$($a2.EntraWillChange)" '表示名から作った値でなければ、Entra で変わるとする'
    }
}
Test-It '移行前の突き合わせ（グループ）: 同期しているのに対象にならないグループと、マッピングにない属性' {
    Use-TEntraGroup {
        InModule {
            param($b, $snap)
            $s = Read-CssAdSnapshot -Path $snap
            $m = Read-CssSchemaModel -Path $b -Kind Group
            $scoped = @(foreach ($g in $s.Groups) { [pscustomobject]@{ Ad = $g; Before = (Test-CssInScope $g $m); After = (Test-CssInScope $g $m) } })
            $r = Get-CssGroupMigrationCheck -Model $m -Scoped $scoped -EntraIndex (Get-CssEntraGroupIndex)
            Assert-Equal 'synced=3 matched=2 only=1 notInAd=1' "synced=$($r.EntraSynced) matched=$($r.Matched) only=$($r.EntraOnlyCount) notInAd=$($r.EntraOnlyByReason.NotInAd)"
            Assert-Equal 'Old' $r.EntraOnly[0].UserPrincipalName
            Assert-Equal 'Alias=1,OnPremisesSamAccountName=2' ((@($r.UnmappedAttributes) | ForEach-Object { "$($_.Target)=$($_.Users)" }) -join ',')
        } $gBefore, $gSnap
    }
}
Test-It '点検（グループ）: メンバーが 5 万を超えるグループを警告する' {
    InModule {
        param($b)
        $m = Read-CssSchemaModel -Path $b -Kind Group
        $big = [pscustomobject]@{ DistinguishedName = 'CN=Big,OU=Pilot,DC=contoso,DC=example'; ObjectType = 'group'; Attributes = @{ cn = 'Big'; member = @(1..50001 | ForEach-Object { "CN=m$_" }) } }
        $c = @(Get-CssGroupScopeCheck -Model $m -Scoped @([pscustomobject]@{ Ad = $big; After = [pscustomobject]@{ InScope = $true } }))
        $l = $c | Where-Object Id -eq 'group-large'
        Assert-Equal 'Warning' $l.Level
        Assert-True (@($l.Items)[0] -like '*50,001*') (@($l.Items) -join ',')
    } $gBefore
}

Test-It 'Web UI: objectType が group なら、グループのマッピング、一覧、式の評価、全体実行' {
    Reset-TGraph (New-TGroupSchema)
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
    $shared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } (Join-Path $tmp 'ws-group-web'), $gSnap
    $api = { param($m, $n, $q, $d) InModule { param($s, $m, $n, $q, $d) Invoke-CssWebApi -Shared $s -Method $m -Name $n -Query $q -Data $d } $shared, $m, $n, $q, $d }
    $r = & $api GET mappings @{ objectType = 'group' } $null
    Assert-Equal '200|Group' "$($r.Status)|$($r.Body.objectType)" $r.Body.error
    Assert-True (@($r.Body.rows).target -contains 'Member' -and @($r.Body.rows).target -notcontains 'Department') (@($r.Body.rows).target -join ',')
    Assert-Equal 'User' (& $api GET mappings @{ objectType = 'bogus' } $null).Body.objectType 'ほかの値はユーザー'
    $u = (& $api GET users @{ objectType = 'group' } $null).Body
    Assert-Equal 'Group|4' "$($u.objectType)|$($u.total)"
    Assert-Equal 'G1,G2' ((@($u.users) | Where-Object { $_.before -or $_.after }).sam -join ',') 'スコープ内のグループを先に'
    Assert-Equal 'G3' (@((& $api GET users @{ objectType = 'group'; q = 'g3' } $null).Body.users).sam -join ',') '名前で探す'
    $e = & $api POST evaluate $null @{ objectType = 'group'; target = 'Description'; expression = '[description]'; identity = 'G1' }
    Assert-Equal '200| Sales team ' "$($e.Status)|$(@($e.Body.row.After)[0])" $e.Body.error
    Assert-Equal 'True' "$($e.Body.scope.after)"
    $e = & $api POST evaluate $null @{ target = 'Description'; expression = '[description]'; identity = 'G1' }
    Assert-True ($e.Status -eq 400 -and $e.Body.error -like '*ユーザー G1 が見つかりません*') $e.Body.error
    $job = [hashtable]::Synchronized(@{ Id = 'g1'; Kind = 'diff'; ObjectType = 'Group'; State = 'running'; AllMappings = $true; Targets = @(); Progress = [hashtable]::Synchronized(@{}) })
    InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $shared, $job
    Assert-Equal 'done' $job.State $job.Error
    Assert-Equal 'Group|4' "$($job.Result.objectType)|$($job.Result.summary.Users)"
    Assert-True (@($job.Result.warnings) -like '*グループを読む権限がトークンにない*') (@($job.Result.warnings) -join ' / ')
    $html = Get-Content -LiteralPath $job.Result.htmlPath -Raw
    Assert-True ($html -match '"ObjectType":\s*"Group"') 'レポートの JSON に ObjectType'
    $job = [hashtable]::Synchronized(@{ Id = 'g2'; Kind = 'user'; ObjectType = 'Group'; State = 'running'; Identity = 'G1'; AllMappings = $true; Targets = @(); Progress = [hashtable]::Synchronized(@{}) })
    InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $shared, $job
    Assert-Equal 'done' $job.State $job.Error
    Assert-Equal 'G1|group' "$($job.Result.user.SamAccountName)|$($job.Result.user.ObjectType)"
    Assert-True (@($job.Result.warnings) -like '*グループを読む権限がトークンにない*') '単体テストにも警告'
    $shared.Job = $job
    Assert-Equal 'Group' (InModule { param($s) Get-CssWebJob $s } $shared).objectType
    Assert-Equal '' (Get-TCalls) 'Graph に書き込まない'
}
