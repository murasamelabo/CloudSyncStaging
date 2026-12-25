function ConvertFrom-CssConnectSyncRule {
    <#
    .SYNOPSIS
        Entra Connect Sync の同期規則の書き出し（Synchronization Rules Editor の Export）から、Cloud Sync の移行ルール（スキーマの JSON）を作る。
        Creates Cloud Sync migration rules (a schema JSON) from Entra Connect Sync rules exported with the Synchronization Rules Editor.
    .DESCRIPTION
        書き出したスクリプト（.ps1）は実行しない。PowerShell の構文木で読み、New-ADSyncRule、Add-ADSyncAttributeFlowMapping、
        スコープの条件（ScopeCondition）だけを使う。変換するのは、標準でない（ImmutableTag が空の）有効な規則のうち、
        AD から受け取る規則（In from AD）と Entra に送る規則（Out to AAD）の、ユーザー（user と inetOrgPerson）とグループ。
          - 属性の流れ（Direct、Constant、Expression）は、Cloud Sync のマッピングの式にする。同じ属性を変える規則が複数あれば、
            Entra に送る規則、AD から受け取る規則の順に、それぞれ優先順位の高い規則から Coalesce(IIF(規則のスコープ, 式, ), 次の規則) と重ね、
            最後は元のスキーマの式（Connect の標準の規則に当たる）にする。
          - cloudFiltered を True か False にする規則は、スコープフィルター（inputFilterGroups）にする。元のスキーマのグループごとに条件を足す。
        変換できないもの（Cloud Sync にない関数、ISMEMBEROF、紐付けの条件、書き戻しなど）と、動きが違うことがあるものは、規則と行ごとに警告する。
        結果は、変換したスキーマの JSON と、規則と属性の流れごとの結果（.report.json）。Graph には書き込まない（式の解析に parseExpression を呼ぶだけ）。
        作ったスキーマは、Import-CssProposedSchema で変更後のスキーマに読み込むか、Invoke-CssDiff -BeforeSchemaPath <元のスキーマ> -AfterSchemaPath <作ったスキーマ> で差分を確かめる。
        The exported script (.ps1) is never run. It is read as a PowerShell syntax tree, and only New-ADSyncRule, Add-ADSyncAttributeFlowMapping,
        and scope conditions (ScopeCondition) are used. Enabled non-standard rules (empty ImmutableTag) that receive from AD (In from AD) or send to
        Entra (Out to AAD) are converted for users (user and inetOrgPerson) and groups.
          - Attribute flows (Direct, Constant, Expression) become Cloud Sync mapping expressions. When several rules change the same attribute,
            they are layered as Coalesce(IIF(rule scope, expression, ), next rule), rules that send to Entra first and then rules that receive from AD,
            each from the highest precedence, ending with the expression in the
            base schema (which corresponds to the Connect standard rules).
          - Rules that set cloudFiltered to True or False become scoping filters (inputFilterGroups). The conditions are added to each group in the base schema.
        Anything that cannot be converted (functions that Cloud Sync lacks, ISMEMBEROF, join conditions, writeback, and so on) and anything whose
        behavior can differ triggers a warning for each rule and line.
        The results are the converted schema JSON and a per-rule, per-flow result (.report.json). Nothing is written to Graph (only parseExpression is called to parse expressions).
        Import the schema as the proposed schema with Import-CssProposedSchema, or check the differences with Invoke-CssDiff -BeforeSchemaPath <base schema> -AfterSchemaPath <created schema>.
    .PARAMETER Path
        書き出したスクリプト（.ps1）か、それを入れたフォルダー。フォルダーなら直下の .ps1 をすべて読む。ワイルドカード（.\rules\*.ps1）も使える
        The exported script (.ps1), or a folder that contains them. For a folder, every .ps1 directly in it is read. Wildcards (.\rules\*.ps1) can also be used
    .PARAMETER SchemaPath
        元にする Cloud Sync のスキーマの JSON。省略すると、ステージング中なら変更後のスキーマ、そうでなければジョブの今のスキーマ
        The Cloud Sync schema JSON to start from. If omitted, the proposed schema while staging, or else the current schema of the job
    .PARAMETER OutputPath
        書き出すスキーマの JSON のパス。省略すると、作業フォルダーの connect-import に日時の名前で書き出す
        Path of the schema JSON to write. If omitted, it is written to connect-import in the workspace folder with a timestamped name
    .PARAMETER ObjectType
        変換するオブジェクトの種類（All、User、Group）
        Object types to convert (All, User, Group)
    .PARAMETER AdConnectorId
        AD のコネクタの ID（規則の -Connector）。規則の名前でどちらのコネクタか分からないときに使う
        Identifier of the AD connector (the -Connector of a rule). Use it when the rule names do not tell which connector a rule is for
    .PARAMETER EntraConnectorId
        Entra のコネクタの ID（規則の -Connector）
        Identifier of the Entra connector (the -Connector of a rule)
    .EXAMPLE
        ConvertFrom-CssConnectSyncRule -Path .\connect-rules -SchemaPath .\schema-job.json
    .EXAMPLE
        ConvertFrom-CssConnectSyncRule -Path .\rule-department.ps1 -ObjectType User -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string[]]$Path,
        [string]$SchemaPath,
        [string]$OutputPath,
        [ValidateSet('All', 'User', 'Group')][string]$ObjectType = 'All',
        [string[]]$AdConnectorId,
        [string[]]$EntraConnectorId,
        [string]$WorkspacePath
    )
    # 読むファイル
    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $Path) {
        # ワイルドカード（.\rules\*.ps1）も受け付ける。そのままの名前のファイルかフォルダーがあれば、そちらを使う
        $resolved = if (-not (Test-Path -LiteralPath $p) -and [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($p)) { @(Resolve-Path -Path $p -ErrorAction Stop) }
        else { @(Resolve-Path -LiteralPath $p -ErrorAction Stop) }
        $cands = @(foreach ($rp in $resolved) {
                $full = $rp.ProviderPath
                if (Test-Path -LiteralPath $full -PathType Container) { Get-ChildItem -LiteralPath $full -File | Sort-Object Name | ForEach-Object { $_.FullName } } else { $full }
            })
        foreach ($f in $cands) {
            $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
            if ($ext -eq '.ps1') { $files.Add($f) }
            elseif ($ext -eq '.json') {
                Write-Warning (Get-CssText "JSON（$(Split-Path $f -Leaf)）は読みません。Get-ADSyncServerConfiguration の JSON の形は公開されていないため、Synchronization Rules Editor の Export で書き出したスクリプト（.ps1）を使ってください" "The JSON file ($(Split-Path $f -Leaf)) is not read. The JSON format of Get-ADSyncServerConfiguration is not documented, so use the script (.ps1) exported with the Export button of the Synchronization Rules Editor")
            }
            elseif (-not (Test-Path -LiteralPath $p -PathType Container)) { Write-Warning (Get-CssText "$(Split-Path $f -Leaf) は .ps1 ではないので読みません" "$(Split-Path $f -Leaf) is not a .ps1 file, so it is not read") }
        }
    }
    if (-not $files.Count) { throw (Get-CssText '読むスクリプト（.ps1）がありません' 'There is no script (.ps1) to read') }

    $rules = [System.Collections.Generic.List[object]]::new()
    $fileNotes = [System.Collections.Generic.List[object]]::new()
    foreach ($f in $files) {
        $r = Read-CssConnectRuleFile -Path $f
        foreach ($n in $r.Notes) { Write-Warning $n; $fileNotes.Add([pscustomobject]@{ File = (Split-Path $f -Leaf); Note = $n }) }
        foreach ($x in $r.Rules) { $rules.Add($x) }
        foreach ($x in @($r.Rules | Where-Object { -not $_.Added })) {
            $n = Get-CssText "規則「$($x.Name)」（$(Split-Path $f -Leaf) の $($x.Line) 行目）は Add-ADSyncRule で追加していません（変換はします）" "The rule `"$($x.Name)`" (line $($x.Line) of $(Split-Path $f -Leaf)) is not added with Add-ADSyncRule (it is converted anyway)"
            Write-Verbose $n
        }
    }
    if (-not $rules.Count) { throw (Get-CssText 'New-ADSyncRule の規則が見つかりません。Synchronization Rules Editor の Export で書き出したスクリプトを指定してください' 'No New-ADSyncRule rules were found. Specify a script exported with the Export button of the Synchronization Rules Editor') }

    # 元にするスキーマ
    $basePath = $null
    if ($SchemaPath) {
        $basePath = (Resolve-Path -LiteralPath $SchemaPath -ErrorAction Stop).ProviderPath
        $json = [System.IO.File]::ReadAllText($basePath)
    }
    else {
        $state = Get-CssStagingStateFile $WorkspacePath
        if ($state -and $state.Status -eq 'Staging' -and $state.ProposedSchemaPath -and (Test-Path -LiteralPath $state.ProposedSchemaPath)) {
            $basePath = $state.ProposedSchemaPath
            $json = [System.IO.File]::ReadAllText($basePath)
            Write-Host (Get-CssText "変更後のスキーマ（$basePath）を元にします" "Starting from the proposed schema ($basePath)")
        }
        elseif ($script:CssConnection) {
            $json = Get-CssJobSchemaJson
            Write-Host (Get-CssText 'ジョブの今のスキーマを元にします' 'Starting from the current schema of the job')
        }
        else { throw (Get-CssText '-SchemaPath を指定するか、Connect-CssGraph でサインインしてください（元にする Cloud Sync のスキーマが要ります）' 'Specify -SchemaPath or sign in with Connect-CssGraph (a Cloud Sync schema to start from is needed)') }
    }

    $plan = Get-CssConnectConversionPlan -Rules $rules.ToArray() -SchemaJson $json -AdConnectorId $AdConnectorId -EntraConnectorId $EntraConnectorId -ObjectType $ObjectType
    # 書き出す先
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    if ($OutputPath) { $outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) }
    else { $outPath = Join-Path (Join-Path (Resolve-CssWorkspace $WorkspacePath) 'connect-import') "schema-connect-$stamp.json" }
    $outDir = Split-Path $outPath -Parent
    $reportPath = [System.IO.Path]::ChangeExtension($outPath, $null).TrimEnd('.') + '.report.json'

    $newJson = $null
    $schemaWritten = $false
    $reportWritten = $false
    $needParse = @($plan.Mappings | Where-Object { -not (Test-CssConnectLocalExpression $_.Expression) })
    if (-not @($plan.Mappings).Count -and -not @($plan.Scopes).Count) {
        Write-Warning (Get-CssText '変換したものがないので、スキーマは書き出しません（結果だけを書き出します）' 'Nothing was converted, so no schema is written (only the results are written)')
    }
    elseif ($needParse.Count -and -not $script:CssConnection) {
        Write-Warning (Get-CssText "式 $($needParse.Count) 個をスキーマに入れるには parseExpression が要ります。Connect-CssGraph でサインインしてから、もう一度実行してください（結果だけを書き出します）" "$($needParse.Count) expressions need parseExpression to be put into the schema. Sign in with Connect-CssGraph and run this again (only the results are written)")
    }
    else {
        # parseExpression が受け付けない式は、その属性の流れを「変換できない」にして、スキーマに入れない
        $set = Set-CssConnectPlanSchema -SchemaJson $json -Plan $plan
        if ($set.Changed) {
            $newJson = $set.Json
            foreach ($k in @(@($plan.Mappings) + @($plan.Scopes) | ForEach-Object { $_.Kind } | Select-Object -Unique)) {
                $m = ConvertTo-CssSchemaModel -Json $newJson -Kind $k
                foreach ($w in $m.Warnings) { Write-Warning $w }
            }
        }
        else { Write-Warning (Get-CssText '変換した式を parseExpression がどれも受け付けないので、スキーマは書き出しません（結果だけを書き出します）' 'parseExpression accepts none of the converted expressions, so no schema is written (only the results are written)') }
    }
    $items = @($plan.Items)
    foreach ($it in $items | Where-Object { $_.Status -in 'NotConverted', 'Approximate' }) {
        $where = "$($it.Rule)（$($it.File):$($it.Line)）"
        $what = if ($it.Destination) { " $($it.Destination)" } else { '' }
        $head = if ($it.Status -eq 'NotConverted') { Get-CssText '変換できません' 'Not converted' } else { Get-CssText '動きが違うことがあります' 'Behavior can differ' }
        Write-Warning ("$head`: $where$what`: " + (@($it.Notes) -join ' / '))
    }
    $count = { param($s) @($items | Where-Object { $_.Status -eq $s -and $_.Kind -in 'Flow', 'Scope' }).Count }
    $skippedRules = @($items | Where-Object { $_.Kind -eq 'Rule' -and $_.Status -eq 'Skipped' }).Count
    $ngRules = @($items | Where-Object { $_.Kind -eq 'Rule' -and $_.Status -eq 'NotConverted' }).Count
    Write-Host (Get-CssText "規則 $($rules.Count) 個（変換しない規則 $skippedRules 個、変換できない規則 $ngRules 個）。属性の流れとスコープ: 変換 $(& $count 'Converted')、動きが違うことがある $(& $count 'Approximate')、変換できない $(& $count 'NotConverted')、変換しない $(& $count 'Skipped')。マッピング $(@($plan.Mappings).Count) 個、スコープ $(@($plan.Scopes).Count) 個を変えます" "$($rules.Count) rules ($skippedRules skipped, $ngRules not convertible). Attribute flows and scope: $(& $count 'Converted') converted, $(& $count 'Approximate') whose behavior can differ, $(& $count 'NotConverted') not convertible, $(& $count 'Skipped') skipped. Changes $(@($plan.Mappings).Count) mappings and $(@($plan.Scopes).Count) scopes")


    $report = [ordered]@{
        Created        = (Get-Date).ToString('o')
        Files          = @($files | ForEach-Object { Split-Path $_ -Leaf })
        BaseSchemaPath = $basePath
        SchemaPath     = $(if ($newJson) { $outPath } else { $null })
        ObjectType     = $ObjectType
        FileNotes      = @($fileNotes)
        Mappings       = @($plan.Mappings)
        Scopes         = @($plan.Scopes | Select-Object Kind, SourceObject, Before, After, Added, Rules)
        Items          = $items
    }
    $what = Get-CssText 'Connect の規則から作ったスキーマと結果を書き出す' 'Write the schema created from the Connect rules and the results'
    if ($PSCmdlet.ShouldProcess($outDir, $what)) {
        $null = New-Item -ItemType Directory -Force -Path $outDir
        if (-not $basePath) {
            $basePath = Join-Path $outDir "schema-connect-$stamp-base.json"
            [System.IO.File]::WriteAllText($basePath, $json)
            $report.BaseSchemaPath = $basePath
        }
        if ($newJson) { [System.IO.File]::WriteAllText($outPath, $newJson); $schemaWritten = $true }
        [System.IO.File]::WriteAllText($reportPath, ($report | ConvertTo-Json -Depth 12))
        $reportWritten = $true
        if ($schemaWritten) { Write-Host (Get-CssText "スキーマを書き出しました: $outPath" "Wrote the schema: $outPath") }
        Write-Host (Get-CssText "結果を書き出しました: $reportPath" "Wrote the results: $reportPath")
        if ($schemaWritten) {
            $st = Get-CssStagingStateFile $WorkspacePath
            if ($st -and $st.Status -eq 'Staging') {
                Write-Host (Get-CssText "次に: Import-CssProposedSchema -Path `"$outPath`" で変更後のスキーマに読み込み、Invoke-CssDiff で差分を確かめます" "Next: import it as the proposed schema with Import-CssProposedSchema -Path `"$outPath`", and check the differences with Invoke-CssDiff")
            }
            else {
                Write-Host (Get-CssText "次に: Invoke-CssDiff -BeforeSchemaPath `"$basePath`" -AfterSchemaPath `"$outPath`" で差分を確かめます（-Migration で移行前の突き合わせ）" "Next: check the differences with Invoke-CssDiff -BeforeSchemaPath `"$basePath`" -AfterSchemaPath `"$outPath`" (-Migration for the pre-migration check)")
            }
        }
    }
    [pscustomobject]@{
        SchemaPath     = $(if ($schemaWritten) { $outPath } else { $null })
        ReportPath     = $(if ($reportWritten) { $reportPath } else { $null })
        BaseSchemaPath = $basePath
        Items          = $items
        Mappings       = @($plan.Mappings)
        Scopes         = @($plan.Scopes)
    }
}
