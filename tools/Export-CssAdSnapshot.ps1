<#
.SYNOPSIS
    AD のユーザーを、CloudSyncStaging の評価に使うスナップショット（JSON）に書き出す。AD は読み取るだけ。
.DESCRIPTION
    Windows PowerShell 5.1 でも動く。CloudSyncStaging モジュールを入れていない、ドメインのマシンで使う。
    AdReader.ps1 を、このスクリプトと同じフォルダーか、リポジトリの src/CloudSyncStaging/Private から読み込む。
    -SchemaPath にスキーマ（同期ジョブのスキーマの JSON）を渡すと、式とスコープフィルターが参照する属性を、
    OU のスコープの場所から読む。変更前と変更後の両方を渡すと、両方に要る分を読む。
.PARAMETER Encoded
    ファイルに書く代わりに、JSON を gzip と Base64 にして標準出力に書く（リモートで実行し、出力から受け取るとき）。
    受け取った側では tools/ConvertFrom-CssEncodedSnapshot.ps1 で戻す
.EXAMPLE
    .\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
#>
[CmdletBinding()]
param(
    [string]$Path = 'ad-snapshot.json',
    [string]$Server,
    [string[]]$SearchBase,
    [string[]]$Attributes,
    [string[]]$SchemaPath,
    [switch]$Encoded
)
$ErrorActionPreference = 'Stop'

$reader = Join-Path $PSScriptRoot 'AdReader.ps1'
if (-not (Test-Path -LiteralPath $reader)) { $reader = Join-Path $PSScriptRoot '..\src\CloudSyncStaging\Private\AdReader.ps1' }
if (-not (Test-Path -LiteralPath $reader)) { throw 'AdReader.ps1 が見つかりません。このスクリプトと同じフォルダーに置いてください' }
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
    $out = Write-CssAdSnapshot -Path $Path -Server $Server -SearchBase $SearchBase -Attributes $unique
    Write-Host "書き出しました: $out"
    return
}

$tmp = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'css-snapshot-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $null = Write-CssAdSnapshot -Path $tmp -Server $Server -SearchBase $SearchBase -Attributes $unique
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
