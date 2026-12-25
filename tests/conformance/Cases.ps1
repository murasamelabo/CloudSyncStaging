# 式の評価の試験（parseExpression の動きを記録し、ローカルの評価（シミュレーター）と突き合わせる）。& でこのファイルを実行すると、試験の一覧を返す
#
# - Id: 試験の名前（関数.内容）。Expr: 式。In: 入力（属性名と値。配列は複数値の属性として送る）。値のない属性は書かない
# - Compare: 結果の比べ方。省略は値を順に比べる。Guid は「GUID が 1 つ」、Any は成功か失敗かだけ（毎回変わる値）
# - 記録は tests/conformance/Record-Conformance.ps1（検証テナントの parseExpression に送る）、突き合わせは tests/Run-Tests.Simulate.ps1
# 文字の範囲を | でつないだ文字列（NormalizeDiacritics の置き換えの表を調べる）
$chars = { param([int]$From, [int]$To) (@($From..$To) | ForEach-Object { [string][char]$_ }) -join '|' }
@{
    Cases = @(
        # 構文と基本
        @{ Id = 'basic.attr'; Expr = '[a]'; In = @{ a = 'x' } }
        @{ Id = 'basic.attr.missing'; Expr = '[a]'; In = @{} }
        @{ Id = 'basic.attr.case'; Expr = '[A]'; In = @{ a = 'x' } }
        @{ Id = 'basic.attr.multi'; Expr = '[m]'; In = @{ m = @('x', 'y') } }
        @{ Id = 'basic.attr.multi1'; Expr = '[m]'; In = @{ m = @('x') } }
        @{ Id = 'basic.attr.spaces'; Expr = '[a]'; In = @{ a = ' x ' } }
        @{ Id = 'basic.str'; Expr = '"abc"'; In = @{} }
        @{ Id = 'basic.str.empty'; Expr = '""'; In = @{} }
        @{ Id = 'basic.str.quote'; Expr = '"a\"b"'; In = @{} }
        @{ Id = 'basic.str.backslash'; Expr = '"a\\b"'; In = @{} }
        @{ Id = 'basic.str.n'; Expr = '"a\nb"'; In = @{} }
        @{ Id = 'basic.str.jp'; Expr = '"営業部"'; In = @{} }
        @{ Id = 'basic.num'; Expr = '123'; In = @{} }
        @{ Id = 'basic.fn.lower'; Expr = 'trim([a])'; In = @{ a = ' x ' } }
        @{ Id = 'basic.fn.upper'; Expr = 'TRIM([a])'; In = @{ a = ' x ' } }
        @{ Id = 'basic.fn.unknown'; Expr = 'Foo([a])'; In = @{ a = 'x' } }
        @{ Id = 'basic.fn.space'; Expr = 'Trim ( [a] )'; In = @{ a = ' x ' } }
        @{ Id = 'basic.newline'; Expr = "Join(`",`",`n  [a],`n  [b])"; In = @{ a = 'x'; b = 'y' } }
        @{ Id = 'basic.syntax.unclosed'; Expr = 'Trim([a]'; In = @{ a = 'x' } }
        @{ Id = 'basic.syntax.extra'; Expr = 'Trim([a]))'; In = @{ a = 'x' } }
        @{ Id = 'basic.syntax.noargs'; Expr = 'Trim()'; In = @{} }
        @{ Id = 'basic.syntax.toomany'; Expr = 'Trim([a], [b])'; In = @{ a = ' x '; b = 'y' } }
        @{ Id = 'basic.syntax.bareword'; Expr = 'abc'; In = @{} }
        @{ Id = 'basic.attr.hyphen'; Expr = '[mS-DS-ConsistencyGuid]'; In = @{ 'mS-DS-ConsistencyGuid' = 'AAECAwQFBgcICQoLDA0ODw==' } }

        # Trim
        @{ Id = 'trim.space'; Expr = 'Trim([a])'; In = @{ a = '  x  ' } }
        @{ Id = 'trim.inner'; Expr = 'Trim([a])'; In = @{ a = ' a  b ' } }
        @{ Id = 'trim.tab'; Expr = 'Trim([a])'; In = @{ a = "`tx`t" } }
        @{ Id = 'trim.newline'; Expr = 'Trim([a])'; In = @{ a = "x`r`n" } }
        @{ Id = 'trim.ideographic'; Expr = 'Trim([a])'; In = @{ a = "`u{3000}x`u{3000}" } }
        @{ Id = 'trim.nbsp'; Expr = 'Trim([a])'; In = @{ a = "`u{00A0}x`u{00A0}" } }
        @{ Id = 'trim.onlyspaces'; Expr = 'Trim([a])'; In = @{ a = '   ' } }
        @{ Id = 'trim.missing'; Expr = 'Trim([a])'; In = @{} }
        @{ Id = 'trim.multi'; Expr = 'Trim([m])'; In = @{ m = @(' a ', 'b ', ' c') } }
        @{ Id = 'trim.multi.blank'; Expr = 'Trim([m])'; In = @{ m = @(' a ', '  ') } }
        @{ Id = 'trim.const'; Expr = 'Trim(" Test ")'; In = @{} }

        # Left
        @{ Id = 'left.basic'; Expr = 'Left([a], 3)'; In = @{ a = 'John Doe' } }
        @{ Id = 'left.zero'; Expr = 'Left([a], 0)'; In = @{ a = 'John' } }
        @{ Id = 'left.neg'; Expr = 'Left([a], -1)'; In = @{ a = 'John' } }
        @{ Id = 'left.over'; Expr = 'Left([a], 100)'; In = @{ a = 'John' } }
        @{ Id = 'left.missing'; Expr = 'Left([a], 3)'; In = @{} }
        @{ Id = 'left.multi'; Expr = 'Left([m], 2)'; In = @{ m = @('abc', 'def') } }
        @{ Id = 'left.strnum'; Expr = 'Left([a], "2")'; In = @{ a = 'John' } }
        @{ Id = 'left.attrnum'; Expr = 'Left([a], [n])'; In = @{ a = 'John'; n = '2' } }
        @{ Id = 'left.surrogate'; Expr = 'Left([a], 1)'; In = @{ a = "`u{1F600}abc" } }
        @{ Id = 'left.jp'; Expr = 'Left([a], 2)'; In = @{ a = '山田太郎' } }
        @{ Id = 'left.badnum'; Expr = 'Left([a], "x")'; In = @{ a = 'John' } }
        @{ Id = 'left.448'; Expr = 'Left(Trim([a]), 448)'; In = @{ a = (' ' + ('abcdefghij' * 50)) } }

        # Mid
        @{ Id = 'mid.basic'; Expr = 'Mid([a], 2, 3)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.start1'; Expr = 'Mid([a], 1, 3)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.start0'; Expr = 'Mid([a], 0, 3)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.startneg'; Expr = 'Mid([a], -1, 3)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.beyond'; Expr = 'Mid([a], 10, 2)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.atend'; Expr = 'Mid([a], 6, 2)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.justpast'; Expr = 'Mid([a], 7, 2)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.lenover'; Expr = 'Mid([a], 4, 100)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.len0'; Expr = 'Mid([a], 2, 0)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.lenneg'; Expr = 'Mid([a], 2, -1)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.missing'; Expr = 'Mid([a], 1, 2)'; In = @{} }
        @{ Id = 'mid.2args'; Expr = 'Mid([a], 3)'; In = @{ a = 'abcdef' } }
        @{ Id = 'mid.multi'; Expr = 'Mid([m], 2, 1)'; In = @{ m = @('abc', 'def') } }
        @{ Id = 'mid.jp'; Expr = 'Mid([a], 2, 2)'; In = @{ a = '山田太郎' } }

        # Append
        @{ Id = 'append.basic'; Expr = 'Append([a], ".test")'; In = @{ a = 'John@contoso.com' } }
        @{ Id = 'append.missing'; Expr = 'Append([a], ".test")'; In = @{} }
        @{ Id = 'append.suffixmissing'; Expr = 'Append([a], [b])'; In = @{ a = 'x' } }
        @{ Id = 'append.bothmissing'; Expr = 'Append([a], [b])'; In = @{} }
        @{ Id = 'append.multi'; Expr = 'Append([m], "!")'; In = @{ m = @('a', 'b') } }
        @{ Id = 'append.nested'; Expr = 'Append(Mid([a], 1, 3), Mid([b], 1, 5))'; In = @{ a = 'John'; b = 'Doe' } }

        # Join
        @{ Id = 'join.basic'; Expr = 'Join(" ", [a], [b])'; In = @{ a = 'Taro'; b = 'Yamada' } }
        @{ Id = 'join.missing'; Expr = 'Join(" ", [a], [b])'; In = @{ a = 'Taro' } }
        @{ Id = 'join.missingfirst'; Expr = 'Join(" ", [a], [b])'; In = @{ b = 'Yamada' } }
        @{ Id = 'join.allmissing'; Expr = 'Join(" ", [a], [b])'; In = @{} }
        @{ Id = 'join.emptyconst'; Expr = 'Join(",", "a", "", "b")'; In = @{} }
        @{ Id = 'join.multi'; Expr = 'Join(",", [m])'; In = @{ m = @('x', 'y', 'z') } }
        @{ Id = 'join.multi.single'; Expr = 'Join(",", [m], [a])'; In = @{ m = @('x', 'y'); a = 'z' } }
        @{ Id = 'join.emptysep'; Expr = 'Join("", [a], [b])'; In = @{ a = 'x'; b = 'y' } }
        @{ Id = 'join.one'; Expr = 'Join(",", [a])'; In = @{ a = 'x' } }
        @{ Id = 'join.emptyarg'; Expr = 'Join(",", "a", )'; In = @{} }
        @{ Id = 'join.nested'; Expr = 'Join("@", Join(".", [a], [b]), "contoso.com")'; In = @{ a = 'taro'; b = 'yamada' } }
        @{ Id = 'join.sepattr'; Expr = 'Join([s], "a", "b")'; In = @{ s = '-' } }
        @{ Id = 'join.sepmissing'; Expr = 'Join([s], "a", "b")'; In = @{} }
        @{ Id = 'join.blankvalue'; Expr = 'Join(",", Trim([a]), [b])'; In = @{ a = '  '; b = 'y' } }
        @{ Id = 'join.multisep'; Expr = 'Join(", ", [a], [b], [c])'; In = @{ a = 'x'; b = 'y'; c = 'z' } }

        # Replace
        @{ Id = 'replace.simple'; Expr = 'Replace([a], "@contoso.com", , , "@fabrikam.com", , )'; In = @{ a = 'john@contoso.com' } }
        @{ Id = 'replace.simple.case'; Expr = 'Replace([a], "@contoso.com", , , "@fabrikam.com", , )'; In = @{ a = 'john@CONTOSO.com' } }
        @{ Id = 'replace.simple.all'; Expr = 'Replace([a], "a", , , "o", , )'; In = @{ a = 'banana' } }
        @{ Id = 'replace.simple.remove'; Expr = 'Replace([a], "-", , , "", , )'; In = @{ a = 'a-b-c' } }
        @{ Id = 'replace.simple.dot'; Expr = 'Replace([a], ".", , , "", , )'; In = @{ a = 'a.b.c' } }
        @{ Id = 'replace.simple.dollar'; Expr = 'Replace([a], "b", , , "$1", , )'; In = @{ a = 'abc' } }
        @{ Id = 'replace.simple.nomatch'; Expr = 'Replace([a], "x", , , "y", , )'; In = @{ a = 'abc' } }
        @{ Id = 'replace.missing'; Expr = 'Replace([a], "x", , , "y", , )'; In = @{} }
        @{ Id = 'replace.multi'; Expr = 'Replace([m], "a", , , "b", , )'; In = @{ m = @('a1', 'a2') } }
        @{ Id = 'replace.regex'; Expr = 'Replace([a], , "[a-zA-Z_]*", , "", , )'; In = @{ a = 'john_doe72' } }
        @{ Id = 'replace.regex.case'; Expr = 'Replace([a], , "ABC", , "x", , )'; In = @{ a = 'abcABC' } }
        @{ Id = 'replace.regex.nomatch'; Expr = 'Replace([a], , "\d+", , "#", , )'; In = @{ a = 'abc' } }
        @{ Id = 'replace.regex.digits'; Expr = 'Replace([a], , "\d+", , "#", , )'; In = @{ a = 'a1b22c333' } }
        @{ Id = 'replace.regex.backref'; Expr = 'Replace([a], , "(?<user>[^@]+)@(?<dom>.+)", , "${user}.ext", , )'; In = @{ a = 'john@contoso.com' } }
        @{ Id = 'replace.regex.num'; Expr = 'Replace([a], , "(\w+)@(\w+)", , "$2-$1", , )'; In = @{ a = 'john@contoso' } }
        @{ Id = 'replace.regex.group'; Expr = 'Replace([a], , "(?<user>[^@]+)@(?<dom>.+)", "dom", "fabrikam.com", , )'; In = @{ a = 'john@contoso.com' } }
        @{ Id = 'replace.regex.group.nomatch'; Expr = 'Replace([a], , "(?<user>[^@]+)@(?<dom>.+)", "dom", "fabrikam.com", , )'; In = @{ a = 'john' } }
        @{ Id = 'replace.regex.multi'; Expr = 'Replace([m], , "^smtp:", , "SMTP:", , )'; In = @{ m = @('smtp:a@x', 'SMTP:b@x') } }
        @{ Id = 'replace.template'; Expr = 'Replace([a], "{0}", , , , , "user-{0}-x")'; In = @{ a = 'taro' } }
        @{ Id = 'replace.template.missing'; Expr = 'Replace([a], "{0}", , , , , "user-{0}-x")'; In = @{} }
        @{ Id = 'replace.attr'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = 'id-123'; b = '999' } }
        @{ Id = 'replace.attr.missing'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attr.b-missing'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = 'id-123' } }
        @{ Id = 'replace.badregex'; Expr = 'Replace([a], , "(", , "x", , )'; In = @{ a = 'abc' } }
        @{ Id = 'replace.jp'; Expr = 'Replace([a], "部", , , "課", , )'; In = @{ a = '営業部' } }
        @{ Id = 'replace.short'; Expr = 'Replace([a], "a", , , "b")'; In = @{ a = 'abc' } }

        # ToLower、ToUpper
        @{ Id = 'lower.basic'; Expr = 'ToLower([a])'; In = @{ a = 'ABC Def' } }
        @{ Id = 'lower.I'; Expr = 'ToLower([a])'; In = @{ a = 'I' } }
        @{ Id = 'lower.tr'; Expr = 'ToLower([a], "tr-TR")'; In = @{ a = 'I' } }
        @{ Id = 'lower.badculture'; Expr = 'ToLower([a], "xx-YY")'; In = @{ a = 'ABC' } }
        @{ Id = 'lower.missing'; Expr = 'ToLower([a])'; In = @{} }
        @{ Id = 'lower.multi'; Expr = 'ToLower([m])'; In = @{ m = @('A', 'B') } }
        @{ Id = 'lower.fullwidth'; Expr = 'ToLower([a])'; In = @{ a = 'ＡＢＣ' } }
        @{ Id = 'lower.greek'; Expr = 'ToLower([a])'; In = @{ a = 'ΣΑΣ' } }
        @{ Id = 'upper.basic'; Expr = 'ToUpper([a])'; In = @{ a = 'abc Def' } }
        @{ Id = 'upper.i.tr'; Expr = 'ToUpper([a], "tr-TR")'; In = @{ a = 'i' } }
        @{ Id = 'upper.sharps'; Expr = 'ToUpper([a])'; In = @{ a = 'straße' } }
        @{ Id = 'upper.fullwidth'; Expr = 'ToUpper([a])'; In = @{ a = 'ａｂｃ' } }
        @{ Id = 'upper.jp'; Expr = 'ToUpper([a])'; In = @{ a = 'ひらがなabc' } }
        @{ Id = 'upper.multi'; Expr = 'ToUpper([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'upper.missing'; Expr = 'ToUpper([a])'; In = @{} }

        # StripSpaces
        @{ Id = 'strip.basic'; Expr = 'StripSpaces([a])'; In = @{ a = ' a b  c ' } }
        @{ Id = 'strip.tab'; Expr = 'StripSpaces([a])'; In = @{ a = "a`tb" } }
        @{ Id = 'strip.ideographic'; Expr = 'StripSpaces([a])'; In = @{ a = "山田`u{3000}太郎" } }
        @{ Id = 'strip.nbsp'; Expr = 'StripSpaces([a])'; In = @{ a = "a`u{00A0}b" } }
        @{ Id = 'strip.only'; Expr = 'StripSpaces([a])'; In = @{ a = '   ' } }
        @{ Id = 'strip.missing'; Expr = 'StripSpaces([a])'; In = @{} }
        @{ Id = 'strip.multi'; Expr = 'StripSpaces([m])'; In = @{ m = @('a b', 'c d') } }

        # NormalizeDiacritics
        @{ Id = 'nd.basic'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'Zoë' } }
        @{ Id = 'nd.lower'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'àáâãäåçèéêëìíîïñòóôõöùúûüýÿ' } }
        @{ Id = 'nd.upper'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ÀÁÂÃÄÅÇÈÉÊËÌÍÎÏÑÒÓÔÕÖÙÚÛÜÝ' } }
        @{ Id = 'nd.special'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ßæøłđþœ' } }
        @{ Id = 'nd.special.upper'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ÆØŁĐÞŒ' } }
        @{ Id = 'nd.eastern'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ąćęńóśźż řůěčš ğışİ' } }
        @{ Id = 'nd.viet'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'Nguyễn Đức Thắng' } }
        @{ Id = 'nd.jp'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ガギグ パピプ 山田' } }
        @{ Id = 'nd.fullwidth'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ａｂｃ１２３' } }
        @{ Id = 'nd.ligature'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = 'ﬁ ½ ™' } }
        @{ Id = 'nd.missing'; Expr = 'NormalizeDiacritics([a])'; In = @{} }
        @{ Id = 'nd.multi'; Expr = 'NormalizeDiacritics([m])'; In = @{ m = @('é', 'ü') } }
        @{ Id = 'nd.combining'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = "e`u{0301}" } }

        # Word
        @{ Id = 'word.basic'; Expr = 'Word([a], 3, " ")'; In = @{ a = 'The quick brown fox' } }
        @{ Id = 'word.delims'; Expr = 'Word([a], 3, ",!&#")'; In = @{ a = 'This,string!has&many separators' } }
        @{ Id = 'word.double'; Expr = 'Word([a], 2, " ")'; In = @{ a = 'a  b c' } }
        @{ Id = 'word.leading'; Expr = 'Word([a], 1, " ")'; In = @{ a = ' a b' } }
        @{ Id = 'word.zero'; Expr = 'Word([a], 0, " ")'; In = @{ a = 'a b' } }
        @{ Id = 'word.neg'; Expr = 'Word([a], -1, " ")'; In = @{ a = 'a b' } }
        @{ Id = 'word.over'; Expr = 'Word([a], 5, " ")'; In = @{ a = 'a b' } }
        @{ Id = 'word.nodelim'; Expr = 'Word([a], 1, ",")'; In = @{ a = 'abc' } }
        @{ Id = 'word.nodelim2'; Expr = 'Word([a], 2, ",")'; In = @{ a = 'abc' } }
        @{ Id = 'word.missing'; Expr = 'Word([a], 1, " ")'; In = @{} }
        @{ Id = 'word.multi'; Expr = 'Word([m], 2, " ")'; In = @{ m = @('a b', 'c d') } }
        @{ Id = 'word.at'; Expr = 'Word([a], 1, "@")'; In = @{ a = 'john@contoso.com' } }

        # InStr
        @{ Id = 'instr.basic'; Expr = 'InStr([a], "quick")'; In = @{ a = 'The quick brown fox' } }
        @{ Id = 'instr.notfound'; Expr = 'InStr([a], "slow")'; In = @{ a = 'The quick brown fox' } }
        @{ Id = 'instr.start'; Expr = 'InStr([a], "e", 3)'; In = @{ a = 'repEated' } }
        @{ Id = 'instr.case'; Expr = 'InStr([a], "E")'; In = @{ a = 'repEated' } }
        @{ Id = 'instr.empty'; Expr = 'InStr([a], "")'; In = @{ a = 'abc' } }
        @{ Id = 'instr.missing'; Expr = 'InStr([a], "x")'; In = @{} }
        @{ Id = 'instr.start0'; Expr = 'InStr([a], "a", 0)'; In = @{ a = 'abc' } }
        @{ Id = 'instr.startover'; Expr = 'InStr([a], "a", 10)'; In = @{ a = 'abc' } }
        @{ Id = 'instr.compare'; Expr = 'InStr([a], "e", 3, vbBinaryCompare)'; In = @{ a = 'repEated' } }
        @{ Id = 'instr.iif'; Expr = 'IIF(InStr([a], "@")="0", "no", "yes")'; In = @{ a = 'john@contoso.com' } }
        @{ Id = 'instr.jp'; Expr = 'InStr([a], "太")'; In = @{ a = '山田太郎' } }

        # IIF と比較
        @{ Id = 'iif.present'; Expr = 'IIF(IsPresent([a]), "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.absent'; Expr = 'IIF(IsPresent([a]), "y", "n")'; In = @{} }
        @{ Id = 'iif.eq'; Expr = 'IIF([a]="JP", "y", "n")'; In = @{ a = 'JP' } }
        @{ Id = 'iif.eq.case'; Expr = 'IIF([a]="jp", "y", "n")'; In = @{ a = 'JP' } }
        @{ Id = 'iif.eq.trailing'; Expr = 'IIF([a]="JP", "y", "n")'; In = @{ a = 'JP ' } }
        @{ Id = 'iif.eq.num'; Expr = 'IIF([a]="1", "y", "n")'; In = @{ a = '01' } }
        @{ Id = 'iif.eq.missing'; Expr = 'IIF([a]="", "y", "n")'; In = @{} }
        @{ Id = 'iif.eq.missing2'; Expr = 'IIF([a]="x", "y", "n")'; In = @{} }
        @{ Id = 'iif.eq.multi'; Expr = 'IIF([m]="x", "y", "n")'; In = @{ m = @('x', 'y') } }
        @{ Id = 'iif.eq.multi2'; Expr = 'IIF([m]="y", "y", "n")'; In = @{ m = @('x', 'y') } }
        @{ Id = 'iif.eq.attrs'; Expr = 'IIF([a]=[b], "y", "n")'; In = @{ a = 'x'; b = 'x' } }
        @{ Id = 'iif.eq.attrs.missing'; Expr = 'IIF([a]=[b], "y", "n")'; In = @{} }
        @{ Id = 'iif.eq.spaces'; Expr = 'IIF( [a] = "x" , "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.eq.reversed'; Expr = 'IIF("x"=[a], "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.ne'; Expr = 'IIF([a]<>"x", "y", "n")'; In = @{ a = 'z' } }
        @{ Id = 'iif.ne.same'; Expr = 'IIF([a]<>"x", "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.ne.missing'; Expr = 'IIF([a]<>"x", "y", "n")'; In = @{} }
        @{ Id = 'iif.gt'; Expr = 'IIF([a]>"1", "y", "n")'; In = @{ a = '2' } }
        @{ Id = 'iif.and'; Expr = 'IIF(IsPresent([a]) And IsPresent([b]), "y", "n")'; In = @{ a = 'x'; b = 'y' } }
        @{ Id = 'iif.cond.true'; Expr = 'IIF("True", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.truelower'; Expr = 'IIF("true", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.false'; Expr = 'IIF("False", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.1'; Expr = 'IIF("1", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.0'; Expr = 'IIF("0", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.str'; Expr = 'IIF("abc", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.attr'; Expr = 'IIF([a], "y", "n")'; In = @{ a = 'True' } }
        @{ Id = 'iif.cond.attrfalse'; Expr = 'IIF([a], "y", "n")'; In = @{ a = 'FALSE' } }
        @{ Id = 'iif.cond.missing'; Expr = 'IIF([a], "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.bare'; Expr = 'IIF(True, "y", "n")'; In = @{} }
        @{ Id = 'iif.result.multi'; Expr = 'IIF(IsPresent([m]), [m], "none")'; In = @{ m = @('x', 'y') } }
        @{ Id = 'iif.result.missing'; Expr = 'IIF(IsPresent([a]), [b], "x")'; In = @{ a = 'x' } }
        @{ Id = 'iif.result.empty'; Expr = 'IIF(IsPresent([a]), [a], "")'; In = @{} }
        @{ Id = 'iif.bitand'; Expr = 'IIF(BitAnd([u], 2)="0", "True", "False")'; In = @{ u = '512' } }
        @{ Id = 'iif.bitand.disabled'; Expr = 'IIF(BitAnd([u], 2)="0", "True", "False")'; In = @{ u = '514' } }
        @{ Id = 'iif.nested'; Expr = 'IIF(IsPresent([a]), [a], IIF(IsPresent([b]), [b], "none"))'; In = @{ b = 'y' } }
        @{ Id = 'iif.marker'; Expr = 'IIF(IsPresent([a]), [a], "__CSS_NO_VALUE__")'; In = @{} }
        @{ Id = 'iif.twoargs'; Expr = 'IIF(IsPresent([a]), "y")'; In = @{ a = 'x' } }

        # IsPresent、IsNull、IsNullOrEmpty、IsString
        @{ Id = 'is.present'; Expr = 'IsPresent([a])'; In = @{ a = 'x' } }
        @{ Id = 'is.present.missing'; Expr = 'IsPresent([a])'; In = @{} }
        @{ Id = 'is.present.empty'; Expr = 'IsPresent("")'; In = @{} }
        @{ Id = 'is.present.space'; Expr = 'IsPresent(" ")'; In = @{} }
        @{ Id = 'is.present.multi'; Expr = 'IsPresent([m])'; In = @{ m = @('x', 'y') } }
        @{ Id = 'is.present.trimblank'; Expr = 'IsPresent(Trim([a]))'; In = @{ a = '   ' } }
        @{ Id = 'is.null'; Expr = 'IsNull([a])'; In = @{ a = 'x' } }
        @{ Id = 'is.null.missing'; Expr = 'IsNull([a])'; In = @{} }
        @{ Id = 'is.null.empty'; Expr = 'IsNull("")'; In = @{} }
        @{ Id = 'is.null.trimblank'; Expr = 'IsNull(Trim([a]))'; In = @{ a = '   ' } }
        @{ Id = 'is.nullorempty'; Expr = 'IsNullOrEmpty([a])'; In = @{ a = 'x' } }
        @{ Id = 'is.nullorempty.missing'; Expr = 'IsNullOrEmpty([a])'; In = @{} }
        @{ Id = 'is.nullorempty.empty'; Expr = 'IsNullOrEmpty("")'; In = @{} }
        @{ Id = 'is.nullorempty.space'; Expr = 'IsNullOrEmpty(" ")'; In = @{} }
        @{ Id = 'is.string'; Expr = 'IsString([a])'; In = @{ a = 'x' } }
        @{ Id = 'is.string.missing'; Expr = 'IsString([a])'; In = @{} }
        @{ Id = 'is.string.num'; Expr = 'IsString(BitAnd(3, 1))'; In = @{} }
        @{ Id = 'is.string.bool'; Expr = 'IsString(IsPresent([a]))'; In = @{ a = 'x' } }

        # Not
        @{ Id = 'not.True'; Expr = 'Not("True")'; In = @{} }
        @{ Id = 'not.False'; Expr = 'Not("False")'; In = @{} }
        @{ Id = 'not.truelower'; Expr = 'Not("true")'; In = @{} }
        @{ Id = 'not.abc'; Expr = 'Not("abc")'; In = @{} }
        @{ Id = 'not.1'; Expr = 'Not("1")'; In = @{} }
        @{ Id = 'not.missing'; Expr = 'Not([a])'; In = @{} }
        @{ Id = 'not.attr'; Expr = 'Not([a])'; In = @{ a = 'TRUE' } }
        @{ Id = 'not.fn'; Expr = 'Not(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'not.eq'; Expr = 'Not([a]="x")'; In = @{ a = 'x' } }

        # CBool、CStr
        @{ Id = 'cbool.1'; Expr = 'CBool("1")'; In = @{} }
        @{ Id = 'cbool.0'; Expr = 'CBool("0")'; In = @{} }
        @{ Id = 'cbool.2'; Expr = 'CBool("2")'; In = @{} }
        @{ Id = 'cbool.True'; Expr = 'CBool("True")'; In = @{} }
        @{ Id = 'cbool.abc'; Expr = 'CBool("abc")'; In = @{} }
        @{ Id = 'cbool.missing'; Expr = 'CBool([a])'; In = @{} }
        @{ Id = 'cbool.bitand'; Expr = 'CBool(BitAnd([u], 2))'; In = @{ u = '514' } }
        @{ Id = 'cbool.eq'; Expr = 'CBool([c]="JP")'; In = @{ c = 'JP' } }
        @{ Id = 'cstr.attr'; Expr = 'CStr([a])'; In = @{ a = 'x' } }
        @{ Id = 'cstr.num'; Expr = 'CStr(123)'; In = @{} }
        @{ Id = 'cstr.bitand'; Expr = 'CStr(BitAnd(3, 1))'; In = @{} }
        @{ Id = 'cstr.bool'; Expr = 'CStr(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'cstr.missing'; Expr = 'CStr([a])'; In = @{} }
        @{ Id = 'cstr.date'; Expr = 'CStr(DateFromNum([p]))'; In = @{ p = '134098596000000000' } }

        # BitAnd
        @{ Id = 'bitand.disabled'; Expr = 'BitAnd([u], 2)'; In = @{ u = '514' } }
        @{ Id = 'bitand.enabled'; Expr = 'BitAnd([u], 2)'; In = @{ u = '512' } }
        @{ Id = 'bitand.hex'; Expr = 'BitAnd(&HF, &HF7)'; In = @{} }
        @{ Id = 'bitand.missing'; Expr = 'BitAnd([u], 2)'; In = @{} }
        @{ Id = 'bitand.nonnum'; Expr = 'BitAnd([u], 2)'; In = @{ u = 'abc' } }
        @{ Id = 'bitand.strings'; Expr = 'BitAnd("514", "2")'; In = @{} }
        @{ Id = 'bitand.big'; Expr = 'BitAnd("4294967295", "4294967294")'; In = @{} }
        @{ Id = 'bitand.neg'; Expr = 'BitAnd("-1", "6")'; In = @{} }

        # Count、Item、RemoveDuplicates、Split
        @{ Id = 'count.multi'; Expr = 'Count([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'count.single'; Expr = 'Count([a])'; In = @{ a = 'x' } }
        @{ Id = 'count.missing'; Expr = 'Count([a])'; In = @{} }
        @{ Id = 'count.split'; Expr = 'Count(Split([a], ","))'; In = @{ a = 'a,b,c' } }
        @{ Id = 'item.1'; Expr = 'Item([m], 1)'; In = @{ m = @('a', 'b', 'c') } }
        @{ Id = 'item.2'; Expr = 'Item([m], 2)'; In = @{ m = @('a', 'b', 'c') } }
        @{ Id = 'item.0'; Expr = 'Item([m], 0)'; In = @{ m = @('a', 'b', 'c') } }
        @{ Id = 'item.over'; Expr = 'Item([m], 4)'; In = @{ m = @('a', 'b', 'c') } }
        @{ Id = 'item.single'; Expr = 'Item([a], 1)'; In = @{ a = 'x' } }
        @{ Id = 'item.missing'; Expr = 'Item([a], 1)'; In = @{} }
        @{ Id = 'item.str'; Expr = 'Item([m], "2")'; In = @{ m = @('a', 'b') } }
        @{ Id = 'dedup.basic'; Expr = 'RemoveDuplicates([m])'; In = @{ m = @('b', 'a', 'b', 'c', 'a') } }
        @{ Id = 'dedup.case'; Expr = 'RemoveDuplicates([m])'; In = @{ m = @('SMTP:x@y', 'smtp:x@y', 'SMTP:X@Y') } }
        @{ Id = 'dedup.missing'; Expr = 'RemoveDuplicates([a])'; In = @{} }
        @{ Id = 'dedup.single'; Expr = 'RemoveDuplicates([a])'; In = @{ a = 'x' } }
        @{ Id = 'dedup.trim'; Expr = 'RemoveDuplicates(Trim([m]))'; In = @{ m = @(' SMTP:a@x ', 'smtp:b@x', 'SMTP:a@x') } }
        @{ Id = 'split.basic'; Expr = 'Split([a], ",")'; In = @{ a = 'a,b,c' } }
        @{ Id = 'split.empty'; Expr = 'Split([a], ",")'; In = @{ a = 'a,,b' } }
        @{ Id = 'split.edges'; Expr = 'Split([a], ",")'; In = @{ a = ',a,' } }
        @{ Id = 'split.spaces'; Expr = 'Split([a], ",")'; In = @{ a = 'PermissionSetOne, PermissionSetTwo' } }
        @{ Id = 'split.multichar'; Expr = 'Split([a], ", ")'; In = @{ a = 'a, b, c' } }
        @{ Id = 'split.nodelim'; Expr = 'Split([a], ",")'; In = @{ a = 'abc' } }
        @{ Id = 'split.missing'; Expr = 'Split([a], ",")'; In = @{} }
        @{ Id = 'split.multi'; Expr = 'Split([m], ",")'; In = @{ m = @('a,b', 'c') } }
        @{ Id = 'split.join'; Expr = 'Join("|", Split([a], ","))'; In = @{ a = 'a,b,c' } }

        # Coalesce、Switch、IgnoreFlowIfNullOrEmpty
        @{ Id = 'coalesce.second'; Expr = 'Coalesce([a], [b])'; In = @{ b = 'y' } }
        @{ Id = 'coalesce.first'; Expr = 'Coalesce([a], [b])'; In = @{ a = 'x'; b = 'y' } }
        @{ Id = 'coalesce.none'; Expr = 'Coalesce([a], [b])'; In = @{} }
        @{ Id = 'coalesce.emptyconst'; Expr = 'Coalesce("", "x")'; In = @{} }
        @{ Id = 'coalesce.blank'; Expr = 'Coalesce(Trim([a]), "x")'; In = @{ a = '   ' } }
        @{ Id = 'coalesce.multi'; Expr = 'Coalesce([m], "x")'; In = @{ m = @('a', 'b') } }
        @{ Id = 'coalesce.three'; Expr = 'Coalesce([a], [b], "z")'; In = @{} }
        @{ Id = 'coalesce.one'; Expr = 'Coalesce([a])'; In = @{ a = 'x' } }
        @{ Id = 'switch.match'; Expr = 'Switch([a], "Australia/Sydney", "NSW", "Australia/Sydney", "QLD", "Australia/Brisbane")'; In = @{ a = 'QLD' } }
        @{ Id = 'switch.nomatch'; Expr = 'Switch([a], "Australia/Sydney", "NSW", "Australia/Sydney", "QLD", "Australia/Brisbane")'; In = @{ a = 'VIC' } }
        @{ Id = 'switch.case'; Expr = 'Switch([a], "def", "QLD", "Brisbane")'; In = @{ a = 'qld' } }
        @{ Id = 'switch.missing'; Expr = 'Switch([a], "def", "QLD", "Brisbane")'; In = @{} }
        @{ Id = 'switch.emptydefault'; Expr = 'Switch([a], "", "QLD", "Brisbane")'; In = @{ a = 'VIC' } }
        @{ Id = 'switch.nodefault'; Expr = 'Switch([a], , "QLD", "Brisbane")'; In = @{ a = 'VIC' } }
        @{ Id = 'switch.odd'; Expr = 'Switch([a], "def", "QLD")'; In = @{ a = 'QLD' } }
        @{ Id = 'switch.bool'; Expr = 'Switch(IsPresent([a]), "none", "True", "yes")'; In = @{ a = 'x' } }
        @{ Id = 'switch.multi'; Expr = 'Switch([m], "def", "x", "X")'; In = @{ m = @('x', 'y') } }
        @{ Id = 'switch.trailing'; Expr = 'Switch([a], "def", "QLD", "Brisbane")'; In = @{ a = 'QLD ' } }
        @{ Id = 'ignore.present'; Expr = 'IgnoreFlowIfNullOrEmpty([a])'; In = @{ a = 'JP' } }
        @{ Id = 'ignore.missing'; Expr = 'IgnoreFlowIfNullOrEmpty([a])'; In = @{} }
        @{ Id = 'ignore.empty'; Expr = 'IgnoreFlowIfNullOrEmpty("")'; In = @{} }
        @{ Id = 'ignore.blank'; Expr = 'IgnoreFlowIfNullOrEmpty(Trim([a]))'; In = @{ a = '   ' } }
        @{ Id = 'ignore.multi'; Expr = 'IgnoreFlowIfNullOrEmpty([m])'; In = @{ m = @('a', 'b') } }

        # Error
        @{ Id = 'error.top'; Expr = 'Error("AccountName is not present")'; In = @{}; Compare = 'Guid' }
        @{ Id = 'error.chosen'; Expr = 'IIF(IsPresent([a]), [a], Error("missing"))'; In = @{}; Compare = 'Guid' }
        @{ Id = 'error.notchosen'; Expr = 'IIF(IsPresent([a]), [a], Error("missing"))'; In = @{ a = 'x' } }
        @{ Id = 'error.injoin'; Expr = 'Join("-", "a", Error("x"))'; In = @{}; Compare = 'Any' }

        # 日付（DateFromNum、FormatDateTime）
        @{ Id = 'date.fromnum'; Expr = 'DateFromNum([p])'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fromnum.doc'; Expr = 'DateFromNum("129699324000000000")'; In = @{} }
        @{ Id = 'date.fromnum.frac'; Expr = 'DateFromNum([p])'; In = @{ p = '134098596123456789' } }
        @{ Id = 'date.fromnum.zero'; Expr = 'DateFromNum([p])'; In = @{ p = '0' } }
        @{ Id = 'date.fromnum.max'; Expr = 'DateFromNum([p])'; In = @{ p = '9223372036854775807' } }
        @{ Id = 'date.fromnum.bad'; Expr = 'DateFromNum([p])'; In = @{ p = 'abc' } }
        @{ Id = 'date.fromnum.missing'; Expr = 'DateFromNum([p])'; In = @{} }
        @{ Id = 'date.fromnum.neg'; Expr = 'DateFromNum([p])'; In = @{ p = '-1' } }
        @{ Id = 'date.fmt.default'; Expr = 'FormatDateTime(DateFromNum([p]), "RoundtripKind", , "yyyyMMddHHmmss.0Z")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fmt.default.zero'; Expr = 'FormatDateTime(DateFromNum([p]), "RoundtripKind", , "yyyyMMddHHmmss.0Z")'; In = @{ p = '0' } }
        @{ Id = 'date.fmt.nostyle'; Expr = 'FormatDateTime(DateFromNum([p]), , , "yyyy-MM-dd HH:mm:ss")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fmt.o'; Expr = 'FormatDateTime(DateFromNum([p]), "RoundtripKind", , "o")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fmt.K'; Expr = 'FormatDateTime(DateFromNum([p]), "RoundtripKind", , "yyyy-MM-ddTHH:mm:ssK")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fmt.gt'; Expr = 'FormatDateTime([a], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.gt.time'; Expr = 'FormatDateTime([a], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd HH:mm:ss")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.gt.utc'; Expr = 'FormatDateTime([a], "AdjustToUniversal", "yyyyMMddHHmmss.fZ", "yyyy-MM-dd HH:mm:ss")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.gt.rt'; Expr = 'FormatDateTime([a], "RoundtripKind", "yyyyMMddHHmmss.fZ", "yyyy-MM-ddTHH:mm:ssK")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.gt.none'; Expr = 'FormatDateTime([a], "None", "yyyyMMddHHmmss.fZ", "yyyy-MM-ddTHH:mm:ssK")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.iso'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyyMMdd")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.iso.k'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyy-MM-ddTHH:mm:ssK")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.iso.utc'; Expr = 'FormatDateTime([a], "AssumeUniversal", "yyyy-MM-dd", "yyyy-MM-ddTHH:mm:ssK")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.bad'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyyMMdd")'; In = @{ a = 'not a date' } }
        @{ Id = 'date.fmt.noinput'; Expr = 'FormatDateTime([a], , , "yyyyMMdd")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.noinput.us'; Expr = 'FormatDateTime([a], , , "yyyyMMdd")'; In = @{ a = '12/18/2025' } }
        @{ Id = 'date.fmt.missing'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyyMMdd")'; In = @{} }
        @{ Id = 'date.fmt.3args'; Expr = 'FormatDateTime([a], "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")'; In = @{ a = '20150123105347.1Z' } }
        @{ Id = 'date.fmt.month'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "MMMM dddd")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.multi'; Expr = 'FormatDateTime([m], , "yyyy-MM-dd", "yyyyMMdd")'; In = @{ m = @('2025-12-18', '2024-01-02') } }

        # DN、SID、Base64、UTF-8 の 16 進
        @{ Id = 'dn.1'; Expr = 'DNComponent([dn], 1)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.2'; Expr = 'DNComponent([dn], 2)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.over'; Expr = 'DNComponent([dn], 10)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.0'; Expr = 'DNComponent([dn], 0)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.escaped'; Expr = 'DNComponent([dn], 1)'; In = @{ dn = 'CN=Doe\, John,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.cref'; Expr = 'DNComponent(CRef([dn]), 1)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'dn.missing'; Expr = 'DNComponent([dn], 1)'; In = @{} }
        @{ Id = 'dn.notdn'; Expr = 'DNComponent([dn], 1)'; In = @{ dn = 'plain' } }
        @{ Id = 'sid.sddl'; Expr = 'StringFromSID([s])'; In = @{ s = 'S-1-5-21-1004336348-1177238915-682003330-512' } }
        @{ Id = 'sid.base64'; Expr = 'StringFromSID([s])'; In = @{ s = 'AQUAAAAAAAUVAAAA3PttO4NDKkaCx6YoAAIAAA==' } }
        @{ Id = 'sid.missing'; Expr = 'StringFromSID([s])'; In = @{} }
        @{ Id = 'b64.to'; Expr = 'ConvertToBase64("Hello world!")'; In = @{} }
        @{ Id = 'b64.to.jp'; Expr = 'ConvertToBase64([a])'; In = @{ a = '営業部' } }
        @{ Id = 'b64.to.missing'; Expr = 'ConvertToBase64([a])'; In = @{} }
        @{ Id = 'b64.from'; Expr = 'ConvertFromBase64("SABlAGwAbABvACAAdwBvAHIAbABkACEA")'; In = @{} }
        @{ Id = 'b64.from.utf8'; Expr = 'ConvertFromBase64("SGVsbG8gd29ybGQh", UTF8)'; In = @{} }
        @{ Id = 'b64.from.utf8str'; Expr = 'ConvertFromBase64("SGVsbG8gd29ybGQh", "UTF8")'; In = @{} }
        @{ Id = 'b64.from.bad'; Expr = 'ConvertFromBase64("@@@")'; In = @{} }
        @{ Id = 'hex.to'; Expr = 'ConvertToUTF8Hex("Hello world!")'; In = @{} }
        @{ Id = 'hex.to.jp'; Expr = 'ConvertToUTF8Hex([a])'; In = @{ a = '日本' } }
        @{ Id = 'hex.to.missing'; Expr = 'ConvertToUTF8Hex([a])'; In = @{} }

        # 一覧にない関数（受け付けるか）
        @{ Id = 'other.guid'; Expr = 'Guid()'; In = @{}; Compare = 'Guid' }
        @{ Id = 'other.now'; Expr = 'Now()'; In = @{}; Compare = 'Any' }
        @{ Id = 'other.len'; Expr = 'Len("abc")'; In = @{} }
        @{ Id = 'other.right'; Expr = 'Right("abc", 1)'; In = @{} }
        @{ Id = 'other.ltrim'; Expr = 'LTrim(" a ")'; In = @{} }
        @{ Id = 'other.rtrim'; Expr = 'RTrim(" a ")'; In = @{} }
        @{ Id = 'other.ucase'; Expr = 'UCase("a")'; In = @{} }
        @{ Id = 'other.lcase'; Expr = 'LCase("A")'; In = @{} }
        @{ Id = 'other.pcase'; Expr = 'PCase("john doe")'; In = @{} }
        @{ Id = 'other.contains'; Expr = 'Contains([m], "SMTP:")'; In = @{ m = @('smtp:a@x', 'SMTP:b@x') } }
        @{ Id = 'other.instrrev'; Expr = 'InStrRev("abcabc", "b")'; In = @{} }
        @{ Id = 'other.isdate'; Expr = 'IsDate("2025-01-01")'; In = @{} }
        @{ Id = 'other.isnumber'; Expr = 'IsNumber("12")'; In = @{} }
        @{ Id = 'other.isempty'; Expr = 'IsEmpty("")'; In = @{} }
        @{ Id = 'other.isguid'; Expr = 'IsGuid("00000000-0000-0000-0000-000000000000")'; In = @{} }
        @{ Id = 'other.cnum'; Expr = 'CNum("12")'; In = @{} }
        @{ Id = 'other.cguid'; Expr = 'CGuid("00000000-0000-0000-0000-000000000000")'; In = @{} }
        @{ Id = 'other.cdate'; Expr = 'CDate("2025-01-01")'; In = @{} }
        @{ Id = 'other.numfromdate'; Expr = 'NumFromDate("2025-01-01")'; In = @{} }
        @{ Id = 'other.dateadd'; Expr = 'DateAdd("d", 1, "2025-01-01")'; In = @{} }
        @{ Id = 'other.randomstring'; Expr = 'RandomString(6, 3, 3, 0, 0, "")'; In = @{}; Compare = 'Any' }
        @{ Id = 'other.redact'; Expr = 'Redact([a])'; In = @{ a = 'x' } }
        @{ Id = 'other.convertfromutf8hex'; Expr = 'ConvertFromUTF8Hex("48656C6C6F")'; In = @{} }
        @{ Id = 'other.selectunique'; Expr = 'SelectUniqueValue("a", "b")'; In = @{} }
        @{ Id = 'other.singleapprole'; Expr = 'SingleAppRoleAssignment([a])'; In = @{ a = 'x' } }
        @{ Id = 'other.cref'; Expr = 'CRef([dn])'; In = @{ dn = 'CN=Joe,DC=contoso,DC=com' } }

        # 既定の式（%DomainFQDN% は contoso.example に置き換えたもの）
        @{ Id = 'default.upn'; Expr = 'IIF(IsPresent([userPrincipalName]), [userPrincipalName], IIF(IsPresent([sAMAccountName]), Join("@", [sAMAccountName], "contoso.example"), Error("AccountName is not present")))'; In = @{ userPrincipalName = 'taro@contoso.example'; sAMAccountName = 'taro' } }
        @{ Id = 'default.upn.sam'; Expr = 'IIF(IsPresent([userPrincipalName]), [userPrincipalName], IIF(IsPresent([sAMAccountName]), Join("@", [sAMAccountName], "contoso.example"), Error("AccountName is not present")))'; In = @{ sAMAccountName = 'taro' } }
        @{ Id = 'default.upn.none'; Expr = 'IIF(IsPresent([userPrincipalName]), [userPrincipalName], IIF(IsPresent([sAMAccountName]), Join("@", [sAMAccountName], "contoso.example"), Error("AccountName is not present")))'; In = @{}; Compare = 'Guid' }
        @{ Id = 'default.enabled'; Expr = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), Not([accountDisabled]))'; In = @{ userAccountControl = '66048' } }
        @{ Id = 'default.disabled'; Expr = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), Not([accountDisabled]))'; In = @{ userAccountControl = '66050' } }
        @{ Id = 'default.enabled.inetorg'; Expr = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), Not([accountDisabled]))'; In = @{ accountDisabled = 'TRUE' } }
        @{ Id = 'default.enabled.none'; Expr = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), Not([accountDisabled]))'; In = @{} }
        @{ Id = 'default.pwd'; Expr = 'IIF(IsPresent([pwdLastSet]), FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), "__CSS_NO_VALUE__")'; In = @{ pwdLastSet = '134098596000000000' } }
        @{ Id = 'default.pwd.none'; Expr = 'IIF(IsPresent([pwdLastSet]), FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), "__CSS_NO_VALUE__")'; In = @{} }
        @{ Id = 'default.pobox'; Expr = 'IIF(IsPresent([postOfficeBox]), Left(Trim(Item([postOfficeBox], 1)), 448), "")'; In = @{ postOfficeBox = @(' 123 ', '456') } }
        @{ Id = 'default.pobox.none'; Expr = 'IIF(IsPresent([postOfficeBox]), Left(Trim(Item([postOfficeBox], 1)), 448), "")'; In = @{} }
        @{ Id = 'default.proxy'; Expr = 'RemoveDuplicates(Trim([proxyAddresses]))'; In = @{ proxyAddresses = @('SMTP:taro@contoso.example', ' smtp:t@contoso.example', 'SMTP:taro@contoso.example ') } }
        @{ Id = 'default.display'; Expr = 'IIF(IsPresent([displayName]), [displayName], [cn])'; In = @{ cn = 'Taro Yamada' } }
        @{ Id = 'default.anchor'; Expr = 'IIF(IsPresent([mS-DS-ConsistencyGuid]), [mS-DS-ConsistencyGuid], [objectGUID])'; In = @{ objectGUID = 'AAECAwQFBgcICQoLDA0ODw==' } }
        @{ Id = 'default.description'; Expr = 'Left(Trim([description]), 448)'; In = @{ description = ('説明' * 300) } }
        @{ Id = 'default.ignore'; Expr = 'IgnoreFlowIfNullOrEmpty([msExchUsageLocation])'; In = @{ msExchUsageLocation = 'JP' } }

        # 組み立ての例
        @{ Id = 'compose.upn'; Expr = 'ToLower(Join("@", NormalizeDiacritics(StripSpaces(Join(".", [givenName], [sn]))), "contoso.com"))'; In = @{ givenName = 'Zoë Ann'; sn = 'Müller' } }
        @{ Id = 'compose.mailnick'; Expr = 'Left(Replace(ToLower([sAMAccountName]), , "[^a-z0-9]", , "", , ), 20)'; In = @{ sAMAccountName = 'Taro.Yamada-01' } }
        @{ Id = 'compose.initials'; Expr = 'Join("", Left([givenName], 1), Left([sn], 1))'; In = @{ givenName = 'Taro'; sn = 'Yamada' } }
        @{ Id = 'compose.dept'; Expr = 'Switch(Trim([department]), Trim([department]), "営業部", "Sales", "開発部", "Engineering")'; In = @{ department = ' 営業部 ' } }
        @{ Id = 'compose.mailfromproxy'; Expr = 'Mid(Item([proxyAddresses], 1), 6, 100)'; In = @{ proxyAddresses = @('SMTP:taro@contoso.example', 'smtp:t@contoso.example') } }

        # 2 回目に足したもの（1 回目の記録で分かったことを確かめる）
        @{ Id = 'nd.block.00C0'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0xC0 0xFF) } }
        @{ Id = 'nd.block.0100'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x100 0x17F) } }
        @{ Id = 'nd.block.0180'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x180 0x24F) } }
        @{ Id = 'nd.block.1E00'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x1E00 0x1EFF) } }
        @{ Id = 'nd.block.0370'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x370 0x3FF) } }
        @{ Id = 'nd.block.0400'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x400 0x4FF) } }
        @{ Id = 'nd.block.0080'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0xA0 0xBF) } }
        @{ Id = 'nd.block.2000'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x2010 0x2027) } }
        @{ Id = 'replace.group.part'; Expr = 'Replace([a], , "@(?<dom>\w+)", "dom", "fabrikam", , )'; In = @{ a = 'john@contoso.com' } }
        @{ Id = 'replace.group.many'; Expr = 'Replace([a], , "(?<x>o)", "x", "0", , )'; In = @{ a = 'foo boo' } }
        @{ Id = 'replace.group.inner'; Expr = 'Replace([a], , "a(?<x>b)c", "x", "X", , )'; In = @{ a = 'zabcz abc' } }
        @{ Id = 'replace.attr.old'; Expr = 'Replace([a], "123", "(?<num>\d+)", "num", , "b", )'; In = @{ a = 'id-123'; b = 'x999' } }
        @{ Id = 'replace.attr.prefix'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = 'id-123'; b = 'x999' } }
        @{ Id = 'replace.attr.nogroup'; Expr = 'Replace([a], , "\d+", , , "b", )'; In = @{ a = 'id-123'; b = '999' } }
        @{ Id = 'replace.oldregex'; Expr = 'Replace([a], "b", "c", , "X", , )'; In = @{ a = 'abc' } }
        @{ Id = 'replace.multi.missing'; Expr = 'Replace([a], "x", , , [b], , )'; In = @{ a = 'axb' } }
        @{ Id = 'iif.gt.num'; Expr = 'IIF([a]>"9", "y", "n")'; In = @{ a = '10' } }
        @{ Id = 'iif.gt.case'; Expr = 'IIF([a]>"a", "y", "n")'; In = @{ a = 'B' } }
        @{ Id = 'iif.gt.str'; Expr = 'IIF([a]>"abc", "y", "n")'; In = @{ a = 'abd' } }
        @{ Id = 'iif.lt'; Expr = 'IIF([a]<"b", "y", "n")'; In = @{ a = 'a' } }
        @{ Id = 'iif.ge'; Expr = 'IIF([a]>="b", "y", "n")'; In = @{ a = 'b' } }
        @{ Id = 'iif.le'; Expr = 'IIF([a]<="b", "y", "n")'; In = @{ a = 'c' } }
        @{ Id = 'iif.gt.missing'; Expr = 'IIF([a]>"1", "y", "n")'; In = @{} }
        @{ Id = 'iif.gt.neg'; Expr = 'IIF([a]>"-5", "y", "n")'; In = @{ a = '-10' } }
        @{ Id = 'iif.eq.bool'; Expr = 'IIF(IsPresent([a])="True", "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.eq.boollower'; Expr = 'IIF(IsPresent([a])="true", "y", "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.eq.numlit'; Expr = 'IIF(BitAnd([u], 2)=2, "y", "n")'; In = @{ u = '514' } }
        @{ Id = 'iif.eq.count'; Expr = 'IIF(Count([m])="2", "y", "n")'; In = @{ m = @('a', 'b') } }
        @{ Id = 'iif.eq.multi1'; Expr = 'IIF([m]="x", "y", "n")'; In = @{ m = @('x') } }
        @{ Id = 'iif.eq.dotted'; Expr = 'IIF([a]="i", "y", "n")'; In = @{ a = 'I' } }
        @{ Id = 'iif.eq.turkish'; Expr = 'IIF([a]="i", "y", "n")'; In = @{ a = "`u{0130}" } }
        @{ Id = 'iif.eq.fullwidth'; Expr = 'IIF([a]="abc", "y", "n")'; In = @{ a = 'ＡＢＣ' } }
        @{ Id = 'iif.eq.kana'; Expr = 'IIF([a]="あ", "y", "n")'; In = @{ a = 'ア' } }
        @{ Id = 'iif.eq.sharps'; Expr = 'IIF([a]="STRASSE", "y", "n")'; In = @{ a = 'straße' } }
        @{ Id = 'iif.eq.empty'; Expr = 'IIF(Trim([a])="", "y", "n")'; In = @{ a = '  ' } }
        @{ Id = 'iif.cond.num'; Expr = 'IIF(BitAnd([u], 2), "y", "n")'; In = @{ u = '514' } }
        @{ Id = 'iif.cond.count'; Expr = 'IIF(Count([m]), "y", "n")'; In = @{ m = @('a') } }
        @{ Id = 'iif.cond.emptystr'; Expr = 'IIF("", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.upper'; Expr = 'IIF("TRUE", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.spaced'; Expr = 'IIF(" True", "y", "n")'; In = @{} }
        @{ Id = 'iif.cond.multi'; Expr = 'IIF([m], "y", "n")'; In = @{ m = @('True', 'False') } }
        @{ Id = 'iif.cond.boolinput'; Expr = 'IIF([a], "y", "n")'; In = @{ a = $true } }
        @{ Id = 'iif.result.fnmulti'; Expr = 'IIF(IsPresent([m]), Trim([m]), "")'; In = @{ m = @(' x', 'y ') } }
        @{ Id = 'iif.result.bool'; Expr = 'IIF(IsPresent([a]), IsPresent([a]), "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.result.num'; Expr = 'IIF(IsPresent([a]), BitAnd(3, 1), "n")'; In = @{ a = 'x' } }
        @{ Id = 'iif.cmp.notfirst'; Expr = 'IIF(IsPresent([a]), [a]="x", "n")'; In = @{ a = 'x' } }
        @{ Id = 'not.num'; Expr = 'Not(BitAnd(3, 1))'; In = @{} }
        @{ Id = 'not.boolinput'; Expr = 'Not([a])'; In = @{ a = $true } }
        @{ Id = 'not.boolinputfalse'; Expr = 'Not([a])'; In = @{ a = $false } }
        @{ Id = 'not.empty'; Expr = 'Not("")'; In = @{} }
        @{ Id = 'not.multi'; Expr = 'Not([m])'; In = @{ m = @('True', 'x') } }
        @{ Id = 'cbool.False'; Expr = 'CBool("False")'; In = @{} }
        @{ Id = 'cbool.falselower'; Expr = 'CBool("false")'; In = @{} }
        @{ Id = 'cbool.empty'; Expr = 'CBool("")'; In = @{} }
        @{ Id = 'cbool.space0'; Expr = 'CBool(" 0")'; In = @{} }
        @{ Id = 'cbool.decimal'; Expr = 'CBool("0.0")'; In = @{} }
        @{ Id = 'cbool.neg'; Expr = 'CBool("-1")'; In = @{} }
        @{ Id = 'cbool.boolinput'; Expr = 'CBool([a])'; In = @{ a = $false } }
        @{ Id = 'cbool.multi'; Expr = 'CBool([m])'; In = @{ m = @('0', '1') } }
        @{ Id = 'is.string.str'; Expr = 'IsString("abc")'; In = @{} }
        @{ Id = 'is.string.multi'; Expr = 'IsString([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'is.string.join'; Expr = 'IsString(Join(",", [a]))'; In = @{ a = 'x' } }
        @{ Id = 'is.string.date'; Expr = 'IsString(DateFromNum([p]))'; In = @{ p = '134098596000000000' } }
        @{ Id = 'is.string.empty'; Expr = 'IsString("")'; In = @{} }
        @{ Id = 'is.string.boolinput'; Expr = 'IsString([a])'; In = @{ a = $true } }
        @{ Id = 'is.present.boolinput'; Expr = 'IsPresent([a])'; In = @{ a = $false } }
        @{ Id = 'is.present.num'; Expr = 'IsPresent(BitAnd(1, 2))'; In = @{} }
        @{ Id = 'is.nullorempty.multi'; Expr = 'IsNullOrEmpty([m])'; In = @{ m = @('a') } }
        @{ Id = 'join.bool'; Expr = 'Join(",", IsPresent([a]), "x")'; In = @{ a = 'y' } }
        @{ Id = 'join.num'; Expr = 'Join(",", BitAnd(3, 1), "x")'; In = @{} }
        @{ Id = 'join.date'; Expr = 'Join(",", DateFromNum([p]), "x")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'join.iifmulti'; Expr = 'Join(",", IIF(IsPresent([m]), [m], ""))'; In = @{ m = @('x', 'y') } }
        @{ Id = 'join.boolinput'; Expr = 'Join(",", [a], "x")'; In = @{ a = $true } }
        @{ Id = 'trim.num'; Expr = 'Trim(BitAnd(3, 1))'; In = @{} }
        @{ Id = 'trim.bool'; Expr = 'Trim(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'trim.boolinput'; Expr = 'Trim([a])'; In = @{ a = $true } }
        @{ Id = 'left.bool'; Expr = 'Left(IsPresent([a]), 2)'; In = @{ a = 'x' } }
        @{ Id = 'left.big'; Expr = 'Left([a], "99999999999")'; In = @{ a = 'John' } }
        @{ Id = 'left.decimal'; Expr = 'Left([a], "2.5")'; In = @{ a = 'John' } }
        @{ Id = 'lower.bool'; Expr = 'ToLower(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'switch.num'; Expr = 'Switch(BitAnd([u], 2), "d", "2", "disabled")'; In = @{ u = '514' } }
        @{ Id = 'switch.cmp'; Expr = 'Switch([a]="x", "d", "True", "y")'; In = @{ a = 'x' } }
        @{ Id = 'switch.multi2'; Expr = 'Switch([m], "def", "y", "Y")'; In = @{ m = @('x', 'y') } }
        @{ Id = 'switch.emptykey'; Expr = 'Switch([a], "def", "", "empty")'; In = @{} }
        @{ Id = 'coalesce.bool'; Expr = 'Coalesce(IsPresent([a]), "x")'; In = @{} }
        @{ Id = 'coalesce.fnmulti'; Expr = 'Coalesce(Trim([m]), "x")'; In = @{ m = @(' a', 'b ') } }
        @{ Id = 'item.neg'; Expr = 'Item([m], -1)'; In = @{ m = @('a', 'b') } }
        @{ Id = 'item.fn'; Expr = 'Item(Split([a], ","), 2)'; In = @{ a = 'x,y,z' } }
        @{ Id = 'count.blank'; Expr = 'Count(Trim([a]))'; In = @{ a = '  ' } }
        @{ Id = 'count.const'; Expr = 'Count("x")'; In = @{} }
        @{ Id = 'word.dot'; Expr = 'Word([a], 2, ".")'; In = @{ a = 'a.b.c' } }
        @{ Id = 'word.backslash'; Expr = 'Word([a], 2, "\\")'; In = @{ a = 'DOMAIN\user' } }
        @{ Id = 'word.strnum'; Expr = 'Word([a], "2", " ")'; In = @{ a = 'a b' } }
        @{ Id = 'word.emptydelim'; Expr = 'Word([a], 1, "")'; In = @{ a = 'a b' } }
        @{ Id = 'split.dot'; Expr = 'Split([a], ".")'; In = @{ a = 'a.b.c' } }
        @{ Id = 'split.pipe'; Expr = 'Split([a], "|")'; In = @{ a = 'a|b' } }
        @{ Id = 'split.emptydelim'; Expr = 'Split([a], "")'; In = @{ a = 'ab' } }
        @{ Id = 'split.only'; Expr = 'Split([a], ",")'; In = @{ a = ',' } }
        @{ Id = 'dn.lower'; Expr = 'DNComponent([dn], 2)'; In = @{ dn = 'cn=joe,ou=sales,dc=contoso' } }
        @{ Id = 'dn.spaces'; Expr = 'DNComponent([dn], 2)'; In = @{ dn = 'CN=Joe , OU = Sales ,DC=contoso' } }
        @{ Id = 'dn.noequals'; Expr = 'DNComponent([dn], 2)'; In = @{ dn = 'a,b' } }
        @{ Id = 'dn.strnum'; Expr = 'DNComponent([dn], "1")'; In = @{ dn = 'CN=Joe,OU=Sales' } }
        @{ Id = 'dn.equalsinvalue'; Expr = 'DNComponent([dn], 1)'; In = @{ dn = 'CN=a=b,OU=Sales' } }
        @{ Id = 'sid.notsid'; Expr = 'StringFromSID([s])'; In = @{ s = 'AQID' } }
        @{ Id = 'sid.wellknown'; Expr = 'StringFromSID([s])'; In = @{ s = 'AQEAAAAAAAUSAAAA' } }
        @{ Id = 'basic.num.neg'; Expr = '-5'; In = @{} }
        @{ Id = 'basic.num.dec'; Expr = '1.5'; In = @{} }
        @{ Id = 'basic.num.big'; Expr = '99999999999'; In = @{} }
        @{ Id = 'basic.num.lead0'; Expr = '007'; In = @{} }
        @{ Id = 'basic.str.t'; Expr = '"a\tb"'; In = @{} }
        @{ Id = 'basic.str.u'; Expr = '"\u0041"'; In = @{} }
        @{ Id = 'basic.str.endbackslash'; Expr = '"a\\"'; In = @{} }
        @{ Id = 'basic.bool.false'; Expr = 'IIF(False, "y", "n")'; In = @{} }
        @{ Id = 'basic.bool.top'; Expr = 'True'; In = @{} }
        @{ Id = 'basic.attr.space'; Expr = '[ a ]'; In = @{ a = 'x' } }
        @{ Id = 'basic.attr.dot'; Expr = '[a.b]'; In = @{ 'a.b' = 'x' } }
        @{ Id = 'basic.boolinput'; Expr = '[a]'; In = @{ a = $true } }
        @{ Id = 'default.enabled.inetorg.bool'; Expr = 'IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), Not([accountDisabled]))'; In = @{ accountDisabled = $true } }
        @{ Id = 'cstr.neg'; Expr = 'CStr(-5)'; In = @{} }
        @{ Id = 'cstr.boolinput'; Expr = 'CStr([a])'; In = @{ a = $true } }
        @{ Id = 'date.fmt.z'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyy-MM-dd zzz")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.offset'; Expr = 'FormatDateTime([a], , "yyyy-MM-ddTHH:mmzzz", "yyyy-MM-dd HH:mm")'; In = @{ a = '2025-12-18T09:00+09:00' } }
        @{ Id = 'date.fmt.offset.rt'; Expr = 'FormatDateTime([a], "RoundtripKind", "yyyy-MM-ddTHH:mmzzz", "yyyy-MM-dd HH:mm K")'; In = @{ a = '2025-12-18T09:00+09:00' } }
        @{ Id = 'date.fmt.u'; Expr = 'FormatDateTime(DateFromNum([p]), , , "u")'; In = @{ p = '134098596000000000' } }
        @{ Id = 'date.fmt.d'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "d")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.G'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "G")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.quote'; Expr = 'FormatDateTime([a], , "yyyy-MM-dd", "yyyy\"年\"M\"月\"")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.whencreated'; Expr = 'FormatDateTime([a], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")'; In = @{ a = '20251218104000.0Z' } }
        @{ Id = 'date.fmt.badstyle'; Expr = 'FormatDateTime([a], "Nope", "yyyy-MM-dd", "yyyyMMdd")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fmt.combostyle'; Expr = 'FormatDateTime([a], "AssumeUniversal, AdjustToUniversal", "yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm K")'; In = @{ a = '2025-12-18 09:00' } }
        @{ Id = 'date.fmt.inputmismatch'; Expr = 'FormatDateTime([a], , "yyyyMMdd", "yyyy-MM-dd")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'date.fromnum.dec'; Expr = 'DateFromNum([p])'; In = @{ p = '1.5E17' } }
        @{ Id = 'date.fromnum.space'; Expr = 'DateFromNum([p])'; In = @{ p = ' 134098596000000000' } }
        @{ Id = 'b64.from.ascii'; Expr = 'ConvertFromBase64("SGk=", ASCII)'; In = @{} }
        @{ Id = 'b64.from.badenc'; Expr = 'ConvertFromBase64("SGk=", Foo)'; In = @{} }
        @{ Id = 'b64.from.missing'; Expr = 'ConvertFromBase64([a])'; In = @{} }
        @{ Id = 'b64.to.multi'; Expr = 'ConvertToBase64([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'hex.to.multi'; Expr = 'ConvertToUTF8Hex([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'instr.multi'; Expr = 'InStr([m], "b")'; In = @{ m = @('ab', 'b') } }
        @{ Id = 'instr.strstart'; Expr = 'InStr([a], "c", "2")'; In = @{ a = 'abc' } }
        @{ Id = 'strip.num'; Expr = 'StripSpaces(BitAnd(3, 1))'; In = @{} }
        @{ Id = 'append.bool'; Expr = 'Append(IsPresent([a]), "!")'; In = @{ a = 'x' } }
        @{ Id = 'dedup.fn'; Expr = 'RemoveDuplicates(Split([a], ","))'; In = @{ a = 'a,b,A' } }
        @{ Id = 'ignore.nested'; Expr = 'Join(",", IgnoreFlowIfNullOrEmpty([a]), "x")'; In = @{} }
        @{ Id = 'error.nested.notchosen'; Expr = 'IIF(IsPresent([a]), Join("@", [a], "x"), Error("no"))'; In = @{ a = 'y' } }
        # 3 回目に足したもの（Learn の 3 つのリファレンスの例と仕様。Cloud Sync、アプリのプロビジョニング、Connect Sync）
        # Cloud Sync の式のリファレンスの例
        @{ Id = 'learn.cs.append'; Expr = 'Append([userPrincipalName], ".test")'; In = @{ userPrincipalName = 'John.Doe@contoso.com' } }
        @{ Id = 'learn.cs.cbool'; Expr = 'CBool([attrib1] = [attrib2])'; In = @{ attrib1 = 'x'; attrib2 = 'x' } }
        @{ Id = 'learn.cs.cstr'; Expr = 'CStr([dn])'; In = @{ dn = 'cn=Joe,dc=contoso,dc=com' } }
        @{ Id = 'learn.cs.datefromnum'; Expr = 'DateFromNum(129699324000000000)'; In = @{} }
        @{ Id = 'learn.cs.fdt3'; Expr = 'FormatDateTime([extensionAttribute1], "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")'; In = @{ extensionAttribute1 = '20150123105347.1Z' } }
        @{ Id = 'learn.cs.iif'; Expr = 'IIF([employeeType]="Intern","t-" & [alias],[alias])'; In = @{ employeeType = 'Intern'; alias = 'jdoe' } }
        @{ Id = 'learn.cs.iif.false'; Expr = 'IIF([employeeType]="Intern","t-" & [alias],[alias])'; In = @{ employeeType = 'Employee'; alias = 'jdoe' } }
        @{ Id = 'learn.cs.instr'; Expr = 'InStr("The quick brown fox","quick")'; In = @{} }
        @{ Id = 'learn.cs.instr.start'; Expr = 'InStr("repEated","e",3)'; In = @{} }
        @{ Id = 'learn.cs.instr.strcompare'; Expr = 'InStr("repEated","e",3,"vbBinaryCompare")'; In = @{} }
        @{ Id = 'learn.cs.item'; Expr = 'Mid(Item([proxyAddresses],Contains([proxyAddresses], "SMTP:")),6)'; In = @{ proxyAddresses = @('smtp:a@contoso.com', 'SMTP:b@contoso.com') } }
        @{ Id = 'learn.cs.left'; Expr = 'Left("John Doe", 3)'; In = @{} }
        @{ Id = 'learn.cs.word'; Expr = 'Word("The quick brown fox",3," ")'; In = @{} }
        @{ Id = 'learn.cs.stripdomain'; Expr = 'Replace([mail], "@contoso.com", , ,"", ,)'; In = @{ mail = 'john.doe@contoso.com' } }
        @{ Id = 'learn.cs.alias'; Expr = 'Append(Mid([givenName], 1, 3), Mid([surname], 1, 5))'; In = @{ givenName = 'John'; surname = 'Doe' } }
        @{ Id = 'learn.cs.nd'; Expr = 'NormalizeDiacritics([givenName])'; In = @{ givenName = 'Zoë' } }
        @{ Id = 'learn.cs.split'; Expr = 'Split([extensionAttribute5], ",")'; In = @{ extensionAttribute5 = 'PermissionSetOne, PermissionSetTwo' } }
        @{ Id = 'learn.cs.switch'; Expr = 'Switch([state], "Australia/Sydney", "NSW", "Australia/Sydney","QLD", "Australia/Brisbane", "SA", "Australia/Adelaide")'; In = @{ state = 'QLD' } }
        @{ Id = 'learn.cs.regex'; Expr = 'Replace([mailNickname], , "[a-zA-Z_]*", , "", , )'; In = @{ mailNickname = 'john_doe72' } }
        @{ Id = 'learn.cs.upn'; Expr = 'ToLower(Join("@", NormalizeDiacritics(StripSpaces(Join(".",  [PreferredFirstName], [PreferredLastName]))), "contoso.com"))'; In = @{ PreferredFirstName = 'John'; PreferredLastName = 'Smith' } }
        @{ Id = 'learn.cs.selectunique'; Expr = 'SelectUniqueValue(Join("@", NormalizeDiacritics(StripSpaces(Join(".",  [PreferredFirstName], [PreferredLastName]))), "contoso.com"), Join("@", NormalizeDiacritics(StripSpaces(Join(".",  Mid([PreferredFirstName], 1, 1), [PreferredLastName]))), "contoso.com"))'; In = @{ PreferredFirstName = 'John'; PreferredLastName = 'Smith' } }
        # アプリのプロビジョニングの式のリファレンスの例
        @{ Id = 'learn.ap.comma'; Expr = 'Join(", ", "", [surname], [givenName])'; In = @{ givenName = 'John'; surname = 'Doe' } }
        @{ Id = 'learn.ap.id'; Expr = 'Join("", 1000, Replace(ConvertToUTF8Hex([objectId]), , "[a-zA-Z_]*", , "", , ))'; In = @{ objectId = '00aa00aa-bb11-cc22-dd33-44ee44ee44ee' } }
        @{ Id = 'learn.ap.smtp'; Expr = 'Append("SMTP:", Join("@", Join(".", [givenName], [surname]), "contoso.com"))'; In = @{ givenName = 'John'; surname = 'Doe' } }
        @{ Id = 'learn.ap.proxy'; Expr = 'Split(Join(",", Append("smtp:", Join("@", NormalizeDiacritics(StripSpaces(Join(".", [givenName], [surname]))), "contoso.onmicrosoft.com")), Append("SMTP:", Join("@", NormalizeDiacritics(StripSpaces(Join(".", [givenName], [surname]))), "contoso.com"))), ",")'; In = @{ givenName = 'John'; surname = 'Doe' } }
        @{ Id = 'learn.ap.switch.lower'; Expr = 'Switch(ToLower([statusFlag]), "0", "true", "1", "false", "0")'; In = @{ statusFlag = 'TRUE' } }
        @{ Id = 'learn.ap.switch.empty'; Expr = 'Switch([statusFlag], "Default Value", "true", "1", "", "0")'; In = @{} }
        @{ Id = 'learn.ap.switch.emptystr'; Expr = 'Switch([statusFlag], "Default Value", "true", "1", "", "0")'; In = @{ statusFlag = '' } }
        @{ Id = 'learn.ap.ignore.switch'; Expr = 'IgnoreFlowIfNullOrEmpty(Switch([prefix], "", "3443", "Dr.", "3444", "Prof.", "3445", "Prof. Dr."))'; In = @{ prefix = '3443' } }
        @{ Id = 'learn.ap.ignore.switch.none'; Expr = 'IgnoreFlowIfNullOrEmpty(Switch([prefix], "", "3443", "Dr.", "3444", "Prof.", "3445", "Prof. Dr."))'; In = @{ prefix = '9999' } }
        @{ Id = 'learn.ap.iif'; Expr = 'IIF([country]="USA",[country],[department])'; In = @{ country = 'USA'; department = 'Sales' } }
        @{ Id = 'learn.ap.iif.and'; Expr = 'IIF([country]="USA",IIF([state]="CA","True","False"),"False")'; In = @{ country = 'USA'; state = 'CA' } }
        @{ Id = 'learn.ap.iif.or'; Expr = 'IIF([country]="USA","True",IIF([state]="CA","True","False"))'; In = @{ country = 'JP'; state = 'CA' } }
        @{ Id = 'learn.ap.iif.eqempty'; Expr = 'IIF([country]="","Other",[country])'; In = @{ country = '' } }
        @{ Id = 'learn.ap.iif.nullorempty'; Expr = 'IIF(IsNullOrEmpty([country]),"Other",[country])'; In = @{} }
        @{ Id = 'learn.ap.iif.present'; Expr = 'IIF(IsPresent([country]),[country],"Other")'; In = @{} }
        @{ Id = 'learn.ap.iif.present.emptystr'; Expr = 'IIF(IsPresent([country]),[country],"Other")'; In = @{ country = '' } }
        @{ Id = 'learn.ap.iif.switch'; Expr = 'Switch([country],[country],"","Other")'; In = @{} }
        @{ Id = 'learn.ap.iif.switch.value'; Expr = 'Switch([country],[country],"","Other")'; In = @{ country = 'JP' } }
        @{ Id = 'learn.ap.iif.ignore'; Expr = 'IIF(IgnoreFlowIfNullOrEmpty([country]),[country],"Other")'; In = @{} }
        @{ Id = 'learn.ap.replace.old'; Expr = 'Replace([BusinessTitle],"Product Developer", , , "Software Engineer", , )'; In = @{ BusinessTitle = 'Product Developer' } }
        @{ Id = 'learn.ap.replace.template'; Expr = 'Replace([UserID],"<username>", , , , , "<username>@contoso.com")'; In = @{ UserID = 'jsmith' } }
        @{ Id = 'learn.ap.replace.groupref'; Expr = 'Replace([telephoneNumber], , "\\+(?<isdCode>\\d* )(?<phoneNumber>\\d{10})", , "${phoneNumber}", , )'; In = @{ telephoneNumber = '+91 9998887777' } }
        @{ Id = 'learn.ap.replace.collapse'; Expr = 'Replace([mobile], , "[()\\s-]+", , "", , )'; In = @{ mobile = '+1 (999) 888-7777' } }
        @{ Id = 'learn.ap.replace.street'; Expr = 'Replace([AddressLineData], ,"(?<streetNumber>^\\d*)","streetNumber", "888", , )'; In = @{ AddressLineData = '545 Tremont Street' } }
        @{ Id = 'learn.ap.replace.suffix'; Expr = 'Replace([userPrincipalName], , "(?<Suffix>@(.)*)", "Suffix", "", , )'; In = @{ userPrincipalName = 'jsmith@contoso.com' } }
        @{ Id = 'learn.ap.replace.attr'; Expr = 'Replace([telephoneNumber], , "\\+(?<isdCode>\\d* )(?<phoneNumber>\\d{10})", "phoneNumber" , , [mobile], )'; In = @{ telephoneNumber = ''; mobile = '+91 8887779999' } }
        @{ Id = 'learn.ap.replace.attr.missing'; Expr = 'Replace([telephoneNumber], , "\\+(?<isdCode>\\d* )(?<phoneNumber>\\d{10})", "phoneNumber" , , [mobile], )'; In = @{ mobile = '+91 8887779999' } }
        @{ Id = 'learn.ap.replace.attr.present'; Expr = 'Replace([telephoneNumber], , "\\+(?<isdCode>\\d* )(?<phoneNumber>\\d{10})", "phoneNumber" , , [mobile], )'; In = @{ telephoneNumber = '+91 9998887777'; mobile = '+91 8887779999' } }
        @{ Id = 'learn.ap.replace.attr.name'; Expr = 'Replace([telephoneNumber], , "\\+(?<isdCode>\\d* )(?<phoneNumber>\\d{10})", "phoneNumber" , , "mobile", )'; In = @{ telephoneNumber = ''; mobile = '+91 8887779999' } }
        # Replace の replacementAttributeName（属性名を文字列で渡す形と、属性で渡す形）
        @{ Id = 'replace.attrname.bothmissing'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{} }
        @{ Id = 'replace.attrname.prefix'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = 'x999y' } }
        @{ Id = 'replace.attrname.nomatch'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = 'abc' } }
        @{ Id = 'replace.attrname.two'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = '12-34' } }
        @{ Id = 'replace.attrname.empty'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = ''; b = '999' } }
        @{ Id = 'replace.attrname.space'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = ' '; b = '999' } }
        @{ Id = 'replace.attrname.multi'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = @('1', '2') } }
        @{ Id = 'replace.attrname.sourcemulti'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = @('x', 'y'); b = '999' } }
        @{ Id = 'replace.attrname.case'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "B", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.ref'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , [b], )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.ref.name'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , [b], )'; In = @{ b = 'c'; c = '777' } }
        @{ Id = 'replace.attrname.badgroup'; Expr = 'Replace([a], , "(?<num>\d+)", "zzz", , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.withrepl'; Expr = 'Replace([a], , "(?<num>\d+)", "num", "R", "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.withrepl.present'; Expr = 'Replace([a], , "(?<num>\d+)", "num", "R", "b", )'; In = @{ a = 'id-123'; b = '999' } }
        @{ Id = 'replace.attrname.nogroup.missing'; Expr = 'Replace([a], , "\d+", , , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.nogroup.nob'; Expr = 'Replace([a], , "\d+", , , "b", )'; In = @{ a = 'id-123' } }
        @{ Id = 'replace.attrname.nogroup.repl'; Expr = 'Replace([a], , "\d+", , "R", "b", )'; In = @{ a = 'id-123'; b = '999' } }
        # CDate（アプリのプロビジョニング: UTC の M/d/yyyy h:mm:ss tt。Connect Sync にも例がある）
        @{ Id = 'learn.ap.cdate1'; Expr = 'CDate([StatusHireDate])'; In = @{ StatusHireDate = '2020-03-16-07:00' } }
        @{ Id = 'learn.ap.cdate2'; Expr = 'CDate("2021-06-30+08:00")'; In = @{} }
        @{ Id = 'learn.ap.cdate3'; Expr = 'CDate("2009-06-15T01:45:30-07:00")'; In = @{} }
        @{ Id = 'learn.sync.cdate'; Expr = 'CDate("2013-01-10 4:00 PM -8")'; In = @{} }
        @{ Id = 'cdate.utc'; Expr = 'CDate([a])'; In = @{ a = '2025-12-18T09:05:07Z' } }
        @{ Id = 'cdate.local'; Expr = 'CDate([a])'; In = @{ a = '2025-12-18 13:05' } }
        @{ Id = 'cdate.us'; Expr = 'CDate([a])'; In = @{ a = '12/25/2007' } }
        @{ Id = 'cdate.offset.pm'; Expr = 'CDate([a])'; In = @{ a = '2025-12-18T13:05:09+09:00' } }
        @{ Id = 'cdate.fraction'; Expr = 'CDate([a])'; In = @{ a = '2025-12-18T09:00:00.987Z' } }
        @{ Id = 'cdate.gentime'; Expr = 'CDate([a])'; In = @{ a = '20251218104000.0Z' } }
        @{ Id = 'cdate.own'; Expr = 'CDate([a])'; In = @{ a = '1/2/2025 3:04:05 PM' } }
        @{ Id = 'cdate.dmy'; Expr = 'CDate([a])'; In = @{ a = '25/12/2007' } }
        @{ Id = 'cdate.bad'; Expr = 'CDate([a])'; In = @{ a = 'abc' } }
        @{ Id = 'cdate.empty'; Expr = 'CDate([a])'; In = @{ a = '' } }
        @{ Id = 'cdate.missing'; Expr = 'CDate([a])'; In = @{} }
        @{ Id = 'cdate.multi'; Expr = 'CDate([m])'; In = @{ m = @('2025-01-01', '2025-02-01') } }
        @{ Id = 'cdate.fromnum'; Expr = 'CDate(DateFromNum([p]))'; In = @{ p = '134098596000000000' } }
        @{ Id = 'cdate.fdt'; Expr = 'FormatDateTime(CDate([a]), , , "yyyy-MM-dd HH:mm")'; In = @{ a = '2025-12-18T09:00:00+09:00' } }
        @{ Id = 'cdate.fdt.in'; Expr = 'FormatDateTime(CDate([a]), , "M/d/yyyy h:mm:ss tt", "yyyy-MM-dd HH:mm")'; In = @{ a = '2025-12-18T09:00:00+09:00' } }
        @{ Id = 'cdate.join'; Expr = 'Join("|", CDate([a]), "x")'; In = @{ a = '2025-12-18' } }
        @{ Id = 'cdate.year1'; Expr = 'CDate([a])'; In = @{ a = '0001-01-01T00:00:00Z' } }
        # DateAdd（間隔は yyyy、m、d、ww、h、n、s。Connect Sync には q、y、w もある）
        @{ Id = 'learn.ap.dateadd.d'; Expr = 'DateAdd("d", 7, CDate([StatusHireDate]))'; In = @{ StatusHireDate = '2012-03-16-07:00' } }
        @{ Id = 'learn.ap.dateadd.dneg'; Expr = 'DateAdd("d", -10, CDate([StatusHireDate]))'; In = @{ StatusHireDate = '2012-03-16-07:00' } }
        @{ Id = 'learn.ap.dateadd.ww'; Expr = 'DateAdd("ww", 2, CDate([StatusHireDate]))'; In = @{ StatusHireDate = '2012-03-16-07:00' } }
        @{ Id = 'learn.ap.dateadd.m'; Expr = 'DateAdd("m", 10, CDate([StatusHireDate]))'; In = @{ StatusHireDate = '2012-03-16-07:00' } }
        @{ Id = 'learn.ap.dateadd.yyyy'; Expr = 'DateAdd("yyyy", 2, CDate([StatusHireDate]))'; In = @{ StatusHireDate = '2012-03-16-07:00' } }
        @{ Id = 'learn.sync.dateadd'; Expr = 'DateAdd("m", 3, CDate("2001-01-01"))'; In = @{} }
        @{ Id = 'dateadd.h'; Expr = 'DateAdd("h", 30, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.n'; Expr = 'DateAdd("n", -90, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.s'; Expr = 'DateAdd("s", 3661, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.q'; Expr = 'DateAdd("q", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.y'; Expr = 'DateAdd("y", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.w'; Expr = 'DateAdd("w", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.upper'; Expr = 'DateAdd("D", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.bad'; Expr = 'DateAdd("x", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.monthend'; Expr = 'DateAdd("m", 1, CDate([a]))'; In = @{ a = '2025-01-31T00:00:00Z' } }
        @{ Id = 'dateadd.leap'; Expr = 'DateAdd("yyyy", 1, CDate([a]))'; In = @{ a = '2024-02-29T00:00:00Z' } }
        @{ Id = 'dateadd.decimal'; Expr = 'DateAdd("d", "1.5", CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.strnum'; Expr = 'DateAdd("d", [n], CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z'; n = '3' } }
        @{ Id = 'dateadd.badnum'; Expr = 'DateAdd("d", "x", CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.rawstr'; Expr = 'DateAdd("d", 1, [a])'; In = @{ a = '2025-12-18T09:00:00+09:00' } }
        @{ Id = 'dateadd.fromnum'; Expr = 'DateAdd("d", 1, DateFromNum([p]))'; In = @{ p = '134098596000000000' } }
        @{ Id = 'dateadd.missing'; Expr = 'DateAdd("d", 1, CDate([a]))'; In = @{} }
        @{ Id = 'dateadd.missingnum'; Expr = 'DateAdd("d", [n], CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.baddate'; Expr = 'DateAdd("d", 1, [a])'; In = @{ a = 'abc' } }
        # DateDiff（date2 が後なら正）
        @{ Id = 'learn.ap.datediff.d'; Expr = 'DateDiff("d", CDate("2021-08-18+08:00"), CDate("2021-08-31+08:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.dneg'; Expr = 'DateDiff("d", CDate("8/25/2021 5:41:18 PM"), CDate("2012-03-16-07:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.ww'; Expr = 'DateDiff("ww", CDate("8/25/2021 5:41:18 PM"), CDate("2012-03-16-07:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.m'; Expr = 'DateDiff("m", CDate("8/25/2021 5:41:18 PM"), CDate("2012-03-16-07:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.yyyy'; Expr = 'DateDiff("yyyy", CDate("8/25/2021 5:41:18 PM"), CDate("2012-03-16-07:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.same'; Expr = 'DateDiff("d", CDate("2021-08-31+08:00"), CDate("2021-08-31+08:00"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.h'; Expr = 'DateDiff("h", CDate("2021-08-24"), CDate("2021-08-25"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.n'; Expr = 'DateDiff("n", CDate("2021-08-24"), CDate("2021-08-25"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.s'; Expr = 'DateDiff("s", CDate("2021-08-24"), CDate("2021-08-25"))'; In = @{} }
        @{ Id = 'learn.ap.datediff.iif'; Expr = 'Switch([Active], , "1", IIF(DateDiff("d", CDate([Now]), CDate([StatusHireDate])) > 5, "False", "True"), "0", "False")'; In = @{ Active = '1'; Now = '2021-08-01'; StatusHireDate = '2021-08-10' } }
        @{ Id = 'datediff.raw'; Expr = 'DateDiff("d", [a], [b])'; In = @{ a = '2021-08-18'; b = '2021-08-31' } }
        @{ Id = 'datediff.partial'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T23:00:00Z'; b = '2021-08-19T01:00:00Z' } }
        @{ Id = 'datediff.partialh'; Expr = 'DateDiff("h", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T23:59:00Z'; b = '2021-08-19T00:01:00Z' } }
        @{ Id = 'datediff.m.partial'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-01-31T00:00:00Z'; b = '2021-02-01T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.partial'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2021-12-31T00:00:00Z'; b = '2022-01-01T00:00:00Z' } }
        @{ Id = 'datediff.ww.partial'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.q'; Expr = 'DateDiff("q", CDate([a]), CDate([b]))'; In = @{ a = '2021-01-15T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.bad'; Expr = 'DateDiff("x", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.missing'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.now'; Expr = 'IIF(DateDiff("d", Now(), CDate("2000-01-01")) < 0, "past", "future")'; In = @{} }
        # NumFromDate（ISO 8601 の日時を AD の日付の形にする）
        @{ Id = 'learn.ap.numfromdate'; Expr = 'NumFromDate(Join("", FormatDateTime([ContractEndDate], ,"yyyy-MM-ddzzz", "yyyy-MM-dd"), " 23:59:59-08:00"))'; In = @{ ContractEndDate = '2020-12-31-08:00' } }
        @{ Id = 'learn.sync.numfromdate'; Expr = 'NumFromDate(CDate("2012-01-01 23:00:00"))'; In = @{} }
        @{ Id = 'numfromdate.utc'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-01-01T00:00:00Z' } }
        @{ Id = 'numfromdate.offset'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-01-01T09:00:00+09:00' } }
        @{ Id = 'numfromdate.local'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-01-01 09:00:00' } }
        @{ Id = 'numfromdate.us'; Expr = 'NumFromDate([a])'; In = @{ a = '1/2/2025 3:04:05 PM' } }
        @{ Id = 'numfromdate.fraction'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-01-01T00:00:00.5Z' } }
        @{ Id = 'numfromdate.fromnum'; Expr = 'NumFromDate(DateFromNum([p]))'; In = @{ p = '134098596123456789' } }
        @{ Id = 'numfromdate.bad'; Expr = 'NumFromDate([a])'; In = @{ a = 'abc' } }
        @{ Id = 'numfromdate.missing'; Expr = 'NumFromDate([a])'; In = @{} }
        @{ Id = 'numfromdate.multi'; Expr = 'NumFromDate([m])'; In = @{ m = @('2025-01-01', '2025-02-01') } }
        @{ Id = 'numfromdate.early'; Expr = 'NumFromDate([a])'; In = @{ a = '1600-12-31T00:00:00Z' } }
        # Len（アプリのプロビジョニング: 値なしと空は 0。数も渡せる）
        @{ Id = 'learn.ap.len'; Expr = 'Len("John Doe")'; In = @{} }
        @{ Id = 'learn.ap.len.int'; Expr = 'Len(42568)'; In = @{} }
        @{ Id = 'learn.ap.len.dec'; Expr = 'Len(42568.75)'; In = @{} }
        @{ Id = 'learn.ap.len.alias'; Expr = 'IIF(Len([LastName]) <= 5,  Left(Join ("",[LastName],[FirstName]),10),  Join("", Mid([LastName],1,9), Mid([FirstName],1,1)) )'; In = @{ FirstName = 'John'; LastName = 'Smith' } }
        @{ Id = 'learn.ap.len.alias.long'; Expr = 'IIF(Len([LastName]) <= 5,  Left(Join ("",[LastName],[FirstName]),10),  Join("", Mid([LastName],1,9), Mid([FirstName],1,1)) )'; In = @{ FirstName = 'John'; LastName = 'Parker' } }
        @{ Id = 'len.missing'; Expr = 'Len([a])'; In = @{} }
        @{ Id = 'len.empty'; Expr = 'Len([a])'; In = @{ a = '' } }
        @{ Id = 'len.spaces'; Expr = 'Len([a])'; In = @{ a = ' a ' } }
        @{ Id = 'len.jp'; Expr = 'Len([a])'; In = @{ a = '営業部' } }
        @{ Id = 'len.surrogate'; Expr = 'Len([a])'; In = @{ a = '😀' } }
        @{ Id = 'len.multi'; Expr = 'Len([m])'; In = @{ m = @('ab', 'cde') } }
        @{ Id = 'len.bool'; Expr = 'Len(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'len.num'; Expr = 'Len(BitAnd(255, 255))'; In = @{} }
        @{ Id = 'len.date'; Expr = 'Len(DateFromNum([p]))'; In = @{ p = '134098596000000000' } }
        @{ Id = 'len.boolinput'; Expr = 'Len([a])'; In = @{ a = $true } }
        @{ Id = 'len.cmp'; Expr = 'IIF(Len([a]) > 3, "long", "short")'; In = @{ a = 'abcd' } }
        @{ Id = 'len.cmp.missing'; Expr = 'IIF(Len([a]) > 3, "long", "short")'; In = @{} }
        # PCase（区切りの指定がなければ .NET の ToTitleCase。指定すればその文字だけで区切る）
        @{ Id = 'learn.ap.pcase'; Expr = 'PCase([firstName])'; In = @{ firstName = 'PABLO GONSALVES (SECOND)' } }
        @{ Id = 'learn.ap.pcase.seps'; Expr = 'PCase([lastName]," ''-")'; In = @{ lastName = 'PINTO-DE''SILVA' } }
        @{ Id = 'learn.ap.pcase.join'; Expr = 'PCase(Join(" ",[firstName],[lastName]))'; In = @{ firstName = 'GREGORY'; lastName = 'JAMES' } }
        @{ Id = 'learn.sync.pcase'; Expr = 'PCase("TEsT")'; In = @{} }
        @{ Id = 'pcase.apostrophe'; Expr = 'PCase([a])'; In = @{ a = "o'neil mcdonald" } }
        @{ Id = 'pcase.hyphen'; Expr = 'PCase([a])'; In = @{ a = 'jean-luc picard' } }
        @{ Id = 'pcase.underscore'; Expr = 'PCase([a])'; In = @{ a = 'hello_world' } }
        @{ Id = 'pcase.dot'; Expr = 'PCase([a])'; In = @{ a = 'a.b c,d' } }
        @{ Id = 'pcase.digits'; Expr = 'PCase([a])'; In = @{ a = '3rd street abc123def' } }
        @{ Id = 'pcase.accent'; Expr = 'PCase([a])'; In = @{ a = 'ÉCOLE élève' } }
        @{ Id = 'pcase.turkish'; Expr = 'PCase([a])'; In = @{ a = 'istanbul İZMİR' } }
        @{ Id = 'pcase.spaces'; Expr = 'PCase([a])'; In = @{ a = '  john  doe ' } }
        @{ Id = 'pcase.jp'; Expr = 'PCase([a])'; In = @{ a = '営業 abc' } }
        @{ Id = 'pcase.mixed'; Expr = 'PCase([a])'; In = @{ a = 'mACdonald' } }
        @{ Id = 'pcase.seps.comma'; Expr = 'PCase([a], ",")'; In = @{ a = 'hello world,foo bar' } }
        @{ Id = 'pcase.seps.emptystr'; Expr = 'PCase([a], "")'; In = @{ a = 'hello world' } }
        @{ Id = 'pcase.seps.upper'; Expr = 'PCase([a], " ")'; In = @{ a = 'HELLO WORLD' } }
        @{ Id = 'pcase.seps.digits'; Expr = 'PCase([a], " ")'; In = @{ a = '3rd street' } }
        @{ Id = 'pcase.seps.multi'; Expr = 'PCase([a], "-/")'; In = @{ a = 'aa-bb/cc dd' } }
        @{ Id = 'pcase.missing'; Expr = 'PCase([a])'; In = @{} }
        @{ Id = 'pcase.empty'; Expr = 'PCase([a])'; In = @{ a = '' } }
        @{ Id = 'pcase.multi'; Expr = 'PCase([m])'; In = @{ m = @('ab cd', 'EF') } }
        @{ Id = 'pcase.seps.missing'; Expr = 'PCase([a], [s])'; In = @{ a = 'ab cd' } }
        # Redact（値はそのまま。ログで隠すだけ）と RandomString（値は毎回変わるので、長さだけ比べる）
        @{ Id = 'learn.ap.redact.str'; Expr = 'Redact("StringToBeRedacted")'; In = @{} }
        @{ Id = 'redact.missing'; Expr = 'Redact([a])'; In = @{} }
        @{ Id = 'redact.multi'; Expr = 'Redact([m])'; In = @{ m = @('a', 'b') } }
        @{ Id = 'redact.nested'; Expr = 'Join("|", Redact([a]), Trim(Redact([b])))'; In = @{ a = 'x'; b = ' y ' } }
        @{ Id = 'learn.ap.redact.random'; Expr = 'Len(Redact(RandomString(6,3,0,0,3)))'; In = @{} }
        @{ Id = 'learn.ap.random.len'; Expr = 'Len(RandomString(10,2,2,2,1,"?,"))'; In = @{} }
        @{ Id = 'random.toolong'; Expr = 'RandomString(3, 2, 2, 0, 0)'; In = @{}; Compare = 'Any' }
        # アプリのプロビジョニングにだけある関数（Cloud Sync で使えるか）
        @{ Id = 'learn.ap.defaultdomain'; Expr = 'IsPresent(DefaultDomain())'; In = @{} }
        @{ Id = 'learn.ap.approlecomplex'; Expr = 'AppRoleAssignmentsComplex([appRoleAssignments])'; In = @{ appRoleAssignments = 'x' } }
        @{ Id = 'learn.ap.ndculture'; Expr = 'NormalizeDiacriticsByCulture("Müller", "de")'; In = @{} }
        @{ Id = 'ndc.table'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{ a = 'ä|Ä|ö|Ö|ü|Ü|ß|é|ø|Æ' } }
        @{ Id = 'ndc.upper'; Expr = 'NormalizeDiacriticsByCulture([a], "DE")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.dech'; Expr = 'NormalizeDiacriticsByCulture([a], "de-CH")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.fr'; Expr = 'NormalizeDiacriticsByCulture([a], "fr")'; In = @{ a = 'Müller Zoë' } }
        @{ Id = 'ndc.emptyculture'; Expr = 'NormalizeDiacriticsByCulture([a], "")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.missing'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{} }
        @{ Id = 'ndc.multi'; Expr = 'NormalizeDiacriticsByCulture([m], "de")'; In = @{ m = @('Jürgen', 'Groß') } }
        @{ Id = 'ndc.oneargs'; Expr = 'NormalizeDiacriticsByCulture([a])'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.block.00C0'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{ a = (& $chars 0xC0 0xFF) } }
        @{ Id = 'ndc.block.0100'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{ a = (& $chars 0x100 0x17F) } }
        # Now（値は毎回変わるので、形だけ確かめる）
        @{ Id = 'now.present'; Expr = 'IsPresent(Now())'; In = @{} }
        @{ Id = 'now.fdt'; Expr = 'Len(FormatDateTime(Now(), , "M/d/yyyy h:mm:ss tt", "yyyy"))'; In = @{} }
        # Word の区切りが空（空白で分けるか）
        @{ Id = 'word.ws.tab'; Expr = 'Word([a], 2, "")'; In = @{ a = "a`tb" } }
        @{ Id = 'word.ws.newline'; Expr = 'Word([a], 2, "")'; In = @{ a = "a`nb" } }
        @{ Id = 'word.ws.double'; Expr = 'Word([a], 2, "")'; In = @{ a = 'a  b' } }
        @{ Id = 'word.ws.lead'; Expr = 'Word([a], 1, "")'; In = @{ a = ' a b' } }
        @{ Id = 'word.ws.ideographic'; Expr = 'Word([a], 2, "")'; In = @{ a = "a`u{3000}b" } }
        @{ Id = 'word.ws.nbsp'; Expr = 'Word([a], 2, "")'; In = @{ a = "a`u{00A0}b" } }
        @{ Id = 'word.ws.comma'; Expr = 'Word([a], 2, "")'; In = @{ a = 'a,b c' } }
        @{ Id = 'word.ws.none'; Expr = 'Word([a], 2, "")'; In = @{ a = 'ab' } }
        @{ Id = 'word.ws.missingdelim'; Expr = 'Word([a], 2, [d])'; In = @{ a = 'a b' } }
        # NormalizeDiacritics の、まだ調べていない文字の範囲（結合文字など）
        @{ Id = 'nd.block.0250'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x250 0x2FF) } }
        @{ Id = 'nd.block.0300'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x300 0x36F) } }
        @{ Id = 'nd.block.1D00'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x1D00 0x1DFF) } }
        @{ Id = 'nd.block.2C60'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x2C60 0x2C7F) } }
        @{ Id = 'nd.block.A720'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0xA720 0xA7FF) } }
        @{ Id = 'nd.block.AB30'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0xAB30 0xAB6F) } }
        @{ Id = 'nd.block.C1'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = (& $chars 0x80 0x9F) } }
        @{ Id = 'nd.decomposed'; Expr = 'NormalizeDiacritics([a])'; In = @{ a = "Zoe`u{0308} Mu`u{0308}ller" } }
        # & で文字列をつなぐ形（Cloud Sync の IIF の例）
        @{ Id = 'amp.top'; Expr = '[a] & [b]'; In = @{ a = 'x'; b = 'y' } }
        @{ Id = 'amp.arg'; Expr = 'Trim("t-" & [a])'; In = @{ a = 'x' } }
        # Connect Sync にだけある関数（Cloud Sync で使えるか）
        @{ Id = 'sync.isnumeric'; Expr = 'IsNumeric("12")'; In = @{} }
        @{ Id = 'sync.padleft'; Expr = 'PadLeft("User", 10, "0")'; In = @{} }
        @{ Id = 'sync.padright'; Expr = 'PadRight("User", 10, "0")'; In = @{} }
        @{ Id = 'sync.bitor'; Expr = 'BitOr(1, 2)'; In = @{} }
        @{ Id = 'sync.isbitset'; Expr = 'IsBitSet(15, 4)'; In = @{} }
        @{ Id = 'sync.itemornull'; Expr = 'ItemOrNull([m], 3)'; In = @{ m = @('a', 'b') } }
        @{ Id = 'sync.dnrev'; Expr = 'DNComponentRev([dn], 1)'; In = @{ dn = 'CN=Joe,OU=Sales,DC=contoso,DC=com' } }
        @{ Id = 'sync.escapedn'; Expr = 'EscapeDNComponent("cn=a,b")'; In = @{} }
        @{ Id = 'sync.stringfromguid'; Expr = 'StringFromGuid([g])'; In = @{ g = 'AAECAwQFBgcICQoLDA0ODw==' } }
        @{ Id = 'sync.replacechars'; Expr = 'ReplaceChars("Räksmörgås", "ä:a,ö:o,å:a")'; In = @{} }
        @{ Id = 'sync.randomnum'; Expr = 'RandomNum(100, 999)'; In = @{} }
        @{ Id = 'sync.certthumbprint'; Expr = 'CertThumbprint([c])'; In = @{ c = 'AAEC' } }
        @{ Id = 'sync.stringfromsid.lower'; Expr = 'StringFromSid([s])'; In = @{ s = 'AQEAAAAAAAUSAAAA' } }
        @{ Id = 'sync.select'; Expr = 'Select($item, [m], Trim($item))'; In = @{ m = @(' a', 'b ') } }
        # 認識されない関数のエラーの位置（入れ子、名前の大文字小文字、引数の数との順番）
        @{ Id = 'unknown.nested'; Expr = 'Trim(Right([a], 1))'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.space'; Expr = 'Trim(  Right([a], 1))'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.lower'; Expr = 'right([a], 1)'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.two'; Expr = 'Join(",", LCase([a]), UCase([b]))'; In = @{ a = 'X'; b = 'y' } }
        @{ Id = 'unknown.noargs'; Expr = 'Right()'; In = @{} }
        @{ Id = 'unknown.outerarity'; Expr = 'Trim(Right([a], 1), 2)'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.afterarity'; Expr = 'Join(",", Mid([a], 1), Right([a], 1))'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.unclosed'; Expr = 'Trim(Right([a], 1)'; In = @{ a = 'abc' } }
        @{ Id = 'unknown.missingattr'; Expr = 'Right([a], 1)'; In = @{} }
        @{ Id = 'unknown.inunsupported'; Expr = 'Now(Right([a], 1))'; In = @{ a = 'abc' } }
        # 4 回目に足したもの（3 回目の記録で決めきれなかった動き）
        # DateDiff の数え方（ww は週の境目か四捨五入か、m と yyyy は暦か平均の長さか、d と h は切り捨てか）
        @{ Id = 'datediff.ww.sunsat'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-15T00:00:00Z'; b = '2021-08-21T00:00:00Z' } }
        @{ Id = 'datediff.ww.satsun'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-21T00:00:00Z'; b = '2021-08-22T00:00:00Z' } }
        @{ Id = 'datediff.ww.12d'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-16T00:00:00Z'; b = '2021-08-28T00:00:00Z' } }
        @{ Id = 'datediff.ww.half'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-01T00:00:00Z'; b = '2021-08-18T12:00:00Z' } }
        @{ Id = 'datediff.ww.neg'; Expr = 'DateDiff("ww", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-31T00:00:00Z'; b = '2021-08-18T00:00:00Z' } }
        @{ Id = 'datediff.m.28'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-02-01T00:00:00Z'; b = '2021-03-01T00:00:00Z' } }
        @{ Id = 'datediff.m.30half'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-01-01T00:00:00Z'; b = '2021-01-31T12:00:00Z' } }
        @{ Id = 'datediff.m.neg'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-03-01T00:00:00Z'; b = '2021-02-01T00:00:00Z' } }
        @{ Id = 'datediff.m.time'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-01-15T10:00:00Z'; b = '2021-02-15T09:00:00Z' } }
        @{ Id = 'datediff.m.31'; Expr = 'DateDiff("m", CDate([a]), CDate([b]))'; In = @{ a = '2021-07-01T00:00:00Z'; b = '2021-08-01T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.365'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2021-01-01T00:00:00Z'; b = '2022-01-01T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.leap'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2020-01-01T00:00:00Z'; b = '2020-12-31T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.366'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2020-01-01T00:00:00Z'; b = '2021-01-01T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.century'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2001-01-01T00:00:00Z'; b = '2101-01-01T00:00:00Z' } }
        @{ Id = 'datediff.yyyy.neg'; Expr = 'DateDiff("yyyy", CDate([a]), CDate([b]))'; In = @{ a = '2022-01-01T00:00:00Z'; b = '2021-01-01T00:00:00Z' } }
        @{ Id = 'datediff.d.almost2'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-19T23:59:00Z' } }
        @{ Id = 'datediff.d.negpartial'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-19T01:00:00Z'; b = '2021-08-18T23:00:00Z' } }
        @{ Id = 'datediff.d.neg1half'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-19T12:00:00Z'; b = '2021-08-18T00:00:00Z' } }
        @{ Id = 'datediff.h.almost2'; Expr = 'DateDiff("h", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-18T01:59:00Z' } }
        @{ Id = 'datediff.s.fraction'; Expr = 'DateDiff("s", [a], [b])'; In = @{ a = '2021-08-18T00:00:00.9Z'; b = '2021-08-18T00:00:02.1Z' } }
        @{ Id = 'datediff.y'; Expr = 'DateDiff("y", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.w'; Expr = 'DateDiff("w", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.upper'; Expr = 'DateDiff("D", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.missing2'; Expr = 'DateDiff("d", CDate([a]), CDate([b]))'; In = @{ a = '2021-08-18T00:00:00Z' } }
        @{ Id = 'datediff.emptystr'; Expr = 'DateDiff("d", [a], [b])'; In = @{ a = ''; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.baddate'; Expr = 'DateDiff("d", [a], [b])'; In = @{ a = 'abc'; b = '2021-08-31T00:00:00Z' } }
        @{ Id = 'datediff.fromnum'; Expr = 'DateDiff("h", DateFromNum([p]), CDate([b]))'; In = @{ p = '134098596000000000'; b = '2025-12-11T17:00:00Z' } }
        @{ Id = 'datediff.multi'; Expr = 'DateDiff("d", [m], [b])'; In = @{ m = @('2021-08-18', '2021-08-20'); b = '2021-08-31' } }
        # DateAdd の残り
        @{ Id = 'dateadd.emptystr'; Expr = 'DateAdd("d", 1, [a])'; In = @{ a = '' } }
        @{ Id = 'dateadd.plus'; Expr = 'DateAdd("d", "+3", CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.spacenum'; Expr = 'DateAdd("d", " 3", CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.M'; Expr = 'DateAdd("M", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.yy'; Expr = 'DateAdd("yy", 1, CDate([a]))'; In = @{ a = '2025-12-18T09:00:00Z' } }
        @{ Id = 'dateadd.multi'; Expr = 'DateAdd("d", 1, [m])'; In = @{ m = @('2025-01-01', '2025-02-01') } }
        @{ Id = 'dateadd.overflow'; Expr = 'DateAdd("yyyy", 10000, CDate([a]))'; In = @{ a = '2025-01-01T00:00:00Z' } }
        @{ Id = 'dateadd.bignum'; Expr = 'DateAdd("s", "3000000000", CDate([a]))'; In = @{ a = '2025-01-01T00:00:00Z' } }
        @{ Id = 'dateadd.numfromdate'; Expr = 'NumFromDate(DateAdd("s", 1, [a]))'; In = @{ a = '2025-01-01T00:00:00.5Z' } }
        # CDate の残り（複数値、.NET が読める形、結果が文字列か）
        @{ Id = 'cdate.numfromdate'; Expr = 'NumFromDate(CDate([a]))'; In = @{ a = '2025-01-01T00:00:00.5Z' } }
        @{ Id = 'cdate.multi3'; Expr = 'CDate([m])'; In = @{ m = @('2025-01-01', '2025-03-01', '2025-02-01') } }
        @{ Id = 'cdate.multi.bad'; Expr = 'CDate([m])'; In = @{ m = @('abc', '2025-01-01') } }
        @{ Id = 'cdate.multi.badlast'; Expr = 'CDate([m])'; In = @{ m = @('2025-01-01', 'abc') } }
        @{ Id = 'cdate.multi.empty'; Expr = 'CDate([m])'; In = @{ m = @('2025-01-01', '') } }
        @{ Id = 'cdate.words'; Expr = 'CDate([a])'; In = @{ a = 'December 18, 2025' } }
        @{ Id = 'cdate.slash'; Expr = 'CDate([a])'; In = @{ a = '2025/12/18' } }
        @{ Id = 'cdate.dmon'; Expr = 'CDate([a])'; In = @{ a = '18 Dec 2025' } }
        @{ Id = 'cdate.rfc'; Expr = 'CDate([a])'; In = @{ a = 'Thu, 18 Dec 2025 09:00:00 GMT' } }
        @{ Id = 'cdate.space'; Expr = 'CDate([a])'; In = @{ a = ' 2025-12-18 ' } }
        @{ Id = 'cdate.noon'; Expr = 'CDate([a])'; In = @{ a = '2025-12-18T12:00:00Z' } }
        @{ Id = 'cdate.dot'; Expr = 'CDate([a])'; In = @{ a = '2025.12.18' } }
        @{ Id = 'cdate.num'; Expr = 'CDate([a])'; In = @{ a = '45000' } }
        @{ Id = 'cdate.bool'; Expr = 'CDate(IsPresent([a]))'; In = @{ a = 'x' } }
        @{ Id = 'cdate.blank'; Expr = 'CDate([a])'; In = @{ a = ' ' } }
        # NumFromDate の残り
        @{ Id = 'numfromdate.emptystr'; Expr = 'NumFromDate([a])'; In = @{ a = '' } }
        @{ Id = 'numfromdate.precision'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-01-01T00:00:00.1234567Z' } }
        @{ Id = 'numfromdate.words'; Expr = 'NumFromDate([a])'; In = @{ a = 'December 18, 2025' } }
        @{ Id = 'numfromdate.dateonly'; Expr = 'NumFromDate([a])'; In = @{ a = '2025-12-18' } }
        # Len と PCase の残り
        @{ Id = 'len.multi.empty'; Expr = 'Len([m])'; In = @{ m = @('', 'ab') } }
        @{ Id = 'pcase.blank'; Expr = 'PCase([a])'; In = @{ a = ' ' } }
        @{ Id = 'pcase.seps.emptysource'; Expr = 'PCase([a], " ")'; In = @{ a = '' } }
        @{ Id = 'pcase.seps.lead'; Expr = 'PCase([a], "-")'; In = @{ a = '-ab cd' } }
        @{ Id = 'pcase.seps.apos'; Expr = 'PCase([a], "''")'; In = @{ a = "o'neil" } }
        @{ Id = 'pcase.apos2'; Expr = 'PCase([a])'; In = @{ a = "rock'n'roll" } }
        @{ Id = 'pcase.dz'; Expr = 'PCase([a])'; In = @{ a = "`u{01C6}emal" } }
        @{ Id = 'pcase.seps.dz'; Expr = 'PCase([a], " ")'; In = @{ a = "`u{01C6}emal" } }
        @{ Id = 'pcase.seps.turkish'; Expr = 'PCase([a], " ")'; In = @{ a = 'İZMİR ılık' } }
        @{ Id = 'pcase.num'; Expr = 'PCase(BitAnd(255, 255))'; In = @{} }
        @{ Id = 'pcase.nbsp'; Expr = 'PCase([a])'; In = @{ a = "john`u{00A0}doe" } }
        # ToLower と ToUpper の、トルコ語の I（カルチャーの指定なし）
        @{ Id = 'lower.dotI'; Expr = 'ToLower([a])'; In = @{ a = 'İ' } }
        @{ Id = 'upper.dotless'; Expr = 'ToUpper([a])'; In = @{ a = 'ı' } }
        # Replace の replacementAttributeName の残り
        @{ Id = 'replace.attrname.badgroup.prefix'; Expr = 'Replace([a], , "(?<num>\d+)", "zzz", , "b", )'; In = @{ b = 'x999y' } }
        @{ Id = 'replace.attrname.tab'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = "`t"; b = '999' } }
        @{ Id = 'replace.attrname.space.nob'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = ' ' } }
        @{ Id = 'replace.attrname.empty.nob'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = '' } }
        @{ Id = 'replace.attrname.sourcemulti.blank'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = @('', 'x'); b = '999' } }
        @{ Id = 'replace.attrname.sourcemulti.allblank'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ a = @('', ' '); b = '999' } }
        @{ Id = 'replace.attrname.emptyb'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", )'; In = @{ b = '' } }
        @{ Id = 'replace.attrname.unmatchedgroup'; Expr = 'Replace([a], , "(?<num>\d+)?x", "num", , "b", )'; In = @{ b = 'x' } }
        @{ Id = 'replace.attrname.twogroups'; Expr = 'Replace([a], , "(?<p>[a-z]+)(?<num>\d+)", "num", , "b", )'; In = @{ b = 'ab12' } }
        @{ Id = 'replace.attrname.oldvalue'; Expr = 'Replace([a], "old", "(?<num>\d+)", "num", , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.noregex'; Expr = 'Replace([a], , , "num", , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.template'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , "b", "T")'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.refmissing'; Expr = 'Replace([a], , "(?<num>\d+)", "num", , [b], )'; In = @{} }
        @{ Id = 'replace.attrname.badregex'; Expr = 'Replace([a], , "(", "num", , "b", )'; In = @{ b = '999' } }
        @{ Id = 'replace.attrname.badregex.present'; Expr = 'Replace([a], , "(", "num", , "b", )'; In = @{ a = 'x'; b = '999' } }
        # IIF の条件などに IgnoreFlowIfNullOrEmpty を入れたとき
        @{ Id = 'iif.ignore.value'; Expr = 'IIF(IgnoreFlowIfNullOrEmpty([c]),[c],"Other")'; In = @{ c = 'JP' } }
        @{ Id = 'iif.ignore.true'; Expr = 'IIF(IgnoreFlowIfNullOrEmpty([c]),"Y","N")'; In = @{ c = 'True' } }
        @{ Id = 'iif.ignore.empty'; Expr = 'IIF(IgnoreFlowIfNullOrEmpty([c]),"Y","N")'; In = @{ c = '' } }
        @{ Id = 'iif.ignore.nested'; Expr = 'IIF(IsPresent(IgnoreFlowIfNullOrEmpty([c])),"Y","N")'; In = @{} }
        @{ Id = 'iif.ignore.cmp'; Expr = 'IIF(IgnoreFlowIfNullOrEmpty([c]) = "x","Y","N")'; In = @{} }
        @{ Id = 'iif.ignore.branch'; Expr = 'IIF(IsPresent([d]),IgnoreFlowIfNullOrEmpty([c]),"N")'; In = @{ d = 'x' } }
        @{ Id = 'coalesce.ignore'; Expr = 'Coalesce(IgnoreFlowIfNullOrEmpty([c]), "d")'; In = @{} }
        @{ Id = 'switch.ignore'; Expr = 'Switch(IgnoreFlowIfNullOrEmpty([c]), "d", "x", "y")'; In = @{} }
        @{ Id = 'trim.ignore'; Expr = 'Trim(IgnoreFlowIfNullOrEmpty([c]))'; In = @{} }
        # Word の区切りが空の残り
        @{ Id = 'word.ws.trail'; Expr = 'Word([a], 3, "")'; In = @{ a = 'a b ' } }
        @{ Id = 'word.ws.multi'; Expr = 'Word([m], 2, "")'; In = @{ m = @('a b', 'c d') } }
        @{ Id = 'word.ws.blank'; Expr = 'Word([a], 1, "")'; In = @{ a = ' ' } }
        @{ Id = 'word.ws.zero'; Expr = 'Word([a], 0, "")'; In = @{ a = 'a b' } }
        # NormalizeDiacriticsByCulture のカルチャーの残り
        @{ Id = 'ndc.dede'; Expr = 'NormalizeDiacriticsByCulture([a], "de-DE")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.space'; Expr = 'NormalizeDiacriticsByCulture([a], " de")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.missingculture'; Expr = 'NormalizeDiacriticsByCulture([a], [c])'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.da'; Expr = 'NormalizeDiacriticsByCulture([a], "da")'; In = @{ a = 'Øre Ål Æble' } }
        @{ Id = 'ndc.xx'; Expr = 'NormalizeDiacriticsByCulture([a], "xx")'; In = @{ a = 'Müller' } }
        @{ Id = 'ndc.emptysource'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{ a = '' } }
        @{ Id = 'ndc.block.1E00'; Expr = 'NormalizeDiacriticsByCulture([a], "de")'; In = @{ a = (& $chars 0x1E00 0x1EFF) } }

        # 5 回目に足したもの（Cloud Sync の Learn の例で動かないものの、代わりの書き方）
        @{ Id = 'learn.cs.fix.bitand'; Expr = 'BitAnd("15", "247")'; In = @{} }
        @{ Id = 'learn.cs.fix.cbool'; Expr = 'IIF([attrib1] = [attrib2], "True", "False")'; In = @{ attrib1 = 'x'; attrib2 = 'x' } }
        @{ Id = 'learn.cs.fix.cbool.ne'; Expr = 'IIF([attrib1] = [attrib2], "True", "False")'; In = @{ attrib1 = 'x'; attrib2 = 'y' } }
        @{ Id = 'learn.cs.fix.dncomponent'; Expr = 'DNComponent([dn], 1)'; In = @{ dn = 'cn=Joe,ou=Sales,dc=contoso,dc=com' } }
        @{ Id = 'learn.cs.fix.iif'; Expr = 'IIF([employeeType]="Intern", Join("", "t-", [alias]), [alias])'; In = @{ employeeType = 'Intern'; alias = 'jdoe' } }
        @{ Id = 'learn.cs.fix.iif.false'; Expr = 'IIF([employeeType]="Intern", Join("", "t-", [alias]), [alias])'; In = @{ employeeType = 'Employee'; alias = 'jdoe' } }
        @{ Id = 'learn.cs.fix.iif.append'; Expr = 'IIF([employeeType]="Intern", Append("t-", [alias]), [alias])'; In = @{ employeeType = 'Intern'; alias = 'jdoe' } }
        @{ Id = 'learn.cs.fix.fdt'; Expr = 'FormatDateTime([extensionAttribute1], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")'; In = @{ extensionAttribute1 = '20150123105347.1Z' } }
        @{ Id = 'learn.cs.fix.split'; Expr = 'Trim(Split([extensionAttribute5], ","))'; In = @{ extensionAttribute5 = 'PermissionSetOne, PermissionSetTwo' } }
        @{ Id = 'learn.cs.fix.instr.str'; Expr = 'InStr("repEated", "e", 3, "vbTextCompare")'; In = @{} }

        # 6 回目に足したもの（Connect Sync の同期規則から変換した式。IIF の空の引数は、送るときの目印にしてある）
        @{ Id = 'connect.user.department.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", IIF(IsPresent([extensionAttribute1]), ToUpper(Trim([extensionAttribute1])),  [__CSS_NO_VALUE__]),  [__CSS_NO_VALUE__]), IIF(IIF(IIF(IIF(IsPresent([department]), IIF(Left([department], 3)="Sal", "True", "False"), "False")="True", IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), "True")="True", "True", "False"), "False")="True", "True", IIF(IIF(IsPresent([extensionAttribute2]), IIF(InStr([extensionAttribute2], "mgr")="0", "False", "True"), "False")="True", "True", "False"))="True", "Sales Team", Trim([department])))'; In = @{} }
        @{ Id = 'connect.user.department.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", IIF(IsPresent([extensionAttribute1]), ToUpper(Trim([extensionAttribute1])),  [__CSS_NO_VALUE__]),  [__CSS_NO_VALUE__]), IIF(IIF(IIF(IIF(IsPresent([department]), IIF(Left([department], 3)="Sal", "True", "False"), "False")="True", IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), "True")="True", "True", "False"), "False")="True", "True", IIF(IIF(IsPresent([extensionAttribute2]), IIF(InStr([extensionAttribute2], "mgr")="0", "False", "True"), "False")="True", "True", "False"))="True", "Sales Team", Trim([department])))'; In = @{ company = 'zz other'; department = 'zz other'; extensionAttribute1 = 'zz other'; extensionAttribute2 = 'zz other'; userAccountControl = 'zz other' } }
        @{ Id = 'connect.user.department.3'; Expr = 'Coalesce(IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", IIF(IsPresent([extensionAttribute1]), ToUpper(Trim([extensionAttribute1])),  [__CSS_NO_VALUE__]),  [__CSS_NO_VALUE__]), IIF(IIF(IIF(IIF(IsPresent([department]), IIF(Left([department], 3)="Sal", "True", "False"), "False")="True", IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), "True")="True", "True", "False"), "False")="True", "True", IIF(IIF(IsPresent([extensionAttribute2]), IIF(InStr([extensionAttribute2], "mgr")="0", "False", "True"), "False")="True", "True", "False"))="True", "Sales Team", Trim([department])))'; In = @{ company = 'Contoso'; department = 'Contoso'; extensionAttribute1 = 'Contoso'; extensionAttribute2 = 'Contoso'; userAccountControl = 'Contoso' } }
        @{ Id = 'connect.user.department.4'; Expr = 'Coalesce(IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", IIF(IsPresent([extensionAttribute1]), ToUpper(Trim([extensionAttribute1])),  [__CSS_NO_VALUE__]),  [__CSS_NO_VALUE__]), IIF(IIF(IIF(IIF(IsPresent([department]), IIF(Left([department], 3)="Sal", "True", "False"), "False")="True", IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "True", "False"), "True")="True", "True", "False"), "False")="True", "True", IIF(IIF(IsPresent([extensionAttribute2]), IIF(InStr([extensionAttribute2], "mgr")="0", "False", "True"), "False")="True", "True", "False"))="True", "Sales Team", Trim([department])))'; In = @{ company = 'Sal'; department = 'Sal'; extensionAttribute1 = 'Sal'; extensionAttribute2 = 'Sal'; userAccountControl = 'Sal' } }
        @{ Id = 'connect.user.extensionattribute15.1'; Expr = 'IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", "Pilot", Trim([extensionAttribute15]))'; In = @{} }
        @{ Id = 'connect.user.extensionattribute15.2'; Expr = 'IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", "Pilot", Trim([extensionAttribute15]))'; In = @{ company = 'zz other'; extensionAttribute15 = 'zz other' } }
        @{ Id = 'connect.user.extensionattribute15.3'; Expr = 'IIF(IIF(IsPresent([company]), IIF([company]="Contoso", "True", "False"), "False")="True", "Pilot", Trim([extensionAttribute15]))'; In = @{ company = 'Contoso'; extensionAttribute15 = 'Contoso' } }
        @{ Id = 'connect.user.title.1'; Expr = 'Coalesce(IIF(IIF(IIF(IsPresent([employeeType]), IIF([employeeType]="Intern", "True", "False"), "False")="True", IIF(IsPresent([title]), "True", "False"), "False")="True", Join("", "Intern ", [title]), IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="A", "True", "False"), "False")="True", "Alpha", IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="B", "True", "False"), "False")="True", "Beta", [title]))), Trim([title]))'; In = @{} }
        @{ Id = 'connect.user.title.2'; Expr = 'Coalesce(IIF(IIF(IIF(IsPresent([employeeType]), IIF([employeeType]="Intern", "True", "False"), "False")="True", IIF(IsPresent([title]), "True", "False"), "False")="True", Join("", "Intern ", [title]), IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="A", "True", "False"), "False")="True", "Alpha", IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="B", "True", "False"), "False")="True", "Beta", [title]))), Trim([title]))'; In = @{ employeeType = 'zz other'; extensionAttribute4 = 'zz other'; title = 'zz other' } }
        @{ Id = 'connect.user.title.3'; Expr = 'Coalesce(IIF(IIF(IIF(IsPresent([employeeType]), IIF([employeeType]="Intern", "True", "False"), "False")="True", IIF(IsPresent([title]), "True", "False"), "False")="True", Join("", "Intern ", [title]), IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="A", "True", "False"), "False")="True", "Alpha", IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="B", "True", "False"), "False")="True", "Beta", [title]))), Trim([title]))'; In = @{ employeeType = '  '; extensionAttribute4 = '  '; title = '  ' } }
        @{ Id = 'connect.user.title.4'; Expr = 'Coalesce(IIF(IIF(IIF(IsPresent([employeeType]), IIF([employeeType]="Intern", "True", "False"), "False")="True", IIF(IsPresent([title]), "True", "False"), "False")="True", Join("", "Intern ", [title]), IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="A", "True", "False"), "False")="True", "Alpha", IIF(IIF(IsPresent([extensionAttribute4]), IIF([extensionAttribute4]="B", "True", "False"), "False")="True", "Beta", [title]))), Trim([title]))'; In = @{ employeeType = 'Intern'; extensionAttribute4 = 'Intern'; title = 'Intern' } }
        @{ Id = 'connect.user.extensionattribute9.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "False", "True"), "False")="True", "Disabled", "Enabled"), Trim([extensionAttribute9]))'; In = @{} }
        @{ Id = 'connect.user.extensionattribute9.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([userAccountControl]), IIF(BitAnd([userAccountControl], 2)="0", "False", "True"), "False")="True", "Disabled", "Enabled"), Trim([extensionAttribute9]))'; In = @{ extensionAttribute9 = '0'; userAccountControl = '514' } }
        @{ Id = 'connect.user.extensionattribute10.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute11]), IIF([extensionAttribute11]="True", "True", "False"), "False")="True", "Yes", IIF(IIF(IIF(IsPresent([extensionAttribute12]), IIF([extensionAttribute12]<>"x", "True", "False"), "False")="True", "True", IIF(IsNullOrEmpty([extensionAttribute13]), "True", "False"))="True", "Maybe", "No")), Trim([extensionAttribute10]))'; In = @{} }
        @{ Id = 'connect.user.extensionattribute10.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute11]), IIF([extensionAttribute11]="True", "True", "False"), "False")="True", "Yes", IIF(IIF(IIF(IsPresent([extensionAttribute12]), IIF([extensionAttribute12]<>"x", "True", "False"), "False")="True", "True", IIF(IsNullOrEmpty([extensionAttribute13]), "True", "False"))="True", "Maybe", "No")), Trim([extensionAttribute10]))'; In = @{ extensionAttribute10 = 'x'; extensionAttribute11 = 'x'; extensionAttribute12 = 'x'; extensionAttribute13 = 'x' } }
        @{ Id = 'connect.user.extensionattribute10.3'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute11]), IIF([extensionAttribute11]="True", "True", "False"), "False")="True", "Yes", IIF(IIF(IIF(IsPresent([extensionAttribute12]), IIF([extensionAttribute12]<>"x", "True", "False"), "False")="True", "True", IIF(IsNullOrEmpty([extensionAttribute13]), "True", "False"))="True", "Maybe", "No")), Trim([extensionAttribute10]))'; In = @{ extensionAttribute10 = 'Maybe'; extensionAttribute11 = 'True'; extensionAttribute12 = 'Yes'; extensionAttribute13 = 'x' } }
        @{ Id = 'connect.user.alias.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute5]), IIF([extensionAttribute5]>"10", "True", "False"), "False")="True", ToLower(Left([sAMAccountName], 8)),  [__CSS_NO_VALUE__]), [mailNickname])'; In = @{} }
        @{ Id = 'connect.user.alias.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute5]), IIF([extensionAttribute5]>"10", "True", "False"), "False")="True", ToLower(Left([sAMAccountName], 8)),  [__CSS_NO_VALUE__]), [mailNickname])'; In = @{ extensionAttribute5 = '10'; mailNickname = '10'; sAMAccountName = '10' } }
        @{ Id = 'connect.user.alias.3'; Expr = 'Coalesce(IIF(IIF(IsPresent([extensionAttribute5]), IIF([extensionAttribute5]>"10", "True", "False"), "False")="True", ToLower(Left([sAMAccountName], 8)),  [__CSS_NO_VALUE__]), [mailNickname])'; In = @{ extensionAttribute5 = '9'; mailNickname = ' 10 '; sAMAccountName = '10' } }
        @{ Id = 'connect.user.displayname.1'; Expr = 'Coalesce(Join("", [givenName], " ", [sn]), IIF(IsPresent([displayName]), [displayName], [cn]))'; In = @{} }
        @{ Id = 'connect.user.displayname.2'; Expr = 'Coalesce(Join("", [givenName], " ", [sn]), IIF(IsPresent([displayName]), [displayName], [cn]))'; In = @{ cn = 'zz other'; displayName = 'zz other'; givenName = 'zz other'; sn = 'zz other' } }
        @{ Id = 'connect.user.displayname.3'; Expr = 'Coalesce(Join("", [givenName], " ", [sn]), IIF(IsPresent([displayName]), [displayName], [cn]))'; In = @{ cn = '  '; displayName = '  '; givenName = '  '; sn = '  ' } }
        @{ Id = 'connect.user.displayname.4'; Expr = 'Coalesce(Join("", [givenName], " ", [sn]), IIF(IsPresent([displayName]), [displayName], [cn]))'; In = @{ cn = ' '; displayName = ' '; givenName = ' '; sn = ' ' } }
        @{ Id = 'connect.group.description.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([displayName]), IIF(Left([displayName], 3)="CSS", "True", "False"), "False")="True", IIF(IsNullOrEmpty([description]), "(none)", Join("", Trim([description]), " [CSS]")),  [__CSS_NO_VALUE__]), Left(Trim([description]), 448))'; In = @{} }
        @{ Id = 'connect.group.description.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([displayName]), IIF(Left([displayName], 3)="CSS", "True", "False"), "False")="True", IIF(IsNullOrEmpty([description]), "(none)", Join("", Trim([description]), " [CSS]")),  [__CSS_NO_VALUE__]), Left(Trim([description]), 448))'; In = @{ CSS = 'zz other'; description = 'zz other'; displayName = 'zz other' } }
        @{ Id = 'connect.group.description.3'; Expr = 'Coalesce(IIF(IIF(IsPresent([displayName]), IIF(Left([displayName], 3)="CSS", "True", "False"), "False")="True", IIF(IsNullOrEmpty([description]), "(none)", Join("", Trim([description]), " [CSS]")),  [__CSS_NO_VALUE__]), Left(Trim([description]), 448))'; In = @{ CSS = 'CSS'; description = 'CSS'; displayName = 'CSS' } }
        @{ Id = 'connect.group.description.4'; Expr = 'Coalesce(IIF(IIF(IsPresent([displayName]), IIF(Left([displayName], 3)="CSS", "True", "False"), "False")="True", IIF(IsNullOrEmpty([description]), "(none)", Join("", Trim([description]), " [CSS]")),  [__CSS_NO_VALUE__]), Left(Trim([description]), 448))'; In = @{ CSS = '(none)'; description = '(none)'; displayName = '(none)' } }
        @{ Id = 'connect.group.info.1'; Expr = 'Coalesce(IIF(IIF(IsPresent([cn]), IIF(InStr([cn], "Nested")>0, "True", "False"), "False")="True", "nested", Mid([cn], 1, 3)), Left(Trim([info]), 448))'; In = @{} }
        @{ Id = 'connect.group.info.2'; Expr = 'Coalesce(IIF(IIF(IsPresent([cn]), IIF(InStr([cn], "Nested")>0, "True", "False"), "False")="True", "nested", Mid([cn], 1, 3)), Left(Trim([info]), 448))'; In = @{ cn = 'zz other'; info = 'zz other' } }
        @{ Id = 'connect.group.info.3'; Expr = 'Coalesce(IIF(IIF(IsPresent([cn]), IIF(InStr([cn], "Nested")>0, "True", "False"), "False")="True", "nested", Mid([cn], 1, 3)), Left(Trim([info]), 448))'; In = @{ cn = '  '; info = '  ' } }
        @{ Id = 'connect.group.info.4'; Expr = 'Coalesce(IIF(IIF(IsPresent([cn]), IIF(InStr([cn], "Nested")>0, "True", "False"), "False")="True", "nested", Mid([cn], 1, 3)), Left(Trim([info]), 448))'; In = @{ cn = 'Nested'; info = 'Nested' } }
        # 6 回目に足したもの（parseExpression が返す式の文字列の形。省略した引数を空の引数にし、比べる数を文字列にする）
        @{ Id = 'norm.instr.empty2'; Expr = 'Instr([a], "e", , )'; In = @{ a = 'repEated' } }
        @{ Id = 'norm.instr.empty1'; Expr = 'InStr([a], "e", )'; In = @{ a = 'repEated' } }
        @{ Id = 'norm.instr.start.empty'; Expr = 'Instr([a], "e", 3, )'; In = @{ a = 'repEated' } }
        @{ Id = 'norm.instr.empty.missing'; Expr = 'Instr([a], "e", , )'; In = @{} }
        @{ Id = 'norm.instr.empty.multi'; Expr = 'Instr([m], "b", , )'; In = @{ m = @('ab', 'b') } }
        @{ Id = 'norm.instr.empty.notfound'; Expr = 'Instr([a], "z", , )'; In = @{ a = 'repEated' } }
        @{ Id = 'norm.instr.cmp'; Expr = 'IIF(Instr([a], "Nested", , )>"0", "y", "n")'; In = @{ a = 'CSS Test Nested' } }
        @{ Id = 'norm.instr.cmp.no'; Expr = 'IIF(Instr([a], "Nested", , )>"0", "y", "n")'; In = @{ a = 'CSS Test Sales' } }
        @{ Id = 'norm.pcase.empty'; Expr = 'PCase([a], )'; In = @{ a = 'hello WORLD-foo bar' } }
        @{ Id = 'norm.pcase.empty.missing'; Expr = 'PCase([a], )'; In = @{} }
        @{ Id = 'norm.cfb64.empty'; Expr = 'ConvertFromBase64([a], )'; In = @{ a = 'SGVsbG8=' } }
        @{ Id = 'norm.cfb64.empty.utf16'; Expr = 'ConvertFromBase64([a], )'; In = @{ a = 'SABlAGwAbABvAA==' } }
        @{ Id = 'norm.cmp.numstr'; Expr = 'IIF([a]>"5", "y", "n")'; In = @{ a = '10' } }
        @{ Id = 'norm.cmp.numstr.lt'; Expr = 'IIF([a]<"5", "y", "n")'; In = @{ a = '10' } }
        @{ Id = 'norm.len.cmp'; Expr = 'IIF(Len([a])>"3", "y", "n")'; In = @{ a = 'abcd' } }
        @{ Id = 'norm.cstr.str'; Expr = 'CStr("12")'; In = @{} }
        # 7 回目に足したもの（選ばれない引数の評価。Connect の規則を変換した式で、Coalesce の 2 番目の引数の失敗が式全体の失敗になった。2026-12-20 Zava）
        @{ Id = 'eager.coalesce.second.err'; Expr = 'Coalesce([a], DateFromNum([b]))'; In = @{ a = 'v'; b = 'zz' } }
        @{ Id = 'eager.coalesce.second.same'; Expr = 'Coalesce([a], DateFromNum([a]))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.coalesce.second.missing'; Expr = 'Coalesce([a], DateFromNum([b]))'; In = @{ a = 'v' } }
        @{ Id = 'eager.coalesce.second.ok'; Expr = 'Coalesce([a], DateFromNum([b]))'; In = @{ a = 'v'; b = '0' } }
        @{ Id = 'eager.coalesce.first.err'; Expr = 'Coalesce(DateFromNum([b]), [a])'; In = @{ a = 'v'; b = 'zz' } }
        @{ Id = 'eager.coalesce.error.fn'; Expr = 'Coalesce([a], Error("boom"))'; In = @{ a = 'v' } }
        @{ Id = 'eager.coalesce.cdate'; Expr = 'Coalesce([a], CDate([a]))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.iif.else.err'; Expr = 'IIF(IsPresent([a]), [a], DateFromNum([a]))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.iif.then.err'; Expr = 'IIF(IsPresent([b]), DateFromNum([a]), [a])'; In = @{ a = 'zz' } }
        @{ Id = 'eager.iif.cmp.then.err'; Expr = 'IIF([a]="x", DateFromNum([a]), "n")'; In = @{ a = 'zz' } }
        @{ Id = 'eager.iif.else.error.fn'; Expr = 'IIF(IsPresent([a]), [a], Error("boom"))'; In = @{ a = 'v' } }
        @{ Id = 'eager.iif.else.fdt'; Expr = 'IIF(IsPresent([a]), [a], FormatDateTime([a], , "yyyyMMdd", "yyyy"))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.switch.default.err'; Expr = 'Switch([a], DateFromNum([a]), "zz", "v")'; In = @{ a = 'zz' } }
        @{ Id = 'eager.switch.value.err'; Expr = 'Switch([a], "d", "k", DateFromNum([a]))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.join.err'; Expr = 'Join(",", [a], DateFromNum([b]))'; In = @{ a = 'v'; b = 'zz' } }
        # 8 回目に足したもの（Switch のキーの失敗と、一致したキーより後ろの失敗。レビューで、記録が既定の値と一致しない値だけだと指摘された）
        @{ Id = 'eager.switch.key.err'; Expr = 'Switch([a], "d", DateFromNum([a]), "v", "zz", "w")'; In = @{ a = 'zz' } }
        @{ Id = 'eager.switch.key.after'; Expr = 'Switch([a], "d", "zz", "v", DateFromNum([a]), "w")'; In = @{ a = 'zz' } }
        @{ Id = 'eager.switch.value.after'; Expr = 'Switch([a], "d", "zz", "v", "k", DateFromNum([a]))'; In = @{ a = 'zz' } }
        @{ Id = 'eager.lastpwd.coalesce'; Expr = 'Coalesce([p], IIF(IsPresent([p]), FormatDateTime(DateFromNum([p]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), "__CSS_NO_VALUE__"))'; In = @{ p = 'zz other' } }
        @{ Id = 'eager.lastpwd.coalesce.num'; Expr = 'Coalesce([p], IIF(IsPresent([p]), FormatDateTime(DateFromNum([p]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), "__CSS_NO_VALUE__"))'; In = @{ p = '133800000000000000' } }
    )
}
