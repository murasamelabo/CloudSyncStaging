function Start-CssWebUI {
    <#
    .SYNOPSIS
        Web UI を開く。式エディター、単体テスト、全体実行の 3 タブと、同期の制御
        （ステージング開始、反映、取り消し、一時停止、再開）を画面から使える。
    .DESCRIPTION
        Pode（Microsoft 公式ではない OSS。MIT ライセンス）で、この PC の 127.0.0.1 だけに待ち受け、既定のブラウザーで開く。
        サービスには登録しない。画面の「終了」を押すか、このコンソールで Ctrl+C を押すと止まる。

        サインインは Connect-CssGraph で済ませておく（-TenantId と -ClientId を渡すと、ここでデバイスコードでサインインする）。
        同期の制御（Graph への書き込み）は、画面の確認ダイアログで内容を確かめてから行う。
        画面は起動のたびに作るトークンを付けて API を呼び、ほかのサイトやほかのホスト名からの呼び出しは受け付けない。
        トークンは画面にもログにも出さない。
    .PARAMETER AdSnapshotPath
        AD のスナップショット（Export-CssAdSnapshot で書き出したもの）。省略すると LDAP で読む（-Server、-Credential）
    .PARAMETER Port
        待ち受けるポート。0（既定）なら空いているポートを使う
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
        [string]$ClientId
    )
    if (-not (Get-Module Pode)) {
        if (-not (Get-Module -ListAvailable Pode)) {
            throw 'Pode モジュールがありません。Install-PSResource Pode -Scope CurrentUser で入れてください（Pode は Microsoft 公式ではない OSS で、MIT ライセンスです）'
        }
        Import-Module Pode -Global -ErrorAction Stop
    }
    if (-not $script:CssConnection) {
        if ($TenantId -and $ClientId) { Connect-CssGraph -TenantId $TenantId -ClientId $ClientId }
        else { throw '先に Connect-CssGraph でサインインしてください（-TenantId と -ClientId を渡すと、ここでサインインします）' }
    }
    $ws = Resolve-CssWorkspace $WorkspacePath -Create
    $snap = if ($AdSnapshotPath) { (Resolve-Path -LiteralPath $AdSnapshotPath).ProviderPath } else { $null }
    if ($Port -eq 0) {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $Port = $probe.LocalEndpoint.Port
        $probe.Stop()
    }
    $shared = New-CssWebShared -WorkspacePath $ws -AdSnapshotPath $snap -Server $Server -Credential $Credential -Port $Port
    Write-Host "Web UI: http://127.0.0.1:$Port/"
    Write-Host "作業フォルダー: $ws"
    Write-Host '終わるときは、画面の「終了」を押すか、ここで Ctrl+C を押してください'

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
                $html = [System.IO.File]::ReadAllText((Join-Path $s.WebRoot 'app.html')).Replace('__CSS_TOKEN__', $s.Token)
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

            Add-PodeRoute -Method Get -Path '/api/:name' -ScriptBlock {
                $r = & (Get-Module CloudSyncStaging) { param($s, $e) Invoke-CssWebApi -Shared $s -Method GET -Name "$($e.Parameters['name'])" -Query $e.Query -Data $null } $using:shared $WebEvent
                Write-PodeJsonResponse -Value $r.Body -StatusCode $r.Status -Depth 30
            }

            Add-PodeRoute -Method Post -Path '/api/:name' -ScriptBlock {
                $r = & (Get-Module CloudSyncStaging) { param($s, $e) Invoke-CssWebApi -Shared $s -Method POST -Name "$($e.Parameters['name'])" -Query $e.Query -Data $e.Data } $using:shared $WebEvent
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
        Write-Host 'Web UI を止めました'
        try {
            $st = Get-CssSyncJobStatus -WorkspacePath $ws
            if ($st.Code -eq 'Paused') {
                $since = if ($st.PausedFor) { "（ツールで停止してから $([int]$st.PausedFor.TotalMinutes) 分）" } else { '' }
                Write-Warning "同期ジョブは一時停止したままです$since。止めたままにしないよう、確認が済んだら反映か取り消しをしてください"
            }
        }
        catch { }
    }
}
