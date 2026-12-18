#Requires -Version 7.0
<#
.SYNOPSIS
    Web UI と HTML レポートで使う Primer のデザイントークン（Web/primer.css）と Octicons（Web/octicons.js）を作る。
.DESCRIPTION
    GitHub の Primer（https://primer.style/）の npm パッケージ @primer/primitives と @primer/octicons を展開したフォルダーから、
    このツールで使うトークンとアイコンだけを取り出す（パッケージをそのまま入れると大きく、レポートに埋め込めないため）。

    - トークンは var() をたどって値にする。色はライト（既定）とダークの 2 組を書く。ダークは、OS の設定がダークのとき
      （html に data-color-mode="light" があるときを除く）と、html に data-color-mode="dark" があるときに使う。印刷はいつもライト
    - アイコンは 16px の SVG の中身（path）を、名前から引ける表にする。いくつかは CSS の mask に使う data URI にもする
    - どちらのパッケージも MIT ライセンス。作るファイルの先頭に、パッケージの版とライセンスの全文を入れる

    使うトークンやアイコンを変えたら、下の $StaticTokens、$ColorTokens、$Icons、$MaskIcons を直して作り直す。
    作ったファイルは手で直さない。
.EXAMPLE
    # 作業用の空のフォルダーで（npm pack はパッケージを取ってくるだけで、スクリプトは動かさない）
    npm pack @primer/primitives@11.10.1 @primer/octicons@19.44.0
    mkdir prim, oct
    tar -xzf primer-primitives-11.10.1.tgz -C prim
    tar -xzf primer-octicons-19.44.0.tgz -C oct
    pwsh -File <リポジトリ>/tools/Build-PrimerAssets.ps1 -PrimitivesPath ./prim/package -OcticonsPath ./oct/package
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PrimitivesPath,
    [Parameter(Mandatory)][string]$OcticonsPath,
    [string]$OutputPath = (Join-Path $PSScriptRoot '../src/CloudSyncStaging/Web')
)
$ErrorActionPreference = 'Stop'

# テーマによらないトークン（大きさ、角の丸み、文字）
$StaticTokens = @(
    'base-size-2', 'base-size-4', 'base-size-6', 'base-size-8', 'base-size-12', 'base-size-16', 'base-size-20', 'base-size-24', 'base-size-28', 'base-size-32', 'base-size-40', 'base-size-48',
    'borderRadius-small', 'borderRadius-medium', 'borderRadius-large', 'borderRadius-full',
    'borderWidth-thin', 'borderWidth-thick', 'focus-outline-width', 'focus-outline-offset',
    'control-xsmall-size', 'control-small-size', 'control-medium-size', 'control-large-size',
    'control-small-gap', 'control-medium-gap',
    'control-small-paddingInline-condensed', 'control-small-paddingInline-normal',
    'control-medium-paddingInline-condensed', 'control-medium-paddingInline-normal', 'control-medium-paddingBlock',
    'overlay-borderRadius', 'overlay-padding-normal', 'overlay-padding-condensed',
    'stack-gap-condensed', 'stack-gap-normal', 'stack-gap-spacious', 'stack-padding-condensed', 'stack-padding-normal',
    'base-text-weight-normal', 'base-text-weight-medium', 'base-text-weight-semibold',
    'text-body-size-small', 'text-body-size-medium', 'text-body-size-large', 'text-caption-size', 'text-codeBlock-size',
    'text-title-size-small', 'text-title-size-medium', 'text-title-size-large',
    'base-duration-100', 'base-duration-200', 'base-easing-easeOut'
)

# テーマで変わるトークン（色と影）
$ColorTokens = @(
    'bgColor-default', 'bgColor-muted', 'bgColor-inset', 'bgColor-emphasis', 'bgColor-disabled', 'bgColor-transparent',
    'bgColor-neutral-muted', 'bgColor-neutral-emphasis',
    'bgColor-accent-muted', 'bgColor-accent-emphasis', 'bgColor-success-muted', 'bgColor-success-emphasis',
    'bgColor-attention-muted', 'bgColor-attention-emphasis', 'bgColor-danger-muted', 'bgColor-danger-emphasis',
    'bgColor-done-muted', 'bgColor-done-emphasis', 'bgColor-severe-muted', 'bgColor-severe-emphasis',
    'fgColor-default', 'fgColor-muted', 'fgColor-onEmphasis', 'fgColor-disabled', 'fgColor-link', 'fgColor-neutral',
    'fgColor-accent', 'fgColor-success', 'fgColor-attention', 'fgColor-danger', 'fgColor-done', 'fgColor-severe',
    'borderColor-default', 'borderColor-muted', 'borderColor-emphasis', 'borderColor-translucent', 'borderColor-disabled',
    'borderColor-neutral-emphasis',
    'borderColor-accent-muted', 'borderColor-accent-emphasis', 'borderColor-success-muted', 'borderColor-success-emphasis',
    'borderColor-attention-muted', 'borderColor-attention-emphasis', 'borderColor-danger-muted', 'borderColor-danger-emphasis',
    'borderColor-done-muted', 'borderColor-done-emphasis', 'borderColor-severe-muted', 'borderColor-severe-emphasis',
    'button-default-bgColor-rest', 'button-default-bgColor-hover', 'button-default-bgColor-active', 'button-default-bgColor-selected',
    'button-default-borderColor-rest', 'button-default-borderColor-hover', 'button-default-borderColor-active', 'button-default-borderColor-disabled',
    'button-default-fgColor-rest', 'button-default-shadow-resting',
    'button-primary-bgColor-rest', 'button-primary-bgColor-hover', 'button-primary-bgColor-active', 'button-primary-bgColor-disabled',
    'button-primary-borderColor-rest', 'button-primary-borderColor-hover', 'button-primary-borderColor-active', 'button-primary-borderColor-disabled',
    'button-primary-fgColor-rest', 'button-primary-fgColor-disabled', 'button-primary-iconColor-rest',
    'button-danger-bgColor-rest', 'button-danger-bgColor-hover', 'button-danger-bgColor-active',
    'button-danger-fgColor-rest', 'button-danger-fgColor-hover', 'button-danger-fgColor-active', 'button-danger-fgColor-disabled',
    'button-danger-iconColor-rest', 'button-danger-iconColor-hover',
    'button-invisible-bgColor-rest', 'button-invisible-bgColor-hover', 'button-invisible-bgColor-active',
    'button-invisible-fgColor-rest', 'button-invisible-fgColor-hover', 'button-invisible-iconColor-rest', 'button-invisible-iconColor-hover',
    'control-bgColor-rest', 'control-bgColor-hover', 'control-bgColor-active', 'control-bgColor-disabled', 'control-bgColor-selected',
    'control-borderColor-rest', 'control-borderColor-emphasis', 'control-borderColor-disabled', 'control-borderColor-danger',
    'control-fgColor-rest', 'control-fgColor-placeholder', 'control-fgColor-disabled', 'control-iconColor-rest',
    'control-checked-bgColor-rest',
    'control-transparent-bgColor-hover', 'control-transparent-bgColor-active', 'control-transparent-bgColor-selected',
    'counter-bgColor-muted', 'counter-bgColor-emphasis', 'counter-borderColor',
    'focus-outlineColor', 'selection-bgColor',
    'header-bgColor', 'header-fgColor-default', 'header-fgColor-logo', 'header-borderColor-divider',
    'underlineNav-borderColor-active', 'underlineNav-borderColor-hover', 'underlineNav-iconColor-rest',
    'diffBlob-additionLine-bgColor', 'diffBlob-additionWord-bgColor', 'diffBlob-deletionLine-bgColor', 'diffBlob-deletionWord-bgColor',
    'overlay-bgColor', 'overlay-borderColor', 'overlay-backdrop-bgColor',
    'shadow-resting-xsmall', 'shadow-resting-small', 'shadow-resting-medium',
    'shadow-floating-small', 'shadow-floating-medium', 'shadow-floating-large', 'shadow-inset',
    'progressBar-track-bgColor', 'progressBar-bgColor-accent', 'progressBar-bgColor-success',
    'tooltip-bgColor', 'tooltip-fgColor'
)

# 画面で使うアイコン（16px）
$Icons = @(
    'git-compare', 'sign-out', 'sandbox', 'upload', 'undo', 'pause', 'play', 'sync', 'code', 'person', 'people', 'tools',
    'sun', 'moon', 'device-desktop', 'link-external', 'download', 'file', 'file-code', 'alert', 'info', 'x-circle', 'check-circle',
    'check', 'x', 'diff-added', 'diff-removed', 'diff-modified', 'dot-fill', 'circle-slash', 'question', 'cloud', 'search',
    'arrow-right', 'clock', 'stop', 'history', 'graph', 'filter', 'shield-check', 'database'
)
# CSS の mask（::before など）に使うアイコン。--octicon-<名前> の data URI にする
$MaskIcons = @('alert', 'info', 'x-circle', 'check-circle', 'search')

function Read-CssTokenFile {
    <# CSS のファイルから --名前: 値; を読む。同じ名前は最初のもの（テーマのファイルでは最初のブロック）を使う #>
    param([string[]]$Path)
    $map = [ordered]@{}
    foreach ($p in $Path) {
        $text = [System.IO.File]::ReadAllText($p) -replace '(?s)/\*.*?\*/', ''
        foreach ($m in [regex]::Matches($text, '--([A-Za-z0-9_-]+)\s*:\s*([^;{}]+);')) {
            $name = $m.Groups[1].Value
            if (-not $map.Contains($name)) { $map[$name] = $m.Groups[2].Value.Trim() }
        }
    }
    $map
}

function Resolve-TokenValue {
    <# var(--x) を値に置き換える（入れ子もたどる） #>
    param([string]$Name, [System.Collections.IDictionary[]]$Maps)
    $value = $null
    foreach ($mp in $Maps) { if ($mp.Contains($Name)) { $value = $mp[$Name]; break } }
    if ($null -eq $value) { throw "トークン --$Name が見つかりません" }
    for ($i = 0; $i -lt 20 -and $value -match 'var\(--'; $i++) {
        $value = [regex]::Replace($value, 'var\(--([A-Za-z0-9_-]+)\s*(?:,[^()]*)?\)', {
                param($m)
                Resolve-TokenValue -Name $m.Groups[1].Value -Maps $Maps
            })
    }
    if ($value -match 'var\(--') { throw "--$Name の値を解決できません: $value" }
    $value
}

function Get-PackageInfo {
    param([string]$Path)
    $pkg = Get-Content -LiteralPath (Join-Path $Path 'package.json') -Raw | ConvertFrom-Json
    $license = (Get-Content -LiteralPath (Join-Path $Path 'LICENSE') -Raw).Trim()
    [pscustomobject]@{ Name = $pkg.name; Version = $pkg.version; License = $license }
}

$prim = Get-PackageInfo $PrimitivesPath
$oct = Get-PackageInfo $OcticonsPath
$css = Join-Path $PrimitivesPath 'dist/css'
$staticFiles = Get-ChildItem -LiteralPath (Join-Path $css 'base'), (Join-Path $css 'functional') -Recurse -Filter *.css |
    Where-Object { $_.FullName -notmatch '[\\/]themes[\\/]' } | ForEach-Object FullName
$static = Read-CssTokenFile $staticFiles
$light = Read-CssTokenFile (Join-Path $css 'functional/themes/light.css')
$dark = Read-CssTokenFile (Join-Path $css 'functional/themes/dark.css')

function Get-SvgInner {
    param([string]$Name)
    $p = Join-Path $OcticonsPath "build/svg/$Name-16.svg"
    if (-not (Test-Path -LiteralPath $p)) { throw "アイコン $Name（16px）がありません" }
    $svg = [System.IO.File]::ReadAllText($p)
    if ($svg -notmatch '(?s)<svg[^>]*>(.*)</svg>') { throw "$p を読めません" }
    $Matches[1].Trim()
}

function Format-Block {
    param([string[]]$Names, [System.Collections.IDictionary[]]$Maps, [string]$Indent)
    ($Names | ForEach-Object { "$Indent--$_`: $(Resolve-TokenValue -Name $_ -Maps $Maps);" }) -join "`n"
}

$comment = {
    param($info, [string]$what)
    $lic = ($info.License -split "`r?`n" | ForEach-Object { "   $_".TrimEnd() }) -join "`n"
    @"
/* $what
   tools/Build-PrimerAssets.ps1 が $($info.Name) $($info.Version) から作った。手で直さない
   https://primer.style/

$lic
*/
"@
}

# primer.css
$masks = foreach ($n in $MaskIcons) {
    $inner = (Get-SvgInner $n) -replace '"', "'"
    $uri = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'>$inner</svg>" -replace '#', '%23' -replace '<', '%3C' -replace '>', '%3E'
    "  --octicon-$n`: url(`"data:image/svg+xml,$uri`");"
}
$primerCss = @"
$(& $comment $prim 'Primer のデザイントークン（このツールで使うものだけ）')
$(& $comment $oct '--octicon-* は Octicons のアイコンの data URI（CSS の mask で使う）')
:root {
$(Format-Block $StaticTokens @($static) '  ')
$($masks -join "`n")
$(Format-Block $ColorTokens @($light, $static) '  ')
  color-scheme: light;
}
@media screen and (prefers-color-scheme: dark) {
  :root:not([data-color-mode="light"]) {
$(Format-Block $ColorTokens @($dark, $static) '    ')
    color-scheme: dark;
  }
}
@media screen {
  :root[data-color-mode="dark"] {
$(Format-Block $ColorTokens @($dark, $static) '    ')
    color-scheme: dark;
  }
}
"@
# octicons.js
$table = [ordered]@{}
foreach ($n in $Icons) { $table[$n] = Get-SvgInner $n }
$octJs = @"
$(& $comment $oct 'Octicons（このツールで使う 16px のアイコンだけ）。CssView.icon(名前) で SVG にする')
'use strict';
const CssOcticons = Object.freeze($($table | ConvertTo-Json -Compress));
"@

$utf8 = [System.Text.UTF8Encoding]::new($false)
$out = [System.IO.Path]::GetFullPath($OutputPath)
[System.IO.File]::WriteAllText((Join-Path $out 'primer.css'), ($primerCss -replace "`r`n", "`n") + "`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $out 'octicons.js'), ($octJs -replace "`r`n", "`n") + "`n", $utf8)
"primer.css: トークン $($StaticTokens.Count + $ColorTokens.Count) 個（色 $($ColorTokens.Count) 個はライトとダーク）、mask 用のアイコン $($MaskIcons.Count) 個"
"octicons.js: アイコン $($Icons.Count) 個"
