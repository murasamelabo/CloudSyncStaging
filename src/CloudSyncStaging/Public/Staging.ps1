function Start-CssStaging {
    <#
    .SYNOPSIS
        ステージングを始める。現行スキーマを作業フォルダーに退避し、同期ジョブを一時停止（pause）する。
    .DESCRIPTION
        退避したスキーマは、取り消し（Undo-CssStaging）で戻す先になる。schema-proposed.json に同じ内容を置くので、
        Set-CssUserMapping で編集する。ポータルで編集してもよい（ジョブは止まっているので Entra には流れない）。
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    if ($state -and $state.Status -eq 'Staging') {
        throw "ステージング中です（$($state.StartedAt) から）。Publish-CssStaging か Undo-CssStaging で終えてから始めてください。状態ファイル: $(Join-Path $dir 'state.json')"
    }
    $status = Get-CssSyncJobStatus -WorkspacePath $dir
    if (-not $PSCmdlet.ShouldProcess("$($status.Configuration)（$($status.JobId)）", '現行スキーマを退避して同期ジョブを一時停止')) { return }

    $dir = Resolve-CssWorkspace $dir -Create
    $baseline = Save-CssSchemaFile -WorkspacePath $dir -Label 'baseline'
    Write-Host "現行スキーマを退避しました: $baseline"
    $proposed = Join-Path $dir 'schema-proposed.json'
    if (Test-Path -LiteralPath $proposed) {
        $old = Join-Path $dir ('schema-proposed-{0:yyyyMMdd-HHmmss}.old.json' -f (Get-Date))
        Move-Item -LiteralPath $proposed -Destination $old
        Write-Host "前の schema-proposed.json を $old に移しました"
    }
    Copy-Item -LiteralPath $baseline -Destination $proposed

    $wasPaused = $status.Code -eq 'Paused'
    if ($wasPaused) { Write-Host '同期ジョブはすでに一時停止しています' } else { Invoke-CssJobAction pause }

    $state = [pscustomobject]@{
        Format             = 'CloudSyncStaging.State/1'
        Status             = 'Staging'
        TenantId           = $script:CssConnection.TenantId
        ServicePrincipalId = $script:CssConnection.ServicePrincipalId
        ConfigurationName  = $script:CssConnection.ConfigurationName
        JobId              = $script:CssConnection.JobId
        StartedAt          = (Get-Date).ToString('o')
        PausedAt           = (Get-Date).ToString('o')
        WasPausedBefore    = $wasPaused
        BaselineSchemaPath = $baseline
        ProposedSchemaPath = $proposed
        PublishedAt        = $null
        PublishedSchemaPath = $null
        UndoneAt           = $null
        History            = @()
    }
    Add-CssStagingHistory $state 'Start' "baseline=$baseline; wasPaused=$wasPaused"
    Save-CssStagingStateFile $state $dir
    Write-Host "ステージングを始めました。変更後のスキーマ: $proposed"
    Get-CssSyncJobStatus -WorkspacePath $dir
}

function Get-CssStagingState {
    <# 作業フォルダーのステージングの状態。接続していればジョブの状態と、停止からの経過時間も付ける #>
    [CmdletBinding()]
    param([string]$WorkspacePath)
    $state = Get-CssStagingStateFile $WorkspacePath
    if (-not $state) { Write-Host "ステージングの状態ファイルがありません: $(Resolve-CssWorkspace $WorkspacePath)"; return }
    $job = $null
    if ($script:CssConnection -and $script:CssConnection.JobId -eq $state.JobId) { $job = Get-CssSyncJobStatus -WorkspacePath $WorkspacePath }
    $state | Select-Object Status, ConfigurationName, JobId, StartedAt, PausedAt, BaselineSchemaPath, ProposedSchemaPath, PublishedAt, UndoneAt,
    @{ n = 'JobCode'; e = { if ($job) { $job.Code } } },
    @{ n = 'PausedFor'; e = { if ($job) { $job.PausedFor } } },
    @{ n = 'LastState'; e = { if ($job) { $job.LastState } } },
    @{ n = 'Quarantine'; e = { if ($job) { $job.Quarantine } } }
}

function Publish-CssStaging {
    <#
    .SYNOPSIS
        変更後のスキーマを反映し、同期ジョブを再開する。
    .DESCRIPTION
        既定の動き:
        - schema-proposed.json を編集していれば、それを PUT する（PUT の前に現行スキーマを退避し、PUT の後に読み直して確かめる）
        - schema-proposed.json を編集しておらず、ジョブのスキーマが変わっていれば（ポータルで編集した場合）、PUT はしない
        - その後、再開（start）する。-Restart なら restart（resetScope は空）。-NoResume なら停止のままにする
        PUT した式がサービスに書き換えられたときは、再開せずに止める。
        停止中に変えたルールは、再開後の最初の実行で既存のオブジェクトにも反映される（2026-12-18 Zava で確認）。
    .PARAMETER SchemaPath
        反映するスキーマのファイル。省略すると上の既定の動き
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [string]$SchemaPath, [switch]$Restart, [switch]$NoResume, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    Assert-CssStateForJob $state
    if ($state.Status -ne 'Staging') { throw "ステージング中ではありません（状態: $($state.Status)）" }

    $baseJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
    $live = Get-CssJobSchemaJson
    $putJson = $null
    if ($SchemaPath) {
        $SchemaPath = (Resolve-Path -LiteralPath $SchemaPath).ProviderPath
        $json = [System.IO.File]::ReadAllText($SchemaPath)
        if (-not (Test-CssSchemaSame $live $json)) { $putJson = $json }
    }
    else {
        $SchemaPath = $state.ProposedSchemaPath
        $proposedJson = [System.IO.File]::ReadAllText($SchemaPath)
        $proposedEdited = -not (Test-CssSchemaSame $baseJson $proposedJson)
        $liveEdited = -not (Test-CssSchemaSame $baseJson $live)
        if ($proposedEdited -and $liveEdited -and -not (Test-CssSchemaSame $live $proposedJson)) {
            throw 'schema-proposed.json と、ジョブの現行スキーマの両方が、ステージング開始時から変わっています。反映するほうを -SchemaPath で指定してください（ジョブの現行スキーマのまま再開するなら Resume-CssSyncJob）'
        }
        if ($proposedEdited -and -not $liveEdited) { $putJson = $proposedJson }
        elseif ($liveEdited) { $SchemaPath = '（ジョブの現行スキーマ）'; Write-Host 'ジョブのスキーマはステージング開始時から変わっています。PUT はせずに再開します' }
        else { Write-Host 'ルールは変わっていません。PUT はせずに再開します' }
    }

    $model = ConvertTo-CssSchemaModel -Json $(if ($putJson) { $putJson } else { $live }) -Label 'publish'
    foreach ($w in $model.Warnings) { Write-Warning $w }
    $changes = @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $baseJson) -After $model)
    Write-Host "ステージング開始時からの変更: $($changes.Count) 件"
    foreach ($c in $changes) { Write-Host "  [$($c.Change)] $($c.Target): $($c.Before) → $($c.After)" }

    $resume = if ($NoResume) { '停止のまま' } elseif ($Restart) { 'restart（resetScope は空）で再開' } else { '再開（start）' }
    $action = if ($putJson) { "スキーマを $SchemaPath の内容に更新し、$resume" } else { "スキーマは更新せずに$resume" }
    if (-not $PSCmdlet.ShouldProcess("$($state.ConfigurationName)（$($state.JobId)）", $action)) { return }

    if ($putJson) {
        $r = Set-CssJobSchemaFromJson -Json $putJson -WorkspacePath $dir
        Add-CssStagingHistory $state 'Put' "schema=$SchemaPath; backup=$($r.Backup); differences=$($r.Differences.Count)"
        if ($r.Differences.Count) {
            Save-CssStagingStateFile $state $dir
            Write-Warning '保存されたスキーマが送ったものと違うので、再開せずに止めました。内容を確かめ、Resume-CssSyncJob で再開するか、Undo-CssStaging で取り消してください'
            return
        }
    }
    if (-not $NoResume) { Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' }) }
    $state.Status = 'Published'
    $state.PublishedAt = (Get-Date).ToString('o')
    $state.PublishedSchemaPath = $SchemaPath
    Add-CssStagingHistory $state 'Publish' $action
    Save-CssStagingStateFile $state $dir
    if (-not $NoResume) { Write-Host '再開しました。1 分ほどで実行が始まります。Get-CssSyncJobStatus で状態を確かめてください' }
}

function Undo-CssStaging {
    <#
    .SYNOPSIS
        ステージングを取り消す。開始時に退避したスキーマを PUT して戻し、同期ジョブを再開する。
    .DESCRIPTION
        PUT の前に現行スキーマを退避し、PUT の後に読み直して確かめる。ジョブのスキーマが退避したものと同じなら PUT はしない。
        反映（Publish-CssStaging）の後でも取り消せる。-NoResume なら停止のままにする。
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Restart, [switch]$NoResume, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    Assert-CssStateForJob $state
    if ($state.Status -notin 'Staging', 'Published') { throw "取り消せる状態ではありません（状態: $($state.Status)）" }
    $baseJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
    $needPut = -not (Test-CssSchemaSame $baseJson (Get-CssJobSchemaJson))
    $resume = if ($NoResume) { '停止のまま' } elseif ($Restart) { 'restart（resetScope は空）で再開' } else { '再開（start）' }
    $action = if ($needPut) { "スキーマを $($state.BaselineSchemaPath) に戻し、$resume" } else { "スキーマは開始時のままなので、PUT はせずに$resume" }
    if (-not $PSCmdlet.ShouldProcess("$($state.ConfigurationName)（$($state.JobId)）", $action)) { return }
    if ($needPut) {
        $r = Set-CssJobSchemaFromJson -Json $baseJson -WorkspacePath $dir
        Add-CssStagingHistory $state 'Put' "schema=$($state.BaselineSchemaPath); backup=$($r.Backup); differences=$($r.Differences.Count)"
        if ($r.Differences.Count) {
            Save-CssStagingStateFile $state $dir
            Write-Warning '保存されたスキーマが退避したものと違うので、再開せずに止めました。内容を確かめてください'
            return
        }
    }
    if (-not $NoResume) { Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' }) }
    $state.Status = 'Undone'
    $state.UndoneAt = (Get-Date).ToString('o')
    Add-CssStagingHistory $state 'Undo' $action
    Save-CssStagingStateFile $state $dir
}

function Suspend-CssSyncJob {
    <# 同期ジョブを一時停止（pause）する。ステージングの状態ファイルは変えない #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    if (-not $PSCmdlet.ShouldProcess("$($script:CssConnection.ConfigurationName)（$(Get-CssJobPath | Split-Path -Leaf)）", '同期ジョブを一時停止')) { return }
    Invoke-CssJobAction pause
}

function Resume-CssSyncJob {
    <# 同期ジョブを再開（start）する。-Restart なら restart（resetScope は空）。ステージングの状態ファイルは変えない #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Restart, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $what = if ($Restart) { '同期ジョブを restart（resetScope は空）' } else { '同期ジョブを再開（start）' }
    if (-not $PSCmdlet.ShouldProcess("$($script:CssConnection.ConfigurationName)（$(Get-CssJobPath | Split-Path -Leaf)）", $what)) { return }
    Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' })
}
