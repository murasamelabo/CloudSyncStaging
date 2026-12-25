/* CloudSyncStaging: HTML レポートと Web UI で共通の表示部品（レポートには埋め込む） */
'use strict';
// 表示の言語（ja か en）。読み込んだときに一度だけ決める
// - html に data-lang-fixed があれば、html の lang（レポート: 作ったときの言語に固定し、切り替えない）
// - なければ、画面で選んだ言語（localStorage の css-lang）、html の lang（サーバーが入れる）、ja の順
const CSS_LANG = (() => {
  const root = document.documentElement;
  const pick = (v) => { const s = String(v || '').toLowerCase(); return s === 'ja' || s === 'en' ? s : null; };
  let lang = null;
  if (root.hasAttribute('data-lang-fixed')) lang = pick(root.getAttribute('lang'));
  else {
    try { lang = pick(localStorage.getItem('css-lang')); } catch { /* 使えなくてもよい */ }
    if (!lang) lang = pick(root.getAttribute('lang'));
  }
  lang = lang || 'ja';
  root.lang = lang;
  return lang;
})();
// 今の言語の文字列を返す（英語がなければ日本語）
function L(ja, en) { return CSS_LANG === 'en' && en !== undefined ? en : ja; }
// HTML に書いた英語（data-en、data-en-title、data-en-aria-label、data-en-placeholder）を入れる。英語のときだけ
// data-en は要素の文字だけを置き換える（data-icon のアイコンの svg や、label の中の input は残す）。innerHTML は使わない
function applyLang(root = document) {
  if (CSS_LANG !== 'en' || !root) return;
  const sel = '[data-en],[data-en-title],[data-en-aria-label],[data-en-placeholder]';
  const els = Array.from(root.querySelectorAll(sel));
  if (root.nodeType === 1 && root.matches(sel)) els.unshift(root);
  const setText = (el, text) => {
    if (!el.children.length) { el.textContent = text; return; }
    const nodes = Array.from(el.childNodes).filter((n) => n.nodeType === 3 && n.nodeValue.trim());
    if (!nodes.length) { el.append(text); return; }
    nodes[0].nodeValue = text;
    nodes.slice(1).forEach((n) => n.remove());
  };
  els.forEach((el) => {
    const d = el.dataset;
    if (d.en !== undefined) setText(el, d.en);
    if (d.enTitle !== undefined) el.title = d.enTitle;
    if (d.enAriaLabel !== undefined) el.setAttribute('aria-label', d.enAriaLabel);
    if (d.enPlaceholder !== undefined) el.setAttribute('placeholder', d.enPlaceholder);
  });
}

const CssView = (() => {
  const CATS = {
    Create: { label: L('新規作成', 'Create'), cls: 'c-create', tile: 't-create', icon: 'diff-added' },
    Delete: { label: L('スコープ外になる（削除相当）', 'Leaves scope (treated as delete)'), cls: 'c-delete', tile: 't-delete', icon: 'diff-removed' },
    Update: { label: L('属性更新', 'Attribute update'), cls: 'c-update', tile: 't-update', icon: 'diff-modified' },
    NoChange: { label: L('変化なし', 'No change'), cls: 'c-same', tile: 't-same', icon: 'check' },
    OutOfScope: { label: L('スコープ外のまま', 'Stays out of scope'), cls: 'c-out', tile: 't-out', icon: 'circle-slash' },
    Unknown: { label: L('判定できない', 'Cannot determine'), cls: 'c-unknown', tile: 't-unknown', icon: 'question' },
  };
  const CAT_ORDER = ['Create', 'Delete', 'Update', 'NoChange', 'Unknown', 'OutOfScope'];
  const STATUS = {
    Changed: [L('変わる', 'Changed'), 'c-update'],
    Added: [L('マッピング追加', 'Mapping added'), 'c-create'],
    Removed: [L('マッピング削除', 'Mapping removed'), 'c-delete'],
    Same: [L('同じ', 'Same'), 'c-same'],
    New: [L('新規', 'New'), 'c-create'],
    NoMapping: [L('マッピングなし', 'No mapping'), 'b-plain'],
    Error: [L('エラー', 'Error'), 'b-error fill'],
  };
  const JOIN = {
    SourceAnchor: L('ソースアンカーで一致', 'Matched by source anchor'),
    UpnCandidate: L('UPN が同じユーザーがいる', 'A user with the same UPN exists'),
    None: L('Entra に一致するユーザーなし', 'No matching user in Entra'),
    Sid: L('SID で一致', 'Matched by SID'),
  };
  // グループ（AD の objectClass が group）か。差分の結果の ObjectType は AD の種類（group、user、inetOrgPerson）
  const isGroup = (u) => String((u && u.ObjectType) || '').toLowerCase() === 'group';
  function joinLabel(u) {
    if (isGroup(u) && u.Join === 'None') return L('Entra に一致するグループなし', 'No matching group in Entra');
    return JOIN[u.Join] || u.Join || '';
  }
  const CHANGE = {
    ExpressionChanged: L('式の変更', 'Expression changed'),
    Added: L('マッピングの追加', 'Mapping added'),
    Removed: L('マッピングの削除', 'Mapping removed'),
    OptionChanged: L('オプションの変更', 'Option changed'),
    ContainerFilter: L('OU のスコープ', 'OU scope'),
    GroupFilter: L('グループのスコープ', 'Group scope'),
    ScopeFilter: L('スコープフィルター', 'Scoping filter'),
    Enabled: L('有効・無効', 'Enabled or disabled'),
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
    if (!a.length) return `<span class="val none">${L('（値なし）', '(no value)')}</span>`;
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
    if (v === true) return `<span class="badge b-warn">${L('変わる', 'Will change')}</span>`;
    if (v === false) return `<span class="badge b-ok">${L('変わらない', 'Unchanged')}</span>`;
    return '<span class="faint">—</span>';
  }
  function pad(n) { return String(n).padStart(2, '0'); }
  function fmtTime(iso, withDate = true) {
    if (!iso) return '';
    const d = new Date(iso);
    if (isNaN(d) || d.getFullYear() < 1900) return String(iso);
    // 英語は en-US の書式（Dec 18, 2026, 2:05:33 PM）
    if (CSS_LANG === 'en') return d.toLocaleString('en-US', withDate ? { dateStyle: 'medium', timeStyle: 'medium' } : { timeStyle: 'medium' });
    const t = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
    return withDate ? `${d.getFullYear()}/${pad(d.getMonth() + 1)}/${pad(d.getDate())} ${t}` : t;
  }
  function scopeHtml(inScope, reason) {
    if (inScope === true) return `<span class="badge b-ok">${L('スコープ内', 'In scope')}</span>`;
    if (inScope === false) return `<span class="badge b-plain">${L('スコープ外', 'Out of scope')}</span>${reason ? ` <span class="note">${esc(reason)}</span>` : ''}`;
    return `<span class="badge c-unknown">${L('判定できない', 'Cannot determine')}</span>${reason ? ` <span class="note">${esc(reason)}</span>` : ''}`;
  }

  // 属性ごとの変更前後と Entra の現在値
  function attrTableHtml(attrs, opts = {}) {
    const rows = (attrs || []).filter((a) => !opts.onlyChanges || a.Status !== 'Same' || a.EntraWillChange || a.Status === 'Error');
    if (!rows.length) return `<div class="empty">${opts.onlyChanges && (attrs || []).length ? L('変わる属性はありません', 'No attributes change') : L('評価した属性はありません', 'No attributes were evaluated')}</div>`;
    const body = rows.map((a) => {
      const changed = ['Changed', 'Added', 'Removed'].includes(a.Status);
      const before = a.Status === 'New' ? '<span class="faint">—</span>' : valsHtml(a.Before, changed ? a.After : undefined, 'del');
      const after = valsHtml(a.After, changed ? a.Before : (a.EntraWillChange ? a.Entra : undefined), 'add');
      const entra = a.EntraMapped === false ? `<span class="note">${L('比べない', 'Not compared')}</span>` : valsHtml(a.Entra, a.EntraWillChange ? a.After : undefined, 'del');
      const errs = [a.BeforeError && L(`変更前: ${a.BeforeError}`, `Before: ${a.BeforeError}`), a.AfterError && L(`変更後: ${a.AfterError}`, `After: ${a.AfterError}`)].filter(Boolean);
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
      <thead><tr><th>${L('属性', 'Attribute')}</th><th>${L('状態', 'Status')}</th><th>${L('変更前のルール', 'Before (current rules)')}</th><th>${L('変更後のルール', 'After (proposed rules)')}</th><th>${L('Entra の現在値', 'Current value in Entra')}</th><th>${L('Entra で', 'In Entra')}</th><th>${L('備考', 'Notes')}</th></tr></thead>
      <tbody>${body}</tbody></table>`;
  }

  function categoryMessage(u) {
    if (isGroup(u)) {
      switch (u.Category) {
        case 'Create': return u.EntraId
          ? L('変更後のルールで新しくスコープに入ります。Entra に同じ SID のグループがあるので、そのグループに紐付くとみられます。', 'Comes into scope under the proposed rules. A group with the same SID exists in Entra, so it is likely to be matched to that group.')
          : L('変更後のルールで新しくスコープに入ります。同期すると Entra にグループが作られます。', 'Comes into scope under the proposed rules. Syncing will create a group in Entra.');
        case 'Delete': return L('変更後のルールではスコープ外になります。同期すると、Entra のグループは削除の対象になります。', 'Goes out of scope under the proposed rules. Syncing will make the group in Entra a target for deletion.');
        default: break;
      }
    }
    switch (u.Category) {
      case 'Create': return u.EntraId
        ? L('変更後のルールで新しくスコープに入ります。Entra に同じソースアンカーのユーザーがいるので、そのユーザーに紐付きます。', 'Comes into scope under the proposed rules. A user with the same source anchor exists in Entra, so it will be matched to that user.')
        : L('変更後のルールで新しくスコープに入ります。同期すると Entra にユーザーが作られます。', 'Comes into scope under the proposed rules. Syncing will create a user in Entra.');
      case 'Delete': return L('変更後のルールではスコープ外になります。同期すると、Entra のユーザーは削除の対象になります。', 'Goes out of scope under the proposed rules. Syncing will make the user in Entra a target for deletion.');
      case 'Update': return L('どちらのルールでもスコープ内で、評価した属性の値が変わります。', 'In scope under both rules. Values of the evaluated attributes change.');
      case 'NoChange': return L('どちらのルールでもスコープ内で、評価した属性の値は変わりません。', 'In scope under both rules. Values of the evaluated attributes do not change.');
      case 'OutOfScope': return L('どちらのルールでもスコープ外です。', 'Out of scope under both rules.');
      default: return L('スコープを判定できませんでした。', 'Could not determine the scope.');
    }
  }

  function userDetailHtml(u, opts = {}) {
    const group = isGroup(u);
    const join = `${esc(joinLabel(u))}${u.EntraId ? ` <span class="mono faint">${esc(u.EntraId)}</span>` : ''}`;
    return `<p style="margin:0 0 10px">${catBadge(u.Category)} <span class="muted">${esc(categoryMessage(u))}</span></p>
      <dl class="kv">
        <dt>DN</dt><dd class="mono">${esc(u.DistinguishedName)}</dd>
        ${group ? '' : `<dt>UPN</dt><dd>${esc(u.UserPrincipalName || '')}</dd>`}
        <dt>${L('スコープ', 'Scope')}</dt><dd><span class="scope-row">${L('変更前', 'Before')} ${scopeHtml(u.InScopeBefore, u.ScopeReasonBefore)} <span class="arrow">→</span> ${L('変更後', 'After')} ${scopeHtml(u.InScopeAfter, u.ScopeReasonAfter)}</span></dd>
        <dt>${L('紐付け', 'Matching')}</dt><dd>${join}${u.JoinNote ? `<div class="note">${esc(u.JoinNote)}</div>` : ''}</dd>
        ${u.EntraLastSync ? `<dt>${L('Entra の最終同期', 'Last sync in Entra')}</dt><dd>${esc(fmtTime(u.EntraLastSync))}</dd>` : ''}
        <dt>${group ? L('SID（Entra の onPremisesSecurityIdentifier と突き合わせる）', 'SID (matched against onPremisesSecurityIdentifier in Entra)') : L('ソースアンカー', 'Source anchor')}</dt><dd class="mono">${esc(u.SourceAnchor || '')}</dd>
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
    return `<div class="lines">${out.join('') || `<div class="faint">${L('（なし）', '(none)')}</div>`}</div>`;
  }

  function changeHtml(c) {
    const title = CHANGE[c.Change] || c.Change;
    const none = `<span class="faint">${L('（なし）', '(none)')}</span>`;
    let body;
    if (c.Kind === 'Mapping') {
      body = `<span class="lab">${L('変更前', 'Before')}</span><div class="expr">${c.Before == null ? none : markDiff(c.Before, c.After ?? '', 'del')}</div>
              <span class="lab">${L('変更後', 'After')}</span><div class="expr">${c.After == null ? none : markDiff(c.After, c.Before ?? '', 'add')}</div>`;
      if (c.Detail) body += `<span class="lab"></span><div class="note">${esc(c.Detail)}</div>`;
    } else if (c.Change === 'ScopeFilter') {
      body = `<span class="lab">${L('条件', 'Conditions')}</span>${linesDiffHtml(clauseLines(c.Before), clauseLines(c.After))}`;
    } else if (c.Change === 'ContainerFilter' || c.Change === 'GroupFilter') {
      const sp = (s) => String(s || '').split(/;\s*/).filter(Boolean);
      body = `<span class="lab">${c.Change === 'ContainerFilter' ? 'OU' : L('グループ', 'Groups')}</span>${linesDiffHtml(sp(c.Before), sp(c.After))}`;
    } else {
      body = `<span class="lab">${L('変更', 'Change')}</span><div>${esc(c.Before)} <span class="arrow">→</span> ${esc(c.After)}</div>`;
    }
    const target = c.Kind === 'Mapping' ? c.Target : (c.Change === 'ScopeFilter' || c.Change === 'Enabled' ? `object mapping: ${c.Target}` : '');
    const kind = c.ObjectType === 'Group' ? `<span class="badge b-plain">${L('グループ', 'Group')}</span>` : '';
    return `<div class="change"><div class="ch-head">${kind}<span class="badge ${c.Kind === 'Mapping' ? 'b-info' : 'c-update'}">${esc(title)}</span>${target ? `<b>${esc(target)}</b>` : ''}</div>
      <div class="ch-body">${body}</div></div>`;
  }

  // スコープと上限の点検の結果（Test-CssSyncScope、Invoke-CssDiff の Checks、Web UI の点検）。エラー、警告、情報、問題なしの順に並べる
  const CHECK_ORDER = ['Error', 'Warning', 'Info', 'Ok'];
  // オブジェクトの配列にする（arr は値を文字列にするので、オブジェクトには使わない）
  function objs(v) { return Array.isArray(v) ? v : (v == null ? [] : [v]); }
  function checkLevel(level) {
    return {
      Error: { cls: 'b-error', icon: 'x-circle', label: L('エラー', 'Error') },
      Warning: { cls: 'b-warn', icon: 'alert', label: L('警告', 'Warning') },
      Info: { cls: 'b-info', icon: 'info', label: L('情報', 'Info') },
      Ok: { cls: 'b-ok', icon: 'check-circle', label: L('問題なし', 'OK') },
    }[level] || { cls: 'b-plain', icon: 'info', label: String(level || '') };
  }
  function checksHtml(checks, opt = {}) {
    const list = objs(checks).slice().sort((a, b) => CHECK_ORDER.indexOf(a.Level) - CHECK_ORDER.indexOf(b.Level));
    if (!list.length) return `<div class="empty">${L('点検の結果はありません', 'No check results')}</div>`;
    const max = opt.maxItems || 20;
    return `<div class="ck-list">${list.map((c) => {
      const lv = checkLevel(c.Level);
      const items = arr(c.Items);
      const more = items.length > max ? `<li class="faint">${L(`ほか ${items.length - max} 件`, `and ${items.length - max} more`)}</li>` : '';
      return `<div class="ck">
        <div class="ck-head"><span class="badge ${lv.cls}">${icon(lv.icon)}${esc(lv.label)}</span><b>${esc(c.Title)}</b>${c.Source ? `<a class="small" href="${esc(c.Source)}" target="_blank" rel="noopener noreferrer">${icon('link-external')}Learn</a>` : ''}</div>
        <div class="ck-detail">${esc(c.Detail)}</div>
        ${items.length ? `<ul class="ck-items">${items.slice(0, max).map((i) => `<li>${esc(i)}</li>`).join('')}${more}</ul>` : ''}
      </div>`;
    }).join('')}</div>`;
  }
  // 点検の件数（エラーと警告）
  function checkCounts(checks) {
    const list = objs(checks);
    return { error: list.filter((c) => c.Level === 'Error').length, warning: list.filter((c) => c.Level === 'Warning').length, total: list.length };
  }

  // 読み込んだときに保存してある表示の色を当てる（レポートは head で親の画面の色を先に当てている）
  if (!document.documentElement.dataset.colorMode) applyColorMode(getColorMode());

  return { CATS, CAT_ORDER, JOIN, isGroup, joinLabel, icon, fillIcons, getColorMode, setColorMode, applyColorMode, esc, arr, sameVals, valsHtml, catBadge, statusBadge, entraBadge, fmtTime, scopeHtml, attrTableHtml, userDetailHtml, changeHtml, markDiff, objs, checkLevel, checksHtml, checkCounts };
})();
