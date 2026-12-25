<#
.SYNOPSIS
    式の評価の試験（Cases.ps1）を検証テナントの parseExpression に送り、結果を recorded.json に記録する。
    Sends the expression tests (Cases.ps1) to parseExpression in a test tenant and records the results in recorded.json.
.DESCRIPTION
    ローカルの評価（シミュレーター）が parseExpression と同じ結果を出すかを、tests/Run-Tests.Simulate.ps1 がこの記録で確かめる。
    呼ぶのは parseExpression（テンプレートのエンドポイント）だけで、Graph には書き込まない。テナントの ID は記録しない。
    -Id を付けると、その試験だけを送り、ほかの試験の記録は残す。-New を付けると、まだ記録していない試験だけを送る。
    tests/Run-Tests.Simulate.ps1 uses this record to check that the local evaluation (the simulator) gives the same results as parseExpression.
    Only parseExpression (the template endpoint) is called, and nothing is written to Graph. The tenant ID is not recorded.
    With -Id, only those tests are sent, and the records of the other tests are kept. With -New, only the tests that aren't recorded yet are sent.
    -UseCurrentConnection を付けると、モジュールを読み直さず、Connect-CssGraph で済ませたサインインを使う（-TenantId と -ClientId は要らない）。
    With -UseCurrentConnection, the module isn't reloaded and the sign-in already done with Connect-CssGraph is used (-TenantId and -ClientId aren't needed).
.EXAMPLE
    pwsh -File tests/conformance/Record-Conformance.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>
#>
#Requires -Version 7.5
[CmdletBinding(DefaultParameterSetName = 'SignIn')]
param(
    [Parameter(Mandatory, ParameterSetName = 'SignIn')][string]$TenantId,
    [Parameter(Mandatory, ParameterSetName = 'SignIn')][string]$ClientId,
    [Parameter(Mandatory, ParameterSetName = 'Current')][switch]$UseCurrentConnection,
    [string[]]$Id,
    [switch]$New,
    [string]$OutputPath = (Join-Path $PSScriptRoot 'recorded.json'),
    [ValidateRange(1, 16)][int]$ThrottleLimit = 8,
    [switch]$UseDeviceCode
)
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if ($UseCurrentConnection) {
    $mod = Get-Module CloudSyncStaging
    if (-not $mod -or -not (& $mod { $script:CssConnection })) { throw 'Connect-CssGraph でサインインしてから -UseCurrentConnection を付けてください' }
}
else { Import-Module (Join-Path $root 'src/CloudSyncStaging/CloudSyncStaging.psd1') -Force }
$cases = @((& (Join-Path $PSScriptRoot 'Cases.ps1')).Cases)
if ($Id) { $cases = @($cases | Where-Object { $c = $_; @($Id | Where-Object { $c.Id -like $_ }).Count }) }
$keep = [bool]$Id
if ($New -and (Test-Path -LiteralPath $OutputPath)) {
    $done = @((Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json -DateKind String).cases | ForEach-Object id)
    $cases = @($cases | Where-Object { $_.Id -cnotin $done })
    $keep = $true
}
if (-not $cases.Count) { throw '送る試験がありません' }

if (-not $UseCurrentConnection) { Connect-CssGraph -TenantId $TenantId -ClientId $ClientId -UseDeviceCode:$UseDeviceCode }
$m = Get-Module CloudSyncStaging
$results = & $m {
    param($Cases, $ThrottleLimit)
    # HTTP のエラー（400 など）も、記録の一つとして残す（既定の処理は例外にする）
    $script:CssParseInvoker = {
        param([string]$Expression, [object[]]$Properties)
        $body = [ordered]@{
            expression                = $Expression
            targetAttributeDefinition = $null
            testInputObject           = [ordered]@{ definition = $null; properties = @($Properties) }
        } | ConvertTo-Json -Depth 10 -Compress
        $res = Invoke-CssGraphRequest -Method POST -Path (Get-CssParseExpressionPath) -Body $body
        if (-not $res.Ok) { return [pscustomobject]@{ Ok = $false; Values = @(); Error = "HTTP $($res.Status): $(Get-CssGraphErrorText $res)" } }
        $b = $res.Body
        [pscustomobject]@{
            Ok     = [bool]($b.parsingSucceeded -and $b.evaluationSucceeded)
            Values = @($b.evaluationResult | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
            Error  = if ($b.parsingSucceeded -and $b.evaluationSucceeded) { $null } elseif ($b.error) { "$($b.error.code): $($b.error.message)" } else { "parsingSucceeded=$($b.parsingSucceeded) evaluationSucceeded=$($b.evaluationSucceeded)" }
        }
    }
    Initialize-CssParseCache $null
    $reqs = foreach ($c in $Cases) {
        $props = @(ConvertTo-CssConformanceInput $c.In)
        [pscustomobject]@{ Id = $c.Id; Expression = $c.Expr; Rewritten = $false; Properties = $props; Key = (Get-CssCacheKey -Expression $c.Expr -Properties $props); Error = $null }
    }
    $null = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit $ThrottleLimit
    foreach ($r in $reqs) {
        # 前もって呼べなかったもの（1 件だけのときなど）は、ここで呼ぶ
        $res = Get-CssParseResult $r
        [ordered]@{ id = $r.Id; expression = $r.Expression; properties = $r.Properties; ok = [bool]$res.Ok; values = @($res.Values); error = $res.Error }
    }
} $cases $ThrottleLimit

$byId = [ordered]@{}
if ($keep -and (Test-Path -LiteralPath $OutputPath)) {
    foreach ($r in @((Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String).cases)) { $byId[$r.id] = $r }
}
foreach ($r in $results) {
    $c = $cases | Where-Object Id -eq $r.id
    if ($c.Compare) { $r.compare = $c.Compare }
    $byId[$r.id] = $r
}
# 試験の一覧の順に並べる
$order = @((& (Join-Path $PSScriptRoot 'Cases.ps1')).Cases | ForEach-Object Id)
$sorted = @($order | Where-Object { $byId.Contains($_) } | ForEach-Object { $byId[$_] })
[ordered]@{
    format     = 'CloudSyncStaging.ExpressionConformance/1'
    recordedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    endpoint   = 'POST /servicePrincipals/{id}/synchronization/templates/AD2AADProvisioning/schema/parseExpression'
    cases      = $sorted
} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutputPath -Encoding utf8NoBOM
$ok = @($results | Where-Object { $_.ok }).Count
Write-Host "記録しました: $($results.Count) 件（評価できた $ok 件、評価できなかった $($results.Count - $ok) 件） → $OutputPath"
