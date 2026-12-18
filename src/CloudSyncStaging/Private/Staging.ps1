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
    Write-Host "PUT の前に現行のスキーマを退避しました: $backup"
    $res = Invoke-CssGraphRequest -Method PUT -Path "$(Get-CssJobPath)/schema" -Body $body
    Assert-CssGraphOk $res 'スキーマの更新'
    Write-Host "スキーマを更新しました（HTTP $($res.Status)）"
    # サービスがマッピングをまとめて書き換えることがある（users と inetOrgPersons の式が違うと Coalesce にする）
    $stored = Get-CssJobSchemaJson
    $diff = @(Compare-CssSchemaMappingText -Expected $body -Actual $stored)
    if ($diff.Count -eq 0) { Write-Host '確認: 送ったマッピングがそのまま保存されています' }
    else {
        Write-Warning "送った式と保存された式が $($diff.Count) 件違います（サービスが書き換えました）"
        foreach ($d in $diff) { Write-Warning "  $($d.Mapping): 送った `"$($d.Sent)`" → 保存 `"$($d.Stored)`"" }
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
        else { $notes.Add('指定したスキーマはジョブの現行スキーマと同じです。PUT はせずに再開します') }
    }
    else {
        $SchemaPath = $State.ProposedSchemaPath
        $proposedJson = [System.IO.File]::ReadAllText($SchemaPath)
        $proposedEdited = -not (Test-CssSchemaSame $baseJson $proposedJson)
        $liveEdited = -not (Test-CssSchemaSame $baseJson $live)
        if ($proposedEdited -and $liveEdited -and -not (Test-CssSchemaSame $live $proposedJson)) {
            throw 'schema-proposed.json と、ジョブの現行スキーマの両方が、ステージング開始時から変わっています。反映するほうを -SchemaPath で指定してください（ジョブの現行スキーマのまま再開するなら Resume-CssSyncJob）'
        }
        if ($proposedEdited -and -not $liveEdited) { $putJson = $proposedJson }
        elseif ($liveEdited) {
            $SchemaPath = '（ジョブの現行スキーマ）'
            $source = 'live'
            $notes.Add('ジョブのスキーマはステージング開始時から変わっています。PUT はせずに再開します')
        }
        else { $source = 'unchanged'; $notes.Add('ルールは変わっていません。PUT はせずに再開します') }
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

function Invoke-CssJobAction {
    <# 同期ジョブの pause / start / restart（restart の resetScope は空だけ）。呼び出し側で確認を済ませておくこと #>
    param([Parameter(Mandatory)][ValidateSet('pause', 'start', 'restart')][string]$Action)
    $body = if ($Action -eq 'restart') { '{"criteria":{}}' } else { $null }
    $p = @{ Method = 'POST'; Path = "$(Get-CssJobPath)/$Action" }
    if ($body) { $p.Body = $body }
    $res = Invoke-CssGraphRequest @p
    $what = @{ pause = '一時停止'; start = '再開（start）'; restart = 'restart' }[$Action]
    Assert-CssGraphOk $res "同期ジョブの$what"
    Write-Host "同期ジョブを$what しました（HTTP $($res.Status)）"
}

function Assert-CssStateForJob {
    param($State)
    if (-not $State) { throw 'ステージングの状態ファイルがありません。先に Start-CssStaging を実行してください' }
    if ($State.JobId -ne $script:CssConnection.JobId) {
        throw "状態ファイルのジョブ（$($State.JobId)）と、接続しているジョブ（$($script:CssConnection.JobId)）が違います"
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
    if (-not $state) { throw '変更前のスキーマがわかりません。-BeforeSchemaPath を指定するか、Start-CssStaging を実行してください' }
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
            Write-Host "ジョブの現行スキーマが変わっています（ポータルでの編集など）。変更後として使います: $path"
            return [pscustomobject]@{ Before = $before; After = $path; AfterSource = 'live' }
        }
    }
    Write-Warning '変更後のスキーマが、変更前と同じです'
    [pscustomobject]@{ Before = $before; After = $(if ($proposed) { $proposed } else { $before }); AfterSource = 'unchanged' }
}
