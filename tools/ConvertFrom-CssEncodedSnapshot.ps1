<#
.SYNOPSIS
    Export-CssAdSnapshot.ps1 -Encoded の出力（ログなど）から、AD のスナップショットの JSON を取り出してファイルに書く。
    バイト数と SHA-256 を確かめる。
.EXAMPLE
    .\ConvertFrom-CssEncodedSnapshot.ps1 -InputPath .\job-log.txt -Path .\ad-snapshot.json
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
$lines = Get-Content -LiteralPath $InputPath
$begin = $lines | Select-String -Pattern '-----BEGIN CSS SNAPSHOT (\d+) ([0-9a-f]{64})-----' | Select-Object -Last 1
if (-not $begin) { throw '入力に BEGIN CSS SNAPSHOT の行がありません' }
$length = [int]$begin.Matches[0].Groups[1].Value
$hash = $begin.Matches[0].Groups[2].Value
$b64 = New-Object System.Text.StringBuilder
for ($i = $begin.LineNumber; $i -lt $lines.Count; $i++) {
    $line = $lines[$i].Trim()
    if ($line -eq '-----END CSS SNAPSHOT-----') { break }
    if ($line -notmatch '^[A-Za-z0-9+/=]+$') { throw "Base64 でない行があります（$($i + 1) 行目）" }
    $null = $b64.Append($line)
}
$ms = New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($b64.ToString()))
$gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Decompress)
$out = New-Object System.IO.MemoryStream
$gz.CopyTo($out)
$bytes = $out.ToArray()
if ($bytes.Length -ne $length) { throw "バイト数が違います（期待 $length、実際 $($bytes.Length)）" }
$actual = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
if ($actual -ne $hash) { throw 'SHA-256 が違います' }
$full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
[System.IO.File]::WriteAllBytes($full, $bytes)
Write-Host "書き出しました: $full（$length バイト）"
