/* CloudSyncStaging: HTML レポートと Web UI で共通の表示部品（レポートには埋め込む） */
'use strict';
const CssView = (() => {
  const CATS = {
    Create: { label: '新規作成', cls: 'c-create', tile: 't-create', icon: 'diff-added' },
    Delete: { label: 'スコープ外になる（削除相当）', cls: 'c-delete', tile: 't-delete', icon: 'diff-removed' },
    Update: { label: '属性更新', cls: 'c-update', tile: 't-update', icon: 'diff-modified' },
    NoChange: { label: '変化なし', cls: 'c-same', tile: 't-same', icon: 'check' },
    OutOfScope: { label: 'スコープ外のまま', cls: 'c-out', tile: 't-out', icon: 'circle-slash' },
    Unknown: { label: '判定できない', cls: 'c-unknown', tile: 't-unknown', icon: 'question' },
  };
  const CAT_ORDER = ['Create', 'Delete', 'Update', 'NoChange', 'Unknown', 'OutOfScope'];
  const STATUS = {
    Changed: ['変わる', 'c-update'],
    Added: ['マッピング追加', 'c-create'],
    Removed: ['マッピング削除', 'c-delete'],
    Same: ['同じ', 'c-same'],
    New: ['新規', 'c-create'],
    NoMapping: ['マッピングなし', 'b-plain'],
    Error: ['エラー', 'b-error fill'],
  };
  const JOIN = {
    SourceAnchor: 'ソースアンカーで一致',
    UpnCandidate: 'UPN が同じユーザーがいる',
    None: 'Entra に一致するユーザーなし',
  };
  const CHANGE = {
    ExpressionChanged: '式の変更',
    Added: 'マッピングの追加',
    Removed: 'マッピングの削除',
    OptionChanged: 'オプションの変更',
    ContainerFilter: 'OU のスコープ',
    GroupFilter: 'グループのスコープ',
    ScopeFilter: 'スコープフィルター',
    Enabled: '有効・無効',
  };

  function esc(s) {
    return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }
  // Octicons（octicons.js の CssOcticons）を SVG にする
  function icon(name, cls) {
    const p = (typeof CssOcticons !== 'undefined' && CssOcticons[name]) || '';
    return `<svg class="octicon${cls ? ' ' + cls : ''}" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" focusable="false">${p}</svg>`;
  }
  // data-icon="名前" の要素の先頭にアイコンを入れる
  function fillIcons(root) {
    (root || document).querySelectorAll('[data-icon]').forEach((el) => {
      const old = el.querySelector(':scope > svg.octicon');
      if (old) old.remove();
      el.insertAdjacentHTML('afterbegin', icon(el.dataset.icon));
    });
  }

  // 表示の色（auto: OS の設定に合わせる、light、dark）。primer.css は html の data-color-mode を見る
  const MODE_KEY = 'cloudsyncstaging-color-mode';
  function getColorMode() {
    try { const m = localStorage.getItem(MODE_KEY); return m === 'light' || m === 'dark' ? m : 'auto'; } catch { return 'auto'; }
  }
  function applyColorMode(mode, doc) {
    const el = (doc || document).documentElement;
    if (mode === 'light' || mode === 'dark') el.dataset.colorMode = mode; else delete el.dataset.colorMode;
  }
  function setColorMode(mode) {
    try { if (mode === 'auto') localStorage.removeItem(MODE_KEY); else localStorage.setItem(MODE_KEY, mode); } catch { /* 保存できなくてもよい */ }
    applyColorMode(mode);
  }

  function arr(v) { return v == null ? [] : Array.isArray(v) ? v.map(String) : [String(v)]; }
  function sameVals(a, b) { const x = arr(a), y = arr(b); return x.length === y.length && x.every((v, i) => v === y[i]); }

  // 1 つの値どうしの違い: 共通の先頭と末尾を除いた部分に印を付ける
  function markDiff(value, other, cls) {
    const a = Array.from(value), b = Array.from(other);
    let p = 0;
    while (p < a.length && p < b.length && a[p] === b[p]) p++;
    let s = 0;
    while (s < a.length - p && s < b.length - p && a[a.length - 1 - s] === b[b.length - 1 - s]) s++;
    const mid = a.slice(p, a.length - s).join('');
    return esc(a.slice(0, p).join('')) + (mid ? `<span class="${cls}">${esc(mid)}</span>` : '') + esc(a.slice(a.length - s).join(''));
  }

  // 値の表示。compareTo を渡すと、mode（del か add）で違う部分に印を付ける
  function valsHtml(vals, compareTo, mode) {
    const a = arr(vals);
    if (!a.length) return '<span class="val none">（値なし）</span>';
    const o = compareTo === undefined ? null : arr(compareTo);
    if (o && mode && a.length === 1 && o.length === 1 && a[0] !== o[0]) {
      return `<div class="vals"><span class="val">${markDiff(a[0], o[0], mode)}</span></div>`;
    }
    return '<div class="vals">' + a.map((v) => {
      const cls = o && mode && o.length && !o.includes(v) ? ` item-${mode}` : '';
      return `<span class="val${cls}">${esc(v)}</span>`;
    }).join('') + '</div>';
  }

  function catBadge(cat) {
    const c = CATS[cat] || { label: cat, cls: 'b-plain' };
    return `<span class="badge ${c.cls}">${esc(c.label)}</span>`;
  }
  function statusBadge(st) {
    const s = STATUS[st] || [st || '—', 'b-plain'];
    return `<span class="badge ${s[1]}">${esc(s[0])}</span>`;
  }
  function entraBadge(v) {
    if (v === true) return '<span class="badge b-warn">変わる</span>';
    if (v === false) return '<span class="badge b-ok">変わらない</span>';
    return '<span class="faint">—</span>';
  }
  function pad(n) { return String(n).padStart(2, '0'); }
  function fmtTime(iso, withDate = true) {
    if (!iso) return '';
    const d = new Date(iso);
    if (isNaN(d) || d.getFullYear() < 1900) return String(iso);
    const t = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
    return withDate ? `${d.getFullYear()}/${pad(d.getMonth() + 1)}/${pad(d.getDate())} ${t}` : t;
  }
  function scopeHtml(inScope, reason) {
    if (inScope === true) return '<span class="badge b-ok">スコープ内</span>';
    if (inScope === false) return `<span class="badge b-plain">スコープ外</span>${reason ? ` <span class="note">${esc(reason)}</span>` : ''}`;
    return `<span class="badge c-unknown">判定できない</span>${reason ? ` <span class="note">${esc(reason)}</span>` : ''}`;
  }

  // 属性ごとの変更前後と Entra の現在値
  function attrTableHtml(attrs, opts = {}) {
    const rows = (attrs || []).filter((a) => !opts.onlyChanges || a.Status !== 'Same' || a.EntraWillChange || a.Status === 'Error');
    if (!rows.length) return `<div class="empty">${opts.onlyChanges && (attrs || []).length ? '変わる属性はありません' : '評価した属性はありません'}</div>`;
    const body = rows.map((a) => {
      const changed = ['Changed', 'Added', 'Removed'].includes(a.Status);
      const before = a.Status === 'New' ? '<span class="faint">—</span>' : valsHtml(a.Before, changed ? a.After : undefined, 'del');
      const after = valsHtml(a.After, changed ? a.Before : (a.EntraWillChange ? a.Entra : undefined), 'add');
      const entra = a.EntraMapped === false ? '<span class="note">比べない</span>' : valsHtml(a.Entra, a.EntraWillChange ? a.After : undefined, 'del');
      const errs = [a.BeforeError && `変更前: ${a.BeforeError}`, a.AfterError && `変更後: ${a.AfterError}`].filter(Boolean);
      return `<tr>
        <td class="nowrap"><b>${esc(a.Target)}</b>${a.EvaluatedBy ? `<div class="faint" style="font-size:11px">${esc(a.EvaluatedBy)}</div>` : ''}</td>
        <td>${statusBadge(a.Status)}</td>
        <td>${before}</td>
        <td>${after}</td>
        <td>${entra}</td>
        <td>${entraBadge(a.EntraWillChange)}</td>
        <td>${errs.map((e) => `<div class="err">${esc(e)}</div>`).join('')}${a.Note ? `<div class="note">${esc(a.Note)}</div>` : ''}</td>
      </tr>`;
    }).join('');
    return `<table class="grid attr-table">
      <thead><tr><th>属性</th><th>状態</th><th>変更前のルール</th><th>変更後のルール</th><th>Entra の現在値</th><th>Entra で</th><th>備考</th></tr></thead>
      <tbody>${body}</tbody></table>`;
  }

  function categoryMessage(u) {
    switch (u.Category) {
      case 'Create': return u.EntraId
        ? '変更後のルールで新しくスコープに入ります。Entra に同じソースアンカーのユーザーがいるので、そのユーザーに紐付きます。'
        : '変更後のルールで新しくスコープに入ります。同期すると Entra にユーザーが作られます。';
      case 'Delete': return '変更後のルールではスコープ外になります。同期すると、Entra のユーザーは削除の対象になります。';
      case 'Update': return 'どちらのルールでもスコープ内で、評価した属性の値が変わります。';
      case 'NoChange': return 'どちらのルールでもスコープ内で、評価した属性の値は変わりません。';
      case 'OutOfScope': return 'どちらのルールでもスコープ外です。';
      default: return 'スコープを判定できませんでした。';
    }
  }

  function userDetailHtml(u, opts = {}) {
    const join = `${esc(JOIN[u.Join] || u.Join || '')}${u.EntraId ? ` <span class="mono faint">${esc(u.EntraId)}</span>` : ''}`;
    return `<p style="margin:0 0 10px">${catBadge(u.Category)} <span class="muted">${esc(categoryMessage(u))}</span></p>
      <dl class="kv">
        <dt>DN</dt><dd class="mono">${esc(u.DistinguishedName)}</dd>
        <dt>UPN</dt><dd>${esc(u.UserPrincipalName || '')}</dd>
        <dt>スコープ</dt><dd><span class="scope-row">変更前 ${scopeHtml(u.InScopeBefore, u.ScopeReasonBefore)} <span class="arrow">→</span> 変更後 ${scopeHtml(u.InScopeAfter, u.ScopeReasonAfter)}</span></dd>
        <dt>紐付け</dt><dd>${join}${u.JoinNote ? `<div class="note">${esc(u.JoinNote)}</div>` : ''}</dd>
        ${u.EntraLastSync ? `<dt>Entra の最終同期</dt><dd>${esc(fmtTime(u.EntraLastSync))}</dd>` : ''}
        <dt>ソースアンカー</dt><dd class="mono">${esc(u.SourceAnchor || '')}</dd>
      </dl>
      ${(u.Category === 'Delete' || u.Category === 'OutOfScope') && !(u.Attributes || []).length ? '' : attrTableHtml(u.Attributes, opts)}`;
  }

  // スコープフィルター（inputFilterGroups の JSON）を「属性 演算子 値」の行にする
  function clauseLines(text) {
    if (!text) return [];
    let groups;
    try { groups = JSON.parse(text); } catch { return [String(text)]; }
    if (!Array.isArray(groups)) groups = [groups];
    const lines = [];
    groups.forEach((g, i) => {
      (g && g.clauses || []).forEach((c) => {
        const vals = c.targetOperand && c.targetOperand.values ? c.targetOperand.values : [];
        lines.push(`${groups.length > 1 ? `[${g.name || i + 1}] ` : ''}${c.sourceOperandName} ${c.operatorName}${vals.length ? ' ' + vals.join(', ') : ''}`);
      });
    });
    return lines;
  }
  function linesDiffHtml(before, after) {
    const b = before.filter(Boolean), a = after.filter(Boolean);
    const out = b.map((l) => `<div class="${a.includes(l) ? 'l-same' : 'l-del'}">${esc(l)}</div>`);
    a.filter((l) => !b.includes(l)).forEach((l) => out.push(`<div class="l-add">${esc(l)}</div>`));
    return `<div class="lines">${out.join('') || '<div class="faint">（なし）</div>'}</div>`;
  }

  function changeHtml(c) {
    const title = CHANGE[c.Change] || c.Change;
    let body;
    if (c.Kind === 'Mapping') {
      body = `<span class="lab">変更前</span><div class="expr">${c.Before == null ? '<span class="faint">（なし）</span>' : markDiff(c.Before, c.After ?? '', 'del')}</div>
              <span class="lab">変更後</span><div class="expr">${c.After == null ? '<span class="faint">（なし）</span>' : markDiff(c.After, c.Before ?? '', 'add')}</div>`;
      if (c.Detail) body += `<span class="lab"></span><div class="note">${esc(c.Detail)}</div>`;
    } else if (c.Change === 'ScopeFilter') {
      body = `<span class="lab">条件</span>${linesDiffHtml(clauseLines(c.Before), clauseLines(c.After))}`;
    } else if (c.Change === 'ContainerFilter' || c.Change === 'GroupFilter') {
      const sp = (s) => String(s || '').split(/;\s*/).filter(Boolean);
      body = `<span class="lab">${c.Change === 'ContainerFilter' ? 'OU' : 'グループ'}</span>${linesDiffHtml(sp(c.Before), sp(c.After))}`;
    } else {
      body = `<span class="lab">変更</span><div>${esc(c.Before)} <span class="arrow">→</span> ${esc(c.After)}</div>`;
    }
    const target = c.Kind === 'Mapping' ? c.Target : (c.Change === 'ScopeFilter' || c.Change === 'Enabled' ? `object mapping: ${c.Target}` : '');
    return `<div class="change"><div class="ch-head"><span class="badge ${c.Kind === 'Mapping' ? 'b-info' : 'c-update'}">${esc(title)}</span>${target ? `<b>${esc(target)}</b>` : ''}</div>
      <div class="ch-body">${body}</div></div>`;
  }

  // 読み込んだときに保存してある表示の色を当てる（レポートは head で親の画面の色を先に当てている）
  if (!document.documentElement.dataset.colorMode) applyColorMode(getColorMode());

  return { CATS, CAT_ORDER, JOIN, icon, fillIcons, getColorMode, setColorMode, applyColorMode, esc, arr, sameVals, valsHtml, catBadge, statusBadge, entraBadge, fmtTime, scopeHtml, attrTableHtml, userDetailHtml, changeHtml, markDiff };
})();
