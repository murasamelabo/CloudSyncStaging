function Get-CssRequiredAdAttribute {
    <#
    .SYNOPSIS
        スキーマの評価に要る AD の属性名（マッピングの式とスコープフィルターが参照するもの、紐付けとスコープの判定に使うもの）。
        Export-CssAdSnapshot -Attributes に渡す。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$SchemaPath)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($a in $script:CssAdBaseAttributes) { $null = $names.Add($a) }
    foreach ($p in $SchemaPath) {
        $m = Read-CssSchemaModel -Path $p
        foreach ($e in $m.Effective.Values) { foreach ($a in $e.Attributes) { $null = $names.Add($a) } }
        foreach ($om in $m.ObjectMappings.Values) {
            foreach ($g in @($om.ScopeGroups)) { foreach ($c in @($g.clauses)) { if ($c.sourceOperandName) { $null = $names.Add($c.sourceOperandName) } } }
        }
    }
    @($names | Sort-Object)
}

function Get-CssSearchBase {
    <# スキーマの OU のスコープから、AD を探す場所を決める。どれかのスキーマに OU のスコープがなければドメイン全体（$null） #>
    param([object[]]$Models)
    $bases = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $Models) {
        if ($m.ContainerFilter.Count -eq 0) { return $null }
        foreach ($c in $m.ContainerFilter) { if (-not ($bases | Where-Object { $_ -ieq $c })) { $bases.Add($c) } }
    }
    # 他の OU の下にある OU は除く（同じユーザーを二度読まない）
    @($bases | Where-Object { $b = $_; -not ($bases | Where-Object { $_ -ine $b -and (Test-CssDnUnder $b $_) }) })
}

function Read-CssAdSnapshot {
    <# Export-CssAdSnapshot で書き出したファイルを読む #>
    param([Parameter(Mandatory)][string]$Path)
    $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -DateKind String
    if ($data.format -ne 'CloudSyncStaging.AdSnapshot/1') { throw "AD のスナップショットの形式が違います: $($data.format)" }
    $objects = foreach ($o in @($data.objects)) {
        $attrs = [System.Collections.Hashtable]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $o.attributes.PSObject.Properties) { $attrs[$p.Name] = $p.Value }
        [pscustomobject]@{ DistinguishedName = $o.distinguishedName; ObjectType = $o.objectType; Attributes = $attrs }
    }
    [pscustomobject]@{
        Domain     = [pscustomobject]@{ DistinguishedName = $data.domain.distinguishedName; Fqdn = $data.domain.fqdn; NetBiosName = $data.domain.netBiosName; Server = $data.server }
        Attributes = @($data.attributes)
        ExportedAt = $data.exportedAt
        Objects    = @($objects)
    }
}

function Get-CssAdUser {
    <#
    .SYNOPSIS
        LDAP で AD のユーザーを読む（読み取りだけ）。-SchemaPath を渡すと、評価に要る属性と、OU のスコープの場所で読む。
    #>
    [CmdletBinding()]
    param(
        [string]$Identity,
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [string[]]$SchemaPath
    )
    if ($SchemaPath) {
        $Attributes = @($Attributes) + @(Get-CssRequiredAdAttribute -SchemaPath $SchemaPath) | Where-Object { $_ }
        if (-not $SearchBase) { $SearchBase = Get-CssSearchBase -Models @($SchemaPath | ForEach-Object { Read-CssSchemaModel -Path $_ }) }
    }
    Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes -Identity $Identity
}

function Export-CssAdSnapshot {
    <#
    .SYNOPSIS
        AD のユーザーをスナップショット（JSON）に書き出す（読み取りだけ）。ドメインに届かないマシンで評価するときに使う。
    .DESCRIPTION
        -SchemaPath を渡すと、評価に要る属性と、OU のスコープの場所で読む。変更前と変更後の両方を渡すと、両方に要る分を読む。
        モジュールを入れていないマシン（Windows PowerShell 5.1）では tools/Export-CssAdSnapshot.ps1 を使う。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [string[]]$SearchBase,
        [string[]]$Attributes,
        [string[]]$SchemaPath
    )
    if ($SchemaPath) {
        $Attributes = @($Attributes) + @(Get-CssRequiredAdAttribute -SchemaPath $SchemaPath) | Where-Object { $_ }
        if (-not $SearchBase) { $SearchBase = Get-CssSearchBase -Models @($SchemaPath | ForEach-Object { Read-CssSchemaModel -Path $_ }) }
    }
    Write-CssAdSnapshot -Path $Path -Server $Server -Credential $Credential -SearchBase $SearchBase -Attributes $Attributes
}
