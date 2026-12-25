# ジョブのスキーマ（読み込み、ユーザーのマッピングの取り出し、編集、比較）
#
# Entra のユーザーを作る object mapping は 2 つある（Provision Active Directory users と
# Provision Active Directory inetOrgPersons。どちらも targetObjectName が User）。
# サービスは同じターゲット属性の 2 つの式を Coalesce(先の object mapping の式, 後の式) にまとめて両方に書き戻す
# （2026-12-18 Zava で確認）。このモジュールはマッピングを変えるとき両方を同じ式にし、
# 式が違うスキーマを読んだときは、サービスと同じく Coalesce でまとめた式を実際の式として扱う。

$script:CssUserTargetObject = 'User'

# 評価するオブジェクトの種類。Target は Entra 側の object mapping の targetObjectName、Sources は AD 側の sourceObjectName
# （User は users と inetOrgPersons の 2 つ、Group は groups の 1 つ）
$script:CssObjectKinds = [ordered]@{
    User  = [pscustomobject]@{ Target = 'User'; Sources = @('user', 'inetOrgPerson') }
    Group = [pscustomobject]@{ Target = 'Group'; Sources = @('group') }
}

function Get-CssKindTarget {
    <# オブジェクトの種類（User、Group）の、Entra 側の targetObjectName #>
    param([string]$Kind = 'User')
    if (-not $script:CssObjectKinds.Contains($Kind)) { throw (Get-CssText "オブジェクトの種類が違います: $Kind（User か Group）" "Unknown object type: $Kind (User or Group)") }
    $script:CssObjectKinds[$Kind].Target
}

function Get-CssSourceAttributeName {
    <# マッピングの source（attributeMappingSource の JsonNode）が参照している属性の名前を集める #>
    param([System.Text.Json.Nodes.JsonNode]$Source)
    $names = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[System.Text.Json.Nodes.JsonNode]]::new()
    if ($Source) { $stack.Push($Source) }
    while ($stack.Count) {
        $n = $stack.Pop()
        if ("$($n['type'])" -eq 'Attribute' -and "$($n['name'])") { $names.Add("$($n['name'])") }
        $params = $n['parameters']
        if ($params) { foreach ($p in $params.AsArray()) { if ($p -and $p['value']) { $stack.Push($p['value']) } } }
    }
    @($names | Sort-Object -Unique)
}

function Get-CssUserRule {
    <# synchronizationRules のうち、User 向け（-Kind Group なら Group 向け）の object mapping を持つルール（Cloud Sync では 1 つ） #>
    param([System.Text.Json.Nodes.JsonNode]$Node, [string]$Kind = 'User')
    $target = Get-CssKindTarget $Kind
    foreach ($rule in $Node['synchronizationRules'].AsArray()) {
        foreach ($om in $rule['objectMappings'].AsArray()) {
            # JsonObject は列挙できるので、配列で包んで返す（そのまま返すと中身のキーと値に分かれる）
            if ("$($om['targetObjectName'])" -eq $target) { return , $rule }
        }
    }
    throw (Get-CssText "スキーマに $target 向けの object mapping がありません" "The schema has no object mapping for $target")
}

function ConvertTo-CssSchemaModel {
    <#
    .SYNOPSIS
        スキーマの JSON から、評価に使う形を作る。
        ObjectMappings: sourceObjectName（user、inetOrgPerson。-Kind Group なら group）ごとの Enabled、Scope、Mappings
        Effective: ターゲット属性ごとの実際の式（2 つの object mapping の式が違えば Coalesce でまとめる）
    #>
    param([Parameter(Mandatory)][string]$Json, [string]$Label = '', [ValidateSet('User', 'Group')][string]$Kind = 'User')
    $targetObject = Get-CssKindTarget $Kind
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    $rule = Get-CssUserRule $node -Kind $Kind
    $containers = @()
    if ($rule['containerFilter'] -and $rule['containerFilter']['includedContainers']) {
        $containers = @($rule['containerFilter']['includedContainers'].AsArray() | ForEach-Object { "$_" } | Where-Object { $_ })
    }
    $groups = @()
    if ($rule['groupFilter'] -and $rule['groupFilter']['includedGroups']) {
        $groups = @($rule['groupFilter']['includedGroups'].AsArray() | ForEach-Object { "$_" } | Where-Object { $_ })
    }

    $objectMappings = [ordered]@{}
    $order = [System.Collections.Generic.List[string]]::new()
    # スコープの設定を 1 つの文字列にしたもの。変更前と変更後で同じなら、スコープの判定は 1 回でよい（Test-CssSameScope）
    $scopeParts = [System.Collections.Generic.List[object]]::new()
    foreach ($om in $rule['objectMappings'].AsArray()) {
        if ("$($om['targetObjectName'])" -ne $targetObject) { continue }
        $sourceName = "$($om['sourceObjectName'])"
        $mappings = [ordered]@{}
        foreach ($am in $om['attributeMappings'].AsArray()) {
            $src = $am['source']
            $target = "$($am['targetAttributeName'])"
            $mappings[$target] = [pscustomobject]@{
                Target           = $target
                Type             = if ($src) { "$($src['type'])" } else { '' }
                Name             = if ($src) { "$($src['name'])" } else { '' }
                Expression       = if ($src) { "$($src['expression'])" } else { '' }
                SourceJson       = if ($src) { $src.ToJsonString() } else { $null }
                Attributes       = @(Get-CssSourceAttributeName $src)
                FlowType         = "$($am['flowType'])"
                FlowBehavior     = "$($am['flowBehavior'])"
                DefaultValue     = if ($null -ne $am['defaultValue']) { "$($am['defaultValue'])" } else { $null }
                MatchingPriority = if ($null -ne $am['matchingPriority']) { [int]"$($am['matchingPriority'])" } else { 0 }
            }
        }
        $scopeGroups = @()
        $scopeJson = $null
        if ($om['scope'] -and $om['scope']['inputFilterGroups']) {
            $scopeJson = $om['scope']['inputFilterGroups'].ToJsonString()
            $scopeGroups = @($scopeJson | ConvertFrom-Json -Depth 50 -DateKind String)
        }
        $objectMappings[$sourceName] = [pscustomobject]@{
            SourceObject    = $sourceName
            Name            = "$($om['name'])"
            Enabled         = ("$($om['enabled'])" -eq 'true')
            ScopeGroups     = $scopeGroups
            # スコープフィルターの条件を、比べやすい形にしておく（Test-CssInScope が全員について使う）
            ScopeConditions = (ConvertTo-CssScopeConditionGroup $scopeGroups)
            Mappings        = $mappings
        }
        $order.Add($sourceName)
        $scopeParts.Add([ordered]@{ s = $sourceName; n = "$($om['name'])"; e = "$($om['enabled'])"; f = $scopeJson })
    }

    # ターゲット属性ごとの実際の式
    $effective = [ordered]@{}
    $warnings = [System.Collections.Generic.List[string]]::new()
    $targets = @($objectMappings.Values | ForEach-Object { $_.Mappings.Keys }) | Sort-Object -Unique
    foreach ($t in $targets) {
        $parts = @(foreach ($s in $order) { if ($objectMappings[$s].Mappings.Contains($t)) { $objectMappings[$s].Mappings[$t] } })
        $distinct = @($parts | ForEach-Object { $_.Expression } | Sort-Object -Unique)
        if ($parts.Count -eq $order.Count -and $distinct.Count -eq 1) {
            $effective[$t] = $parts[0] | Select-Object *, @{ n = 'Merged'; e = { $false } }
            continue
        }
        # 式が違う、または片方にしかない: サービスは Coalesce でまとめる
        $expr = if ($parts.Count -eq 1) { $parts[0].Expression } else { 'Coalesce(' + (($parts | ForEach-Object { $_.Expression }) -join ', ') + ')' }
        $effective[$t] = [pscustomobject]@{
            Target           = $t
            Type             = if ($parts.Count -eq 1) { $parts[0].Type } else { 'Function' }
            Name             = if ($parts.Count -eq 1) { $parts[0].Name } else { 'Coalesce' }
            Expression       = $expr
            SourceJson       = if ($parts.Count -eq 1) { $parts[0].SourceJson } else { $null }
            Attributes       = @($parts | ForEach-Object { $_.Attributes } | Sort-Object -Unique)
            FlowType         = $parts[-1].FlowType
            FlowBehavior     = $parts[-1].FlowBehavior
            DefaultValue     = $parts[-1].DefaultValue
            MatchingPriority = ($parts | Measure-Object MatchingPriority -Maximum).Maximum
            Merged           = $true
        }
        $warnings.Add((Get-CssText "$t の式が、AD の user と inetOrgPerson のマッピングで違います（$(($order) -join '、')）。サービスは 2 つの式を Coalesce でまとめ、先の式に値があればその値を使うので、片方の式だけを変えても Entra の値が変わらないことがあります。ツールも、まとめた式で評価します: $expr" "The expression for $t differs between the AD user and inetOrgPerson mappings ($(($order) -join ', ')). The service combines the two expressions with Coalesce and uses the value of the first one if it has a value, so changing only one of them might not change the value in Entra. The tool also evaluates the combined expression: $expr"))
    }

    # ソース（AD）のオブジェクトの属性（式ビルダーの候補）。User 向けの object mapping のソースのオブジェクトの属性をまとめる
    $sourceAttributes = [ordered]@{}
    $sourceDir = "$($rule['sourceDirectoryName'])"
    if ($node['directories']) {
        foreach ($dir in $node['directories'].AsArray()) {
            if ("$($dir['name'])" -ne $sourceDir -or -not $dir['objects']) { continue }
            foreach ($obj in $dir['objects'].AsArray()) {
                if ($order -notcontains "$($obj['name'])" -or -not $obj['attributes']) { continue }
                foreach ($a in $obj['attributes'].AsArray()) {
                    $n = "$($a['name'])"
                    if (-not $n -or $sourceAttributes.Contains($n)) { continue }
                    $sourceAttributes[$n] = [pscustomobject]@{ Name = $n; Type = "$($a['type'])"; Multivalued = ("$($a['multivalued'])" -eq 'true') }
                }
            }
        }
    }

    [pscustomobject]@{
        Label           = $Label
        Kind            = $Kind
        Json            = $Json
        Version         = "$($node['version'])"
        SourceAttributes = @($sourceAttributes.Values | Sort-Object Name)
        ContainerFilter = $containers
        GroupFilter     = $groups
        ObjectMappings  = $objectMappings
        ScopeKey        = ([ordered]@{ c = @($containers); g = @($groups); o = @($scopeParts) } | ConvertTo-Json -Depth 5 -Compress)
        Effective       = $effective
        Warnings        = @($warnings)
    }
}

function Read-CssSchemaModel {
    <# ファイルからスキーマを読み、モデルにする #>
    param([Parameter(Mandatory)][string]$Path, [string]$Label, [ValidateSet('User', 'Group')][string]$Kind = 'User')
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    $model = ConvertTo-CssSchemaModel -Json ([System.IO.File]::ReadAllText($full)) -Label $(if ($Label) { $Label } else { Split-Path $full -Leaf }) -Kind $Kind
    $model | Add-Member -NotePropertyName Path -NotePropertyValue $full
    $model
}

function Get-CssJobSchemaJson {
    <# 同期ジョブの現行スキーマ（GET の本文そのまま） #>
    $res = Invoke-CssGraphRequest -Method GET -Path "$(Get-CssJobPath)/schema"
    Assert-CssGraphOk $res (Get-CssText 'スキーマの取得' 'Getting the schema')
    $res.Raw
}

function ConvertTo-CssPutBody {
    <# GET したスキーマから、PUT に送る本文を作る（先頭の @odata.* を外す） #>
    param([Parameter(Mandatory)][string]$Json)
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    foreach ($name in @($node.AsObject() | ForEach-Object { $_.Key })) {
        if ($name -like '*@odata.*') { $null = $node.AsObject().Remove($name) }
    }
    $node.ToJsonString()
}

function Get-CssAllMappingExpression {
    <# すべての object mapping の属性マッピングを「source→target.属性」をキーに式の表にする #>
    param([string]$Json)
    $map = @{}
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    foreach ($rule in $node['synchronizationRules'].AsArray()) {
        foreach ($om in $rule['objectMappings'].AsArray()) {
            foreach ($am in $om['attributeMappings'].AsArray()) {
                $key = "$($om['sourceObjectName'])→$($om['targetObjectName']).$($am['targetAttributeName'])"
                $map[$key] = if ($am['source']) { "$($am['source']['expression'])" } else { '' }
            }
        }
    }
    $map
}

function Compare-CssSchemaMappingText {
    <# 送ったスキーマと保存されたスキーマの式を比べ、違うものを返す（サービスによる書き換えの確認） #>
    param([Parameter(Mandatory)][string]$Expected, [Parameter(Mandatory)][string]$Actual)
    $e = Get-CssAllMappingExpression $Expected
    $a = Get-CssAllMappingExpression $Actual
    foreach ($k in @(@($e.Keys) + @($a.Keys) | Sort-Object -Unique)) {
        if ($e[$k] -cne $a[$k]) { [pscustomobject]@{ Mapping = $k; Sent = $e[$k]; Stored = $a[$k] } }
    }
}

function Edit-CssUserMappingNode {
    <#
    .SYNOPSIS
        スキーマの JsonNode で、User 向けの object mapping すべての TargetAttribute を同じ source にする。
        マッピングがなければ追加する。-Remove なら削除する。
    #>
    param(
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Node,
        [Parameter(Mandatory)][string]$TargetAttribute,
        [string]$SourceJson,
        [string]$FlowType,
        [string]$DefaultValue,
        [switch]$Remove,
        [ValidateSet('User', 'Group')][string]$Kind = 'User'
    )
    $rule = Get-CssUserRule $Node -Kind $Kind
    $targetObject = Get-CssKindTarget $Kind
    $changed = 0
    foreach ($om in $rule['objectMappings'].AsArray()) {
        if ("$($om['targetObjectName'])" -ne $targetObject) { continue }
        $list = $om['attributeMappings'].AsArray()
        $existing = $null
        foreach ($am in $list) { if ("$($am['targetAttributeName'])" -ceq $TargetAttribute) { $existing = $am; break } }
        if ($Remove) {
            if ($existing) { $null = $list.Remove($existing); $changed++ }
            continue
        }
        if (-not $existing) {
            $existing = [System.Text.Json.Nodes.JsonNode]::Parse((@{
                        defaultValue            = $null
                        exportMissingReferences = $false
                        flowBehavior            = 'FlowWhenChanged'
                        flowType                = 'Always'
                        matchingPriority        = 0
                        targetAttributeName     = $TargetAttribute
                        source                  = $null
                    } | ConvertTo-Json -Compress))
            $list.Add($existing)
        }
        $existing['source'] = [System.Text.Json.Nodes.JsonNode]::Parse($SourceJson)
        if ($FlowType) { $existing['flowType'] = [System.Text.Json.Nodes.JsonValue]::Create($FlowType) }
        if ($PSBoundParameters.ContainsKey('DefaultValue')) {
            $existing['defaultValue'] = if ($DefaultValue) { [System.Text.Json.Nodes.JsonValue]::Create($DefaultValue) } else { $null }
        }
        $changed++
    }
    $changed
}

function Compare-CssSchemaModel {
    <# 変更前と変更後のモデルを比べ、変わったマッピングとスコープの設定を返す #>
    param([Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After)
    $targets = @(@($Before.Effective.Keys) + @($After.Effective.Keys) | Sort-Object -Unique)
    foreach ($t in $targets) {
        $b = if ($Before.Effective.Contains($t)) { $Before.Effective[$t] } else { $null }
        $a = if ($After.Effective.Contains($t)) { $After.Effective[$t] } else { $null }
        $kind = if (-not $b) { 'Added' } elseif (-not $a) { 'Removed' }
        elseif ($b.Expression -cne $a.Expression) { 'ExpressionChanged' }
        elseif ($b.FlowType -ne $a.FlowType -or "$($b.DefaultValue)" -cne "$($a.DefaultValue)") { 'OptionChanged' }
        else { $null }
        if ($kind) {
            [pscustomobject]@{
                Kind     = 'Mapping'
                Change   = $kind
                Target   = $t
                Before   = if ($b) { $b.Expression } else { $null }
                After    = if ($a) { $a.Expression } else { $null }
                Detail   = if ($kind -eq 'OptionChanged') { Get-CssText "flowType $($b.FlowType)→$($a.FlowType)、defaultValue '$($b.DefaultValue)'→'$($a.DefaultValue)'" "flowType $($b.FlowType)→$($a.FlowType), defaultValue '$($b.DefaultValue)'→'$($a.DefaultValue)'" } else { $null }
            }
        }
    }
    $bc = ($Before.ContainerFilter | Sort-Object) -join '; '
    $ac = ($After.ContainerFilter | Sort-Object) -join '; '
    if ($bc -ne $ac) { [pscustomobject]@{ Kind = 'Scope'; Change = 'ContainerFilter'; Target = 'OU'; Before = $bc; After = $ac; Detail = $null } }
    $bg = ($Before.GroupFilter | Sort-Object) -join '; '
    $ag = ($After.GroupFilter | Sort-Object) -join '; '
    if ($bg -ne $ag) { [pscustomobject]@{ Kind = 'Scope'; Change = 'GroupFilter'; Target = 'Group'; Before = $bg; After = $ag; Detail = $null } }
    foreach ($s in @(@($Before.ObjectMappings.Keys) + @($After.ObjectMappings.Keys) | Sort-Object -Unique)) {
        $bo = if ($Before.ObjectMappings.Contains($s)) { $Before.ObjectMappings[$s] } else { $null }
        $ao = if ($After.ObjectMappings.Contains($s)) { $After.ObjectMappings[$s] } else { $null }
        $bf = if ($bo) { $bo.ScopeGroups | ConvertTo-Json -Depth 20 -Compress } else { '' }
        $af = if ($ao) { $ao.ScopeGroups | ConvertTo-Json -Depth 20 -Compress } else { '' }
        if ($bf -cne $af) { [pscustomobject]@{ Kind = 'Scope'; Change = 'ScopeFilter'; Target = $s; Before = $bf; After = $af; Detail = $null } }
        $be = if ($bo) { $bo.Enabled } else { $false }
        $ae = if ($ao) { $ao.Enabled } else { $false }
        if ($be -ne $ae) { [pscustomobject]@{ Kind = 'Scope'; Change = 'Enabled'; Target = $s; Before = "$be"; After = "$ae"; Detail = $null } }
    }
}

function Compare-CssSchemaJson {
    <#
        2 つのスキーマの JSON を比べ、変わったマッピングとスコープの設定を返す（ユーザーと、両方にあればグループ）。
        変更には ObjectType（User か Group）を付ける。OU とグループのスコープはルールに 1 つなので、ユーザーの分だけ返す
    #>
    param([Parameter(Mandatory)][string]$BeforeJson, [Parameter(Mandatory)][string]$AfterJson)
    foreach ($c in @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $BeforeJson) -After (ConvertTo-CssSchemaModel -Json $AfterJson))) {
        $c | Add-Member -NotePropertyName ObjectType -NotePropertyValue 'User' -PassThru
    }
    $gb = $null; $ga = $null
    try { $gb = ConvertTo-CssSchemaModel -Json $BeforeJson -Kind Group } catch { $gb = $null }
    try { $ga = ConvertTo-CssSchemaModel -Json $AfterJson -Kind Group } catch { $ga = $null }
    if (-not $gb -or -not $ga) { return }
    foreach ($c in @(Compare-CssSchemaModel -Before $gb -After $ga)) {
        if ($c.Change -in 'ContainerFilter', 'GroupFilter') { continue }
        $c | Add-Member -NotePropertyName ObjectType -NotePropertyValue 'Group' -PassThru
    }
}
