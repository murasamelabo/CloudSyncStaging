# テスト用の合成データ（スキーマ、AD のスナップショット、parseExpression の代わり、Graph の代わり）
# 実際のテナントのデータは使わない。

#region スキーマ
function global:New-TAttr([string]$Name) { [ordered]@{ expression = "[$Name]"; name = $Name; type = 'Attribute'; parameters = @() } }
function global:New-TConst([string]$Value) {
    $expr = if ($Value -match '^%[A-Za-z]+%$') { $Value } else { '"' + $Value + '"' }
    [ordered]@{ expression = $expr; name = $Value; type = 'Constant'; parameters = @() }
}
function global:New-TFunc([string]$Name, [object[]]$Arguments) {
    $i = 0
    [ordered]@{
        expression = "$Name(" + (($Arguments | ForEach-Object { $_.expression }) -join ', ') + ')'
        name       = $Name
        type       = 'Function'
        parameters = @($Arguments | ForEach-Object { $i++; [ordered]@{ key = "p$i"; value = $_ } })
    }
}
function global:New-TMapping([string]$Target, $Source, [int]$Priority = 0) {
    [ordered]@{
        defaultValue = $null; exportMissingReferences = $false; flowBehavior = 'FlowWhenChanged'; flowType = 'Always'
        matchingPriority = $Priority; source = $Source; targetAttributeName = $Target
    }
}
function global:New-TClause([string]$Attr, [string]$Op, [string[]]$Values = @()) {
    [ordered]@{ sourceOperandName = $Attr; operatorName = $Op; targetOperand = [ordered]@{ values = @($Values) } }
}

function global:Get-TUserMappings {
    @(
        New-TMapping 'AccountEnabled' (New-TFunc 'IIF' @((New-TFunc 'IsPresent' @(New-TAttr 'accountDisabled')), (New-TConst 'False'), (New-TConst 'True')))
        New-TMapping 'DisplayName' (New-TFunc 'IIF' @((New-TFunc 'IsPresent' @(New-TAttr 'displayName')), (New-TAttr 'displayName'), (New-TAttr 'cn')))
        New-TMapping 'Department' (New-TFunc 'Trim' @(New-TAttr 'department'))
        New-TMapping 'Title' (New-TAttr 'title')
        New-TMapping 'DnsDomainName' (New-TConst '%DomainFQDN%')
        New-TMapping 'UserPrincipalName' (New-TAttr 'userPrincipalName')
        New-TMapping 'SourceAnchor' (New-TFunc 'IIF' @((New-TFunc 'IsPresent' @(New-TAttr 'mS-DS-ConsistencyGuid')), (New-TAttr 'mS-DS-ConsistencyGuid'), (New-TAttr 'objectGUID')))
        New-TMapping 'ExtensionAttribute15' (New-TAttr 'extensionAttribute15')
        New-TMapping 'Alias' (New-TAttr 'mailNickname')
        New-TMapping 'ProxyAddresses' (New-TAttr 'proxyAddresses')
        New-TMapping 'OnPremisesObjectIdentifier' (New-TAttr 'objectGUID') 1
    )
}

function global:Get-TUserClauses {
    @(
        New-TClause 'isCriticalSystemObject' 'IS FALSE'
        New-TClause 'adminDescription' 'NOT REGEX MATCH' '^User_'
        New-TClause 'sAMAccountName' 'IS NOT NULL'
        New-TClause 'sAMAccountName' 'NOT REGEX MATCH' '^MSOL_'
        New-TClause 'msExchRecipientTypeDetails' '!&' '566259712'
    )
}

function global:New-TObjectMapping([string]$Name, [string]$Source, [string]$Target, [object[]]$Mappings, [object[]]$Clauses) {
    [ordered]@{
        attributeMappings = @($Mappings); enabled = $true; flowTypes = 'Add, Update, Delete'; metadata = @(); name = $Name
        scope = [ordered]@{ inputFilterGroups = @([ordered]@{ name = 'DefaultUserExclusions'; clauses = @($Clauses) }) }
        sourceObjectName = $Source; targetObjectName = $Target
    }
}

function global:New-TSchema {
    param(
        [string[]]$Containers = @('OU=Pilot,DC=contoso,DC=example'),
        [object[]]$UserMappings = (Get-TUserMappings),
        [object[]]$InetOrgMappings = (Get-TUserMappings),
        [object[]]$Clauses = (Get-TUserClauses)
    )
    [ordered]@{
        '@odata.context'     = 'https://graph.microsoft.com/v1.0/$metadata#servicePrincipals(''x'')/synchronization/jobs(''y'')/schema/$entity'
        directories          = @(
            [ordered]@{ id = 'a'; name = 'Active Directory'; version = 'Date:2026-12-18T00:00:00Z'; objects = @(
                    [ordered]@{ name = 'contact'; attributes = @([ordered]@{ name = 'mail'; type = 'String'; multivalued = $false }) }
                    [ordered]@{ name = 'user'; attributes = @([ordered]@{ name = 'proxyAddresses'; type = 'String'; multivalued = $true }, [ordered]@{ name = 'department'; type = 'String'; multivalued = $false }) }
                    [ordered]@{ name = 'inetOrgPerson'; attributes = @([ordered]@{ name = 'department'; type = 'String'; multivalued = $false }, [ordered]@{ name = 'title'; type = 'String'; multivalued = $false }) }
                ) }
            [ordered]@{ id = 'b'; name = 'Azure Active Directory'; version = 'Date:2026-12-18T00:00:00Z'; objects = @(
                    [ordered]@{ name = 'User'; attributes = @([ordered]@{ name = 'Department'; type = 'String'; multivalued = $false }) }
                ) }
        )
        id                   = 'AD2AADProvisioning'
        version              = 'Date_2026-12-18 00:00:00Z_0'
        synchronizationRules = @([ordered]@{
                containerFilter     = [ordered]@{ includedContainers = @($Containers) }
                groupFilter         = [ordered]@{ includedGroups = @() }
                id                  = 'AD2AADProvisioning'
                name                = 'AD2AADProvisioning'
                objectMappings      = @(
                    New-TObjectMapping 'Provision Active Directory contacts' 'contact' 'Contact' @(New-TMapping 'DisplayName' (New-TAttr 'displayName')) @()
                    New-TObjectMapping 'Provision Active Directory inetOrgPersons' 'inetOrgPerson' 'User' $InetOrgMappings $Clauses
                    New-TObjectMapping 'Provision Active Directory users' 'user' 'User' $UserMappings $Clauses
                )
                sourceDirectoryName = 'Active Directory'
                targetDirectoryName = 'Azure Active Directory'
            })
    } | ConvertTo-Json -Depth 40
}

function global:Set-TMapping([object[]]$Mappings, [string]$Target, $Source) {
    @($Mappings | ForEach-Object { if ($_.targetAttributeName -eq $Target) { $m = [ordered]@{}; foreach ($k in $_.Keys) { $m[$k] = $_[$k] }; $m.source = $Source; $m } else { $_ } })
}
#endregion

#region AD
function global:New-TGuid([int]$N) { [Convert]::ToBase64String([guid]::new("00000000-0000-0000-0000-{0:D12}" -f $N).ToByteArray()) }

function global:New-TAdUser([int]$N, [string]$Sam, [string]$Ou = 'OU=Pilot,DC=contoso,DC=example', [hashtable]$Extra = @{}, [string]$Type = 'user') {
    $dn = "CN=$Sam,$Ou"
    $a = [ordered]@{
        distinguishedName = $dn; cn = $Sam; sAMAccountName = $Sam; userPrincipalName = "$Sam@contoso.example"
        objectGUID = (New-TGuid $N); objectSid = "S-1-5-21-1-2-3-$(1000 + $N)"
        objectClass = @('top', 'person', 'organizationalPerson', 'user') + $(if ($Type -eq 'inetOrgPerson') { @('inetOrgPerson') } else { @() })
        userAccountControl = '512'
    }
    foreach ($k in $Extra.Keys) { $a[$k] = $Extra[$k] }
    [ordered]@{ distinguishedName = $dn; objectType = $Type; attributes = $a }
}

function global:New-TSnapshot([string]$Path, [string[]]$Attributes) {
    $objects = @(
        New-TAdUser 1 'u1' -Extra @{ displayName = 'User One'; department = ' Sales '; title = 'Mgr'; proxyAddresses = @('SMTP:u1@contoso.example') }
        New-TAdUser 2 'u2' -Extra @{ displayName = 'User Two'; adminDescription = 'User_sync'; department = 'Ops' }
        New-TAdUser 3 'u3' -Ou 'OU=Other,DC=contoso,DC=example' -Extra @{ displayName = 'User Three'; department = 'Dev' }
        New-TAdUser 4 'u4' -Type 'inetOrgPerson' -Extra @{ displayName = 'User Four'; department = 'HR'; title = 'Lead' }
        New-TAdUser 5 'u5' -Extra @{ displayName = 'User Five' }
        New-TAdUser 6 'svc-backup' -Ou 'OU=Svc,OU=Pilot,DC=contoso,DC=example' -Extra @{ department = 'IT' }
        New-TAdUser 7 'MSOL_abc' -Extra @{ department = 'IT' }
        New-TAdUser 8 'u8' -Ou 'OU=Elsewhere,DC=contoso,DC=example' -Extra @{ department = 'X' }
    )
    $snap = [ordered]@{
        format = 'CloudSyncStaging.AdSnapshot/1'; exportedAt = '2026-12-18T00:00:00.0000000Z'
        domain = [ordered]@{ distinguishedName = 'DC=contoso,DC=example'; fqdn = 'contoso.example'; netBiosName = 'CONTOSO' }
        server = 'dc01.contoso.example'; searchBase = @('DC=contoso,DC=example'); attributes = @($Attributes); objects = $objects
    }
    $snap | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
}
#endregion

#region parseExpression の代わり（小さな式の解釈器）
$global:CssTestParseCalls = 0
$script:TFakeParse = {
    param([string]$Expression, [object[]]$Properties)
    $global:CssTestParseCalls++
    $props = @{}
    foreach ($p in $Properties) { $props[$p.key] = @($p.value) }
    $s = $Expression
    function Read-TExpr {
        while ($script:pos -lt $script:src.Length -and [char]::IsWhiteSpace($script:src[$script:pos])) { $script:pos++ }
        $c = $script:src[$script:pos]
        if ($c -eq '[') {
            $end = $script:src.IndexOf(']', $script:pos)
            $name = $script:src.Substring($script:pos + 1, $end - $script:pos - 1)
            $script:pos = $end + 1
            if ($script:props.ContainsKey($name)) { return , @($script:props[$name]) } else { return , @() }
        }
        if ($c -eq '"') {
            $end = $script:src.IndexOf('"', $script:pos + 1)
            $v = $script:src.Substring($script:pos + 1, $end - $script:pos - 1)
            $script:pos = $end + 1
            return , @($v)
        }
        $start = $script:pos
        while ($script:pos -lt $script:src.Length -and $script:src[$script:pos] -match '[A-Za-z]') { $script:pos++ }
        $fn = $script:src.Substring($start, $script:pos - $start)
        if ($script:src[$script:pos] -ne '(') { throw "解釈できない式: $($script:src)" }
        $script:pos++
        $args2 = [System.Collections.Generic.List[object]]::new()
        while ($true) {
            while ([char]::IsWhiteSpace($script:src[$script:pos])) { $script:pos++ }
            if ($script:src[$script:pos] -eq ')') { $script:pos++; break }
            $args2.Add((Read-TExpr))
            while ([char]::IsWhiteSpace($script:src[$script:pos])) { $script:pos++ }
            if ($script:src[$script:pos] -eq ',') { $script:pos++ }
        }
        switch ($fn) {
            'IIF' { if (@($args2[0])[0] -ieq 'True') { return , @($args2[1]) } else { return , @($args2[2]) } }
            'IsPresent' { return , @($(if (@($args2[0]).Count) { 'True' } else { 'False' })) }
            'Trim' { return , @(@($args2[0]) | ForEach-Object { $_.Trim() }) }
            'Upper' { return , @(@($args2[0]) | ForEach-Object { $_.ToUpperInvariant() }) }
            'Not' { return , @($(if (@($args2[0])[0] -ieq 'True') { 'False' } else { 'True' })) }
            'Coalesce' { foreach ($a in $args2) { if (@($a).Count) { return , @($a) } }; return , @() }
            'Join' {
                $sep = @($args2[0])[0]
                $vals = @($args2 | Select-Object -Skip 1 | ForEach-Object { @($_) } | Where-Object { $_ -ne '' })
                return , @($vals -join $sep)
            }
            'Error' { throw "Error: $(@($args2[0])[0])" }
            default { throw "知らない関数: $fn" }
        }
    }
    $script:src = $s
    $script:pos = 0
    $script:props = $props
    try {
        $v = Read-TExpr
        [pscustomobject]@{ Ok = $true; Values = @($v | Where-Object { $null -ne $_ }); Error = $null }
    }
    catch { [pscustomobject]@{ Ok = $false; Values = @(); Error = $_.Exception.Message } }
}
#endregion
