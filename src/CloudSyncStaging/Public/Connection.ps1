function Connect-CssGraph {
    <#
    .SYNOPSIS
        サインインし、Cloud Sync の同期ジョブ（AD2AADProvisioning）を見つける。
        Signs in and finds the Cloud Sync sync job (AD2AADProvisioning).
    .DESCRIPTION
        既定では、既定のブラウザーで Microsoft のサインインの画面を開く。サインインが済むと、ブラウザーが
        http://localhost:<空いているポート> に戻り、それをこの PC の中で受け取ってトークンにする（認可コード + PKCE。
        MSAL がシステムのブラウザーでサインインするときと同じ流れ）。
        ブラウザーを開けない環境や、別の端末でサインインするときは -UseDeviceCode を付ける。
        アプリ登録（パブリック クライアント）のクライアント ID が要る。ブラウザーでサインインするには、アプリ登録の
        リダイレクト URI（モバイル アプリケーションとデスクトップ アプリケーション）に http://localhost が要る
        （tools/Register-CssApp.ps1 が設定する）。デバイスコードでサインインするには、パブリック クライアント フローの許可が要る。
        委任のスコープは既定で Synchronization.ReadWrite.All、Application.Read.All、User.Read.All。
        グループを評価する（Invoke-CssDiff -ObjectType Group など）ときは -IncludeGroups を付け、GroupMember.Read.All も求める
        （アプリ登録にこのアクセス許可と管理者の同意が要る。tools/Register-CssApp.ps1 -IncludeGroups で足せる）。
        構成が複数あるときは -ServicePrincipalId で選ぶ。トークンはメモリーにだけ置き、表示しない。
        By default, opens the Microsoft sign-in page in the default browser. After you sign in, the browser comes back to
        http://localhost:<free port>, which is received on this PC and turned into a token (authorization code + PKCE,
        the same flow MSAL uses when it signs in with the system browser).
        Where a browser can't be opened, or to sign in on another device, add -UseDeviceCode.
        You need the client ID of an app registration (public client). To sign in with a browser, the app registration needs
        http://localhost as a redirect URI (Mobile and desktop applications), which tools/Register-CssApp.ps1 sets.
        To sign in with a device code, public client flows must be allowed.
        The default delegated scopes are Synchronization.ReadWrite.All, Application.Read.All, and User.Read.All.
        To evaluate groups (Invoke-CssDiff -ObjectType Group and so on), add -IncludeGroups to also request GroupMember.Read.All
        (the app registration needs this permission with admin consent; tools/Register-CssApp.ps1 -IncludeGroups adds it).
        If there's more than one configuration, choose one with -ServicePrincipalId. The token is kept only in memory and is never shown.
    .EXAMPLE
        Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
    .EXAMPLE
        Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID> -UseDeviceCode
    .EXAMPLE
        Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID> -IncludeGroups
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ClientId,
        [string[]]$Scopes = $script:CssDefaultScopes,
        [string]$ServicePrincipalId,
        [switch]$UseDeviceCode,
        [switch]$IncludeGroups
    )
    if ($IncludeGroups -and $Scopes -notcontains $script:CssGroupScope) { $Scopes = @($Scopes) + $script:CssGroupScope }
    $scopeText = (($Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) + 'offline_access') -join ' '
    $token = if ($UseDeviceCode) { Get-CssDeviceCodeToken -TenantId $TenantId -ClientId $ClientId -ScopeText $scopeText -LoginEndpoint $script:CssLoginEndpoint }
    else { Get-CssBrowserToken -TenantId $TenantId -ClientId $ClientId -ScopeText $scopeText -LoginEndpoint $script:CssLoginEndpoint }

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
        Lock               = [object]::new()   # トークンの更新を 1 つずつにする鍵（並列の呼び出しのため）
    }
    Set-CssToken $token
    $token = $null
    Write-Host (Get-CssText "トークンのスコープ: $($script:CssConnection.GrantedScopes -join ', ')" "Token scopes: $($script:CssConnection.GrantedScopes -join ', ')")

    if (-not $ServicePrincipalId) {
        # 構成のサービスプリンシパルは表示名がドメイン名になるので、アプリケーション テンプレートで探す
        $sps = @(Invoke-CssGraphPagedGet -Path "/v1.0/servicePrincipals?`$filter=applicationTemplateId eq '$script:CssCloudSyncAppTemplateId'&`$select=id,displayName,applicationTemplateId" -What (Get-CssText 'Cloud Sync 構成の検索' 'Searching for Cloud Sync configurations'))
        if ($sps.Count -eq 0) { throw (Get-CssText 'Cloud Sync の構成が見つかりません' 'No Cloud Sync configuration was found') }
        if ($sps.Count -gt 1) {
            $list = ($sps | ForEach-Object { "$($_.displayName) ($($_.id))" }) -join ', '
            throw (Get-CssText "Cloud Sync の構成が $($sps.Count) 件あります。-ServicePrincipalId で選んでください: $list" "Found $($sps.Count) Cloud Sync configurations. Choose one with -ServicePrincipalId: $list")
        }
        $ServicePrincipalId = $sps[0].id
        $script:CssConnection.ConfigurationName = $sps[0].displayName
    }
    $jobs = @(Invoke-CssGraphPagedGet -Path "/v1.0/servicePrincipals/$ServicePrincipalId/synchronization/jobs" -What (Get-CssText '同期ジョブの取得' 'Getting the sync jobs') | Where-Object { $_.templateId -eq $script:CssJobTemplateId })
    if ($jobs.Count -ne 1) { throw (Get-CssText "テンプレート $script:CssJobTemplateId の同期ジョブが $($jobs.Count) 件あります" "Found $($jobs.Count) sync jobs with template $script:CssJobTemplateId") }
    $script:CssConnection.ServicePrincipalId = $ServicePrincipalId
    $script:CssConnection.JobId = $jobs[0].id
    Write-Host (Get-CssText "構成: $($script:CssConnection.ConfigurationName)  ジョブ: $($jobs[0].id)" "Configuration: $($script:CssConnection.ConfigurationName)  Job: $($jobs[0].id)")
}

function Disconnect-CssGraph {
    <#
    .SYNOPSIS
        メモリーにあるトークンと接続の情報を消す
        Clears the token and the connection information from memory.
    #>
    [CmdletBinding()]
    param()
    $script:CssConnection = $null
    Write-Host (Get-CssText 'サインインの情報を消しました' 'Cleared the sign-in information')
}

function Get-CssSyncJobStatus {
    <#
    .SYNOPSIS
        同期ジョブの状態。停止中かどうか、最後の実行、隔離、ツールで停止してからの経過時間を返す。
        Gets the sync job status: whether it's paused, the last run, quarantine, and how long ago the tool paused it.
    .NOTES
        restart の直後の 1 分ほどは、最後の実行が state=Failed、timeEnded=0001-01-01 になる。
        リセットの印で実際の失敗ではないので、LastExecutionReset を true にする。
        For about a minute after a restart, the last run has state=Failed and timeEnded=0001-01-01.
        This marks the reset and isn't a real failure, so LastExecutionReset is set to true.
    #>
    [CmdletBinding()]
    param([string]$WorkspacePath)
    $res = Invoke-CssGraphRequest -Method GET -Path (Get-CssJobPath)
    Assert-CssGraphOk $res (Get-CssText '同期ジョブの状態の取得' 'Getting the sync job status')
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
        Quarantine         = if ($s.quarantine) { Get-CssText "$($s.quarantine.reason)（$($s.quarantine.currentBegan) から）" "$($s.quarantine.reason) (since $($s.quarantine.currentBegan))" } else { $null }
        SuccessiveFailures = $s.countSuccessiveCompleteFailures
        Entries            = (@($s.synchronizedEntryCountByType | Where-Object { $_ }) | ForEach-Object { "$($_.key)=$($_.value)" }) -join ', '
        PausedByToolAt     = if ($pausedFor) { $state.PausedAt } else { $null }
        PausedFor          = $pausedFor
    }
}

function Set-CssLanguage {
    <#
    .SYNOPSIS
        表示の言語（メッセージ、確認の文言、Web UI の既定、レポート）を切り替える。
        Switches the display language (messages, confirmation prompts, the Web UI default and reports).
    .DESCRIPTION
        ja（日本語）か en（英語）。既定は、環境変数 CSS_LANGUAGE、なければ OS の表示言語で決まる。
        ja (Japanese) or en (English). The default comes from the CSS_LANGUAGE environment variable, or else the OS display language.
    .EXAMPLE
        Set-CssLanguage en
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('ja', 'en')][string]$Language)
    $script:CssLanguage = $Language
}

function Get-CssLanguage {
    <#
    .SYNOPSIS
        今の表示の言語（ja か en）を返す。
        Returns the current display language (ja or en).
    #>
    [CmdletBinding()]
    param()
    $script:CssLanguage
}
