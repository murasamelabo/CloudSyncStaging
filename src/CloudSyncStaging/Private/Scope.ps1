# スコープ判定（ローカルで再現する）
#
# 1. オブジェクトの種類（user / inetOrgPerson）の object mapping があり、有効であること
# 2. OU のスコープ（containerFilter.includedContainers）: DN がいずれかの OU の下にあること
# 3. グループのスコープ（groupFilter.includedGroups）: いずれかのグループの直接のメンバーであること
#    （入れ子のグループのメンバーは対象外。Microsoft Learn の Cloud Sync の構成の説明による）
# 4. スコープフィルター（scope.inputFilterGroups）: グループ同士は OR、グループの中の条件は AND
#
# 値がないときの扱い: 否定の演算子（NOT EQUALS、NOT REGEX MATCH、!&、IS FALSE、IS NULL）は true、
# それ以外は false。既定の除外条件（adminDescription NOT REGEX MATCH ^User_ など）で、
# 値のないユーザーが同期されることを Zava で確認した（2026-12-18）。

function Get-CssAdValue {
    <# AD オブジェクトの属性値を、空の値を除いた文字列で 1 つずつ出力する（属性名の大文字小文字は区別しない）。
       呼び出し側は @(Get-CssAdValue ...) で配列にする #>
    param($AdObject, [string]$Name)
    $attrs = $AdObject.Attributes
    $v = $null
    if ($attrs -is [System.Collections.IDictionary]) {
        foreach ($k in $attrs.Keys) { if ($k -ieq $Name) { $v = $attrs[$k]; break } }
    }
    else {
        $p = $attrs.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
        if ($p) { $v = $p.Value }
    }
    if ($null -eq $v) { return }
    @($v) | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { "$_" }
}

function Test-CssScopeClause {
    <# 条件 1 つを評価する。戻り値は true / false。知らない演算子は $null #>
    param($AdObject, $Clause)
    $values = @(Get-CssAdValue $AdObject $Clause.sourceOperandName)
    $isNull = $values.Count -eq 0
    $targets = @()
    if ($Clause.targetOperand -and $Clause.targetOperand.values) { $targets = @($Clause.targetOperand.values | ForEach-Object { "$_" }) }
    $op = "$($Clause.operatorName)".ToUpperInvariant() -replace '_', ' '
    $int = {
        param($s)
        $n = [long]0
        if ([long]::TryParse($s, [ref]$n)) { $n } else { $null }
    }
    switch ($op) {
        'IS NULL' { return $isNull }
        'IS NOT NULL' { return -not $isNull }
        'IS TRUE' { return (-not $isNull) -and [bool]($values | Where-Object { $_ -ieq 'true' }) }
        'IS FALSE' { return $isNull -or -not ($values | Where-Object { $_ -ieq 'true' }) }
        'EQUALS' { return [bool]($values | Where-Object { $v = $_; $targets | Where-Object { $v -ceq $_ } }) }
        'NOT EQUALS' { return $isNull -or -not ($values | Where-Object { $v = $_; $targets | Where-Object { $v -ceq $_ } }) }
        'REGEX MATCH' { return [bool]($values | Where-Object { $v = $_; $targets | Where-Object { $v -cmatch $_ } }) }
        'NOT REGEX MATCH' { return $isNull -or -not ($values | Where-Object { $v = $_; $targets | Where-Object { $v -cmatch $_ } }) }
        'INCLUDES' { return [bool]($values | Where-Object { $v = $_; $targets | Where-Object { $v.Contains($_, [System.StringComparison]::Ordinal) } }) }
        'STARTS WITH' { return [bool]($values | Where-Object { $v = $_; $targets | Where-Object { $v.StartsWith($_, [System.StringComparison]::Ordinal) } }) }
        'ENDS WITH' { return [bool]($values | Where-Object { $v = $_; $targets | Where-Object { $v.EndsWith($_, [System.StringComparison]::Ordinal) } }) }
        { $_ -in 'GREATER THAN', 'GREATER THAN OR EQUALS', 'LESS THAN', 'LESS THAN OR EQUALS' } {
            $t = & $int $targets[0]
            foreach ($v in $values) {
                $n = & $int $v
                if ($null -eq $n -or $null -eq $t) { continue }
                $ok = switch ($op) { 'GREATER THAN' { $n -gt $t } 'GREATER THAN OR EQUALS' { $n -ge $t } 'LESS THAN' { $n -lt $t } default { $n -le $t } }
                if ($ok) { return $true }
            }
            return $false
        }
        '&' {
            foreach ($v in $values) { $n = & $int $v; foreach ($t in $targets) { $m = & $int $t; if ($null -ne $n -and $null -ne $m -and ($n -band $m) -ne 0) { return $true } } }
            return $false
        }
        '!&' {
            foreach ($v in $values) { $n = & $int $v; foreach ($t in $targets) { $m = & $int $t; if ($null -ne $n -and $null -ne $m -and ($n -band $m) -ne 0) { return $false } } }
            return $true
        }
        default { return $null }
    }
}

function Format-CssScopeClause($Clause) {
    $t = if ($Clause.targetOperand -and $Clause.targetOperand.values) { ' ' + (@($Clause.targetOperand.values) -join ' | ') } else { '' }
    "$($Clause.sourceOperandName) $($Clause.operatorName)$t"
}

function Split-CssDn {
    <# DN を RDN に分ける（エスケープしたカンマでは分けない。前後の空白と、= の前後の空白は除く） #>
    param([string]$Dn)
    @([regex]::Split($Dn, '(?<!\\),') | ForEach-Object { ($_.Trim() -split '\s*=\s*', 2) -join '=' } | Where-Object { $_ })
}

function Test-CssDnUnder {
    <# DN が Container と同じか、その下にあるか（RDN ごとに、大文字小文字を区別せずに比べる） #>
    param([string]$Dn, [string]$Container)
    $d = Split-CssDn $Dn
    $c = Split-CssDn $Container
    if ($c.Count -eq 0 -or $d.Count -lt $c.Count) { return $false }
    $offset = $d.Count - $c.Count
    for ($i = 0; $i -lt $c.Count; $i++) { if ($d[$offset + $i] -ine $c[$i]) { return $false } }
    $true
}

function Test-CssInScope {
    <#
    .SYNOPSIS
        AD のユーザー 1 件がスコープに入るかを判定する。
        戻り値: InScope（true / false / $null=判定できない）、Reason（入らない理由。表示の言語で）
    #>
    param([Parameter(Mandatory)]$AdObject, [Parameter(Mandatory)]$Model)
    $type = $AdObject.ObjectType
    if (-not $Model.ObjectMappings.Contains($type)) {
        return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText "オブジェクトの種類 $type の object mapping がない" "No object mapping for the object type $type") }
    }
    $om = $Model.ObjectMappings[$type]
    if (-not $om.Enabled) { return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText "object mapping「$($om.Name)」が無効" "The object mapping `"$($om.Name)`" is disabled") } }

    if ($Model.ContainerFilter.Count) {
        $hit = $Model.ContainerFilter | Where-Object { Test-CssDnUnder $AdObject.DistinguishedName $_ } | Select-Object -First 1
        if (-not $hit) { return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText 'OU のスコープ外' 'Outside the OU scope') } }
    }
    if ($Model.GroupFilter.Count) {
        $memberOf = @(Get-CssAdValue $AdObject 'memberOf')
        $hit = $Model.GroupFilter | Where-Object { $g = $_; $memberOf | Where-Object { $_ -ieq $g } } | Select-Object -First 1
        if (-not $hit) { return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText 'グループのスコープ外（対象のグループの直接のメンバーでない）' 'Outside the group scope (not a direct member of an included group)') } }
    }

    if (-not $om.ScopeGroups -or @($om.ScopeGroups).Count -eq 0) { return [pscustomobject]@{ InScope = $true; Reason = $null } }
    $failures = [System.Collections.Generic.List[string]]::new()
    $unknown = $false
    foreach ($g in $om.ScopeGroups) {
        $groupOk = $true
        foreach ($c in @($g.clauses)) {
            $r = Test-CssScopeClause $AdObject $c
            if ($null -eq $r) { $unknown = $true; $groupOk = $false; $failures.Add((Get-CssText "$($g.name): 判定できない演算子 $($c.operatorName)" "$($g.name): cannot evaluate the operator $($c.operatorName)")); break }
            if (-not $r) { $groupOk = $false; $clause = Format-CssScopeClause $c; $failures.Add((Get-CssText "$($g.name): $clause を満たさない" "$($g.name): does not meet $clause")); break }
        }
        if ($groupOk) { return [pscustomobject]@{ InScope = $true; Reason = $null } }
    }
    [pscustomobject]@{
        InScope = if ($unknown) { $null } else { $false }
        Reason  = (Get-CssText 'スコープフィルター: ' 'Scoping filter: ') + ($failures -join ' / ')
    }
}
