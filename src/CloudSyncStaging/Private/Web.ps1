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
        [System.Management.Automation.PSCredential]$Credential, [int]$Port, [int]$ThrottleLimit = $script:CssDefaultThrottleLimit
    )
    Initialize-CssParseCache (Join-Path $WorkspacePath 'cache/parse-cache.json')
    $bytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    # 画面の既定の言語（起動したときの言語）。要求ごとの言語は X-Css-Lang ヘッダーで来る（Invoke-CssWebApi）
    $lang = Resolve-CssLanguage "$script:CssLanguage"
    if (-not $lang) { $lang = Get-CssDefaultLanguage }
    [hashtable]::Synchronized(@{
            Language       = $lang
            Connection     = $script:CssConnection
            ParseCache     = $script:CssParseCache
            ParseCachePath = $script:CssParseCachePath
            WorkspacePath  = $WorkspacePath
            AdSnapshotPath = $AdSnapshotPath
            Server         = $Server
            Credential     = $Credential
            Port           = $Port
            ThrottleLimit  = $ThrottleLimit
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

function Get-CssWebAppHtml {
    <# 画面（app.html）。起動ごとのトークンと、既定の言語（ja か en）を入れる #>
    param([Parameter(Mandatory)][hashtable]$Shared)
    $lang = Resolve-CssLanguage "$($Shared.Language)"
    if (-not $lang) { $lang = 'ja' }
    [System.IO.File]::ReadAllText((Join-Path $Shared.WebRoot 'app.html')).Replace('__CSS_TOKEN__', $Shared.Token).Replace('__CSS_LANG__', $lang)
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
function Resolve-CssWebKind {
    <# 画面が送るオブジェクトの種類（user か group）。ほかの値や、ないときは User #>
    param($Value)
    if ("$Value" -ieq 'group') { 'Group' } else { 'User' }
}

function Get-CssWebModels {
    <#
        変更前と変更後のスキーマ。ステージング中なら、退避したスキーマと schema-proposed.json（編集できる）。
        そうでなければ、ジョブの現行スキーマを両方に使う（編集できない）。-Kind Group ならグループのモデル
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Kind = 'User')
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    if ($state -and $state.Status -eq 'Staging' -and $state.JobId -eq $Shared.Connection.JobId -and (Test-Path -LiteralPath $state.ProposedSchemaPath)) {
        return [pscustomobject]@{
            Kind     = $Kind
            Before   = Get-CssWebSchemaModel -Shared $Shared -Path $state.BaselineSchemaPath -Label 'before' -Kind $Kind
            After    = Get-CssWebSchemaModel -Shared $Shared -Path $state.ProposedSchemaPath -Label 'after' -Kind $Kind
            Editable = $true
            State    = $state
        }
    }
    $c = Get-CssWebLiveSchema $Shared
    $model = if ($Kind -eq 'Group') {
        if (-not $c.PSObject.Properties['GroupModel'] -or -not $c.GroupModel) { $c | Add-Member -NotePropertyName GroupModel -NotePropertyValue (ConvertTo-CssSchemaModel -Json $c.Json -Label 'live' -Kind Group) -Force }
        $c.GroupModel
    }
    else { $c.Model }
    [pscustomobject]@{ Kind = $Kind; Before = $model; After = $model; Editable = $false; State = $state }
}

function Get-CssWebLiveSchema {
    <# ジョブの現行スキーマ（JSON とモデル）。20 秒キャッシュする（式エディターは入力のたびに評価するため） #>
    param([Parameter(Mandatory)][hashtable]$Shared)
    $c = $Shared.LiveModel
    if (-not $c -or ((Get-Date) - $c.At).TotalSeconds -gt 20) {
        $json = Get-CssJobSchemaJson
        $c = [pscustomobject]@{ At = Get-Date; Json = $json; Model = ConvertTo-CssSchemaModel -Json $json -Label 'live'; Language = $script:CssLanguage }
        $Shared.LiveModel = $c
    }
    elseif ($c.Language -ne $script:CssLanguage) {
        # モデルの警告の文言は作ったときの言語なので、画面の言語が変わったら作り直す（スキーマは取り直さない）
        $c = [pscustomobject]@{ At = $c.At; Json = $c.Json; Model = ConvertTo-CssSchemaModel -Json $c.Json -Label 'live'; Language = $script:CssLanguage }
        $Shared.LiveModel = $c
    }
    $c
}

function Get-CssWebSchemaModel {
    <# ファイルのスキーマのモデル。ファイルの更新時刻が同じなら読み直さない #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Path, [string]$Label, [string]$Kind = 'User')
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    # 言語もキーに入れる（モデルの警告の文言は作ったときの言語）
    $key = "$full|$((Get-Item -LiteralPath $full).LastWriteTimeUtc.Ticks)|$script:CssLanguage|$Kind"
    $hit = $Shared.ModelCache[$key]
    if ($hit) { return $hit }
    $m = Read-CssSchemaModel -Path $full -Label $Label -Kind $Kind
    if ($Shared.ModelCache.Count -gt 20) { $Shared.ModelCache.Clear() }
    $Shared.ModelCache[$key] = $m
    $m
}

function Get-CssWebAdObjects {
    <# AD のユーザー（-Kind Group ならグループ。スナップショットか LDAP）。LDAP は 5 分キャッシュし、要る属性が増えたら読み直す #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string[]]$Attributes, $Models, [switch]$Refresh, [string]$Kind = 'User')
    $cacheName = if ($Kind -eq 'Group') { 'AdGroupCache' } else { 'AdCache' }
    $c = $Shared[$cacheName]
    if ($Shared.AdSnapshotPath) {
        $stamp = (Get-Item -LiteralPath $Shared.AdSnapshotPath).LastWriteTimeUtc.Ticks
        if ($Refresh -or -not $c -or $c.Stamp -ne $stamp) {
            $snap = Read-CssAdSnapshot -Path $Shared.AdSnapshotPath
            $objs = if ($Kind -eq 'Group') { $snap.Groups } else { $snap.Objects }
            $c = [pscustomobject]@{ Stamp = $stamp; Objects = $objs; Domain = $snap.Domain; Attributes = @($snap.Attributes); SearchBase = @($snap.SearchBase); ReadAt = Get-Date; Source = 'snapshot' }
            $Shared[$cacheName] = $c
        }
        return $c
    }
    $need = @($Attributes | Where-Object { $_ })
    $fresh = $c -and ((Get-Date) - $c.ReadAt).TotalMinutes -lt 5 -and -not @($need | Where-Object { $c.Attributes -notcontains $_ }).Count
    if ($Refresh -or -not $fresh) {
        $attrs = @(@($script:CssAdBaseAttributes) + $need + @($(if ($c) { $c.Attributes })) | Where-Object { $_ } | Sort-Object -Unique)
        $bases = if ($Models) { Get-CssSearchBase -Models $Models } else { $null }
        $objects = if ($Kind -eq 'Group') { @(Read-CssAdGroup -Server $Shared.Server -Credential $Shared.Credential -SearchBase $bases -Attributes $attrs) }
        else { @(Read-CssAdUser -Server $Shared.Server -Credential $Shared.Credential -SearchBase $bases -Attributes $attrs) }
        $domain = if ($c -and $c.Domain) { $c.Domain } else { Get-CssAdDomainInfo -Server $Shared.Server -Credential $Shared.Credential }
        $c = [pscustomobject]@{ Stamp = $null; Objects = $objects; Domain = $domain; Attributes = $attrs; ReadAt = Get-Date; Source = 'ldap' }
        $Shared[$cacheName] = $c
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

function Get-CssWebAdIndex {
    <#
        AD のユーザーの索引（読み直すまで使い回す）。
        Entries: sAMAccountName の順に並べた一覧（検索用の文字列つき）。
        ById: DN、sAMAccountName、UPN から引く表。値は、1 人ならそのユーザー、2 人以上なら List
        人数が多いと、要求のたびに全員を調べるのは遅いので、一度だけ作る
    #>
    param([Parameter(Mandatory)]$AdCache)
    if ($AdCache.PSObject.Properties['Index'] -and $AdCache.Index) { return $AdCache.Index }
    $entries = [System.Collections.Generic.List[object]]::new()
    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    # 人数が多いので、関数を呼ばずに値を読み、表へ入れる（5 万人で 1 人 0.2 ms かかっていた）
    foreach ($o in $AdCache.Objects) {
        $attrs = $o.Attributes
        $fast = $false
        if ($attrs -is [System.Collections.IDictionary]) {
            # キーの大文字小文字を区別しない表なら、直接引く
            $fast = $true
            foreach ($k in $attrs.Keys) { $fast = $attrs.Contains("$k".ToUpperInvariant()) -and $attrs.Contains("$k".ToLowerInvariant()); break }
        }
        if ($fast) {
            $sams = @(foreach ($x in @($attrs['sAMAccountName'])) { if ($null -ne $x -and "$x" -ne '') { "$x" } })
            $upns = @(foreach ($x in @($attrs['userPrincipalName'])) { if ($null -ne $x -and "$x" -ne '') { "$x" } })
            $dn = @(foreach ($x in @($attrs['displayName'])) { if ($null -ne $x -and "$x" -ne '') { "$x" } })[0]
        }
        else {
            $sams = @(Get-CssAdValue $o 'sAMAccountName')
            $upns = @(Get-CssAdValue $o 'userPrincipalName')
            $dn = @(Get-CssAdValue $o 'displayName')[0]
        }
        # グループは表示名がなければ cn（同期の DisplayName の既定の式と同じ）
        if (-not $dn -and "$($o.ObjectType)" -eq 'group') { $dn = @(Get-CssAdValue $o 'cn')[0] }
        $sam = $sams[0]
        $upn = $upns[0]
        $entries.Add([pscustomobject]@{ Sam = $sam; Upn = $upn; DisplayName = $dn; Dn = $o.DistinguishedName; Text = "$sam`n$upn`n$dn`n$($o.DistinguishedName)".ToLowerInvariant(); Object = $o })
        foreach ($k in @($o.DistinguishedName) + $sams + $upns) {
            if (-not $k) { continue }
            if (-not $byId.ContainsKey($k)) { $byId[$k] = $o; continue }
            $e = $byId[$k]
            if ($e -is [System.Collections.Generic.List[object]]) { if (-not $e.Contains($o)) { $e.Add($o) } }
            elseif (-not [object]::ReferenceEquals($e, $o)) { $byId[$k] = [System.Collections.Generic.List[object]]@($e, $o) }
        }
    }
    # sAMAccountName の順に並べる（並べ替えは .NET で行う）
    $items = $entries.ToArray()
    $keys = [string[]]::new($items.Count)
    for ($i = 0; $i -lt $items.Count; $i++) { $keys[$i] = "$($items[$i].Sam)" }
    [Array]::Sort($keys, $items, [StringComparer]::OrdinalIgnoreCase)
    $index = [pscustomobject]@{ Entries = $items; ById = $byId }
    $AdCache | Add-Member -NotePropertyName Index -NotePropertyValue $index -Force
    $index
}

function Find-CssWebAdObject {
    <# DN、sAMAccountName、UPN でユーザー（グループ）を 1 件探す（AD のキャッシュの索引を使う） #>
    param([Parameter(Mandatory)]$AdCache, [Parameter(Mandatory)][string]$Identity, [string]$Kind = 'User')
    $byId = (Get-CssWebAdIndex $AdCache).ById
    $hit = @(if ($byId.ContainsKey($Identity)) { $byId[$Identity] })
    if ($Kind -eq 'Group') {
        if ($hit.Count -eq 0) { throw (Get-CssText "AD にグループ $Identity が見つかりません" "Group $Identity wasn't found in AD") }
        if ($hit.Count -gt 1) { throw (Get-CssText "AD にグループ $Identity が $($hit.Count) 件あります" "Found $($hit.Count) groups matching $Identity in AD") }
    }
    if ($hit.Count -eq 0) { throw (Get-CssText "AD にユーザー $Identity が見つかりません" "User $Identity wasn't found in AD") }
    if ($hit.Count -gt 1) { throw (Get-CssText "AD にユーザー $Identity が $($hit.Count) 件あります" "Found $($hit.Count) users matching $Identity in AD") }
    $hit[0]
}

function Get-CssWebEntraIndex {
    <# ユーザー 1 人（グループ 1 件）の Entra の値（30 秒キャッシュ）。グループを読む権限がトークンになければ、グループは Entra と比べない（$null） #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)]$AdObject, [string]$Kind = 'User')
    $key = "$Kind|$($AdObject.DistinguishedName.ToLowerInvariant())"
    $hit = $Shared.EntraCache[$key]
    if ($hit -and ((Get-Date) - $hit.At).TotalSeconds -lt 30) { return $hit.Index }
    $index = if ($Kind -eq 'Group') {
        $ok = $true
        try { Assert-CssGroupScope } catch { $ok = $false }
        if ($ok) { Get-CssEntraGroupIndex -Sids @(Get-CssObjectAnchor $AdObject Group) -Mode Filter } else { $null }
    }
    else { Get-CssEntraUserIndex -Anchors @(Get-CssSourceAnchor $AdObject) -UserPrincipalNames @(Get-CssAdValue $AdObject 'userPrincipalName') -Mode Filter }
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
        adSource      = if ($Shared.AdSnapshotPath) { Get-CssText "スナップショット（$(Split-Path $Shared.AdSnapshotPath -Leaf)）" "Snapshot ($(Split-Path $Shared.AdSnapshotPath -Leaf))" } else { Get-CssText "LDAP$(if ($Shared.Server) { "（$($Shared.Server)）" })" "LDAP$(if ($Shared.Server) { " ($($Shared.Server))" })" }
    }
}
#endregion

#region 式エディター
function Get-CssWebMapping {
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Kind = 'User')
    $m = Get-CssWebModels $Shared -Kind $Kind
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
    # ステージング中に、ジョブのスキーマが変わったか（ポータルでの編集など）
    $portal = $null
    if ($m.Editable) {
        $ls = Get-CssLiveSchemaStatus -State $m.State -LiveJson (Get-CssWebLiveSchema $Shared).Json
        if ($ls -and -not $ls.Incorporated) {
            $portal = [ordered]@{ proposedEdited = $ls.ProposedEdited; changes = @($ls.Changes); warnings = @($ls.Warnings) }
        }
    }
    [ordered]@{
        objectType = $Kind
        editable = $m.Editable
        source   = if ($m.Editable) { 'proposed' } else { 'live' }
        portal   = $portal
        rows     = @($rows)
        changes  = @(Compare-CssSchemaModel -Before $m.Before -After $m.After | ForEach-Object { $_ | Add-Member -NotePropertyName ObjectType -NotePropertyValue $Kind -PassThru -Force })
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
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Target, [AllowEmptyString()][string]$Expression, [Parameter(Mandatory)][string]$Identity, [string]$Kind = 'User')
    if (-not $Expression.Trim()) { throw (Get-CssText '式が空です' 'The expression is empty') }
    $m = Get-CssWebModels $Shared -Kind $Kind
    $template = if ($m.After.Effective.Contains($Target)) { $m.After.Effective[$Target] } elseif ($m.Before.Effective.Contains($Target)) { $m.Before.Effective[$Target] } else { $null }
    $draft = New-CssDraftMapping -Target $Target -Expression $Expression -Template $template
    $need = @(Get-CssWebRequiredAttribute @($m.Before, $m.After)) + @($draft.Attributes)
    $ad = Get-CssWebAdObjects -Shared $Shared -Attributes $need -Models @($m.Before, $m.After) -Kind $Kind
    $obj = Find-CssWebAdObject $ad $Identity -Kind $Kind
    $eff = [ordered]@{}
    foreach ($k in $m.After.Effective.Keys) { $eff[$k] = $m.After.Effective[$k] }
    $eff[$Target] = $draft
    $afterDraft = $m.After | Select-Object * -ExcludeProperty Effective
    $afterDraft | Add-Member -NotePropertyName Effective -NotePropertyValue $eff
    $index = Get-CssWebEntraIndex -Shared $Shared -AdObject $obj -Kind $Kind
    $in = [pscustomobject]@{ InScope = $true; Reason = $null }
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0; Sim = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    # 式エディターでは、グループのメンバーは AD の値（DN）のまま出す（同期の対象になるメンバーの突き合わせは、単体テストと全体実行で行う）
    try { $u = Invoke-CssUserDiff -AdObject $obj -Before $m.Before -After $afterDraft -Targets @($Target) -Domain $ad.Domain -EntraIndex $index -ScopeBefore $in -ScopeAfter $in -Kind $Kind }
    finally { Save-CssParseCache }
    $row = @($u.Attributes)[0]
    $pair = Test-CssInScopePair -AdObject $obj -Before $m.Before -After $m.After -SameScope (Test-CssSameScope $m.Before $m.After)
    $sb = $pair.Before
    $sa = $pair.After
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
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Target, [string]$Expression, [switch]$Revert, [string]$Kind = 'User')
    $m = Get-CssWebModels $Shared -Kind $Kind
    if (-not $m.Editable) { throw (Get-CssText 'ステージング中ではないので保存できません。先に「ステージング開始」を押してください' "Staging isn't in progress, so you can't save. Select ""Start staging"" first") }
    $p = @{ WorkspacePath = $Shared.WorkspacePath; TargetAttribute = $Target; Confirm = $false; ObjectType = $Kind }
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
        if (-not $Expression -or -not $Expression.Trim()) { throw (Get-CssText '式が空です' 'The expression is empty') }
        $p.Expression = $Expression.Trim()
    }
    $r = Set-CssUserMapping @p
    [ordered]@{ objectType = $Kind; target = $Target; before = $r.Before; after = $r.After; objectMappings = $r.ObjectMappings }
}
#endregion

#region ユーザーの一覧
function Get-CssWebUser {
    <#
        ユーザーの選択欄の候補。名前、UPN、表示名、DN の一部で探し、sAMAccountName の順に、スコープ内の人を先に Limit 人まで返す。
        スコープの判定は返す候補を決めるあいだだけ行う（全員は判定しない）。matched は検索に合う人数、more は返さなかった人数
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Query, [switch]$Refresh, [int]$Limit = 50, [string]$Kind = 'User')
    $Limit = [math]::Max(1, [math]::Min(200, $Limit))
    $m = Get-CssWebModels $Shared -Kind $Kind
    $need = @(Get-CssWebRequiredAttribute @($m.Before, $m.After))
    if ($Kind -eq 'Group') { $need += $script:CssAdGroupAttributes }
    $ad = Get-CssWebAdObjects -Shared $Shared -Attributes $need -Models @($m.Before, $m.After) -Refresh:$Refresh -Kind $Kind
    $index = Get-CssWebAdIndex $ad
    $q = "$Query".Trim().ToLowerInvariant()
    $same = Test-CssSameScope $m.Before $m.After
    $inScope = [System.Collections.Generic.List[object]]::new()
    $outScope = [System.Collections.Generic.List[object]]::new()
    $matched = 0
    $checked = 0
    # スコープ外の人が多くても時間がかからないように、判定する人数に上限を置く
    $maxCheck = [math]::Max(500, $Limit * 10)
    foreach ($e in $index.Entries) {
        if ($q -and -not $e.Text.Contains($q)) { continue }
        $matched++
        if ($inScope.Count -ge $Limit -or $checked -ge $maxCheck) { continue }
        $checked++
        $p = Test-CssInScopePair -AdObject $e.Object -Before $m.Before -After $m.After -SameScope $same
        $row = [ordered]@{ sam = $e.Sam; upn = $e.Upn; displayName = $e.DisplayName; dn = $e.Dn; before = $p.Before.InScope; after = $p.After.InScope }
        if ($row.before -or $row.after) { $inScope.Add($row) } elseif ($outScope.Count -lt $Limit) { $outScope.Add($row) }
    }
    $users = @(@($inScope) + @($outScope) | Select-Object -First $Limit)
    [ordered]@{ objectType = $Kind; total = @($ad.Objects).Count; matched = $matched; more = [math]::Max(0, $matched - $users.Count); source = $ad.Source; users = $users }
}
#endregion

#region 単体テストと全体実行（専用のランスペースで動かす）
function Start-CssWebJob {
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][ValidateSet('user', 'diff', 'check')][string]$Kind, [string]$Identity, [string[]]$Targets, [switch]$AllMappings, [switch]$IncludeUnchanged, [switch]$Migration,
        [string]$EvaluationMode = 'Api', $SampleSize, [string[]]$SearchBase, [string]$ObjectType = 'User')
    $lock = $Shared.ControlLock
    [System.Threading.Monitor]::Enter($lock)
    try {
        $old = $Shared.Job
        if ($old -and $old.State -eq 'running') {
            $kindJa = switch ($old.Kind) { 'diff' { '全体実行' } 'check' { 'スコープと上限の点検' } default { '単体テスト' } }
            $kindEn = switch ($old.Kind) { 'diff' { 'full run' } 'check' { 'scope and limits check' } default { 'single-user test' } }
            throw (Get-CssText "$($kindJa)の途中です。終わってから実行してください" "A $kindEn is in progress. Wait until it finishes, then try again")
        }
        if ($Kind -eq 'user' -and -not $Identity) { throw $(if ($ObjectType -eq 'Group') { Get-CssText 'グループを選んでください' 'Select a group' } else { Get-CssText 'ユーザーを選んでください' 'Select a user' }) }
        if (-not $EvaluationMode) { $EvaluationMode = 'Api' }
        if ($EvaluationMode -cnotin 'Api', 'Sample', 'Simulate') { throw (Get-CssText "評価のしかたが正しくありません: $EvaluationMode" "Unknown evaluation mode: $EvaluationMode") }
        $sample = $null
        if ($null -ne $SampleSize -and "$SampleSize" -ne '') {
            $n = 0
            if (-not [int]::TryParse("$SampleSize", [ref]$n) -or $n -lt 0 -or $n -gt 1000) { throw (Get-CssText '式ごとのサンプル数は 0〜1000 の数で入れてください' 'Enter a number from 0 to 1000 for the samples per expression') }
            $sample = $n
        }
        # 対象の OU は DN の形のものだけ（LDAP の検索の起点とスナップショットの絞り込みに使う）
        $bases = @($SearchBase | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        foreach ($b in $bases) {
            if ($b.Length -gt 1000 -or $b -notmatch '^(?:[A-Za-z][A-Za-z0-9-]*=(?:[^,\\]|\\.)+,)*[A-Za-z][A-Za-z0-9-]*=(?:[^,\\]|\\.)+$' -or $b -match '[/\x00-\x1f]') {
                throw (Get-CssText "対象の OU は DN で入れてください（例: OU=Pilot,DC=contoso,DC=com）: $b" "Enter the OU as a DN (for example, OU=Pilot,DC=contoso,DC=com): $b")
            }
        }
        if ($old -and $old.PowerShell) { try { $old.PowerShell.Dispose() } catch { } }
        $job = [hashtable]::Synchronized(@{
                Id          = [guid]::NewGuid().ToString('N').Substring(0, 12)
                Kind        = $Kind
                ObjectType  = $ObjectType
                State       = 'running'
                Identity    = $Identity
                AllMappings = [bool]$AllMappings
                IncludeUnchanged = [bool]$IncludeUnchanged
                Migration   = [bool]$Migration
                EvaluationMode = $EvaluationMode
                SampleSize  = $sample
                SearchBase  = $bases
                Targets     = @($Targets | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^[A-Za-z0-9_.-]+$' })
                Language    = $script:CssLanguage   # 始めた要求の言語。専用のランスペースでも、この言語で文言を作る
                StartedAt   = (Get-Date).ToString('o')
                EndedAt     = $null
                Progress    = [hashtable]::Synchronized(@{ Phase = (Get-CssText '準備しています' 'Preparing') })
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
                    & (Get-Module CloudSyncStaging) {
                        param($s, $j)
                        # このランスペースのモジュールは既定の言語で読み込まれるので、始めた要求の言語にする（ja か en だけ）
                        if ($j.Language -in 'ja', 'en') { $script:CssLanguage = $j.Language }
                        Invoke-CssWebJobBody -Shared $s -Job $j
                    } $Shared $Job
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

function Test-CssWebGroupScope {
    <# グループを読む権限がトークンにあるか #>
    try { Assert-CssGroupScope; $true } catch { $false }
}

function Get-CssWebGroupScopeWarning {
    # サインイン済みの PowerShell では Start-CssWebUI がサインインし直さないので、新しい PowerShell での起動を案内する
    Get-CssText 'グループを読む権限がトークンにないので、Entra のグループとは比べません。比べるには、画面の「終了」で Web UI を止め、新しい PowerShell でモジュールを読み込み、Start-CssWebUI に -TenantId、-ClientId、-IncludeGroups を付けて起動してください。アプリ登録に GroupMember.Read.All（委任）と管理者の同意が要ります（tools/Register-CssApp.ps1 に -ClientId と -IncludeGroups を付けると足せます）' "The token has no permission to read groups, so Entra groups aren't compared. To compare them, stop the Web UI with ""Quit"", import the module in a new PowerShell session, and run Start-CssWebUI with -TenantId, -ClientId, and -IncludeGroups. The app registration needs GroupMember.Read.All (delegated) with admin consent (tools/Register-CssApp.ps1 with -ClientId and -IncludeGroups adds it)"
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
    $common = @{ WorkspacePath = $Shared.WorkspacePath; ThrottleLimit = $(if ($Shared.ThrottleLimit) { $Shared.ThrottleLimit } else { $script:CssDefaultThrottleLimit }) }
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
            Update-CssProgress @{ Phase = (Get-CssText "$($Job.Identity) を評価しています" "Evaluating $($Job.Identity)") }
            $preWarn = @()
            $c = if ($Job.ObjectType -eq 'Group') {
                $skip = -not (Test-CssWebGroupScope)
                if ($skip) { $preWarn += Get-CssWebGroupScopeWarning }
                Invoke-CssWebCapture { Test-CssGroup @common -Identity $Job.Identity -AllMappings:$Job.AllMappings -Raw -SkipEntra:$skip }
            }
            else { Invoke-CssWebCapture { Test-CssUser @common -Identity $Job.Identity -AllMappings:$Job.AllMappings -Raw } }
            $u = $c.Output | Select-Object -Last 1
            $Job.Result = [ordered]@{
                user     = $u
                warnings = @(@($preWarn) + @($c.Log | Where-Object Level -eq 'warn' | ForEach-Object Text))
                stats    = [ordered]@{ api = $script:CssParseStats.Api; cache = $script:CssParseStats.Cache; local = $script:CssParseStats.Local; apiSec = [math]::Round($script:CssParseStats.ApiMs / 1000, 1); sec = [math]::Round($sw.Elapsed.TotalSeconds, 1); parallel = $common.ThrottleLimit }
            }
        }
        elseif ($Job.Kind -eq 'check') {
            # スコープと上限の点検（評価する変更後のスキーマ。ステージングしていなければ、ジョブの今のスキーマ）
            Update-CssProgress @{ Phase = (Get-CssText 'スキーマを読んでいます' 'Reading the schema') }
            $models = Get-CssWebModels $Shared
            $c = Invoke-CssWebCapture {
                if ($Shared.AdSnapshotPath) {
                    $ad = Get-CssWebAdObjects -Shared $Shared
                    $snap = [pscustomobject]@{ Objects = $ad.Objects; SearchBase = @($ad.SearchBase); Domain = $ad.Domain }
                    Invoke-CssScopeCheck -Model $models.After -Snapshot $snap
                }
                else { Invoke-CssScopeCheck -Model $models.After -Server $Shared.Server -Credential $Shared.Credential }
            }
            $r = $c.Output | Select-Object -Last 1
            $Job.Result = [ordered]@{
                checks   = @($r.Checks)
                users    = $r.Users
                probed   = $r.Probed
                warnings = @(@($r.Warnings) + @($c.Log | Where-Object Level -eq 'warn' | ForEach-Object Text))
                schema   = if ($models.Editable) { Get-CssText '変更後のルール' 'the after rules' } else { Get-CssText '同期ジョブの今のルール' 'the sync job''s current rules' }
                sec      = [math]::Round($sw.Elapsed.TotalSeconds, 1)
            }
        }
        else {
            Update-CssProgress @{ Phase = (Get-CssText 'スキーマを読んでいます' 'Reading the schema') }
            $extra = @{ EvaluationMode = $(if ($Job.EvaluationMode) { $Job.EvaluationMode } else { 'Api' }) }
            if ($null -ne $Job.SampleSize) { $extra.SampleSize = [int]$Job.SampleSize }
            if (@($Job.SearchBase).Count) { $extra.SearchBase = @($Job.SearchBase) }
            $preWarn = @()
            if ($Job.ObjectType -eq 'Group') {
                $extra.ObjectType = 'Group'
                # グループを読む権限がトークンになければ、Entra とは比べない（移行前の突き合わせは Entra と比べるのでエラーになる）
                if (-not (Test-CssWebGroupScope) -and -not $Job.Migration) { $extra.SkipEntra = $true; $preWarn += Get-CssWebGroupScopeWarning }
            }
            $c = Invoke-CssWebCapture { Invoke-CssDiff @common @extra -AllMappings:$Job.AllMappings -IncludeUnchanged:([bool]$Job.IncludeUnchanged) -Migration:([bool]$Job.Migration) }
            $r = $c.Output | Select-Object -Last 1
            $e = $r.Evaluation
            $Job.Result = [ordered]@{
                mode          = $r.Mode
                objectType    = $r.ObjectType
                checks        = @($r.Checks)
                migration     = if ($r.Migration) { [ordered]@{ entraSynced = $r.Migration.EntraSynced; matched = $r.Migration.Matched; entraOnly = $r.Migration.EntraOnlyCount; unmapped = @($r.Migration.UnmappedAttributes).Count; entraDiffUsers = $r.Migration.EntraDiffUsers; newUsers = $r.Migration.InScopeByJoin.None; upnCandidates = $r.Migration.InScopeByJoin.UpnCandidate } } else { $null }
                summary       = $r.Summary
                # 評価のしかたと内訳（式ごとの詳しい内訳はレポートにある）
                evaluation    = if ($e) {
                    [ordered]@{
                        mode = $e.Mode; sampleSize = $e.SampleSize; offline = $e.Offline; unique = $e.Unique; cached = $e.Cached; simulated = $e.Simulated
                        api = $e.Api; sampled = $e.Sampled; mismatched = $e.Mismatched; unsupported = $e.Unsupported
                        problems = @($e.Expressions | Where-Object { $_.Status -eq 'Mismatch' -or ($e.Mode -eq 'Sample' -and $_.Mismatched) } | ForEach-Object { @($_.Targets) -join '/' } | Select-Object -First 10)
                    }
                } else { $null }
                schemaChanges = @($r.SchemaChanges).Count
                listed        = @($r.Users).Count
                warnings      = @(@($preWarn) + @($r.Warnings))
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
    # 評価のランスペースが進み具合にキーを足すあいだに Keys を列挙すると例外になる。Clone は SyncRoot の鍵をかけて写す
    $snap = $j.Progress.Clone()
    $p = [ordered]@{}
    foreach ($k in @($snap.Keys)) { $p[$k] = $snap[$k] }
    [ordered]@{
        id          = $j.Id
        kind        = $j.Kind
        objectType  = $(if ($j.ObjectType) { $j.ObjectType } else { 'User' })
        state       = $j.State
        identity    = $j.Identity
        allMappings = $j.AllMappings
        includeUnchanged = [bool]$j.IncludeUnchanged
        migration   = [bool]$j.Migration
        evaluationMode = $j.EvaluationMode
        sampleSize  = $j.SampleSize
        searchBase  = @($j.SearchBase)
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

#region 変更後のスキーマの読み込みと書き出し（作業フォルダーのファイルだけ。Graph には書き込まない）
function Invoke-CssWebSchemaImport {
    <#
        スキーマの JSON（画面で選んだファイル）か、ジョブの現行スキーマ（ポータルで編集したもの）を、変更後のスキーマとして読み込む。
        Apply がなければ、確かめて変更点を返すだけ（確認ダイアログに出す）
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Source, [string]$Json, [string]$FileName, [switch]$Apply)
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    if (-not $state -or $state.Status -ne 'Staging' -or $state.JobId -ne $Shared.Connection.JobId) { throw (Get-CssText 'ステージング中ではないので読み込めません。先に「ステージング開始」を押してください' "Staging isn't in progress, so you can't import. Select ""Start staging"" first") }
    $live = $null
    switch ($Source) {
        'file' { if (-not $Json) { throw (Get-CssText 'スキーマの JSON が空です' 'The schema JSON is empty') } }
        'job' {
            if ($Apply) { $live = Save-CssSchemaFile -WorkspacePath $Shared.WorkspacePath -Label 'live-import'; $Json = [System.IO.File]::ReadAllText($live) }
            else { $Json = Get-CssJobSchemaJson }
        }
        default { throw (Get-CssText "読み込む元が違います: $Source" "Unknown import source: $Source") }
    }
    $plan = Test-CssProposedSchemaImport -State $state -Json $Json
    $res = [ordered]@{
        source         = $Source
        fileName       = $FileName
        changes        = @($plan.Changes)
        warnings       = @($plan.Warnings)
        same           = $plan.Same
        sameAsProposed = $plan.SameAsProposed
        applied        = $false
        backup         = $null
    }
    if ($Apply) {
        $src = if ($Source -eq 'job') { 'job' } else { "file: $FileName" }
        $r = Save-CssProposedSchemaImport -State $state -Json $plan.Json -WorkspacePath $Shared.WorkspacePath -Source $src -LiveSnapshotPath $live
        $res.applied = $true
        $res.backup = $r.Backup
        $Shared.LiveModel = $null
    }
    $res
}

function Invoke-CssWebConnectImport {
    <#
        Connect Sync の同期規則の書き出し（画面で選んだ .ps1。実行しない）から移行ルールを作り、変更後のスキーマとして読み込む。
        元にするのは今の変更後のスキーマ（schema-proposed.json）。Apply がなければ、変換の結果と変更点を返すだけ（確認ダイアログに出す）
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, $Files, [switch]$Apply)
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    if (-not $state -or $state.Status -ne 'Staging' -or $state.JobId -ne $Shared.Connection.JobId) { throw (Get-CssText 'ステージング中ではないので読み込めません。先に「ステージング開始」を押してください' "Staging isn't in progress, so you can't import. Select ""Start staging"" first") }
    $notes = [System.Collections.Generic.List[string]]::new()
    $rules = [System.Collections.Generic.List[object]]::new()
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @($Files | Where-Object { $null -ne $_ })) {
        $name = [System.IO.Path]::GetFileName("$(Get-CssWebArg $f 'name')")
        if ($name -notmatch '(?i)\.ps1$') {
            $notes.Add((Get-CssText "$name は .ps1 ではないので読みません（Synchronization Rules Editor の Export で書き出したスクリプトを選んでください）" "$name is not a .ps1 file, so it is not read (select a script exported with the Export button of the Synchronization Rules Editor)"))
            continue
        }
        $names.Add($name)
        $r = Read-CssConnectRuleFile -Text "$(Get-CssWebArg $f 'text')" -Name $name
        foreach ($n in $r.Notes) { $notes.Add($n) }
        foreach ($x in $r.Rules) { $rules.Add($x) }
    }
    if (-not $rules.Count) { throw (Get-CssText 'New-ADSyncRule の規則が見つかりません。Synchronization Rules Editor の Export で書き出したスクリプトを選んでください' 'No New-ADSyncRule rules were found. Select a script exported with the Export button of the Synchronization Rules Editor') }
    $json = [System.IO.File]::ReadAllText($state.ProposedSchemaPath)
    $plan = Get-CssConnectConversionPlan -Rules $rules.ToArray() -SchemaJson $json
    # parseExpression が受け付けない式は、その属性の流れを「変換できない」にして、スキーマに入れない（件数はその後で数える）
    $set = if (@($plan.Mappings).Count -or @($plan.Scopes).Count) { Set-CssConnectPlanSchema -SchemaJson $json -Plan $plan } else { $null }
    $count = [ordered]@{}
    foreach ($s in 'Converted', 'Approximate', 'NotConverted', 'Skipped') { $count[$s] = @($plan.Items | Where-Object { $_.Status -eq $s -and $_.Kind -in 'Flow', 'Scope' }).Count }
    $res = [ordered]@{
        files        = $names.ToArray()
        notes        = $notes.ToArray()
        rules        = $rules.Count
        skippedRules = @($plan.Items | Where-Object { $_.Kind -eq 'Rule' -and $_.Status -eq 'Skipped' }).Count
        ngRules      = @($plan.Items | Where-Object { $_.Kind -eq 'Rule' -and $_.Status -eq 'NotConverted' }).Count
        counts       = $count
        items        = @($plan.Items | ForEach-Object { [ordered]@{ rule = $_.Rule; file = $_.File; line = $_.Line; kind = $_.Kind; objectType = $_.ObjectType; destination = $_.Destination; target = $_.Target; status = $_.Status; expression = $_.Expression; notes = @($_.Notes) } })
        mappings     = @($plan.Mappings).Count
        scopes       = @($plan.Scopes).Count
        import       = $null
        applied      = $false
    }
    if ($set -and $set.Changed) {
        $newJson = $set.Json
        $label = Get-CssText "Connect Sync の規則（$($names -join '、')）" "Connect Sync rules ($($names -join ', '))"
        $imp = Invoke-CssWebSchemaImport $Shared -Source 'file' -Json $newJson -FileName $label -Apply:$Apply
        $res.import = $imp
        $res.applied = [bool]$imp.applied
    }
    $res
}

function Get-CssWebSchemaExport {
    <# 変更後のスキーマ（schema-proposed.json）か、ステージング開始時のスキーマを、ダウンロード用に返す #>
    param([Parameter(Mandatory)][hashtable]$Shared, [string]$Which)
    $state = Get-CssStagingStateFile $Shared.WorkspacePath
    if (-not $state -or $state.JobId -ne $Shared.Connection.JobId) { throw (Get-CssText 'ステージングの状態ファイルがありません。先に「ステージング開始」を押してください' "There's no staging state file. Select ""Start staging"" first") }
    $path = switch ($Which) {
        'proposed' { $state.ProposedSchemaPath }
        'baseline' { $state.BaselineSchemaPath }
        default { throw (Get-CssText "書き出すスキーマが違います: $Which" "Unknown schema to export: $Which") }
    }
    if (-not (Test-Path -LiteralPath $path)) { throw (Get-CssText "ファイルがありません: $path" "File not found: $path") }
    [ordered]@{ fileName = ('schema-{0}-{1:yyyyMMdd-HHmmss}.json' -f $Which, (Get-Date)); json = [System.IO.File]::ReadAllText($path) }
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
    $graphWrite = $false   # 再開の方法とは別に、Graph に書き込むか
    $title = ''
    $confirm = ''
    switch ($Action) {
        'start' {
            if ($state -and $state.Status -eq 'Staging') { throw (Get-CssText "ステージング中です（$($state.StartedAt) から）。反映か取り消しで終えてから始めてください" "Staging is already in progress (since $($state.StartedAt)). Finish it by publishing or undoing before you start again") }
            $title = Get-CssText 'ステージングを開始します' 'Start staging'
            $confirm = Get-CssText '開始する' 'Start'
            $lines.Add((Get-CssText '同期ジョブの今のルール（スキーマ）を作業フォルダーに退避します。取り消すときは、このルールに戻します。' "Backs up the sync job's current rules (schema) to the workspace folder. Undo restores these rules."))
            if ($job.Code -eq 'Paused') { $lines.Add((Get-CssText '同期ジョブはすでに一時停止しています。止める操作はしません。' "The sync job is already paused, so it won't be paused again.")) }
            else {
                $lines.Add((Get-CssText '同期ジョブを一時停止（pause）します。止めているあいだ、AD の変更は Entra に流れず、Entra の値は今のまま変わりません。' "Pauses the sync job (pause). While it's paused, AD changes don't flow to Entra, and values in Entra stay as they are."))
                $graphWrite = $true
            }
            $lines.Add((Get-CssText 'ルールを変えて確かめた後に、「反映して再開」か「取り消して再開」で終えます。' 'After you change the rules and check the results, finish with "Publish and resume" or "Undo and resume".'))
        }
        'publish' {
            Assert-CssStateForJob $state
            if ($state.Status -ne 'Staging') { throw (Get-CssText "ステージング中ではありません（状態: $($state.Status)）" "Staging isn't in progress (status: $($state.Status))") }
            $plan = Resolve-CssPublishPlan -State $state
            $title = Get-CssText '変更後のルールを反映します' 'Publish the proposed rules'
            $confirm = Get-CssText '反映する' 'Publish'
            if ($plan.PutJson) {
                $lines.Add((Get-CssText '同期ジョブのルールを、変更後のルールに書き換えます（スキーマの PUT）。' "Replaces the sync job's rules with the proposed rules (schema update, PUT)."))
                $lines.Add((Get-CssText '書き込む前に、同期ジョブの今のルールを作業フォルダーに退避します。書き込んだ後は読み直して、送った式のまま保存されたかを確かめます。違っていたら再開しません。' "Before writing, backs up the sync job's current rules to the workspace folder. After writing, reads them back to verify that the expressions were saved exactly as sent. If they differ, the job isn't resumed."))
                $graphWrite = $true
            }
            foreach ($n in $plan.Notes) { $lines.Add($n) }
            $lines.Add((Get-CssText '再開すると、次の実行で、スコープ内の全員を変更後のルールで処理し、Entra の値が、変更後のルールで評価した値に変わります。' 'After the job resumes, the next run processes everyone in scope with the proposed rules, and values in Entra change to the values that the proposed rules produce.'))
            foreach ($w in $plan.Warnings) { $warnings.Add($w) }
            $changes = @($plan.Changes)
            $resume = $true
        }
        'undo' {
            Assert-CssStateForJob $state
            if ($state.Status -notin 'Staging', 'Published') { throw (Get-CssText "取り消せる状態ではありません（状態: $($state.Status)）" "Can't undo in the current status (status: $($state.Status))") }
            $baseJson = [System.IO.File]::ReadAllText($state.BaselineSchemaPath)
            $live = Get-CssJobSchemaJson
            $title = Get-CssText 'ステージングを取り消します' 'Undo staging'
            $confirm = Get-CssText '取り消す' 'Undo'
            if (Test-CssSchemaSame $baseJson $live) { $lines.Add((Get-CssText '同期ジョブのルールはステージング開始時のままなので、ルールは書き換えません。' "The sync job's rules are the same as when staging started, so the rules won't be changed.")) }
            else {
                $lines.Add((Get-CssText '同期ジョブのルールを、ステージング開始時に退避したルールに書き戻します（スキーマの PUT）。' "Restores the sync job's rules to the rules backed up when staging started (schema update, PUT)."))
                $lines.Add((Get-CssText '書き込む前に、同期ジョブの今のルールを作業フォルダーに退避します。書き込んだ後は読み直して確かめます。' "Before writing, backs up the sync job's current rules to the workspace folder. After writing, reads them back to verify."))
                $graphWrite = $true
                $changes = @(Compare-CssSchemaJson -BeforeJson $live -AfterJson $baseJson)
            }
            if ($state.Status -eq 'Published') { $lines.Add((Get-CssText '反映した後なので、再開すると、次の実行で、Entra の値が元のルールの値に戻ります。' 'The rules were already published, so after the job resumes, the next run changes values in Entra back to what the original rules produce.')) }
            else { $lines.Add((Get-CssText 'まだ反映していないので、Entra の値はステージング開始時のままです。再開すると、止めていたあいだの AD の変更だけが Entra に流れます。' "The rules haven't been published, so values in Entra are the same as when staging started. After the job resumes, only the AD changes made while it was paused flow to Entra.")) }
            $resume = $true
        }
        'pause' {
            $title = Get-CssText '同期ジョブを一時停止します' 'Pause the sync job'
            $confirm = Get-CssText '一時停止する' 'Pause'
            $lines.Add((Get-CssText '同期ジョブを一時停止（pause）します。止めているあいだ、AD の変更は Entra に流れず、Entra の値は今のまま変わりません。' "Pauses the sync job (pause). While it's paused, AD changes don't flow to Entra, and values in Entra stay as they are."))
            $lines.Add((Get-CssText 'どこまで同期したかの記録は残るので、再開するとそこから続けます。ステージングの状態は変えません。' "The record of how far the job has synced is kept, so it continues from there when resumed. The staging status doesn't change."))
            $graphWrite = $true
        }
        'resume' {
            $title = Get-CssText '同期ジョブを再開します' 'Resume the sync job'
            $confirm = Get-CssText '再開する' 'Resume'
            $lines.Add((Get-CssText '同期ジョブを再開します。ルールは書き換えず、同期ジョブの今のルールで同期します。' "Resumes the sync job. The rules aren't changed; the job syncs with its current rules."))
            if ($state -and $state.Status -eq 'Staging') { $warnings.Add((Get-CssText 'ステージング中です。反映していない変更後のルールは使われず、同期ジョブの今のルールで同期が動きます。ステージングを終えるなら「反映して再開」か「取り消して再開」を使ってください。' "Staging is in progress. The proposed rules that haven't been published aren't used; the job syncs with its current rules. To finish staging, use ""Publish and resume"" or ""Undo and resume"".")) }
            $resume = $true
        }
        default { throw (Get-CssText "知らない操作です: $Action" "Unknown action: $Action") }
    }
    [ordered]@{
        action   = $Action
        title    = $title
        confirm  = $confirm
        target   = Get-CssText "$($job.Configuration)（$($job.JobId)）" "$($job.Configuration) ($($job.JobId))"
        jobCode  = $job.Code
        lines    = @($lines)
        warnings = @($warnings)
        changes  = $changes
        resume   = $resume
        graphWrite = $graphWrite
    }
}

function Invoke-CssWebControl {
    <# 同期の制御（書き込み）。画面の確認ダイアログで確かめた後に呼ばれる #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Action, [string]$Resume)
    if (-not $Resume) { $Resume = 'start' }
    if ($Resume -notin 'start', 'restart', 'none') { throw (Get-CssText "再開の方法が違います: $Resume" "Unknown resume option: $Resume") }
    $lock = $Shared.ControlLock
    if (-not [System.Threading.Monitor]::TryEnter($lock, 2000)) { throw (Get-CssText 'ほかの操作を実行中です' 'Another operation is in progress') }
    try {
        if ($Shared.Job -and $Shared.Job.State -eq 'running') { throw (Get-CssText '単体テストか全体実行の途中です。終わってから操作してください' 'A single-user test or full run is in progress. Wait until it finishes, then try again') }
        $ws = $Shared.WorkspacePath
        $restart = $Resume -eq 'restart'
        $noResume = $Resume -eq 'none'
        $c = Invoke-CssWebCapture {
            switch ($Action) {
                'start' { $null = Start-CssStaging -WorkspacePath $ws -Force }
                'publish' { Publish-CssStaging -WorkspacePath $ws -Force -Restart:$restart -NoResume:$noResume }
                'undo' { Undo-CssStaging -WorkspacePath $ws -Force -Restart:$restart -NoResume:$noResume }
                'pause' { Suspend-CssSyncJob -WorkspacePath $ws -Force }
                'resume' { if ($Resume -eq 'none') { throw (Get-CssText '再開の方法を選んでください' 'Choose how to resume') }; Resume-CssSyncJob -WorkspacePath $ws -Force -Restart:$restart }
                default { throw (Get-CssText "知らない操作です: $Action" "Unknown action: $Action") }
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
    <#
        API の振り分け。戻り値: Status（HTTP）、Body、Shutdown
        Language は画面が送る X-Css-Lang ヘッダー（ja か en）。ほかの値や、ないときは起動したときの言語（$Shared.Language）。
        Pode はランスペースを使い回すので、要求ごとに必ず決め直す
    #>
    param([Parameter(Mandatory)][hashtable]$Shared, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Name, $Query, $Data, [string]$Language)
    $lang = Resolve-CssLanguage $Language
    if (-not $lang) { $lang = Resolve-CssLanguage "$($Shared.Language)" }
    if (-not $lang) { $lang = Get-CssDefaultLanguage }
    $script:CssLanguage = $lang
    try {
        Enter-CssWebContext $Shared
        $arg = { param($n) $v = Get-CssWebArg $Data $n; if ($null -eq $v) { Get-CssWebArg $Query $n } else { $v } }
        $kind = Resolve-CssWebKind (& $arg 'objectType')
        $body = switch ("$Method $Name") {
            'GET status' { Get-CssWebStatus $Shared }
            'GET mappings' { Get-CssWebMapping $Shared -Kind $kind }
            'GET users' { $lim = 0; if (-not [int]::TryParse("$(& $arg 'limit')", [ref]$lim)) { $lim = 50 }; Get-CssWebUser $Shared -Query (& $arg 'q') -Refresh:("$(& $arg 'refresh')" -eq '1') -Limit $lim -Kind $kind }
            'GET plan' { Get-CssWebPlan $Shared -Action (& $arg 'action') }
            'GET job' { Get-CssWebJob $Shared }
            'GET schema-export' { Get-CssWebSchemaExport $Shared -Which (& $arg 'which') }
            'POST evaluate' { (Invoke-CssWebCapture { Invoke-CssWebEvaluate $Shared -Target (& $arg 'target') -Expression "$(& $arg 'expression')" -Identity (& $arg 'identity') -Kind $kind }).Output | Select-Object -Last 1 }
            'POST mapping-save' { (Invoke-CssWebCapture { Save-CssWebMapping $Shared -Target (& $arg 'target') -Expression (& $arg 'expression') -Kind $kind }).Output | Select-Object -Last 1 }
            'POST mapping-revert' { (Invoke-CssWebCapture { Save-CssWebMapping $Shared -Target (& $arg 'target') -Revert -Kind $kind }).Output | Select-Object -Last 1 }
            'POST connect-import' { (Invoke-CssWebCapture { Invoke-CssWebConnectImport $Shared -Files @(& $arg 'files') -Apply:([bool](& $arg 'apply')) }).Output | Select-Object -Last 1 }
            'POST schema-import' { (Invoke-CssWebCapture { Invoke-CssWebSchemaImport $Shared -Source (& $arg 'source') -Json "$(& $arg 'json')" -FileName "$(& $arg 'fileName')" -Apply:([bool](& $arg 'apply')) }).Output | Select-Object -Last 1 }
            'POST job-start' { Start-CssWebJob $Shared -Kind (& $arg 'kind') -Identity (& $arg 'identity') -Targets @(& $arg 'targets') -AllMappings:([bool](& $arg 'allMappings')) -IncludeUnchanged:([bool](& $arg 'includeUnchanged')) -Migration:([bool](& $arg 'migration')) -EvaluationMode (& $arg 'evaluationMode') -SampleSize (& $arg 'sampleSize') -SearchBase @(& $arg 'searchBase') -ObjectType $kind }
            'POST control' { Invoke-CssWebControl $Shared -Action (& $arg 'action') -Resume "$(& $arg 'resume')" }
            'POST shutdown' { [ordered]@{ ok = $true } }
            default { return @{ Status = 404; Body = [ordered]@{ ok = $false; error = (Get-CssText "API がありません: $Method $Name" "No such API: $Method $Name") }; Shutdown = $false } }
        }
        @{ Status = 200; Body = $body; Shutdown = ($Method -eq 'POST' -and $Name -eq 'shutdown') }
    }
    catch {
        @{ Status = 400; Body = [ordered]@{ ok = $false; error = $_.Exception.Message }; Shutdown = $false }
    }
}
