#Requires -Version 7.5
# CloudSyncStaging: Entra Cloud Sync の疑似ステージングモード（CLI のコア）
#
# 守ること（CLAUDE.md の「守ること」と同じ）
# - AD は読み取りだけ
# - Graph の呼び出しは Private/Graph.ps1 の許可リストにあるものだけ。書き込みは同期ジョブの pause・start・
#   restart（resetScope は空）とスキーマの PUT だけ。スキーマの PUT の前には必ず現行のスキーマを退避する
# - 書き込みの関数は -WhatIf と -Confirm に対応する（ConfirmImpact は High）
# - トークンは表示もファイル出力もしない

$ErrorActionPreference = 'Stop'

foreach ($folder in 'Private', 'Public') {
    foreach ($file in Get-ChildItem -Path (Join-Path $PSScriptRoot $folder) -Filter '*.ps1' | Sort-Object Name) {
        . $file.FullName
    }
}
