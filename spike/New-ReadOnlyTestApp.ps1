#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication
<#
.SYNOPSIS
    権限の検証用に、読み取り系の委任スコープだけを要求するアプリ登録（パブリッククライアント）を作る。

.DESCRIPTION
    Test-ParseExpression.ps1 を「読み取り系だけのトークン」で実行するための準備。
    Microsoft Graph Command Line Tools は過去に同意したスコープをすべてトークンに含めるため、
    スコープを絞った試験には専用のアプリ登録が要る。

    このスクリプトはテナントに書き込む（アプリ登録とサービスプリンシパルを作る）。ツール本体ではなく、検証の準備用。
      - 要求するスコープ: Microsoft Graph の委任 Synchronization.Read.All、Application.Read.All だけ
      - パブリッククライアント（デバイスコードフロー用）。シークレットも証明書も作らない
      - 同意（管理者の同意を含む）はしない。初回サインインの同意画面で、サインインする管理者が判断する
      - 同じ表示名のアプリ登録があれば作らずに、それを使う

    実行には、Application.ReadWrite.All を含むトークンでサインインする（Microsoft Graph Command Line Tools を使う）。

.EXAMPLE
    ./New-ReadOnlyTestApp.ps1 -TenantId <検証テナントのID> -UseDeviceCode
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TenantId,
    [string]$DisplayName = 'CloudSyncStaging read-only permission test',
    [switch]$UseDeviceCode
)

$ErrorActionPreference = 'Stop'
$graphAppId = '00000003-0000-0000-c000-000000000000'
$readOnlyScopes = 'Synchronization.Read.All', 'Application.Read.All'

function Connect-GraphWithDeviceCode {
    param([string]$TenantId, [string[]]$Scopes)
    $authority = "https://login.microsoftonline.com/$TenantId"
    $cid = '14d82eec-204b-4c2f-b7e8-296a70dab67e'   # Microsoft Graph Command Line Tools
    $scopeText = ($Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) -join ' '
    $dc = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/devicecode" -Body @{ client_id = $cid; scope = $scopeText }
    Write-Host $dc.message
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [int]$dc.interval
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        try {
            $tok = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/token" -Body @{
                grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $cid; device_code = $dc.device_code
            }
        }
        catch {
            $err = $null
            try { $err = $_.ErrorDetails.Message | ConvertFrom-Json } catch { }
            if ($err -and $err.error -eq 'authorization_pending') { continue }
            if ($err -and $err.error -eq 'slow_down') { $interval += 5; continue }
            $reason = if ($err) { "$($err.error): $(($err.error_description -split "`r?`n")[0])" } else { $_.Exception.Message }
            throw "デバイスコードでのサインインに失敗しました: $reason"
        }
        Connect-MgGraph -AccessToken (ConvertTo-SecureString $tok.access_token -AsPlainText -Force) -NoWelcome
        $tok = $null
        return
    }
    throw 'デバイスコードの有効期限が切れました。もう一度実行してください。'
}

function Invoke-Graph {
    param([string]$Method, [string]$Path, [object]$Body)
    $p = @{ Method = $Method; Uri = "https://graph.microsoft.com$Path"; OutputType = 'PSObject' }
    if ($null -ne $Body) { $p.Body = $Body | ConvertTo-Json -Depth 20 -Compress; $p.ContentType = 'application/json' }
    Invoke-MgGraphRequest @p
}

if ($UseDeviceCode) { Connect-GraphWithDeviceCode -TenantId $TenantId -Scopes 'Application.ReadWrite.All' }
else { Connect-MgGraph -TenantId $TenantId -Scopes 'Application.ReadWrite.All' -NoWelcome }

# Microsoft Graph の委任スコープの ID を、テナントの Graph サービスプリンシパルから引く
$graphSp = Invoke-Graph GET "/v1.0/servicePrincipals(appId='$graphAppId')?`$select=id,oauth2PermissionScopes"
$resourceAccess = foreach ($name in $readOnlyScopes) {
    $s = $graphSp.oauth2PermissionScopes | Where-Object { $_.value -eq $name } | Select-Object -First 1
    if (-not $s) { throw "Microsoft Graph の委任スコープ $name が見つかりません" }
    [ordered]@{ id = $s.id; type = 'Scope' }
}

$escaped = $DisplayName.Replace("'", "''")
$existing = @((Invoke-Graph GET "/v1.0/applications?`$filter=displayName eq '$escaped'&`$select=id,appId,displayName").value)
if ($existing.Count -gt 1) { throw "表示名「$DisplayName」のアプリ登録が $($existing.Count) 件あります。整理してから実行してください" }

if ($existing.Count -eq 1) {
    $app = $existing[0]
    Write-Host "既存のアプリ登録を使います: $($app.displayName)"
}
else {
    $app = Invoke-Graph POST '/v1.0/applications' ([ordered]@{
            displayName            = $DisplayName
            description            = 'CloudSyncStaging の権限検証用。Microsoft Graph の読み取り系委任スコープだけを要求する。検証が終わったら削除してよい'
            signInAudience         = 'AzureADMyOrg'
            isFallbackPublicClient = $true
            publicClient           = @{ redirectUris = @('https://login.microsoftonline.com/common/oauth2/nativeclient') }
            requiredResourceAccess = @([ordered]@{ resourceAppId = $graphAppId; resourceAccess = @($resourceAccess) })
        })
    Write-Host "アプリ登録を作りました: $($app.displayName)"
}

$sp = @((Invoke-Graph GET "/v1.0/servicePrincipals?`$filter=appId eq '$($app.appId)'&`$select=id,appId").value)
if (-not $sp) {
    $null = Invoke-Graph POST '/v1.0/servicePrincipals' @{ appId = $app.appId }
    Write-Host 'サービスプリンシパルを作りました'
}

Write-Host ''
Write-Host "アプリケーション (クライアント) ID: $($app.appId)"
Write-Host "要求するスコープ: $($readOnlyScopes -join ', ')（同意はまだしていません）"
Write-Host "次に実行する例: ./Test-ParseExpression.ps1 -TenantId $TenantId -ClientId $($app.appId) -Scopes $($readOnlyScopes -join ', ') -UseDeviceCode"
Disconnect-MgGraph | Out-Null
