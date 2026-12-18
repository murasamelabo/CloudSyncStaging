/* CloudSyncStaging: Web UI（式エディター、単体テスト、全体実行、同期の制御） */
'use strict';
(() => {
  const V = CssView, esc = V.esc;
  const TOKEN = document.querySelector('meta[name="css-token"]').content;
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));

  const S = {
    status: null, statusAt: 0, mappings: null, sel: null, saved: null, users: null,
    sample: null, evalSeq: 0, evalTimer: null, unitUser: null, unitAll: false, job: null, jobTimer: null, ended: false,
  };

  // ---- API ----
  async function api(method, name, data) {
    const opt = { method, headers: { 'X-Css-Token': TOKEN } };
    let url = '/api/' + name;
    if (method === 'GET' && data) url += '?' + new URLSearchParams(data);
    if (method === 'POST') { opt.headers['Content-Type'] = 'application/json; charset=utf-8'; opt.body = JSON.stringify(data || {}); }
    let res;
    try { res = await fetch(url, opt); } catch (e) { throw new Error('Web UI のサーバーにつながりません（終了しましたか）'); }
    let body = null;
    try { body = await res.json(); } catch { /* 本文なし */ }
    if (!res.ok || (body && body.ok === false)) throw new Error((body && body.error) || `HTTP ${res.status}`);
    return body;
  }

  // ---- 通知 ----
  function toast(title, kind = 'info', lines = [], ms = 7000) {
    const t = document.createElement('div');
    t.className = `toast ${kind}`;
    const items = (lines || []).filter((l) => l && l.Text !== '').map((l) => typeof l === 'string' ? `<li>${esc(l)}</li>` : `<li class="${l.Level === 'warn' ? 'w' : ''}">${esc(l.Text)}</li>`);
    const ic = { ok: 'check-circle', warn: 'alert', error: 'x-circle' }[kind] || 'info';
    t.innerHTML = `<div class="ti">${V.icon(ic)}</div><div class="tc"><div class="tt">${esc(title)}</div>${items.length ? `<ul>${items.join('')}</ul>` : ''}</div>`;
    $('#toasts').appendChild(t);
    const hasWarn = (lines || []).some((l) => l && l.Level === 'warn');
    setTimeout(() => t.remove(), hasWarn || kind === 'error' ? Math.max(ms, 15000) : ms);
    t.addEventListener('click', () => t.remove());
  }

  // ---- 時刻 ----
  const pad = (n) => String(n).padStart(2, '0');
  function dur(sec) {
    sec = Math.max(0, Math.floor(sec));
    const h = Math.floor(sec / 3600), m = Math.floor(sec % 3600 / 60), s = sec % 60;
    return `${h}:${pad(m)}:${pad(s)}`;
  }
  function ago(iso) {
    const d = new Date(iso);
    if (isNaN(d) || d.getFullYear() < 1900) return '';
    const sec = (Date.now() - d.getTime()) / 1000;
    if (sec < 60) return 'さっき';
    if (sec < 3600) return `${Math.floor(sec / 60)} 分前`;
    if (sec < 86400) return `${Math.floor(sec / 3600)} 時間前`;
    return `${Math.floor(sec / 86400)} 日前`;
  }
  function isoMinutes(p) { const m = /PT(?:(\d+)H)?(?:(\d+)M)?/.exec(p || ''); return m ? (+(m[1] || 0)) * 60 + (+(m[2] || 0)) : null; }

  // ---- 同期の制御（上のパネル） ----
  const JOBCODE = { Active: ['有効', 'b-ok fill'], Paused: ['一時停止中', 'b-warn fill'], Quarantine: ['隔離', 'b-error fill'], NotRun: ['未実行', 'b-plain'], NotConfigured: ['未構成', 'b-plain'] };
  const LAST = { Succeeded: ['成功', 'b-ok'], Failed: ['失敗', 'b-error fill'], Warning: ['警告', 'b-warn'], Reset: ['リセット直後', 'b-plain'], InProgress: ['実行中', 'b-info'] };
  const STAGE = { Staging: ['ステージング中', 'b-warn fill'], Published: ['反映済み', 'b-ok fill'], Undone: ['取り消し済み', 'b-plain'] };
  const badge = (pair, fallback) => `<span class="badge ${(pair || [])[1] || 'b-plain'}">${esc((pair || [])[0] || fallback || '—')}</span>`;

  async function loadStatus() {
    try {
      S.status = await api('GET', 'status');
      S.statusAt = Date.now();
      renderStatus();
    } catch (e) {
      if (!S.ended) $('#job-state').innerHTML = `<span class="err">${esc(e.message)}</span>`;
    }
  }

  function renderStatus() {
    const st = S.status;
    if (!st) return;
    $('#cfg').textContent = st.configuration ? `構成: ${st.configuration}` : '';
    $('#src').textContent = `AD: ${st.adSource}`;
    const j = st.job;
    if (!j) {
      $('#job-state').innerHTML = `<span class="err">${esc(st.jobError || '状態を読めません')}</span>`;
    } else {
      const iv = isoMinutes(j.interval);
      $('#job-state').innerHTML = badge(JOBCODE[j.code], j.code) + (iv ? `<span class="muted small">間隔 ${iv} 分</span>` : '');
      const last = j.lastEnded ? `${badge(LAST[j.lastState], j.lastState)}<span class="t">${esc(V.fmtTime(j.lastEnded, false))}</span><span class="muted small">${esc(ago(j.lastEnded))}</span>`
        : (j.lastState ? badge(LAST[j.lastState], j.lastState) : '<span class="faint">—</span>');
      $('#last-run').innerHTML = last + (j.lastError ? ` <span class="err" title="${esc(j.lastError)}">エラーあり</span>` : '');
      $('#last-run').title = j.lastError || '';
      $('#quarantine').innerHTML = j.quarantine ? `<span class="badge b-error fill">${esc(j.quarantine)}</span>` : '<span class="muted">なし</span>';
    }
    const sg = st.staging;
    if (!sg || !sg.sameJob) $('#staging').innerHTML = '<span class="muted">していない</span>';
    else {
      const at = sg.status === 'Staging' ? sg.startedAt : sg.status === 'Published' ? sg.publishedAt : sg.undoneAt;
      $('#staging').innerHTML = `${badge(STAGE[sg.status], sg.status)}<span class="t">${esc(V.fmtTime(at, false))}</span>`;
    }
    tick();
    const staging = sg && sg.sameJob ? sg.status : null;
    const paused = j && j.code === 'Paused';
    const running = !!st.running;
    const set = (a, on) => { const b = $(`[data-action="${a}"]`); b.disabled = !on || running; };
    set('start', !!j && staging !== 'Staging');
    set('publish', staging === 'Staging');
    set('undo', staging === 'Staging' || staging === 'Published');
    set('pause', !!j && !paused);
    set('resume', !!j && paused);
    const editable = staging === 'Staging';
    $('#ed-banner').hidden = editable;
    $('#ed-banner').textContent = '式を試すことはできますが、保存するには「ステージング開始」を押してください（現行のスキーマを退避し、同期ジョブを一時停止します）。';
  }

  // 停止からの経過（1 秒ごと）
  function tick() {
    const st = S.status;
    const el = $('#paused-for');
    if (!st || !st.job) return;
    const j = st.job;
    if (j.code === 'Paused' && j.pausedForSec != null) {
      const sec = j.pausedForSec + (Date.now() - S.statusAt) / 1000;
      el.innerHTML = `<span class="t">${dur(sec)}</span>`;
      el.classList.toggle('long', sec >= 3600);
      el.title = `ツールで ${V.fmtTime(j.pausedByToolAt)} に一時停止`;
    } else if (j.code === 'Paused') {
      el.innerHTML = '<span class="muted small">ツールの外で停止</span>';
      el.classList.remove('long');
    } else {
      el.innerHTML = '<span class="faint">—</span>';
      el.classList.remove('long');
    }
  }

  // ---- 確認ダイアログ ----
  const dlg = $('#dlg');
  function openDialog(html) { dlg.innerHTML = html; if (!dlg.open) dlg.showModal(); }
  function closeDialog() { if (dlg.open) dlg.close(); }

  async function openAction(action) {
    let plan;
    const btn = $(`[data-action="${action}"]`);
    btn.classList.add('busy');
    try { plan = await api('GET', 'plan', { action }); }
    catch (e) { toast('この操作はできません', 'error', [e.message]); return; }
    finally { btn.classList.remove('busy'); }
    const changes = plan.changes ? [].concat(plan.changes) : [];
    const danger = action === 'publish' || action === 'undo';
    let resume = '';
    if (plan.resume) {
      const none = action === 'publish' || action === 'undo';
      resume = `<div class="dlg-sec"><h3>再開の方法</h3><div class="radios">
        <label><input type="radio" name="resume" value="start" checked><span>再開する（start）<div class="hint">次の実行で、変わったルールがスコープ内の全員に適用されます</div></span></label>
        <label><input type="radio" name="resume" value="restart"><span>restart で再開する<div class="hint">resetScope は空（ポータルの「プロビジョニングを再開する」と同じ）</div></span></label>
        ${none ? '<label><input type="radio" name="resume" value="none"><span>再開しない（一時停止のまま）</span></label>' : ''}
      </div></div>`;
    }
    openDialog(`<div class="dlg-head"><h2>${esc(plan.title)}</h2><div class="target">対象: ${esc(plan.target)}</div></div>
      <div class="dlg-body">
        <ul class="lines">${plan.lines.map((l) => `<li>${esc(l)}</li>`).join('')}</ul>
        ${(plan.warnings || []).map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}
        ${changes.length ? `<div class="dlg-sec"><h3>${action === 'undo' ? '元に戻す変更' : '反映する変更'}（${changes.length} 件）</h3><div class="change-list">${changes.map(V.changeHtml).join('')}</div></div>` : ''}
        ${resume}
      </div>
      <div class="dlg-foot"><span class="msg" id="dlg-msg">Graph に書き込みます</span>
        <button class="btn" id="dlg-cancel">キャンセル</button>
        <button class="btn ${danger ? 'danger' : 'primary'}" id="dlg-ok">${esc(plan.confirm)}</button></div>`);
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      const r = $('input[name="resume"]:checked', dlg);
      $('#dlg-ok').disabled = true; $('#dlg-cancel').disabled = true;
      $('#dlg-ok').classList.add('busy');
      $('#dlg-msg').textContent = '実行しています…';
      try {
        const res = await api('POST', 'control', { action, resume: r ? r.value : 'start' });
        closeDialog();
        const warn = (res.log || []).some((l) => l.Level === 'warn');
        toast(`${plan.confirm.replace(/する$/, '')}しました`, warn ? 'warn' : 'ok', res.log);
        S.status = res.status; S.statusAt = Date.now(); renderStatus();
        await loadMappings();
      } catch (e) {
        closeDialog();
        toast('失敗しました', 'error', [e.message]);
        loadStatus();
      }
    };
  }

  // ---- 終了 ----
  function openExit() {
    const j = S.status && S.status.job;
    const paused = j && j.code === 'Paused';
    openDialog(`<div class="dlg-head"><h2>Web UI を終了します</h2></div>
      <div class="dlg-body"><ul class="lines"><li>Web UI のサーバーを止めます。同期ジョブの状態は変えません。</li></ul>
      ${paused ? `<div class="dlg-warn">同期ジョブは一時停止したままです${j.pausedForSec != null ? `（停止から ${dur(j.pausedForSec + (Date.now() - S.statusAt) / 1000)}）` : ''}。止めたままにしないよう、確認が済んだら反映か取り消しをしてください。</div>` : ''}</div>
      <div class="dlg-foot"><button class="btn" id="dlg-cancel">キャンセル</button><button class="btn primary" id="dlg-ok">終了する</button></div>`);
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      try { await api('POST', 'shutdown'); } catch { /* 止まったあとは応答がないことがある */ }
      S.ended = true;
      closeDialog();
      document.body.innerHTML = '<div class="ended"><h1>終了しました</h1><p>Web UI のサーバーを止めました。このタブは閉じてかまいません。</p></div>';
    };
  }

  // ---- ユーザーの選択 ----
  async function loadUsers(refresh) {
    const r = await api('GET', 'users', refresh ? { refresh: '1' } : undefined);
    S.users = r.users || [];
    return S.users;
  }
  const scopeMini = (u) => u.before || u.after
    ? `<span class="badge ${u.before && u.after ? 'b-ok' : u.after ? 'c-create' : 'c-delete'}">${u.before && u.after ? 'スコープ内' : u.after ? '変更後に入る' : '変更後に外れる'}</span>`
    : '<span class="badge b-plain">スコープ外</span>';

  function picker(host, onPick) {
    host.innerHTML = '<div class="picker"><input type="text" placeholder="ユーザーを検索（名前、UPN）" autocomplete="off" spellcheck="false"><div class="pk-list" hidden></div></div>';
    const input = $('input', host), list = $('.pk-list', host);
    let items = [], hl = -1, current = null;
    const label = (u) => `${u.sam}${u.displayName ? `（${u.displayName}）` : ''}`;
    function show() {
      const q = input.value.trim().toLowerCase();
      const all = S.users || [];
      items = all.filter((u) => !q || current && input.value === label(current) ||
        [u.sam, u.upn, u.displayName].some((v) => String(v || '').toLowerCase().includes(q))).slice(0, 60);
      hl = -1;
      list.innerHTML = items.length ? items.map((u, i) => `<div class="pk-item" data-i="${i}"><span class="pk-name">${esc(u.sam || '')}</span><span class="pk-sub">${esc(u.displayName || '')} ${esc(u.upn || '')}</span>${scopeMini(u)}</div>`).join('')
        : '<div class="pk-empty">見つかりません</div>';
      list.hidden = false;
    }
    function pick(u) {
      current = u; input.value = label(u); list.hidden = true; input.blur();
      onPick(u);
    }
    input.addEventListener('focus', () => { input.select(); show(); });
    input.addEventListener('input', show);
    input.addEventListener('keydown', (e) => {
      if (list.hidden) return;
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        e.preventDefault();
        hl = Math.max(0, Math.min(items.length - 1, hl + (e.key === 'ArrowDown' ? 1 : -1)));
        $$('.pk-item', list).forEach((el, i) => el.classList.toggle('hl', i === hl));
        const el = $$('.pk-item', list)[hl]; if (el) el.scrollIntoView({ block: 'nearest' });
      } else if (e.key === 'Enter') {
        e.preventDefault();
        const u = items[hl >= 0 ? hl : 0]; if (u) pick(u);
      } else if (e.key === 'Escape') { list.hidden = true; if (current) input.value = label(current); }
    });
    list.addEventListener('mousedown', (e) => {
      const it = e.target.closest('.pk-item'); if (!it) return;
      e.preventDefault(); pick(items[+it.dataset.i]);
    });
    input.addEventListener('blur', () => setTimeout(() => { list.hidden = true; if (current) input.value = label(current); }, 120));
    return { set(u) { current = u; input.value = u ? label(u) : ''; }, get: () => current };
  }

  // ---- 式エディター ----
  let edPicker = null;
  let builder = null;
  async function loadMappings() {
    try { S.mappings = await api('GET', 'mappings'); }
    catch (e) { $('#map-items').innerHTML = `<div class="empty err">${esc(e.message)}</div>`; return; }
    renderMapList();
    renderChanges();
    if (builder) builder.refresh();
    const rows = S.mappings.rows || [];
    if (!S.sel || !rows.some((r) => r.target === S.sel)) {
      const first = rows.find((r) => r.changed) || rows.find((r) => r.target === 'Department') || rows[0];
      if (first) selectMapping(first.target);
    } else {
      const row = rows.find((r) => r.target === S.sel);
      const ta = $('#ed-expr');
      const wasClean = ta.value === (S.saved ?? '');
      S.saved = row.expression ?? '';
      if (wasClean) ta.value = S.saved;
      fillEditorHead(row);
      updateDirty();
    }
  }

  function renderMapList() {
    const rows = (S.mappings && S.mappings.rows) || [];
    const q = $('#map-q').value.trim().toLowerCase();
    const onlyChanged = $('#map-changed').checked;
    const list = rows.filter((r) => (!onlyChanged || r.changed) && (!q || r.target.toLowerCase().includes(q) || String(r.expression || '').toLowerCase().includes(q)));
    const nChanged = rows.filter((r) => r.changed).length;
    $('#map-count').textContent = `${list.length} 件${nChanged ? `（変更 ${nChanged} 件）` : ''}`;
    $('#map-items').innerHTML = list.map((r) => `<div class="mi${r.target === S.sel ? ' sel' : ''}" data-target="${esc(r.target)}">
        <div class="mi-top"><span class="mi-name">${esc(r.target)}</span>${r.changed ? '<span class="badge c-update">変更</span>' : ''}${r.merged ? '<span class="badge b-warn">式が 2 つ</span>' : ''}</div>
        <div class="mi-expr">${r.expression == null ? '（削除）' : esc(r.expression)}</div></div>`).join('') || '<div class="empty">一致するマッピングはありません</div>';
  }

  function renderChanges() {
    const ch = [].concat((S.mappings && S.mappings.changes) || []);
    const warn = [].concat((S.mappings && S.mappings.warnings) || []);
    $('#ed-changes').innerHTML = `<div class="card-head"><h2>変更後のルールの変更点</h2><span class="badge b-plain">${ch.length} 件</span><span class="muted small">${S.mappings && S.mappings.editable ? 'ステージング開始時のスキーマと、変更後のスキーマ（schema-proposed.json）の違い' : 'ステージング中ではありません'}</span></div>
      <div class="card-body">${warn.map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}${ch.length ? `<div class="change-list">${ch.map(V.changeHtml).join('')}</div>` : '<div class="muted small">変更はありません</div>'}</div>`;
  }

  function fillEditorHead(row) {
    $('#ed-target').textContent = row.target;
    $('#ed-badges').innerHTML = (row.changed ? '<span class="badge c-update">変更あり</span>' : '') + (row.merged ? ' <span class="badge b-warn">users と inetOrgPersons で式が違う</span>' : '');
    $('#ed-flow').textContent = `適用: ${row.flowType === 'ObjectAddOnly' ? '作成時だけ（ObjectAddOnly）' : '常に（Always）'}${row.defaultValue ? `、既定値 ${row.defaultValue}` : ''}`;
    $('#ed-before').innerHTML = row.beforeExpression == null ? '<span class="faint">（なし）</span>' : esc(row.beforeExpression);
    const editable = S.mappings && S.mappings.editable;
    $('#ed-save').disabled = !editable;
    $('#ed-revert').disabled = !editable || !row.changed;
  }

  function selectMapping(target) {
    const row = ((S.mappings && S.mappings.rows) || []).find((r) => r.target === target);
    if (!row) return;
    S.sel = target;
    S.saved = row.expression ?? '';
    $('#ed-expr').value = S.saved;
    fillEditorHead(row);
    $$('.mi').forEach((el) => el.classList.toggle('sel', el.dataset.target === target));
    updateDirty();
    if (builder) builder.reset();
    evaluate();
  }

  // 式ビルダー: 関数を選び、引数を埋めて、編集中の式に入れる（入れると、サンプルのユーザーで評価する）
  function sourceAttributes() {
    const listed = [].concat((S.mappings && S.mappings.sourceAttributes) || []);
    if (listed.length) return listed;
    const names = new Set();
    ((S.mappings && S.mappings.rows) || []).forEach((r) => [].concat(r.attributes || []).forEach((a) => names.add(a)));
    return [...names].map((name) => ({ name }));
  }
  function toggleBuilder(open) {
    const host = $('#ed-builder');
    const show = open ?? host.hidden;
    if (show && !builder) {
      builder = CssBuilder.create(host, {
        getExpression: () => $('#ed-expr').value,
        attributes: sourceAttributes,
        defaultAttribute: () => {
          const row = ((S.mappings && S.mappings.rows) || []).find((r) => r.target === S.sel);
          return row ? [].concat(row.attributes || [])[0] || '' : '';
        },
        apply: (text, how) => {
          const ta = $('#ed-expr');
          if (how === 'insert') ta.setRangeText(text, ta.selectionStart, ta.selectionEnd, 'end');
          else ta.value = text;
          updateDirty();
          evaluate();
        },
      });
    }
    host.hidden = !show;
    $('#ed-bld-toggle').setAttribute('aria-expanded', String(show));
  }

  function updateDirty() {
    const dirty = $('#ed-expr').value !== (S.saved ?? '');
    $('#ed-dirty').textContent = dirty ? '● 保存していない変更があります' : '';
    const editable = S.mappings && S.mappings.editable;
    $('#ed-save').disabled = !editable || !dirty || !$('#ed-expr').value.trim();
  }

  function scheduleEvaluate() {
    clearTimeout(S.evalTimer);
    S.evalTimer = setTimeout(evaluate, 700);
  }

  async function evaluate() {
    clearTimeout(S.evalTimer);
    const box = $('#ed-result');
    const expr = $('#ed-expr').value;
    if (!S.sel) return;
    if (!S.sample) { box.innerHTML = '<div class="evaluating">サンプルのユーザーを選ぶと、ここに式の結果が出ます</div>'; return; }
    if (!expr.trim()) { box.innerHTML = '<div class="evaluating">式を入力してください</div>'; return; }
    const seq = ++S.evalSeq;
    const prev = $('.res-grid', box);
    if (prev) prev.style.opacity = '.45';
    else box.innerHTML = '<div class="evaluating"><span class="spinner"></span>評価しています…</div>';
    $('#ed-scope').innerHTML = '<span class="spinner"></span>';
    try {
      const r = await api('POST', 'evaluate', { target: S.sel, expression: expr, identity: S.sample.dn });
      if (seq !== S.evalSeq) return;
      renderEval(r);
    } catch (e) {
      if (seq !== S.evalSeq) return;
      box.innerHTML = `<div class="evaluating err">${esc(e.message)}</div>`;
      $('#ed-scope').innerHTML = '';
    }
  }

  function renderEval(r) {
    const a = r.row || {};
    const changed = ['Changed', 'Added', 'Removed'].includes(a.Status);
    const err = (e) => e ? `<div class="err">${esc(e)}</div>` : '';
    const entra = a.EntraMapped === false ? '<span class="note">この属性は Entra の値と比べません</span>'
      : (r.user.entraId ? V.valsHtml(a.Entra, a.EntraWillChange ? a.After : undefined, 'del') : '<span class="note">Entra に一致するユーザーなし</span>');
    $('#ed-result').innerHTML = `<div class="res-grid">
        <div class="res-box"><div class="rb-lbl">変更前の式の結果</div>${a.Before === undefined ? '' : V.valsHtml(a.Before, changed ? a.After : undefined, 'del')}${err(a.BeforeError)}</div>
        <div class="res-box main"><div class="rb-lbl">編集中の式の結果</div>${V.valsHtml(a.After, changed ? a.Before : undefined, 'add')}${err(a.AfterError)}</div>
        <div class="res-box"><div class="rb-lbl">Entra の現在値</div>${entra}</div>
      </div>
      <div class="res-meta">
        <span>ルールの変更で ${V.statusBadge(a.Status)}</span>
        <span>Entra の値は ${V.entraBadge(a.EntraWillChange)}</span>
        ${a.Note ? `<span class="note">${esc(a.Note)}</span>` : ''}
        <span class="faint small">parseExpression: API ${r.stats.api} 回、キャッシュ ${r.stats.cache} 回、ローカル ${r.stats.local} 回（${(r.stats.ms / 1000).toFixed(1)} 秒）</span>
      </div>
      ${(r.inputs || []).length ? `<div class="res-inputs">入力: ${r.inputs.map((i) => `<code>${esc(i.name)}</code> = ${i.values.length ? esc(i.values.join('; ')) : '<span class="faint">（値なし）</span>'}`).join('、 ')}</div>` : ''}
      ${(r.missing || []).length ? `<div class="dlg-warn">AD のスナップショットに ${esc(r.missing.join(', '))} がありません。値がないものとして評価しました。</div>` : ''}`;
    $('#ed-scope').innerHTML = `変更前 ${V.scopeHtml(r.scope.before, r.scope.beforeReason)} <span class="arrow">→</span> 変更後 ${V.scopeHtml(r.scope.after, r.scope.afterReason)}`;
  }

  async function saveMapping() {
    const btn = $('#ed-save');
    btn.classList.add('busy'); btn.disabled = true;
    try {
      const r = await api('POST', 'mapping-save', { target: S.sel, expression: $('#ed-expr').value });
      toast(`${r.target} を保存しました`, 'ok', [`「${r.before}」→「${r.after}」`, `User 向けの object mapping ${r.objectMappings} 件（users と inetOrgPersons）に同じ式を入れました`]);
      S.saved = $('#ed-expr').value.trim();
      $('#ed-expr').value = S.saved;
      await loadMappings();
    } catch (e) { toast('保存できませんでした', 'error', [e.message]); }
    finally { btn.classList.remove('busy'); updateDirty(); }
  }

  async function revertMapping() {
    try {
      const r = await api('POST', 'mapping-revert', { target: S.sel });
      toast(`${r.target} を変更前の式に戻しました`, 'ok', [`「${r.after}」`]);
      const t = S.sel;
      S.sel = null;
      await loadMappings();
      selectMapping(t);
    } catch (e) { toast('戻せませんでした', 'error', [e.message]); }
  }

  // ---- 単体テスト、全体実行（サーバーの専用のランスペースで動く） ----
  async function startJob(kind) {
    const data = { kind, allMappings: kind === 'user' ? $('#unit-all').checked : $('#run-all').checked };
    if (kind === 'user') {
      if (!S.unitUser) { toast('ユーザーを選んでください', 'warn'); return; }
      data.identity = S.unitUser.dn;
      data.targets = $('#unit-attrs').value.split(/[,、\s]+/).filter(Boolean);
    }
    try {
      S.job = await api('POST', 'job-start', data);
      renderJob();
      pollJob();
      loadStatus();
    } catch (e) { toast('実行できません', 'error', [e.message]); }
  }

  function pollJob() {
    clearTimeout(S.jobTimer);
    S.jobTimer = setTimeout(async () => {
      try { S.job = await api('GET', 'job'); } catch (e) { return; }
      renderJob();
      if (S.job.state === 'running') pollJob();
      else { loadStatus(); if (S.job.state === 'error') toast(S.job.kind === 'diff' ? '全体実行に失敗しました' : '評価に失敗しました', 'error', [S.job.error]); }
    }, 700);
  }

  function progressHtml(j) {
    const p = j.progress || {};
    const total = p.Total || 0, done = p.Done || 0;
    const attr = p.AttrTotal ? `（属性 ${p.AttrDone} / ${p.AttrTotal}）` : '';
    const pct = total ? Math.round(100 * done / total) : 0;
    const elapsed = (Date.now() - new Date(j.startedAt).getTime()) / 1000;
    return `<div><b>${esc(p.Phase || '準備しています')}</b>${total ? ` ${done} / ${total} 人` : ''}${attr}${p.Current ? ` <span class="muted">${esc(p.Current)}</span>` : ''}</div>
      <div class="progress${total ? '' : ' indet'}"><div style="width:${pct}%"></div></div>
      <div class="muted small">parseExpression: API ${p.Api || 0} 回、キャッシュ ${p.Cache || 0} 回、ローカル ${p.Local || 0} 回。経過 ${dur(elapsed)}</div>`;
  }

  function renderJob() {
    const j = S.job;
    if (!j || j.state === 'none') return;
    const running = j.state === 'running';
    $('#unit-run').disabled = running; $('#run-start').disabled = running;
    $$('.ctl-actions [data-action]').forEach((b) => { if (running) b.disabled = true; });
    if (j.kind === 'user') {
      $('#unit-prog').innerHTML = running ? `<span class="spinner"></span>&nbsp;${esc((j.progress && j.progress.Phase) || '評価しています')}${j.progress && j.progress.AttrTotal ? `（属性 ${j.progress.AttrDone} / ${j.progress.AttrTotal}）` : ''}` : '';
      if (j.state === 'done') renderUnit(j);
      else if (j.state === 'error') $('#unit-result').innerHTML = `<div class="ur"><div class="err">${esc(j.error)}</div></div>`;
    } else {
      const pr = $('#run-progress');
      pr.hidden = false;
      if (running) { pr.innerHTML = progressHtml(j); $('#run-result').innerHTML = ''; }
      else if (j.state === 'error') pr.innerHTML = `<div class="err">${esc(j.error)}</div>`;
      else if (j.state === 'done' && $('#run-result').dataset.id !== j.id) renderRun(j);
    }
  }

  function renderUnit(j) {
    const u = j.result && j.result.user;
    if (!u) return;
    const st = j.result.stats;
    const allMode = j.allMappings;
    $('#unit-result').innerHTML = `<div class="ur">
        <div class="ur-head"><h3>${esc(u.SamAccountName || '')}</h3><span class="muted">${esc(u.DisplayName || '')}</span>
          <div class="spacer"></div>
          ${allMode ? '<label class="check small"><input type="checkbox" id="unit-showall">変わらない属性も表示</label>' : ''}
          <span class="faint small">評価: API ${st.api} 回（${st.apiSec} 秒）、キャッシュ ${st.cache} 回、ローカル ${st.local} 回。全体 ${st.sec} 秒</span></div>
        ${(u.Attributes || []).length || ['Delete', 'OutOfScope'].includes(u.Category) ? '' : '<div class="dlg-warn" style="margin:0 0 10px">変わったマッピングがないので、属性は評価していません。「評価する属性を足す」に属性名を入れるか、「すべてのマッピングを評価する」を選んでください。</div>'}
        <div id="unit-detail">${V.userDetailHtml(u, { onlyChanges: allMode && !S.unitAll })}</div>
      </div>`;
    const cb = $('#unit-showall');
    if (cb) {
      cb.checked = S.unitAll;
      cb.onchange = () => { S.unitAll = cb.checked; $('#unit-detail').innerHTML = V.userDetailHtml(u, { onlyChanges: !S.unitAll }); };
    }
  }

  function renderRun(j) {
    const r = j.result;
    $('#run-progress').hidden = true;
    const box = $('#run-result');
    box.dataset.id = j.id;
    const s = r.summary;
    box.innerHTML = `<div class="run-sum">
        <div class="run-links">
          <span class="muted">${esc(V.fmtTime(j.endedAt))} に作成。AD のユーザー ${s.Users} 人、ルールの変更 ${r.schemaChanges} 件。parseExpression: API ${s.Api} 回、キャッシュ ${s.CacheHits} 回。${s.ElapsedSec} 秒</span>
          <span class="spacer"></span>
          <a href="${esc(r.reportUrl)}" target="_blank" rel="noopener">${V.icon('link-external')}レポートを新しいタブで開く</a>
          <a href="${esc(r.reportUrl.replace(/\.html$/, '.json'))}" target="_blank" rel="noopener">${V.icon('download')}JSON</a>
          <a href="${esc(r.reportUrl.replace(/\.html$/, '.csv'))}" target="_blank" rel="noopener">${V.icon('download')}CSV</a>
        </div>
        ${(r.warnings || []).length ? `<ul class="warnings" style="margin-top:8px">${[].concat(r.warnings).map((w) => `<li>${esc(w)}</li>`).join('')}</ul>` : ''}
        <div class="muted small" style="margin-top:4px">保存先: ${esc(r.htmlPath)}</div>
      </div>
      <iframe class="report-frame" src="${esc(r.reportUrl)}" title="差分のレポート"></iframe>`;
    const fr = box.querySelector('.report-frame');
    fr.addEventListener('load', () => { try { V.applyColorMode(V.getColorMode(), fr.contentDocument); } catch { /* 開けないときはそのまま */ } });
  }

  // ---- タブ ----
  function showTab(name) {
    $$('.tab').forEach((t) => t.classList.toggle('on', t.dataset.tab === name));
    $$('.pane').forEach((p) => { p.hidden = p.id !== `pane-${name}`; });
  }

  // ---- 初期化 ----
  // 表示の色の切り替え（自動 → ライト → ダーク）
  const MODES = { auto: ['device-desktop', '表示の色: OS の設定に合わせる'], light: ['sun', '表示の色: ライト'], dark: ['moon', '表示の色: ダーク'] };
  function renderMode() {
    const m = V.getColorMode(), b = $('#btn-mode');
    b.dataset.icon = MODES[m][0]; b.title = MODES[m][1] + '（押すと切り替え）'; b.setAttribute('aria-label', b.title);
    V.fillIcons(b.parentNode);
    $$('.report-frame').forEach((f) => { try { V.applyColorMode(m, f.contentDocument); } catch { /* なし */ } });
  }
  function cycleMode() {
    const order = ['auto', 'light', 'dark'];
    V.setColorMode(order[(order.indexOf(V.getColorMode()) + 1) % order.length]);
    renderMode();
  }

  function bind() {
    V.fillIcons(document);
    renderMode();
    $('#btn-mode').addEventListener('click', cycleMode);
    $$('.ctl-actions [data-action]').forEach((b) => b.addEventListener('click', () => openAction(b.dataset.action)));
    $('#btn-refresh').addEventListener('click', () => { loadStatus(); loadMappings(); });
    $('#btn-exit').addEventListener('click', openExit);
    $$('.tab').forEach((t) => t.addEventListener('click', () => showTab(t.dataset.tab)));
    $('#map-q').addEventListener('input', renderMapList);
    $('#map-changed').addEventListener('change', renderMapList);
    $('#map-items').addEventListener('click', (e) => {
      const it = e.target.closest('.mi');
      if (!it) return;
      if ($('#ed-expr').value !== (S.saved ?? '') && !confirm('保存していない変更があります。別のマッピングに移りますか？')) return;
      selectMapping(it.dataset.target);
    });
    $('#ed-expr').addEventListener('input', () => { updateDirty(); scheduleEvaluate(); if (builder) builder.expressionChanged(); });
    $('#ed-bld-toggle').addEventListener('click', () => toggleBuilder());
    $('#ed-save').addEventListener('click', saveMapping);
    $('#ed-revert').addEventListener('click', revertMapping);
    $('#unit-run').addEventListener('click', () => startJob('user'));
    $('#run-start').addEventListener('click', () => startJob('diff'));
    dlg.addEventListener('cancel', (e) => { if ($('#dlg-ok') && $('#dlg-ok').disabled) e.preventDefault(); });
  }

  async function init() {
    bind();
    edPicker = picker($('#ed-picker'), (u) => { S.sample = u; evaluate(); });
    const unitPicker = picker($('#unit-picker'), (u) => { S.unitUser = u; });
    await loadStatus();
    await loadMappings();
    try {
      await loadUsers();
      const first = S.users.find((u) => u.before || u.after) || S.users[0];
      if (first) { S.sample = first; edPicker.set(first); S.unitUser = first; unitPicker.set(first); evaluate(); }
    } catch (e) { toast('AD のユーザーを読めません', 'error', [e.message]); }
    try {
      S.job = await api('GET', 'job');
      if (S.job.state === 'running') pollJob();
    } catch { /* なし */ }
    setInterval(tick, 1000);
    setInterval(() => { if (!S.ended && !document.hidden) loadStatus(); }, 15000);
  }
  init();
})();
