# Entra の現在値（Graph、読み取りだけ）

# Cloud Sync のターゲット属性名 → Graph の user のプロパティ。ここにない属性は Entra の値を比べない
$script:CssEntraPropertyMap = [ordered]@{
    AccountEnabled              = 'accountEnabled'
    Alias                       = 'mailNickname'
    City                        = 'city'
    Company                     = 'companyName'
    Country                     = 'country'
    Department                  = 'department'
    DisplayName                 = 'displayName'
    DnsDomainName               = 'onPremisesDomainName'
    EmployeeId                  = 'employeeId'
    EmployeeType                = 'employeeType'
    FacsimileTelephoneNumber    = 'faxNumber'
    GivenName                   = 'givenName'
    Mail                        = 'mail'
    Mobile                      = 'mobilePhone'
    OnPremisesDistinguishedName = 'onPremisesDistinguishedName'
    OnPremiseSecurityIdentifier = 'onPremisesSecurityIdentifier'
    OnPremisesSamAccountName    = 'onPremisesSamAccountName'
    OnPremisesUserPrincipalName = 'onPremisesUserPrincipalName'
    PhysicalDeliveryOfficeName  = 'officeLocation'
    PostalCode                  = 'postalCode'
    PreferredDataLocation       = 'preferredDataLocation'
    PreferredLanguage           = 'preferredLanguage'
    ProxyAddresses              = 'proxyAddresses'
    SourceAnchor                = 'onPremisesImmutableId'
    State                       = 'state'
    StreetAddress               = 'streetAddress'
    Surname                     = 'surname'
    TelephoneNumber             = 'businessPhones'
    Title                       = 'jobTitle'
    UsageLocation               = 'usageLocation'
    UserPrincipalName           = 'userPrincipalName'
}
foreach ($i in 1..15) { $script:CssEntraPropertyMap["ExtensionAttribute$i"] = "onPremisesExtensionAttributes.extensionAttribute$i" }

function Get-CssEntraSelect {
    $props = @('id', 'onPremisesSyncEnabled', 'onPremisesLastSyncDateTime') + @($script:CssEntraPropertyMap.Values | ForEach-Object { ($_ -split '\.')[0] })
    ($props | Sort-Object -Unique) -join ','
}

function Get-CssEntraValue {
    <# Entra のユーザーから、ターゲット属性に当たる値を返す。比べられない属性は Mapped=false #>
    param($User, [string]$Target)
    if (-not $script:CssEntraPropertyMap.Contains($Target)) { return [pscustomobject]@{ Mapped = $false; Values = $null } }
    $v = $User
    foreach ($part in ($script:CssEntraPropertyMap[$Target] -split '\.')) {
        if ($null -eq $v) { break }
        $p = $v.PSObject.Properties[$part]
        $v = if ($p) { $p.Value } else { $null }
    }
    $vals = @(@($v) | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { if ($_ -is [bool]) { if ($_) { 'True' } else { 'False' } } else { "$_" } })
    if ($Target -eq 'TelephoneNumber' -and $vals.Count) { $vals = @($vals[0]) }
    [pscustomobject]@{ Mapped = $true; Values = $vals }
}

function Get-CssEntraUserIndex {
    <#
    .SYNOPSIS
        ソースアンカー（onPremisesImmutableId）で Entra のユーザーを引ける表を作る。
        Mode=Filter: アンカーごとに $filter で 1 回ずつ問い合わせる（少ないとき）
        Mode=All: ユーザーを全部ページングで読む（多いとき）
        UPN の表（ソフトマッチの手がかり）も作る
    #>
    param([string[]]$Anchors, [string[]]$UserPrincipalNames, [ValidateSet('Auto', 'Filter', 'All')][string]$Mode = 'Auto')
    $select = Get-CssEntraSelect
    $byAnchor = @{}
    $byUpn = @{}
    $anchorList = @($Anchors | Where-Object { $_ } | Sort-Object -Unique)
    $upnList = @($UserPrincipalNames | Where-Object { $_ } | Sort-Object -Unique)
    if ($Mode -eq 'Auto') { $Mode = if (($anchorList.Count + $upnList.Count) -le 200) { 'Filter' } else { 'All' } }
    $add = {
        param($u)
        if ($u.onPremisesImmutableId) { $byAnchor[$u.onPremisesImmutableId] = $u }
        if ($u.userPrincipalName) { $byUpn[$u.userPrincipalName.ToLowerInvariant()] = $u }
    }
    if ($Mode -eq 'All') {
        foreach ($u in (Invoke-CssGraphPagedGet -Path "/v1.0/users?`$select=$select&`$top=999" -What (Get-CssText 'Entra のユーザーの取得' 'Getting Entra users'))) { & $add $u }
    }
    else {
        foreach ($a in $anchorList) {
            $q = [uri]::EscapeDataString("onPremisesImmutableId eq '$($a -replace "'", "''")'")
            foreach ($u in (Invoke-CssGraphPagedGet -Path "/v1.0/users?`$filter=$q&`$select=$select" -What (Get-CssText 'Entra のユーザーの取得' 'Getting Entra users'))) { & $add $u }
        }
        foreach ($n in $upnList) {
            if ($byUpn.ContainsKey($n.ToLowerInvariant())) { continue }
            $q = [uri]::EscapeDataString("userPrincipalName eq '$($n -replace "'", "''")'")
            foreach ($u in (Invoke-CssGraphPagedGet -Path "/v1.0/users?`$filter=$q&`$select=$select" -What (Get-CssText 'Entra のユーザーの取得' 'Getting Entra users'))) { & $add $u }
        }
    }
    [pscustomobject]@{ ByAnchor = $byAnchor; ByUpn = $byUpn; Mode = $Mode }
}

function Test-CssValueEqual {
    <# 値（文字列の配列）を比べる。空と値なしは同じ。真偽値は大文字小文字を区別しない。複数値は順序を問わない #>
    param([string[]]$A, [string[]]$B)
    $a = @($A | Where-Object { $null -ne $_ -and $_ -ne '' })
    $b = @($B | Where-Object { $null -ne $_ -and $_ -ne '' })
    if ($a.Count -ne $b.Count) { return $false }
    if ($a.Count -eq 0) { return $true }
    if ($a.Count -eq 1) {
        if ($a[0] -in 'True', 'False' -or $b[0] -in 'True', 'False') { return $a[0] -ieq $b[0] }
        return $a[0] -ceq $b[0]
    }
    $sa = [string[]]($a | Sort-Object -CaseSensitive)
    $sb = [string[]]($b | Sort-Object -CaseSensitive)
    for ($i = 0; $i -lt $sa.Count; $i++) { if ($sa[$i] -cne $sb[$i]) { return $false } }
    $true
}
