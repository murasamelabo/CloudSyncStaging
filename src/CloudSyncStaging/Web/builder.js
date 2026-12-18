/* CloudSyncStaging: 式ビルダー（関数を選び、引数の欄を埋めると式ができる） */
'use strict';
const CssBuilder = (() => {
  // 引数の種類: v 値（属性、文字列、式）、n 数値、c 条件、e 選択肢
  // 関数の一覧は Microsoft Learn の「Cloud Sync の属性マッピングの式」と、Cloud Sync の既定のスキーマで使われているもの
  const P = (n, l, k = 'v', more = {}) => ({ n, l, k, ...more });
  const CATALOG = [
    { g: '文字列', f: 'Trim', d: '前後の空白を除く。複数値の属性なら、値ごとに除く', p: [P('source', '値')], ex: 'Trim([department])' },
    { g: '文字列', f: 'Join', d: '値を区切り文字でつなぐ。値のないものは飛ばす。複数値の属性は、その値をすべてつなぐ', p: [P('separator', '区切り文字', 'v', { mode: 'str', val: ' ' }), P('source', '値')], rep: { from: 1, size: 1, min: 1, init: 2, label: '値を足す' }, ex: 'Join(" ", [givenName], [sn])' },
    { g: '文字列', f: 'Append', d: '値の後ろに文字列を足す', p: [P('source', '値'), P('suffix', '足す文字列', 'v', { mode: 'str' })], ex: 'Append([sAMAccountName], "-ext")' },
    { g: '文字列', f: 'Left', d: '左から指定した文字数を取り出す', p: [P('string', '値'), P('NumChars', '文字数', 'n')], ex: 'Left([givenName], 1)' },
    { g: '文字列', f: 'Mid', d: '指定した位置から指定した文字数を取り出す。位置は 1 から数える', p: [P('source', '値'), P('start', '開始位置', 'n', { val: '1' }), P('length', '文字数', 'n')], ex: 'Mid([employeeID], 2, 4)' },
    { g: '文字列', f: 'Replace', d: '文字列を置き換える。oldValue と replacementValue で単純な置き換え、regexPattern と replacementValue で正規表現の置き換え。使わない引数は省略する（位置は空けたまま残す）', p: [P('source', '値'), P('oldValue', '置き換える文字列', 'v', { opt: true }), P('regexPattern', '正規表現', 'v', { opt: true }), P('regexGroupName', '正規表現のグループ名', 'v', { opt: true }), P('replacementValue', '置き換え後の文字列', 'v', { opt: true }), P('replacementAttributeName', '置き換えに使う属性名', 'v', { opt: true }), P('template', 'テンプレート', 'v', { opt: true })], keepAll: true, ex: 'Replace([mail], "@contoso.com", , , "@fabrikam.com", , )' },
    { g: '文字列', f: 'ToLower', d: '小文字にする。カルチャー（例: ja-JP）を省略するとインバリアント', p: [P('source', '値'), P('culture', 'カルチャー', 'v', { opt: true })], ex: 'ToLower([mail])' },
    { g: '文字列', f: 'ToUpper', d: '大文字にする。カルチャー（例: ja-JP）を省略するとインバリアント', p: [P('source', '値'), P('culture', 'カルチャー', 'v', { opt: true })], ex: 'ToUpper([c])' },
    { g: '文字列', f: 'StripSpaces', d: '空白（半角スペース）をすべて除く', p: [P('source', '値')], ex: 'StripSpaces([telephoneNumber])' },
    { g: '文字列', f: 'NormalizeDiacritics', d: 'アクセント記号付きの文字を、記号のない文字にする（é → e など）', p: [P('source', '値')], ex: 'NormalizeDiacritics([givenName])' },
    { g: '文字列', f: 'Word', d: '区切り文字で分けた n 番目の語を取り出す', p: [P('string', '値'), P('WordNumber', '何番目', 'n', { val: '1' }), P('delimiters', '区切り文字（複数可）', 'v', { mode: 'str', val: ' ' })], ex: 'Word([displayName], 1, " ")' },
    { g: '文字列', f: 'InStr', d: '文字列が最初に現れる位置を返す（なければ 0）。比べ方（vbTextCompare など）の引数は、Cloud Sync の parseExpression が受け付けないので出さない', p: [P('stringcheck', '探す対象'), P('stringmatch', '探す文字列', 'v', { mode: 'str' }), P('start', '開始位置', 'n', { opt: true })], ex: 'InStr([mail], "@")' },
    { g: '条件', f: 'IIF', d: '条件が真なら 1 つ目の値、偽なら 2 つ目の値を返す。条件の比較は = と <> が使える', p: [P('condition', '条件', 'c'), P('valueIfTrue', '真のときの値', 'v', { mode: 'str' }), P('valueIfFalse', '偽のときの値')], ex: 'IIF([employeeType]="Intern", "Intern", [title])' },
    { g: '条件', f: 'Switch', d: '値がキーに一致したら、そのキーの値を返す。どれにも一致しなければ既定値', p: [P('source', '値'), P('defaultValue', '既定値', 'v', { mode: 'str' }), P('key', 'キー', 'v', { mode: 'str' }), P('value', 'キーのときの値', 'v', { mode: 'str' })], rep: { from: 2, size: 2, min: 1, init: 1, label: 'キーと値を足す' }, ex: 'Switch([c], "Other", "JP", "Japan", "US", "United States")' },
    { g: '条件', f: 'Coalesce', d: '値のある最初のものを返す（Cloud Sync の既定のスキーマで使われている）', p: [P('source', '値')], rep: { from: 0, size: 1, min: 2, init: 2, label: '値を足す' }, ex: 'Coalesce([mail], [userPrincipalName])' },
    { g: '条件', f: 'IsPresent', d: '値があれば真（空の文字列は値なし）', p: [P('expression', '値')], ex: 'IsPresent([mail])' },
    { g: '条件', f: 'IsNullOrEmpty', d: '値がないか空の文字列なら真', p: [P('expression', '値')], ex: 'IsNullOrEmpty([mail])' },
    { g: '条件', f: 'IsNull', d: '値がなければ真', p: [P('expression', '値')], ex: 'IsNull([displayName])' },
    { g: '条件', f: 'IsString', d: '文字列として扱えるなら真', p: [P('expression', '値')], ex: 'IsString([employeeID])' },
    { g: '条件', f: 'Not', d: '真偽を反転する。値が "True" なら "False"、それ以外は "True"', p: [P('source', '値', 'v', { mode: 'expr' })], ex: 'Not([accountDisabled])' },
    { g: '条件', f: 'CBool', d: '値を真偽値にする（比較の式は渡せない。比較は IIF で書く）', p: [P('expression', '値')], ex: 'CBool([accountDisabled])' },
    { g: '条件', f: 'IgnoreFlowIfNullOrEmpty', d: '値がないか空なら、この属性を流さない（Entra の値を変えない。Cloud Sync の既定のスキーマで使われている）', p: [P('source', '値')], ex: 'IgnoreFlowIfNullOrEmpty([countryCode])' },
    { g: '条件', f: 'Error', d: 'エラーにする（そのオブジェクトは同期されない）。IIF などと組み合わせる。評価で選ばれると「評価できない」として出す', p: [P('ErrorMessage', 'メッセージ', 'v', { mode: 'str' })], ex: 'IIF(IsPresent([employeeID]), [employeeID], Error("employeeID がありません"))' },
    { g: '複数値', f: 'Item', d: '複数値の属性から、指定した番号の値を取り出す', p: [P('attribute', '複数値の属性'), P('index', '番号', 'n', { val: '1' })], ex: 'Item([proxyAddresses], 1)' },
    { g: '複数値', f: 'Count', d: '複数値の属性の値の数', p: [P('attribute', '複数値の属性')], ex: 'Count([proxyAddresses])' },
    { g: '複数値', f: 'RemoveDuplicates', d: '複数値の属性から、重複した値を除く', p: [P('attribute', '複数値の属性')], ex: 'RemoveDuplicates([proxyAddresses])' },
    { g: '複数値', f: 'Split', d: '区切り文字で分けて、複数値にする', p: [P('source', '値'), P('delimiter', '区切り文字', 'v', { mode: 'str', val: ',' })], ex: 'Split([extensionAttribute5], ",")' },
    { g: '変換・日付', f: 'CStr', d: '文字列にする', p: [P('value', '値')], ex: 'CStr([employeeNumber])' },
    { g: '変換・日付', f: 'FormatDateTime', d: '日時を別の書式の文字列にする（書式は .NET の日時の書式）。値が日時（DateFromNum の結果など）なら元の書式は省略する。Cloud Sync では 2 番目が日時の解釈のしかた（RoundtripKind など）', p: [P('source', '値'), P('dateTimeStyles', '日時の解釈のしかた', 'v', { opt: true }), P('inputFormat', '元の書式', 'v', { opt: true }), P('outputFormat', '変換後の書式', 'v', { mode: 'str', val: 'yyyy-MM-dd' })], keepAll: true, ex: 'FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyy-MM-dd")' },
    { g: '変換・日付', f: 'DateFromNum', d: 'AD の日付の数値（accountExpires など）を日時にする', p: [P('value', '値')], ex: 'DateFromNum([accountExpires])' },
    { g: '変換・日付', f: 'DNComponent', d: 'DN の左から n 番目の要素の値を返す', p: [P('dn', 'DN'), P('ComponentNumber', '何番目', 'n', { val: '1' })], ex: 'DNComponent([manager], 1)' },
    { g: '変換・日付', f: 'BitAnd', d: '2 つの数値のビットごとの AND', p: [P('value1', '値 1', 'n', { mode: 'attr' }), P('value2', '値 2', 'n')], ex: 'BitAnd([userAccountControl], 2)' },
    { g: '変換・日付', f: 'ConvertToBase64', d: '文字列を Base64（Unicode）にする', p: [P('source', '値')], ex: 'ConvertToBase64([employeeID])' },
    { g: '変換・日付', f: 'ConvertFromBase64', d: 'Base64 を文字列に戻す。エンコードを省略すると Unicode', p: [P('source', '値'), P('Encoding', 'エンコード', 'e', { opt: true, options: ['Unicode', 'ASCII', 'UTF8'] })], ex: 'ConvertFromBase64([extensionAttribute1], UTF8)' },
    { g: '変換・日付', f: 'ConvertToUTF8Hex', d: '文字列を UTF-8 の 16 進にする', p: [P('source', '値')], ex: 'ConvertToUTF8Hex([cn])' },
    { g: '変換・日付', f: 'StringFromSID', d: 'SID のバイト列を文字列（S-1-5-…）にする', p: [P('ObjectSID', 'SID')], ex: 'StringFromSID([objectSid])' },
  ];
  const MODES = {
    attr: '属性', str: '文字列', num: '数値', expr: '式', cur: '編集中の式', cmp: '比較', skip: '省略', enum: '選ぶ',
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
        <label class="bld-lbl" for="bld-fn">関数</label>
        <select id="bld-fn">${groups.map((g) => `<optgroup label="${esc(g)}">${CATALOG.filter((c) => c.g === g).map((c) => `<option value="${c.f}">${c.f}</option>`).join('')}</optgroup>`).join('')}</select>
        <code class="bld-sig" id="bld-sig"></code>
      </div>
      <div class="bld-desc" id="bld-desc"></div>
      <div class="bld-args" id="bld-args"></div>
      <div class="bld-more"><button type="button" class="btn ghost" id="bld-add" hidden></button></div>
      <div class="bld-out"><div class="bld-lbl">できる式</div><code id="bld-out"></code><div class="bld-err" id="bld-err"></div></div>
      <div class="bld-actions">
        <button type="button" class="btn primary" id="bld-replace">式を置き換える</button>
        <button type="button" class="btn" id="bld-insert">カーソルの位置に入れる</button>
        <button type="button" class="btn ghost" id="bld-undo" hidden>入れる前の式に戻す</button>
        <span class="muted small">入れた式は、サンプルのユーザーでその場で評価します（まだ保存しません）</span>
      </div>
      <datalist id="bld-attrs"></datalist>`;
    const $ = (s) => host.querySelector(s);

    function fillAttrs() {
      const list = (opts.attributes() || []).slice().sort((a, b) => a.name.localeCompare(b.name));
      $('#bld-attrs').innerHTML = list.map((a) => `<option value="${esc(a.name)}">${esc(a.type || '')}${a.multi ? '（複数値）' : ''}</option>`).join('');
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
      if (a.mode === 'skip') return '<span class="faint small">（省略）</span>';
      if (a.mode === 'cur') return `<code class="bld-cur">${esc(opts.getExpression().trim() || '（編集中の式は空です）')}</code>`;
      if (a.mode === 'enum') return `<select data-i="${i}" data-f="val">${a.p.options.map((o) => `<option${o === a.val ? ' selected' : ''}>${esc(o)}</option>`).join('')}</select>`;
      if (a.mode === 'cmp') {
        return `<span class="bld-cmp"><span class="bk">[</span><input type="text" data-i="${i}" data-f="attr" list="bld-attrs" value="${esc(a.attr)}" placeholder="属性" spellcheck="false"><span class="bk">]</span><select data-i="${i}" data-f="op" aria-label="比べ方">${['=', '<>'].map((o) => `<option${o === a.op ? ' selected' : ''}>${esc(o)}</option>`).join('')}</select><input type="text" data-i="${i}" data-f="cmpVal" value="${esc(a.cmpVal)}" placeholder="値（文字列）" spellcheck="false"></span>`;
      }
      const ph = { attr: '属性名（例: department）', str: '文字列（空でもよい）', num: '数値', expr: '式（例: Trim([sn])）' }[a.mode];
      const list = a.mode === 'attr' ? ' list="bld-attrs"' : '';
      const cls = a.mode === 'expr' ? ' class="mono"' : '';
      const input = `<input type="text"${cls} data-i="${i}" data-f="val"${list} value="${esc(a.val)}" placeholder="${esc(ph)}" spellcheck="false">`;
      return a.mode === 'str' ? `<span class="bld-str">${input}<span class="ws-hint" data-hint="${i}"></span></span>` : input;
    }

    function render() {
      $('#bld-sig').textContent = signature();
      $('#bld-desc').innerHTML = `${esc(fn.d)}<span class="bld-ex">例: <code>${esc(fn.ex)}</code></span>`;
      const n = repCount();
      $('#bld-args').innerHTML = args.map((a, i) => {
        const canRemove = a.rep && n > fn.rep.min && (args.slice(0, i).filter((x) => x.rep).length % fn.rep.size === 0);
        return `<div class="arg-row">
          <div class="arg-name"><code>${esc(argLabel(i))}</code><span>${esc(a.p.l)}${a.p.opt ? '（省略可）' : ''}</span></div>
          <select class="arg-mode" data-i="${i}" data-f="mode" aria-label="${esc(a.p.n)} の種類">${modesFor(a.p).map((m) => `<option value="${m}"${m === a.mode ? ' selected' : ''}>${MODES[m]}</option>`).join('')}</select>
          <div class="arg-val">${valueCell(a, i)}</div>
          ${canRemove ? `<button type="button" class="btn ghost icon" data-rm="${i}" title="この${fn.rep.size > 1 ? 'キーと値' : '値'}を除く">×</button>` : '<span></span>'}
        </div>`;
      }).join('');
      const add = $('#bld-add');
      add.hidden = !fn.rep;
      if (fn.rep) add.textContent = `＋ ${fn.rep.label}`;
      update();
    }

    function argText(a) {
      const v = String(a.val ?? '');
      switch (a.mode) {
        case 'skip': return { t: '' };
        case 'attr': return v.trim() ? { t: `[${v.trim().replace(/^\[|\]$/g, '')}]` } : { miss: true };
        case 'str': return { t: strLit(v) };
        case 'num': return /^-?\d+$/.test(v.trim()) ? { t: v.trim() } : { miss: true, why: '整数を入れてください' };
        case 'expr': return v.trim() ? { t: v.trim() } : { miss: true };
        case 'cur': { const c = opts.getExpression().trim(); return c ? { t: c } : { miss: true, why: '編集中の式が空です' }; }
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
        if (r.miss) errs.push(`${argLabel(i)}（${r.why || '値を入れてください'}）`);
        parts.push(r.t ?? '');
      });
      // 省略した引数: 後ろにあるものは書かない（Replace は位置を空けたまま全部書く）
      if (!fn.keepAll) {
        while (parts.length && parts[parts.length - 1] === '' && args[parts.length - 1].mode === 'skip') parts.pop();
        const gap = args.findIndex((a, i) => i < parts.length && a.mode === 'skip');
        if (gap >= 0) errs.push(`${argLabel(gap)}（後ろの引数を使うときは省略できません）`);
      }
      return { text: `${fn.f}(${parts.join(', ')})`, errs };
    }

    // 空白だけの文字列は見えないので、何文字かを添える
    function wsHint(v) {
      if (v === '') return '空の文字列';
      if (/^\s+$/.test(v)) return `空白 ${v.length} 文字`;
      return '';
    }

    function update() {
      host.querySelectorAll('[data-hint]').forEach((el) => { const a = args[+el.dataset.hint]; el.textContent = a ? wsHint(String(a.val ?? '')) : ''; });
      const b = build();
      $('#bld-out').textContent = b.text;
      $('#bld-err').textContent = b.errs.length ? `入っていない引数: ${b.errs.join('、')}` : '';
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
