<#
.SYNOPSIS
    CloudSyncStaging で使うアプリ登録を作り、必要な管理者の同意を与える（準備用のスクリプト）。
    Creates the app registration that CloudSyncStaging uses and grants the required admin consent (a setup script).

.DESCRIPTION
    CloudSyncStaging（Connect-CssGraph、Start-CssWebUI）は、利用者の組織に登録したアプリ（パブリック クライアント）でサインインする。
    このスクリプトは、そのアプリ登録を作り、次のように設定する。同じ名前のアプリ登録があれば、それを確かめて足りないものだけを直す。
    CloudSyncStaging (Connect-CssGraph, Start-CssWebUI) signs in with an app (public client) registered in your organization.
    This script creates that app registration and configures it as follows. If an app registration with the same name exists, it checks it and fixes only what is missing.

    - シングル テナント
      Single tenant
    - リダイレクト URI（モバイル アプリケーションとデスクトップ アプリケーション）に http://localhost（ブラウザーでサインインするため）
      Redirect URI http://localhost under Mobile and desktop applications (for browser sign-in)
    - パブリック クライアント フローを許可する（-UseDeviceCode でデバイスコードのサインインも使えるように）
      Allow public client flows (so that device code sign-in with -UseDeviceCode also works)
    - Microsoft Graph の委任のアクセス許可: Synchronization.ReadWrite.All、Application.Read.All、User.Read.All
      （-IncludeGroups を付けると GroupMember.Read.All も。グループを評価するときに要る）
      Microsoft Graph delegated permissions: Synchronization.ReadWrite.All, Application.Read.All, User.Read.All
      (with -IncludeGroups, also GroupMember.Read.All, which is needed to evaluate groups)
    - エンタープライズ アプリケーション（サービス プリンシパル）を作る
      Creates the enterprise application (service principal)
    - テナント全体に管理者の同意を与える。与える前に、何に同意するかを出して確認を求める
      Grants tenant-wide admin consent. Before granting it, the script shows what will be consented to and asks for confirmation

    アプリ登録をポータルで作った場合（事前登録）は、-ClientId を付けて流すと、設定と同意を確かめ、足りないものだけを直す。
    事前登録のアプリをそのまま使うこともできる（このスクリプトは使わなくてもよい）。
    If you created the app registration in the portal (pre-registration), run the script with -ClientId to check its settings and consent and fix only what is missing.
    You can also use the pre-registered app as is (you do not have to use this script).

    このスクリプト自身のサインインは、既定のブラウザーで行う（認可コード + PKCE。ブラウザーが http://localhost に戻るのを、この PC の中で受け取る）。
    サインインのアプリは Microsoft Graph Command Line Tools（Microsoft Graph PowerShell のアプリ）で、
    委任のアクセス許可 Application.ReadWrite.All と DelegatedPermissionGrant.ReadWrite.All を求める。
    サインインする人には、クラウド アプリケーション管理者、アプリケーション管理者、特権ロール管理者のどれかのロールが要る。
    PowerShell 7 だけで動き、ほかのモジュールは要らない。
    このスクリプトは CloudSyncStaging のモジュールとは別に動く。Graph に書き込むのは、アプリ登録とサービス プリンシパルの作成・更新と、
    管理者の同意だけ。書き込む前に確認を求める（-WhatIf で何をするかだけを見る。サインインと読み取りはする。-Force で確認を省く）。
    シークレットや証明書は作らない（パブリック クライアントなので要らない）。トークンは表示せず、終わるときにメモリーから消す。
    The script itself signs in with the default browser (authorization code + PKCE; this PC receives the browser's redirect to http://localhost).
    It signs in with the Microsoft Graph Command Line Tools app (the Microsoft Graph PowerShell app) and requests
    the delegated permissions Application.ReadWrite.All and DelegatedPermissionGrant.ReadWrite.All.
    The person who signs in needs the Cloud Application Administrator, Application Administrator, or Privileged Role Administrator role.
    It needs only PowerShell 7 and no other modules.
    The script runs separately from the CloudSyncStaging module. It writes to Graph only to create or update the app registration and the service principal
    and to grant admin consent. It asks for confirmation before writing (-WhatIf only shows what it would do; it still signs in and reads. -Force skips the confirmation).
    It creates no secrets or certificates (a public client does not need them). It never shows tokens and clears them from memory when it ends.

.PARAMETER TenantId
    テナント ID（または onmicrosoft.com のドメイン名）
    Tenant ID (or the onmicrosoft.com domain name)
.PARAMETER DisplayName
    アプリ登録の名前。既定は CloudSyncStaging。同じ名前のアプリ登録があれば、それを使う
    Name of the app registration. The default is CloudSyncStaging. If an app registration with this name exists, the script uses it
.PARAMETER ClientId
    事前に登録したアプリのアプリケーション（クライアント）ID。設定と同意を確かめ、足りないものだけを直す
    Application (client) ID of a pre-registered app. The script checks its settings and consent and fixes only what is missing
.PARAMETER ConsentInBrowser
    管理者の同意を、Graph で与える代わりに、ブラウザーで Microsoft の同意の画面を開いて行う。同意が済むまで待つ
    Grants admin consent on the Microsoft consent page in the browser instead of through Graph. Waits until consent is complete
.PARAMETER SkipConsent
    同意は与えない（ほかの管理者が同意するとき）。ポータルでの同意のしかたと、同意の画面の URL を出す
    Does not grant consent (when another administrator consents). Shows how to consent in the portal and the URL of the consent page
.PARAMETER UseDeviceCode
    このスクリプトのサインインを、ブラウザーではなくデバイスコードで行う（ブラウザーを開けない環境、別の端末でサインインするときなど）
    Signs in with a device code instead of the browser (for example, when a browser cannot be opened or you sign in on another device)
.PARAMETER IncludeGroups
    委任のアクセス許可に GroupMember.Read.All（グループとメンバーを読む）を足し、同意する。グループを評価する（Connect-CssGraph -IncludeGroups）ときに要る
    Adds the delegated permission GroupMember.Read.All (read groups and their members) and consents to it. Needed to evaluate groups (Connect-CssGraph -IncludeGroups)
.PARAMETER ConsentWaitMinutes
    -ConsentInBrowser のときに同意を待つ時間（分）。既定 10
    Minutes to wait for consent with -ConsentInBrowser. The default is 10

.EXAMPLE
    ./tools/Register-CssApp.ps1 -TenantId contoso.onmicrosoft.com
    アプリ登録「CloudSyncStaging」を作り（あれば確かめ）、確認の後に管理者の同意を与える
    Creates the app registration "CloudSyncStaging" (or checks it if it exists) and grants admin consent after confirmation
.EXAMPLE
    ./tools/Register-CssApp.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>
    ポータルで作ったアプリ登録の設定と同意を確かめる
    Checks the settings and consent of an app registration created in the portal
.EXAMPLE
    ./tools/Register-CssApp.ps1 -TenantId <テナント ID> -WhatIf
    何を作り、何に同意するかだけを見る（読み取りだけ）
    Only shows what would be created and consented to (read only)
#>
#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Name')]
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(ParameterSetName = 'Name')][string]$DisplayName = 'CloudSyncStaging',
    [Parameter(Mandatory, ParameterSetName = 'ClientId')][string]$ClientId,
    [switch]$ConsentInBrowser,
    [switch]$SkipConsent,
    [switch]$UseDeviceCode,
    [switch]$IncludeGroups,
    [switch]$Force,
    [int]$ConsentWaitMinutes = 10
)
$ErrorActionPreference = 'Stop'
if ($Force -and -not $WhatIfPreference) { $ConfirmPreference = 'None' }
# 表示の言語（Get-CssText）と、サインインの関数（ブラウザー、デバイスコード）は、CloudSyncStaging と同じものを使う
. (Join-Path $PSScriptRoot '../src/CloudSyncStaging/Private/I18n.ps1')
. (Join-Path $PSScriptRoot '../src/CloudSyncStaging/Private/Auth.ps1')

$graphAppId = '00000003-0000-0000-c000-000000000000'   # Microsoft Graph
$signInClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'   # Microsoft Graph Command Line Tools（Microsoft Graph PowerShell のアプリ）
$localRedirect = 'http://localhost'
$sep = Get-CssText '、' ', '
# CloudSyncStaging が求める委任のアクセス許可（Connect-CssGraph の既定と同じ）と、その用途
$needed = [ordered]@{
    'Synchronization.ReadWrite.All' = Get-CssText '同期ジョブとスキーマを読み、式を評価する（parseExpression）。同期ジョブの一時停止・再開と、ルールの書き換え（スキーマの PUT）' 'Read the sync job and its schema and evaluate expressions (parseExpression). Pause and resume the sync job and change the rules (PUT the schema)'
    'Application.Read.All'          = Get-CssText 'Cloud Sync の構成（サービス プリンシパル）を探す' 'Find the Cloud Sync configuration (service principal)'
    'User.Read.All'                 = Get-CssText 'Entra のユーザーの今の値を読み、予測と比べる' 'Read the current values of Entra users and compare them with the prediction'
}
if ($IncludeGroups) { $needed['GroupMember.Read.All'] = Get-CssText 'Entra のグループとメンバーの今の値を読み、予測と比べる（Connect-CssGraph -IncludeGroups）' 'Read the current values and members of Entra groups and compare them with the prediction (Connect-CssGraph -IncludeGroups)' }
$script:RegToken = $null

function Invoke-CssRegGraph {
    param([string]$Method, [string]$Uri, $Body)
    $p = @{ Method = $Method; Uri = "https://graph.microsoft.com/v1.0$Uri"; Authentication = 'Bearer'; Token = $script:RegToken }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Depth 10 -Compress); $p.ContentType = 'application/json' }
    Invoke-RestMethod @p
}
function Write-CssRegStep([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }
function Get-CssIdTokenClaim($Token) {
    # ID トークン（サインインした人の情報）から、名前とテナントを読む。アクセス トークンは読まない
    if (-not $Token.id_token) { return $null }
    $part = ($Token.id_token -split '\.')[1].Replace('-', '+').Replace('_', '/')
    $part = $part.PadRight($part.Length + (4 - $part.Length % 4) % 4, '=')
    [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($part)) | ConvertFrom-Json
}
function Get-CssConsentUrl([string]$AppId, [string]$Redirect, [string]$State) {
    $u = "https://login.microsoftonline.com/$TenantId/adminconsent?client_id=$AppId&redirect_uri=$([uri]::EscapeDataString($Redirect))"
    if ($State) { $u += "&state=$State" }
    $u
}

$result = [ordered]@{ TenantId = $TenantId; ClientId = $null; DisplayName = $null; Created = $false; Updated = $false; ConsentGranted = $false }
try {
    # 1. サインイン
    Write-CssRegStep (Get-CssText '1. サインインする' '1. Sign in')
    Write-Host (Get-CssText 'Microsoft Graph Command Line Tools（Microsoft Graph PowerShell のアプリ）でサインインします。' 'Signing in with Microsoft Graph Command Line Tools (the Microsoft Graph PowerShell app).')
    Write-Host (Get-CssText 'アプリ登録を作るために Application.ReadWrite.All、管理者の同意を与えるために DelegatedPermissionGrant.ReadWrite.All を求めます。' 'Requesting Application.ReadWrite.All to create the app registration and DelegatedPermissionGrant.ReadWrite.All to grant admin consent.')
    $scopeText = (@('Application.ReadWrite.All', 'DelegatedPermissionGrant.ReadWrite.All') | ForEach-Object { "https://graph.microsoft.com/$_" }) -join ' '
    $scopeText += ' openid profile'
    $tok = if ($UseDeviceCode) { Get-CssDeviceCodeToken -TenantId $TenantId -ClientId $signInClientId -ScopeText $scopeText }
    else { Get-CssBrowserToken -TenantId $TenantId -ClientId $signInClientId -ScopeText $scopeText }
    $script:RegToken = ConvertTo-SecureString $tok.access_token -AsPlainText -Force
    $claim = Get-CssIdTokenClaim $tok
    $tok = $null
    # テナントの名前は、読めれば出す（書き込む先を確かめられるように）
    $org = try { @((Invoke-CssRegGraph GET '/organization?$select=id,displayName').value)[0] } catch { $null }
    $result.TenantId = if ($org) { $org.id } elseif ($claim.tid) { $claim.tid } else { $TenantId }
    $tenantName = if ($org) { $org.displayName } else { $result.TenantId }
    $who = $claim.preferred_username
    Write-Host (Get-CssText ("サインインしました: テナント $tenantName（$($result.TenantId)）" + $(if ($who) { "、$who" })) ("Signed in: tenant $tenantName ($($result.TenantId))" + $(if ($who) { ", $who" })))

    # Microsoft Graph のサービス プリンシパルと、アクセス許可の ID
    $graphSp = Invoke-CssRegGraph GET "/servicePrincipals(appId='$graphAppId')?`$select=id,oauth2PermissionScopes"
    $scopeIds = [ordered]@{}
    foreach ($name in $needed.Keys) {
        $s = @($graphSp.oauth2PermissionScopes | Where-Object { $_.value -eq $name })[0]
        if (-not $s) { throw (Get-CssText "Microsoft Graph の委任のアクセス許可 $name が見つかりません" "The Microsoft Graph delegated permission $name was not found") }
        $scopeIds[$name] = $s.id
    }

    # 2. アプリ登録
    Write-CssRegStep (Get-CssText '2. アプリ登録' '2. App registration')
    $select = '$select=id,appId,displayName,signInAudience,isFallbackPublicClient,publicClient,requiredResourceAccess'
    if ($PSCmdlet.ParameterSetName -eq 'ClientId') {
        $app = @((Invoke-CssRegGraph GET "/applications?`$filter=appId eq '$ClientId'&$select").value)[0]
        if (-not $app) { throw (Get-CssText "アプリ ID $ClientId のアプリ登録が、このテナントにありません" "This tenant has no app registration with the app ID $ClientId") }
    }
    else {
        $apps = @((Invoke-CssRegGraph GET "/applications?`$filter=displayName eq '$($DisplayName -replace "'", "''")'&$select").value)
        if ($apps.Count -gt 1) { throw (Get-CssText "「$DisplayName」という名前のアプリ登録が $($apps.Count) 件あります。-ClientId で使うものを指定してください" "There are $($apps.Count) app registrations named `"$DisplayName`". Use -ClientId to specify the one to use") }
        $app = $apps[0]
    }

    $graphAccess = @($scopeIds.Values | ForEach-Object { @{ id = $_; type = 'Scope' } })
    $neededList = $needed.Keys -join $sep
    if (-not $app) {
        $what = Get-CssText "アプリ登録「$DisplayName」を作る（シングル テナント、リダイレクト URI $localRedirect、パブリック クライアント フローを許可、Microsoft Graph の委任のアクセス許可 $neededList）" "Create the app registration `"$DisplayName`" (single tenant, redirect URI $localRedirect, allow public client flows, Microsoft Graph delegated permissions $neededList)"
        if (-not $PSCmdlet.ShouldProcess((Get-CssText "テナント $tenantName" "tenant $tenantName"), $what)) {
            if ($WhatIfPreference) {
                $appTarget = Get-CssText "アプリ登録「$DisplayName」" "app registration `"$DisplayName`""
                $null = $PSCmdlet.ShouldProcess($appTarget, (Get-CssText 'エンタープライズ アプリケーション（サービス プリンシパル）を作る' 'Create the enterprise application (service principal)'))
                if (-not $SkipConsent) { $null = $PSCmdlet.ShouldProcess($appTarget, (Get-CssText "テナント全体に管理者の同意を与える（Microsoft Graph の $neededList）" "Grant tenant-wide admin consent (Microsoft Graph $neededList)")) }
            }
            else { Write-Host (Get-CssText 'アプリ登録を作らなかったので、ここで終わります。' 'The app registration was not created, so the script stops here.') }
            return
        }
        $app = Invoke-CssRegGraph POST '/applications' @{
            displayName            = $DisplayName
            signInAudience         = 'AzureADMyOrg'
            isFallbackPublicClient = $true
            publicClient           = @{ redirectUris = @($localRedirect) }
            requiredResourceAccess = @(@{ resourceAppId = $graphAppId; resourceAccess = $graphAccess })
            notes                  = Get-CssText 'CloudSyncStaging（Entra Cloud Sync の疑似ステージング）のサインインに使う。tools/Register-CssApp.ps1 で作成' 'Used to sign in to CloudSyncStaging (pseudo staging mode for Entra Cloud Sync). Created by tools/Register-CssApp.ps1'
        }
        $result.Created = $true
        Write-Host (Get-CssText "アプリ登録を作りました: $($app.displayName)（アプリ ID $($app.appId)）" "Created the app registration: $($app.displayName) (app ID $($app.appId))")
    }
    else {
        Write-Host (Get-CssText "アプリ登録があります: $($app.displayName)（アプリ ID $($app.appId)）" "The app registration exists: $($app.displayName) (app ID $($app.appId))")
        $fix = [System.Collections.Generic.List[string]]::new()
        $patch = @{}
        if ($app.isFallbackPublicClient -ne $true) { $fix.Add((Get-CssText 'パブリック クライアント フローを許可する' 'Allow public client flows')); $patch.isFallbackPublicClient = $true }
        $uris = @($app.publicClient.redirectUris | Where-Object { $_ })
        # ブラウザーでサインインするには、http://localhost（ポートは問わない）が要る
        if (-not @($uris | Where-Object { $_ -match '^http://localhost(:\d+)?/?$' }).Count) {
            $fix.Add((Get-CssText "リダイレクト URI（モバイル アプリケーションとデスクトップ アプリケーション）に $localRedirect を足す（ブラウザーでサインインするため）" "Add the redirect URI $localRedirect under Mobile and desktop applications (for browser sign-in)"))
            $patch.publicClient = @{ redirectUris = @(@($uris) + $localRedirect) }
        }
        $rra = @($app.requiredResourceAccess)
        $graphEntry = @($rra | Where-Object { $_.resourceAppId -eq $graphAppId })[0]
        $have = @($graphEntry.resourceAccess | Where-Object { $_.type -eq 'Scope' } | ForEach-Object { $_.id })
        $missing = @($scopeIds.Keys | Where-Object { $scopeIds[$_] -notin $have })
        if ($missing.Count) {
            $fix.Add((Get-CssText "Microsoft Graph の委任のアクセス許可 $($missing -join '、') を足す" "Add the Microsoft Graph delegated permissions $($missing -join ', ')"))
            $others = @($rra | Where-Object { $_.resourceAppId -ne $graphAppId } | ForEach-Object { @{ resourceAppId = $_.resourceAppId; resourceAccess = @($_.resourceAccess | ForEach-Object { @{ id = $_.id; type = $_.type } }) } })
            $kept = @($graphEntry.resourceAccess | ForEach-Object { @{ id = $_.id; type = $_.type } })
            $add = @($missing | ForEach-Object { @{ id = $scopeIds[$_]; type = 'Scope' } })
            $patch.requiredResourceAccess = @($others) + @(@{ resourceAppId = $graphAppId; resourceAccess = @($kept + $add) })
        }
        if ($app.signInAudience -ne 'AzureADMyOrg') { Write-Warning (Get-CssText "サインインできるアカウントの種類が $($app.signInAudience) です（このスクリプトは変えません。シングル テナントを勧めます）" "The supported account types are $($app.signInAudience) (this script does not change them; single tenant is recommended)") }
        if ($fix.Count) {
            $fixList = $fix -join $sep
            if ($PSCmdlet.ShouldProcess((Get-CssText "アプリ登録 $($app.displayName)（$($app.appId)）" "app registration $($app.displayName) ($($app.appId))"), (Get-CssText "直す: $fixList" "Fix: $fixList"))) {
                $null = Invoke-CssRegGraph PATCH "/applications/$($app.id)" $patch
                $result.Updated = $true
                Write-Host (Get-CssText "アプリ登録を直しました: $fixList" "Fixed the app registration: $fixList")
            }
        }
        else { Write-Host (Get-CssText "設定はそろっています（リダイレクト URI $localRedirect、パブリック クライアント フローを許可、Microsoft Graph の委任のアクセス許可 3 つ）。" "The settings are complete (redirect URI $localRedirect, public client flows allowed, 3 Microsoft Graph delegated permissions).") }
    }
    $result.ClientId = $app.appId
    $result.DisplayName = $app.displayName
    $appLabel = Get-CssText "$($app.displayName)（$($app.appId)）" "$($app.displayName) ($($app.appId))"

    # 3. エンタープライズ アプリケーション（サービス プリンシパル）
    Write-CssRegStep (Get-CssText '3. エンタープライズ アプリケーション（サービス プリンシパル）' '3. Enterprise application (service principal)')
    $sp = @((Invoke-CssRegGraph GET "/servicePrincipals?`$filter=appId eq '$($app.appId)'&`$select=id,appId,displayName").value)[0]
    if (-not $sp) {
        if (-not $PSCmdlet.ShouldProcess((Get-CssText "アプリ $($app.appId)" "app $($app.appId)"), (Get-CssText 'エンタープライズ アプリケーション（サービス プリンシパル）を作る。同意はこれに与える' 'Create the enterprise application (service principal). Consent is granted to it'))) {
            if ($WhatIfPreference -and -not $SkipConsent) { $null = $PSCmdlet.ShouldProcess($appLabel, (Get-CssText "テナント全体に管理者の同意を与える（Microsoft Graph の $neededList）" "Grant tenant-wide admin consent (Microsoft Graph $neededList)")) }
            elseif (-not $WhatIfPreference) { Write-Host (Get-CssText '作らなかったので、同意は与えられません。ここで終わります。' 'It was not created, so consent cannot be granted. The script stops here.') }
            return
        }
        for ($i = 1; ; $i++) {
            try { $sp = Invoke-CssRegGraph POST '/servicePrincipals' @{ appId = $app.appId }; break }
            catch { if ($i -ge 6) { throw }; Write-Host (Get-CssText "  アプリ登録がまだ行き渡っていないようです。5 秒待ってやり直します（$i 回目）" "  The app registration does not seem to have replicated yet. Retrying in 5 seconds (attempt $i)"); Start-Sleep -Seconds 5 }
        }
        Write-Host (Get-CssText "作りました（オブジェクト ID $($sp.id)）" "Created (object ID $($sp.id))")
    }
    else { Write-Host (Get-CssText "あります（オブジェクト ID $($sp.id)）" "Exists (object ID $($sp.id))") }

    # 4. 管理者の同意
    Write-CssRegStep (Get-CssText '4. 管理者の同意（テナント全体）' '4. Admin consent (tenant-wide)')
    $grantUri = "/oauth2PermissionGrants?`$filter=clientId eq '$($sp.id)' and consentType eq 'AllPrincipals' and resourceId eq '$($graphSp.id)'"
    $getGrant = { @((Invoke-CssRegGraph GET $grantUri).value)[0] }
    $grant = & $getGrant
    $granted = @("$($grant.scope)" -split '\s+' | Where-Object { $_ })
    $toGrant = @($needed.Keys | Where-Object { $_ -notin $granted })
    if (-not $toGrant.Count) {
        Write-Host (Get-CssText "同意は済んでいます（$neededList）。" "Consent is already granted ($neededList).")
        $result.ConsentGranted = $true
    }
    else {
        Write-Host (Get-CssText '次の委任のアクセス許可に、組織の全員に代わって同意します。' 'Consenting to the following delegated permissions on behalf of everyone in the organization.')
        foreach ($n in $toGrant) { Write-Host "  - $n`: $($needed[$n])" }
        Write-Host (Get-CssText '委任のアクセス許可なので、このアプリでサインインした人は、その人のロールで許される範囲でしか操作できません' 'These are delegated permissions, so people who sign in with this app can do only what their own roles allow')
        Write-Host (Get-CssText '（式の評価にも、同期ジョブを止めたりルールを書き換えたりするのにも、ハイブリッド ID 管理者、アプリケーション管理者、クラウド アプリケーション管理者のどれかのロールが要ります）。' '(to evaluate expressions, and also to pause the sync job or change the rules, they need the Hybrid Identity Administrator, Application Administrator, or Cloud Application Administrator role).')
        $url = Get-CssConsentUrl $app.appId $localRedirect
        $portalHow = Get-CssText 'ポータルの「アプリの登録」→ このアプリ →「API のアクセス許可」で「<テナント> に管理者の同意を与えます」を押す' 'go to App registrations > this app > API permissions in the portal and select "Grant admin consent for <tenant>"'
        if ($SkipConsent) {
            Write-Host (Get-CssText "`n同意は与えませんでした（-SkipConsent）。管理者に、$portalHow か、次の URL を開いて「承諾」を押してもらってください" "`nConsent was not granted (-SkipConsent). Ask an administrator to $portalHow, or to open the following URL and select Accept")
            Write-Host (Get-CssText '（URL の場合、承諾の後に localhost に接続できないという画面になりますが、同意は済んでいます）。' '(With the URL, a page saying that localhost cannot be reached appears after accepting, but consent is complete).')
            Write-Host $url
        }
        elseif ($ConsentInBrowser) {
            if ($PSCmdlet.ShouldProcess($appLabel, (Get-CssText 'ブラウザーで管理者の同意の画面を開き、同意が済むまで待つ' 'Open the admin consent page in the browser and wait until consent is complete'))) {
                Write-Host (Get-CssText "管理者のアカウントで、同意の画面の「承諾」を押してください（最大 $ConsentWaitMinutes 分待ちます）。" "With an administrator account, select Accept on the consent page (waiting up to $ConsentWaitMinutes minutes).")
                $pkce = New-CssPkce
                $port = Get-CssLoopbackPort
                $consentWhat = Get-CssText '管理者の同意' 'Admin consent'
                Open-CssBrowser -Url (Get-CssConsentUrl $app.appId "$($localRedirect):$port" $pkce.State) -What $consentWhat
                try {
                    $q = Wait-CssLoopbackRedirect -Port $port -TimeoutSec ($ConsentWaitMinutes * 60) -DoneMessage (Get-CssText '同意の結果を受け取りました。このタブを閉じて、PowerShell に戻ってください。' 'The consent result was received. Close this tab and return to PowerShell.')
                    $null = Resolve-CssAuthResponse -Query $q -ExpectedState $pkce.State -What $consentWhat
                    # 同意の記録が Graph で読めるようになるまで、少し待つことがある
                    for ($i = 0; $i -lt 6 -and -not $result.ConsentGranted; $i++) {
                        $g = & $getGrant
                        if (-not @($needed.Keys | Where-Object { $_ -notin @("$($g.scope)" -split '\s+') }).Count) { $result.ConsentGranted = $true } else { Start-Sleep -Seconds 5 }
                    }
                }
                catch { Write-Warning $_.Exception.Message }
                if ($result.ConsentGranted) { Write-Host (Get-CssText '同意を確かめました。' 'Verified the consent.') }
                else { Write-Warning (Get-CssText "同意を確かめられませんでした。同意した後に、-ClientId $($app.appId) を付けてこのスクリプトを流し直すと確かめられます" "Could not verify the consent. After consenting, run this script again with -ClientId $($app.appId) to verify it") }
            }
        }
        elseif ($PSCmdlet.ShouldProcess($appLabel, (Get-CssText "テナント全体に管理者の同意を与える（Microsoft Graph の $($toGrant -join '、')）" "Grant tenant-wide admin consent (Microsoft Graph $($toGrant -join ', '))"))) {
            try {
                $scope = (@($granted) + $toGrant | Select-Object -Unique) -join ' '
                if ($grant) { $null = Invoke-CssRegGraph PATCH "/oauth2PermissionGrants/$($grant.id)" @{ scope = $scope } }
                else { $null = Invoke-CssRegGraph POST '/oauth2PermissionGrants' @{ clientId = $sp.id; consentType = 'AllPrincipals'; resourceId = $graphSp.id; scope = $scope } }
                $result.ConsentGranted = $true
                Write-Host (Get-CssText "同意を与えました: $scope" "Granted consent: $scope")
            }
            catch {
                Write-Warning (Get-CssText "同意を与えられませんでした: $($_.Exception.Message)" "Could not grant consent: $($_.Exception.Message)")
                Write-Warning (Get-CssText "サインインした人のロールが足りない可能性があります。クラウド アプリケーション管理者などのロールを持つ管理者に、$portalHow か、次の URL を開いて同意してもらってください" "The signed-in user might not have a sufficient role. Ask an administrator with a role such as Cloud Application Administrator to $portalHow, or to open the following URL and consent")
                Write-Host $url
            }
        }
    }

    # 5. 次にすること
    Write-CssRegStep (Get-CssText '5. 次にすること' '5. Next steps')
    Write-Host (Get-CssText "テナント ID: $($result.TenantId)" "Tenant ID: $($result.TenantId)")
    Write-Host (Get-CssText "アプリ ID:   $($result.ClientId)" "App ID:    $($result.ClientId)")
    if (-not $result.ConsentGranted) { Write-Host (Get-CssText '管理者の同意が済むまで、CloudSyncStaging のサインインはできません（同意を求める画面が出ます）。' 'You cannot sign in to CloudSyncStaging until admin consent is granted (a consent prompt appears).') }
    Write-Host (Get-CssText 'CloudSyncStaging は、次のコマンドで始めます（リポジトリのフォルダーで）。' 'Start CloudSyncStaging with the following commands (in the repository folder).')
    Write-Host "  Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1"
    Write-Host "  Start-CssWebUI -TenantId $($result.TenantId) -ClientId $($result.ClientId)"
    [pscustomobject]$result
}
finally {
    if ($script:RegToken) { $script:RegToken = $null; Write-Host (Get-CssText "`nトークンをメモリーから消しました。" "`nCleared the token from memory.") }
}
