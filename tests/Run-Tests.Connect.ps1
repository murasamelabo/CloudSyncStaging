# Connect Sync の同期規則の書き出しから移行ルールを作る（ConvertFrom-CssConnectSyncRule）のテスト
# Run-Tests.ps1 が読み込む。Start-TGroup、Test-It、InModule、Assert-*、$root、$tmp と、Fixtures.ps1 の関数を使う。
# 書き出しのスクリプトは合成したもの。parseExpression はテストの中だけ差し替えて戻す（Graph には触れない）。

Start-TGroup 'Connect の規則の変換'

$script:TCxAdId = 'b891884f-051e-4a83-95af-2544101c9083'
$script:TCxEntraId = 'aaaaaaaa-0000-0000-0000-000000000001'

function New-TCxRuleText {
    <# Synchronization Rules Editor の Export と同じ形のスクリプト（規則 1 つ） #>
    param(
        [string]$Name, [string]$Direction = 'Inbound', [string]$Precedence = '50', [string]$Source = 'user', [string]$Target = 'person',
        [string]$Connector = "'$script:TCxAdId'", [string]$LinkType = 'Join', [string]$ImmutableTag = '',
        [object[]]$Flows = @(), [object[]]$ScopeGroups = @(), [object[]]$JoinGroups = @(), [switch]$Disabled
    )
    $q = { param($s) "'" + "$s".Replace("'", "''") + "'" }
    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine("New-ADSyncRule  ``")
    $null = $sb.AppendLine("-Name $(& $q $Name) ``")
    $null = $sb.AppendLine("-Identifier '$([guid]::NewGuid())' ``")
    $null = $sb.AppendLine("-Description '' ``")
    $null = $sb.AppendLine("-Direction '$Direction' ``")
    $null = $sb.AppendLine("-Precedence $Precedence ``")
    $null = $sb.AppendLine("-PrecedenceAfter '00000000-0000-0000-0000-000000000000' ``")
    $null = $sb.AppendLine("-PrecedenceBefore '00000000-0000-0000-0000-000000000000' ``")
    $null = $sb.AppendLine("-SourceObjectType '$Source' ``")
    $null = $sb.AppendLine("-TargetObjectType '$Target' ``")
    $null = $sb.AppendLine("-Connector $Connector ``")
    $null = $sb.AppendLine("-LinkType '$LinkType' ``")
    $null = $sb.AppendLine("-SoftDeleteExpiryInterval 0 ``")
    $null = $sb.AppendLine("-ImmutableTag $(& $q $ImmutableTag) ``")
    if ($Disabled) { $null = $sb.AppendLine("-Disabled ``") }
    $null = $sb.AppendLine('-OutVariable syncRule')
    $null = $sb.AppendLine()
    foreach ($f in $Flows) {
        $null = $sb.AppendLine("Add-ADSyncAttributeFlowMapping  ``")
        $null = $sb.AppendLine("-SynchronizationRule `$syncRule[0] ``")
        if ($f.Source) { $null = $sb.AppendLine("-Source @($((@($f.Source) | ForEach-Object { & $q $_ }) -join ',')) ``") }
        $null = $sb.AppendLine("-Destination $(& $q $f.Dest) ``")
        $null = $sb.AppendLine("-FlowType '$($f.Type)' ``")
        $null = $sb.AppendLine("-ValueMergeType '$(if ($f.Merge) { $f.Merge } else { 'Update' })' ``")
        if ($f.Expr) { $null = $sb.AppendLine("-Expression $(& $q $f.Expr) ``") }
        if ($f.Once) { $null = $sb.AppendLine("-ExecuteOnce ``") }
        $null = $sb.AppendLine('-OutVariable syncRule')
        $null = $sb.AppendLine()
    }
    foreach ($kind in 'Scope', 'Join') {
        $groups = if ($kind -eq 'Scope') { , $ScopeGroups } else { , $JoinGroups }
        foreach ($g in $groups) {
            $names = @()
            $i = 0
            foreach ($c in $g) {
                $null = $sb.AppendLine("New-Object  ``")
                $null = $sb.AppendLine("-TypeName 'Microsoft.IdentityManagement.PowerShell.ObjectModel.$($kind)Condition' ``")
                $null = $sb.AppendLine("-ArgumentList $((@($c) | ForEach-Object { & $q $_ }) -join ',') ``")
                $null = $sb.AppendLine("-OutVariable condition$i")
                $null = $sb.AppendLine()
                $names += "`$condition$i[0]"
                $i++
            }
            $null = $sb.AppendLine("Add-ADSync$($kind)ConditionGroup  ``")
            $null = $sb.AppendLine("-SynchronizationRule `$syncRule[0] ``")
            $null = $sb.AppendLine("-$($kind)Conditions @($($names -join ',')) ``")
            $null = $sb.AppendLine('-OutVariable syncRule')
            $null = $sb.AppendLine()
        }
    }
    $null = $sb.AppendLine("Add-ADSyncRule  ``")
    $null = $sb.AppendLine("-SynchronizationRule `$syncRule[0]")
    $null = $sb.AppendLine()
    $sb.ToString()
}

function New-TCxSchema {
    <# 変換の元にするスキーマ: テストのスキーマに、AD と Entra の属性の一覧と、グループの object mapping を足したもの #>
    $j = New-TSchema | ConvertFrom-Json -Depth 50 -AsHashtable
    $ad = @('extensionAttribute1', 'extensionAttribute3', 'extensionAttribute15', 'company', 'givenName', 'sn', 'title', 'userAccountControl', 'mailNickname', 'displayName', 'cn', 'sAMAccountName', 'msExchRecipientTypeDetails')
    $userObj = $j.directories[0].objects | Where-Object { $_.name -eq 'user' }
    $userObj.attributes = @($userObj.attributes) + @($ad | ForEach-Object { [ordered]@{ name = $_; type = 'String'; multivalued = $false } }) + @([ordered]@{ name = 'memberOf'; type = 'Reference'; multivalued = $true })
    $j.directories[0].objects = @($j.directories[0].objects) + @([ordered]@{ name = 'group'; attributes = @(
                [ordered]@{ name = 'description'; type = 'String'; multivalued = $false }, [ordered]@{ name = 'cn'; type = 'String'; multivalued = $false }, [ordered]@{ name = 'msExchRecipientTypeDetails'; type = 'String'; multivalued = $false }) })
    $entra = $j.directories[1].objects | Where-Object { $_.name -eq 'User' }
    $entra.attributes = @(
        foreach ($n in 'Department', 'DisplayName', 'Title', 'ExtensionAttribute15', 'Company', 'Alias', 'UserPrincipalName', 'AccountEnabled') { [ordered]@{ name = $n; type = 'String'; multivalued = $false } }
        [ordered]@{ name = 'ProxyAddresses'; type = 'String'; multivalued = $true }
        [ordered]@{ name = 'Manager'; type = 'Reference'; multivalued = $false }
    )
    $j.directories[1].objects = @($j.directories[1].objects) + @([ordered]@{ name = 'Group'; attributes = @([ordered]@{ name = 'Description'; type = 'String'; multivalued = $false }, [ordered]@{ name = 'DisplayName'; type = 'String'; multivalued = $false }) })
    $om = New-TObjectMapping 'Provision Active Directory groups' 'group' 'Group' @(
        New-TMapping 'Description' (New-TFunc 'Trim' @(New-TAttr 'description'))
        New-TMapping 'DisplayName' (New-TAttr 'cn')
    ) @(New-TClause 'isCriticalSystemObject' 'IS FALSE')
    $j.synchronizationRules[0].objectMappings = @($j.synchronizationRules[0].objectMappings) + @($om)
    $j | ConvertTo-Json -Depth 50
}

function global:ConvertTo-TCxTree([string]$Expression) {
    <# parseExpression の代わり: Cloud Sync の式を、parsedExpression と同じ形の木にする（比較は演算子の名前の Function にする） #>
    $st = @{ S = $Expression; I = 0 }
    function Skip-TCx { while ($st.I -lt $st.S.Length -and [char]::IsWhiteSpace($st.S[$st.I])) { $st.I++ } }
    function Read-TCxNode {
        Skip-TCx
        $start = $st.I
        $left = Read-TCxPrimary
        Skip-TCx
        foreach ($op in '<>', '=', '<', '>') {
            if ($st.I + $op.Length -le $st.S.Length -and $st.S.Substring($st.I, $op.Length) -eq $op) {
                $st.I += $op.Length
                $right = Read-TCxPrimary
                return [ordered]@{ expression = $st.S.Substring($start, $st.I - $start).Trim(); name = $op; type = 'Function'; parameters = @([ordered]@{ key = 'p1'; value = $left }, [ordered]@{ key = 'p2'; value = $right }) }
            }
        }
        $left
    }
    function Read-TCxPrimary {
        Skip-TCx
        $s = $st.S; $i = $st.I
        if ($s[$i] -eq '[') {
            $end = $s.IndexOf(']', $i)
            $st.I = $end + 1
            return [ordered]@{ expression = $s.Substring($i, $end - $i + 1); name = $s.Substring($i + 1, $end - $i - 1); type = 'Attribute'; parameters = @() }
        }
        if ($s[$i] -eq '"') {
            $j = $i + 1; $v = [System.Text.StringBuilder]::new()
            while ($s[$j] -ne '"') { if ($s[$j] -eq '\') { $j++ }; $null = $v.Append($s[$j]); $j++ }
            $st.I = $j + 1
            return [ordered]@{ expression = $s.Substring($i, $j - $i + 1); name = $v.ToString(); type = 'Constant'; parameters = @() }
        }
        if ($s[$i] -match '[0-9-]') {
            $j = $i + 1
            while ($j -lt $s.Length -and $s[$j] -match '[0-9.]') { $j++ }
            $st.I = $j
            return [ordered]@{ expression = $s.Substring($i, $j - $i); name = $s.Substring($i, $j - $i); type = 'Constant'; parameters = @() }
        }
        $j = $i
        while ($j -lt $s.Length -and $s[$j] -match '[A-Za-z0-9_]') { $j++ }
        $name = $s.Substring($i, $j - $i)
        if ($s[$j] -ne '(') { throw "parseExpression の代わり: 読めない式: $s" }
        $st.I = $j + 1
        $params = [System.Collections.Generic.List[object]]::new()
        $k = 0
        Skip-TCx
        if ($s[$st.I] -eq ')') { $st.I++ }
        else {
            while ($true) {
                $k++
                Skip-TCx
                if ($s[$st.I] -ne ',' -and $s[$st.I] -ne ')') { $params.Add([ordered]@{ key = "p$k"; value = (Read-TCxNode) }) }
                Skip-TCx
                if ($s[$st.I] -eq ',') { $st.I++; continue }
                $st.I++
                break
            }
        }
        [ordered]@{ expression = $s.Substring($i, $st.I - $i); name = $name; type = 'Function'; parameters = $params.ToArray() }
    }
    Read-TCxNode
}

function Use-TCxGraph([scriptblock]$Body) {
    <# parseExpression だけを返す Graph の代わりで $Body を動かし、戻す #>
    InModule {
        $script:TCxSaved = @{ Conn = $script:CssConnection; Fn = ${function:Invoke-CssGraphRequest} }
        $script:CssConnection = [pscustomobject]@{
            TenantId = 't'; ClientId = 'c'; Scopes = @(); AccessToken = $null; RefreshToken = $null; ExpiresAt = $null; GrantedScopes = @()
            ServicePrincipalId = '11111111-2222-3333-4444-555555555555'; ConfigurationName = 'contoso.example'; JobId = 'AD2AADProvisioning.abc.def'
        }
        $global:TCxCalls = [System.Collections.Generic.List[string]]::new()
        function script:Invoke-CssGraphRequest {
            param($Method, $Path, $Body)
            $null = Test-CssGraphAllowed -Method $Method -Path $Path -Body $Body
            $leaf = ($Path -split '/')[-1]
            $global:TCxCalls.Add("$Method $leaf")
            if ("$Method $leaf" -ne 'POST parseExpression') { throw "Graph の代わり: 想定していない呼び出し $Method $leaf" }
            $expr = ($Body | ConvertFrom-Json).expression
            $raw = if ($global:TCxReject -and $expr -match $global:TCxReject) { [ordered]@{ parsingSucceeded = $false; error = [ordered]@{ code = 'ExpressionInvalid'; message = 'test rejection' } } | ConvertTo-Json -Depth 5 }
            else { [ordered]@{ parsingSucceeded = $true; parsedExpression = (ConvertTo-TCxTree $expr) } | ConvertTo-Json -Depth 60 }
            [pscustomobject]@{ Status = 200; Ok = $true; Body = ($raw | ConvertFrom-Json -Depth 100); Raw = $raw; ElapsedMs = 0 }
        }
    }
    try { & $Body }
    finally { InModule { $script:CssConnection = $script:TCxSaved.Conn; Set-Item -Path function:script:Invoke-CssGraphRequest -Value $script:TCxSaved.Fn } }
}

$cxDir = Join-Path $tmp 'connect'
$null = New-Item -ItemType Directory -Path $cxDir
$cxBase = Join-Path $cxDir 'schema-base.json'
New-TCxSchema | Set-Content -LiteralPath $cxBase -Encoding utf8
$cxExecuted = Join-Path $cxDir 'executed.txt'
$cxScope = @(, @(, @('company', 'Contoso', 'EQUAL')))
$cxMain = Join-Path $cxDir 'rules-main.ps1'
@(
    "[int] `$p1 = 50"
    "`$connectorAD = Get-ADSyncConnector -Name 'contoso.example'"
    # 実行されれば、このファイルができる（読むだけなので、できてはいけない）
    "Set-Content -Path '$cxExecuted' -Value 'executed'"
    ''
    New-TCxRuleText -Name 'In from AD - User Department' -Precedence '$p1' -Connector '$connectorAD.Identifier' -ScopeGroups $cxScope -Flows @(
        @{ Dest = 'department'; Type = 'Expression'; Expr = 'IIF(IsPresent([extensionAttribute1]), UCase(Trim([extensionAttribute1])), NULL)' }
        @{ Dest = 'extensionAttribute15'; Type = 'Constant'; Source = @('Pilot') }
        @{ Dest = 'title'; Type = 'Expression'; Expr = 'Right([title], 3)' }
        @{ Dest = 'costCenterCode'; Type = 'Direct'; Source = @('extensionAttribute3') }
    )
    New-TCxRuleText -Name 'In from AD - User Alias' -Precedence 55 -Flows @(@{ Dest = 'mailNickname'; Type = 'Expression'; Expr = 'LCase([sAMAccountName])' })
    New-TCxRuleText -Name 'In from AD - User Cost center' -Precedence 56 -Flows @(@{ Dest = 'costCenter'; Type = 'Expression'; Expr = 'Trim([extensionAttribute3])' })
    New-TCxRuleText -Name 'Out to AAD - User DisplayName' -Direction 'Outbound' -Precedence 60 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -Flows @(
        @{ Dest = 'displayName'; Type = 'Expression'; Expr = '[givenName] & " " & [sn] & " (" & [costCenter] & ")"' }
        @{ Dest = 'manager'; Type = 'Direct'; Source = @('manager') }
    )
    New-TCxRuleText -Name 'In from AD - User Common' -Precedence 104 -ImmutableTag 'Microsoft.InfromADUserCommon.004' -Flows @(@{ Dest = 'department'; Type = 'Direct'; Source = @('department') })
    New-TCxRuleText -Name 'In from AD - User Old' -Precedence 57 -Disabled -Flows @(@{ Dest = 'department'; Type = 'Constant'; Source = @('Old') })
    New-TCxRuleText -Name 'In from AD - User Join only' -Precedence 58 -LinkType 'JoinNoFlow' -JoinGroups @(, @(, @('employeeID', 'employeeId', 'False')))
    New-TCxRuleText -Name 'Out to AD - User Writeback' -Direction 'Outbound' -Precedence 59 -Source 'person' -Target 'user' -Flows @(@{ Dest = 'msDS-ExternalDirectoryObjectId'; Type = 'Direct'; Source = @('cloudAnchor') })
    New-TCxRuleText -Name 'In from AD - User Sticky' -Precedence 61 -LinkType 'StickyJoin' -JoinGroups @(, @(, @('employeeID', 'employeeId', 'False')))
    New-TCxRuleText -Name 'In from AD - inetOrgPerson Title' -Precedence 62 -Source 'inetOrgPerson' -Flows @(@{ Dest = 'title'; Type = 'Direct'; Source = @('title') })
    New-TCxRuleText -Name 'In from AD - Group Description' -Precedence 63 -Source 'group' -Target 'group' -Flows @(@{ Dest = 'description'; Type = 'Expression'; Expr = 'IIF(IsNullOrEmpty([description]), "(none)", Trim([description]))' })
    New-TCxRuleText -Name 'In from AD - User Merge' -Precedence 64 -Flows @(@{ Dest = 'proxyAddresses'; Type = 'Direct'; Source = @('proxyAddresses'); Merge = 'MergeCaseInsensitive' })
) -join "`n" | Set-Content -LiteralPath $cxMain -Encoding utf8

Test-It 'スクリプトは実行せずに読む。規則、優先順位の変数、コネクタ、属性の流れ、スコープの条件を取り出す' {
    $r = InModule { param($p) Read-CssConnectRuleFile -Path $p } $cxMain
    Assert-True (-not (Test-Path -LiteralPath $cxExecuted)) 'スクリプトの中のコマンドを実行しない'
    Assert-Equal 12 @($r.Rules).Count '規則の数'
    $d = $r.Rules[0]
    Assert-Equal 'In from AD - User Department' $d.Name
    Assert-Equal 50 $d.Precedence '[int] $p1 = 50 から読む'
    Assert-Equal 'Inbound' $d.Direction
    Assert-True ($d.ConnectorHint -like 'connectorAD*contoso.example') 'Get-ADSyncConnector の変数'
    Assert-Equal 4 $d.Flows.Count '属性の流れ'
    Assert-Equal 'department|Expression|IIF(IsPresent([extensionAttribute1]), UCase(Trim([extensionAttribute1])), NULL)' "$($d.Flows[0].Destination)|$($d.Flows[0].FlowType)|$($d.Flows[0].Expression)"
    Assert-Equal 'Pilot' $d.Flows[1].Source
    Assert-Equal 1 $d.ScopeGroups.Count 'スコープのグループ'
    Assert-Equal 'company|Contoso|EQUAL' "$($d.ScopeGroups[0][0].Attribute)|$($d.ScopeGroups[0][0].Value)|$($d.ScopeGroups[0][0].Operator)"
    Assert-True $d.Added 'Add-ADSyncRule'
    Assert-True ($r.Rules | Where-Object Name -eq 'In from AD - User Old').Disabled '-Disabled'
    Assert-Equal 1 ($r.Rules | Where-Object Name -eq 'In from AD - User Sticky').JoinGroups.Count '紐付けの条件'
}

Test-It 'Connect の式を Cloud Sync の式にする（関数の名前、引数の並び、& のつなぎ、NULL、変数、16 進数）' {
    InModule {
        $ad = [System.Collections.Generic.Dictionary[string, object]]::new()
        foreach ($n in 'givenName', 'sn', 'proxyAddresses', 'userAccountControl', 'department', 'title', 'mail') { $ad[$n.ToLowerInvariant()] = [pscustomobject]@{ Name = $n; Multivalued = ($n -eq 'proxyAddresses') } }
        $cases = [ordered]@{
            'UCase(Trim([givenName]))'                          = 'ToUpper(Trim([givenName]))'
            'Left([givenName],1) & [SN]'                        = 'Join("", Left([givenName], 1), [sn])'
            'IIF(IsNullOrEmpty([mail]), NULL, LCase([mail]))'   = 'IIF(IsNullOrEmpty([mail]), , ToLower([mail]))'
            'Replace([title], "Mgr", "Manager")'                = 'Replace([title], "Mgr", , , "Manager", , )'
            'Join([proxyAddresses], ";")'                       = 'Join(";", [proxyAddresses])'
            'Join([proxyAddresses])'                            = 'Join(" ", [proxyAddresses])'
            'IIF(IsBitSet([userAccountControl], 2), "D", "E")'  = 'IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "False", "True"), "False")="True", "D", "E")'
            'BitAnd([userAccountControl], &H10)'                = 'BitAnd([userAccountControl], 16)'
            '[sn] & "@" & %Domain.FQDN%'                        = 'Join("", [sn], "@", %DomainFQDN%)'
            '"say ""hi"" \ ok"'                                 = '"say \"hi\" \\ ok"'
            'IIF([department] = "Sales", "S", IIF([department] <> "Ops", "X", "O"))' = 'IIF(IIF(IsPresent([department]), IIF([department]="Sales", "True", "False"), "False")="True", "S", IIF(IIF(IsPresent([department]), IIF([department]<>"Ops", "True", "False"), "False")="True", "X", "O"))'
            'Switch([department], "A", "1")'                    = $null
            'Mid([sn], 2, 3)'                                   = 'Mid([sn], 2, 3)'
            'InStr([mail], "@")'                                = 'InStr([mail], "@")'
            'CStr(Count([proxyAddresses]))'                     = 'CStr(Count([proxyAddresses]))'
            # CBool は、値を受け取るなら Cloud Sync の CBool のまま、条件を受け取るなら IIF にする（Cloud Sync の CBool は比較を受け取らない）
            'CBool(BitAnd([userAccountControl], 2))'            = 'CBool(BitAnd([userAccountControl], 2))'
            'IIF(CBool(BitAnd([userAccountControl], 2)), "D", "E")' = 'IIF(CBool(BitAnd([userAccountControl], 2))="True", "D", "E")'
            'CBool([department] = "Sales")'                     = 'IIF(IIF(IsPresent([department]), IIF([department]="Sales", "True", "False"), "False")="True", "True", "False")'
        }
        foreach ($k in $cases.Keys) {
            $ctx = New-CssCxContext -Mode In -AdAttributes $ad
            if ($null -eq $cases[$k]) { continue }
            $v = ConvertTo-CssCxValue (ConvertFrom-CssConnectExpression $k) $ctx
            Assert-Equal $cases[$k] $v $k
        }
        # Connect の Switch は条件と値の組
        $ctx = New-CssCxContext -Mode In -AdAttributes $ad
        Assert-Equal 'IIF(IIF(IsPresent([department]), IIF([department]="A", "True", "False"), "False")="True", "1", IIF(IsPresent([title]), "2", ))' (ConvertTo-CssCxValue (ConvertFrom-CssConnectExpression 'Switch([department] = "A", "1", IsPresent([title]), "2")') $ctx)
        Assert-True ($ctx.Notes -match 'Switch') 'Switch の注記'
        # NULL は値なし（Fall）、AuthoritativeNull は Auth
        $ctx = New-CssCxContext -Mode In -AdAttributes $ad
        $null = ConvertTo-CssCxValue (ConvertFrom-CssConnectExpression 'IIF(IsPresent([mail]), [mail], AuthoritativeNull)') $ctx
        Assert-True ($ctx.Auth -and -not $ctx.Fall) 'AuthoritativeNull'
    }
}

Test-It 'Cloud Sync にない関数と書き方は、理由をつけて変換できないとする' {
    InModule {
        $ad = [System.Collections.Generic.Dictionary[string, object]]::new()
        foreach ($n in 'title', 'mail', 'whenCreated', 'sn') { $ad[$n.ToLowerInvariant()] = [pscustomobject]@{ Name = $n; Multivalued = $false } }
        $cases = [ordered]@{
            'Right([title], 3)'                           = '*Right*'
            'FormatDateTime([whenCreated], "yyyy-MM-dd")' = '*FormatDateTime*4*'
            'Len([sn]) + 1'                               = '*算術*'
            'InStr([mail], "@", 1, vbTextCompare)'        = '*vbTextCompare*'
            'Replace([title], "\n", " ")'                 = '*\n*'
            'Mid([sn], 0, 2)'                             = '*Mid*1 より小さい*'
            'Select($item, [mail], Trim($item))'          = '*Select*'
            'Foo([mail])'                                 = '*知らない関数*Foo*'
            '[mail] & CRLF'                               = '*CRLF*'
            '%Connector.Domain%'                          = '*%Connector.Domain%*'
            'Left([mail], 2'                              = '*閉じかっこ*'
            'Trim([mail],)'                               = '*空のもの*'
        }
        foreach ($k in $cases.Keys) {
            $ctx = New-CssCxContext -Mode In -AdAttributes $ad
            $msg = $null
            try { $null = ConvertTo-CssCxValue (ConvertFrom-CssConnectExpression $k) $ctx } catch [CssConnectNotConverted] { $msg = $_.Exception.Message }
            Assert-True ($msg -like $cases[$k]) "$k → $msg"
        }
    }
}

Test-It '計画: 受信と送信の規則を優先順位の順に重ね、スコープの条件で包み、今の式に戻す' {
    $plan = InModule {
        param($p, $base, $entra)
        $r = Read-CssConnectRuleFile -Path $p
        Get-CssConnectConversionPlan -Rules $r.Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) -EntraConnectorId $entra
    } $cxMain, $cxBase, $script:TCxEntraId
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x }
    $cond = 'IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True"'
    Assert-Equal "Coalesce(IIF($cond, IIF(IsPresent([extensionAttribute1]), ToUpper(Trim([extensionAttribute1])), ), ), Trim([department]))" $m['User/Department'].Expression 'Department'
    Assert-Equal "IIF($cond, `"Pilot`", [extensionAttribute15])" $m['User/ExtensionAttribute15'].Expression '定数は Coalesce で包まない'
    Assert-Equal 'Coalesce(ToLower([sAMAccountName]), [mailNickname])' $m['User/Alias'].Expression 'mailNickname は Alias'
    # 送信の規則のメタバースの属性 costCenter は、Cloud Sync にないので、それを作る受信の規則の式に置き換える
    Assert-Equal 'Coalesce(Join("", [givenName], " ", [sn], " (", Trim([extensionAttribute3]), ")"), IIF(IsPresent([displayName]), [displayName], [cn]))' $m['User/DisplayName'].Expression 'DisplayName'
    Assert-Equal 'Coalesce(IIF(IsNullOrEmpty([description]), "(none)", Trim([description])), Trim([description]))' $m['Group/Description'].Expression 'グループ'
    $st = @{}; foreach ($i in $plan.Items) { $st["$($i.Rule)|$($i.Destination)|$($i.Kind)"] = $i }
    Assert-Equal 'NotConverted' $st['In from AD - User Department|title|Flow'].Status 'Right'
    Assert-True ($st['In from AD - User Department|title|Flow'].Notes -match 'Right') 'Right の理由'
    Assert-Equal 'NotConverted' $st['In from AD - User Department|costCenterCode|Flow'].Status 'Cloud Sync にない属性'
    Assert-Equal 'Converted' $st['In from AD - User Cost center|costCenter|Flow'].Status '送信の規則の式に入れる'
    Assert-Equal 'NotConverted' $st['Out to AAD - User DisplayName|manager|Flow'].Status '参照の属性'
    Assert-Equal 'Skipped' $st['In from AD - User Common||Rule'].Status '標準の規則'
    Assert-Equal 'Skipped' $st['In from AD - User Old||Rule'].Status '無効の規則'
    Assert-Equal 'Skipped' $st['In from AD - User Join only||Rule'].Status 'JoinNoFlow'
    Assert-Equal 'NotConverted' $st['Out to AD - User Writeback||Rule'].Status '書き戻しは Cloud Sync で実現できないので、変換できないものとして警告に出す'
    Assert-Equal 'NotConverted' $st['In from AD - User Sticky||Join'].Status '紐付けの条件'
    Assert-Equal 'NotConverted' $st['In from AD - inetOrgPerson Title|title|Flow'].Status 'inetOrgPerson だけの規則'
    Assert-Equal 'NotConverted' $st['In from AD - User Merge|proxyAddresses|Flow'].Status '値のまとめ方'
    Assert-Equal 'Approximate' $st['In from AD - User Department|department|Flow'].Status '注記があれば Approximate'
    Assert-True (-not ($plan.Mappings | Where-Object Target -eq 'Title')) '変換できない属性は変えない'
}

Test-It '計画: 同じ属性を変える規則が複数あれば、優先順位の高い規則を先に重ねる。AuthoritativeNull はほかの規則に戻らない' {
    $p = Join-Path $cxDir 'rules-layer.ps1'
    @(
        New-TCxRuleText -Name 'In from AD - User Dept B' -Precedence 60 -Flows @(@{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([title])' })
        New-TCxRuleText -Name 'In from AD - User Dept A' -Precedence 40 -ScopeGroups @(, @(, @('company', 'Contoso', 'EQUAL'))) -Flows @(@{ Dest = 'department'; Type = 'Constant'; Source = @('Contoso') })
        New-TCxRuleText -Name 'In from AD - User Mail' -Precedence 41 -ScopeGroups @(, @(, @('company', 'X', 'NOTEQUAL'))) -Flows @(@{ Dest = 'displayName'; Type = 'Expression'; Expr = 'IIF(IsPresent([sn]), [sn], AuthoritativeNull)' })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m[$x.Target] = $x.Expression }
    Assert-Equal 'IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", "Contoso", Coalesce(Trim([title]), Trim([department])))' $m['Department']
    Assert-Equal 'IIF(IIF(IsPresent([company]), IIF([company]="X", "False", "True"), "True")="True", IIF(IsPresent([sn]), [sn], ), IIF(IsPresent([displayName]), [displayName], [cn]))' $m['DisplayName']
}

Test-It '計画: AuthoritativeNull だけの流れは、条件があれば IIF(条件, , 残り) にし、条件がなければ変換できないものにする（NULL だけの流れは変換しない）' {
    $p = Join-Path $cxDir 'rules-authnull.ps1'
    @(
        New-TCxRuleText -Name 'In from AD - User Clear' -Precedence 40 -ScopeGroups @(, @(, @('company', '', 'ISNOTNULL'))) -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'AuthoritativeNull' })
        New-TCxRuleText -Name 'In from AD - User Clear all' -Precedence 41 -Flows @(@{ Dest = 'company'; Type = 'Expression'; Expr = 'AuthoritativeNull' })
        New-TCxRuleText -Name 'In from AD - User Null' -Precedence 42 -Flows @(@{ Dest = 'extensionAttribute15'; Type = 'Expression'; Expr = 'NULL' })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m[$x.Target] = $x.Expression }
    Assert-True ($m['Title'] -like 'IIF(IsPresent([[]company]), , ?*)') "条件つきの AuthoritativeNull: $($m['Title'])"
    $st = @{}; foreach ($it in $plan.Items | Where-Object Kind -eq 'Flow') { $st[$it.Destination] = $it }
    Assert-True ($st['title'].Status -in 'Converted', 'Approximate') "条件つきの状態: $($st['title'].Status)"
    Assert-Equal 'NotConverted' $st['company'].Status
    Assert-True (@($st['company'].Notes) -match 'AuthoritativeNull') 'いつも値を消す規則の理由'
    Assert-Equal 'Skipped' $st['extensionAttribute15'].Status
    Assert-True (-not $m.ContainsKey('Company') -and -not $m.ContainsKey('ExtensionAttribute15')) '変えないマッピング'
}

Test-It 'スコープ: cloudFiltered の規則（同期しない条件、同期する条件と残りを除く規則）を、今のスコープフィルターのグループごとに足す' {
    $p = Join-Path $cxDir 'rules-filter.ps1'
    @(
        New-TCxRuleText -Name 'In from AD - User Sales only' -Precedence 80 -ScopeGroups @(, @(, @('department', 'Sales', 'EQUAL'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('False') })
        New-TCxRuleText -Name 'In from AD - User Catch-all filter' -Precedence 99 -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })
        New-TCxRuleText -Name 'In from AD - User DoNotSync' -Precedence 50 -ScopeGroups @(@(, @('extensionAttribute15', 'NoSync', 'EQUAL')), @(@('sAMAccountName', 'svc-', 'STARTSWITH'), @('userAccountControl', '2', 'ISBITSET'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    Assert-Equal 1 @($plan.Scopes).Count 'user の object mapping だけ'
    $s = $plan.Scopes[0]
    Assert-Equal 'User|user|1' "$($s.Kind)|$($s.SourceObject)|$($s.Before)"
    # 同期する = 部署が Sales、かつ、除外の条件（ext15 が NoSync、または svc- で始まり無効）に当たらない
    $want = @(
        'department EQUALS Sales|extensionAttribute15 NOT EQUALS NoSync|sAMAccountName NOT REGEX MATCH ^svc-'
        'department EQUALS Sales|extensionAttribute15 NOT EQUALS NoSync|userAccountControl !& 2'
    )
    $got = @(foreach ($g in $s.Groups) {
            $extra = @($g.clauses | Select-Object -Skip 5)
            (@($extra | ForEach-Object { "$($_.sourceOperandName) $($_.operatorName)$(if ($_.targetOperand) { ' ' + (@($_.targetOperand.values) -join ',') })" }) -join '|')
        })
    Assert-Equal ($want -join ' OR ') ($got -join ' OR ') '足す条件'
    Assert-Equal 'DefaultUserExclusions-1|DefaultUserExclusions-2' (@($s.Groups | ForEach-Object { $_.name }) -join '|') 'グループの名前'
    Assert-Equal 5 @(@($s.Groups[0].clauses) | Select-Object -First 5 | Where-Object { $_.sourceOperandName -in 'isCriticalSystemObject', 'adminDescription', 'sAMAccountName', 'msExchRecipientTypeDetails' }).Count '今の除外の条件を残す'
    $items = @($plan.Items | Where-Object Kind -eq 'Scope')
    Assert-Equal 3 $items.Count
    Assert-True (@($items | Where-Object { $_.Notes -match '標準の除外' }).Count -eq 3) '同期するものを選ぶ規則の注記'
}

Test-It 'スコープ: 変換できない cloudFiltered（ISMEMBEROF、式、だれも同期しない）は、スコープを変えずに警告する' {
    $base = [System.IO.File]::ReadAllText($cxBase)
    $cases = [ordered]@{
        'memberof' = @{ Rule = (New-TCxRuleText -Name 'In from AD - User Group filter' -ScopeGroups @(, @(, @('memberOf', 'CN=Pilot,DC=contoso,DC=example', 'ISMEMBEROF'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })); Like = '*ISMEMBEROF*' }
        'expr'     = @{ Rule = (New-TCxRuleText -Name 'In from AD - User Expr filter' -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Expression'; Expr = 'IIF([department]="X", True, NULL)' })); Like = '*式で cloudFiltered*' }
        'nobody'   = @{ Rule = (New-TCxRuleText -Name 'In from AD - User All filtered' -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })); Like = '*だれも同期されません*' }
        'endswith' = @{ Rule = (New-TCxRuleText -Name 'In from AD - User Ends' -ScopeGroups @(, @(, @('proxyAddresses', 'x', 'ENDSWITH'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })); Like = '*複数値の属性*' }
    }
    foreach ($k in $cases.Keys) {
        $p = Join-Path $cxDir "rules-filter-$k.ps1"
        $cases[$k].Rule | Set-Content -LiteralPath $p -Encoding utf8
        $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson $base } $p, $base
        Assert-Equal 0 @($plan.Scopes).Count "$k のスコープは変えない"
        $it = @($plan.Items | Where-Object Kind -eq 'Scope')
        Assert-Equal 'NotConverted' $it[0].Status $k
        Assert-True ((@($it[0].Notes) -join ' ') -like $cases[$k].Like) "$k の理由: $(@($it[0].Notes) -join ' ')"
    }
    # 末尾の比較は、単一値の属性なら正規表現にする
    $p = Join-Path $cxDir 'rules-filter-ends.ps1'
    New-TCxRuleText -Name 'In from AD - User Ends' -ScopeGroups @(, @(, @('sAMAccountName', '.adm', 'ENDSWITH'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') }) | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson $base } $p, $base
    $c = @($plan.Scopes[0].Groups[0].clauses)[-1]
    Assert-Equal 'sAMAccountName|NOT REGEX MATCH|\.adm$' "$($c.sourceOperandName)|$($c.operatorName)|$(@($c.targetOperand.values) -join ',')"
}

Test-It '実際の書き出しの形を読む（要素が 1 つの -Source、引用符と改行のある説明、条件のグループ 2 つ、ISBITNOTSET、CBool）' {
    # connect-export/ec01-custom.sre-export.txt は、EC01（Entra Connect Sync 2.6.92.0）で、Synchronization Rules Editor の Export と同じ処理
    # （SyncUICommon.dll の SyncRulePowerShellSerializer.Serialize(rule, $false)）で書き出したもの（2026-12-20）。規則はサーバーに保存していない。
    # 改行は CRLF で、説明の中だけ LF。間違って実行されないよう、拡張子を .txt にしてある
    $p = Join-Path $cxDir 'sre-export.ps1'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'connect-export/ec01-custom.sre-export.txt') -Destination $p
    $r = InModule { param($p) Read-CssConnectRuleFile -Path $p } $p
    Assert-Equal 0 @($r.Notes).Count (@($r.Notes) -join ' / ')
    Assert-Equal 'In from AD - User DoNotSyncFilter|In from AD - User Custom Attributes|In from AD - User Company by OU|In from AD - Group Custom Description|Out to AAD - User Custom Department' (@($r.Rules | ForEach-Object { $_.Name }) -join '|')
    Assert-Equal '50|51|52|53|54' (@($r.Rules | ForEach-Object { $_.Precedence }) -join '|')
    Assert-True (-not @($r.Rules | Where-Object { -not $_.Added })) 'すべて Add-ADSyncRule で追加している'
    $a = $r.Rules[0]
    # 説明（-Description）は使わないが、引用符（2 つ重ね）と改行があっても、続きの引数を読める
    Assert-Equal 'Inbound|user|person|Join' "$($a.Direction)|$($a.SourceObjectType)|$($a.TargetObjectType)|$($a.LinkType)" '説明の後の引数'
    Assert-Equal 2 @($a.ScopeGroups).Count '条件のグループ'
    Assert-Equal 'sAMAccountName STARTSWITH svc-|userAccountControl ISBITSET 2' (@($a.ScopeGroups[1] | ForEach-Object { "$($_.Attribute) $($_.Operator) $($_.Value)" }) -join '|') '2 つ目のグループ（変数の名前は condition0 から振り直す）'
    $title = $r.Rules[1].Flows | Where-Object Destination -eq 'title'
    Assert-Equal 'Direct|1|title' "$($title.FlowType)|$(@($title.Source).Count)|$(@($title.Source)[0])" '-Source @(''title'') は要素が 1 つの配列のまま'

    $plan = InModule {
        param($p, $base)
        Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) -AdConnectorId '6e126ee2-340b-4eed-b131-6e3d06693181' -EntraConnectorId 'b891884f-051e-4a83-95af-2544101c9083'
    } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x }
    $admin = 'IIF(IIF(IsPresent([adminDescription]), IIF(Left([adminDescription], 5)="User_", "False", "True"), "True")="True"'
    # 式には [ ] があるので、-like ではなく StartsWith と Contains で比べる
    Assert-True ($m['User/Title'].Expression.StartsWith("Coalesce($admin, [title], ), ")) $m['User/Title'].Expression
    Assert-True ($m['User/ExtensionAttribute15'].Expression.Contains('IIF(CBool(BitAnd([userAccountControl], 2))="True", "Disabled", "Enabled")')) $m['User/ExtensionAttribute15'].Expression
    # ISBITNOTSET: ビットが立っていなければ成り立つ。userAccountControl に値がなければ、立っていないものとする
    $notSet = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), "True")="True"'
    Assert-True ($m['User/Company'].Expression.Contains(", IIF($notSet, `"True`", `"False`"), `"False`")=`"True`", `"Murasame Lab`", ")) $m['User/Company'].Expression
    $st = @{}; foreach ($i in $plan.Items) { $st["$($i.Rule)|$($i.Destination)|$($i.Kind)"] = $i }
    Assert-True ($st['In from AD - User Company by OU|company|Flow'].Status -in 'Converted', 'Approximate') 'ISBITNOTSET は変換できる'
    # cloudFiltered の規則: 同期しない条件のグループ 2 つ（ext15 が NoSync、または svc- で始まり無効）を、今のグループに足す
    $s = @($plan.Scopes | Where-Object Kind -eq 'User')[0]
    $got = @(foreach ($g in $s.Groups) { (@(@($g.clauses | Select-Object -Skip 5) | ForEach-Object { "$($_.sourceOperandName) $($_.operatorName)$(if ($_.targetOperand) { ' ' + (@($_.targetOperand.values) -join ',') })" }) -join '|') })
    Assert-Equal 'extensionAttribute15 NOT EQUALS NoSync|sAMAccountName NOT REGEX MATCH ^svc- OR extensionAttribute15 NOT EQUALS NoSync|userAccountControl !& 2' ($got -join ' OR ') '足す条件'
}

Test-It 'スコープ: ISBITNOTSET の cloudFiltered（標準の In from AD - User AccountEnabled と同じ演算子）' {
    $p = Join-Path $cxDir 'rules-bitnotset.ps1'
    New-TCxRuleText -Name 'In from AD - User Enabled only' -Precedence 70 -ScopeGroups @(, @(, @('userAccountControl', '2', 'ISBITNOTSET'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') }) | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $s = @($plan.Scopes)[0]
    # ビットが立っていないものを同期しない = ビットが立っているものだけを同期する
    Assert-Equal 'userAccountControl & 2' (@(@($s.Groups[0].clauses | Select-Object -Skip 5) | ForEach-Object { "$($_.sourceOperandName) $($_.operatorName) $(@($_.targetOperand.values) -join ',')" }) -join '|')
}

Test-It '計画: 標準の送信の規則（とその複製）のスコープの条件（sourceObjectType、cloudMastered、sourceAnchor など）は、標準の受信の規則の値で決める。同じ式は重ねない' {
    $p = Join-Path $cxDir 'rules-outbound-std.ps1'
    $std = @(@('sourceObjectType', 'User', 'EQUAL'), @('cloudMastered', 'True', 'NOTEQUAL'))
    $grp = @(@('cloudMastered', 'True', 'NOTEQUAL'), @('sourceAnchor', '', 'ISNOTNULL'))
    @(
        New-TCxRuleText -Name 'Out to AAD - User Join - Cloned' -Direction 'Outbound' -Precedence 61 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -ScopeGroups @(, ($std + @(, @('cloudFiltered', 'True', 'NOTEQUAL')) + @(, @('sourceAnchor', '', 'ISNOTNULL')) + @(, @('accountEnabled', '', 'ISNOTNULL')))) -Flows @(@{ Dest = 'department'; Type = 'Direct'; Source = @('department') })
        New-TCxRuleText -Name 'Out to AAD - Contact Title' -Direction 'Outbound' -Precedence 62 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -ScopeGroups @(, @(, @('sourceObjectType', 'Contact', 'EQUAL'))) -Flows @(@{ Dest = 'title'; Type = 'Direct'; Source = @('title') })
        New-TCxRuleText -Name 'Out to AAD - Group Custom' -Direction 'Outbound' -Precedence 63 -Source 'group' -Target 'group' -Connector "'$script:TCxEntraId'" -ScopeGroups @(, $grp) -Flows @(@{ Dest = 'description'; Type = 'Direct'; Source = @('cn') })
        New-TCxRuleText -Name 'Out to AAD - Group Typed' -Direction 'Outbound' -Precedence 64 -Source 'group' -Target 'group' -Connector "'$script:TCxEntraId'" -ScopeGroups @(, @(, @('sourceObjectType', 'Group', 'EQUAL'))) -Flows @(@{ Dest = 'displayName'; Type = 'Direct'; Source = @('cn') })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; $mb = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x.Expression; $mb["$($x.Kind)/$($x.Target)"] = $x.Before }
    # sourceObjectType EQUAL User と sourceAnchor ISNOTNULL は、どちらも「リンクされたメールボックスでない」（同じ条件は 1 つにする）
    $nl = 'IIF(IsPresent([msExchRecipientTypeDetails]), IIF([msExchRecipientTypeDetails]="2", "False", "True"), "True")="True"'
    Assert-Equal "Coalesce(IIF($nl, [department], ), Trim([department]))" $m['User/Department'] 'ユーザー'
    Assert-Equal 'Coalesce([cn], Trim([description]))' $m['Group/Description'] 'グループ（sourceAnchor はいつもある）'
    Assert-True (-not $m.ContainsKey('User/Title') -or $m['User/Title'] -eq '[title]') "連絡先だけの規則は当てはまらない: $($m['User/Title'])"
    Assert-True (-not $m.ContainsKey('Group/DisplayName') -or $m['Group/DisplayName'] -ceq $mb['Group/DisplayName']) "グループに sourceObjectType はない: $($m['Group/DisplayName'])"
    $st = @{}; foreach ($i in $plan.Items | Where-Object Kind -eq 'Flow') { $st["$($i.Rule)|$($i.Destination)"] = $i }
    Assert-True ($st['Out to AAD - User Join - Cloned|department'].Status -in 'Converted', 'Approximate') "状態: $($st['Out to AAD - User Join - Cloned|department'].Status)"
    Assert-True (@($st['Out to AAD - User Join - Cloned|department'].Notes) -match 'cloudFiltered NOTEQUAL True') '除いた条件を注記に出す'
    Assert-True (@($st['Out to AAD - User Join - Cloned|department'].Notes) -match 'リンクされたメールボックス') 'リンクされたメールボックスの注記'
    Assert-True (@($st['Out to AAD - Contact Title|title'].Notes) -match 'sourceObjectType EQUAL Contact') '当てはまらない条件を注記に出す'
    Assert-True (@($st['Out to AAD - Group Typed|displayName'].Notes) -match 'sourceObjectType EQUAL Group') 'グループの sourceObjectType の注記'
}

Test-It '計画: 標準の規則と同じ流れは、変換しないが優先順位の位置に残す（その下の規則は、それが値を返さないときだけ）。送信の規則がメタバースの属性をそのまま流すときは、受信の規則の結果を渡す' {
    $p = Join-Path $cxDir 'rules-precedence.ps1'
    # 組み込みの 2.6.92.0 の鍵にある、標準の In from AD - User Common の department と company、Out to AAD - User ExchangeOnline の title
    $common = @(, @(, @('adminDescription', 'User_', 'NOTSTARTSWITH')))
    $identity = @(, @(@('sourceObjectType', 'User', 'EQUAL'), @('cloudMastered', 'True', 'NOTEQUAL')))
    $lab = @(, @(, @('title', 'Lab', 'EQUAL')))
    @(
        New-TCxRuleText -Name 'In from AD - User Common - Cloned - 1' -Precedence 5 -ScopeGroups $common -Flows @(@{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([department])' }, @{ Dest = 'company'; Type = 'Expression'; Expr = 'Trim([company])' })
        New-TCxRuleText -Name 'Department by Title' -Precedence 52 -ScopeGroups $lab -Flows @(@{ Dest = 'department'; Type = 'Constant'; Source = @('Lab Dept') }, @{ Dest = 'company'; Type = 'Constant'; Source = @('Murasame Lab') })
        New-TCxRuleText -Name 'In from AD - Title' -Precedence 53 -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' })
        New-TCxRuleText -Name 'Out to AAD - User ExchangeOnline - Cloned - 1' -Direction 'Outbound' -Precedence 5 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -ScopeGroups $identity -Flows @(@{ Dest = 'title'; Type = 'Direct'; Source = @('title') })
        New-TCxRuleText -Name 'Out to AAD - Title Fallback' -Direction 'Outbound' -Precedence 54 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -Flows @(@{ Dest = 'title'; Type = 'Constant'; Source = @('None') })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x.Expression }
    $cond = 'IIF(IsPresent([adminDescription]), IIF(Left([adminDescription], 5)="User_", "False", "True"), "True")="True"'
    $labc = 'IIF(IsPresent([title]), IIF([title]="Lab", "True", "False"), "False")="True"'
    # 複製（5）の department が、独自の規則（52）より先。複製の流れは今の式（Trim([department])）として重ねる
    Assert-Equal "Coalesce(IIF($cond, Trim([department]), ), IIF($labc, `"Lab Dept`", Trim([department])))" $m['User/Department'] 'department'
    # 今のマッピングがない company は、複製の流れを重ねられない（注記を出す）
    Assert-Equal "IIF($labc, `"Murasame Lab`", )" $m['User/Company'] 'company'
    # 送信の複製（5）が title をそのまま流すので、受信の規則（53）の結果が先、送信の規則（54）は今の式（[title]）の後ろ
    Assert-Equal 'Coalesce(Trim([title]), Coalesce([title], "None"))' $m['User/Title'] 'title'
    $st = @{}; foreach ($i in $plan.Items | Where-Object Kind -eq 'Flow') { $st["$($i.Rule)|$($i.Destination)"] = $i }
    Assert-Equal 'Skipped' $st['In from AD - User Common - Cloned - 1|department'].Status '複製の流れは変換しない'
    Assert-True (@($st['Department by Title|department'].Notes) -match '優先順位が上の標準の規則') '注記'
    Assert-True (@($st['Department by Title|company'].Notes) -match 'マッピングがない') '注記（今のマッピングがない）'
    Assert-True (@($st['Out to AAD - Title Fallback|title'].Notes) -match 'そのまま流して') '注記（送信）'
}

Test-It '計画: 標準の送信の流れがメタバースの同じ属性だけを読む式（IgnoreThisFlow）のときも受信の規則の結果を渡す。ファイルの中の有効な標準の規則も優先順位の位置に置く' {
    $p = Join-Path $cxDir 'rules-precedence2.ps1'
    $identity = @(, @(@('sourceObjectType', 'User', 'EQUAL'), @('cloudMastered', 'True', 'NOTEQUAL')))
    $ignore = @{ Dest = 'title'; Type = 'Expression'; Expr = 'IIF(IsNullOrEmpty([title]),IgnoreThisFlow,[title])' }
    @(
        # 読んだファイルの中の標準の規則（無効）と、その複製（優先順位 20）。title は Connect 2.6.92.0 の countryCode と同じ形の式
        New-TCxRuleText -Name 'Out to AAD - User Sample' -Direction 'Outbound' -Precedence 117 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -ImmutableTag 'Microsoft.OuttoAADUserSample.001' -Disabled -ScopeGroups $identity -Flows @(, $ignore)
        New-TCxRuleText -Name 'Out to AAD - User Sample - Cloned - 1' -Direction 'Outbound' -Precedence 20 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -ScopeGroups $identity -Flows @(, $ignore)
        New-TCxRuleText -Name 'Title by Company' -Precedence 50 -ScopeGroups @(, @(, @('company', 'Lab', 'EQUAL'))) -Flows @(@{ Dest = 'title'; Type = 'Constant'; Source = @('Researcher') })
        # 有効な標準の規則（優先順位 104）より優先順位の低い独自の規則（150）
        New-TCxRuleText -Name 'In from AD - User Common' -Precedence 104 -ImmutableTag 'Microsoft.InfromADUserCommon.004' -ScopeGroups @(, @(, @('adminDescription', 'User_', 'NOTSTARTSWITH'))) -Flows @(@{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([department])' })
        New-TCxRuleText -Name 'Department Late' -Precedence 150 -Flows @(@{ Dest = 'department'; Type = 'Constant'; Source = @('Late') })
        New-TCxRuleText -Name 'Out to AAD - Title Late' -Direction 'Outbound' -Precedence 150 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -Flows @(@{ Dest = 'title'; Type = 'Constant'; Source = @('None') })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x.Expression }
    $cond = 'IIF(IsPresent([adminDescription]), IIF(Left([adminDescription], 5)="User_", "False", "True"), "True")="True"'
    # 送信の複製（20）は title を渡すだけなので、受信の規則（50）が先。送信の規則（150）は、今の式が値を返さないときだけ
    Assert-Equal 'IIF(IIF(IsPresent([company]), IIF([company]="Lab", "True", "False"), "False")="True", "Researcher", Coalesce([title], "None"))' $m['User/Title'] 'title'
    $ti = @($plan.Items | Where-Object { $_.Rule -eq 'Title by Company' -and $_.Kind -eq 'Flow' })[0]
    Assert-True (@($ti.Notes) -match '^Out to AAD - User Sample - Cloned - 1: ') "標準の流れのスコープの注記は規則の名前から: $(@($ti.Notes) -join ' / ')"
    Assert-True (@($ti.Notes) -match 'メタバースの title をそのまま') "そのまま流す属性の名前: $(@($ti.Notes) -join ' / ')"
    # 標準の規則（104）が、独自の規則（150）より先
    Assert-Equal "Coalesce(IIF($cond, Trim([department]), ), `"Late`")" $m['User/Department'] 'department'
    Assert-Equal 0 @($plan.Items | Where-Object { $_.Rule -eq 'In from AD - User Common' -and $_.Kind -eq 'Flow' }).Count '標準の規則の流れごとの項目は出さない'
}

Test-It '計画: 同じ式を Coalesce(X, X) にまとめない。引数の数が違う IsBitSet と Not は変換できない' {
    $p = Join-Path $cxDir 'rules-misc.ps1'
    @(
        New-TCxRuleText -Name 'Department Same' -Precedence 50 -Flows @(@{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([department])' })
        New-TCxRuleText -Name 'Bad Arity' -Precedence 51 -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'IIF(IsBitSet([userAccountControl]), "a", "b")' }, @{ Dest = 'company'; Type = 'Expression'; Expr = 'CStr(Not([title], [company]))' })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x.Expression }
    # X が空の文字列のとき、Coalesce(X, X) は値なし、X は空の文字列なので、まとめない
    Assert-Equal 'Coalesce(Trim([department]), Trim([department]))' $m['User/Department'] 'department'
    $st = @{}; foreach ($i in $plan.Items | Where-Object Kind -eq 'Flow') { $st["$($i.Rule)|$($i.Destination)"] = $i }
    Assert-Equal 'NotConverted' $st['Bad Arity|title'].Status 'IsBitSet'
    Assert-True (@($st['Bad Arity|title'].Notes) -match '引数が 1 個の IsBitSet') "注記: $(@($st['Bad Arity|title'].Notes) -join ' / ')"
    Assert-Equal 'NotConverted' $st['Bad Arity|company'].Status 'Not'
}

Test-It '計画: 標準の規則の複製で消した属性の流れは、元の規則がファイルにあれば警告に出す' {
    $p = Join-Path $cxDir 'rules-clone-removed.ps1'
    $scope = @(, @(, @('adminDescription', 'User_', 'NOTSTARTSWITH')))
    $flows = @(@{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([department])' }, @{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' })
    @(
        New-TCxRuleText -Name 'In from AD - User Sample' -Precedence 104 -ImmutableTag 'Microsoft.InfromADUserSample.001' -Disabled -ScopeGroups $scope -Flows $flows
        New-TCxRuleText -Name 'In from AD - User Sample - Cloned - 2026/12/20 21:30:04' -Precedence 50 -ScopeGroups $scope -Flows @(, $flows[1])
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) } $p, $cxBase
    $w = @($plan.Items | Where-Object { $_.Kind -eq 'Flow' -and $_.Destination -eq 'department' })
    Assert-Equal 1 $w.Count '消した流れ'
    Assert-Equal 'NotConverted' $w[0].Status '警告'
    Assert-True (@($w[0].Notes) -match 'In from AD - User Sample') '元の規則の名前'
}

Test-It '計画: 標準の規則の複製（Synchronization Rules Editor で編集したとき）は、標準の規則と同じ流れと紐付けの条件を変換しない（読んだ標準の規則と、組み込みの 2.6.92.0 の鍵）' {
    $p = Join-Path $cxDir 'rules-clone.ps1'
    $scope = @(, @(, @('adminDescription', 'User_', 'NOTSTARTSWITH')))
    $join = @(, @(, @('objectGUID', 'sourceAnchorBinary', 'False')))
    $flows = @(
        @{ Dest = 'department'; Type = 'Expression'; Expr = 'Trim([department])' }
        @{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' }
    )
    $changed = @(
        @{ Dest = 'department'; Type = 'Expression'; Expr = 'UCase(Trim([department]))' }
        @{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' }
    )
    # 組み込みの鍵: Connect 2.6.92.0 の Out to AAD - User Join と同じスコープと、pwdLastSet から lastPasswordChangeTimestamp への Direct の流れ
    $outScope = @(, @(@('sourceObjectType', 'User', 'EQUAL'), @('cloudMastered', 'True', 'NOTEQUAL'), @('cloudFiltered', 'True', 'NOTEQUAL'), @('sourceAnchor', '', 'ISNOTNULL'), @('accountEnabled', '', 'ISNOTNULL')))
    @(
        New-TCxRuleText -Name 'In from AD - User Sample' -Precedence 104 -ImmutableTag 'Microsoft.InfromADUserSample.001' -Disabled -ScopeGroups $scope -JoinGroups $join -Flows $flows
        New-TCxRuleText -Name 'In from AD - User Sample - Cloned - 1' -Precedence 50 -ScopeGroups $scope -JoinGroups $join -Flows $changed
        New-TCxRuleText -Name 'Out to AAD - User Join - Cloned - 1' -Direction 'Outbound' -Precedence 51 -Source 'person' -Target 'user' -Connector "'$script:TCxEntraId'" -LinkType 'Provision' -ScopeGroups $outScope -Flows @(@{ Dest = 'lastPasswordChangeTimestamp'; Type = 'Direct'; Source = @('pwdLastSet') })
    ) -join "`n" | Set-Content -LiteralPath $p -Encoding utf8
    $plan = InModule { param($p, $base, $entra) Get-CssConnectConversionPlan -Rules (Read-CssConnectRuleFile -Path $p).Rules -SchemaJson ([System.IO.File]::ReadAllText($base)) -EntraConnectorId $entra } $p, $cxBase, $script:TCxEntraId
    $st = @{}; foreach ($i in $plan.Items) { $st["$($i.Rule)|$($i.Destination)|$($i.Kind)"] = $i }
    Assert-Equal 'Skipped' $st['In from AD - User Sample - Cloned - 1|title|Flow'].Status '標準の規則と同じ流れ'
    Assert-True (@($st['In from AD - User Sample - Cloned - 1|title|Flow'].Notes) -match '標準の規則と同じ|same as in a Connect standard rule') '理由'
    Assert-True ($st['In from AD - User Sample - Cloned - 1|department|Flow'].Status -in 'Converted', 'Approximate') '編集した流れは変換する'
    Assert-Equal 'Skipped' $st['In from AD - User Sample - Cloned - 1||Join'].Status '標準の規則と同じ紐付けの条件'
    Assert-Equal 'Skipped' $st['Out to AAD - User Join - Cloned - 1|lastPasswordChangeTimestamp|Flow'].Status '組み込みの鍵（Connect 2.6.92.0）'
    $m = @{}; foreach ($x in $plan.Mappings) { $m["$($x.Kind)/$($x.Target)"] = $x.Expression }
    Assert-True ($m['User/Department'] -like '*ToUpper(Trim([[]department]))*') "Department: $($m['User/Department'])"
    Assert-True (-not $m.ContainsKey('User/Title')) '標準と同じ流れだけの属性は変えない'
    Assert-True (-not $m.ContainsKey('User/LastPasswordChangeTimestamp')) 'pwdLastSet をそのまま送る式にしない'
    # 鍵は表示の言語で変わらない
    $k1 = InModule { param($p) $r = (Read-CssConnectRuleFile -Path $p).Rules[2]; $c = [cultureinfo]::CurrentCulture; try { [cultureinfo]::CurrentCulture = 'tr-TR'; $a = Get-CssCxStandardKey $r $r.Flows[0]; [cultureinfo]::CurrentCulture = 'ja-JP'; $b = Get-CssCxStandardKey $r $r.Flows[0] } finally { [cultureinfo]::CurrentCulture = $c }; "$a|$b" } $p
    $pair = $k1 -split '\|'
    Assert-Equal $pair[0] $pair[1] '表示の言語'
    # 並べ方が言語で変わる文字（de-DE では ä が z より前、sv-SE では後ろ）。条件の順を変えた規則の鍵が、言語を変えても同じ
    $p2 = Join-Path $cxDir 'rules-culture.ps1'
    $sa = @(@('extensionAttribute1', 'zeta', 'EQUAL'), @('extensionAttribute1', 'äpfel', 'EQUAL'))
    @(
        New-TCxRuleText -Name 'Culture A' -Precedence 70 -ScopeGroups @(, $sa) -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' })
        New-TCxRuleText -Name 'Culture B' -Precedence 71 -ScopeGroups @(, @($sa[1], $sa[0])) -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'Trim([title])' })
    ) -join "`n" | Set-Content -LiteralPath $p2 -Encoding utf8
    $k2 = InModule { param($p) $rs = (Read-CssConnectRuleFile -Path $p).Rules; $c = [cultureinfo]::CurrentCulture; try { [cultureinfo]::CurrentCulture = 'de-DE'; $a = Get-CssCxStandardKey $rs[0] $rs[0].Flows[0]; [cultureinfo]::CurrentCulture = 'sv-SE'; $b = Get-CssCxStandardKey $rs[1] $rs[1].Flows[0] } finally { [cultureinfo]::CurrentCulture = $c }; "$a|$b" } $p2
    $pair = $k2 -split '\|'
    Assert-Equal $pair[0] $pair[1] '条件の順と表示の言語'
}

Test-It 'ConvertFrom-CssConnectSyncRule: スキーマに入れて書き出す（Graph は parseExpression だけ。users と inetOrgPersons に同じ式）' {
    Use-TCxGraph {
        $out = Join-Path $cxDir 'out\schema-connect.json'
        $ws = Join-Path $cxDir 'ws'
        $json = Join-Path $cxDir 'applied-policy.json'
        '{}' | Set-Content -LiteralPath $json -Encoding utf8
        $r = ConvertFrom-CssConnectSyncRule -Path $cxMain, $json -SchemaPath $cxBase -OutputPath $out -WorkspacePath $ws -EntraConnectorId $script:TCxEntraId -WarningVariable wv -WarningAction SilentlyContinue 6>$null
        Assert-Equal $out $r.SchemaPath
        Assert-True (Test-Path -LiteralPath $r.ReportPath) '結果の JSON'
        Assert-True (@($global:TCxCalls | Where-Object { $_ -ne 'POST parseExpression' }).Count -eq 0) "Graph の呼び出し: $($global:TCxCalls -join ',')"
        Assert-True ((@($wv) -join "`n") -like '*applied-policy.json*Export*') 'JSON は読まずに警告する'
        Assert-True ((@($wv) -join "`n") -like '*変換できません*Right*') '変換できないものを警告する'
        $model = InModule { param($p) Read-CssSchemaModel -Path $p -Kind User } $out
        $d = $model.Effective['Department']
        Assert-True (-not $d.Merged) 'users と inetOrgPersons が同じ式'
        Assert-True ($d.Expression.StartsWith('Coalesce(IIF(IIF(IsPresent([company])')) "Department: $($d.Expression)"
        Assert-True ($d.Attributes -contains 'extensionAttribute1' -and $d.Attributes -contains 'company') '式の属性（木から読む）'
        $node = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($out))
        Assert-True (-not $node.ToJsonString().Contains('__CSS_NO_VALUE__')) '値なしの目印を残さない'
        $g = InModule { param($p) Read-CssSchemaModel -Path $p -Kind Group } $out
        Assert-Equal 'Coalesce(IIF(IsNullOrEmpty([description]), "(none)", Trim([description])), Trim([description]))' $g.Effective['Description'].Expression 'グループ'
        $rep = Get-Content -LiteralPath $r.ReportPath -Raw | ConvertFrom-Json
        Assert-True (@($rep.Items | Where-Object Status -eq 'NotConverted').Count -ge 5) '結果に変換できないもの'
        Assert-Equal $cxBase $rep.BaseSchemaPath
    }
}

Test-It 'ConvertFrom-CssConnectSyncRule: -WhatIf では書き出さない。サインインしていなければスキーマは作らず、結果だけを書き出す' {
    $out = Join-Path $cxDir 'out-whatif\schema.json'
    Use-TCxGraph {
        $r = ConvertFrom-CssConnectSyncRule -Path (Join-Path $cxDir 'rules-m*.ps1') -SchemaPath $cxBase -OutputPath $out -WhatIf -WarningVariable wv -WarningAction SilentlyContinue 6>$null
        Assert-True (-not (Test-Path -LiteralPath (Split-Path $out -Parent))) '-WhatIf'
        Assert-True (@($r.Items | Where-Object Rule -eq 'In from AD - User Department').Count -ge 1) 'ワイルドカードのパスも読む'
        Assert-True ((@($wv) -join "`n") -like '*変換できません*Out to AD - User Writeback*') '書き戻しの規則を警告に出す'
        Assert-Equal $null $r.SchemaPath
    }
    $out2 = Join-Path $cxDir 'out-nosignin\schema.json'
    $saved = InModule { $c = $script:CssConnection; $script:CssConnection = $null; $c }
    try {
        $r = ConvertFrom-CssConnectSyncRule -Path $cxMain -SchemaPath $cxBase -OutputPath $out2 -WarningVariable wv -WarningAction SilentlyContinue 6>$null
        Assert-Equal $null $r.SchemaPath
        Assert-True (-not (Test-Path -LiteralPath $out2)) 'スキーマを作らない'
        Assert-True (Test-Path -LiteralPath $r.ReportPath) '結果は書き出す'
        Assert-True ((@($wv) -join "`n") -like '*Connect-CssGraph*') 'サインインを求める'
        Assert-Throws { ConvertFrom-CssConnectSyncRule -Path $cxMain -OutputPath $out2 -WorkspacePath (Join-Path $cxDir 'ws-none') 6>$null 3>$null } '*-SchemaPath*'
    }
    finally { InModule { param($c) $script:CssConnection = $c } $saved }
}

Test-It 'ConvertTo-CssConnectSourceJson: IIF の空の引数は、目印で解析してから引数ごと除く' {
    Use-TCxGraph {
        $j = InModule { ConvertTo-CssConnectSourceJson 'IIF(IsPresent([mail]), Trim([mail]), )' }
        $n = [System.Text.Json.Nodes.JsonNode]::Parse($j)
        Assert-Equal 'IIF(IsPresent([mail]), Trim([mail]), )' "$($n['expression'])"
        Assert-Equal 2 $n['parameters'].AsArray().Count '目印の引数を除く'
        Assert-True (-not $j.Contains('__CSS_NO_VALUE__')) '目印を残さない'
        $j = InModule { ConvertTo-CssConnectSourceJson 'Coalesce(IIF([a]="1", Trim([a]), ), [b])' }
        $n = [System.Text.Json.Nodes.JsonNode]::Parse($j)
        Assert-Equal 'Coalesce(IIF([a]="1", Trim([a]), ), [b])' "$($n['expression'])" 'ほかの関数の中の IIF'
        Assert-Equal 2 $n['parameters'][0]['value']['parameters'].AsArray().Count '目印の属性の引数を除く'
        Assert-True (-not $j.Contains('__CSS_NO_VALUE__')) '目印の属性を残さない'
        $c = InModule { ConvertTo-CssConnectSourceJson '"a \"b\""' } | ConvertFrom-Json
        Assert-Equal 'Constant|a "b"' "$($c.type)|$($c.name)" '文字列の定数はローカルで作る'
    }
}

Test-It 'parseExpression が受け付けない式は、その属性の流れを変換できないとし、ほかの変換はスキーマに入れる' {
    Use-TCxGraph {
        $global:TCxReject = 'ToUpper'
        try {
            $out = Join-Path $cxDir 'out-reject\schema.json'
            $r = ConvertFrom-CssConnectSyncRule -Path $cxMain -SchemaPath $cxBase -OutputPath $out -EntraConnectorId $script:TCxEntraId -WarningVariable wv -WarningAction SilentlyContinue 6>$null
            $dep = @($r.Items | Where-Object { $_.Kind -eq 'Flow' -and $_.Target -eq 'Department' })
            Assert-True ($dep.Count -ge 1 -and @($dep | Where-Object Status -ne 'NotConverted').Count -eq 0) "Department: $(@($dep.Status) -join ',')"
            Assert-True ((@($dep[0].Notes) -join ' ') -like '*parseExpression*test rejection*') "理由: $(@($dep[0].Notes) -join ' / ')"
            Assert-True ((@($wv) -join "`n") -like '*変換できません*Department*parseExpression*') '警告に出す'
            Assert-True (@($r.Mappings | Where-Object Target -eq 'Department').Count -eq 0) 'マッピングから除く'
            $model = InModule { param($p) Read-CssSchemaModel -Path $p -Kind User } $out
            Assert-Equal 'Trim([department])' $model.Effective['Department'].Expression 'Department は今の式のまま'
            $g = InModule { param($p) Read-CssSchemaModel -Path $p -Kind Group } $out
            Assert-True ($g.Effective['Description'].Expression.StartsWith('Coalesce(')) 'ほかの変換は入れる'
        }
        finally { $global:TCxReject = $null }
    }
}

Test-It '表示の言語: 変換できない理由は英語でも出す' {
    try {
        Set-CssLanguage en *>$null
        $msg = InModule {
            $ad = [System.Collections.Generic.Dictionary[string, object]]::new()
            $ad['title'] = [pscustomobject]@{ Name = 'title'; Multivalued = $false }
            try { $null = ConvertTo-CssCxValue (ConvertFrom-CssConnectExpression 'Right([title], 3)') (New-CssCxContext -Mode In -AdAttributes $ad) } catch [CssConnectNotConverted] { $_.Exception.Message }
        }
        Assert-Equal 'Cloud Sync expressions have no Right (characters from the end)' $msg
    }
    finally { Set-CssLanguage ja *>$null }
}

Test-It 'Web UI: Connect の規則を読み込む（確かめるだけでは書かない。読み込むと式エディターに出る。Graph には書き込まない）' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-web-connect'
    $script:WebShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    $text = @(
        New-TCxRuleText -Name 'In from AD - User Pilot' -Flows @(@{ Dest = 'extensionAttribute15'; Type = 'Constant'; Source = @('Pilot') })
        New-TCxRuleText -Name 'In from AD - User DoNotSync' -ScopeGroups @(, @(, @('department', 'Temp', 'EQUAL'))) -Flows @(@{ Dest = 'cloudFiltered'; Type = 'Constant'; Source = @('True') })
        New-TCxRuleText -Name 'In from AD - User Title' -Flows @(@{ Dest = 'title'; Type = 'Expression'; Expr = 'Right([title], 2)' })
    ) -join "`n"
    $files = @(@{ name = 'rules.ps1'; text = $text }, @{ name = 'notes.txt'; text = 'x' })
    $r = Invoke-TApi POST connect-import @{ files = $files }
    Assert-True ($r.Status -eq 400 -and $r.Body.error -like '*ステージング*') 'ステージング前は読み込めない'
    $null = Invoke-TApi POST control @{ action = 'start' }
    $r = Invoke-TApi POST connect-import @{ files = $files; apply = $false }
    Assert-Equal 200 $r.Status "$($r.Body.error)"
    Assert-Equal 'rules.ps1|3|False' "$(@($r.Body.files) -join ',')|$($r.Body.rules)|$($r.Body.applied)"
    Assert-True ((@($r.Body.notes) -join ' ') -like '*notes.txt*') '.ps1 でないファイルは読まない'
    Assert-Equal 1 $r.Body.counts.NotConverted 'Right'
    Assert-True (@($r.Body.import.changes).Target -contains 'ExtensionAttribute15') "変更点: $(@($r.Body.import.changes).Target -join ',')"
    Assert-Equal 0 @((Invoke-TApi GET mappings).Body.changes).Count '確かめるだけでは書かない'
    $r = Invoke-TApi POST connect-import @{ files = $files; apply = $true }
    Assert-Equal '200|True' "$($r.Status)|$($r.Body.applied)"
    $m = (Invoke-TApi GET mappings).Body
    Assert-Equal '"Pilot"' (($m.rows | Where-Object target -eq 'ExtensionAttribute15').expression)
    $st = Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json
    $model = InModule { param($p) Read-CssSchemaModel -Path $p -Kind User } $st.ProposedSchemaPath
    $cl = @($model.ObjectMappings['user'].ScopeGroups[0].clauses)[-1]
    Assert-Equal 'department|NOT EQUALS|Temp' "$($cl.sourceOperandName)|$($cl.operatorName)|$(@($cl.targetOperand.values) -join ',')" 'スコープフィルター'
    Assert-Equal 'POST pause' (Get-TCalls) 'Graph には書き込まない'
}
