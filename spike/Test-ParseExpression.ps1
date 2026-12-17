#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication
<#
.SYNOPSIS
    開発ステップ1の検証。Cloud Sync の同期ジョブに対して parseExpression が使えるか、
    必要な権限は何かを確かめる。

.DESCRIPTION
    呼び出す Graph API は次の4つだけで、Invoke-ReadOnlyGraph の許可リストで強制する。
      GET  /servicePrincipals                                                  Cloud Sync 構成のサービスプリンシパルを探す
      GET  /servicePrincipals/{id}/synchronization/jobs                        同期ジョブの一覧
      GET  /servicePrincipals/{id}/synchronization/jobs/{jobId}/schema         現行スキーマ
      POST /servicePrincipals/{id}/synchronization/jobs/{jobId}/schema/parseExpression  式の評価（書き込みなし）
      GET  /servicePrincipals/{id}/synchronization/templates                   テンプレートの一覧（ジョブの評価が使えないときの代わり）
      POST /servicePrincipals/{id}/synchronization/templates/{templateId}/schema/parseExpression  テンプレートのスキーマで式の評価（書き込みなし）
    スキーマの PUT、ジョブの start / restart、provisionOnDemand は呼ばない。

    確かめること
      1. 権限: どのスコープのトークンで parseExpression が通るか（トークンのスコープと結果を記録）
      2. 基本動作: 単純な属性参照、任意の式、構文エラー、複数値属性
      3. definition（ソースのオブジェクト定義）と targetAttributeDefinition を渡したときの違い
      4. 現行スキーマのユーザーマッピング全件を、サンプルの AD ユーザーで評価できるか
      5. 連続呼び出し時の所要時間とスロットリング（429）の有無

    結果は -OutDir に JSON と Markdown で書き出す。トークンやアカウント名は書き出さない。

.EXAMPLE
    # 既定: Application.Read.All と Synchronization.ReadWrite.All で対話サインイン
    ./Test-ParseExpression.ps1 -TenantId <検証テナントのID>

.EXAMPLE
    # この PC のブラウザを使わず、スマートフォンなど別の端末でサインインする
    ./Test-ParseExpression.ps1 -TenantId <検証テナントのID> -UseDeviceCode

.EXAMPLE
    # 読み取り系スコープだけで parseExpression が通るかを試す。
    # Microsoft Graph Command Line Tools は過去に同意したスコープもトークンに含めるため、
    # 読み取り系だけを同意したアプリ登録（パブリッククライアント）を用意して -ClientId に渡す。
    ./Test-ParseExpression.ps1 -TenantId <ID> -ClientId <アプリID> -Scopes Application.Read.All, Synchronization.Read.All
#>
[CmdletBinding()]
param(
    [string]$TenantId,
    [string]$ClientId,
    [string[]]$Scopes = @('Application.Read.All', 'Synchronization.ReadWrite.All'),
    [string]$ServicePrincipalId,
    [string]$JobId,
    [ValidateSet('v1.0', 'beta')]
    [string]$ApiVersion = 'v1.0',
    [string]$SampleUserPath = (Join-Path $PSScriptRoot 'sample-user.json'),
    [string]$OutDir = (Join-Path $PSScriptRoot 'out'),
    [ValidateRange(0, 200)]
    [int]$BurstCount = 20,
    [switch]$UseDeviceCode,
    [switch]$UseExistingConnection
)

# スキーマや応答のプロパティは環境によって欠けることがあるため、StrictMode は使わない
$ErrorActionPreference = 'Stop'

#region 読み取り専用の Graph 呼び出し

# 許可する呼び出しはここに列挙したものだけ。これ以外は送信前に例外にする。
$script:AllowedRequests = @(
    @{ Method = 'GET'; Pattern = '^/(v1\.0|beta)/servicePrincipals(\?.*)?$' }
    @{ Method = 'GET'; Pattern = '^/(v1\.0|beta)/servicePrincipals/[0-9a-fA-F-]{36}/synchronization/jobs/?$' }
    @{ Method = 'GET'; Pattern = '^/(v1\.0|beta)/servicePrincipals/[0-9a-fA-F-]{36}/synchronization/jobs/[^/?]+/schema$' }
    @{ Method = 'POST'; Pattern = '^/(v1\.0|beta)/servicePrincipals/[0-9a-fA-F-]{36}/synchronization/jobs/[^/?]+/schema/parseExpression$' }
    # ジョブの parseExpression が使えない場合の代わり: テンプレートのスキーマで評価する（どちらも書き込みなし）
    @{ Method = 'GET'; Pattern = '^/(v1\.0|beta)/servicePrincipals/[0-9a-fA-F-]{36}/synchronization/templates/?$' }
    @{ Method = 'POST'; Pattern = '^/(v1\.0|beta)/servicePrincipals/[0-9a-fA-F-]{36}/synchronization/templates/[^/?]+/schema/parseExpression$' }
)

function Invoke-ReadOnlyGraph {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body
    )

    $allowed = $script:AllowedRequests | Where-Object { $_.Method -eq $Method -and $Path -match $_.Pattern }
    if (-not $allowed -or $Path -match '\.\.|%2e') {
        throw "許可リストにない Graph 呼び出しを拒否しました: $Method $Path"
    }

    $params = @{
        Method             = $Method
        Uri                = "$script:GraphEndpoint$Path"
        OutputType         = 'Json'
        SkipHttpErrorCheck = $true
        StatusCodeVariable = 'statusCode'
    }
    if ($null -ne $Body) {
        $params.Body = $Body | ConvertTo-Json -Depth 64 -Compress
        $params.ContentType = 'application/json'
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $raw = Invoke-MgGraphRequest @params
    $sw.Stop()

    $parsed = $null
    if ($raw) {
        try { $parsed = $raw | ConvertFrom-Json -Depth 100 } catch { $parsed = $raw }
    }

    [pscustomobject]@{
        Status    = [int]$statusCode
        Ok        = ([int]$statusCode -ge 200 -and [int]$statusCode -lt 300)
        Body      = $parsed
        ElapsedMs = $sw.ElapsedMilliseconds
    }
}

function Get-GraphErrorText {
    param($Response)
    if ($Response.Body -and $Response.Body.PSObject.Properties['error'] -and $Response.Body.error) {
        return "$($Response.Body.error.code): $($Response.Body.error.message)"
    }
    return "HTTP $($Response.Status)"
}

#endregion

#region parseExpression の入力組み立て

function ConvertTo-ExpressionInputProperties {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Attributes)

    foreach ($key in $Attributes.Keys) {
        $value = $Attributes[$key]
        if ($value -is [System.Collections.IEnumerable] -and $value -isnot [string]) {
            [ordered]@{ key = $key; 'value@odata.type' = '#Collection(String)'; value = @($value | ForEach-Object { [string]$_ }) }
        }
        else {
            [ordered]@{ key = $key; value = [string]$value }
        }
    }
}

function Invoke-ParseExpression {
    param(
        [Parameter(Mandatory)][string]$Expression,
        [object]$Definition,
        [object]$TargetAttributeDefinition
    )

    $body = [ordered]@{
        expression                = $Expression
        targetAttributeDefinition = $TargetAttributeDefinition
        testInputObject           = [ordered]@{
            definition = $Definition
            properties = @($script:InputProperties)
        }
    }

    $res = Invoke-ReadOnlyGraph -Method POST -Path $script:ParsePath -Body $body
    $b = $res.Body
    [pscustomobject]@{
        Expression          = $Expression
        HttpStatus          = $res.Status
        ElapsedMs           = $res.ElapsedMs
        ParsingSucceeded    = if ($res.Ok) { $b.parsingSucceeded } else { $null }
        EvaluationSucceeded = if ($res.Ok) { $b.evaluationSucceeded } else { $null }
        EvaluationResult    = if ($res.Ok) { @($b.evaluationResult) } else { $null }
        Error               = if ($res.Ok) { $b.error } else { Get-GraphErrorText $res }
    }
}

function Format-Result {
    param($Values)
    if ($null -eq $Values) { return '' }
    $text = (@($Values) | ForEach-Object { if ($null -eq $_) { '(null)' } else { [string]$_ } }) -join '; '
    if ($text.Length -gt 80) { $text = $text.Substring(0, 77) + '...' }
    $text
}

#endregion

#region サインイン

# Connect-MgGraph -UseDeviceCode はサインインを120秒しか待たず（変更できない）、別の端末から
# サインインするには短い。そこでデバイスコードフローを直接行い、コードの有効期限（約15分）まで待つ。
# 取得したトークンはメモリ上で Connect-MgGraph に渡すだけで、表示もファイル出力もしない。
function Connect-GraphWithDeviceCode {
    param([string]$TenantId, [string]$ClientId, [string[]]$Scopes)

    $authority = 'https://login.microsoftonline.com/' + $(if ($TenantId) { $TenantId } else { 'organizations' })
    # 既定は Microsoft Graph Command Line Tools（Connect-MgGraph と同じパブリッククライアント）
    $cid = if ($ClientId) { $ClientId } else { '14d82eec-204b-4c2f-b7e8-296a70dab67e' }
    $scopeText = ($Scopes | ForEach-Object { if ($_ -match '^https?://') { $_ } else { "https://graph.microsoft.com/$_" } }) -join ' '

    $dc = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/devicecode" -Body @{ client_id = $cid; scope = $scopeText }
    Write-Host $dc.message
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [int]$dc.interval

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        $tok = $null
        try {
            $tok = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/token" -Body @{
                grant_type  = 'urn:ietf:params:oauth:grant-type:device_code'
                client_id   = $cid
                device_code = $dc.device_code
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
        $scopes = @($tok.scope -split ' ' | ForEach-Object { $_ -replace '^https://graph\.microsoft\.com/', '' } | Where-Object { $_ })
        $tok = $null
        return , $scopes
    }
    throw 'デバイスコードの有効期限が切れました。もう一度実行してください。'
}

$deviceCodeScopes = $null
if ($UseExistingConnection) {
    if (-not (Get-MgContext)) { throw 'Graph に接続していません。-UseExistingConnection を外して実行してください。' }
}
elseif ($UseDeviceCode) {
    $deviceCodeScopes = Connect-GraphWithDeviceCode -TenantId $TenantId -ClientId $ClientId -Scopes $Scopes
}
else {
    $connect = @{ Scopes = $Scopes; NoWelcome = $true }
    if ($TenantId) { $connect.TenantId = $TenantId }
    if ($ClientId) { $connect.ClientId = $ClientId }
    Connect-MgGraph @connect
}

$ctx = Get-MgContext
$script:GraphEndpoint = (Get-MgEnvironment -Name $ctx.Environment).GraphEndpoint.TrimEnd('/')

# アカウント名やトークンは記録しない。権限の判定に必要な情報だけを残す。
$connection = [ordered]@{
    TenantId    = if ($ctx.TenantId) { $ctx.TenantId } else { $TenantId }
    ClientId    = if ($UseDeviceCode) { if ($ClientId) { $ClientId } else { '14d82eec-204b-4c2f-b7e8-296a70dab67e' } } else { $ctx.ClientId }
    AuthType    = if ($UseDeviceCode) { 'DeviceCode (AccessToken)' } else { "$($ctx.AuthType)" }
    TokenScopes = @($(if ($deviceCodeScopes) { $deviceCodeScopes } else { $ctx.Scopes }) | Sort-Object)
    Environment = $ctx.Environment
    ApiVersion  = $ApiVersion
}
Write-Host "テナント: $($connection.TenantId)"
Write-Host "トークンのスコープ: $($connection.TokenScopes -join ', ')"

#endregion

$results = [ordered]@{
    RunAt      = (Get-Date).ToString('o')
    Connection = $connection
}
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

#region Cloud Sync のジョブを探す

if (-not $ServicePrincipalId) {
    Write-Host 'Cloud Sync 構成のサービスプリンシパルを探しています...'
    $allSps = [System.Collections.Generic.List[object]]::new()
    $path = "/$ApiVersion/servicePrincipals?`$select=id,appId,displayName,appDisplayName,applicationTemplateId,servicePrincipalType&`$top=999"
    while ($path) {
        $res = Invoke-ReadOnlyGraph -Method GET -Path $path
        if (-not $res.Ok) { throw "servicePrincipals の取得に失敗しました: $(Get-GraphErrorText $res)" }
        $res.Body.value | ForEach-Object { $allSps.Add($_) }
        $next = $res.Body.PSObject.Properties['@odata.nextLink']
        $path = if ($next -and $next.Value) { ([uri]$next.Value).PathAndQuery } else { $null }
    }

    # Cloud Sync の構成は、構成ごとにアプリケーション テンプレート 1a4721b3-e57f-4451-ae87-ef078703ec94 から
    # サービスプリンシパルを作る。表示名は AD のドメイン名（例: ad.example.com）になるため、名前では探せない。
    # テンプレート ID が一致するものを先に、既知のアプリ名・名前が似ているものを後ろに並べ、同期ジョブの有無で確かめる
    $cloudSyncTemplateId = '1a4721b3-e57f-4451-ae87-ef078703ec94'
    $exact = @($allSps | Where-Object {
            $_.applicationTemplateId -eq $cloudSyncTemplateId -or
            $_.appDisplayName -match '^Active Directory to (Azure Active Directory|Microsoft Entra ID) Provisioning$'
        })
    $loose = @($allSps | Where-Object { $_ -notin $exact -and ("$($_.appDisplayName) $($_.displayName)" -match 'Provision|Active Directory|AD2AAD|Cloud Sync') } | Select-Object -First 30)
    Write-Host "サービスプリンシパル $($allSps.Count) 件中、Cloud Sync のテンプレートか既知のアプリ名に一致 $($exact.Count) 件、名前が近いもの $($loose.Count) 件"
    if ($exact.Count + $loose.Count -gt 0) {
        @($exact) + @($loose) | Format-Table id, displayName, appDisplayName, servicePrincipalType -AutoSize | Out-Host
    }

    foreach ($sp in @($exact) + @($loose)) {
        $r = Invoke-ReadOnlyGraph -Method GET -Path "/$ApiVersion/servicePrincipals/$($sp.id)/synchronization/jobs"
        if ($r.Ok -and @($r.Body.value | Where-Object { $_.templateId -eq 'AD2AADProvisioning' }).Count -gt 0) {
            Write-Host "Cloud Sync の同期ジョブがあるサービスプリンシパル: $($sp.displayName) ($($sp.appDisplayName))"
            $ServicePrincipalId = $sp.id
            break
        }
    }
    if (-not $ServicePrincipalId) {
        throw 'templateId が AD2AADProvisioning の同期ジョブを持つサービスプリンシパルが見つかりません。テナントに Cloud Sync の構成がないか、-ServicePrincipalId での指定が必要です。'
    }
}

$jobsRes = Invoke-ReadOnlyGraph -Method GET -Path "/$ApiVersion/servicePrincipals/$ServicePrincipalId/synchronization/jobs"
if (-not $jobsRes.Ok) { throw "同期ジョブの取得に失敗しました: $(Get-GraphErrorText $jobsRes)" }
$jobs = @($jobsRes.Body.value)
$jobs | Format-Table id, templateId, @{ n = 'status'; e = { $_.status.code } } -AutoSize | Out-Host

if (-not $JobId) {
    $job = $jobs | Where-Object { $_.templateId -eq 'AD2AADProvisioning' } | Select-Object -First 1
    if (-not $job) { throw 'templateId が AD2AADProvisioning のジョブが見つかりません。-JobId で指定してください。' }
    $JobId = $job.id
}
$results.ServicePrincipalId = $ServicePrincipalId
$results.JobId = $JobId
$results.Jobs = @($jobs | ForEach-Object { [ordered]@{ id = $_.id; templateId = $_.templateId } })

#endregion

#region 現行スキーマの取得

$schemaPath = "/$ApiVersion/servicePrincipals/$ServicePrincipalId/synchronization/jobs/$JobId/schema"
$schemaRes = Invoke-ReadOnlyGraph -Method GET -Path $schemaPath
$results.SchemaGet = [ordered]@{ HttpStatus = $schemaRes.Status; ElapsedMs = $schemaRes.ElapsedMs; Error = if ($schemaRes.Ok) { $null } else { Get-GraphErrorText $schemaRes } }
if (-not $schemaRes.Ok) { throw "スキーマの取得に失敗しました: $(Get-GraphErrorText $schemaRes)" }
$schema = $schemaRes.Body
$schemaFile = Join-Path $OutDir "schema-$stamp.json"
$schema | ConvertTo-Json -Depth 100 | Set-Content -Path $schemaFile -Encoding utf8
Write-Host "現行スキーマを保存しました: $schemaFile"

# ユーザーのオブジェクトマッピングと、ソース・ターゲットの定義を探す
$rule = $null; $userMapping = $null
foreach ($r in @($schema.synchronizationRules)) {
    $m = @($r.objectMappings) | Where-Object { $_.sourceObjectName -eq 'user' } | Select-Object -First 1
    if ($m) { $rule = $r; $userMapping = $m; break }
}
if (-not $userMapping) { throw 'スキーマにユーザー（sourceObjectName = user）のオブジェクトマッピングがありません。' }

$sourceDir = @($schema.directories) | Where-Object { $_.name -eq $rule.sourceDirectoryName } | Select-Object -First 1
$targetDir = @($schema.directories) | Where-Object { $_.name -eq $rule.targetDirectoryName } | Select-Object -First 1
$sourceObjectDef = if ($sourceDir) { @($sourceDir.objects) | Where-Object { $_.name -eq $userMapping.sourceObjectName } | Select-Object -First 1 }
$targetObjectDef = if ($targetDir) { @($targetDir.objects) | Where-Object { $_.name -eq $userMapping.targetObjectName } | Select-Object -First 1 }

$results.Schema = [ordered]@{
    File                = Split-Path $schemaFile -Leaf
    RuleName            = $rule.name
    SourceDirectory     = $rule.sourceDirectoryName
    TargetDirectory     = $rule.targetDirectoryName
    UserMappingName     = $userMapping.name
    UserMappingCount    = @($userMapping.attributeMappings).Count
    SourceUserAttrCount = if ($sourceObjectDef) { @($sourceObjectDef.attributes).Count } else { 0 }
    ScopeFilterGroups   = if ($userMapping.scope) { @($userMapping.scope.categoryFilterGroups).Count + @($userMapping.scope.inputFilterGroups).Count } else { 0 }
}

#endregion

#region parseExpression の検証

$sample = Get-Content -Path $SampleUserPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 10
$script:InputProperties = @(ConvertTo-ExpressionInputProperties -Attributes $sample)

# 1. どのエンドポイントで parseExpression が使えるかを確かめる（権限の確認を兼ねる）
#    Zava の Cloud Sync ジョブでは v1.0 のジョブのエンドポイントが 404（バックエンドにルートがない）だったため、
#    API バージョンとジョブ／テンプレートの組み合わせを順に試し、最初に 200 になったものを以降の検証に使う
$otherVersion = if ($ApiVersion -eq 'v1.0') { 'beta' } else { 'v1.0' }
$candidates = [System.Collections.Generic.List[object]]::new()
foreach ($v in $ApiVersion, $otherVersion) {
    $candidates.Add([ordered]@{ Kind = 'job'; ApiVersion = $v; Path = "/$v/servicePrincipals/$ServicePrincipalId/synchronization/jobs/$JobId/schema/parseExpression" })
}
$templateIds = [System.Collections.Generic.List[string]]::new()
# ジョブと同じテンプレート（Cloud Sync なら AD2AADProvisioning）を最初に試す。
# テンプレートの一覧には Exchange ハイブリッドの書き戻しなど別方向のものも含まれる
$jobTemplateId = ($jobs | Where-Object { $_.id -eq $JobId } | Select-Object -First 1).templateId
if ($jobTemplateId) { $templateIds.Add($jobTemplateId) }
$tplRes = Invoke-ReadOnlyGraph -Method GET -Path "/$ApiVersion/servicePrincipals/$ServicePrincipalId/synchronization/templates"
$results.Templates = [ordered]@{
    HttpStatus = $tplRes.Status
    Items      = if ($tplRes.Ok) { @($tplRes.Body.value | ForEach-Object { [ordered]@{ id = $_.id; factoryTag = $_.factoryTag; default = $_.default } }) } else { @() }
    Error      = if ($tplRes.Ok) { $null } else { Get-GraphErrorText $tplRes }
}
if ($tplRes.Ok) { $tplRes.Body.value | ForEach-Object { if ($_.id -and -not $templateIds.Contains($_.id)) { $templateIds.Add($_.id) } } }
foreach ($v in $ApiVersion, $otherVersion) {
    foreach ($t in $templateIds) {
        $candidates.Add([ordered]@{ Kind = 'template'; ApiVersion = $v; TemplateId = $t; Path = "/$v/servicePrincipals/$ServicePrincipalId/synchronization/templates/$t/schema/parseExpression" })
    }
}

Write-Host "parseExpression のエンドポイントを確かめています（候補 $($candidates.Count) 件）..."
$endpointProbe = [System.Collections.Generic.List[object]]::new()
$probe = $null
foreach ($c in $candidates) {
    $script:ParsePath = $c.Path
    $p = Invoke-ParseExpression -Expression '[displayName]'
    $label = if ($c.Kind -eq 'job') { "$($c.ApiVersion) job" } else { "$($c.ApiVersion) template $($c.TemplateId)" }
    Write-Host ("  {0,-45} HTTP {1}" -f $label, $p.HttpStatus)
    $endpointProbe.Add([ordered]@{
            Label = $label; Kind = $c.Kind; ApiVersion = $c.ApiVersion; TemplateId = $c.TemplateId
            HttpStatus = $p.HttpStatus; ParsingSucceeded = $p.ParsingSucceeded; EvaluationResult = $p.EvaluationResult; Error = $p.Error
        })
    if (-not $probe -or $p.HttpStatus -eq 200) { $probe = $p; $probe | Add-Member -NotePropertyName Endpoint -NotePropertyValue $label -Force }
    if ($p.HttpStatus -eq 200) { break }
}
$results.EndpointProbe = @($endpointProbe)
# 200 がなければ、権限の拒否（401/403）を 404 より優先して報告する
if ($probe.HttpStatus -ne 200) {
    $denied = $endpointProbe | Where-Object { $_.HttpStatus -in 401, 403 } | Select-Object -First 1
    if ($denied) {
        $probe = [pscustomobject]@{ Expression = '[displayName]'; HttpStatus = $denied.HttpStatus; Error = $denied.Error; Endpoint = $denied.Label
            ParsingSucceeded = $null; EvaluationSucceeded = $null; EvaluationResult = $null; ElapsedMs = $null }
    }
}
$results.PermissionProbe = $probe
if ($probe.HttpStatus -in 401, 403) {
    Write-Warning "parseExpression が拒否されました（HTTP $($probe.HttpStatus)）。トークンのスコープ: $($connection.TokenScopes -join ', ')"
}
elseif ($probe.HttpStatus -ne 200) {
    Write-Warning "どのエンドポイントでも parseExpression が使えませんでした。以降の検証は行いません。"
}
else {
    Write-Host "以降の検証には $($probe.Endpoint) を使います"
    # 2. 基本動作
    $basic = [ordered]@{
        SimpleAttribute = $probe
        CustomFunction  = Invoke-ParseExpression -Expression 'Join("@", [sAMAccountName], "contoso.example")'
        SyntaxError     = Invoke-ParseExpression -Expression 'Join("@", [sAMAccountName]'
        UnknownAttr     = Invoke-ParseExpression -Expression '[thisAttributeDoesNotExist]'
        MultiValued     = Invoke-ParseExpression -Expression '[proxyAddresses]'
        IIF             = Invoke-ParseExpression -Expression 'IIF([department]="営業部", "Sales", "Other")'
    }
    $results.Basic = $basic

    # 3. definition と targetAttributeDefinition の有無で比べる（UPN のマッピングで試す）
    $upnMapping = @($userMapping.attributeMappings) | Where-Object { $_.targetAttributeName -eq 'userPrincipalName' } | Select-Object -First 1
    if ($upnMapping -and $upnMapping.source.expression) {
        $targetAttrDef = if ($targetObjectDef) { @($targetObjectDef.attributes) | Where-Object { $_.name -eq 'userPrincipalName' } | Select-Object -First 1 }
        $results.DefinitionComparison = [ordered]@{
            Expression        = $upnMapping.source.expression
            WithoutDefinition = Invoke-ParseExpression -Expression $upnMapping.source.expression
            WithDefinition    = Invoke-ParseExpression -Expression $upnMapping.source.expression -Definition $sourceObjectDef -TargetAttributeDefinition $targetAttrDef
        }
    }

    # 4. 現行スキーマのユーザーマッピング全件
    Write-Host "ユーザーマッピング $(@($userMapping.attributeMappings).Count) 件を評価しています..."
    $mappingResults = foreach ($am in @($userMapping.attributeMappings)) {
        $expr = if ($am.source) { $am.source.expression } else { $null }
        if (-not $expr) {
            [pscustomobject]@{ TargetAttribute = $am.targetAttributeName; FlowType = $am.flowType; SourceType = $am.source.type; Skipped = 'source.expression が空'; Result = $null }
            continue
        }
        $targetAttrDef = if ($targetObjectDef) { @($targetObjectDef.attributes) | Where-Object { $_.name -eq $am.targetAttributeName } | Select-Object -First 1 }
        $r = Invoke-ParseExpression -Expression $expr -TargetAttributeDefinition $targetAttrDef
        [pscustomobject]@{ TargetAttribute = $am.targetAttributeName; FlowType = $am.flowType; SourceType = $am.source.type; Skipped = $null; Result = $r }
    }
    $results.AllMappings = @($mappingResults)

    # 5. 連続呼び出し
    if ($BurstCount -gt 0) {
        Write-Host "同じ式を $BurstCount 回続けて呼び出しています..."
        $burst = foreach ($i in 1..$BurstCount) {
            $r = Invoke-ParseExpression -Expression 'Join("@", [sAMAccountName], "contoso.example")'
            [pscustomobject]@{ Index = $i; HttpStatus = $r.HttpStatus; ElapsedMs = $r.ElapsedMs }
        }
        $ms = @($burst | Where-Object HttpStatus -eq 200 | ForEach-Object ElapsedMs)
        $results.Burst = [ordered]@{
            Count       = $BurstCount
            StatusCodes = @($burst | Group-Object HttpStatus | ForEach-Object { [ordered]@{ Status = $_.Name; Count = $_.Count } })
            AvgMs       = if ($ms) { [math]::Round(($ms | Measure-Object -Average).Average) } else { $null }
            MaxMs       = if ($ms) { ($ms | Measure-Object -Maximum).Maximum } else { $null }
            MinMs       = if ($ms) { ($ms | Measure-Object -Minimum).Minimum } else { $null }
        }
    }
}

#endregion

#region 出力

$jsonFile = Join-Path $OutDir "results-$stamp.json"
$results | ConvertTo-Json -Depth 20 | Set-Content -Path $jsonFile -Encoding utf8

$md = [System.Text.StringBuilder]::new()
[void]$md.AppendLine("# parseExpression 検証結果 ($stamp)")
[void]$md.AppendLine()
[void]$md.AppendLine("- API: $ApiVersion / 認証: $($connection.AuthType)")
[void]$md.AppendLine("- トークンのスコープ: $($connection.TokenScopes -join ', ')")
[void]$md.AppendLine("- ジョブ: $JobId")
[void]$md.AppendLine("- スキーマ取得: HTTP $($results.SchemaGet.HttpStatus)")
[void]$md.AppendLine("- parseExpression: HTTP $($probe.HttpStatus)（$($probe.Endpoint)） $(if ($probe.HttpStatus -ne 200) { $probe.Error })")
[void]$md.AppendLine("- テンプレート一覧: HTTP $($results.Templates.HttpStatus) $((@($results.Templates.Items) | ForEach-Object { $_.id }) -join ', ')")
[void]$md.AppendLine()
[void]$md.AppendLine('## エンドポイントの確認')
[void]$md.AppendLine()
[void]$md.AppendLine('| エンドポイント | HTTP | 結果 | エラー |')
[void]$md.AppendLine('| --- | --- | --- | --- |')
foreach ($e in $results.EndpointProbe) {
    $err = if ($e.Error) { (([string]$e.Error) -replace '\|', '\|').Substring(0, [Math]::Min(200, ([string]$e.Error).Length)) } else { '' }
    [void]$md.AppendLine("| $($e.Label) | $($e.HttpStatus) | $((@($e.EvaluationResult) -join ', ')) | $err |")
}
[void]$md.AppendLine()
if ($results.Contains('Basic')) {
    [void]$md.AppendLine('## 基本動作')
    [void]$md.AppendLine()
    [void]$md.AppendLine('| ケース | 式 | 構文 | 評価 | 結果 | エラー |')
    [void]$md.AppendLine('| --- | --- | --- | --- | --- | --- |')
    foreach ($k in $results.Basic.Keys) {
        $r = $results.Basic[$k]
        [void]$md.AppendLine("| $k | ``$($r.Expression)`` | $($r.ParsingSucceeded) | $($r.EvaluationSucceeded) | $(Format-Result $r.EvaluationResult) | $($r.Error) |")
    }
    [void]$md.AppendLine()
}
if ($results.Contains('DefinitionComparison')) {
    $d = $results.DefinitionComparison
    [void]$md.AppendLine('## definition の有無')
    [void]$md.AppendLine()
    [void]$md.AppendLine("- 式: ``$($d.Expression)``")
    [void]$md.AppendLine("- なし: $(Format-Result $d.WithoutDefinition.EvaluationResult) (評価 $($d.WithoutDefinition.EvaluationSucceeded))")
    [void]$md.AppendLine("- あり: $(Format-Result $d.WithDefinition.EvaluationResult) (評価 $($d.WithDefinition.EvaluationSucceeded)) $($d.WithDefinition.Error)")
    [void]$md.AppendLine()
}
if ($results.Contains('AllMappings')) {
    $ok = @($results.AllMappings | Where-Object { $_.Result -and $_.Result.EvaluationSucceeded }).Count
    [void]$md.AppendLine("## ユーザーマッピング全件（評価成功 $ok / $(@($results.AllMappings).Count)）")
    [void]$md.AppendLine()
    [void]$md.AppendLine('| ターゲット属性 | 種類 | 式 | 評価 | 結果 | エラー |')
    [void]$md.AppendLine('| --- | --- | --- | --- | --- | --- |')
    foreach ($m in $results.AllMappings) {
        if ($m.Skipped) {
            [void]$md.AppendLine("| $($m.TargetAttribute) | $($m.SourceType) | | | | $($m.Skipped) |")
        }
        else {
            $expr = $m.Result.Expression -replace '\|', '\|'
            [void]$md.AppendLine("| $($m.TargetAttribute) | $($m.SourceType) | ``$expr`` | $($m.Result.EvaluationSucceeded) | $(Format-Result $m.Result.EvaluationResult) | $($m.Result.Error) |")
        }
    }
    [void]$md.AppendLine()
}
if ($results.Contains('Burst')) {
    $b = $results.Burst
    [void]$md.AppendLine('## 連続呼び出し')
    [void]$md.AppendLine()
    [void]$md.AppendLine("- 回数: $($b.Count) / ステータス: $(($b.StatusCodes | ForEach-Object { "$($_.Status)×$($_.Count)" }) -join ', ')")
    [void]$md.AppendLine("- 所要時間(ms): 平均 $($b.AvgMs) / 最小 $($b.MinMs) / 最大 $($b.MaxMs)")
}

$mdFile = Join-Path $OutDir "summary-$stamp.md"
$md.ToString() | Set-Content -Path $mdFile -Encoding utf8

Write-Host ''
Write-Host $md.ToString()
Write-Host "詳細: $jsonFile"
Write-Host "要約: $mdFile"

#endregion
