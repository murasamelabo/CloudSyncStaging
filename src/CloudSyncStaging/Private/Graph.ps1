# Graph の呼び出し（許可リスト、トークン、再試行）

$script:CssGraphEndpoint = 'https://graph.microsoft.com'
$script:CssLoginEndpoint = 'https://login.microsoftonline.com'
$script:CssCloudSyncAppTemplateId = '1a4721b3-e57f-4451-ae87-ef078703ec94'   # Cloud Sync 構成のアプリケーション テンプレート
$script:CssJobTemplateId = 'AD2AADProvisioning'
$script:CssDefaultScopes = @('Synchronization.ReadWrite.All', 'Application.Read.All', 'User.Read.All')
# グループを評価するときに足すスコープ（Connect-CssGraph -IncludeGroups）。グループとメンバーを読む（読み取りだけ）
$script:CssGroupScope = 'GroupMember.Read.All'
# グループを読めるスコープ（どれかがあればよい）
$script:CssGroupReadScopes = @('GroupMember.Read.All', 'Group.Read.All', 'Group.ReadWrite.All', 'Directory.Read.All', 'Directory.ReadWrite.All')
$script:CssMaxRetry = 5
# $filter の in に入れられる値の数（Graph の上限）
$script:CssGraphInLimit = 15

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
    @{ Method = 'GET'; Write = $false; Pattern = '^/v1\.0/groups\?[^/]*$' }
    @{ Method = 'GET'; Write = $false; Pattern = "^/v1\.0/groups/$guid/members\?[^/]*$" }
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
    if ($pathPart -match '\.\.|%2e|%2f|%5c|\\') { throw (Get-CssText "許可リストにない Graph 呼び出しを拒否しました（パスに使えない文字）: $Method $pathPart" "Rejected a Graph call that isn't on the allowlist (the path has characters that aren't allowed): $Method $pathPart") }
    $rule = $script:CssAllowedRequests | Where-Object { $_.Method -eq $Method -and $Path -cmatch $_.Pattern } | Select-Object -First 1
    if (-not $rule) { throw (Get-CssText "許可リストにない Graph 呼び出しを拒否しました: $Method $pathPart" "Rejected a Graph call that isn't on the allowlist: $Method $pathPart") }
    if ($Path -cmatch '/restart$') {
        # restart は resetScope が空のものだけ（ポータルの「プロビジョニングの再起動」と同じ）
        $criteria = $null
        if ($Body) { $criteria = ($Body | ConvertFrom-Json -AsHashtable)['criteria'] }
        if ($criteria -and $criteria['resetScope']) { throw (Get-CssText "restart の resetScope は空だけ許可しています: $($criteria['resetScope'])" "Only an empty resetScope is allowed for restart: $($criteria['resetScope'])") }
    }
    if ($Method -eq 'PUT') {
        $doc = $Body | ConvertFrom-Json -AsHashtable -Depth 200
        if (-not $doc.ContainsKey('synchronizationRules')) { throw (Get-CssText 'スキーマの PUT の本文に synchronizationRules がありません' 'The body of the schema update (PUT) has no synchronizationRules') }
    }
    $rule
}

function ConvertFrom-CssSecureString([securestring]$Value) {
    [System.Net.NetworkCredential]::new('', $Value).Password
}

function Request-CssToken {
    <# トークン エンドポイントを呼ぶ（Auth.ps1 の Invoke-CssTokenRequest）。失敗したときはエラーの種類だけを返す #>
    param([string]$TenantId, [hashtable]$Form)
    Invoke-CssTokenRequest -LoginEndpoint $script:CssLoginEndpoint -TenantId $TenantId -Form $Form
}

function Set-CssToken {
    param($Token)
    $script:CssConnection.AccessToken = ConvertTo-SecureString $Token.access_token -AsPlainText -Force
    $script:CssConnection.RefreshToken = if ($Token.refresh_token) { ConvertTo-SecureString $Token.refresh_token -AsPlainText -Force } else { $null }
    $script:CssConnection.ExpiresAt = (Get-Date).AddSeconds([int]$Token.expires_in)
    $script:CssConnection.GrantedScopes = @($Token.scope -split ' ' | ForEach-Object { $_ -replace '^https://graph\.microsoft\.com/', '' } | Where-Object { $_ })
}

function Get-CssAccessToken {
    if (-not $script:CssConnection -or -not $script:CssConnection.AccessToken) { throw (Get-CssText '先に Connect-CssGraph でサインインしてください' 'Sign in first with Connect-CssGraph') }
    if ((Get-Date).AddMinutes(5) -ge $script:CssConnection.ExpiresAt) {
        $c = $script:CssConnection
        # 並列の呼び出し（Invoke-CssParsePrefetch）では、ランスペースが同じ接続を使う。更新は鍵を取って 1 つずつ行う
        $lock = if ($c.PSObject.Properties['Lock']) { $c.Lock } else { $null }
        if ($lock) { [System.Threading.Monitor]::Enter($lock) }
        try {
            if ((Get-Date).AddMinutes(5) -ge $c.ExpiresAt) {
                if (-not $c.RefreshToken) { throw (Get-CssText 'トークンの有効期限が切れます。Connect-CssGraph でサインインし直してください' 'The token is about to expire. Sign in again with Connect-CssGraph') }
                $r = Request-CssToken -TenantId $c.TenantId -Form @{
                    grant_type    = 'refresh_token'
                    client_id     = $c.ClientId
                    refresh_token = (ConvertFrom-CssSecureString $c.RefreshToken)
                    scope         = (($c.Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) + 'offline_access') -join ' '
                }
                if (-not $r.Ok) { throw (Get-CssText "トークンの更新に失敗しました（$($r.Error)）。Connect-CssGraph でサインインし直してください" "Couldn't refresh the token ($($r.Error)). Sign in again with Connect-CssGraph") }
                Set-CssToken $r.Token
                Write-Verbose (Get-CssText 'トークンを更新しました' 'Refreshed the token')
            }
        }
        finally { if ($lock) { [System.Threading.Monitor]::Exit($lock) } }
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
        [string]$Body,
        # 高度なクエリ（ConsistencyLevel: eventual）。グループのメンバーの $select に要る
        [switch]$Eventual
    )
    $rule = Test-CssGraphAllowed -Method $Method -Path $Path -Body $Body
    if ($rule.Write) { Write-Verbose (Get-CssText "Graph に書き込みます: $Method $(($Path -split '\?')[0])" "Writing to Graph: $Method $(($Path -split '\?')[0])") }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 1; ; $attempt++) {
        $p = @{
            Method             = $Method
            Uri                = "$script:CssGraphEndpoint$Path"
            Headers            = @{ Authorization = "Bearer $(Get-CssAccessToken)" }
            SkipHttpErrorCheck = $true
        }
        if ($Eventual) { $p.Headers['ConsistencyLevel'] = 'eventual' }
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
            Write-Warning (Get-CssText "Graph が HTTP $status を返しました。$wait 秒待って再試行します（$attempt 回目）" "Graph returned HTTP $status. Retrying in $wait seconds (attempt $attempt)")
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
    $hint = if ($Response.Status -eq 401) { Get-CssText '（権限が足りない可能性があります。Synchronization.ReadWrite.All、Application.Read.All、User.Read.All が要ります）' ' (permissions may be missing: Synchronization.ReadWrite.All, Application.Read.All, and User.Read.All are required)' }
    elseif ($Response.Status -eq 403) { Get-CssText '（権限が足りない可能性があります。グループを読むには、Connect-CssGraph -IncludeGroups でサインインし直してください。アプリ登録に GroupMember.Read.All と管理者の同意が要ります）' ' (permissions may be missing. To read groups, sign in again with Connect-CssGraph -IncludeGroups. The app registration needs GroupMember.Read.All with admin consent)' }
    else { '' }
    throw (Get-CssText "$What に失敗しました: $(Get-CssGraphErrorText $Response)$hint" "$What failed: $(Get-CssGraphErrorText $Response)$hint")
}

function Invoke-CssGraphPagedGet {
    <# @odata.nextLink をたどって value を全部返す。次のページも許可リストで確かめる #>
    param([Parameter(Mandatory)][string]$Path, [string]$What = (Get-CssText '一覧の取得' 'Getting the list'), [switch]$Eventual)
    $next = $Path
    while ($next) {
        $res = Invoke-CssGraphRequest -Method GET -Path $next -Eventual:$Eventual
        Assert-CssGraphOk $res $What
        @($res.Body.value)
        $link = if ($res.Body.PSObject.Properties['@odata.nextLink']) { $res.Body.'@odata.nextLink' } else { $null }
        $next = if ($link) { $link -replace '^https://graph\.microsoft\.com', '' } else { $null }
    }
}

function Invoke-CssGraphLookup {
    <#
    .SYNOPSIS
        属性の値の一覧で、ユーザーかグループを探して返す（読み取りだけ）。
        値を 15 個ずつ $filter の in にまとめて問い合わせる。1 つずつ順に問い合わせると、人数に比例して時間がかかる（50 人で 12〜22 秒）。
        15 は Graph の上限（Learn の既知の問題: in は、フィルターの中の式が 15 個まで）
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('users', 'groups')][string]$Resource,
        [Parameter(Mandatory)][string]$Property,
        [string[]]$Values,
        [Parameter(Mandatory)][string]$Select,
        [string]$What
    )
    $list = @($Values | Where-Object { $_ })
    for ($i = 0; $i -lt $list.Count; $i += $script:CssGraphInLimit) {
        $quoted = @($list[$i..([math]::Min($i + $script:CssGraphInLimit, $list.Count) - 1)] | ForEach-Object { "'$($_ -replace "'", "''")'" })
        $filter = if ($quoted.Count -eq 1) { "$Property eq $($quoted[0])" } else { "$Property in ($($quoted -join ','))" }
        Invoke-CssGraphPagedGet -Path "/v1.0/${Resource}?`$filter=$([uri]::EscapeDataString($filter))&`$select=$Select" -What $What
    }
}

function Assert-CssGroupScope {
    <# グループを読めるスコープがトークンにあるか。なければ、サインインのし直し方を添えて例外にする #>
    $c = $script:CssConnection
    if (-not $c) { throw (Get-CssText '先に Connect-CssGraph でサインインしてください' 'Sign in first with Connect-CssGraph') }
    $granted = @($c.GrantedScopes)
    foreach ($s in $script:CssGroupReadScopes) { if ($granted -contains $s) { return } }
    throw (Get-CssText "グループを読む権限がトークンにありません（今のスコープ: $($granted -join ', ')）。Connect-CssGraph -IncludeGroups でサインインし直してください。アプリ登録に GroupMember.Read.All（委任）と管理者の同意が要ります（tools/Register-CssApp.ps1 -IncludeGroups で足せます）" "The token has no permission to read groups (current scopes: $($granted -join ', ')). Sign in again with Connect-CssGraph -IncludeGroups. The app registration needs GroupMember.Read.All (delegated) with admin consent (tools/Register-CssApp.ps1 -IncludeGroups adds it)")
}

function Get-CssJobPath {
    if (-not $script:CssConnection -or -not $script:CssConnection.JobId) { throw (Get-CssText '先に Connect-CssGraph でサインインし、同期ジョブを見つけてください' 'Sign in first with Connect-CssGraph, which also finds the sync job') }
    "/v1.0/servicePrincipals/$($script:CssConnection.ServicePrincipalId)/synchronization/jobs/$($script:CssConnection.JobId)"
}

function Get-CssParseExpressionPath {
    if (-not $script:CssConnection -or -not $script:CssConnection.ServicePrincipalId) { throw (Get-CssText '先に Connect-CssGraph でサインインしてください' 'Sign in first with Connect-CssGraph') }
    # ジョブ用の jobs/{id}/schema/parseExpression は Cloud Sync では 404 になる（spike/README.md）
    "/v1.0/servicePrincipals/$($script:CssConnection.ServicePrincipalId)/synchronization/templates/$script:CssJobTemplateId/schema/parseExpression"
}
