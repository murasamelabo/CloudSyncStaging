# スコープと上限の点検（Test-CssSyncScope）と、移行前の突き合わせ（Invoke-CssDiff -Migration）のテスト
# Run-Tests.ps1 が最後に読み込む。Start-TGroup、Test-It、InModule、Assert-*、$root、$tmp と、
# Run-Tests.ps1 の差分のテストで作ったファイル（$beforePath、$afterPath、$snapPath）、Reset-TGraph、Get-TCalls を使う。
# AD と Graph には触れない（LDAP の関数と Entra のユーザーの取得は、テストの中だけ差し替えて戻す）。

Start-TGroup 'スコープと上限の点検、移行前の突き合わせ'

$script:TGroupDn = 'OU=Groups,DC=contoso,DC=example'
function New-TScopeSchema([string[]]$Containers, [string[]]$Groups) {
    $j = New-TSchema -Containers $Containers | ConvertFrom-Json -Depth 50
    $j.synchronizationRules[0].groupFilter.includedGroups = @($Groups)
    $j | ConvertTo-Json -Depth 50
}
function New-TScopeSnapshot([string]$Path) {
    # u1、u2 は G1 の直接のメンバー。u5 は G2。u4 は inetOrgPerson
    $objects = @(
        New-TAdUser 1 'u1' -Extra @{ memberOf = @("CN=G1,$script:TGroupDn") }
        New-TAdUser 2 'u2' -Extra @{ memberOf = @("CN=G1,$script:TGroupDn", "CN=Other,$script:TGroupDn") }
        New-TAdUser 4 'u4' -Type 'inetOrgPerson' -Extra @{ memberOf = @("CN=G1,$script:TGroupDn") }
        New-TAdUser 5 'u5' -Extra @{ memberOf = @("CN=G2,$script:TGroupDn") }
        New-TAdUser 3 'u3' -Ou 'OU=Other,DC=contoso,DC=example'
    )
    [ordered]@{
        format = 'CloudSyncStaging.AdSnapshot/1'; exportedAt = '2026-12-19T00:00:00.0000000Z'
        domain = [ordered]@{ distinguishedName = 'DC=contoso,DC=example'; fqdn = 'contoso.example'; netBiosName = 'CONTOSO' }
        server = 'dc01.contoso.example'; searchBase = @('DC=contoso,DC=example'); attributes = @('memberOf'); objects = $objects
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
}
function Get-TCheck($Checks, [string]$Id) { @($Checks | Where-Object Id -eq $Id)[0] }

Test-It '点検（スナップショット）: 親の OU と重なる OU、ユーザーのいない OU、スコープ内の inetOrgPerson' {
    $schema = Join-Path $tmp 'check-ou.json'
    New-TScopeSchema -Containers 'OU=Pilot,DC=contoso,DC=example', 'OU=Svc,OU=Pilot,DC=contoso,DC=example', 'OU=Renamed,DC=contoso,DC=example' | Set-Content -LiteralPath $schema -Encoding utf8
    $r = Test-CssSyncScope -SchemaPath $schema -AdSnapshotPath $snapPath -Raw
    Assert-Equal 'False' "$($r.Probed)" 'スナップショットでは AD に問い合わせない'
    Assert-Equal 8 $r.Users
    Assert-Equal 'Ok' (Get-TCheck $r.Checks 'scope-count').Level
    $n = Get-TCheck $r.Checks 'scope-nested-ou'
    Assert-Equal 'Info' $n.Level
    Assert-True (@($n.Items) -like 'OU=Svc,OU=Pilot,DC=contoso,DC=example*') (@($n.Items) -join ' / ')
    $e = Get-TCheck $r.Checks 'scope-empty'
    Assert-Equal 'Warning' $e.Level 'スナップショットでは、ユーザーのいない OU を警告にする'
    Assert-Equal 'OU: OU=Renamed,DC=contoso,DC=example' (@($e.Items) -join ' / ')
    $i = Get-TCheck $r.Checks 'inetorgperson'
    Assert-Equal 'Warning|u4' "$($i.Level)|$(@($i.Items) -join ',')"
    Assert-True ((Get-TCheck $r.Checks 'object-count').Detail -like '*150,000*') (Get-TCheck $r.Checks 'object-count').Detail
    Assert-True ($null -eq (Get-TCheck $r.Checks 'group-members')) 'グループのスコープがなければ、グループの項目は出さない'
    $out = @(Test-CssSyncScope -SchemaPath $schema -AdSnapshotPath $snapPath 6>&1 | ForEach-Object { "$_" })
    Assert-True (@($out) -like '`[警告`] スコープ内の inetOrgPerson*') ($out -join ' / ')
    Assert-True (@($out) -like '*エラーと警告は 2 項目*') ($out -join ' / ')
}
Test-It '点検: OU とグループが 50 個を超えると警告し、グループのメンバーをスナップショットのユーザーで数える' {
    $schema = Join-Path $tmp 'check-many.json'
    New-TScopeSchema -Containers @(1..49 | ForEach-Object { "OU=O$_,DC=contoso,DC=example" }) -Groups "CN=G1,$script:TGroupDn", "CN=G2,$script:TGroupDn" | Set-Content -LiteralPath $schema -Encoding utf8
    $snap = Join-Path $tmp 'ad-groups.json'
    New-TScopeSnapshot $snap
    $r = Test-CssSyncScope -SchemaPath $schema -AdSnapshotPath $snap -Raw
    $c = Get-TCheck $r.Checks 'scope-count'
    Assert-Equal 'Warning' $c.Level $c.Detail
    Assert-True ($c.Detail -like '*OU 49 個とグループ 2 個で、合わせて 51 個*') $c.Detail
    $m = Get-TCheck $r.Checks 'group-members'
    Assert-Equal "Ok|CN=G1,$($script:TGroupDn): 3 / CN=G2,$($script:TGroupDn): 1" "$($m.Level)|$(@($m.Items) -join ' / ')"
    Assert-Equal 'Info' (Get-TCheck $r.Checks 'group-nested').Level 'スナップショットでは入れ子を調べられない'
}
Test-It '点検（LDAP の代わり）: AD にない OU とグループはエラー。入れ子のグループ、5 万を超えるグループ、ドメインの数は警告' {
    $schema = Join-Path $tmp 'check-probe.json'
    New-TScopeSchema -Containers 'OU=Pilot,DC=contoso,DC=example', 'OU=Gone,DC=contoso,DC=example' -Groups "CN=G1,$script:TGroupDn", "CN=Big,$script:TGroupDn", "CN=Lost,$script:TGroupDn" | Set-Content -LiteralPath $schema -Encoding utf8
    $snap = Join-Path $tmp 'ad-groups.json'
    New-TScopeSnapshot $snap
    $r = InModule {
        param($schemaPath, $snapPath)
        $saved = @{ Dn = ${function:Test-CssAdDn}; Members = ${function:Get-CssAdGroupMemberCount}; Domain = ${function:Get-CssAdDomainObjectCount} }
        try {
            function script:Test-CssAdDn { param($Server, $Credential, $Dn) $Dn -notmatch '^(OU=Gone|CN=Lost),' }
            function script:Get-CssAdGroupMemberCount {
                param($Server, $Credential, $DomainDn, $GroupDn)
                if ($GroupDn -like 'CN=Big,*') { return [pscustomobject]@{ Direct = 60000; NestedGroups = 0; NestedOnlyUsers = 0 } }
                [pscustomobject]@{ Direct = 4; NestedGroups = 2; NestedOnlyUsers = 3 }
            }
            function script:Get-CssAdDomainObjectCount { param($Server, $Credential, $DomainDn) 200000 }
            $model = Read-CssSchemaModel -Path $schemaPath
            $snapshot = Read-CssAdSnapshot -Path $snapPath
            $scoped = @(foreach ($o in $snapshot.Objects) { [pscustomobject]@{ Ad = $o; After = (Test-CssInScope $o $model) } })
            $probe = [pscustomobject]@{ Server = 'dc01'; Credential = $null; DomainDn = 'DC=contoso,DC=example' }
            @(Get-CssScopeCheck -Model $model -Scoped $scoped -Probe $probe -CountDomain)
        }
        finally {
            Set-Item -Path function:script:Test-CssAdDn -Value $saved.Dn
            Set-Item -Path function:script:Get-CssAdGroupMemberCount -Value $saved.Members
            Set-Item -Path function:script:Get-CssAdDomainObjectCount -Value $saved.Domain
        }
    } $schema, $snap
    $m = Get-TCheck $r 'scope-missing'
    Assert-Equal 'Error' $m.Level
    Assert-Equal "OU: OU=Gone,DC=contoso,DC=example / グループ: CN=Lost,$($script:TGroupDn)" (@($m.Items) -join ' / ')
    $b = Get-TCheck $r 'group-members'
    Assert-Equal "Warning|CN=Big,$($script:TGroupDn): 60,000" "$($b.Level)|$(@($b.Items) -join ' / ')"
    Assert-True ($b.Detail -like '*50,000*') $b.Detail
    $n = Get-TCheck $r 'group-nested'
    Assert-Equal 'Warning' $n.Level
    Assert-True (@($n.Items)[0] -like "CN=G1,*入れ子のグループ 2 個*3 人") (@($n.Items) -join ' / ')
    $d = Get-TCheck $r 'object-count'
    Assert-Equal 'Warning' $d.Level
    Assert-True ($d.Detail -like '*200,000 個*') $d.Detail
    Assert-True ((InModule { ${function:Test-CssAdDn}.ToString() }) -like '*DirectorySearcher*') '差し替えた関数を戻した'
}
Test-It 'LDAP: フィルターの値のエスケープと、「そのようなオブジェクトはない」のエラーの見分け' {
    Assert-Equal 'CN=a\5c,b \28x\29\2a' (InModule { ConvertTo-CssLdapFilterValue 'CN=a\,b (x)*' })
    $r = InModule {
        $inner = [System.Runtime.InteropServices.COMException]::new('There is no such object on the server.', -2147016656)
        $wrapped = [System.Management.Automation.MethodInvocationException]::new('FindAll', $inner)
        $other = [System.Runtime.InteropServices.COMException]::new('The server is not operational.', -2147016646)
        "$(Test-CssAdNoSuchObject $inner)|$(Test-CssAdNoSuchObject $wrapped)|$(Test-CssAdNoSuchObject $other)"
    }
    Assert-Equal 'True|True|False' $r
}
Test-It '全体実行の結果と JSON に、変更後のルールの点検（Checks）と Mode を入れる' {
    Assert-True ($null -ne $script:Diff) '差分のテストの結果がある'
    Assert-Equal 'Staging' $script:Diff.Mode
    Assert-True (@($script:Diff.Checks).Count -ge 3) "点検の数: $(@($script:Diff.Checks).Count)"
    Assert-Equal 'Warning' (Get-TCheck $script:Diff.Checks 'inetorgperson').Level
    $json = Get-Content -LiteralPath $script:Diff.JsonPath -Raw | ConvertFrom-Json
    Assert-Equal 'Staging' $json.Mode
    Assert-Equal (@($script:Diff.Checks).Id -join ',') (@($json.Checks).Id -join ',')
    Assert-True ($null -eq $json.Migration) '移行前の突き合わせでなければ Migration はない'
}

# 移行前の突き合わせ: Entra のユーザーの取得を、全員の一覧（All）を返すものに差し替える
function Invoke-TWithEntraAll([scriptblock]$Body) {
    InModule {
        param($a1, $a3)
        $script:TSavedIndex = ${function:Get-CssEntraUserIndex}
        $u1 = [pscustomobject]@{ id = 'e-u1'; onPremisesSyncEnabled = $true; onPremisesImmutableId = $a1; userPrincipalName = 'u1@contoso.example'; department = 'Sales'; jobTitle = 'Boss'; displayName = 'User One'; mailNickname = 'u1'; employeeType = 'FTE'; onPremisesExtensionAttributes = [pscustomobject]@{ extensionAttribute1 = 'x1'; extensionAttribute2 = $null } }
        $u3 = [pscustomobject]@{ id = 'e-u3'; onPremisesSyncEnabled = $true; onPremisesImmutableId = $a3; userPrincipalName = 'u3@contoso.example'; displayName = 'User Three'; employeeType = 'Contractor' }
        $gh = [pscustomobject]@{ id = 'e-gh'; onPremisesSyncEnabled = $true; onPremisesImmutableId = 'Z2hvc3Q='; userPrincipalName = 'ghost@contoso.example'; displayName = 'Ghost'; onPremisesDistinguishedName = 'CN=ghost,OU=Old,DC=contoso,DC=example' }
        $cl = [pscustomobject]@{ id = 'e-cl'; onPremisesSyncEnabled = $null; userPrincipalName = 'cloud@contoso.onmicrosoft.com'; displayName = 'Cloud'; employeeType = 'Guest' }
        $script:TAll = @($u1, $u3, $gh, $cl)
        $script:TIndexModes = [System.Collections.Generic.List[string]]::new()
        function script:Get-CssEntraUserIndex {
            param($Anchors, $UserPrincipalNames, $Mode)
            $script:TIndexModes.Add($Mode)
            $ba = @{}; $bu = @{}
            foreach ($u in $script:TAll) { if ($u.onPremisesImmutableId) { $ba[$u.onPremisesImmutableId] = $u }; $bu[$u.userPrincipalName.ToLowerInvariant()] = $u }
            [pscustomobject]@{ ByAnchor = $ba; ByUpn = $bu; Mode = $Mode; All = $(if ($Mode -eq 'All') { $script:TAll } else { $null }) }
        }
    } (New-TGuid 1), (New-TGuid 3)
    try { & $Body }
    finally { InModule { Set-Item -Path function:script:Get-CssEntraUserIndex -Value $script:TSavedIndex } }
}

Test-It '移行前の突き合わせ: 同期の対象にならない人、マッピングにない属性、Entra と違うユーザー' {
    Reset-TGraph (New-TSchema)
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
    Invoke-TWithEntraAll {
        $w = Join-Path $tmp 'mig-1'
        $r = Invoke-CssDiff -Migration -AfterSchemaPath $beforePath -AdSnapshotPath $snapPath -WorkspacePath $w -WarningVariable warns -WarningAction SilentlyContinue 6>$null
        Assert-Equal 'All' ((InModule { $script:TIndexModes }) -join ',') 'Entra のユーザーは全員を読む'
        Assert-Equal "Migration|True|$beforePath|$beforePath" "$($r.Mode)|$($r.AllMappings)|$($r.BeforeSchema.Path)|$($r.AfterSchema.Path)" '片方だけのスキーマは両方に使う'
        Assert-True (-not (@($warns) -like '*マッピングとスコープの設定が同じ*')) (@($warns) -join ' / ')
        $m = $r.Migration
        Assert-Equal '4|3|1|2' "$($m.EntraUsers)|$($m.EntraSynced)|$($m.Matched)|$($m.EntraOnlyCount)"
        Assert-Equal '1|1|0' "$($m.EntraOnlyByReason.OutOfScope)|$($m.EntraOnlyByReason.NotInAd)|$($m.EntraOnlyByReason.Unknown)"
        $out = @($m.EntraOnly | Where-Object Reason -eq 'OutOfScope')[0]
        Assert-Equal 'u3@contoso.example|CN=u3,OU=Other,DC=contoso,DC=example' "$($out.UserPrincipalName)|$($out.AdDistinguishedName)"
        Assert-True ($out.ScopeReason) 'スコープ外の理由'
        $gh = @($m.EntraOnly | Where-Object Reason -eq 'NotInAd')[0]
        Assert-Equal 'ghost@contoso.example|CN=ghost,OU=Old,DC=contoso,DC=example' "$($gh.UserPrincipalName)|$($gh.OnPremisesDistinguishedName)"
        # 同期の対象になる u1 の値だけを数える（u3 とクラウドのユーザーの employeeType は数えない）
        Assert-Equal 'EmployeeType:1:u1@contoso.example,ExtensionAttribute1:1:u1@contoso.example' ((@($m.UnmappedAttributes) | ForEach-Object { "$($_.Target):$($_.Users):$(@($_.Samples) -join ';')" }) -join ',')
        Assert-Equal 1 $m.EntraDiffUsers
        # スコープに入る AD のユーザー（u1、u4、u5、svc-backup。u2 と MSOL_ は条件で外れる）のうち、Entra にいるのは u1 だけ
        Assert-Equal '1|0|3' "$($m.InScopeByJoin.SourceAnchor)|$($m.InScopeByJoin.UpnCandidate)|$($m.InScopeByJoin.None)"
        Assert-True ((@($r.Summary.Attributes) | Where-Object Target -eq 'Title').EntraChange -eq 1) 'Title は Entra（Boss）と違う'
        $json = Get-Content -LiteralPath $r.JsonPath -Raw | ConvertFrom-Json
        Assert-Equal 'Migration|2|1' "$($json.Mode)|$($json.Migration.EntraOnlyCount)|$($json.Migration.EntraDiffUsers)"
        Assert-Equal '' (Get-TCalls) 'Graph には書き込まない'
        Assert-Throws { Invoke-CssDiff -Migration -SkipEntra -AfterSchemaPath $beforePath -AdSnapshotPath $snapPath -WorkspacePath $w 6>$null } '*-SkipEntra*'
    }
}
Test-It '移行前の突き合わせ: スキーマを省略し、ステージングしていなければ、同期ジョブの今のスキーマを読んで使う' {
    Reset-TGraph (New-TSchema)
    Invoke-TWithEntraAll {
        $w = Join-Path $tmp 'mig-live'
        $r = Invoke-CssDiff -Migration -AdSnapshotPath $snapPath -WorkspacePath $w -WarningAction SilentlyContinue 6>$null
        Assert-Equal $r.BeforeSchema.Path $r.AfterSchema.Path
        Assert-True ((Split-Path $r.AfterSchema.Path -Leaf) -match '^schema-\d{8}-\d{6}-live\.json$') $r.AfterSchema.Path
        Assert-True ($r.AfterSchema.Path.StartsWith($w)) '作業フォルダーに保存'
        Assert-Equal '' (Get-TCalls) 'スキーマは GET だけ'
        Assert-Equal 2 $r.Migration.EntraOnlyCount
    }
}
Test-It 'Web UI: 点検のジョブ（スナップショット）と、全体実行の移行前の突き合わせ' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'web-check'
    $null = New-Item -ItemType Directory -Force -Path $w
    $shared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    $job = [hashtable]::Synchronized(@{ Id = 'c1'; Kind = 'check'; State = 'running'; Progress = [hashtable]::Synchronized(@{}) })
    InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $shared, $job
    Assert-Equal 'done' $job.State $job.Error
    Assert-Equal 'False|8' "$($job.Result.probed)|$($job.Result.users)"
    Assert-Equal 'Warning' (Get-TCheck $job.Result.checks 'inetorgperson').Level
    Assert-True ($job.Result.schema -like '*今のルール*') $job.Result.schema
    InModule { param($fake) $script:CssParseInvoker = $fake } $script:TFakeParse
    Invoke-TWithEntraAll {
        $job = [hashtable]::Synchronized(@{ Id = 'c2'; Kind = 'diff'; State = 'running'; AllMappings = $false; Migration = $true; Targets = @(); Progress = [hashtable]::Synchronized(@{}) })
        InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $shared, $job
        Assert-Equal 'done' $job.State $job.Error
        Assert-Equal 'Migration|3|1|2' "$($job.Result.mode)|$($job.Result.migration.entraSynced)|$($job.Result.migration.matched)|$($job.Result.migration.entraOnly)"
        Assert-True (@($job.Result.checks).Count -ge 3) '全体実行の結果にも点検'
        $shared.Job = $job
        $j = InModule { param($s) Get-CssWebJob $s } $shared
        Assert-Equal 'True' "$($j.migration)"
    }
    Assert-Equal '' (Get-TCalls) 'Graph には書き込まない'
}
