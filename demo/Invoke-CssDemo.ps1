<#
.SYNOPSIS
    CloudSyncStaging のデモ（CLI）。ステージング開始 → ルールの変更 → 差分の確認 → 反映 → 取り消し を、1 段ずつ見せながら実行する。

.DESCRIPTION
    検証用のテナントだけで使う。同期ジョブの一時停止・再開と、スキーマの更新（PUT）を実際に行う。
    書き込みの前には、ツールが確認を求める（-Force で省く）。段の間では Enter を待つ（-NoPause で待たない）。
    作業フォルダーは -WorkspacePath（既定はこのスクリプトのフォルダーの staging-demo。毎回作り直す）。

.PARAMETER AdSnapshotPath
    AD のスナップショット。省略すると LDAP で読む（このマシンからドメインに届くこと）
.PARAMETER SampleUser
    単体テストと、反映・取り消しの後に Entra の値を確かめるユーザー（sAMAccountName）
.PARAMETER Attribute
    式を変えるマッピング（Entra 側の属性名）
.PARAMETER Expression
    変更後の式

.EXAMPLE
    ./Invoke-CssDemo.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>
.EXAMPLE
    ./Invoke-CssDemo.ps1 -TenantId <ID> -ClientId <ID> -AdSnapshotPath .\ad-snapshot.json -Force -NoPause
#>
#Requires -Version 7.5
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$ClientId,
    [string]$AdSnapshotPath,
    [string]$WorkspacePath = (Join-Path $PSScriptRoot 'staging-demo'),
    [string[]]$SampleUser = @('cs-user01', 'cs-user02', 'cs-user03'),
    [string]$Attribute = 'Department',
    [string]$Expression = 'Join(" ", Trim([department]), "(staged)")',
    [switch]$Force,
    [switch]$NoPause,
    [int]$WaitMinutes = 15
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../src/CloudSyncStaging/CloudSyncStaging.psd1') -Force
if (Test-Path -LiteralPath $WorkspacePath) { Remove-Item -LiteralPath $WorkspacePath -Recurse -Force }
$ws = @{ WorkspacePath = $WorkspacePath }
$ad = if ($AdSnapshotPath) { @{ AdSnapshotPath = (Resolve-Path -LiteralPath $AdSnapshotPath).ProviderPath } } else { @{} }
$write = if ($Force) { @{ Force = $true } } else { @{} }

function Write-Step([string]$Title, [string[]]$Notes) {
    Write-Host ''
    Write-Host "== $Title" -ForegroundColor Cyan
    foreach ($n in $Notes) { Write-Host "   $n" -ForegroundColor DarkCyan }
}
function Wait-Next { if (-not $NoPause) { $null = Read-Host '  （Enter で次へ）' } }
function Wait-SyncRun([datetime]$Since) {
    # 再開の後、次の実行が終わるまで待つ（Get-CssSyncJobStatus を 15 秒ごとに読む）
    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 15
        $st = Get-CssSyncJobStatus @ws
        Write-Host ('   {0:HH:mm:ss} ジョブ {1}、最後の実行 {2}（{3}）' -f (Get-Date), $st.Code, $st.LastState, $st.LastEnded) -ForegroundColor DarkGray
        if ($st.LastEnded -and -not $st.LastExecutionReset -and [datetimeoffset]::Parse($st.LastEnded).UtcDateTime -gt $Since.ToUniversalTime()) { return $true }
    }
    Write-Warning "$WaitMinutes 分待っても同期の実行が終わりませんでした。Get-CssSyncJobStatus で確かめてください"
    $false
}
function Show-Entra([string]$Label) {
    $rows = foreach ($sam in $SampleUser) {
        $u = Test-CssUser -Identity $sam -Target $Attribute @ws @ad -Raw -WarningAction SilentlyContinue 6>$null
        $a = @($u.Attributes)[0]
        [pscustomobject]@{ ユーザー = $sam; 変更前のルール = "$($a.Before)"; 変更後のルール = "$($a.After)"; Entra = "$($a.Entra)" }
    }
    Write-Host "   $Label" -ForegroundColor DarkCyan
    $rows | Format-Table -AutoSize | Out-Host
}

Write-Step '0. 準備' 'Microsoft Graph にサインインし、同期ジョブの状態を見る'
Connect-CssGraph -TenantId $TenantId -ClientId $ClientId
Get-CssSyncJobStatus @ws | Format-List Configuration, Code, ScheduleState, Interval, LastState, LastEnded, Quarantine | Out-Host
Wait-Next

Write-Step '1. ステージング開始' '現行スキーマを作業フォルダーに退避し、同期ジョブを一時停止する', '止めているあいだ、AD の変更は Entra に流れない'
Start-CssStaging @ws @write | Format-List Code, ScheduleState, LastState | Out-Host
Wait-Next

Write-Step '2. ルールの変更' "$Attribute の式を変える。作業フォルダーのファイル（schema-proposed.json）を編集するだけで、まだ送らない", 'users と inetOrgPersons の 2 つの object mapping を同じ式にする'
Set-CssUserMapping @ws -TargetAttribute $Attribute -Expression $Expression -Confirm:$false | Format-List Target, Before, After, ObjectMappings | Out-Host
Compare-CssSchema @ws | Format-Table -AutoSize | Out-Host
Wait-Next

Write-Step '3. 差分の確認' "$($SampleUser[0]) の 1 人分と、スコープに入りうる全員"
Test-CssUser -Identity $SampleUser[0] @ws @ad | Format-Table Target, Status, Before, After, Entra, EntraWillChange -AutoSize | Out-Host
$d = Invoke-CssDiff @ws @ad
$d.Users | Where-Object Category -ne OutOfScope | Format-Table SamAccountName, CategoryLabel, ChangedAttributes, EntraChangedAttributes -AutoSize | Out-Host
Write-Host "   レポート: $($d.HtmlPath)" -ForegroundColor DarkCyan
if (-not $NoPause -and (Read-Host '   レポートをブラウザーで開きますか（y/N）') -eq 'y') { Invoke-Item -LiteralPath $d.HtmlPath }
Wait-Next

Write-Step '4. 反映' '変更後のスキーマを PUT し、保存された式を読み直して確かめてから、同期ジョブを再開する'
$since = Get-Date
Publish-CssStaging @ws @write
if ((Get-CssStagingState @ws).Status -eq 'Published') {
    Write-Host '   同期の実行を待ちます' -ForegroundColor DarkCyan
    if (Wait-SyncRun $since) { Show-Entra '反映の後: Entra の値が、差分で予測した「変更後のルール」の値になったか' }
}
Wait-Next

Write-Step '5. 取り消し' '退避したスキーマを PUT して戻し、同期ジョブを再開する'
$since = Get-Date
Undo-CssStaging @ws @write
if ((Get-CssStagingState @ws).Status -eq 'Undone') {
    Write-Host '   同期の実行を待ちます' -ForegroundColor DarkCyan
    if (Wait-SyncRun $since) { Show-Entra '取り消しの後: Entra の値が「変更前のルール」の値に戻ったか' }
}
Get-CssSyncJobStatus @ws | Format-List Code, ScheduleState, LastState, LastEnded | Out-Host
Write-Host 'デモはここまでです。同期ジョブは動いています（止めるときは Suspend-CssSyncJob）' -ForegroundColor Cyan
