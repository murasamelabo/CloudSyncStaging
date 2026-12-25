@{
    RootModule           = 'CloudSyncStaging.psm1'
    ModuleVersion        = '0.1.0'
    GUID                 = '5f3c2a8e-7d41-4c6b-9a0e-2b8f1d6e4c37'
    Author               = 'murasamelabo'
    Description          = 'Entra Cloud Sync の疑似ステージングモード。同期ルールの変更が、どのユーザーのどの属性をどう変えるかを、反映の前に確かめる。'
    PowerShellVersion    = '7.5'
    CompatiblePSEditions = @('Core')
    FunctionsToExport    = @(
        'Connect-CssGraph', 'Disconnect-CssGraph', 'Get-CssSyncJobStatus',
        'Save-CssJobSchema', 'Get-CssUserMapping', 'Set-CssUserMapping', 'Compare-CssSchema', 'Import-CssProposedSchema',
        'Get-CssAdUser', 'Get-CssAdGroup', 'Export-CssAdSnapshot', 'Get-CssRequiredAdAttribute',
        'Test-CssUser', 'Test-CssGroup', 'Invoke-CssDiff', 'Export-CssDiffReport', 'Test-CssSyncScope', 'ConvertFrom-CssConnectSyncRule',
        'Start-CssStaging', 'Publish-CssStaging', 'Undo-CssStaging', 'Get-CssStagingState',
        'Suspend-CssSyncJob', 'Resume-CssSyncJob',
        'Start-CssWebUI', 'Set-CssLanguage', 'Get-CssLanguage'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{ PSData = @{ Tags = @('Entra', 'CloudSync', 'Staging') } }
}
