function Initialize-CssDiffContext {
    <# 差分の評価に要るもの（スキーマ、変わったもの、評価する属性、AD の取得元）をまとめる #>
    param(
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [string[]]$Target, [switch]$AllMappings
    )
    $afterSource = 'file'
    if (-not $BeforeSchemaPath -or -not $AfterSchemaPath) {
        $r = Resolve-CssStagingSchema $WorkspacePath
        if (-not $BeforeSchemaPath) { $BeforeSchemaPath = $r.Before }
        if (-not $AfterSchemaPath) { $AfterSchemaPath = $r.After; $afterSource = $r.AfterSource }
    }
    $before = Read-CssSchemaModel -Path $BeforeSchemaPath -Label 'before'
    $after = Read-CssSchemaModel -Path $AfterSchemaPath -Label 'after'
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($w in $before.Warnings) { $warnings.Add("変更前: $w") }
    foreach ($w in $after.Warnings) { $warnings.Add("変更後: $w") }
    $changes = @(Compare-CssSchemaModel -Before $before -After $after)
    $targets = Get-CssDiffTarget -Before $before -After $after -Changes $changes -Extra $Target -All:$AllMappings

    $snapshot = $null
    $domain = $null
    if ($AdSnapshotPath) {
        $snapshot = Read-CssAdSnapshot -Path $AdSnapshotPath
        $domain = $snapshot.Domain
        $need = Get-CssRequiredAdAttribute -SchemaPath $before.Path, $after.Path
        $missing = @($need | Where-Object { $n = $_; -not ($snapshot.Attributes | Where-Object { $_ -ieq $n }) })
        if ($missing.Count) { $warnings.Add("AD のスナップショットに読んでいない属性があります（値がないものとして評価します）: $($missing -join ', ')") }
    }
    else {
        $domain = Get-CssAdDomainInfo -Server $Server -Credential $Credential
    }
    foreach ($w in $warnings) { Write-Warning $w }
    [pscustomobject]@{
        Before      = $before
        After       = $after
        AfterSource = $afterSource
        Changes     = $changes
        Targets     = $targets
        Snapshot    = $snapshot
        Domain      = $domain
        Warnings    = @($warnings)
    }
}

function Test-CssUser {
    <#
    .SYNOPSIS
        ユーザー 1 件について、スコープ判定、紐付け、属性ごとの変更前後と Entra の現在値を出す。
    .DESCRIPTION
        評価する属性は、既定では変わったマッピングだけ。-AllMappings ですべて、-Target で指定したものを加える。
        スキーマを省略すると作業フォルダーのもの（Start-CssStaging で退避した変更前と、変更後）を使う。
        AD はライブ（LDAP）か、-AdSnapshotPath のスナップショットから読む。Entra の現在値には Connect-CssGraph が要る。
    .EXAMPLE
        Test-CssUser -Identity cs-user01 -AllMappings
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [string[]]$Target, [switch]$AllMappings, [switch]$SkipEntra, [switch]$Raw
    )
    $ctx = Initialize-CssDiffContext -BeforeSchemaPath $BeforeSchemaPath -AfterSchemaPath $AfterSchemaPath -WorkspacePath $WorkspacePath `
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings
    $ad = if ($ctx.Snapshot) {
        @($ctx.Snapshot.Objects | Where-Object {
                $_.DistinguishedName -ieq $Identity -or (@(Get-CssAdValue $_ 'sAMAccountName') -icontains $Identity) -or (@(Get-CssAdValue $_ 'userPrincipalName') -icontains $Identity)
            })
    }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path
        @(Read-CssAdUser -Server $Server -Credential $Credential -Attributes $attrs -Identity $Identity)
    }
    if ($ad.Count -eq 0) { throw "AD にユーザー $Identity が見つかりません" }
    if ($ad.Count -gt 1) { throw "AD にユーザー $Identity が $($ad.Count) 件あります" }
    $index = $null
    if (-not $SkipEntra) {
        $index = Get-CssEntraUserIndex -Anchors @(Get-CssSourceAnchor $ad[0]) -UserPrincipalNames @(Get-CssAdValue $ad[0] 'userPrincipalName') -Mode Filter
    }
    Initialize-CssParseCache (Join-Path (Resolve-CssWorkspace $WorkspacePath) 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $u = Invoke-CssUserDiff -AdObject $ad[0] -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index }
    finally { Save-CssParseCache }
    if ($Raw) { return $u }
    Write-Host "$($u.SamAccountName)（$($u.DistinguishedName)）: $($u.CategoryLabel)"
    Write-Host "  スコープ: 変更前 $($u.InScopeBefore)$(if ($u.ScopeReasonBefore) { "（$($u.ScopeReasonBefore)）" })、変更後 $($u.InScopeAfter)$(if ($u.ScopeReasonAfter) { "（$($u.ScopeReasonAfter)）" })"
    Write-Host "  評価: API $($script:CssParseStats.Api) 回（$([math]::Round($script:CssParseStats.ApiMs / 1000, 1)) 秒）、キャッシュ $($script:CssParseStats.Cache) 回、ローカル $($script:CssParseStats.Local) 回。全体 $([math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒"
    Write-Host "  紐付け: $($u.Join)$(if ($u.EntraId) { "（Entra の ID $($u.EntraId)）" })$(if ($u.JoinNote) { "。$($u.JoinNote)" })"
    if ($ctx.Targets.Count -eq 0) { Write-Host '  評価する属性がありません（マッピングの変更がありません。-AllMappings ですべて評価します）' }
    $u.Attributes | ForEach-Object {
        [pscustomobject]@{
            Target          = $_.Target
            Status          = $_.Status
            Before          = Format-CssValue $_.Before
            After           = Format-CssValue $_.After
            Entra           = Format-CssValue $_.Entra
            EntraWillChange = $_.EntraWillChange
            Error           = (@($_.BeforeError, $_.AfterError) | Where-Object { $_ }) -join ' / '
            Note            = $_.Note
        }
    }
}

function Invoke-CssDiff {
    <#
    .SYNOPSIS
        スコープに入りうるユーザー全件を評価し、ルールの変更による差分を JSON と CSV に書き出す。
    .DESCRIPTION
        AD は、変更前と変更後の OU のスコープを合わせた場所から読む（どちらかに OU のスコープがなければドメイン全体）。
        評価する属性は、既定では変わったマッピングだけ（-AllMappings ですべて）。parseExpression の結果は
        作業フォルダーの cache/parse-cache.json にキャッシュする（式と、式が参照する属性の値が同じなら API を呼ばない）。
        書き出す先は既定で作業フォルダーの reports。戻り値は結果（Summary、Users、JsonPath、CsvPath）。
    .EXAMPLE
        Invoke-CssDiff
    .EXAMPLE
        Invoke-CssDiff -BeforeSchemaPath .\before.json -AfterSchemaPath .\after.json -AdSnapshotPath .\ad.json -SkipEntra
    #>
    [CmdletBinding()]
    param(
        [string]$BeforeSchemaPath, [string]$AfterSchemaPath, [string]$WorkspacePath,
        [string]$AdSnapshotPath, [string]$Server, [System.Management.Automation.PSCredential]$Credential, [string[]]$SearchBase,
        [string[]]$Target, [switch]$AllMappings, [switch]$SkipEntra,
        [ValidateSet('Auto', 'Filter', 'All')][string]$EntraLookup = 'Auto',
        [string]$OutputPath, [switch]$IncludeUnchanged, [switch]$IncludeOutOfScope
    )
    $started = Get-Date
    $ctx = Initialize-CssDiffContext -BeforeSchemaPath $BeforeSchemaPath -AfterSchemaPath $AfterSchemaPath -WorkspacePath $WorkspacePath `
        -AdSnapshotPath $AdSnapshotPath -Server $Server -Credential $Credential -Target $Target -AllMappings:$AllMappings
    if ($ctx.Changes.Count -eq 0) { Write-Warning '変更前と変更後で、マッピングとスコープの設定が同じです' }

    # AD
    $objects = if ($ctx.Snapshot) { $ctx.Snapshot.Objects }
    else {
        $attrs = Get-CssRequiredAdAttribute -SchemaPath $ctx.Before.Path, $ctx.After.Path
        $bases = if ($SearchBase) { $SearchBase } else { Get-CssSearchBase -Models $ctx.Before, $ctx.After }
        Write-Host "AD を読みます: $(if ($bases) { $bases -join '; ' } else { 'ドメイン全体' })"
        Update-CssProgress @{ Phase = 'AD を読んでいます' }
        @(Read-CssAdUser -Server $Server -Credential $Credential -SearchBase $bases -Attributes $attrs)
    }
    Write-Host "AD のユーザー: $($objects.Count) 件"

    # スコープ
    $scoped = foreach ($o in $objects) {
        [pscustomobject]@{ Ad = $o; Before = (Test-CssInScope $o $ctx.Before); After = (Test-CssInScope $o $ctx.After) }
    }
    $relevant = @($scoped | Where-Object { $_.Before.InScope -ne $false -or $_.After.InScope -ne $false })

    # Entra
    $index = $null
    if (-not $SkipEntra) {
        Update-CssProgress @{ Phase = 'Entra のユーザーを読んでいます' }
        $anchors = @($relevant | ForEach-Object { Get-CssSourceAnchor $_.Ad })
        $upns = @($relevant | Where-Object { -not $_.Before.InScope -and $_.After.InScope } | ForEach-Object { @(Get-CssAdValue $_.Ad 'userPrincipalName')[0] })
        $index = Get-CssEntraUserIndex -Anchors $anchors -UserPrincipalNames $upns -Mode $EntraLookup
        Write-Host "Entra のユーザーを読みました（$($index.Mode)、ソースアンカーで $($index.ByAnchor.Count) 件）"
    }

    # 評価
    $workspace = Resolve-CssWorkspace $WorkspacePath
    Initialize-CssParseCache (Join-Path $workspace 'cache/parse-cache.json')
    $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
    $users = [System.Collections.Generic.List[object]]::new()
    $counts = [ordered]@{}
    foreach ($k in $script:CssCategoryLabels.Keys) { $counts[$k] = 0 }
    $i = 0
    try {
        foreach ($s in $scoped) {
            $i++
            $isRelevant = $s.Before.InScope -ne $false -or $s.After.InScope -ne $false
            if (-not $isRelevant) { $counts['OutOfScope']++; if (-not $IncludeOutOfScope) { continue } }
            Write-Progress -Activity '差分の評価' -Status "$i / $($scoped.Count)（API $($script:CssParseStats.Api) 回、キャッシュ $($script:CssParseStats.Cache) 回）" -PercentComplete ([int](100 * $i / [math]::Max(1, $scoped.Count)))
            Update-CssProgress @{ Phase = '評価しています'; Done = $i; Total = $scoped.Count; Current = @(Get-CssAdValue $s.Ad 'sAMAccountName')[0] }
            $u = Invoke-CssUserDiff -AdObject $s.Ad -Before $ctx.Before -After $ctx.After -Targets $ctx.Targets -Domain $ctx.Domain -EntraIndex $index -ScopeBefore $s.Before -ScopeAfter $s.After
            if ($isRelevant) { $counts[$u.Category]++ }
            $users.Add($u)
            if ($i % 50 -eq 0) { Save-CssParseCache }
        }
    }
    finally {
        Write-Progress -Activity '差分の評価' -Completed
        Save-CssParseCache
    }

    $attrSummary = foreach ($t in $ctx.Targets) {
        $rows = @($users | ForEach-Object { $_.Attributes } | Where-Object { $_.Target -eq $t })
        [pscustomobject]@{
            Target      = $t
            Changed     = @($rows | Where-Object { $_.Status -in 'Changed', 'Added', 'Removed' }).Count
            New         = @($rows | Where-Object { $_.Status -eq 'New' }).Count
            EntraChange = @($rows | Where-Object { $_.EntraWillChange }).Count
            Errors      = @($rows | Where-Object { $_.Status -eq 'Error' }).Count
        }
    }
    $summary = [pscustomobject]@{
        Users       = $objects.Count
        Categories  = [pscustomobject]$counts
        Attributes  = @($attrSummary)
        Api         = $script:CssParseStats.Api
        CacheHits   = $script:CssParseStats.Cache
        Local       = $script:CssParseStats.Local
        ApiSec      = [math]::Round($script:CssParseStats.ApiMs / 1000, 1)
        ElapsedSec  = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    }
    $result = [pscustomobject]@{
        Format        = 'CloudSyncStaging.Diff/1'
        GeneratedAt   = (Get-Date).ToString('o')
        Configuration = if ($script:CssConnection) { $script:CssConnection.ConfigurationName } else { $null }
        JobId         = if ($script:CssConnection) { $script:CssConnection.JobId } else { $null }
        BeforeSchema  = [pscustomobject]@{ Path = $ctx.Before.Path; Version = $ctx.Before.Version }
        AfterSchema   = [pscustomobject]@{ Path = $ctx.After.Path; Version = $ctx.After.Version; Source = $ctx.AfterSource }
        AdSource      = if ($ctx.Snapshot) { "snapshot: $AdSnapshotPath（$($ctx.Snapshot.ExportedAt)）" } else { "ldap: $($ctx.Domain.Server)" }
        Domain        = [pscustomobject]@{ Fqdn = $ctx.Domain.Fqdn; NetBiosName = $ctx.Domain.NetBiosName }
        EntraCompared = -not $SkipEntra
        AllMappings   = [bool]$AllMappings
        Targets       = @($ctx.Targets)
        SchemaChanges = @($ctx.Changes)
        Warnings      = @($ctx.Warnings)
        Summary       = $summary
        Users         = @($users)
    }

    $outDir = if ($OutputPath) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) } else { Join-Path $workspace 'reports' }
    $null = New-Item -ItemType Directory -Force -Path $outDir
    $stamp = '{0:yyyyMMdd-HHmmss}' -f $started
    $jsonPath = Join-Path $outDir "diff-$stamp.json"
    $csvPath = Join-Path $outDir "diff-$stamp.csv"
    $htmlPath = Join-Path $outDir "diff-$stamp.html"
    $result | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $jsonPath -Encoding utf8
    $csvRows = @($users | ForEach-Object { ConvertTo-CssDiffCsvRow -User $_ -IncludeUnchanged:$IncludeUnchanged })
    if ($csvRows.Count) { $csvRows | Export-Csv -LiteralPath $csvPath -Encoding utf8BOM }
    else { Set-Content -LiteralPath $csvPath -Value '"Category","SamAccountName","UserPrincipalName","DistinguishedName","EntraId","Attribute","Status","Before","After","Entra","EntraWillChange","Error","Note"' -Encoding utf8BOM }
    Write-CssReportFile -Diff $result -Path $htmlPath

    Write-Host ('分類: ' + (($counts.GetEnumerator() | ForEach-Object { "$($script:CssCategoryLabels[$_.Key]) $($_.Value)" }) -join '、'))
    Write-Host "parseExpression: API $($summary.Api) 回（$($summary.ApiSec) 秒）、キャッシュ $($summary.CacheHits) 回、ローカル $($summary.Local) 回。全体 $($summary.ElapsedSec) 秒"
    Write-Host "HTML: $htmlPath"
    Write-Host "JSON: $jsonPath"
    Write-Host "CSV: $csvPath"
    $result | Add-Member -NotePropertyName JsonPath -NotePropertyValue $jsonPath
    $result | Add-Member -NotePropertyName CsvPath -NotePropertyValue $csvPath
    $result | Add-Member -NotePropertyName HtmlPath -NotePropertyValue $htmlPath -PassThru
}

function Export-CssDiffReport {
    <#
    .SYNOPSIS
        差分の JSON（Invoke-CssDiff が書き出したもの）から、単一ファイルの HTML レポートを作る。作ったファイルのパスを返す。
    .DESCRIPTION
        Invoke-CssDiff は HTML も書き出すので、これは JSON から作り直すときに使う。
        レポートは差分のデータを JSON で埋め込んだ 1 つのファイルで、ブラウザーで開くと、分類や属性での絞り込み、検索、
        ユーザーごとの属性の変更前後と Entra の現在値の比較ができる。外部のファイルやネットワークには何も取りに行かない。
    .EXAMPLE
        Export-CssDiffReport -Path .\staging\reports\diff-20261218-111451.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)][Alias('JsonPath')][string]$Path,
        [string]$OutputPath
    )
    process {
        $full = (Resolve-Path -LiteralPath $Path).ProviderPath
        $diff = Get-Content -LiteralPath $full -Raw | ConvertFrom-Json -Depth 50 -DateKind String
        if ($diff.Format -ne 'CloudSyncStaging.Diff/1') { throw "差分の JSON の形式が違います: $($diff.Format)" }
        $out = if ($OutputPath) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) } else { [System.IO.Path]::ChangeExtension($full, '.html') }
        Write-CssReportFile -Diff $diff -Path $out
        $out
    }
}
