# 表示の言語（日本語と英語）
#
# 文言は、呼び出す所に日本語と英語を並べて書き、Get-CssText で今の言語のほうを選ぶ。
#   Write-Host (Get-CssText "サインインしました: $name" "Signed in: $name")
# 言語は、環境変数 CSS_LANGUAGE（ja か en）、なければ OS の表示言語（日本語なら ja、それ以外は en）で決まる。
# Set-CssLanguage で変えられる。Web UI は、画面で選んだ言語を要求ごとに送り、その要求の間だけ切り替える。
# このファイルは Windows PowerShell 5.1 でも読み込める（tools/Export-CssAdSnapshot.ps1 が AdReader.ps1 と一緒に使う）。

function Resolve-CssLanguage {
    <# 言語の指定（ja、en、ja-JP、en-US など）を ja か en にする。分からなければ $null #>
    param([string]$Value)
    if (-not $Value) { return $null }
    $v = $Value.Trim().ToLowerInvariant()
    if ($v -eq 'ja' -or $v.StartsWith('ja-')) { return 'ja' }
    if ($v -eq 'en' -or $v.StartsWith('en-')) { return 'en' }
    $null
}

function Get-CssDefaultLanguage {
    $fromEnv = Resolve-CssLanguage $env:CSS_LANGUAGE
    if ($fromEnv) { return $fromEnv }
    if ([System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName -eq 'ja') { 'ja' } else { 'en' }
}

function Get-CssText {
    <# 今の言語の文言を返す。英語を省くと日本語を返す #>
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Ja, [Parameter(Position = 1)][AllowEmptyString()][string]$En)
    if ($script:CssLanguage -eq 'en' -and $PSBoundParameters.ContainsKey('En')) { $En } else { $Ja }
}

if (-not $script:CssLanguage) { $script:CssLanguage = Get-CssDefaultLanguage }
