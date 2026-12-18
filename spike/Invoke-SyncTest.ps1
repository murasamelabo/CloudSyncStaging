#Requires -Version 7.4
#Requires -Modules Microsoft.Graph.Authentication
<#
.SYNOPSIS
    ステージングの流れ（一時停止 → スキーマ変更 → 差分の予測 → 反映 → 取り消し）を検証用テナントで通しで試す。Graph に書き込む。

.DESCRIPTION
    サインインは最初の 1 回だけ。各段の結果は out/sync-test-log.md に追記する。
    途中で失敗したら同期ジョブを一時停止して止める（スキーマは戻さない。戻し方を表示する）。

    段（-Steps で選べる。既定は全段）
      Status       状態を見るだけ
      Baseline     現行スキーマを退避し、ターゲット属性 1 つの式を変えたスキーマのファイルを作る（Graph には書き込まない）。
                   User 向けの object mapping（users と inetOrgPersons）の両方を変える
      Start        再開（start）。初回の同期でテスト ユーザーが Entra に揃うまで待つ
      Pause        一時停止
      PutModified  変更したスキーマを PUT し、読み直して送ったとおりに保存されたかを確かめる。変更後の値を parseExpression で予測する
      Resume       再開（start）だけ。1 回の実行が終わるまで待つ（restart なしで変更が反映されるかを見る）
      Restart      restart（resetScope は空）。予測した値が Entra に出るまで待つ
      Rollback     Baseline で退避したスキーマを PUT して戻す（読み直して確かめる）
      RestartBack  restart。Entra の値が元に戻るまで待つ（ジョブが止まっていれば再開も行う）
      Final        一時停止（schedule は Paused になる。構成を作った直後の Disabled には戻らない）

.EXAMPLE
    ./spike/Invoke-SyncTest.ps1 -TenantId <ID> -ClientId <アプリID>

.EXAMPLE
    # Department の末尾に " (staged)" を付けて、反映と取り消しを start だけで試す
    ./spike/Invoke-SyncTest.ps1 -TenantId <ID> -ClientId <アプリID> -Preset Department -Steps Status,Baseline,PutModified,Resume,Pause,Rollback,Resume,Final
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$ClientId,
    # pwsh -File から渡すときは「Status,Baseline,...」のようにカンマ区切りの 1 つの文字列でもよい
    [string[]]$Steps =@('Status', 'Baseline', 'Start', 'Pause', 'PutModified', 'Resume', 'Pause', 'Restart', 'Pause', 'Rollback', 'RestartBack', 'Final'),
    [string]$UserPrefix = 'cs-user',
    [int]$ExpectedUsers = 3,
    [string]$TargetAttribute = 'ExtensionAttribute15',
    [string]$TestExpression = 'Join("-", "css", Trim([employeeID]))',
    # よく使う組み合わせ。Department: 部署の末尾に " (staged)" を付ける（Exchange の拡張属性以外でも同じ動きか見る）
    [ValidateSet('', 'Department')][string]$Preset = '',
    [int]$StepTimeoutSec = 1500
)

$ErrorActionPreference = 'Stop'
$Steps = @($Steps | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$validSteps = 'Status', 'Baseline', 'Start', 'Pause', 'PutModified', 'Resume', 'Restart', 'Rollback', 'RestartBack', 'Final'
$bad = @($Steps | Where-Object { $_ -notin $validSteps })
if ($bad) { throw "知らない段です: $($bad -join ', ')（使える段: $($validSteps -join ', ')）" }
if ($Preset -eq 'Department') {
    $TargetAttribute = 'Department'
    $TestExpression = 'Join(" ", Trim([department]), "(staged)")'
}
. (Join-Path $PSScriptRoot 'SyncControl.ps1')

$logPath = Join-Path $script:CssOutDir 'sync-test-log.md'
$null = New-Item -ItemType Directory -Force $script:CssOutDir
$baselinePath = $null
$modifiedPath = $null
$predicted = @{}
$original = @{}
$jobStarted = $false

function Get-TargetValue {
    <# Entra のユーザーから、試験しているターゲット属性の現在値を返す #>
    param($User)
    switch ($TargetAttribute) {
        'Department' { [string]$User.Department }
        default { [string]$User.Ext15 }
    }
}

function Test-AllMatch {
    <# すべてのユーザーで、ターゲット属性の値が Expected（sAMAccountName ごと）と一致するか #>
    param($Users, [hashtable]$Expected)
    $Users.Count -ge $ExpectedUsers -and -not ($Users | Where-Object { (Get-TargetValue $_) -cne [string]$Expected[$_.Sam] })
}

function Write-Log {
    param([string[]]$Lines)
    Add-Content -Path $logPath -Value $Lines
    $Lines | ForEach-Object { Write-Host $_ }
}

function Write-State {
    param([string]$Title, [string]$Note)
    $st = Get-CssJobStatus
    $map = Get-CssMappingExpression -TargetAttribute $TargetAttribute
    $users = @(Get-CssEntraUser -Prefix $UserPrefix)
    $lines = @(
        "### $(Get-Date -Format 'HH:mm:ss') $Title"
        ''
        "- ジョブ: code=$($st.Code) schedule=$($st.Schedule)/$($st.Interval) last=$($st.LastState) began=$($st.LastBegan) ended=$($st.LastEnded)"
        "- エクスポートのあった最後の実行: ended=$($st.LastExportsEnded) count=$($st.LastExportsCount) / 件数: $($st.Entries)"
    )
    if ($st.Quarantine -or $st.Error) { $lines += "- 隔離: $($st.Quarantine) / エラー: $($st.Error)" }
    $lines += "- $TargetAttribute のマッピング: ``$map``"
    if ($Note) { $lines += "- $Note" }
    $lines += ''
    if ($users) {
        $lines += '| sAMAccountName | UPN | 有効 | department | employeeId | extensionAttribute15 | 予測 | 最終同期 |'
        $lines += '| --- | --- | --- | --- | --- | --- | --- | --- |'
        $lines += $users | Sort-Object Sam | ForEach-Object { "| $($_.Sam) | $($_.UPN) | $($_.Enabled) | $($_.Department) | $($_.EmployeeId) | $($_.Ext15) | $($predicted[$_.Sam]) | $($_.LastSync) |" }
    }
    else { $lines += "（UPN が $UserPrefix で始まるユーザーは Entra にいない）" }
    $lines += ''
    Write-Log $lines
    [pscustomobject]@{ Status = $st; Users = $users }
}

function Wait-CssCondition {
    <# 条件が満たされるまで、ジョブの状態とユーザーを PollSec ごとに確かめる #>
    param([scriptblock]$Condition, [string]$What, [int]$PollSec = 30)
    $deadline = (Get-Date).AddSeconds($StepTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $st = Get-CssJobStatus
        $users = @(Get-CssEntraUser -Prefix $UserPrefix)
        Write-Host ("{0:HH:mm:ss} 待機中（{1}） code={2} last={3} ended={4} users={5} {6}=[{7}]" -f (Get-Date), $What, $st.Code, $st.LastState, $st.LastEnded, $users.Count, $TargetAttribute, (($users | Sort-Object Sam | ForEach-Object { Get-TargetValue $_ }) -join ','))
        if ($st.Quarantine) { throw "ジョブが隔離されました: $($st.Quarantine) $($st.Error)" }
        if (& $Condition $st $users) { return }
        Start-Sleep -Seconds $PollSec
    }
    throw "$StepTimeoutSec 秒待っても「$What」になりませんでした"
}

function Test-EndedAfter {
    param($Status, [datetimeoffset]$Since)
    $Status.LastEnded -and [datetimeoffset]::Parse($Status.LastEnded) -gt $Since
}

Connect-CssGraph -TenantId $TenantId -ClientId $ClientId
Find-CssJob
Write-Log @('', "## 試験 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", '', "- ジョブ: $script:CssJobId", "- 段: $($Steps -join ' → ')", "- 試験の式（$TargetAttribute）: ``$TestExpression``", '')

try {
    foreach ($step in $Steps) {
        $since = [datetimeoffset]::UtcNow
        switch ($step) {
            'Status' { $null = Write-State 'Status: 試験の前' }
            'Baseline' {
                $baselinePath = Save-CssSchema -Label 'baseline'
                foreach ($u in @(Get-CssEntraUser -Prefix $UserPrefix)) { $original[$u.Sam] = Get-TargetValue $u }
                $source = ConvertTo-CssMappingSource -Expression $TestExpression -TestInput @{ employeeID = 'E1001' }
                $modifiedPath = New-CssModifiedSchema -SourcePath $baselinePath -TargetAttribute $TargetAttribute -MappingSourceJson $source `
                    -OutPath (Join-Path $script:CssOutDir ("schema-{0:yyyyMMdd-HHmmss}-modified.json" -f (Get-Date)))
                Write-Log @("### $(Get-Date -Format 'HH:mm:ss') Baseline", '', "- 退避: $(Split-Path $baselinePath -Leaf)", "- 変更後: $(Split-Path $modifiedPath -Leaf)（User 向けの object mapping すべての $TargetAttribute を差し替え）", '')
            }
            'Start' {
                Resume-CssJob -Force; $jobStarted = $true
                Wait-CssCondition -What "ユーザー $ExpectedUsers 人が Entra に揃い、実行が 1 回終わる" -Condition {
                    param($st, $users) (Test-EndedAfter $st $since) -and $users.Count -ge $ExpectedUsers
                }
                $null = Write-State 'Start: 再開して初回の同期が終わった'
            }
            'Pause' {
                Suspend-CssJob -Force
                Start-Sleep -Seconds 10
                $null = Write-State 'Pause: 一時停止した'
            }
            'PutModified' {
                $diff = @(Set-CssSchema -Path $modifiedPath -Force)
                $putNote = if ($diff.Count) { "送った式と保存された式が $($diff.Count) 件違う（例: $($diff[0].Mapping) は ``$($diff[0].Stored)``）" } else { 'PUT 後に読み直し、送ったマッピングがそのまま保存されていることを確かめた' }
                Start-Sleep -Seconds 10
                # 変更後の値の予測（ツールの差分確認にあたる）。入力は Entra に同期済みの employeeId を使う
                foreach ($u in @(Get-CssEntraUser -Prefix $UserPrefix)) {
                    $inputProps = @(
                        [ordered]@{ key = 'employeeID'; value = [string]$u.EmployeeId }
                        [ordered]@{ key = 'department'; value = [string]$u.Department }
                    )
                    $body = [ordered]@{ expression = $TestExpression; testInputObject = [ordered]@{ definition = $null; properties = $inputProps } } | ConvertTo-Json -Depth 10 -Compress
                    $res = Invoke-CssGraph POST "/v1.0/servicePrincipals/$script:CssSpId/synchronization/templates/$script:CssTemplateId/schema/parseExpression" -JsonBody $body
                    Assert-CssOk $res 'parseExpression'
                    $predicted[$u.Sam] = @($res.Body.evaluationResult) -join ';'
                }
                $null = Write-State 'PutModified: 停止中にスキーマを PUT した（予測の列は parseExpression の結果）' -Note $putNote
            }
            'Resume' {
                Resume-CssJob -Force; $jobStarted = $true
                Wait-CssCondition -What '再開後の実行が 1 回終わる' -Condition { param($st, $users) Test-EndedAfter $st $since }
                $users = @(Get-CssEntraUser -Prefix $UserPrefix)
                $note = if ($predicted.Count -and (Test-AllMatch $users $predicted)) { '全員が予測どおりの値になった' }
                elseif ($original.Count -and (Test-AllMatch $users $original)) { '全員が試験の前の値のまま（または前の値に戻った）' }
                else { '予測とも試験の前の値とも一致しないユーザーがいる' }
                $null = Write-State 'Resume: restart せずに再開し、実行が 1 回終わった' -Note $note
            }
            'Restart' {
                Restart-CssJob -Force; $jobStarted = $true
                Wait-CssCondition -What 'restart 後の実行が終わり、予測どおりの値が Entra に出る' -Condition {
                    param($st, $users)
                    (Test-EndedAfter $st $since) -and (Test-AllMatch $users $predicted)
                }
                $null = Write-State 'Restart: restart 後、予測どおりの値になった'
            }
            'Rollback' {
                $diff = @(Set-CssSchema -Path $baselinePath -Force)
                $putNote = if ($diff.Count) { "送った式と保存された式が $($diff.Count) 件違う" } else { 'PUT 後に読み直し、退避したマッピングがそのまま保存されていることを確かめた' }
                Start-Sleep -Seconds 10
                $null = Write-State 'Rollback: 退避したスキーマを PUT して戻した' -Note $putNote
            }
            'RestartBack' {
                Restart-CssJob -Force; $jobStarted = $true
                Start-Sleep -Seconds 30
                $st = Get-CssJobStatus
                $note = $null
                if ($st.Code -eq 'Paused') {
                    $note = '停止中のジョブは restart だけでは動かなかったため、start も行った'
                    Resume-CssJob -Force
                }
                Wait-CssCondition -What 'restart 後の実行が終わり、Entra の値が試験の前に戻る' -Condition {
                    param($st, $users)
                    (Test-EndedAfter $st $since) -and (Test-AllMatch $users $original)
                }
                $null = Write-State 'RestartBack: 取り消しの restart 後、値が元に戻った' -Note $note
            }
            'Final' {
                Suspend-CssJob -Force
                Start-Sleep -Seconds 10
                $null = Write-State 'Final: 一時停止した（試験の前の Disabled には戻らず、schedule は Paused になる）'
            }
        }
    }
    Write-Log @('試験はすべて終わりました。', '')
}
catch {
    Write-Log @('', "### $(Get-Date -Format 'HH:mm:ss') 失敗: $($_.Exception.Message)", '')
    if ($jobStarted) {
        try { Suspend-CssJob -Force; Write-Log @('- 同期ジョブを一時停止しました') } catch { Write-Log @("- 一時停止にも失敗しました: $($_.Exception.Message)") }
    }
    if ($baselinePath) { Write-Log @("- スキーマを試験の前に戻すには: Set-CssSchema -Path '$baselinePath'", '') }
    throw
}
