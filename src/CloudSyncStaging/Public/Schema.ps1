function Save-CssJobSchema {
    <# 同期ジョブの現行スキーマを GET してファイルに保存する（読み取りだけ）。保存したパスを返す #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $dir = Split-Path $full -Parent
    if ($dir) { $null = New-Item -ItemType Directory -Force -Path $dir }
    [System.IO.File]::WriteAllText($full, (Get-CssJobSchemaJson))
    $full
}

function Resolve-CssSchemaPathArgument {
    <# -SchemaPath が省略されたときは、作業フォルダーの schema-proposed.json #>
    param([string]$SchemaPath, [string]$WorkspacePath)
    if ($SchemaPath) { return (Resolve-Path -LiteralPath $SchemaPath).ProviderPath }
    $state = Get-CssStagingStateFile $WorkspacePath
    if ($state -and $state.ProposedSchemaPath -and (Test-Path -LiteralPath $state.ProposedSchemaPath)) { return $state.ProposedSchemaPath }
    throw '-SchemaPath を指定してください（作業フォルダーに schema-proposed.json がありません。Start-CssStaging で作られます）'
}

function Get-CssUserMapping {
    <#
    .SYNOPSIS
        スキーマのユーザーのマッピング（ターゲット属性ごとの実際の式）を一覧にする。
        users と inetOrgPersons の式が違うものは、サービスと同じく Coalesce でまとめた式を出し、Merged を true にする。
    .PARAMETER Target
        ターゲット属性の名前（ワイルドカード可）
    #>
    [CmdletBinding()]
    param([string]$SchemaPath, [string]$WorkspacePath, [string]$Target = '*')
    $path = Resolve-CssSchemaPathArgument $SchemaPath $WorkspacePath
    $model = Read-CssSchemaModel -Path $path
    foreach ($w in $model.Warnings) { Write-Warning $w }
    $model.Effective.Values | Where-Object { $_.Target -like $Target } |
    Select-Object Target, Expression, Type, Merged, FlowType, MatchingPriority, DefaultValue, @{ n = 'Attributes'; e = { $_.Attributes -join ', ' } }
}

function ConvertTo-CssMappingSourceJson {
    <#
    .SYNOPSIS
        式から、マッピングの source（attributeMappingSource）の JSON を作る。
        [属性] だけの式と、変数だけの式はローカルで作り、それ以外は parseExpression で解析する。
        %DomainFQDN% などの変数は parseExpression が受け付けないので、仮の文字列にして解析し、結果を変数に戻す。
    #>
    param([Parameter(Mandatory)][string]$Expression)
    $e = $Expression.Trim()
    if ($e -match '^\[([^\[\]]+)\]$') {
        return ([ordered]@{ expression = $e; name = $Matches[1]; type = 'Attribute'; parameters = @() } | ConvertTo-Json -Compress)
    }
    if ($e -match '^%([A-Za-z]+)%$' -and $Matches[1] -in $script:CssExpressionVariables) {
        return ([ordered]@{ expression = $e; name = $e; type = 'Constant'; parameters = @() } | ConvertTo-Json -Compress)
    }
    $placeholders = @{}
    foreach ($name in $script:CssExpressionVariables) {
        if ($e -match "%$name%") {
            $ph = "__CSS_VAR_${name}__"
            $placeholders[$ph] = "%$name%"
            $e = $e -replace "%$name%", "`"$ph`""
        }
    }
    $body = [ordered]@{ expression = $e; targetAttributeDefinition = $null; testInputObject = [ordered]@{ definition = $null; properties = @() } } | ConvertTo-Json -Depth 5 -Compress
    $res = Invoke-CssGraphRequest -Method POST -Path (Get-CssParseExpressionPath) -Body $body
    Assert-CssGraphOk $res 'parseExpression'
    if (-not $res.Body.parsingSucceeded) {
        $msg = if ($res.Body.error) { "$($res.Body.error.code): $($res.Body.error.message)" } else { '理由なし' }
        throw "式を解析できません: $msg"
    }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($res.Raw)['parsedExpression']
    if ($placeholders.Count) {
        $stack = [System.Collections.Generic.Stack[System.Text.Json.Nodes.JsonNode]]::new()
        $stack.Push($node)
        while ($stack.Count) {
            $n = $stack.Pop()
            foreach ($ph in $placeholders.Keys) {
                $var = $placeholders[$ph]
                $expr = "$($n['expression'])"
                if ($expr.Contains($ph)) { $n['expression'] = [System.Text.Json.Nodes.JsonValue]::Create($expr.Replace("`"$ph`"", $var).Replace($ph, $var)) }
                if ("$($n['type'])" -eq 'Constant' -and "$($n['name'])" -eq $ph) { $n['name'] = [System.Text.Json.Nodes.JsonValue]::Create($var) }
            }
            if ($n['parameters']) { foreach ($p in $n['parameters'].AsArray()) { if ($p -and $p['value']) { $stack.Push($p['value']) } } }
        }
    }
    $node.ToJsonString()
}

function Set-CssUserMapping {
    <#
    .SYNOPSIS
        スキーマのファイル（既定は作業フォルダーの schema-proposed.json）で、ユーザーのマッピングを変える。Graph には書き込まない。
    .DESCRIPTION
        Entra のユーザーを作る object mapping は 2 つ（users と inetOrgPersons）あるので、両方を同じ式にする。
        片方だけ変えると、サービスが Coalesce(inetOrgPersons 側, users 側) にまとめ、元の値が優先される（2026-12-18 Zava で確認）。
        式の解析に parseExpression を使うので、[属性] だけの式と変数だけの式を除き、Connect-CssGraph が要る。
    .EXAMPLE
        Set-CssUserMapping -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
    .EXAMPLE
        Set-CssUserMapping -TargetAttribute ExtensionAttribute15 -Remove
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Expression')]
    param(
        [Parameter(Mandatory)][string]$TargetAttribute,
        [Parameter(Mandatory, ParameterSetName = 'Expression')][string]$Expression,
        [Parameter(Mandatory, ParameterSetName = 'SourceJson')][string]$SourceJson,
        [Parameter(Mandatory, ParameterSetName = 'Remove')][switch]$Remove,
        [Parameter(ParameterSetName = 'Expression')][Parameter(ParameterSetName = 'SourceJson')]
        [ValidateSet('Always', 'ObjectAddOnly')][string]$FlowType,
        [Parameter(ParameterSetName = 'Expression')][Parameter(ParameterSetName = 'SourceJson')]
        [AllowEmptyString()][string]$DefaultValue,
        [string]$SchemaPath,
        [string]$WorkspacePath
    )
    $path = Resolve-CssSchemaPathArgument $SchemaPath $WorkspacePath
    $json = [System.IO.File]::ReadAllText($path)
    $before = ConvertTo-CssSchemaModel -Json $json
    $old = if ($before.Effective.Contains($TargetAttribute)) { $before.Effective[$TargetAttribute].Expression } else { '（なし）' }
    if ($PSCmdlet.ParameterSetName -eq 'Expression') { $SourceJson = ConvertTo-CssMappingSourceJson $Expression }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($json)
    $p = @{ Node = $node; TargetAttribute = $TargetAttribute }
    if ($Remove) { $p.Remove = $true } else { $p.SourceJson = $SourceJson }
    if ($FlowType) { $p.FlowType = $FlowType }
    if ($PSBoundParameters.ContainsKey('DefaultValue')) { $p.DefaultValue = $DefaultValue }
    $count = Edit-CssUserMappingNode @p
    if ($count -eq 0) { throw "$TargetAttribute のマッピングがありません" }
    $newJson = $node.ToJsonString()
    $after = ConvertTo-CssSchemaModel -Json $newJson
    $new = if ($after.Effective.Contains($TargetAttribute)) { $after.Effective[$TargetAttribute].Expression } else { '（削除）' }
    if (-not $PSCmdlet.ShouldProcess($path, "$TargetAttribute を「$old」から「$new」に変更（User 向けの object mapping $count 件）")) { return }
    [System.IO.File]::WriteAllText($path, $newJson)
    [pscustomobject]@{ SchemaPath = $path; Target = $TargetAttribute; Before = $old; After = $new; ObjectMappings = $count }
}

function Compare-CssSchema {
    <#
    .SYNOPSIS
        変更前と変更後のスキーマで、変わったマッピングとスコープの設定を一覧にする。
        省略すると、作業フォルダーの退避したスキーマと、変更後のスキーマ（schema-proposed.json か、ジョブの現行スキーマ）を比べる。
    #>
    [CmdletBinding()]
    param([string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath)
    if (-not $BeforeSchemaPath -or -not $AfterSchemaPath) {
        $r = Resolve-CssStagingSchema $WorkspacePath
        if (-not $BeforeSchemaPath) { $BeforeSchemaPath = $r.Before }
        if (-not $AfterSchemaPath) { $AfterSchemaPath = $r.After }
    }
    $b = Read-CssSchemaModel -Path $BeforeSchemaPath -Label 'before'
    $a = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after'
    foreach ($w in $a.Warnings) { Write-Warning "変更後: $w" }
    Compare-CssSchemaModel -Before $b -After $a
}
