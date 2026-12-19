# ステージングの作業フォルダーと同期の制御
#
# 作業フォルダー（既定は現在のフォルダーの staging）
#   state.json                ステージングの状態（ジョブ、開始・停止の時刻、退避したスキーマのパス）。秘密情報は入れない
#   schema-baseline-*.json    ステージング開始時に退避した現行スキーマ（取り消しで戻す先）
#   schema-proposed.json      変更後のスキーマ（Set-CssUserMapping で編集する）
#   backups/                  PUT の直前に退避したスキーマ
#   cache/parse-cache.json    parseExpression の結果のキャッシュ
#   reports/                  差分の JSON と CSV

function Resolve-CssWorkspace {
    param([string]$WorkspacePath, [switch]$Create)
    if (-not $WorkspacePath) { $WorkspacePath = Join-Path (Get-Location).ProviderPath 'staging' }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkspacePath)
    if ($Create) { $null = New-Item -ItemType Directory -Force -Path $full }
    $full
}

function Get-CssStagingStateFile {
    param([string]$WorkspacePath)
    $path = Join-Path (Resolve-CssWorkspace $WorkspacePath) 'state.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -DateKind String
}

function Save-CssStagingStateFile {
    param($State, [string]$WorkspacePath)
    $dir = Resolve-CssWorkspace $WorkspacePath -Create
    $State | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $dir 'state.json') -Encoding utf8
}

function Add-CssStagingHistory {
    param($State, [string]$Action, [string]$Detail)
    $State.History = @(@($State.History) + [pscustomobject]@{ At = (Get-Date).ToString('o'); Action = $Action; Detail = $Detail })
}

function Set-CssStagingPausedAt {
    <#
        ツールで同期ジョブを止めた・動かしたことを状態ファイルに残す（停止からの経過時間を出すため）。
        止めたら PausedAt を今の時刻にし、動かしたら空にする。このジョブの状態ファイルがなければ何もしない
    #>
    param([string]$WorkspacePath, [Parameter(Mandatory)][bool]$Paused, [string]$Action)
    $state = $null
    try { $state = Get-CssStagingStateFile $WorkspacePath } catch { return }
    if (-not $state -or $state.JobId -ne $script:CssConnection.JobId) { return }
    $state.PausedAt = if ($Paused) { (Get-Date).ToString('o') } else { $null }
    if ($Action) { Add-CssStagingHistory $state $Action '' }
    Save-CssStagingStateFile $state $WorkspacePath
}

function Save-CssSchemaFile {
    <# ジョブの現行スキーマを GET し、作業フォルダーに保存する。保存したパスを返す #>
    param([string]$WorkspacePath, [string]$Label, [string]$SubFolder)
    $dir = Resolve-CssWorkspace $WorkspacePath -Create
    if ($SubFolder) { $dir = Join-Path $dir $SubFolder; $null = New-Item -ItemType Directory -Force -Path $dir }
    $raw = Get-CssJobSchemaJson
    $path = Join-Path $dir ('schema-{0:yyyyMMdd-HHmmss}-{1}.json' -f (Get-Date), $Label)
    [System.IO.File]::WriteAllText($path, $raw)
    $path
}

function Test-CssSchemaSame {
    <#
        2 つのスキーマ（JSON の文字列）が、version と @odata.* を除いて同じか。
        スキーマを PUT すると、先頭の version と directories の各 version が変わる（2026-12-18 Zava で確認）
    #>
    param([string]$A, [string]$B)
    $na = [System.Text.Json.Nodes.JsonNode]::Parse((ConvertTo-CssPutBody $A))
    $nb = [System.Text.Json.Nodes.JsonNode]::Parse((ConvertTo-CssPutBody $B))
    foreach ($n in $na, $nb) {
        $null = $n.AsObject().Remove('version')
        if ($n['directories']) { foreach ($d in $n['directories'].AsArray()) { if ($d) { $null = $d.AsObject().Remove('version') } } }
    }
    [System.Text.Json.Nodes.JsonNode]::DeepEquals($na, $nb)
}

function Set-CssJobSchemaFromJson {
    <#
    .SYNOPSIS
        スキーマをジョブに PUT する。送る前に現行のスキーマを必ず作業フォルダーの backups に退避する。
        送った後は GET し直して、送った式のまま保存されたかを確かめ、違いを返す。
        呼び出し側で利用者の確認（ShouldProcess）を済ませておくこと。
    #>
    param([Parameter(Mandatory)][string]$Json, [string]$WorkspacePath)
    $body = ConvertTo-CssPutBody $Json
    $backup = Save-CssSchemaFile -WorkspacePath $WorkspacePath -Label 'before-put' -SubFolder 'backups'
    Write-Host (Get-CssText "PUT の前に現行のスキーマを退避しました: $backup" "Backed up the current schema before the PUT: $backup")
    $res = Invoke-CssGraphRequest -Method PUT -Path "$(Get-CssJobPath)/schema" -Body $body
    Assert-CssGraphOk $res (Get-CssText 'スキーマの更新' 'Schema update (PUT)')
    Write-Host (Get-CssText "スキーマを更新しました（HTTP $($res.Status)）" "Updated the schema (HTTP $($res.Status))")
    # サービスがマッピングをまとめて書き換えることがある（users と inetOrgPersons の式が違うと Coalesce にする）
    $stored = Get-CssJobSchemaJson
    $diff = @(Compare-CssSchemaMappingText -Expected $body -Actual $stored)
    if ($diff.Count -eq 0) { Write-Host (Get-CssText '確認: 送ったマッピングがそのまま保存されています' 'Verified: the mappings were saved exactly as sent') }
    else {
        Write-Warning (Get-CssText "送った式と保存された式が $($diff.Count) 件違います（サービスが書き換えました）" "$($diff.Count) saved expressions differ from what was sent (the service rewrote them)")
        foreach ($d in $diff) { Write-Warning (Get-CssText "  $($d.Mapping): 送った `"$($d.Sent)`" → 保存 `"$($d.Stored)`"" "  $($d.Mapping): sent `"$($d.Sent)`" → saved `"$($d.Stored)`"") }
    }
    [pscustomobject]@{ Backup = $backup; Differences = $diff }
}

function Resolve-CssPublishPlan {
    <#
    .SYNOPSIS
        反映（Publish-CssStaging）で何をするかを決める。Graph には書き込まない（スキーマを GET するだけ）。
        - SchemaPath を渡したとき: そのファイルがジョブの現行スキーマと違えば PUT する
        - 渡さないとき: schema-proposed.json を編集していれば PUT する。編集しておらず、ジョブのスキーマが変わっていれば
          （ポータルで編集した場合）PUT しない。両方が変わっていて食い違うときは止める
        戻り値: PutJson（PUT する JSON。しないなら $null）、SchemaPath、Source、Changes（開始時からの変更）、Warnings、Notes
    #>
    param([Parameter(Mandatory)]$State, [string]$SchemaPath)
    $baseJson = [System.IO.File]::ReadAllText($State.BaselineSchemaPath)
    $live = Get-CssJobSchemaJson
    $putJson = $null
    $notes = [System.Collections.Generic.List[string]]::new()
    $source = 'proposed'
    if ($SchemaPath) {
        $SchemaPath = (Resolve-Path -LiteralPath $SchemaPath).ProviderPath
        $json = [System.IO.File]::ReadAllText($SchemaPath)
        $source = 'file'
        if (-not (Test-CssSchemaSame $live $json)) { $putJson = $json }
        else { $notes.Add((Get-CssText '指定したスキーマは同期ジョブの今のルールと同じなので、ルールは書き換えません' "The specified schema is the same as the sync job's current rules, so the rules won't be changed")) }
    }
    else {
        $SchemaPath = $State.ProposedSchemaPath
        $proposedJson = [System.IO.File]::ReadAllText($SchemaPath)
        $proposedEdited = -not (Test-CssSchemaSame $baseJson $proposedJson)
        $liveEdited = -not (Test-CssSchemaSame $baseJson $live)
        $conflict = $proposedEdited -and $liveEdited -and -not (Test-CssSchemaSame $live $proposedJson)
        if ($conflict) {
            # ジョブのスキーマ（ポータルで編集したもの）を取り込んでから式エディターで編集したときは、取り込んだ後に
            # ジョブのスキーマが変わっていなければ、ポータルでの編集は schema-proposed.json に入っているので、書き込んでよい
            $base = if ($State.PSObject.Properties['ProposedBaseSchemaPath']) { $State.ProposedBaseSchemaPath } else { $null }
            if ($base -and (Test-Path -LiteralPath $base) -and (Test-CssSchemaSame ([System.IO.File]::ReadAllText($base)) $live)) {
                $putJson = $proposedJson
                $notes.Add((Get-CssText 'ポータルなどで変えたルールを取り込んだ後に、式エディターで編集した変更後のルールを書き込みます' 'Writes the proposed rules that you edited in the Expression editor after importing the rules changed in the portal or elsewhere'))
            }
            else {
                throw (Get-CssText 'schema-proposed.json と、ジョブの現行スキーマの両方が、ステージング開始時から変わっています。反映するほうを -SchemaPath で指定するか、Import-CssProposedSchema -FromJob でジョブのスキーマを取り込んでから編集し直してください（ジョブの現行スキーマのまま再開するなら Resume-CssSyncJob）' "Both schema-proposed.json and the job's current schema have changed since staging started. Specify the one to publish with -SchemaPath, or import the job's schema with Import-CssProposedSchema -FromJob and edit it again (to resume with the job's current schema as it is, use Resume-CssSyncJob)")
            }
        }
        elseif ($proposedEdited -and -not $liveEdited) { $putJson = $proposedJson }
        elseif ($liveEdited) {
            $SchemaPath = Get-CssText '（ジョブの現行スキーマ）' "(the job's current schema)"
            $source = 'live'
            $notes.Add((Get-CssText '同期ジョブのルールは、ステージング開始の後に（ポータルなどで）変わっています。そのルールのまま使うので、ルールは書き換えません' "The sync job's rules have changed since staging started (in the portal or elsewhere). Those rules are used as they are, so the rules won't be changed"))
        }
        else { $source = 'unchanged'; $notes.Add((Get-CssText 'ルールは変わっていないので、ルールは書き換えません' "The rules haven't changed, so they won't be rewritten")) }
    }
    $model = ConvertTo-CssSchemaModel -Json $(if ($putJson) { $putJson } else { $live }) -Label 'publish'
    [pscustomobject]@{
        PutJson    = $putJson
        SchemaPath = $SchemaPath
        Source     = $source
        Changes    = @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $baseJson) -After $model)
        Warnings   = @($model.Warnings)
        Notes      = @($notes)
    }
}

function Get-CssResumeText {
    <# 再開の方法で起きることの説明（確認のメッセージに使う） #>
    param([switch]$NoResume, [switch]$Restart)
    if ($NoResume) { Get-CssText '同期ジョブは一時停止のまま（再開するまで Entra の値は変わらない）' "keep the sync job paused (values in Entra don't change until you resume it)" }
    elseif ($Restart) { Get-CssText '同期ジョブをやり直して再開（restart。どこまで同期したかの記録を消してすぐに実行を始め、スコープ内の全員を評価し直す）' 'restart the sync job from scratch (restart: clears the record of how far it has synced, starts a run right away, and re-evaluates everyone in scope)' }
    else { Get-CssText '同期ジョブを再開（start。止めたところから続け、1 分ほどで始まる次の実行で Entra に流す）' 'resume the sync job (start: continues from where it stopped, and the next run, which starts in about a minute, sends the changes to Entra)' }
}

function Invoke-CssJobAction {
    <# 同期ジョブの pause / start / restart（restart の resetScope は空だけ）。呼び出し側で確認を済ませておくこと #>
    param([Parameter(Mandatory)][ValidateSet('pause', 'start', 'restart')][string]$Action)
    $body = if ($Action -eq 'restart') { '{"criteria":{}}' } else { $null }
    $p = @{ Method = 'POST'; Path = "$(Get-CssJobPath)/$Action" }
    if ($body) { $p.Body = $body }
    $res = Invoke-CssGraphRequest @p
    $what = @{ pause = '一時停止（pause）'; start = '再開（start）'; restart = 'やり直して再開（restart）' }[$Action]
    $whatEn = @{ pause = 'Pausing the sync job (pause)'; start = 'Resuming the sync job (start)'; restart = 'Restarting the sync job from scratch (restart)' }[$Action]
    $doneEn = @{ pause = 'Paused the sync job (pause)'; start = 'Resumed the sync job (start)'; restart = 'Restarted the sync job from scratch (restart)' }[$Action]
    Assert-CssGraphOk $res (Get-CssText "同期ジョブの$what" $whatEn)
    Write-Host (Get-CssText "同期ジョブを$what しました（HTTP $($res.Status)）" "$doneEn (HTTP $($res.Status))")
    if ($Action -eq 'restart') { Write-Host (Get-CssText 'どこまで同期したかの記録を消しました。次の実行で、スコープ内の全員を評価し直します。直後の 1 分ほどは、最後の実行の状態が「restart の直後」（Graph では Failed）になりますが、失敗ではありません' "Cleared the record of how far the job has synced. The next run re-evaluates everyone in scope. For about a minute afterward, the last run shows as ""Just restarted"" (Failed in Graph), but it isn't a failure") }
}

function Assert-CssStateForJob {
    param($State)
    if (-not $State) { throw (Get-CssText 'ステージングの状態ファイルがありません。先に Start-CssStaging を実行してください' "There's no staging state file. Run Start-CssStaging first") }
    if ($State.JobId -ne $script:CssConnection.JobId) {
        throw (Get-CssText "状態ファイルのジョブ（$($State.JobId)）と、接続しているジョブ（$($script:CssConnection.JobId)）が違います" "The job in the state file ($($State.JobId)) differs from the connected job ($($script:CssConnection.JobId))")
    }
}

function Resolve-CssStagingSchema {
    <#
    .SYNOPSIS
        作業フォルダーから、変更前と変更後のスキーマを決める。
        変更前: ステージング開始時に退避したスキーマ
        変更後: schema-proposed.json が変更前と違えばそれ。同じなら、ジョブの現行スキーマ（ポータルで編集した場合）
    #>
    param([string]$WorkspacePath)
    $state = Get-CssStagingStateFile $WorkspacePath
    if (-not $state) { throw (Get-CssText '変更前のスキーマがわかりません。-BeforeSchemaPath を指定するか、Start-CssStaging を実行してください' 'The before schema is unknown. Specify -BeforeSchemaPath, or run Start-CssStaging') }
    $before = $state.BaselineSchemaPath
    $baseJson = [System.IO.File]::ReadAllText($before)
    $proposed = $state.ProposedSchemaPath
    if ($proposed -and (Test-Path -LiteralPath $proposed) -and -not (Test-CssSchemaSame $baseJson ([System.IO.File]::ReadAllText($proposed)))) {
        return [pscustomobject]@{ Before = $before; After = $proposed; AfterSource = 'proposed' }
    }
    if ($script:CssConnection -and $script:CssConnection.JobId -eq $state.JobId) {
        $live = Get-CssJobSchemaJson
        if (-not (Test-CssSchemaSame $baseJson $live)) {
            $path = Save-CssSchemaFile -WorkspacePath $WorkspacePath -Label 'live'
            Write-Host (Get-CssText "ジョブの現行スキーマが変わっています（ポータルでの編集など）。変更後として使います: $path" "The job's current schema has changed (for example, edited in the portal). Using it as the after schema: $path")
            return [pscustomobject]@{ Before = $before; After = $path; AfterSource = 'live' }
        }
    }
    Write-Warning (Get-CssText '変更後のスキーマが、変更前と同じです' 'The after schema is the same as the before schema')
    [pscustomobject]@{ Before = $before; After = $(if ($proposed) { $proposed } else { $before }); AfterSource = 'unchanged' }
}

function Get-CssUserRuleSourceDirectory {
    <# User 向けの object mapping を持つルールのソースのディレクトリ（AD のドメイン） #>
    param([Parameter(Mandatory)][string]$Json)
    "$((Get-CssUserRule ([System.Text.Json.Nodes.JsonNode]::Parse($Json)))['sourceDirectoryName'])"
}

function Test-CssProposedSchemaImport {
    <#
    .SYNOPSIS
        変更後のスキーマとして読み込む JSON を確かめ、ステージング開始時からの変更を返す。ファイルには書かない。
        戻り値: Json（保存する JSON。先頭の @odata.* を外したもの）、Changes、Warnings、Same（開始時と同じ）、SameAsProposed（今の schema-proposed.json と同じ）
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][AllowEmptyString()][string]$Json)
    if (-not $Json.Trim()) { throw (Get-CssText 'スキーマの JSON が空です' 'The schema JSON is empty') }
    try { $body = ConvertTo-CssPutBody $Json }
    catch { throw (Get-CssText "スキーマの JSON として読めません: $($_.Exception.Message)" "Can't read this as schema JSON: $($_.Exception.Message)") }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($body)
    if (-not $node['synchronizationRules']) { throw (Get-CssText 'スキーマの JSON ではありません（synchronizationRules がありません）' "This isn't schema JSON (it has no synchronizationRules)") }
    $model = ConvertTo-CssSchemaModel -Json $body -Label 'import'
    $baseJson = [System.IO.File]::ReadAllText($State.BaselineSchemaPath)
    $baseDir = Get-CssUserRuleSourceDirectory $baseJson
    $dir = Get-CssUserRuleSourceDirectory $body
    if ($dir -ne $baseDir) { throw (Get-CssText "ソースのディレクトリ（$dir）が、ステージング開始時のスキーマ（$baseDir）と違います。別の構成のスキーマは読み込めません" "The source directory ($dir) differs from the one in the schema saved when staging started ($baseDir). A schema from another configuration can't be imported") }
    $proposedJson = if ($State.ProposedSchemaPath -and (Test-Path -LiteralPath $State.ProposedSchemaPath)) { [System.IO.File]::ReadAllText($State.ProposedSchemaPath) } else { $null }
    [pscustomobject]@{
        Json           = $body
        Changes        = @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $baseJson) -After $model)
        Warnings       = @($model.Warnings)
        Same           = Test-CssSchemaSame $baseJson $body
        SameAsProposed = [bool]($proposedJson -and (Test-CssSchemaSame $proposedJson $body))
    }
}

function Save-CssProposedSchemaImport {
    <#
    .SYNOPSIS
        読み込んだスキーマを schema-proposed.json に書く。前の schema-proposed.json は作業フォルダーの backups に退避する。
        ジョブのスキーマを取り込んだときは、そのとき保存したスキーマのパスを状態ファイルに残す（反映のとき、その後にジョブが変わっていないかを確かめる）
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Json, [string]$WorkspacePath, [string]$Source, [string]$LiveSnapshotPath)
    $dir = Resolve-CssWorkspace $WorkspacePath -Create
    $backup = $null
    if (Test-Path -LiteralPath $State.ProposedSchemaPath) {
        $bdir = Join-Path $dir 'backups'
        $null = New-Item -ItemType Directory -Force -Path $bdir
        $backup = Join-Path $bdir ('schema-proposed-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))
        Copy-Item -LiteralPath $State.ProposedSchemaPath -Destination $backup -Force
    }
    [System.IO.File]::WriteAllText($State.ProposedSchemaPath, $Json)
    $State | Add-Member -NotePropertyName ProposedBaseSchemaPath -NotePropertyValue $(if ($LiveSnapshotPath) { $LiveSnapshotPath } else { $null }) -Force
    Add-CssStagingHistory $State 'ImportProposed' "source=$Source; backup=$backup"
    Save-CssStagingStateFile $State $dir
    [pscustomobject]@{ SchemaPath = $State.ProposedSchemaPath; Backup = $backup }
}

function Get-CssLiveSchemaStatus {
    <#
    .SYNOPSIS
        ステージング中に、ジョブのスキーマがステージング開始時から変わったか（ポータルでの編集など）。
        戻り値: Edited、Incorporated（schema-proposed.json に入っている）、ProposedEdited、Changes、Warnings。変わっていなければ $null
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$LiveJson)
    $baseJson = [System.IO.File]::ReadAllText($State.BaselineSchemaPath)
    if (Test-CssSchemaSame $baseJson $LiveJson) { return $null }
    $proposedJson = [System.IO.File]::ReadAllText($State.ProposedSchemaPath)
    $base = if ($State.PSObject.Properties['ProposedBaseSchemaPath']) { $State.ProposedBaseSchemaPath } else { $null }
    $incorporated = (Test-CssSchemaSame $proposedJson $LiveJson) -or
        ($base -and (Test-Path -LiteralPath $base) -and (Test-CssSchemaSame ([System.IO.File]::ReadAllText($base)) $LiveJson))
    $liveModel = ConvertTo-CssSchemaModel -Json $LiveJson -Label 'live'
    [pscustomobject]@{
        Edited         = $true
        Incorporated   = [bool]$incorporated
        ProposedEdited = -not (Test-CssSchemaSame $baseJson $proposedJson)
        Changes        = @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $baseJson) -After $liveModel)
        Warnings       = @($liveModel.Warnings)
    }
}
