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
        # スナップショットと LDAP で読んだユーザーの表は、キーの大文字小文字を区別しない。区別する表のときだけ、キーを順に比べる
        if ($attrs.Contains($Name)) { $v = $attrs[$Name] }
        elseif ($attrs.Count) {
            $first = $null
            foreach ($k in $attrs.Keys) { $first = "$k"; break }
            if (-not ($attrs.Contains($first.ToUpperInvariant()) -and $attrs.Contains($first.ToLowerInvariant()))) {
                foreach ($k in $attrs.Keys) { if ($k -ieq $Name) { $v = $attrs[$k]; break } }
            }
        }
    }
    else {
        foreach ($p in $attrs.PSObject.Properties) { if ($p.Name -ieq $Name) { $v = $p.Value; break } }
    }
    if ($null -eq $v) { return }
    # 多くのユーザーで何度も呼ぶので、パイプラインを使わない
    foreach ($x in @($v)) {
        if ($null -eq $x) { continue }
        $t = "$x"
        if ($t -ne '') { $t }
    }
}

function Find-CssAdObject {
    <# DN、sAMAccountName、UPN のどれかが Identity と同じユーザー（大文字小文字は区別しない）。多くのユーザーから探すので、パイプラインを使わない #>
    param($Objects, [string]$Identity)
    foreach ($o in $Objects) {
        if ($o.DistinguishedName -ieq $Identity) { $o; continue }
        $hit = $false
        foreach ($v in @(Get-CssAdValue $o 'sAMAccountName')) { if ($v -ieq $Identity) { $hit = $true; break } }
        if (-not $hit) { foreach ($v in @(Get-CssAdValue $o 'userPrincipalName')) { if ($v -ieq $Identity) { $hit = $true; break } } }
        if ($hit) { $o }
    }
}

function ConvertTo-CssScopeCondition {
    <# スコープフィルターの条件 1 つを、比べやすい形（属性名、演算子、比べる値）にする #>
    param($Clause)
    $targets = [System.Collections.Generic.List[string]]::new()
    if ($Clause.targetOperand -and $Clause.targetOperand.values) { foreach ($x in @($Clause.targetOperand.values)) { $targets.Add("$x") } }
    [pscustomobject]@{
        Attribute = "$($Clause.sourceOperandName)"
        Operator  = "$($Clause.operatorName)".ToUpperInvariant().Replace('_', ' ')
        Targets   = $targets.ToArray()
        Clause    = $Clause
    }
}

function ConvertTo-CssScopeConditionGroup {
    <# スコープフィルター（inputFilterGroups）を、グループごとの条件の一覧にする（ConvertTo-CssSchemaModel が object mapping ごとに作っておく） #>
    param($ScopeGroups)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($g in @($ScopeGroups)) {
        if ($null -eq $g) { continue }
        $conds = [System.Collections.Generic.List[object]]::new()
        foreach ($c in @($g.clauses)) { if ($null -ne $c) { $conds.Add((ConvertTo-CssScopeCondition $c)) } }
        $list.Add([pscustomobject]@{ Name = $g.name; Conditions = $conds.ToArray() })
    }
    , $list.ToArray()
}

function Test-CssScopeValue {
    <# 属性の値（空の値を除いた文字列の配列）を、演算子と比べる値で評価する。戻り値は true / false。知らない演算子は $null。
       多くのユーザーで何度も呼ぶので、パイプラインを使わずにループで比べる #>
    param($Values, [string]$Operator, $Targets)
    $isNull = $values.Count -eq 0
    $op = $Operator
    $ord = [System.StringComparison]::Ordinal
    switch ($op) {
        'IS NULL' { return $isNull }
        'IS NOT NULL' { return -not $isNull }
        'IS TRUE' { foreach ($v in $values) { if ($v -ieq 'true') { return $true } }; return $false }
        'IS FALSE' { foreach ($v in $values) { if ($v -ieq 'true') { return $false } }; return $true }
        'EQUALS' { foreach ($v in $values) { foreach ($t in $targets) { if ($v -ceq $t) { return $true } } }; return $false }
        'NOT EQUALS' { foreach ($v in $values) { foreach ($t in $targets) { if ($v -ceq $t) { return $false } } }; return $true }
        'REGEX MATCH' { foreach ($v in $values) { foreach ($t in $targets) { if ($v -cmatch $t) { return $true } } }; return $false }
        'NOT REGEX MATCH' { foreach ($v in $values) { foreach ($t in $targets) { if ($v -cmatch $t) { return $false } } }; return $true }
        'INCLUDES' { foreach ($v in $values) { foreach ($t in $targets) { if ($v.Contains($t, $ord)) { return $true } } }; return $false }
        'STARTS WITH' { foreach ($v in $values) { foreach ($t in $targets) { if ($v.StartsWith($t, $ord)) { return $true } } }; return $false }
        'ENDS WITH' { foreach ($v in $values) { foreach ($t in $targets) { if ($v.EndsWith($t, $ord)) { return $true } } }; return $false }
        { $_ -in 'GREATER THAN', 'GREATER THAN OR EQUALS', 'LESS THAN', 'LESS THAN OR EQUALS' } {
            $m = [long]0
            if ($targets.Count -eq 0 -or -not [long]::TryParse($targets[0], [ref]$m)) { return $false }
            foreach ($v in $values) {
                $n = [long]0
                if (-not [long]::TryParse($v, [ref]$n)) { continue }
                $ok = switch ($op) { 'GREATER THAN' { $n -gt $m } 'GREATER THAN OR EQUALS' { $n -ge $m } 'LESS THAN' { $n -lt $m } default { $n -le $m } }
                if ($ok) { return $true }
            }
            return $false
        }
        { $_ -in '&', '!&' } {
            $hit = $false
            foreach ($v in $values) {
                $n = [long]0
                if (-not [long]::TryParse($v, [ref]$n)) { continue }
                foreach ($t in $targets) {
                    $m = [long]0
                    if ([long]::TryParse($t, [ref]$m) -and ($n -band $m) -ne 0) { $hit = $true; break }
                }
                if ($hit) { break }
            }
            if ($op -eq '&') { return $hit }
            return -not $hit
        }
        default { return $null }
    }
}

function Test-CssScopeClause {
    <# 条件 1 つを評価する。戻り値は true / false。知らない演算子は $null #>
    param($AdObject, $Clause)
    $c = ConvertTo-CssScopeCondition $Clause
    Test-CssScopeValue @(Get-CssAdValue $AdObject $c.Attribute) $c.Operator $c.Targets
}

function Format-CssScopeClause($Clause) {
    $t = if ($Clause.targetOperand -and $Clause.targetOperand.values) { ' ' + (@($Clause.targetOperand.values) -join ' | ') } else { '' }
    "$($Clause.sourceOperandName) $($Clause.operatorName)$t"
}

$script:CssDnSplitPattern = [regex]::new('(?<!\\),', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:CssRdnPattern = [regex]::new('\s*=\s*', [System.Text.RegularExpressions.RegexOptions]::Compiled)
# OU のスコープ（スキーマの containerFilter）の DN を分解した結果。同じ OU を全員について比べるので、覚えておく
$script:CssContainerRdnCache = [System.Collections.Concurrent.ConcurrentDictionary[string, string[]]]::new([StringComparer]::Ordinal)

function Split-CssDn {
    <# DN を RDN に分ける（エスケープしたカンマでは分けない。前後の空白と、= の前後の空白は除く） #>
    param([string]$Dn)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($part in $script:CssDnSplitPattern.Split($Dn)) {
        $rdn = $script:CssRdnPattern.Split($part.Trim(), 2) -join '='
        if ($rdn) { $out.Add($rdn) }
    }
    , $out.ToArray()
}

function Test-CssDnUnder {
    <# DN が Container と同じか、その下にあるか（RDN ごとに、大文字小文字を区別せずに比べる） #>
    param([string]$Dn, [string]$Container)
    $c = $null
    if (-not $script:CssContainerRdnCache.TryGetValue($Container, [ref]$c)) {
        $c = Split-CssDn $Container
        $null = $script:CssContainerRdnCache.TryAdd($Container, $c)
    }
    $d = Split-CssDn $Dn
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
        $hit = $false
        foreach ($container in $Model.ContainerFilter) { if (Test-CssDnUnder $AdObject.DistinguishedName $container) { $hit = $true; break } }
        if (-not $hit) { return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText 'OU のスコープ外' 'Outside the OU scope') } }
    }
    if ($Model.GroupFilter.Count) {
        if ($type -eq 'group') {
            foreach ($g in $Model.GroupFilter) {
                if ($AdObject.DistinguishedName -ieq $g) { return [pscustomobject]@{ InScope = $null; Reason = (Get-CssText 'グループのスコープに指定したグループそのもの。同期されるかは Learn に書かれていない' 'One of the groups selected for group scoping. Learn doesn''t say whether it is synced itself') } }
            }
        }
        $memberOf = @(Get-CssAdValue $AdObject 'memberOf')
        $hit = $false
        foreach ($g in $Model.GroupFilter) {
            foreach ($mo in $memberOf) { if ($mo -ieq $g) { $hit = $true; break } }
            if ($hit) { break }
        }
        if (-not $hit) { return [pscustomobject]@{ InScope = $false; Reason = (Get-CssText 'グループのスコープ外（対象のグループの直接のメンバーでない）' 'Outside the group scope (not a direct member of an included group)') } }
    }

    if (-not $om.ScopeGroups -or @($om.ScopeGroups).Count -eq 0) { return [pscustomobject]@{ InScope = $true; Reason = $null } }
    $groups = if ($om.PSObject.Properties['ScopeConditions'] -and $null -ne $om.ScopeConditions) { $om.ScopeConditions } else { ConvertTo-CssScopeConditionGroup $om.ScopeGroups }
    # 属性の値は、表から直接引く（Get-CssAdValue を条件ごとに呼ばない）。キーの大文字小文字を区別しない表かを先に確かめる
    $attrs = $AdObject.Attributes
    $fast = $false
    if ($attrs -is [System.Collections.IDictionary]) {
        $fast = $true
        foreach ($k in $attrs.Keys) { $fast = $attrs.Contains("$k".ToUpperInvariant()) -and $attrs.Contains("$k".ToLowerInvariant()); break }
    }
    $failures = [System.Collections.Generic.List[string]]::new()
    $unknown = $false
    foreach ($g in $groups) {
        $groupOk = $true
        foreach ($c in $g.Conditions) {
            if ($fast) {
                $values = [System.Collections.Generic.List[string]]::new()
                if ($attrs.Contains($c.Attribute)) {
                    foreach ($x in @($attrs[$c.Attribute])) { if ($null -ne $x) { $t = "$x"; if ($t -ne '') { $values.Add($t) } } }
                }
            }
            else { $values = @(Get-CssAdValue $AdObject $c.Attribute) }
            $r = Test-CssScopeValue $values $c.Operator $c.Targets
            if ($null -eq $r) { $unknown = $true; $groupOk = $false; $failures.Add((Get-CssText "$($g.Name): 判定できない演算子 $($c.Clause.operatorName)" "$($g.Name): cannot evaluate the operator $($c.Clause.operatorName)")); break }
            if (-not $r) { $groupOk = $false; $clause = Format-CssScopeClause $c.Clause; $failures.Add((Get-CssText "$($g.Name): $clause を満たさない" "$($g.Name): does not meet $clause")); break }
        }
        if ($groupOk) { return [pscustomobject]@{ InScope = $true; Reason = $null } }
    }
    [pscustomobject]@{
        InScope = if ($unknown) { $null } else { $false }
        Reason  = (Get-CssText 'スコープフィルター: ' 'Scoping filter: ') + ($failures -join ' / ')
    }
}

function Test-CssSameScope {
    <# 2 つのスキーマのモデルで、スコープの設定（OU、グループ、object mapping の有効・無効と名前、スコープフィルター）が同じか。
       同じなら、ユーザーごとのスコープの判定は 1 回でよい #>
    param($Before, $After)
    if ([object]::ReferenceEquals($Before, $After)) { return $true }
    $kb = if ($Before.PSObject.Properties['ScopeKey']) { $Before.ScopeKey } else { $null }
    $ka = if ($After.PSObject.Properties['ScopeKey']) { $After.ScopeKey } else { $null }
    [bool]($kb -and $ka -and $kb -ceq $ka)
}

function Test-CssInScopePair {
    <# 変更前と変更後のスコープの判定（Before、After）。スコープの設定が同じなら、1 回だけ判定して両方に使う #>
    param([Parameter(Mandatory)]$AdObject, [Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After, [bool]$SameScope)
    $b = Test-CssInScope $AdObject $Before
    $a = if ($SameScope) { $b } else { Test-CssInScope $AdObject $After }
    [pscustomobject]@{ Before = $b; After = $a }
}
