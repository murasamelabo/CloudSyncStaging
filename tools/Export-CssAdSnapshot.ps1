<#
.SYNOPSIS
    AD のユーザーを、CloudSyncStaging の評価に使うスナップショット（JSON）に書き出す。AD は読み取るだけ。
    Exports AD users to a snapshot (JSON) that CloudSyncStaging uses for the evaluation. AD is only read.
.DESCRIPTION
    Windows PowerShell 5.1 でも動く。CloudSyncStaging モジュールを入れていない、ドメインのマシンで使う。
    AdReader.ps1 を、このスクリプトと同じフォルダーか、リポジトリの src/CloudSyncStaging/Private から読み込む。
    -SchemaPath にスキーマ（同期ジョブのスキーマの JSON）を渡すと、式とスコープフィルターが参照する属性を、
    OU のスコープの場所から読む。変更前と変更後の両方を渡すと、両方に要る分を読む。
    Works on Windows PowerShell 5.1 too. Use it on a domain machine that does not have the CloudSyncStaging module.
    It loads AdReader.ps1 from the same folder as this script or from src/CloudSyncStaging/Private in the repository.
    With -SchemaPath (the schema JSON of the sync job), it reads the attributes used by the expressions and scoping filters
    from the OUs in scope. Pass both the before and after schemas to read what both need.

    ドメイン コントローラーなどにコピーして使うときは、このスクリプトと AdReader.ps1、I18n.ps1（src/CloudSyncStaging/Private にある）を同じフォルダーに置く。
    I18n.ps1 は表示の言語（日本語か英語。環境変数 CSS_LANGUAGE か OS の表示言語で決まる）のためのもので、なければ日本語で表示する（OS の表示言語が英語なら英語）。
    When you copy it to a domain controller or another machine, put this script, AdReader.ps1, and I18n.ps1 (in src/CloudSyncStaging/Private) in the same folder.
    I18n.ps1 selects the display language (Japanese or English, from the CSS_LANGUAGE environment variable or the OS display language). Without it, messages are in Japanese (or English if the OS display language is English).
.PARAMETER IncludeGroups
    ユーザーに加えて、グループ（objectCategory=group）も書き出す。グループの評価（Invoke-CssDiff -ObjectType Group）に使う。
    メンバー（member）は、値が多くても全部読む
    Exports groups (objectCategory=group) as well as users. Use it to evaluate groups (Invoke-CssDiff -ObjectType Group).
    All members (member) are read, however many there are
.PARAMETER Encoded
    ファイルに書く代わりに、JSON を gzip と Base64 にして標準出力に書く（リモートで実行し、出力から受け取るとき）。
    受け取った側では tools/ConvertFrom-CssEncodedSnapshot.ps1 で戻す
    Instead of writing a file, writes the JSON to standard output as gzip and Base64 (when you run it remotely and collect the output).
    On the receiving side, restore it with tools/ConvertFrom-CssEncodedSnapshot.ps1
.EXAMPLE
    .\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
.EXAMPLE
    .\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json -IncludeGroups
#>
[CmdletBinding()]
param(
    [string]$Path = 'ad-snapshot.json',
    [string]$Server,
    [string[]]$SearchBase,
    [string[]]$Attributes,
    [string[]]$SchemaPath,
    [switch]$IncludeGroups,
    [switch]$Encoded
)
$ErrorActionPreference = 'Stop'

# 表示の言語（Get-CssText）。AdReader.ps1 より先に読み込む。なければ AdReader.ps1 の代わりの関数を使う
$i18n = Join-Path $PSScriptRoot 'I18n.ps1'
if (-not (Test-Path -LiteralPath $i18n)) { $i18n = Join-Path $PSScriptRoot '..\src\CloudSyncStaging\Private\I18n.ps1' }
if (Test-Path -LiteralPath $i18n) { . $i18n }

$reader = Join-Path $PSScriptRoot 'AdReader.ps1'
if (-not (Test-Path -LiteralPath $reader)) { $reader = Join-Path $PSScriptRoot '..\src\CloudSyncStaging\Private\AdReader.ps1' }
if (-not (Test-Path -LiteralPath $reader)) {
    $notFound = 'AdReader.ps1 が見つかりません。このスクリプトと同じフォルダーに置いてください'
    $notFoundEn = 'AdReader.ps1 was not found. Put it in the same folder as this script'
    if (Get-Command Get-CssText -ErrorAction SilentlyContinue) { throw (Get-CssText $notFound $notFoundEn) }
    throw "$notFound / $notFoundEn"
}
. $reader

function Get-SchemaInfo {
    <# スキーマの JSON から、参照している属性と OU のスコープを取り出す（5.1 の ConvertFrom-Json の大きさの制限を避けて正規表現で読む） #>
    param([string]$File)
    $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $File).ProviderPath)
    $attrs = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($text, '"expression"\s*:\s*"((?:[^"\\]|\\.)*)"')) {
        $expr = [regex]::Unescape($m.Groups[1].Value)
        foreach ($a in [regex]::Matches($expr, '\[([^\[\]]+)\]')) { $attrs.Add($a.Groups[1].Value) }
    }
    foreach ($m in [regex]::Matches($text, '"sourceOperandName"\s*:\s*"((?:[^"\\]|\\.)*)"')) { $attrs.Add([regex]::Unescape($m.Groups[1].Value)) }
    $containers = New-Object System.Collections.Generic.List[string]
    $found = $false
    foreach ($m in [regex]::Matches($text, '"includedContainers"\s*:\s*\[([^\]]*)\]')) {
        $found = $true
        foreach ($c in [regex]::Matches($m.Groups[1].Value, '"((?:[^"\\]|\\.)*)"')) { $containers.Add([regex]::Unescape($c.Groups[1].Value)) }
    }
    New-Object psobject -Property @{ Attributes = $attrs.ToArray(); Containers = $containers.ToArray(); HasContainerFilter = ($found -and $containers.Count -gt 0) }
}

$allAttributes = New-Object System.Collections.Generic.List[string]
foreach ($a in @($Attributes)) { if ($a) { $allAttributes.Add($a) } }
if ($SchemaPath) {
    $bases = New-Object System.Collections.Generic.List[string]
    $wholeDomain = $false
    foreach ($s in $SchemaPath) {
        $info = Get-SchemaInfo $s
        foreach ($a in $info.Attributes) { $allAttributes.Add($a) }
        if ($info.HasContainerFilter) { foreach ($c in $info.Containers) { $bases.Add($c) } } else { $wholeDomain = $true }
    }
    if (-not $SearchBase -and -not $wholeDomain) { $SearchBase = @($bases | Sort-Object -Unique) }
}
$unique = @($allAttributes | Sort-Object -Unique)

if (-not $Encoded) {
    $out = Write-CssAdSnapshot -Path $Path -Server $Server -SearchBase $SearchBase -Attributes $unique -IncludeGroups:$IncludeGroups
    Write-Host (Get-CssText "書き出しました: $out" "Exported: $out")
    return
}

$tmp = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'css-snapshot-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $null = Write-CssAdSnapshot -Path $tmp -Server $Server -SearchBase $SearchBase -Attributes $unique -IncludeGroups:$IncludeGroups
    $bytes = [System.IO.File]::ReadAllBytes($tmp)
    $ms = New-Object System.IO.MemoryStream
    $gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Compress)
    $gz.Write($bytes, 0, $bytes.Length)
    $gz.Close()
    $b64 = [Convert]::ToBase64String($ms.ToArray())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    Write-Output "-----BEGIN CSS SNAPSHOT $($bytes.Length) $hash-----"
    for ($i = 0; $i -lt $b64.Length; $i += 200) { Write-Output $b64.Substring($i, [Math]::Min(200, $b64.Length - $i)) }
    Write-Output '-----END CSS SNAPSHOT-----'
}
finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
