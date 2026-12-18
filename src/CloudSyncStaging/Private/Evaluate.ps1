# 属性の式の評価
#
# - source.type が Attribute（属性をそのまま流す）と Constant（定数）は、ローカルで値を決める
# - それ以外（関数）は Graph の parseExpression で評価する。式と入力の組み合わせでキャッシュする
# - %DomainFQDN%、%DomainNetBios% は送る前にドメインの値へ置き換える（parseExpression には値がない）

$script:CssParseCache = @{}
$script:CssParseCachePath = $null
$script:CssParseCacheDirty = $false
$script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }

# 進み具合の受け皿（Web UI が使う）。ハッシュテーブルを入れると、差分の評価がそこに進み具合を書く
$script:CssProgress = $null

function Update-CssProgress {
    param([hashtable]$Values)
    $p = $script:CssProgress
    if ($null -eq $p) { return }
    foreach ($k in $Values.Keys) { $p[$k] = $Values[$k] }
    $p['Api'] = $script:CssParseStats.Api
    $p['Cache'] = $script:CssParseStats.Cache
    $p['Local'] = $script:CssParseStats.Local
    $p['UpdatedAt'] = (Get-Date).ToString('o')
}

# parseExpression を呼ぶ処理。テストではこれを差し替える
$script:CssParseInvoker = {
    param([string]$Expression, [object[]]$Properties)
    $body = [ordered]@{
        expression                = $Expression
        targetAttributeDefinition = $null
        testInputObject           = [ordered]@{ definition = $null; properties = @($Properties) }
    } | ConvertTo-Json -Depth 10 -Compress
    $res = Invoke-CssGraphRequest -Method POST -Path (Get-CssParseExpressionPath) -Body $body
    Assert-CssGraphOk $res 'parseExpression'
    $b = $res.Body
    [pscustomobject]@{
        Ok     = [bool]($b.parsingSucceeded -and $b.evaluationSucceeded)
        Values = @($b.evaluationResult | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        Error  = if ($b.parsingSucceeded -and $b.evaluationSucceeded) { $null } elseif ($b.error) { "$($b.error.code): $($b.error.message)" } else { '評価に失敗（理由なし）' }
    }
}

function Initialize-CssParseCache {
    <# キャッシュをファイルから読む（作業フォルダーの cache/parse-cache.json） #>
    param([string]$Path)
    if ($script:CssParseCachePath -eq $Path) { return }
    $script:CssParseCachePath = $Path
    # Web UI では複数のランスペースで同じ表を使うので、同期をとる表にする
    $script:CssParseCache = [hashtable]::Synchronized(@{})
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
        foreach ($k in $data.Keys) { $script:CssParseCache[$k] = [pscustomobject]$data[$k] }
    }
}

function Save-CssParseCache {
    if (-not $script:CssParseCachePath -or -not $script:CssParseCacheDirty) { return }
    $dir = Split-Path $script:CssParseCachePath -Parent
    if ($dir) { $null = New-Item -ItemType Directory -Force -Path $dir }
    # 書き出しのあいだは、ほかのランスペース（Web UI）が表を変えないようにする
    $lock = $script:CssParseCache.SyncRoot
    [System.Threading.Monitor]::Enter($lock)
    try { $script:CssParseCache | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $script:CssParseCachePath -Encoding utf8 }
    finally { [System.Threading.Monitor]::Exit($lock) }
    $script:CssParseCacheDirty = $false
}

$script:CssExpressionVariables = @('DomainFQDN', 'DomainNetBios')

function Get-CssVariableValue {
    <# 変数（DomainFQDN、DomainNetBios）の値 #>
    param([string]$Name, $Domain)
    $v = switch ($Name) {
        'DomainFQDN' { if ($Domain) { $Domain.Fqdn } }
        'DomainNetBios' { if ($Domain) { $Domain.NetBiosName } }
    }
    if (-not $v) { throw "変数 %$Name% の値がありません（AD のドメインの情報が要ります）" }
    $v
}

function Resolve-CssExpressionVariable {
    <# 式の %DomainFQDN% と %DomainNetBios% をドメインの値（文字列の定数）に置き換える #>
    param([string]$Expression, $Domain)
    $out = $Expression
    foreach ($name in $script:CssExpressionVariables) {
        if ($out -match "%$name%") { $out = $out -replace "%$name%", ('"' + (Get-CssVariableValue $name $Domain) + '"') }
    }
    $out
}

function Get-CssExpressionInput {
    <# 式が参照する属性だけを、parseExpression の testInputObject.properties の形にする（値のない属性は入れない） #>
    param([string[]]$AttributeNames, $AdObject)
    foreach ($name in ($AttributeNames | Sort-Object -Unique)) {
        $vals = @(Get-CssAdValue $AdObject $name)
        if ($vals.Count -eq 0) { continue }
        if ($vals.Count -gt 1 -or $name -in 'proxyAddresses', 'memberOf', 'objectClass', 'otherTelephone', 'otherMobile', 'url', 'postOfficeBox') {
            [ordered]@{ key = $name; 'value@odata.type' = '#Collection(String)'; value = @($vals) }
        }
        else {
            [ordered]@{ key = $name; value = $vals[0] }
        }
    }
}

function Get-CssCacheKey {
    param([string]$Expression, [object[]]$Properties)
    $text = $Expression + "`n" + (@($Properties) | ConvertTo-Json -Depth 5 -Compress)
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text))
    [Convert]::ToHexString($hash)
}

function Resolve-CssErrorFunctionResult {
    <#
    .SYNOPSIS
        Error 関数が選ばれた評価の結果を、エラーにする。
        parseExpression は Error("…") を評価すると、失敗にせず、呼び出しごとに違う GUID を値として返す（2026-12-18 Zava で確認）。
        式に Error( があり、結果が入力の値にない GUID 1 つなら、Error 関数が選ばれたとみなす（同期では、そのオブジェクトはエラーになる）
    #>
    param([Parameter(Mandatory)][string]$Expression, [object[]]$Properties, [Parameter(Mandatory)]$Result)
    if (-not $Result.Ok -or @($Result.Values).Count -ne 1) { return $Result }
    $noStrings = [regex]::Replace($Expression, '"(?:[^"\\]|\\.)*"', '""')
    if ($noStrings -notmatch '(?<![A-Za-z0-9_])Error\s*\(') { return $Result }
    $v = "$(@($Result.Values)[0])"
    if ($v -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { return $Result }
    foreach ($p in @($Properties)) { if (@($p.value) -contains $v) { return $Result } }
    $messages = @([regex]::Matches($Expression, '(?<![A-Za-z0-9_])Error\s*\(\s*"((?:[^"\\]|\\.)*)"\s*\)') | ForEach-Object { $_.Groups[1].Value -replace '\\(.)', '$1' } | Sort-Object -Unique)
    $msg = if ($messages.Count -eq 1) { "Error 関数が選ばれました: $($messages[0])" } else { 'Error 関数が選ばれました' }
    [pscustomobject]@{ Ok = $false; Values = @(); Error = "$msg（同期では、このオブジェクトはエラーになり、同期されません）"; By = $Result.By }
}

function Invoke-CssMappingEvaluation {
    <#
    .SYNOPSIS
        マッピング 1 件を AD のオブジェクト 1 件について評価する。
        戻り値: Values（文字列の配列）、Ok、Error、By（local / cache / api）、NoFlow（IgnoreFlowIfNullOrEmpty で流れない）
    #>
    param([Parameter(Mandatory)]$Mapping, [Parameter(Mandatory)]$AdObject, $Domain)
    $result = $null
    if ($Mapping.Type -eq 'Attribute' -and -not $Mapping.Merged) {
        $script:CssParseStats.Local++
        $result = [pscustomobject]@{ Ok = $true; Values = @(Get-CssAdValue $AdObject $Mapping.Name); Error = $null; By = 'local' }
    }
    elseif ($Mapping.Type -eq 'Constant' -and -not $Mapping.Merged) {
        # 変数（%DomainFQDN% など）は Constant として保存されている
        $script:CssParseStats.Local++
        try {
            $value = $Mapping.Name
            if ($value -match '^%([A-Za-z]+)%$') { $value = Get-CssVariableValue $Matches[1] $Domain }
            $result = [pscustomobject]@{ Ok = $true; Values = @($value | Where-Object { $_ -ne '' }); Error = $null; By = 'local' }
        }
        catch { $result = [pscustomobject]@{ Ok = $false; Values = @(); Error = $_.Exception.Message; By = 'local' } }
    }
    else {
        try { $expr = Resolve-CssExpressionVariable -Expression $Mapping.Expression -Domain $Domain }
        catch { return [pscustomobject]@{ Ok = $false; Values = @(); Error = $_.Exception.Message; By = 'local'; NoFlow = $false } }
        $props = @(Get-CssExpressionInput -AttributeNames $Mapping.Attributes -AdObject $AdObject)
        $key = Get-CssCacheKey -Expression $expr -Properties $props
        if ($script:CssParseCache.ContainsKey($key)) {
            $script:CssParseStats.Cache++
            $c = $script:CssParseCache[$key]
            $result = [pscustomobject]@{ Ok = [bool]$c.Ok; Values = @($c.Values); Error = $c.Error; By = 'cache' }
        }
        else {
            $script:CssParseStats.Api++
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = & $script:CssParseInvoker $expr $props
            $script:CssParseStats.ApiMs += $sw.ElapsedMilliseconds
            $script:CssParseCache[$key] = [pscustomobject]@{ Ok = $r.Ok; Values = @($r.Values); Error = $r.Error }
            $script:CssParseCacheDirty = $true
            $result = [pscustomobject]@{ Ok = $r.Ok; Values = @($r.Values); Error = $r.Error; By = 'api' }
        }
        $result = Resolve-CssErrorFunctionResult -Expression $expr -Properties $props -Result $result
    }
    $noFlow = $false
    if ($result.Ok -and @($result.Values).Count -eq 0) {
        if ($Mapping.DefaultValue) { $result.Values = @($Mapping.DefaultValue) }
        elseif ($Mapping.Expression -match '^\s*IgnoreFlowIfNullOrEmpty\(') { $noFlow = $true }
    }
    $result | Add-Member -NotePropertyName NoFlow -NotePropertyValue $noFlow -PassThru
}

function Get-CssSourceAnchor {
    <# ソースアンカー（mS-DS-ConsistencyGuid があればそれ、なければ objectGUID。Base64）。Entra の onPremisesImmutableId と比べる #>
    param($AdObject)
    $c = @(Get-CssAdValue $AdObject 'mS-DS-ConsistencyGuid')
    if ($c.Count) { return $c[0] }
    $g = @(Get-CssAdValue $AdObject 'objectGUID')
    if ($g.Count) { return $g[0] }
    $null
}
