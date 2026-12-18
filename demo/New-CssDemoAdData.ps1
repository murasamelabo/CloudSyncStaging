<#
.SYNOPSIS
    CloudSyncStaging のデモ用に、検証用の AD に OU とユーザーを作る。本番の AD では使わない。

.DESCRIPTION
    CloudSyncStaging 本体は AD を読むだけで、書き込まない。このスクリプトは、デモの環境を作るための別の道具です。
    ActiveDirectory モジュール（RSAT）が要る。ドメイン コントローラーか、管理用のマシンで実行する。Windows PowerShell 5.1 でも動く。

    作るもの（何度実行しても同じ結果。すでにあるものは作らない、変えない）
      OU「CloudSync Pilot」……… Cloud Sync の構成のスコープにする OU
        cs-user01〜05 ………… 部署、役職、事業所、社員番号、メール、proxyAddresses に値を入れる。
                                cs-user03 は無効のアカウント。cs-user04 の部署は前後に空白がある（Trim の例）。
                                cs-user05 はメールがない（mailNickname を Entra が補う例）
      OU「CloudSync Pilot 2」…… 最初はスコープに入れない OU（スコープを広げる例）
        cs-user06、cs-user07 ……… ふつうのユーザー
        svc-backup ……………… サービス アカウント（スコープフィルターで除く例）

    パスワードはユーザーごとの乱数で、表示も保存もしない（サインインには使わない）。
    作ったユーザーと OU の説明には目印（CloudSyncStaging demo）を入れる。
    -Remove は、目印のあるユーザーを消し、目印のある OU が空になったら消す（目印のないものには触らない）。

.PARAMETER MailDomain
    メールアドレスと proxyAddresses のドメイン。届かないドメインでよい
.PARAMETER Server
    使うドメイン コントローラー。省略すると既定のもの

.EXAMPLE
    .\New-CssDemoAdData.ps1 -WhatIf      # 何を作るかだけを表示する
.EXAMPLE
    .\New-CssDemoAdData.ps1              # 作る（確認を求める）
.EXAMPLE
    .\New-CssDemoAdData.ps1 -Remove      # 後片付け
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$PilotOu = 'CloudSync Pilot',
    [string]$ExtraOu = 'CloudSync Pilot 2',
    [string]$MailDomain = 'contoso.example',
    [string]$Server,
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory -Verbose:$false
if ($Server) { $PSDefaultParameterValues['*-AD*:Server'] = $Server }
$tag = 'CloudSyncStaging demo'

function New-DemoPassword([int]$Length = 32) {
    # 暗号用の乱数で作る。表示も保存もしない
    $sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#%+-=?@_'
    $all = -join $sets
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 4
    $randInt = {
        param([int]$Max)
        $limit = [uint64]4294967296 - ([uint64]4294967296 % [uint64]$Max)
        do { $rng.GetBytes($buf); $n = [uint64][BitConverter]::ToUInt32($buf, 0) } while ($n -ge $limit)
        [int]($n % [uint64]$Max)
    }
    $chars = New-Object 'System.Collections.Generic.List[char]'
    foreach ($s in $sets) { $chars.Add($s[(& $randInt $s.Length)]) }
    while ($chars.Count -lt $Length) { $chars.Add($all[(& $randInt $all.Length)]) }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = & $randInt ($i + 1)
        $t = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $t
    }
    $sec = ConvertTo-SecureString (-join $chars) -AsPlainText -Force
    $chars.Clear()
    $sec
}

$domain = Get-ADDomain
$ous = @(
    @{ Name = $PilotOu; Description = "$tag。Cloud Sync の構成のスコープにする OU" }
    @{ Name = $ExtraOu; Description = "$tag。最初はスコープに入れない OU（スコープを広げる例）" }
)
$users = @(
    @{ Ou = $PilotOu; Sam = 'cs-user01'; Given = 'Taro'; Sn = 'Yamada'; Dept = '営業部'; Title = '主任'; Office = '東京本社'; Emp = 'E1001' }
    @{ Ou = $PilotOu; Sam = 'cs-user02'; Given = 'Hanako'; Sn = 'Suzuki'; Dept = '情報システム部'; Title = '課長'; Office = '大阪支社'; Emp = 'E1002' }
    @{ Ou = $PilotOu; Sam = 'cs-user03'; Given = 'Jiro'; Sn = 'Tanaka'; Dept = '営業部'; Title = ''; Office = '東京本社'; Emp = 'E1003'; Disabled = $true }
    @{ Ou = $PilotOu; Sam = 'cs-user04'; Given = 'Yoko'; Sn = 'Sato'; Dept = ' 経理部 '; Title = '担当'; Office = '名古屋支店'; Emp = 'E1004' }
    @{ Ou = $PilotOu; Sam = 'cs-user05'; Given = 'Ken'; Sn = 'Ito'; Dept = '人事部'; Title = '部長'; Office = '東京本社'; Emp = 'E1005'; NoMail = $true }
    @{ Ou = $ExtraOu; Sam = 'cs-user06'; Given = 'Mika'; Sn = 'Kobayashi'; Dept = '営業部'; Title = '担当'; Office = '福岡支店'; Emp = 'E1006' }
    @{ Ou = $ExtraOu; Sam = 'cs-user07'; Given = 'Daisuke'; Sn = 'Watanabe'; Dept = '情報システム部'; Title = '担当'; Office = '東京本社'; Emp = 'E1007' }
    @{ Ou = $ExtraOu; Sam = 'svc-backup'; Display = 'Backup Service'; Dept = ''; Title = ''; Office = ''; Emp = '' }
)

if ($Remove) {
    foreach ($u in $users) {
        $x = Get-ADUser -Filter "SamAccountName -eq '$($u.Sam)'" -Properties Description
        if (-not $x) { continue }
        if ("$($x.Description)" -notlike "$tag*") { "目印がないので消しません: $($x.DistinguishedName)"; continue }
        if ($PSCmdlet.ShouldProcess($x.DistinguishedName, 'デモのユーザーを削除')) { Remove-ADUser -Identity $x -Confirm:$false; "削除: $($u.Sam)" }
    }
    foreach ($o in $ous) {
        $x = Get-ADOrganizationalUnit -Filter "Name -eq '$($o.Name)'" -SearchBase $domain.DistinguishedName -SearchScope OneLevel -Properties Description
        if (-not $x) { continue }
        if ("$($x.Description)" -notlike "$tag*") { "目印がないので消しません: $($x.DistinguishedName)"; continue }
        $left = @(Get-ADObject -Filter * -SearchBase $x.DistinguishedName -SearchScope OneLevel)
        if ($left.Count) { "中にほかのオブジェクトがあるので消しません: $($x.DistinguishedName)（$($left.Count) 件）"; continue }
        if ($PSCmdlet.ShouldProcess($x.DistinguishedName, 'デモの OU を削除')) {
            Set-ADOrganizationalUnit -Identity $x -ProtectedFromAccidentalDeletion $false
            Remove-ADOrganizationalUnit -Identity $x -Confirm:$false
            "削除: $($x.DistinguishedName)"
        }
    }
    return
}

foreach ($o in $ous) {
    $x = Get-ADOrganizationalUnit -Filter "Name -eq '$($o.Name)'" -SearchBase $domain.DistinguishedName -SearchScope OneLevel
    if ($x) { "あります: $($x.DistinguishedName)"; continue }
    if ($PSCmdlet.ShouldProcess("OU=$($o.Name),$($domain.DistinguishedName)", 'デモの OU を作成')) {
        $x = New-ADOrganizationalUnit -Name $o.Name -Path $domain.DistinguishedName -Description $o.Description -ProtectedFromAccidentalDeletion $true -PassThru
        "作成: $($x.DistinguishedName)"
    }
}
foreach ($u in $users) {
    $sam = $u.Sam
    if (Get-ADUser -Filter "SamAccountName -eq '$sam'") { "あります: $sam"; continue }
    $path = "OU=$($u.Ou),$($domain.DistinguishedName)"
    $display = if ($u.Display) { $u.Display } else { "$($u.Sn) $($u.Given)" }
    $p = @{
        Name                  = $display
        SamAccountName        = $sam
        DisplayName           = $display
        UserPrincipalName     = "$sam@$($domain.DNSRoot)"
        Path                  = $path
        Enabled               = -not $u.Disabled
        ChangePasswordAtLogon = $false
        Company               = 'Contoso'
        Description           = "$tag（New-CssDemoAdData.ps1 で作成。パスワードは乱数で、サインインには使わない）"
    }
    if ($u.Given) { $p.GivenName = $u.Given; $p.Surname = $u.Sn }
    if ($u.Dept) { $p.Department = $u.Dept }
    if ($u.Title) { $p.Title = $u.Title }
    if ($u.Office) { $p.Office = $u.Office }
    if ($u.Emp) { $p.EmployeeID = $u.Emp }
    $other = @{ c = 'JP'; co = 'Japan' }
    if (-not $u.NoMail) {
        $mail = "$sam@$MailDomain"
        $p.EmailAddress = $mail
        $other.proxyAddresses = @("SMTP:$mail", "smtp:$sam@alias.$MailDomain")
    }
    $p.OtherAttributes = $other
    if ($PSCmdlet.ShouldProcess("CN=$display,$path", 'デモのユーザーを作成')) {
        $p.AccountPassword = New-DemoPassword
        New-ADUser @p
        "作成: $sam（$($u.Ou)$(if ($u.Disabled) { '、無効' })）"
    }
}
