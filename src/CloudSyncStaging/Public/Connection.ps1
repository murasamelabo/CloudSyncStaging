function Connect-CssGraph {
    <#
    .SYNOPSIS
        デバイスコードでサインインし、Cloud Sync の同期ジョブ（AD2AADProvisioning）を見つける。
    .DESCRIPTION
        アプリ登録（パブリック クライアント）のクライアント ID が要る。委任のスコープは既定で
        Synchronization.ReadWrite.All、Application.Read.All、User.Read.All。
        構成が複数あるときは -ServicePrincipalId で選ぶ。トークンはメモリーにだけ置き、表示しない。
    .EXAMPLE
        Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ClientId,
        [string[]]$Scopes = $script:CssDefaultScopes,
        [string]$ServicePrincipalId
    )
    $scopeText = (($Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) + 'offline_access') -join ' '
    $dc = Invoke-RestMethod -Method Post -Uri "$script:CssLoginEndpoint/$TenantId/oauth2/v2.0/devicecode" -Body @{ client_id = $ClientId; scope = $scopeText }
    Write-Host $dc.message
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [int]$dc.interval
    $token = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        $r = Request-CssToken -TenantId $TenantId -Form @{ grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $ClientId; device_code = $dc.device_code }
        if ($r.Ok) { $token = $r.Token; break }
        if ($r.Error -eq 'authorization_pending') { continue }
        if ($r.Error -eq 'slow_down') { $interval += 5; continue }
        throw "デバイスコードでのサインインに失敗しました: $($r.Error) $($r.Description)"
    }
    if (-not $token) { throw 'デバイスコードの有効期限が切れました。もう一度実行してください' }

    $script:CssConnection = [pscustomobject]@{
        TenantId           = $TenantId
        ClientId           = $ClientId
        Scopes             = $Scopes
        AccessToken        = $null
        RefreshToken       = $null
        ExpiresAt          = $null
        GrantedScopes      = @()
        ServicePrincipalId = $null
        ConfigurationName  = $null
        JobId              = $null
    }
    Set-CssToken $token
    $token = $null
    Write-Host "トークンのスコープ: $($script:CssConnection.GrantedScopes -join ', ')"

    if (-not $ServicePrincipalId) {
        # 構成のサービスプリンシパルは表示名がドメイン名になるので、アプリケーション テンプレートで探す
        $sps = @(Invoke-CssGraphPagedGet -Path "/v1.0/servicePrincipals?`$filter=applicationTemplateId eq '$script:CssCloudSyncAppTemplateId'&`$select=id,displayName,applicationTemplateId" -What 'Cloud Sync 構成の検索')
        if ($sps.Count -eq 0) { throw 'Cloud Sync の構成が見つかりません' }
        if ($sps.Count -gt 1) {
            $list = ($sps | ForEach-Object { "$($_.displayName) ($($_.id))" }) -join ', '
            throw "Cloud Sync の構成が $($sps.Count) 件あります。-ServicePrincipalId で選んでください: $list"
        }
        $ServicePrincipalId = $sps[0].id
        $script:CssConnection.ConfigurationName = $sps[0].displayName
    }
    $jobs = @(Invoke-CssGraphPagedGet -Path "/v1.0/servicePrincipals/$ServicePrincipalId/synchronization/jobs" -What '同期ジョブの取得' | Where-Object { $_.templateId -eq $script:CssJobTemplateId })
    if ($jobs.Count -ne 1) { throw "テンプレート $script:CssJobTemplateId の同期ジョブが $($jobs.Count) 件あります" }
    $script:CssConnection.ServicePrincipalId = $ServicePrincipalId
    $script:CssConnection.JobId = $jobs[0].id
    Write-Host "構成: $($script:CssConnection.ConfigurationName)  ジョブ: $($jobs[0].id)"
}

function Disconnect-CssGraph {
    <# メモリーにあるトークンと接続の情報を消す #>
    [CmdletBinding()]
    param()
    $script:CssConnection = $null
    Write-Host 'サインインの情報を消しました'
}

function Get-CssSyncJobStatus {
    <#
    .SYNOPSIS
        同期ジョブの状態。停止中かどうか、最後の実行、隔離、ツールで停止してからの経過時間を返す。
    .NOTES
        restart の直後の 1 分ほどは、最後の実行が state=Failed、timeEnded=0001-01-01 になる。
        リセットの印で実際の失敗ではないので、LastExecutionReset を true にする。
    #>
    [CmdletBinding()]
    param([string]$WorkspacePath)
    $res = Invoke-CssGraphRequest -Method GET -Path (Get-CssJobPath)
    Assert-CssGraphOk $res '同期ジョブの状態の取得'
    $s = $res.Body.status
    $last = $s.lastExecution
    $reset = $last -and "$($last.timeEnded)" -like '0001-01-01*'
    $state = $null
    try { $state = Get-CssStagingStateFile -WorkspacePath $WorkspacePath } catch { }
    $pausedFor = $null
    if ($state -and $state.PausedAt -and $s.code -eq 'Paused' -and $state.JobId -eq $script:CssConnection.JobId) {
        $pausedFor = (Get-Date) - [datetimeoffset]::Parse($state.PausedAt).LocalDateTime
    }
    [pscustomobject]@{
        Configuration      = $script:CssConnection.ConfigurationName
        JobId              = $script:CssConnection.JobId
        Code               = $s.code
        ScheduleState      = $res.Body.schedule.state
        Interval           = $res.Body.schedule.interval
        LastState          = if ($reset) { 'Reset' } elseif ($last) { $last.state } else { $null }
        LastBegan          = if ($last) { $last.timeBegan } else { $null }
        LastEnded          = if ($last -and -not $reset) { $last.timeEnded } else { $null }
        LastExecutionReset = [bool]$reset
        LastError          = if ($last -and $last.error -and -not $reset) { "$($last.error.code): $($last.error.message)" } else { $null }
        LastSuccessEnded   = if ($s.lastSuccessfulExecution) { $s.lastSuccessfulExecution.timeEnded } else { $null }
        Quarantine         = if ($s.quarantine) { "$($s.quarantine.reason)（$($s.quarantine.currentBegan) から）" } else { $null }
        SuccessiveFailures = $s.countSuccessiveCompleteFailures
        Entries            = (@($s.synchronizedEntryCountByType | Where-Object { $_ }) | ForEach-Object { "$($_.key)=$($_.value)" }) -join ', '
        PausedByToolAt     = if ($pausedFor) { $state.PausedAt } else { $null }
        PausedFor          = $pausedFor
    }
}
