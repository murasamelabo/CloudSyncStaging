<#
.SYNOPSIS
    検証テナントで CloudSyncStaging の CLI を通しで試す（E2E）。
.DESCRIPTION
    1. 精度の確認: 現行ルールで全マッピングを評価し、Entra の現在値と比べる（違いは評価の再現の誤差）
    2. ステージング開始 → Department の式を変える → 差分（JSON と CSV）
    3. スコープの変更の差分（OU を加え、1 人を除外する。ファイルの上だけで、ジョブには送らない）
    4. -AllowWrites のとき: 反映（PUT と start）→ 実行を待つ → Entra の値が差分の予測と同じか確かめる
       → 取り消し（退避したスキーマを PUT と start）→ 実行を待つ → 元の値に戻ったか確かめる → 一時停止に戻す
    書き込み（4）は同期ジョブの制御だけで、検証テナントでだけ使う。
.EXAMPLE
    pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <アプリ ID> -AdSnapshotPath out/e2e/ad-snapshot.json -WorkspacePath out/e2e/work -AllowWrites
#>
#Requires -Version 7.5
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$ClientId,
    [Parameter(Mandatory)][string]$AdSnapshotPath,
    [Parameter(Mandatory)][string]$WorkspacePath,
    [string[]]$AccuracyUsers = @('cs-user01', 'cs-user02', 'cs-user03'),
    [string]$AddContainer = 'OU=Lab Users,DC=ad,DC=murasamelabo,DC=net',
    [string]$ExcludeSam = 'cs-user03',
    [switch]$AllowWrites,
    [switch]$UseDeviceCode,
    [int]$WaitTimeoutSec = 900
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/CloudSyncStaging/CloudSyncStaging.psd1') -Force
$mod = Get-Module CloudSyncStaging
$WorkspacePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkspacePath)
$null = New-Item -ItemType Directory -Force -Path $WorkspacePath
$stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string]$Step, [bool]$Ok, [string]$Detail) {
    $results.Add([pscustomobject]@{ Step = $Step; Ok = $Ok; Detail = $Detail })
    Write-Host ("[{0}] {1}: {2}" -f $(if ($Ok) { 'OK' } else { 'NG' }), $Step, $Detail) -ForegroundColor $(if ($Ok) { 'Green' } else { 'Red' })
}

Connect-CssGraph -TenantId $TenantId -ClientId $ClientId -UseDeviceCode:$UseDeviceCode
# サインインの後から記録する（デバイスコードは記録しない）
Start-Transcript -Path (Join-Path $WorkspacePath "e2e-$stamp.log") | Out-Null
try {
    Write-Host "`n== ジョブの状態"
    Get-CssSyncJobStatus -WorkspacePath $WorkspacePath | Format-List | Out-Host

    Write-Host "`n== 1. 精度の確認（現行ルールの全マッピングの評価と Entra の現在値）"
    $live = Save-CssJobSchema -Path (Join-Path $WorkspacePath "schema-$stamp-live-before.json")
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($sam in $AccuracyUsers) {
        $rows = @(Test-CssUser -Identity $sam -BeforeSchemaPath $live -AfterSchemaPath $live -AdSnapshotPath $AdSnapshotPath -WorkspacePath $WorkspacePath -AllMappings -WarningAction SilentlyContinue)
        $compared = @($rows | Where-Object { $null -ne $_.EntraWillChange })
        $diff = @($compared | Where-Object EntraWillChange)
        $err = @($rows | Where-Object Status -eq 'Error')
        Add-Result "精度 $sam" ($diff.Count -eq 0) "評価 $($rows.Count) 件、Entra と比べた $($compared.Count) 件、違い $($diff.Count) 件、評価できない $($err.Count) 件"
        foreach ($d in $diff) { Write-Host "    違い $($d.Target): 評価 '$($d.After)' / Entra '$($d.Entra)'" }
        foreach ($e in $err) { Write-Host "    評価できない $($e.Target): $($e.Error)" }
    }
    Write-Host "  （$([int]$sw.Elapsed.TotalSeconds) 秒）"

    Write-Host "`n== 2. ステージング開始 → Department を変える → 差分"
    $state = Get-CssStagingState -WorkspacePath $WorkspacePath
    if ($state -and $state.Status -eq 'Staging') { throw "前の E2E のステージングが残っています: $WorkspacePath" }
    $null = Start-CssStaging -WorkspacePath $WorkspacePath -Force
    $m = Set-CssUserMapping -WorkspacePath $WorkspacePath -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
    Add-Result 'マッピングの変更' ($m.ObjectMappings -eq 2) "$($m.Before) → $($m.After)（object mapping $($m.ObjectMappings) 件）"
    $changes = @(Compare-CssSchema -WorkspacePath $WorkspacePath)
    Add-Result 'スキーマの比較' ($changes.Count -eq 1 -and $changes[0].Target -eq 'Department') (($changes | ForEach-Object { "$($_.Change) $($_.Target)" }) -join ', ')
    $diff = Invoke-CssDiff -WorkspacePath $WorkspacePath -AdSnapshotPath $AdSnapshotPath
    $c = $diff.Summary.Categories
    Add-Result '差分（Department）' ($c.Update -ge 1 -and $c.Create -eq 0 -and $c.Delete -eq 0) "更新 $($c.Update)、変化なし $($c.NoChange)、新規 $($c.Create)、削除相当 $($c.Delete)、スコープ外 $($c.OutOfScope)。API $($diff.Summary.Api) 回、キャッシュ $($diff.Summary.CacheHits) 回"
    $predicted = @{}
    foreach ($u in $diff.Users) {
        $r = $u.Attributes | Where-Object Target -eq 'Department'
        if ($r) { $predicted[$u.SamAccountName] = [pscustomobject]@{ EntraId = $u.EntraId; Before = (@($r.Before) -join '; '); After = (@($r.After) -join '; '); Entra = (@($r.Entra) -join '; ') } }
        Write-Host "    $($u.SamAccountName): $($u.CategoryLabel) Department '$(@($r.Before) -join '; ')' → '$(@($r.After) -join '; ')'（Entra '$(@($r.Entra) -join '; ')'）"
    }

    Write-Host "`n== 3. スコープの変更の差分（ファイルだけ）"
    $state = Get-CssStagingState -WorkspacePath $WorkspacePath
    $node = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($state.ProposedSchemaPath))
    $rule = & $mod { param($n) Get-CssUserRule $n } $node
    $rule['containerFilter']['includedContainers'].AsArray().Add([System.Text.Json.Nodes.JsonValue]::Create($AddContainer))
    foreach ($om in $rule['objectMappings'].AsArray()) {
        if ("$($om['targetObjectName'])" -ne 'User') { continue }
        $clause = [System.Text.Json.Nodes.JsonNode]::Parse((@{ sourceOperandName = 'sAMAccountName'; operatorName = 'NOT EQUALS'; targetOperand = @{ values = @($ExcludeSam) } } | ConvertTo-Json -Depth 5 -Compress))
        $om['scope']['inputFilterGroups'].AsArray()[0]['clauses'].AsArray().Add($clause)
    }
    $scopePath = Join-Path $WorkspacePath "schema-$stamp-scope.json"
    [System.IO.File]::WriteAllText($scopePath, $node.ToJsonString())
    $sd = Invoke-CssDiff -BeforeSchemaPath $state.BaselineSchemaPath -AfterSchemaPath $scopePath -WorkspacePath $WorkspacePath -AdSnapshotPath $AdSnapshotPath
    $c = $sd.Summary.Categories
    Add-Result '差分（スコープ）' ($c.Create -ge 1 -and $c.Delete -eq 1) "新規 $($c.Create)、削除相当 $($c.Delete)、更新 $($c.Update)、変化なし $($c.NoChange)"
    foreach ($u in $sd.Users | Where-Object Category -in 'Create', 'Delete') { Write-Host "    $($u.SamAccountName): $($u.CategoryLabel) $($u.ScopeReasonAfter)$($u.ScopeReasonBefore) $($u.JoinNote)" }

    $ng = @($results | Where-Object { -not $_.Ok -and $_.Step -notlike '精度*' })
    if ($ng.Count) { throw "書き込みの前の確認で $($ng.Count) 件うまくいかなかったので、反映と取り消しは試しません" }
    if (-not $AllowWrites) {
        Write-Host "`n-AllowWrites がないので、反映と取り消しは試しません。ステージングの状態はそのままです: $WorkspacePath"
        return
    }

    $waitRun = {
        param([datetime]$Since, [string]$What)
        $deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 20
            $st = Get-CssSyncJobStatus -WorkspacePath $WorkspacePath
            Write-Host ("    {0:HH:mm:ss} code={1} last={2} ended={3}" -f (Get-Date), $st.Code, $st.LastState, $st.LastEnded)
            if ($st.LastEnded -and -not $st.LastExecutionReset -and [datetimeoffset]::Parse($st.LastEnded).UtcDateTime -gt $Since.ToUniversalTime()) { return $st }
        }
        throw "$What の後の実行が $WaitTimeoutSec 秒で終わりませんでした"
    }
    $readEntra = {
        $ids = @($predicted.Values | Where-Object EntraId)
        $anchors = @($diff.Users | Where-Object { $predicted.ContainsKey($_.SamAccountName) } | ForEach-Object { $_.SourceAnchor })
        $index = & $mod { param($a) Get-CssEntraUserIndex -Anchors $a -Mode Filter } $anchors
        $out = @{}
        foreach ($u in $diff.Users) { if ($index.ByAnchor.ContainsKey("$($u.SourceAnchor)")) { $out[$u.SamAccountName] = "$($index.ByAnchor["$($u.SourceAnchor)"].department)" } }
        $out
    }

    Write-Host "`n== 4. 反映 → 実行を待つ → Entra の値を確かめる"
    $t0 = Get-Date
    Publish-CssStaging -WorkspacePath $WorkspacePath -Force
    $st = & $waitRun $t0 '反映'
    Add-Result '反映後の実行' ($st.LastState -eq 'Succeeded') "最後の実行 $($st.LastState)（$($st.LastEnded)）"
    $now = & $readEntra
    foreach ($sam in $predicted.Keys | Sort-Object) {
        $p = $predicted[$sam]
        if (-not $p.EntraId) { continue }
        Add-Result "反映 $sam" ($now[$sam] -ceq $p.After) "予測 '$($p.After)' / Entra '$($now[$sam])'"
    }

    Write-Host "`n== 5. 取り消し → 実行を待つ → 元の値に戻ったか確かめる"
    $t1 = Get-Date
    Undo-CssStaging -WorkspacePath $WorkspacePath -Force
    $st = & $waitRun $t1 '取り消し'
    Add-Result '取り消し後の実行' ($st.LastState -eq 'Succeeded') "最後の実行 $($st.LastState)（$($st.LastEnded)）"
    $now = & $readEntra
    foreach ($sam in $predicted.Keys | Sort-Object) {
        $p = $predicted[$sam]
        if (-not $p.EntraId) { continue }
        Add-Result "取り消し $sam" ($now[$sam] -ceq $p.Entra) "元の値 '$($p.Entra)' / Entra '$($now[$sam])'"
    }
    try {
        $baselineJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
        $liveJson = & $mod { Get-CssJobSchemaJson }
        $same = & $mod { param($a, $b) Test-CssSchemaSame $a $b } $baselineJson $liveJson
        Add-Result 'スキーマが開始時と同じ' $same 'version を除いて比べる'
    }
    catch { Add-Result 'スキーマが開始時と同じ' $false $_.Exception.Message }

    Write-Host "`n== 6. 一時停止に戻す（E2E の前の状態）"
    Suspend-CssSyncJob -Force
    $st = Get-CssSyncJobStatus -WorkspacePath $WorkspacePath
    Add-Result '最後の状態' ($st.Code -eq 'Paused') "code=$($st.Code) schedule=$($st.ScheduleState)"
}
finally {
    Write-Host "`n== 結果"
    $results | Format-Table -AutoSize -Wrap | Out-Host
    $results | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $WorkspacePath "e2e-$stamp-results.json") -Encoding utf8
    Stop-Transcript | Out-Null
}
