# Web UI の API（Pode のルートから呼ぶ）
#
# Pode はリクエストごとに別のランスペースで動き、ランスペースごとにこのモジュールの別の実体がある。
# そのため、接続（トークン）と parseExpression のキャッシュは共有のハッシュテーブル（$Shared）に置き、
# 処理の前に Enter-CssWebContext でこのランスペースのモジュールの変数に入れる。
# 時間のかかる処理（単体テスト、全体実行）は専用のランスペースで動かし、進み具合を $Shared.Job に書く。
#
# 書き込み（同期の制御）は POST /api/control だけ。画面の確認ダイアログで確かめてから呼ばれる。
# トークンは API の応答にもログにも出さない。

function Enter-CssWebContext {
    param([Parameter(Mandatory)][hashtable]$Shared)
    $script:CssConnection = $Shared.Connection
    $script:CssParseCache = $Shared.ParseCache
    $script:CssParseCachePath = $Shared.ParseCachePath
}

function New-CssWebShared {
    <# Web UI の共有の状態を作る。$script:CssConnection と、作業フォルダーのキャッシュを使う #>
    param(
        [Parameter(Mandatory)][string]$WorkspacePath, [string]$AdSnapshotPath, [string]$Server,
        [System.Management.Automation.PSCredential]$Credential, [int]$Port
    )
    Initialize-CssParseCache (Join-Path $WorkspacePath 'cache/parse-cache.json')
    $bytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    [hashtable]::Synchronized(@{
            Connection     = $script:CssConnection
            ParseCache     = $script:CssParseCache
            ParseCachePath = $script:CssParseCachePath
            WorkspacePath  = $WorkspacePath
            AdSnapshotPath = $AdSnapshotPath
            Server         = $Server
            Credential     = $Credential
            Port           = $Port
            Token          = [Convert]::ToHexString($bytes)
            ModulePath     = Join-Path (Split-Path $script:CssWebRoot -Parent) 'CloudSyncStaging.psd1'
            WebRoot        = $script:CssWebRoot
            Job            = $null
            ControlLock    = [object]::new()
            AdCache        = $null
            EntraCache     = [hashtable]::Synchronized(@{})
            ModelCache     = [hashtable]::Synchronized(@{})
            LiveModel      = $null
            StartedAt      = (Get-Date).ToString('o')
        })
}

function Get-CssWebArg {
    param($Data, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Data) { return $null }
    if ($Data -is [System.Collections.IDictionary]) { return $Data[$Name] }
    $p = $Data.PSObject.Properties[$Name]
    if ($p) { $p.Value }
}

function Invoke-CssWebCapture {
    <# スクリプトブロックを実行し、出力と、Write-Host・警告の行を分けて返す #>
    # 呼び出し元の変数をスクリプトブロックから見えるようにするため、ここの変数名は呼び出し元と重ならない名前にする
    param([Parameter(Mandatory)][scriptblock]$CssCaptureScript)
    $cssCaptureLog = [System.Collections.Generic.List[object]]::new()
    $cssCaptureOut = [System.Collections.Generic.List[object]]::new()
    foreach ($cssCaptureItem in (& $CssCaptureScript 6>&1 3>&1)) {
        if ($cssCaptureItem -is [System.Management.Automation.InformationRecord]) { $cssCaptureLog.Add([pscustomobject]@{ Level = 'info'; Text = "$($cssCaptureItem.MessageData)" }) }
        elseif ($cssCaptureItem -is [System.Management.Automation.WarningRecord]) { $cssCaptureLog.Add([pscustomobject]@{ Level = 'warn'; Text = $cssCaptureItem.Message }) }
        else { $cssCaptureOut.Add($cssCaptureItem) }
    }
    [pscustomobject]@{ Output = @($cssCaptureOut); Log = @($cssCaptureLog) }
}

#region スキーマ、AD、Entra
function Get-CssWebModels {
    <#
        変更前と変更後のスキーマ。ステージング中なら、退避したスキーマと schema-proposed.json（編集できる）。
        そうでなければ、ジョブの現行スキーマを両方に使う（編集できない）
    #>
    param([Parameter(Mandatory)][hashtable]$Shared)
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    if ($state -and $state.Status -eq 'Staging' -and $state.JobId -eq $Shared.Connection.JobId -and (Test-Path -LiteralPath $state.ProposedSchemaPath)) {
        return [pscustomobject]@{
            Before   = Get-CssWebSchemaModel -Shared $Shared -Path $state.BaselineSchemaPath -Label 'before'
            After    = Get-CssWebSchemaModel -Shared $Shared -Path $state.ProposedSchemaPath -Label 'after'
            Editable = $true
            State    = $state
        }
    }
    # ジョブの現行スキーマは 20 秒キャッシュする（式エディターは入力のたびに評価するため）
    $c = $Shared.LiveModel
    if (-not $c -or ((Get-Date) - $c.At).TotalSeconds -gt 20) {
        $c = [pscustomobject]@{ At = Get-Date; Model = ConvertTo-CssSchemaModel -Json (Get-CssJobSchemaJson) -Label 'live' }
        $Shared.LiveModel = $c
    }
    [pscustomobject]@{ Before = $c.Model; After = $c.Model; Editable = $false; State = $state }
}

function Get-CssWebSchemaModel {
    <# ファイルのスキーマのモデル。ファイルの更新時刻が同じなら読み直さない #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Path, [string]$Label)
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    $key = "$full|$((Get-Item -LiteralPath $full).LastWriteTimeUtc.Ticks)"
    $hit = $Shared.ModelCache[$key]
    if ($hit) { return $hit }
    $m = Read-CssSchemaModel -Path $full -Label $Label
    if ($Shared.ModelCache.Count -gt 20) { $Shared.ModelCache.Clear() }
    $Shared.ModelCache[$key] = $m
    $m
}

function Get-CssWebAdObjects {
    <# AD のユーザー（スナップショットか LDAP）。LDAP は 5 分キャッシュし、要る属性が増えたら読み直す #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string[]]$Attributes, $Models, [switch]$Refresh)
    $c = $Shared.AdCache
    if ($Shared.AdSnapshotPath) {
        $stamp = (Get-Item -LiteralPath $Shared.AdSnapshotPath).LastWriteTimeUtc.Ticks
        if ($Refresh -or -not $c -or $c.Stamp -ne $stamp) {
            $snap = Read-CssAdSnapshot -Path $Shared.AdSnapshotPath
            $c = [pscustomobject]@{ Stamp = $stamp; Objects = $snap.Objects; Domain = $snap.Domain; Attributes = @($snap.Attributes); ReadAt = Get-Date; Source = 'snapshot' }
            $Shared.AdCache = $c
        }
        return $c
    }
    $need = @($Attributes | Where-Object { $_ })
    $fresh = $c -and ((Get-Date) - $c.ReadAt).TotalMinutes -lt 5 -and -not @($need | Where-Object { $c.Attributes -notcontains $_ }).Count
    if ($Refresh -or -not $fresh) {
        $attrs = @(@($script:CssAdBaseAttributes) + $need + @($(if ($c) { $c.Attributes })) | Where-Object { $_ } | Sort-Object -Unique)
        $bases = if ($Models) { Get-CssSearchBase -Models $Models } else { $null }
        $objects = @(Read-CssAdUser -Server $Shared.Server -Credential $Shared.Credential -SearchBase $bases -Attributes $attrs)
        $domain = if ($c -and $c.Domain) { $c.Domain } else { Get-CssAdDomainInfo -Server $Shared.Server -Credential $Shared.Credential }
        $c = [pscustomobject]@{ Stamp = $null; Objects = $objects; Domain = $domain; Attributes = $attrs; ReadAt = Get-Date; Source = 'ldap' }
        $Shared.AdCache = $c
    }
    $c
}

function Get-CssWebRequiredAttribute {
    param($Models)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $Models) {
        foreach ($e in $m.Effective.Values) { foreach ($a in $e.Attributes) { $null = $names.Add($a) } }
        foreach ($om in $m.ObjectMappings.Values) {
            foreach ($g in @($om.ScopeGroups)) { foreach ($cl in @($g.clauses)) { if ($cl.sourceOperandName) { $null = $names.Add($cl.sourceOperandName) } } }
        }
    }
    @($names)
}

function Find-CssWebAdObject {
    param($Objects, [Parameter(Mandatory)][string]$Identity)
    $hit = @($Objects | Where-Object {
            $_.DistinguishedName -ieq $Identity -or (@(Get-CssAdValue $_ 'sAMAccountName') -icontains $Identity) -or (@(Get-CssAdValue $_ 'userPrincipalName') -icontains $Identity)
        })
    if ($hit.Count -eq 0) { throw "AD にユーザー $Identity が見つかりません" }
    if ($hit.Count -gt 1) { throw "AD にユーザー $Identity が $($hit.Count) 件あります" }
    $hit[0]
}

function Get-CssWebEntraIndex {
    <# ユーザー 1 人の Entra の値（30 秒キャッシュ） #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)]$AdObject)
    $key = $AdObject.DistinguishedName.ToLowerInvariant()
    $hit = $Shared.EntraCache[$key]
    if ($hit -and ((Get-Date) - $hit.At).TotalSeconds -lt 30) { return $hit.Index }
    $index = Get-CssEntraUserIndex -Anchors @(Get-CssSourceAnchor $AdObject) -UserPrincipalNames @(Get-CssAdValue $AdObject 'userPrincipalName') -Mode Filter
    $Shared.EntraCache[$key] = [pscustomobject]@{ At = Get-Date; Index = $index }
    $index
}
#endregion

#region 状態
function Get-CssWebStatus {
    param([Parameter(Mandatory)][hashtable]$Shared)
    $ws = $Shared.WorkspacePath
    $job = $null
    $jobError = $null
    try { $job = Get-CssSyncJobStatus -WorkspacePath $ws } catch { $jobError = $_.Exception.Message }
    $state = Get-CssStagingStateFile $ws
    $running = if ($Shared.Job -and $Shared.Job.State -eq 'running') { $Shared.Job.Kind } else { $null }
    [ordered]@{
        now           = (Get-Date).ToString('o')
        configuration = $Shared.Connection.ConfigurationName
        jobId         = $Shared.Connection.JobId
        job           = if ($job) {
            [ordered]@{
                code               = $job.Code
                scheduleState      = $job.ScheduleState
                interval           = $job.Interval
                lastState          = $job.LastState
                lastBegan          = $job.LastBegan
                lastEnded          = $job.LastEnded
                lastError          = $job.LastError
                lastSuccessEnded   = $job.LastSuccessEnded
                quarantine         = $job.Quarantine
                successiveFailures = $job.SuccessiveFailures
                pausedByToolAt     = $job.PausedByToolAt
                pausedForSec       = if ($job.PausedFor) { [int]$job.PausedFor.TotalSeconds } else { $null }
            }
        } else { $null }
        jobError      = $jobError
        staging       = if ($state) {
            [ordered]@{
                status      = $state.Status
                startedAt   = $state.StartedAt
                pausedAt    = $state.PausedAt
                publishedAt = $state.PublishedAt
                undoneAt    = $state.UndoneAt
                sameJob     = $state.JobId -eq $Shared.Connection.JobId
                history     = @(@($state.History) | Select-Object -Last 8 | ForEach-Object { [ordered]@{ at = $_.At; action = $_.Action } })
            }
        } else { $null }
        running       = $running
        workspace     = $ws
        adSource      = if ($Shared.AdSnapshotPath) { "スナップショット（$(Split-Path $Shared.AdSnapshotPath -Leaf)）" } else { "LDAP$(if ($Shared.Server) { "（$($Shared.Server)）" })" }
    }
}
#endregion

#region 式エディター
function Get-CssWebMapping {
    param([Parameter(Mandatory)][hashtable]$Shared)
    $m = Get-CssWebModels $Shared
    $targets = @(@($m.Before.Effective.Keys) + @($m.After.Effective.Keys) | Sort-Object -Unique)
    $rows = foreach ($t in $targets) {
        $b = if ($m.Before.Effective.Contains($t)) { $m.Before.Effective[$t] } else { $null }
        $a = if ($m.After.Effective.Contains($t)) { $m.After.Effective[$t] } else { $null }
        $cur = if ($a) { $a } else { $b }
        [ordered]@{
            target           = $t
            expression       = if ($a) { $a.Expression } else { $null }
            beforeExpression = if ($b) { $b.Expression } else { $null }
            changed          = (-not $a) -or (-not $b) -or ($a.Expression -cne $b.Expression) -or ($a.FlowType -ne $b.FlowType) -or ("$($a.DefaultValue)" -cne "$($b.DefaultValue)")
            type             = $cur.Type
            flowType         = $cur.FlowType
            defaultValue     = $cur.DefaultValue
            merged           = [bool]$cur.Merged
            attributes       = @($cur.Attributes)
        }
    }
    [ordered]@{
        editable = $m.Editable
        source   = if ($m.Editable) { 'proposed' } else { 'live' }
        rows     = @($rows)
        changes  = @(Compare-CssSchemaModel -Before $m.Before -After $m.After)
        warnings = @($m.After.Warnings)
        sourceAttributes = @($m.Before.SourceAttributes | ForEach-Object { [ordered]@{ name = $_.Name; type = $_.Type; multi = $_.Multivalued } })
    }
}

function New-CssDraftMapping {
    <# 編集中の式から、評価に使うマッピングを作る（参照する属性は式から拾う） #>
    param([Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][string]$Expression, $Template)
    $e = $Expression.Trim()
    $type = 'Function'
    $name = ''
    if ($e -match '^\[([^\[\]]+)\]$') { $type = 'Attribute'; $name = $Matches[1] }
    elseif ($e -match '^%([A-Za-z]+)%$') { $type = 'Constant'; $name = $e }
    elseif ($e -match '^"((?:[^"\\]|\\.)*)"$') { $type = 'Constant'; $name = $Matches[1] -replace '\\(.)', '$1' }
    $noStrings = [regex]::Replace($e, '"(?:[^"\\]|\\.)*"', '""')
    $attrs = @([regex]::Matches($noStrings, '\[([^\[\]]+)\]') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    [pscustomobject]@{
        Target           = $Target
        Type             = $type
        Name             = $name
        Expression       = $e
        SourceJson       = $null
        Attributes       = $attrs
        FlowType         = if ($Template) { $Template.FlowType } else { 'Always' }
        FlowBehavior     = if ($Template) { $Template.FlowBehavior } else { 'FlowWhenChanged' }
        DefaultValue     = if ($Template) { $Template.DefaultValue } else { $null }
        MatchingPriority = if ($Template) { $Template.MatchingPriority } else { 0 }
        Merged           = $false
    }
}

function Invoke-CssWebEvaluate {
    <#
        編集中の式を、サンプルのユーザー 1 人で評価する（保存しない）。変更前の式の結果と Entra の現在値も返す。
        スコープの外のユーザーでも式は評価する（スコープの判定は別に返す）
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Target, [AllowEmptyString()][string]$Expression, [Parameter(Mandatory)][string]$Identity)
    if (-not $Expression.Trim()) { throw '式が空です' }
    $m = Get-CssWebModels $Shared
    $template = if ($m.After.Effective.Contains($Target)) { $m.After.Effective[$Target] } elseif ($m.Before.Effective.Contains($Target)) { $m.Before.Effective[$Target] } else { $null }
    $draft = New-CssDraftMapping -Target $Target -Expression $Expression -Template $template
    $need = @(Get-CssWebRequiredAttribute @($m.Before, $m.After)) + @($draft.Attributes)
    $ad = Get-CssWebAdObjects -Shared $Shared -Attributes $need -Models @($m.Before, $m.After)
    $obj = Find-CssWebAdObject $ad.Objects $Identity
    $eff = [ordered]@{}
    foreach ($k in $m.After.Effective.Keys) { $eff[$k] = $m.After.Effective[$k] }
    $eff[$Target] = $draft
    $afterDraft = $m.After | Select-Object * -ExcludeProperty Effective
    $afterDraft | Add-Member -NotePropertyName Effective -NotePropertyValue $eff
    $index = Get-CssWebEntraIndex -Shared $Shared -AdObject $obj
    $in = [pscustomobject]@{ InScope = $true; Reason = $null }
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $u = Invoke-CssUserDiff -AdObject $obj -Before $m.Before -After $afterDraft -Targets @($Target) -Domain $ad.Domain -EntraIndex $index -ScopeBefore $in -ScopeAfter $in }
    finally { Save-CssParseCache }
    $row = @($u.Attributes)[0]
    $sb = Test-CssInScope $obj $m.Before
    $sa = Test-CssInScope $obj $m.After
    $missing = if ($ad.Source -eq 'snapshot') { @($draft.Attributes | Where-Object { $n = $_; -not ($ad.Attributes | Where-Object { $_ -ieq $n }) }) } else { @() }
    [ordered]@{
        target    = $Target
        row       = $row
        user      = [ordered]@{ sam = $u.SamAccountName; upn = $u.UserPrincipalName; displayName = $u.DisplayName; dn = $u.DistinguishedName; entraId = $u.EntraId; join = $u.Join }
        scope     = [ordered]@{ before = $sb.InScope; beforeReason = $sb.Reason; after = $sa.InScope; afterReason = $sa.Reason }
        inputs    = @($draft.Attributes | ForEach-Object { [ordered]@{ name = $_; values = @(Get-CssAdValue $obj $_) } })
        missing   = $missing
        stats     = [ordered]@{ api = $script:CssParseStats.Api; cache = $script:CssParseStats.Cache; local = $script:CssParseStats.Local; ms = $sw.ElapsedMilliseconds }
    }
}

function Save-CssWebMapping {
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Target, [string]$Expression, [switch]$Revert)
    $m = Get-CssWebModels $Shared
    if (-not $m.Editable) { throw 'ステージング中ではないので保存できません。先に「ステージング開始」を押してください' }
    $p = @{ WorkspacePath = $Shared.WorkspacePath; TargetAttribute = $Target; Confirm = $false }
    if ($Revert) {
        if (-not $m.Before.Effective.Contains($Target)) { $p.Remove = $true }
        else {
            $b = $m.Before.Effective[$Target]
            $src = $b.SourceJson
            if (-not $src) {
                # users と inetOrgPersons で式が違う（Coalesce でまとめていた）ときは、先の object mapping の式に戻す
                $first = @($m.Before.ObjectMappings.Values | Where-Object { $_.Mappings.Contains($Target) })[0]
                $src = $first.Mappings[$Target].SourceJson
            }
            $p.SourceJson = $src
            if ($b.FlowType) { $p.FlowType = $b.FlowType }
            $p.DefaultValue = "$($b.DefaultValue)"
        }
    }
    else {
        if (-not $Expression -or -not $Expression.Trim()) { throw '式が空です' }
        $p.Expression = $Expression.Trim()
    }
    $r = Set-CssUserMapping @p
    [ordered]@{ target = $Target; before = $r.Before; after = $r.After; objectMappings = $r.ObjectMappings }
}
#endregion

#region ユーザーの一覧
function Get-CssWebUser {
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Query, [switch]$Refresh)
    $m = Get-CssWebModels $Shared
    $ad = Get-CssWebAdObjects -Shared $Shared -Attributes (Get-CssWebRequiredAttribute @($m.Before, $m.After)) -Models @($m.Before, $m.After) -Refresh:$Refresh
    $list = foreach ($o in $ad.Objects) {
        $sam = @(Get-CssAdValue $o 'sAMAccountName')[0]
        $upn = @(Get-CssAdValue $o 'userPrincipalName')[0]
        $dn = @(Get-CssAdValue $o 'displayName')[0]
        if ($Query -and -not (@($sam, $upn, $dn, $o.DistinguishedName) | Where-Object { $_ -and $_.IndexOf($Query, [StringComparison]::OrdinalIgnoreCase) -ge 0 })) { continue }
        $sb = Test-CssInScope $o $m.Before
        $sa = Test-CssInScope $o $m.After
        [ordered]@{ sam = $sam; upn = $upn; displayName = $dn; dn = $o.DistinguishedName; before = $sb.InScope; after = $sa.InScope }
    }
    $sorted = @($list | Sort-Object @{ e = { if ($_.before -or $_.after) { 0 } else { 1 } } }, @{ e = { $_.sam } })
    [ordered]@{ total = @($ad.Objects).Count; source = $ad.Source; users = @($sorted | Select-Object -First 300) }
}
#endregion

#region 単体テストと全体実行（専用のランスペースで動かす）
function Start-CssWebJob {
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][ValidateSet('user', 'diff')][string]$Kind, [string]$Identity, [string[]]$Targets, [switch]$AllMappings)
    $lock = $Shared.ControlLock
    [System.Threading.Monitor]::Enter($lock)
    try {
        $old = $Shared.Job
        if ($old -and $old.State -eq 'running') { throw "$(if ($old.Kind -eq 'diff') { '全体実行' } else { '単体テスト' })の途中です。終わってから実行してください" }
        if ($Kind -eq 'user' -and -not $Identity) { throw 'ユーザーを選んでください' }
        if ($old -and $old.PowerShell) { try { $old.PowerShell.Dispose() } catch { } }
        $job = [hashtable]::Synchronized(@{
                Id          = [guid]::NewGuid().ToString('N').Substring(0, 12)
                Kind        = $Kind
                State       = 'running'
                Identity    = $Identity
                AllMappings = [bool]$AllMappings
                Targets     = @($Targets | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^[A-Za-z0-9_.-]+$' })
                StartedAt   = (Get-Date).ToString('o')
                EndedAt     = $null
                Progress    = [hashtable]::Synchronized(@{ Phase = '準備しています' })
                Result      = $null
                Error       = $null
                Log         = $null
                PowerShell  = $null
            })
        $ps = [powershell]::Create()
        $null = $ps.AddScript({
                param($ModulePath, $Shared, $Job)
                $ErrorActionPreference = 'Stop'
                try {
                    Import-Module $ModulePath
                    & (Get-Module CloudSyncStaging) { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $Shared $Job
                }
                catch {
                    $Job.Error = $_.Exception.Message
                    $Job.EndedAt = (Get-Date).ToString('o')
                    $Job.State = 'error'
                }
            }).AddArgument($Shared.ModulePath).AddArgument($Shared).AddArgument($job)
        $job.PowerShell = $ps
        $Shared.Job = $job
        $null = $ps.BeginInvoke()
        Get-CssWebJob $Shared
    }
    finally { [System.Threading.Monitor]::Exit($lock) }
}

function Get-CssWebSchemaPair {
    <#
        単体テストと全体実行で比べるスキーマ。
        ステージング中: 省略（$null）。Resolve-CssStagingSchema が、退避したスキーマと変更後（schema-proposed.json か、ポータルで編集したジョブのスキーマ）を選ぶ
        反映・取り消しの後: ステージング開始時のスキーマと、ジョブの現行スキーマ
        ステージングしていない: ジョブの現行スキーマどうし（-Target や -AllMappings で属性を選んで、Entra の現在値と比べる）
    #>
    param([Parameter(Mandatory)][hashtable]$Shared)
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    $mine = $state -and $state.JobId -eq $Shared.Connection.JobId
    if ($mine -and $state.Status -eq 'Staging') { return $null }
    $live = Save-CssSchemaFile -WorkspacePath $Shared.WorkspacePath -Label 'live'
    if ($mine -and $state.BaselineSchemaPath -and (Test-Path -LiteralPath $state.BaselineSchemaPath)) {
        return [pscustomobject]@{ Before = $state.BaselineSchemaPath; After = $live }
    }
    [pscustomobject]@{ Before = $live; After = $live }
}

function Invoke-CssWebJobBody {
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][hashtable]$Job)
    Enter-CssWebContext $Shared
    $script:CssProgress = $Job.Progress
    $common = @{ WorkspacePath = $Shared.WorkspacePath }
    $pair = Get-CssWebSchemaPair $Shared
    if ($pair) { $common.BeforeSchemaPath = $pair.Before; $common.AfterSchemaPath = $pair.After }
    if (@($Job.Targets).Count) { $common.Target = @($Job.Targets) }
    if ($Shared.AdSnapshotPath) { $common.AdSnapshotPath = $Shared.AdSnapshotPath }
    else {
        if ($Shared.Server) { $common.Server = $Shared.Server }
        if ($Shared.Credential) { $common.Credential = $Shared.Credential }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($Job.Kind -eq 'user') {
            Update-CssProgress @{ Phase = "$($Job.Identity) を評価しています" }
            $c = Invoke-CssWebCapture { Test-CssUser @common -Identity $Job.Identity -AllMappings:$Job.AllMappings -Raw }
            $u = $c.Output | Select-Object -Last 1
            $Job.Result = [ordered]@{
                user  = $u
                stats = [ordered]@{ api = $script:CssParseStats.Api; cache = $script:CssParseStats.Cache; local = $script:CssParseStats.Local; apiSec = [math]::Round($script:CssParseStats.ApiMs / 1000, 1); sec = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
            }
        }
        else {
            Update-CssProgress @{ Phase = 'スキーマを読んでいます' }
            $c = Invoke-CssWebCapture { Invoke-CssDiff @common -AllMappings:$Job.AllMappings }
            $r = $c.Output | Select-Object -Last 1
            $Job.Result = [ordered]@{
                summary       = $r.Summary
                schemaChanges = @($r.SchemaChanges).Count
                listed        = @($r.Users).Count
                warnings      = @($r.Warnings)
                reportUrl     = '/reports/' + (Split-Path $r.HtmlPath -Leaf)
                htmlPath      = $r.HtmlPath
                jsonPath      = $r.JsonPath
                csvPath       = $r.CsvPath
            }
        }
        $Job.Log = @($c.Log)
        $Job.EndedAt = (Get-Date).ToString('o')
        $Job.State = 'done'
    }
    catch {
        $Job.Error = $_.Exception.Message
        $Job.EndedAt = (Get-Date).ToString('o')
        $Job.State = 'error'
    }
    finally { $script:CssProgress = $null }
}

function Get-CssWebJob {
    param([Parameter(Mandatory)][hashtable]$Shared)
    $j = $Shared.Job
    if (-not $j) { return [ordered]@{ state = 'none' } }
    $p = [ordered]@{}
    foreach ($k in @($j.Progress.Keys)) { $p[$k] = $j.Progress[$k] }
    [ordered]@{
        id          = $j.Id
        kind        = $j.Kind
        state       = $j.State
        identity    = $j.Identity
        allMappings = $j.AllMappings
        targets     = @($j.Targets)
        startedAt   = $j.StartedAt
        endedAt     = $j.EndedAt
        progress    = $p
        result      = $j.Result
        error       = $j.Error
        log         = if ($j.Log) { @($j.Log) } else { @() }
    }
}
#endregion

#region 同期の制御（書き込み）
function Get-CssWebPlan {
    <# 確認ダイアログに出す内容（何をするか）。Graph には書き込まない #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Action)
    $ws = $Shared.WorkspacePath
    $state = Get-CssStagingStateFile $ws
    $job = Get-CssSyncJobStatus -WorkspacePath $ws
    $lines = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $changes = @()
    $resume = $false
    $title = ''
    $confirm = ''
    switch ($Action) {
        'start' {
            if ($state -and $state.Status -eq 'Staging') { throw "ステージング中です（$($state.StartedAt) から）。反映か取り消しで終えてから始めてください" }
            $title = 'ステージングを開始します'
            $confirm = '開始する'
            $lines.Add('ジョブの現行スキーマを作業フォルダーに退避します。取り消すときは、このスキーマに戻します。')
            if ($job.Code -eq 'Paused') { $lines.Add('同期ジョブはすでに一時停止しています（停止の操作はしません）。') }
            else { $lines.Add('同期ジョブを一時停止（pause）します。止めているあいだ、AD の変更は Entra に流れません。') }
        }
        'publish' {
            Assert-CssStateForJob $state
            if ($state.Status -ne 'Staging') { throw "ステージング中ではありません（状態: $($state.Status)）" }
            $plan = Resolve-CssPublishPlan -State $state
            $title = '変更後のルールを反映します'
            $confirm = '反映する'
            if ($plan.PutJson) {
                $lines.Add('変更後のスキーマを同期ジョブに書き込みます（PUT）。')
                $lines.Add('書き込む前に、ジョブの現行スキーマを作業フォルダーに退避します。書き込んだ後は読み直して、送った式のまま保存されたかを確かめます。違っていたら再開しません。')
            }
            foreach ($n in $plan.Notes) { $lines.Add($n) }
            $lines.Add('再開すると、最初の実行で、変わったルールがスコープ内の全員に適用されます。')
            foreach ($w in $plan.Warnings) { $warnings.Add($w) }
            $changes = @($plan.Changes)
            $resume = $true
        }
        'undo' {
            Assert-CssStateForJob $state
            if ($state.Status -notin 'Staging', 'Published') { throw "取り消せる状態ではありません（状態: $($state.Status)）" }
            $baseJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
            $live = Get-CssJobSchemaJson
            $title = 'ステージングを取り消します'
            $confirm = '取り消す'
            if (Test-CssSchemaSame $baseJson $live) { $lines.Add('ジョブのスキーマはステージング開始時のままなので、書き込みはしません。') }
            else {
                $lines.Add('ステージング開始時に退避したスキーマを同期ジョブに書き込み（PUT）、ルールを元に戻します。')
                $lines.Add('書き込む前に、ジョブの現行スキーマを作業フォルダーに退避します。書き込んだ後は読み直して確かめます。')
                $changes = @(Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $live) -After (ConvertTo-CssSchemaModel -Json $baseJson))
            }
            if ($state.Status -eq 'Published') { $lines.Add('反映した後なので、再開すると、Entra の値は次の実行で元のルールの値に戻ります。') }
            $resume = $true
        }
        'pause' {
            $title = '同期ジョブを一時停止します'
            $confirm = '一時停止する'
            $lines.Add('同期ジョブを一時停止（pause）します。ステージングの状態は変えません。')
        }
        'resume' {
            $title = '同期ジョブを再開します'
            $confirm = '再開する'
            $lines.Add('同期ジョブを再開します。スキーマは書き込みません。')
            if ($state -and $state.Status -eq 'Staging') { $warnings.Add('ステージング中です。反映していない変更後のルールは使われず、ジョブの今のスキーマで同期が動きます。') }
            $resume = $true
        }
        default { throw "知らない操作です: $Action" }
    }
    [ordered]@{
        action   = $Action
        title    = $title
        confirm  = $confirm
        target   = "$($job.Configuration)（$($job.JobId)）"
        jobCode  = $job.Code
        lines    = @($lines)
        warnings = @($warnings)
        changes  = $changes
        resume   = $resume
    }
}

function Invoke-CssWebControl {
    <# 同期の制御（書き込み）。画面の確認ダイアログで確かめた後に呼ばれる #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Action, [string]$Resume)
    if (-not $Resume) { $Resume = 'start' }
    if ($Resume -notin 'start', 'restart', 'none') { throw "再開の方法が違います: $Resume" }
    $lock = $Shared.ControlLock
    if (-not [System.Threading.Monitor]::TryEnter($lock, 2000)) { throw 'ほかの操作を実行中です' }
    try {
        if ($Shared.Job -and $Shared.Job.State -eq 'running') { throw '単体テストか全体実行の途中です。終わってから操作してください' }
        $ws = $Shared.WorkspacePath
        $restart = $Resume -eq 'restart'
        $noResume = $Resume -eq 'none'
        $c = Invoke-CssWebCapture {
            switch ($Action) {
                'start' { $null = Start-CssStaging -WorkspacePath $ws -Force }
                'publish' { Publish-CssStaging -WorkspacePath $ws -Force -Restart:$restart -NoResume:$noResume }
                'undo' { Undo-CssStaging -WorkspacePath $ws -Force -Restart:$restart -NoResume:$noResume }
                'pause' { Suspend-CssSyncJob -WorkspacePath $ws -Force }
                'resume' { if ($Resume -eq 'none') { throw '再開の方法を選んでください' }; Resume-CssSyncJob -WorkspacePath $ws -Force -Restart:$restart }
                default { throw "知らない操作です: $Action" }
            }
        }
        $Shared.EntraCache.Clear()
        $Shared.LiveModel = $null
        [ordered]@{ ok = $true; action = $Action; log = @($c.Log); status = Get-CssWebStatus $Shared }
    }
    finally { [System.Threading.Monitor]::Exit($lock) }
}
#endregion

function Invoke-CssWebApi {
    <# API の振り分け。戻り値: Status（HTTP）、Body、Shutdown #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Name, $Query, $Data)
    try {
        Enter-CssWebContext $Shared
        $arg = { param($n) $v = Get-CssWebArg $Data $n; if ($null -eq $v) { Get-CssWebArg $Query $n } else { $v } }
        $body = switch ("$Method $Name") {
            'GET status' { Get-CssWebStatus $Shared }
            'GET mappings' { Get-CssWebMapping $Shared }
            'GET users' { Get-CssWebUser $Shared -Query (& $arg 'q') -Refresh:("$(& $arg 'refresh')" -eq '1') }
            'GET plan' { Get-CssWebPlan $Shared -Action (& $arg 'action') }
            'GET job' { Get-CssWebJob $Shared }
            'POST evaluate' { (Invoke-CssWebCapture { Invoke-CssWebEvaluate $Shared -Target (& $arg 'target') -Expression "$(& $arg 'expression')" -Identity (& $arg 'identity') }).Output | Select-Object -Last 1 }
            'POST mapping-save' { (Invoke-CssWebCapture { Save-CssWebMapping $Shared -Target (& $arg 'target') -Expression (& $arg 'expression') }).Output | Select-Object -Last 1 }
            'POST mapping-revert' { (Invoke-CssWebCapture { Save-CssWebMapping $Shared -Target (& $arg 'target') -Revert }).Output | Select-Object -Last 1 }
            'POST job-start' { Start-CssWebJob $Shared -Kind (& $arg 'kind') -Identity (& $arg 'identity') -Targets @(& $arg 'targets') -AllMappings:([bool](& $arg 'allMappings')) }
            'POST control' { Invoke-CssWebControl $Shared -Action (& $arg 'action') -Resume "$(& $arg 'resume')" }
            'POST shutdown' { [ordered]@{ ok = $true } }
            default { return @{ Status = 404; Body = [ordered]@{ ok = $false; error = "API がありません: $Method $Name" }; Shutdown = $false } }
        }
        @{ Status = 200; Body = $body; Shutdown = ($Method -eq 'POST' -and $Name -eq 'shutdown') }
    }
    catch {
        @{ Status = 400; Body = [ordered]@{ ok = $false; error = $_.Exception.Message }; Shutdown = $false }
    }
}
