# AD の読み取り（LDAP、読み取りだけ）
#
# Windows PowerShell 5.1 でも動く書き方にしている（tools/Export-CssAdSnapshot.ps1 が、
# モジュールを入れていないドメインのマシンでこのファイルだけを読み込んで使う）。
# ?? や三項演算子、ConvertFrom-Json -AsHashtable などは使わない。
#
# 値の形
# - バイナリ: Base64（objectGUID、mS-DS-ConsistencyGuid など。Entra の onPremisesImmutableId と同じ形）
# - objectSid: SDDL の文字列（S-1-5-21-...。Entra の onPremisesSecurityIdentifier と同じ形）
# - 数値、真偽値: 文字列（真偽値は True / False）
# - 日時: ISO 8601 の文字列（UTC）
# - 複数値: 文字列の配列

# 表示の言語の関数（I18n.ps1 の Get-CssText）がまだないとき（このファイルだけを読み込んだとき）の代わり。
# 環境変数 CSS_LANGUAGE か OS の表示言語が英語なら英語、それ以外は日本語。I18n.ps1 を後で読み込むと、そちらに置き換わる
if (-not (Get-Command Get-CssText -ErrorAction SilentlyContinue)) {
    function Get-CssText {
        param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Ja, [Parameter(Position = 1)][AllowEmptyString()][string]$En)
        $lang = $script:CssLanguage
        if (-not $lang) {
            $v = "$env:CSS_LANGUAGE".Trim().ToLowerInvariant()
            if ($v -eq 'en' -or $v.StartsWith('en-')) { $lang = 'en' }
            elseif ($v -eq 'ja' -or $v.StartsWith('ja-')) { $lang = 'ja' }
            elseif ([System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName -eq 'en') { $lang = 'en' }
            else { $lang = 'ja' }
        }
        if ($lang -eq 'en' -and $PSBoundParameters.ContainsKey('En')) { $En } else { $Ja }
    }
}

$script:CssAdBaseAttributes = @(
    'distinguishedName', 'objectClass', 'objectGUID', 'objectSid', 'mS-DS-ConsistencyGuid',
    'sAMAccountName', 'userPrincipalName', 'displayName', 'cn', 'memberOf', 'userAccountControl',
    'isCriticalSystemObject', 'adminDescription', 'mailNickname', 'msExchRecipientTypeDetails', 'whenChanged'
)
# グループを読むときに足す属性（スコープの既定の条件と、メンバーの突き合わせに使う）
$script:CssAdGroupAttributes = @('groupType', 'member', 'mail', 'proxyAddresses', 'description')
# いつも配列で持つ属性（値が 1 つでも配列）
$script:CssAdArrayAttributes = @('objectClass', 'memberOf', 'proxyAddresses', 'member')

function New-CssDirectoryEntry {
    param([string]$Server, [string]$Dn, [System.Management.Automation.PSCredential]$Credential)
    $path = 'LDAP://'
    if ($Server) { $path += "$Server/" }
    if ($Dn) { $path += $Dn } elseif ($Server) { $path = $path.TrimEnd('/') }
    if ($Credential) {
        return New-Object System.DirectoryServices.DirectoryEntry($path, $Credential.UserName, $Credential.GetNetworkCredential().Password)
    }
    New-Object System.DirectoryServices.DirectoryEntry($path)
}

function Get-CssAdDomainInfo {
    <# 接続先ドメインの DN、FQDN、NetBIOS 名（%DomainFQDN%、%DomainNetBios% の置き換えに使う） #>
    [CmdletBinding()]
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential)
    $root = New-CssDirectoryEntry -Server $Server -Dn 'RootDSE' -Credential $Credential
    $domainDn = [string]$root.Properties['defaultNamingContext'].Value
    $configDn = [string]$root.Properties['configurationNamingContext'].Value
    $dnsHost = [string]$root.Properties['dnsHostName'].Value
    $fqdn = (($domainDn -split ',') | Where-Object { $_ -match '^\s*DC=' } | ForEach-Object { ($_ -split '=', 2)[1].Trim() }) -join '.'
    $netbios = $null
    try {
        $parts = New-CssDirectoryEntry -Server $Server -Dn "CN=Partitions,$configDn" -Credential $Credential
        $s = New-Object System.DirectoryServices.DirectorySearcher($parts)
        $s.Filter = "(&(objectClass=crossRef)(nCName=$domainDn))"
        $null = $s.PropertiesToLoad.Add('nETBIOSName')
        $r = $s.FindOne()
        if ($r -and $r.Properties['netbiosname'].Count) { $netbios = [string]$r.Properties['netbiosname'][0] }
    }
    catch { Write-Verbose (Get-CssText "NetBIOS 名を読めませんでした: $($_.Exception.Message)" "Could not read the NetBIOS name: $($_.Exception.Message)") }
    New-Object psobject -Property ([ordered]@{
            DistinguishedName = $domainDn
            Fqdn              = $fqdn
            NetBiosName       = $netbios
            Server            = $(if ($Server) { $Server } else { $dnsHost })
        })
}

function ConvertTo-CssAdValue {
    param([string]$Name, $Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [byte[]]) {
        if ($Name -ieq 'objectSid') { return (New-Object System.Security.Principal.SecurityIdentifier($Value, 0)).Value }
        return [Convert]::ToBase64String($Value)
    }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [bool]) { if ($Value) { return 'True' } else { return 'False' } }
    if ($Value -is [System.__ComObject]) {
        # IADsLargeInteger（pwdLastSet など）
        try {
            $hi = [long]$Value.GetType().InvokeMember('HighPart', 'GetProperty', $null, $Value, $null)
            $lo = [long]$Value.GetType().InvokeMember('LowPart', 'GetProperty', $null, $Value, $null)
            if ($lo -lt 0) { $lo += 4294967296 }
            return [string]($hi * 4294967296 + $lo)
        }
        catch { return [string]$Value }
    }
    [string]$Value
}

function Get-CssAdRangedValue {
    <#
        値の多い属性（グループの member など）の残りを、範囲を指定して読む（読み取りだけ）。
        AD は 1 回の検索で返す値の数に上限があり（既定で 1,500）、超えると「member;range=0-1499」のように一部だけを返す
    #>
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential, [string]$Dn, [string]$Name, [int]$Start)
    $values = New-Object System.Collections.Generic.List[object]
    # ADsPath では DN の中の / をエスケープする
    $entry = New-CssDirectoryEntry -Server $Server -Dn ($Dn.Replace('/', '\/')) -Credential $Credential
    try {
        $prefix = "$($Name.ToLowerInvariant());range="
        while ($true) {
            $s = New-Object System.DirectoryServices.DirectorySearcher($entry)
            $s.SearchScope = 'Base'
            $s.Filter = '(objectClass=*)'
            $null = $s.PropertiesToLoad.Add("$Name;range=$Start-*")
            $r = $s.FindOne()
            if (-not $r) { break }
            $key = $null
            foreach ($k in $r.Properties.PropertyNames) { if ("$k".ToLowerInvariant().StartsWith($prefix)) { $key = "$k"; break } }
            if (-not $key) { break }
            foreach ($v in $r.Properties[$key]) { $values.Add($v) }
            if ($key -match '-\*$') { break }
            if ($key -match '-(\d+)$') { $Start = [int]$Matches[1] + 1 } else { break }
        }
    }
    finally { Close-CssDirectoryEntry $entry }
    $values.ToArray()
}

function ConvertFrom-CssSearchResult {
    param($Result, [string[]]$Attributes, [string]$Server, [System.Management.Automation.PSCredential]$Credential)
    $attrs = [ordered]@{}
    foreach ($name in $Attributes) {
        $key = $name.ToLowerInvariant()
        $raw = $null
        if ($Result.Properties.Contains($key)) { $raw = @($Result.Properties[$key]) }
        else {
            # 値が多いと「member;range=0-1499」の名前で一部だけが返る。残りは範囲を指定して読む
            $rangeKey = $null
            foreach ($k in $Result.Properties.PropertyNames) { if ("$k".ToLowerInvariant().StartsWith("$key;range=")) { $rangeKey = "$k"; break } }
            if (-not $rangeKey) { continue }
            $raw = @($Result.Properties[$rangeKey])
            if ($rangeKey -match '-(\d+)$') {
                $dn = [string]@($Result.Properties['distinguishedname'])[0]
                $raw = @($raw) + @(Get-CssAdRangedValue -Server $Server -Credential $Credential -Dn $dn -Name $name -Start ([int]$Matches[1] + 1))
            }
        }
        $vals = @($raw | ForEach-Object { ConvertTo-CssAdValue -Name $name -Value $_ } | Where-Object { $null -ne $_ })
        if ($vals.Count -eq 0) { continue }
        if ($vals.Count -eq 1 -and $name -notin $script:CssAdArrayAttributes) { $attrs[$name] = $vals[0] } else { $attrs[$name] = $vals }
    }
    $classes = @($attrs['objectClass'])
    $type = 'user'
    if ($classes -contains 'group') { $type = 'group' }
    elseif ($classes -contains 'inetOrgPerson') { $type = 'inetOrgPerson' }
    New-Object psobject -Property ([ordered]@{
            DistinguishedName = [string]$attrs['distinguishedName']
            ObjectType        = $type
            Attributes        = $attrs
        })
}

function Read-CssAdUser {
    <#
    .SYNOPSIS
        LDAP でユーザー（objectCategory=person かつ objectClass=user。inetOrgPerson を含む）を読む。読み取りだけ。
    .PARAMETER SearchBase
        探す場所（DN）。複数可。省略するとドメイン全体
    .PARAMETER Identity
        1 件だけ読むとき。sAMAccountName、UPN、DN のどれか
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [string]$Identity,
        [int]$PageSize = 500
    )
    Read-CssAdObject -Kind User -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes -Identity $Identity -PageSize $PageSize
}

function Read-CssAdGroup {
    <#
    .SYNOPSIS
        LDAP でグループ（objectCategory=group）を読む。読み取りだけ。メンバー（member）は、値が多くても全部読む。
    .PARAMETER Identity
        1 件だけ読むとき。sAMAccountName、DN、cn のどれか
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [string]$Identity,
        [int]$PageSize = 500
    )
    Read-CssAdObject -Kind Group -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes -Identity $Identity -PageSize $PageSize
}

function Read-CssAdObject {
    <# LDAP でユーザーかグループを読む（-Kind User か Group）。読み取りだけ #>
    [CmdletBinding()]
    param(
        [ValidateSet('User', 'Group')][string]$Kind = 'User',
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [string]$Identity,
        [int]$PageSize = 500
    )
    $names = New-Object System.Collections.Generic.List[string]
    $extra = @()
    if ($Kind -eq 'Group') { $extra = $script:CssAdGroupAttributes }
    foreach ($a in @($script:CssAdBaseAttributes) + @($extra) + @($Attributes)) {
        if ($a -and -not ($names | Where-Object { $_ -ieq $a })) { $names.Add($a) }
    }
    if (-not $SearchBase -or $SearchBase.Count -eq 0) {
        $info = Get-CssAdDomainInfo -Server $Server -Credential $Credential
        $SearchBase = @($info.DistinguishedName)
    }
    $class = '(&(objectCategory=person)(objectClass=user))'
    if ($Kind -eq 'Group') { $class = '(objectCategory=group)' }
    $filter = $class
    if ($Identity) {
        $esc = $Identity -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29'
        if ($Kind -eq 'Group') { $filter = "(&$class(|(sAMAccountName=$esc)(distinguishedName=$esc)(cn=$esc)))" }
        else { $filter = "(&$class(|(sAMAccountName=$esc)(userPrincipalName=$esc)(distinguishedName=$esc)))" }
    }
    $seen = @{}
    foreach ($base in $SearchBase) {
        $entry = New-CssDirectoryEntry -Server $Server -Dn $base -Credential $Credential
        $searcher = New-Object System.DirectoryServices.DirectorySearcher($entry)
        $searcher.Filter = $filter
        $searcher.PageSize = $PageSize
        $searcher.SearchScope = 'Subtree'
        foreach ($n in $names) { $null = $searcher.PropertiesToLoad.Add($n) }
        $results = $null
        try {
            # DN がないと、FindAll か、結果を読み始めたところで例外になる
            $results = $searcher.FindAll()
            foreach ($r in $results) {
                $o = ConvertFrom-CssSearchResult -Result $r -Attributes $names -Server $Server -Credential $Credential
                if ($seen.ContainsKey($o.DistinguishedName)) { continue }
                $seen[$o.DistinguishedName] = $true
                $o
            }
        }
        catch {
            # スコープの OU の名前を変えたり消したりすると、その DN はない。ほかの場所は読み続ける（点検で知らせる）
            if (-not (Test-CssAdNoSuchObject $_.Exception)) { throw }
            Write-Warning (Get-CssText "AD に $base がありません（名前を変えたか、移したか、消した可能性があります）。この場所は読みません" "$base was not found in AD (it may have been renamed, moved, or deleted). This location is skipped")
        }
        finally {
            if ($results) { $results.Dispose() }
            Close-CssDirectoryEntry $entry
        }
    }
}

function ConvertTo-CssLdapFilterValue {
    <# LDAP のフィルターの値に入れる文字列をエスケープする（DN の中の \ も \5c にする） #>
    param([string]$Value)
    $Value -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29' -replace "`0", '\00'
}

function Close-CssDirectoryEntry {
    <# DirectoryEntry を閉じる。DN のオブジェクトがないと、PowerShell が Dispose を探すだけでエラーになるので、IDisposable として呼び、エラーは捨てる #>
    param($Entry)
    if ($null -eq $Entry) { return }
    try { ([System.IDisposable]$Entry).Dispose() } catch { }
}

function Test-CssAdNoSuchObject {
    <# LDAP のエラーが「そのようなオブジェクトはない」（0x80072030。DN の OU やグループがない）か #>
    param($Exception)
    $ex = $Exception
    while ($ex) {
        if ($ex.HResult -eq -2147016656) { return $true }
        $ex = $ex.InnerException
    }
    $false
}

function Test-CssAdDn {
    <# DN のオブジェクトが AD にあるか（読み取りだけ）。ない（そのようなオブジェクトはない、0x80072030）なら $false #>
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential, [Parameter(Mandatory)][string]$Dn)
    $entry = New-CssDirectoryEntry -Server $Server -Dn $Dn -Credential $Credential
    try {
        $s = New-Object System.DirectoryServices.DirectorySearcher($entry)
        $s.SearchScope = 'Base'
        $s.Filter = '(objectClass=*)'
        $null = $s.PropertiesToLoad.Add('distinguishedName')
        return ($null -ne $s.FindOne())
    }
    catch {
        if (Test-CssAdNoSuchObject $_.Exception) { return $false }
        throw
    }
    finally { Close-CssDirectoryEntry $entry }
}

function Get-CssAdCount {
    <# フィルターに合うオブジェクトの数（読み取りだけ。ページングで数える） #>
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential, [Parameter(Mandatory)][string]$SearchBase, [Parameter(Mandatory)][string]$Filter, [int]$PageSize = 1000)
    $entry = New-CssDirectoryEntry -Server $Server -Dn $SearchBase -Credential $Credential
    $results = $null
    try {
        $s = New-Object System.DirectoryServices.DirectorySearcher($entry)
        $s.Filter = $Filter
        $s.PageSize = $PageSize
        $s.SearchScope = 'Subtree'
        $null = $s.PropertiesToLoad.Add('distinguishedName')
        $results = $s.FindAll()
        $n = 0
        foreach ($r in $results) { $n++ }
        $n
    }
    finally {
        if ($results) { $results.Dispose() }
        Close-CssDirectoryEntry $entry
    }
}

function Get-CssAdGroupMemberCount {
    <#
        グループのメンバーの数（読み取りだけ）。
        Direct: 直接のメンバー（種類を問わない）。NestedGroups: メンバーのグループ。
        NestedOnlyUsers: 入れ子のグループを通してだけメンバーのユーザー（LDAP_MATCHING_RULE_IN_CHAIN で数え、直接のメンバーを除く）
    #>
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential, [Parameter(Mandatory)][string]$DomainDn, [Parameter(Mandatory)][string]$GroupDn)
    $v = ConvertTo-CssLdapFilterValue $GroupDn
    $direct = Get-CssAdCount -Server $Server -Credential $Credential -SearchBase $DomainDn -Filter "(memberOf=$v)"
    $groups = Get-CssAdCount -Server $Server -Credential $Credential -SearchBase $DomainDn -Filter "(&(objectCategory=group)(memberOf=$v))"
    $nested = 0
    if ($groups -gt 0) {
        $nested = Get-CssAdCount -Server $Server -Credential $Credential -SearchBase $DomainDn -Filter "(&(objectCategory=person)(objectClass=user)(memberOf:1.2.840.113556.1.4.1941:=$v)(!(memberOf=$v)))"
    }
    New-Object psobject -Property ([ordered]@{ Direct = $direct; NestedGroups = $groups; NestedOnlyUsers = $nested })
}

function Get-CssAdDomainObjectCount {
    <# ドメインのユーザー、グループ、連絡先の数（読み取りだけ。Cloud Sync が同期する種類） #>
    param([string]$Server, [System.Management.Automation.PSCredential]$Credential, [Parameter(Mandatory)][string]$DomainDn)
    Get-CssAdCount -Server $Server -Credential $Credential -SearchBase $DomainDn -Filter '(|(&(objectCategory=person)(objectClass=user))(objectCategory=group)(objectClass=contact))'
}

function Write-CssAdSnapshot {
    <# AD のユーザー（-IncludeGroups ならグループも）を読んで、スナップショット（JSON）にする。ファイルに書いたパスを返す #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [switch]$IncludeGroups
    )
    $info = Get-CssAdDomainInfo -Server $Server -Credential $Credential
    $objects = @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes)
    $groupCount = 0
    if ($IncludeGroups) {
        $groups = @(Read-CssAdGroup -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes)
        $groupCount = $groups.Count
        $objects = @($objects) + @($groups)
        $Attributes = @($Attributes) + @($script:CssAdGroupAttributes)
    }
    $snapshot = [ordered]@{
        format     = 'CloudSyncStaging.AdSnapshot/1'
        exportedAt = (Get-Date).ToUniversalTime().ToString('o')
        domain     = [ordered]@{ distinguishedName = $info.DistinguishedName; fqdn = $info.Fqdn; netBiosName = $info.NetBiosName }
        server     = $info.Server
        searchBase = $(if ($SearchBase) { @($SearchBase) } else { @($info.DistinguishedName) })
        includeGroups = [bool]$IncludeGroups
        attributes = @(@($script:CssAdBaseAttributes) + @($Attributes) | Where-Object { $_ } | Sort-Object -Unique)
        objects    = @($objects | ForEach-Object { [ordered]@{ distinguishedName = $_.DistinguishedName; objectType = $_.ObjectType; attributes = $_.Attributes } })
    }
    $json = $snapshot | ConvertTo-Json -Depth 10
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [System.IO.File]::WriteAllText($full, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Verbose (Get-CssText "AD のユーザー $($objects.Count - $groupCount) 件とグループ $groupCount 件を書き出しました: $full" "Wrote $($objects.Count - $groupCount) AD users and $groupCount groups: $full")
    $full
}
