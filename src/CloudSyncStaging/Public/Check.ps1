function Test-CssSyncScope {
    <#
    .SYNOPSIS
        同期ジョブのスコープを、Cloud Sync の上限と既知の制限に照らして点検する（読み取りだけ）。
        Checks the sync job's scope against Cloud Sync's limits and known limitations (read only).
    .DESCRIPTION
        次を調べる。どれも AD と Graph を読むだけで、何も書き込まない。
        - スコープの OU とグループの数（スコープの構成は 4 MB まで。標準の環境では OU とグループが約 50 個）。ほかのスコープの OU の下にある OU
        - スコープの OU とグループが AD にあるか（名前を変えた、移した、消した）。名前を変えても、同期ジョブは気づかず、隔離にもならずに正常のまま
        - スコープのグループのメンバーの数（グループのスコープの差分同期は 5 万メンバーまで）と、入れ子のグループ（入れ子のメンバーはスコープに入らない）
        - オブジェクトの数（Cloud Sync はドメインあたり 15 万オブジェクトまで）
        - スコープ内の inetOrgPerson（パスワード ハッシュ同期の対象外）
        AD のスナップショットを使うと、読んだユーザーだけから調べる。OU とグループが AD にあるかは、そこに読んだユーザーがいるかで判断し、
        グループのメンバーは、読んだユーザーのうちの直接のメンバーだけを数える。グループの入れ子は調べられない。
        スナップショットを使わないと LDAP で読み、OU とグループが AD にあるかを確かめ、グループの直接のメンバー（ユーザー以外も含む）と入れ子を数える。
        Checks the following. All of it only reads AD and Graph and writes nothing.
        - The number of scope OUs and groups (the scope configuration is limited to 4 MB, about 50 OUs or groups in a standard environment), and OUs under another scope OU
        - Whether the scope OUs and groups exist in AD (renamed, moved, or deleted). If one is renamed, the sync job doesn't recognize the change, doesn't go into quarantine, and stays healthy
        - The number of members in scope groups (delta sync with group scoping supports up to 50,000 members) and nested groups (nested members are not in scope)
        - The number of objects (Cloud Sync supports up to 150,000 objects per domain)
        - inetOrgPerson objects in scope (not covered by password hash sync)
        With an AD snapshot, only the users that were read are used. Whether an OU or group exists in AD is judged by whether any of the users that were read are in it,
        and group members are counted only as the direct members among the users that were read. Nested groups can't be checked.
        Without a snapshot, AD is read over LDAP: the tool checks whether the OUs and groups exist in AD, and counts the direct members of groups (including non-users) and nested groups.
    .PARAMETER SchemaPath
        点検するスキーマ（JSON。schema-proposed.json など）。省略すると、同期ジョブの今のスキーマ（Connect-CssGraph が要る）。
        The schema (JSON) to check, such as schema-proposed.json. If omitted, the sync job's current schema (needs Connect-CssGraph).
    .PARAMETER AdSnapshotPath
        AD のスナップショット（Export-CssAdSnapshot）。省略すると LDAP で読む。
        The AD snapshot (Export-CssAdSnapshot). If omitted, AD is read over LDAP.
    .PARAMETER CountDomain
        ドメインのユーザー、グループ、連絡先を数える（LDAP のときだけ。ドメイン全体を数えるので、時間がかかる）。
        Counts the users, groups, and contacts in the domain (LDAP only; this counts the whole domain, so it takes time).
    .PARAMETER Raw
        画面に出さず、結果のオブジェクトを返す。
        Returns the result object instead of showing it.
    .EXAMPLE
        Test-CssSyncScope
    .EXAMPLE
        Test-CssSyncScope -SchemaPath .\staging\schema-proposed.json -AdSnapshotPath .\ad.json
    .EXAMPLE
        Test-CssSyncScope -Server dc01.contoso.local -CountDomain
    #>
    [CmdletBinding()]
    param(
        [string]$SchemaPath, [string]$AdSnapshotPath,
        [string]$Server, [System.Management.Automation.PSCredential]$Credential,
        [switch]$CountDomain, [switch]$Raw
    )
    $model = if ($SchemaPath) { Read-CssSchemaModel -Path $SchemaPath -Label 'check' }
    else {
        if (-not $script:CssConnection) { throw (Get-CssText '同期ジョブのスキーマを読むには、Connect-CssGraph でサインインしてください。ファイルのスキーマを点検するときは -SchemaPath を指定してください' 'To read the sync job''s schema, sign in with Connect-CssGraph. To check a schema file, specify -SchemaPath') }
        ConvertTo-CssSchemaModel -Json (Get-CssJobSchemaJson) -Label 'live'
    }
    $snapshot = if ($AdSnapshotPath) { Read-CssAdSnapshot -Path $AdSnapshotPath } else { $null }
    $r = Invoke-CssScopeCheck -Model $model -Snapshot $snapshot -Server $Server -Credential $Credential -CountDomain:$CountDomain
    $r | Add-Member -NotePropertyName Schema -NotePropertyValue $(if ($SchemaPath) { $model.Path } else { Get-CssText '同期ジョブの今のスキーマ' 'the sync job''s current schema' })
    $r | Add-Member -NotePropertyName AdSource -NotePropertyValue $(if ($snapshot) { "snapshot: $AdSnapshotPath" } else { 'ldap' })
    if ($Raw) { return $r }
    foreach ($w in $r.Warnings) { Write-Warning $w }
    Write-Host (Get-CssText "スキーマ: $($r.Schema)。AD のユーザー: $($r.Users) 人（$($r.AdSource)）" "Schema: $($r.Schema). AD users: $($r.Users) ($($r.AdSource))")
    Write-CssCheck $r.Checks
    $bad = @($r.Checks | Where-Object { $_.Level -in 'Error', 'Warning' }).Count
    Write-Host (Get-CssText "点検 $($r.Checks.Count) 項目のうち、エラーと警告は $bad 項目です" "$bad of $($r.Checks.Count) checks are errors or warnings")
}
