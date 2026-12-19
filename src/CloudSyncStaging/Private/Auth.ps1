# サインイン（トークンの取得）。ほかのファイルの変数に頼らないので、tools/Register-CssApp.ps1 からも読み込んで使う。
#
# 既定はブラウザーでのサインイン（認可コード + PKCE）。既定のブラウザーで Microsoft のサインインの画面を開き、
# サインインが済むと、ブラウザーが http://localhost:<空いているポート> に戻ってくるので、それをこの PC の中だけで受け取る。
# デスクトップ アプリが MSAL でシステムのブラウザーを使ってサインインするときと同じ流れ（RFC 8252）。
# アプリ登録には、リダイレクト URI（モバイル アプリケーションとデスクトップ アプリケーション）に http://localhost が要る（localhost はポートを問わない）。
# ブラウザーを開けない環境や、別の端末でサインインするときは、デバイスコード（Get-CssDeviceCodeToken）を使う。
# トークンは表示しない。戻り値（トークン エンドポイントの応答）は呼び出し側がすぐに SecureString にする。
# 表示の文言は I18n.ps1 の Get-CssText で選ぶ。Get-CssText がまだなければ（このファイルだけを読み込んだときなど）、
# 同じフォルダーの I18n.ps1 を読み込む（読み込み直しても害はない）。

if (-not (Get-Command Get-CssText -CommandType Function -ErrorAction Ignore)) { . (Join-Path $PSScriptRoot 'I18n.ps1') }

function ConvertTo-CssBase64Url {
    param([byte[]]$Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-CssPkce {
    <# PKCE の検証子と、その SHA-256（チャレンジ）、state を作る #>
    param([string]$Verifier)
    if (-not $Verifier) {
        $b = [byte[]]::new(32); [System.Security.Cryptography.RandomNumberGenerator]::Fill($b); $Verifier = ConvertTo-CssBase64Url $b
    }
    $s = [byte[]]::new(16); [System.Security.Cryptography.RandomNumberGenerator]::Fill($s)
    [pscustomobject]@{
        Verifier  = $Verifier
        Challenge = ConvertTo-CssBase64Url ([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::ASCII.GetBytes($Verifier)))
        State     = ConvertTo-CssBase64Url $s
    }
}

function Get-CssLoopbackPort {
    <# 127.0.0.1 で空いているポートを 1 つ選ぶ #>
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = ([System.Net.IPEndPoint]$l.LocalEndpoint).Port; $l.Stop()
    $p
}

function New-CssAuthorizeUrl {
    param([string]$LoginEndpoint, [string]$TenantId, [string]$ClientId, [string]$ScopeText, [string]$RedirectUri, $Pkce)
    $q = [ordered]@{
        client_id = $ClientId; response_type = 'code'; redirect_uri = $RedirectUri; response_mode = 'query'; scope = $ScopeText
        state = $Pkce.State; code_challenge = $Pkce.Challenge; code_challenge_method = 'S256'; prompt = 'select_account'
    }
    "$LoginEndpoint/$TenantId/oauth2/v2.0/authorize?" + (($q.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join '&')
}

function Resolve-CssAuthResponse {
    <# リダイレクトで戻ってきたクエリを確かめる。state が違う、エラーが返った、コードがない、のときは例外 #>
    param([System.Collections.Specialized.NameValueCollection]$Query, [string]$ExpectedState, [string]$What = (Get-CssText 'サインイン' 'Sign-in'))
    if ($Query['error']) { throw (Get-CssText "$($What)に失敗しました: $($Query['error']) $(($Query['error_description'] -split "`r?`n")[0])" "$What failed: $($Query['error']) $(($Query['error_description'] -split "`r?`n")[0])") }
    if ($Query['state'] -cne $ExpectedState) { throw (Get-CssText "$($What)の応答の state が一致しません（ほかのサイトからの応答の可能性があるので、受け付けません）" "The state in the response doesn't match ($What). The response may have come from another site, so it was rejected") }
    # NameValueCollection は、そのまま返すとキーの並びに展開されるので、包んで返す
    , $Query
}

function Wait-CssLoopbackRedirect {
    <#
    http://localhost:<Port>/ で、ブラウザーが戻ってくるのを 1 回だけ待ち、クエリを返す。この PC の中からの接続だけを受ける。
    クエリのない要求（favicon など）は 404 を返して待ち続ける。
    #>
    param([int]$Port, [int]$TimeoutSec = 300, [string]$DoneMessage = (Get-CssText 'サインインが終わりました。このタブを閉じて、PowerShell に戻ってください。' 'Sign-in is complete. Close this tab and go back to PowerShell.'))
    $h = [System.Net.HttpListener]::new()
    $h.Prefixes.Add("http://localhost:$Port/")
    $h.Start()
    try {
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        $task = $h.GetContextAsync()
        while ($true) {
            # 短く区切って待つ（Ctrl+C で止められるように）
            while (-not $task.Wait(500)) { if ((Get-Date) -gt $deadline) { throw (Get-CssText "ブラウザーからの応答を $TimeoutSec 秒待ちましたが、ありませんでした" "No response from the browser after waiting $TimeoutSec seconds") } }
            $ctx = $task.Result
            $q = $ctx.Request.QueryString
            $remote = $ctx.Request.RemoteEndPoint.Address
            if (-not [System.Net.IPAddress]::IsLoopback($remote) -or -not ($q['code'] -or $q['error'] -or $q['admin_consent'])) {
                $ctx.Response.StatusCode = 404; $ctx.Response.Close()
                $task = $h.GetContextAsync(); continue
            }
            $msg = if ($q['error']) { Get-CssText "失敗しました: $([System.Net.WebUtility]::HtmlEncode($q['error']))。PowerShell の表示を確かめてください。" "Failed: $([System.Net.WebUtility]::HtmlEncode($q['error'])). Check the output in PowerShell." } else { [System.Net.WebUtility]::HtmlEncode($DoneMessage) }
            $lang = Get-CssText 'ja' 'en'
            $html = "<!DOCTYPE html><html lang=`"$lang`"><head><meta charset=`"utf-8`"><title>CloudSyncStaging</title></head>" +
            "<body style=`"font-family:sans-serif;margin:3em;color:#1f2328`"><h1 style=`"font-size:1.4em`">CloudSyncStaging</h1><p>$msg</p></body></html>"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
            $ctx.Response.ContentType = 'text/html; charset=utf-8'
            $ctx.Response.Headers['Cache-Control'] = 'no-store'
            # 長さを決めて送り切ってから閉じる（すぐ後に待ち受けを止めるので、そうしないとブラウザーに届かないことがある）
            $ctx.Response.ContentLength64 = $bytes.Length
            $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.OutputStream.Close(); $ctx.Response.Close()
            return , $q
        }
    }
    finally { $h.Stop(); $h.Close() }
}

function Open-CssBrowser {
    <# 既定のブラウザーで開く。開けないとき（または環境変数 CSS_AUTH_NO_BROWSER が 1 のとき）は、URL を開いてもらう #>
    param([string]$Url, [string]$What = (Get-CssText 'サインイン' 'Sign-in'))
    if ($env:CSS_AUTH_NO_BROWSER -eq '1') { Write-Host (Get-CssText "次の URL をブラウザーで開いてください（$What）:`n$Url" "Open this URL in a browser ($What):`n$Url"); return }
    try { Start-Process $Url -ErrorAction Stop; Write-Host (Get-CssText "ブラウザーを開きました（$What）。開かないときは、次の URL を開いてください:`n$Url" "Opened the browser ($What). If it doesn't open, open this URL:`n$Url") }
    catch { Write-Host (Get-CssText "ブラウザーを開けませんでした。次の URL をブラウザーで開いてください（$What）:`n$Url" "Couldn't open the browser. Open this URL in a browser ($What):`n$Url") }
}

function Invoke-CssTokenRequest {
    <# トークン エンドポイントを呼ぶ。失敗したときはエラーの種類だけを返す（本文は出さない） #>
    param([string]$LoginEndpoint, [string]$TenantId, [hashtable]$Form)
    try {
        $tok = Invoke-RestMethod -Method Post -Uri "$LoginEndpoint/$TenantId/oauth2/v2.0/token" -Body $Form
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

function Get-CssBrowserToken {
    <# ブラウザーでサインインし（認可コード + PKCE）、トークン エンドポイントの応答を返す #>
    param(
        [Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$ClientId, [Parameter(Mandatory)][string]$ScopeText,
        [string]$LoginEndpoint = 'https://login.microsoftonline.com', [int]$TimeoutSec = 300
    )
    $pkce = New-CssPkce
    $port = Get-CssLoopbackPort
    $redirect = "http://localhost:$port"
    $url = New-CssAuthorizeUrl -LoginEndpoint $LoginEndpoint -TenantId $TenantId -ClientId $ClientId -ScopeText $ScopeText -RedirectUri $redirect -Pkce $pkce
    Open-CssBrowser -Url $url -What (Get-CssText 'サインイン' 'Sign-in')
    $q = Wait-CssLoopbackRedirect -Port $port -TimeoutSec $TimeoutSec
    $null = Resolve-CssAuthResponse -Query $q -ExpectedState $pkce.State
    if (-not $q['code']) { throw (Get-CssText 'サインインの応答に認可コードがありません' 'The sign-in response has no authorization code') }
    $r = Invoke-CssTokenRequest -LoginEndpoint $LoginEndpoint -TenantId $TenantId -Form @{
        grant_type = 'authorization_code'; client_id = $ClientId; code = $q['code']; redirect_uri = $redirect; code_verifier = $pkce.Verifier; scope = $ScopeText
    }
    if (-not $r.Ok) {
        $hint = if ($r.Description -like 'AADSTS50011*') { Get-CssText '（アプリ登録のリダイレクト URI に http://localhost がありません。tools/Register-CssApp.ps1 -ClientId で足せます）' ' (the app registration has no http://localhost redirect URI. You can add it with tools/Register-CssApp.ps1 -ClientId)' } else { '' }
        throw (Get-CssText "サインインに失敗しました: $($r.Error) $($r.Description)$hint" "Sign-in failed: $($r.Error) $($r.Description)$hint")
    }
    $r.Token
}

function Get-CssDeviceCodeToken {
    <# デバイスコードでサインインし、トークン エンドポイントの応答を返す。コードの有効期限（約 15 分）まで待つ #>
    param(
        [Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$ClientId, [Parameter(Mandatory)][string]$ScopeText,
        [string]$LoginEndpoint = 'https://login.microsoftonline.com'
    )
    $dc = Invoke-RestMethod -Method Post -Uri "$LoginEndpoint/$TenantId/oauth2/v2.0/devicecode" -Body @{ client_id = $ClientId; scope = $ScopeText }
    Write-Host $dc.message
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [int]$dc.interval
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        $r = Invoke-CssTokenRequest -LoginEndpoint $LoginEndpoint -TenantId $TenantId -Form @{ grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $ClientId; device_code = $dc.device_code }
        if ($r.Ok) { return $r.Token }
        if ($r.Error -eq 'authorization_pending') { continue }
        if ($r.Error -eq 'slow_down') { $interval += 5; continue }
        throw (Get-CssText "デバイスコードでのサインインに失敗しました: $($r.Error) $($r.Description)" "Device code sign-in failed: $($r.Error) $($r.Description)")
    }
    throw (Get-CssText 'デバイスコードの有効期限が切れました。もう一度実行してください' 'The device code expired. Run the command again')
}
