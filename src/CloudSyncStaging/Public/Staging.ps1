function Start-CssStaging {
    <#
    .SYNOPSIS
        ステージングを始める。現行スキーマを作業フォルダーに退避し、同期ジョブを一時停止（pause）する。
        Starts staging. Backs up the current schema to the workspace folder and pauses the sync job (pause).
    .DESCRIPTION
        退避したスキーマは、取り消し（Undo-CssStaging）で戻す先になる。schema-proposed.json に同じ内容を置くので、
        Set-CssUserMapping で編集する。ポータルで編集してもよい（ジョブは止まっているので Entra には流れない）。
        Undo (Undo-CssStaging) restores the backed-up schema. The same content is placed in schema-proposed.json,
        which you edit with Set-CssUserMapping. You can also edit the rules in the portal (the job is paused, so nothing flows to Entra).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    if ($state -and $state.Status -eq 'Staging') {
        throw (Get-CssText "ステージング中です（$($state.StartedAt) から）。Publish-CssStaging か Undo-CssStaging で終えてから始めてください。状態ファイル: $(Join-Path $dir 'state.json')" "Staging is already in progress (since $($state.StartedAt)). Finish it with Publish-CssStaging or Undo-CssStaging before you start again. State file: $(Join-Path $dir 'state.json')")
    }
    $status = Get-CssSyncJobStatus -WorkspacePath $dir
    if (-not $PSCmdlet.ShouldProcess((Get-CssText "$($status.Configuration)（$($status.JobId)）" "$($status.Configuration) ($($status.JobId))"), (Get-CssText '同期ジョブの今のルール（スキーマ）を作業フォルダーに退避し、同期ジョブを一時停止（止めているあいだ、AD の変更は Entra に流れない）' "Back up the sync job's current rules (schema) to the workspace folder and pause the sync job (while it's paused, AD changes don't flow to Entra)"))) { return }

    $dir = Resolve-CssWorkspace $dir -Create
    $baseline = Save-CssSchemaFile -WorkspacePath $dir -Label 'baseline'
    Write-Host (Get-CssText "現行スキーマを退避しました: $baseline" "Backed up the current schema: $baseline")
    $proposed = Join-Path $dir 'schema-proposed.json'
    if (Test-Path -LiteralPath $proposed) {
        $old = Join-Path $dir ('schema-proposed-{0:yyyyMMdd-HHmmss}.old.json' -f (Get-Date))
        Move-Item -LiteralPath $proposed -Destination $old
        Write-Host (Get-CssText "前の schema-proposed.json を $old に移しました" "Moved the previous schema-proposed.json to $old")
    }
    Copy-Item -LiteralPath $baseline -Destination $proposed

    $wasPaused = $status.Code -eq 'Paused'
    if ($wasPaused) { Write-Host (Get-CssText '同期ジョブはすでに一時停止しています' 'The sync job is already paused') } else { Invoke-CssJobAction pause }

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
    Write-Host (Get-CssText "ステージングを始めました。変更後のスキーマ: $proposed" "Staging started. After schema (proposed rules): $proposed")
    Get-CssSyncJobStatus -WorkspacePath $dir
}

function Get-CssStagingState {
    <#
    .SYNOPSIS
        作業フォルダーのステージングの状態。接続していればジョブの状態と、停止からの経過時間も付ける
        Gets the staging status of the workspace folder. When connected, it also includes the job status and how long the job has been paused.
    #>
    [CmdletBinding()]
    param([string]$WorkspacePath)
    $state = Get-CssStagingStateFile $WorkspacePath
    if (-not $state) { Write-Host (Get-CssText "ステージングの状態ファイルがありません: $(Resolve-CssWorkspace $WorkspacePath)" "No staging state file was found: $(Resolve-CssWorkspace $WorkspacePath)"); return }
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
        Publishes the after schema (proposed rules) and resumes the sync job.
    .DESCRIPTION
        既定の動き:
        - schema-proposed.json を編集していれば、それを PUT する（PUT の前に現行スキーマを退避し、PUT の後に読み直して確かめる）
        - schema-proposed.json を編集しておらず、ジョブのスキーマが変わっていれば（ポータルで編集した場合）、PUT はしない
        - その後、同期ジョブを再開（start）する。止めたところから同期を続け、1 分ほどで次の実行が始まる。
          その実行で、スコープ内の全員を変更後のルールで処理し、Entra の値が変わる（2026-12-18 Zava で確認）
        PUT した式がサービスに書き換えられたときは、再開せずに止める。
        Default behavior:
        - If schema-proposed.json was edited, it's sent with PUT (the current schema is backed up before the PUT and read back afterward to verify it)
        - If schema-proposed.json wasn't edited but the job's schema has changed (edited in the portal), no PUT is made
        - Then the sync job is resumed (start). Sync continues from where it stopped, and the next run starts in about a minute.
          That run processes everyone in scope with the proposed rules, and values in Entra change (confirmed in the Zava tenant on 2026-12-18)
        If the service rewrites the expressions that were sent, the job isn't resumed.
    .PARAMETER SchemaPath
        反映するスキーマのファイル。省略すると上の既定の動き
        The schema file to publish. If omitted, the default behavior above applies.
    .PARAMETER Restart
        再開（start）の代わりに、やり直して再開（restart。resetScope は空）する。どこまで同期したかの記録を消してすぐに実行を始め、
        AD で変わっていないユーザーも含めて、スコープ内の全員を評価し直す。失敗して再試行を待っているユーザーの記録も消し、
        隔離されていれば一時的に解除する。ポータルの「プロビジョニングの再起動」と同じ。属性の式を反映するだけなら要らない。スコープを変えたときは勧める
        Instead of resuming (start), restarts from scratch (restart, with an empty resetScope). This clears the record of how far the job has synced,
        starts a run right away, and re-evaluates everyone in scope, including users that haven't changed in AD. It also clears the records of users
        waiting for a retry after a failure, and temporarily lifts quarantine. This is the same as the portal's "Restart provisioning". You don't need it just to publish attribute expressions. It is recommended when you change the scope.
    .PARAMETER NoResume
        ルールだけを書き換え、同期ジョブは一時停止のままにする。再開するまで Entra の値は変わらない
        Only rewrites the rules and keeps the sync job paused. Values in Entra don't change until you resume it.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [string]$SchemaPath, [switch]$Restart, [switch]$NoResume, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    Assert-CssStateForJob $state
    if ($state.Status -ne 'Staging') { throw (Get-CssText "ステージング中ではありません（状態: $($state.Status)）" "Staging isn't in progress (status: $($state.Status))") }

    $plan = Resolve-CssPublishPlan -State $state -SchemaPath $SchemaPath
    foreach ($n in $plan.Notes) { Write-Host $n }
    foreach ($w in $plan.Warnings) { Write-Warning $w }
    $putJson = $plan.PutJson
    $SchemaPath = $plan.SchemaPath
    $changes = @($plan.Changes)
    Write-Host (Get-CssText "ステージング開始時からの変更: $($changes.Count) 件" "Changes since staging started: $($changes.Count)")
    foreach ($c in $changes) { Write-Host "  $(if ($c.ObjectType -eq 'Group') { Get-CssText '[グループ] ' '[Group] ' })[$($c.Change)] $($c.Target): $($c.Before) → $($c.After)" }

    $resume = Get-CssResumeText -NoResume:$NoResume -Restart:$Restart
    $action = if ($putJson) { Get-CssText "同期ジョブのルールを $SchemaPath の内容に書き換え、$resume" "Replace the sync job's rules with the contents of $SchemaPath, then $resume" } else { Get-CssText "ルールは書き換えずに、$resume" "Leave the rules unchanged and $resume" }
    if (-not $PSCmdlet.ShouldProcess((Get-CssText "$($state.ConfigurationName)（$($state.JobId)）" "$($state.ConfigurationName) ($($state.JobId))"), $action)) { return }

    if ($putJson) {
        $r = Set-CssJobSchemaFromJson -Json $putJson -WorkspacePath $dir
        Add-CssStagingHistory $state 'Put' "schema=$SchemaPath; backup=$($r.Backup); differences=$($r.Differences.Count)"
        if ($r.Differences.Count) {
            Save-CssStagingStateFile $state $dir
            Write-Warning (Get-CssText '保存されたスキーマが送ったものと違うので、再開せずに止めました。内容を確かめ、Resume-CssSyncJob で再開するか、Undo-CssStaging で取り消してください' "The saved schema differs from what was sent, so the sync job wasn't resumed. Check the contents, then resume with Resume-CssSyncJob or undo with Undo-CssStaging")
            return
        }
    }
    if (-not $NoResume) { Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' }); $state.PausedAt = $null }
    $state.Status = 'Published'
    $state.PublishedAt = (Get-Date).ToString('o')
    $state.PublishedSchemaPath = $SchemaPath
    Add-CssStagingHistory $state 'Publish' $action
    Save-CssStagingStateFile $state $dir
    if (-not $NoResume) { Write-Host (Get-CssText '再開しました。1 分ほどで実行が始まります。Get-CssSyncJobStatus で状態を確かめてください' 'Resumed. A run starts in about a minute. Check the status with Get-CssSyncJobStatus') }
}

function Undo-CssStaging {
    <#
    .SYNOPSIS
        ステージングを取り消す。開始時に退避したスキーマを PUT して戻し、同期ジョブを再開する。
        Undoes staging. Restores the schema backed up when staging started (PUT) and resumes the sync job.
    .DESCRIPTION
        PUT の前に現行スキーマを退避し、PUT の後に読み直して確かめる。ジョブのスキーマが退避したものと同じなら PUT はしない。
        反映（Publish-CssStaging）の後でも取り消せる。反映した後なら、再開後の次の実行で Entra の値が元のルールの値に戻る。
        The current schema is backed up before the PUT and read back afterward to verify it. If the job's schema is the same as the backup, no PUT is made.
        You can undo even after publishing (Publish-CssStaging). In that case, the next run after the job resumes changes values in Entra back to what the original rules produce.
    .PARAMETER Restart
        再開（start）の代わりに、やり直して再開（restart）する。動きは Publish-CssStaging の -Restart と同じ
        Instead of resuming (start), restarts from scratch (restart). It works the same as -Restart of Publish-CssStaging.
    .PARAMETER NoResume
        ルールだけを元に戻し、同期ジョブは一時停止のままにする。再開するまで Entra の値は変わらない
        Only restores the rules and keeps the sync job paused. Values in Entra don't change until you resume it.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Restart, [switch]$NoResume, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $dir = Resolve-CssWorkspace $WorkspacePath
    $state = Get-CssStagingStateFile $dir
    Assert-CssStateForJob $state
    if ($state.Status -notin 'Staging', 'Published') { throw (Get-CssText "取り消せる状態ではありません（状態: $($state.Status)）" "Can't undo in the current status (status: $($state.Status))") }
    $baseJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
    $needPut = -not (Test-CssSchemaSame $baseJson (Get-CssJobSchemaJson))
    $resume = Get-CssResumeText -NoResume:$NoResume -Restart:$Restart
    $action = if ($needPut) { Get-CssText "同期ジョブのルールを $($state.BaselineSchemaPath)（ステージング開始時のルール）に書き戻し、$resume" "Restore the sync job's rules from $($state.BaselineSchemaPath) (the rules when staging started), then $resume" } else { Get-CssText "ルールはステージング開始時のままなので書き換えずに、$resume" "The rules are the same as when staging started, so leave them unchanged and $resume" }
    if (-not $PSCmdlet.ShouldProcess((Get-CssText "$($state.ConfigurationName)（$($state.JobId)）" "$($state.ConfigurationName) ($($state.JobId))"), $action)) { return }
    if ($needPut) {
        $r = Set-CssJobSchemaFromJson -Json $baseJson -WorkspacePath $dir
        Add-CssStagingHistory $state 'Put' "schema=$($state.BaselineSchemaPath); backup=$($r.Backup); differences=$($r.Differences.Count)"
        if ($r.Differences.Count) {
            Save-CssStagingStateFile $state $dir
            Write-Warning (Get-CssText '保存されたスキーマが退避したものと違うので、再開せずに止めました。内容を確かめてください' "The saved schema differs from the backup, so the sync job wasn't resumed. Check the contents")
            return
        }
    }
    if (-not $NoResume) { Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' }); $state.PausedAt = $null }
    $state.Status = 'Undone'
    $state.UndoneAt = (Get-Date).ToString('o')
    Add-CssStagingHistory $state 'Undo' $action
    Save-CssStagingStateFile $state $dir
}

function Suspend-CssSyncJob {
    <#
    .SYNOPSIS
        同期ジョブを一時停止（pause）する。止めているあいだ、AD の変更は Entra に流れない。
        Pauses the sync job (pause). While it's paused, AD changes don't flow to Entra.
    .DESCRIPTION
        どこまで同期したかの記録は残るので、再開（Resume-CssSyncJob）するとそこから続ける。
        ステージングの状態は変えない（作業フォルダーに状態ファイルがあれば、止めた時刻だけ残す）
        The record of how far the job has synced is kept, so when you resume it (Resume-CssSyncJob), it continues from there.
        The staging status doesn't change (if the workspace folder has a state file, only the time it was paused is recorded).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $jobId = Get-CssJobPath | Split-Path -Leaf
    if (-not $PSCmdlet.ShouldProcess((Get-CssText "$($script:CssConnection.ConfigurationName)（$jobId）" "$($script:CssConnection.ConfigurationName) ($jobId)"), (Get-CssText '同期ジョブを一時停止（止めているあいだ、AD の変更は Entra に流れない）' "Pause the sync job (while it's paused, AD changes don't flow to Entra)"))) { return }
    Invoke-CssJobAction pause
    Set-CssStagingPausedAt -WorkspacePath $WorkspacePath -Paused $true -Action 'Pause'
}

function Resume-CssSyncJob {
    <#
    .SYNOPSIS
        同期ジョブを再開（start）する。止めたところから同期を続け、止めていたあいだの AD の変更を Entra に流す。
        Resumes the sync job (start). Sync continues from where it stopped, and the AD changes made while it was paused flow to Entra.
    .DESCRIPTION
        ルールは書き換えない。ステージングの状態は変えない（止めた時刻は消す）
        The rules aren't changed. The staging status doesn't change (the time it was paused is cleared).
    .PARAMETER Restart
        再開（start）の代わりに、やり直して再開（restart）する。動きは Publish-CssStaging の -Restart と同じ
        Instead of resuming (start), restarts from scratch (restart). It works the same as -Restart of Publish-CssStaging.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$WorkspacePath, [switch]$Restart, [switch]$Force)
    if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
    $what = Get-CssResumeText -Restart:$Restart
    $jobId = Get-CssJobPath | Split-Path -Leaf
    if (-not $PSCmdlet.ShouldProcess((Get-CssText "$($script:CssConnection.ConfigurationName)（$jobId）" "$($script:CssConnection.ConfigurationName) ($jobId)"), $what)) { return }
    Invoke-CssJobAction $(if ($Restart) { 'restart' } else { 'start' })
    Set-CssStagingPausedAt -WorkspacePath $WorkspacePath -Paused $false -Action $(if ($Restart) { 'Restart' } else { 'Resume' })
}
