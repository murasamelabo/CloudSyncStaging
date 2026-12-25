function Save-CssJobSchema {
    <#
    .SYNOPSIS
        同期ジョブの現行スキーマを GET してファイルに保存する（読み取りだけ）。保存したパスを返す
        Gets the current schema of the sync job and saves it to a file (read only). Returns the saved path.
    #>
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
    throw (Get-CssText '-SchemaPath を指定してください（作業フォルダーに schema-proposed.json がありません。Start-CssStaging で作られます）' 'Specify -SchemaPath (the workspace folder has no schema-proposed.json; Start-CssStaging creates it)')
}

function Get-CssUserMapping {
    <#
    .SYNOPSIS
        スキーマのユーザーのマッピング（ターゲット属性ごとの実際の式）を一覧にする。
        users と inetOrgPersons の式が違うものは、サービスと同じく Coalesce でまとめた式を出し、Merged を true にする。
        Lists the user mappings in the schema (the effective expression for each target attribute).
        If the users and inetOrgPersons expressions differ, it shows the expression combined with Coalesce, as the service does, and sets Merged to true.
        -ObjectType Group で、グループのマッピング（ターゲットが Group の object mapping）を一覧にする。
        With -ObjectType Group, lists the group mappings (the object mapping whose target is Group).
    .PARAMETER Target
        ターゲット属性の名前（ワイルドカード可）
        Name of the target attribute (wildcards allowed)
    #>
    [CmdletBinding()]
    param([string]$SchemaPath, [string]$WorkspacePath, [string]$Target = '*', [ValidateSet('User', 'Group')][string]$ObjectType = 'User')
    $path = Resolve-CssSchemaPathArgument $SchemaPath $WorkspacePath
    $model = Read-CssSchemaModel -Path $path -Kind $ObjectType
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
        source の expression は parseExpression が返した文字列のまま（省略した引数を空の引数にし、比べる数を文字列にした形。
        InStr([a], "b")>0 は Instr([a], "b", , )>"0"。2026-12-20 Zava で確認）。ポータルで保存したときと同じ形にする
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
        $msg = if ($res.Body.error) { "$($res.Body.error.code): $($res.Body.error.message)" } else { Get-CssText '理由なし' 'no reason given' }
        throw (Get-CssText "式を解析できません: $msg" "Cannot parse the expression: $msg")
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
        Changes a user mapping in a schema file (by default, schema-proposed.json in the workspace folder). Nothing is written to Graph.
    .DESCRIPTION
        Entra のユーザーを作る object mapping は 2 つ（users と inetOrgPersons）あるので、両方を同じ式にする。
        片方だけ変えると、サービスが Coalesce(inetOrgPersons 側, users 側) にまとめ、元の値が優先される（2026-12-18 Zava で確認）。
        式の解析に parseExpression を使うので、[属性] だけの式と変数だけの式を除き、Connect-CssGraph が要る。
        Two object mappings create Entra users (users and inetOrgPersons), so both get the same expression.
        If only one changes, the service combines them as Coalesce(inetOrgPersons, users), and the original value wins (verified in Zava on 2026-12-18).
        Expressions are parsed with parseExpression, so Connect-CssGraph is required, except for expressions that are only an [attribute] or only a variable.
        -ObjectType Group で、グループのマッピング（ターゲットが Group の object mapping）を変える。
        With -ObjectType Group, changes a group mapping (in the object mapping whose target is Group).
    .EXAMPLE
        Set-CssUserMapping -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
    .EXAMPLE
        Set-CssUserMapping -ObjectType Group -TargetAttribute Description -Expression 'Left(Trim([description]), 256)'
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
        [string]$WorkspacePath,
        [ValidateSet('User', 'Group')][string]$ObjectType = 'User'
    )
    $path = Resolve-CssSchemaPathArgument $SchemaPath $WorkspacePath
    $json = [System.IO.File]::ReadAllText($path)
    $before = ConvertTo-CssSchemaModel -Json $json -Kind $ObjectType
    $old = if ($before.Effective.Contains($TargetAttribute)) { $before.Effective[$TargetAttribute].Expression } else { Get-CssText '（なし）' '(none)' }
    if ($PSCmdlet.ParameterSetName -eq 'Expression') { $SourceJson = ConvertTo-CssMappingSourceJson $Expression }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($json)
    $p = @{ Node = $node; TargetAttribute = $TargetAttribute; Kind = $ObjectType }
    if ($Remove) { $p.Remove = $true } else { $p.SourceJson = $SourceJson }
    if ($FlowType) { $p.FlowType = $FlowType }
    if ($PSBoundParameters.ContainsKey('DefaultValue')) { $p.DefaultValue = $DefaultValue }
    $count = Edit-CssUserMappingNode @p
    if ($count -eq 0) { throw (Get-CssText "$TargetAttribute のマッピングがありません" "There is no mapping for $TargetAttribute") }
    $newJson = $node.ToJsonString()
    $after = ConvertTo-CssSchemaModel -Json $newJson -Kind $ObjectType
    $new = if ($after.Effective.Contains($TargetAttribute)) { $after.Effective[$TargetAttribute].Expression } else { Get-CssText '（削除）' '(removed)' }
    $what = if ($ObjectType -eq 'Group') { Get-CssText "グループの $TargetAttribute を「$old」から「$new」に変更（AD の group のマッピング、$count 件。同期ジョブには書き込まない）" "Change the group's $TargetAttribute from `"$old`" to `"$new`" (the AD group mapping, $count in total; nothing is written to the sync job)" }
    else { Get-CssText "$TargetAttribute を「$old」から「$new」に変更（AD の user と inetOrgPerson の両方のマッピング、$count 件。同期ジョブには書き込まない）" "Change $TargetAttribute from `"$old`" to `"$new`" (both the AD user and inetOrgPerson mappings, $count in total; nothing is written to the sync job)" }
    if (-not $PSCmdlet.ShouldProcess($path, $what)) { return }
    [System.IO.File]::WriteAllText($path, $newJson)
    [pscustomobject]@{ SchemaPath = $path; ObjectType = $ObjectType; Target = $TargetAttribute; Before = $old; After = $new; ObjectMappings = $count }
}

function Compare-CssSchema {
    <#
    .SYNOPSIS
        変更前と変更後のスキーマで、変わったマッピングとスコープの設定を一覧にする。
        省略すると、作業フォルダーの退避したスキーマと、変更後のスキーマ（schema-proposed.json か、ジョブの現行スキーマ）を比べる。
        Lists the mappings and scope settings that differ between the before and after schemas.
        If you omit them, it compares the schema backed up in the workspace folder with the after schema (schema-proposed.json or the current schema of the job).
        両方のスキーマにグループの object mapping があれば、グループの変更も返す（ObjectType が Group）。
        If both schemas have an object mapping for groups, group changes are returned too (ObjectType is Group).
    #>
    [CmdletBinding()]
    param([string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath)
    if (-not $BeforeSchemaPath -or -not $AfterSchemaPath) {
        $r = Resolve-CssStagingSchema $WorkspacePath
        if (-not $BeforeSchemaPath) { $BeforeSchemaPath = $r.Before }
        if (-not $AfterSchemaPath) { $AfterSchemaPath = $r.After }
    }
    $a = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after'
    foreach ($w in $a.Warnings) { Write-Warning (Get-CssText "変更後: $w" "After: $w") }
    Compare-CssSchemaJson -BeforeJson ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $BeforeSchemaPath).ProviderPath)) -AfterJson ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $AfterSchemaPath).ProviderPath))
}

function Import-CssProposedSchema {
    <#
    .SYNOPSIS
        スキーマの JSON を、変更後のスキーマ（作業フォルダーの schema-proposed.json）として読み込む。Graph には書き込まない。
        Imports a schema JSON as the proposed (after) schema (schema-proposed.json in the workspace folder). Nothing is written to Graph.
    .DESCRIPTION
        ステージング中だけ使える。読み込む前に、今の schema-proposed.json を作業フォルダーの backups に退避する。
        ジョブのスキーマ（GET の応答）か、それを編集したものを渡す。User 向けの object mapping がないものと、
        ソースのディレクトリ（AD のドメイン）がステージング開始時のスキーマと違うものは読み込まない。
        -FromJob では、ジョブの現行スキーマ（ステージング中にポータルで編集したもの）を読み込む。読み込んだ後も Set-CssUserMapping や
        Web UI の式エディターで続けて編集できる。反映（Publish-CssStaging）のときは、読み込んだ後にジョブのスキーマが変わっていなければ書き込む。
        users と inetOrgPersons で式が違うマッピングは警告する（サービスは Coalesce でまとめる）。
        Works only while staging. Before importing, it backs up the current schema-proposed.json to backups in the workspace folder.
        Pass the schema of the job (the GET response) or an edited copy of it. A schema without an object mapping for User,
        or whose source directory (the AD domain) differs from the schema at the start of staging, is not imported.
        -FromJob imports the current schema of the job (edited in the portal during staging). After importing, you can keep editing with Set-CssUserMapping or
        the Expression editor in the Web UI. On publish (Publish-CssStaging), it is written only if the schema of the job has not changed since the import.
        Mappings whose expressions differ between users and inetOrgPersons trigger a warning (the service combines them with Coalesce).
    .EXAMPLE
        Import-CssProposedSchema -Path .\schema-edited.json
    .EXAMPLE
        Import-CssProposedSchema -FromJob
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path', Position = 0)][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Job')][switch]$FromJob,
        [string]$WorkspacePath
    )
    $state = Get-CssStagingStateFile $WorkspacePath
    if (-not $state -or $state.Status -ne 'Staging') { throw (Get-CssText 'ステージング中ではありません。先に Start-CssStaging を実行してください' 'Staging is not in progress. Run Start-CssStaging first') }
    if ($script:CssConnection) { Assert-CssStateForJob $state }
    $live = $null
    if ($FromJob) {
        if (-not $script:CssConnection) { throw (Get-CssText '先に Connect-CssGraph でサインインしてください' 'Sign in with Connect-CssGraph first') }
        $live = Save-CssSchemaFile -WorkspacePath $WorkspacePath -Label 'live-import'
        $json = [System.IO.File]::ReadAllText($live)
        $source = 'job'
    }
    else {
        $full = (Resolve-Path -LiteralPath $Path).ProviderPath
        $json = [System.IO.File]::ReadAllText($full)
        $source = "file: $full"
    }
    $plan = Test-CssProposedSchemaImport -State $state -Json $json
    foreach ($w in $plan.Warnings) { Write-Warning $w }
    if ($plan.SameAsProposed -and -not $FromJob) { Write-Host (Get-CssText '今の schema-proposed.json と同じです（読み込みません）' 'Same as the current schema-proposed.json (not imported)'); return }
    $what = if ($plan.Same) { Get-CssText 'ステージング開始時と同じスキーマ' 'the same schema as at the start of staging' } else { Get-CssText "ステージング開始時からの変更 $($plan.Changes.Count) 件" "$($plan.Changes.Count) changes since the start of staging" }
    if (-not $PSCmdlet.ShouldProcess($state.ProposedSchemaPath, (Get-CssText "変更後のスキーマとして読み込む（$what）" "Import as the proposed schema ($what)"))) { return }
    $r = Save-CssProposedSchemaImport -State $state -Json $plan.Json -WorkspacePath $WorkspacePath -Source $source -LiveSnapshotPath $live
    if ($r.Backup) { Write-Host (Get-CssText "前の schema-proposed.json を退避しました: $($r.Backup)" "Backed up the previous schema-proposed.json: $($r.Backup)") }
    Write-Host (Get-CssText "変更後のスキーマを読み込みました: $($r.SchemaPath)" "Imported the proposed schema: $($r.SchemaPath)")
    [pscustomobject]@{ SchemaPath = $r.SchemaPath; Source = $source; Backup = $r.Backup; Changes = @($plan.Changes); Warnings = @($plan.Warnings) }
}
