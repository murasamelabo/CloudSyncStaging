# 差分の HTML レポート（単一ファイル。差分のデータを JSON で埋め込み、表示の CSS と JS も中に入れる）
#
# テンプレートは Web/report.html。Web/primer.css（Primer のデザイントークン）、Web/common.css、Web/octicons.js（アイコン）、
# Web/common.js（Web UI と共通の表示部品）を埋め込む。
# 外部のファイルやネットワークには何も取りに行かないので、そのまま共有できる。

$script:CssWebRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../Web'))

function Get-CssWebAsset {
    param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]+$')][string]$Name)
    [System.IO.File]::ReadAllText((Join-Path $script:CssWebRoot $Name))
}

function ConvertTo-CssReportHtml {
    <#
    .SYNOPSIS
        差分（Invoke-CssDiff の結果、またはその JSON を読んだもの）から、単一ファイルの HTML を作る。
    .NOTES
        JSON は < > & ' " を \uXXXX にして埋め込む（script 要素を閉じられないようにする）。
        表示の言語は差分を作ったときの言語（Language）。なければ今の言語。
    #>
    param([Parameter(Mandatory)]$Diff)
    $lang = Resolve-CssLanguage "$($Diff.Language)"
    if (-not $lang) { $lang = Resolve-CssLanguage "$script:CssLanguage" }
    if (-not $lang) { $lang = 'ja' }
    $data = $Diff | Select-Object * -ExcludeProperty JsonPath, CsvPath, HtmlPath
    $json = $data | ConvertTo-Json -Depth 20 -Compress -EscapeHandling EscapeHtml
    $stamp = ''
    try { $stamp = ([datetimeoffset]::Parse("$($Diff.GeneratedAt)")).LocalDateTime.ToString($(if ($lang -eq 'en') { 'yyyy-MM-dd HH:mm' } else { 'yyyy/MM/dd HH:mm' })) } catch { }
    $name = if ($lang -eq 'en') { 'Cloud Sync diff report' } else { 'Cloud Sync 差分レポート' }
    $title = (@($name, $Diff.Configuration, $stamp) | Where-Object { $_ }) -join ' - '
    (Get-CssWebAsset 'report.html').
    Replace('__CSS_LANG__', $lang).
    Replace('/*__CSS_PRIMER_CSS__*/', (Get-CssWebAsset 'primer.css')).
    Replace('/*__CSS_COMMON_CSS__*/', (Get-CssWebAsset 'common.css')).
    Replace('/*__CSS_OCTICONS_JS__*/', (Get-CssWebAsset 'octicons.js')).
    Replace('/*__CSS_COMMON_JS__*/', (Get-CssWebAsset 'common.js')).
    Replace('__CSS_TITLE__', [System.Net.WebUtility]::HtmlEncode($title)).
    Replace('__CSS_DIFF_DATA__', $json)
}

function Write-CssReportFile {
    param([Parameter(Mandatory)]$Diff, [Parameter(Mandatory)][string]$Path)
    [System.IO.File]::WriteAllText($Path, (ConvertTo-CssReportHtml -Diff $Diff), [System.Text.UTF8Encoding]::new($false))
}
