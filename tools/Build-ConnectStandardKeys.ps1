<#
.SYNOPSIS
    Synchronization Rules Editor で書き出した Connect Sync の標準の規則から、src/CloudSyncStaging/Private/ConnectStandard.ps1 を作る。
    Builds src/CloudSyncStaging/Private/ConnectStandard.ps1 from Connect Sync standard rules exported with the Synchronization Rules Editor.
.DESCRIPTION
    書き出したスクリプトは実行せずに読む（ConvertFrom-CssConnectSyncRule と同じ読み方）。鍵だけを書き、規則の中身は書かない。
    The exported script is read without running it (the same way as ConvertFrom-CssConnectSyncRule). Only the keys are written, not the rule contents.
.EXAMPLE
    pwsh -File tools/Build-ConnectStandardKeys.ps1 -Path .\standard-rules.ps1 -Version 2.6.92.0
#>
#Requires -Version 7.5
param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Version,
    [string]$OutputPath = (Join-Path $PSScriptRoot '../src/CloudSyncStaging/Private/ConnectStandard.ps1')
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../src/CloudSyncStaging/CloudSyncStaging.psd1') -Force
$m = Get-Module CloudSyncStaging
$keys = & $m {
    param($p)
    $r = Read-CssConnectRuleFile -Path $p
    $set = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($rule in $r.Rules | Where-Object { $_.ImmutableTag }) {
        $in = $rule.Direction -eq 'Inbound' -and "$($rule.SourceObjectType)" -in 'user', 'inetOrgPerson', 'group' -and $rule.Name -like 'In from AD*'
        $out = $rule.Direction -eq 'Outbound' -and "$($rule.TargetObjectType)" -in 'user', 'group' -and $rule.Name -like 'Out to AAD*'
        if (-not ($in -or $out)) { continue }
        foreach ($f in $rule.Flows) { $null = $set.Add((Get-CssCxStandardKey $rule $f)) }
        if ($rule.JoinGroups.Count) { $null = $set.Add((Get-CssCxStandardKey $rule -Join)) }
    }
    @($set)
} $Path
$sb = [System.Text.StringBuilder]::new()
$null = $sb.Append("# Connect Sync の標準の同期規則の、属性の流れと紐付けの条件の鍵（Get-CssCxStandardKey）。規則の中身は入れず、鍵だけを持つ`n")
$null = $sb.Append("# Standard Connect Sync rule keys (Get-CssCxStandardKey) for attribute flows and join conditions. Only the keys, not the rule contents`n")
$null = $sb.Append("# 元: Entra Connect Sync $Version の標準の規則のうち、AD から受け取る user、inetOrgPerson、group の規則と、Entra に送る user、group の規則`n")
$null = $sb.Append("# （tools/Build-ConnectStandardKeys.ps1 で作る。手で直さない）`n")
$null = $sb.Append("`$script:CssConnectStandardKeys = @(`n")
for ($i = 0; $i -lt $keys.Count; $i += 4) {
    $null = $sb.Append('    ' + ((@($keys[$i..([math]::Min($i + 3, $keys.Count - 1))]) | ForEach-Object { "'$_'" }) -join ', ') + "`n")
}
$null = $sb.Append(")`n")
[System.IO.File]::WriteAllText([System.IO.Path]::GetFullPath($OutputPath), $sb.ToString(), [System.Text.UTF8Encoding]::new($false))
"鍵 $($keys.Count) 個を書き出しました: $OutputPath"
