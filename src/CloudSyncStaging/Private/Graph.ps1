# Graph の呼び出し（許可リスト、トークン、再試行）

$script:CssGraphEndpoint = 'https://graph.microsoft.com'
$script:CssLoginEndpoint = 'https://login.microsoftonline.com'
$script:CssCloudSyncAppTemplateId = '1a4721b3-e57f-4451-ae87-ef078703ec94'   # Cloud Sync 構成のアプリケーション テンプレート
$script:CssJobTemplateId = 'AD2AADProvisioning'
$script:CssDefaultScopes = @('Synchronization.ReadWrite.All', 'Application.Read.All', 'User.Read.All')
$script:CssMaxRetry = 5

# 接続の状態。トークンは SecureString で持ち、表示もファイル出力もしない
$script:CssConnection = $null

$guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$job = "^/v1\.0/servicePrincipals/$guid/synchronization/jobs/[A-Za-z0-9._-]+"
$script:CssAllowedRequests = @(
    # 読み取り
    @{ Method = 'GET'; Write = $false; Pattern = '^/v1\.0/servicePrincipals\?[^/]*$' }
    @{ Method = 'GET'; Write = $false; Pattern = "^/v1\.0/servicePrincipals/$guid/synchronization/jobs/?$" }
    @{ Method = 'GET'; Write = $false; Pattern = "$job$" }
    @{ Method = 'GET'; Write = $false; Pattern = "$job/schema$" }
    @{ Method = 'POST'; Write = $false; Pattern = "^/v1\.0/servicePrincipals/$guid/synchronization/templates/[A-Za-z0-9._-]+/schema/parseExpression$" }
    @{ Method = 'GET'; Write = $false; Pattern = '^/v1\.0/users\?[^/]*$' }
    # 書き込み（同期の制御だけ）
    @{ Method = 'POST'; Write = $true; Pattern = "$job/pause$" }
    @{ Method = 'POST'; Write = $true; Pattern = "$job/start$" }
    @{ Method = 'POST'; Write = $true; Pattern = "$job/restart$" }
    @{ Method = 'PUT'; Write = $true; Pattern = "$job/schema$" }
)
Remove-Variable guid, job

function Test-CssGraphAllowed {
    <# 許可リストにない呼び出しは送る前に例外にする。許可したルールを返す #>
    param([string]$Method, [string]$Path, [string]$Body)
    $pathPart = ($Path -split '\?', 2)[0]
    if ($pathPart -match '\.\.|%2e|%2f|%5c|\\') { throw "許可リストにない Graph 呼び出しを拒否しました（パスに使えない文字）: $Method $pathPart" }
    $rule = $script:CssAllowedRequests | Where-Object { $_.Method -eq $Method -and $Path -cmatch $_.Pattern } | Select-Object -First 1
    if (-not $rule) { throw "許可リストにない Graph 呼び出しを拒否しました: $Method $pathPart" }
    if ($Path -cmatch '/restart$') {
        # restart は resetScope が空のものだけ（ポータルの「プロビジョニングを再開する」と同じ）
        $criteria = $null
        if ($Body) { $criteria = ($Body | ConvertFrom-Json -AsHashtable)['criteria'] }
        if ($criteria -and $criteria['resetScope']) { throw "restart の resetScope は空だけ許可しています: $($criteria['resetScope'])" }
    }
    if ($Method -eq 'PUT') {
        $doc = $Body | ConvertFrom-Json -AsHashtable -Depth 200
        if (-not $doc.ContainsKey('synchronizationRules')) { throw 'スキーマの PUT の本文に synchronizationRules がありません' }
    }
    $rule
}

function ConvertFrom-CssSecureString([securestring]$Value) {
    [System.Net.NetworkCredential]::new('', $Value).Password
}

function Request-CssToken {
    <# トークン エンドポイントを呼ぶ。失敗したときはエラーの種類だけを返す（本文は出さない） #>
    param([string]$TenantId, [hashtable]$Form)
    try {
        $tok = Invoke-RestMethod -Method Post -Uri "$script:CssLoginEndpoint/$TenantId/oauth2/v2.0/token" -Body $Form
        return @{ Ok = $true; Token = $tok }
    }
    catch {
        $err = $null
        try { $err = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
        $code = if ($err) { $err.error } else { 'request_failed' }
        $desc = if ($err) { ($err.error_description -split "`r?`n")[0] } else { $_.Exception.Message }
        return @{ Ok = $false; Error = $code; Description = $desc }
    }
}

function Set-CssToken {
    param($Token)
    $script:CssConnection.AccessToken = ConvertTo-SecureString $Token.access_token -AsPlainText -Force
    $script:CssConnection.RefreshToken = if ($Token.refresh_token) { ConvertTo-SecureString $Token.refresh_token -AsPlainText -Force } else { $null }
    $script:CssConnection.ExpiresAt = (Get-Date).AddSeconds([int]$Token.expires_in)
    $script:CssConnection.GrantedScopes = @($Token.scope -split ' ' | ForEach-Object { $_ -replace '^https://graph\.microsoft\.com/', '' } | Where-Object { $_ })
}

function Get-CssAccessToken {
    if (-not $script:CssConnection -or -not $script:CssConnection.AccessToken) { throw '先に Connect-CssGraph でサインインしてください' }
    if ((Get-Date).AddMinutes(5) -ge $script:CssConnection.ExpiresAt) {
        if (-not $script:CssConnection.RefreshToken) { throw 'トークンの有効期限が切れます。Connect-CssGraph でサインインし直してください' }
        $c = $script:CssConnection
        $r = Request-CssToken -TenantId $c.TenantId -Form @{
            grant_type    = 'refresh_token'
            client_id     = $c.ClientId
            refresh_token = (ConvertFrom-CssSecureString $c.RefreshToken)
            scope         = (($c.Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) + 'offline_access') -join ' '
        }
        if (-not $r.Ok) { throw "トークンの更新に失敗しました（$($r.Error)）。Connect-CssGraph でサインインし直してください" }
        Set-CssToken $r.Token
        Write-Verbose 'トークンを更新しました'
    }
    ConvertFrom-CssSecureString $script:CssConnection.AccessToken
}

function Invoke-CssGraphRequest {
    <#
    .SYNOPSIS
        許可リストを確かめてから Graph を呼ぶ。429 と 5xx の一部は Retry-After に従って再試行する。
        戻り値: Status、Ok、Body（JSON を解析したもの）、Raw（本文の文字列）、ElapsedMs
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [string]$Body
    )
    $rule = Test-CssGraphAllowed -Method $Method -Path $Path -Body $Body
    if ($rule.Write) { Write-Verbose "Graph に書き込みます: $Method $(($Path -split '\?')[0])" }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 1; ; $attempt++) {
        $p = @{
            Method             = $Method
            Uri                = "$script:CssGraphEndpoint$Path"
            Headers            = @{ Authorization = "Bearer $(Get-CssAccessToken)" }
            SkipHttpErrorCheck = $true
        }
        if ($PSBoundParameters.ContainsKey('Body')) {
            $p.Body = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $p.ContentType = 'application/json; charset=utf-8'
        }
        $resp = Invoke-WebRequest @p
        $status = [int]$resp.StatusCode
        if ($status -in 429, 502, 503, 504 -and $attempt -le $script:CssMaxRetry) {
            $wait = [math]::Min(60, [math]::Pow(2, $attempt))
            $ra = $resp.Headers['Retry-After']
            if ($ra) { $sec = 0; if ([int]::TryParse([string]@($ra)[0], [ref]$sec)) { $wait = [math]::Max(1, $sec) } }
            Write-Warning "Graph が HTTP $status を返しました。$wait 秒待って再試行します（$attempt 回目）"
            Start-Sleep -Seconds $wait
            continue
        }
        break
    }
    $sw.Stop()
    $raw = $resp.Content
    if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
    $parsed = $null
    if ($raw) { try { $parsed = $raw | ConvertFrom-Json -Depth 200 -DateKind String } catch { $parsed = $null } }
    [pscustomobject]@{
        Status    = $status
        Ok        = ($status -ge 200 -and $status -lt 300)
        Body      = $parsed
        Raw       = $raw
        ElapsedMs = $sw.ElapsedMilliseconds
    }
}

function Get-CssGraphErrorText {
    param($Response)
    if ($Response.Body -and $Response.Body.PSObject.Properties['error'] -and $Response.Body.error) {
        return "$($Response.Body.error.code): $($Response.Body.error.message)"
    }
    "HTTP $($Response.Status)"
}

function Assert-CssGraphOk {
    param($Response, [string]$What)
    if ($Response.Ok) { return }
    $hint = if ($Response.Status -eq 401) { '（権限が足りない可能性があります。Synchronization.ReadWrite.All、Application.Read.All、User.Read.All が要ります）' } else { '' }
    throw "$What に失敗しました: $(Get-CssGraphErrorText $Response)$hint"
}

function Invoke-CssGraphPagedGet {
    <# @odata.nextLink をたどって value を全部返す。次のページも許可リストで確かめる #>
    param([Parameter(Mandatory)][string]$Path, [string]$What = '一覧の取得')
    $next = $Path
    while ($next) {
        $res = Invoke-CssGraphRequest -Method GET -Path $next
        Assert-CssGraphOk $res $What
        @($res.Body.value)
        $link = if ($res.Body.PSObject.Properties['@odata.nextLink']) { $res.Body.'@odata.nextLink' } else { $null }
        $next = if ($link) { $link -replace '^https://graph\.microsoft\.com', '' } else { $null }
    }
}

function Get-CssJobPath {
    if (-not $script:CssConnection -or -not $script:CssConnection.JobId) { throw '先に Connect-CssGraph でサインインし、同期ジョブを見つけてください' }
    "/v1.0/servicePrincipals/$($script:CssConnection.ServicePrincipalId)/synchronization/jobs/$($script:CssConnection.JobId)"
}

function Get-CssParseExpressionPath {
    if (-not $script:CssConnection -or -not $script:CssConnection.ServicePrincipalId) { throw '先に Connect-CssGraph でサインインしてください' }
    # ジョブ用の jobs/{id}/schema/parseExpression は Cloud Sync では 404 になる（spike/README.md）
    "/v1.0/servicePrincipals/$($script:CssConnection.ServicePrincipalId)/synchronization/templates/$script:CssJobTemplateId/schema/parseExpression"
}
