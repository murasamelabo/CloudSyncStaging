# Entra Connect Sync の同期規則から、Cloud Sync の移行ルールを作る（ConvertFrom-CssConnectSyncRule）
#
# 読むもの: Synchronization Rules Editor の「Export」が書き出す PowerShell のスクリプト（New-ADSyncRule、Add-ADSyncAttributeFlowMapping、
#   ScopeCondition と JoinCondition の New-Object、Add-ADSyncScopeConditionGroup などを並べたもの）。
#   スクリプトは実行しない。PowerShell の構文木（AST）で読み、引数の文字列と、定数の代入（[int] $x = 88 など）だけを使う。
# 変換するもの: 標準でない（ImmutableTag が空の）有効な規則のうち、AD から受け取る規則（In from AD）と Entra に送る規則（Out to AAD）
#   - 属性の流れ（Direct、Constant、Expression）: Cloud Sync のマッピングの式。優先順位の高い規則から
#     Coalesce(IIF(規則のスコープ, 式, ), 次の規則) と重ね、最後は今の Cloud Sync の式（Connect の標準の規則に当たる）にする
#   - cloudFiltered を True か False にする規則: スコープフィルター（inputFilterGroups）。今のグループごとに、規則から作った条件を足す
# 変換できないもの、動きが違うことがあるものは、理由をつけて結果に出す（Status が NotConverted、Approximate）。

class CssConnectNotConverted : System.Exception { CssConnectNotConverted([string]$Message) : base($Message) {} }

$script:CssCxTrue = '"True"'
$script:CssCxFalse = '"False"'
# 1 つの object mapping のスコープフィルターのグループの数の上限（これを超える変換はしない）
$script:CssCxMaxScopeGroups = 50

function New-CssCxError([string]$Ja, [string]$En) { [CssConnectNotConverted]::new((Get-CssText $Ja $En)) }

#region スクリプトを読む（実行しない）

function Get-CssCxAstValue {
    <# コマンドの引数の AST から値を取り出す。戻り値（hashtable）: Ok、Value、Ref（$x[0]、$x、$x.Member の変数名）、Member、Items（配列の要素ごと）、Text #>
    param($Ast, [hashtable]$Vars)
    if ($Ast -is [System.Management.Automation.Language.CommandExpressionAst]) { return (Get-CssCxAstValue $Ast.Expression $Vars) }
    if ($Ast -is [System.Management.Automation.Language.ParenExpressionAst]) {
        $els = @($Ast.Pipeline.PipelineElements)
        if ($els.Count -eq 1) { return (Get-CssCxAstValue $els[0] $Vars) }
        return @{ Ok = $false; Text = $Ast.Extent.Text }
    }
    if ($Ast -is [System.Management.Automation.Language.ConvertExpressionAst]) { return (Get-CssCxAstValue $Ast.Child $Vars) }
    if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return @{ Ok = $true; Value = $Ast.Value } }
    if ($Ast -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        $text = $Ast.Value
        foreach ($n in $Ast.NestedExpressions) {
            $name = if ($n -is [System.Management.Automation.Language.VariableExpressionAst]) { $n.VariablePath.UserPath } else { $null }
            if (-not $name -or -not $Vars.ContainsKey($name)) { return @{ Ok = $false; Text = $Ast.Extent.Text } }
            $text = $text.Replace($n.Extent.Text, "$($Vars[$name])")
        }
        return @{ Ok = $true; Value = $text }
    }
    if ($Ast -is [System.Management.Automation.Language.ConstantExpressionAst]) { return @{ Ok = $true; Value = $Ast.Value } }
    if ($Ast -is [System.Management.Automation.Language.UnaryExpressionAst] -and "$($Ast.TokenKind)" -eq 'Minus') {
        $v = Get-CssCxAstValue $Ast.Child $Vars
        if ($v.Ok -and $v.Value -is [ValueType]) { return @{ Ok = $true; Value = -$v.Value } }
        return @{ Ok = $false; Text = $Ast.Extent.Text }
    }
    if ($Ast -is [System.Management.Automation.Language.VariableExpressionAst]) {
        $name = $Ast.VariablePath.UserPath
        if ($name -eq 'true') { return @{ Ok = $true; Value = $true } }
        if ($name -eq 'false') { return @{ Ok = $true; Value = $false } }
        if ($name -eq 'null') { return @{ Ok = $true; Value = $null } }
        if ($Vars.ContainsKey($name)) { return @{ Ok = $true; Value = $Vars[$name]; Ref = $name } }
        return @{ Ok = $false; Ref = $name; Text = $Ast.Extent.Text }
    }
    if ($Ast -is [System.Management.Automation.Language.IndexExpressionAst] -and $Ast.Target -is [System.Management.Automation.Language.VariableExpressionAst]) {
        return @{ Ok = $false; Ref = $Ast.Target.VariablePath.UserPath; Text = $Ast.Extent.Text }
    }
    if ($Ast -is [System.Management.Automation.Language.MemberExpressionAst] -and $Ast.Expression -is [System.Management.Automation.Language.VariableExpressionAst]) {
        return @{ Ok = $false; Ref = $Ast.Expression.VariablePath.UserPath; Member = "$($Ast.Member.Extent.Text)"; Text = $Ast.Extent.Text }
    }
    if ($Ast -is [System.Management.Automation.Language.ArrayLiteralAst]) { return (Get-CssCxAstArray @($Ast.Elements) $Vars) }
    if ($Ast -is [System.Management.Automation.Language.ArrayExpressionAst]) {
        $els = [System.Collections.Generic.List[object]]::new()
        foreach ($s in $Ast.SubExpression.Statements) {
            if ($s -isnot [System.Management.Automation.Language.PipelineAst] -or $s.PipelineElements.Count -ne 1 -or
                $s.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandExpressionAst]) { return @{ Ok = $false; Text = $Ast.Extent.Text } }
            $e = $s.PipelineElements[0].Expression
            if ($e -is [System.Management.Automation.Language.ArrayLiteralAst]) { foreach ($x in $e.Elements) { $els.Add($x) } } else { $els.Add($e) }
        }
        return (Get-CssCxAstArray $els.ToArray() $Vars)
    }
    @{ Ok = $false; Text = $Ast.Extent.Text }
}

function Get-CssCxAstArray {
    param([object[]]$Elements, [hashtable]$Vars)
    $items = @(foreach ($e in $Elements) { Get-CssCxAstValue $e $Vars })
    $ok = @($items | Where-Object { -not $_.Ok }).Count -eq 0
    @{ Ok = $ok; Value = @($items | ForEach-Object { $_.Value }); Items = $items; IsArray = $true }
}

function Get-CssCxCommandParameter {
    <# コマンドの名前付きの引数を、名前（大文字小文字を区別しない）→ 値（Get-CssCxAstValue の結果）の表にする #>
    param([System.Management.Automation.Language.CommandAst]$Command, [hashtable]$Vars)
    $p = @{}
    $els = $Command.CommandElements
    for ($i = 1; $i -lt $els.Count; $i++) {
        $e = $els[$i]
        if ($e -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
        if ($e.Argument) { $p[$e.ParameterName] = Get-CssCxAstValue $e.Argument $Vars }
        elseif ($i + 1 -lt $els.Count -and $els[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) { $p[$e.ParameterName] = Get-CssCxAstValue $els[$i + 1] $Vars; $i++ }
        else { $p[$e.ParameterName] = @{ Ok = $true; Value = $true; Switch = $true } }
    }
    $p
}

function Get-CssCxParameterText {
    param([hashtable]$P, [string]$Name)
    if (-not $P.ContainsKey($Name) -or -not $P[$Name].Ok -or $null -eq $P[$Name].Value) { return $null }
    "$($P[$Name].Value)"
}

function Test-CssCxSwitch {
    param([hashtable]$P, [string]$Name)
    [bool]($P.ContainsKey($Name) -and $P[$Name].Ok -and $P[$Name].Value -eq $true)
}

function Resolve-CssCxRuleReference {
    <# -SynchronizationRule $syncRule[0] が指す規則 #>
    param([hashtable]$P, [hashtable]$Objects)
    if (-not $P.ContainsKey('SynchronizationRule')) { return $null }
    $ref = $P['SynchronizationRule'].Ref
    if (-not $ref -or -not $Objects.ContainsKey($ref)) { return $null }
    $o = $Objects[$ref]
    if ($o -is [pscustomobject] -and $o.PSObject.Properties['Flows']) { return $o }
    $null
}

function Read-CssConnectRuleFile {
    <#
    .SYNOPSIS
        Synchronization Rules Editor が書き出したスクリプトを、実行せずに構文木で読み、同期規則の一覧にする。
        戻り値: Rules（規則ごとの Name、Direction、Precedence、Flows、ScopeGroups、JoinGroups など）、Notes（ファイル全体の注記）
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
        # 画面で選んだファイルの中身（ディスクには書かない）
        [Parameter(Mandatory, ParameterSetName = 'Text')][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory, ParameterSetName = 'Text')][string]$Name
    )
    $tokens = $null; $errors = $null
    if ($PSCmdlet.ParameterSetName -eq 'Text') {
        $full = $Name
        $leaf = $Name
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, $Name, [ref]$tokens, [ref]$errors)
    }
    else {
        $full = (Resolve-Path -LiteralPath $Path).ProviderPath
        $leaf = Split-Path $full -Leaf
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$tokens, [ref]$errors)
    }
    $notes = [System.Collections.Generic.List[string]]::new()
    foreach ($e in @($errors | Select-Object -First 3)) {
        $notes.Add((Get-CssText "$leaf の $($e.Extent.StartLineNumber) 行目を PowerShell の構文として読めません: $($e.Message)" "Cannot read line $($e.Extent.StartLineNumber) of $leaf as PowerShell: $($e.Message)"))
    }
    $vars = @{}
    $objects = @{}
    $assigned = [System.Collections.Generic.Dictionary[object, string]]::new()
    $unknown = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $rules = [System.Collections.Generic.List[object]]::new()
    $ignored = @('Import-Module', 'Add-ADSyncRule', 'Get-ADSyncRule', 'Write-Host', 'Write-Output', 'Write-Verbose', 'Out-Null', 'Where-Object', 'Select-Object', 'ForEach-Object')
    $nodes = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -or $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) |
            Sort-Object { $_.Extent.StartOffset })
    foreach ($n in $nodes) {
        if ($n -is [System.Management.Automation.Language.AssignmentStatementAst]) {
            $left = $n.Left
            if ($left -is [System.Management.Automation.Language.ConvertExpressionAst]) { $left = $left.Child }
            if ($left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            $name = $left.VariablePath.UserPath
            $right = $n.Right
            if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) {
                $v = Get-CssCxAstValue $right.Expression $vars
                if ($v.Ok) { $vars[$name] = $v.Value }
                elseif ($v.Ref -and $objects.ContainsKey($v.Ref)) { $objects[$name] = $objects[$v.Ref] }
            }
            elseif ($right -is [System.Management.Automation.Language.PipelineAst] -and $right.PipelineElements.Count -ge 1 -and
                $right.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]) {
                $assigned[$right.PipelineElements[0]] = $name
            }
            continue
        }
        $cmd = "$($n.GetCommandName())"
        if (-not $cmd) { continue }
        $p = Get-CssCxCommandParameter $n $vars
        $line = $n.Extent.StartLineNumber
        $obj = $null
        if ($cmd -ieq 'New-ADSyncRule') {
            $prec = $null
            if ($p.ContainsKey('Precedence') -and $p['Precedence'].Ok) { $x = 0; if ([int]::TryParse("$($p['Precedence'].Value)", [ref]$x)) { $prec = $x } }
            $conn = $null; $hint = $null
            if ($p.ContainsKey('Connector')) {
                $c = $p['Connector']
                if ($c.Ok) { $conn = "$($c.Value)" }
                elseif ($c.Ref -and $objects.ContainsKey($c.Ref) -and $objects[$c.Ref] -is [hashtable] -and $objects[$c.Ref].Kind -eq 'Connector') {
                    $conn = $objects[$c.Ref].Identifier; $hint = "$($c.Ref) $($objects[$c.Ref].Name)"
                }
                elseif ($c.Ref) { $hint = $c.Ref }
            }
            $obj = [pscustomobject]@{
                File             = $full
                FileName         = $leaf
                Line             = $line
                Name             = Get-CssCxParameterText $p 'Name'
                Identifier       = Get-CssCxParameterText $p 'Identifier'
                Direction        = Get-CssCxParameterText $p 'Direction'
                Precedence       = $prec
                PrecedenceText   = if ($p.ContainsKey('Precedence')) { if ($p['Precedence'].Ok) { "$($p['Precedence'].Value)" } else { $p['Precedence'].Text } } else { $null }
                SourceObjectType = Get-CssCxParameterText $p 'SourceObjectType'
                TargetObjectType = Get-CssCxParameterText $p 'TargetObjectType'
                LinkType         = Get-CssCxParameterText $p 'LinkType'
                ImmutableTag     = Get-CssCxParameterText $p 'ImmutableTag'
                Disabled         = Test-CssCxSwitch $p 'Disabled'
                Connector        = $conn
                ConnectorHint    = $hint
                Flows            = [System.Collections.Generic.List[object]]::new()
                ScopeGroups      = [System.Collections.Generic.List[object]]::new()
                JoinGroups       = [System.Collections.Generic.List[object]]::new()
                Notes            = [System.Collections.Generic.List[string]]::new()
                Added            = $false
            }
            $rules.Add($obj)
        }
        elseif ($cmd -ieq 'Get-ADSyncConnector') {
            $obj = @{ Kind = 'Connector'; Name = Get-CssCxParameterText $p 'Name'; Identifier = Get-CssCxParameterText $p 'Identifier' }
        }
        elseif ($cmd -ieq 'Add-ADSyncAttributeFlowMapping') {
            $obj = Resolve-CssCxRuleReference $p $objects
            if (-not $obj) { $notes.Add((Get-CssText "$leaf の $line 行目: どの規則の属性の流れか分かりません（読みません）" "Line $line of ${leaf}: cannot tell which rule this attribute flow belongs to (skipped)")) }
            else {
                # if の結果を代入すると、要素が 1 つの配列は文字列になる（-Source @('title') の [0] が 't' になる）ので、@() で包む
                $src = @(if ($p.ContainsKey('Source') -and $p['Source'].Ok -and $null -ne $p['Source'].Value) { @($p['Source'].Value) | ForEach-Object { "$_" } })
                $obj.Flows.Add([pscustomobject]@{
                        Destination    = Get-CssCxParameterText $p 'Destination'
                        Source         = $src
                        FlowType       = Get-CssCxParameterText $p 'FlowType'
                        ValueMergeType = Get-CssCxParameterText $p 'ValueMergeType'
                        Expression     = Get-CssCxParameterText $p 'Expression'
                        ExpressionText = if ($p.ContainsKey('Expression') -and -not $p['Expression'].Ok) { $p['Expression'].Text } else { $null }
                        ExecuteOnce    = Test-CssCxSwitch $p 'ExecuteOnce'
                        Line           = $line
                    })
            }
        }
        elseif ($cmd -ieq 'New-Object') {
            $type = "$(Get-CssCxParameterText $p 'TypeName')"
            $list = $null
            if ($p.ContainsKey('ArgumentList') -and $p['ArgumentList'].Ok) { $list = @($p['ArgumentList'].Value) }
            if ($type -like '*ScopeCondition' -or $type -like '*JoinCondition') {
                if (-not $list -or $list.Count -lt 2) { $notes.Add((Get-CssText "$leaf の $line 行目: 条件の引数を読めません（読みません）" "Line $line of ${leaf}: cannot read the arguments of the condition (skipped)")) }
                elseif ($type -like '*ScopeCondition') { $obj = @{ Kind = 'Scope'; Attribute = "$($list[0])"; Value = "$($list[1])"; Operator = "$(if ($list.Count -ge 3) { $list[2] })" } }
                else { $obj = @{ Kind = 'Join'; CSAttribute = "$($list[0])"; MVAttribute = "$($list[1])"; CaseSensitive = $(if ($list.Count -ge 3) { $list[2] }) } }
            }
        }
        elseif ($cmd -ieq 'Add-ADSyncScopeConditionGroup' -or $cmd -ieq 'Add-ADSyncJoinConditionGroup') {
            $obj = Resolve-CssCxRuleReference $p $objects
            $isScope = $cmd -ieq 'Add-ADSyncScopeConditionGroup'
            $param = if ($isScope) { 'ScopeConditions' } else { 'JoinConditions' }
            if (-not $obj -or -not $p.ContainsKey($param)) { $notes.Add((Get-CssText "$leaf の $line 行目: どの規則の条件か分かりません（読みません）" "Line $line of ${leaf}: cannot tell which rule these conditions belong to (skipped)")) }
            else {
                $v = $p[$param]
                $parts = @(if ($v.IsArray) { $v.Items } else { , $v })
                $want = if ($isScope) { 'Scope' } else { 'Join' }
                $conds = @(foreach ($it in $parts) { if ($it.Ref -and $objects.ContainsKey($it.Ref) -and $objects[$it.Ref] -is [hashtable] -and $objects[$it.Ref].Kind -eq $want) { $objects[$it.Ref] } })
                if ($conds.Count -ne $parts.Count) {
                    $notes.Add((Get-CssText "$leaf の $line 行目: 読めない条件があります（読めた $($conds.Count) 個だけを使います）" "Line $line of ${leaf}: some conditions cannot be read (only the $($conds.Count) read are used)"))
                }
                if ($isScope) { $obj.ScopeGroups.Add($conds) } else { $obj.JoinGroups.Add($conds) }
            }
        }
        elseif ($cmd -ieq 'Add-ADSyncRule') {
            $r = Resolve-CssCxRuleReference $p $objects
            if ($r) { $r.Added = $true }
        }
        elseif ($ignored -notcontains $cmd -and $cmd -like '*ADSync*') { $null = $unknown.Add($cmd) }
        $outs = [System.Collections.Generic.List[string]]::new()
        $ov = Get-CssCxParameterText $p 'OutVariable'
        if ($ov) { $outs.Add($ov.TrimStart('+')) }
        if ($assigned.ContainsKey($n)) { $outs.Add($assigned[$n]) }
        if ($null -ne $obj) { foreach ($o in $outs) { $objects[$o] = $obj } }
    }
    foreach ($u in $unknown) { $notes.Add((Get-CssText "$leaf のコマンド $u は読みません" "The command $u in $leaf is not read")) }
    [pscustomobject]@{ Path = $full; Rules = $rules.ToArray(); Notes = $notes.ToArray() }
}

#endregion

#region Connect の式を読む

$script:CssCxOperators = @('&&', '||', '<=', '>=', '<>', '=', '<', '>', '&', '+', '-', '*')

function ConvertFrom-CssConnectExpression {
    <# Connect の式（演算子はすべて同じ優先度で左から。Learn の関数リファレンス）を構文木にする。読めなければ CssConnectNotConverted #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Expression)
    $st = @{ S = $Expression; I = 0 }
    $node = Read-CssCxExpression $st
    Skip-CssCxSpace $st
    if ($st.I -lt $st.S.Length) {
        $rest = $st.S.Substring($st.I)
        throw (New-CssCxError "式の $($st.I + 1) 文字目から先を読めません: $rest" "Cannot read the expression from character $($st.I + 1): $rest")
    }
    $node
}

function Skip-CssCxSpace($st) { while ($st.I -lt $st.S.Length -and [char]::IsWhiteSpace($st.S[$st.I])) { $st.I++ } }

function Read-CssCxExpression($st) {
    $left = Read-CssCxUnary $st
    while ($true) {
        Skip-CssCxSpace $st
        $op = $null
        foreach ($o in $script:CssCxOperators) {
            if ($st.I + $o.Length -le $st.S.Length -and $st.S.Substring($st.I, $o.Length) -eq $o) { $op = $o; break }
        }
        if (-not $op) { break }
        $st.I += $op.Length
        $right = Read-CssCxUnary $st
        $left = @{ K = 'bin'; Op = $op; L = $left; R = $right }
    }
    $left
}

function Read-CssCxUnary($st) {
    Skip-CssCxSpace $st
    if ($st.I + 1 -lt $st.S.Length -and $st.S[$st.I] -eq '-' -and [char]::IsDigit($st.S[$st.I + 1])) {
        $st.I++
        $n = Read-CssCxPrimary $st
        return @{ K = 'num'; V = '-' + $n.V }
    }
    Read-CssCxPrimary $st
}

function Read-CssCxPrimary($st) {
    Skip-CssCxSpace $st
    $s = $st.S
    $i = $st.I
    if ($i -ge $s.Length) { throw (New-CssCxError '式が途中で終わっています' 'The expression ends too early') }
    $c = $s[$i]
    if ($c -eq '(') {
        $st.I++
        $e = Read-CssCxExpression $st
        Skip-CssCxSpace $st
        if ($st.I -ge $s.Length -or $s[$st.I] -ne ')') { throw (New-CssCxError '閉じかっこがありません' 'A closing parenthesis is missing') }
        $st.I++
        return $e
    }
    if ($c -eq '"') {
        # 文字列の中の "" は 1 つの "（VBA と同じ）
        $sb = [System.Text.StringBuilder]::new()
        $i++
        while ($true) {
            if ($i -ge $s.Length) { throw (New-CssCxError '文字列の終わりの " がありません' 'A string has no closing "') }
            if ($s[$i] -eq '"') {
                if ($i + 1 -lt $s.Length -and $s[$i + 1] -eq '"') { $null = $sb.Append('"'); $i += 2; continue }
                $i++
                break
            }
            $null = $sb.Append($s[$i])
            $i++
        }
        $st.I = $i
        return @{ K = 'str'; V = $sb.ToString() }
    }
    if ($c -eq '[') {
        $end = $s.IndexOf(']', $i)
        if ($end -lt 0) { throw (New-CssCxError '属性の名前の ] がありません' 'An attribute name has no closing ]') }
        $st.I = $end + 1
        return @{ K = 'attr'; N = $s.Substring($i + 1, $end - $i - 1).Trim() }
    }
    if ($c -eq '%') {
        $end = $s.IndexOf('%', $i + 1)
        if ($end -lt 0) { throw (New-CssCxError '変数の終わりの % がありません' 'A variable has no closing %') }
        $st.I = $end + 1
        return @{ K = 'param'; N = $s.Substring($i + 1, $end - $i - 1) }
    }
    if ($c -eq '&' -and $i + 2 -lt $s.Length -and ($s[$i + 1] -eq 'H' -or $s[$i + 1] -eq 'h') -and [Uri]::IsHexDigit($s[$i + 2])) {
        $j = $i + 2
        while ($j -lt $s.Length -and [Uri]::IsHexDigit($s[$j])) { $j++ }
        $hex = $s.Substring($i + 2, $j - $i - 2)
        $st.I = $j
        $value = [System.Numerics.BigInteger]::Parse('0' + $hex, [System.Globalization.NumberStyles]::HexNumber)
        return @{ K = 'num'; V = $value.ToString(); Hex = "&H$hex" }
    }
    if ([char]::IsDigit($c)) {
        $j = $i
        while ($j -lt $s.Length -and ([char]::IsDigit($s[$j]) -or $s[$j] -eq '.')) { $j++ }
        $st.I = $j
        return @{ K = 'num'; V = $s.Substring($i, $j - $i) }
    }
    if ($c -eq '$' -or [char]::IsLetter($c) -or $c -eq '_') {
        $j = $i + 1
        while ($j -lt $s.Length -and ([char]::IsLetterOrDigit($s[$j]) -or $s[$j] -eq '_')) { $j++ }
        $name = $s.Substring($i, $j - $i)
        $st.I = $j
        if ($c -eq '$') { return @{ K = 'var'; N = $name } }
        Skip-CssCxSpace $st
        if ($st.I -lt $s.Length -and $s[$st.I] -eq '(') {
            $st.I++
            $list = [System.Collections.Generic.List[object]]::new()
            Skip-CssCxSpace $st
            if ($st.I -lt $s.Length -and $s[$st.I] -eq ')') { $st.I++ }
            else {
                while ($true) {
                    Skip-CssCxSpace $st
                    if ($st.I -lt $s.Length -and ($s[$st.I] -eq ',' -or $s[$st.I] -eq ')')) { throw (New-CssCxError "$name の引数に空のものがあります" "$name has an empty argument") }
                    $list.Add((Read-CssCxExpression $st))
                    Skip-CssCxSpace $st
                    if ($st.I -ge $s.Length) { throw (New-CssCxError "$name の閉じかっこがありません" "The closing parenthesis of $name is missing") }
                    if ($s[$st.I] -eq ',') { $st.I++; continue }
                    if ($s[$st.I] -eq ')') { $st.I++; break }
                    throw (New-CssCxError "$name の引数の後ろを読めません" "Cannot read what follows an argument of $name")
                }
            }
            return @{ K = 'call'; N = $name; A = $list.ToArray() }
        }
        return @{ K = 'ident'; N = $name }
    }
    throw (New-CssCxError "式の $($i + 1) 文字目（$c）を読めません" "Cannot read character $($i + 1) ($c) of the expression")
}

#endregion

#region Cloud Sync の式にする

function New-CssCxContext {
    <# 式を変換するときの状態。Mode: In（AD の属性を読む受信の規則）、Out（メタバースの属性を読む送信の規則） #>
    param([string]$Mode, $AdAttributes, [hashtable]$MvSubstitute = @{}, [hashtable]$MvChanged = @{}, [string]$Kind = 'User')
    @{
        Mode         = $Mode
        Kind         = $Kind
        AdAttributes = $AdAttributes
        MvSubstitute = $MvSubstitute
        MvChanged    = $MvChanged
        Notes        = [System.Collections.Generic.List[string]]::new()
        Fall         = $false
        Auth         = $false
        Multi        = $false
        LastMulti    = $false
    }
}

function Add-CssCxNote($Ctx, [string]$Ja, [string]$En) {
    $t = Get-CssText $Ja $En
    if (-not $Ctx.Notes.Contains($t)) { $Ctx.Notes.Add($t) }
}

function ConvertTo-CssCxString([string]$Value) { '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"' }

function Resolve-CssCxAttribute {
    <# Connect の式の属性を、Cloud Sync の式（多くは [AD の属性]）にする #>
    param([string]$Name, $Ctx)
    $Ctx.LastMulti = $false
    $key = $Name.ToLowerInvariant()
    if ($Ctx.Mode -eq 'Out') {
        if ($Ctx.MvSubstitute.ContainsKey($key)) {
            Add-CssCxNote $Ctx "メタバースの属性 $Name は、それを作る受信の規則の式に置き換えました" "The metaverse attribute $Name was replaced with the expression of the inbound rule that sets it"
            return $Ctx.MvSubstitute[$key]
        }
        switch ($key) {
            'domainfqdn' { return '%DomainFQDN%' }
            'domainnetbios' { return '%DomainNetBios%' }
            'objectsidstring' { return 'StringFromSID([objectSid])' }
            { $_ -in 'sourceanchor', 'sourceanchorbinary', 'cloudanchor', 'cloudfiltered' } {
                throw (New-CssCxError "メタバースの属性 $Name に当たるものが Cloud Sync の式にありません" "Cloud Sync expressions have nothing equivalent to the metaverse attribute $Name")
            }
        }
        $adKey = if ($key -eq 'accountname') { 'samaccountname' } else { $key }
        $a = $null
        if (-not $Ctx.AdAttributes.TryGetValue($adKey, [ref]$a)) {
            throw (New-CssCxError "メタバースの属性 $Name に当たる AD の属性がスキーマにありません" "The schema has no AD attribute that corresponds to the metaverse attribute $Name")
        }
        Add-CssCxNote $Ctx 'メタバースの属性は、同じ名前の AD の属性として読みます（Connect の受信の規則で変えた値にはなりません）' 'Metaverse attributes are read as the AD attributes with the same names (values changed by Connect inbound rules are not used)'
        if ($Ctx.MvChanged.ContainsKey($key)) {
            Add-CssCxNote $Ctx "メタバースの属性 $Name は、変換したほかの受信の規則も変えています。その値は使いません" "The metaverse attribute $Name is also changed by another converted inbound rule. That value is not used"
        }
        if ($a.Multivalued) { $Ctx.Multi = $true; $Ctx.LastMulti = $true }
        return "[$($a.Name)]"
    }
    if ($key -eq 'dn') {
        Add-CssCxNote $Ctx 'コネクタスペースの dn は、AD の distinguishedName として読みます' 'The connector space dn is read as the AD distinguishedName'
        $key = 'distinguishedname'
    }
    $attr = $null
    if ($Ctx.AdAttributes.TryGetValue($key, [ref]$attr)) {
        if ($attr.Multivalued) { $Ctx.Multi = $true; $Ctx.LastMulti = $true }
        return "[$($attr.Name)]"
    }
    Add-CssCxNote $Ctx "AD の属性 $Name は、スキーマの AD の属性の一覧にありません（同期ジョブがこの属性を読まないことがあります）" "The AD attribute $Name is not in the list of AD attributes in the schema (the sync job might not read it)"
    "[$Name]"
}

function Get-CssCxNodeAttribute {
    <# 構文木の中の属性の名前（重ねない） #>
    param([object[]]$Nodes)
    $names = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[object]]::new()
    foreach ($n in $Nodes) { if ($n) { $stack.Push($n) } }
    while ($stack.Count) {
        $n = $stack.Pop()
        switch ($n.K) {
            'attr' { if (-not $names.Contains($n.N)) { $names.Add($n.N) } }
            'bin' { $stack.Push($n.R); $stack.Push($n.L) }
            'call' { foreach ($a in @($n.A)) { $stack.Push($a) } }
        }
    }
    , $names.ToArray()
}

# 条件（IIF の最初の引数）は @{ C = 式; Neg = 逆か; Const = $true / $false / $null } で持つ
function New-CssCxCond([string]$C, [bool]$Neg = $false) { @{ C = $C; Neg = $Neg; Const = $null } }
function New-CssCxConstCond([bool]$Value) { @{ C = $null; Neg = $false; Const = $Value } }
function New-CssCxTextCond([string]$BoolText) { New-CssCxCond "$BoolText=$script:CssCxTrue" }

function Format-CssCxIif($Cond, [string]$T, [string]$F) {
    if ($Cond.Const -eq $true) { return $T }
    if ($Cond.Const -eq $false) { return $F }
    if ($Cond.Neg) { return "IIF($($Cond.C), $F, $T)" }
    "IIF($($Cond.C), $T, $F)"
}

function ConvertTo-CssCxBoolText($Cond) { Format-CssCxIif $Cond $script:CssCxTrue $script:CssCxFalse }

function Join-CssCxCondAnd($A, $B) {
    if ($A.Const -eq $false -or $B.Const -eq $false) { return (New-CssCxConstCond $false) }
    if ($A.Const -eq $true) { return $B }
    if ($B.Const -eq $true) { return $A }
    if ($A.C -ceq $B.C -and $A.Neg -eq $B.Neg) { return $A }
    New-CssCxTextCond (Format-CssCxIif $A (ConvertTo-CssCxBoolText $B) $script:CssCxFalse)
}

function Join-CssCxCondOr($A, $B) {
    if ($A.Const -eq $true -or $B.Const -eq $true) { return (New-CssCxConstCond $true) }
    if ($A.Const -eq $false) { return $B }
    if ($B.Const -eq $false) { return $A }
    New-CssCxTextCond (Format-CssCxIif $A $script:CssCxTrue (ConvertTo-CssCxBoolText $B))
}

function Get-CssCxCondNot($A) {
    if ($null -ne $A.Const) { return (New-CssCxConstCond (-not $A.Const)) }
    @{ C = $A.C; Neg = -not $A.Neg; Const = $null }
}

function ConvertTo-CssCxGuarded([string]$Inner, [string[]]$Attributes, [string]$Missing) {
    <# 属性に値がないときは $Missing にする（Cloud Sync の IIF は、条件に値がないと値なしを返すため） #>
    $t = $Inner
    for ($k = $Attributes.Count - 1; $k -ge 0; $k--) { $t = "IIF(IsPresent($($Attributes[$k])), $t, $Missing)" }
    $t
}

function ConvertTo-CssCxValue {
    <# Connect の式の構文木を、Cloud Sync の式の文字列にする。NULL など（値なし）は $null #>
    param($Node, $Ctx)
    switch ($Node.K) {
        'attr' { return (Resolve-CssCxAttribute $Node.N $Ctx) }
        'str' { return (ConvertTo-CssCxString $Node.V) }
        'num' { return $Node.V }
        'param' {
            switch ($Node.N.ToLowerInvariant()) {
                'domain.fqdn' { return '%DomainFQDN%' }
                'domain.netbios' { return '%DomainNetBios%' }
            }
            throw (New-CssCxError "変数 %$($Node.N)% は Cloud Sync にありません（使えるのは %DomainFQDN% と %DomainNetBios%）" "The variable %$($Node.N)% does not exist in Cloud Sync (only %DomainFQDN% and %DomainNetBios% are available)")
        }
        'ident' {
            switch ($Node.N.ToLowerInvariant()) {
                'true' { return $script:CssCxTrue }
                'false' { return $script:CssCxFalse }
                { $_ -in 'null', 'nothing', 'ignorethisflow' } {
                    $Ctx.Fall = $true
                    if ($_ -eq 'ignorethisflow') {
                        Add-CssCxNote $Ctx 'IgnoreThisFlow は値なしとして変換しました（Connect では今の値を消さずに残します）' 'IgnoreThisFlow was converted as no value (Connect keeps the existing value)'
                    }
                    return $null
                }
                'authoritativenull' {
                    $Ctx.Auth = $true
                    Add-CssCxNote $Ctx 'AuthoritativeNull は、値なしとし、ほかの規則の値も使わないように変換しました' 'AuthoritativeNull was converted as no value, without falling back to the values of other rules'
                    return $null
                }
                'crlf' { throw (New-CssCxError 'CRLF（改行）は Cloud Sync の式で書けません' 'CRLF (a line break) cannot be written in Cloud Sync expressions') }
            }
            throw (New-CssCxError "名前 $($Node.N) は Cloud Sync の式にありません" "The name $($Node.N) does not exist in Cloud Sync expressions")
        }
        'var' { throw (New-CssCxError "変数 $($Node.N)（Select、Where、With で使うもの）は Cloud Sync の式にありません" "The variable $($Node.N) (used with Select, Where, and With) does not exist in Cloud Sync expressions") }
        'bin' { return (ConvertTo-CssCxBinaryValue $Node $Ctx) }
        'call' { return (ConvertTo-CssCxCall $Node $Ctx) }
    }
    throw (New-CssCxError '式を変換できません' 'Cannot convert the expression')
}

function ConvertTo-CssCxRequired($Node, $Ctx) {
    $v = ConvertTo-CssCxValue $Node $Ctx
    if ($null -eq $v) { throw (New-CssCxError 'NULL（値なし）は、IIF と Switch が返す値のところでだけ変換できます' 'NULL (no value) can be converted only as a value that IIF or Switch returns') }
    $v
}

function ConvertTo-CssCxBranch($Node, $Ctx) {
    $v = ConvertTo-CssCxValue $Node $Ctx
    if ($null -eq $v) { return '' }
    $v
}

function Add-CssCxConcatPart($Node, [System.Collections.Generic.List[object]]$List) {
    if ($Node.K -eq 'bin' -and $Node.Op -eq '&') { Add-CssCxConcatPart $Node.L $List; Add-CssCxConcatPart $Node.R $List; return }
    $List.Add($Node)
}

function ConvertTo-CssCxBinaryValue($Node, $Ctx) {
    $op = $Node.Op
    if ($op -eq '&') {
        $parts = [System.Collections.Generic.List[object]]::new()
        Add-CssCxConcatPart $Node $parts
        $multi = $false
        $texts = @(foreach ($p in $parts) {
                ConvertTo-CssCxRequired $p $Ctx
                if ($p.K -eq 'attr' -and $Ctx.LastMulti) { $multi = $true }
            })
        Add-CssCxNote $Ctx '& のつなぎは Join("", …) にしました。値のない部分と空の文字列は飛ばします' '& was converted to Join("", …), which skips parts that have no value and empty strings'
        if ($multi) { Add-CssCxNote $Ctx '複数値の属性をつなぐと、Join はすべての値をつなぎます' 'When a multi-valued attribute is joined, Join joins all of its values' }
        return ('Join("", ' + ($texts -join ', ') + ')')
    }
    if ($op -in '=', '<>', '<', '>', '<=', '>=', '&&', '||') { return (ConvertTo-CssCxBoolText (ConvertTo-CssCxCondition $Node $Ctx)) }
    throw (New-CssCxError "算術の演算子 $op は Cloud Sync の式にありません" "The arithmetic operator $op does not exist in Cloud Sync expressions")
}

function ConvertTo-CssCxComparison($Node, $Ctx) {
    $l = ConvertTo-CssCxRequired $Node.L $Ctx
    $r = ConvertTo-CssCxRequired $Node.R $Ctx
    $op = $Node.Op
    $neg = $false
    if ($op -eq '>=') { $op = '<'; $neg = $true }
    elseif ($op -eq '<=') { $op = '>'; $neg = $true }
    if ($op -in '=', '<>') {
        Add-CssCxNote $Ctx 'Cloud Sync の = と <> は、大文字と小文字を区別しません' 'In Cloud Sync, = and <> do not distinguish uppercase from lowercase'
    }
    else {
        Add-CssCxNote $Ctx 'Cloud Sync の > と < は、両方が数のときだけ数として比べます' 'In Cloud Sync, > and < compare as numbers only when both sides are numbers'
    }
    $attrs = @(foreach ($a in (Get-CssCxNodeAttribute @($Node.L, $Node.R))) { Resolve-CssCxAttribute $a $Ctx })
    $core = New-CssCxCond "$l$op$r" $neg
    if ($attrs.Count -eq 0) { return $core }
    Add-CssCxNote $Ctx '比べる属性に値がないときは、条件が成り立たないものとしました' 'When an attribute being compared has no value, the condition is treated as false'
    New-CssCxTextCond (ConvertTo-CssCxGuarded (ConvertTo-CssCxBoolText $core) $attrs $script:CssCxFalse)
}

function Test-CssCxConditionNode($Node) {
    <# 真偽を表す形の式か（比較、AND と OR、True と False、Not、IsBitSet、IsPresent など、CBool） #>
    if ($Node.K -eq 'bin') { return ($Node.Op -in '&&', '||', '=', '<>', '<', '>', '<=', '>=') }
    if ($Node.K -eq 'ident') { return ($Node.N -ieq 'true' -or $Node.N -ieq 'false') }
    if ($Node.K -eq 'call') { return ($Node.N.ToLowerInvariant() -in 'not', 'cbool', 'isbitset', 'ispresent', 'isnull', 'isnullorempty', 'isstring') }
    $false
}

function ConvertTo-CssCxCBoolValue($Node, $Ctx) {
    <# 値を受け取る CBool を、Cloud Sync の CBool にする #>
    if (-not ($Node.K -eq 'num' -or ($Node.K -eq 'call' -and $Node.N -ieq 'bitand'))) {
        Add-CssCxNote $Ctx 'Cloud Sync の CBool は、0 でない数と、数でも "False" でもない文字列（"abc" など）を True にし、空の文字列と値がないときは False を返します' 'Cloud Sync CBool returns True for nonzero numbers and for strings that are neither numbers nor "False" (such as "abc"), and False for an empty string or no value'
    }
    "CBool($(ConvertTo-CssCxRequired $Node $Ctx))"
}

function ConvertTo-CssCxCondition {
    <# Connect の式を、IIF の条件にする #>
    param($Node, $Ctx)
    if ($Node.K -eq 'bin') {
        if ($Node.Op -eq '&&') { return (Join-CssCxCondAnd (ConvertTo-CssCxCondition $Node.L $Ctx) (ConvertTo-CssCxCondition $Node.R $Ctx)) }
        if ($Node.Op -eq '||') { return (Join-CssCxCondOr (ConvertTo-CssCxCondition $Node.L $Ctx) (ConvertTo-CssCxCondition $Node.R $Ctx)) }
        if ($Node.Op -in '=', '<>', '<', '>', '<=', '>=') { return (ConvertTo-CssCxComparison $Node $Ctx) }
    }
    if ($Node.K -eq 'ident') {
        if ($Node.N -ieq 'true') { return (New-CssCxConstCond $true) }
        if ($Node.N -ieq 'false') { return (New-CssCxConstCond $false) }
    }
    if ($Node.K -eq 'call') {
        $n = $Node.N.ToLowerInvariant()
        $A = @($Node.A)
        if ($n -eq 'not' -and $A.Count -eq 1) { return (Get-CssCxCondNot (ConvertTo-CssCxCondition $A[0] $Ctx)) }
        if ($n -eq 'cbool' -and $A.Count -eq 1) {
            # CBool([c]="JP") のように条件を受け取るものは、その条件にする（Cloud Sync の CBool は比較を受け取らない）。
            # 値を受け取るもの（CBool(BitAnd([groupType], -2147483648))）は、Cloud Sync の CBool で真偽にする（0 でない数は True。記録の cbool.*）
            if (Test-CssCxConditionNode $A[0]) { return (ConvertTo-CssCxCondition $A[0] $Ctx) }
            return (New-CssCxCond "$(ConvertTo-CssCxCBoolValue $A[0] $Ctx)=$script:CssCxTrue")
        }
        if ($n -eq 'isbitset' -and $A.Count -eq 2) {
            $v = ConvertTo-CssCxRequired $A[0] $Ctx
            $f = ConvertTo-CssCxRequired $A[1] $Ctx
            $flag = [long]0
            if ($A[1].K -eq 'num' -and [long]::TryParse($A[1].V, [ref]$flag) -and $flag -gt 0 -and ($flag -band ($flag - 1)) -ne 0) {
                Add-CssCxNote $Ctx 'IsBitSet の値に 2 つ以上のビットがあるときは、どれか 1 つが立っていれば成り立つものとしました' 'When the IsBitSet flag has two or more bits, the condition is treated as true if any one of them is set'
            }
            $core = New-CssCxCond "BitAnd($v, $f)=`"0`"" $true
            $attrs = @(foreach ($a in (Get-CssCxNodeAttribute @($A[0]))) { Resolve-CssCxAttribute $a $Ctx })
            if ($attrs.Count -eq 0) { return $core }
            return (New-CssCxTextCond (ConvertTo-CssCxGuarded (ConvertTo-CssCxBoolText $core) $attrs $script:CssCxFalse))
        }
        if ($n -in 'ispresent', 'isnull', 'isnullorempty', 'isstring') { return (New-CssCxCond (ConvertTo-CssCxCall $Node $Ctx)) }
    }
    # 値を真偽として使う（"True" と比べる）
    Add-CssCxNote $Ctx '真偽でない値を IIF の条件に使うところは、値が "True" かどうかで決めました' 'Where a value that is not a Boolean is used as an IIF condition, the condition is whether the value is "True"'
    ConvertTo-CssCxComparison @{ K = 'bin'; Op = '='; L = $Node; R = @{ K = 'ident'; N = 'True' } } $Ctx
}

function Assert-CssCxArity([string]$Name, [int]$Count, [int[]]$Allowed) {
    if ($Allowed -notcontains $Count) { throw (New-CssCxError "引数が $Count 個の $Name は変換できません" "Cannot convert $Name with $Count arguments") }
}

$script:CssCxUnsupportedFunction = @(
    'ltrim', 'rtrim', 'instrrev', 'replacechars', 'padleft', 'padright', 'bitor', 'cnum', 'cguid', 'stringfromguid', 'convertfromutf8hex',
    'dncomponentrev', 'escapedncomponent', 'randomnum', 'contains', 'itemornull', 'isempty', 'isdate', 'isnumeric', 'isguid', 'iscert',
    'select', 'where', 'with'
)

function ConvertTo-CssCxCall {
    <# Connect の関数を、Cloud Sync の関数にする #>
    param($Node, $Ctx)
    $name = $Node.N
    $n = $name.ToLowerInvariant()
    $A = @($Node.A)
    $c = $A.Count
    $R = { param($i) ConvertTo-CssCxRequired $A[$i] $Ctx }
    switch ($n) {
        'iif' {
            Assert-CssCxArity $name $c 3
            $cond = ConvertTo-CssCxCondition $A[0] $Ctx
            return (Format-CssCxIif $cond (ConvertTo-CssCxBranch $A[1] $Ctx) (ConvertTo-CssCxBranch $A[2] $Ctx))
        }
        'switch' {
            if ($c -lt 2 -or ($c % 2) -ne 0) { throw (New-CssCxError 'Switch の条件と値が組になっていません' 'The conditions and values of Switch are not in pairs') }
            Add-CssCxNote $Ctx 'Connect の Switch（条件と値の組）は、IIF を重ねた式にしました' 'The Connect Switch (pairs of conditions and values) was converted to nested IIF'
            $rest = ''
            for ($k = $c - 2; $k -ge 0; $k -= 2) { $rest = Format-CssCxIif (ConvertTo-CssCxCondition $A[$k] $Ctx) (ConvertTo-CssCxBranch $A[$k + 1] $Ctx) $rest }
            return $rest
        }
        'trim' { Assert-CssCxArity $name $c 1; return "Trim($(& $R 0))" }
        'ucase' { Assert-CssCxArity $name $c 1; return "ToUpper($(& $R 0))" }
        'lcase' { Assert-CssCxArity $name $c 1; return "ToLower($(& $R 0))" }
        'pcase' {
            Assert-CssCxArity $name $c 1
            Add-CssCxNote $Ctx 'PCase の大文字にする規則は、Connect と Cloud Sync で細部が違うことがあります' 'The capitalization rules of PCase can differ in detail between Connect and Cloud Sync'
            return "PCase($(& $R 0))"
        }
        'left' { Assert-CssCxArity $name $c 2; return "Left($(& $R 0), $(& $R 1))" }
        'mid' {
            Assert-CssCxArity $name $c 3
            foreach ($k in 1, 2) {
                $x = [long]0
                if ($A[$k].K -ne 'num' -or -not [long]::TryParse($A[$k].V, [ref]$x)) {
                    Add-CssCxNote $Ctx 'Mid の位置か文字数が 1 より小さいと、Connect は元の文字列を返し、Cloud Sync はエラーになります' 'When the position or length of Mid is less than 1, Connect returns the original string and Cloud Sync returns an error'
                }
                elseif ($x -lt 1) { throw (New-CssCxError 'Mid の位置か文字数が 1 より小さい式は変換できません（Cloud Sync ではエラーになります）' 'Cannot convert Mid with a position or length less than 1 (Cloud Sync returns an error)') }
            }
            return "Mid($(& $R 0), $(& $R 1), $(& $R 2))"
        }
        'len' { Assert-CssCxArity $name $c 1; return "Len($(& $R 0))" }
        'instr' {
            if ($c -eq 4) { throw (New-CssCxError 'InStr の比べ方の引数（vbTextCompare など）は、Cloud Sync で使えません' 'The compare argument of InStr (such as vbTextCompare) cannot be used in Cloud Sync') }
            Assert-CssCxArity $name $c 2, 3
            return "InStr($((0..($c - 1) | ForEach-Object { & $R $_ }) -join ', '))"
        }
        'word' { Assert-CssCxArity $name $c 3; return "Word($(& $R 0), $(& $R 1), $(& $R 2))" }
        'replace' {
            Assert-CssCxArity $name $c 3
            foreach ($k in 1, 2) {
                if ($A[$k].K -eq 'str' -and $A[$k].V.Contains('\')) { throw (New-CssCxError 'Replace の文字列に \ があるものは変換しません（Connect の Replace は \n、\r、\t を改行やタブとして扱い、Cloud Sync では書けません）' 'Replace with a string that contains \ is not converted (Connect Replace treats \n, \r, and \t as line breaks and tabs, which cannot be written in Cloud Sync)') }
            }
            return "Replace($(& $R 0), $(& $R 1), , , $(& $R 2), , )"
        }
        'join' {
            Assert-CssCxArity $name $c 1, 2
            $sep = if ($c -eq 2) { & $R 1 } else { '" "' }
            return "Join($sep, $(& $R 0))"
        }
        'split' {
            if ($c -eq 3) { throw (New-CssCxError 'Split の数の上限（3 番目の引数）は、Cloud Sync で使えません' 'The limit of Split (the third argument) cannot be used in Cloud Sync') }
            Assert-CssCxArity $name $c 2
            return "Split($(& $R 0), $(& $R 1))"
        }
        'count' { Assert-CssCxArity $name $c 1; return "Count($(& $R 0))" }
        'removeduplicates' { Assert-CssCxArity $name $c 1; return "RemoveDuplicates($(& $R 0))" }
        'item' {
            Assert-CssCxArity $name $c 2
            Add-CssCxNote $Ctx 'Item の位置が値の数を超えると、Connect はエラーになり、Cloud Sync は値なしを返します' 'When the position of Item exceeds the number of values, Connect returns an error and Cloud Sync returns no value'
            return "Item($(& $R 0), $(& $R 1))"
        }
        { $_ -in 'ispresent', 'isnull', 'isnullorempty', 'isstring' } {
            Assert-CssCxArity $name $c 1
            $canon = @{ ispresent = 'IsPresent'; isnull = 'IsNull'; isnullorempty = 'IsNullOrEmpty'; isstring = 'IsString' }[$n]
            return "$canon($(& $R 0))"
        }
        'cbool' {
            Assert-CssCxArity $name $c 1
            if (Test-CssCxConditionNode $A[0]) { return (ConvertTo-CssCxBoolText (ConvertTo-CssCxCondition $A[0] $Ctx)) }
            return (ConvertTo-CssCxCBoolValue $A[0] $Ctx)
        }
        'isbitset' { Assert-CssCxArity $name $c 2; return (ConvertTo-CssCxBoolText (ConvertTo-CssCxCondition $Node $Ctx)) }
        'not' { Assert-CssCxArity $name $c 1; return (ConvertTo-CssCxBoolText (ConvertTo-CssCxCondition $Node $Ctx)) }
        'bitand' { Assert-CssCxArity $name $c 2; return "BitAnd($(& $R 0), $(& $R 1))" }
        'cstr' { Assert-CssCxArity $name $c 1; return "CStr($(& $R 0))" }
        'cdate' {
            Assert-CssCxArity $name $c 1
            Add-CssCxNote $Ctx 'CDate は、Connect では日時の値を返し、Cloud Sync では M/d/yyyy h:mm:ss tt の文字列を返します' 'CDate returns a date-time value in Connect and a string in M/d/yyyy h:mm:ss tt format in Cloud Sync'
            return "CDate($(& $R 0))"
        }
        'cref' {
            Assert-CssCxArity $name $c 1
            Add-CssCxNote $Ctx 'CRef（参照にする）は外して、文字列のまま使います' 'CRef (convert to a reference) was removed, and the value is used as a string'
            return (& $R 0)
        }
        'stringfromsid' { Assert-CssCxArity $name $c 1; return "StringFromSID($(& $R 0))" }
        'converttobase64' { Assert-CssCxArity $name $c 1; return "ConvertToBase64($(& $R 0))" }
        'convertfrombase64' {
            if ($c -eq 2) { throw (New-CssCxError 'ConvertFromBase64 の文字コードの引数は、Cloud Sync で使えません' 'The encoding argument of ConvertFromBase64 cannot be used in Cloud Sync') }
            Assert-CssCxArity $name $c 1
            return "ConvertFromBase64($(& $R 0))"
        }
        'converttoutf8hex' { Assert-CssCxArity $name $c 1; return "ConvertToUTF8Hex($(& $R 0))" }
        'dncomponent' {
            Assert-CssCxArity $name $c 2
            Add-CssCxNote $Ctx 'Cloud Sync の DNComponent は DN を , で分けるだけなので、エスケープした , を含む DN では Connect と違う値になります' 'Cloud Sync DNComponent simply splits the DN at commas, so DNs with escaped commas give values different from Connect'
            return "DNComponent($(& $R 0), $(& $R 1))"
        }
        { $_ -in 'datefromnum', 'numfromdate', 'dateadd', 'now' } {
            $want = @{ datefromnum = 1; numfromdate = 1; dateadd = 3; now = 0 }[$n]
            Assert-CssCxArity $name $c $want
            if ($n -eq 'dateadd' -and $A[0].K -eq 'str' -and $A[0].V -ceq 'q') { throw (New-CssCxError 'DateAdd の q（四半期）は Cloud Sync でエラーになります' 'The q (quarter) interval of DateAdd returns an error in Cloud Sync') }
            Add-CssCxNote $Ctx '日時を扱う関数は、Connect では日時の値を、Cloud Sync では文字列を受け渡すので、書式が違うことがあります' 'Date-time functions pass date-time values in Connect and strings in Cloud Sync, so formats can differ'
            $canon = @{ datefromnum = 'DateFromNum'; numfromdate = 'NumFromDate'; dateadd = 'DateAdd'; now = 'Now' }[$n]
            return "$canon($((@(0..($c - 1)) | Where-Object { $c -gt 0 } | ForEach-Object { & $R $_ }) -join ', '))"
        }
        'error' { Assert-CssCxArity $name $c 1; return "Error($(& $R 0))" }
        'guid' { Assert-CssCxArity $name $c 0; return 'Guid()' }
        'importedvalue' {
            Assert-CssCxArity $name $c 1
            if ($A[0].K -ne 'str') { throw (New-CssCxError 'ImportedValue の属性の名前は文字列で書いてください' 'Write the attribute name of ImportedValue as a string') }
            Add-CssCxNote $Ctx 'ImportedValue は、同じ属性の今の値として読みます' 'ImportedValue is read as the current value of the same attribute'
            return (Resolve-CssCxAttribute $A[0].V $Ctx)
        }
        'formatdatetime' { throw (New-CssCxError 'Cloud Sync の FormatDateTime は引数が 4 つで、入力の書式が要ります（Connect は日時の値を受け取ります）。手で書き直してください' 'Cloud Sync FormatDateTime takes four arguments and needs the input format (Connect takes a date-time value). Rewrite it by hand') }
        'right' { throw (New-CssCxError 'Cloud Sync の式に Right（末尾の文字）はありません' 'Cloud Sync expressions have no Right (characters from the end)') }
    }
    if ($script:CssCxUnsupportedFunction -contains $n -or $n -like 'cert*') {
        throw (New-CssCxError "Cloud Sync の式に $name に当たる関数がありません" "Cloud Sync expressions have no function equivalent to $name")
    }
    throw (New-CssCxError "知らない関数です: $name" "Unknown function: $name")
}

function Get-CssCxOutboundStandardClause {
    <#
        Connect の送信の規則（標準の Out to AAD の規則と、それを Synchronization Rules Editor で複製した規則）のスコープにある、
        メタバースの属性の条件のうち、標準の受信の規則が決める値で結果が決まるもの。決まれば条件を、そうでなければ $null を返す。
        標準の受信の規則（Connect 2.6.92.0 の In from AD）の値:
          - sourceObjectType: ユーザーは "User"。ただし、リンクされたメールボックス（msExchRecipientTypeDetails が 2）は値なし。グループには値を入れない
          - sourceAnchor: ユーザーは、リンクされたメールボックスなら値なし、ほかはいつもある。グループはいつもある
          - accountEnabled: ユーザーには、いつも入れる
          - cloudMastered と cloudFiltered が True: Cloud Sync は AD のオブジェクトを、スコープフィルターに入るものだけ同期する
        リンクされたメールボックスは、Connect ではソースアンカーがないので Entra に送られない。Cloud Sync の既定のスコープ（msExchRecipientTypeDetails !& 566259712）は除かないので、
        リンクされたメールボックスでないことを、Cloud Sync の式の条件にする
    #>
    param($Clause, $Ctx)
    $attr = "$($Clause.Attribute)".ToLowerInvariant()
    $op = "$($Clause.Operator)".ToUpperInvariant()
    $val = "$($Clause.Value)"
    $isGroup = $Ctx.Kind -eq 'Group'
    # 変換したほかの受信の規則が作る値なら、その式を使う（ここでは決めない）
    if ($Ctx.MvSubstitute.ContainsKey($attr)) { return $null }
    # $true、$false、'NotLinked'（リンクされたメールボックスでないとき成り立つ）
    $holds = $null
    switch ($attr) {
        'sourceobjecttype' {
            if ($isGroup) {
                if ($op -eq 'ISNULL') { $holds = $true } elseif ($op -in 'ISNOTNULL', 'EQUAL') { $holds = $false }
            }
            else {
                if ($op -eq 'EQUAL') { $holds = if ($val -ieq 'User') { 'NotLinked' } else { $false } }
                elseif ($op -eq 'NOTEQUAL') { $holds = if ($val -ieq 'User') { $false } else { 'NotLinked' } }
                elseif ($op -eq 'ISNOTNULL') { $holds = 'NotLinked' }
                elseif ($op -eq 'ISNULL') { $holds = $false }
            }
        }
        { $_ -in 'cloudmastered', 'cloudfiltered' } {
            if ($val -ieq 'True') { if ($op -eq 'NOTEQUAL') { $holds = $true } elseif ($op -eq 'EQUAL') { $holds = $false } }
            elseif ($val -ieq 'False') { if ($op -eq 'EQUAL') { $holds = $true } elseif ($op -eq 'NOTEQUAL') { $holds = $false } }
        }
        'sourceanchor' {
            if ($op -eq 'ISNOTNULL') { $holds = if ($isGroup) { $true } else { 'NotLinked' } } elseif ($op -eq 'ISNULL') { $holds = $false }
        }
        'accountenabled' { if (-not $isGroup) { if ($op -eq 'ISNOTNULL') { $holds = $true } elseif ($op -eq 'ISNULL') { $holds = $false } } }
    }
    if ($null -eq $holds) { return $null }
    $text = "$($Clause.Attribute) $op$(if ($val) { " $val" })"
    $noun = if ($isGroup) { Get-CssText 'グループ' 'groups' } else { Get-CssText 'ユーザー' 'users' }
    if ($holds -is [string]) {
        $a = $null
        if (-not $Ctx.AdAttributes.TryGetValue('msexchrecipienttypedetails', [ref]$a)) {
            Add-CssCxNote $Ctx "スコープの条件「$text」は、リンクされたメールボックス（msExchRecipientTypeDetails が 2）でないユーザーで成り立ちます。スキーマに msExchRecipientTypeDetails がないので、条件から除きました" "The scope condition `"$text`" holds for users that are not linked mailboxes (msExchRecipientTypeDetails is 2). The schema has no msExchRecipientTypeDetails, so the condition was removed"
            return (New-CssCxConstCond $true)
        }
        Add-CssCxNote $Ctx "スコープの条件「$text」は、標準の受信の規則のとおり、リンクされたメールボックス（msExchRecipientTypeDetails が 2）でないこととしました。Connect はリンクされたメールボックスを Entra に送りませんが、Cloud Sync の既定のスコープは除きません" "The scope condition `"$text`" was converted, as in the standard inbound rules, to the user not being a linked mailbox (msExchRecipientTypeDetails is 2). Connect does not send linked mailboxes to Entra, but the default Cloud Sync scope does not exclude them"
        $m = "[$($a.Name)]"
        return (New-CssCxTextCond "IIF(IsPresent($m), IIF($m=`"2`", $script:CssCxFalse, $script:CssCxTrue), $script:CssCxTrue)")
    }
    if ($holds) { Add-CssCxNote $Ctx "スコープの条件「$text」は、Cloud Sync が同期する AD の$($noun)ではいつも成り立つので、条件から除きました" "The scope condition `"$text`" always holds for the AD $noun that Cloud Sync syncs, so it was removed from the condition" }
    else { Add-CssCxNote $Ctx "スコープの条件「$text」は、Cloud Sync が同期する AD の$($noun)ではいつも成り立たないので、この規則は当てはまりません" "The scope condition `"$text`" never holds for the AD $noun that Cloud Sync syncs, so this rule does not apply" }
    New-CssCxConstCond ([bool]$holds)
}

function ConvertTo-CssCxScopeClauseCondition {
    <# Connect のスコープの条件 1 つを、IIF の条件にする（属性の流れを規則のスコープの中だけにするため） #>
    param($Clause, $Ctx)
    if ($Ctx.Mode -eq 'Out') {
        $known = Get-CssCxOutboundStandardClause $Clause $Ctx
        if ($null -ne $known) { return $known }
    }
    $attr = Resolve-CssCxAttribute $Clause.Attribute $Ctx
    $multi = $Ctx.LastMulti
    $op = "$($Clause.Operator)".ToUpperInvariant()
    $raw = "$($Clause.Value)"
    $v = ConvertTo-CssCxString $raw
    $T = $script:CssCxTrue
    $F = $script:CssCxFalse
    if ($op -eq 'ISNULL') { return (Get-CssCxCondNot (New-CssCxCond "IsPresent($attr)")) }
    if ($op -eq 'ISNOTNULL') { return (New-CssCxCond "IsPresent($attr)") }
    if ($multi) { throw (New-CssCxError "複数値の属性 $($Clause.Attribute) の条件（$op）は変換できません" "Cannot convert a condition ($op) on the multi-valued attribute $($Clause.Attribute)") }
    $missing = $F
    $inner = $null
    switch ($op) {
        'EQUAL' { $inner = "IIF($attr=$v, $T, $F)" }
        'NOTEQUAL' { $inner = "IIF($attr=$v, $F, $T)"; $missing = $T }
        'STARTSWITH' { $inner = "IIF(Left($attr, $($raw.Length))=$v, $T, $F)" }
        'NOTSTARTSWITH' { $inner = "IIF(Left($attr, $($raw.Length))=$v, $F, $T)"; $missing = $T }
        'CONTAINS' { $inner = "IIF(InStr($attr, $v)=`"0`", $F, $T)" }
        'NOTCONTAINS' { $inner = "IIF(InStr($attr, $v)=`"0`", $T, $F)"; $missing = $T }
        # Connect の演算子の名前は ISBITNOTSET（ComparisonOperator。2026-12-20 に EC01 の 2.6.92.0 で確かめた）
        { $_ -in 'ISBITSET', 'ISBITNOTSET' } {
            $num = [long]0
            if (-not [long]::TryParse($raw, [ref]$num)) { throw (New-CssCxError "$op の値（$raw）が数ではありません" "The value of $op ($raw) is not a number") }
            $inner = if ($op -eq 'ISBITSET') { "IIF(BitAnd($attr, $num)=`"0`", $F, $T)" } else { "IIF(BitAnd($attr, $num)=`"0`", $T, $F)" }
            if ($op -eq 'ISBITNOTSET') { $missing = $T }
        }
        'GREATERTHAN' { $inner = "IIF($attr>$v, $T, $F)" }
        'GREATERTHAN_OR_EQUAL' { $inner = "IIF($attr<$v, $F, $T)" }
        'LESSTHAN' { $inner = "IIF($attr<$v, $T, $F)" }
        'LESSTHAN_OR_EQUAL' { $inner = "IIF($attr>$v, $F, $T)" }
        { $_ -in 'ENDSWITH', 'NOTENDSWITH' } { throw (New-CssCxError "$op は、Cloud Sync の式で書けません（末尾を比べる関数がありません）" "$op cannot be written in Cloud Sync expressions (there is no function that compares the end)") }
        { $_ -in 'ISIN', 'ISNOTIN' } { throw (New-CssCxError "$op（複数値の属性の条件）は変換できません" "Cannot convert $op (a condition on a multi-valued attribute)") }
        { $_ -in 'ISMEMBEROF', 'ISNOTMEMBEROF' } { throw (New-CssCxError "$op（グループのメンバーかどうか）は、Cloud Sync の式で書けません" "$op (group membership) cannot be written in Cloud Sync expressions") }
        default { throw (New-CssCxError "スコープの演算子 $op を変換できません" "Cannot convert the scope operator $op") }
    }
    if ($op -in 'EQUAL', 'NOTEQUAL', 'STARTSWITH', 'NOTSTARTSWITH') {
        Add-CssCxNote $Ctx 'Cloud Sync の = は大文字と小文字を区別しません（Connect のスコープの比べ方が区別するかは Learn に書かれていません）' 'In Cloud Sync, = does not distinguish uppercase from lowercase (Learn does not say whether Connect scope comparisons do)'
    }
    if ($op -like 'GREATERTHAN*' -or $op -like 'LESSTHAN*') {
        Add-CssCxNote $Ctx 'Connect の GREATERTHAN と LESSTHAN は文字列で比べ、Cloud Sync の > と < は両方が数のときだけ数で比べます' 'Connect GREATERTHAN and LESSTHAN compare strings, while Cloud Sync > and < compare as numbers only when both sides are numbers'
    }
    New-CssCxTextCond "IIF(IsPresent($attr), $inner, $missing)"
}

function ConvertTo-CssCxScopeCondition {
    <# 規則のスコープ（グループどうしは OR、グループの中の条件は AND）を、IIF の条件にする。スコープがなければ常に成り立つ #>
    param($Groups, $Ctx)
    $list = @($Groups)
    if ($list.Count -eq 0) { return (New-CssCxConstCond $true) }
    $or = New-CssCxConstCond $false
    foreach ($g in $list) {
        $and = New-CssCxConstCond $true
        foreach ($clause in @($g)) { $and = Join-CssCxCondAnd $and (ConvertTo-CssCxScopeClauseCondition $clause $Ctx) }
        $or = Join-CssCxCondOr $or $and
    }
    $or
}

#endregion

#region スコープフィルター（cloudFiltered）

function Get-CssCxLiteralKey($Lit) { "$("$($Lit.Attribute)".ToLowerInvariant())`t$("$($Lit.Operator)".ToUpperInvariant())`t$($Lit.Value)" }

function New-CssCxTerm { @{ Lits = [System.Collections.Generic.List[object]]::new(); Keys = [System.Collections.Generic.HashSet[string]]::new() } }

function Add-CssCxTermLiteral($Term, $Lit) {
    <# 項（AND）に条件を足す。逆の条件がすでにあれば $false（項は成り立たない） #>
    $k = Get-CssCxLiteralKey $Lit
    $mine = if ($Lit.Neg) { "-$k" } else { "+$k" }
    $other = if ($Lit.Neg) { "+$k" } else { "-$k" }
    if ($Term.Keys.Contains($other)) { return $false }
    if ($Term.Keys.Add($mine)) { $Term.Lits.Add($Lit) }
    $true
}

function Join-CssCxTerm($A, $B) {
    $t = New-CssCxTerm
    foreach ($l in $A.Lits) { $null = Add-CssCxTermLiteral $t $l }
    foreach ($l in $B.Lits) { if (-not (Add-CssCxTermLiteral $t $l)) { return $null } }
    $t
}

function Get-CssCxDnfUnique($Dnf) {
    <# 同じ項と、ほかの項に含まれる項（より条件の多い項）を除く #>
    $terms = @($Dnf)
    $out = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $terms.Count; $i++) {
        $drop = $false
        for ($j = 0; $j -lt $terms.Count; $j++) {
            if ($i -eq $j) { continue }
            $a = $terms[$j].Keys; $b = $terms[$i].Keys
            if ($a.IsSubsetOf($b) -and ($a.Count -lt $b.Count -or $j -lt $i)) { $drop = $true; break }
        }
        if (-not $drop) { $out.Add($terms[$i]) }
    }
    , $out
}

function Join-CssCxDnfAnd($X, $Y) {
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($a in $X) {
        foreach ($b in $Y) {
            $t = Join-CssCxTerm $a $b
            if ($t) {
                $out.Add($t)
                if ($out.Count -gt $script:CssCxMaxScopeGroups * 4) { throw (New-CssCxError 'スコープの条件の組み合わせが多すぎます' 'There are too many combinations of scope conditions') }
            }
        }
    }
    Get-CssCxDnfUnique $out
}

function Get-CssCxDnfNot($X) {
    <# NOT（項1 OR 項2 …）= AND（項ごとに、条件の逆の OR） #>
    $res = [System.Collections.Generic.List[object]]::new()
    $res.Add((New-CssCxTerm))
    foreach ($t in $X) {
        if ($t.Lits.Count -eq 0) { return , [System.Collections.Generic.List[object]]::new() }
        $neg = [System.Collections.Generic.List[object]]::new()
        foreach ($l in $t.Lits) {
            $nt = New-CssCxTerm
            $null = Add-CssCxTermLiteral $nt @{ Attribute = $l.Attribute; Operator = $l.Operator; Value = $l.Value; Neg = -not $l.Neg }
            $neg.Add($nt)
        }
        $res = Join-CssCxDnfAnd $res $neg
    }
    , $res
}

function ConvertTo-CssCxDnf($Groups) {
    <# Connect の規則のスコープを、項（AND）の OR にする。スコープがなければ、条件のない項 1 つ（常に成り立つ） #>
    $out = [System.Collections.Generic.List[object]]::new()
    $list = @($Groups)
    if ($list.Count -eq 0) { $out.Add((New-CssCxTerm)); return , $out }
    foreach ($g in $list) {
        $t = New-CssCxTerm
        $ok = $true
        foreach ($c in @($g)) { if (-not (Add-CssCxTermLiteral $t @{ Attribute = $c.Attribute; Operator = "$($c.Operator)".ToUpperInvariant(); Value = $c.Value; Neg = $false })) { $ok = $false } }
        if ($ok) { $out.Add($t) }
    }
    Get-CssCxDnfUnique $out
}

function ConvertTo-CssCxFilterClause {
    <# 条件 1 つ（逆にしたものも）を、Cloud Sync のスコープフィルターの条件（inputFilterGroups の clauses の 1 つ）にする #>
    param($Lit, $AdAttributes, $Ctx)
    $op = "$($Lit.Operator)".ToUpperInvariant()
    if ($op -in 'ISMEMBEROF', 'ISNOTMEMBEROF') { throw (New-CssCxError "$op（グループのメンバーかどうか）は、Cloud Sync の属性のスコープフィルターで書けません（Cloud Sync では、スコープのグループでメンバーだけを同期できます）" "$op (group membership) cannot be written in Cloud Sync attribute scoping filters (Cloud Sync can sync only members by using scoping groups)") }
    if ($op -in 'ISIN', 'ISNOTIN') { throw (New-CssCxError "$op（複数値の属性の条件）は、Cloud Sync のスコープフィルターで書けません" "$op (a condition on a multi-valued attribute) cannot be written in Cloud Sync scoping filters") }
    $key = "$($Lit.Attribute)".ToLowerInvariant()
    if ($key -eq 'dn') { $key = 'distinguishedname' }
    $a = $null
    $name = "$($Lit.Attribute)"
    if ($AdAttributes.TryGetValue($key, [ref]$a)) {
        $name = $a.Name
        if ($a.Multivalued) { throw (New-CssCxError "複数値の属性 $name ではスコープを絞れません（Cloud Sync のスコープフィルターは複数値の属性に使えません）" "Scope cannot be filtered on the multi-valued attribute $name (Cloud Sync scoping filters do not support multi-valued attributes)") }
    }
    else {
        Add-CssCxNote $Ctx "AD の属性 $name は、スキーマの AD の属性の一覧にありません（同期ジョブがこの属性を読まないことがあります）" "The AD attribute $name is not in the list of AD attributes in the schema (the sync job might not read it)"
    }
    $n = [bool]$Lit.Neg
    $raw = "$($Lit.Value)"
    $esc = [regex]::Escape($raw)
    $o = $null
    $vals = @($raw)
    switch ($op) {
        'EQUAL' { $o = if ($n) { 'NOT EQUALS' } else { 'EQUALS' } }
        'NOTEQUAL' { $o = if ($n) { 'EQUALS' } else { 'NOT EQUALS' } }
        'ISNULL' { $o = if ($n) { 'IS NOT NULL' } else { 'IS NULL' }; $vals = $null }
        'ISNOTNULL' { $o = if ($n) { 'IS NULL' } else { 'IS NOT NULL' }; $vals = $null }
        'STARTSWITH' { $o = if ($n) { 'NOT REGEX MATCH' } else { 'REGEX MATCH' }; $vals = @("^$esc") }
        'NOTSTARTSWITH' { $o = if ($n) { 'REGEX MATCH' } else { 'NOT REGEX MATCH' }; $vals = @("^$esc") }
        'ENDSWITH' { $o = if ($n) { 'NOT REGEX MATCH' } else { 'REGEX MATCH' }; $vals = @("$esc`$") }
        'NOTENDSWITH' { $o = if ($n) { 'REGEX MATCH' } else { 'NOT REGEX MATCH' }; $vals = @("$esc`$") }
        'CONTAINS' { $o = if ($n) { 'NOT REGEX MATCH' } else { 'REGEX MATCH' }; $vals = @($esc) }
        'NOTCONTAINS' { $o = if ($n) { 'REGEX MATCH' } else { 'NOT REGEX MATCH' }; $vals = @($esc) }
        { $_ -in 'ISBITSET', 'ISBITNOTSET' } {
            $num = [long]0
            if (-not [long]::TryParse($raw, [ref]$num)) { throw (New-CssCxError "$op の値（$raw）が数ではありません" "The value of $op ($raw) is not a number") }
            $set = ($op -eq 'ISBITSET') -xor $n
            $o = if ($set) { '&' } else { '!&' }
        }
        { $_ -in 'GREATERTHAN', 'GREATERTHAN_OR_EQUAL', 'LESSTHAN', 'LESSTHAN_OR_EQUAL' } {
            $num = [long]0
            if (-not [long]::TryParse($raw, [ref]$num)) { throw (New-CssCxError "$op の値（$raw）が整数でないので変換できません（Cloud Sync の GREATER_THAN などは整数で比べます）" "Cannot convert because the value of $op ($raw) is not an integer (Cloud Sync GREATER_THAN and similar operators compare integers)") }
            $table = @{ GREATERTHAN = @('GREATER_THAN', 'LESS_THAN_OR_EQUALS'); GREATERTHAN_OR_EQUAL = @('GREATER_THAN_OR_EQUALS', 'LESS_THAN'); LESSTHAN = @('LESS_THAN', 'GREATER_THAN_OR_EQUALS'); LESSTHAN_OR_EQUAL = @('LESS_THAN_OR_EQUALS', 'GREATER_THAN') }
            $o = $table[$op][[int]$n]
            Add-CssCxNote $Ctx 'Connect の GREATERTHAN と LESSTHAN は文字列で比べ、Cloud Sync は整数で比べます。値がないときの扱いも違うことがあります' 'Connect GREATERTHAN and LESSTHAN compare strings, while Cloud Sync compares integers. Handling of missing values can also differ'
        }
        { $_ -in 'ISIN', 'ISNOTIN' } { throw (New-CssCxError "$op（複数値の属性の条件）は、Cloud Sync のスコープフィルターで書けません" "$op (a condition on a multi-valued attribute) cannot be written in Cloud Sync scoping filters") }
        { $_ -in 'ISMEMBEROF', 'ISNOTMEMBEROF' } { throw (New-CssCxError "$op（グループのメンバーかどうか）は、Cloud Sync の属性のスコープフィルターで書けません（Cloud Sync では、スコープのグループでメンバーだけを同期できます）" "$op (group membership) cannot be written in Cloud Sync attribute scoping filters (Cloud Sync can sync only members by using scoping groups)") }
        default { throw (New-CssCxError "スコープの演算子 $op を変換できません" "Cannot convert the scope operator $op") }
    }
    if ($op -in 'EQUAL', 'NOTEQUAL', 'STARTSWITH', 'NOTSTARTSWITH', 'ENDSWITH', 'NOTENDSWITH', 'CONTAINS', 'NOTCONTAINS') {
        Add-CssCxNote $Ctx 'Cloud Sync のスコープフィルターは大文字と小文字を区別します（Connect のスコープの比べ方が区別するかは Learn に書かれていません）' 'Cloud Sync scoping filters distinguish uppercase from lowercase (Learn does not say whether Connect scope comparisons do)'
    }
    [ordered]@{ operatorName = $o; sourceOperandName = $name; targetOperand = $(if ($vals) { [ordered]@{ values = @($vals) } } else { $null }) }
}

#endregion

#region 変換の計画

function Get-CssConnectTargetAttribute {
    <# スキーマの Entra 側のオブジェクト（User、Group）の属性: 小文字の名前 → Name、Type、Multivalued #>
    param([Parameter(Mandatory)][string]$Json, [string]$Kind = 'User')
    $map = [System.Collections.Generic.Dictionary[string, object]]::new()
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    $rule = Get-CssUserRule $node -Kind $Kind
    $target = Get-CssKindTarget $Kind
    $dirName = "$($rule['targetDirectoryName'])"
    if ($node['directories']) {
        foreach ($dir in $node['directories'].AsArray()) {
            if ($dirName -and "$($dir['name'])" -ne $dirName) { continue }
            if (-not $dir['objects']) { continue }
            foreach ($obj in $dir['objects'].AsArray()) {
                if ("$($obj['name'])" -ne $target -or -not $obj['attributes']) { continue }
                foreach ($a in $obj['attributes'].AsArray()) {
                    $n = "$($a['name'])"
                    if ($n -and -not $map.ContainsKey($n.ToLowerInvariant())) { $map[$n.ToLowerInvariant()] = [pscustomobject]@{ Name = $n; Type = "$($a['type'])"; Multivalued = ("$($a['multivalued'])" -eq 'true') } }
                }
            }
        }
    }
    # 一覧にないマッピングのターゲットも、名前だけは入れる
    foreach ($om in $rule['objectMappings'].AsArray()) {
        if ("$($om['targetObjectName'])" -ne $target) { continue }
        foreach ($am in $om['attributeMappings'].AsArray()) {
            $n = "$($am['targetAttributeName'])"
            if ($n -and -not $map.ContainsKey($n.ToLowerInvariant())) { $map[$n.ToLowerInvariant()] = [pscustomobject]@{ Name = $n; Type = ''; Multivalued = $false } }
        }
    }
    , $map
}

# Connect のメタバースと Entra のコネクタスペースの属性の名前のうち、Cloud Sync のターゲット属性と名前が違うもの
$script:CssCxTargetAlias = @{
    accountname = 'OnPremisesSamAccountName'; samaccountname = 'OnPremisesSamAccountName'
    objectsid = 'OnPremiseSecurityIdentifier'; distinguishedname = 'OnPremisesDistinguishedName'
    mailnickname = 'Alias'; sn = 'Surname'; cn = 'CommonName'; l = 'City'; st = 'State'; c = 'CountryLetterCode'; co = 'Country'
}

function Resolve-CssConnectTarget {
    <# Connect の属性の名前（メタバースか Entra のコネクタスペース）に当たる Cloud Sync のターゲット属性 #>
    param([string]$Name, $Targets, $Model)
    $key = $Name.ToLowerInvariant()
    if ($Targets.ContainsKey($key)) { return $Targets[$key] }
    if ($script:CssCxTargetAlias.ContainsKey($key)) {
        $t = $script:CssCxTargetAlias[$key].ToLowerInvariant()
        if ($Targets.ContainsKey($t)) { return $Targets[$t] }
    }
    # 今のマッピングで、その名前の AD の属性だけを読んでいるもの（[x] か Trim([x])）
    foreach ($m in $Model.Effective.Values) {
        if ($m.Expression -match '^\s*(Trim\()?\[([^\[\]]+)\]\)?\s*$' -and $Matches[2] -ieq $Name -and $Targets.ContainsKey($m.Target.ToLowerInvariant())) { return $Targets[$m.Target.ToLowerInvariant()] }
    }
    $null
}

function Get-CssConnectRuleSide {
    <# 規則がどちらの向きのどのコネクタか: InFromAD、OutToEntra（変換する）、InFromEntra、OutToAD（変換しない） #>
    param($Rule, [string[]]$AdConnectorId, [string[]]$EntraConnectorId)
    $dir = if ("$($Rule.Direction)" -ieq 'Outbound') { 'Out' } elseif ("$($Rule.Direction)" -ieq 'Inbound') { 'In' } else { $null }
    if (-not $dir) { return @{ Side = $null; Guessed = $false } }
    $norm = { param($x) "$x".Trim().Trim('{', '}').ToLowerInvariant() }
    $conn = & $norm $Rule.Connector
    $target = $null
    if ($conn -and @($AdConnectorId | ForEach-Object { & $norm $_ }) -contains $conn) { $target = 'AD' }
    elseif ($conn -and @($EntraConnectorId | ForEach-Object { & $norm $_ }) -contains $conn) { $target = 'Entra' }
    if (-not $target -and $Rule.ConnectorHint -match '(?i)aad|onmicrosoft|entra|azure') { $target = 'Entra' }
    if (-not $target) {
        $nm = "$($Rule.Name)"
        if ($nm -match '(?i)^\s*(in from|out to)\s+(aad|azure ad|azure active directory|microsoft entra id|entra id|entra)\b') { $target = 'Entra' }
        elseif ($nm -match '(?i)^\s*(in from|out to)\s+(ad|active directory)\b') { $target = 'AD' }
    }
    $guessed = $false
    if (-not $target) { $guessed = $true; $target = if ($dir -eq 'In') { 'AD' } else { 'Entra' } }
    $side = @{ InAD = 'InFromAD'; InEntra = 'InFromEntra'; OutEntra = 'OutToEntra'; OutAD = 'OutToAD' }["$dir$target"]
    @{ Side = $side; Guessed = $guessed }
}

function New-CssCxItem {
    param($Rule, [string]$Kind, [string]$Status, [string[]]$Notes = @(), [string]$ObjectType, [string]$Destination, [string]$Source, [string]$Target, [string]$Expression, [int]$Line = 0)
    [pscustomobject]@{
        Rule        = "$($Rule.Name)"
        File        = $Rule.FileName
        Line        = $(if ($Line) { $Line } else { $Rule.Line })
        Direction   = "$($Rule.Direction)"
        Precedence  = $Rule.Precedence
        ObjectType  = $ObjectType
        Kind        = $Kind
        Destination = $Destination
        Source      = $Source
        Target      = $Target
        Status      = $Status
        Expression  = $Expression
        Notes       = @($Notes | Where-Object { $_ })
    }
}

function Get-CssCxConstantValue($Flow) {
    <# Constant の属性の流れの値（書き出しでは -Source に入る。-Expression にあればそれを使う） #>
    if (@($Flow.Source).Count) { return (@($Flow.Source) -join ',') }
    $e = "$($Flow.Expression)"
    if ($e -match '^"(.*)"$') { return $Matches[1].Replace('""', '"') }
    $e
}

function Get-CssCxStandardKey {
    <#
        標準の規則と比べるための鍵（SHA-256 の先頭 32 文字）。Synchronization Rules Editor で標準の規則を編集すると、規則が複製され（XML の写し）、
        編集しなかった属性の流れも複製に入る。向き、オブジェクトの種類、規則のスコープ、属性の流れ（-Flow）か紐付けの条件（-Join）が標準の規則と同じなら、同じ鍵になる
    #>
    param($Rule, $Flow, [switch]$Join)
    # 並べ替えは序数で行う（Sort-Object は表示の言語で並びが変わり、鍵が変わる）
    $sorted = { param([string[]]$a, [string]$sep) $x = [string[]]@($a); [Array]::Sort($x, [StringComparer]::Ordinal); $x -join $sep }
    $scope = foreach ($g in $Rule.ScopeGroups) {
        & $sorted @(foreach ($c in @($g)) { "$($c.Attribute)".ToLowerInvariant() + '|' + "$($c.Operator)".ToUpperInvariant() + '|' + "$($c.Value)" }) '&'
    }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("$($Rule.Direction)".ToLowerInvariant())
    $parts.Add("$($Rule.SourceObjectType)".ToLowerInvariant())
    $parts.Add("$($Rule.TargetObjectType)".ToLowerInvariant())
    $parts.Add((& $sorted @($scope) '||'))
    if ($Join) {
        $parts.Add('join')
        $joins = foreach ($g in $Rule.JoinGroups) {
            & $sorted @(foreach ($c in @($g)) { "$($c.CSAttribute)".ToLowerInvariant() + '|' + "$($c.MVAttribute)".ToLowerInvariant() + '|' + "$($c.CaseSensitive)".ToLowerInvariant() }) '&'
        }
        $parts.Add((& $sorted @($joins) '||'))
    }
    else {
        $parts.Add('flow')
        $parts.Add("$($Flow.Destination)".ToLowerInvariant())
        $parts.Add("$($Flow.FlowType)".ToLowerInvariant())
        $parts.Add(((@($Flow.Source) | ForEach-Object { "$_".ToLowerInvariant() }) -join ','))
        $parts.Add(("$($Flow.Expression)" -replace "`r`n", "`n").Trim())
        $parts.Add("$(if ($Flow.ValueMergeType) { $Flow.ValueMergeType } else { 'Update' })".ToLowerInvariant())
        $parts.Add("$([bool]$Flow.ExecuteOnce)".ToLowerInvariant())
    }
    $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(($parts -join "`u{1f}")))
    [Convert]::ToHexString($bytes).Substring(0, 32).ToLowerInvariant()
}

function Get-CssCxFlowSourceText($Flow) {
    switch ("$($Flow.FlowType)".ToLowerInvariant()) {
        'expression' { if ($Flow.Expression) { return $Flow.Expression } else { return "$($Flow.ExpressionText)" } }
        'constant' { return (ConvertTo-CssCxString (Get-CssCxConstantValue $Flow)) }
        default { return (@($Flow.Source) | ForEach-Object { "[$_]" }) -join ', ' }
    }
}

function Get-CssCxFlowAttributeRef($Flow) {
    <# 属性の流れが読むメタバースの属性の名前（小文字） #>
    $names = [System.Collections.Generic.List[string]]::new()
    if ("$($Flow.FlowType)" -ieq 'Direct') { foreach ($s in @($Flow.Source)) { $names.Add("$s".ToLowerInvariant()) } }
    elseif ("$($Flow.FlowType)" -ieq 'Expression' -and $Flow.Expression) {
        foreach ($m in [regex]::Matches($Flow.Expression, '\[([^\[\]]+)\]')) { $names.Add($m.Groups[1].Value.Trim().ToLowerInvariant()) }
    }
    , $names.ToArray()
}

function ConvertTo-CssCxFlowExpression {
    <# 属性の流れ 1 つを Cloud Sync の式にする。戻り値: E（式。値を返さない式は $null）、Constant、Ctx #>
    param($Flow, $Ctx)
    switch ("$($Flow.FlowType)".ToLowerInvariant()) {
        'constant' { return @{ E = (ConvertTo-CssCxString (Get-CssCxConstantValue $Flow)); Constant = $true } }
        'direct' {
            if (@($Flow.Source).Count -ne 1) { throw (New-CssCxError 'Direct の属性の流れの元が 1 つではありません' 'The Direct attribute flow does not have exactly one source') }
            return @{ E = (Resolve-CssCxAttribute $Flow.Source[0] $Ctx); Constant = $false }
        }
        'expression' {
            if (-not $Flow.Expression) { throw (New-CssCxError "式を読めません（変数などを使っています）: $($Flow.ExpressionText)" "Cannot read the expression (it uses variables or similar): $($Flow.ExpressionText)") }
            $node = ConvertFrom-CssConnectExpression $Flow.Expression
            return @{ E = (ConvertTo-CssCxValue $node $Ctx); Constant = $false }
        }
    }
    throw (New-CssCxError "属性の流れの種類 $($Flow.FlowType) は変換できません" "Cannot convert the attribute flow type $($Flow.FlowType)")
}

function Join-CssCxFlow {
    <# 優先順位の高い規則の式を、低いもの（$Rest）の前に重ねる #>
    param($Cand, [AllowNull()][AllowEmptyString()][string]$Rest)
    $E = $Cand.E
    $cond = $Cand.Cond
    $hasRest = -not [string]::IsNullOrEmpty($Rest)
    if ($cond.Const -eq $false) { return $Rest }
    if ($Cand.Auth -or -not $hasRest) {
        if ($cond.Const -eq $true) { return $E }
        return (Format-CssCxIif $cond $E $(if ($hasRest) { $Rest } else { '' }))
    }
    if ($cond.Const -eq $true) {
        if ($Cand.Constant) { return $E }
        # 同じ式を重ねない。Coalesce(X, Coalesce(X, Y)) は Coalesce(X, Y) と同じ（どちらも X の先頭の値か、なければ Y）。
        # Coalesce(X, X) は X と同じにしない（X が空の文字列のとき、Coalesce は値なしを返す）
        if ($Rest.StartsWith("Coalesce($E, ", [StringComparison]::Ordinal)) { return $Rest }
        return "Coalesce($E, $Rest)"
    }
    # 定数はいつも値があるので、Coalesce で包まない
    if ($Cand.Constant) { return (Format-CssCxIif $cond $E $Rest) }
    "Coalesce($(Format-CssCxIif $cond $E ''), $Rest)"
}

function Get-CssConnectConversionPlan {
    <#
    .SYNOPSIS
        読んだ Connect の規則から、Cloud Sync のスキーマへの変更（マッピングの式とスコープフィルター）を決める。スキーマはまだ変えない。
        戻り値: Items（規則と属性の流れごとの結果）、Mappings（Kind、Target、Before、Expression、FlowType）、Scopes（Kind、SourceObject、Groups）
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rules,
        [Parameter(Mandatory)][string]$SchemaJson,
        [string[]]$AdConnectorId,
        [string[]]$EntraConnectorId,
        [ValidateSet('All', 'User', 'Group')][string]$ObjectType = 'All'
    )
    $items = [System.Collections.Generic.List[object]]::new()
    $mappings = [System.Collections.Generic.List[object]]::new()
    $scopes = [System.Collections.Generic.List[object]]::new()
    $work = [System.Collections.Generic.List[object]]::new()
    # 標準の規則の属性の流れと紐付けの条件（組み込みの Connect 2.6.92.0 の分と、読んだファイルの中の標準の規則の分）
    $standard = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:CssConnectStandardKeys))
    foreach ($r in @($Rules | Where-Object { $_.ImmutableTag })) {
        foreach ($f in $r.Flows) { $null = $standard.Add((Get-CssCxStandardKey $r $f)) }
        if ($r.JoinGroups.Count) { $null = $standard.Add((Get-CssCxStandardKey $r -Join)) }
    }
    # 読んだファイルの中の標準の規則（複製で消した流れを見つけるため）
    $stdByName = @{}
    foreach ($r in @($Rules | Where-Object { $_.ImmutableTag })) { $stdByName["$($r.Name)"] = $r }
    $sameAsStandard = Get-CssText 'Connect の標準の規則と同じ属性の流れ（規則の向き、種類、スコープも同じ）なので、変換しません。今の Cloud Sync の式のままです（標準の規則を Synchronization Rules Editor で編集したときの複製に入る、編集していない流れ）' 'Not converted: this attribute flow is the same as in a Connect standard rule (with the same direction, object types, and scope), so the current Cloud Sync expression is kept (a flow that wasn''t edited in the copy that the Synchronization Rules Editor makes when you edit a standard rule)'
    $order = 0
    foreach ($r in $Rules) {
        $order++
        $side = Get-CssConnectRuleSide $r $AdConnectorId $EntraConnectorId
        $typeName = if ($side.Side -eq 'InFromAD') { "$($r.SourceObjectType)" } else { "$($r.TargetObjectType)" }
        $kind = $null; $sourceObject = $null
        switch ($typeName.ToLowerInvariant()) {
            'user' { $kind = 'User'; if ($side.Side -eq 'InFromAD') { $sourceObject = 'user' } }
            'inetorgperson' { $kind = 'User'; $sourceObject = 'inetOrgPerson' }
            'group' { $kind = 'Group'; if ($side.Side -eq 'InFromAD') { $sourceObject = 'group' } }
        }
        $skip = $null
        # Cloud Sync で実現できないもの（書き戻し、共存、向きや種類が分からないもの）は NotConverted にして警告に出す。無効、標準、利用者が選ばなかった種類は Skipped
        $skipStatus = 'Skipped'
        if ($r.Disabled) { $skip = Get-CssText '無効の規則なので変換しません' 'Not converted: the rule is disabled' }
        elseif ($r.ImmutableTag) { $skip = Get-CssText '標準の規則（ImmutableTag がある）なので変換しません。Cloud Sync の既定のマッピングとスコープに当たります' 'Not converted: this is a standard rule (it has an ImmutableTag). It corresponds to the default Cloud Sync mappings and scope' }
        elseif (-not $side.Side) { $skipStatus = 'NotConverted'; $skip = Get-CssText "向き（Direction）が分からないので変換しません: $($r.Direction)" "Not converted: unknown direction: $($r.Direction)" }
        elseif ("$($r.LinkType)" -ieq 'JoinNoFlow') { $skip = Get-CssText 'JoinNoFlow の規則（属性を流さない規則）なので変換しません' 'Not converted: this is a JoinNoFlow rule (it does not flow attributes)' }
        elseif ($side.Side -eq 'InFromEntra') { $skipStatus = 'NotConverted'; $skip = Get-CssText 'Entra から受け取る規則（書き戻しや共存のための規則）なので変換しません' 'Not converted: this rule receives from Entra (for writeback or coexistence)' }
        elseif ($side.Side -eq 'OutToAD') { $skipStatus = 'NotConverted'; $skip = Get-CssText 'AD に送る規則（書き戻し）なので変換しません' 'Not converted: this rule sends to AD (writeback)' }
        elseif (-not $kind) { $skipStatus = 'NotConverted'; $skip = Get-CssText "オブジェクトの種類 $typeName は変換しません（ユーザー、inetOrgPerson、グループだけ）" "Not converted: the object type $typeName is not supported (only users, inetOrgPerson, and groups)" }
        elseif ($ObjectType -ne 'All' -and $kind -ne $ObjectType) { $skip = Get-CssText "オブジェクトの種類が $ObjectType でないので変換しません" "Not converted: the object type is not $ObjectType" }
        if ($skip) {
            $items.Add((New-CssCxItem -Rule $r -Kind 'Rule' -Status $skipStatus -Notes @($skip) -ObjectType $kind))
            # 有効な標準の規則は変換しないが、属性の流れを優先順位の位置に置く（独自の規則の優先順位がそれより低いとき、標準の規則が先に効く）
            if ($r.ImmutableTag -and -not $r.Disabled -and $side.Side -in 'InFromAD', 'OutToEntra' -and $kind -and ($ObjectType -eq 'All' -or $kind -eq $ObjectType) -and "$($r.LinkType)" -ine 'JoinNoFlow') {
                $work.Add([pscustomobject]@{ Rule = $r; Side = $side.Side; Kind = $kind; SourceObject = $sourceObject; Order = $order; Notes = @(); StandardRule = $true })
            }
            continue
        }
        $ruleNotes = [System.Collections.Generic.List[string]]::new()
        if ($side.Guessed) {
            $dirText = if ($side.Side -eq 'InFromAD') { Get-CssText 'AD から受け取る規則' 'a rule that receives from AD' } else { Get-CssText 'Entra に送る規則' 'a rule that sends to Entra' }
            $ruleNotes.Add((Get-CssText "コネクタが分からないので、$dirText として扱いました（CLI では -AdConnectorId か -EntraConnectorId で指定できます）" "The connector is unknown, so this was treated as $dirText (in the CLI, you can specify -AdConnectorId or -EntraConnectorId)"))
        }
        if ($null -eq $r.Precedence) { $ruleNotes.Add((Get-CssText "優先順位（$($r.PrecedenceText)）が分からないので、ほかの規則より低いものとしました" "The precedence ($($r.PrecedenceText)) is unknown, so this rule was treated as lower than the others")) }
        if ("$($r.LinkType)" -ieq 'Provision') { $ruleNotes.Add((Get-CssText 'オブジェクトを作る規則（Provision）です。Cloud Sync は、スコープの中のオブジェクトをすべて作ります' 'This rule creates objects (Provision). Cloud Sync creates every object in scope')) }
        if ($r.JoinGroups.Count) {
            if ($standard.Contains((Get-CssCxStandardKey $r -Join))) {
                $items.Add((New-CssCxItem -Rule $r -Kind 'Join' -Status 'Skipped' -ObjectType $kind -Notes @(Get-CssText 'Connect の標準の規則と同じ紐付けの条件なので、変換しません。Cloud Sync はソースアンカー（objectGUID か mS-DS-ConsistencyGuid）で紐付けます' 'Not converted: these join conditions are the same as in a Connect standard rule. Cloud Sync matches objects by the source anchor (objectGUID or mS-DS-ConsistencyGuid)')))
            }
            else {
                $items.Add((New-CssCxItem -Rule $r -Kind 'Join' -Status 'NotConverted' -ObjectType $kind -Notes @(Get-CssText '紐付けの条件（Join）は変換しません。Cloud Sync はソースアンカー（objectGUID か mS-DS-ConsistencyGuid）で紐付けます' 'Join conditions are not converted. Cloud Sync matches objects by the source anchor (objectGUID or mS-DS-ConsistencyGuid)')))
            }
        }
        $work.Add([pscustomobject]@{ Rule = $r; Side = $side.Side; Kind = $kind; SourceObject = $sourceObject; Order = $order; Notes = $ruleNotes.ToArray(); StandardRule = $false })
        # Synchronization Rules Editor の複製（名前は「元の名前 - Cloned - 日時」）で、無効になった元の規則にあって複製にない属性の流れ
        if ("$($r.Name)" -match '^(.+) - Cloned - ' -and $stdByName.ContainsKey($Matches[1]) -and $stdByName[$Matches[1]].Disabled) {
            $orig = $stdByName[$Matches[1]]
            $have = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($f in $r.Flows) { $null = $have.Add("$($f.Destination)") }
            foreach ($f in $orig.Flows) {
                if ($have.Contains("$($f.Destination)")) { continue }
                $null = $have.Add("$($f.Destination)")
                $items.Add((New-CssCxItem -Rule $r -Kind 'Flow' -ObjectType $kind -Destination "$($f.Destination)" -Source (Get-CssCxFlowSourceText $f) -Status 'NotConverted' -Notes @(Get-CssText "元の標準の規則（$($orig.Name)）にある $($f.Destination) の属性の流れが、この複製にありません。複製で消したとみられます。Connect では、ほかの規則が流さなければ、この属性は流れなくなります。Cloud Sync のマッピングは消さず、今の式のままにします" "The flow to $($f.Destination) in the original standard rule ($($orig.Name)) is not in this copy, so it seems to have been removed in the copy. In Connect, the attribute no longer flows unless another rule flows it. The Cloud Sync mapping is not removed and keeps its current expression")))
            }
        }
    }

    foreach ($k in 'User', 'Group') {
        $kw = @($work | Where-Object { $_.Kind -eq $k } | Sort-Object @{ e = { if ($_.Side -eq 'InFromAD') { 0 } else { 1 } } }, @{ e = { if ($null -eq $_.Rule.Precedence) { [int]::MaxValue } else { $_.Rule.Precedence } } }, Order)
        if (-not $kw.Count) { continue }
        $model = try { ConvertTo-CssSchemaModel -Json $SchemaJson -Kind $k } catch { $null }
        if (-not $model) {
            $target = Get-CssKindTarget $k
            foreach ($w in @($kw | Where-Object { -not $_.StandardRule })) { $items.Add((New-CssCxItem -Rule $w.Rule -Kind 'Rule' -Status 'NotConverted' -ObjectType $k -Notes @(Get-CssText "スキーマに $target 向けの object mapping がありません" "The schema has no object mapping for $target"))) }
            continue
        }
        $ad = [System.Collections.Generic.Dictionary[string, object]]::new()
        foreach ($a in $model.SourceAttributes) { $ad[$a.Name.ToLowerInvariant()] = $a }
        $targets = Get-CssConnectTargetAttribute -Json $SchemaJson -Kind $k
        $kindLabel = if ($k -eq 'Group') { Get-CssText 'グループ' 'group' } else { Get-CssText 'ユーザー' 'user' }

        # 送信の規則が読むメタバースの属性
        $outRefs = @{}
        foreach ($w in @($kw | Where-Object { $_.Side -eq 'OutToEntra' -and -not $_.StandardRule })) {
            foreach ($f in $w.Rule.Flows) {
                if ($standard.Contains((Get-CssCxStandardKey $w.Rule $f))) { continue }
                foreach ($x in (Get-CssCxFlowAttributeRef $f)) { $outRefs[$x] = $true }
            }
            foreach ($g in $w.Rule.ScopeGroups) { foreach ($cl in @($g)) { $outRefs["$($cl.Attribute)".ToLowerInvariant()] = $true } }
        }

        $byTarget = [ordered]@{}
        $cloudFiltered = [ordered]@{}
        $mvSub = @{}
        $mvChanged = @{}
        $mvCandidates = [ordered]@{}
        foreach ($phase in 'InFromAD', 'OutToEntra') {
            foreach ($w in @($kw | Where-Object { $_.Side -eq $phase })) {
                $r = $w.Rule
                $mode = if ($phase -eq 'InFromAD') { 'In' } else { 'Out' }
                foreach ($f in $r.Flows) {
                    $dest = "$($f.Destination)"
                    $dkey = $dest.ToLowerInvariant()
                    $base = @{ Rule = $r; Kind = 'Flow'; ObjectType = $k; Destination = $dest; Source = (Get-CssCxFlowSourceText $f); Line = $f.Line }
                    if ($w.StandardRule -or $standard.Contains((Get-CssCxStandardKey $r $f))) {
                        # 標準の規則そのものは、規則ごとに「変換しない」と出してあるので、流れごとには出さない
                        if (-not $w.StandardRule) { $items.Add((New-CssCxItem @base -Status 'Skipped' -Notes @($sameAsStandard))) }
                        # 変換はしないが、優先順位の位置は残す。これより優先順位の低い規則は、この流れが値を返さないときだけ使われるので、
                        # 今の Cloud Sync の式を返すものとして、その位置に重ねる（ターゲット属性ごとに重ねるところで使う）
                        if ($w.SourceObject -ne 'inetOrgPerson' -and $dkey -notin 'cloudnoflow', 'cloudfiltered', 'sourceanchor', 'sourceanchorbinary', 'cloudanchor') {
                            $pt = Resolve-CssConnectTarget $dest $targets $model
                            $pctx = New-CssCxContext -Mode $mode -AdAttributes $ad -MvSubstitute $mvSub -MvChanged $mvChanged -Kind $k
                            $pcond = New-CssCxConstCond $true
                            $perr = $null
                            try { $pcond = ConvertTo-CssCxScopeCondition $r.ScopeGroups $pctx } catch [CssConnectNotConverted] { $perr = $_.Exception.Message }
                            # 送信の規則が、メタバースの同じ属性だけを読むもの（Direct か、IIF(IsNullOrEmpty([x]), IgnoreThisFlow, [x]) など）は、受信の規則の結果を渡す
                            $pass = $false
                            $passSource = $null
                            if ("$($f.FlowType)" -ieq 'Direct' -and @($f.Source).Count -eq 1) { $passSource = "$(@($f.Source)[0])" }
                            elseif ("$($f.FlowType)" -ieq 'Expression' -and ($f.Expression -replace '\s', '') -match '^(?i)IIF\(IsNullOrEmpty\(\[([^\[\]]+)\]\),IgnoreThisFlow,\[([^\[\]]+)\]\)$' -and $Matches[1] -ieq $Matches[2]) { $passSource = $Matches[1] }
                            if ($mode -eq 'Out' -and $pt -and $passSource) {
                                $st = Resolve-CssConnectTarget $passSource $targets $model
                                $pass = [bool]($st -and $st.Name -ieq $pt.Name)
                            }
                            $ph = [pscustomobject]@{ Work = $w; Flow = $f; E = $null; Constant = $false; Cond = $pcond; Auth = $false; Ctx = $pctx; Base = $base; Standard = $true; PassThrough = $pass; PassSource = $passSource; CondError = $perr }
                            if ($pt -and $pt.Type -ine 'Reference') {
                                if (-not $byTarget.Contains($pt.Name)) { $byTarget[$pt.Name] = [System.Collections.Generic.List[object]]::new() }
                                $byTarget[$pt.Name].Add($ph)
                            }
                            elseif (-not $pt -and $mode -eq 'In' -and $outRefs.ContainsKey($dkey)) {
                                if (-not $mvCandidates.Contains($dkey)) { $mvCandidates[$dkey] = [System.Collections.Generic.List[object]]::new() }
                                $mvCandidates[$dkey].Add($ph)
                            }
                        }
                        continue
                    }
                    if ($dkey -eq 'cloudnoflow') { $items.Add((New-CssCxItem @base -Status 'Skipped' -Notes @(Get-CssText 'cloudNoFlow（共存のための目印）は変換しません' 'cloudNoFlow (a marker for coexistence) is not converted'))); continue }
                    if ($dkey -eq 'cloudfiltered') {
                        if ($mode -ne 'In') { $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(Get-CssText '送信の規則の cloudFiltered は変換しません' 'cloudFiltered in an outbound rule is not converted'))); continue }
                        $key = $w.SourceObject
                        if (-not $cloudFiltered.Contains($key)) { $cloudFiltered[$key] = [System.Collections.Generic.List[object]]::new() }
                        $cloudFiltered[$key].Add([pscustomobject]@{ Work = $w; Flow = $f })
                        continue
                    }
                    if ($dkey -in 'sourceanchor', 'sourceanchorbinary', 'cloudanchor') {
                        $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(Get-CssText 'ソースアンカーを決める規則は変換しません。Cloud Sync のソースアンカーを変えると、Entra の既存のオブジェクトと紐付かなくなることがあります' 'Rules that set the source anchor are not converted. Changing the Cloud Sync source anchor can break matching with existing objects in Entra')))
                        continue
                    }
                    if ($f.ValueMergeType -and $f.ValueMergeType -notin 'Update', '') {
                        $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(Get-CssText "値のまとめ方 $($f.ValueMergeType)（複数の規則の値を合わせる）は、Cloud Sync で書けません" "The value merge type $($f.ValueMergeType) (combining values from several rules) cannot be written in Cloud Sync")))
                        continue
                    }
                    if ($w.SourceObject -eq 'inetOrgPerson') {
                        $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(Get-CssText 'inetOrgPerson だけの規則の属性の流れは変換しません。Cloud Sync では user と inetOrgPerson のマッピングを同じ式にする必要があり、user にも入ってしまいます' 'Attribute flows of rules only for inetOrgPerson are not converted. Cloud Sync needs the same expression in the user and inetOrgPerson mappings, so the flow would also apply to users')))
                        continue
                    }
                    $t = Resolve-CssConnectTarget $dest $targets $model
                    $ctx = New-CssCxContext -Mode $mode -AdAttributes $ad -MvSubstitute $mvSub -MvChanged $mvChanged -Kind $k
                    foreach ($nt in $w.Notes) { $ctx.Notes.Add($nt) }
                    try {
                        $fx = ConvertTo-CssCxFlowExpression $f $ctx
                        $cond = ConvertTo-CssCxScopeCondition $r.ScopeGroups $ctx
                        if ($ctx.Fall -and $ctx.Auth) { throw (New-CssCxError 'NULL と AuthoritativeNull を両方使う式は変換できません' 'Cannot convert an expression that uses both NULL and AuthoritativeNull') }
                    }
                    catch [CssConnectNotConverted] {
                        $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(@($ctx.Notes) + @($_.Exception.Message))))
                        continue
                    }
                    $cand = [pscustomobject]@{ Work = $w; Flow = $f; E = $fx.E; Constant = $fx.Constant; Cond = $cond; Auth = $ctx.Auth; Ctx = $ctx; Base = $base; Standard = $false; PassThrough = $false; CondError = $null }
                    # NULL だけの式は、次の規則に任せる（変換しない）。AuthoritativeNull は値を消すので、重ねるときに IIF(条件, , 残り) にする
                    if ($null -eq $cand.E -and -not $cand.Auth) {
                        $items.Add((New-CssCxItem @base -Status 'Skipped' -Notes @(@($ctx.Notes) + @(Get-CssText '式が値を返さない（NULL）ので変換しません' 'Not converted: the expression returns no value (NULL)'))))
                        continue
                    }
                    if (-not $t) {
                        if ($mode -eq 'In' -and $outRefs.ContainsKey($dkey)) {
                            if (-not $mvCandidates.Contains($dkey)) { $mvCandidates[$dkey] = [System.Collections.Generic.List[object]]::new() }
                            $mvCandidates[$dkey].Add($cand)
                            continue
                        }
                        $items.Add((New-CssCxItem @base -Status 'NotConverted' -Notes @(Get-CssText "$dest に当たる属性が、Cloud Sync の$($kindLabel)にありません" "Cloud Sync $($kindLabel)s have no attribute that corresponds to $dest")))
                        continue
                    }
                    if ($t.Type -ieq 'Reference') {
                        $items.Add((New-CssCxItem @base -Target $t.Name -Status 'NotConverted' -Notes @(Get-CssText "$($t.Name) は参照の属性なので変換しません" "$($t.Name) is a reference attribute, so it is not converted")))
                        continue
                    }
                    if ($mode -eq 'In') { $mvChanged[$dkey] = $true }
                    if (-not $byTarget.Contains($t.Name)) { $byTarget[$t.Name] = [System.Collections.Generic.List[object]]::new() }
                    $byTarget[$t.Name].Add($cand)
                }
            }
            if ($phase -ne 'InFromAD') { continue }
            # Cloud Sync にないメタバースの属性を、送信の規則の式で使えるようにする（条件のない規則 1 つで作るものだけ）
            foreach ($mv in @($mvCandidates.Keys)) {
                $list = @($mvCandidates[$mv])
                # 優先順位の低いほうにある標準の流れは、結果を変えない
                $lastReal = -1
                for ($i = 0; $i -lt $list.Count; $i++) { if (-not $list[$i].Standard) { $lastReal = $i } }
                if ($lastReal -lt 0) { continue }
                $list = @($list[0..$lastReal])
                $first = $list[0]
                if ($list.Count -eq 1 -and $first.Cond.Const -eq $true -and -not $first.Ctx.Fall -and -not $first.Auth) {
                    $mvSub[$mv] = $first.E
                    $b = $first.Base
                    $items.Add((New-CssCxItem @b -Status 'Converted' -Expression $first.E -Notes @(@($first.Ctx.Notes) + @(Get-CssText 'Cloud Sync にない属性なので、この属性を読む送信の規則の式に入れます' 'This attribute does not exist in Cloud Sync, so it is put into the expressions of the outbound rules that read it'))))
                    continue
                }
                foreach ($cd in @($list | Where-Object { -not $_.Standard })) {
                    $b = $cd.Base
                    $items.Add((New-CssCxItem @b -Status 'NotConverted' -Notes @(Get-CssText "Cloud Sync にない属性 $($b.Destination) を、条件つきか複数の規則、または値を返さないことがある式で作っているので、送信の規則の式に入れられません" "The attribute $($b.Destination), which does not exist in Cloud Sync, is set conditionally, by several rules, or by an expression that can return no value, so it cannot be put into the expressions of outbound rules")))
                }
            }
        }

        # ターゲット属性ごとに、優先順位の順に重ねる（送信の規則 → 受信の規則 → 今の Cloud Sync の式）
        foreach ($tk in @($byTarget.Keys)) {
            $sorted = @($byTarget[$tk] | Sort-Object @{ e = { if ($_.Work.Side -eq 'OutToEntra') { 0 } else { 1 } } }, @{ e = { if ($null -eq $_.Work.Rule.Precedence) { [int]::MaxValue } else { $_.Work.Rule.Precedence } } }, @{ e = { $_.Work.Order } }, @{ e = { $_.Flow.Line } })
            # 変換する規則（標準の規則と同じ流れは、優先順位の位置を示すだけ）
            $cands = @($sorted | Where-Object { -not $_.Standard })
            if (-not $cands.Count) { continue }
            $before = if ($model.Effective.Contains($tk)) { $model.Effective[$tk].Expression } else { $null }
            $t = $targets[$tk.ToLowerInvariant()]
            $common = [System.Collections.Generic.List[string]]::new()
            $final = $null
            # 重ねる順: 送信の規則 → 受信の規則 → 今の Cloud Sync の式（$null の印）。
            # 標準の規則と同じ送信の流れが、メタバースの同じ属性をそのまま流すとき（Direct）は、その位置に受信の規則と今の式が入る。
            # それより優先順位の低い送信の規則は、その値がないときだけ使われるので、今の式の後ろに回す
            $outs = @($sorted | Where-Object { $_.Work.Side -eq 'OutToEntra' })
            $ins = @($sorted | Where-Object { $_.Work.Side -ne 'OutToEntra' })
            $pi = -1
            for ($i = 0; $i -lt $outs.Count; $i++) { if ($outs[$i].Standard -and $outs[$i].PassThrough) { $pi = $i; break } }
            $above = [System.Collections.Generic.List[object]]::new()
            $belowReal = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $outs.Count; $i++) {
                if ($pi -lt 0 -or $i -lt $pi) { $above.Add($outs[$i]) }
                elseif ($i -gt $pi -and -not $outs[$i].Standard) { $belowReal.Add($outs[$i]) }
            }
            $seq = [System.Collections.Generic.List[object]]::new()
            foreach ($c in $above) { $seq.Add($c) }
            foreach ($c in $ins) { $seq.Add($c) }
            $seq.Add($null)
            foreach ($c in $belowReal) { $seq.Add($c) }
            # 標準の流れは、それと今の式の印のあいだに変換する規則があるときだけ残す（ほかは結果を変えない）
            $layer = [System.Collections.Generic.List[object]]::new()
            $realAfter = $false
            for ($i = $seq.Count - 1; $i -ge 0; $i--) {
                $c = $seq[$i]
                if ($null -eq $c) { $realAfter = $false; $layer.Insert(0, $c); continue }
                if (-not $c.Standard) { $realAfter = $true; $layer.Insert(0, $c); continue }
                if ($realAfter) { $layer.Insert(0, $c) }
            }
            $kept = @($layer | Where-Object { $null -ne $_ -and $_.Standard })
            try {
                foreach ($ph in $kept) {
                    if ($ph.CondError) { throw (New-CssCxError "優先順位が上の標準の規則（$($ph.Work.Rule.Name)）も $($ph.Flow.Destination) に流していて、その規則のスコープを変換できないので、変換しません: $($ph.CondError)" "Not converted: a standard rule with higher precedence ($($ph.Work.Rule.Name)) also flows to $($ph.Flow.Destination), and its scope cannot be converted: $($ph.CondError)") }
                }
                if ($kept.Count) {
                    $names = (@($kept | ForEach-Object { "$($_.Work.Rule.Name)" }) | Select-Object -Unique) -join ', '
                    if ($before) {
                        foreach ($ph in $kept) {
                            $ph.E = $before
                            foreach ($nt in $ph.Ctx.Notes) { $x = "$($ph.Work.Rule.Name): $nt"; if (-not $common.Contains($x)) { $common.Add($x) } }
                        }
                        $common.Add((Get-CssText "優先順位が上の標準の規則（$names）も、この属性に流しています。その流れは今の Cloud Sync の式と同じ値を返すものとして、優先順位の順に重ねました" "Standard rules with higher precedence ($names) also flow to this attribute. Their flows were layered in order of precedence, as returning the same value as the current Cloud Sync expression"))
                    }
                    else {
                        foreach ($ph in $kept) { $null = $layer.Remove($ph) }
                        $common.Add((Get-CssText "優先順位が上の標準の規則（$names）も、この属性に流しています。今の Cloud Sync にこの属性のマッピングがないので、その流れは重ねていません。その規則が値を返すとき、Connect とは結果が違います" "Standard rules with higher precedence ($names) also flow to this attribute. The current Cloud Sync schema has no mapping for this attribute, so their flows were not layered. When those rules return a value, the result differs from Connect"))
                    }
                }
                if ($belowReal.Count) {
                    $ptr = $outs[$pi]
                    # そのまま流す規則のスコープは、優先順位の低い送信の規則を使うかどうかに関わる
                    if ($ptr.CondError) { throw (New-CssCxError "優先順位が上の標準の送信の規則（$($ptr.Work.Rule.Name)）のスコープを変換できないので、変換できません: $($ptr.CondError)" "Cannot convert: the scope of a standard outbound rule with higher precedence ($($ptr.Work.Rule.Name)) cannot be converted: $($ptr.CondError)") }
                    foreach ($nt in $ptr.Ctx.Notes) { $x = "$($ptr.Work.Rule.Name): $nt"; if (-not $common.Contains($x)) { $common.Add($x) } }
                    if ($ptr.Cond.Const -ne $true) {
                        $common.Add((Get-CssText "$($ptr.Work.Rule.Name) のスコープの条件が成り立たないときも、優先順位の低い送信の規則は、今の Cloud Sync の式が値を返さないときだけ使います（Connect では、その条件が成り立たなければ優先順位の低い規則を使います）" "Even when the scope condition of $($ptr.Work.Rule.Name) doesn't hold, the outbound rules with lower precedence are used only when the current Cloud Sync expression returns no value (in Connect, the rules with lower precedence are used when that condition doesn't hold)"))
                    }
                    $common.Add((Get-CssText "優先順位が上の標準の送信の規則（$($ptr.Work.Rule.Name)）が、メタバースの $($ptr.PassSource) をそのまま流しています。それより優先順位の低い送信の規則の式は、今の Cloud Sync の式が値を返さないときだけ使います" "A standard outbound rule with higher precedence ($($ptr.Work.Rule.Name)) flows the metaverse attribute $($ptr.PassSource) as is. The expressions of outbound rules with lower precedence are used only when the current Cloud Sync expression returns no value"))
                }
                $parts = @($layer | Where-Object { $null -ne $_ })
                if ($t.Multivalued) {
                    $one = $cands[0]
                    if ($parts.Count -ne 1 -or $belowReal.Count -or $one.Cond.Const -ne $true -or $one.Ctx.Fall) {
                        throw (New-CssCxError "$tk は複数値の属性なので、スコープの条件がなく、いつも値を返す規則 1 つだけを変換できます（Cloud Sync の IIF と Coalesce は複数値の先頭だけを返します）" "$tk is multi-valued, so only a single rule without scope conditions that always returns a value can be converted (Cloud Sync IIF and Coalesce return only the first of multiple values)")
                    }
                    $final = $one.E
                    if ($before) { $common.Add((Get-CssText '値がないとき、今の Cloud Sync の式の値にはなりません（複数値の属性なので重ねません）' 'When there is no value, the current Cloud Sync expression is not used (multi-valued attributes are not layered)')) }
                }
                else {
                    $rest = $null
                    for ($i = $layer.Count - 1; $i -ge 0; $i--) {
                        $c = $layer[$i]
                        if ($null -eq $c) {
                            if ($before) { $rest = if ([string]::IsNullOrEmpty($rest)) { $before } else { "Coalesce($before, $rest)" } }
                            continue
                        }
                        $rest = Join-CssCxFlow $c $rest
                    }
                    $final = $rest
                    if ($cands.Count -gt 1) { $common.Add((Get-CssText "この属性を変える規則 $($cands.Count) 個を、優先順位の順に重ねました" "The $($cands.Count) rules that change this attribute were layered in order of precedence")) }
                    if ($parts.Count -gt 1 -and @($parts | Where-Object { -not $_.Constant }).Count -gt 1) {
                        $common.Add((Get-CssText 'Cloud Sync の Coalesce は引数をすべて評価します。重ねた式のどれかが失敗すると、優先順位が上の規則が値を返すときも、式全体が失敗します' 'Cloud Sync Coalesce evaluates all of its arguments. If any of the layered expressions fails, the whole expression fails, even when a rule with higher precedence returns a value'))
                    }
                }
                if (-not $final) {
                    if (@($cands | Where-Object { $_.Auth }).Count) { throw (New-CssCxError 'いつも値を消す（AuthoritativeNull）式になりました。Cloud Sync の式は、いつも値なしにすることを書けません' 'The result is an expression that always clears the value (AuthoritativeNull). A Cloud Sync expression cannot be written to always return no value') }
                    throw (New-CssCxError 'どの規則も当てはまらない式になりました' 'The result is an expression to which no rule applies')
                }
                $p = ConvertTo-CssParseableExpression $final
                $prog = Get-CssSimProgram $p.Expression
                if ($prog.Node -and $prog.Node.K -eq 'fail') { throw (New-CssCxError "変換した式を Cloud Sync が受け付けない見込みです: $($prog.Node.M)" "Cloud Sync is not expected to accept the converted expression: $($prog.Node.M)") }
                if ($final.Length -gt 4000) { $common.Add((Get-CssText "変換した式が長くなりました（$($final.Length) 文字）" "The converted expression is long ($($final.Length) characters)")) }
            }
            catch [CssConnectNotConverted] {
                $msg = $_.Exception.Message
                foreach ($cd in $cands) { $b = $cd.Base; $items.Add((New-CssCxItem @b -Target $tk -Status 'NotConverted' -Notes @(@($cd.Ctx.Notes) + @($msg)))) }
                continue
            }
            $flowType = $null
            if (@($cands | Where-Object { $_.Flow.ExecuteOnce }).Count) {
                if ($parts.Count -eq 1 -and -not $belowReal.Count -and $cands[0].Cond.Const -eq $true) { $flowType = 'ObjectAddOnly' }
                else { $common.Add((Get-CssText '作るときに 1 回だけ流す設定（ExecuteOnce）は、規則が重なるときとスコープの条件があるときは変換しません' 'The setting that flows a value only once when the object is created (ExecuteOnce) is not converted when rules are layered or have scope conditions')) }
            }
            $mappings.Add([pscustomobject]@{ Kind = $k; Target = $tk; Before = $before; Expression = $final; FlowType = $flowType; Rules = @($cands | ForEach-Object { "$($_.Work.Rule.Name)" }) })
            foreach ($cd in $cands) {
                $notes = @(@($cd.Ctx.Notes) + @($common))
                $status = if ($notes.Count) { 'Approximate' } else { 'Converted' }
                $b = $cd.Base
                $items.Add((New-CssCxItem @b -Target $tk -Status $status -Expression $final -Notes $notes))
            }
        }

        # cloudFiltered を決める規則を、object mapping ごとのスコープフィルターにする
        foreach ($so in @($cloudFiltered.Keys)) {
            $list = @($cloudFiltered[$so] | Sort-Object @{ e = { if ($null -eq $_.Work.Rule.Precedence) { [int]::MaxValue } else { $_.Work.Rule.Precedence } } }, @{ e = { $_.Work.Order } })
            $ctx = New-CssCxContext -Mode 'In' -AdAttributes $ad
            $om = if ($model.ObjectMappings.Contains($so)) { $model.ObjectMappings[$so] } else { $null }
            $bases = @(foreach ($c in $list) { @{ Rule = $c.Work.Rule; Kind = 'Scope'; ObjectType = $k; Destination = 'cloudFiltered'; Source = (Get-CssCxFlowSourceText $c.Flow); Line = $c.Flow.Line } })
            try {
                if (-not $om) { throw (New-CssCxError "スキーマに AD の $so の object mapping がありません" "The schema has no object mapping for the AD $so") }
                # 同期するもの = 優先順位の順に見て、最初に当てはまる規則が False にするもの、または、どの規則も当てはまらないもの
                $d = [System.Collections.Generic.List[object]]::new()
                $notPrev = [System.Collections.Generic.List[object]]::new()
                $notPrev.Add((New-CssCxTerm))
                $positive = $false
                foreach ($c in $list) {
                    foreach ($nt in $c.Work.Notes) { if (-not $ctx.Notes.Contains($nt)) { $ctx.Notes.Add($nt) } }
                    if ("$($c.Flow.FlowType)" -ine 'Constant') { throw (New-CssCxError "式で cloudFiltered を決める規則（$($c.Work.Rule.Name)）は変換できません。スコープの条件と、True か False の定数にしてください" "A rule that sets cloudFiltered with an expression ($($c.Work.Rule.Name)) cannot be converted. Use scope conditions and the constant True or False") }
                    $val = Get-CssCxConstantValue $c.Flow
                    if ($val -notin 'True', 'False') { throw (New-CssCxError "cloudFiltered の値（$val）が True でも False でもありません" "The cloudFiltered value ($val) is neither True nor False") }
                    $ci = ConvertTo-CssCxDnf $c.Work.Rule.ScopeGroups
                    if ($val -ieq 'False') {
                        $positive = $true
                        foreach ($x in (Join-CssCxDnfAnd $ci $notPrev)) { $d.Add($x) }
                    }
                    $notPrev = Join-CssCxDnfAnd $notPrev (Get-CssCxDnfNot $ci)
                }
                foreach ($x in $notPrev) { $d.Add($x) }
                $d = Get-CssCxDnfUnique $d
                if ($d.Count -eq 0) { throw (New-CssCxError 'この規則のとおりだと、だれも同期されません。Cloud Sync の空のスコープフィルターは全員を対象にするので、変換しません' 'With these rules, nothing is synced. An empty Cloud Sync scoping filter means everything is in scope, so this is not converted') }
                if ($d.Count -eq 1 -and $d[0].Lits.Count -eq 0) {
                    foreach ($b in $bases) { $items.Add((New-CssCxItem @b -Target $so -Status 'Converted' -Notes @(@($ctx.Notes) + @(Get-CssText 'この規則では、同期するものは変わりません' 'These rules do not change what is synced')))) }
                    continue
                }
                $terms = @(foreach ($term in $d) { , @(foreach ($l in $term.Lits) { ConvertTo-CssCxFilterClause $l $ad $ctx }) })
                $existing = @($om.ScopeGroups | Where-Object { $null -ne $_ })
                $groups = [System.Collections.Generic.List[object]]::new()
                if ($existing.Count -eq 0) {
                    $i = 0
                    foreach ($clauses in $terms) { $i++; $groups.Add([ordered]@{ name = "ConnectSyncRules$i"; clauses = @($clauses) }) }
                }
                else {
                    foreach ($eg in $existing) {
                        $j = 0
                        foreach ($clauses in $terms) {
                            $j++
                            $nm = if ($terms.Count -eq 1) { "$($eg.name)" } else { "$($eg.name)-$j" }
                            $groups.Add([ordered]@{ name = $nm; clauses = @(@($eg.clauses) + @($clauses)) })
                        }
                    }
                }
                if ($groups.Count -gt $script:CssCxMaxScopeGroups) { throw (New-CssCxError "スコープフィルターのグループが $($groups.Count) 個になるので変換しません（上限は $script:CssCxMaxScopeGroups 個）" "Not converted: the scoping filter would have $($groups.Count) groups (the limit is $script:CssCxMaxScopeGroups)") }
                if ($positive) {
                    Add-CssCxNote $ctx 'cloudFiltered を False にする規則（同期するものを選ぶ規則）は、Connect では標準の除外（重要なシステム オブジェクトなど）より優先されます。変換したスコープは、Cloud Sync の今の除外を残したまま条件を足します' 'Rules that set cloudFiltered to False (rules that select what to sync) take precedence over the standard exclusions (such as critical system objects) in Connect. The converted scope keeps the current Cloud Sync exclusions and adds the conditions'
                }
                $summary = (@(foreach ($clauses in $terms) { '(' + (@(foreach ($cl in $clauses) { "$($cl.sourceOperandName) $($cl.operatorName)$(if ($cl.targetOperand) { ' ' + (@($cl.targetOperand.values) -join ', ') })" }) -join ' AND ') + ')' }) -join ' OR ')
                $scopes.Add([pscustomobject]@{ Kind = $k; SourceObject = $so; Before = $existing.Count; After = $groups.Count; Added = $summary; Groups = $groups.ToArray(); Rules = @($list | ForEach-Object { "$($_.Work.Rule.Name)" }) })
                $detail = Get-CssText "スコープフィルターのグループ $($existing.Count) 個を $($groups.Count) 個にします。足す条件: $summary" "The scoping filter goes from $($existing.Count) groups to $($groups.Count). Added conditions: $summary"
                $status = if ($ctx.Notes.Count) { 'Approximate' } else { 'Converted' }
                foreach ($b in $bases) { $items.Add((New-CssCxItem @b -Target $so -Status $status -Expression $summary -Notes @(@($detail) + @($ctx.Notes)))) }
            }
            catch [CssConnectNotConverted] {
                $msg = $_.Exception.Message
                foreach ($b in $bases) { $items.Add((New-CssCxItem @b -Target $so -Status 'NotConverted' -Notes @(@($ctx.Notes) + @($msg)))) }
            }
        }
    }
    [pscustomobject]@{ Items = $items.ToArray(); Mappings = $mappings.ToArray(); Scopes = $scopes.ToArray() }
}

#endregion

#region スキーマに入れる

function ConvertTo-CssConnectSourceJson {
    <#
        変換した式から、マッピングの source の JSON を作る。文字列の定数はローカルで作り、それ以外は ConvertTo-CssMappingSourceJson（parseExpression）。
        IIF の空の引数（値なし）は parseExpression が受け付けないので、目印（文字列か、入力にない属性）にして解析し、結果から目印の引数を除く（ジョブのスキーマでも、空の引数は parameters にない）
    #>
    param([Parameter(Mandatory)][string]$Expression)
    $e = $Expression.Trim()
    if ($e -match '^"((?:[^"\\]|\\.)*)"$') {
        $value = $Matches[1] -replace '\\(.)', '$1'
        return ([ordered]@{ expression = $e; name = $value; type = 'Constant'; parameters = @() } | ConvertTo-Json -Compress)
    }
    $p = ConvertTo-CssParseableExpression $e
    $json = ConvertTo-CssMappingSourceJson $p.Expression
    if (-not $p.Rewritten) { return $json }
    $marker = " `"$script:CssNoValueMarker`""
    $root = [System.Text.Json.Nodes.JsonNode]::Parse($json)
    $stack = [System.Collections.Generic.Stack[System.Text.Json.Nodes.JsonNode]]::new()
    $stack.Push($root)
    while ($stack.Count) {
        $n = $stack.Pop()
        $x = "$($n['expression'])"
        if ($x.Contains($script:CssNoValueMarker)) { $n['expression'] = [System.Text.Json.Nodes.JsonValue]::Create($x.Replace($marker, '').Replace(" [$script:CssNoValueMarker]", '').Replace("`"$script:CssNoValueMarker`"", '').Replace("[$script:CssNoValueMarker]", '')) }
        $params = $n['parameters']
        if (-not $params) { continue }
        $arr = $params.AsArray()
        for ($i = $arr.Count - 1; $i -ge 0; $i--) {
            $v = $arr[$i]['value']
            if (-not $v) { continue }
            if ("$($v['type'])" -in 'Constant', 'Attribute' -and "$($v['name'])" -eq $script:CssNoValueMarker) { $arr.RemoveAt($i); continue }
            $stack.Push($v)
        }
    }
    $root['expression'] = [System.Text.Json.Nodes.JsonValue]::Create($e)
    $root.ToJsonString()
}

function Test-CssConnectLocalExpression {
    <# parseExpression を使わずに source を作れる式か（[属性]、変数、文字列の定数） #>
    param([string]$Expression)
    $e = "$Expression".Trim()
    ($e -match '^\[[^\[\]]+\]$') -or ($e -match '^%([A-Za-z]+)%$' -and $Matches[1] -in $script:CssExpressionVariables) -or ($e -match '^"((?:[^"\\]|\\.)*)"$')
}

function Set-CssConnectPlanSchema {
    <#
        変換の計画をスキーマの JSON に入れ、新しい JSON を返す。
        parseExpression が受け付けない式は入れずに、その属性の流れを「変換できない」にする（計画の Items と Mappings を書き換える）。
        入れなかったマッピングは Failed に返す
    #>
    param([Parameter(Mandatory)][string]$SchemaJson, [Parameter(Mandatory)]$Plan)
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($SchemaJson)
    $failed = [System.Collections.Generic.List[object]]::new()
    foreach ($m in @($Plan.Mappings)) {
        try { $src = ConvertTo-CssConnectSourceJson $m.Expression }
        catch {
            $msg = Get-CssText "parseExpression が変換した式を受け付けません: $($_.Exception.Message)" "parseExpression does not accept the converted expression: $($_.Exception.Message)"
            foreach ($it in @($Plan.Items | Where-Object { $_.Kind -eq 'Flow' -and $_.Target -eq $m.Target -and $_.Expression -ceq $m.Expression -and $_.Status -in 'Converted', 'Approximate' })) {
                $it.Status = 'NotConverted'
                $it.Notes = @(@($it.Notes) + @($msg))
            }
            $failed.Add([pscustomobject]@{ Kind = $m.Kind; Target = $m.Target; Expression = $m.Expression; Error = $msg })
            continue
        }
        $p = @{ Node = $node; TargetAttribute = $m.Target; SourceJson = $src; Kind = $m.Kind }
        if ($m.FlowType) { $p.FlowType = $m.FlowType }
        $null = Edit-CssUserMappingNode @p
    }
    foreach ($s in $Plan.Scopes) {
        $rule = Get-CssUserRule $node -Kind $s.Kind
        $target = Get-CssKindTarget $s.Kind
        foreach ($om in $rule['objectMappings'].AsArray()) {
            if ("$($om['targetObjectName'])" -ne $target -or "$($om['sourceObjectName'])" -ne $s.SourceObject) { continue }
            if (-not $om['scope']) { $om['scope'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"categoryFilterGroups":[],"groups":[],"inputFilterGroups":[]}') }
            $om['scope']['inputFilterGroups'] = [System.Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject @($s.Groups) -Depth 20 -Compress))
        }
    }
    if ($failed.Count) {
        $keep = @($Plan.Mappings | Where-Object { $m = $_; -not @($failed | Where-Object { $_.Target -eq $m.Target -and $_.Kind -eq $m.Kind }).Count })
        $Plan.Mappings = $keep
    }
    [pscustomobject]@{ Json = $node.ToJsonString(); Failed = $failed.ToArray(); Changed = [bool](@($Plan.Mappings).Count -or @($Plan.Scopes).Count) }
}

#endregion
