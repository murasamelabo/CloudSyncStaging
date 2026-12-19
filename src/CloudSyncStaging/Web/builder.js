/* CloudSyncStaging: 式ビルダー（関数を選び、引数の欄を埋めると式ができる） */
'use strict';
const CssBuilder = (() => {
  // 引数の種類: v 値（属性、文字列、式）、n 数値、c 条件、e 選択肢
  // 関数の一覧は Microsoft Learn の「Cloud Sync の属性マッピングの式」と、Cloud Sync の既定のスキーマで使われているもの
  const P = (n, l, k = 'v', more = {}) => ({ n, l, k, ...more });
  // 表示する文字（グループ g、説明 d、引数の名前 l、繰り返しの rep.label）は日本語と英語の両方を書く。関数名と式はそのまま
  // グループ（g）は表示にだけ使う（同じ言語の値どうしで比べるので、言語が変わっても分け方は同じ）
  const G_STR = L('文字列', 'String'), G_COND = L('条件', 'Condition'), G_MULTI = L('複数値', 'Multivalued'), G_CONV = L('変換・日付', 'Conversion and date');
  const CATALOG = [
    { g: G_STR, f: 'Trim', d: L('前後の空白を除く。複数値の属性なら、値ごとに除く', 'Removes leading and trailing spaces. For a multivalued attribute, trims each value'), p: [P('source', L('値', 'Value'))], ex: 'Trim([department])' },
    { g: G_STR, f: 'Join', d: L('値を区切り文字でつなぐ。値のないものは飛ばす。複数値の属性は、その値をすべてつなぐ', 'Joins values with a separator, skipping values that are missing. For a multivalued attribute, joins all of its values'), p: [P('separator', L('区切り文字', 'Separator'), 'v', { mode: 'str', val: ' ' }), P('source', L('値', 'Value'))], rep: { from: 1, size: 1, min: 1, init: 2, label: L('値を足す', 'Add a value') }, ex: 'Join(" ", [givenName], [sn])' },
    { g: G_STR, f: 'Append', d: L('値の後ろに文字列を足す', 'Adds a string to the end of the value'), p: [P('source', L('値', 'Value')), P('suffix', L('足す文字列', 'String to add'), 'v', { mode: 'str' })], ex: 'Append([sAMAccountName], "-ext")' },
    { g: G_STR, f: 'Left', d: L('左から指定した文字数を取り出す', 'Returns the specified number of characters from the left'), p: [P('string', L('値', 'Value')), P('NumChars', L('文字数', 'Number of characters'), 'n')], ex: 'Left([givenName], 1)' },
    { g: G_STR, f: 'Mid', d: L('指定した位置から指定した文字数を取り出す。位置は 1 から数える', 'Returns the specified number of characters from the specified position. Positions start at 1'), p: [P('source', L('値', 'Value')), P('start', L('開始位置', 'Start position'), 'n', { val: '1' }), P('length', L('文字数', 'Number of characters'), 'n')], ex: 'Mid([employeeID], 2, 4)' },
    { g: G_STR, f: 'Replace', d: L('文字列を置き換える。oldValue と replacementValue で単純な置き換え、regexPattern と replacementValue で正規表現の置き換え。使わない引数は省略する（位置は空けたまま残す）', 'Replaces text. Use oldValue and replacementValue for a simple replacement, or regexPattern and replacementValue for a regular expression replacement. Omit the arguments you do not use (their positions stay empty)'), p: [P('source', L('値', 'Value')), P('oldValue', L('置き換える文字列', 'String to replace'), 'v', { opt: true }), P('regexPattern', L('正規表現', 'Regular expression'), 'v', { opt: true }), P('regexGroupName', L('正規表現のグループ名', 'Regular expression group name'), 'v', { opt: true }), P('replacementValue', L('置き換え後の文字列', 'Replacement string'), 'v', { opt: true }), P('replacementAttributeName', L('置き換えに使う属性名', 'Attribute to replace with'), 'v', { opt: true }), P('template', L('テンプレート', 'Template'), 'v', { opt: true })], keepAll: true, ex: 'Replace([mail], "@contoso.com", , , "@fabrikam.com", , )' },
    { g: G_STR, f: 'ToLower', d: L('小文字にする。カルチャー（例: ja-JP）を省略するとインバリアント', 'Converts to lowercase. If you omit the culture (for example, en-US), the invariant culture is used'), p: [P('source', L('値', 'Value')), P('culture', L('カルチャー', 'Culture'), 'v', { opt: true })], ex: 'ToLower([mail])' },
    { g: G_STR, f: 'ToUpper', d: L('大文字にする。カルチャー（例: ja-JP）を省略するとインバリアント', 'Converts to uppercase. If you omit the culture (for example, en-US), the invariant culture is used'), p: [P('source', L('値', 'Value')), P('culture', L('カルチャー', 'Culture'), 'v', { opt: true })], ex: 'ToUpper([c])' },
    { g: G_STR, f: 'StripSpaces', d: L('空白（半角スペース）をすべて除く', 'Removes all space characters'), p: [P('source', L('値', 'Value'))], ex: 'StripSpaces([telephoneNumber])' },
    { g: G_STR, f: 'NormalizeDiacritics', d: L('アクセント記号付きの文字を、記号のない文字にする（é → e など）', 'Replaces accented characters with unaccented ones (for example, é → e)'), p: [P('source', L('値', 'Value'))], ex: 'NormalizeDiacritics([givenName])' },
    { g: G_STR, f: 'Word', d: L('区切り文字で分けた n 番目の語を取り出す', 'Splits on the delimiters and returns the nth word'), p: [P('string', L('値', 'Value')), P('WordNumber', L('何番目', 'Word number'), 'n', { val: '1' }), P('delimiters', L('区切り文字（複数可）', 'Delimiters (one or more)'), 'v', { mode: 'str', val: ' ' })], ex: 'Word([displayName], 1, " ")' },
    { g: G_STR, f: 'InStr', d: L('文字列が最初に現れる位置を返す（なければ 0）。比べ方（vbTextCompare など）の引数は、Cloud Sync の parseExpression が受け付けないので出さない', 'Returns the position where the string first appears (0 if not found). The comparison argument (vbTextCompare and others) is not offered because parseExpression in Cloud Sync does not accept it'), p: [P('stringcheck', L('探す対象', 'String to search')), P('stringmatch', L('探す文字列', 'String to find'), 'v', { mode: 'str' }), P('start', L('開始位置', 'Start position'), 'n', { opt: true })], ex: 'InStr([mail], "@")' },
    { g: G_COND, f: 'IIF', d: L('条件が真なら 1 つ目の値、偽なら 2 つ目の値を返す。条件の比較は = と <> が使える', 'Returns the first value if the condition is true, or the second value if it is false. Conditions can compare with = and <>'), p: [P('condition', L('条件', 'Condition'), 'c'), P('valueIfTrue', L('真のときの値', 'Value if true'), 'v', { mode: 'str' }), P('valueIfFalse', L('偽のときの値', 'Value if false'))], ex: 'IIF([employeeType]="Intern", "Intern", [title])' },
    { g: G_COND, f: 'Switch', d: L('値がキーに一致したら、そのキーの値を返す。どれにも一致しなければ既定値', 'Returns the value for the key that matches the source. If no key matches, returns the default value'), p: [P('source', L('値', 'Value')), P('defaultValue', L('既定値', 'Default value'), 'v', { mode: 'str' }), P('key', L('キー', 'Key'), 'v', { mode: 'str' }), P('value', L('キーのときの値', 'Value for the key'), 'v', { mode: 'str' })], rep: { from: 2, size: 2, min: 1, init: 1, label: L('キーと値を足す', 'Add a key and value') }, ex: 'Switch([c], "Other", "JP", "Japan", "US", "United States")' },
    { g: G_COND, f: 'Coalesce', d: L('値のある最初のものを返す（Cloud Sync の既定のスキーマで使われている）', 'Returns the first source that has a value (used in the default Cloud Sync schema)'), p: [P('source', L('値', 'Value'))], rep: { from: 0, size: 1, min: 2, init: 2, label: L('値を足す', 'Add a value') }, ex: 'Coalesce([mail], [userPrincipalName])' },
    { g: G_COND, f: 'IsPresent', d: L('値があれば真（空の文字列は値なし）', 'True if there is a value (an empty string counts as no value)'), p: [P('expression', L('値', 'Value'))], ex: 'IsPresent([mail])' },
    { g: G_COND, f: 'IsNullOrEmpty', d: L('値がないか空の文字列なら真', 'True if there is no value or the value is an empty string'), p: [P('expression', L('値', 'Value'))], ex: 'IsNullOrEmpty([mail])' },
    { g: G_COND, f: 'IsNull', d: L('値がなければ真', 'True if there is no value'), p: [P('expression', L('値', 'Value'))], ex: 'IsNull([displayName])' },
    { g: G_COND, f: 'IsString', d: L('文字列として扱えるなら真', 'True if the value can be treated as a string'), p: [P('expression', L('値', 'Value'))], ex: 'IsString([employeeID])' },
    { g: G_COND, f: 'Not', d: L('真偽を反転する。値が "True" なら "False"、それ以外は "True"', 'Inverts a Boolean value. Returns "False" if the value is "True", and "True" otherwise'), p: [P('source', L('値', 'Value'), 'v', { mode: 'expr' })], ex: 'Not([accountDisabled])' },
    { g: G_COND, f: 'CBool', d: L('値を真偽値にする（比較の式は渡せない。比較は IIF で書く）', 'Converts the value to a Boolean (you cannot pass a comparison; write comparisons with IIF)'), p: [P('expression', L('値', 'Value'))], ex: 'CBool([accountDisabled])' },
    { g: G_COND, f: 'IgnoreFlowIfNullOrEmpty', d: L('値がないか空なら、この属性を流さない（Entra の値を変えない。Cloud Sync の既定のスキーマで使われている）', 'If the value is missing or empty, does not flow this attribute (the value in Entra stays the same; used in the default Cloud Sync schema)'), p: [P('source', L('値', 'Value'))], ex: 'IgnoreFlowIfNullOrEmpty([countryCode])' },
    { g: G_COND, f: 'Error', d: L('エラーにする（そのオブジェクトは同期されない）。IIF などと組み合わせる。評価で選ばれると「評価できない」として出す', 'Raises an error (the object is not synced). Use it with IIF or similar functions. When the evaluation reaches it, the result is shown as "cannot evaluate"'), p: [P('ErrorMessage', L('メッセージ', 'Message'), 'v', { mode: 'str' })], ex: L('IIF(IsPresent([employeeID]), [employeeID], Error("employeeID がありません"))', 'IIF(IsPresent([employeeID]), [employeeID], Error("employeeID is missing"))') },
    { g: G_MULTI, f: 'Item', d: L('複数値の属性から、指定した番号の値を取り出す', 'Returns the value at the specified index of a multivalued attribute'), p: [P('attribute', L('複数値の属性', 'Multivalued attribute')), P('index', L('番号', 'Index'), 'n', { val: '1' })], ex: 'Item([proxyAddresses], 1)' },
    { g: G_MULTI, f: 'Count', d: L('複数値の属性の値の数', 'Returns the number of values in a multivalued attribute'), p: [P('attribute', L('複数値の属性', 'Multivalued attribute'))], ex: 'Count([proxyAddresses])' },
    { g: G_MULTI, f: 'RemoveDuplicates', d: L('複数値の属性から、重複した値を除く', 'Removes duplicate values from a multivalued attribute'), p: [P('attribute', L('複数値の属性', 'Multivalued attribute'))], ex: 'RemoveDuplicates([proxyAddresses])' },
    { g: G_MULTI, f: 'Split', d: L('区切り文字で分けて、複数値にする', 'Splits the value on a delimiter into multiple values'), p: [P('source', L('値', 'Value')), P('delimiter', L('区切り文字', 'Delimiter'), 'v', { mode: 'str', val: ',' })], ex: 'Split([extensionAttribute5], ",")' },
    { g: G_CONV, f: 'CStr', d: L('文字列にする', 'Converts the value to a string'), p: [P('value', L('値', 'Value'))], ex: 'CStr([employeeNumber])' },
    { g: G_CONV, f: 'FormatDateTime', d: L('日時を別の書式の文字列にする（書式は .NET の日時の書式）。値が日時（DateFromNum の結果など）なら元の書式は省略する。Cloud Sync では 2 番目が日時の解釈のしかた（RoundtripKind など）', 'Converts a date and time to a string in another format (.NET date and time format strings). If the value is already a date and time (such as the result of DateFromNum), omit the input format. In Cloud Sync, the second argument is the date and time style (RoundtripKind and others)'), p: [P('source', L('値', 'Value')), P('dateTimeStyles', L('日時の解釈のしかた', 'Date and time style'), 'v', { opt: true }), P('inputFormat', L('元の書式', 'Input format'), 'v', { opt: true }), P('outputFormat', L('変換後の書式', 'Output format'), 'v', { mode: 'str', val: 'yyyy-MM-dd' })], keepAll: true, ex: 'FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyy-MM-dd")' },
    { g: G_CONV, f: 'DateFromNum', d: L('AD の日付の数値（accountExpires など）を日時にする', 'Converts an AD date number (such as accountExpires) to a date and time'), p: [P('value', L('値', 'Value'))], ex: 'DateFromNum([accountExpires])' },
    { g: G_CONV, f: 'DNComponent', d: L('DN の左から n 番目の要素の値を返す', 'Returns the value of the nth component of a DN, counted from the left'), p: [P('dn', 'DN'), P('ComponentNumber', L('何番目', 'Component number'), 'n', { val: '1' })], ex: 'DNComponent([manager], 1)' },
    { g: G_CONV, f: 'BitAnd', d: L('2 つの数値のビットごとの AND', 'Returns the bitwise AND of two numbers'), p: [P('value1', L('値 1', 'Value 1'), 'n', { mode: 'attr' }), P('value2', L('値 2', 'Value 2'), 'n')], ex: 'BitAnd([userAccountControl], 2)' },
    { g: G_CONV, f: 'ConvertToBase64', d: L('文字列を Base64（Unicode）にする', 'Converts a string to Base64 (Unicode)'), p: [P('source', L('値', 'Value'))], ex: 'ConvertToBase64([employeeID])' },
    { g: G_CONV, f: 'ConvertFromBase64', d: L('Base64 を文字列に戻す。エンコードを省略すると Unicode', 'Converts Base64 back to a string. If you omit the encoding, Unicode is used'), p: [P('source', L('値', 'Value')), P('Encoding', L('エンコード', 'Encoding'), 'e', { opt: true, options: ['Unicode', 'ASCII', 'UTF8'] })], ex: 'ConvertFromBase64([extensionAttribute1], UTF8)' },
    { g: G_CONV, f: 'ConvertToUTF8Hex', d: L('文字列を UTF-8 の 16 進にする', 'Converts a string to UTF-8 hexadecimal'), p: [P('source', L('値', 'Value'))], ex: 'ConvertToUTF8Hex([cn])' },
    { g: G_CONV, f: 'StringFromSID', d: L('SID のバイト列を文字列（S-1-5-…）にする', 'Converts SID bytes to a string (S-1-5-…)'), p: [P('ObjectSID', 'SID')], ex: 'StringFromSID([objectSid])' },
  ];
  const MODES = {
    attr: L('属性', 'Attribute'), str: L('文字列', 'String'), num: L('数値', 'Number'), expr: L('式', 'Expression'), cur: L('編集中の式', 'Current expression'), cmp: L('比較', 'Comparison'), skip: L('省略', 'Omit'), enum: L('選ぶ', 'Choose'),
  };
  const modesFor = (p) => {
    let m;
    if (p.k === 'n') m = ['num', 'attr', 'expr', 'cur'];
    else if (p.k === 'c') m = ['cmp', 'expr', 'cur'];
    else if (p.k === 'e') m = ['enum'];
    else m = ['attr', 'str', 'expr', 'cur'];
    return p.opt ? ['skip', ...m] : m;
  };
  const strLit = (s) => `"${String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);

  function create(host, opts) {
    // opts: getExpression(), apply(text, how), attributes() → [{name, type, multi}], defaultAttribute()
    let fn = null;
    let args = [];
    let undoValue = null;
    const byName = Object.fromEntries(CATALOG.map((c) => [c.f, c]));
    const groups = [...new Set(CATALOG.map((c) => c.g))];
    host.innerHTML = `
      <div class="bld-head">
        <label class="bld-lbl" for="bld-fn">${L('関数', 'Function')}</label>
        <select id="bld-fn">${groups.map((g) => `<optgroup label="${esc(g)}">${CATALOG.filter((c) => c.g === g).map((c) => `<option value="${c.f}">${c.f}</option>`).join('')}</optgroup>`).join('')}</select>
        <code class="bld-sig" id="bld-sig"></code>
      </div>
      <div class="bld-desc" id="bld-desc"></div>
      <div class="bld-args" id="bld-args"></div>
      <div class="bld-more"><button type="button" class="btn ghost" id="bld-add" hidden></button></div>
      <div class="bld-out"><div class="bld-lbl">${L('できる式', 'Resulting expression')}</div><code id="bld-out"></code><div class="bld-err" id="bld-err"></div></div>
      <div class="bld-actions">
        <button type="button" class="btn primary" id="bld-replace">${L('式を置き換える', 'Replace the expression')}</button>
        <button type="button" class="btn" id="bld-insert">${L('カーソルの位置に入れる', 'Insert at the cursor')}</button>
        <button type="button" class="btn ghost" id="bld-undo" hidden>${L('入れる前の式に戻す', 'Restore the previous expression')}</button>
        <span class="muted small">${L('入れた式は、サンプルのユーザーでその場で評価します（まだ保存しません）', 'The expression is evaluated right away with the sample user (it is not saved yet)')}</span>
      </div>
      <datalist id="bld-attrs"></datalist>`;
    const $ = (s) => host.querySelector(s);

    function fillAttrs() {
      const list = (opts.attributes() || []).slice().sort((a, b) => a.name.localeCompare(b.name));
      $('#bld-attrs').innerHTML = list.map((a) => `<option value="${esc(a.name)}">${esc(a.type || '')}${a.multi ? L('（複数値）', ' (multivalued)') : ''}</option>`).join('');
    }

    function newArg(p) {
      const mode = p.opt ? 'skip' : (p.mode || (p.k === 'n' ? 'num' : p.k === 'c' ? 'cmp' : p.k === 'e' ? 'enum' : 'attr'));
      const a = { p, mode, val: p.val ?? '', attr: '', op: '=', cmpVal: '' };
      if (p.k === 'e' && !p.opt) a.val = p.options[0];
      if (p.k === 'c') a.attr = opts.defaultAttribute() || '';
      return a;
    }

    function selectFn(name) {
      fn = byName[name] || CATALOG[0];
      $('#bld-fn').value = fn.f;
      args = [];
      fn.p.forEach((p, i) => {
        if (fn.rep && i >= fn.rep.from) return;
        args.push(newArg(p));
      });
      if (fn.rep) for (let i = 0; i < fn.rep.init; i++) addGroup();
      // 最初の「属性」の引数に、選んでいるマッピングが参照する属性を入れておく
      const first = args.find((a) => a.mode === 'attr');
      if (first) first.val = opts.defaultAttribute() || '';
      render();
    }

    function addGroup() {
      const r = fn.rep;
      for (let j = 0; j < r.size; j++) args.push({ ...newArg(fn.p[r.from + j]), rep: true });
    }

    function repCount() { return fn.rep ? args.filter((a) => a.rep).length / fn.rep.size : 0; }

    function signature() {
      const names = fn.p.map((p, i) => (fn.rep && i >= fn.rep.from ? `${p.n}1` : p.n) + (p.opt ? '?' : ''));
      if (fn.rep) names.push('…');
      return `${fn.f}(${names.join(', ')})`;
    }

    function valueCell(a, i) {
      if (a.mode === 'skip') return `<span class="faint small">${L('（省略）', '(omitted)')}</span>`;
      if (a.mode === 'cur') return `<code class="bld-cur">${esc(opts.getExpression().trim() || L('（編集中の式は空です）', '(the current expression is empty)'))}</code>`;
      if (a.mode === 'enum') return `<select data-i="${i}" data-f="val">${a.p.options.map((o) => `<option${o === a.val ? ' selected' : ''}>${esc(o)}</option>`).join('')}</select>`;
      if (a.mode === 'cmp') {
        return `<span class="bld-cmp"><span class="bk">[</span><input type="text" data-i="${i}" data-f="attr" list="bld-attrs" value="${esc(a.attr)}" placeholder="${esc(L('属性', 'Attribute'))}" spellcheck="false"><span class="bk">]</span><select data-i="${i}" data-f="op" aria-label="${esc(L('比べ方', 'Comparison operator'))}">${['=', '<>'].map((o) => `<option${o === a.op ? ' selected' : ''}>${esc(o)}</option>`).join('')}</select><input type="text" data-i="${i}" data-f="cmpVal" value="${esc(a.cmpVal)}" placeholder="${esc(L('値（文字列）', 'Value (string)'))}" spellcheck="false"></span>`;
      }
      const ph = { attr: L('属性名（例: department）', 'Attribute name (e.g. department)'), str: L('文字列（空でもよい）', 'String (can be empty)'), num: L('数値', 'Number'), expr: L('式（例: Trim([sn])）', 'Expression (e.g. Trim([sn]))') }[a.mode];
      const list = a.mode === 'attr' ? ' list="bld-attrs"' : '';
      const cls = a.mode === 'expr' ? ' class="mono"' : '';
      const input = `<input type="text"${cls} data-i="${i}" data-f="val"${list} value="${esc(a.val)}" placeholder="${esc(ph)}" spellcheck="false">`;
      return a.mode === 'str' ? `<span class="bld-str">${input}<span class="ws-hint" data-hint="${i}"></span></span>` : input;
    }

    function render() {
      $('#bld-sig').textContent = signature();
      $('#bld-desc').innerHTML = `${esc(fn.d)}<span class="bld-ex">${L('例', 'Example')}: <code>${esc(fn.ex)}</code></span>`;
      const n = repCount();
      $('#bld-args').innerHTML = args.map((a, i) => {
        const canRemove = a.rep && n > fn.rep.min && (args.slice(0, i).filter((x) => x.rep).length % fn.rep.size === 0);
        const rmTitle = fn.rep && fn.rep.size > 1 ? L('このキーと値を除く', 'Remove this key and value') : L('この値を除く', 'Remove this value');
        return `<div class="arg-row">
          <div class="arg-name"><code>${esc(argLabel(i))}</code><span>${esc(a.p.l)}${a.p.opt ? L('（省略可）', ' (optional)') : ''}</span></div>
          <select class="arg-mode" data-i="${i}" data-f="mode" aria-label="${esc(L(`${a.p.n} の種類`, `Type of ${a.p.n}`))}">${modesFor(a.p).map((m) => `<option value="${m}"${m === a.mode ? ' selected' : ''}>${MODES[m]}</option>`).join('')}</select>
          <div class="arg-val">${valueCell(a, i)}</div>
          ${canRemove ? `<button type="button" class="btn ghost icon" data-rm="${i}" title="${esc(rmTitle)}">×</button>` : '<span></span>'}
        </div>`;
      }).join('');
      const add = $('#bld-add');
      add.hidden = !fn.rep;
      if (fn.rep) add.textContent = L(`＋ ${fn.rep.label}`, `+ ${fn.rep.label}`);
      update();
    }

    function argText(a) {
      const v = String(a.val ?? '');
      switch (a.mode) {
        case 'skip': return { t: '' };
        case 'attr': return v.trim() ? { t: `[${v.trim().replace(/^\[|\]$/g, '')}]` } : { miss: true };
        case 'str': return { t: strLit(v) };
        case 'num': return /^-?\d+$/.test(v.trim()) ? { t: v.trim() } : { miss: true, why: L('整数を入れてください', 'enter an integer') };
        case 'expr': return v.trim() ? { t: v.trim() } : { miss: true };
        case 'cur': { const c = opts.getExpression().trim(); return c ? { t: c } : { miss: true, why: L('編集中の式が空です', 'the current expression is empty') }; }
        case 'enum': return { t: v };
        case 'cmp': return a.attr.trim() ? { t: `[${a.attr.trim().replace(/^\[|\]$/g, '')}]${a.op === '<>' ? '<>' : '='}${strLit(a.cmpVal)}` } : { miss: true };
        default: return { miss: true };
      }
    }

    function argLabel(i) {
      const a = args[i];
      return a.rep ? `${a.p.n}${args.slice(0, i).filter((x) => x.rep && x.p === a.p).length + 1}` : a.p.n;
    }

    function build() {
      const parts = [];
      const errs = [];
      args.forEach((a, i) => {
        const r = argText(a);
        if (r.miss) errs.push(L(`${argLabel(i)}（${r.why || '値を入れてください'}）`, `${argLabel(i)} (${r.why || 'enter a value'})`));
        parts.push(r.t ?? '');
      });
      // 省略した引数: 後ろにあるものは書かない（Replace は位置を空けたまま全部書く）
      if (!fn.keepAll) {
        while (parts.length && parts[parts.length - 1] === '' && args[parts.length - 1].mode === 'skip') parts.pop();
        const gap = args.findIndex((a, i) => i < parts.length && a.mode === 'skip');
        if (gap >= 0) errs.push(L(`${argLabel(gap)}（後ろの引数を使うときは省略できません）`, `${argLabel(gap)} (cannot be omitted when a later argument is used)`));
      }
      return { text: `${fn.f}(${parts.join(', ')})`, errs };
    }

    // 空白だけの文字列は見えないので、何文字かを添える
    function wsHint(v) {
      if (v === '') return L('空の文字列', 'empty string');
      if (/^\s+$/.test(v)) return L(`空白 ${v.length} 文字`, `${v.length} ${v.length === 1 ? 'space' : 'spaces'}`);
      return '';
    }

    function update() {
      host.querySelectorAll('[data-hint]').forEach((el) => { const a = args[+el.dataset.hint]; el.textContent = a ? wsHint(String(a.val ?? '')) : ''; });
      const b = build();
      $('#bld-out').textContent = b.text;
      $('#bld-err').textContent = b.errs.length ? L(`入っていない引数: ${b.errs.join('、')}`, `Missing arguments: ${b.errs.join(', ')}`) : '';
      $('#bld-replace').disabled = $('#bld-insert').disabled = b.errs.length > 0;
    }

    function applyText(how) {
      const b = build();
      if (b.errs.length) return;
      undoValue = opts.getExpression();
      opts.apply(b.text, how);
      // 入れた後は引数を初めの状態に戻す（「編集中の式」が入れた式を指して、二重に包むのを防ぐ）
      selectFn(fn.f);
      $('#bld-undo').hidden = false;
    }

    host.addEventListener('change', (e) => {
      const t = e.target;
      if (t.id === 'bld-fn') { selectFn(t.value); return; }
      const i = +t.dataset.i;
      if (Number.isNaN(i) || !args[i]) return;
      if (t.dataset.f === 'mode') {
        const a = args[i];
        a.mode = t.value;
        if (a.mode === 'enum' && !a.val) a.val = a.p.options[0];
        if (a.mode === 'num' && !/^-?\d+$/.test(a.val)) a.val = '';
        render();
        const next = host.querySelector(`.arg-val [data-i="${i}"]`);
        if (next) next.focus();
        return;
      }
      args[i][t.dataset.f] = t.value;
      update();
    });
    host.addEventListener('input', (e) => {
      const t = e.target;
      const i = +t.dataset.i;
      if (Number.isNaN(i) || !args[i] || t.dataset.f === 'mode') return;
      args[i][t.dataset.f] = t.value;
      update();
    });
    host.addEventListener('click', (e) => {
      const rm = e.target.closest('[data-rm]');
      if (rm) { args.splice(+rm.dataset.rm, fn.rep.size); render(); return; }
      if (e.target.id === 'bld-add') { addGroup(); render(); return; }
      if (e.target.id === 'bld-replace') applyText('replace');
      else if (e.target.id === 'bld-insert') applyText('insert');
      else if (e.target.id === 'bld-undo') {
        if (undoValue !== null) opts.apply(undoValue, 'replace');
        undoValue = null;
        $('#bld-undo').hidden = true;
        render();
      }
    });

    fillAttrs();
    selectFn('Trim');
    return {
      refresh() { fillAttrs(); render(); },
      // 編集中の式が変わったとき（「編集中の式」の表示とプレビューを更新する）
      expressionChanged() { if (args.some((a) => a.mode === 'cur')) render(); },
      // マッピングを選び直したとき（既定の属性を入れ直し、取り消しを消す）
      reset() { undoValue = null; $('#bld-undo').hidden = true; selectFn(fn ? fn.f : 'Trim'); },
      build: () => build().text,
      select: selectFn,
      catalog: CATALOG,
    };
  }
  return { create, CATALOG };
})();
