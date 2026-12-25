<#
.SYNOPSIS
    CloudSyncStaging のオフラインのテスト。Graph と AD には接続しない（合成データと、Graph・parseExpression の代わりを使う）。
.EXAMPLE
    pwsh -File tests/Run-Tests.ps1
.EXAMPLE
    pwsh -File tests/Run-Tests.ps1 -Group スコープ
#>
#Requires -Version 7.5
param([string]$Group)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
# 文言は日本語で確かめる（英語は「表示の言語」のテストで確かめる）
$env:CSS_LANGUAGE = 'ja'
Import-Module (Join-Path $root 'src/CloudSyncStaging/CloudSyncStaging.psd1') -Force
. (Join-Path $PSScriptRoot 'Fixtures.ps1')
$script:Mod = Get-Module CloudSyncStaging
$script:Passed = 0
$script:Failed = [System.Collections.Generic.List[string]]::new()
$script:CurrentGroup = ''
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('css-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp

function Start-TGroup([string]$Name) { $script:CurrentGroup = $Name; if (-not $Group -or $Name -like "*$Group*") { Write-Host "`n# $Name" } }
function Test-It([string]$Name, [scriptblock]$Body) {
    if ($Group -and $script:CurrentGroup -notlike "*$Group*") { return }
    try { & $Body; $script:Passed++; Write-Host "  OK  $Name" -ForegroundColor Green }
    catch { $script:Failed.Add("$($script:CurrentGroup) / $Name"); Write-Host "  NG  $Name`n      $($_.Exception.Message)`n      $($_.InvocationInfo.PositionMessage -replace "`n", "`n      ")" -ForegroundColor Red }
}
function global:Assert-Equal($Expected, $Actual, [string]$What = '') {
    $e = @($Expected) -join '|'; $a = @($Actual) -join '|'
    if ($e -cne $a) { throw "$What 期待: '$e' 実際: '$a'" }
}
function global:Assert-True($Condition, [string]$What = '') { if (-not $Condition) { throw "成り立たない: $What" } }
function global:Assert-Throws([scriptblock]$Body, [string]$Like = '*') {
    try { & $Body } catch { if ($_.Exception.Message -like $Like) { return }; throw "例外のメッセージが違う: $($_.Exception.Message)" }
    throw '例外が出なかった'
}
function InModule([scriptblock]$Script, [object[]]$ArgumentList = @()) { & $script:Mod $Script @ArgumentList }

$sp = '11111111-2222-3333-4444-555555555555'
$jobPath = "/v1.0/servicePrincipals/$sp/synchronization/jobs/AD2AADProvisioning.abc.def"

#region Graph の許可リスト
Start-TGroup 'Graph の許可リスト'
Test-It '読み取り（構成の検索、ジョブ、スキーマ、ユーザーの検索）は通る' {
    InModule {
        param($jobPath)
        $null = Test-CssGraphAllowed GET "/v1.0/servicePrincipals?`$filter=applicationTemplateId eq '1a4721b3-e57f-4451-ae87-ef078703ec94'"
        $null = Test-CssGraphAllowed GET $jobPath
        $null = Test-CssGraphAllowed GET "$jobPath/schema"
        $null = Test-CssGraphAllowed GET "/v1.0/users?`$filter=onPremisesImmutableId%20eq%20'abc%2Fdef'&`$select=id"
        $null = Test-CssGraphAllowed POST '/v1.0/servicePrincipals/11111111-2222-3333-4444-555555555555/synchronization/templates/AD2AADProvisioning/schema/parseExpression'
    } $jobPath
}
Test-It '同期の制御（pause、start、restart の resetScope が空、スキーマの PUT）は通る' {
    InModule {
        param($jobPath)
        Assert-True (Test-CssGraphAllowed POST "$jobPath/pause").Write
        Assert-True (Test-CssGraphAllowed POST "$jobPath/start").Write
        Assert-True (Test-CssGraphAllowed POST "$jobPath/restart" '{"criteria":{}}').Write
        Assert-True (Test-CssGraphAllowed PUT "$jobPath/schema" '{"synchronizationRules":[]}').Write
    } $jobPath
}
Test-It 'restart の resetScope が空でなければ拒否' {
    Assert-Throws { InModule { param($j) Test-CssGraphAllowed POST "$j/restart" '{"criteria":{"resetScope":"Full"}}' } $jobPath } '*resetScope*'
    Assert-Throws { InModule { param($j) Test-CssGraphAllowed POST "$j/restart" '{"criteria":{"resetScope":"ForceDeletes"}}' } $jobPath } '*resetScope*'
}
Test-It '許可していない呼び出し（オンデマンド、ジョブの作成、ユーザーの変更、大文字違い、パスの細工）は拒否' {
    foreach ($c in @(
            @('POST', "$jobPath/provisionOnDemand"), @('POST', "/v1.0/servicePrincipals/$sp/synchronization/jobs"),
            @('PUT', '/v1.0/users?x=1'), @('GET', '/v1.0/users/abc'), @('POST', "$jobPath/Pause"), @('DELETE', $jobPath),
            @('GET', "$jobPath/../secrets"), @('GET', "/v1.0/servicePrincipals/$sp/synchronization/jobs/a%2e%2e/schema"),
            @('POST', "$jobPath/schema/parseExpression"), @('PUT', "$jobPath/bulkUpload"))) {
        Assert-Throws { InModule { param($m, $p) Test-CssGraphAllowed $m $p '{"synchronizationRules":[]}' } $c[0], $c[1] } '*許可リスト*'
    }
}
Test-It 'スキーマの PUT の本文に synchronizationRules がなければ拒否' {
    Assert-Throws { InModule { param($j) Test-CssGraphAllowed PUT "$j/schema" '{"x":1}' } $jobPath } '*synchronizationRules*'
}
#endregion

#region スコープ
Start-TGroup 'スコープ'
function New-TObj([hashtable]$Attrs, [string]$Dn = 'CN=a,OU=Pilot,DC=contoso,DC=example', [string]$Type = 'user') {
    [pscustomobject]@{ DistinguishedName = $Dn; ObjectType = $Type; Attributes = $Attrs }
}
function Test-TClause([hashtable]$Attrs, [string]$Attr, [string]$Op, [string[]]$Values = @()) {
    InModule { param($o, $c) Test-CssScopeClause $o $c } (New-TObj $Attrs), ([pscustomobject](New-TClause $Attr $Op $Values) | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
}
Test-It '値がないとき、否定の演算子は true、それ以外は false' {
    Assert-Equal $true (Test-TClause @{} 'isCriticalSystemObject' 'IS FALSE') 'IS FALSE'
    Assert-Equal $true (Test-TClause @{} 'adminDescription' 'NOT REGEX MATCH' '^User_') 'NOT REGEX MATCH'
    Assert-Equal $true (Test-TClause @{} 'msExchRecipientTypeDetails' '!&' '566259712') '!&'
    Assert-Equal $true (Test-TClause @{} 'x' 'NOT EQUALS' 'a') 'NOT EQUALS'
    Assert-Equal $true (Test-TClause @{} 'x' 'IS NULL') 'IS NULL'
    Assert-Equal $false (Test-TClause @{} 'x' 'IS NOT NULL') 'IS NOT NULL'
    Assert-Equal $false (Test-TClause @{} 'x' 'REGEX MATCH' '.*') 'REGEX MATCH'
    Assert-Equal $false (Test-TClause @{} 'x' 'EQUALS' 'a') 'EQUALS'
    Assert-Equal $false (Test-TClause @{} 'x' 'IS TRUE') 'IS TRUE'
}
Test-It '値があるときの演算子' {
    Assert-Equal $false (Test-TClause @{ isCriticalSystemObject = 'True' } 'isCriticalSystemObject' 'IS FALSE') 'IS FALSE'
    Assert-Equal $true (Test-TClause @{ isCriticalSystemObject = 'FALSE' } 'isCriticalSystemObject' 'IS FALSE') 'IS FALSE (FALSE)'
    Assert-Equal $false (Test-TClause @{ adminDescription = 'User_x' } 'adminDescription' 'NOT REGEX MATCH' '^User_') 'NOT REGEX MATCH'
}
Test-It 'ビット演算と大文字小文字' {
    Assert-Equal $true (Test-TClause @{ v = '1' } 'v' '!&' '566259712') '!& 重ならない'
    Assert-Equal $false (Test-TClause @{ v = '4096' } 'v' '!&' '566259712') '!& 重なる（566259712 = 0x21C07000）'
    Assert-Equal $true (Test-TClause @{ v = '4096' } 'v' '&' '566259712') '&'
    Assert-Equal $false (Test-TClause @{ v = 'abc' } 'v' 'EQUALS' 'ABC') 'EQUALS は大文字小文字を区別する'
    Assert-Equal $true (Test-TClause @{ v = 'abc' } 'v' 'EQUALS' 'abc') 'EQUALS'
    Assert-Equal $true (Test-TClause @{ v = '10' } 'v' 'Greater_Than' '9') 'Greater_Than'
    Assert-Equal $true (Test-TClause @{ v = 'x@contoso.example' } 'v' 'ENDS_WITH' '@contoso.example') 'ENDS_WITH'
    Assert-Equal $true (Test-TClause @{ v = @('a', 'SMTP:x') } 'v' 'REGEX MATCH' '^SMTP:') '複数値のどれか'
    Assert-Equal $false (Test-TClause @{ v = @('a', 'SMTP:x') } 'v' 'NOT REGEX MATCH' '^SMTP:') '複数値の NOT はどれも一致しない'
}
Test-It '知らない演算子は判定できない（$null）' {
    Assert-Equal '' "$(Test-TClause @{ v = '1' } 'v' 'SOUNDS LIKE' 'x')"
}
Test-It 'OU の下にあるかの判定（大文字小文字、空白、エスケープしたカンマ）' {
    InModule {
        Assert-True (Test-CssDnUnder 'CN=a,OU=Pilot,DC=contoso,DC=example' 'ou=pilot, dc=contoso, dc=example') '下'
        Assert-True (Test-CssDnUnder 'OU=Pilot,DC=contoso,DC=example' 'OU=Pilot,DC=contoso,DC=example') '同じ'
        Assert-True (-not (Test-CssDnUnder 'CN=a,OU=Pilot2,DC=contoso,DC=example' 'OU=Pilot,DC=contoso,DC=example')) '似た名前'
        Assert-True (-not (Test-CssDnUnder 'CN=a\,OU=Pilot,OU=X,DC=contoso,DC=example' 'OU=Pilot,OU=X,DC=contoso,DC=example')) 'エスケープしたカンマ'
    }
}
Test-It 'OU が 1 つの RDN だけでも判定できる。キーの大文字小文字を区別する表の値も読む' {
    InModule {
        Assert-True (Test-CssDnUnder 'CN=a,DC=example' 'DC=example') 'RDN が 1 つの OU'
        Assert-True (-not (Test-CssDnUnder 'CN=a,DC=other' 'DC=example')) 'RDN が 1 つの OU（外）'
        $h = [hashtable]::new()
        $h['sAMAccountName'] = 'MSOL_1'
        $o = [pscustomobject]@{ DistinguishedName = 'CN=a,OU=Pilot,DC=contoso,DC=example'; ObjectType = 'user'; Attributes = $h }
        Assert-Equal 'MSOL_1' (@(Get-CssAdValue $o 'samaccountname') -join ',') '大文字小文字を区別する表'
        $model = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $r = Test-CssInScope $o $model
        Assert-True ($r.InScope -eq $false -and $r.Reason -like '*^MSOL_*') "$($r.InScope) $($r.Reason)"
    }
}
Test-It 'スコープの設定が同じか（同じなら、判定は 1 回）' {
    InModule {
        $a = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $b = ConvertTo-CssSchemaModel -Json (New-TSchema -UserMappings (Set-TMapping (Get-TUserMappings) 'Department' (New-TAttr 'title')))
        $c = ConvertTo-CssSchemaModel -Json (New-TSchema -Containers 'OU=Other,DC=contoso,DC=example')
        $d = ConvertTo-CssSchemaModel -Json (New-TSchema -Clauses (@(Get-TUserClauses) + @(New-TClause 'sAMAccountName' 'NOT REGEX MATCH' '^svc-')))
        Assert-True (Test-CssSameScope $a $b) 'マッピングだけが違う'
        Assert-True (-not (Test-CssSameScope $a $c)) 'OU が違う'
        Assert-True (-not (Test-CssSameScope $a $d)) 'スコープフィルターが違う'
        $o = [pscustomobject]@{ DistinguishedName = 'CN=svc-x,OU=Pilot,DC=contoso,DC=example'; ObjectType = 'user'; Attributes = @{ sAMAccountName = 'svc-x' } }
        $p = Test-CssInScopePair -AdObject $o -Before $a -After $d -SameScope (Test-CssSameScope $a $d)
        Assert-Equal 'True|False' "$($p.Before.InScope)|$($p.After.InScope)"
    }
}
Test-It 'OU、グループ、object mapping の有効・無効、フィルターの理由' {
    $model = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (New-TSchema)
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a' } 'CN=a,OU=Other,DC=contoso,DC=example'), $model
    Assert-Equal $false $r.InScope; Assert-True ($r.Reason -like 'OU*') $r.Reason
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'MSOL_1' }), $model
    Assert-Equal $false $r.InScope; Assert-True ($r.Reason -like '*^MSOL_*') $r.Reason
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a' } -Type 'inetOrgPerson'), $model
    Assert-Equal $true $r.InScope 'inetOrgPerson'
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a' } -Type 'computer'), $model
    Assert-Equal $false $r.InScope 'object mapping がない種類'
    $model.GroupFilter = @('CN=G1,OU=Groups,DC=contoso,DC=example')
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a'; memberOf = @('cn=g1,ou=groups,dc=contoso,dc=example') }), $model
    Assert-Equal $true $r.InScope 'グループの直接のメンバー'
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a'; memberOf = @('CN=G2,OU=Groups,DC=contoso,DC=example') }), $model
    Assert-Equal $false $r.InScope 'グループのメンバーでない'
    $model.GroupFilter = @()
    $model.ObjectMappings['user'].Enabled = $false
    $r = InModule { param($o, $m) Test-CssInScope $o $m } (New-TObj @{ sAMAccountName = 'a' }), $model
    Assert-Equal $false $r.InScope '無効な object mapping'
}
#endregion

#region スキーマ
Start-TGroup 'スキーマ'
Test-It 'User 向けの object mapping だけを読み、ターゲット属性ごとの式を作る' {
    $m = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (New-TSchema)
    Assert-Equal 'inetOrgPerson|user' (@($m.ObjectMappings.Keys) -join '|')
    Assert-Equal 11 $m.Effective.Count 'ターゲット属性の数'
    Assert-Equal 'mS-DS-ConsistencyGuid|objectGUID' ($m.Effective['SourceAnchor'].Attributes -join '|')
    Assert-Equal 'Constant' $m.Effective['DnsDomainName'].Type
    Assert-Equal 1 $m.Effective['OnPremisesObjectIdentifier'].MatchingPriority
    Assert-Equal 0 $m.Warnings.Count
}
Test-It 'users と inetOrgPersons の式が違えば、Coalesce(inetOrgPersons, users) にまとめて警告する' {
    $users = Set-TMapping (Get-TUserMappings) 'Title' (New-TFunc 'Upper' @(New-TAttr 'title'))
    $m = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (New-TSchema -UserMappings $users)
    Assert-Equal 'Coalesce([title], Upper([title]))' $m.Effective['Title'].Expression
    Assert-True $m.Effective['Title'].Merged
    Assert-Equal 1 $m.Warnings.Count
}
Test-It 'マッピングの編集は User 向けの object mapping の両方を変える（追加と削除も）' {
    $r = InModule {
        param($j)
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($j)
        $n1 = Edit-CssUserMappingNode -Node $node -TargetAttribute 'Department' -SourceJson '{"expression":"[company]","name":"company","type":"Attribute","parameters":[]}'
        $n2 = Edit-CssUserMappingNode -Node $node -TargetAttribute 'EmployeeId' -SourceJson '{"expression":"[employeeID]","name":"employeeID","type":"Attribute","parameters":[]}'
        $n3 = Edit-CssUserMappingNode -Node $node -TargetAttribute 'ExtensionAttribute15' -Remove
        $m = ConvertTo-CssSchemaModel -Json $node.ToJsonString()
        [pscustomobject]@{ N = "$n1,$n2,$n3"; M = $m; Json = $node.ToJsonString() }
    } (New-TSchema)
    Assert-Equal '2,2,2' $r.N
    Assert-Equal '[company]' $r.M.ObjectMappings['user'].Mappings['Department'].Expression
    Assert-Equal '[company]' $r.M.ObjectMappings['inetOrgPerson'].Mappings['Department'].Expression
    Assert-True ($r.M.Effective.Contains('EmployeeId') -and -not $r.M.Effective['EmployeeId'].Merged) '追加'
    Assert-True (-not $r.M.Effective.Contains('ExtensionAttribute15')) '削除'
    Assert-Equal 0 $r.M.Warnings.Count
    $contact = ($r.Json | ConvertFrom-Json).synchronizationRules[0].objectMappings[0].attributeMappings
    Assert-Equal 1 @($contact).Count '連絡先のマッピングは変えない'
}
Test-It '変わったマッピングとスコープの設定を見つける' {
    $users = Set-TMapping (Get-TUserMappings) 'Department' (New-TFunc 'Upper' @(New-TAttr 'department'))
    $inet = Set-TMapping (Get-TUserMappings) 'Department' (New-TFunc 'Upper' @(New-TAttr 'department'))
    $clauses = @(Get-TUserClauses) + @(New-TClause 'sAMAccountName' 'NOT REGEX MATCH' '^svc-')
    $c = InModule { param($a, $b) Compare-CssSchemaModel -Before (ConvertTo-CssSchemaModel -Json $a) -After (ConvertTo-CssSchemaModel -Json $b) } `
    (New-TSchema), (New-TSchema -Containers 'OU=Pilot,DC=contoso,DC=example', 'OU=Other,DC=contoso,DC=example' -UserMappings $users -InetOrgMappings $inet -Clauses $clauses)
    Assert-Equal 'Mapping:ExpressionChanged:Department|Scope:ContainerFilter:OU|Scope:ScopeFilter:inetOrgPerson|Scope:ScopeFilter:user' (($c | ForEach-Object { "$($_.Kind):$($_.Change):$($_.Target)" }) -join '|')
}
Test-It 'version と @odata.* の違いは同じスキーマとみなす。PUT の本文から @odata.* を外す' {
    InModule {
        param($a)
        $b = $a -replace 'Date_2026-12-18 00:00:00Z_0', 'Date_2026-12-19 00:00:00Z_5' -replace 'Date:2026-12-18T00:00:00Z', 'Date:2026-12-19T01:38:18Z'
        Assert-True ($a -ne $b) 'version を書き換えた'
        Assert-True (Test-CssSchemaSame $a $b) 'version の違い（先頭と directories）'
        Assert-True (-not (Test-CssSchemaSame $a ($a -replace 'OU=Pilot', 'OU=Pilot2'))) '中身の違い'
        Assert-True (-not ((ConvertTo-CssPutBody $a) -match '@odata')) '@odata を外す'
    } (New-TSchema)
}
Test-It 'OU のスコープから AD を探す場所を決める' {
    InModule {
        $m1 = [pscustomobject]@{ ContainerFilter = @('OU=Pilot,DC=c,DC=e') }
        $m2 = [pscustomobject]@{ ContainerFilter = @('OU=Sub,OU=Pilot,DC=c,DC=e', 'OU=Other,DC=c,DC=e') }
        Assert-Equal 'OU=Pilot,DC=c,DC=e|OU=Other,DC=c,DC=e' ((Get-CssSearchBase -Models $m1, $m2) -join '|')
        Assert-Equal '' "$(Get-CssSearchBase -Models $m1, ([pscustomobject]@{ ContainerFilter = @() }))" 'OU のスコープがなければドメイン全体'
    }
}
#endregion

#region 式の評価
Start-TGroup '式の評価'
$domain = [pscustomobject]@{ Fqdn = 'contoso.example'; NetBiosName = 'CONTOSO' }
Test-It '属性と定数（変数を含む）はローカルで決める' {
    InModule {
        param($d)
        $m = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $o = [pscustomobject]@{ DistinguishedName = 'x'; ObjectType = 'user'; Attributes = @{ title = 'Mgr' } }
        $r = Invoke-CssMappingEvaluation -Mapping $m.Effective['Title'] -AdObject $o -Domain $d
        Assert-Equal 'local:Mgr' "$($r.By):$($r.Values)"
        $r = Invoke-CssMappingEvaluation -Mapping $m.Effective['DnsDomainName'] -AdObject $o -Domain $d
        Assert-Equal 'local:contoso.example' "$($r.By):$($r.Values)"
        $r = Invoke-CssMappingEvaluation -Mapping $m.Effective['DnsDomainName'] -AdObject $o -Domain $null
        Assert-True (-not $r.Ok) 'ドメインの情報がなければ評価できない'
    } $domain
}
Test-It 'Error 関数が選ばれたとき parseExpression が返す GUID は、エラーにする' {
    InModule {
        $g = [pscustomobject]@{ Ok = $true; Values = @('17e8efa5-e2f0-4a05-b5e9-bc2f955708af'); Error = $null; By = 'api' }
        $r = Resolve-CssErrorFunctionResult -Expression 'IIF([c]="JP", Error("JP です"), "ok")' -Properties @(@{ key = 'c'; value = 'JP' }) -Result $g
        Assert-Equal 'False' "$($r.Ok)"
        Assert-True ($r.Error -like '*Error 関数が選ばれました: JP です*') $r.Error
        Assert-Equal 0 @($r.Values).Count
        $r = Resolve-CssErrorFunctionResult -Expression 'IIF(IsPresent([x]), [x], Error("a"))' -Properties @(@{ key = 'x'; value = '17e8efa5-e2f0-4a05-b5e9-bc2f955708af' }) -Result $g
        Assert-Equal 'True' "$($r.Ok)" '入力の値と同じ GUID はそのまま'
        $r = Resolve-CssErrorFunctionResult -Expression 'Join("", "Error(", [x])' -Properties @() -Result $g
        Assert-Equal 'True' "$($r.Ok)" '文字列の中の Error( は関数ではない'
        $r = Resolve-CssErrorFunctionResult -Expression 'Error("x")' -Properties @() -Result ([pscustomobject]@{ Ok = $true; Values = @('abc'); Error = $null; By = 'api' })
        Assert-Equal 'True' "$($r.Ok)" 'GUID でなければそのまま'
    }
}
Test-It '関数は parseExpression（の代わり）で評価し、式と入力が同じならキャッシュを使う' {
    InModule {
        param($d, $fake)
        $script:CssParseInvoker = $fake
        $script:CssParseCache = @{}; $script:CssParseCachePath = $null
        $m = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $o1 = [pscustomobject]@{ DistinguishedName = 'x'; ObjectType = 'user'; Attributes = @{ department = ' Sales '; title = 'a' } }
        $o2 = [pscustomobject]@{ DistinguishedName = 'y'; ObjectType = 'user'; Attributes = @{ department = ' Sales '; title = 'b' } }
        $before = $global:CssTestParseCalls
        $r1 = Invoke-CssMappingEvaluation -Mapping $m.Effective['Department'] -AdObject $o1 -Domain $d
        $r2 = Invoke-CssMappingEvaluation -Mapping $m.Effective['Department'] -AdObject $o2 -Domain $d
        Assert-Equal 'api:Sales' "$($r1.By):$($r1.Values)"
        Assert-Equal 'cache:Sales' "$($r2.By):$($r2.Values)" '参照しない属性（title）が違ってもキャッシュを使う'
        Assert-Equal 1 ($global:CssTestParseCalls - $before) 'API の呼び出し回数'
    } $domain, $script:TFakeParse
}
Test-It '式の中の変数は、送る前にドメインの値に置き換える' {
    InModule { param($d) Assert-Equal 'Join("@", [sAMAccountName], "contoso.example")' (Resolve-CssExpressionVariable 'Join("@", [sAMAccountName], %DomainFQDN%)' $d) } $domain
}
Test-It '入力は参照する属性だけ。複数値は Collection(String) で送る' {
    InModule {
        $o = [pscustomobject]@{ DistinguishedName = 'x'; ObjectType = 'user'; Attributes = @{ proxyAddresses = @('SMTP:a@x'); department = 'D'; title = 'T' } }
        $p = @(Get-CssExpressionInput -AttributeNames 'proxyAddresses', 'department', 'mail' -AdObject $o)
        Assert-Equal 2 $p.Count '値のない属性は入れない'
        Assert-Equal '#Collection(String)' $p[1]['value@odata.type']
        Assert-Equal 'D' $p[0].value
    }
}
Test-It 'ソースアンカーは mS-DS-ConsistencyGuid を優先し、なければ objectGUID' {
    InModule {
        Assert-Equal 'Q0c=' (Get-CssSourceAnchor ([pscustomobject]@{ Attributes = @{ 'mS-DS-ConsistencyGuid' = 'Q0c='; objectGUID = 'R1U=' } }))
        Assert-Equal 'R1U=' (Get-CssSourceAnchor ([pscustomobject]@{ Attributes = @{ objectGUID = 'R1U=' } }))
    }
}
Test-It '[属性] だけの式と変数だけの式は、parseExpression を呼ばずに source を作る' {
    InModule {
        Assert-Equal '{"expression":"[title]","name":"title","type":"Attribute","parameters":[]}' ((ConvertTo-CssMappingSourceJson '[title]' | ConvertFrom-Json) | Select-Object expression, name, type, parameters | ConvertTo-Json -Compress)
        Assert-Equal 'Constant:%DomainFQDN%' (ConvertTo-CssMappingSourceJson '%DomainFQDN%' | ConvertFrom-Json | ForEach-Object { "$($_.type):$($_.name)" })
    }
}
Test-It 'IIF の空の引数は目印にして送る（IIF の枝だけを通るときは文字列、ほかの関数の中は入力にない属性。ほかの関数の空の引数と、文字列の中はそのまま）' {
    InModule {
        $lp = 'IIF(IsPresent([pwdLastSet]), FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), )'
        $r = ConvertTo-CssParseableExpression $lp
        Assert-Equal 'True' "$($r.Rewritten)"
        Assert-Equal 'IIF(IsPresent([pwdLastSet]), FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"),  "__CSS_NO_VALUE__")' $r.Expression '既定の LastPasswordChangeTimestamp'
        Assert-Equal 'IIF([a]="x",  "__CSS_NO_VALUE__", "b")' (ConvertTo-CssParseableExpression 'IIF([a]="x", , "b")').Expression '途中の空の引数'
        $c = ConvertTo-CssParseableExpression 'Join(",", IIF(IsPresent([a]), [a], ), "z")'
        Assert-Equal 'Join(",", IIF(IsPresent([a]), [a],  [__CSS_NO_VALUE__]), "z")|True' "$($c.Expression)|$($c.Nested)" 'ほかの関数の中は、入力にない属性'
        $c = ConvertTo-CssParseableExpression 'Coalesce(IIF([c]="1", IIF(IsPresent([a]), [a], ), ), [b])'
        Assert-Equal 'Coalesce(IIF([c]="1", IIF(IsPresent([a]), [a],  [__CSS_NO_VALUE__]),  [__CSS_NO_VALUE__]), [b])' $c.Expression 'Coalesce の中'
        $c = ConvertTo-CssParseableExpression 'IIF([c]="1", IIF(IsPresent([a]), [a], ), "x")'
        Assert-Equal 'IIF([c]="1", IIF(IsPresent([a]), [a],  "__CSS_NO_VALUE__"), "x")|False' "$($c.Expression)|$($c.Nested)" 'IIF の枝の中の IIF は文字列'
        $c = ConvertTo-CssParseableExpression 'IIF(IIF([c]="1", "True", )="True", "y", "n")'
        Assert-Equal 'IIF(IIF([c]="1", "True",  [__CSS_NO_VALUE__])="True", "y", "n")' $c.Expression 'IIF の条件の中は属性'
        foreach ($e in 'Join(",", "a", )', 'FormatDateTime([x], , "yyyy", "yyyy")', 'Join("", "IIF(a, , )", [x])', 'IIF(IsPresent([a]), "a", "b")', '[a,b]', 'iif ([a]="1", "y", "n")') {
            $c = ConvertTo-CssParseableExpression $e
            Assert-Equal "False|$e" "$($c.Rewritten)|$($c.Expression)" $e
        }
        Assert-Equal 'True' "$((ConvertTo-CssParseableExpression 'iif ([a]="1", "y", )').Rewritten)" '大文字小文字と、関数名の後の空白'
    }
}
Test-It 'IIF の空の引数は値なしとして評価し、注記を付ける' {
    InModule {
        param($d, $fake)
        $script:CssParseInvoker = $fake
        $script:CssParseCache = @{}; $script:CssParseCachePath = $null
        $m = [pscustomobject]@{ Target = 'Title'; Type = 'Function'; Name = 'IIF'; Expression = 'IIF(IsPresent([title]), Trim([title]), )'; Attributes = @('title'); FlowType = 'Always'; DefaultValue = $null; Merged = $false }
        $r1 = Invoke-CssMappingEvaluation -Mapping $m -AdObject ([pscustomobject]@{ DistinguishedName = 'x'; ObjectType = 'user'; Attributes = @{ title = ' Mgr ' } }) -Domain $d
        Assert-Equal 'True|Mgr' "$($r1.Ok)|$($r1.Values)"
        $r2 = Invoke-CssMappingEvaluation -Mapping $m -AdObject ([pscustomobject]@{ DistinguishedName = 'y'; ObjectType = 'user'; Attributes = @{ department = 'D' } }) -Domain $d
        Assert-Equal 'True|0' "$($r2.Ok)|$(@($r2.Values).Count)" '目印は値なしに戻す'
        Assert-True ($r2.Note -like '*IIF の空の引数*') $r2.Note
        $r3 = Resolve-CssNoValueResult ([pscustomobject]@{ Ok = $true; Values = @('a__CSS_NO_VALUE__'); Error = $null; By = 'api' })
        Assert-Equal 'False' "$($r3.Ok)" '目印が値の一部になったら評価できない'
        $plain = Invoke-CssMappingEvaluation -Mapping ([pscustomobject]@{ Target = 'Title'; Type = 'Attribute'; Name = 'title'; Expression = '[title]'; Attributes = @('title'); Merged = $false }) -AdObject ([pscustomobject]@{ Attributes = @{ title = 'T' } }) -Domain $d
        Assert-Equal '' "$($plain.Note)" 'ほかの式には注記を付けない'
    } $domain, $script:TFakeParse
}
Test-It '並列の呼び出し: 同じ式と入力は 1 回だけ呼んでキャッシュに入れ、数え方は 1 件ずつのときと同じ' {
    InModule {
        param($d, $fake)
        $script:CssParseInvoker = $fake
        $script:CssParseCache = [hashtable]::Synchronized(@{}); $script:CssParseCachePath = $null
        $script:CssParseStats = @{ Api = 0; Cache = 0; Local = 0; ApiMs = 0 }
        $m = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $objs = @(foreach ($i in 1..6) { [pscustomobject]@{ DistinguishedName = "u$i"; ObjectType = 'user'; Attributes = @{ department = " D$($i % 3) " } } })
        $reqs = @(foreach ($o in $objs) { Get-CssParseRequest -Mapping $m.Effective['Department'] -AdObject $o -Domain $d })
        Assert-Equal 3 (Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit 3) '入力の違う 3 通りだけ呼ぶ'
        Assert-Equal 3 $script:CssParseStats.Api
        $by = foreach ($o in $objs) { $r = Invoke-CssMappingEvaluation -Mapping $m.Effective['Department'] -AdObject $o -Domain $d; "$($r.By):$($r.Values)" }
        Assert-Equal 'api:D1|api:D2|api:D0|cache:D1|cache:D2|cache:D0' ($by -join '|')
        Assert-Equal '3|3' "$($script:CssParseStats.Api)|$($script:CssParseStats.Cache)"
        Assert-Equal 0 (Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit 3) 'キャッシュにあるものは呼ばない'
    } $domain, $script:TFakeParse
}
Test-It '並列の呼び出し: 失敗したら止めて例外にする。1 本なら前もって呼ばない' {
    InModule {
        param($d)
        $script:CssParseInvoker = { param($e, $p) if ($p[0].value -eq 'boom') { throw 'HTTP 401' }; [pscustomobject]@{ Ok = $true; Values = @($p[0].value); Error = $null } }
        $m = ConvertTo-CssSchemaModel -Json (New-TSchema)
        $reqs = @(foreach ($v in 'a', 'boom', 'c', 'd', 'e') { Get-CssParseRequest -Mapping $m.Effective['Department'] -AdObject ([pscustomobject]@{ Attributes = @{ department = $v } }) -Domain $d })
        $script:CssParseCache = [hashtable]::Synchronized(@{}); $script:CssParseCachePath = $null
        Assert-Throws { $null = Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit 2 } '*HTTP 401*'
        $script:CssParseCache = [hashtable]::Synchronized(@{})
        Assert-Equal 0 (Invoke-CssParsePrefetch -Requests $reqs -ThrottleLimit 1)
        Assert-Equal 0 $script:CssParseCache.Count
    } $domain
}
#endregion

#region Entra
Start-TGroup 'Entra'
Test-It 'ターゲット属性から Graph のプロパティの値を読む' {
    InModule {
        $u = [pscustomobject]@{ accountEnabled = $true; businessPhones = @('+81 3', '+81 4'); onPremisesExtensionAttributes = [pscustomobject]@{ extensionAttribute15 = 'x' }; department = $null }
        Assert-Equal 'True' (Get-CssEntraValue $u 'AccountEnabled').Values
        Assert-Equal '+81 3' (Get-CssEntraValue $u 'TelephoneNumber').Values '電話番号は最初の 1 件'
        Assert-Equal 'x' (Get-CssEntraValue $u 'ExtensionAttribute15').Values
        Assert-Equal 0 @((Get-CssEntraValue $u 'Department').Values).Count
        Assert-True (-not (Get-CssEntraValue $u 'OnPremisesObjectIdentifier').Mapped) '比べられない属性'
    }
}
Test-It '値の比べ方（空と値なし、真偽値、複数値の順序）' {
    InModule {
        Assert-True (Test-CssValueEqual @() @('')) '空と値なし'
        Assert-True (Test-CssValueEqual @('True') @('true')) '真偽値'
        Assert-True (-not (Test-CssValueEqual @('Sales') @('sales'))) '文字列は大文字小文字を区別する'
        Assert-True (Test-CssValueEqual @('b', 'a') @('a', 'b')) '複数値の順序'
        Assert-True (-not (Test-CssValueEqual @('a') @('a', 'b'))) '数の違い'
    }
}
Test-It 'Entra の現在値は、15 個ずつまとめて問い合わせる（ユーザーのソースアンカーと UPN、グループの SID）' {
    InModule {
        $savedGet = ${function:Invoke-CssGraphPagedGet}
        $savedConn = $script:CssConnection
        $script:TPaths = [System.Collections.Generic.List[string]]::new()
        # Graph の代わり: フィルターの値のうち、x で始まるもの以外は「見つかった」として返す
        function script:Invoke-CssGraphPagedGet {
            param([string]$Path, [string]$What, [switch]$Eventual)
            $null = Test-CssGraphAllowed GET $Path
            $f = [uri]::UnescapeDataString([regex]::Match($Path, 'filter=([^&]*)').Groups[1].Value)
            $script:TPaths.Add($f)
            $prop = ($f -split ' ')[0]
            foreach ($m in [regex]::Matches($f, "'((?:[^']|'')*)'")) {
                $v = $m.Groups[1].Value -replace "''", "'"
                if ($v -like 'x*') { continue }
                $o = [pscustomobject]@{ id = "id-$v"; onPremisesImmutableId = $null; userPrincipalName = "upn-$v"; onPremisesSecurityIdentifier = $null }
                $o.$prop = $v
                $o
            }
        }
        try {
            # 32 人（15 + 15 + 2 の 3 回）。a01 の UPN はアンカーで見つかるので、UPN では探さない
            $anchors = @(1..31 | ForEach-Object { 'a{0:d2}' -f $_ }) + 'x1'
            $r = Get-CssEntraUserIndex -Anchors $anchors -UserPrincipalNames 'UPN-a01', "o'neil@contoso.example", 'new@contoso.example' -Mode Auto
            Assert-Equal 'Filter' $r.Mode 'Mode'
            Assert-Equal 31 $r.ByAnchor.Count 'アンカーで見つかった数'
            Assert-Equal 'id-a31' $r.ByAnchor['a31'].id 'a31'
            Assert-True (-not $r.ByAnchor.ContainsKey('x1')) '見つからない人は入らない'
            Assert-Equal 4 $script:TPaths.Count '問い合わせの回数'
            foreach ($f in $script:TPaths) { Assert-True ([regex]::Matches($f, "(?<=[(,])'").Count -le 15) "in の値は 15 個まで: $f" }
            Assert-Equal "onPremisesImmutableId in ('a31','x1')" $script:TPaths[2] '端数の問い合わせ'
            Assert-Equal "userPrincipalName in ('new@contoso.example','o''neil@contoso.example')" $script:TPaths[3] 'UPN の問い合わせ'
            Assert-True $r.ByUpn.ContainsKey("o'neil@contoso.example") "' を含む UPN"

            # 1 人だけなら eq、だれもいなければ問い合わせない
            $script:TPaths.Clear()
            $null = Get-CssEntraUserIndex -Anchors 'a01' -Mode Filter
            Assert-Equal "onPremisesImmutableId eq 'a01'" ($script:TPaths -join '/') '1 人'
            $script:TPaths.Clear()
            $r = Get-CssEntraUserIndex -Anchors @() -Mode Filter
            Assert-Equal 0 ($script:TPaths.Count + $r.ByAnchor.Count) '0 人'

            # グループ
            $script:CssConnection = [pscustomobject]@{ GrantedScopes = @('GroupMember.Read.All') }
            $r = Get-CssEntraGroupIndex -Sids @(1..16 | ForEach-Object { 'S-1-5-21-1-2-3-{0}' -f (1000 + $_) }) -Mode Auto
            Assert-Equal 16 $r.ByAnchor.Count 'SID で見つかった数'
            Assert-Equal 2 $script:TPaths.Count 'グループの問い合わせの回数'
            Assert-Equal "onPremisesSecurityIdentifier eq 'S-1-5-21-1-2-3-1016'" $script:TPaths[1] '残りの 1 個'
        }
        finally {
            Set-Item -Path function:script:Invoke-CssGraphPagedGet -Value $savedGet
            $script:CssConnection = $savedConn
        }
    }
}
#endregion

#region 差分
Start-TGroup '差分（オフライン）'
$beforePath = Join-Path $tmp 'schema-before.json'
$afterPath = Join-Path $tmp 'schema-after.json'
$snapPath = Join-Path $tmp 'ad.json'
$diffWork = Join-Path $tmp 'diff-work'
New-TSchema | Set-Content -LiteralPath $beforePath -Encoding utf8
$dept = New-TFunc 'Join' @((New-TConst ' '), (New-TFunc 'Trim' @(New-TAttr 'department')), (New-TConst '(staged)'))
$afterUsers = Set-TMapping (Set-TMapping (Get-TUserMappings) 'Department' $dept) 'Title' (New-TFunc 'Upper' @(New-TAttr 'title'))
$afterInet = Set-TMapping (Get-TUserMappings) 'Department' $dept
New-TSchema -Containers 'OU=Pilot,DC=contoso,DC=example', 'OU=Other,DC=contoso,DC=example' -UserMappings $afterUsers -InetOrgMappings $afterInet `
    -Clauses (@(Get-TUserClauses) + @(New-TClause 'sAMAccountName' 'NOT REGEX MATCH' '^svc-')) | Set-Content -LiteralPath $afterPath -Encoding utf8
New-TSnapshot -Path $snapPath -Attributes (Get-CssRequiredAdAttribute -SchemaPath $beforePath, $afterPath)

# Entra の代わり: u1 だけが同期済み（UPN は onmicrosoft.com に置き換わっている）
InModule {
    param($fake, $anchor)
    $script:CssParseInvoker = $fake
    $script:TEntra = [pscustomobject]@{ id = 'e-u1'; onPremisesImmutableId = $anchor; userPrincipalName = 'u1@tenant.onmicrosoft.com'; department = 'Sales'; jobTitle = 'Mgr'; displayName = 'User One'; mailNickname = 'u1'; proxyAddresses = @('SMTP:u1@contoso.example', 'smtp:u1@tenant.onmicrosoft.com') }
    function script:Get-CssEntraUserIndex { param($Anchors, $UserPrincipalNames, $Mode) [pscustomobject]@{ ByAnchor = @{ $script:TEntra.onPremisesImmutableId = $script:TEntra }; ByUpn = @{ 'u1@tenant.onmicrosoft.com' = $script:TEntra }; Mode = 'Fake' } }
} $script:TFakeParse, (New-TGuid 1)
$script:Diff = $null
Test-It '全件の差分: 分類' {
    $script:Diff = Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $snapPath -WorkspacePath $diffWork -Target UserPrincipalName -WarningAction SilentlyContinue 6>$null
    $c = $script:Diff.Summary.Categories
    Assert-Equal 'Create=1 Delete=1 Update=3 NoChange=0 OutOfScope=3 Unknown=0' "Create=$($c.Create) Delete=$($c.Delete) Update=$($c.Update) NoChange=$($c.NoChange) OutOfScope=$($c.OutOfScope) Unknown=$($c.Unknown)"
    $by = @{}; foreach ($u in $script:Diff.Users) { $by[$u.SamAccountName] = $u.Category }
    Assert-Equal 'Update,Create,Update,Update,Delete' (($by['u1'], $by['u3'], $by['u4'], $by['u5'], $by['svc-backup']) -join ',')
    Assert-True (-not ($by.ContainsKey('u2') -or $by.ContainsKey('u8') -or $by.ContainsKey('MSOL_abc'))) 'スコープ外のままのユーザーは既定で一覧に入れない'
}
$script:DiffAll = $null
Test-It '全件の差分: 属性の前後と Entra の現在値' {
    $u1 = $script:Diff.Users | Where-Object SamAccountName -eq 'u1'
    $d = $u1.Attributes | Where-Object Target -eq 'Department'
    Assert-Equal 'Changed|Sales|Sales (staged)|Sales|True' "$($d.Status)|$($d.Before)|$($d.After)|$($d.Entra)|$($d.EntraWillChange)"
    Assert-Equal 'Department' (($u1.Attributes | ForEach-Object Target) -join ',') '既定では、変わらない行（Title、UPN）を入れない'
    Assert-Equal $true $script:Diff.UnchangedOmitted
    # 変わらない行は -IncludeUnchanged で入る
    $script:DiffAll = Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $snapPath -WorkspacePath $diffWork -Target UserPrincipalName -IncludeUnchanged -WarningAction SilentlyContinue 6>$null
    Assert-Equal $false $script:DiffAll.UnchangedOmitted
    $u1 = $script:DiffAll.Users | Where-Object SamAccountName -eq 'u1'
    $t = $u1.Attributes | Where-Object Target -eq 'Title'
    Assert-Equal 'Same|Mgr|Mgr' "$($t.Status)|$($t.Before)|$($t.After)" '片方だけの変更は Coalesce で元の値が優先される'
    Assert-True ($t.Note -like '*Coalesce*') $t.Note
    $upn = $u1.Attributes | Where-Object Target -eq 'UserPrincipalName'
    Assert-Equal 'Same|False' "$($upn.Status)|$($upn.EntraWillChange)"
    Assert-True ($upn.Note -like '*onmicrosoft.com*') $upn.Note
    Assert-Equal 'SourceAnchor|e-u1' "$($u1.Join)|$($u1.EntraId)"
    $u3 = $script:Diff.Users | Where-Object SamAccountName -eq 'u3'
    Assert-Equal 'New|Dev (staged)' (($u3.Attributes | Where-Object Target -eq 'Department') | ForEach-Object { "$($_.Status)|$($_.After)" })
    $svc = $script:Diff.Users | Where-Object SamAccountName -eq 'svc-backup'
    Assert-True ($svc.ScopeReasonAfter -like '*^svc-*') $svc.ScopeReasonAfter
    Assert-True ($script:Diff.Warnings -like '*Coalesce*') '警告'
}
Test-It '全件の差分: 属性ごとの件数は、変わらない行を除いても、すべての行で数える' {
    # 前のやり方（すべての行を入れた結果を、属性ごとに数え直す）と同じ件数になる
    $expect = foreach ($t in $script:DiffAll.Targets) {
        $rows = @($script:DiffAll.Users | ForEach-Object { $_.Attributes } | Where-Object { $_.Target -eq $t })
        "$t=$(@($rows | Where-Object { $_.Status -in 'Changed', 'Added', 'Removed' }).Count)/$(@($rows | Where-Object { $_.Status -eq 'New' }).Count)/$(@($rows | Where-Object { $_.EntraWillChange }).Count)/$(@($rows | Where-Object { $_.Status -eq 'Error' }).Count)"
    }
    $actual = foreach ($a in $script:Diff.Summary.Attributes) { "$($a.Target)=$($a.Changed)/$($a.New)/$($a.EntraChange)/$($a.Errors)" }
    Assert-Equal ($expect -join ' ') ($actual -join ' ')
    Assert-Equal ($actual -join ' ') ((@($script:DiffAll.Summary.Attributes) | ForEach-Object { "$($_.Target)=$($_.Changed)/$($_.New)/$($_.EntraChange)/$($_.Errors)" }) -join ' ') '-IncludeUnchanged でも同じ'
    Assert-True (($actual -join ' ') -like '*Department=3/1/1/0*') ($actual -join ' ')
}
Test-It '全件の差分: 変化なしのユーザーは、既定では件数だけ数え、-IncludeUnchanged で一覧に入れる' {
    $p = @{ BeforeSchemaPath = $beforePath; AfterSchemaPath = $beforePath; AdSnapshotPath = $snapPath; WorkspacePath = $diffWork; Target = 'Department'; WarningAction = 'SilentlyContinue' }
    $r = Invoke-CssDiff @p 6>$null
    $n = $r.Summary.Categories.NoChange
    Assert-True ($n -ge 3) "変化なし: $n"
    Assert-Equal 0 @($r.Users).Count '一覧には入れない'
    $html = Get-Content $r.HtmlPath -Raw
    Assert-True ($html -match '"UnchangedOmitted":true') 'レポートに、除いたことを入れる'
    $all = Invoke-CssDiff @p -IncludeUnchanged 6>$null
    Assert-Equal $n @($all.Users | Where-Object Category -eq 'NoChange').Count '-IncludeUnchanged で一覧に入れる'
    Assert-Equal 'Same' ((@($all.Users)[0].Attributes | ForEach-Object Status) -join ',')
}
Test-It '全件の差分: JSON と CSV を書き出す' {
    Assert-True (Test-Path $script:Diff.JsonPath) 'JSON'
    $j = Get-Content $script:Diff.JsonPath -Raw | ConvertFrom-Json
    Assert-Equal 'CloudSyncStaging.Diff/1' $j.Format
    $csv = @(Import-Csv $script:Diff.CsvPath)
    Assert-True ($csv | Where-Object { $_.SamAccountName -eq 'u1' -and $_.Attribute -eq 'Department' -and $_.After -eq 'Sales (staged)' }) 'u1 の Department'
    Assert-True ($csv | Where-Object { $_.SamAccountName -eq 'svc-backup' -and $_.Category -eq 'スコープ外になる（削除相当）' }) '削除相当の行'
    Assert-True (-not ($csv | Where-Object { $_.SamAccountName -eq 'u1' -and $_.Attribute -eq 'Title' })) '変わらない行は既定で出さない'
}
Test-It '二回目はキャッシュを使い、API を呼ばない' {
    $r = Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $snapPath -WorkspacePath $diffWork -Target UserPrincipalName -WarningAction SilentlyContinue 6>$null
    Assert-Equal 0 $r.Summary.Api
    Assert-True ($r.Summary.CacheHits -gt 0) 'キャッシュ'
    Assert-True (Test-Path (Join-Path $diffWork 'cache/parse-cache.json')) 'キャッシュのファイル'
}
Test-It 'スナップショットがスコープの OU を読んでいなければ警告する' {
    $j = Get-Content -LiteralPath $snapPath -Raw | ConvertFrom-Json
    $j.searchBase = @('OU=Pilot,DC=contoso,DC=example')
    $narrow = Join-Path $tmp 'ad-pilot.json'
    $j | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $narrow -Encoding utf8
    $r = Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $narrow -WorkspacePath $diffWork -Target UserPrincipalName -WarningAction SilentlyContinue 6>$null
    $w = @($r.Warnings | Where-Object { $_ -like '*スコープの次の場所*' })
    Assert-Equal 1 $w.Count ($r.Warnings -join ' / ')
    Assert-True ($w[0] -like '*OU=Other,DC=contoso,DC=example*' -and $w[0] -notlike '*OU=Pilot*') $w[0]
    Assert-True (-not ($script:Diff.Warnings -like '*スコープの次の場所*')) 'ドメイン全体のスナップショットでは警告しない'
    $j.searchBase = @('OU=Pilot,DC=contoso,DC=example', 'OU=Other,DC=contoso,DC=example')
    $j | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $narrow -Encoding utf8
    $r = Invoke-CssDiff -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $narrow -WorkspacePath $diffWork -Target UserPrincipalName -WarningAction SilentlyContinue 6>$null
    Assert-True (-not ($r.Warnings -like '*スコープの次の場所*')) '両方の OU を読んでいれば警告しない'
}
Test-It 'ユーザー 1 件の評価（-AllMappings）' {
    $rows = @(Test-CssUser -Identity u4 -BeforeSchemaPath $beforePath -AfterSchemaPath $afterPath -AdSnapshotPath $snapPath -WorkspacePath $diffWork -AllMappings -SkipEntra -WarningAction SilentlyContinue 6>$null)
    Assert-Equal 11 $rows.Count
    Assert-Equal 'Changed|HR|HR (staged)' (($rows | Where-Object Target -eq 'Department') | ForEach-Object { "$($_.Status)|$($_.Before)|$($_.After)" })
    Assert-Equal 'Same|contoso.example' (($rows | Where-Object Target -eq 'DnsDomainName') | ForEach-Object { "$($_.Status)|$($_.After)" })
    Assert-Equal 'Same|True' (($rows | Where-Object Target -eq 'AccountEnabled') | ForEach-Object { "$($_.Status)|$($_.After)" })
}
Test-It 'Entra が自動で入れる値（mailNickname、onmicrosoft.com のアドレス）は違いとしない' {
    $rows = @(Test-CssUser -Identity u1 -BeforeSchemaPath $beforePath -AfterSchemaPath $beforePath -AdSnapshotPath $snapPath -WorkspacePath $diffWork -AllMappings -WarningAction SilentlyContinue 6>$null)
    $alias = $rows | Where-Object Target -eq 'Alias'
    Assert-Equal '|u1|False' "$($alias.After)|$($alias.Entra)|$($alias.EntraWillChange)"
    Assert-True ($alias.Note -like '*UPN*') $alias.Note
    $proxy = $rows | Where-Object Target -eq 'ProxyAddresses'
    Assert-Equal 'False' "$($proxy.EntraWillChange)"
    Assert-True ($proxy.Note -like '*onmicrosoft.com*') $proxy.Note
    Assert-Equal 'AccountEnabled|DnsDomainName' ((@($rows | Where-Object EntraWillChange) | ForEach-Object { $_.Target }) -join '|') 'Entra と違うもの（代わりの Entra には accountEnabled と onPremisesDomainName がない）'
}
Test-It '並列（-ThrottleLimit 4）と 1 件ずつ（1）で、差分と API の回数が同じ' {
    $p = @{ BeforeSchemaPath = $beforePath; AfterSchemaPath = $afterPath; AdSnapshotPath = $snapPath; AllMappings = $true; WarningAction = 'SilentlyContinue' }
    $a = Invoke-CssDiff @p -WorkspacePath (Join-Path $tmp 'diff-par1') -ThrottleLimit 1 6>$null
    $b = Invoke-CssDiff @p -WorkspacePath (Join-Path $tmp 'diff-par4') -ThrottleLimit 4 6>$null
    Assert-True ($a.Summary.Api -gt 4) "API の回数: $($a.Summary.Api)"
    Assert-Equal "$($a.Summary.Api)|$($a.Summary.CacheHits)|$($a.Summary.Local)" "$($b.Summary.Api)|$($b.Summary.CacheHits)|$($b.Summary.Local)"
    Assert-Equal ($a.Users | ConvertTo-Json -Depth 12 -Compress) ($b.Users | ConvertTo-Json -Depth 12 -Compress) 'ユーザーごとの結果'
    Assert-Equal '1|4' "$($a.Summary.Parallel)|$($b.Summary.Parallel)"
}
#endregion

#region ステージングの流れ
Start-TGroup 'ステージングの流れ（Graph の代わり）'
function Reset-TGraph([string]$Schema) {
    InModule {
        param($schema, $sp)
        $script:CssConnection = [pscustomobject]@{
            TenantId = 't'; ClientId = 'c'; Scopes = @(); AccessToken = $null; RefreshToken = $null; ExpiresAt = $null; GrantedScopes = @()
            ServicePrincipalId = $sp; ConfigurationName = 'contoso.example'; JobId = 'AD2AADProvisioning.abc.def'
        }
        $script:TG = [pscustomobject]@{ Schema = $schema; Code = 'Active'; Calls = [System.Collections.Generic.List[string]]::new(); Rewrite = $null }
        function script:Invoke-CssGraphRequest {
            param($Method, $Path, $Body)
            $null = Test-CssGraphAllowed -Method $Method -Path $Path -Body $Body
            $leaf = ($Path -split '/')[-1]
            $script:TG.Calls.Add("$Method $leaf")
            $raw = $null; $status = 200
            switch -Regex ("$Method $leaf") {
                '^GET AD2AAD' { $raw = @{ id = $script:CssConnection.JobId; schedule = @{ state = $script:TG.Code; interval = 'PT40M' }; status = @{ code = $script:TG.Code } } | ConvertTo-Json -Depth 5 }
                '^GET schema$' { $raw = $script:TG.Schema }
                '^PUT schema$' { $script:TG.Schema = if ($script:TG.Rewrite) { & $script:TG.Rewrite $Body } else { $Body }; $status = 204 }
                '^POST pause$' { $script:TG.Code = 'Paused'; $status = 204 }
                '^POST (start|restart)$' { $script:TG.Code = 'Active'; $status = 204 }
            }
            [pscustomobject]@{ Status = $status; Ok = $true; Body = $(if ($raw) { $raw | ConvertFrom-Json -Depth 100 }); Raw = $raw; ElapsedMs = 0 }
        }
    } $Schema, $sp
}
function Get-TCalls { InModule { ($script:TG.Calls | Where-Object { $_ -notmatch '^GET' }) -join ',' } }
function Get-TLiveSchema { InModule { $script:TG.Schema } }
$deptSource = '{"expression":"Upper([department])","name":"Upper","type":"Function","parameters":[{"key":"source","value":{"expression":"[department]","name":"department","type":"Attribute","parameters":[]}}]}'

Test-It '-WhatIf では何も書き込まない' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-whatif'
    Start-CssStaging -WorkspacePath $w -WhatIf 6>$null
    Assert-Equal '' (Get-TCalls)
    Assert-True (-not (Test-Path (Join-Path $w 'state.json'))) '状態ファイルを作らない'
}
Test-It '開始 → ツールで編集 → 反映（PUT して start）' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-publish'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    Assert-Equal 'POST pause' (Get-TCalls)
    $st = Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'Staging' $st.Status
    Assert-True (Test-Path $st.BaselineSchemaPath) '退避したスキーマ'
    Assert-Throws { Start-CssStaging -WorkspacePath $w -Force 6>$null } '*ステージング中*'

    $r = Set-CssUserMapping -WorkspacePath $w -TargetAttribute Department -SourceJson $deptSource
    Assert-Equal 'Trim([department])|Upper([department])|2' "$($r.Before)|$($r.After)|$($r.ObjectMappings)"
    $c = @(Compare-CssSchema -WorkspacePath $w 6>$null)
    Assert-Equal 'Department' ($c.Target -join ',')

    Publish-CssStaging -WorkspacePath $w -WhatIf 6>$null
    Assert-Equal 'POST pause' (Get-TCalls) '-WhatIf では PUT しない'
    Publish-CssStaging -WorkspacePath $w -Force 6>$null
    Assert-Equal 'POST pause,PUT schema,POST start' (Get-TCalls)
    $live = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (Get-TLiveSchema)
    Assert-Equal 'Upper([department])' $live.Effective['Department'].Expression
    Assert-Equal 1 @(Get-ChildItem (Join-Path $w 'backups')).Count 'PUT の前の退避'
    Assert-Equal 'Published' (Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json).Status

    Undo-CssStaging -WorkspacePath $w -Force 6>$null
    Assert-Equal 'POST pause,PUT schema,POST start,PUT schema,POST start' (Get-TCalls)
    $live = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (Get-TLiveSchema)
    Assert-Equal 'Trim([department])' $live.Effective['Department'].Expression
    Assert-Equal 'Undone' (Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json).Status
}
Test-It '停止からの経過時間: ツールで止めた時刻から数え、再開したら消す' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-paused'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    Assert-True ((Get-CssSyncJobStatus -WorkspacePath $w).PausedFor) '開始で止めた'
    $null = Undo-CssStaging -WorkspacePath $w -Force 6>$null
    $st = Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json
    Assert-Equal '' "$($st.PausedAt)" '再開したら消す'
    $old = (Get-Date).AddHours(-3).ToString('o')
    InModule { param($w, $old) $s = Get-CssStagingStateFile $w; $s.PausedAt = $old; Save-CssStagingStateFile $s $w } $w, $old
    Suspend-CssSyncJob -WorkspacePath $w -Force
    $j = Get-CssSyncJobStatus -WorkspacePath $w
    Assert-True ($j.PausedFor.TotalMinutes -lt 1) "後で止めたら、その時刻から数える: $($j.PausedFor)"
    Resume-CssSyncJob -WorkspacePath $w -Force
    Assert-Equal '' "$((Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json).PausedAt)"
    Assert-Equal 'Start,Undo,Pause,Resume' (((Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json).History | ForEach-Object Action) -join ',')
}
Test-It 'ポータルで編集した場合は PUT せずに再開する。restart も選べる' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-portal'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    InModule { $script:TG.Schema = $script:TG.Schema -replace '"expression":\s*"Trim\(\[department\]\)"', '"expression": "Trim([company])"' }
    $c = @(Compare-CssSchema -WorkspacePath $w 6>$null)
    Assert-Equal 'Department' ($c.Target -join ',') 'ジョブの現行スキーマを変更後として比べる'
    Publish-CssStaging -WorkspacePath $w -Restart -Force 6>$null
    Assert-Equal 'POST pause,POST restart' (Get-TCalls)
}
Test-It 'ツールとポータルの両方で編集していたら、反映を止める' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-conflict'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    $null = Set-CssUserMapping -WorkspacePath $w -TargetAttribute Department -SourceJson $deptSource
    InModule { $script:TG.Schema = $script:TG.Schema -replace 'OU=Pilot', 'OU=Pilot2' }
    Assert-Throws { Publish-CssStaging -WorkspacePath $w -Force 6>$null } '*両方*'
    Assert-Equal 'POST pause' (Get-TCalls)
}
Test-It 'サービスが式を書き換えたら、再開せずに止める' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-rewrite'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    $null = Set-CssUserMapping -WorkspacePath $w -TargetAttribute Department -SourceJson $deptSource
    InModule { $script:TG.Rewrite = { param($b) $b -replace '"expression":"Upper\(\[department\]\)"', '"expression":"Coalesce(Trim([department]), Upper([department]))"' } }
    Publish-CssStaging -WorkspacePath $w -Force -WarningAction SilentlyContinue 6>$null
    Assert-Equal 'POST pause,PUT schema' (Get-TCalls) 'start しない'
    Assert-Equal 'Staging' (Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json).Status
}
Test-It '変更後のスキーマを JSON で読み込む（確かめてから書き、前のものは退避する）' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-import'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    $f = Join-Path $tmp 'import.json'
    $dept = New-TFunc 'Join' @((New-TConst '-'), (New-TAttr 'department'), (New-TAttr 'title'))
    New-TSchema -UserMappings (Set-TMapping (Get-TUserMappings) 'Department' $dept) | Set-Content -LiteralPath $f -Encoding utf8
    $r = Import-CssProposedSchema -Path $f -WorkspacePath $w -Confirm:$false -WarningVariable wv -WarningAction SilentlyContinue 6>$null
    Assert-Equal 'Department' (@($r.Changes).Target -join ',')
    Assert-True ("$wv" -like '*Coalesce*') '片方の object mapping だけ変えたスキーマは警告する'
    Assert-True ($r.Backup -and (Test-Path $r.Backup)) '前の schema-proposed.json を退避する'
    $st = Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'ImportProposed|' "$(@($st.History)[-1].Action)|$($st.ProposedBaseSchemaPath)"
    Assert-Equal 'Department' (@(Compare-CssSchema -WorkspacePath $w -WarningAction SilentlyContinue 6>$null).Target -join ',')
    $bad = Join-Path $tmp 'import-bad.json'
    '{"x":1}' | Set-Content -LiteralPath $bad -Encoding utf8
    Assert-Throws { Import-CssProposedSchema -Path $bad -WorkspacePath $w -Confirm:$false 6>$null } '*synchronizationRules*'
    'not json' | Set-Content -LiteralPath $bad -Encoding utf8
    Assert-Throws { Import-CssProposedSchema -Path $bad -WorkspacePath $w -Confirm:$false 6>$null } '*読めません*'
    (New-TSchema) -replace '"sourceDirectoryName": "Active Directory"', '"sourceDirectoryName": "other.example"' | Set-Content -LiteralPath $bad -Encoding utf8
    Assert-Throws { Import-CssProposedSchema -Path $bad -WorkspacePath $w -Confirm:$false 6>$null } '*ソースのディレクトリ*'
    Import-CssProposedSchema -Path $f -WorkspacePath $w -WhatIf -WarningAction SilentlyContinue 6>$null
    Assert-Equal 'POST pause' (Get-TCalls) 'Graph には書き込まない'
}
Test-It 'ポータルの編集を取り込んでから編集したら、その後にジョブが変わっていなければ反映できる' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-import-job'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    InModule { $script:TG.Schema = $script:TG.Schema -replace '"expression":\s*"Trim\(\[department\]\)"', '"expression": "Trim([company])"' }
    $r = Import-CssProposedSchema -FromJob -WorkspacePath $w -Confirm:$false 6>$null
    Assert-Equal 'Department' (@($r.Changes).Target -join ',')
    $st = Get-Content (Join-Path $w 'state.json') -Raw | ConvertFrom-Json
    Assert-True ($st.ProposedBaseSchemaPath -and (Test-Path $st.ProposedBaseSchemaPath)) '取り込んだときのジョブのスキーマを残す'
    $null = Set-CssUserMapping -WorkspacePath $w -TargetAttribute Title -SourceJson $deptSource
    Publish-CssStaging -WorkspacePath $w -Force 6>$null
    Assert-Equal 'POST pause,PUT schema,POST start' (Get-TCalls)
    $live = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (Get-TLiveSchema)
    Assert-Equal 'Trim([company])|Upper([department])' "$($live.Effective['Department'].Expression)|$($live.Effective['Title'].Expression)"
}
Test-It '取り込んだ後にジョブのスキーマが変わったら、反映を止める' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-import-job2'
    $null = Start-CssStaging -WorkspacePath $w -Force 6>$null
    InModule { $script:TG.Schema = $script:TG.Schema -replace '"expression":\s*"Trim\(\[department\]\)"', '"expression": "Trim([company])"' }
    $null = Import-CssProposedSchema -FromJob -WorkspacePath $w -Confirm:$false 6>$null
    $null = Set-CssUserMapping -WorkspacePath $w -TargetAttribute Title -SourceJson $deptSource
    InModule { $script:TG.Schema = $script:TG.Schema -replace 'OU=Pilot', 'OU=Pilot2' }
    Assert-Throws { Publish-CssStaging -WorkspacePath $w -Force 6>$null } '*両方*'
    Assert-Equal 'POST pause' (Get-TCalls)
}
#endregion

#region HTML レポート
Start-TGroup 'HTML レポート'
Test-It '全件の差分で HTML も書き出す。データは埋め込み、スクリプトとして閉じられない' {
    Assert-True (Test-Path $script:Diff.HtmlPath) 'HTML'
    $html = Get-Content $script:Diff.HtmlPath -Raw
    Assert-True ($html -notmatch '__CSS_|/\*__CSS') 'プレースホルダーが残っていない'
    Assert-True ($html -match '<script id="css-data" type="application/json">') 'データのブロック'
    Assert-True ($html -match 'Sales \(staged\)') '差分のデータ'
    Assert-True ($html -notmatch 'diff-work') '作業フォルダーのパスを埋め込まない'
    Assert-True ($html -match '--bgColor-default: #ffffff' -and $html -match ':root\[data-color-mode="dark"\]') 'Primer のトークン（ライトとダーク）を埋め込む'
    Assert-True ($html -match 'const CssOcticons') 'アイコンを埋め込む'
    Assert-True ($html -notmatch '<link |<script src=|@import|url\(\s*["'']?https?:|src="https?:') '外部のファイルやネットワークを読み込まない'
}
Test-It 'Export-CssDiffReport: JSON から作り直す。値の </script> はエスケープする' {
    $j = Get-Content $script:Diff.JsonPath -Raw | ConvertFrom-Json -Depth 30
    $u1 = $j.Users | Where-Object SamAccountName -eq 'u1'
    ($u1.Attributes | Where-Object Target -eq 'Department').After = '</script><img src=x onerror=alert(1)>'
    $p = Join-Path $tmp 'report-x.json'
    $j | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $p -Encoding utf8
    $out = Export-CssDiffReport -Path $p 6>$null
    Assert-Equal (Join-Path $tmp 'report-x.html') "$out"
    $html = Get-Content $out -Raw
    Assert-True ($html -notmatch '</script><img') '閉じタグがそのまま入っていない'
    Assert-True ($html -match '\\u003c/script\\u003e\\u003cimg') 'エスケープして入っている'
    $bad = Join-Path $tmp 'report-bad.json'
    '{"Format":"other"}' | Set-Content -LiteralPath $bad -Encoding utf8
    Assert-Throws { Export-CssDiffReport -Path $bad 6>$null } '*差分*'
}
#endregion

#region Web UI
Start-TGroup 'Web UI の API（Graph の代わり）'
function Invoke-TApi([string]$Method, [string]$Name, $Data = $null, $Query = $null) {
    InModule { param($s, $m, $n, $q, $d) Invoke-CssWebApi -Shared $s -Method $m -Name $n -Query $q -Data $d } $script:WebShared, $Method, $Name, $Query, $Data
}
Test-It 'ステージング前: ジョブのスキーマを表示し、保存はできない' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-web'
    $script:WebShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    Assert-Equal 64 $script:WebShared.Token.Length 'トークン'
    $r = Invoke-TApi GET mappings
    Assert-Equal '200|False|live|11' "$($r.Status)|$($r.Body.editable)|$($r.Body.source)|$(@($r.Body.rows).Count)"
    $attrs = @($r.Body.sourceAttributes)
    Assert-Equal 'department,proxyAddresses,title' (($attrs | ForEach-Object { $_.name }) -join ',') '式ビルダーの候補: User 向けの object mapping のソース（user、inetOrgPerson）の属性だけ'
    Assert-Equal 'String|True' "$(($attrs | Where-Object name -eq 'proxyAddresses').type)|$(($attrs | Where-Object name -eq 'proxyAddresses').multi)"
    $r = Invoke-TApi POST mapping-save @{ target = 'Department'; expression = '[title]' }
    Assert-Equal 400 $r.Status
    Assert-True ($r.Body.error -like '*ステージング開始*') $r.Body.error
    $r = Invoke-TApi GET status
    Assert-Equal 'Active|' "$($r.Body.job.code)|$($r.Body.staging)"
    Assert-True ($r.Body.adSource -like '*ad.json*') $r.Body.adSource
    Assert-Equal '' (Get-TCalls) '書き込まない'
}
Test-It '確認ダイアログの内容は書き込まずに作る。知らない API は 404' {
    $r = Invoke-TApi GET plan -Query @{ action = 'start' }
    Assert-Equal '200|開始する|False' "$($r.Status)|$($r.Body.confirm)|$($r.Body.resume)"
    Assert-True (($r.Body.lines -join ' ') -like '*一時停止（pause）*') ($r.Body.lines -join ' ')
    $r = Invoke-TApi GET plan -Query @{ action = 'publish' }
    Assert-Equal 400 $r.Status 'ステージング前は反映できない'
    Assert-Equal 404 (Invoke-TApi POST delete-job).Status
    Assert-Equal '' (Get-TCalls) '書き込まない'
}
Test-It '開始 → 式を保存 → 反映 → 取り消し（画面の操作と同じ API）' {
    $r = Invoke-TApi POST control @{ action = 'start' }
    Assert-Equal '200|True|Staging' "$($r.Status)|$($r.Body.ok)|$($r.Body.status.staging.status)"
    Assert-Equal 'POST pause' (Get-TCalls)
    $r = Invoke-TApi POST mapping-save @{ target = 'Department'; expression = '[title]' }
    Assert-Equal '200|Trim([department])|[title]|2' "$($r.Status)|$($r.Body.before)|$($r.Body.after)|$($r.Body.objectMappings)"
    $m = (Invoke-TApi GET mappings).Body
    $d = $m.rows | Where-Object target -eq 'Department'
    Assert-Equal 'True|proposed|[title]|Trim([department])|True' "$($m.editable)|$($m.source)|$($d.expression)|$($d.beforeExpression)|$($d.changed)"
    Assert-Equal 'Department' (@($m.changes).Target -join ',')
    $p = (Invoke-TApi GET plan -Query @{ action = 'publish' }).Body
    Assert-Equal '反映する|True|Department' "$($p.confirm)|$($p.resume)|$(@($p.changes).Target -join ',')"
    Assert-Equal 'POST pause' (Get-TCalls) 'ダイアログの内容を作るだけでは書き込まない'
    $r = Invoke-TApi POST control @{ action = 'publish'; resume = 'none' }
    Assert-Equal '200|Published' "$($r.Status)|$($r.Body.status.staging.status)"
    Assert-Equal 'POST pause,PUT schema' (Get-TCalls) '再開しないを選ぶと start しない'
    Assert-True (@($r.Body.log).Count -gt 0) '実行のログ'
    $r = Invoke-TApi POST control @{ action = 'undo'; resume = 'restart' }
    Assert-Equal '200|Undone' "$($r.Status)|$($r.Body.status.staging.status)"
    Assert-Equal 'POST pause,PUT schema,PUT schema,POST restart' (Get-TCalls)
    $live = InModule { param($j) ConvertTo-CssSchemaModel -Json $j } (Get-TLiveSchema)
    Assert-Equal 'Trim([department])' $live.Effective['Department'].Expression
}
Test-It '再開の方法と操作は決めたものだけ受け付ける' {
    $before = Get-TCalls
    Assert-Equal 400 (Invoke-TApi POST control @{ action = 'resume'; resume = 'ForceDeletes' }).Status
    $r = Invoke-TApi POST control @{ action = 'delete' }
    Assert-Equal 400 $r.Status
    Assert-True ($r.Body.error -like '*知らない操作*') $r.Body.error
    Assert-Equal $before (Get-TCalls) '書き込まない'
}
Test-It '式エディター: 編集中の式から参照する属性と種類を拾う（文字列の中の [ ] は属性にしない）' {
    $d = InModule { New-CssDraftMapping -Target Department -Expression ' Join(" ", [department], "[x]", [title]) ' }
    Assert-Equal 'Function|department,title' "$($d.Type)|$($d.Attributes -join ',')"
    $d = InModule { New-CssDraftMapping -Target Department -Expression '[company]' }
    Assert-Equal 'Attribute|company|company' "$($d.Type)|$($d.Name)|$($d.Attributes -join ',')"
    $d = InModule { New-CssDraftMapping -Target Department -Expression '"営業"' }
    Assert-Equal 'Constant|営業|' "$($d.Type)|$($d.Name)|$($d.Attributes -join ',')"
}
Test-It '式エディター: 保存せずにサンプルのユーザーで評価する' {
    $r = Invoke-TApi POST control @{ action = 'start' }
    Assert-Equal 200 $r.Status
    $r = Invoke-TApi POST evaluate @{ target = 'Department'; expression = 'Join(" ", Trim([department]), "(staged)")'; identity = 'u1' }
    Assert-Equal 200 $r.Status ($r.Body.error)
    Assert-Equal 'Changed|Sales|Sales (staged)|Sales' "$($r.Body.row.Status)|$($r.Body.row.Before)|$($r.Body.row.After)|$($r.Body.row.Entra)"
    Assert-Equal 'u1|True|True' "$($r.Body.user.sam)|$($r.Body.scope.before)|$($r.Body.scope.after)"
    Assert-Equal 'department= Sales ' (@($r.Body.inputs | ForEach-Object { "$($_.name)=$($_.values -join ';')" }) -join ',')
    $m = (Invoke-TApi GET mappings).Body
    Assert-Equal 'Trim([department])' ($m.rows | Where-Object target -eq 'Department').expression '保存しない'
    Assert-Equal 400 (Invoke-TApi POST evaluate @{ target = 'Department'; expression = ' '; identity = 'u1' }).Status '空の式'
    Assert-Equal 400 (Invoke-TApi POST evaluate @{ target = 'Department'; expression = '[title]'; identity = 'nobody' }).Status 'いないユーザー'
}
Test-It 'ユーザーの一覧: スコープ内を先に、検索で絞る' {
    $r = (Invoke-TApi GET users).Body
    Assert-Equal 'snapshot' $r.source
    Assert-True ($r.users[0].before -or $r.users[0].after) 'スコープ内が先'
    $r = (Invoke-TApi GET users -Query @{ q = 'User Four' }).Body
    Assert-Equal 'u4' (@($r.users).sam -join ',')
}
Test-It 'ユーザーの一覧: 返すのは limit 人まで。ほかの人数は more で返し、検索で見つかる' {
    $all = (Invoke-TApi GET users).Body
    $r = (Invoke-TApi GET users -Query @{ limit = '2' }).Body
    Assert-Equal 2 @($r.users).Count
    Assert-Equal "$($all.total)|$($all.total - 2)" "$($r.matched)|$($r.more)"
    $last = @($all.users)[-1].sam
    Assert-True (@($r.users).sam -notcontains $last) "先頭の 2 人に $last は入らない"
    $r = (Invoke-TApi GET users -Query @{ q = $last.ToUpperInvariant(); limit = '2' }).Body
    Assert-True (@($r.users).sam -contains $last) "検索（大文字小文字を区別しない）で $last が見つかる"
    Assert-Equal 0 (Invoke-TApi GET users -Query @{ q = 'no-such-user-xyz' }).Body.matched
}
Test-It '単体テストと全体実行の本体: 結果とレポートの URL を返す' {
    $job = [hashtable]::Synchronized(@{ Id = 't1'; Kind = 'user'; State = 'running'; Identity = 'u4'; AllMappings = $false; Targets = @('Department'); Progress = [hashtable]::Synchronized(@{}) })
    InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $script:WebShared, $job
    Assert-Equal 'done' $job.State $job.Error
    Assert-Equal 'u4|Department' "$($job.Result.user.SamAccountName)|$(@($job.Result.user.Attributes).Target -join ',')"
    $job = [hashtable]::Synchronized(@{ Id = 't2'; Kind = 'diff'; State = 'running'; AllMappings = $false; Targets = @(); Progress = [hashtable]::Synchronized(@{}) })
    InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $script:WebShared, $job
    Assert-Equal 'done' $job.State $job.Error
    Assert-True ($job.Result.reportUrl -match '^/reports/diff-\d{8}-\d{6}\.html$') $job.Result.reportUrl
    Assert-True (Test-Path $job.Result.htmlPath) 'レポート'
    Assert-True ($job.Progress.Total -gt 0) "進捗: $($job.Progress.Done)/$($job.Progress.Total)"
}
Test-It '単体テストの結果にも、評価のときの警告を入れる' {
    $j = Get-Content -LiteralPath $snapPath -Raw | ConvertFrom-Json
    $j.searchBase = @('OU=Nowhere,DC=contoso,DC=example')
    $narrow = Join-Path $tmp 'ad-nowhere.json'
    $j | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $narrow -Encoding utf8
    $old = $script:WebShared.AdSnapshotPath
    try {
        $script:WebShared.AdSnapshotPath = $narrow
        $job = [hashtable]::Synchronized(@{ Id = 't3'; Kind = 'user'; State = 'running'; Identity = 'u4'; AllMappings = $false; Targets = @('Department'); Progress = [hashtable]::Synchronized(@{}) })
        InModule { param($s, $j) Invoke-CssWebJobBody -Shared $s -Job $j } $script:WebShared, $job
        Assert-Equal 'done' $job.State $job.Error
        Assert-True (@($job.Result.warnings) -like '*スコープの次の場所*') (@($job.Result.warnings) -join ' / ')
    }
    finally { $script:WebShared.AdSnapshotPath = $old; $script:WebShared.AdCache = $null }
}
Test-It 'ジョブの状態: 評価の実行空間が進み具合のキーを足しているあいだに読んでも失敗しない' {
    $r = InModule {
        $prog = [hashtable]::Synchronized(@{ Phase = 'x' })
        $shared = @{ Job = [hashtable]::Synchronized(@{ Id = '1'; Kind = 'diff'; State = 'running'; Progress = $prog; Log = $null }) }
        $ps = [powershell]::Create().AddScript({ param($p) for ($i = 0; $i -lt 60000; $i++) { $p["k$($i % 50)"] = $i; if ($i % 50 -eq 49) { foreach ($n in 0..49) { $p.Remove("k$n") } } } }).AddArgument($prog)
        $h = $ps.BeginInvoke()
        $ok = 0; $fail = 0
        try { while (-not $h.IsCompleted) { try { $null = Get-CssWebJob $shared; $ok++ } catch { $fail++ } } }
        finally { $null = $ps.EndInvoke($h); $ps.Dispose() }
        [pscustomobject]@{ Ok = $ok; Fail = $fail }
    }
    Assert-Equal 0 $r.Fail "読めた $($r.Ok) 回"
    Assert-True ($r.Ok -gt 0) '読めた回数'
}
Test-It '単体テストは別の実行空間で動かす。実行中は次を始めない。属性名でないものは捨てる' {
    $s = $script:WebShared
    $s.Job = @{ State = 'running'; Kind = 'diff' }
    $r = Invoke-TApi POST job-start @{ kind = 'user'; identity = 'u4' }
    Assert-Equal 400 $r.Status
    Assert-True ($r.Body.error -like '*全体実行の途中*') $r.Body.error
    Assert-Equal 400 (Invoke-TApi POST control @{ action = 'pause' }).Status '実行中は同期の制御もしない'
    $s.Job = $null
    $saved = $s.ModulePath
    $s.ModulePath = Join-Path $tmp 'no-such-module.psd1'
    try {
        $r = Invoke-TApi POST job-start @{ kind = 'user'; identity = 'u4'; targets = @('Department', 'Title; rm -rf') }
        Assert-Equal '200|Department' "$($r.Status)|$(@($r.Body.targets) -join ',')"
        $deadline = (Get-Date).AddSeconds(30)
        do { Start-Sleep -Milliseconds 200; $j = (Invoke-TApi GET job).Body } while ($j.state -eq 'running' -and (Get-Date) -lt $deadline)
        Assert-Equal 'error' $j.state '別の実行空間でモジュールを読み込めなければ、エラーとして返す'
        Assert-True $j.error 'エラーの内容'
    }
    finally { $s.ModulePath = $saved }
}
Test-It 'Pode: 127.0.0.1 だけで待ち受け、Host とトークンを確かめる' {
    if (-not (Get-Module -ListAvailable Pode)) { Write-Host '      （Pode がないので飛ばします）'; return }
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $w = Join-Path $tmp 'ws-pode'
    $script = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$($root -replace "'", "''")/src/CloudSyncStaging/CloudSyncStaging.psd1'
& (Get-Module CloudSyncStaging) { `$script:CssConnection = [pscustomobject]@{ TenantId = 't'; ClientId = 'c'; ServicePrincipalId = 'sp'; ConfigurationName = 'contoso.example'; JobId = 'AD2AADProvisioning.abc.def' } }
Start-CssWebUI -WorkspacePath '$($w -replace "'", "''")' -AdSnapshotPath '$($snapPath -replace "'", "''")' -Port $port -NoBrowser
"@
    $sp = Join-Path $tmp 'pode-smoke.ps1'
    Set-Content -LiteralPath $sp -Value $script -Encoding utf8
    $proc = Start-Process pwsh -ArgumentList '-NoProfile', '-File', $sp -PassThru -WindowStyle Hidden
    $http = [System.Net.Http.HttpClient]::new()
    try {
        $base = "http://127.0.0.1:$port"
        $html = $null
        $deadline = (Get-Date).AddSeconds(60)
        while (-not $html -and (Get-Date) -lt $deadline) { try { $html = $http.GetStringAsync("$base/").GetAwaiter().GetResult() } catch { Start-Sleep -Milliseconds 500 } }
        Assert-True $html '画面を返す'
        $token = [regex]::Match($html, 'name="css-token" content="([0-9A-F]{64})"').Groups[1].Value
        Assert-Equal 64 $token.Length 'トークンを画面に入れる'
        $send = {
            param([string]$Method, [string]$Path, [hashtable]$Headers = @{}, [string]$Body)
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$base$Path")
            foreach ($k in $Headers.Keys) { if ($k -eq 'Host') { $req.Headers.Host = $Headers[$k] } else { $null = $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) } }
            if ($Body) { $req.Content = [System.Net.Http.StringContent]::new($Body, [System.Text.Encoding]::UTF8, 'application/json') }
            $res = $http.SendAsync($req).GetAwaiter().GetResult()
            [pscustomobject]@{ Code = [int]$res.StatusCode; Text = $res.Content.ReadAsStringAsync().GetAwaiter().GetResult(); Headers = $res.Headers }
        }
        Assert-Equal 403 (& $send GET '/api/status').Code 'トークンなし'
        Assert-Equal 403 (& $send GET '/api/status' @{ 'X-Css-Token' = 'x' * 64 }).Code '違うトークン'
        Assert-Equal 403 (& $send GET '/' @{ Host = "evil.example:$port" }).Code 'ほかのホスト名（DNS リバインディング）'
        Assert-Equal 403 (& $send GET '/api/status' @{ 'X-Css-Token' = $token; Origin = 'http://evil.example' }).Code 'ほかのサイトから'
        $r = & $send GET '/api/status' @{ 'X-Css-Token' = $token }
        Assert-Equal 200 $r.Code
        Assert-Equal 'contoso.example' ($r.Text | ConvertFrom-Json).configuration
        $r = & $send POST '/api/control' @{ 'X-Css-Token' = $token } '{"action":"日本語の操作"}'
        Assert-Equal 400 $r.Code
        Assert-True (($r.Text | ConvertFrom-Json).error -like '*日本語の操作*') "UTF-8 の往復: $($r.Text)"
        Assert-Equal 404 (& $send GET '/assets/..%2Fapp.html').Code 'アセットは決めたものだけ'
        $js = & $send GET '/assets/builder.js'
        Assert-Equal 200 $js.Code '式ビルダーのスクリプト'
        Assert-True ($js.Text -match 'const CssBuilder') $js.Text.Substring(0, [math]::Min(80, $js.Text.Length))
        $css = & $send GET '/assets/primer.css'
        Assert-Equal 200 $css.Code 'Primer のトークン'
        Assert-True ($css.Text -match '--fgColor-default:') 'primer.css の中身'
        Assert-Equal 200 (& $send GET '/assets/octicons.js').Code 'アイコン'
        Assert-Equal 404 (& $send GET '/reports/state.json').Code 'レポートは決めた名前だけ'
        Assert-Equal 200 (& $send POST '/api/shutdown' @{ 'X-Css-Token' = $token } '{}').Code
        Assert-True ($proc.WaitForExit(30000)) '「終了」でサーバーが止まる'
    }
    finally {
        $http.Dispose()
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    }
}
Test-It 'JSON の読み込み: 確かめるだけでは書かない。読み込むと式エディターに出る。書き出しもできる' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-web-import'
    $script:WebShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    $r = Invoke-TApi POST schema-import @{ source = 'file'; json = '{}'; fileName = 'x.json' }
    Assert-True ($r.Status -eq 400 -and $r.Body.error -like '*ステージング*') 'ステージング前は読み込めない'
    $null = Invoke-TApi POST control @{ action = 'start' }
    $dept = New-TFunc 'Join' @((New-TConst '-'), (New-TAttr 'department'), (New-TAttr 'title'))
    $json = New-TSchema -UserMappings (Set-TMapping (Get-TUserMappings) 'Department' $dept) -InetOrgMappings (Set-TMapping (Get-TUserMappings) 'Department' $dept)
    $r = Invoke-TApi POST schema-import @{ source = 'file'; json = $json; fileName = 'edited.json'; apply = $false }
    Assert-Equal '200|False|Department|0' "$($r.Status)|$($r.Body.applied)|$(@($r.Body.changes).Target -join ',')|$(@($r.Body.warnings).Count)"
    Assert-Equal 0 @((Invoke-TApi GET mappings).Body.changes).Count '確かめるだけでは書かない'
    $r = Invoke-TApi POST schema-import @{ source = 'file'; json = $json; fileName = 'edited.json'; apply = $true }
    Assert-Equal '200|True' "$($r.Status)|$($r.Body.applied)"
    $m = (Invoke-TApi GET mappings).Body
    Assert-Equal 'Department|Join("-", [department], [title])' "$(@($m.changes).Target -join ',')|$(($m.rows | Where-Object target -eq 'Department').expression)"
    $e = (Invoke-TApi GET schema-export -Query @{ which = 'proposed' }).Body
    Assert-True ($e.fileName -like 'schema-proposed-*.json' -and $e.json -like '*[title]*') $e.fileName
    Assert-Equal 400 (Invoke-TApi GET schema-export -Query @{ which = 'C:\Windows\win.ini' }).Status
    Assert-Equal 400 (Invoke-TApi POST schema-import @{ source = 'C:\x.json'; apply = $true }).Status
    Assert-Equal 'POST pause' (Get-TCalls) 'Graph には書き込まない'
}
Test-It 'ステージング中にジョブのスキーマが変わったら知らせ、取り込める' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-web-portal'
    $script:WebShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } $w, $snapPath
    $null = Invoke-TApi POST control @{ action = 'start' }
    Assert-True ($null -eq (Invoke-TApi GET mappings).Body.portal) '変わっていなければ知らせない'
    # ポータルで users の object mapping だけを変えた場合（users は最後の object mapping）
    InModule { $s = $script:TG.Schema; $i = $s.LastIndexOf('Trim([department])'); $script:TG.Schema = $s.Substring(0, $i) + 'Trim([company])' + $s.Substring($i + 'Trim([department])'.Length) }
    $script:WebShared.LiveModel = $null
    $m = (Invoke-TApi GET mappings).Body
    Assert-Equal 'False|Department' "$($m.portal.proposedEdited)|$(@($m.portal.changes).Target -join ',')"
    Assert-True ((@($m.portal.warnings) -join ' ') -like '*Coalesce*') '片方の object mapping だけ変わったことを警告する'
    $r = Invoke-TApi POST schema-import @{ source = 'job'; apply = $true }
    Assert-Equal '200|True' "$($r.Status)|$($r.Body.applied)"
    $script:WebShared.LiveModel = $null
    $m = (Invoke-TApi GET mappings).Body
    Assert-True ($null -eq $m.portal) '取り込んだら知らせない'
    $row = $m.rows | Where-Object target -eq 'Department'
    Assert-Equal 'True' "$($row.merged)" '式エディターで「式が 2 つ」と出る'
    Assert-Equal 'POST pause' (Get-TCalls) 'Graph には書き込まない'
}
#endregion

#region 表示の言語
Start-TGroup '表示の言語'
Test-It '言語の指定を ja か en にする。環境変数で既定を決める' {
    InModule {
        Assert-Equal 'ja|ja|en|en|' "$(Resolve-CssLanguage 'ja')|$(Resolve-CssLanguage 'ja-JP')|$(Resolve-CssLanguage 'EN')|$(Resolve-CssLanguage 'en-US')|$(Resolve-CssLanguage 'fr')"
        $saved = $env:CSS_LANGUAGE
        try { $env:CSS_LANGUAGE = 'en'; Assert-Equal 'en' (Get-CssDefaultLanguage) } finally { $env:CSS_LANGUAGE = $saved }
    }
}
Test-It 'Get-CssText は今の言語の文言を返す。英語がなければ日本語' {
    Assert-Equal 'ja' (Get-CssLanguage)
    try {
        Set-CssLanguage en
        Assert-Equal 'Signed in|日本語だけ|' (InModule { "$(Get-CssText 'サインインしました' 'Signed in')|$(Get-CssText '日本語だけ')|$(Get-CssText '' '')" })
        Set-CssLanguage ja
        Assert-Equal 'サインインしました' (InModule { Get-CssText 'サインインしました' 'Signed in' })
    }
    finally { Set-CssLanguage ja }
}
Test-It '言語の関数は Windows PowerShell 5.1 でも読み込める' {
    $ps51 = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $ps51) { Write-Host '      （powershell.exe がないので飛ばします）'; return }
    $i18n = Join-Path $root 'src/CloudSyncStaging/Private/I18n.ps1'
    $out = & $ps51.Source -NoProfile -NonInteractive -Command "`$ErrorActionPreference='Stop'; `$env:CSS_LANGUAGE='en'; . '$i18n'; Get-CssText 'はい' 'Yes'" 2>&1
    Assert-Equal 'Yes' "$out"
}
#endregion

#region サインイン
Start-TGroup 'サインイン'
Test-It 'PKCE のチャレンジは検証子の SHA-256（RFC 7636 の例）' {
    InModule {
        $p = New-CssPkce -Verifier 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'
        Assert-Equal 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM' $p.Challenge
        Assert-True ($p.State.Length -ge 16) 'state は推測できない長さ'
        Assert-True ((New-CssPkce).Verifier -ne (New-CssPkce).Verifier) '検証子は毎回変わる'
    }
}
Test-It 'サインインの URL は S256 とループバックのリダイレクトを送る' {
    InModule {
        $p = New-CssPkce -Verifier 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'
        $u = New-CssAuthorizeUrl -LoginEndpoint 'https://login.microsoftonline.com' -TenantId 'contoso.onmicrosoft.com' -ClientId 'abc' -ScopeText 'https://graph.microsoft.com/User.Read.All offline_access' -RedirectUri 'http://localhost:1234' -Pkce $p
        Assert-True ($u.StartsWith('https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/v2.0/authorize?client_id=abc&response_type=code&')) $u
        Assert-True ($u -like '*redirect_uri=http%3A%2F%2Flocalhost%3A1234&*') 'リダイレクト URI'
        Assert-True ($u -like '*code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256*') 'チャレンジ'
        Assert-True ($u -like '*scope=https%3A%2F%2Fgraph.microsoft.com%2FUser.Read.All%20offline_access&*') 'スコープ'
    }
}
Test-It '応答の state が違う、エラーが返ったときは受け付けない' {
    InModule {
        $q = [System.Web.HttpUtility]::ParseQueryString('code=c1&state=s1')
        Assert-Equal 'c1' (Resolve-CssAuthResponse -Query $q -ExpectedState 's1')['code']
        Assert-Throws { Resolve-CssAuthResponse -Query $q -ExpectedState 'S1' } '*state*'
        $e = [System.Web.HttpUtility]::ParseQueryString('error=access_denied&error_description=AADSTS65004%3A+User+declined&state=s1')
        Assert-Throws { Resolve-CssAuthResponse -Query $e -ExpectedState 's1' } '*access_denied AADSTS65004*'
    }
}
Test-It 'ループバックで、ブラウザーが戻ってきたクエリを受け取る（クエリのない要求は 404）' {
    $auth = Join-Path $root 'src/CloudSyncStaging/Private/Auth.ps1'
    $port = InModule { Get-CssLoopbackPort }
    $job = Start-ThreadJob -ArgumentList $auth, $port -ScriptBlock { param($auth, $port) . $auth; $q = Wait-CssLoopbackRedirect -Port $port -TimeoutSec 20; "$($q['code'])|$($q['state'])" }
    try {
        $deadline = (Get-Date).AddSeconds(10); $first = $null
        while (-not $first -and (Get-Date) -lt $deadline) {
            try { $first = Invoke-WebRequest "http://localhost:$port/favicon.ico" -SkipHttpErrorCheck -TimeoutSec 5 } catch { Start-Sleep -Milliseconds 200 }
        }
        Assert-Equal '404' "$($first.StatusCode)" 'クエリのない要求'
        $r = Invoke-WebRequest "http://localhost:$port/?code=abc&state=xyz" -TimeoutSec 5
        Assert-True ($r.Content -like '*CloudSyncStaging*') '終わったことを知らせる画面'
        Assert-Equal 'no-store' "$($r.Headers['Cache-Control'])"
        Assert-Equal 'abc|xyz' (Receive-Job $job -Wait -AutoRemoveJob)
        $job = $null
    }
    finally { if ($job) { $job | Stop-Job -ErrorAction SilentlyContinue; $job | Remove-Job -Force -ErrorAction SilentlyContinue } }
}
Test-It '準備のスクリプトは構文が通り、サインインの関数を CloudSyncStaging と共有する' {
    $tool = Join-Path $root 'tools/Register-CssApp.ps1'
    $e = $null; $ast = [System.Management.Automation.Language.Parser]::ParseFile($tool, [ref]$null, [ref]$e)
    Assert-Equal '0' "$($e.Count)"
    $text = Get-Content -Raw $tool
    Assert-True ($text -like '*src/CloudSyncStaging/Private/Auth.ps1*') 'Auth.ps1 を読み込む'
    Assert-True ($text -notlike '*Connect-MgGraph*') 'Microsoft Graph PowerShell のモジュールに頼らない'
}
#endregion

#region Windows PowerShell 5.1
Start-TGroup 'Windows PowerShell 5.1'
Test-It 'AD の読み取りのファイルは 5.1 で読み込め、値を変換できる' {
    $ps51 = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $ps51) { Write-Host '      （powershell.exe がないので飛ばします）'; return }
    $reader = Join-Path $root 'src/CloudSyncStaging/Private/AdReader.ps1'
    $cmd = "`$ErrorActionPreference='Stop'; . '$reader'; " +
    "[byte[]]`$g = 1..16; ConvertTo-CssAdValue -Name objectGUID -Value `$g; " +
    "`$sid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-21-1-2-3-1001'); [byte[]]`$b = New-Object byte[] `$sid.BinaryLength; `$sid.GetBinaryForm(`$b, 0); ConvertTo-CssAdValue -Name objectSid -Value `$b; " +
    "ConvertTo-CssAdValue -Name isCriticalSystemObject -Value `$true; ConvertTo-CssAdValue -Name whenChanged -Value ([DateTime]::SpecifyKind([DateTime]'2026-12-18T00:00:00', 'Utc')); `$PSVersionTable.PSVersion.Major"
    $out = & $ps51.Source -NoProfile -NonInteractive -Command $cmd 2>&1
    $lines = @($out | ForEach-Object { "$_" })
    Assert-Equal 'AQIDBAUGBwgJCgsMDQ4PEA==|S-1-5-21-1-2-3-1001|True|2026-12-18T00:00:00.0000000Z|5' ($lines -join '|')
}
Test-It 'スナップショットの書き出しツールは 5.1 で構文が通る' {
    $ps51 = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $ps51) { Write-Host '      （powershell.exe がないので飛ばします）'; return }
    $tool = Join-Path $root 'tools/Export-CssAdSnapshot.ps1'
    $out = & $ps51.Source -NoProfile -NonInteractive -Command "`$e = `$null; `$null = [System.Management.Automation.Language.Parser]::ParseFile('$tool', [ref]`$null, [ref]`$e); `$e.Count" 2>&1
    Assert-Equal '0' "$out"
}
#endregion

# 追加のテスト（tests/Run-Tests.*.ps1）。ここまでの関数（Start-TGroup、Test-It、InModule、Assert-*）と $root、$tmp を使える
foreach ($extra in Get-ChildItem -Path $PSScriptRoot -Filter 'Run-Tests.*.ps1' | Sort-Object Name) { . $extra.FullName }

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "`n合格 $($script:Passed) 件、失敗 $($script:Failed.Count) 件"
foreach ($f in $script:Failed) { Write-Host "  失敗: $f" -ForegroundColor Red }
if ($script:Failed.Count) { exit 1 }
