<#
.SYNOPSIS
    Export-CssAdSnapshot.ps1 -Encoded の出力（ログなど）から、AD のスナップショットの JSON を取り出してファイルに書く。
    バイト数と SHA-256 を確かめる。
    Extracts the AD snapshot JSON from the output of Export-CssAdSnapshot.ps1 -Encoded (such as a log) and writes it to a file.
    It checks the byte count and the SHA-256 hash.
.EXAMPLE
    .\ConvertFrom-CssEncodedSnapshot.ps1 -InputPath .\job-log.txt -Path .\ad-snapshot.json
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
# 表示の言語（Get-CssText）。I18n.ps1 がなければ、日本語（環境変数 CSS_LANGUAGE か OS の表示言語が英語なら英語）
$i18n = Join-Path $PSScriptRoot 'I18n.ps1'
if (-not (Test-Path -LiteralPath $i18n)) { $i18n = Join-Path $PSScriptRoot '..\src\CloudSyncStaging\Private\I18n.ps1' }
if (Test-Path -LiteralPath $i18n) { . $i18n }
else {
    function Get-CssText([string]$Ja, [string]$En) {
        $v = "$env:CSS_LANGUAGE".ToLowerInvariant()
        if ($v -like 'en*' -or ($v -notlike 'ja*' -and [System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName -eq 'en')) { $En } else { $Ja }
    }
}
$lines = Get-Content -LiteralPath $InputPath
$begin = $lines | Select-String -Pattern '-----BEGIN CSS SNAPSHOT (\d+) ([0-9a-f]{64})-----' | Select-Object -Last 1
if (-not $begin) { throw (Get-CssText '入力に BEGIN CSS SNAPSHOT の行がありません' 'The input has no BEGIN CSS SNAPSHOT line') }
$length = [int]$begin.Matches[0].Groups[1].Value
$hash = $begin.Matches[0].Groups[2].Value
$b64 = New-Object System.Text.StringBuilder
for ($i = $begin.LineNumber; $i -lt $lines.Count; $i++) {
    $line = $lines[$i].Trim()
    if ($line -eq '-----END CSS SNAPSHOT-----') { break }
    if ($line -notmatch '^[A-Za-z0-9+/=]+$') { throw (Get-CssText "Base64 でない行があります（$($i + 1) 行目）" "Line $($i + 1) is not Base64") }
    $null = $b64.Append($line)
}
$ms = New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($b64.ToString()))
$gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Decompress)
$out = New-Object System.IO.MemoryStream
$gz.CopyTo($out)
$bytes = $out.ToArray()
if ($bytes.Length -ne $length) { throw (Get-CssText "バイト数が違います（期待 $length、実際 $($bytes.Length)）" "The byte count does not match (expected $length, actual $($bytes.Length))") }
$actual = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
if ($actual -ne $hash) { throw (Get-CssText 'SHA-256 が違います' 'The SHA-256 hash does not match') }
$full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
[System.IO.File]::WriteAllBytes($full, $bytes)
Write-Host (Get-CssText "書き出しました: $full（$length バイト）" "Wrote: $full ($length bytes)")
