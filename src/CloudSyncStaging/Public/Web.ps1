function Start-CssWebUI {
    <#
    .SYNOPSIS
        Web UI を開く。式エディター、単体テスト、全体実行の 3 タブと、同期の制御
        （ステージング開始、反映、取り消し、一時停止、再開）を画面から使える。
        Opens the Web UI. It has three tabs (Expression editor, Single-user test, and Full run) and sync control
        (start staging, publish, undo, pause, and resume).
    .DESCRIPTION
        Pode（Microsoft 公式ではない OSS。MIT ライセンス）で、この PC の 127.0.0.1 だけに待ち受け、既定のブラウザーで開く。
        サービスには登録しない。画面の「終了」を押すか、このコンソールで Ctrl+C を押すと止まる。
        Uses Pode (open-source software under the MIT license, not an official Microsoft product) to listen only on 127.0.0.1 on this PC, and opens the Web UI in the default browser.
        It isn't registered as a service. It stops when you select "Quit" in the Web UI or press Ctrl+C in this console.

        サインインは Connect-CssGraph で済ませておく（-TenantId と -ClientId を渡すと、ここでサインインする。既定はブラウザー、
        -UseDeviceCode を付けるとデバイスコード）。
        同期の制御（Graph への書き込み）は、画面の確認ダイアログで内容を確かめてから行う。
        画面は起動のたびに作るトークンを付けて API を呼び、ほかのサイトやほかのホスト名からの呼び出しは受け付けない。
        トークンは画面にもログにも出さない。
        Sign in first with Connect-CssGraph (or pass -TenantId and -ClientId to sign in here: with a browser by default,
        or with a device code if you add -UseDeviceCode).
        Sync control (writes to Graph) runs only after you check the details in the confirmation dialog.
        The Web UI calls the API with a token created at each startup, and calls from other sites or other host names are rejected.
        The token is never shown in the Web UI or in logs.
    .PARAMETER AdSnapshotPath
        AD のスナップショット（Export-CssAdSnapshot で書き出したもの）。省略すると LDAP で読む（-Server、-Credential）
        An AD snapshot (exported with Export-CssAdSnapshot). If omitted, AD is read over LDAP (-Server, -Credential).
    .PARAMETER Port
        待ち受けるポート。0（既定）なら空いているポートを使う
        The port to listen on. 0 (the default) uses a free port.
    .PARAMETER ThrottleLimit
        単体テストと全体実行で、parseExpression を並列で呼ぶ数（既定 8。1 なら 1 件ずつ）
        How many parseExpression calls run in parallel in the single-user test and full run (default 8; 1 runs them one at a time).
    .PARAMETER UseDeviceCode
        -TenantId と -ClientId でサインインするときに、ブラウザーではなくデバイスコードを使う
        When signing in with -TenantId and -ClientId, uses a device code instead of a browser.
    .PARAMETER IncludeGroups
        -TenantId と -ClientId でサインインするときに、グループを読むアクセス許可（GroupMember.Read.All）も求める。
        画面でグループを評価し、Entra のグループと比べるときに要る（アプリ登録にこのアクセス許可と管理者の同意が要る）。
        サインイン済みの PowerShell では今のサインインを使うので、付けても効かない。新しい PowerShell で起動する
        When signing in with -TenantId and -ClientId, also requests the permission to read groups (GroupMember.Read.All).
        It's needed to evaluate groups in the Web UI and compare them with Entra groups (the app registration needs this permission with admin consent).
        It has no effect in a PowerShell session that's already signed in, because the current sign-in is used. Start the Web UI in a new session.
    .EXAMPLE
        Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
        Start-CssWebUI
    .EXAMPLE
        Start-CssWebUI -AdSnapshotPath .\ad-snapshot.json -TenantId <テナント ID> -ClientId <アプリ ID>
    #>
    [CmdletBinding()]
    param(
        [string]$WorkspacePath,
        [string]$AdSnapshotPath,
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [ValidateRange(0, 65535)][int]$Port = 0,
        [switch]$NoBrowser,
        [string]$TenantId,
        [string]$ClientId,
        [ValidateRange(1, 16)][int]$ThrottleLimit = $script:CssDefaultThrottleLimit,
        [switch]$UseDeviceCode,
        [switch]$IncludeGroups
    )
    if (-not (Get-Module Pode)) {
        if (-not (Get-Module -ListAvailable Pode)) {
            throw (Get-CssText 'Pode モジュールがありません。Install-PSResource Pode -Scope CurrentUser で入れてください（Pode は Microsoft 公式ではない OSS で、MIT ライセンスです）' "The Pode module isn't installed. Install it with Install-PSResource Pode -Scope CurrentUser (Pode is open-source software under the MIT license and isn't an official Microsoft product)")
        }
        Import-Module Pode -Global -ErrorAction Stop
    }
    if (-not $script:CssConnection) {
        if ($TenantId -and $ClientId) { Connect-CssGraph -TenantId $TenantId -ClientId $ClientId -UseDeviceCode:$UseDeviceCode -IncludeGroups:$IncludeGroups }
        else { throw (Get-CssText '先に Connect-CssGraph でサインインしてください（-TenantId と -ClientId を渡すと、ここでサインインします）' 'Sign in first with Connect-CssGraph (or pass -TenantId and -ClientId to sign in here)') }
    }
    $ws = Resolve-CssWorkspace $WorkspacePath -Create
    $snap = if ($AdSnapshotPath) { (Resolve-Path -LiteralPath $AdSnapshotPath).ProviderPath } else { $null }
    if ($Port -eq 0) {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $Port = $probe.LocalEndpoint.Port
        $probe.Stop()
    }
    $shared = New-CssWebShared -WorkspacePath $ws -AdSnapshotPath $snap -Server $Server -Credential $Credential -Port $Port -ThrottleLimit $ThrottleLimit
    Write-Host "Web UI: http://127.0.0.1:$Port/"
    Write-Host (Get-CssText "作業フォルダー: $ws" "Workspace folder: $ws")
    Write-Host (Get-CssText '終わるときは、画面の「終了」を押すか、ここで Ctrl+C を押してください' 'To stop, select "Quit" in the Web UI or press Ctrl+C here')

    try {
        Start-PodeServer -Threads 4 -Quiet -Browse:(-not $NoBrowser) -ScriptBlock {
            # 127.0.0.1 だけで待ち受ける（ほかの PC からはつながらない）
            Add-PodeEndpoint -Address 127.0.0.1 -Port $Port -Protocol Http

            # Host ヘッダー（DNS リバインディング対策）、Origin、トークンを確かめる
            Add-PodeMiddleware -Name 'css-guard' -ScriptBlock {
                $s = $using:shared
                $hosts = @("127.0.0.1:$($s.Port)", "localhost:$($s.Port)")
                if ($hosts -notcontains "$($WebEvent.Request.Headers['Host'])") { Set-PodeResponseStatus -Code 403 -NoErrorPage; return $false }
                if ($WebEvent.Path -like '/api/*') {
                    $origin = "$($WebEvent.Request.Headers['Origin'])"
                    if ($origin -and ($hosts | ForEach-Object { "http://$_" }) -notcontains $origin) { Set-PodeResponseStatus -Code 403 -NoErrorPage; return $false }
                    if ("$($WebEvent.Request.Headers['X-Css-Token'])" -cne $s.Token) { Set-PodeResponseStatus -Code 403 -NoErrorPage; return $false }
                }
                Set-PodeHeader -Name 'Cache-Control' -Value 'no-store'
                Set-PodeHeader -Name 'X-Content-Type-Options' -Value 'nosniff'
                Set-PodeHeader -Name 'Referrer-Policy' -Value 'no-referrer'
                return $true
            }

            Add-PodeRoute -Method Get -Path '/' -ScriptBlock {
                $s = $using:shared
                # app.html に、起動ごとのトークン（__CSS_TOKEN__）と既定の言語（__CSS_LANG__）を入れる
                $html = & (Get-Module CloudSyncStaging) { param($s) Get-CssWebAppHtml -Shared $s } $s
                Set-PodeHeader -Name 'Content-Security-Policy' -Value "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
                Write-PodeHtmlResponse -Value $html
            }

            Add-PodeRoute -Method Get -Path '/assets/:name' -ScriptBlock {
                $s = $using:shared
                $types = @{ 'app.css' = 'text/css'; 'common.css' = 'text/css'; 'primer.css' = 'text/css'; 'app.js' = 'application/javascript'; 'builder.js' = 'application/javascript'; 'common.js' = 'application/javascript'; 'octicons.js' = 'application/javascript' }
                $name = "$($WebEvent.Parameters['name'])"
                if (-not $types.ContainsKey($name)) { Set-PodeResponseStatus -Code 404 -NoErrorPage; return }
                Write-PodeTextResponse -Value ([System.IO.File]::ReadAllText((Join-Path $s.WebRoot $name))) -ContentType "$($types[$name]); charset=utf-8"
            }

            # 表示の言語は、画面が要求ごとに送る X-Css-Lang ヘッダー（ja か en。Invoke-CssWebApi で確かめる）
            Add-PodeRoute -Method Get -Path '/api/:name' -ScriptBlock {
                $r = & (Get-Module CloudSyncStaging) { param($s, $e) Invoke-CssWebApi -Shared $s -Method GET -Name "$($e.Parameters['name'])" -Query $e.Query -Data $null -Language "$($e.Request.Headers['X-Css-Lang'])" } $using:shared $WebEvent
                Write-PodeJsonResponse -Value $r.Body -StatusCode $r.Status -Depth 30
            }

            Add-PodeRoute -Method Post -Path '/api/:name' -ScriptBlock {
                $r = & (Get-Module CloudSyncStaging) { param($s, $e) Invoke-CssWebApi -Shared $s -Method POST -Name "$($e.Parameters['name'])" -Query $e.Query -Data $e.Data -Language "$($e.Request.Headers['X-Css-Lang'])" } $using:shared $WebEvent
                Write-PodeJsonResponse -Value $r.Body -StatusCode $r.Status -Depth 30
                if ($r.Shutdown) { Close-PodeServer }
            }

            # 全体実行のレポート（作業フォルダーの reports にあるものだけ）
            Add-PodeRoute -Method Get -Path '/reports/:name' -ScriptBlock {
                $s = $using:shared
                $name = "$($WebEvent.Parameters['name'])"
                $path = Join-Path $s.WorkspacePath "reports/$name"
                if ($name -notmatch '^diff-\d{8}-\d{6}\.(html|json|csv)$' -or -not (Test-Path -LiteralPath $path)) { Set-PodeResponseStatus -Code 404 -NoErrorPage; return }
                Set-PodeHeader -Name 'X-Frame-Options' -Value 'SAMEORIGIN'
                Write-PodeFileResponse -Path $path
            }
        }
    }
    finally {
        $j = $shared.Job
        if ($j -and $j.PowerShell) { try { $j.PowerShell.Stop(); $j.PowerShell.Dispose() } catch { } }
        $script:CssParseCacheDirty = $true
        Save-CssParseCache
        Write-Host (Get-CssText 'Web UI を止めました' 'Stopped the Web UI')
        try {
            $st = Get-CssSyncJobStatus -WorkspacePath $ws
            if ($st.Code -eq 'Paused') {
                $since = if ($st.PausedFor) { Get-CssText "（ツールで停止してから $([int]$st.PausedFor.TotalMinutes) 分）" " ($([int]$st.PausedFor.TotalMinutes) minutes since the tool paused it)" } else { '' }
                Write-Warning (Get-CssText "同期ジョブは一時停止したままです$since。止めたままにしないよう、確認が済んだら反映か取り消しをしてください" "The sync job is still paused$since. Don't leave it paused: when you finish checking, publish or undo")
            }
        }
        catch { }
    }
}
