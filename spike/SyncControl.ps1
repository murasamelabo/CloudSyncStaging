#Requires -Version 7.4
#Requires -Modules Microsoft.Graph.Authentication
<#
.SYNOPSIS
    同期ジョブの制御（一時停止・再開・restart、スキーマの退避と更新）を試すための関数群。dot-source して使う。

.DESCRIPTION
    ツールのステージングの流れ（一時停止、ルールの変更、反映または取り消し、再開）を検証用テナントで試すためのもの。Graph に書き込む。

    許可する Graph 呼び出し（これ以外は送信前に例外にする）
      読み取り
        GET  /servicePrincipals?...                                        構成のサービスプリンシパルを探す
        GET  /servicePrincipals/{id}/synchronization/jobs[/{jobId}]         ジョブの一覧と状態
        GET  /servicePrincipals/{id}/synchronization/jobs/{jobId}/schema    スキーマ（退避）
        POST /servicePrincipals/{id}/synchronization/templates/{t}/schema/parseExpression  式の解析と評価
        GET  /users?...                                                    Entra の現在値の確認
      書き込み（関数はすべて -WhatIf と -Confirm に対応。ConfirmImpact は High）
        POST .../jobs/{jobId}/pause     一時停止
        POST .../jobs/{jobId}/start     再開
        POST .../jobs/{jobId}/restart   全件の再評価。resetScope は空（ポータルの「プロビジョニングを再開する」）だけ
        PUT  .../jobs/{jobId}/schema    スキーマの更新。送る前に必ず現行スキーマを out/ に退避する

    トークンやパスワードは表示もファイル出力もしない。

.EXAMPLE
    . ./spike/SyncControl.ps1
    Connect-CssGraph -TenantId <ID> -ClientId <アプリID> -Scopes Synchronization.ReadWrite.All, Application.Read.All, User.Read.All
    Find-CssJob
    Get-CssJobStatus
    $backup = Save-CssSchema -Label baseline
    Suspend-CssJob
#>

$script:CssGraphEndpoint = 'https://graph.microsoft.com'
$script:CssOutDir = Join-Path $PSScriptRoot 'out'
$script:CssCloudSyncTemplateId = '1a4721b3-e57f-4451-ae87-ef078703ec94'   # Cloud Sync 構成のアプリケーション テンプレート
# Entra のユーザーを作る object mapping は 2 つある（Provision Active Directory users と ... inetOrgPersons。どちらも
# targetObjectName が User）。サービスは同じターゲット属性のマッピングを Coalesce(inetOrgPersons 側, users 側) にまとめて
# 両方に書き戻すので、片方だけ変えると元の式が優先される（2026-12-18 Zava で確認）。変えるときは両方を同じ式にする。
$script:CssUserTargetObject = 'User'
$script:CssSpId = $null
$script:CssJobId = $null
$script:CssTemplateId = 'AD2AADProvisioning'

$guid = '[0-9a-fA-F-]{36}'
$job = "^/v1\.0/servicePrincipals/$guid/synchronization/jobs/[^/?]+"
$script:CssAllowedRequests = @(
    @{ Method = 'GET'; Write = $false; Pattern = '^/v1\.0/servicePrincipals\?[^/]*$' }
    @{ Method = 'GET'; Write = $false; Pattern = "^/v1\.0/servicePrincipals/$guid/synchronization/jobs/?$" }
    @{ Method = 'GET'; Write = $false; Pattern = "$job$" }
    @{ Method = 'GET'; Write = $false; Pattern = "$job/schema$" }
    @{ Method = 'POST'; Write = $false; Pattern = "^/v1\.0/servicePrincipals/$guid/synchronization/templates/[^/?]+/schema/parseExpression$" }
    @{ Method = 'GET'; Write = $false; Pattern = '^/v1\.0/users\?[^/]*$' }
    @{ Method = 'POST'; Write = $true; Pattern = "$job/pause$" }
    @{ Method = 'POST'; Write = $true; Pattern = "$job/start$" }
    @{ Method = 'POST'; Write = $true; Pattern = "$job/restart$" }
    @{ Method = 'PUT'; Write = $true; Pattern = "$job/schema$" }
)
Remove-Variable guid, job

#region Graph 呼び出し

function Invoke-CssGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [string]$JsonBody
    )
    $rule = $script:CssAllowedRequests | Where-Object { $_.Method -eq $Method -and $Path -cmatch $_.Pattern } | Select-Object -First 1
    if (-not $rule -or $Path -match '\.\.|%2e|%2f') { throw "許可リストにない Graph 呼び出しを拒否しました: $Method $Path" }
    if ($Path -match '/restart$') {
        $criteria = ($JsonBody | ConvertFrom-Json -AsHashtable).criteria
        if ($criteria -and $criteria['resetScope']) { throw "restart の resetScope は空だけ許可しています: $($criteria['resetScope'])" }
    }

    $p = @{
        Method             = $Method
        Uri                = "$script:CssGraphEndpoint$Path"
        OutputType         = 'Json'
        SkipHttpErrorCheck = $true
        StatusCodeVariable = 'statusCode'
    }
    if ($PSBoundParameters.ContainsKey('JsonBody')) { $p.Body = $JsonBody; $p.ContentType = 'application/json' }
    if ($rule.Write) { Write-Verbose "書き込み: $Method $Path" }

    $raw = Invoke-MgGraphRequest @p
    $parsed = $null
    if ($raw) { try { $parsed = $raw | ConvertFrom-Json -Depth 100 -DateKind String } catch { $parsed = $raw } }
    [pscustomobject]@{ Status = [int]$statusCode; Ok = ([int]$statusCode -ge 200 -and [int]$statusCode -lt 300); Body = $parsed; Raw = $raw }
}

function Assert-CssOk {
    param($Response, [string]$What)
    if ($Response.Ok) { return }
    $msg = if ($Response.Body -and $Response.Body.PSObject.Properties['error']) { "$($Response.Body.error.code): $($Response.Body.error.message)" } else { "HTTP $($Response.Status)" }
    throw "$What に失敗しました（HTTP $($Response.Status)）: $msg"
}

#endregion

#region サインインと対象の特定

function Connect-CssGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ClientId,
        [string[]]$Scopes = @('Synchronization.ReadWrite.All', 'Application.Read.All', 'User.Read.All')
    )
    $authority = "https://login.microsoftonline.com/$TenantId"
    $scopeText = ($Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) -join ' '
    $dc = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/devicecode" -Body @{ client_id = $ClientId; scope = $scopeText }
    Write-Host $dc.message
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [int]$dc.interval
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        try {
            $tok = Invoke-RestMethod -Method Post -Uri "$authority/oauth2/v2.0/token" -Body @{
                grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $ClientId; device_code = $dc.device_code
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
        $granted = @($tok.scope -split ' ' | ForEach-Object { $_ -replace '^https://graph\.microsoft\.com/', '' } | Where-Object { $_ })
        $tok = $null
        Write-Host "トークンのスコープ: $($granted -join ', ')"
        return
    }
    throw 'デバイスコードの有効期限が切れました。もう一度実行してください。'
}

function Find-CssJob {
    [CmdletBinding()]
    param([string]$ServicePrincipalId)
    if (-not $ServicePrincipalId) {
        # 一覧は 999 件ずつのページになるため、テンプレート ID で絞り込んで 1 回で取る
        $res = Invoke-CssGraph GET "/v1.0/servicePrincipals?`$filter=applicationTemplateId eq '$script:CssCloudSyncTemplateId'&`$select=id,displayName,applicationTemplateId"
        Assert-CssOk $res 'サービスプリンシパルの取得'
        $sps = @($res.Body.value | Where-Object { $_.applicationTemplateId -eq $script:CssCloudSyncTemplateId })
        if ($sps.Count -ne 1) { throw "Cloud Sync 構成のサービスプリンシパルが $($sps.Count) 件あります。-ServicePrincipalId で指定してください" }
        $ServicePrincipalId = $sps[0].id
        Write-Host "構成: $($sps[0].displayName)"
    }
    $res = Invoke-CssGraph GET "/v1.0/servicePrincipals/$ServicePrincipalId/synchronization/jobs"
    Assert-CssOk $res 'ジョブの取得'
    $j = @($res.Body.value | Where-Object { $_.templateId -eq $script:CssTemplateId })
    if ($j.Count -ne 1) { throw "テンプレート $script:CssTemplateId のジョブが $($j.Count) 件あります" }
    $script:CssSpId = $ServicePrincipalId
    $script:CssJobId = $j[0].id
    Write-Host "ジョブ: $script:CssJobId"
}

function Get-CssJobPath {
    if (-not $script:CssJobId) { throw '先に Find-CssJob を実行してください' }
    "/v1.0/servicePrincipals/$script:CssSpId/synchronization/jobs/$script:CssJobId"
}

#endregion

#region 状態

function Get-CssJobStatus {
    [CmdletBinding()]
    param()
    $res = Invoke-CssGraph GET (Get-CssJobPath)
    Assert-CssOk $res 'ジョブの状態の取得'
    $s = $res.Body.status
    [pscustomobject]@{
        Code               = $s.code
        Schedule           = $res.Body.schedule.state
        Interval           = $res.Body.schedule.interval
        LastState          = $s.lastExecution.state
        LastBegan          = $s.lastExecution.timeBegan
        LastEnded          = $s.lastExecution.timeEnded
        LastAdded          = $s.lastExecution.countEntitled
        LastSuccessEnded   = $s.lastSuccessfulExecution.timeEnded
        LastExportsEnded   = $s.lastSuccessfulExecutionWithExports.timeEnded
        LastExportsCount   = $s.lastSuccessfulExecutionWithExports.countExported
        SteadyStateLast    = $s.steadyStateLastAchievedTime
        Quarantine         = if ($s.quarantine) { "$($s.quarantine.reason) since $($s.quarantine.currentBegan)" } else { $null }
        Failures           = $s.countSuccessiveCompleteFailures
        Entries            = (@($s.synchronizedEntryCountByType) | ForEach-Object { "$($_.key)=$($_.value)" }) -join ', '
        Error              = if ($s.lastExecution.error) { "$($s.lastExecution.error.code): $($s.lastExecution.error.message)" } else { $null }
    }
}

function Wait-CssJobCycle {
    <# Since より後に終わった実行が出るまで待つ（ジョブの状態を PollSec ごとに表示する） #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetimeoffset]$Since,
        [int]$TimeoutSec = 900,
        [int]$PollSec = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $st = Get-CssJobStatus
        $ended = if ($st.LastEnded) { [datetimeoffset]::Parse($st.LastEnded) } else { $null }
        Write-Host ("{0:HH:mm:ss} code={1} last={2} began={3} ended={4} exports={5}@{6} {7}" -f (Get-Date), $st.Code, $st.LastState, $st.LastBegan, $st.LastEnded, $st.LastExportsCount, $st.LastExportsEnded, $st.Entries)
        if ($ended -and $ended -gt $Since) { return $st }
        Start-Sleep -Seconds $PollSec
    }
    Write-Warning "$TimeoutSec 秒待っても、$Since より後の実行が終わりませんでした"
    Get-CssJobStatus
}

function Get-CssEntraUser {
    <# UPN の先頭が Prefix のユーザーの、同期に関係する値を読む #>
    [CmdletBinding()]
    param([string]$Prefix = 'cs-user')
    $select = 'id,displayName,userPrincipalName,accountEnabled,department,jobTitle,employeeId,onPremisesSyncEnabled,onPremisesLastSyncDateTime,onPremisesSamAccountName,onPremisesExtensionAttributes'
    $res = Invoke-CssGraph GET "/v1.0/users?`$filter=startswith(userPrincipalName,'$Prefix')&`$select=$select"
    Assert-CssOk $res 'ユーザーの取得'
    foreach ($u in @($res.Body.value)) {
        [pscustomobject]@{
            Sam          = $u.onPremisesSamAccountName
            UPN          = $u.userPrincipalName
            Enabled      = $u.accountEnabled
            Department   = $u.department
            EmployeeId   = $u.employeeId
            Ext15        = $u.onPremisesExtensionAttributes.extensionAttribute15
            OnPremSync   = $u.onPremisesSyncEnabled
            LastSync     = $u.onPremisesLastSyncDateTime
        }
    }
}

#endregion

#region スキーマ

function Save-CssSchema {
    <# 現行スキーマを GET して、そのまま out/ に保存する。保存したパスを返す #>
    [CmdletBinding()]
    param([string]$Label = 'backup')
    $res = Invoke-CssGraph GET "$(Get-CssJobPath)/schema"
    Assert-CssOk $res 'スキーマの取得'
    $null = New-Item -ItemType Directory -Force $script:CssOutDir
    $path = Join-Path $script:CssOutDir ("schema-{0:yyyyMMdd-HHmmss}-{1}.json" -f (Get-Date), $Label)
    [System.IO.File]::WriteAllText($path, $res.Raw)
    Write-Host "スキーマを保存しました: $path"
    $path
}

function Get-CssMappingExpression {
    <# ジョブの現行スキーマから、User 向けの object mapping（users と inetOrgPersons）にある、ターゲット属性 1 件の式を読む。
       すべて同じなら 1 つだけ、違うときは object mapping ごとに返す #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TargetAttribute)
    $res = Invoke-CssGraph GET "$(Get-CssJobPath)/schema"
    Assert-CssOk $res 'スキーマの取得'
    $items = foreach ($om in @($res.Body.synchronizationRules.objectMappings | Where-Object { $_.targetObjectName -eq $script:CssUserTargetObject })) {
        $am = @($om.attributeMappings) | Where-Object { $_.targetAttributeName -eq $TargetAttribute } | Select-Object -First 1
        [pscustomobject]@{ Source = $om.sourceObjectName; Text = if ($am) { "$($am.source.type): $($am.source.expression)" } else { '(なし)' } }
    }
    if (@($items.Text | Sort-Object -Unique).Count -eq 1) { return $items[0].Text }
    ($items | ForEach-Object { "$($_.Source) → $($_.Text)" }) -join ' / '
}

function Compare-CssSchemaMapping {
    <# 2 つのスキーマ（JSON 文字列）の、すべての object mapping の属性マッピングの source を比べ、違うものを返す。
       PUT したものと、そのあと GET したものを比べて、サービスが書き換えたかどうかを見るのに使う #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Expected, [Parameter(Mandatory)][string]$Actual)
    function Get-Map([string]$json) {
        $map = @{}
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($json)
        foreach ($rule in $node['synchronizationRules'].AsArray()) {
            foreach ($om in $rule['objectMappings'].AsArray()) {
                foreach ($am in $om['attributeMappings'].AsArray()) {
                    $key = "$($om['sourceObjectName'])→$($om['targetObjectName']).$($am['targetAttributeName'])"
                    $map[$key] = "$($am['source']['expression'])"
                }
            }
        }
        $map
    }
    $e = Get-Map $Expected; $a = Get-Map $Actual
    foreach ($k in @($e.Keys + $a.Keys | Sort-Object -Unique)) {
        if ($e[$k] -cne $a[$k]) { [pscustomobject]@{ Mapping = $k; Sent = $e[$k]; Stored = $a[$k] } }
    }
}

function ConvertTo-CssPutBody {
    param([Parameter(Mandatory)][string]$Json)
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    foreach ($name in @($node.AsObject() | ForEach-Object Key)) {
        if ($name -like '*@odata.*') { $null = $node.AsObject().Remove($name) }
    }
    $node.ToJsonString()
}

function ConvertTo-CssMappingSource {
    <# 式を parseExpression で解析し、マッピングの source（attributeMappingSource）の JSON を返す #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Expression,
        [hashtable]$TestInput = @{}
    )
    $props = foreach ($k in $TestInput.Keys) { [ordered]@{ key = $k; value = [string]$TestInput[$k] } }
    $body = [ordered]@{ expression = $Expression; testInputObject = [ordered]@{ definition = $null; properties = @($props) } } | ConvertTo-Json -Depth 10 -Compress
    $res = Invoke-CssGraph POST "/v1.0/servicePrincipals/$script:CssSpId/synchronization/templates/$script:CssTemplateId/schema/parseExpression" -JsonBody $body
    Assert-CssOk $res 'parseExpression'
    if (-not $res.Body.parsingSucceeded) { throw "式を解析できません: $($res.Body.error.code) $($res.Body.error.message)" }
    Write-Host "解析 OK。テスト入力での評価: $(@($res.Body.evaluationResult) -join '; ')"
    [System.Text.Json.Nodes.JsonNode]::Parse($res.Raw)['parsedExpression'].ToJsonString()
}

function New-CssModifiedSchema {
    <# 保存したスキーマの、ユーザーのマッピング 1 件の source を差し替えたファイルを作る（Graph には送らない） #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetAttribute,
        [Parameter(Mandatory)][string]$MappingSourceJson,
        [Parameter(Mandatory)][string]$OutPath
    )
    $node = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($SourcePath))
    # User 向けの object mapping（users と inetOrgPersons）すべてで、同じターゲット属性を同じ式にする
    $userMappings = 0; $hits = 0
    foreach ($rule in $node['synchronizationRules'].AsArray()) {
        foreach ($om in $rule['objectMappings'].AsArray()) {
            if ("$($om['targetObjectName'])" -ne $script:CssUserTargetObject) { continue }
            $userMappings++
            foreach ($am in $om['attributeMappings'].AsArray()) {
                if ("$($am['targetAttributeName'])" -ne $TargetAttribute) { continue }
                Write-Host "$($om['sourceObjectName']) 変更前: $($am['source']['expression'])"
                $am['source'] = [System.Text.Json.Nodes.JsonNode]::Parse($MappingSourceJson)
                Write-Host "$($om['sourceObjectName']) 変更後: $($am['source']['expression'])"
                $hits++
            }
        }
    }
    if ($userMappings -eq 0 -or $hits -ne $userMappings) {
        throw "User 向けの object mapping $userMappings 件のうち、$TargetAttribute があるのは $hits 件でした（すべてにあるはず）"
    }
    [System.IO.File]::WriteAllText($OutPath, $node.ToJsonString())
    $OutPath
}

function Set-CssSchema {
    <# ファイルのスキーマをジョブに PUT する。送る前に現行スキーマを必ず退避する #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][string]$Path, [switch]$Force)
    if ($Force) { $ConfirmPreference = 'None' }
    $body = ConvertTo-CssPutBody ([System.IO.File]::ReadAllText($Path))
    if (-not $PSCmdlet.ShouldProcess($script:CssJobId, "スキーマを $Path の内容に更新")) { return }
    $backup = Save-CssSchema -Label 'before-put'
    $res = Invoke-CssGraph PUT "$(Get-CssJobPath)/schema" -JsonBody $body
    Assert-CssOk $res 'スキーマの更新'
    Write-Host "スキーマを更新しました（HTTP $($res.Status)）。元に戻すときは: Set-CssSchema -Path '$backup'"
    # 送った式がそのまま保存されたかを読み直して確かめる（サービスがマッピングをまとめて書き換えることがある）
    $after = Invoke-CssGraph GET "$(Get-CssJobPath)/schema"
    Assert-CssOk $after 'スキーマの取得（更新の確認）'
    $diff = @(Compare-CssSchemaMapping -Expected $body -Actual $after.Raw)
    if ($diff.Count -eq 0) {
        Write-Host '確認: 送ったマッピングがそのまま保存されています。'
    } else {
        Write-Warning "送った式と保存された式が $($diff.Count) 件違います（サービスが書き換えた）:"
        $diff | ForEach-Object { Write-Warning "  $($_.Mapping): 送った `"$($_.Sent)`" → 保存 `"$($_.Stored)`"" }
    }
    $diff
}

#endregion

#region ジョブの制御

function Suspend-CssJob {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Force)
    if ($Force) { $ConfirmPreference = 'None' }
    if (-not $PSCmdlet.ShouldProcess($script:CssJobId, '同期ジョブを一時停止')) { return }
    $res = Invoke-CssGraph POST "$(Get-CssJobPath)/pause"
    Assert-CssOk $res '一時停止'
    Write-Host "一時停止しました（HTTP $($res.Status)）"
}

function Resume-CssJob {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Force)
    if ($Force) { $ConfirmPreference = 'None' }
    if (-not $PSCmdlet.ShouldProcess($script:CssJobId, '同期ジョブを再開（start）')) { return }
    $res = Invoke-CssGraph POST "$(Get-CssJobPath)/start"
    Assert-CssOk $res '再開'
    Write-Host "再開しました（HTTP $($res.Status)）"
}

function Restart-CssJob {
    <# 全件の再評価。resetScope は空（ポータルの「プロビジョニングを再開する」と同じ） #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Force)
    if ($Force) { $ConfirmPreference = 'None' }
    if (-not $PSCmdlet.ShouldProcess($script:CssJobId, '同期ジョブを restart（全件の再評価）')) { return }
    $res = Invoke-CssGraph POST "$(Get-CssJobPath)/restart" -JsonBody '{"criteria":{}}'
    Assert-CssOk $res 'restart'
    Write-Host "restart しました（HTTP $($res.Status)）"
}

#endregion
